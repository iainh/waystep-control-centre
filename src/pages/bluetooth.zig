//! Bluetooth: as GNOME's Bluetooth panel and KDE's Bluetooth page, through
//! BlueZ: turning Bluetooth on and off, being visible to other devices,
//! the devices set up (paired) with their state and battery, connecting,
//! disconnecting and forgetting them, and setting up devices nearby,
//! which the page searches for while it shows, nearest first. Each device
//! shows its type's icon, as the icon theme draws it, and its type and
//! maker as BlueZ reports them. Questions while setting a
//! device up, such as whether it shows the same number, appear in a panel
//! at the bottom of the page.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const bluez = @import("../bluez.zig");

const gpa = std.heap.c_allocator;
const max_rows = 64;
const red: ui.Color = .{ .r = 0x90, .g = 0, .b = 0 };
const icon_size = 32;
/// How often the devices nearby are put in order of signal strength, in
/// milliseconds: often enough to follow a device brought close, seldom
/// enough that rows do not jump about under the pointer.
const sort_interval = 3000;

/// A device's row: its icon, its name over a line of detail, and its
/// buttons.
fn rowH(u: *const Ui) i32 {
    return @max(40, @max(u.theme.metrics.line_height + u.theme.metrics.small_height + 10, u.theme.metrics.button_height + 16));
}

/// The note below the list of devices while the page searches.
const searching_note = "Searching for devices nearby\u{2026} Make sure a new device is ready to pair.";
const off_note = "Turn Bluetooth on to use wireless headphones, mice, keyboards and the like.";

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

