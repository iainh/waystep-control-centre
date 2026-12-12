//! Network: as GNOME's Network and Wi-Fi panels, through NetworkManager:
//! each wired connection with its state and address, to connect or
//! disconnect; turning Wi-Fi on and off; and the Wi-Fi networks nearby,
//! strongest first, to join, disconnect or forget. Joining a secured
//! network the first time asks for its password in a panel at the bottom
//! of the page; NetworkManager saves the network, so it joins again by
//! itself.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const nm = @import("../nm.zig");

const gpa = std.heap.c_allocator;
const max_rows = 64;
const red: ui.Color = .{ .r = 0x90, .g = 0, .b = 0 };
/// How often the networks are put in order of signal strength, in
/// milliseconds, as on the Bluetooth page: rows do not jump about.
const sort_interval = 3000;

/// A network's row: its name over a line of detail, beside its buttons.
fn rowH(u: *const Ui) i32 {
    return @max(40, @max(u.theme.metrics.line_height + u.theme.metrics.small_height + 10, u.theme.metrics.button_height + 16));
}

/// From a frame's top to its first line of text.
fn frameText(u: *const Ui) i32 {
    return u.theme.metrics.frame_top - 2;
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

pub const Page = struct {
    bus: *nm.Nm,
    /// The page asked for a scan since it was shown.
    scanned: bool = false,
    top: usize = 0,
    /// The networks' names in the order shown, and when it was sorted.
    order: std.ArrayList([]u8) = .empty,
    sorted_at: i64 = 0,
    /// The network whose password is asked for.
    asking: ?[]u8 = null,
    asked: bool = false,
    password: ui.TextField,
    show_password: bool = false,

    pub fn init(app: *App) Page {
        const n = gpa.create(nm.Nm) catch @panic("out of memory");
        n.* = .{};
        n.open(app.wake_fd);
        var p: Page = .{ .bus = n, .password = ui.TextField.init(app.ui.theme.fonts.normal, .{ .h = 22 }) };
        p.password.secure = true;
        return p;
    }

    /// The page is left: the next showing scans again.
    pub fn leave(p: *Page) void {
        p.scanned = false;
    }

    fn message(app: *App, area: Rect, text: []const u8) void {
        const u = &app.ui;
        const text_h = @max(34, u.wrapHeight(null, area.w - 24, text));
        const r: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = u.theme.metrics.frame_top + text_h + 14 };
        u.frameBox(r, "Network");
        u.label(.{ .x = r.x + 12, .y = r.y + u.theme.metrics.frame_top, .w = r.w - 24, .h = text_h }, text, .{ .wrap = true });
    }

    /// The height of a wired device's frame.
    fn wiredH(u: *const Ui) i32 {
        return frameText(u) + u.theme.metrics.line_height + 4 + u.theme.metrics.small_height + 12;
    }

    /// What the password panel asks.
    fn askText(buf: []u8, ssid: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "Type the password for \u{201c}{s}\u{201d}.", .{ssid}) catch "";
    }

    /// The height of the password panel's question.
    fn askH(u: *const Ui, w: i32, ssid: []const u8) i32 {
        var buf: [256]u8 = undefined;
        return @max(32, u.wrapHeight(null, w - 24, askText(&buf, ssid)));
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        const n = p.bus;
        switch (n.state) {
            .no_bus => return message(app, area, "There is no system bus, so NetworkManager cannot be reached."),
            .unknown => return message(app, area, "Asking NetworkManager\u{2026}"),
            .absent => return message(app, area, "NetworkManager is not running."),
            .running => {},
        }
        var y = area.y;
        var any = false;
        for (n.devices.items.items) |*d| {
            if (d.kind != nm.ethernet or !d.managed()) continue;
            any = true;
            p.wired(app, d, .{ .x = area.x, .y = y, .w = area.w, .h = wiredH(u) });
            y += wiredH(u) + 10;
        }
        const note = n.err orelse "Networks you join are saved, and joined again by themselves when they are in range.";
        const note_h = @max(14, u.wrapHeight(u.theme.small, area.w, note));
        const prompt_h: i32 = if (p.asking) |s| u.theme.metrics.frame_top + askH(u, area.w, s) + 16 + u.theme.metrics.button_height + 10 else 0;
        const bottom = area.y + area.h - note_h - 4 - (if (prompt_h > 0) prompt_h + 10 else 0);
        if (n.wifiDevice()) |d| {
            any = true;
            p.wifiBox(app, d, .{ .x = area.x, .y = y, .w = area.w, .h = bottom - y });
        }
        if (!any) return message(app, area, "This computer has no network devices that NetworkManager manages.");
        if (p.asking != null) try p.passwordPanel(app, .{ .x = area.x, .y = bottom + 10, .w = area.w, .h = prompt_h });

        u.label(.{ .x = area.x, .y = area.y + area.h - note_h, .w = area.w, .h = note_h }, note, .{ .font = u.theme.small, .wrap = true, .color = if (n.err != null) red else u.theme.palette.black });
    }

    /// The address, gateway and name servers of a connected device,
    /// after what `w` has, separated by dots.
    fn details(n: *nm.Nm, d: *const nm.Device, w: *std.Io.Writer) void {
        const ip = n.ip4Of(d) orelse return;
        const parts = [_]struct { []const u8, []const u8 }{ .{ "Address ", ip.address }, .{ "Gateway ", ip.gateway }, .{ "DNS ", ip.dns } };
        for (parts) |part| {
            if (part[1].len == 0) continue;
            if (w.end > 0) w.writeAll(" \u{00b7} ") catch {};
            w.print("{s}{s}", .{ part[0], part[1] }) catch {};
        }
    }

    fn wired(p: *Page, app: *App, d: *const nm.Device, r: Rect) void {
        const u = &app.ui;
        const n = p.bus;
        var tb: [64]u8 = undefined;
        u.frameBox(r, std.fmt.bufPrint(&tb, "Wired ({s})", .{d.iface}) catch "Wired");
        const state: []const u8 = if (d.connected()) "Connected" else if (d.connecting()) "Connecting\u{2026}" else if (d.state == 20) "Cable unplugged" else "Not connected";
        const bw = @max(u.buttonWidth("Disconnect", 96), u.buttonWidth("Connect", 96));
        const tw = r.w - 24 - bw - 8;
        const top = r.y + frameText(u);
        u.label(.{ .x = r.x + 12, .y = top, .w = tw, .h = u.theme.metrics.line_height }, state, .{});
        if (d.connected()) {
            var lb: [256]u8 = undefined;
            var line: std.Io.Writer = .fixed(&lb);
            details(n, d, &line);
            var fb: [256]u8 = undefined;
            u.label(.{ .x = r.x + 12, .y = top + u.theme.metrics.line_height + 4, .w = tw, .h = u.theme.metrics.small_height }, ui.fit(u.theme.small, line.buffered(), tw, &fb), .{ .font = u.theme.small, .color = u.theme.palette.dark_gray });
        }
        const active = d.connected() or d.connecting();
        const bh = u.theme.metrics.button_height;
        const br: Rect = .{ .x = r.x + r.w - 12 - bw, .y = top + @divTrunc(u.theme.metrics.line_height + u.theme.metrics.small_height + 2 - bh, 2), .w = bw, .h = bh };
        if (u.button(Id.of(d.path, 1), br, if (active) "Disconnect" else "Connect", .{ .enabled = d.state >= 30 })) {
            if (active) n.disconnect(d) else n.connectDevice(d);
        }
    }

    fn wifiBox(p: *Page, app: *App, d: *const nm.Device, r: Rect) void {
        const u = &app.ui;
        const n = p.bus;
        u.frameBox(r, "Wi-Fi");
        var on = n.wifi_enabled;
        const cy = r.y + frameText(u);
        const check_w = @max(120, u.checkWidth("Wi-Fi") + 8);
        if (u.checkBox(Id.of("nm-wifi", 0), .{ .x = r.x + 12, .y = cy, .w = check_w, .h = u.theme.metrics.row_height }, "Wi-Fi", &on)) n.setWifi(on);
        if (!n.wifi_hardware) {
            // Beside the switch, further left when the font is large.
            const off = "Turned off by airplane mode or a wireless switch.";
            const ox = @max(r.x + 12 + u.checkWidth("Wi-Fi") + 12, @min(r.x + 14 + check_w, r.x + r.w - 12 - u.labelWidth(null, off)));
            var ob: [256]u8 = undefined;
            u.label(.{ .x = ox, .y = cy + @divTrunc(u.theme.metrics.row_height - u.theme.metrics.line_height, 2) + 1, .w = r.x + r.w - 12 - ox, .h = u.theme.metrics.line_height }, ui.fit(u.theme.fonts.normal, off, r.x + r.w - 12 - ox, &ob), .{ .color = red });
        }
        const sy = cy + u.theme.metrics.row_height + 4;
        if (!n.wifi_enabled or !n.wifi_hardware) {
            p.scanned = false;
            u.label(.{ .x = r.x + 36, .y = sy, .w = r.w - 48, .h = u.theme.metrics.small_height }, "Turn Wi-Fi on to see the networks nearby.", .{ .font = u.theme.small });
            return;
        }
        if (!p.scanned and d.state >= 30) {
            n.scan();
            p.scanned = true;
        }
        // The network in use and its address.
        const current = n.activeSsid();
        if (current.len > 0) {
            var lb: [320]u8 = undefined;
            var line: std.Io.Writer = .fixed(&lb);
            line.print("{s} \u{201c}{s}\u{201d}", .{ if (d.connected()) "Connected to" else "Connecting to", current }) catch {};
            if (d.connected()) details(n, d, &line);
            var fb: [256]u8 = undefined;
            u.label(.{ .x = r.x + 36, .y = sy, .w = r.w - 48, .h = u.theme.metrics.small_height }, ui.fit(u.theme.small, line.buffered(), r.w - 48, &fb), .{ .font = u.theme.small });
        }
        const ly = sy + u.theme.metrics.small_height + 8;
        p.networks(app, d, .{ .x = r.x + 12, .y = ly, .w = r.w - 24, .h = r.y + r.h - ly - 8 }, current);
    }

    /// The networks nearby: names kept in `order`, new ones added, those
    /// gone dropped, and sorted when one appears and else every few
    /// seconds, the network in use first.
    fn orderNetworks(p: *Page, current: []const u8) void {
        const n = p.bus;
        var i: usize = 0;
        while (i < p.order.items.len) {
            if (n.best(p.order.items[i]) != null) i += 1 else gpa.free(p.order.orderedRemove(i));
        }
        var found = false;
        for (n.aps.items.items) |ap| {
            if (ap.ssid.len == 0) continue; // hidden
            for (p.order.items) |s| {
                if (std.mem.eql(u8, s, ap.ssid)) break;
            } else {
                p.order.append(gpa, gpa.dupe(u8, ap.ssid) catch continue) catch continue;
                found = true;
            }
        }
        const now = nowMs();
        if (!found and now - p.sorted_at < sort_interval) return;
        p.sorted_at = now;
        std.sort.insertion([]u8, p.order.items, Order{ .n = n, .current = current }, Order.before);
    }

    const Order = struct {
        n: *nm.Nm,
        current: []const u8,

        fn before(o: Order, x: []u8, y: []u8) bool {
            const cx = std.mem.eql(u8, x, o.current);
            const cy = std.mem.eql(u8, y, o.current);
            if (cx != cy) return cx;
            const sx = if (o.n.best(x)) |ap| ap.strength else 0;
            const sy = if (o.n.best(y)) |ap| ap.strength else 0;
            return sx > sy;
        }
    };

    fn networks(p: *Page, app: *App, d: *const nm.Device, inner: Rect, current: []const u8) void {
        const u = &app.ui;
        const n = p.bus;
        p.orderNetworks(current);
        const count = @min(p.order.items.len, max_rows);
        if (count == 0) {
            u.label(.{ .x = inner.x, .y = inner.y + @divTrunc(inner.h - u.theme.metrics.line_height, 2), .w = inner.w, .h = u.theme.metrics.line_height }, "Looking for networks\u{2026}", .{ .alignment = .center, .color = u.theme.palette.dark_gray });
            return;
        }
        const row_h = rowH(u);
        const visible: usize = @intCast(@max(1, @divTrunc(inner.h, row_h)));
        const max_top = count -| visible;
        var w = inner.w;
        if (count > visible) {
            w -= ui.scroller_width + 8;
            u.scroller(Id.of("nm-scroll", 0), .{ .x = inner.x + inner.w - ui.scroller_width, .y = inner.y, .w = ui.scroller_width, .h = @as(i32, @intCast(visible)) * row_h }, &p.top, .{ .visible = visible, .total = count });
        }
        p.top = @min(p.top, max_top);
        if (u.event == .scroll and inner.contains(u.pointer)) {
            const s = u.event.scroll;
            p.top = if (s < 0) p.top -| @as(usize, @intCast(-s)) else @min(max_top, p.top + @as(usize, @intCast(s)));
            u.event = .none;
            u.changed = true;
        }

        for (p.order.items[p.top..@min(count, p.top + visible)], 0..) |ssid, k| {
            const ap = n.best(ssid) orelse continue;
            const saved = n.savedFor(ssid);
            const sec = nm.security(ap);
            const y = inner.y + @as(i32, @intCast(k)) * row_h;
            if (k > 0) u.fill(.{ .x = inner.x, .y = y - 3, .w = w, .h = 1 }, u.theme.palette.dark_gray);
            // The icons, text and buttons centred in the row above its rule.
            const by = y + @divTrunc(row_h - 6 - 18, 2);
            bars(u, inner.x + 2, by, ap.strength);
            if (sec != .open) lock(u, inner.x + 23, by + 9);
            const bw = @max(u.buttonWidth("Disconnect", 96), u.buttonWidth("Connect", 96));
            const fw = u.buttonWidth("Forget", 70);
            const tx = inner.x + 36 + @divTrunc(u.theme.metrics.line_height - 16, 2);
            const text_w = w - (tx - inner.x) - bw - 6 - fw - 8;
            const ty = y + 1 + @divTrunc(row_h - 6 - (u.theme.metrics.line_height + 1 + u.theme.metrics.small_height), 2);
            var buf: [256]u8 = undefined;
            u.label(.{ .x = tx, .y = ty, .w = text_w, .h = u.theme.metrics.line_height }, ui.fit(u.theme.fonts.normal, ssid, text_w, &buf), .{});

            const in_use = std.mem.eql(u8, ssid, current);
            const joining = if (n.joining) |j| std.mem.eql(u8, j.ssid, ssid) else false;
            var lb: [128]u8 = undefined;
            var line: std.Io.Writer = .fixed(&lb);
            if (joining or (in_use and !d.connected())) {
                line.writeAll("Connecting\u{2026} \u{00b7} ") catch {};
            } else if (in_use) {
                line.writeAll("Connected \u{00b7} ") catch {};
            } else if (saved != null) line.writeAll("Saved \u{00b7} ") catch {};
            line.writeAll(switch (sec) {
                .open => "Open",
                .psk, .sae => "Secured",
                .wep => "Secured with WEP",
                .enterprise => "Secured with a sign-in",
            }) catch {};
            line.print(" \u{00b7} Signal {d}%", .{ap.strength}) catch {};
            var fb: [256]u8 = undefined;
            u.label(.{ .x = tx, .y = ty + u.theme.metrics.line_height + 1, .w = text_w, .h = u.theme.metrics.small_height }, ui.fit(u.theme.small, line.buffered(), text_w, &fb), .{ .font = u.theme.small, .color = u.theme.palette.dark_gray });

            const bx = inner.x + w - bw - fw - 6;
            const bh = u.theme.metrics.button_height;
            const bty = y + @divTrunc(row_h - 6 - bh, 2);
            if (u.button(Id.of(ap.path, 1), .{ .x = bx, .y = bty, .w = bw, .h = bh }, if (in_use) "Disconnect" else "Connect", .{ .enabled = !joining })) {
                if (in_use) n.disconnect(d) else p.connect(app, ssid, sec, saved != null);
            }
            if (saved) |s| {
                if (u.button(Id.of(ap.path, 2), .{ .x = bx + bw + 6, .y = bty, .w = fw, .h = bh }, "Forget", .{})) n.forget(s);
            }
        }
    }

    /// Joins a network, asking for its password first when it is
    /// secured and not saved.
    fn connect(p: *Page, app: *App, ssid: []const u8, sec: nm.Security, saved: bool) void {
        const n = p.bus;
        if (saved or sec == .open) return n.join(ssid, null);
        switch (sec) {
            .wep => return n.fail("\u{201c}{s}\u{201d} uses WEP, an old kind of security this page cannot set up.", .{ssid}),
            .enterprise => return n.fail("\u{201c}{s}\u{201d} needs a user name and certificate, which this page cannot set up yet.", .{ssid}),
            else => {},
        }
        p.stopAsking(app);
        p.asking = gpa.dupe(u8, ssid) catch return;
        p.asked = true;
        n.err = null;
    }

    fn stopAsking(p: *Page, app: *App) void {
        if (p.asking) |s| gpa.free(s);
        p.asking = null;
        // The password is not kept.
        std.crypto.secureZero(u8, p.password.text.items);
        p.password.setText(gpa, "") catch {};
        p.show_password = false;
        p.password.secure = true;
        app.ui.focus = null;
    }

    /// The panel asking for a new network's password.
    fn passwordPanel(p: *Page, app: *App, r: Rect) !void {
        const u = &app.ui;
        const ssid = p.asking.?;
        const field_id = Id.of("nm-password", 0);
        if (p.asked) {
            p.asked = false;
            u.focus = field_id;
        }
        u.frameBox(r, "Joining a Network");
        var buf: [256]u8 = undefined;
        u.label(.{ .x = r.x + 12, .y = r.y + u.theme.metrics.frame_top, .w = r.w - 24, .h = askH(u, r.w, ssid) }, askText(&buf, ssid), .{ .wrap = true });
        const bh = u.theme.metrics.button_height;
        const by = r.y + r.h - 10 - bh;
        const field_w = 200;
        const submitted = try u.textField(field_id, &p.password, .{ .x = r.x + 12, .y = by + @divTrunc(bh - u.theme.metrics.field_height, 2), .w = field_w, .h = u.theme.metrics.field_height }, .{}) == .submitted;
        if (u.checkBox(Id.of("nm-show", 0), .{ .x = r.x + 22 + field_w, .y = by + @divTrunc(bh - u.theme.metrics.row_height, 2), .w = @max(120, u.checkWidth("Show") + 8), .h = u.theme.metrics.row_height }, "Show", &p.show_password))
            p.password.secure = !p.show_password;
        // A WPA password has 8 to 63 characters (or 64 hex digits).
        const ok = p.password.text.items.len >= 8;
        const cw = u.buttonWidth("Cancel", 90);
        const jw = u.buttonWidth("Join", 90);
        const cancel: Rect = .{ .x = r.x + r.w - 12 - cw, .y = by, .w = cw, .h = bh };
        if (u.button(Id.of("nm-join", 0), .{ .x = cancel.x - 6 - jw, .y = by, .w = jw, .h = bh }, "Join", .{ .enabled = ok }) or (submitted and ok)) {
            p.bus.join(ssid, p.password.text.items);
            return p.stopAsking(app);
        }
        if (u.button(Id.of("nm-cancel", 0), cancel, "Cancel", .{})) p.stopAsking(app);
    }
};

