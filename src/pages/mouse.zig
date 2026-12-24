//! Mouse & Touchpad: the pointer settings GNOME's Mouse & Touchpad panel
//! and KDE's Mouse and Touchpad pages set, which WayStep gives every
//! mouse and touchpad through libinput: the primary button and
//! double-click delay; each kind's speed, acceleration, scrolling speed
//! and direction and middle click; and the touchpad's tapping, scrolling
//! and clicking. A setting a device lacks is left alone on that device.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;

/// A yes-or-no setting: its key, its label and WayStep's default.
const Switch = struct { key: []const u8, label: []const u8, default: bool };

const mouse_switches = [_]Switch{
    .{ .key = "MouseNaturalScroll", .label = "Natural scrolling", .default = false },
    .{ .key = "MouseMiddleEmulation", .label = "Middle click with both buttons", .default = false },
};
const touchpad_switches = [_]Switch{
    .{ .key = "TouchpadTapToClick", .label = "Tap to click", .default = true },
    .{ .key = "TouchpadTapAndDrag", .label = "Tap and drag", .default = true },
    .{ .key = "TouchpadDragLock", .label = "Drag lock", .default = false },
    .{ .key = "TouchpadNaturalScroll", .label = "Natural scrolling", .default = true },
    .{ .key = "TouchpadMiddleEmulation", .label = "Middle click with both buttons", .default = false },
    .{ .key = "TouchpadDisableWhileTyping", .label = "Disable while typing", .default = true },
};

/// A setting with several values: its key, the values WayStep reads, and
/// their names here.
const Choice = struct { key: []const u8, label: []const u8, values: []const []const u8, names: []const []const u8 };

const touchpad_mode: Choice = .{ .key = "Touchpad", .label = "Touchpad", .values = &.{ "Enabled", "Disabled", "DisabledWithMouse" }, .names = &.{ "On", "Off", "Off with a mouse" } };
const touchpad_choices = [_]Choice{
    .{ .key = "TouchpadScrollMethod", .label = "Scrolling", .values = &.{ "TwoFinger", "Edge", "None" }, .names = &.{ "Two fingers", "Edge", "Off" } },
    .{ .key = "TouchpadClickMethod", .label = "Right click", .values = &.{ "Default", "Fingers", "Areas" }, .names = &.{ "Default", "Two fingers", "Bottom right" } },
    .{ .key = "TouchpadTapButtons", .label = "Two-finger tap", .values = &.{ "LRM", "LMR" }, .names = &.{ "Right click", "Middle click" } },
};

/// What a four-finger swipe each way does, with WayStep's defaults.
const swipe_values = [_][]const u8{ "Overview", "TileWindows", "NextWorkspace", "PreviousWorkspace", "None" };
const swipe_names = [_][]const u8{ "Window overview", "Tile windows", "Next workspace", "Previous workspace", "Nothing" };
const Swipe = struct { key: []const u8, label: []const u8, default: usize };
const swipes = [_]Swipe{
    .{ .key = "SwipeUpAction", .label = "Swipe up", .default = 0 },
    .{ .key = "SwipeDownAction", .label = "Swipe down", .default = 1 },
    .{ .key = "SwipeLeftAction", .label = "Swipe left", .default = 2 },
    .{ .key = "SwipeRightAction", .label = "Swipe right", .default = 3 },
};

const accel_values = [_][]const u8{ "Adaptive", "Flat" };

/// A pointer kind's speed, acceleration and scrolling speed.
const Motion = struct {
    speed_key: []const u8,
    accel_key: []const u8,
    scroll_key: []const u8,
    speed: f32,
    accel: bool,
    /// log2 of the scrolling speed's factor: -2 (a quarter) to 2 (four
    /// times), saved as a percentage.
    scroll: f32,

    fn read(app: *App, speed_key: []const u8, accel_key: []const u8, scroll_key: []const u8) Motion {
        const s = &app.store;
        const pct = std.math.clamp(s.readInt(scroll_key, 100), 25, 400);
        return .{
            .speed_key = speed_key,
            .accel_key = accel_key,
            .scroll_key = scroll_key,
            .speed = @floatFromInt(std.math.clamp(s.readInt(speed_key, 0), -100, 100)),
            .accel = s.readChoice(accel_key, &accel_values, 0) == 0,
            .scroll = std.math.log2(@as(f32, @floatFromInt(pct)) / 100),
        };
    }
};

