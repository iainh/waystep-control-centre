//! Background: the workspace background (WorkspaceBack), as WPrefs'
//! texture panel and macOS's Wallpaper pane set it: a solid colour, a
//! two-colour gradient, or an image from the Backgrounds directories
//! placed one of the ways waystep-setbg can. A change applies at once,
//! written as `waystep-setbg` writes it.

const std = @import("std");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const PropList = toolkit.proplist.PropList;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const thumbs_mod = @import("../thumbs.zig");
const Thumbs = thumbs_mod.Thumbs;
const Chooser = @import("../portal.zig").Chooser;
const Renderer = @import("../preview.zig").Renderer;

const gpa = std.heap.c_allocator;

pub const Kind = enum { solid, gradient, image };
pub const Direction = enum { vertical, horizontal, diagonal };
/// waystep-setbg's -s, -a, -f, -e and -t.
pub const Placement = enum { scale, fit, fill, centre, tile };

const placement_names = [_][]const u8{ "Stretch to fill", "Fit to screen", "Fill screen", "Centre", "Tile" };
const direction_names = [_][]const u8{ "Top to bottom", "Left to right", "Diagonal" };

/// The colours offered: WPrefs' default palette, darker for a desktop.
const palette = [_]ui.Color{
    .{ .r = 0x50, .g = 0x50, .b = 0x75 }, .{ .r = 0x00, .g = 0x00, .b = 0x00 }, .{ .r = 0x30, .g = 0x30, .b = 0x30 }, .{ .r = 0x60, .g = 0x60, .b = 0x60 },
    .{ .r = 0xae, .g = 0xaa, .b = 0xae }, .{ .r = 0x1c, .g = 0x2c, .b = 0x4c }, .{ .r = 0x26, .g = 0x4c, .b = 0x8c }, .{ .r = 0x48, .g = 0x7a, .b = 0xb8 },
    .{ .r = 0x1f, .g = 0x4a, .b = 0x3a }, .{ .r = 0x3c, .g = 0x6e, .b = 0x47 }, .{ .r = 0x5e, .g = 0x2a, .b = 0x4e }, .{ .r = 0x7a, .g = 0x2e, .b = 0x2e },
    .{ .r = 0x8a, .g = 0x5a, .b = 0x2a }, .{ .r = 0xc8, .g = 0x9a, .b = 0x48 }, .{ .r = 0x2e, .g = 0x6a, .b = 0x6e }, .{ .r = 0xd8, .g = 0xd8, .b = 0xe0 },
};

/// The background as the page edits it.
pub const Spec = struct {
    kind: Kind = .solid,
    colors: [2]ui.Color = .{ palette[0], palette[1] },
    direction: Direction = .vertical,
    /// The image as WorkspaceBack names it (a path, or a file on
    /// PixmapPath).
    image: []const u8 = "",
    placement: Placement = .fill,

    /// The WorkspaceBack texture. The caller releases it.
    pub fn texture(s: Spec, alloc: std.mem.Allocator) !*PropList {
        const a = try PropList.createArray(alloc);
        errdefer a.release();
        var buf: [2][8]u8 = undefined;
        const cols = .{ hex(&buf[0], s.colors[0]), hex(&buf[1], s.colors[1]) };
        switch (s.kind) {
            .solid => {
                try appendStr(a, alloc, "solid");
                try appendStr(a, alloc, cols[0]);
            },
            .gradient => {
                try appendStr(a, alloc, switch (s.direction) {
                    .vertical => "vgradient",
                    .horizontal => "hgradient",
                    .diagonal => "dgradient",
                });
                try appendStr(a, alloc, cols[0]);
                try appendStr(a, alloc, cols[1]);
            },
            .image => {
                try appendStr(a, alloc, switch (s.placement) {
                    .scale => "spixmap",
                    .fit => "mpixmap",
                    .fill => "fpixmap",
                    .centre => "cpixmap",
                    .tile => "tpixmap",
                });
                try appendStr(a, alloc, s.image);
                try appendStr(a, alloc, cols[0]);
            },
        }
        return a;
    }

    /// The page's reading of a WorkspaceBack texture; null for one it
    /// cannot edit (multi-colour and textured gradients), which the page
    /// shows but leaves alone. `image` points into `pl`.
    pub fn fromTexture(pl: *const PropList) ?Spec {
        if (!pl.isArray() or pl.count() < 2) return null;
        const kind = pl.at(0).?.getString() orelse return null;
        const eq = std.ascii.eqlIgnoreCase;
        var s: Spec = .{};
        if (eq(kind, "solid")) {
            s.colors[0] = color(pl, 1) orelse return null;
        } else if (kind.len == 9 and eq(kind[1..], "gradient")) {
            s.kind = .gradient;
            s.direction = switch (std.ascii.toLower(kind[0])) {
                'v' => .vertical,
                'h' => .horizontal,
                'd' => .diagonal,
                else => return null,
            };
            s.colors = .{ color(pl, 1) orelse return null, color(pl, 2) orelse return null };
        } else if (kind.len == 7 and eq(kind[1..], "pixmap")) {
            s.kind = .image;
            s.placement = switch (std.ascii.toLower(kind[0])) {
                's' => .scale,
                'm' => .fit,
                'f' => .fill,
                'c' => .centre,
                't' => .tile,
                else => return null,
            };
            s.image = pl.at(1).?.getString() orelse return null;
            if (pl.count() > 2) s.colors[0] = color(pl, 2) orelse s.colors[0];
        } else return null;
        return s;
    }
};

