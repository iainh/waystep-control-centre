//! Mouse & Touchpad: the pointer settings GNOME's Mouse & Touchpad panel
//! and KDE's Mouse and Touchpad pages set, which WayStep gives every
//! mouse and touchpad through libinput: the primary button, each kind's
//! speed and scrolling direction, the mouse's acceleration and middle
//! click, and the touchpad's tapping, scrolling and clicking. A setting a
//! device lacks is left alone on that device.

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
    .{ .key = "TouchpadDisableWhileTyping", .label = "Disable while typing", .default = true },
};

/// A setting with several values: its key, the values WayStep reads, and
/// their names here.
const Choice = struct { key: []const u8, label: []const u8, values: []const []const u8, names: []const []const u8 };

const touchpad_choices = [_]Choice{
    .{ .key = "Touchpad", .label = "Touchpad", .values = &.{ "Enabled", "Disabled", "DisabledWithMouse" }, .names = &.{ "On", "Off", "Off with a mouse" } },
    .{ .key = "TouchpadScrollMethod", .label = "Scrolling", .values = &.{ "TwoFinger", "Edge", "None" }, .names = &.{ "Two fingers", "Edge", "Off" } },
    .{ .key = "TouchpadClickMethod", .label = "Right click", .values = &.{ "Default", "Fingers", "Areas" }, .names = &.{ "Default", "Two fingers", "Bottom right" } },
};