pub const Page = struct {
    left_handed: bool,
    /// Milliseconds.
    double_click: f32,
    mouse: Motion,
    touchpad: Motion,
    mouse_on: [mouse_switches.len]bool = undefined,
    touchpad_on: [touchpad_switches.len]bool = undefined,
    touchpad_mode: usize,
    touchpad_choice: [touchpad_choices.len]usize = undefined,
    swipe: [swipes.len]usize = undefined,
    status: []const u8 = "",

    pub fn init(app: *App) Page {
        const s = &app.store;
        var p: Page = .{
            .left_handed = s.readBool("LeftHanded", false),
            .double_click = @floatFromInt(std.math.clamp(s.readInt("DoubleClickTime", 250), 100, 1000)),
            .mouse = .read(app, "MouseSpeed", "MouseAcceleration", "MouseScrollSpeed"),
            .touchpad = .read(app, "TouchpadSpeed", "TouchpadAcceleration", "TouchpadScrollSpeed"),
            .touchpad_mode = s.readChoice(touchpad_mode.key, touchpad_mode.values, 0),
        };
        for (mouse_switches, 0..) |sw, i| p.mouse_on[i] = s.readBool(sw.key, sw.default);
        for (touchpad_switches, 0..) |sw, i| p.touchpad_on[i] = s.readBool(sw.key, sw.default);
        for (touchpad_choices, 0..) |ch, i| p.touchpad_choice[i] = s.readChoice(ch.key, ch.values, 0);
        for (swipes, 0..) |sw, i| p.swipe[i] = s.readChoice(sw.key, &swipe_values, sw.default);
        return p;
    }

    fn saved(p: *Page, r: anyerror!void) void {
        p.status = if (r) |_| "" else |_| "Could not save the setting.";
    }

    const Handle = ui.Layout.Handle;

    /// A slider in a group's grid: its label, and the names of its ends
    /// below it.
    const SliderItems = struct { label: Handle, bar: Handle, ends: [2]Handle };

    /// Adds a slider labelled `text` to grid `g` at `row.*`, and its ends'
    /// names in the row below; `row.*` moves past them.
    fn addSlider(l: *ui.Layout, g: Handle, row: *u16, text: []const u8, ends: [2][]const u8) !SliderItems {
        const label = try l.label(g, text, .normal, .{ .at = .{ .column = 0, .row = row.* } });
        const bar = try l.slider(g, .{ .expand = true, .at = .{ .column = 1, .row = row.* } });
        const below = try l.row(g, .{ .spacing = .none, .at = .{ .column = 1, .row = row.* + 1 } });
        const a = try l.label(below, ends[0], .small, .{});
        _ = try l.glue(below);
        const b = try l.label(below, ends[1], .small, .{});
        row.* += 2;
        return .{ .label = label, .bar = bar, .ends = .{ a, b } };
    }

    /// A slider with its label and the names of its ends. Returns true
    /// when the value should be saved.
    fn slider(app: *App, l: *const ui.Layout, wid: ui.Id, s: SliderItems, text: []const u8, ends: [2][]const u8, value: *f32, min: f32, max: f32) bool {
        const u = &app.ui;
        u.label(l.rect(s.label), text, .{});
        const save = u.settingSlider(wid, l.rect(s.bar), value, .{ .min = min, .max = max });
        u.label(l.rect(s.ends[0]), ends[0], .{ .font = u.theme.small });
        u.label(l.rect(s.ends[1]), ends[1], .{ .font = u.theme.small, .alignment = .right });
        return save;
    }

    const MotionItems = struct { speed: SliderItems, accel: Handle, scroll: SliderItems };

    /// Speed, acceleration and scrolling speed in grid `g` from `row.*`.
    fn addMotion(l: *ui.Layout, g: Handle, row: *u16) !MotionItems {
        const speed = try addSlider(l, g, row, "Speed", .{ "Slow", "Fast" });
        const accel = try l.checkBox(g, "Acceleration", .{ .at = .{ .column = 1, .row = row.* } });
        row.* += 1;
        return .{ .speed = speed, .accel = accel, .scroll = try addSlider(l, g, row, "Scroll speed", .{ "Slow", "Fast" }) };
    }

    fn motion(p: *Page, app: *App, l: *const ui.Layout, m: *Motion, h: MotionItems) void {
        const u = &app.ui;
        if (slider(app, l, Id.of(m.speed_key, 0), h.speed, "Speed", .{ "Slow", "Fast" }, &m.speed, -100, 100))
            p.saved(app.store.writeInt(m.speed_key, @intFromFloat(@round(m.speed))));
        if (u.checkBox(Id.of(m.accel_key, 0), l.rect(h.accel), "Acceleration", &m.accel))
            p.saved(app.store.write(m.accel_key, accel_values[@intFromBool(!m.accel)]));
        if (slider(app, l, Id.of(m.scroll_key, 0), h.scroll, "Scroll speed", .{ "Slow", "Fast" }, &m.scroll, -2, 2))
            p.saved(app.store.writeInt(m.scroll_key, @intFromFloat(@round(100 * std.math.exp2(m.scroll)))));
    }

    /// Check boxes across grid `g` from `row.*`, into `out`.
    fn addSwitches(l: *ui.Layout, g: Handle, row: *u16, comptime list: []const Switch, out: []Handle) !void {
        for (list, out) |sw, *h| {
            h.* = try l.wrapCheckBox(g, sw.label, .{ .at = .{ .column = 0, .row = row.* }, .span = .{ .columns = 2 } });
            row.* += 1;
        }
    }

    fn switches(p: *Page, app: *App, l: *const ui.Layout, comptime list: []const Switch, on: []bool, h: []const Handle) void {
        for (list, 0..) |sw, i| {
            if (app.ui.checkBox(Id.of(sw.key, 0), l.rect(h[i]), sw.label, &on[i])) p.saved(app.store.writeBool(sw.key, on[i]));
        }
    }

    fn choice(p: *Page, app: *App, ch: Choice, sel: *usize, label: Rect, r: Rect) !void {
        const u = &app.ui;
        u.label(label, ch.label, .{});
        if (try u.popUp(Id.of(ch.key, 0), r, sel, .{ .items = ch.names }))
            p.saved(app.store.write(ch.key, ch.values[sel.*]));
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        var l = try u.layout(area, .{ .spacing = .wide });

        // The primary button and whether the touchpad is used: on one row
        // when they fit, else in a form.
        const general = try l.group(l.root, .{});
        const arrangements = try l.either(general, .{});
        var primary: [2]Handle = undefined;
        var left: [2]Handle = undefined;
        var right: [2]Handle = undefined;
        var mode_label: [2]Handle = undefined;
        var mode_pop: [2]Handle = undefined;
        {
            const one = try l.row(arrangements, .{});
            primary[0] = try l.label(one, "Primary button", .normal, .{});
            left[0] = try l.checkBox(one, "Left", .{});
            right[0] = try l.checkBox(one, "Right", .{});
            _ = try l.glue(one);
            mode_label[0] = try l.label(one, touchpad_mode.label, .normal, .{});
            mode_pop[0] = try l.popUp(one, touchpad_mode.names, .{ .min_width = 170 });
        }
        {
            const form = try l.form(arrangements, .{});
            const pr = try l.formRow(form, "Primary button");
            primary[1] = pr.label;
            const radios = try l.row(pr.row, .{ .@"align" = .start });
            left[1] = try l.checkBox(radios, "Left", .{});
            right[1] = try l.checkBox(radios, "Right", .{});
            const mr = try l.formRow(form, touchpad_mode.label);
            mode_label[1] = mr.label;
            mode_pop[1] = try l.popUp(mr.row, touchpad_mode.names, .{ .min_width = 170 });
        }

        // The mouse and the touchpad side by side, filling the page's
        // height.
        const kinds = try l.grid(l.root, 2, .{ .homogeneous = true, .spacing = .wide, .expand = true });
        const mouse = try l.group(kinds, .{ .expand = true });
        const mg = try l.grid(mouse, 2, .{ .spacing = .half });
        var row: u16 = 0;
        const mouse_motion = try addMotion(&l, mg, &row);
        var mouse_checks: [mouse_switches.len]Handle = undefined;
        try addSwitches(&l, mg, &row, &mouse_switches, &mouse_checks);
        _ = try l.leaf(mg, .{}, .fixed(u.theme.metrics.item_spacing), .{ .at = .{ .column = 0, .row = row } });
        row += 1;
        const double_click = try addSlider(&l, mg, &row, "Double-click", .{ "Short", "Long" });
        const dc = "How long a double click may take, in WayStep's title bars, menus and icons.";
        const dc_label = try l.wrapLabel(mg, dc, .small, .{ .at = .{ .column = 0, .row = row }, .span = .{ .columns = 2 } });

        const touchpad = try l.group(kinds, .{ .expand = true });
        const tg = try l.grid(touchpad, 2, .{ .spacing = .half });
        row = 0;
        const touchpad_motion = try addMotion(&l, tg, &row);
        var touchpad_checks: [touchpad_switches.len]Handle = undefined;
        try addSwitches(&l, tg, &row, &touchpad_switches, &touchpad_checks);
        var choice_labels: [touchpad_choices.len]Handle = undefined;
        var choice_pops: [touchpad_choices.len]Handle = undefined;
        for (touchpad_choices, 0..) |ch, i| {
            choice_labels[i] = try l.label(tg, ch.label, .normal, .{ .at = .{ .column = 0, .row = row } });
            choice_pops[i] = try l.popUp(tg, ch.names, .{ .expand = true, .at = .{ .column = 1, .row = row } });
            row += 1;
        }

        // What four-finger swipes do, two directions to a row.
        const gestures = try l.group(l.root, .{});
        const gg = try l.grid(gestures, 4, .{ .spacing = .half });
        var swipe_labels: [swipes.len]Handle = undefined;
        var swipe_pops: [swipes.len]Handle = undefined;
        for (swipes, 0..) |sw, i| {
            const at_col: u16 = @intCast(i % 2 * 2);
            const at_row: u16 = @intCast(i / 2);
            swipe_labels[i] = try l.label(gg, sw.label, .normal, .{ .at = .{ .column = at_col, .row = at_row } });
            swipe_pops[i] = try l.popUp(gg, &swipe_names, .{ .expand = true, .at = .{ .column = at_col + 1, .row = at_row } });
        }

        // A note across the page's foot.
        const note = if (p.status.len > 0) p.status else "Changes apply at once to every mouse and touchpad, also ones plugged in later.";
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();

        // Painted and handled.
        const k = l.chosen(arrangements);
        u.frameBox(l.rect(general), "General");
        u.label(l.rect(primary[k]), "Primary button", .{});
        if (u.radio(Id.of("primary", 0), l.rect(left[k]), "Left", !p.left_handed)) {
            p.left_handed = false;
            p.saved(app.store.writeBool("LeftHanded", false));
        }
        if (u.radio(Id.of("primary", 1), l.rect(right[k]), "Right", p.left_handed)) {
            p.left_handed = true;
            p.saved(app.store.writeBool("LeftHanded", true));
        }
        try p.choice(app, touchpad_mode, &p.touchpad_mode, l.rect(mode_label[k]), l.rect(mode_pop[k]));

        u.frameBox(l.rect(mouse), "Mouse");
        p.motion(app, &l, &p.mouse, mouse_motion);
        p.switches(app, &l, &mouse_switches, &p.mouse_on, &mouse_checks);
        if (slider(app, &l, Id.of("double-click", 0), double_click, "Double-click", .{ "Short", "Long" }, &p.double_click, 100, 1000))
            p.saved(app.store.writeInt("DoubleClickTime", @intFromFloat(@round(p.double_click))));
        u.label(l.rect(dc_label), dc, .{ .font = u.theme.small, .wrap = true });

        u.frameBox(l.rect(touchpad), "Touchpad");
        p.motion(app, &l, &p.touchpad, touchpad_motion);
        p.switches(app, &l, &touchpad_switches, &p.touchpad_on, &touchpad_checks);
        for (touchpad_choices, 0..) |ch, i| try p.choice(app, ch, &p.touchpad_choice[i], l.rect(choice_labels[i]), l.rect(choice_pops[i]));

        u.frameBox(l.rect(gestures), "Four-Finger Swipes");
        for (swipes, 0..) |sw, i| {
            u.label(l.rect(swipe_labels[i]), sw.label, .{});
            if (try u.popUp(Id.of(sw.key, 0), l.rect(swipe_pops[i]), &p.swipe[i], .{ .items = &swipe_names }))
                p.saved(app.store.write(sw.key, swipe_values[p.swipe[i]]));
        }

        u.label(l.rect(note_label), note, .{ .font = u.theme.small, .wrap = true, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else null });
    }
};
