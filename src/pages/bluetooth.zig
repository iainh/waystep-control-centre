//! Bluetooth: as GNOME's Bluetooth panel and KDE's Bluetooth page, through
//! BlueZ: turning Bluetooth on and off, being visible to other devices,
//! the devices set up (paired) with their state and battery, connecting,
//! disconnecting and forgetting them, and setting up devices nearby,
//! which the page searches for while it shows. Questions while setting a
//! device up, such as whether it shows the same number, appear in a panel
//! at the bottom of the page.

const std = @import("std");
const toolkit = @import("toolkit");
const wings = toolkit.wings;
const ui_mod = @import("../ui.zig");
const Ui = ui_mod.Ui;
const Rect = ui_mod.Rect;
const App = @import("../main.zig").App;
const bluez = @import("../bluez.zig");

const gpa = std.heap.c_allocator;
const row_h = 40;
const max_rows = 64;
const red: wings.Rgb = .{ .r = 0x90, .g = 0, .b = 0 };

pub const Page = struct {
    bus: *bluez.Bluez,
    /// The page started a search, which it stops when it is left.
    searching: bool = false,
    top: usize = 0,
    /// The PIN or number typed while setting a device up.
    field: wings.TextField,
    prompt_seen: u32 = 0,

    pub fn init(app: *App) Page {
        const b = gpa.create(bluez.Bluez) catch @panic("out of memory");
        b.* = .{};
        b.open(app.wake_fd);
        return .{ .bus = b, .field = wings.TextField.init(app.ui.scr.normal_font, .{ .h = 22 }) };
    }

    /// The page is left: the search stops.
    pub fn leave(p: *Page) void {
        if (!p.searching) return;
        p.searching = false;
        if (p.bus.adapters.items.len > 0) p.bus.discover(p.bus.adapters.items[0].path, false);
    }

    fn message(app: *App, area: Rect, text: []const u8) void {
        const r: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = 70 };
        app.ui.frameBox(r, "Bluetooth");
        app.ui.label(.{ .x = r.x + 12, .y = r.y + 22, .w = r.w - 24, .h = 34 }, text, .{ .wrap = true });
    }

    pub fn pass(p: *Page, app: *App, area: Rect) void {
        const u = &app.ui;
        const b = p.bus;
        switch (b.state) {
            .no_bus => return message(app, area, "There is no system bus, so Bluetooth cannot be reached."),
            .unknown => return message(app, area, "Asking the Bluetooth service\u{2026}"),
            .absent => return message(app, area, "The Bluetooth service (bluetoothd) is not running."),
            .running => {},
        }
        if (b.adapters.items.len == 0) return message(app, area, "This computer has no Bluetooth adapter.");
        const a = &b.adapters.items[0];

        // The adapter.
        const ar: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = 76 };
        u.frameBox(ar, "Bluetooth");
        var on = a.powered;
        if (u.checkBox(Ui.id("bt-power", 0), .{ .x = ar.x + 12, .y = ar.y + 20, .w = 200, .h = 20 }, "Bluetooth", &on))
            b.setPowered(a.path, on);
        if (std.mem.startsWith(u8, a.power_state, "off-blocked")) {
            u.label(.{ .x = ar.x + 214, .y = ar.y + 23, .w = ar.w - 226, .h = 16 }, "Blocked by airplane mode or a wireless switch.", .{ .color = red });
        }
        if (a.powered) {
            var vis = a.discoverable;
            var buf: [160]u8 = undefined;
            const label = std.fmt.bufPrint(&buf, "Visible to other devices as \u{201c}{s}\u{201d}", .{a.alias}) catch "Visible to other devices";
            if (u.checkBox(Ui.id("bt-visible", 0), .{ .x = ar.x + 12, .y = ar.y + 46, .w = ar.w - 24, .h = 20 }, label, &vis))
                b.setDiscoverable(a.path, vis);
            if (!p.searching) {
                b.discover(a.path, true);
                p.searching = true;
            }
        } else {
            p.searching = false;
            u.label(.{ .x = ar.x + 36, .y = ar.y + 48, .w = ar.w - 48, .h = 14 }, "Turn Bluetooth on to use wireless headphones, mice, keyboards and the like.", .{ .font = u.small_font });
        }

        // A question while setting a device up takes the bottom.
        const prompt_h: i32 = if (b.prompt != null) 104 else 0;
        const dr: Rect = .{ .x = area.x, .y = ar.y + ar.h + 10, .w = area.w, .h = area.y + area.h - ar.y - ar.h - 10 - 18 - (if (prompt_h > 0) prompt_h + 10 else 0) };
        u.frameBox(dr, "Devices");
        if (a.powered) p.devices(app, a, dr);
        if (b.prompt != null) p.question(app, .{ .x = area.x, .y = dr.y + dr.h + 10, .w = area.w, .h = prompt_h });

        const note = b.err orelse "Devices set up here connect again by themselves when they are on and nearby.";
        u.label(.{ .x = area.x, .y = area.y + area.h - 14, .w = area.w, .h = 14 }, note, .{ .font = u.small_font, .color = if (b.err != null) red else wings.black });
    }

    /// The adapter's devices: those set up first, then those nearby that
    /// have told their name.
    fn devices(p: *Page, app: *App, a: *const bluez.Adapter, fr: Rect) void {
        const u = &app.ui;
        const b = p.bus;
        var rows: [max_rows]usize = undefined;
        var n: usize = 0;
        for ([_]bool{ true, false }) |paired| {
            for (b.devices.items, 0..) |d, i| {
                if (n == max_rows or d.paired != paired or !std.mem.eql(u8, d.adapter, a.path)) continue;
                if (!paired and !d.named) continue;
                rows[n] = i;
                n += 1;
            }
        }
        const inner: Rect = .{ .x = fr.x + 12, .y = fr.y + 20, .w = fr.w - 24, .h = fr.h - 44 };
        const searching = if (a.discovering) "Searching for devices nearby\u{2026} Make sure a new device is ready to pair." else "";
        u.label(.{ .x = inner.x, .y = fr.y + fr.h - 20, .w = inner.w, .h = 14 }, searching, .{ .font = u.small_font, .color = wings.dark_gray });
        if (n == 0) {
            u.label(.{ .x = inner.x, .y = inner.y + @divTrunc(inner.h - 16, 2), .w = inner.w, .h = 16 }, "No devices.", .{ .alignment = .center, .color = wings.dark_gray });
            return;
        }
        const visible: usize = @intCast(@max(1, @divTrunc(inner.h, row_h)));
        const max_top = n -| visible;
        var w = inner.w;
        if (n > visible) {
            w -= Ui.scroller_width + 8;
            u.scroller(Ui.id("bt-scroll", 0), .{ .x = inner.x + inner.w - Ui.scroller_width, .y = inner.y, .w = Ui.scroller_width, .h = @as(i32, @intCast(visible)) * row_h }, &p.top, max_top, visible, n);
        }
        p.top = @min(p.top, max_top);
        if (u.ev == .scroll and inner.contains(u.mx, u.my)) {
            const s = u.ev.scroll;
            p.top = if (s < 0) p.top -| @as(usize, @intCast(-s)) else @min(max_top, p.top + @as(usize, @intCast(s)));
            u.ev = .none;
            u.changed = true;
        }

        for (rows[p.top..@min(n, p.top + visible)], 0..) |di, k| {
            const d = &b.devices.items[di];
            const y = inner.y + @as(i32, @intCast(k)) * row_h;
            if (k > 0) u.fill(.{ .x = inner.x, .y = y - 3, .w = w, .h = 1 }, wings.dark_gray);
            const bw: i32 = 96;
            const fw: i32 = 70;
            const text_w = w - bw - 6 - (if (d.paired) fw + 6 else 0) - 8;
            var buf: [256]u8 = undefined;
            u.label(.{ .x = inner.x, .y = y + 2, .w = text_w, .h = 16 }, ui_mod.fit(u.scr.normal_font, d.alias, text_w, &buf), .{});
            var sb: [96]u8 = undefined;
            const status: []const u8 = if (d.busy) |op| switch (op) {
                .connect => "Connecting\u{2026}",
                .disconnect => "Disconnecting\u{2026}",
                .pair => "Setting up\u{2026}",
                .remove => "Forgetting\u{2026}",
            } else if (!d.paired)
                "Not set up"
            else if (d.connected) blk: {
                break :blk if (d.battery) |pct| std.fmt.bufPrint(&sb, "Connected, battery {d}%", .{pct}) catch "Connected" else "Connected";
            } else "Not connected";
            u.label(.{ .x = inner.x, .y = y + 19, .w = text_w, .h = 12 }, status, .{ .font = u.small_font, .color = wings.dark_gray });

            var x = inner.x + w - bw - (if (d.paired) fw + 6 else 0);
            const idle = d.busy == null;
            const br: Rect = .{ .x = x, .y = y + 5, .w = bw, .h = 24 };
            if (!d.paired) {
                if (u.button(Ui.id(d.path, 1), br, "Set Up", idle)) b.deviceOp(d.path, .pair);
                continue;
            }
            if (u.button(Ui.id(d.path, 1), br, if (d.connected) "Disconnect" else "Connect", idle))
                b.deviceOp(d.path, if (d.connected) .disconnect else .connect);
            x += bw + 6;
            if (u.button(Ui.id(d.path, 2), .{ .x = x, .y = y + 5, .w = fw, .h = 24 }, "Forget", idle)) b.deviceOp(d.path, .remove);
        }
    }

    /// The question BlueZ asks while setting a device up.
    fn question(p: *Page, app: *App, r: Rect) void {
        const u = &app.ui;
        const b = p.bus;
        const q = b.prompt.?;
        const field_id = Ui.id("bt-field", 0);
        const typing = q.kind == .pin_code or q.kind == .passkey;
        if (p.prompt_seen != b.prompt_serial) {
            p.prompt_seen = b.prompt_serial;
            p.field.setText("");
            if (typing) u.focus = field_id;
        }
        u.frameBox(r, "Setting Up a Device");
        const name = b.nameOf(q.device);
        var buf: [256]u8 = undefined;
        const text = switch (q.kind) {
            .confirm => std.fmt.bufPrint(&buf, "Does \u{201c}{s}\u{201d} show the number {s}?", .{ name, q.codeText() }),
            .authorize => std.fmt.bufPrint(&buf, "Allow \u{201c}{s}\u{201d} to be set up with this computer?", .{name}),
            .pin_code => std.fmt.bufPrint(&buf, "Type the PIN for \u{201c}{s}\u{201d}, such as 0000, as its manual gives it.", .{name}),
            .passkey => std.fmt.bufPrint(&buf, "Type the six-digit number \u{201c}{s}\u{201d} shows.", .{name}),
            .display_pin, .display_passkey => std.fmt.bufPrint(&buf, "Type {s} on \u{201c}{s}\u{201d}, then press Return on it.", .{ q.codeText(), name }),
        } catch "";
        u.label(.{ .x = r.x + 12, .y = r.y + 22, .w = r.w - 24, .h = 32 }, text, .{ .wrap = true });
        const by = r.y + r.h - 34;
        var submitted = false;
        if (typing) submitted = u.textField(field_id, &p.field, .{ .x = r.x + 12, .y = by + 1, .w = 160, .h = 22 }) == .submitted;
        const cancel: Rect = .{ .x = r.x + r.w - 12 - 90, .y = by, .w = 90, .h = 24 };
        if (q.kind != .display_pin and q.kind != .display_passkey) {
            const yes_label = switch (q.kind) {
                .confirm => "It Matches",
                .authorize => "Allow",
                else => "Set Up",
            };
            if (u.button(Ui.id("bt-yes", 0), .{ .x = cancel.x - 6 - 110, .y = by, .w = 110, .h = 24 }, yes_label, !typing or p.field.text.items.len > 0) or
                (submitted and p.field.text.items.len > 0))
            {
                b.answer(true, p.field.text.items);
                u.focus = null;
                return;
            }
        }
        if (u.button(Ui.id("bt-no", 0), cancel, "Cancel", true)) {
            b.answer(false, "");
            u.focus = null;
        }
    }
};