fn appendStr(a: *PropList, alloc: std.mem.Allocator, s: []const u8) !void {
    const v = try PropList.createString(alloc, s);
    defer v.release();
    try a.append(v);
}

fn hex(buf: *[8]u8, col: ui.Color) []const u8 {
    return std.fmt.bufPrint(buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ col.r, col.g, col.b }) catch unreachable;
}

fn color(pl: *const PropList, i: usize) ?ui.Color {
    const s = (pl.at(i) orelse return null).getString() orelse return null;
    const col = raster.parseColor(s) orelse return null;
    return .{ .r = col.red, .g = col.green, .b = col.blue };
}

/// A picture that can be chosen, and the source it was found in.
const Entry = struct { name: []u8, path: [:0]u8, source: usize };

/// Where pictures come from: WayStep's backgrounds, the system's
/// wallpapers, the Pictures folder, or a folder the user added.
const Source = struct {
    name: []u8,
    dirs: std.ArrayList([]u8) = .empty,
    /// A folder the user added; it can be removed.
    folder: ?[]u8 = null,

    fn deinit(s: *Source) void {
        gpa.free(s.name);
        for (s.dirs.items) |d| gpa.free(d);
        s.dirs.deinit(gpa);
        if (s.folder) |f| gpa.free(f);
    }
};

/// The folders the user added, in the control centre's own domain.
const folders_domain = "ControlCentre";
const folders_key = "BackgroundFolders";

const image_extensions = [_][]const u8{ ".jpg", ".jpeg", ".png", ".xpm", ".ppm", ".pnm" };

fn isImage(name: []const u8) bool {
    const ext = std.fs.path.extension(name);
    for (image_extensions) |k| if (std.ascii.eqlIgnoreCase(ext, k)) return true;
    return false;
}

/// How well an image of a KDE wallpaper package, named WxH.png, suits a
/// desktop: closest to 16:9, then the largest. Lower is better.
fn packageScore(name: []const u8) ?f64 {
    const stem = name[0 .. name.len - std.fs.path.extension(name).len];
    const x = std.mem.indexOfScalar(u8, stem, 'x') orelse return null;
    const w = std.fmt.parseFloat(f64, stem[0..x]) catch return null;
    const h = std.fmt.parseFloat(f64, stem[x + 1 ..]) catch return null;
    if (w <= 0 or h <= 0) return null;
    // Aspect first; area only breaks ties.
    return @round(@abs(@log(w / h) - @log(16.0 / 9.0)) * 1000) * 1e9 - w * h;
}

