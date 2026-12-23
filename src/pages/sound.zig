//! Sound: the output and input devices and their volumes, as GNOME's
//! Sound panel and KDE's Audio page set them through PipeWire: the
//! output sounds play through, its volume, balance and mute, the input
//! recorded from, and the volume of each program playing sound and the
//! output it plays through. Changes go to the sound server at once.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const sound = toolkit.sound;

const gpa = std.heap.c_allocator;
const max_devices = 32;
const mixer_program = "waystep-mixer";

/// Whether `prog` is a program on $PATH.
fn onPath(prog: []const u8) bool {
    const path = std.mem.span(c.getenv("PATH") orelse return false);
    var dirs = std.mem.tokenizeScalar(u8, path, ':');
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (dirs.next()) |d| {
        const z = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ d, prog }, 0) catch continue;
        if (c.access(z, c.X_OK) == 0) return true;
    }
    return false;
}

/// Starts the mixer in a session of its own, so it outlives the control
/// centre; the child between them is waited for at once, so nothing is
/// left to reap. The children only call what is safe after a fork in a
/// program with threads.
fn openMixer() void {
    const pid = c.fork();
    if (pid < 0) return;
    if (pid == 0) {
        _ = c.setsid();
        if (c.fork() == 0) {
            const argv = [_:null]?[*:0]const u8{mixer_program};
            _ = c.execvp(mixer_program, @ptrCast(&argv));
            c._exit(127);
        }
        c._exit(0);
    }
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
}

/// A program's row: its name over what it plays, beside its controls.
fn rowH(u: *const Ui) i32 {
    return @max(36, @max(u.theme.metrics.line_height + u.theme.metrics.small_height + 5, u.theme.metrics.field_height + 14));
}

