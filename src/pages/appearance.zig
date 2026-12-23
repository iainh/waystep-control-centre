//! Appearance: WayStep's theme, as WPrefs' Themes panel and the
//! Appearance menu choose it: the theme packs and styles in the Themes
//! and Styles directories, with a preview WayStep's own theme code draws
//! (windows, a menu and an icon). Choosing one loads it as
//! `waystep-setstyle` does. Below it, the pointer's theme and size, the
//! icon theme GTK programs and WayStep's file manager use, where
//! WayStep's programs put their scroll arrows, and their accent colour.

const std = @import("std");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const font = toolkit.font;
const proplist = toolkit.proplist;
const PropList = proplist.PropList;
const theme_mod = toolkit.theme;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const Store = @import("toolkit").store.Store;
const apps = @import("apps.zig");

const gpa = std.heap.c_allocator;

const Entry = struct {
    name: []u8,
    path: []u8,
    /// A theme pack (NAME.themed): a directory with a `style` file and
    /// the images it uses.
    pack: bool,
};

/// The preview: images and text at places in it, drawn in order.
const Preview = struct {
    images: std.ArrayList(struct { img: *raster.Image, r: Rect }) = .empty,
    texts: std.ArrayList(struct { f: *font.WMFont, col: ui.Color, x: i32, y: i32, s: []u8 }) = .empty,

    fn deinit(p: *Preview) void {
        for (p.images.items) |i| i.img.release();
        for (p.texts.items) |t| {
            t.f.release();
            gpa.free(t.s);
        }
        p.images.deinit(gpa);
        p.texts.deinit(gpa);
    }

    fn add(p: *Preview, img: *raster.Image, r: Rect) void {
        p.images.append(gpa, .{ .img = img, .r = r }) catch img.release();
    }

    fn solid(p: *Preview, col: ui.Color, r: Rect) void {
        const img = raster.Image.create(gpa, @intCast(@max(r.w, 1)), @intCast(@max(r.h, 1)), false) catch return;
        raster.clearImage(img, raster.Color.rgb(col.r, col.g, col.b));
        p.add(img, r);
    }

    fn text(p: *Preview, f: *font.WMFont, col: ui.Color, x: i32, y: i32, s: []const u8) void {
        const d = gpa.dupe(u8, s) catch return;
        p.texts.append(gpa, .{ .f = f.retain(), .col = col, .x = x, .y = y, .s = d }) catch gpa.free(d);
    }
};

fn rgb(col: theme_mod.Color) ui.Color {
    const c8 = col.rgb8();
    return .{ .r = c8.red, .g = c8.green, .b = c8.blue };
}

/// Finds a pack's images in the pack first.
const PackLoader = struct {
    store: *Store,
    dir: ?[]const u8,

    fn load(ctx: ?*anyopaque, alloc: std.mem.Allocator, file: []const u8) ?*raster.Image {
        const l: *PackLoader = @ptrCast(@alignCast(ctx));
        if (l.dir) |d| if (file.len > 0 and file[0] != '/') {
            const path = std.fs.path.joinZ(gpa, &.{ d, file }) catch return null;
            defer gpa.free(path);
            if (raster.loadImage(alloc, path, .{})) |img| return img else |_| {}
        };
        const sl = l.store.imageLoader();
        return sl.load(sl.ctx, alloc, file);
    }
};

const font_keys = [_][]const u8{ "WindowTitleFont", "MenuTitleFont", "MenuTextFont", "IconTitleFont", "ClipTitleFont", "LargeDisplayFont" };

const cursor_sizes = [_]i32{ 0, 24, 32, 48, 64 };
const cursor_size_names = [_][]const u8{ "Default", "24", "32", "48", "64" };

fn ignoreWarning(_: []const u8) void {}

/// An icon theme: its directory's name, which settings name it by, and
/// the name it shows.
const IconTheme = struct { dir: []u8, name: []u8 };

/// GTK's settings files, which hold the icon theme and the font;
/// WayStep's file manager reads them in this order.
const gtk_settings = [_][]const u8{ "gtk-4.0", "gtk-3.0" };

/// The key of a "key=value" line, trimmed; null for other lines.
fn keyOf(line: []const u8) ?[]const u8 {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    return std.mem.trim(u8, line[0..eq], " \t\r");
}

