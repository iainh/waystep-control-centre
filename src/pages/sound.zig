//! Sound: the output and input devices and their volumes, as GNOME's
//! Sound panel and KDE's Audio page set them through PipeWire: the
//! output sounds play through, its volume, balance and mute, the input
//! recorded from, and the volume of each program playing sound and the
//! output it plays through. Changes go to the sound server at once.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const wings = toolkit.wings;
const ui_mod = @import("../ui.zig");
const Ui = ui_mod.Ui;
const Rect = ui_mod.Rect;
const App = @import("../main.zig").App;
const sound = toolkit.sound;

const gpa = std.heap.c_allocator;
const max_devices = 32;

/// The column of labels before the device choosers and sliders.
fn labelW(u: *const Ui) i32 {
    return @max(84, u.labelsW(&.{ "Play through", "Record from", "Volume", "Balance" }) + 4);
}

/// From one row of a device's controls to the next.
fn stepH(u: *const Ui) i32 {
    return @max(34, u.fieldH() + 12);
}

/// A program's row: its name over what it plays, beside its controls.
fn rowH(u: *const Ui) i32 {
    return @max(36, @max(u.lineH() + u.smallH() + 5, u.fieldH() + 14));
}

/// The volume's percentage and the mute switch after a slider.
fn percentW(u: *const Ui) i32 {
    return @max(44, u.labelW(null, "100%"));
}

fn muteW(u: *const Ui) i32 {
    return @max(60, u.checkW("Mute") + 4);
}