pub const Page = struct {
    mixer: *sound.Mixer,
    /// The slider being dragged and its value, shown instead of the
    /// server's until the server catches up with the drag.
    held: ?struct { id: ui.Id, value: f32 } = null,
    rows: ui.Context.RowView = .init(36),
    /// Whether waystep-mixer, which sets each program's and device's
    /// volume and the cards' profiles, is installed.
    has_mixer: bool = false,

    pub fn init(app: *App) Page {
        const m = gpa.create(sound.Mixer) catch @panic("out of memory");
        m.* = .{};
        m.start(app.wake_fd);
        return .{ .mixer = m, .has_mixer = onPath(mixer_program) };
    }

    /// A volume slider showing `server` (a fraction of 100%). Returns
    /// the new value while it moves.
    fn slider(p: *Page, u: *Ui, wid: ui.Id, r: Rect, server: f32, min: f32, max: f32) ?f32 {
        var v = server;
        if (p.held) |h| if (h.id == wid and u.active == wid) {
            v = h.value;
        };
        const moved = u.slider(wid, r, &v, .{ .min = min, .max = max });
        if (u.active == wid) {
            p.held = .{ .id = wid, .value = v };
        } else if (p.held) |h| if (h.id == wid) {
            p.held = null;
        };
        return if (moved) v else null;
    }

    const Handle = ui.Layout.Handle;
    const Kind = enum { sink, source };

    /// A device's chooser, and its volume and mute when one is chosen.
    const DeviceItems = struct {
        label: Handle,
        pop: Handle,
        volume: ?struct { label: Handle, bar: Handle, percent: Handle, mute: Handle },
    };

    /// The names of `list`'s devices, for a pop-up.
    fn deviceNames(list: []const sound.Device, buf: *[max_devices][]const u8) []const []const u8 {
        const n = @min(list.len, max_devices);
        for (list[0..n], 0..) |d, i| buf[i] = d.description;
        return buf[0..n];
    }

    /// Adds a device's controls to grid `g`, four columns wide: the
    /// labels, the sliders, the volume's percentage and its mute switch.
    fn addDevice(p: *Page, l: *ui.Layout, g: Handle, comptime kind: Kind, names: []const []const u8) !DeviceItems {
        const m = p.mixer;
        const line = l.theme.metrics.line_height;
        const label = try l.label(g, if (kind == .sink) "Play through" else "Record from", .normal, .{});
        const none_name: []const []const u8 = &.{if (kind == .sink) "No outputs" else "No inputs"};
        const pop = try l.popUp(g, if (names.len == 0) none_name else names, .{ .expand = true, .min_width = 6 * line, .span = .{ .columns = 3 } });
        const current = if (kind == .sink) m.defaultSink() else m.defaultSource();
        if (names.len == 0 or current == null) return .{ .label = label, .pop = pop, .volume = null };
        return .{ .label = label, .pop = pop, .volume = .{
            .label = try l.label(g, "Volume", .normal, .{}),
            .bar = try l.slider(g, .{ .expand = true }),
            .percent = try l.label(g, "100%", .normal, .{}),
            .mute = try l.checkBox(g, "Mute", .{}),
        } };
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        const m = p.mixer;
        m.lock();
        defer m.unlock();
        var l = try u.layout(area, .{ .spacing = .wide });

        if (m.state != .ready) {
            const msg = if (m.state == .connecting) "Connecting to the sound server\u{2026}" else "No sound server answered. Sound needs PipeWire with its PulseAudio service (pipewire-pulse), or PulseAudio.";
            const server = try l.group(l.root, .{});
            const msg_label = try l.wrapLabel(server, msg, .normal, .{});
            const retry = try l.button(server, "Try Again", .{ .min_width = 100, .@"align" = .end });
            l.solve();
            u.frameBox(l.rect(server), "Sound Server");
            u.label(l.rect(msg_label), msg, .{ .wrap = true });
            if (u.button(Id.of("snd-retry", 0), l.rect(retry), "Try Again", .{ .enabled = m.state == .failed })) m.retry();
            return;
        }

        // The output: its chooser, volume, and balance with Left and Right
        // below it.
        var sink_buf: [max_devices][]const u8 = undefined;
        var source_buf: [max_devices][]const u8 = undefined;
        const sink_names = deviceNames(m.sinks.items, &sink_buf);
        const source_names = deviceNames(m.sources.items, &source_buf);
        const output = try l.group(l.root, .{});
        const out_grid = try l.grid(output, 4, .{});
        const out = try p.addDevice(&l, out_grid, .sink, sink_names);
        const sink = if (m.defaultSink()) |i| &m.sinks.items[i] else null;
        const Balance = struct { label: Handle, bar: Handle, left: Handle, right: Handle };
        var balance: ?Balance = null;
        if (sink) |d| if (d.map.channels > 1 and c.pa_channel_map_can_balance(&d.map) != 0) {
            const label = try l.label(out_grid, "Balance", .normal, .{ .@"align" = .start, .min_height = ui.Layout.slider_height });
            const cell = try l.column(out_grid, .{ .spacing = .none });
            const bar = try l.slider(cell, .{});
            const ends = try l.row(cell, .{ .spacing = .none });
            const left = try l.label(ends, "Left", .small, .{});
            _ = try l.glue(ends);
            balance = .{ .label = label, .bar = bar, .left = left, .right = try l.label(ends, "Right", .small, .{}) };
        };

        // The input.
        const input = try l.group(l.root, .{});
        const in_grid = try l.grid(input, 4, .{});
        const in = try p.addDevice(&l, in_grid, .source, source_names);

        // The programs playing sound, in the rest of the page.
        const apps = try l.group(l.root, .{ .expand = true });
        const rows = try l.leaf(apps, .{}, .{ .min = rowH(u) }, .{ .expand = true });

        // The note, and the mixer beside it for what this page leaves out.
        const note = "Changes apply at once. Programs are listed while they play sound.";
        const foot = try l.row(l.root, .{});
        const note_label = try l.wrapLabel(foot, note, .small, .{ .expand = true, .@"align" = .center });
        const open_mixer = try l.button(foot, "Open Mixer", .{ .min_width = 100, .@"align" = .center });
        l.solve();

        // Painted and handled.
        u.frameBox(l.rect(output), "Output");
        try p.device(app, &l, .sink, out, sink_names);
        if (balance) |b| {
            const d = sink.?;
            u.label(l.rect(b.label), "Balance", .{});
            if (p.slider(u, Id.of("snd-balance", d.index), l.rect(b.bar), c.pa_cvolume_get_balance(&d.volume, &d.map), -1, 1)) |v| {
                var vol = d.volume;
                // Snap to the middle, as it is hard to hit by hand.
                _ = c.pa_cvolume_set_balance(&vol, &d.map, if (@abs(v) < 0.04) 0 else v);
                m.setVolume(.sink, d.index, &vol);
            }
            u.label(l.rect(b.left), "Left", .{ .font = u.theme.small });
            u.label(l.rect(b.right), "Right", .{ .font = u.theme.small, .alignment = .right });
        }
        u.frameBox(l.rect(input), "Input");
        try p.device(app, &l, .source, in, source_names);
        u.frameBox(l.rect(apps), "Applications");
        try p.streams(app, l.rect(rows), sink_names);

        u.label(l.rect(note_label), note, .{ .font = u.theme.small, .wrap = true });
        if (u.button(Id.of("snd-mixer", 0), l.rect(open_mixer), "Open Mixer", .{ .enabled = p.has_mixer })) openMixer();
    }

    /// A device chooser and the chosen device's volume and mute.
    fn device(p: *Page, app: *App, l: *const ui.Layout, comptime kind: Kind, h: DeviceItems, names: []const []const u8) !void {
        const u = &app.ui;
        const m = p.mixer;
        const list = if (kind == .sink) &m.sinks else &m.sources;
        u.label(l.rect(h.label), if (kind == .sink) "Play through" else "Record from", .{});
        if (names.len == 0) {
            var none: usize = 0;
            _ = try u.popUp(Id.of("snd-device", @backingInt(kind)), l.rect(h.pop), &none, .{ .items = &.{if (kind == .sink) "No outputs" else "No inputs"}, .enabled = false });
            return;
        }
        const current = if (kind == .sink) m.defaultSink() else m.defaultSource();
        var sel = current orelse 0;
        if (try u.popUp(Id.of("snd-device", @backingInt(kind)), l.rect(h.pop), &sel, .{ .items = names }))
            m.setDefault(if (kind == .sink) .sink else .source, list.items[sel].name);

        const vh = h.volume orelse return;
        const d = &list.items[current orelse return];
        u.label(l.rect(vh.label), "Volume", .{});
        const lvl = sound.level(&d.volume);
        if (p.slider(u, Id.of(if (kind == .sink) "snd-out" else "snd-in", d.index), l.rect(vh.bar), @min(lvl, 1), 0, 1)) |v| {
            const nv = sound.withLevel(d.volume, v);
            m.setVolume(if (kind == .sink) .sink else .source, d.index, &nv);
        }
        var buf: [16]u8 = undefined;
        u.label(l.rect(vh.percent), std.fmt.bufPrint(&buf, "{d}%", .{@as(u32, @intFromFloat(@round(lvl * 100)))}) catch "", .{ .alignment = .right });
        var mute = d.mute;
        if (u.checkBox(Id.of(if (kind == .sink) "snd-out-mute" else "snd-in-mute", d.index), l.rect(vh.mute), "Mute", &mute))
            m.setMute(if (kind == .sink) .sink else .source, d.index, mute);
    }

    /// The programs playing sound in `inner`, a row each, scrolling when
    /// they do not fit.
    fn streams(p: *Page, app: *App, inner: Rect, names: []const []const u8) !void {
        const u = &app.ui;
        const m = p.mixer;
        const items = m.streams.items;
        if (items.len == 0) {
            u.label(.{ .x = inner.x, .y = inner.y + @divTrunc(inner.h - u.theme.metrics.line_height, 2), .w = inner.w, .h = u.theme.metrics.line_height }, "No programs are playing sound.", .{ .alignment = .center, .color = u.theme.palette.secondary });
            return;
        }
        // The wheel scrolls the list unless a slider took it.
        var rows = try u.beginRows(Id.of("snd-scroll", 0), inner, items.len, &p.rows, ui.Context.fixedRows(rowH(u)));
        defer rows.end();

        // Each row: the program's name over what it plays, beside its
        // controls, all centred on the row.
        const choose = names.len > 1;
        const line = u.theme.metrics.line_height;
        const name_w = 10 * line;
        while (rows.next()) |r| {
            const s = &items[r.index];
            var rl = try u.layout(.{ .x = r.rect.x, .y = r.rect.y, .w = r.rect.w, .h = r.rect.h - 8 }, .{});
            const row = try rl.row(rl.root, .{ .expand = true });
            const named = try rl.column(row, .{ .spacing = .none, .min_width = name_w, .max_width = name_w, .@"align" = .start });
            const name = try rl.label(named, "", .normal, .{});
            const media = try rl.label(named, "", .small, .{});
            const bar = try rl.slider(row, .{ .expand = true, .@"align" = .center });
            const mute_box = try rl.checkBox(row, "Mute", .{ .@"align" = .center });
            const out = if (choose) try rl.popUp(row, names, .{ .min_width = 6 * line, .max_width = name_w, .@"align" = .center }) else null;
            rl.solve();

            var buf: [256]u8 = undefined;
            u.label(rl.rect(name), ui.fit(u.theme.fonts.normal, s.app, name_w, &buf), .{});
            u.label(rl.rect(media), ui.fit(u.theme.small, s.media, name_w, &buf), .{ .font = u.theme.small, .color = u.theme.palette.secondary });
            if (p.slider(u, Id.of("snd-stream", s.index), rl.rect(bar), @min(sound.level(&s.volume), 1), 0, 1)) |v| {
                const nv = sound.withLevel(s.volume, v);
                m.setVolume(.stream, s.index, &nv);
            }
            var mute = s.mute;
            if (u.checkBox(Id.of("snd-stream-mute", s.index), rl.rect(mute_box), "Mute", &mute))
                m.setMute(.stream, s.index, mute);
            if (out) |o| {
                var sel = m.sinkAt(s.sink) orelse 0;
                if (try u.popUp(Id.of("snd-stream-out", s.index), rl.rect(o), &sel, .{ .items = names }))
                    m.moveStream(s.index, m.sinks.items[sel].index);
            }
        }
    }
};
