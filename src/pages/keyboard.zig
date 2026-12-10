//! Keyboard: the layouts and keys GNOME's Keyboard panel and KDE's
//! Keyboard page set. The layouts in use, in order, chosen from the ones
//! XKB describes (rules/evdev.lst), with the keys that switch between
//! them; what Caps Lock does and which key is Compose; and how held keys
//! repeat. WayStep compiles the keymap from KeyboardLayouts and
//! KeyboardOptions; XKB options this page does not set are kept.

const std = @import("std");
const toolkit = @import("toolkit");
const wings = toolkit.wings;
const PropList = toolkit.proplist.PropList;
const ui_mod = @import("../ui.zig");
const Ui = ui_mod.Ui;
const Rect = ui_mod.Rect;
const App = @import("../main.zig").App;

const gpa = std.heap.c_allocator;

/// A layout XKB offers: "us" or "us(dvorak)", and its description.
pub const Layout = struct { code: []u8, desc: []u8 };

/// XKB keeps at most four layouts.
const max_layouts = 4;

/// The layouts and variants of an XKB rules .lst file, by description.
pub fn parseLst(alloc: std.mem.Allocator, text: []const u8) !std.ArrayList(Layout) {
    var out: std.ArrayList(Layout) = .empty;
    errdefer {
        for (out.items) |l| {
            alloc.free(l.code);
            alloc.free(l.desc);
        }
        out.deinit(alloc);
    }
    var section: enum { other, layout, variant } = .other;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "!")) {
            const name = std.mem.trim(u8, line[1..], " \t\r");
            section = if (std.mem.eql(u8, name, "layout")) .layout else if (std.mem.eql(u8, name, "variant")) .variant else .other;
            continue;
        }
        if (section == .other) continue;
        const t = std.mem.trim(u8, line, " \t\r");
        const sp = std.mem.indexOfAny(u8, t, " \t") orelse continue;
        const name = t[0..sp];
        // xkeyboard-config's placeholder for a layout of one's own.
        if (std.mem.eql(u8, name, "custom")) continue;
        var desc = std.mem.trim(u8, t[sp..], " \t");
        var code: []u8 = undefined;
        if (section == .variant) {
            // "dvorak          us: English (Dvorak)"
            const colon = std.mem.indexOf(u8, desc, ": ") orelse continue;
            code = try std.fmt.allocPrint(alloc, "{s}({s})", .{ desc[0..colon], name });
            desc = desc[colon + 2 ..];
        } else code = try alloc.dupe(u8, name);
        errdefer alloc.free(code);
        try out.append(alloc, .{ .code = code, .desc = try alloc.dupe(u8, desc) });
    }
    std.mem.sort(Layout, out.items, {}, struct {
        fn lt(_: void, a: Layout, b: Layout) bool {
            return std.ascii.lessThanIgnoreCase(a.desc, b.desc);
        }
    }.lt);
    return out;
}

/// XKB options the page sets, one at most from each group: a value, or
/// none, replaces every option the group owns (those starting with one of
/// its prefixes).
const OptionGroup = struct {
    label: []const u8,
    prefixes: []const []const u8,
    values: []const []const u8,
    names: []const []const u8,

    fn owns(g: OptionGroup, opt: []const u8) bool {
        for (g.prefixes) |p| if (std.mem.startsWith(u8, opt, p)) return true;
        return false;
    }
};

const option_groups = [_]OptionGroup{
    .{
        .label = "Switch layouts",
        .prefixes = &.{"grp:"},
        .values = &.{ "", "grp:alt_shift_toggle", "grp:ctrl_shift_toggle", "grp:win_space_toggle", "grp:alt_space_toggle", "grp:caps_toggle" },
        .names = &.{ "Not set", "Alt+Shift", "Ctrl+Shift", "Super+Space", "Alt+Space", "Caps Lock" },
    },
    .{
        .label = "Caps Lock",
        .prefixes = &.{ "caps:", "ctrl:nocaps", "ctrl:swapcaps" },
        .values = &.{ "", "ctrl:nocaps", "caps:escape", "caps:backspace", "caps:none", "ctrl:swapcaps" },
        .names = &.{ "Caps Lock", "Ctrl", "Escape", "Backspace", "Nothing", "Swap with Ctrl" },
    },
    .{
        .label = "Compose key",
        .prefixes = &.{"compose:"},
        .values = &.{ "", "compose:ralt", "compose:rwin", "compose:menu", "compose:rctrl", "compose:caps" },
        .names = &.{ "Not set", "Right Alt", "Right Super", "Menu", "Right Ctrl", "Caps Lock" },
    },
    .{
        .label = "Alternate chars",
        .prefixes = &.{"lv3:"},
        .values = &.{ "", "lv3:ralt_switch", "lv3:lalt_switch", "lv3:rwin_switch", "lv3:lwin_switch", "lv3:menu_switch", "lv3:switch" },
        .names = &.{ "Layout default", "Right Alt", "Left Alt", "Right Super", "Left Super", "Menu", "Right Ctrl" },
    },
};

