//! The battery and power settings on the system bus, as GNOME's Power
//! panel reads them: UPower (org.freedesktop.UPower) for the battery, the
//! lid and the charge limit, power-profiles-daemon for the power mode,
//! and logind for whether the computer can hibernate.
//!
//! Reads block briefly, as accounts.zig's do. Changes that polkit may ask
//! about are sent without waiting; `poll` picks up their replies, so the
//! window keeps drawing while an authentication dialog shows.

const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");

const eql = std.mem.eql;
const props_iface = "org.freedesktop.DBus.Properties";
const upower = "org.freedesktop.UPower";
const timeout = 2000;

/// UPower's Device.State.
pub const State = enum(u32) { unknown = 0, charging = 1, discharging = 2, empty = 3, full = 4, pending_charge = 5, pending_discharge = 6, _ };

pub const Battery = struct {
    path_buf: [128]u8 = undefined,
    path_len: usize = 0,
    percentage: f64 = 0,
    state: State = .unknown,
    /// Seconds; 0 when UPower does not know.
    time_to_empty: i64 = 0,
    time_to_full: i64 = 0,
    energy_full: f64 = 0,
    energy_full_design: f64 = 0,
    cycles: i32 = -1,
    threshold_supported: bool = false,
    threshold_enabled: bool = false,
    threshold_start: u32 = 0,
    threshold_end: u32 = 0,

    pub fn path(b: *const Battery) [:0]const u8 {
        return b.path_buf[0..b.path_len :0];
    }

    /// Its full capacity as a share of when it was new, in percent.
    pub fn health(b: *const Battery) ?f64 {
        if (b.energy_full <= 0 or b.energy_full_design <= 0) return null;
        return @min(100, b.energy_full / b.energy_full_design * 100);
    }
};

/// power-profiles-daemon's names.
pub const profiles = [_][]const u8{ "performance", "balanced", "power-saver" };

/// What power-profiles-daemon answers under: its current name, then its
/// old one.
const ppd = [_]struct { name: [:0]const u8, path: [:0]const u8 }{
    .{ .name = "org.freedesktop.UPower.PowerProfiles", .path = "/org/freedesktop/UPower/PowerProfiles" },
    .{ .name = "net.hadess.PowerProfiles", .path = "/net/hadess/PowerProfiles" },
};

