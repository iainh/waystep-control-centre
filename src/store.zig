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
            .pkgdatadir = env.get("WAYSTEP_PKGDATADIR") orelse build_options.pkgdatadir,
            .pkgconfdir = env.get("WAYSTEP_PKGCONFDIR") orelse build_options.pkgconfdir,
        };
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

    /// Sets a WindowMaker key to `value`, property list text.
    pub fn write(s: *Store, key: []const u8, value: []const u8) !void {
        if (try s.withCtx(toolkit.tools.wdefaults.writeKey, .{ "WindowMaker", key, value }) != 0) return error.WriteFailed;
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