/// NumLock: what Num Lock is when WayStep starts or a keyboard is
/// plugged in, as KDE sets it.
const num_lock_values = [_][]const u8{ "Unchanged", "On", "Off" };
const num_lock_names = [_][]const u8{ "Leave as it is", "On", "Off" };

/// Sets `group`'s option among `opts` to `value` ("" for none), keeping
/// the options other groups and the user set.
fn setOption(alloc: std.mem.Allocator, opts: *std.ArrayList([]u8), group: OptionGroup, value: []const u8) !void {
    var i: usize = 0;
    while (i < opts.items.len) {
        if (group.owns(opts.items[i])) alloc.free(opts.orderedRemove(i)) else i += 1;
    }
    if (value.len > 0) {
        const v = try alloc.dupe(u8, value);
        errdefer alloc.free(v);
        try opts.append(alloc, v);
    }
}

/// Which of `group`'s values `opts` sets: an index in `values`, or
/// `values.len` for an option the page does not offer.
fn optionIndex(opts: []const []const u8, group: OptionGroup) usize {
    for (opts) |o| if (group.owns(o)) {
        for (group.values, 0..) |v, i| if (std.mem.eql(u8, v, o)) return i;
        return group.values.len;
    };
    return 0;
}

/// A string list option's strings (an array, or one string), copied.
fn readList(app: *App, key: []const u8, out: *std.ArrayList([]u8)) void {
    const v = app.store.read("WindowMaker", key) orelse return;
    defer v.release();
    if (v.getString()) |s| {
        if (s.len > 0) out.append(gpa, gpa.dupe(u8, s) catch return) catch {};
        return;
    }
    if (!v.isArray()) return;
    for (v.items()) |item| if (item.getString()) |s| if (s.len > 0) {
        out.append(gpa, gpa.dupe(u8, s) catch continue) catch {};
    };
}

fn writeList(app: *App, key: []const u8, list: []const []const u8) !void {
    const arr = try PropList.createArray(gpa);
    defer arr.release();
    for (list) |s| {
        const item = try PropList.createString(gpa, s);
        defer item.release();
        try arr.append(item);
    }
    try app.store.writePl(key, arr);
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    for (0..hay.len - needle.len + 1) |i| if (std.ascii.eqlIgnoreCase(hay[i..][0..needle.len], needle)) return true;
    return false;
}

