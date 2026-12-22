//! Keyboard: the layouts and keys GNOME's Keyboard panel and KDE's
//! Keyboard page set. The layouts in use, in order, chosen from the ones
//! XKB describes (rules/evdev.lst), with the keys that switch between
//! them; what Caps Lock does and which key is Compose; and how held keys
//! repeat. WayStep compiles the keymap from KeyboardLayouts and
//! KeyboardOptions; XKB options this page does not set are kept. On a
//! computer with a lit keyboard, as macOS's Keyboard settings do, it also
//! sets the backlight's brightness (KeyboardBacklight), whether the light
//! sensor lights it only in low light (KeyboardBacklightAuto, where there
//! is a sensor), and how long without input before it turns off
//! (KeyboardBacklightIdleDelay).

const std = @import("std");
const toolkit = @import("toolkit");
const PropList = toolkit.proplist.PropList;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const Delays = @import("lock.zig").Delays;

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

/// KeyboardBacklightIdleDelay's choices, as macOS offers them.
const backlight_off_values = [_]i32{ 5, 10, 30, 60, 300, 0 };
const backlight_off_names = [_][]const u8{ "5 seconds", "10 seconds", "30 seconds", "1 minute", "5 minutes", "Never" };

/// Whether `dir` has an entry with `part` in its name that has one of
/// `files`: a keyboard backlight among the LEDs, or a light sensor among
/// the IIO devices, as WayStep looks for them.
fn hasDevice(io: std.Io, dir: []const u8, part: []const u8, files: []const []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return false;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |de| {
        if (std.mem.indexOf(u8, de.name, part) == null) continue;
        for (files) |f| {
            var pb: [512]u8 = undefined;
            const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ de.name, f }) catch continue;
            d.access(io, p, .{}) catch continue;
            return true;
        }
    }
    return false;
}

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
    /// The keyboard has a backlight, and the computer a light sensor.
    has_backlight: bool,
    has_sensor: bool,
    /// Percent.
    backlight: f32,
    backlight_auto: bool,
    backlight_off: Delays = .{ .values = &backlight_off_values, .names = &backlight_off_names },
    backlight_off_sel: usize = 0,
    status: []const u8 = "",

    pub fn init(app: *App) Page {
        const io = app.store.io;
        var p: Page = .{
            .search = ui.TextField.init(app.ui.theme.fonts.normal, .{ .h = 22 }),
            .repeat = app.store.readBool("KeyRepeat", true),
            .num_lock = app.store.readChoice("NumLock", &num_lock_values, 0),
            .delay = @floatFromInt(std.math.clamp(app.store.readInt("KeyRepeatDelay", 600), 100, 2000)),
            .rate = @floatFromInt(std.math.clamp(app.store.readInt("KeyRepeatRate", 25), 1, 100)),
            .has_backlight = hasDevice(io, "/sys/class/leds", "kbd_backlight", &.{"brightness"}),
            .has_sensor = hasDevice(io, "/sys/bus/iio/devices", "", &.{ "in_illuminance_input", "in_illuminance_raw" }),
            .backlight = @floatFromInt(std.math.clamp(app.store.readInt("KeyboardBacklight", 50), 0, 100)),
            .backlight_auto = app.store.readBool("KeyboardBacklightAuto", true),
        };
        p.backlight_off_sel = p.backlight_off.index(app.store.readInt("KeyboardBacklightIdleDelay", 30));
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
        const small = u.theme.small;
        var l = try u.layout(area, .{ .spacing = .wide });

        // The layouts in use beside the ones to add, each with its buttons
        // below it.
        const layouts = try l.group(l.root, .{});
        const halves = try l.grid(layouts, 2, .{ .homogeneous = true, .spacing = .wide });
        const used_stack = try l.stack(halves, .{});
        const used = try l.list(used_stack, 5, .{});
        const none_note = "None chosen: the system's layout is used.";
        const none_box = try l.column(used_stack, .{ .inset = .{ .px = 8 } });
        const none = try l.wrapLabel(none_box, none_note, .small, .{});
        const avail_col = try l.column(halves, .{ .spacing = .half });
        const search = try l.field(avail_col, .{});
        const avail_stack = try l.stack(avail_col, .{ .expand = true });
        const avail = try l.list(avail_stack, 5, .{});
        const missing_note = "XKB's list of layouts was not found.";
        const missing_box = try l.column(avail_stack, .{ .inset = .{ .px = 8 } });
        const missing = try l.wrapLabel(missing_box, missing_note, .small, .{});

        const used_buttons = try l.row(halves, .{ .spacing = .half, .homogeneous = true });
        const remove = try l.button(used_buttons, "Remove", .{ .stretch = 1 });
        const up = try l.button(used_buttons, "Up", .{ .stretch = 1 });
        const down = try l.button(used_buttons, "Down", .{ .stretch = 1 });
        const add_row = try l.row(halves, .{});
        const add = try l.button(add_row, "Add", .{ .min_width = 6 * u.theme.metrics.line_height });
        const full_note = "XKB keeps four layouts at most.";
        const full = p.layouts.items.len >= max_layouts;
        const full_label = if (full) try l.wrapLabel(add_row, full_note, .small, .{ .expand = true }) else null;

        const switch_form = try l.form(halves, .{});
        const switch_row = try l.formRow(switch_form, option_groups[0].label);
        const switch_pop = try l.popUp(switch_row.row, p.optionItems(0).slice(), .{ .expand = true });

        // Special keys and key repeat, side by side.
        const lower = try l.grid(l.root, 2, .{ .homogeneous = true, .spacing = .wide, .expand = true });
        const keys = try l.group(lower, .{ .expand = true });
        const keys_form = try l.form(keys, .{});
        var key_rows: [option_groups.len]ui.Layout.FormRow = undefined;
        var key_pops: [option_groups.len]ui.Layout.Handle = undefined;
        for (1..option_groups.len) |i| {
            key_rows[i] = try l.formRow(keys_form, option_groups[i].label);
            key_pops[i] = try l.popUp(key_rows[i].row, p.optionItems(i).slice(), .{ .expand = true });
        }
        key_rows[0] = try l.formRow(keys_form, "Num Lock");
        key_pops[0] = try l.popUp(key_rows[0].row, &num_lock_names, .{ .expand = true });

        const right = try l.column(lower, .{ .spacing = .wide, .expand = true });
        const repeat = try l.group(right, .{ .expand = !p.has_backlight });
        const repeat_check = try l.checkBox(repeat, "Repeat held keys", .{});
        const repeat_form = try l.form(repeat, .{});
        const sliders = [_]struct { label: []const u8, key: []const u8, value: *f32, min: f32, max: f32, unit: []const u8 }{
            .{ .label = "Delay", .key = "KeyRepeatDelay", .value = &p.delay, .min = 100, .max = 2000, .unit = "ms" },
            .{ .label = "Rate", .key = "KeyRepeatRate", .value = &p.rate, .min = 1, .max = 100, .unit = "a second" },
        };
        const value_w = @max(u.labelWidth(small, "100 a second"), u.labelWidth(small, "2000 ms"));
        var slider_rows: [sliders.len]ui.Layout.FormRow = undefined;
        var slider_bars: [sliders.len]ui.Layout.Handle = undefined;
        var slider_values: [sliders.len]ui.Layout.Handle = undefined;
        for (sliders, 0..) |s, i| {
            slider_rows[i] = try l.formRow(repeat_form, s.label);
            slider_bars[i] = try l.slider(slider_rows[i].row, .{ .min_width = 4 * u.theme.metrics.line_height });
            slider_values[i] = try l.leaf(slider_rows[i].row, .fixed(value_w), .fixed(u.theme.metrics.small_height), .{ .@"align" = .center });
        }

        // The backlight, below key repeat, where the keyboard has one.
        const auto_text = "Adjust in low light";
        const auto_hint = "The light sensor lights it only in a dark room.";
        const off_hint = "without using the keyboard or mouse.";
        var off_buf: [8][]const u8 = undefined;
        const off_items = p.backlight_off.items(&off_buf);
        const Backlight = struct {
            group: ui.Layout.Handle,
            level: ui.Layout.FormRow,
            bar: ui.Layout.Handle,
            value: ui.Layout.Handle,
            auto: ?ui.Layout.Handle = null,
            auto_hint: ?ui.Layout.Handle = null,
            off: ui.Layout.FormRow,
            off_pop: ui.Layout.Handle,
            off_hint: ui.Layout.Handle,
        };
        const backlight: ?Backlight = if (p.has_backlight) blk: {
            const group = try l.group(right, .{ .expand = true });
            const form = try l.form(group, .{});
            const level = try l.formRow(form, "Brightness");
            const bar = try l.slider(level.row, .{ .min_width = 4 * u.theme.metrics.line_height });
            const value = try l.leaf(level.row, .fixed(value_w), .fixed(u.theme.metrics.small_height), .{ .@"align" = .center });
            var auto: ?ui.Layout.Handle = null;
            var hint: ?ui.Layout.Handle = null;
            if (p.has_sensor) {
                const pair = try l.column(group, .{ .spacing = .none });
                auto = try l.wrapCheckBox(pair, auto_text, .{});
                const indented = try l.row(pair, .{ .spacing = .none });
                _ = try l.leaf(indented, .fixed(App.noteIndent(u)), .{}, .{});
                hint = try l.wrapLabel(indented, auto_hint, .small, .{ .expand = true });
            }
            const off_form = try l.form(group, .{ .spacing = .half });
            const off = try l.formRow(off_form, "Turn off after");
            const off_pop = try l.popUp(off.row, off_items, .{ .expand = true });
            const off_hint_row = try l.formRow(off_form, "");
            break :blk .{
                .group = group,
                .level = level,
                .bar = bar,
                .value = value,
                .auto = auto,
                .auto_hint = hint,
                .off = off,
                .off_pop = off_pop,
                .off_hint = try l.wrapLabel(off_hint_row.row, off_hint, .small, .{ .expand = true }),
            };
        } else null;

        const status = try l.label(l.root, "", .small, .{});
        l.solve();

        // Painted and handled.
        u.frameBox(l.rect(layouts), "Layouts");
        _ = u.list(Id.of("kb-used", 0), l.rect(used), p.layouts.items.len, &p.used_list, Ui.delegate(p, drawUsed), .{});
        if (p.layouts.items.len == 0) u.label(l.rect(none), none_note, .{ .font = small, .wrap = true });
        const sel = p.used_list.selected;
        const n = p.layouts.items.len;
        if (u.button(Id.of("kb-remove", 0), l.rect(remove), "Remove", .{ .enabled = sel != null and sel.? < n })) {
            gpa.free(p.layouts.orderedRemove(sel.?));
            p.used_list.selected = if (p.layouts.items.len == 0) null else @min(sel.?, p.layouts.items.len - 1);
            p.saveLayouts(app);
        }
        if (u.button(Id.of("kb-up", 0), l.rect(up), "Up", .{ .enabled = sel != null and sel.? > 0 and sel.? < n })) {
            std.mem.swap([]u8, &p.layouts.items[sel.?], &p.layouts.items[sel.? - 1]);
            p.used_list.selected = sel.? - 1;
            p.saveLayouts(app);
        }
        if (u.button(Id.of("kb-down", 0), l.rect(down), "Down", .{ .enabled = sel != null and sel.? + 1 < n })) {
            std.mem.swap([]u8, &p.layouts.items[sel.?], &p.layouts.items[sel.? + 1]);
            p.used_list.selected = sel.? + 1;
            p.saveLayouts(app);
        }
        if (try u.textField(Id.of("kb-search", 0), &p.search, l.rect(search), .{ .placeholder = "Search layouts" }) == .edited) p.filter();
        const res = u.list(Id.of("kb-avail", 0), l.rect(avail), p.shown.items.len, &p.avail_list, Ui.delegate(p, drawAvail), .{});
        if (res.double_clicked) p.addSelected(app);
        if (p.all.items.len == 0) u.label(l.rect(missing), missing_note, .{ .font = small, .wrap = true });
        if (u.button(Id.of("kb-add", 0), l.rect(add), "Add", .{ .enabled = p.avail_list.selected != null and !full })) p.addSelected(app);
        if (full_label) |h| u.label(l.rect(h), full_note, .{ .font = small, .wrap = true });
        try p.optionPopUp(app, 0, l.rect(switch_row.label), l.rect(switch_pop));

        u.frameBox(l.rect(keys), "Special keys");
        for (1..option_groups.len) |i| try p.optionPopUp(app, i, l.rect(key_rows[i].label), l.rect(key_pops[i]));
        u.label(l.rect(key_rows[0].label), "Num Lock", .{});
        if (try u.popUp(Id.of("kb-numlock", 0), l.rect(key_pops[0]), &p.num_lock, .{ .items = &num_lock_names }))
            p.saved(app.store.write("NumLock", num_lock_values[p.num_lock]));

        u.frameBox(l.rect(repeat), "Key repeat");
        if (u.checkBox(Id.of("kb-repeat", 0), l.rect(repeat_check), "Repeat held keys", &p.repeat)) p.saved(app.store.writeBool("KeyRepeat", p.repeat));
        var buf: [32]u8 = undefined;
        for (sliders, 0..) |s, i| {
            const color = if (p.repeat) u.theme.palette.black else u.theme.palette.dark_gray;
            u.label(l.rect(slider_rows[i].label), s.label, .{ .color = color });
            const txt = std.fmt.bufPrint(&buf, "{d} {s}", .{ @as(i32, @intFromFloat(@round(s.value.*))), s.unit }) catch "";
            u.label(l.rect(slider_values[i]), txt, .{ .font = small });
            if (u.settingSlider(Id.of(s.key, 0), l.rect(slider_bars[i]), s.value, .{ .min = s.min, .max = s.max })) p.saved(app.store.writeInt(s.key, @intFromFloat(@round(s.value.*))));
        }

        if (backlight) |b| {
            u.frameBox(l.rect(b.group), "Backlight");
            u.label(l.rect(b.level.label), "Brightness", .{});
            const pct = std.fmt.bufPrint(&buf, "{d}%", .{@as(i32, @intFromFloat(@round(p.backlight)))}) catch "";
            u.label(l.rect(b.value), pct, .{ .font = small });
            if (u.settingSlider(Id.of("KeyboardBacklight", 0), l.rect(b.bar), &p.backlight, .{ .min = 0, .max = 100 }))
                p.saved(app.store.writeInt("KeyboardBacklight", @intFromFloat(@round(p.backlight))));
            if (b.auto) |h| if (u.checkBox(Id.of("kb-bl-auto", 0), l.rect(h), auto_text, &p.backlight_auto))
                p.saved(app.store.writeBool("KeyboardBacklightAuto", p.backlight_auto));
            if (b.auto_hint) |h| u.label(l.rect(h), auto_hint, .{ .font = small, .wrap = true });
            u.label(l.rect(b.off.label), "Turn off after", .{});
            if (try u.popUp(Id.of("kb-bl-off", 0), l.rect(b.off_pop), &p.backlight_off_sel, .{ .items = off_items })) if (p.backlight_off_sel < backlight_off_values.len) {
                p.saved(app.store.writeInt("KeyboardBacklightIdleDelay", backlight_off_values[p.backlight_off_sel]));
                p.backlight_off_sel = p.backlight_off.index(backlight_off_values[p.backlight_off_sel]);
            };
            u.label(l.rect(b.off_hint), off_hint, .{ .font = small, .wrap = true });
        }

        const note = if (p.status.len > 0) p.status else "Changes apply at once to every keyboard.";
        u.label(l.rect(status), note, .{ .font = small, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else null });
    }

    const Items = struct {
        buf: [8][]const u8 = undefined,
        len: usize = 0,
        fn slice(it: *const Items) []const []const u8 {
            return it.buf[0..it.len];
        }
    };

    /// One of `option_groups`' choices, with "Other" when the option set
    /// is one the page does not offer.
    fn optionItems(p: *const Page, i: usize) Items {
        const g = option_groups[i];
        var it: Items = .{};
        @memcpy(it.buf[0..g.names.len], g.names);
        it.len = g.names.len;
        if (p.option_choice[i] == g.values.len) {
            it.buf[it.len] = "Other";
            it.len += 1;
        }
        return it;
    }

    /// The pop-up for one of `option_groups` and its label.
    fn optionPopUp(p: *Page, app: *App, i: usize, label_r: Rect, r: Rect) !void {
        const u = &app.ui;
        const g = option_groups[i];
        const items = p.optionItems(i);
        u.label(label_r, g.label, .{});
        if (try u.popUp(Id.of("kb-option", i), r, &p.option_choice[i], .{ .items = items.slice() })) {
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