pub const Power = struct {
    conn: ?*c.DBusConnection = null,
    on_battery: bool = false,
    lid: bool = false,
    can_hibernate: bool = false,
    battery: ?Battery = null,
    /// power-profiles-daemon's service, when it runs.
    ppd: ?usize = null,
    /// Which of `profiles` it offers, and the one in use.
    offered: [profiles.len]bool = @splat(false),
    profile: ?usize = null,
    /// A change waiting for its reply.
    pending: ?*c.DBusPendingCall = null,
    pending_what: []const u8 = "",
    /// The last change that failed, for the page to show.
    err: ?[]const u8 = null,

    pub fn open(p: *Power) void {
        const conn = c.dbus_bus_get_private(c.DBUS_BUS_SYSTEM, null) orelse return;
        c.dbus_connection_set_exit_on_disconnect(conn, 0);
        p.conn = conn;
        p.can_hibernate = p.canHibernate();
        p.refresh();
    }

    /// Reads everything again.
    pub fn refresh(p: *Power) void {
        const conn = p.conn orelse return;
        p.on_battery = false;
        p.lid = false;
        if (getAll(conn, upower, "/org/freedesktop/UPower", upower)) |reply| {
            defer c.dbus_message_unref(reply);
            var it: Iter = undefined;
            if (props(reply, &it)) |pr| {
                var ps = pr;
                var key: []const u8 = undefined;
                var v: c.DBusMessageIter = undefined;
                while (ps.next(&key, &v)) {
                    if (eql(u8, key, "OnBattery")) p.on_battery = dbus.boolean(&v, false);
                    if (eql(u8, key, "LidIsPresent")) p.lid = dbus.boolean(&v, false);
                }
            }
        }
        p.battery = p.findBattery();
        p.readProfiles();
    }

    /// Picks up the reply to a change, if it came.
    pub fn poll(p: *Power) void {
        const conn = p.conn orelse return;
        const pc = p.pending orelse return;
        _ = c.dbus_connection_read_write(conn, 0);
        if (c.dbus_pending_call_get_completed(pc) == 0) return;
        p.pending = null;
        defer c.dbus_pending_call_unref(pc);
        const reply = c.dbus_pending_call_steal_reply(pc) orelse return;
        defer c.dbus_message_unref(reply);
        if (c.dbus_message_get_type(reply) == c.DBUS_MESSAGE_TYPE_ERROR) p.err = p.pending_what;
        p.refresh();
    }

    pub fn busy(p: *const Power) bool {
        return p.pending != null;
    }

    /// Turns the battery's charge limit on or off.
    pub fn setChargeLimit(p: *Power, on: bool) void {
        const b = p.battery orelse return;
        const m = c.dbus_message_new_method_call(upower, b.path().ptr, upower ++ ".Device", "EnableChargeThreshold") orelse return;
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        var x: c.dbus_bool_t = @intFromBool(on);
        _ = c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_BOOLEAN, @ptrCast(&x));
        p.send(m, "Could not change the battery's charge limit.");
    }

    /// Changes the power mode to `profiles[i]`.
    pub fn setProfile(p: *Power, i: usize) void {
        const svc = ppd[p.ppd orelse return];
        const m = c.dbus_message_new_method_call(svc.name.ptr, svc.path.ptr, props_iface, "Set") orelse return;
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        dbus.appendBasic(&it, c.DBUS_TYPE_STRING, svc.name.ptr);
        dbus.appendBasic(&it, c.DBUS_TYPE_STRING, "ActiveProfile");
        var v: c.DBusMessageIter = undefined;
        _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_VARIANT, "s", &v);
        var buf: [32]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buf, "{s}", .{profiles[i]}, 0) catch return;
        dbus.appendBasic(&v, c.DBUS_TYPE_STRING, name.ptr);
        _ = c.dbus_message_iter_close_container(&it, &v);
        p.send(m, "Could not change the power mode.");
    }

    /// Sends a change without waiting; polkit may ask first.
    fn send(p: *Power, m: *c.DBusMessage, what: []const u8) void {
        defer c.dbus_message_unref(m);
        const conn = p.conn orelse return;
        if (p.pending) |old| {
            c.dbus_pending_call_cancel(old);
            c.dbus_pending_call_unref(old);
            p.pending = null;
        }
        c.dbus_message_set_allow_interactive_authorization(m, 1);
        p.err = null;
        var pc: ?*c.DBusPendingCall = null;
        if (c.dbus_connection_send_with_reply(conn, m, &pc, 120_000) == 0 or pc == null) {
            p.err = what;
            return;
        }
        c.dbus_connection_flush(conn);
        p.pending = pc;
        p.pending_what = what;
    }

    /// The laptop's own battery: the first UPower device that is a
    /// battery powering the computer.
    fn findBattery(p: *Power) ?Battery {
        const conn = p.conn orelse return null;
        const m = c.dbus_message_new_method_call(upower, "/org/freedesktop/UPower", upower, "EnumerateDevices") orelse return null;
        defer c.dbus_message_unref(m);
        const reply = c.dbus_connection_send_with_reply_and_block(conn, m, timeout, null) orelse return null;
        defer c.dbus_message_unref(reply);
        var r: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply, &r) == 0 or c.dbus_message_iter_get_arg_type(&r) != c.DBUS_TYPE_ARRAY) return null;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&r, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_OBJECT_PATH) : (_ = c.dbus_message_iter_next(&arr)) {
            if (readBattery(conn, dbus.string(&arr))) |b| return b;
        }
        return null;
    }

    fn readProfiles(p: *Power) void {
        const conn = p.conn orelse return;
        p.ppd = null;
        p.profile = null;
        p.offered = @splat(false);
        for (ppd, 0..) |svc, n| {
            if (c.dbus_bus_name_has_owner(conn, svc.name.ptr, null) == 0) continue;
            const reply = getAll(conn, svc.name, svc.path, svc.name) orelse continue;
            defer c.dbus_message_unref(reply);
            p.ppd = n;
            var it: Iter = undefined;
            var ps = props(reply, &it) orelse return;
            var key: []const u8 = undefined;
            var v: c.DBusMessageIter = undefined;
            while (ps.next(&key, &v)) {
                if (eql(u8, key, "ActiveProfile")) p.profile = indexOf(dbus.string(&v));
                if (eql(u8, key, "Profiles") and c.dbus_message_iter_get_arg_type(&v) == c.DBUS_TYPE_ARRAY) {
                    // aa{sv}: each offered profile's "Profile".
                    var list: c.DBusMessageIter = undefined;
                    c.dbus_message_iter_recurse(&v, &list);
                    while (c.dbus_message_iter_get_arg_type(&list) == c.DBUS_TYPE_ARRAY) : (_ = c.dbus_message_iter_next(&list)) {
                        var one = dbus.Props.init(&list) orelse continue;
                        var k: []const u8 = undefined;
                        var pv: c.DBusMessageIter = undefined;
                        while (one.next(&k, &pv)) if (eql(u8, k, "Profile")) {
                            if (indexOf(dbus.string(&pv))) |i| p.offered[i] = true;
                        };
                    }
                }
            }
            return;
        }
    }

    fn canHibernate(p: *Power) bool {
        const conn = p.conn orelse return false;
        const m = c.dbus_message_new_method_call("org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "CanHibernate") orelse return false;
        defer c.dbus_message_unref(m);
        const reply = c.dbus_connection_send_with_reply_and_block(conn, m, timeout, null) orelse return false;
        defer c.dbus_message_unref(reply);
        var r: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply, &r) == 0) return false;
        const s = dbus.string(&r);
        return eql(u8, s, "yes") or eql(u8, s, "challenge");
    }
};