pub const Page = struct {
    bus: *bluez.Bluez,
    /// The page started a search, which it stops when it is left.
    searching: bool = false,
    top: usize = 0,
    /// The PIN or number typed while setting a device up.
    field: ui.TextField,
    prompt_seen: u32 = 0,
    /// The devices nearby, in the order shown, and when it was last sorted.
    nearby: std.ArrayList([:0]u8) = .empty,
    sorted_at: i64 = 0,
    /// Device icons by BlueZ's icon name, on the page's gray; null when
    /// the theme has none.
    icons: std.StringHashMapUnmanaged(?*raster.Image) = .empty,
    generic: ?*raster.Image = null,

    pub fn init(app: *App) Page {
        const b = gpa.create(bluez.Bluez) catch @panic("out of memory");
        b.* = .{};
        b.open(app.wake_fd);
        return .{ .bus = b, .field = ui.TextField.init(app.ui.theme.fonts.normal, .{ .h = 22 }) };
    }

    /// The page is left: the search stops.
    pub fn leave(p: *Page) void {
        if (!p.searching) return;
        p.searching = false;
        if (p.bus.adapters.items.len > 0) p.bus.discover(p.bus.adapters.items[0].path, false);
    }

    /// The icon for BlueZ's icon name `name`: the 32-pixel one of the
    /// icon theme (hicolor, then Adwaita's legacy PNGs), else a Bluetooth
    /// icon.
    fn icon(p: *Page, app: *App, name_: []const u8) ?*raster.Image {
        // BlueZ names speakers and other audio devices "audio-card", which
        // themes draw as a sound card.
        const name = if (std.mem.eql(u8, name_, "audio-card")) "audio-speakers" else name_;
        if (p.generic == null) p.generic = flatten(raster.loadXpm(gpa, @embedFile("../icons/bluetooth.xpm")) catch null);
        if (name.len == 0) return p.generic;
        if (p.icons.get(name)) |img| return img orelse p.generic;
        var found: ?*raster.Image = null;
        var dirs = app.store.systemDataDirs(gpa, "icons");
        defer {
            for (dirs.items) |d| gpa.free(d);
            dirs.deinit(gpa);
        }
        search: for ([_][]const u8{ "hicolor", "AdwaitaLegacy" }) |theme| {
            for ([_]u32{ 32, 48, 24, 64 }) |size| for ([_][]const u8{ "devices", "legacy" }) |ctx| for (dirs.items) |dir| {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}/{d}x{d}/{s}/{s}.png", .{ dir, theme, size, size, ctx, name }, 0) catch continue;
                if (c.access(path.ptr, c.R_OK) != 0) continue;
                found = flatten(raster.loadImage(gpa, path, .{}) catch continue);
                if (found != null) break :search;
            };
        }
        const key = gpa.dupe(u8, name) catch return found orelse p.generic;
        p.icons.put(gpa, key, found) catch gpa.free(key);
        return found orelse p.generic;
    }

    /// The devices nearby that have told their name, in the order shown,
    /// the strongest signal first: sorted when one is found, and else only
    /// every few seconds, as signals change all the time.
    fn orderNearby(p: *Page, a: *const bluez.Adapter) void {
        const b = p.bus;
        var i: usize = 0;
        while (i < p.nearby.items.len) {
            const di = b.deviceIndex(p.nearby.items[i]);
            if (di != null and showNearby(&b.devices.items[di.?], a)) {
                i += 1;
            } else gpa.free(p.nearby.orderedRemove(i));
        }
        var found = false;
        for (b.devices.items) |*d| {
            if (!showNearby(d, a)) continue;
            for (p.nearby.items) |x| {
                if (std.mem.eql(u8, x, d.path)) break;
            } else {
                p.nearby.append(gpa, gpa.dupeSentinel(u8, d.path, 0) catch continue) catch continue;
                found = true;
            }
        }
        const now = nowMs();
        if (!found and now - p.sorted_at < sort_interval) return;
        p.sorted_at = now;
        std.sort.insertion([:0]u8, p.nearby.items, b, strongerFirst);
    }

    fn message(app: *App, area: Rect, text: []const u8) !void {
        const u = &app.ui;
        var l = try u.layout(area, .{});
        const g = try l.group(l.root, .{});
        const t = try l.wrapLabel(g, text, .normal, .{});
        l.solve();
        u.frameBox(l.rect(g), "Bluetooth");
        u.label(l.rect(t), text, .{ .wrap = true });
    }

    /// What the panel asks while setting a device up.
    fn questionText(b: *bluez.Bluez, buf: []u8) []const u8 {
        const q = b.prompt.?;
        const name = b.nameOf(q.device);
        return switch (q.kind) {
            .confirm => std.fmt.bufPrint(buf, "Does \u{201c}{s}\u{201d} show the number {s}?", .{ name, q.codeText() }),
            .authorize => std.fmt.bufPrint(buf, "Allow \u{201c}{s}\u{201d} to be set up with this computer?", .{name}),
            .pin_code => std.fmt.bufPrint(buf, "Type the PIN for \u{201c}{s}\u{201d}, such as 0000, as its manual gives it.", .{name}),
            .passkey => std.fmt.bufPrint(buf, "Type the six-digit number \u{201c}{s}\u{201d} shows.", .{name}),
            .display_pin, .display_passkey => std.fmt.bufPrint(buf, "Type {s} on \u{201c}{s}\u{201d}, then press Return on it.", .{ q.codeText(), name }),
        } catch "";
    }

    const Handle = ui.Layout.Handle;

    /// The panel asking a question while setting a device up: the
    /// question, a field when the answer is typed, and its buttons.
    const Ask = struct { group: Handle, text: Handle, field: ?Handle, yes: ?Handle, no: Handle };

    fn yesLabel(kind: anytype) []const u8 {
        return switch (kind) {
            .confirm => "It Matches",
            .authorize => "Allow",
            else => "Set Up",
        };
    }

    fn addAsk(l: *ui.Layout, b: *bluez.Bluez, text: []const u8) !Ask {
        const q = b.prompt.?;
        const g = try l.group(l.root, .{});
        const t = try l.wrapLabel(g, text, .normal, .{});
        const line = try l.row(g, .{});
        const typing = q.kind == .pin_code or q.kind == .passkey;
        const field = if (typing) try l.field(line, .{ .@"align" = .center }) else null;
        _ = try l.glue(line);
        const buttons = try l.row(line, .{ .spacing = .half, .@"align" = .center });
        const yes = if (q.kind != .display_pin and q.kind != .display_passkey) try l.button(buttons, yesLabel(q.kind), .{ .min_width = 110 }) else null;
        const no = try l.button(buttons, "Cancel", .{ .min_width = 90 });
        return .{ .group = g, .text = t, .field = field, .yes = yes, .no = no };
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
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
        var l = try u.layout(area, .{ .spacing = .wide });

        // The adapter: a switch, and below it another or a note in from
        // the switch.
        const adapter = try l.group(l.root, .{});
        const top = try l.row(adapter, .{});
        const power = try l.checkBox(top, "Bluetooth", .{ .min_width = 200 });
        const blocked_text = "Blocked by airplane mode or a wireless switch.";
        const blocked = if (std.mem.startsWith(u8, a.power_state, "off-blocked")) try l.label(top, blocked_text, .normal, .{ .expand = true, .min_width = 0 }) else null;
        var vis_buf: [160]u8 = undefined;
        const vis_text = std.fmt.bufPrint(&vis_buf, "Visible to other devices as \u{201c}{s}\u{201d}", .{a.alias}) catch "Visible to other devices";
        var visible: ?Handle = null;
        var off: ?Handle = null;
        if (a.powered) {
            visible = try l.wrapCheckBox(adapter, vis_text, .{});
        } else {
            const indented = try l.row(adapter, .{ .spacing = .none });
            _ = try l.leaf(indented, .fixed(24), .{}, .{});
            off = try l.wrapLabel(indented, off_note, .small, .{ .expand = true });
        }

        // The devices, and room for the searching note below them whether
        // or not it shows, so the list stays put.
        const devices_group = try l.group(l.root, .{ .expand = true });
        const rows = try l.leaf(devices_group, .{}, .{ .min = rowH(u) }, .{ .expand = true });
        const searching = try l.wrapLabel(devices_group, searching_note, .small, .{});

        // A question while setting a device up, below them.
        var ask_buf: [256]u8 = undefined;
        const ask_text = if (b.prompt != null) questionText(b, &ask_buf) else "";
        const ask = if (b.prompt != null) try addAsk(&l, b, ask_text) else null;
        const note = b.err orelse "Devices set up here connect again by themselves when they are on and nearby.";
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();

        // Painted and handled.
        u.frameBox(l.rect(adapter), "Bluetooth");
        var on = a.powered;
        if (u.checkBox(Id.of("bt-power", 0), l.rect(power), "Bluetooth", &on))
            b.setPowered(a.path, on);
        if (blocked) |h| {
            var bb: [256]u8 = undefined;
            const r = l.rect(h);
            u.label(r, ui.fit(u.theme.fonts.normal, blocked_text, r.w, &bb), .{ .color = red });
        }
        if (visible) |h| {
            var vis = a.discoverable;
            if (u.checkBox(Id.of("bt-visible", 0), l.rect(h), vis_text, &vis))
                b.setDiscoverable(a.path, vis);
            if (!p.searching and !u.measuring) {
                b.discover(a.path, true);
                p.searching = true;
            }
        }
        if (off) |h| {
            p.searching = false;
            u.label(l.rect(h), off_note, .{ .font = u.theme.small, .wrap = true });
        }

        u.frameBox(l.rect(devices_group), "Devices");
        if (a.powered) {
            if (a.discovering) u.label(l.rect(searching), searching_note, .{ .font = u.theme.small, .wrap = true, .color = u.theme.palette.dark_gray });
            try p.devices(app, a, l.rect(rows));
        }
        if (ask) |h| try p.question(app, &l, h, ask_text);

        u.label(l.rect(note_label), note, .{ .font = u.theme.small, .wrap = true, .color = if (b.err != null) red else null });
    }

    /// The adapter's devices in `inner`: those set up first, then those
    /// nearby that have told their name, a row each, scrolling when they
    /// do not fit.
    fn devices(p: *Page, app: *App, a: *const bluez.Adapter, inner: Rect) !void {
        const u = &app.ui;
        const b = p.bus;
        var rows: [max_rows]usize = undefined;
        var n: usize = 0;
        for (b.devices.items, 0..) |d, i| {
            if (n == max_rows or !d.paired or !std.mem.eql(u8, d.adapter, a.path)) continue;
            rows[n] = i;
            n += 1;
        }
        p.orderNearby(a);
        for (p.nearby.items) |path| {
            if (n == max_rows) break;
            rows[n] = b.deviceIndex(path) orelse continue;
            n += 1;
        }
        if (n == 0) {
            u.label(.{ .x = inner.x, .y = inner.y + @divTrunc(inner.h - u.theme.metrics.line_height, 2), .w = inner.w, .h = u.theme.metrics.line_height }, "No devices.", .{ .alignment = .center, .color = u.theme.palette.dark_gray });
            return;
        }
        const row_h = rowH(u);
        const visible: usize = @intCast(@max(1, @divTrunc(inner.h, row_h)));
        const max_top = n -| visible;
        var w = inner.w;
        if (n > visible) {
            w -= ui.scroller_width + 8;
            u.scroller(Id.of("bt-scroll", 0), .{ .x = inner.x + inner.w - ui.scroller_width, .y = inner.y, .w = ui.scroller_width, .h = @as(i32, @intCast(visible)) * row_h }, &p.top, .{ .visible = visible, .total = n });
        }
        p.top = @min(p.top, max_top);
        if (u.event == .scroll and inner.contains(u.pointer)) {
            const s = u.event.scroll;
            p.top = if (s < 0) p.top -| @as(usize, @intCast(-s)) else @min(max_top, p.top + @as(usize, @intCast(s)));
            u.event = .none;
            u.changed = true;
        }

        for (rows[p.top..@min(n, p.top + visible)], 0..) |di, k| {
            const d = &b.devices.items[di];
            const y = inner.y + @as(i32, @intCast(k)) * row_h;
            if (k > 0) u.fill(.{ .x = inner.x, .y = y - 3, .w = w, .h = 1 }, u.theme.palette.dark_gray);

            // The icon, the name over a line of detail, and the buttons,
            // centred in the row above its rule.
            var rl = try u.layout(.{ .x = inner.x, .y = y, .w = w, .h = row_h - 6 }, .{});
            const line = try rl.row(rl.root, .{ .expand = true });
            const icon_box = try rl.leaf(line, .fixed(icon_size), .fixed(icon_size), .{ .@"align" = .center });
            const text = try rl.column(line, .{ .spacing = .none, .expand = true, .@"align" = .center });
            const name = try rl.label(text, "", .normal, .{});
            const detail = try rl.label(text, "", .small, .{});
            const buttons = try rl.row(line, .{ .spacing = .half, .@"align" = .center });
            const main = try rl.button(buttons, if (d.paired) "Disconnect" else "Set Up", .{ .min_width = 96 });
            const forget = if (d.paired) try rl.button(buttons, "Forget", .{ .min_width = 70 }) else null;
            rl.solve();

            if (p.icon(app, d.icon)) |img| u.image(img, rl.rect(icon_box));
            var buf: [256]u8 = undefined;
            const nr = rl.rect(name);
            u.label(nr, ui.fit(u.theme.fonts.normal, d.alias, nr.w, &buf), .{});
            var sb: [96]u8 = undefined;
            const state: []const u8 = if (d.busy) |op| switch (op) {
                .connect => "Connecting\u{2026}",
                .disconnect => "Disconnecting\u{2026}",
                .pair => "Setting up\u{2026}",
                .remove => "Forgetting\u{2026}",
            } else if (!d.paired)
                "Not set up"
            else if (d.connected) blk: {
                break :blk if (d.battery) |pct| std.fmt.bufPrint(&sb, "Connected, battery {d}%", .{pct}) catch "Connected" else "Connected";
            } else "Not connected";
            // The type and maker before the state: "Mouse · Logitech · Connected".
            var lb: [192]u8 = undefined;
            var status: std.Io.Writer = .fixed(&lb);
            if (bluez.typeName(d.icon)) |t| status.print("{s} \u{00b7} ", .{t}) catch {};
            if (d.company) |id| if (bluez.maker(id)) |m| status.print("{s} \u{00b7} ", .{m}) catch {};
            status.writeAll(state) catch {};
            var fb: [256]u8 = undefined;
            const dr = rl.rect(detail);
            u.label(dr, ui.fit(u.theme.small, status.buffered(), dr.w, &fb), .{ .font = u.theme.small, .color = u.theme.palette.dark_gray });

            const idle = d.busy == null;
            if (!d.paired) {
                if (u.button(Id.of(d.path, 1), rl.rect(main), "Set Up", .{ .enabled = idle })) b.deviceOp(d.path, .pair);
                continue;
            }
            if (u.button(Id.of(d.path, 1), rl.rect(main), if (d.connected) "Disconnect" else "Connect", .{ .enabled = idle }))
                b.deviceOp(d.path, if (d.connected) .disconnect else .connect);
            if (u.button(Id.of(d.path, 2), rl.rect(forget.?), "Forget", .{ .enabled = idle })) b.deviceOp(d.path, .remove);
        }
    }

    /// The question BlueZ asks while setting a device up.
    fn question(p: *Page, app: *App, l: *const ui.Layout, h: Ask, text: []const u8) !void {
        const u = &app.ui;
        const b = p.bus;
        const q = b.prompt.?;
        const field_id = Id.of("bt-field", 0);
        const typing = q.kind == .pin_code or q.kind == .passkey;
        if (p.prompt_seen != b.prompt_serial) {
            p.prompt_seen = b.prompt_serial;
            p.field.setText(gpa, "") catch {};
            if (typing) u.focus = field_id;
        }
        u.frameBox(l.rect(h.group), "Setting Up a Device");
        u.label(l.rect(h.text), text, .{ .wrap = true });
        var submitted = false;
        if (h.field) |f| submitted = try u.textField(field_id, &p.field, l.rect(f), .{}) == .submitted;
        if (h.yes) |yes| {
            if (u.button(Id.of("bt-yes", 0), l.rect(yes), yesLabel(q.kind), .{ .enabled = !typing or p.field.text.items.len > 0 }) or
                (submitted and p.field.text.items.len > 0))
            {
                b.answer(true, p.field.text.items);
                u.focus = null;
                return;
            }
        }
        if (u.button(Id.of("bt-no", 0), l.rect(h.no), "Cancel", .{})) {
            b.answer(false, "");
            u.focus = null;
        }
    }
};

fn showNearby(d: *const bluez.Device, a: *const bluez.Adapter) bool {
    return !d.paired and d.named and std.mem.eql(u8, d.adapter, a.path);
}

/// Stronger signals first; devices out of range last.
fn strongerFirst(b: *const bluez.Bluez, x: [:0]u8, y: [:0]u8) bool {
    const rx = if (b.deviceIndex(x)) |i| b.devices.items[i].rssi else null;
    const ry = if (b.deviceIndex(y)) |i| b.devices.items[i].rssi else null;
    return (rx orelse std.math.minInt(i16)) > (ry orelse std.math.minInt(i16));
}

/// `img` on the page's gray (null when it did not load).
const page_gray = ui.Palette.default.gray;

fn flatten(img_: ?*raster.Image) ?*raster.Image {
    const img = img_ orelse return null;
    defer img.release();
    const out = raster.Image.create(gpa, img.width, img.height, false) catch return null;
    raster.clearImage(out, raster.Color.rgb(page_gray.r, page_gray.g, page_gray.b));
    raster.combineImages(out, img);
    return out;
}