pub const Page = struct {
    spec: Spec = .{},
    /// The texture read from the file, which `spec.image` may point into.
    current: ?*PropList = null,
    /// WorkspaceBack is something the page cannot edit.
    foreign: bool = false,
    /// The colour well the palette sets: 0 the first colour, 1 the
    /// gradient's second.
    well: usize = 0,
    images: std.ArrayList(Entry) = .empty,
    sources: std.ArrayList(Source) = .empty,
    /// The source shown: 0 for all of them, else 1 + its index.
    source: usize = 0,
    /// The indexes in `images` of the pictures shown.
    shown: std.ArrayList(usize) = .empty,
    list: ui.Context.ListState = .{},
    /// Scroll the grid to the selected picture when it is next laid out.
    reveal: bool = false,
    thumbs: *Thumbs,
    chooser: Chooser,
    path_field: ui.TextField,
    preview: ?*raster.Image = null,
    /// Renders the preview off the main thread; the old one shows
    /// until the new one is ready.
    renderer: *Renderer,
    /// The image path chosen here, which `spec.image` then points to.
    image_owned: ?[]u8 = null,
    status: []const u8 = "",

    const preview_w = 256;
    const preview_h = 160;

    pub fn init(app: *App) Page {
        const thumbs = gpa.create(Thumbs) catch @panic("out of memory");
        thumbs.init(app.wake_fd, thumbs_mod.cacheDir(app.store.env, app.store.home()));
        const renderer = gpa.create(Renderer) catch @panic("out of memory");
        renderer.init(app.wake_fd);
        var p: Page = .{
            .path_field = ui.TextField.init(app.ui.theme.fonts.normal, .{ .h = 22 }),
            .thumbs = thumbs,
            .renderer = renderer,
            .chooser = .{ .wake_fd = app.wake_fd },
        };
        p.load(app);
        p.scan(app);
        return p;
    }

    /// Reads WorkspaceBack.
    fn load(p: *Page, app: *App) void {
        if (p.current) |c| c.release();
        p.current = app.store.read("WindowMaker", "WorkspaceBack");
        p.foreign = false;
        if (p.current) |c| {
            if (Spec.fromTexture(c)) |s| p.spec = s else p.foreign = true;
        }
        p.render(app);
    }

    /// Finds the sources and the pictures in them.
    fn scan(p: *Page, app: *App) void {
        for (p.images.items) |e| {
            gpa.free(e.name);
            gpa.free(e.path);
        }
        p.images.clearRetainingCapacity();
        for (p.sources.items) |*s| s.deinit();
        p.sources.clearRetainingCapacity();

        var waystep: std.ArrayList([]u8) = .empty;
        if (app.store.dataDirs(gpa, "Backgrounds")) |d| waystep.appendSlice(gpa, &d) catch {} else |_| {}
        var more = app.store.systemDataDirs(gpa, "waystep/Backgrounds");
        waystep.appendSlice(gpa, more.items) catch {};
        more.deinit(gpa);
        p.addSource(app, "WayStep backgrounds", waystep, null);

        var system = app.store.systemDataDirs(gpa, "wallpapers");
        var gnome = app.store.systemDataDirs(gpa, "backgrounds");
        system.appendSlice(gpa, gnome.items) catch {};
        gnome.deinit(gpa);
        p.addSource(app, "System wallpapers", system, null);

        var pics: std.ArrayList([]u8) = .empty;
        if (std.fs.path.join(gpa, &.{ app.store.home(), "Pictures" })) |d| pics.append(gpa, d) catch gpa.free(d) else |_| {}
        p.addSource(app, "Pictures", pics, null);

        if (app.store.read(folders_domain, folders_key)) |list| {
            defer list.release();
            if (list.isArray()) for (list.items()) |item| {
                const path = item.getString() orelse continue;
                var dirs: std.ArrayList([]u8) = .empty;
                dirs.append(gpa, gpa.dupe(u8, path) catch continue) catch continue;
                p.addSource(app, path, dirs, gpa.dupe(u8, path) catch null);
            };
        }

        std.mem.sort(Entry, p.images.items, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return std.ascii.lessThanIgnoreCase(a.name, b.name);
            }
        }.lt);
        p.source = @min(p.source, p.sources.items.len);
        p.filter();
    }

    /// Adds a source over `dirs` (taking them) and the pictures in them.
    /// A built-in source with no pictures is left out; an added folder
    /// stays, so it can be removed.
    fn addSource(p: *Page, app: *App, name: []const u8, dirs: std.ArrayList([]u8), folder: ?[]u8) void {
        var s: Source = .{ .name = abbreviate(app, name), .dirs = dirs, .folder = folder };
        const index = p.sources.items.len;
        const before = p.images.items.len;
        for (s.dirs.items, 0..) |d, i| {
            // The same directory twice, such as WayStep's data found both
            // where it was built for and in XDG_DATA_DIRS.
            const seen = for (s.dirs.items[0..i]) |e| {
                if (std.mem.eql(u8, d, e)) break true;
            } else false;
            if (!seen) p.scanDir(app, d, 3, index);
        }
        if (p.images.items.len == before and folder == null) {
            s.deinit();
            return;
        }
        p.sources.append(gpa, s) catch s.deinit();
    }

    /// `path` with the home directory written as ~. The caller frees it.
    fn abbreviate(app: *App, path: []const u8) []u8 {
        const home = app.store.home();
        if (home.len > 1 and std.mem.startsWith(u8, path, home) and (path.len == home.len or path[home.len] == '/'))
            return std.mem.concat(gpa, u8, &.{ "~", path[home.len..] }) catch @constCast("");
        return gpa.dupe(u8, path) catch @constCast("");
    }

    /// The pictures in `dir` and, `depth` levels down, its folders. A KDE
    /// wallpaper package (a folder with contents/images) is one picture.
    fn scanDir(p: *Page, app: *App, dir: []const u8, depth: u32, source: usize) void {
        const io = app.store.io;
        var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            const full = std.fs.path.joinZ(gpa, &.{ dir, e.name }) catch continue;
            if (isImage(e.name)) {
                const stem = e.name[0 .. e.name.len - std.fs.path.extension(e.name).len];
                p.addEntry(stem, full, source);
                continue;
            }
            defer gpa.free(full);
            if (e.kind != .directory and e.kind != .sym_link) continue;
            if (packageImage(app, full)) |img| {
                p.addEntry(e.name, img, source);
            } else if (depth > 0) p.scanDir(app, full, depth - 1, source);
        }
    }

    /// Takes `path`; a picture listed already is not listed again.
    fn addEntry(p: *Page, name: []const u8, path: [:0]u8, source: usize) void {
        for (p.images.items) |e| if (std.mem.eql(u8, e.path, path)) {
            gpa.free(path);
            return;
        };
        const n = gpa.dupe(u8, name) catch {
            gpa.free(path);
            return;
        };
        p.images.append(gpa, .{ .name = n, .path = path, .source = source }) catch {
            gpa.free(n);
            gpa.free(path);
        };
    }

    /// The image a KDE wallpaper package shows on a desktop, if `dir` is
    /// one.
    fn packageImage(app: *App, dir: []const u8) ?[:0]u8 {
        const io = app.store.io;
        const images = std.fs.path.join(gpa, &.{ dir, "contents", "images" }) catch return null;
        defer gpa.free(images);
        var d = std.Io.Dir.cwd().openDir(io, images, .{ .iterate = true }) catch return null;
        defer d.close(io);
        var best: ?[:0]u8 = null;
        var best_score: f64 = std.math.inf(f64);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (!isImage(e.name)) continue;
            const score = packageScore(e.name) orelse std.math.floatMax(f64);
            if (best != null and score >= best_score) continue;
            const path = std.fs.path.joinZ(gpa, &.{ images, e.name }) catch continue;
            if (best) |b| gpa.free(b);
            best = path;
            best_score = score;
        }
        return best;
    }

    /// The pictures of the source shown.
    fn filter(p: *Page) void {
        p.shown.clearRetainingCapacity();
        for (p.images.items, 0..) |e, i| {
            if (p.source == 0 or e.source == p.source - 1) p.shown.append(gpa, i) catch {};
        }
        p.list.top = 0;
        p.selectListed();
    }

    /// Selects the listed picture the background shows, if any.
    fn selectListed(p: *Page) void {
        p.list.selected = null;
        if (p.spec.kind != .image) return;
        for (p.shown.items, 0..) |i, row| {
            const e = p.images.items[i];
            if (std.mem.eql(u8, e.path, p.spec.image)) {
                p.list.selected = row;
                p.reveal = true;
            }
        }
    }

    /// Adds `path` as a source and shows it.
    fn addFolder(p: *Page, app: *App, path: []const u8) void {
        const list = blk: {
            if (app.store.read(folders_domain, folders_key)) |v| {
                defer v.release();
                if (v.isArray()) break :blk v.deepCopy(gpa) catch return;
            }
            break :blk PropList.createArray(gpa) catch return;
        };
        defer list.release();
        const known = for (list.items()) |item| {
            if (std.mem.eql(u8, item.getString() orelse "", path)) break true;
        } else false;
        if (!known) {
            appendStr(list, gpa, path) catch return;
            app.store.writePlIn(folders_domain, folders_key, list) catch {
                p.status = "Could not save the folder.";
                return;
            };
        }
        p.scan(app);
        for (p.sources.items, 0..) |s, i| if (s.folder) |f| if (std.mem.eql(u8, f, path)) {
            p.source = i + 1;
        };
        p.filter();
        p.status = "";
    }

    fn removeFolder(p: *Page, app: *App, path: []const u8) void {
        const v = app.store.read(folders_domain, folders_key) orelse return;
        defer v.release();
        if (!v.isArray()) return;
        const list = v.deepCopy(gpa) catch return;
        defer list.release();
        var i: usize = list.count();
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, list.at(i).?.getString() orelse "", path)) list.delete(i);
        }
        app.store.writePlIn(folders_domain, folders_key, list) catch {
            p.status = "Could not save the folders.";
            return;
        };
        p.source = 0;
        p.scan(app);
    }

    /// Return in the field: a folder becomes a source, a picture the
    /// background.
    fn submitPath(p: *Page, app: *App) void {
        const typed = std.mem.trim(u8, p.path_field.text.items, " ");
        if (typed.len == 0) return;
        const full = (toolkit.gnustep_paths.expandPath(gpa, app.store.env, app.store.home(), typed) catch null) orelse gpa.dupe(u8, typed) catch return;
        defer gpa.free(full);
        const path = std.mem.trimEnd(u8, full, "/");
        if (std.Io.Dir.cwd().openDir(app.store.io, path, .{})) |d| {
            d.close(app.store.io);
            p.addFolder(app, path);
        } else |_| {
            if (!toolkit.tools.common.exists(gpa, path)) {
                p.status = "There is no picture or folder there.";
                return;
            }
            if (!isImage(path)) {
                p.status = "WayStep shows JPEG, PNG, XPM and PNM pictures.";
                return;
            }
            p.addPicture(app, path);
        }
        p.path_field.setText(gpa, "") catch {};
    }

    /// Makes `path` the background, adding its folder as a source when
    /// no source lists it, so it shows among the pictures.
    fn addPicture(p: *Page, app: *App, path: []const u8) void {
        if (!isImage(path)) {
            p.status = "WayStep shows JPEG, PNG, XPM and PNM pictures.";
            return;
        }
        const listed = for (p.images.items) |e| {
            if (std.mem.eql(u8, e.path, path)) break true;
        } else false;
        if (!listed) p.addFolder(app, std.fs.path.dirname(path) orelse "/");
        p.setImage(app, path);
        p.selectListed();
    }

    /// A worker has finished: a thumbnail is ready (the redraw shows it)
    /// or the file chooser has closed.
    pub fn wake(p: *Page, app: *App) void {
        if (p.renderer.take()) |done| {
            if (p.preview) |img| img.release();
            p.preview = done.image;
        }
        var r = p.chooser.take() orelse return;
        defer {
            for (r.paths.items) |path| gpa.free(path);
            r.paths.deinit(gpa);
        }
        if (r.err) |e| p.status = e;
        for (r.paths.items) |path| switch (p.chooser.mode) {
            .folder => p.addFolder(app, path),
            .pictures => p.addPicture(app, path),
        };
    }

    /// The preview: the texture as WayStep draws it on a 16:10 screen,
    /// rendered on the renderer's thread.
    fn render(p: *Page, app: *App) void {
        const tex = if (p.foreign) (p.current orelse return).retain() else p.spec.texture(gpa) catch return;
        defer tex.release();
        const paths = app.store.pixmapPath() catch gpa.dupe(u8, "") catch return;
        defer gpa.free(paths);
        // Twice the size shown, so it stays sharp at scale 2.
        if (!p.renderer.request(tex, paths, app.store.env, app.store.home(), preview_w * 2, preview_h * 2)) {
            if (p.preview) |img| img.release();
            p.preview = null;
        }
    }

    /// Writes the background, as waystep-setbg does.
    fn save(p: *Page, app: *App) void {
        p.foreign = false;
        p.render(app);
        const tex = p.spec.texture(gpa) catch return;
        defer tex.release();
        app.store.write("SmoothWorkspaceBack", if (p.spec.kind == .image) "YES" else "NO") catch {};
        app.store.writePl("WorkspaceBack", tex) catch {
            p.status = "Could not save the background.";
            return;
        };
        p.status = "";
    }

    fn setImage(p: *Page, app: *App, path: []const u8) void {
        const owned = gpa.dupe(u8, path) catch return;
        if (p.image_owned) |o| gpa.free(o);
        p.image_owned = owned;
        p.spec.image = owned;
        p.spec.kind = .image;
        p.save(app);
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        // The preview, in a monitor-like frame.
        const pr: Rect = .{ .x = area.x + 8, .y = area.y + 8, .w = preview_w, .h = preview_h };
        u.fill(.{ .x = pr.x - 8, .y = pr.y - 8, .w = pr.w + 16, .h = pr.h + 16 }, u.theme.palette.dark_gray);
        u.relief(.{ .x = pr.x - 8, .y = pr.y - 8, .w = pr.w + 16, .h = pr.h + 16 }, .raised);
        if (p.preview) |img| u.image(img, pr) else if (p.renderer.busy()) u.fill(pr, u.theme.palette.black) else {
            u.fill(pr, u.theme.palette.black);
            u.label(.{ .x = pr.x, .y = pr.y + @divTrunc(pr.h - u.theme.metrics.line_height, 2), .w = pr.w, .h = u.theme.metrics.line_height }, "Cannot show this background", .{ .alignment = .center, .color = u.theme.palette.white, .back = u.theme.palette.black });
        }
        u.relief(.{ .x = pr.x - 1, .y = pr.y - 1, .w = pr.w + 2, .h = pr.h + 2 }, .sunken);

        // Beside it, the kind of background and, for a picture, how it
        // is placed.
        const rx = pr.x + pr.w + 32;
        const rw = area.x + area.w - rx;
        const kinds = [_][]const u8{ "Colour", "Gradient", "Picture" };
        const pitch = u.theme.metrics.row_height + 4;
        for (kinds, 0..) |name, i| {
            const k: Kind = @fromBackingInt(@intCast(i));
            const r: Rect = .{ .x = rx, .y = area.y + @as(i32, @intCast(i)) * pitch, .w = @max(110, u.checkWidth(name)), .h = u.theme.metrics.row_height };
            if (u.radio(Id.of("bg-kind", i), r, name, !p.foreign and p.spec.kind == k)) {
                p.spec.kind = k;
                p.well = 0;
                if (k == .image) {
                    if (p.spec.image.len == 0 and p.images.items.len > 0) {
                        p.list.selected = 0;
                        p.setImage(app, p.images.items[0].path);
                    } else if (p.spec.image.len > 0) p.save(app);
                } else p.save(app);
            }
        }
        // The body starts below the preview, or below the placement
        // when a large font makes it taller.
        var y0 = pr.y + pr.h + 20;
        if (p.spec.kind == .image) y0 = @max(y0, try p.placement(app, .{ .x = rx, .y = area.y + 3 * pitch + 8, .w = rw, .h = 84 }) + 12);

        // A note at the foot, wrapped when a large font makes it long.
        const foreign_note = "The current background was set another way; choose one here to replace it.";
        var note_h = u.theme.metrics.small_height;
        if (p.foreign) note_h = @max(note_h, u.wrapHeight(u.theme.small, area.w, foreign_note));
        if (p.status.len > 0) note_h = @max(note_h, u.wrapHeight(u.theme.small, area.w, p.status));
        const body: Rect = .{ .x = area.x, .y = y0, .w = area.w, .h = area.y + area.h - y0 - note_h - 4 };
        switch (p.spec.kind) {
            .solid, .gradient => try p.colours(app, body),
            .image => try p.pictures(app, body),
        }
        const nr: Rect = .{ .x = area.x, .y = area.y + area.h - note_h, .w = area.w, .h = note_h };
        if (p.foreign) u.label(nr, foreign_note, .{ .font = u.theme.small, .wrap = true });
        if (p.status.len > 0) u.label(nr, p.status, .{ .font = u.theme.small, .wrap = true, .color = .{ .r = 0x90, .g = 0, .b = 0 } });
    }

    /// The colour wells and the palette.
    fn colours(p: *Page, app: *App, r: Rect) !void {
        const u = &app.ui;
        const wells: usize = if (p.spec.kind == .gradient) 2 else 1;
        const names = [_][]const u8{ if (wells == 2) "From" else "Colour", "To" };
        const sh = u.theme.metrics.small_height;
        for (0..wells) |i| {
            const wr: Rect = .{ .x = r.x + @as(i32, @intCast(i)) * 70, .y = r.y + sh + 2, .w = 54, .h = 36 };
            u.label(.{ .x = wr.x, .y = r.y, .w = @max(60, u.labelWidth(u.theme.small, names[i])), .h = sh }, names[i], .{ .font = u.theme.small });
            if (u.colorWell(Id.of("bg-well", i), wr, p.spec.colors[i], .{ .selected = wells == 2 and p.well == i })) p.well = i;
        }
        if (p.spec.kind == .gradient) {
            var dir: usize = @backingInt(p.spec.direction);
            const dy = r.y + sh + 2 + 36 + 10;
            u.label(.{ .x = r.x, .y = dy, .w = 130, .h = sh }, "Direction", .{ .font = u.theme.small });
            if (try u.popUp(Id.of("bg-dir", 0), .{ .x = r.x, .y = dy + sh + 2, .w = u.popUpWidth(&direction_names, 124), .h = u.theme.metrics.row_height }, &dir, .{ .items = &direction_names })) {
                p.spec.direction = @fromBackingInt(@intCast(dir));
                p.save(app);
            }
        }
        // The palette, 8 x 2 swatches, right of the wells and direction,
        // below its title.
        const px = r.x + @max(160, u.popUpWidth(&direction_names, 124) + 36);
        const sw = 34;
        const top = @max(18, u.theme.metrics.frame_top - 4);
        u.frameBox(.{ .x = px - 8, .y = r.y - 6, .w = 8 * (sw + 4) + 12, .h = 2 * (sw + 4) + top + 4 }, "Palette");
        for (palette, 0..) |col, i| {
            const sr: Rect = .{ .x = px + @as(i32, @intCast(i % 8)) * (sw + 4), .y = r.y - 6 + top + @as(i32, @intCast(i / 8)) * (sw + 4), .w = sw, .h = sw };
            if (u.colorWell(Id.of("bg-swatch", i), sr, col, .{ .selected = false })) {
                p.spec.colors[p.well] = col;
                p.save(app);
            }
        }
    }

    /// The placement and the fill colour around a picture. Returns the
    /// bottom of the note below them.
    fn placement(p: *Page, app: *App, r: Rect) !i32 {
        const u = &app.ui;
        const sh = u.theme.metrics.small_height;
        var pl: usize = @backingInt(p.spec.placement);
        const pw = u.popUpWidth(&placement_names, 140);
        u.label(.{ .x = r.x, .y = r.y, .w = pw, .h = sh }, "Placement", .{ .font = u.theme.small });
        if (try u.popUp(Id.of("bg-place", 0), .{ .x = r.x, .y = r.y + sh + 2, .w = pw, .h = u.theme.metrics.row_height }, &pl, .{ .items = &placement_names })) {
            p.spec.placement = @fromBackingInt(@intCast(pl));
            p.save(app);
        }
        // The fill colour beside the placement, else below it when a
        // large font leaves no room.
        const fill_w = @max(54, u.labelWidth(u.theme.small, "Fill colour"));
        var wx = r.x + @max(156, pw + 16);
        var wy = r.y;
        if (wx + fill_w > r.x + r.w) {
            wx = r.x;
            wy = r.y + sh + 2 + u.theme.metrics.row_height + 8;
        }
        u.label(.{ .x = wx, .y = wy, .w = fill_w, .h = sh }, "Fill colour", .{ .font = u.theme.small });
        if (u.colorWell(Id.of("bg-imgwell", 0), .{ .x = wx, .y = wy + sh + 2, .w = 54, .h = 36 }, p.spec.colors[0], .{ .selected = false })) {
            // Cycle through the palette.
            const cur = for (palette, 0..) |col, i| {
                if (std.meta.eql(col, p.spec.colors[0])) break i;
            } else palette.len - 1;
            p.spec.colors[0] = palette[(cur + 1) % palette.len];
            p.save(app);
        }
        const note = "The fill colour shows around a picture that does not cover the screen. Click it to change it.";
        const ny = wy + sh + 2 + 36 + 6;
        const nh = @max(28, u.wrapHeight(u.theme.small, r.w, note));
        u.label(.{ .x = r.x, .y = ny, .w = r.w, .h = nh }, note, .{ .font = u.theme.small, .wrap = true });
        return ny + nh;
    }

    const cell_w = 124;
    /// A cell's height: its thumbnail and a line of small print.
    fn cellH(u: *Ui) i32 {
        return thumb_h + 5 + u.theme.metrics.small_height;
    }
    const thumb_w = thumbs_mod.width / 2;
    const thumb_h = thumbs_mod.height / 2;

    /// The source menu, the buttons that add and remove sources, the
    /// pictures as thumbnails, and a field to type a path in.
    fn pictures(p: *Page, app: *App, r: Rect) !void {
        const u = &app.ui;
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(gpa);
        names.append(gpa, "All pictures") catch {};
        for (p.sources.items) |s| names.append(gpa, s.name) catch {};
        const fh = u.theme.metrics.field_height;
        if (try u.popUp(Id.of("bg-source", 0), .{ .x = r.x, .y = r.y, .w = 196, .h = fh }, &p.source, .{ .items = names.items })) p.filter();

        // The buttons at the right, as wide as the widest, on a row of
        // their own when a large font leaves no room beside the menu.
        const bw = @max(u.buttonWidth("Add Folder...", 112), @max(u.buttonWidth("Add Picture...", 112), u.buttonWidth("Remove Folder", 112)));
        const bx = r.x + r.w - 3 * bw - 12;
        const by = if (bx < r.x + 196 + 8) r.y + fh + 6 else r.y;
        const idle = !p.chooser.busy;
        if (u.button(Id.of("bg-add-folder", 0), .{ .x = bx, .y = by, .w = bw, .h = fh }, "Add Folder...", .{ .enabled = idle })) {
            p.status = "";
            _ = p.chooser.open(.folder);
        }
        if (u.button(Id.of("bg-add-picture", 0), .{ .x = bx + bw + 6, .y = by, .w = bw, .h = fh }, "Add Picture...", .{ .enabled = idle })) {
            p.status = "";
            _ = p.chooser.open(.pictures);
        }
        const folder = if (p.source > 0) p.sources.items[p.source - 1].folder else null;
        if (u.button(Id.of("bg-remove", 0), .{ .x = bx + 2 * (bw + 6), .y = by, .w = bw, .h = fh }, "Remove Folder", .{ .enabled = folder != null })) {
            const f = gpa.dupe(u8, folder.?) catch return;
            defer gpa.free(f);
            p.removeFolder(app, f);
        }

        const fy = r.y + r.h - fh - 2;
        const gy = by + fh + 8;
        const gr: Rect = .{ .x = r.x, .y = gy, .w = r.w, .h = fy - 6 - gy };
        const cell_h = cellH(u);
        if (p.reveal) {
            p.reveal = false;
            const g = ui.Context.gridShape(gr, p.shown.items.len, cell_w, cell_h);
            if (p.list.selected) |sel| {
                const row = sel / g.cols;
                if (row < p.list.top or row >= p.list.top + g.visible) p.list.top = row;
            }
        }
        const res = u.grid(Id.of("bg-grid", 0), gr, p.shown.items.len, &p.list, Ui.delegate(p, drawCell), .{ .cell_width = cell_w, .cell_height = cell_h });
        if (res.clicked) if (p.list.selected) |i| p.setImage(app, p.images.items[p.shown.items[i]].path);
        const empty = "No pictures here. Add a folder or a picture with the buttons above.";
        if (p.shown.items.len == 0)
            u.label(.{ .x = gr.x + 12, .y = gr.y + 12, .w = gr.w - 24, .h = @max(32, u.wrapHeight(u.theme.small, gr.w - 24, empty)) }, empty, .{ .font = u.theme.small, .wrap = true });

        const path_label = "Or type a path (Return):";
        const lw = @max(150, u.labelWidth(u.theme.small, path_label) + 8);
        u.label(.{ .x = r.x, .y = fy + @divTrunc(fh - u.theme.metrics.small_height, 2), .w = lw, .h = u.theme.metrics.small_height }, path_label, .{ .font = u.theme.small });
        if (try u.textField(Id.of("bg-path", 0), &p.path_field, .{ .x = r.x + lw, .y = fy, .w = r.w - lw, .h = fh }, .{}) == .submitted) p.submitPath(app);
    }

    /// A picture's thumbnail, or a placeholder until it is made, with its
    /// name below.
    fn drawCell(p: *Page, u: *Ui, row: Ui.Row) void {
        const i = row.index;
        const r = row.rect;
        const selected = row.selected;
        const e = p.images.items[p.shown.items[i]];
        const tr: Rect = .{ .x = r.x + @divTrunc(r.w - thumb_w, 2), .y = r.y + 4, .w = thumb_w, .h = thumb_h };
        if (p.thumbs.get(e.path)) |img| u.image(img, tr) else u.fill(tr, if (p.thumbs.failed(e.path)) u.theme.palette.black else u.theme.palette.dark_gray);
        u.relief(.{ .x = tr.x - 1, .y = tr.y - 1, .w = tr.w + 2, .h = tr.h + 2 }, .sunken);
        var buf: [256]u8 = undefined;
        const name = ui.fit(u.theme.small, e.name, r.w - 8, &buf);
        u.label(.{ .x = r.x + 4, .y = tr.y + tr.h + 3, .w = r.w - 8, .h = u.theme.metrics.small_height - 2 }, name, .{ .font = u.theme.small, .alignment = .center, .back = if (selected) u.theme.palette.selection else null });
    }
};