/// The value of `key` in `group` of an ini file, such as an icon
/// theme's index.theme or GTK's settings.ini.
fn iniValue(data: []const u8, group: []const u8, key: []const u8) ?[]const u8 {
    var in_group = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            in_group = std.mem.eql(u8, std.mem.trim(u8, line, "[]"), group);
        } else if (in_group) if (keyOf(line)) |k| if (std.mem.eql(u8, k, key)) {
            return std.mem.trim(u8, line[std.mem.indexOfScalar(u8, line, '=').? + 1 ..], " \t\"");
        };
    }
    return null;
}

/// `data`, an ini file, with `key` in `group` set to `value`, or removed
/// when `value` is null. A new key goes first in its group; the rest of
/// the file is kept as it is.
fn setIniValue(alloc: std.mem.Allocator, data: []const u8, group: []const u8, key: []const u8, value: ?[]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var in_group = false;
    var found = false;
    var first = true;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len > 0 and t[0] == '[') {
            in_group = std.mem.eql(u8, std.mem.trim(u8, t, "[]"), group);
        } else if (in_group and t.len > 0 and t[0] != '#' and t[0] != ';') {
            if (keyOf(t)) |k| if (std.mem.eql(u8, k, key)) continue;
        }
        if (!first) try out.append(alloc, '\n');
        first = false;
        try out.appendSlice(alloc, line);
        if (in_group and !found) {
            found = true;
            if (value) |v| try out.print(alloc, "\n{s}={s}", .{ key, v });
        }
    }
    if (!found) if (value) |v| {
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(alloc, '\n');
        if (out.items.len > 0) try out.append(alloc, '\n');
        try out.print(alloc, "[{s}]\n{s}={s}\n", .{ group, key, v });
    };
    return out.toOwnedSlice(alloc);
}

/// The window settings WPrefs' Appearance and Menu panels set: the key,
/// its values as WayStep reads them, and their names here.
const Choice = struct { key: []const u8, label: []const u8, values: []const []const u8, names: []const []const u8, default: usize };
const window_choices = [_]Choice{
    .{ .key = "TitleJustify", .label = "Title alignment", .values = &.{ "Left", "Center", "Right" }, .names = &.{ "Left", "Centre", "Right" }, .default = 1 },
    .{ .key = "NewStyle", .label = "Title bar style", .values = &.{ "new", "old", "next" }, .names = &.{ "Modern", "Classic", "NeXT" }, .default = 0 },
    .{ .key = "MenuStyle", .label = "Menu style", .values = &.{ "normal", "singletexture", "flat" }, .names = &.{ "Separate entries", "Single texture", "Flat" }, .default = 0 },
};

/// The scroll arrows' places, in the order of `ui.ArrowPlacement`.
const arrow_names = [_][]const u8{ "At each end", "Together" };

