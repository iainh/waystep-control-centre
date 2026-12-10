//! WayStep's settings: the WindowMaker domain read the way WayStep reads
//! it (the user's file over the global one), and written with the code of
//! WayStep's own configuration tools, so a change is exactly what
//! `waystep-wdwrite` or `waystep-setstyle` would write. A running WayStep
//! sees the file change and applies it.

const std = @import("std");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const proplist = toolkit.proplist;
const PropList = proplist.PropList;
const common = toolkit.tools.common;

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    pkgdatadir: []const u8,
    pkgconfdir: []const u8,
    /// What the last write printed when it failed, for the status line.
    message: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) Store {
        return .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .pkgdatadir = findDataDir(gpa, env),
            .pkgconfdir = findConfDir(gpa, env, findDataDir(gpa, env)),
        };
    }

    /// WayStep's data directory: $WAYSTEP_PKGDATADIR, the one this was
    /// built for when it exists, else the first $XDG_DATA_DIRS/waystep, as
    /// when WayStep is installed and this runs from its build tree.
    fn findDataDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) []const u8 {
        if (env.get("WAYSTEP_PKGDATADIR")) |d| return d;
        if (common.exists(gpa, build_options.pkgdatadir)) return build_options.pkgdatadir;
        var it = dataDirIterator(env);
        while (it.next()) |d| {
            const p = std.fs.path.join(gpa, &.{ d, "waystep" }) catch continue;
            if (common.exists(gpa, p)) return p;
            gpa.free(p);
        }
        return build_options.pkgdatadir;
    }

    /// WayStep's global defaults: $WAYSTEP_PKGCONFDIR, the one this was
    /// built for when it exists, else PREFIX/etc/waystep beside the data
    /// directory, else /etc/waystep (a /usr install).
    fn findConfDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, datadir: []const u8) []const u8 {
        if (env.get("WAYSTEP_PKGCONFDIR")) |d| return d;
        if (common.exists(gpa, build_options.pkgconfdir)) return build_options.pkgconfdir;
        const suffix = "/share/waystep";
        if (std.mem.endsWith(u8, datadir, suffix)) {
            const p = std.mem.concat(gpa, u8, &.{ datadir[0 .. datadir.len - suffix.len], "/etc/waystep" }) catch return build_options.pkgconfdir;
            if (common.exists(gpa, p)) return p;
            gpa.free(p);
        }
        if (common.exists(gpa, "/etc/waystep")) return "/etc/waystep";
        return build_options.pkgconfdir;
    }

    fn dataDirIterator(env: *const std.process.Environ.Map) std.mem.TokenIterator(u8, .scalar) {
        const list = env.get("XDG_DATA_DIRS") orelse "";
        return std.mem.tokenizeScalar(u8, if (list.len > 0) list else "/usr/local/share:/usr/share", ':');
    }

    /// `sub` of each $XDG_DATA_DIRS directory, such as /usr/share/wallpapers,
    /// where it exists. The caller frees each.
    pub fn systemDataDirs(s: *Store, gpa: std.mem.Allocator, sub: []const u8) std.ArrayList([]u8) {
        var out: std.ArrayList([]u8) = .empty;
        var it = dataDirIterator(s.env);
        while (it.next()) |d| {
            if (d[0] != '/') continue;
            const p = std.fs.path.join(gpa, &.{ d, sub }) catch continue;
            if (common.exists(gpa, p)) out.append(gpa, p) catch gpa.free(p) else gpa.free(p);
        }
        return out;
    }

    pub fn deinit(s: *Store) void {
        s.message.deinit(s.gpa);
    }

    pub fn home(s: *const Store) []const u8 {
        return toolkit.gnustep_paths.homeDir(s.env);
    }

    /// Runs `f(ctx)` with a tools context whose output goes to `message`.
    fn withCtx(s: *Store, comptime f: anytype, args: anytype) !u8 {
        var out: std.Io.Writer.Allocating = .init(s.gpa);
        defer out.deinit();
        var ctx: common.Ctx = .{
            .gpa = s.gpa,
            .io = s.io,
            .env = s.env,
            .prog = "waystep-control-centre",
            .out = &out.writer,
            .err = &out.writer,
            .pkgconfdir = s.pkgconfdir,
            .version = build_options.version,
        };
        const code = try @call(.auto, f, .{&ctx} ++ args);
        s.message.clearRetainingCapacity();
        try s.message.appendSlice(s.gpa, std.mem.trim(u8, out.written(), " \n"));
        return code;
    }

    /// The domain's value of `key`: the user's, else the global one.
    /// The caller releases it.
    pub fn read(s: *Store, domain: []const u8, key: []const u8) ?*PropList {
        const user = toolkit.xdg_paths.userDefaultsPath(s.gpa, s.env, s.home(), domain) catch return null;
        defer s.gpa.free(user);
        const global = toolkit.xdg_paths.globalDefaultsPath(s.gpa, s.env, s.pkgconfdir, domain) catch return null;
        defer s.gpa.free(global);
        for ([_][]const u8{ user, global }) |path| {
            const d = proplist.parseFile(s.gpa, s.io, .cwd(), path, null) catch continue;
            defer d.release();
            if (!d.isDictionary()) continue;
            if (d.getStr(key)) |v| return v.retain();
        }
        return null;
    }

    /// A whole domain as WayStep reads it: the user's file merged over
    /// the global one. The caller releases it.
    pub fn readDomain(s: *Store, domain: []const u8) ?*PropList {
        const user = toolkit.xdg_paths.userDefaultsPath(s.gpa, s.env, s.home(), domain) catch return null;
        defer s.gpa.free(user);
        const global = toolkit.xdg_paths.globalDefaultsPath(s.gpa, s.env, s.pkgconfdir, domain) catch return null;
        defer s.gpa.free(global);
        const g = proplist.parseFile(s.gpa, s.io, .cwd(), global, null) catch null;
        const u = proplist.parseFile(s.gpa, s.io, .cwd(), user, null) catch null;
        if (g) |gd| if (!gd.isDictionary()) {
            gd.release();
            return u;
        };
        if (u) |ud| {
            if (!ud.isDictionary()) {
                ud.release();
                return g;
            }
            const base = g orelse return ud;
            defer ud.release();
            base.merge(ud, true) catch {};
            return base;
        }
        return g;
    }

    /// The string value of a WindowMaker key, copied with `gpa`.
    pub fn readString(s: *Store, gpa: std.mem.Allocator, key: []const u8) ?[]u8 {
        const v = s.read("WindowMaker", key) orelse return null;
        defer v.release();
        return gpa.dupe(u8, v.getString() orelse return null) catch null;
    }

    /// A WindowMaker boolean as WayStep reads it (YES, Y, TRUE or 1 is
    /// on), else `default`.
    pub fn readBool(s: *Store, key: []const u8, default: bool) bool {
        const v = s.readString(s.gpa, key) orelse return default;
        defer s.gpa.free(v);
        if (v.len == 0) return default;
        return switch (std.ascii.toLower(v[0])) {
            'y', 't', '1' => true,
            'n', 'f', '0' => false,
            else => default,
        };
    }

    /// A WindowMaker integer, else `default`.
    pub fn readInt(s: *Store, key: []const u8, default: i32) i32 {
        const v = s.readString(s.gpa, key) orelse return default;
        defer s.gpa.free(v);
        return std.fmt.parseInt(i32, std.mem.trim(u8, v, " "), 0) catch default;
    }

    /// The index in `names` of a WindowMaker enumeration's value, compared
    /// as WayStep compares them, else `default`.
    pub fn readChoice(s: *Store, key: []const u8, names: []const []const u8, default: usize) usize {
        const v = s.readString(s.gpa, key) orelse return default;
        defer s.gpa.free(v);
        for (names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, v)) return i;
        return default;
    }

    /// Sets a WindowMaker boolean.
    pub fn writeBool(s: *Store, key: []const u8, on: bool) !void {
        try s.write(key, if (on) "YES" else "NO");
    }

    /// Sets a WindowMaker integer.
    pub fn writeInt(s: *Store, key: []const u8, n: i32) !void {
        var buf: [16]u8 = undefined;
        try s.write(key, std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable);
    }

    /// Sets a WindowMaker key to `value`, property list text.
    pub fn write(s: *Store, key: []const u8, value: []const u8) !void {
        return s.writeIn("WindowMaker", key, value);
    }

    /// Sets a key of `domain` to `value`, property list text.
    pub fn writeIn(s: *Store, domain: []const u8, key: []const u8, value: []const u8) !void {
        if (s.userHas(domain, key, value)) return;
        if (try s.withCtx(toolkit.tools.wdefaults.writeKey, .{ domain, key, value }) != 0) return error.WriteFailed;
    }

    /// Whether the user's own file sets `key` to `value` already, so
    /// writing it would only cost a sync to disk. Compared as writeKey
    /// writes: key and strings case-sensitively.
    fn userHas(s: *Store, domain: []const u8, key: []const u8, value: []const u8) bool {
        const path = toolkit.xdg_paths.userDefaultsPath(s.gpa, s.env, s.home(), domain) catch return false;
        defer s.gpa.free(path);
        const want = proplist.parse(s.gpa, value, null) catch return false;
        defer want.release();
        const d = proplist.parseFile(s.gpa, s.io, .cwd(), path, null) catch return false;
        defer d.release();
        const saved = common.setCaseSensitive(true);
        defer _ = common.setCaseSensitive(saved);
        if (!d.isDictionary()) return false;
        const have = d.getStr(key) orelse return false;
        return have.isEqual(want);
    }

    /// Sets a key of `domain` to a property list.
    pub fn writePlIn(s: *Store, domain: []const u8, key: []const u8, value: *const PropList) !void {
        const text = try value.description(s.gpa, false);
        defer s.gpa.free(text);
        try s.writeIn(domain, key, text);
    }

    /// Sets a WindowMaker key to a property list.
    pub fn writePl(s: *Store, key: []const u8, value: *const PropList) !void {
        const text = try value.description(s.gpa, false);
        defer s.gpa.free(text);
        try s.write(key, text);
    }

    /// Loads a style file or theme pack, as `waystep-setstyle PATH`, with
    /// --no-fonts when `keep_fonts`.
    pub fn setStyle(s: *Store, path: []const u8, keep_fonts: bool) !void {
        const args: []const []const u8 = if (keep_fonts) &.{ "--no-fonts", path } else &.{path};
        if (try s.withCtx(toolkit.tools.setstyle.run, .{args}) != 0) return error.WriteFailed;
    }

    /// PixmapPath as WayStep searches it. The caller frees it.
    pub fn pixmapPath(s: *Store) ![]u8 {
        const pp = s.read("WindowMaker", "PixmapPath");
        defer if (pp) |p| p.release();
        var out: std.Io.Writer.Discarding = .init(&.{});
        const ctx: common.Ctx = .{
            .gpa = s.gpa,
            .io = s.io,
            .env = s.env,
            .prog = "",
            .out = &out.writer,
            .err = &out.writer,
            .pkgconfdir = s.pkgconfdir,
            .version = "",
        };
        return common.pixmapSearchPath(&ctx, pp);
    }

    /// The full path of an image a texture names: absolute, or found on
    /// PixmapPath. The caller frees it.
    pub fn findImage(s: *Store, file: []const u8) ?[:0]u8 {
        const paths = s.pixmapPath() catch return null;
        defer s.gpa.free(paths);
        const found = (common.findFile(s.gpa, s.env, s.home(), paths, file) catch return null) orelse return null;
        defer s.gpa.free(found);
        return s.gpa.dupeSentinel(u8, found, 0) catch null;
    }

    /// The loader textures and backgrounds use: findImage, then the
    /// raster loader.
    pub fn imageLoader(s: *Store) toolkit.texture.ImageLoader {
        return .{ .ctx = s, .load = loadImage };
    }

    fn loadImage(ctx: ?*anyopaque, alloc: std.mem.Allocator, file: []const u8) ?*toolkit.raster.Image {
        const s: *Store = @ptrCast(@alignCast(ctx));
        const path = s.findImage(file) orelse return null;
        defer s.gpa.free(path);
        return toolkit.raster.loadImage(alloc, path, .{}) catch null;
    }

    /// The user's WayStep data directory, ~/.local/share/waystep.
    pub fn userDataDir(s: *Store, gpa: std.mem.Allocator) ![]u8 {
        return toolkit.xdg_paths.userDir(gpa, s.env, s.home(), .data);
    }

    /// The directories `sub` (such as "Themes") is looked for in: the
    /// user's first, then WayStep's installed data.
    pub fn dataDirs(s: *Store, gpa: std.mem.Allocator, sub: []const u8) ![2][]u8 {
        const user = try s.userDataDir(gpa);
        defer gpa.free(user);
        return .{
            try std.fs.path.join(gpa, &.{ user, sub }),
            try std.fs.path.join(gpa, &.{ s.pkgdatadir, sub }),
        };
    }
};
