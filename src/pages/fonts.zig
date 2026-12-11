//! Fonts: the fonts WayStep draws with, as WPrefs' Font Configuration
//! panel sets them: choose one of WayStep's fonts, then its family, style
//! and size, with a sample drawn in it. A change applies at once, written
//! as a fontconfig name such as "Sans:bold:pixelsize=12".

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const wings = toolkit.wings;
const font = toolkit.font;
const PropList = toolkit.proplist.PropList;
const ui_mod = @import("../ui.zig");
const Ui = ui_mod.Ui;
const Rect = ui_mod.Rect;
const App = @import("../main.zig").App;

const gpa = std.heap.c_allocator;

/// One of WayStep's fonts, with its default and the text shown in it.
const Role = struct { key: []const u8, label: []const u8, default: []const u8, sample: []const u8 };

const roles = [_]Role{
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
    /// In pixels.
    size: u32 = 12,

    pub fn deinit(s: Spec, alloc: std.mem.Allocator) void {
        alloc.free(s.family);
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
        try out.print(alloc, ":pixelsize={d}", .{s.size});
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
    role_list: Ui.ListState = .{ .selected = 0 },
    families: std.ArrayList([:0]u8) = .empty,
    /// The indexes in `families` that match the search.
    shown: std.ArrayList(usize) = .empty,
    family_list: Ui.ListState = .{},
    search: wings.TextField,
    spec: Spec = .{ .family = &.{} },
    /// The current font isn't a fontconfig name, so it is shown but
    /// left alone until something is chosen.
    foreign: bool = false,
    sample: ?*font.WMFont = null,
    status: []const u8 = "",

    pub fn init(app: *App) Page {
        var p: Page = .{ .search = wings.TextField.init(app.ui.scr.normal_font, .{ .h = 22 }) };
        listFamilies(&p.families);
        p.select(app);
        return p;
    }

    fn role(p: *const Page) Role {
        return roles[p.role_list.selected orelse 0];
    }

    /// Reads the font of the role selected.
    fn select(p: *Page, app: *App) void {
        const r = p.role();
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

    /// The sample in the font, or in `raw` when it is set.
    fn openSample(p: *Page, app: *App, raw: ?[]const u8) void {
        if (p.sample) |f| f.release();
        p.sample = null;
        const n = if (raw) |r| gpa.dupeSentinel(u8, r, 0) catch return else p.spec.name(gpa) catch return;
        defer gpa.free(n);
        p.sample = app.lib.createFont(n) catch null;
    }

    fn save(p: *Page, app: *App) void {
        p.foreign = false;
        p.openSample(app, null);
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

    pub fn pass(p: *Page, app: *App, area: Rect) void {
        const u = &app.ui;
        // The fonts WayStep uses.
        const rl: Rect = .{ .x = area.x, .y = area.y, .w = 170, .h = 6 * 20 + 4 };
        if (u.list(Ui.id("font-role", 0), rl, roles.len, 20, &p.role_list, p, drawRole).clicked) {
            p.status = "";
            p.select(app);
        }

        // The sample, on white like a page.
        const sr: Rect = .{ .x = rl.x + rl.w + 16, .y = area.y, .w = area.x + area.w - rl.x - rl.w - 16, .h = rl.h };
        u.fill(sr, wings.white);
        if (u.painting) wings.well(u.cv(), sr.x, sr.y, sr.w, sr.h, false);
        const f = p.sample orelse u.scr.normal_font;
        const fh: i32 = @intCast(f.height);
        u.label(.{ .x = sr.x + 8, .y = sr.y + @divTrunc(sr.h - fh, 2), .w = sr.w - 16, .h = fh }, p.role().sample, .{ .font = f, .alignment = .center, .back = wings.white });
        if (p.foreign) u.label(.{ .x = sr.x + 8, .y = sr.y + sr.h - 18, .w = sr.w - 16, .h = 14 }, "Set another way; choosing here replaces it.", .{ .font = u.small_font, .alignment = .center, .back = wings.white });

        // The family, searched.
        const y0 = rl.y + rl.h + 16;
        const fw = 300;
        u.label(.{ .x = area.x, .y = y0 + 4, .w = 50, .h = 16 }, "Family", .{});
        if (u.textField(Ui.id("font-search", 0), &p.search, .{ .x = area.x + 56, .y = y0, .w = fw - 56, .h = 22 }) == .edited) p.filter();
        const fl: Rect = .{ .x = area.x, .y = y0 + 28, .w = fw, .h = area.y + area.h - y0 - 28 - 20 };
        if (u.list(Ui.id("font-family", 0), fl, p.shown.items.len, 20, &p.family_list, p, drawFamily).clicked) if (p.family_list.selected) |row| {
            const fam = gpa.dupe(u8, p.families.items[p.shown.items[row]]) catch return;
            gpa.free(p.spec.family);
            p.spec.family = fam;
            p.save(app);
        };
        if (p.shown.items.len == 0) u.label(.{ .x = fl.x + 8, .y = fl.y + 8, .w = fl.w - 16, .h = 16 }, "No family matches.", .{ .font = u.small_font });

        // The style and size.
        const x = fl.x + fl.w + 24;
        u.label(.{ .x = x, .y = y0 + 4, .w = 80, .h = 16 }, "Style", .{});
        if (u.checkBox(Ui.id("font-bold", 0), .{ .x = x, .y = y0 + 28, .w = 100, .h = 20 }, "Bold", &p.spec.bold)) p.save(app);
        if (u.checkBox(Ui.id("font-italic", 0), .{ .x = x, .y = y0 + 52, .w = 100, .h = 20 }, "Italic", &p.spec.italic)) p.save(app);
        u.label(.{ .x = x, .y = y0 + 92, .w = 80, .h = 16 }, "Size", .{});
        var size = nearestSize(p.spec.size);
        if (u.popUp(Ui.id("font-size", 0), .{ .x = x, .y = y0 + 112, .w = 70, .h = 20 }, &size_names, &size, true)) {
            p.spec.size = sizes[size];
            p.save(app);
        }
        u.label(.{ .x = x + 78, .y = y0 + 115, .w = 60, .h = 16 }, "pixels", .{ .font = u.small_font });

        if (u.button(Ui.id("font-default", 0), .{ .x = x, .y = fl.y + fl.h - 24, .w = 140, .h = 24 }, "Use Default", true)) {
            const s = Spec.parse(gpa, p.role().default).?;
            p.spec.deinit(gpa);
            p.spec = s;
            p.save(app);
            p.filter();
        }
        if (p.status.len > 0) u.label(.{ .x = area.x, .y = area.y + area.h - 14, .w = area.w, .h = 14 }, p.status, .{ .font = u.small_font, .color = .{ .r = 0x90, .g = 0, .b = 0 } });
    }

    fn drawRole(_: *Page, u: *Ui, i: usize, r: Rect, _: bool) void {
        const fh: i32 = @intCast(u.scr.normal_font.height);
        u.text(u.scr.normal_font, r.x + 4, r.y + @divTrunc(r.h - fh, 2), wings.black, roles[i].label);
    }

    fn drawFamily(p: *Page, u: *Ui, i: usize, r: Rect, _: bool) void {
        const fh: i32 = @intCast(u.scr.normal_font.height);
        u.text(u.scr.normal_font, r.x + 4, r.y + @divTrunc(r.h - fh, 2), wings.black, p.families.items[p.shown.items[i]]);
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