pub const Page = struct {
    entries: std.ArrayList(Entry) = .empty,
    list: ui.Context.ListState = .{},
    keep_fonts: bool = false,
    preview: Preview = .{},
    status: []const u8 = "",
    cursor_themes: std.ArrayList([]u8) = .empty,
    cursor_theme: usize = 0,
    cursor_size: usize = 0,
    icon_themes: std.ArrayList(IconTheme) = .empty,
    /// The icon theme chosen: 0 for the default, else an index in
    /// `icon_themes` plus one.
    icon_theme: usize = 0,
    /// The value chosen of each of `window_choices`.
    window_style: [window_choices.len]usize = undefined,

    const preview_w = 300;
    const preview_h = 200;

    pub fn init(app: *App) Page {
        var p: Page = .{};
        p.scan(app, "Themes");
        p.scan(app, "Styles");
        std.mem.sort(Entry, p.entries.items, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return std.ascii.lessThanIgnoreCase(a.name, b.name);
            }
        }.lt);
        p.build(app, null);
        p.scanCursors(app);
        p.scanIcons(app);
        p.readWindow(app);
        return p;
    }

    /// Reads the window settings, which a theme may also set.
    fn readWindow(p: *Page, app: *App) void {
        for (window_choices, 0..) |ch, i| {
            p.window_style[i] = ch.default;
            const cur = app.store.readString(gpa, ch.key) orelse continue;
            defer gpa.free(cur);
            for (ch.values, 0..) |v, n| if (std.ascii.eqlIgnoreCase(v, cur)) {
                p.window_style[i] = n;
            };
        }
    }

    fn scan(p: *Page, app: *App, sub: []const u8) void {
        const dirs = app.store.dataDirs(gpa, sub) catch return;
        defer for (dirs) |d| gpa.free(d);
        for (dirs) |dir| {
            var d = std.Io.Dir.cwd().openDir(app.store.io, dir, .{ .iterate = true }) catch continue;
            defer d.close(app.store.io);
            var it = d.iterate();
            while (it.next(app.store.io) catch null) |e| {
                const ext = std.fs.path.extension(e.name);
                const pack = std.mem.eql(u8, ext, ".themed") and e.kind == .directory;
                if (!pack and !(std.mem.eql(u8, ext, ".style") and e.kind != .directory)) continue;
                const name = e.name[0 .. e.name.len - ext.len];
                // The user's copy hides an installed one of the same name.
                const dup = for (p.entries.items) |x| {
                    if (std.mem.eql(u8, x.name, name)) break true;
                } else false;
                if (dup) continue;
                const path = std.fs.path.join(gpa, &.{ dir, e.name }) catch continue;
                p.entries.append(gpa, .{ .name = gpa.dupe(u8, name) catch continue, .path = path, .pack = pack }) catch continue;
            }
        }
    }

    /// The directories icon and cursor themes are in, the user's first.
    fn iconRoots(app: *App) [4][]const u8 {
        const home = app.store.home();
        return .{
            std.fs.path.join(gpa, &.{ home, ".icons" }) catch "",
            std.fs.path.join(gpa, &.{ home, ".local/share/icons" }) catch "",
            "/usr/local/share/icons",
            "/usr/share/icons",
        };
    }

    /// The xcursor themes: icon theme directories with a cursors
    /// directory, where WayStep's cursor code looks for them.
    fn scanCursors(p: *Page, app: *App) void {
        for (iconRoots(app)) |root| {
            var d = std.Io.Dir.cwd().openDir(app.store.io, root, .{ .iterate = true }) catch continue;
            defer d.close(app.store.io);
            var it = d.iterate();
            while (it.next(app.store.io) catch null) |e| {
                if (e.kind != .directory and e.kind != .sym_link) continue;
                const sub = std.fs.path.join(gpa, &.{ e.name, "cursors" }) catch continue;
                defer gpa.free(sub);
                d.access(app.store.io, sub, .{}) catch continue;
                const dup = for (p.cursor_themes.items) |x| {
                    if (std.mem.eql(u8, x, e.name)) break true;
                } else false;
                if (!dup) p.cursor_themes.append(gpa, gpa.dupe(u8, e.name) catch continue) catch {};
            }
        }
        std.mem.sort([]u8, p.cursor_themes.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.ascii.lessThanIgnoreCase(a, b);
            }
        }.lt);
        if (app.store.readString(gpa, "CursorTheme")) |cur| {
            defer gpa.free(cur);
            for (p.cursor_themes.items, 0..) |t, i| if (std.mem.eql(u8, t, cur)) {
                p.cursor_theme = i + 1;
            };
        }
        if (app.store.readString(gpa, "CursorSize")) |cur| {
            defer gpa.free(cur);
            const n = std.fmt.parseInt(i32, cur, 10) catch 0;
            for (cursor_sizes, 0..) |s, i| if (s == n) {
                p.cursor_size = i;
            };
        }
    }

    /// The icon themes a theme chooser offers: those whose index.theme
    /// lists icon directories and is not hidden, which leaves out cursor
    /// themes and fallbacks such as hicolor. Adwaita marks itself hidden
    /// too, so GNOME's settings do not offer it, but it is a full theme
    /// and GTK's own, so it is offered. The one chosen is GTK's
    /// gtk-icon-theme-name, read as WayStep's file manager reads it.
    fn scanIcons(p: *Page, app: *App) void {
        const io = app.store.io;
        for (iconRoots(app)) |root| {
            var d = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
            defer d.close(io);
            var it = d.iterate();
            while (it.next(io) catch null) |e| {
                if (e.kind != .directory and e.kind != .sym_link) continue;
                const dup = for (p.icon_themes.items) |x| {
                    if (std.mem.eql(u8, x.dir, e.name)) break true;
                } else false;
                if (dup) continue;
                const index = std.fs.path.join(gpa, &.{ e.name, "index.theme" }) catch continue;
                defer gpa.free(index);
                const data = d.readFileAlloc(io, index, gpa, .limited(1 << 20)) catch continue;
                defer gpa.free(data);
                if (iniValue(data, "Icon Theme", "Directories") == null) continue;
                if (iniValue(data, "Icon Theme", "Hidden")) |h| if (std.ascii.eqlIgnoreCase(h, "true") and
                    !std.mem.eql(u8, e.name, "Adwaita")) continue;
                const name = iniValue(data, "Icon Theme", "Name") orelse e.name;
                const dir = gpa.dupe(u8, e.name) catch continue;
                p.icon_themes.append(gpa, .{ .dir = dir, .name = gpa.dupe(u8, name) catch dir }) catch {};
            }
        }
        std.mem.sort(IconTheme, p.icon_themes.items, {}, struct {
            fn lt(_: void, a: IconTheme, b: IconTheme) bool {
                return std.ascii.lessThanIgnoreCase(a.name, b.name);
            }
        }.lt);
        const cfg = configHome(app) catch return;
        defer gpa.free(cfg);
        for (gtk_settings) |sub| {
            const path = std.fs.path.join(gpa, &.{ cfg, sub, "settings.ini" }) catch continue;
            defer gpa.free(path);
            const data = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch continue;
            defer gpa.free(data);
            const cur = iniValue(data, "Settings", "gtk-icon-theme-name") orelse continue;
            for (p.icon_themes.items, 0..) |t, i| if (std.mem.eql(u8, t.dir, cur)) {
                p.icon_theme = i + 1;
            };
            return;
        }
    }

    /// The user's configuration directory.
    fn configHome(app: *App) ![]u8 {
        if (app.store.env.get("XDG_CONFIG_HOME")) |d| if (d.len > 0 and d[0] == '/') return gpa.dupe(u8, d);
        return std.fs.path.join(gpa, &.{ app.store.home(), ".config" });
    }

    /// Sets the icon theme chosen, or the default, in GTK's settings
    /// files and in GSettings, which GTK programs on Wayland read first
    /// and follow while they run.
    fn saveIconTheme(p: *Page, app: *App) void {
        const theme: ?[]const u8 = if (p.icon_theme == 0) null else p.icon_themes.items[p.icon_theme - 1].dir;
        setGtk(app, "gtk-icon-theme-name", "icon-theme", theme) catch {
            p.status = "Could not save the icon theme.";
        };
    }

    /// Sets one of GTK's settings, or its default when `value` is null:
    /// `ini_key` in GTK's settings files and `gsettings_key` of
    /// org.gnome.desktop.interface in GSettings.
    pub fn setGtk(app: *App, ini_key: []const u8, gsettings_key: []const u8, value: ?[]const u8) !void {
        const io = app.store.io;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const cfg = try configHome(app);
        defer gpa.free(cfg);
        for (gtk_settings) |sub| {
            const dir = try std.fs.path.join(sa, &.{ cfg, sub });
            const path = try std.fs.path.join(sa, &.{ dir, "settings.ini" });
            const old = std.Io.Dir.cwd().readFileAlloc(io, path, sa, .limited(1 << 20)) catch "";
            const new = try setIniValue(sa, old, "Settings", ini_key, value);
            if (std.mem.eql(u8, old, new)) continue;
            try apps.write(io, dir, path, new);
        }
        // Without GSettings (no gsettings program or no GNOME schemas),
        // GTK reads the files.
        const argv: []const []const u8 = if (value) |v|
            &.{ "gsettings", "set", "org.gnome.desktop.interface", gsettings_key, v }
        else
            &.{ "gsettings", "reset", "org.gnome.desktop.interface", gsettings_key };
        var child = std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return;
        _ = child.wait(io) catch {};
    }

    /// Builds the preview of `entry` loaded over the current settings, or
    /// of the current settings.
    fn build(p: *Page, app: *App, entry: ?*const Entry) void {
        p.preview.deinit();
        p.preview = .{};
        const dict = app.store.readDomain("WindowMaker") orelse (PropList.createDictionary(gpa) catch return);
        defer dict.release();
        var loader: PackLoader = .{ .store = &app.store, .dir = null };
        if (entry) |e| {
            const style_path = if (e.pack) std.fs.path.join(gpa, &.{ e.path, "style" }) catch return else gpa.dupe(u8, e.path) catch return;
            defer gpa.free(style_path);
            const style = proplist.parseFile(gpa, app.store.io, .cwd(), style_path, null) catch {
                p.status = "This theme cannot be read.";
                return;
            };
            defer style.release();
            if (!style.isDictionary()) return;
            if (p.keep_fonts) for (font_keys) |k| style.removeStr(k);
            dict.merge(style, true) catch return;
            if (e.pack) loader.dir = e.path;
        }
        var d = toolkit.defaults.Defaults.init(gpa, .{
            .screen_width = 1920,
            .screen_height = 1080,
            .pkgdatadir = app.store.pkgdatadir,
            .warn = ignoreWarning,
        }) catch return;
        defer d.deinit();
        d.readStatic(dict) catch return;
        _ = d.read(dict) catch return;
        var t = theme_mod.Theme.fromDefaults(gpa, &d, .{ .ctx = &loader, .load = PackLoader.load }) catch return;
        defer t.deinit();
        p.paintPreview(app, &t, dict, &loader);
    }

    fn openFont(app: *App, name: []const u8) *font.WMFont {
        return (app.lib.createFont(name) catch null) orelse app.ui.theme.fonts.normal.retain();
    }

    fn paintPreview(p: *Page, app: *App, t: *const theme_mod.Theme, dict: *PropList, loader: *PackLoader) void {
        const pv = &p.preview;
        const W = preview_w;
        const H = preview_h;
        // The desktop.
        if (dict.getStr("WorkspaceBack")) |back| {
            const head = [_]toolkit.wsback.Rect{.{ .x = 0, .y = 0, .width = W * 2, .height = H * 2 }};
            if (toolkit.wsback.render(gpa, back, .{ .width = W * 2, .height = H * 2, .heads = &head, .smooth = true, .loader = .{ .ctx = loader, .load = PackLoader.load } })) |img| pv.add(img, .{ .w = W, .h = H }) else pv.solid(.{ .r = 0x50, .g = 0x50, .b = 0x75 }, .{ .w = W, .h = H });
        } else pv.solid(.{ .r = 0x50, .g = 0x50, .b = 0x75 }, .{ .w = W, .h = H });

        const title_font = openFont(app, t.window_title_font);
        defer title_font.release();
        const th = t.titleHeight(@intCast(title_font.height));
        // An unfocused window behind, then the focused one.
        p.window(t, title_font, th, .{ .x = 14, .y = 12, .w = 170, .h = 84 }, 1, "Terminal");
        p.window(t, title_font, th, .{ .x = 112, .y = 52, .w = 174, .h = 94 }, 0, "Text Editor");

        // A menu.
        const mt_font = openFont(app, t.menu_title_font);
        defer mt_font.release();
        const mx_font = openFont(app, t.menu_text_font);
        defer mx_font.release();
        const items = [_][]const u8{ "Terminal", "Workspaces", "Exit" };
        var mw: i32 = ui.textWidth(mt_font, "Applications") + 12;
        for (items) |name| mw = @max(mw, ui.textWidth(mx_font, name) + 12);
        const mth: i32 = @as(i32, @intCast(mt_font.height)) + 6;
        const eh: i32 = @as(i32, @intCast(mx_font.height)) + 6;
        const mx = 12;
        const my = H - 12 - mth - 3 * eh;
        pv.solid(.gray(0), .{ .x = mx - 1, .y = my - 1, .w = mw + 2, .h = mth + 3 * eh + 2 });
        if (t.menu_title_texture.render(gpa, @intCast(mw), @intCast(mth), .raised)) |img| pv.add(img, .{ .x = mx, .y = my, .w = mw, .h = mth }) else |_| {}
        pv.text(mt_font, rgb(t.menu_title_color), mx + 5, my + 3, "Applications");
        for (items, 0..) |name, i| {
            const ey = my + mth + @as(i32, @intCast(i)) * eh;
            const er: Rect = .{ .x = mx, .y = ey, .w = mw, .h = eh };
            if (i == 1) {
                pv.solid(rgb(t.highlight_color), er);
                pv.text(mx_font, rgb(t.highlight_text_color), mx + 5, ey + 3, name);
            } else {
                if (t.menu_text_texture.render(gpa, @intCast(mw), @intCast(eh), .menu_entry)) |img| pv.add(img, er) else |_| {}
                pv.text(mx_font, rgb(t.menu_text_color), mx + 5, ey + 3, name);
            }
        }

        // An application icon on its tile.
        if (t.renderIconTile()) |img| pv.add(img, .{ .x = W - 58, .y = H - 54, .w = 48, .h = 48 }) else |_| {}
        if (raster.loadXpm(gpa, @embedFile("../icons/appearance.xpm"))) |icon| {
            pv.add(icon, .{ .x = W - 50, .y = H - 46, .w = 32, .h = 32 });
        } else |_| {}
    }

    fn window(p: *Page, t: *const theme_mod.Theme, title_font: *font.WMFont, th: i32, r: Rect, state: usize, title: []const u8) void {
        const pv = &p.preview;
        const resize = 7;
        pv.solid(rgb(if (state == 0) t.frame_focused_border_color else t.frame_border_color), .{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 });
        if (t.title_textures[state].render(gpa, @intCast(r.w), @intCast(th), .raised)) |img| pv.add(img, .{ .x = r.x, .y = r.y, .w = r.w, .h = th }) else |_| {}
        pv.solid(.gray(0), .{ .x = r.x, .y = r.y + th, .w = r.w, .h = 1 });
        pv.solid(.{ .r = 0xf4, .g = 0xf4, .b = 0xf0 }, .{ .x = r.x, .y = r.y + th + 1, .w = r.w, .h = r.h - th - resize - 2 });
        pv.solid(.gray(0), .{ .x = r.x, .y = r.y + r.h - resize - 1, .w = r.w, .h = 1 });
        if (t.resizebar_texture.render(gpa, @intCast(r.w), resize, .raised)) |img| pv.add(img, .{ .x = r.x, .y = r.y + r.h - resize, .w = r.w, .h = resize }) else |_| {}
        const tw = ui.textWidth(title_font, title);
        const tx = switch (t.justify) {
            .left => r.x + 6,
            .right => r.x + r.w - tw - 6,
            .center => r.x + @divTrunc(r.w - tw, 2),
        };
        pv.text(title_font, rgb(t.title_colors[state]), tx, r.y + @divTrunc(th - @as(i32, @intCast(title_font.height)), 2), title);
    }

    fn apply(p: *Page, app: *App, e: *const Entry) void {
        app.store.setStyle(e.path, p.keep_fonts) catch {
            p.status = "Could not load this theme.";
            return;
        };
        p.readWindow(app);
        p.status = "";
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        const line = u.theme.metrics.line_height;
        var l = try u.layout(area, .{ .spacing = .wide });

        // The themes beside the preview, its caption and what changing
        // theme keeps; the list takes the room the page has left.
        const top = try l.row(l.root, .{ .spacing = .wide, .expand = true });
        const theme_list = try l.list(top, 10, .{ .expand = true });
        const side = try l.column(top, .{});
        // The preview inside its black border.
        const preview = try l.leaf(side, .fixed(preview_w + 2), .fixed(preview_h + 2), .{ .@"align" = .start });
        const caption = if (p.list.selected) |i| p.entries.items[i].name else "Current look";
        const caption_label = try l.label(side, caption, .bold, .{ .min_width = 0 });
        _ = try l.space(side, 0);
        const keep = "Keep my fonts when changing theme";
        const keep_check = try l.wrapCheckBox(side, keep, .{});
        const status = if (p.status.len > 0) try l.label(side, p.status, .small, .{ .min_width = 0 }) else null;

        // The windows and the pointer, side by side; the icons below.
        const halves = try l.grid(l.root, 2, .{ .homogeneous = true, .spacing = .wide });
        const windows = try l.group(halves, .{});
        const win_form = try l.form(windows, .{});
        var win_rows: [window_choices.len]ui.Layout.FormRow = undefined;
        var win_pops: [window_choices.len]ui.Layout.Handle = undefined;
        for (window_choices, 0..) |ch, i| {
            win_rows[i] = try l.formRow(win_form, ch.label);
            win_pops[i] = try l.popUp(win_rows[i].row, ch.names, .{ .expand = true });
        }

        var cursor_names: std.ArrayList([]const u8) = .empty;
        try cursor_names.append(l.gpa, "Default");
        for (p.cursor_themes.items) |t| try cursor_names.append(l.gpa, t);
        const pointer = try l.group(halves, .{});
        const ptr_form = try l.form(pointer, .{});
        const ptr_theme = try l.formRow(ptr_form, "Theme");
        const ptr_theme_pop = try l.popUp(ptr_theme.row, cursor_names.items, .{ .expand = true, .min_width = 6 * line });
        const ptr_size = try l.formRow(ptr_form, "Size");
        const ptr_size_pop = try l.popUp(ptr_size.row, &cursor_size_names, .{ .min_width = 100 });
        const ptr_note = "Programs already running keep the pointer they loaded.";
        const ptr_note_label = try l.wrapLabel(pointer, ptr_note, .small, .{});

        // The icons and the scroll bars, side by side.
        const lower = try l.grid(l.root, 2, .{ .homogeneous = true, .spacing = .wide });
        var icon_names: std.ArrayList([]const u8) = .empty;
        try icon_names.append(l.gpa, "Default");
        for (p.icon_themes.items) |t| try icon_names.append(l.gpa, t.name);
        const icons = try l.group(lower, .{});
        const icon_form = try l.form(icons, .{});
        const icon_theme = try l.formRow(icon_form, "Theme");
        const icon_pop = try l.popUp(icon_theme.row, icon_names.items, .{ .expand = true, .min_width = 6 * line, .max_width = 12 * line });
        const icon_note = "Used by the file manager and GTK programs. Some programs show the new icons only when next started.";
        const icon_note_label = try l.wrapLabel(icons, icon_note, .small, .{});

        const scrolls = try l.group(lower, .{});
        const scroll_form = try l.form(scrolls, .{});
        const arrows = try l.formRow(scroll_form, "Arrows");
        const arrows_pop = try l.popUp(arrows.row, &arrow_names, .{ .expand = true });
        const arrows_note = "Together puts both arrows at the bottom, or at the left of a horizontal scroll bar. Programs already running keep theirs until next started.";
        const arrows_note_label = try l.wrapLabel(scrolls, arrows_note, .small, .{});

        // A swatch for each accent, as macOS's General settings show them.
        const current_accent: ui.Palette.Accent = for (0..ui.Palette.Accent.names.len) |i| {
            const a: ui.Palette.Accent = @enumFromInt(i);
            if (std.meta.eql(ui.Palette.withAccent(a), u.theme.palette)) break a;
        } else .blue;
        const accents = try l.group(l.root, .{});
        const accent_row = try l.row(accents, .{});
        var swatches: [ui.Palette.Accent.names.len]ui.Layout.Handle = undefined;
        for (&swatches) |*sw| sw.* = try l.leaf(accent_row, .fixed(32), .fixed(24), .{});
        const accent_note = "Selections, focus rings, sliders and chosen options in WayStep and its programs. Programs already running change when next started.";
        const accent_note_label = try l.wrapLabel(accents, accent_note, .small, .{});
        l.solve();

        // Painted and handled.
        // Whole rows only: the room left rarely holds an exact number.
        var list_r = l.rect(theme_list);
        list_r.h -= @mod(list_r.h - 4, u.theme.metrics.row_height);
        const res = u.list(Id.of("theme-list", 0), list_r, p.entries.items.len, &p.list, Ui.delegate(p, drawRow), .{});
        if (res.clicked) if (p.list.selected) |i| {
            p.status = "";
            p.build(app, &p.entries.items[i]);
            p.apply(app, &p.entries.items[i]);
        };
        const border = l.rect(preview);
        u.fill(border, u.theme.palette.black);
        const pr: Rect = .{ .x = border.x + 1, .y = border.y + 1, .w = preview_w, .h = preview_h };
        if (u.painting()) {
            for (p.preview.images.items) |im| u.image(im.img, .{ .x = pr.x + im.r.x, .y = pr.y + im.r.y, .w = im.r.w, .h = im.r.h });
            for (p.preview.texts.items) |tx| u.text(tx.f, pr.x + tx.x, pr.y + tx.y, tx.col, tx.s);
        }
        u.label(l.rect(caption_label), caption, .{ .font = u.theme.fonts.bold, .alignment = .center });
        if (u.checkBox(Id.of("theme-fonts", 0), l.rect(keep_check), keep, &p.keep_fonts)) {
            if (p.list.selected) |i| p.build(app, &p.entries.items[i]);
        }
        if (status) |h| u.label(l.rect(h), p.status, .{ .font = u.theme.small, .color = .{ .r = 0x90, .g = 0, .b = 0 } });

        u.frameBox(l.rect(windows), "Windows");
        for (window_choices, 0..) |ch, i| {
            u.label(l.rect(win_rows[i].label), ch.label, .{});
            if (try u.popUp(Id.of("window-style", i), l.rect(win_pops[i]), &p.window_style[i], .{ .items = ch.names })) {
                app.store.write(ch.key, ch.values[p.window_style[i]]) catch {
                    p.status = "Could not save the window style.";
                };
                p.build(app, null);
            }
        }

        u.frameBox(l.rect(pointer), "Pointer");
        u.label(l.rect(ptr_theme.label), "Theme", .{});
        if (try u.popUp(Id.of("cursor-theme", 0), l.rect(ptr_theme_pop), &p.cursor_theme, .{ .items = cursor_names.items })) {
            const v = if (p.cursor_theme == 0) "\"\"" else std.fmt.allocPrint(gpa, "\"{s}\"", .{p.cursor_themes.items[p.cursor_theme - 1]}) catch return;
            defer if (p.cursor_theme != 0) gpa.free(v);
            app.store.write("CursorTheme", v) catch {
                p.status = "Could not save the pointer theme.";
            };
        }
        u.label(l.rect(ptr_size.label), "Size", .{});
        if (try u.popUp(Id.of("cursor-size", 0), l.rect(ptr_size_pop), &p.cursor_size, .{ .items = &cursor_size_names })) {
            var buf: [16]u8 = undefined;
            app.store.write("CursorSize", std.fmt.bufPrint(&buf, "{d}", .{cursor_sizes[p.cursor_size]}) catch "0") catch {
                p.status = "Could not save the pointer size.";
            };
        }
        u.label(l.rect(ptr_note_label), ptr_note, .{ .font = u.theme.small, .wrap = true });

        u.frameBox(l.rect(icons), "Icons");
        u.label(l.rect(icon_theme.label), "Theme", .{});
        if (try u.popUp(Id.of("icon-theme", 0), l.rect(icon_pop), &p.icon_theme, .{ .items = icon_names.items })) {
            p.status = "";
            p.saveIconTheme(app);
        }
        u.label(l.rect(icon_note_label), icon_note, .{ .font = u.theme.small, .wrap = true });

        u.frameBox(l.rect(scrolls), "Scroll bars");
        u.label(l.rect(arrows.label), "Arrows", .{});
        var placement: usize = @intFromEnum(ui.scroller_arrows.*);
        if (try u.popUp(Id.of("scroll-arrows", 0), l.rect(arrows_pop), &placement, .{ .items = &arrow_names })) {
            const a: ui.ArrowPlacement = @enumFromInt(placement);
            // This program's scroll bars change at once.
            ui.scroller_arrows.* = a;
            app.store.writeIn("Global", ui.ArrowPlacement.key, a.name()) catch {
                p.status = "Could not save where the scroll arrows go.";
            };
        }
        u.label(l.rect(arrows_note_label), arrows_note, .{ .font = u.theme.small, .wrap = true });

        u.frameBox(l.rect(accents), "Accent colour");
        for (swatches, 0..) |sw, i| {
            const a: ui.Palette.Accent = @enumFromInt(i);
            if (u.colorWell(Id.of("accent", i), l.rect(sw), ui.Palette.withAccent(a).accent_bottom, .{ .selected = a == current_accent })) {
                app.store.writeIn("Global", ui.Palette.Accent.key, a.name()) catch {
                    p.status = "Could not save the accent colour.";
                };
                // This window takes it at once.
                app.setAccent(a);
            }
        }
        u.label(l.rect(accent_note_label), accent_note, .{ .font = u.theme.small, .wrap = true });
    }

    fn drawRow(p: *Page, u: *Ui, row: Ui.Row) void {
        const i = row.index;
        const r = row.rect;
        const e = p.entries.items[i];
        const fh: i32 = @intCast(u.theme.fonts.normal.height);
        u.text(u.theme.fonts.normal, r.x + 4, r.y + @divTrunc(r.h - fh, 2), u.theme.palette.black, e.name);
        if (e.pack) {
            const w = ui.textWidth(u.theme.small, "theme");
            u.text(u.theme.small, r.x + r.w - w - 6, r.y + @divTrunc(r.h - @as(i32, @intCast(u.theme.small.height)), 2), u.theme.palette.secondary, "theme");
        }
    }
};