pub const Page = struct {
    /// Every layout XKB offers, and the indexes of those the search finds.
    all: std.ArrayList(Layout) = .empty,
    shown: std.ArrayList(usize) = .empty,
    search: wings.TextField,
    avail_list: Ui.ListState = .{},
    /// The layouts in use, as KeyboardLayouts names them.
    layouts: std.ArrayList([]u8) = .empty,
    used_list: Ui.ListState = .{},
    options: std.ArrayList([]u8) = .empty,
    option_choice: [option_groups.len]usize = undefined,
    num_lock: usize,
    repeat: bool,
    delay: f32,
    rate: f32,
    status: []const u8 = "",

    pub fn init(app: *App) Page {
        var p: Page = .{
            .search = wings.TextField.init(app.ui.scr.normal_font, .{ .h = 22 }),
            .repeat = app.store.readBool("KeyRepeat", true),
            .num_lock = app.store.readChoice("NumLock", &num_lock_values, 0),
            .delay = @floatFromInt(std.math.clamp(app.store.readInt("KeyRepeatDelay", 600), 100, 2000)),
            .rate = @floatFromInt(std.math.clamp(app.store.readInt("KeyRepeatRate", 25), 1, 100)),
        };
        p.loadLayouts(app);
        readList(app, "KeyboardLayouts", &p.layouts);
        readList(app, "KeyboardOptions", &p.options);
        for (option_groups, 0..) |g, i| p.option_choice[i] = optionIndex(p.options.items, g);
        p.filter();
        return p;
    }

    /// XKB's list of layouts: under $XKB_CONFIG_ROOT, else where
    /// xkeyboard-config installs.
    fn loadLayouts(p: *Page, app: *App) void {
        const root = app.store.env.get("XKB_CONFIG_ROOT");
        const candidates = [_]?[]const u8{
            if (root) |r| std.fs.path.join(gpa, &.{ r, "rules/evdev.lst" }) catch null else null,
            "/usr/share/X11/xkb/rules/evdev.lst",
            "/usr/local/share/X11/xkb/rules/evdev.lst",
        };
        for (candidates) |path| {
            const pth = path orelse continue;
            const text = std.Io.Dir.cwd().readFileAlloc(app.store.io, pth, gpa, .limited(4 << 20)) catch continue;
            defer gpa.free(text);
            p.all = parseLst(gpa, text) catch continue;
            return;
        }
    }

    fn describe(p: *const Page, code: []const u8) []const u8 {
        for (p.all.items) |l| if (std.mem.eql(u8, l.code, code)) return l.desc;
        return code;
    }

    fn filter(p: *Page) void {
        p.shown.clearRetainingCapacity();
        const q = std.mem.trim(u8, p.search.text.items, " ");
        for (p.all.items, 0..) |l, i| if (q.len == 0 or containsIgnoreCase(l.desc, q) or containsIgnoreCase(l.code, q)) p.shown.append(gpa, i) catch {};
        p.avail_list = .{};
    }

    fn saved(p: *Page, r: anyerror!void) void {
        p.status = if (r) |_| "" else |_| "Could not save the setting.";
    }

    fn saveLayouts(p: *Page, app: *App) void {
        p.saved(writeList(app, "KeyboardLayouts", p.layouts.items));
    }

    fn addSelected(p: *Page, app: *App) void {
        const row = p.avail_list.selected orelse return;
        if (p.layouts.items.len >= max_layouts) return;
        const code = p.all.items[p.shown.items[row]].code;
        for (p.layouts.items) |l| if (std.mem.eql(u8, l, code)) return;
        p.layouts.append(gpa, gpa.dupe(u8, code) catch return) catch return;
        p.used_list.selected = p.layouts.items.len - 1;
        p.saveLayouts(app);
    }

    pub fn pass(p: *Page, app: *App, area: Rect) void {
        const u = &app.ui;

        // The layouts in use, and the ones to add.
        const lr: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = 248 };
        u.frameBox(lr, "Layouts");
        const col_w = @divTrunc(lr.w - 36, 2);
        const ux = lr.x + 12;
        const ax = ux + col_w + 12;
        const list_y = lr.y + 22;

        const used: Rect = .{ .x = ux, .y = list_y, .w = col_w, .h = 132 };
        _ = u.list(Ui.id("kb-used", 0), used, p.layouts.items.len, 20, &p.used_list, p, drawUsed);
        if (p.layouts.items.len == 0) u.label(.{ .x = used.x + 8, .y = used.y + 8, .w = used.w - 16, .h = 32 }, "None chosen: the system's layout is used.", .{ .font = u.small_font, .wrap = true });
        const by = used.y + used.h + 8;
        const bw = @divTrunc(col_w - 8, 3);
        const sel = p.used_list.selected;
        const n = p.layouts.items.len;
        if (u.button(Ui.id("kb-remove", 0), .{ .x = ux, .y = by, .w = bw, .h = 24 }, "Remove", sel != null and sel.? < n)) {
            gpa.free(p.layouts.orderedRemove(sel.?));
            p.used_list.selected = if (p.layouts.items.len == 0) null else @min(sel.?, p.layouts.items.len - 1);
            p.saveLayouts(app);
        }
        if (u.button(Ui.id("kb-up", 0), .{ .x = ux + bw + 4, .y = by, .w = bw, .h = 24 }, "Up", sel != null and sel.? > 0 and sel.? < n)) {
            std.mem.swap([]u8, &p.layouts.items[sel.?], &p.layouts.items[sel.? - 1]);
            p.used_list.selected = sel.? - 1;
            p.saveLayouts(app);
        }
        if (u.button(Ui.id("kb-down", 0), .{ .x = ux + 2 * (bw + 4), .y = by, .w = bw, .h = 24 }, "Down", sel != null and sel.? + 1 < n)) {
            std.mem.swap([]u8, &p.layouts.items[sel.?], &p.layouts.items[sel.? + 1]);
            p.used_list.selected = sel.? + 1;
            p.saveLayouts(app);
        }

        if (u.textField(Ui.id("kb-search", 0), &p.search, .{ .x = ax, .y = list_y, .w = col_w, .h = 22 }) == .edited) p.filter();
        if (p.search.text.items.len == 0 and !p.search.focused) u.label(.{ .x = ax + 6, .y = list_y + 4, .w = col_w - 12, .h = 16 }, "Search layouts", .{ .color = wings.dark_gray, .back = wings.white });
        const avail: Rect = .{ .x = ax, .y = list_y + 28, .w = col_w, .h = used.h - 28 };
        const res = u.list(Ui.id("kb-avail", 0), avail, p.shown.items.len, 20, &p.avail_list, p, drawAvail);
        if (res.double_clicked) p.addSelected(app);
        if (p.all.items.len == 0) u.label(.{ .x = avail.x + 8, .y = avail.y + 8, .w = avail.w - 16, .h = 32 }, "XKB's list of layouts was not found.", .{ .font = u.small_font, .wrap = true });
        const full = n >= max_layouts;
        if (u.button(Ui.id("kb-add", 0), .{ .x = ax, .y = by, .w = bw + 20, .h = 24 }, "Add", p.avail_list.selected != null and !full)) p.addSelected(app);
        if (full) u.label(.{ .x = ax + bw + 28, .y = by + 6, .w = col_w - bw - 28, .h = 14 }, "XKB keeps four layouts at most.", .{ .font = u.small_font });

        // The key that switches layouts.
        const sy = by + 36;
        p.optionPopUp(app, 0, ux, sy, col_w);

        // Special keys and repeat, side by side.
        const top = lr.y + lr.h + 12;
        const h = area.y + area.h - top - 18;
        const half = @divTrunc(area.w - 12, 2);
        const kr: Rect = .{ .x = area.x, .y = top, .w = half, .h = h };
        u.frameBox(kr, "Special keys");
        for (1..option_groups.len) |i| p.optionPopUp(app, i, kr.x + 12, kr.y + 20 + @as(i32, @intCast(i - 1)) * 28, kr.w - 24);
        const ny = kr.y + 20 + @as(i32, option_groups.len - 1) * 28;
        u.label(.{ .x = kr.x + 12, .y = ny + 3, .w = 100, .h = 16 }, "Num Lock", .{});
        if (u.popUp(Ui.id("kb-numlock", 0), .{ .x = kr.x + 114, .y = ny, .w = kr.w - 126, .h = 22 }, &num_lock_names, &p.num_lock, true))
            p.saved(app.store.write("NumLock", num_lock_values[p.num_lock]));

        const rr: Rect = .{ .x = area.x + half + 12, .y = top, .w = area.w - half - 12, .h = h };
        u.frameBox(rr, "Key repeat");
        const rx = rr.x + 12;
        const rw = rr.w - 24;
        if (u.checkBox(Ui.id("kb-repeat", 0), .{ .x = rx, .y = rr.y + 20, .w = rw, .h = 20 }, "Repeat held keys", &p.repeat)) p.saved(app.store.writeBool("KeyRepeat", p.repeat));
        var buf: [32]u8 = undefined;
        const rows = [_]struct { label: []const u8, key: []const u8, value: *f32, min: f32, max: f32, unit: []const u8 }{
            .{ .label = "Delay", .key = "KeyRepeatDelay", .value = &p.delay, .min = 100, .max = 2000, .unit = "ms" },
            .{ .label = "Rate", .key = "KeyRepeatRate", .value = &p.rate, .min = 1, .max = 100, .unit = "a second" },
        };
        for (rows, 0..) |row, i| {
            const y = rr.y + 46 + @as(i32, @intCast(i)) * 30;
            u.label(.{ .x = rx, .y = y + 3, .w = 44, .h = 16 }, row.label, .{ .color = if (p.repeat) wings.black else wings.dark_gray });
            const sr: Rect = .{ .x = rx + 46, .y = y, .w = rw - 46 - 72, .h = 20 };
            if (u.settingSlider(Ui.id(row.key, 0), sr, row.value, row.min, row.max)) p.saved(app.store.writeInt(row.key, @intFromFloat(@round(row.value.*))));
            const txt = std.fmt.bufPrint(&buf, "{d} {s}", .{ @as(i32, @intFromFloat(@round(row.value.*))), row.unit }) catch "";
            u.label(.{ .x = sr.x + sr.w + 6, .y = y + 4, .w = 66, .h = 14 }, txt, .{ .font = u.small_font });
        }

        const note = if (p.status.len > 0) p.status else "Changes apply at once to every keyboard.";
        u.label(.{ .x = area.x, .y = area.y + area.h - 14, .w = area.w, .h = 14 }, note, .{ .font = u.small_font, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else wings.black });
    }

    /// A pop-up for one of `option_groups`, with "Other" when the option
    /// set is one the page does not offer.
    fn optionPopUp(p: *Page, app: *App, i: usize, x: i32, y: i32, w: i32) void {
        const u = &app.ui;
        const g = option_groups[i];
        var items: [8][]const u8 = undefined;
        @memcpy(items[0..g.names.len], g.names);
        var count = g.names.len;
        if (p.option_choice[i] == g.values.len) {
            items[count] = "Other";
            count += 1;
        }
        u.label(.{ .x = x, .y = y + 3, .w = 100, .h = 16 }, g.label, .{});
        if (u.popUp(Ui.id("kb-option", i), .{ .x = x + 102, .y = y, .w = w - 102, .h = 22 }, items[0..count], &p.option_choice[i], true)) {
            if (p.option_choice[i] < g.values.len) {
                setOption(gpa, &p.options, g, g.values[p.option_choice[i]]) catch return;
                p.saved(writeList(app, "KeyboardOptions", p.options.items));
            }
        }
    }

    fn drawUsed(p: *Page, u: *Ui, i: usize, r: Rect, _: bool) void {
        const code = p.layouts.items[i];
        drawLayout(u, r, p.describe(code), code);
    }

    fn drawAvail(p: *Page, u: *Ui, i: usize, r: Rect, _: bool) void {
        const l = p.all.items[p.shown.items[i]];
        drawLayout(u, r, l.desc, l.code);
    }

    fn drawLayout(u: *Ui, r: Rect, desc: []const u8, code: []const u8) void {
        const fh: i32 = @intCast(u.scr.normal_font.height);
        const cw = wings.textWidth(u.small_font, code);
        u.label(.{ .x = r.x + 4, .y = r.y + @divTrunc(r.h - fh, 2), .w = r.w - cw - 14, .h = fh }, desc, .{});
        u.text(u.small_font, r.x + r.w - cw - 4, r.y + @divTrunc(r.h - @as(i32, @intCast(u.small_font.height)), 2), wings.dark_gray, code);
    }
};

