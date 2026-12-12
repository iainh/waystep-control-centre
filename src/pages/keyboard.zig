//! Keyboard: the layouts and keys GNOME's Keyboard panel and KDE's
//! Keyboard page set. The layouts in use, in order, chosen from the ones
//! XKB describes (rules/evdev.lst), with the keys that switch between
//! them; what Caps Lock does and which key is Compose; and how held keys
//! repeat. WayStep compiles the keymap from KeyboardLayouts and
//! KeyboardOptions; XKB options this page does not set are kept.

const std = @import("std");
const toolkit = @import("toolkit");
const PropList = toolkit.proplist.PropList;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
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
    search: ui.TextField,
    avail_list: ui.Context.ListState = .{},
    /// The layouts in use, as KeyboardLayouts names them.
    layouts: std.ArrayList([]u8) = .empty,
    used_list: ui.Context.ListState = .{},
    options: std.ArrayList([]u8) = .empty,
    option_choice: [option_groups.len]usize = undefined,
    num_lock: usize,
    repeat: bool,
    delay: f32,
    rate: f32,
    status: []const u8 = "",

    pub fn init(app: *App) Page {
        var p: Page = .{
            .search = ui.TextField.init(app.ui.theme.fonts.normal, .{ .h = 22 }),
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

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        const row = u.theme.metrics.row_height;
        const field_h = u.theme.metrics.field_height;
        const button_h = u.theme.metrics.button_height;
        const line_h = u.theme.metrics.line_height;
        const small_h = u.theme.metrics.small_height;
        const frame_top = u.theme.metrics.frame_top;

        // The layouts in use, and the ones to add: lists of five rows.
        const col_w = @divTrunc(area.w - 36, 2);
        const ux = area.x + 12;
        const ax = ux + col_w + 12;
        const list_y = area.y + frame_top;
        const used: Rect = .{ .x = ux, .y = list_y, .w = col_w, .h = field_h + 6 + 5 * row + 4 };
        const by = used.y + used.h + 8;
        const bw = @divTrunc(col_w - 8, 3);
        const add_w = @max(bw + 20, u.buttonWidth("Add", 0));
        // Beside Add when the layouts are full, with room below it to wrap.
        const full_note = "XKB keeps four layouts at most.";
        const full_x = ax + add_w + 8;
        const full_w = ax + col_w - full_x;
        const full_dy = @divTrunc(button_h - small_h, 2) + 1;
        const full_h = u.wrapHeight(u.theme.small, full_w, full_note);
        // The key that switches layouts, its pop-up as wide as its choices.
        const sy = by + @max(button_h + 12, full_dy + full_h + 4);
        const switch_lw = @max(100, u.labelWidth(null, option_groups[0].label));
        const switch_w = @max(col_w - switch_lw - 2, u.popUpWidth(option_groups[0].names, 0));

        const lr: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = sy + field_h + 28 - area.y };
        u.frameBox(lr, "Layouts");

        _ = u.list(Id.of("kb-used", 0), used, p.layouts.items.len, &p.used_list, Ui.delegate(p, drawUsed), .{ .row_height = row });
        const none_note = "None chosen: the system's layout is used.";
        if (p.layouts.items.len == 0) u.label(.{ .x = used.x + 8, .y = used.y + 8, .w = used.w - 16, .h = @max(32, u.wrapHeight(u.theme.small, used.w - 16, none_note)) }, none_note, .{ .font = u.theme.small, .wrap = true });
        const sel = p.used_list.selected;
        const n = p.layouts.items.len;
        // Remove as wide as its label; Up and Down share the rest.
        const remove_w = u.buttonWidth("Remove", bw);
        const move_w = @divTrunc(col_w - 8 - remove_w, 2);
        if (u.button(Id.of("kb-remove", 0), .{ .x = ux, .y = by, .w = remove_w, .h = button_h }, "Remove", .{ .enabled = sel != null and sel.? < n })) {
            gpa.free(p.layouts.orderedRemove(sel.?));
            p.used_list.selected = if (p.layouts.items.len == 0) null else @min(sel.?, p.layouts.items.len - 1);
            p.saveLayouts(app);
        }
        if (u.button(Id.of("kb-up", 0), .{ .x = ux + remove_w + 4, .y = by, .w = move_w, .h = button_h }, "Up", .{ .enabled = sel != null and sel.? > 0 and sel.? < n })) {
            std.mem.swap([]u8, &p.layouts.items[sel.?], &p.layouts.items[sel.? - 1]);
            p.used_list.selected = sel.? - 1;
            p.saveLayouts(app);
        }
        if (u.button(Id.of("kb-down", 0), .{ .x = ux + remove_w + move_w + 8, .y = by, .w = move_w, .h = button_h }, "Down", .{ .enabled = sel != null and sel.? + 1 < n })) {
            std.mem.swap([]u8, &p.layouts.items[sel.?], &p.layouts.items[sel.? + 1]);
            p.used_list.selected = sel.? + 1;
            p.saveLayouts(app);
        }

        if (try u.textField(Id.of("kb-search", 0), &p.search, .{ .x = ax, .y = list_y, .w = col_w, .h = field_h }, .{ .placeholder = "Search layouts" }) == .edited) p.filter();
        const avail: Rect = .{ .x = ax, .y = list_y + field_h + 6, .w = col_w, .h = used.h - field_h - 6 };
        const res = u.list(Id.of("kb-avail", 0), avail, p.shown.items.len, &p.avail_list, Ui.delegate(p, drawAvail), .{ .row_height = row });
        if (res.double_clicked) p.addSelected(app);
        const missing_note = "XKB's list of layouts was not found.";
        if (p.all.items.len == 0) u.label(.{ .x = avail.x + 8, .y = avail.y + 8, .w = avail.w - 16, .h = @max(32, u.wrapHeight(u.theme.small, avail.w - 16, missing_note)) }, missing_note, .{ .font = u.theme.small, .wrap = true });
        const full = n >= max_layouts;
        if (u.button(Id.of("kb-add", 0), .{ .x = ax, .y = by, .w = add_w, .h = button_h }, "Add", .{ .enabled = p.avail_list.selected != null and !full })) p.addSelected(app);
        if (full) u.label(.{ .x = full_x, .y = by + full_dy, .w = full_w, .h = full_h }, full_note, .{ .font = u.theme.small, .wrap = true });

        try p.optionPopUp(app, 0, ux, sy, switch_lw, switch_w);

        // Special keys and repeat, side by side: the keys' frame as wide as
        // its labels and pop-ups need, the repeat's the rest.
        const top = lr.y + lr.h + 12;
        const h = area.y + area.h - top - small_h - 4;
        var key_labels: [option_groups.len][]const u8 = undefined;
        key_labels[0] = "Num Lock";
        var key_pop_w = u.popUpWidth(&num_lock_names, 0);
        for (1..option_groups.len) |i| {
            key_labels[i] = option_groups[i].label;
            key_pop_w = @max(key_pop_w, u.popUpWidth(option_groups[i].names, 0));
        }
        const key_lw = @max(100, u.labelsWidth(&key_labels));
        const kr: Rect = .{ .x = area.x, .y = top, .w = @max(@divTrunc(area.w - 12, 2), key_lw + 2 + key_pop_w + 24), .h = h };
        u.frameBox(kr, "Special keys");
        const key_w = kr.w - 24 - key_lw - 2;
        const key_y = kr.y + frame_top - 2;
        for (1..option_groups.len) |i| try p.optionPopUp(app, i, kr.x + 12, key_y + @as(i32, @intCast(i - 1)) * (field_h + 6), key_lw, key_w);
        const ny = key_y + @as(i32, option_groups.len - 1) * (field_h + 6);
        u.label(.{ .x = kr.x + 12, .y = ny + @divTrunc(field_h - line_h, 2), .w = key_lw, .h = line_h }, "Num Lock", .{});
        if (try u.popUp(Id.of("kb-numlock", 0), .{ .x = kr.x + 12 + key_lw + 2, .y = ny, .w = key_w, .h = field_h }, &p.num_lock, .{ .items = &num_lock_names }))
            p.saved(app.store.write("NumLock", num_lock_values[p.num_lock]));

        const rr: Rect = .{ .x = kr.x + kr.w + 12, .y = top, .w = area.x + area.w - kr.x - kr.w - 12, .h = h };
        u.frameBox(rr, "Key repeat");
        const rx = rr.x + 12;
        const rw = rr.w - 24;
        if (u.checkBox(Id.of("kb-repeat", 0), .{ .x = rx, .y = rr.y + frame_top - 2, .w = rw, .h = row }, "Repeat held keys", &p.repeat)) p.saved(app.store.writeBool("KeyRepeat", p.repeat));
        var buf: [32]u8 = undefined;
        const rows = [_]struct { label: []const u8, key: []const u8, value: *f32, min: f32, max: f32, unit: []const u8 }{
            .{ .label = "Delay", .key = "KeyRepeatDelay", .value = &p.delay, .min = 100, .max = 2000, .unit = "ms" },
            .{ .label = "Rate", .key = "KeyRepeatRate", .value = &p.rate, .min = 1, .max = 100, .unit = "a second" },
        };
        const lw = @max(44, u.labelsWidth(&.{ rows[0].label, rows[1].label }));
        const value_w = @max(66, u.labelWidth(u.theme.small, "100 a second"), u.labelWidth(u.theme.small, "2000 ms"));
        // A slider beside its label and value, else below them when they
        // leave it too little room.
        const beside = rw - lw - 2 - value_w - 6 >= 100;
        const slider_h = 20;
        const pitch = if (beside) @max(30, line_h + 14) else line_h + 2 + slider_h + 10;
        for (rows, 0..) |r, i| {
            const y = rr.y + frame_top - 2 + row + 6 + @as(i32, @intCast(i)) * pitch;
            const color = if (p.repeat) u.theme.palette.black else u.theme.palette.dark_gray;
            const txt = std.fmt.bufPrint(&buf, "{d} {s}", .{ @as(i32, @intFromFloat(@round(r.value.*))), r.unit }) catch "";
            const sr: Rect = if (beside) .{ .x = rx + lw + 2, .y = y, .w = rw - lw - 2 - value_w - 6, .h = slider_h } else .{ .x = rx, .y = y + line_h + 2, .w = rw, .h = slider_h };
            if (beside) {
                u.label(.{ .x = rx, .y = y + 3, .w = lw, .h = line_h }, r.label, .{ .color = color });
                u.label(.{ .x = sr.x + sr.w + 6, .y = y + 4, .w = value_w, .h = small_h }, txt, .{ .font = u.theme.small });
            } else {
                u.label(.{ .x = rx, .y = y, .w = lw, .h = line_h }, r.label, .{ .color = color });
                u.label(.{ .x = rx + rw - value_w, .y = y + line_h - small_h, .w = value_w, .h = small_h }, txt, .{ .font = u.theme.small, .alignment = .right });
            }
            if (u.settingSlider(Id.of(r.key, 0), sr, r.value, .{ .min = r.min, .max = r.max })) p.saved(app.store.writeInt(r.key, @intFromFloat(@round(r.value.*))));
        }

        const note = if (p.status.len > 0) p.status else "Changes apply at once to every keyboard.";
        u.label(.{ .x = area.x, .y = area.y + area.h - small_h, .w = area.w, .h = small_h }, note, .{ .font = u.theme.small, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else u.theme.palette.black });
    }

    /// A pop-up `w` wide for one of `option_groups`, after its label in a
    /// column `label_w` wide, with "Other" when the option set is one the
    /// page does not offer.
    fn optionPopUp(p: *Page, app: *App, i: usize, x: i32, y: i32, label_w: i32, w: i32) !void {
        const u = &app.ui;
        const g = option_groups[i];
        var items: [8][]const u8 = undefined;
        @memcpy(items[0..g.names.len], g.names);
        var count = g.names.len;
        if (p.option_choice[i] == g.values.len) {
            items[count] = "Other";
            count += 1;
        }
        const field_h = u.theme.metrics.field_height;
        u.label(.{ .x = x, .y = y + @divTrunc(field_h - u.theme.metrics.line_height, 2), .w = label_w, .h = u.theme.metrics.line_height }, g.label, .{});
        if (try u.popUp(Id.of("kb-option", i), .{ .x = x + label_w + 2, .y = y, .w = w, .h = field_h }, &p.option_choice[i], .{ .items = items[0..count] })) {
            if (p.option_choice[i] < g.values.len) {
                setOption(gpa, &p.options, g, g.values[p.option_choice[i]]) catch return;
                p.saved(writeList(app, "KeyboardOptions", p.options.items));
            }
        }
    }

    fn drawUsed(p: *Page, u: *Ui, row: Ui.Row) void {
        const i = row.index;
        const r = row.rect;
        const code = p.layouts.items[i];
        drawLayout(u, r, p.describe(code), code);
    }

    fn drawAvail(p: *Page, u: *Ui, row: Ui.Row) void {
        const i = row.index;
        const r = row.rect;
        const l = p.all.items[p.shown.items[i]];
        drawLayout(u, r, l.desc, l.code);
    }

    fn drawLayout(u: *Ui, r: Rect, desc: []const u8, code: []const u8) void {
        const fh: i32 = @intCast(u.theme.fonts.normal.height);
        const cw = ui.textWidth(u.theme.small, code);
        u.label(.{ .x = r.x + 4, .y = r.y + @divTrunc(r.h - fh, 2), .w = r.w - cw - 14, .h = fh }, desc, .{});
        u.text(u.theme.small, r.x + r.w - cw - 4, r.y + @divTrunc(r.h - @as(i32, @intCast(u.theme.small.height)), 2), u.theme.palette.dark_gray, code);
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