/// A padlock 7 pixels wide and 9 high at `x`, `y`, for a secured network.
fn lock(u: *Ui, x: i32, y: i32) void {
    // The shackle, then the body with its keyhole.
    u.fill(.{ .x = x + 2, .y = y, .w = 3, .h = 1 }, u.theme.palette.black);
    u.fill(.{ .x = x + 1, .y = y + 1, .w = 1, .h = 3 }, u.theme.palette.black);
    u.fill(.{ .x = x + 5, .y = y + 1, .w = 1, .h = 3 }, u.theme.palette.black);
    u.fill(.{ .x = x, .y = y + 4, .w = 7, .h = 5 }, u.theme.palette.black);
    u.fill(.{ .x = x + 3, .y = y + 5, .w = 1, .h = 2 }, u.theme.palette.gray);
}

/// Four bars, as many dark as the signal is strong.
fn bars(u: *Ui, x: i32, y: i32, strength: u8) void {
    const lit: u32 = if (strength > 80) 4 else if (strength > 55) 3 else if (strength > 30) 2 else if (strength > 5) 1 else 0;
    for (0..4) |i| {
        const h: i32 = 5 + @as(i32, @intCast(i)) * 4;
        u.fill(.{ .x = x + @as(i32, @intCast(i)) * 5, .y = y + 18 - h, .w = 3, .h = h }, if (i < lit) u.theme.palette.black else u.theme.palette.shade);
    }
}
