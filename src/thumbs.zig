//! Thumbnails of pictures for the Background page's grid, made on a
//! worker thread so a folder of large pictures does not stall the
//! window, and kept as PNGs in $XDG_CACHE_HOME/waystep/thumbnails, named
//! by the picture's path, size and modification time.

const std = @import("std");
const c = @import("c");
const raster = @import("toolkit").raster;

const gpa = std.heap.c_allocator;

/// A thumbnail's size in pixels: 16:10, twice the tile it is shown in,
/// so it stays sharp at scale 2.
pub const width = 224;
pub const height = 140;

const State = enum { queued, ready, failed };
const Item = struct { state: State = .queued, image: ?*raster.Image = null };

pub const Thumbs = struct {
    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    /// Every picture asked for, by path (owned). Images stay until deinit.
    items: std.StringHashMapUnmanaged(Item) = .empty,
    /// Paths still to make, as keys of `items`; the last is made first,
    /// so the tiles painted most recently come before ones scrolled
    /// away from.
    queue: std.ArrayList([]const u8) = .empty,
    /// Written when a thumbnail is ready.
    wake_fd: i32,
    cache_dir: ?[:0]u8,
    thread: ?std.Thread = null,
    quit: bool = false,

    /// `cache_dir` (owned) is made when missing; null keeps nothing.
    pub fn init(t: *Thumbs, wake_fd: i32, cache_dir: ?[:0]u8) void {
        t.* = .{ .wake_fd = wake_fd, .cache_dir = cache_dir };
        _ = c.pthread_mutex_init(&t.mutex, null);
        _ = c.pthread_cond_init(&t.cond, null);
        if (cache_dir) |d| makePath(d);
    }

    pub fn deinit(t: *Thumbs) void {
        _ = c.pthread_mutex_lock(&t.mutex);
        t.quit = true;
        _ = c.pthread_cond_signal(&t.cond);
        _ = c.pthread_mutex_unlock(&t.mutex);
        if (t.thread) |th| th.join();
        var it = t.items.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            if (e.value_ptr.image) |img| img.release();
        }
        t.items.deinit(gpa);
        t.queue.deinit(gpa);
        if (t.cache_dir) |d| gpa.free(d);
    }

    /// The thumbnail of `path` when it is ready; until then null, and it
    /// is made next. The image stays valid until deinit.
    pub fn get(t: *Thumbs, path: []const u8) ?*raster.Image {
        _ = c.pthread_mutex_lock(&t.mutex);
        defer _ = c.pthread_mutex_unlock(&t.mutex);
        if (t.items.getEntry(path)) |e| {
            const item = e.value_ptr.*;
            if (item.state == .queued) {
                // Asked for again: make it sooner.
                for (t.queue.items, 0..) |q, i| if (q.ptr == e.key_ptr.ptr) {
                    _ = t.queue.orderedRemove(i);
                    t.queue.append(gpa, q) catch {};
                    break;
                };
            }
            return item.image;
        }
        const key = gpa.dupe(u8, path) catch return null;
        t.items.put(gpa, key, .{}) catch {
            gpa.free(key);
            return null;
        };
        t.queue.append(gpa, key) catch {};
        if (t.thread == null) t.thread = std.Thread.spawn(.{}, work, .{t}) catch null;
        _ = c.pthread_cond_signal(&t.cond);
        return null;
    }

    /// Whether making `path`'s thumbnail failed, so it shows no picture.
    pub fn failed(t: *Thumbs, path: []const u8) bool {
        _ = c.pthread_mutex_lock(&t.mutex);
        defer _ = c.pthread_mutex_unlock(&t.mutex);
        const item = t.items.get(path) orelse return false;
        return item.state == .failed;
    }

    fn work(t: *Thumbs) void {
        while (true) {
            _ = c.pthread_mutex_lock(&t.mutex);
            while (!t.quit and t.queue.items.len == 0) _ = c.pthread_cond_wait(&t.cond, &t.mutex);
            if (t.quit) {
                _ = c.pthread_mutex_unlock(&t.mutex);
                return;
            }
            // Keys are never removed before deinit, so the path stays.
            const path = t.queue.pop().?;
            _ = c.pthread_mutex_unlock(&t.mutex);

            const img = t.make(path) catch null;

            _ = c.pthread_mutex_lock(&t.mutex);
            t.items.getPtr(path).?.* = .{ .state = if (img != null) .ready else .failed, .image = img };
            _ = c.pthread_mutex_unlock(&t.mutex);
            const one: u64 = 1;
            _ = c.write(t.wake_fd, &one, 8);
        }
    }

    fn make(t: *Thumbs, path: []const u8) !*raster.Image {
        const pz = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(pz);
        var st: c.struct_stat = undefined;
        if (c.stat(pz.ptr, &st) != 0) return error.Stat;
        const cached = if (t.cache_dir) |d| try cachePath(d, path, @intCast(st.st_size), st.st_mtim.tv_sec, st.st_mtim.tv_nsec) else null;
        defer if (cached) |p| gpa.free(p);
        if (cached) |p| if (raster.loadImage(gpa, p, .{ .png_screen_gamma = 2.2 })) |img| {
            if (img.width == width and img.height == height) return img;
            img.release();
        } else |_| {};

        const src = try raster.loadImage(gpa, pz, .{});
        defer src.release();
        const crop = cover(src.width, src.height);
        const sub = try raster.getSubImage(src, crop.x, crop.y, crop.w, crop.h);
        defer sub.release();
        const thumb = try raster.smoothScaleImage(sub, width, height, .mitchell);
        if (cached) |p| writePng(thumb, p) catch {};
        return thumb;
    }
};