pub const Page = struct {
    left_handed: bool,
    mouse_speed: f32,
    mouse_accel: bool,
    touchpad_speed: f32,
    mouse_on: [mouse_switches.len]bool = undefined,
    touchpad_on: [touchpad_switches.len]bool = undefined,
    touchpad_choice: [touchpad_choices.len]usize = undefined,
    status: []const u8 = "",

    pub fn init(app: *App) Page {
        const s = &app.store;
        var p: Page = .{
            .left_handed = s.readBool("LeftHanded", false),
            .mouse_speed = @floatFromInt(std.math.clamp(s.readInt("MouseSpeed", 0), -100, 100)),
            .mouse_accel = s.readChoice("MouseAcceleration", &.{ "Adaptive", "Flat" }, 0) == 0,
            .touchpad_speed = @floatFromInt(std.math.clamp(s.readInt("TouchpadSpeed", 0), -100, 100)),
        };
        for (mouse_switches, 0..) |sw, i| p.mouse_on[i] = s.readBool(sw.key, sw.default);
        for (touchpad_switches, 0..) |sw, i| p.touchpad_on[i] = s.readBool(sw.key, sw.default);
        for (touchpad_choices, 0..) |ch, i| p.touchpad_choice[i] = s.readChoice(ch.key, ch.values, 0);
        return p;
    }

    fn saved(p: *Page, r: anyerror!void) void {
        p.status = if (r) |_| "" else |_| "Could not save the setting.";
    }

    /// A speed slider from slow to fast, with its label.
    fn speed(p: *Page, app: *App, wid: ui_mod.Id, x: i32, y: i32, w: i32, key: []const u8, value: *f32) void {
        const u = &app.ui;
        u.label(.{ .x = x, .y = y + 3, .w = 90, .h = 16 }, "Speed", .{});
        const r: Rect = .{ .x = x + 92, .y = y, .w = w - 92, .h = 20 };
        if (u.settingSlider(wid, r, value, -100, 100)) p.saved(app.store.writeInt(key, @intFromFloat(@round(value.*))));
        u.label(.{ .x = r.x, .y = y + 22, .w = 60, .h = 12 }, "Slow", .{ .font = u.small_font });
        u.label(.{ .x = r.x + r.w - 60, .y = y + 22, .w = 60, .h = 12 }, "Fast", .{ .font = u.small_font, .alignment = .right });
    }

    fn switches(p: *Page, app: *App, comptime list: []const Switch, on: []bool, x: i32, y: i32, w: i32) void {
        for (list, 0..) |sw, i| {
            const r: Rect = .{ .x = x, .y = y + @as(i32, @intCast(i)) * 24, .w = w, .h = 20 };
            if (app.ui.checkBox(Ui.id(sw.key, 0), r, sw.label, &on[i])) p.saved(app.store.writeBool(sw.key, on[i]));
        }
    }

    pub fn pass(p: *Page, app: *App, area: Rect) void {
        const u = &app.ui;

        // The primary button, for both.
        const gr: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = 52 };
        u.frameBox(gr, "General");
        u.label(.{ .x = gr.x + 12, .y = gr.y + 23, .w = 110, .h = 16 }, "Primary button", .{});
        if (u.radio(Ui.id("primary", 0), .{ .x = gr.x + 130, .y = gr.y + 20, .w = 80, .h = 20 }, "Left", !p.left_handed)) {
            p.left_handed = false;
            p.saved(app.store.writeBool("LeftHanded", false));
        }
        if (u.radio(Ui.id("primary", 1), .{ .x = gr.x + 220, .y = gr.y + 20, .w = 80, .h = 20 }, "Right", p.left_handed)) {
            p.left_handed = true;
            p.saved(app.store.writeBool("LeftHanded", true));
        }

        const top = gr.y + gr.h + 12;
        const h = area.y + area.h - top - 18;
        const half = @divTrunc(area.w - 12, 2);

        // The mouse.
        const mr: Rect = .{ .x = area.x, .y = top, .w = half, .h = h };
        u.frameBox(mr, "Mouse");
        const mx = mr.x + 12;
        const mw = mr.w - 24;
        p.speed(app, Ui.id("mouse-speed", 0), mx, mr.y + 22, mw, "MouseSpeed", &p.mouse_speed);
        if (u.checkBox(Ui.id("mouse-accel", 0), .{ .x = mx, .y = mr.y + 64, .w = mw, .h = 20 }, "Acceleration", &p.mouse_accel))
            p.saved(app.store.write("MouseAcceleration", if (p.mouse_accel) "Adaptive" else "Flat"));
        p.switches(app, &mouse_switches, &p.mouse_on, mx, mr.y + 88, mw);
        u.label(.{ .x = mx, .y = mr.y + 88 + 24 * @as(i32, mouse_switches.len) + 8, .w = mw, .h = 40 }, "Without acceleration the pointer moves as far as the mouse does, as games and drawing want.", .{ .font = u.small_font, .wrap = true });

        // The touchpad.
        const tr: Rect = .{ .x = area.x + half + 12, .y = top, .w = area.w - half - 12, .h = h };
        u.frameBox(tr, "Touchpad");
        const tx = tr.x + 12;
        const tw = tr.w - 24;
        var y = tr.y + 22;
        for (touchpad_choices, 0..) |ch, i| {
            // The device first; how it scrolls and clicks last.
            if (i == 1) {
                p.speed(app, Ui.id("touchpad-speed", 0), tx, y, tw, "TouchpadSpeed", &p.touchpad_speed);
                y += 42;
                p.switches(app, &touchpad_switches, &p.touchpad_on, tx, y, tw);
                y += 24 * @as(i32, touchpad_switches.len) + 6;
            }
            u.label(.{ .x = tx, .y = y + 3, .w = 90, .h = 16 }, ch.label, .{});
            if (u.popUp(Ui.id(ch.key, 0), .{ .x = tx + 92, .y = y, .w = tw - 92, .h = 22 }, ch.names, &p.touchpad_choice[i], true))
                p.saved(app.store.write(ch.key, ch.values[p.touchpad_choice[i]]));
            y += 30;
        }

        const note = if (p.status.len > 0) p.status else "Changes apply at once to every mouse and touchpad, also ones plugged in later.";
        u.label(.{ .x = area.x, .y = area.y + area.h - 14, .w = area.w, .h = 14 }, note, .{ .font = u.small_font, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else wings.black });
    }
};