pub const Page = struct {
    mixer: *sound.Mixer,
    /// The slider being dragged and its value, shown instead of the
    /// server's until the server catches up with the drag.
    held: ?struct { id: ui_mod.Id, value: f32 } = null,
    top: usize = 0,

    pub fn init(app: *App) Page {
        const m = gpa.create(sound.Mixer) catch @panic("out of memory");
        m.* = .{};
        m.start(app.wake_fd);
        return .{ .mixer = m };
    }

    /// A volume slider showing `server` (a fraction of 100%). Returns
    /// the new value while it moves.
    fn slider(p: *Page, u: *Ui, wid: ui_mod.Id, r: Rect, server: f32, min: f32, max: f32) ?f32 {
        var v = server;
        if (p.held) |h| if (h.id == wid and u.active == wid) {
            v = h.value;
        };
        const moved = u.slider(wid, r, &v, min, max);
        if (u.active == wid) {
            p.held = .{ .id = wid, .value = v };
        } else if (p.held) |h| if (h.id == wid) {
            p.held = null;
        };
        return if (moved) v else null;
    }

    pub fn pass(p: *Page, app: *App, area: Rect) void {
        const u = &app.ui;
        const m = p.mixer;
        m.lock();
        defer m.unlock();

        if (m.state != .ready) {
            const msg = if (m.state == .connecting) "Connecting to the sound server\u{2026}" else "No sound server answered. Sound needs PipeWire with its PulseAudio service (pipewire-pulse), or PulseAudio.";
            const msg_h = @max(32, u.wrapH(null, area.w - 24, msg));
            const bh = u.buttonH();
            const r: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = u.frameTop() + msg_h + 8 + bh + 10 };
            u.frameBox(r, "Sound Server");
            u.label(.{ .x = r.x + 12, .y = r.y + u.frameTop(), .w = r.w - 24, .h = msg_h }, msg, .{ .wrap = true });
            const bw = u.buttonW("Try Again", 100);
            if (u.button(Ui.id("snd-retry", 0), .{ .x = r.x + r.w - 12 - bw, .y = r.y + r.h - 10 - bh, .w = bw, .h = bh }, "Try Again", m.state == .failed)) m.retry();
            return;
        }

        // The output.
        const label_w = labelW(u);
        const row = u.rowH();
        // Its chooser, volume, and balance with Left and Right below.
        const or_: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = u.frameTop() + 2 * stepH(u) + row + u.smallH() + 8 };
        u.frameBox(or_, "Output");
        var y = p.device(app, .sink, or_);
        if (m.defaultSink()) |i| {
            const d = &m.sinks.items[i];
            if (d.map.channels > 1 and c.pa_channel_map_can_balance(&d.map) != 0) {
                const x = or_.x + 12;
                u.label(.{ .x = x, .y = y + @divTrunc(row - u.lineH(), 2) + 1, .w = label_w, .h = u.lineH() }, "Balance", .{});
                const r: Rect = .{ .x = x + label_w, .y = y + @divTrunc(row - 20, 2), .w = volumeWidth(u, or_), .h = 20 };
                if (p.slider(u, Ui.id("snd-balance", d.index), r, c.pa_cvolume_get_balance(&d.volume, &d.map), -1, 1)) |b| {
                    var v = d.volume;
                    // Snap to the middle, as it is hard to hit by hand.
                    _ = c.pa_cvolume_set_balance(&v, &d.map, if (@abs(b) < 0.04) 0 else b);
                    m.setVolume(.sink, d.index, &v);
                }
                const side_w = @max(60, u.labelW(u.small_font, "Right"));
                u.label(.{ .x = r.x, .y = y + row + 2, .w = side_w, .h = u.smallH() - 2 }, "Left", .{ .font = u.small_font });
                u.label(.{ .x = r.x + r.w - side_w, .y = y + row + 2, .w = side_w, .h = u.smallH() - 2 }, "Right", .{ .font = u.small_font, .alignment = .right });
            }
        }

        // The input.
        const ir: Rect = .{ .x = area.x, .y = or_.y + or_.h + 10, .w = area.w, .h = u.frameTop() + 2 * stepH(u) + 2 };
        u.frameBox(ir, "Input");
        y = p.device(app, .source, ir);

        // The programs playing sound.
        const note = "Changes apply at once. Programs are listed while they play sound.";
        const note_h = @max(14, u.wrapH(u.small_font, area.w, note));
        const ar: Rect = .{ .x = area.x, .y = ir.y + ir.h + 10, .w = area.w, .h = area.y + area.h - ir.y - ir.h - 10 - note_h - 4 };
        u.frameBox(ar, "Applications");
        p.streams(app, ar);

        u.label(.{ .x = area.x, .y = area.y + area.h - note_h, .w = area.w, .h = note_h }, note, .{ .font = u.small_font, .wrap = true });
    }

    fn volumeWidth(u: *const Ui, r: Rect) i32 {
        return r.w - 24 - labelW(u) - percentW(u) - 4 - muteW(u) - 4;
    }

    /// A device chooser and the chosen device's volume and mute; returns
    /// the y below them.
    fn device(p: *Page, app: *App, comptime kind: enum { sink, source }, fr: Rect) i32 {
        const u = &app.ui;
        const m = p.mixer;
        const list = if (kind == .sink) &m.sinks else &m.sources;
        const x = fr.x + 12;
        const w = fr.w - 24;
        var y = fr.y + u.frameTop();
        const label_w = labelW(u);
        const step = stepH(u);
        const row = u.rowH();
        const field_h = u.fieldH();

        var names: [max_devices][]const u8 = undefined;
        const n = @min(list.items.len, max_devices);
        for (list.items[0..n], 0..) |d, i| names[i] = d.description;
        const current = if (kind == .sink) m.defaultSink() else m.defaultSource();
        u.label(.{ .x = x, .y = y + @divTrunc(field_h - u.lineH(), 2), .w = label_w, .h = u.lineH() }, if (kind == .sink) "Play through" else "Record from", .{});
        const pr: Rect = .{ .x = x + label_w, .y = y, .w = w - label_w, .h = field_h };
        if (n == 0) {
            var none: usize = 0;
            _ = u.popUp(Ui.id("snd-device", @backingInt(kind)), pr, &.{if (kind == .sink) "No outputs" else "No inputs"}, &none, false);
            return y + step;
        }
        var sel = current orelse 0;
        if (u.popUp(Ui.id("snd-device", @backingInt(kind)), pr, names[0..n], &sel, true))
            m.setDefault(if (kind == .sink) .sink else .source, list.items[sel].name);
        y += step;

        const d = &list.items[current orelse return y];
        const ly = y + @divTrunc(row - u.lineH(), 2) + 1;
        u.label(.{ .x = x, .y = ly, .w = label_w, .h = u.lineH() }, "Volume", .{});
        const r: Rect = .{ .x = x + label_w, .y = y + @divTrunc(row - 20, 2), .w = volumeWidth(u, fr), .h = 20 };
        const lvl = sound.level(&d.volume);
        if (p.slider(u, Ui.id(if (kind == .sink) "snd-out" else "snd-in", d.index), r, @min(lvl, 1), 0, 1)) |v| {
            const nv = sound.withLevel(d.volume, v);
            m.setVolume(if (kind == .sink) .sink else .source, d.index, &nv);
        }
        var buf: [16]u8 = undefined;
        u.label(.{ .x = r.x + r.w + 4, .y = ly, .w = percentW(u), .h = u.lineH() }, std.fmt.bufPrint(&buf, "{d}%", .{@as(u32, @intFromFloat(@round(lvl * 100)))}) catch "", .{ .alignment = .right });
        var mute = d.mute;
        if (u.checkBox(Ui.id(if (kind == .sink) "snd-out-mute" else "snd-in-mute", d.index), .{ .x = x + w - muteW(u), .y = y, .w = muteW(u), .h = row }, "Mute", &mute))
            m.setMute(if (kind == .sink) .sink else .source, d.index, mute);
        return y + step;
    }

    fn streams(p: *Page, app: *App, fr: Rect) void {
        const u = &app.ui;
        const m = p.mixer;
        const items = m.streams.items;
        const inner: Rect = .{ .x = fr.x + 12, .y = fr.y + u.frameTop(), .w = fr.w - 24, .h = fr.h - u.frameTop() - 8 };
        if (items.len == 0) {
            u.label(.{ .x = inner.x, .y = inner.y + @divTrunc(inner.h - u.lineH(), 2), .w = inner.w, .h = u.lineH() }, "No programs are playing sound.", .{ .alignment = .center, .color = wings.dark_gray });
            return;
        }
        const row_h = rowH(u);
        const visible: usize = @intCast(@max(1, @divTrunc(inner.h, row_h)));
        const max_top = items.len -| visible;
        var w = inner.w;
        if (items.len > visible) {
            w -= ui_mod.scroller_width + 8;
            u.scroller(Ui.id("snd-scroll", 0), .{ .x = inner.x + inner.w - ui_mod.scroller_width, .y = inner.y, .w = ui_mod.scroller_width, .h = @as(i32, @intCast(visible)) * row_h - 8 }, &p.top, max_top, visible, items.len);
        }
        p.top = @min(p.top, max_top);

        var names: [max_devices][]const u8 = undefined;
        const n = @min(m.sinks.items.len, max_devices);
        for (m.sinks.items[0..n], 0..) |d, i| names[i] = d.description;
        const choose = n > 1;
        const name_w = 150;
        const out_w: i32 = if (choose) 150 else 0;
        const mute_w = muteW(u);
        const sw = w - name_w - 8 - mute_w - 4 - if (choose) out_w + 8 else 0;
        // The controls centred on the name and what it plays.
        const ch = row_h - 8;
        const row = u.rowH();
        const field_h = u.fieldH();

        for (items[p.top..@min(items.len, p.top + visible)], 0..) |*s, i| {
            const y = inner.y + @as(i32, @intCast(i)) * row_h;
            var buf: [256]u8 = undefined;
            u.label(.{ .x = inner.x, .y = y, .w = name_w, .h = u.lineH() }, ui_mod.fit(u.scr.normal_font, s.app, name_w, &buf), .{});
            u.label(.{ .x = inner.x, .y = y + u.lineH() + 1, .w = name_w, .h = u.smallH() - 2 }, ui_mod.fit(u.small_font, s.media, name_w, &buf), .{ .font = u.small_font, .color = wings.dark_gray });
            var x = inner.x + name_w + 8;
            const r: Rect = .{ .x = x, .y = y + @divTrunc(ch - 20, 2), .w = sw, .h = 20 };
            if (p.slider(u, Ui.id("snd-stream", s.index), r, @min(sound.level(&s.volume), 1), 0, 1)) |v| {
                const nv = sound.withLevel(s.volume, v);
                m.setVolume(.stream, s.index, &nv);
            }
            x += sw + 8;
            var mute = s.mute;
            if (u.checkBox(Ui.id("snd-stream-mute", s.index), .{ .x = x, .y = y + @divTrunc(ch - row, 2), .w = mute_w, .h = row }, "Mute", &mute))
                m.setMute(.stream, s.index, mute);
            x += mute_w + 4;
            if (choose) {
                var sel = m.sinkAt(s.sink) orelse 0;
                if (u.popUp(Ui.id("snd-stream-out", s.index), .{ .x = x, .y = y + @divTrunc(ch - field_h, 2), .w = out_w, .h = field_h }, names[0..n], &sel, true))
                    m.moveStream(s.index, m.sinks.items[sel].index);
            }
        }
        // The wheel scrolls the list unless a slider took it.
        if (u.ev == .scroll and inner.contains(u.mx, u.my)) {
            const s = u.ev.scroll;
            p.top = if (s < 0) p.top -| @as(usize, @intCast(-s)) else @min(max_top, p.top + @as(usize, @intCast(s)));
            u.ev = .none;
            u.changed = true;
        }
    }
};