/// The middle of a w x h picture with the thumbnail's shape, as a
/// picture filling the screen is cropped.
fn cover(w: u32, h: u32) struct { x: u32, y: u32, w: u32, h: u32 } {
    const ww: u64 = w;
    const hh: u64 = h;
    if (ww * height > hh * width) {
        const cw: u32 = @intCast(@max(1, hh * width / height));
        return .{ .x = (w - cw) / 2, .y = 0, .w = cw, .h = h };
    }
    const ch: u32 = @intCast(@max(1, ww * height / width));
    return .{ .x = 0, .y = (h - ch) / 2, .w = w, .h = ch };
}

/// `dir`/<md5 of the path, size and time>.png. The caller frees it.
fn cachePath(dir: []const u8, path: []const u8, size: u64, sec: i64, nsec: i64) ![:0]u8 {
    var md5 = std.crypto.hash.Md5.init(.{});
    md5.update(path);
    var buf: [64]u8 = undefined;
    md5.update(try std.fmt.bufPrint(&buf, "\x00{d}\x00{d}.{d}", .{ size, sec, nsec }));
    var digest: [16]u8 = undefined;
    md5.final(&digest);
    return std.fmt.allocPrintSentinel(gpa, "{s}/{x}.png", .{ dir, digest }, 0);
}

/// The cache folder: $XDG_CACHE_HOME/waystep/thumbnails, else under
/// ~/.cache. The caller frees it.
pub fn cacheDir(env: *const std.process.Environ.Map, home: []const u8) ?[:0]u8 {
    if (env.get("XDG_CACHE_HOME")) |d| if (d.len > 0 and d[0] == '/')
        return std.fmt.allocPrintSentinel(gpa, "{s}/waystep/thumbnails", .{d}, 0) catch null;
    if (home.len == 0) return null;
    return std.fmt.allocPrintSentinel(gpa, "{s}/.cache/waystep/thumbnails", .{home}, 0) catch null;
}

/// mkdir -p.
fn makePath(dir: [:0]u8) void {
    var i: usize = 1;
    while (i <= dir.len) : (i += 1) {
        if (i < dir.len and dir[i] != '/') continue;
        const saved = dir[i];
        dir[i] = 0;
        _ = c.mkdir(dir.ptr, 0o755);
        dir[i] = saved;
    }
}

/// Writes `img` as a PNG, through a temporary file so a reader never
/// sees half of one.
pub fn writePng(img: *const raster.Image, path: [:0]const u8) !void {
    const tmp = try std.fmt.allocPrintSentinel(gpa, "{s}.{d}.tmp", .{ path, c.getpid() }, 0);
    defer gpa.free(tmp);
    var png = std.mem.zeroes(c.png_image);
    png.version = c.PNG_IMAGE_VERSION;
    png.width = img.width;
    png.height = img.height;
    png.format = if (img.hasAlpha()) c.PNG_FORMAT_RGBA else c.PNG_FORMAT_RGB;
    if (c.png_image_write_to_file(&png, tmp.ptr, 0, img.data.ptr, 0, null) == 0 or c.rename(tmp.ptr, path.ptr) != 0) {
        _ = c.unlink(tmp.ptr);
        return error.Write;
    }
}

test "a thumbnail shows the middle of a picture, cropped to 16:10" {
    const wide = cover(1920, 1080);
    try std.testing.expectEqual(@as(u32, 1728), wide.w);
    try std.testing.expectEqual(@as(u32, 96), wide.x);
    try std.testing.expectEqual(@as(u32, 1080), wide.h);
    const tall = cover(1080, 1920);
    try std.testing.expectEqual(@as(u32, 675), tall.h);
    try std.testing.expectEqual(@as(u32, 622), tall.y);
    try std.testing.expectEqual(@as(u32, 1080), tall.w);
}
