//! The Background page's preview, rendered on a worker thread: decoding
//! and scaling a large picture takes about a second, which would stall
//! the window. Only the newest request matters, so a request made while
//! another is waiting replaces it, and a result that a newer request has
//! overtaken is dropped. When a render ends, `wake_fd` is written.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const PropList = toolkit.proplist.PropList;

const gpa = std.heap.c_allocator;

/// What to render. The worker owns all of it: the texture is a deep copy,
/// since property lists count references without atomics.
const Request = struct {
    texture: *PropList,
    /// PixmapPath as read when the request was made, for finding the
    /// picture without the Store, which stays on the main thread.
    pixmap_path: []u8,
    env: *const std.process.Environ.Map,
    home: []const u8,
    width: u32,
    height: u32,
    serial: u64,

    fn deinit(r: Request) void {
        r.texture.release();
        gpa.free(r.pixmap_path);
    }

    /// texture.ImageLoader: the file on the PixmapPath, decoded.
    fn load(ctx: ?*anyopaque, alloc: std.mem.Allocator, file: []const u8) ?*raster.Image {
        const r: *const Request = @ptrCast(@alignCast(ctx));
        const found = (toolkit.tools.common.findFile(gpa, r.env, r.home, r.pixmap_path, file) catch return null) orelse return null;
        defer gpa.free(found);
        const path = gpa.dupeSentinel(u8, found, 0) catch return null;
        defer gpa.free(path);
        return raster.loadImage(alloc, path, .{}) catch null;
    }
};

pub const Renderer = struct {
    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    pending: ?Request = null,
    /// The newest request's serial, and the finished image of it.
    serial: u64 = 0,
    done: bool = true,
    /// `result` has not been taken.
    fresh: bool = false,
    result: ?*raster.Image = null,
    wake_fd: i32,
    thread: ?std.Thread = null,

    pub fn init(r: *Renderer, wake_fd: i32) void {
        r.* = .{ .wake_fd = wake_fd };
        _ = c.pthread_mutex_init(&r.mutex, null);
        _ = c.pthread_cond_init(&r.cond, null);
    }

    /// Renders `texture` (copied) at `width` x `height`, replacing any
    /// request still waiting. Returns false when it cannot be asked.
    pub fn request(r: *Renderer, texture: *const PropList, pixmap_path: []const u8, env: *const std.process.Environ.Map, home: []const u8, width: u32, height: u32) bool {
        const tex = texture.deepCopy(gpa) catch return false;
        const pp = gpa.dupe(u8, pixmap_path) catch {
            tex.release();
            return false;
        };
        _ = c.pthread_mutex_lock(&r.mutex);
        defer _ = c.pthread_mutex_unlock(&r.mutex);
        if (r.thread == null) r.thread = std.Thread.spawn(.{}, work, .{r}) catch {
            tex.release();
            gpa.free(pp);
            return false;
        };
        if (r.pending) |old| old.deinit();
        r.serial += 1;
        r.done = false;
        r.pending = .{ .texture = tex, .pixmap_path = pp, .env = env, .home = home, .width = width, .height = height, .serial = r.serial };
        _ = c.pthread_cond_signal(&r.cond);
        return true;
    }

    /// Whether the newest request is still being rendered.
    pub fn busy(r: *Renderer) bool {
        _ = c.pthread_mutex_lock(&r.mutex);
        defer _ = c.pthread_mutex_unlock(&r.mutex);
        return !r.done;
    }

    /// A finished render: the image, which the caller releases, or null
    /// for a texture that cannot be shown.
    pub const Done = struct { image: ?*raster.Image };

    /// The newest request's render once it has finished, the first time
    /// it is asked for; null while it runs or once taken.
    pub fn take(r: *Renderer) ?Done {
        _ = c.pthread_mutex_lock(&r.mutex);
        defer _ = c.pthread_mutex_unlock(&r.mutex);
        if (!r.fresh) return null;
        r.fresh = false;
        const img = r.result;
        r.result = null;
        return .{ .image = img };
    }

    fn work(r: *Renderer) void {
        while (true) {
            _ = c.pthread_mutex_lock(&r.mutex);
            while (r.pending == null) _ = c.pthread_cond_wait(&r.cond, &r.mutex);
            var req = r.pending.?;
            r.pending = null;
            _ = c.pthread_mutex_unlock(&r.mutex);

            const head = [_]toolkit.wsback.Rect{.{ .x = 0, .y = 0, .width = @intCast(req.width), .height = @intCast(req.height) }};
            const img = toolkit.wsback.render(gpa, req.texture, .{
                .width = req.width,
                .height = req.height,
                .heads = &head,
                .smooth = true,
                .loader = .{ .ctx = &req, .load = Request.load },
            });
            req.deinit();

            _ = c.pthread_mutex_lock(&r.mutex);
            if (req.serial == r.serial) {
                if (r.result) |old| old.release();
                r.result = img;
                r.done = true;
                r.fresh = true;
            } else if (img) |i| i.release();
            _ = c.pthread_mutex_unlock(&r.mutex);
            const one: u64 = 1;
            _ = c.write(r.wake_fd, &one, 8);
        }
    }
};
