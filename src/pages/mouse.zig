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

    /// The width of a slider's label column.
    fn sliderLabelW(u: *Ui) i32 {
        return @max(92, u.labelsW(&.{ "Speed", "Scroll speed", "Double-click" }) + 2);
    }

    /// The height of a slider with the names of its ends below it.
    fn sliderH(u: *Ui) i32 {
        return u.rowH() + 2 + u.smallH() + 2;
    }

    /// A slider with its label and the names of its ends. Returns true
    /// when the value should be saved.
    fn slider(app: *App, wid: ui_mod.Id, x: i32, y: i32, w: i32, label: []const u8, ends: [2][]const u8, value: *f32, min: f32, max: f32) bool {
        const u = &app.ui;
        const lw = sliderLabelW(u);
        const sh = u.rowH();
        u.label(.{ .x = x, .y = y + @divTrunc(sh - u.lineH(), 2) + 1, .w = lw - 2, .h = u.lineH() }, label, .{});
        const r: Rect = .{ .x = x + lw, .y = y, .w = w - lw, .h = sh };
        const save = u.settingSlider(wid, r, value, min, max);
        const ew = @min(@divTrunc(r.w, 2), @max(60, @max(u.labelW(u.small_font, ends[0]), u.labelW(u.small_font, ends[1]))));
        u.label(.{ .x = r.x, .y = y + sh + 2, .w = ew, .h = u.smallH() }, ends[0], .{ .font = u.small_font });
        u.label(.{ .x = r.x + r.w - ew, .y = y + sh + 2, .w = ew, .h = u.smallH() }, ends[1], .{ .font = u.small_font, .alignment = .right });
        return save;
    }

    /// Speed, acceleration and scrolling speed; returns the y below them.
    fn motion(p: *Page, app: *App, m: *Motion, x: i32, y: i32, w: i32) i32 {
        const u = &app.ui;
        const lw = sliderLabelW(u);
        const ay = y + sliderH(u);
        if (slider(app, Ui.id(m.speed_key, 0), x, y, w, "Speed", .{ "Slow", "Fast" }, &m.speed, -100, 100))
            p.saved(app.store.writeInt(m.speed_key, @intFromFloat(@round(m.speed))));
        // Under the slider, else as far right as it fits.
        const ax = x + @min(lw, w - u.checkW("Acceleration"));
        if (u.checkBox(Ui.id(m.accel_key, 0), .{ .x = ax, .y = ay, .w = x + w - ax, .h = u.rowH() }, "Acceleration", &m.accel))
            p.saved(app.store.write(m.accel_key, accel_values[@intFromBool(!m.accel)]));
        const sy = ay + u.rowH() + 8;
        if (slider(app, Ui.id(m.scroll_key, 0), x, sy, w, "Scroll speed", .{ "Slow", "Fast" }, &m.scroll, -2, 2))
            p.saved(app.store.writeInt(m.scroll_key, @intFromFloat(@round(100 * std.math.exp2(m.scroll)))));
        return sy + sliderH(u);
    }

    /// Check boxes, each label wrapping onto more lines when it is too
    /// wide; returns the y below them.
    fn switches(p: *Page, app: *App, comptime list: []const Switch, on: []bool, x: i32, y0: i32, w: i32) i32 {
        const u = &app.ui;
        var y = y0;
        for (list, 0..) |sw, i| {
            // The text starts past the mark, 21 pixels in.
            const r: Rect = .{ .x = x, .y = y, .w = w, .h = @max(u.rowH(), u.wrapH(null, w - 21, sw.label) + 4) };
            if (u.checkBox(Ui.id(sw.key, 0), r, sw.label, &on[i])) p.saved(app.store.writeBool(sw.key, on[i]));
            y += r.h + 4;
        }
        return y;
    }

    /// A pop-up's width for its widest item, with room for its arrow.
    /// The height of `choice`.
    fn choiceH(u: *Ui, ch: Choice, w: i32, lw: i32) i32 {
        return if (lw + u.popUpW(ch.names, 0) > w) u.lineH() + 2 + u.fieldH() else u.fieldH();
    }

    /// A choice's label and pop-up, the pop-up `lw` in; when they do not
    /// fit side by side, the label is above the pop-up. Returns the y
    /// below them.
    fn choice(p: *Page, app: *App, ch: Choice, sel: *usize, x: i32, y: i32, w: i32, lw: i32) i32 {
        const u = &app.ui;
        const fh = u.fieldH();
        var py = y;
        var px = x + lw;
        if (choiceH(u, ch, w, lw) > fh) {
            u.label(.{ .x = x, .y = y, .w = w, .h = u.lineH() }, ch.label, .{});
            py = y + u.lineH() + 2;
            px = x;
        } else u.label(.{ .x = x, .y = y + @divTrunc(fh - u.lineH(), 2), .w = lw - 2, .h = u.lineH() }, ch.label, .{});
        if (u.popUp(Ui.id(ch.key, 0), .{ .x = px, .y = py, .w = x + w - px, .h = fh }, ch.names, sel, true))
            p.saved(app.store.write(ch.key, ch.values[sel.*]));
        return py + fh;
    }

    pub fn pass(p: *Page, app: *App, area: Rect) void {
        const u = &app.ui;
        const row = u.rowH();
        const fh = u.fieldH();

        // The primary button and whether the touchpad is used: on one row
        // across the page when they fit, else in rows above the mouse's
        // settings, the touchpad's taking the page's height.
        const half = @divTrunc(area.w - 12, 2);
        const pw = @max(106, u.labelW(null, "Primary button") + 2);
        const left_w = @max(64, u.checkW("Left") + 16);
        const right_w = @max(70, u.checkW("Right") + 16);
        const tlw = @max(100, u.labelW(null, touchpad_mode.label) + 2);
        const cw = tlw + u.popUpW(touchpad_mode.names, 170);
        const wide = pw + left_w + 2 + right_w + 16 + cw <= area.w - 24;
        const gx = area.x + 12;
        const gw = (if (wide) area.w else half) - 24;
        // The radio buttons go beside their label, else below it.
        const beside = pw + left_w + 2 + right_w <= gw;
        const ly = area.y + u.frameTop() - 2;
        const ry = if (beside) ly else ly + u.lineH() + 2;
        const rx = if (beside) gx + pw else gx;
        const cy = if (wide) ly - 1 else ry + row + 6;
        const ch_h = if (wide) fh else choiceH(u, touchpad_mode, gw, tlw);
        const gr: Rect = .{ .x = area.x, .y = area.y, .w = gw + 24, .h = cy + ch_h + 11 - area.y };
        u.frameBox(gr, "General");
        u.label(.{ .x = gx, .y = ly + @divTrunc(row - u.lineH(), 2) + 1, .w = pw - 2, .h = u.lineH() }, "Primary button", .{});
        if (u.radio(Ui.id("primary", 0), .{ .x = rx, .y = ry, .w = left_w, .h = row }, "Left", !p.left_handed)) {
            p.left_handed = false;
            p.saved(app.store.writeBool("LeftHanded", false));
        }
        if (u.radio(Ui.id("primary", 1), .{ .x = rx + left_w + 2, .y = ry, .w = right_w, .h = row }, "Right", p.left_handed)) {
            p.left_handed = true;
            p.saved(app.store.writeBool("LeftHanded", true));
        }
        if (wide)
            _ = p.choice(app, touchpad_mode, &p.touchpad_mode, gx + gw - cw, cy, cw, tlw)
        else
            _ = p.choice(app, touchpad_mode, &p.touchpad_mode, gx, cy, gw, tlw);

        // A note across the page's foot.
        const note = if (p.status.len > 0) p.status else "Changes apply at once to every mouse and touchpad, also ones plugged in later.";
        const note_h = @max(u.smallH(), u.wrapH(u.small_font, area.w, note));
        const top = gr.y + gr.h + 12;
        const bottom = area.y + area.h - note_h - 4;

        // The mouse.
        const mr: Rect = .{ .x = area.x, .y = top, .w = half, .h = bottom - top };
        u.frameBox(mr, "Mouse");
        const mx = mr.x + 12;
        const mw = mr.w - 24;
        var y = p.motion(app, &p.mouse, mx, mr.y + u.frameTop(), mw);
        y = p.switches(app, &mouse_switches, &p.mouse_on, mx, y, mw) + 12;
        if (slider(app, Ui.id("double-click", 0), mx, y, mw, "Double-click", .{ "Short", "Long" }, &p.double_click, 100, 1000))
            p.saved(app.store.writeInt("DoubleClickTime", @intFromFloat(@round(p.double_click))));
        const dc = "How long a double click may take, in WayStep's title bars, menus and icons.";
        u.label(.{ .x = mx, .y = y + sliderH(u) + 2, .w = mw, .h = @max(28, u.wrapH(u.small_font, mw, dc)) }, dc, .{ .font = u.small_font, .wrap = true });

        // The touchpad.
        const ttop = if (wide) top else area.y;
        const tr: Rect = .{ .x = area.x + half + 12, .y = ttop, .w = area.w - half - 12, .h = bottom - ttop };
        u.frameBox(tr, "Touchpad");
        const tx = tr.x + 12;
        const tw = tr.w - 24;
        y = p.motion(app, &p.touchpad, tx, tr.y + u.frameTop(), tw);
        y = p.switches(app, &touchpad_switches, &p.touchpad_on, tx, y, tw) + 4;
        var labels: [touchpad_choices.len][]const u8 = undefined;
        for (touchpad_choices, 0..) |ch, i| labels[i] = ch.label;
        const lw = @max(100, u.labelsW(&labels) + 2);
        for (touchpad_choices, 0..) |ch, i| y = p.choice(app, ch, &p.touchpad_choice[i], tx, y, tw, lw) + 6;

        u.label(.{ .x = area.x, .y = area.y + area.h - note_h, .w = area.w, .h = note_h }, note, .{ .font = u.small_font, .wrap = true, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else wings.black });
    }
};