fn indexOf(name: []const u8) ?usize {
    for (profiles, 0..) |n, i| if (eql(u8, n, name)) return i;
    return null;
}

const Iter = c.DBusMessageIter;

/// The a{sv} a GetAll reply holds; `it` must outlive it.
fn props(reply: *c.DBusMessage, it: *Iter) ?dbus.Props {
    if (c.dbus_message_iter_init(reply, it) == 0) return null;
    return dbus.Props.init(it);
}

fn getAll(conn: *c.DBusConnection, service: [:0]const u8, path: [:0]const u8, iface: [:0]const u8) ?*c.DBusMessage {
    const m = c.dbus_message_new_method_call(service.ptr, path.ptr, props_iface, "GetAll") orelse return null;
    defer c.dbus_message_unref(m);
    var it: c.DBusMessageIter = undefined;
    c.dbus_message_iter_init_append(m, &it);
    dbus.appendBasic(&it, c.DBUS_TYPE_STRING, iface.ptr);
    const reply = c.dbus_connection_send_with_reply_and_block(conn, m, timeout, null) orelse return null;
    if (c.dbus_message_get_type(reply) != c.DBUS_MESSAGE_TYPE_METHOD_RETURN) {
        c.dbus_message_unref(reply);
        return null;
    }
    return reply;
}

/// The device at `path` when it is a battery that powers the computer.
fn readBattery(conn: *c.DBusConnection, path: []const u8) ?Battery {
    var b: Battery = .{};
    const z = std.fmt.bufPrintSentinel(&b.path_buf, "{s}", .{path}, 0) catch return null;
    b.path_len = z.len;
    const reply = getAll(conn, upower, z, upower ++ ".Device") orelse return null;
    defer c.dbus_message_unref(reply);
    var it: Iter = undefined;
    var ps = props(reply, &it) orelse return null;
    var kind: u32 = 0;
    var supply = false;
    var present = false;
    var key: []const u8 = undefined;
    var v: c.DBusMessageIter = undefined;
    while (ps.next(&key, &v)) {
        if (eql(u8, key, "Type")) kind = dbus.basic(u32, &v, c.DBUS_TYPE_UINT32) orelse 0;
        if (eql(u8, key, "PowerSupply")) supply = dbus.boolean(&v, false);
        if (eql(u8, key, "IsPresent")) present = dbus.boolean(&v, false);
        if (eql(u8, key, "Percentage")) b.percentage = dbus.basic(f64, &v, c.DBUS_TYPE_DOUBLE) orelse 0;
        if (eql(u8, key, "State")) b.state = @enumFromInt(dbus.basic(u32, &v, c.DBUS_TYPE_UINT32) orelse 0);
        if (eql(u8, key, "TimeToEmpty")) b.time_to_empty = dbus.basic(i64, &v, c.DBUS_TYPE_INT64) orelse 0;
        if (eql(u8, key, "TimeToFull")) b.time_to_full = dbus.basic(i64, &v, c.DBUS_TYPE_INT64) orelse 0;
        if (eql(u8, key, "EnergyFull")) b.energy_full = dbus.basic(f64, &v, c.DBUS_TYPE_DOUBLE) orelse 0;
        if (eql(u8, key, "EnergyFullDesign")) b.energy_full_design = dbus.basic(f64, &v, c.DBUS_TYPE_DOUBLE) orelse 0;
        if (eql(u8, key, "ChargeCycles")) b.cycles = dbus.basic(i32, &v, c.DBUS_TYPE_INT32) orelse -1;
        if (eql(u8, key, "ChargeThresholdSupported")) b.threshold_supported = dbus.boolean(&v, false);
        if (eql(u8, key, "ChargeThresholdEnabled")) b.threshold_enabled = dbus.boolean(&v, false);
        if (eql(u8, key, "ChargeStartThreshold")) b.threshold_start = dbus.basic(u32, &v, c.DBUS_TYPE_UINT32) orelse 0;
        if (eql(u8, key, "ChargeEndThreshold")) b.threshold_end = dbus.basic(u32, &v, c.DBUS_TYPE_UINT32) orelse 0;
    }
    // UPower's DeviceKind 2 is a battery.
    if (kind != 2 or !supply or !present) return null;
    return b;
}
