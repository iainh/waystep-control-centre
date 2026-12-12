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

    fn message(app: *App, area: Rect, text: []const u8) !void {
        const u = &app.ui;
        var l = try u.layout(area, .{});
        const g = try l.group(l.root, .{});
        const t = try l.wrapLabel(g, text, .normal, .{});
        l.solve();
        u.frameBox(l.rect(g), "Network");
        u.label(l.rect(t), text, .{ .wrap = true });
    }

    /// What the password panel asks.
    fn askText(buf: []u8, ssid: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "Type the password for \u{201c}{s}\u{201d}.", .{ssid}) catch "";
    }

    const Handle = ui.Layout.Handle;

    /// A wired device's box: its state over its address, beside its
    /// button.
    const Wired = struct { d: *const nm.Device, group: Handle, state: Handle, details: Handle, button: Handle };

    fn addWired(l: *ui.Layout, d: *const nm.Device) !Wired {
        const g = try l.group(l.root, .{});
        const line = try l.row(g, .{});
        const text = try l.column(line, .{ .spacing = .half, .expand = true, .@"align" = .center });
        const state = try l.label(text, "", .normal, .{});
        const details_label = try l.label(text, "", .small, .{});
        const button = try l.button(line, "Disconnect", .{ .min_width = 96, .@"align" = .center });
        return .{ .d = d, .group = g, .state = state, .details = details_label, .button = button };
    }

    /// The Wi-Fi box: its switch, the network in use, and the networks
    /// nearby in the rest of it.
    const Wifi = struct { group: Handle, check: Handle, off: ?Handle, status: Handle, rows: Handle };

    const off_text = "Turned off by airplane mode or a wireless switch.";

    fn addWifi(p: *Page, u: *const Ui, l: *ui.Layout) !Wifi {
        const g = try l.group(l.root, .{ .expand = true });
        const top = try l.row(g, .{});
        const check = try l.checkBox(top, "Wi-Fi", .{ .min_width = 120 });
        const off = if (!p.bus.wifi_hardware) try l.label(top, off_text, .normal, .{ .expand = true, .min_width = 0 }) else null;
        // In from the switch, as what it shows depends on it.
        const status_row = try l.row(g, .{ .spacing = .none });
        _ = try l.leaf(status_row, .fixed(24), .{}, .{});
        const status = try l.label(status_row, "", .small, .{ .expand = true });
        const rows = try l.leaf(g, .{}, .{ .min = rowH(u) }, .{ .expand = true });
        return .{ .group = g, .check = check, .off = off, .status = status, .rows = rows };
    }

    /// The panel asking for a new network's password.
    const Ask = struct { group: Handle, question: Handle, field: Handle, show: Handle, join: Handle, cancel: Handle };

    fn addAsk(l: *ui.Layout, question: []const u8) !Ask {
        const g = try l.group(l.root, .{});
        const q = try l.wrapLabel(g, question, .normal, .{});
        const line = try l.row(g, .{});
        const field = try l.field(line, .{ .@"align" = .center });
        const show = try l.checkBox(line, "Show", .{ .@"align" = .center });
        _ = try l.glue(line);
        const buttons = try l.row(line, .{ .spacing = .half, .@"align" = .center });
        const join = try l.button(buttons, "Join", .{ .min_width = 90 });
        const cancel = try l.button(buttons, "Cancel", .{ .min_width = 90 });
        return .{ .group = g, .question = q, .field = field, .show = show, .join = join, .cancel = cancel };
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
        var l = try u.layout(area, .{ .spacing = .wide });
        var wired_boxes: std.ArrayList(Wired) = .empty;
        for (n.devices.items.items) |*d| {
            if (d.kind != nm.ethernet or !d.managed()) continue;
            try wired_boxes.append(l.gpa, try addWired(&l, d));
        }
        const wifi_device = n.wifiDevice();
        if (wired_boxes.items.len == 0 and wifi_device == null) return message(app, area, "This computer has no network devices that NetworkManager manages.");
        const wifi = if (wifi_device != null) try p.addWifi(u, &l) else null;
        if (wifi == null) _ = try l.glue(l.root);
        var ask_buf: [256]u8 = undefined;
        const question = if (p.asking) |s| askText(&ask_buf, s) else "";
        const ask = if (p.asking != null) try addAsk(&l, question) else null;
        const note = n.err orelse "Networks you join are saved, and joined again by themselves when they are in range.";
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();

        for (wired_boxes.items) |w| p.wired(app, &l, w);
        if (wifi) |h| try p.wifiBox(app, wifi_device.?, &l, h);
        if (ask) |h| try p.passwordPanel(app, &l, h, question);
        u.label(l.rect(note_label), note, .{ .font = u.theme.small, .wrap = true, .color = if (n.err != null) red else null });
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

    fn wired(p: *Page, app: *App, l: *const ui.Layout, h: Wired) void {
        const u = &app.ui;
        const n = p.bus;
        const d = h.d;
        var tb: [64]u8 = undefined;
        u.frameBox(l.rect(h.group), std.fmt.bufPrint(&tb, "Wired ({s})", .{d.iface}) catch "Wired");
        const state: []const u8 = if (d.connected()) "Connected" else if (d.connecting()) "Connecting\u{2026}" else if (d.state == 20) "Cable unplugged" else "Not connected";
        u.label(l.rect(h.state), state, .{});
        if (d.connected()) {
            var lb: [256]u8 = undefined;
            var line: std.Io.Writer = .fixed(&lb);
            details(n, d, &line);
            var fb: [256]u8 = undefined;
            const r = l.rect(h.details);
            u.label(r, ui.fit(u.theme.small, line.buffered(), r.w, &fb), .{ .font = u.theme.small, .color = u.theme.palette.dark_gray });
        }
        const active = d.connected() or d.connecting();
        if (u.button(Id.of(d.path, 1), l.rect(h.button), if (active) "Disconnect" else "Connect", .{ .enabled = d.state >= 30 })) {
            if (active) n.disconnect(d) else n.connectDevice(d);
        }
    }

    fn wifiBox(p: *Page, app: *App, d: *const nm.Device, l: *const ui.Layout, h: Wifi) !void {
        const u = &app.ui;
        const n = p.bus;
        u.frameBox(l.rect(h.group), "Wi-Fi");
        var on = n.wifi_enabled;
        if (u.checkBox(Id.of("nm-wifi", 0), l.rect(h.check), "Wi-Fi", &on)) n.setWifi(on);
        if (h.off) |off| {
            var ob: [256]u8 = undefined;
            const r = l.rect(off);
            u.label(r, ui.fit(u.theme.fonts.normal, off_text, r.w, &ob), .{ .color = red });
        }
        const sr = l.rect(h.status);
        if (!n.wifi_enabled or !n.wifi_hardware) {
            p.scanned = false;
            u.label(sr, "Turn Wi-Fi on to see the networks nearby.", .{ .font = u.theme.small });
            return;
        }
        if (!p.scanned and d.state >= 30 and !u.measuring) {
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
            u.label(sr, ui.fit(u.theme.small, line.buffered(), sr.w, &fb), .{ .font = u.theme.small });
        }
        try p.networks(app, d, l.rect(h.rows), current);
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

    fn networks(p: *Page, app: *App, d: *const nm.Device, inner: Rect, current: []const u8) !void {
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

            // The signal and lock, the name over a line of detail, and
            // the buttons, centred in the row above its rule; the
            // buttons keep their places when a network has no Forget.
            var rl = try u.layout(.{ .x = inner.x, .y = y, .w = w, .h = row_h - 6 }, .{});
            const line = try rl.row(rl.root, .{ .expand = true });
            const icons = try rl.leaf(line, .fixed(31), .fixed(18), .{ .@"align" = .center });
            const text = try rl.column(line, .{ .spacing = .none, .expand = true, .@"align" = .center });
            const name = try rl.label(text, "", .normal, .{});
            const detail = try rl.label(text, "", .small, .{});
            const buttons = try rl.row(line, .{ .spacing = .half, .@"align" = .center });
            const join = try rl.button(buttons, "Disconnect", .{ .min_width = 96 });
            const forget = try rl.button(buttons, "Forget", .{ .min_width = 70 });
            rl.solve();

            const ir = rl.rect(icons);
            bars(u, ir.x + 2, ir.y, ap.strength);
            if (sec != .open) lock(u, ir.x + 23, ir.y + 9);
            var buf: [256]u8 = undefined;
            const nr = rl.rect(name);
            u.label(nr, ui.fit(u.theme.fonts.normal, ssid, nr.w, &buf), .{});

            const in_use = std.mem.eql(u8, ssid, current);
            const joining = if (n.joining) |j| std.mem.eql(u8, j.ssid, ssid) else false;
            var lb: [128]u8 = undefined;
            var status: std.Io.Writer = .fixed(&lb);
            if (joining or (in_use and !d.connected())) {
                status.writeAll("Connecting\u{2026} \u{00b7} ") catch {};
            } else if (in_use) {
                status.writeAll("Connected \u{00b7} ") catch {};
            } else if (saved != null) status.writeAll("Saved \u{00b7} ") catch {};
            status.writeAll(switch (sec) {
                .open => "Open",
                .psk, .sae => "Secured",
                .wep => "Secured with WEP",
                .enterprise => "Secured with a sign-in",
            }) catch {};
            status.print(" \u{00b7} Signal {d}%", .{ap.strength}) catch {};
            var fb: [256]u8 = undefined;
            const dr = rl.rect(detail);
            u.label(dr, ui.fit(u.theme.small, status.buffered(), dr.w, &fb), .{ .font = u.theme.small, .color = u.theme.palette.dark_gray });

            if (u.button(Id.of(ap.path, 1), rl.rect(join), if (in_use) "Disconnect" else "Connect", .{ .enabled = !joining })) {
                if (in_use) n.disconnect(d) else p.connect(app, ssid, sec, saved != null);
            }
            if (saved) |s| {
                if (u.button(Id.of(ap.path, 2), rl.rect(forget), "Forget", .{})) n.forget(s);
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
    fn passwordPanel(p: *Page, app: *App, l: *const ui.Layout, h: Ask, question: []const u8) !void {
        const u = &app.ui;
        const ssid = p.asking.?;
        const field_id = Id.of("nm-password", 0);
        if (p.asked) {
            p.asked = false;
            u.focus = field_id;
        }
        u.frameBox(l.rect(h.group), "Joining a Network");
        u.label(l.rect(h.question), question, .{ .wrap = true });
        const submitted = try u.textField(field_id, &p.password, l.rect(h.field), .{}) == .submitted;
        if (u.checkBox(Id.of("nm-show", 0), l.rect(h.show), "Show", &p.show_password))
            p.password.secure = !p.show_password;
        // A WPA password has 8 to 63 characters (or 64 hex digits).
        const ok = p.password.text.items.len >= 8;
        if (u.button(Id.of("nm-join", 0), l.rect(h.join), "Join", .{ .enabled = ok }) or (submitted and ok)) {
            p.bus.join(ssid, p.password.text.items);
            return p.stopAsking(app);
        }
        if (u.button(Id.of("nm-cancel", 0), l.rect(h.cancel), "Cancel", .{})) p.stopAsking(app);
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
