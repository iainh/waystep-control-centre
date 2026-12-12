//! Fonts: the fonts programs and WayStep draw with, as WPrefs' Font
//! Configuration panel sets them: choose applications' font or one of
//! WayStep's, then its family, style and size, with a sample drawn in it.
//! A change applies at once. WayStep's fonts are written as fontconfig
//! names such as "Sans:bold:pixelsize=12"; applications' font is WINGs'
//! SystemFont, BoldSystemFont and DefaultFontSize, and GTK's font.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const font = toolkit.font;
const PropList = toolkit.proplist.PropList;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const appearance = @import("appearance.zig");

const gpa = std.heap.c_allocator;

/// One of the fonts, with its default and the text shown in it. The
/// applications' font (`apps`) is GTK's, a Pango name sized in points,
/// and this window is drawn in it too.
const Role = struct { key: []const u8, label: []const u8, default: []const u8, sample: []const u8, apps: bool = false };

const roles = [_]Role{
    .{ .key = "gtk-font-name", .label = "Applications", .default = "Sans 10", .sample = "Open, Save As, Cancel", .apps = true },
    .{ .key = "WindowTitleFont", .label = "Window titles", .default = "Sans:bold:pixelsize=12", .sample = "Text Editor - notes.txt" },
    .{ .key = "MenuTitleFont", .label = "Menu titles", .default = "Sans:bold:pixelsize=12", .sample = "Applications" },
    .{ .key = "MenuTextFont", .label = "Menu items", .default = "Sans:pixelsize=12", .sample = "Terminal    Workspaces    Exit" },
    .{ .key = "IconTitleFont", .label = "Icon titles", .default = "Sans:pixelsize=9", .sample = "Terminal" },
    .{ .key = "ClipTitleFont", .label = "Clip title", .default = "Sans:bold:pixelsize=10", .sample = "Workspace 1" },
    .{ .key = "LargeDisplayFont", .label = "Large display", .default = "Sans:pixelsize=24", .sample = "640 x 480" },
};

/// The sizes offered, in pixels, as WayStep sizes fonts.
const sizes = [_]u32{ 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 28, 32, 36, 48 };
const size_names = blk: {
    var names: [sizes.len][]const u8 = undefined;
    for (sizes, 0..) |s, i| names[i] = std.fmt.comptimePrint("{d}", .{s});
    break :blk names;
};

/// A font as the page edits it.
pub const Spec = struct {
    family: []u8,
    bold: bool = false,
    italic: bool = false,
    /// In pixels, or in points when `points` is set.
    size: u32 = 12,
    /// Sized in points at 96 dpi, as GTK sizes fonts.
    points: bool = false,

    pub fn deinit(s: Spec, alloc: std.mem.Allocator) void {
        alloc.free(s.family);
    }

    /// The size in pixels.
    fn pixels(s: Spec) u32 {
        if (!s.points) return s.size;
        return @intFromFloat(@max(1, @round(@as(f64, @floatFromInt(s.size)) * 96 / 72)));
    }

    /// A Pango name read as GTK reads it, sized in whole points.
    pub fn fromPango(alloc: std.mem.Allocator, text: []const u8) ?Spec {
        const f = toolkit.gtk_settings.parsePango(text) orelse return null;
        const pt = f.points orelse 10;
        return .{
            .family = alloc.dupe(u8, f.family) catch return null,
            .bold = f.bold,
            .italic = f.italic,
            .size = @intFromFloat(@max(1, @round(pt))),
            .points = true,
        };
    }

    /// The Pango name GTK takes. The caller frees it.
    pub fn pangoName(s: Spec, alloc: std.mem.Allocator) ![:0]u8 {
        return std.fmt.allocPrintSentinel(alloc, "{s}{s}{s} {d}", .{ s.family, if (s.bold) " Bold" else "", if (s.italic) " Italic" else "", s.size }, 0);
    }

    /// The page's reading of a fontconfig name: its family, whether it is
    /// bold or slanted, and its size in pixels (a size in points is taken
    /// at 96 dpi). Null for a name fontconfig cannot read, such as an
    /// XLFD.
    pub fn parse(alloc: std.mem.Allocator, text: []const u8) ?Spec {
        if (text.len > 0 and text[0] == '-') return null;
        const z = alloc.dupeSentinel(u8, text, 0) catch return null;
        defer alloc.free(z);
        const pat = c.FcNameParse(z.ptr) orelse return null;
        defer c.FcPatternDestroy(pat);
        var fam: [*c]c.FcChar8 = null;
        const family: []const u8 = if (c.FcPatternGetString(pat, c.FC_FAMILY, 0, &fam) == c.FcResultMatch) std.mem.span(@as([*:0]const u8, @ptrCast(fam))) else "Sans";
        var s: Spec = .{ .family = alloc.dupe(u8, family) catch return null };
        var weight: c_int = 0;
        if (c.FcPatternGetInteger(pat, c.FC_WEIGHT, 0, &weight) == c.FcResultMatch) s.bold = weight >= c.FC_WEIGHT_DEMIBOLD;
        var slant: c_int = 0;
        if (c.FcPatternGetInteger(pat, c.FC_SLANT, 0, &slant) == c.FcResultMatch) s.italic = slant != c.FC_SLANT_ROMAN;
        var size: f64 = 0;
        if (c.FcPatternGetDouble(pat, c.FC_PIXEL_SIZE, 0, &size) == c.FcResultMatch) {
            s.size = @intFromFloat(@max(1, @round(size)));
        } else if (c.FcPatternGetDouble(pat, c.FC_SIZE, 0, &size) == c.FcResultMatch) {
            s.size = @intFromFloat(@max(1, @round(size * 96 / 72)));
        }
        return s;
    }

    /// The fontconfig name, with the family's special characters escaped.
    /// The caller frees it.
    pub fn name(s: Spec, alloc: std.mem.Allocator) ![:0]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        for (s.family) |ch| {
            if (ch == '\\' or ch == '-' or ch == ':' or ch == ',') try out.append(alloc, '\\');
            try out.append(alloc, ch);
        }
        if (s.bold) try out.appendSlice(alloc, ":bold");
        if (s.italic) try out.appendSlice(alloc, ":italic");
        try out.print(alloc, ":pixelsize={d}", .{s.pixels()});
        return out.toOwnedSliceSentinel(alloc, 0);
    }
};