test "layouts and variants come from the rules list" {
    const t = std.testing;
    const text =
        \\! model
        \\  pc105           Generic 105-key PC
        \\
        \\! layout
        \\  us              English (US)
        \\  fr              French
        \\
        \\! variant
        \\  dvorak          us: English (Dvorak)
        \\
        \\! option
        \\  grp:alt_shift_toggle Alt+Shift
    ;
    var list = try parseLst(t.allocator, text);
    defer {
        for (list.items) |l| {
            t.allocator.free(l.code);
            t.allocator.free(l.desc);
        }
        list.deinit(t.allocator);
    }
    try t.expectEqual(@as(usize, 3), list.items.len);
    try t.expectEqualStrings("us(dvorak)", list.items[0].code);
    try t.expectEqualStrings("English (Dvorak)", list.items[0].desc);
    try t.expectEqualStrings("us", list.items[1].code);
    try t.expectEqualStrings("fr", list.items[2].code);
}

test "an option group replaces only its own options" {
    const t = std.testing;
    var opts: std.ArrayList([]u8) = .empty;
    defer {
        for (opts.items) |o| t.allocator.free(o);
        opts.deinit(t.allocator);
    }
    for ([_][]const u8{ "caps:escape", "grp:alt_shift_toggle", "lv3:ralt_switch", "ctrl:swapcaps" }) |o| try opts.append(t.allocator, try t.allocator.dupe(u8, o));
    try t.expectEqual(@as(usize, 2), optionIndex(opts.items, option_groups[1]));

    try setOption(t.allocator, &opts, option_groups[1], "ctrl:nocaps");
    try t.expectEqual(@as(usize, 3), opts.items.len);
    try t.expectEqualStrings("grp:alt_shift_toggle", opts.items[0]);
    try t.expectEqualStrings("lv3:ralt_switch", opts.items[1]);
    try t.expectEqualStrings("ctrl:nocaps", opts.items[2]);

    try setOption(t.allocator, &opts, option_groups[0], "");
    try t.expectEqual(@as(usize, 0), optionIndex(opts.items, option_groups[0]));
    try t.expectEqual(@as(usize, 2), opts.items.len);

    try opts.append(t.allocator, try t.allocator.dupe(u8, "grp:shifts_toggle"));
    try t.expectEqual(option_groups[0].values.len, optionIndex(opts.items, option_groups[0]));
}
