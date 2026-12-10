//! Mouse & Touchpad: the pointer settings GNOME's Mouse & Touchpad panel
//! and KDE's Mouse and Touchpad pages set, which WayStep gives every
//! mouse and touchpad through libinput: the primary button and
//! double-click delay; each kind's speed, acceleration, scrolling speed
//! and direction and middle click; and the touchpad's tapping, scrolling
//! and clicking. A setting a device lacks is left alone on that device.

const std = @import("std");
const toolkit = @import("toolkit");
const wings = toolkit.wings;
const ui_mod = @import("../ui.zig");
const Ui = ui_mod.Ui;
const Rect = ui_mod.Rect;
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
        return p;
    }

    fn saved(p: *Page, r: anyerror!void) void {
        p.status = if (r) |_| "" else |_| "Could not save the setting.";
    }

    /// A slider with its label and the names of its ends. Returns true
    /// when the value should be saved.
    fn slider(app: *App, wid: ui_mod.Id, x: i32, y: i32, w: i32, label: []const u8, ends: [2][]const u8, value: *f32, min: f32, max: f32) bool {
        const u = &app.ui;
        u.label(.{ .x = x, .y = y + 3, .w = 90, .h = 16 }, label, .{});
        const r: Rect = .{ .x = x + 92, .y = y, .w = w - 92, .h = 20 };
        const save = u.settingSlider(wid, r, value, min, max);
        u.label(.{ .x = r.x, .y = y + 22, .w = 60, .h = 12 }, ends[0], .{ .font = u.small_font });
        u.label(.{ .x = r.x + r.w - 60, .y = y + 22, .w = 60, .h = 12 }, ends[1], .{ .font = u.small_font, .alignment = .right });
        return save;
    }

    /// Speed, acceleration and scrolling speed; returns the y below them.
    fn motion(p: *Page, app: *App, m: *Motion, x: i32, y: i32, w: i32) i32 {
        if (slider(app, Ui.id(m.speed_key, 0), x, y, w, "Speed", .{ "Slow", "Fast" }, &m.speed, -100, 100))
            p.saved(app.store.writeInt(m.speed_key, @intFromFloat(@round(m.speed))));
        if (app.ui.checkBox(Ui.id(m.accel_key, 0), .{ .x = x + 92, .y = y + 38, .w = w - 92, .h = 20 }, "Acceleration", &m.accel))
            p.saved(app.store.write(m.accel_key, accel_values[@intFromBool(!m.accel)]));
        if (slider(app, Ui.id(m.scroll_key, 0), x, y + 66, w, "Scroll speed", .{ "Slow", "Fast" }, &m.scroll, -2, 2))
            p.saved(app.store.writeInt(m.scroll_key, @intFromFloat(@round(100 * std.math.exp2(m.scroll)))));
        return y + 104;
    }

    fn switches(p: *Page, app: *App, comptime list: []const Switch, on: []bool, x: i32, y: i32, w: i32) i32 {
        for (list, 0..) |sw, i| {
            const r: Rect = .{ .x = x, .y = y + @as(i32, @intCast(i)) * 24, .w = w, .h = 20 };
            if (app.ui.checkBox(Ui.id(sw.key, 0), r, sw.label, &on[i])) p.saved(app.store.writeBool(sw.key, on[i]));
        }
        return y + 24 * @as(i32, list.len);
    }

    fn choice(p: *Page, app: *App, ch: Choice, sel: *usize, x: i32, y: i32, w: i32) void {
        app.ui.label(.{ .x = x, .y = y + 3, .w = 98, .h = 16 }, ch.label, .{});
        if (app.ui.popUp(Ui.id(ch.key, 0), .{ .x = x + 100, .y = y, .w = w - 100, .h = 22 }, ch.names, sel, true))
            p.saved(app.store.write(ch.key, ch.values[sel.*]));
    }

    pub fn pass(p: *Page, app: *App, area: Rect) void {
        const u = &app.ui;

        // The primary button and whether the touchpad is used.
        const gr: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = 52 };
        u.frameBox(gr, "General");
        u.label(.{ .x = gr.x + 12, .y = gr.y + 23, .w = 104, .h = 16 }, "Primary button", .{});
        if (u.radio(Ui.id("primary", 0), .{ .x = gr.x + 118, .y = gr.y + 20, .w = 64, .h = 20 }, "Left", !p.left_handed)) {
            p.left_handed = false;
            p.saved(app.store.writeBool("LeftHanded", false));
        }
        if (u.radio(Ui.id("primary", 1), .{ .x = gr.x + 184, .y = gr.y + 20, .w = 70, .h = 20 }, "Right", p.left_handed)) {
            p.left_handed = true;
            p.saved(app.store.writeBool("LeftHanded", true));
        }
        p.choice(app, touchpad_mode, &p.touchpad_mode, gr.x + gr.w - 282, gr.y + 19, 270);

        const top = gr.y + gr.h + 12;
        const h = area.y + area.h - top - 18;
        const half = @divTrunc(area.w - 12, 2);

        // The mouse.
        const mr: Rect = .{ .x = area.x, .y = top, .w = half, .h = h };
        u.frameBox(mr, "Mouse");
        const mx = mr.x + 12;
        const mw = mr.w - 24;
        var y = p.motion(app, &p.mouse, mx, mr.y + 22, mw);
        y = p.switches(app, &mouse_switches, &p.mouse_on, mx, y, mw) + 12;
        if (slider(app, Ui.id("double-click", 0), mx, y, mw, "Double-click", .{ "Short", "Long" }, &p.double_click, 100, 1000))
            p.saved(app.store.writeInt("DoubleClickTime", @intFromFloat(@round(p.double_click))));
        u.label(.{ .x = mx, .y = y + 40, .w = mw, .h = 28 }, "How long a double click may take, in WayStep's title bars, menus and icons.", .{ .font = u.small_font, .wrap = true });

        // The touchpad.
        const tr: Rect = .{ .x = area.x + half + 12, .y = top, .w = area.w - half - 12, .h = h };
        u.frameBox(tr, "Touchpad");
        const tx = tr.x + 12;
        const tw = tr.w - 24;
        y = p.motion(app, &p.touchpad, tx, tr.y + 22, tw);
        y = p.switches(app, &touchpad_switches, &p.touchpad_on, tx, y, tw) + 4;
        for (touchpad_choices, 0..) |ch, i| {
            p.choice(app, ch, &p.touchpad_choice[i], tx, y, tw);
            y += 28;
        }

        const note = if (p.status.len > 0) p.status else "Changes apply at once to every mouse and touchpad, also ones plugged in later.";
        u.label(.{ .x = area.x, .y = area.y + area.h - 14, .w = area.w, .h = 14 }, note, .{ .font = u.small_font, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else wings.black });
    }
};