test "a wallpaper package shows its 16:9 image, the largest" {
    const names = [_][]const u8{ "1080x1920.png", "7680x2160.png", "1920x1080.png", "5120x2880.png", "3840x2400.png" };
    var best: usize = 0;
    for (names, 0..) |n, i| if (packageScore(n).? < packageScore(names[best]).?) {
        best = i;
    };
    try std.testing.expectEqualStrings("5120x2880.png", names[best]);
    try std.testing.expectEqual(@as(?f64, null), packageScore("screenshot.png"));
}

test "background textures round trip" {
    const testing = std.testing;
    toolkit.proplist.setCaseSensitive(false);
    const cases = [_]Spec{
        .{ .kind = .solid, .colors = .{ .{ .r = 0x12, .g = 0xab, .b = 0x09 }, palette[1] } },
        .{ .kind = .gradient, .direction = .horizontal, .colors = .{ palette[5], .{ .r = 0xfe, .g = 0, .b = 0x80 } } },
        .{ .kind = .image, .placement = .fit, .image = "/usr/share/back grounds/a.jpg", .colors = .{ palette[2], palette[0] } },
    };
    for (cases) |s| {
        const pl = try s.texture(testing.allocator);
        defer pl.release();
        // Through the text WayStep reads, as a file would carry it.
        const text = try pl.description(testing.allocator, false);
        defer testing.allocator.free(text);
        const back = try toolkit.proplist.parse(testing.allocator, text, null);
        defer back.release();
        const r = Spec.fromTexture(back).?;
        try testing.expectEqual(s.kind, r.kind);
        try testing.expectEqual(s.colors[0], r.colors[0]);
        if (s.kind == .gradient) {
            try testing.expectEqual(s.colors[1], r.colors[1]);
            try testing.expectEqual(s.direction, r.direction);
        }
        if (s.kind == .image) {
            try testing.expectEqualStrings(s.image, r.image);
            try testing.expectEqual(s.placement, r.placement);
        }
    }
    const t = try s0Text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("(fpixmap, \"/a b.png\", \"#505075\")", t);
}

fn s0Text(alloc: std.mem.Allocator) ![]u8 {
    const pl = try (Spec{ .kind = .image, .image = "/a b.png" }).texture(alloc);
    defer pl.release();
    return pl.description(alloc, false);
}