test "setting the icon theme keeps the rest of settings.ini" {
    const t = std.testing;
    const a = t.allocator;
    const before =
        \\[Other]
        \\gtk-icon-theme-name=other
        \\
        \\[Settings]
        \\gtk-theme-name=Breeze
        \\gtk-icon-theme-name = breeze
        \\gtk-font-name=Noto Sans,  10
        \\
    ;
    const after = try setIniValue(a, before, "Settings", "gtk-icon-theme-name", "Papirus");
    defer a.free(after);
    try t.expectEqualStrings(
        \\[Other]
        \\gtk-icon-theme-name=other
        \\
        \\[Settings]
        \\gtk-icon-theme-name=Papirus
        \\gtk-theme-name=Breeze
        \\gtk-font-name=Noto Sans,  10
        \\
    , after);
    try t.expectEqualStrings("Papirus", iniValue(after, "Settings", "gtk-icon-theme-name").?);
    // The default: the key goes, the group stays.
    const cleared = try setIniValue(a, after, "Settings", "gtk-icon-theme-name", null);
    defer a.free(cleared);
    try t.expect(iniValue(cleared, "Settings", "gtk-icon-theme-name") == null);
    try t.expectEqualStrings("other", iniValue(cleared, "Other", "gtk-icon-theme-name").?);
    // A file that does not exist yet.
    const fresh = try setIniValue(a, "", "Settings", "gtk-icon-theme-name", "breeze");
    defer a.free(fresh);
    try t.expectEqualStrings("[Settings]\ngtk-icon-theme-name=breeze\n", fresh);
}