/// The installed font families, sorted, after fontconfig's generic ones.
fn listFamilies(out: *std.ArrayList([:0]u8)) void {
    for ([_][]const u8{ "Sans", "Serif", "Monospace" }) |g| out.append(gpa, gpa.dupeSentinel(u8, g, 0) catch continue) catch {};
    const generic = out.items.len;
    const pat = c.FcPatternCreate() orelse return;
    defer c.FcPatternDestroy(pat);
    const os = c.FcObjectSetCreate() orelse return;
    defer c.FcObjectSetDestroy(os);
    _ = c.FcObjectSetAdd(os, c.FC_FAMILY);
    const set = c.FcFontList(null, pat, os) orelse return;
    defer c.FcFontSetDestroy(set);
    for (0..@intCast(set.*.nfont)) |i| {
        var fam: [*c]c.FcChar8 = null;
        if (c.FcPatternGetString(set.*.fonts[i], c.FC_FAMILY, 0, &fam) != c.FcResultMatch) continue;
        const f = std.mem.span(@as([*:0]const u8, @ptrCast(fam)));
        const dup = for (out.items) |x| {
            if (std.mem.eql(u8, x, f)) break true;
        } else false;
        if (!dup) out.append(gpa, gpa.dupeSentinel(u8, f, 0) catch continue) catch {};
    }
    std.mem.sort([:0]u8, out.items[generic..], {}, struct {
        fn lt(_: void, a: [:0]u8, b: [:0]u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.lt);
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    for (0..hay.len - needle.len + 1) |i| if (std.ascii.eqlIgnoreCase(hay[i..][0..needle.len], needle)) return true;
    return false;
}

pub const Page = struct {
    role_list: ui.Context.ListState = .{ .selected = 0 },
    families: std.ArrayList([:0]u8) = .empty,
    /// The indexes in `families` that match the search.
    shown: std.ArrayList(usize) = .empty,
    family_list: ui.Context.ListState = .{},
    search: ui.TextField,
    spec: Spec = .{ .family = &.{} },
    /// The current font isn't a fontconfig name, so it is shown but
    /// left alone until something is chosen.
    foreign: bool = false,
    sample: ?*font.WMFont = null,
    status: []const u8 = "",

    pub fn init(app: *App) Page {
        var p: Page = .{ .search = ui.TextField.init(app.ui.theme.fonts.normal, .{ .h = 22 }) };
        listFamilies(&p.families);
        p.select(app);
        return p;
    }

    fn role(p: *const Page) Role {
        return roles[p.role_list.selected orelse 0];
    }

    /// Reads the font of the role selected.
    pub fn select(p: *Page, app: *App) void {
        const r = p.role();
        if (r.apps) {
            p.foreign = false;
            const s = readApps(app) orelse Spec.fromPango(gpa, r.default).?;
            p.spec.deinit(gpa);
            p.spec = s;
            p.openSample(app, null);
            p.filter();
            return;
        }
        const v = app.store.read("WindowMaker", r.key);
        defer if (v) |x| x.release();
        const current = if (v) |x| x.getString() orelse r.default else r.default;
        p.foreign = false;
        const s = Spec.parse(gpa, current) orelse blk: {
            p.foreign = true;
            break :blk Spec.parse(gpa, r.default).?;
        };
        p.spec.deinit(gpa);
        p.spec = s;
        p.openSample(app, if (p.foreign) current else null);
        p.filter();
    }

    /// The families matching the search, with the font's family selected.
    fn filter(p: *Page) void {
        p.shown.clearRetainingCapacity();
        const q = std.mem.trim(u8, p.search.text.items, " ");
        for (p.families.items, 0..) |f, i| if (q.len == 0 or containsIgnoreCase(f, q)) p.shown.append(gpa, i) catch {};
        p.family_list.selected = null;
        p.family_list.top = 0;
        for (p.shown.items, 0..) |i, row| if (std.ascii.eqlIgnoreCase(p.families.items[i], p.spec.family)) {
            p.family_list.selected = row;
            p.family_list.top = row -| 5;
        };
    }

    /// Applications' font: GTK's, else the font WayStep's programs fall
    /// back to without it, WINGs' SystemFont and DefaultFontSize.
    fn readApps(app: *App) ?Spec {
        const store = &app.store;
        if (toolkit.gtk_settings.readFontName(gpa, store.io, store.env, store.home())) |n| {
            defer gpa.free(n);
            return Spec.fromPango(gpa, n);
        }
        const cfg = @import("../main.zig").fontConfig(store);
        var s = Spec.parse(gpa, cfg.system_font) orelse return null;
        s.size = @intFromFloat(@max(1, @round(@as(f64, @floatFromInt(cfg.default_font_size)) * 72 / 96)));
        s.points = true;
        return s;
    }

    /// Sets applications' font as GTK's, which WayStep's programs read
    /// too, and redraws this window in it.
    fn saveApps(p: *Page, app: *App) !void {
        const pango = try p.spec.pangoName(gpa);
        defer gpa.free(pango);
        try appearance.Page.setGtk(app, "gtk-font-name", "font-name", pango);
        app.reloadFonts();
    }

    /// The sample in the font, or in `raw` when it is set.
    /// It is opened smaller by the window's zoom, so that on screen it is
    /// the size chosen.
    fn openSample(p: *Page, app: *App, raw: ?[]const u8) void {
        if (p.sample) |f| f.release();
        p.sample = null;
        var shown = p.spec;
        shown.points = false;
        shown.size = @intFromFloat(@max(1, @round(@as(f32, @floatFromInt(p.spec.pixels())) / app.win.zoom)));
        const n = if (raw) |r| gpa.dupeSentinel(u8, r, 0) catch return else shown.name(gpa) catch return;
        defer gpa.free(n);
        p.sample = app.lib.createFont(n) catch null;
    }

    fn save(p: *Page, app: *App) void {
        p.foreign = false;
        p.openSample(app, null);
        if (p.role().apps) {
            p.saveApps(app) catch {
                p.status = "Could not save the font.";
                return;
            };
            p.status = if (p.sample == null) "No installed font matches this; programs will use another." else "";
            return;
        }
        const n = p.spec.name(gpa) catch return;
        defer gpa.free(n);
        const v = PropList.createString(gpa, n) catch return;
        defer v.release();
        app.store.writePl(p.role().key, v) catch {
            p.status = "Could not save the font.";
            return;
        };
        p.status = if (p.sample == null) "No installed font matches this; WayStep will use another." else "";
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        const row = u.theme.metrics.row_height;
        const gap = 6;
        // Applications' font, then WayStep's, with room for two rows more
        // so the sample beside it has height.
        var widest: i32 = 0;
        for (roles) |r| widest = @max(widest, u.textWidth(null, r.label));
        const rl: Rect = .{ .x = area.x, .y = area.y, .w = @max(170, widest + 16), .h = @as(i32, roles.len + 2) * row + 4 };
        if (u.list(Id.of("font-role", 0), rl, roles.len, &p.role_list, Ui.delegate(p, drawRole), .{ .row_height = row }).clicked) {
            p.status = "";
            p.select(app);
        }

        // The sample, on white like a page.
        const sr: Rect = .{ .x = rl.x + rl.w + 16, .y = area.y, .w = area.x + area.w - rl.x - rl.w - 16, .h = rl.h };
        u.fill(sr, u.theme.palette.white);
        if (u.painting()) ui.look.well(u.canvas(), &u.theme.palette, sr, false);
        const f = p.sample orelse u.theme.fonts.normal;
        const fh: i32 = @intCast(f.height);
        u.label(.{ .x = sr.x + 8, .y = sr.y + @divTrunc(sr.h - fh, 2), .w = sr.w - 16, .h = fh }, p.role().sample, .{ .font = f, .alignment = .center, .back = u.theme.palette.white });
        if (p.foreign) u.label(.{ .x = sr.x + 8, .y = sr.y + sr.h - u.theme.metrics.small_height - 4, .w = sr.w - 16, .h = u.theme.metrics.small_height }, "Set another way; choosing here replaces it.", .{ .font = u.theme.small, .alignment = .center, .back = u.theme.palette.white });

        // The style and size, in a column as wide as its widest control;
        // the family list takes the rest.
        const size_w = u.popUpWidth(&size_names, 70);
        const unit_w = @max(u.labelWidth(u.theme.small, "points"), u.labelWidth(u.theme.small, "pixels"));
        const need = @max(@max(u.checkWidth("Bold"), u.checkWidth("Italic")), @max(size_w + 8 + unit_w, u.buttonWidth("Use Default", 140)));
        // Where it starts at the default font, else further left.
        const x = @min(area.x + 324, area.x + area.w - need);
        const side_w = area.x + area.w - x;

        // The family, searched.
        const y0 = rl.y + rl.h + 16;
        const field_h = u.theme.metrics.field_height;
        const fw = x - 24 - area.x;
        const family_w = u.labelWidth(null, "Family");
        u.label(.{ .x = area.x, .y = y0 + @divTrunc(field_h - u.theme.metrics.line_height, 2), .w = family_w, .h = u.theme.metrics.line_height }, "Family", .{});
        if (try u.textField(Id.of("font-search", 0), &p.search, .{ .x = area.x + family_w + 8, .y = y0, .w = fw - family_w - 8, .h = field_h }, .{}) == .edited) p.filter();
        // A note across the page's foot says what the font changes, or
        // what went wrong.
        const note = if (p.status.len > 0) p.status else if (p.role().apps)
            "The text in programs' windows, menus and buttons, as GTK sets it. GTK programs, WayStep, its file manager and this window change at once; other programs when they next start."
        else
            "Part of WayStep itself; it changes at once.";
        const note_h = u.wrapHeight(u.theme.small, area.w, note);
        const status_h = note_h + 8;
        const fl: Rect = .{ .x = area.x, .y = y0 + field_h + gap, .w = fw, .h = area.y + area.h - y0 - field_h - gap - status_h };
        if (u.list(Id.of("font-family", 0), fl, p.shown.items.len, &p.family_list, Ui.delegate(p, drawFamily), .{ .row_height = row }).clicked) if (p.family_list.selected) |r| {
            const fam = gpa.dupe(u8, p.families.items[p.shown.items[r]]) catch return;
            gpa.free(p.spec.family);
            p.spec.family = fam;
            p.save(app);
        };
        if (p.shown.items.len == 0) u.label(.{ .x = fl.x + 8, .y = fl.y + 8, .w = fl.w - 16, .h = u.theme.metrics.small_height }, "No family matches.", .{ .font = u.theme.small });

        var y = y0 + @divTrunc(field_h - u.theme.metrics.line_height, 2);
        u.label(.{ .x = x, .y = y, .w = side_w, .h = u.theme.metrics.line_height }, "Style", .{});
        y += u.theme.metrics.line_height + gap;
        if (u.checkBox(Id.of("font-bold", 0), .{ .x = x, .y = y, .w = side_w, .h = row }, "Bold", &p.spec.bold)) p.save(app);
        y += row + 4;
        if (u.checkBox(Id.of("font-italic", 0), .{ .x = x, .y = y, .w = side_w, .h = row }, "Italic", &p.spec.italic)) p.save(app);
        y += row + 16;
        u.label(.{ .x = x, .y = y, .w = side_w, .h = u.theme.metrics.line_height }, "Size", .{});
        y += u.theme.metrics.line_height + gap;
        var size = nearestSize(p.spec.size);
        if (try u.popUp(Id.of("font-size", 0), .{ .x = x, .y = y, .w = size_w, .h = field_h }, &size, .{ .items = &size_names })) {
            p.spec.size = sizes[size];
            p.save(app);
        }
        u.label(.{ .x = x + size_w + 8, .y = y + @divTrunc(field_h - u.theme.metrics.small_height, 2), .w = unit_w, .h = u.theme.metrics.small_height }, if (p.role().apps) "points" else "pixels", .{ .font = u.theme.small });
        const button_h = u.theme.metrics.button_height;
        const button_y = fl.y + fl.h - button_h;

        if (u.button(Id.of("font-default", 0), .{ .x = x, .y = button_y, .w = u.buttonWidth("Use Default", 140), .h = button_h }, "Use Default", .{})) {
            const r = p.role();
            const s = (if (r.apps) Spec.fromPango(gpa, r.default) else Spec.parse(gpa, r.default)).?;
            p.spec.deinit(gpa);
            p.spec = s;
            p.save(app);
            p.filter();
        }
        u.label(.{ .x = area.x, .y = area.y + area.h - note_h, .w = area.w, .h = note_h }, note, .{ .font = u.theme.small, .wrap = true, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else u.theme.palette.black });
    }

    fn drawRole(_: *Page, u: *Ui, row: Ui.Row) void {
        const i = row.index;
        const r = row.rect;
        const fh: i32 = @intCast(u.theme.fonts.normal.height);
        u.text(u.theme.fonts.normal, r.x + 4, r.y + @divTrunc(r.h - fh, 2), u.theme.palette.black, roles[i].label);
    }

    fn drawFamily(p: *Page, u: *Ui, row: Ui.Row) void {
        const i = row.index;
        const r = row.rect;
        const fh: i32 = @intCast(u.theme.fonts.normal.height);
        u.text(u.theme.fonts.normal, r.x + 4, r.y + @divTrunc(r.h - fh, 2), u.theme.palette.black, p.families.items[p.shown.items[i]]);
    }
};

/// The index in `sizes` of the size closest to `px`.
fn nearestSize(px: u32) usize {
    var best: usize = 0;
    for (sizes, 0..) |s, i| if (@abs(@as(i64, s) - px) < @abs(@as(i64, sizes[best]) - px)) {
        best = i;
    };
    return best;
}

test "font names round trip, escaping the family" {
    const t = std.testing;
    const s = Spec.parse(t.allocator, "Sans-10:italic").?;
    defer s.deinit(t.allocator);
    // 10 points at 96 dpi.
    try t.expectEqual(@as(u32, 13), s.size);
    try t.expect(s.italic and !s.bold);

    const odd: Spec = .{ .family = @constCast("Noto-Sans: X"), .bold = true, .size = 15 };
    const n = try odd.name(t.allocator);
    defer t.allocator.free(n);
    const back = Spec.parse(t.allocator, n).?;
    defer back.deinit(t.allocator);
    try t.expectEqualStrings("Noto-Sans: X", back.family);
    try t.expect(back.bold and !back.italic);
    try t.expectEqual(@as(u32, 15), back.size);

    try t.expectEqual(@as(?Spec, null), Spec.parse(t.allocator, "-*-helvetica-bold-r-*-*-12-*"));
}

test "applications' font is GTK's, sized in points" {
    const t = std.testing;
    // As KDE writes it: a comma and two spaces before the size.
    const kde = Spec.fromPango(t.allocator, "Noto Sans,  10").?;
    defer kde.deinit(t.allocator);
    try t.expectEqualStrings("Noto Sans", kde.family);
    try t.expectEqual(@as(u32, 10), kde.size);
    // Drawn at 13 pixels, as GTK draws 10 points.
    const fc = try kde.name(t.allocator);
    defer t.allocator.free(fc);
    try t.expectEqualStrings("Noto Sans:pixelsize=13", fc);

    const styled = Spec.fromPango(t.allocator, "DejaVu Sans Mono Bold Italic 12").?;
    defer styled.deinit(t.allocator);
    const n = try styled.pangoName(t.allocator);
    defer t.allocator.free(n);
    try t.expectEqualStrings("DejaVu Sans Mono Bold Italic 12", n);
}
