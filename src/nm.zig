//! Networks through NetworkManager (org.freedesktop.NetworkManager on the
//! system bus), as GNOME's Network and Wi-Fi panels use it, or through
//! wifid where it runs instead (wifid.zig fills in the same objects): the devices,
//! access points, active connections, addresses and saved connections its
//! ObjectManager reports, kept up to date from its signals; turning Wi-Fi
//! on and off; joining a Wi-Fi network, with its password the first time;
//! connecting and disconnecting a device; and forgetting a network.
//!
//! It runs on the window's thread, as bluez.zig does: `fd` is polled with
//! the window's, and `ready` reads and handles what came. Every call is
//! asynchronous; its reply is handled when it comes.

const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");
const wifid = @import("wifid.zig");
const Props = dbus.Props;
const setString = dbus.setString;
const boolean = dbus.boolean;
const string = dbus.string;
const basic = dbus.basic;
const appendBasic = dbus.appendBasic;

const gpa = std.heap.c_allocator;
const eql = std.mem.eql;

const nm = "org.freedesktop.NetworkManager";
const nm_path = "/org/freedesktop/NetworkManager";
const device_iface = "org.freedesktop.NetworkManager.Device";
const connection_iface = "org.freedesktop.NetworkManager.Settings.Connection";
const props_iface = "org.freedesktop.DBus.Properties";
const om_iface = "org.freedesktop.DBus.ObjectManager";

/// NMDeviceType.
pub const ethernet = 1;
pub const wifi = 2;

pub const Device = struct {
    path: [:0]u8,
    iface: []u8 = &.{},
    kind: u32 = 0,
    /// NMDeviceState: 10 unmanaged, 20 unavailable (no cable, Wi-Fi off),
    /// 30 disconnected, 40 to 90 connecting, 100 activated, 120 failed.
    state: u32 = 0,
    /// The paths of its IP4Config and, for Wi-Fi, the access point in
    /// use; "/" for none.
    ip4: []u8 = &.{},
    active_ap: []u8 = &.{},

    pub fn connected(d: *const Device) bool {
        return d.state == 100;
    }

    pub fn connecting(d: *const Device) bool {
        return d.state >= 40 and d.state < 100;
    }

    pub fn managed(d: *const Device) bool {
        return d.state > 10;
    }
};

pub const AccessPoint = struct {
    path: [:0]u8,
    ssid: []u8 = &.{},
    /// Percent.
    strength: u8 = 0,
    flags: u32 = 0,
    wpa: u32 = 0,
    rsn: u32 = 0,
};

pub const Active = struct {
    path: [:0]u8,
    /// NMActiveConnectionState: 1 activating, 2 activated, 3
    /// deactivating, 4 deactivated.
    state: u32 = 0,
};

pub const Ip4 = struct {
    path: [:0]u8,
    /// "192.168.1.5/24".
    address: []u8 = &.{},
    gateway: []u8 = &.{},
    /// The name servers, separated by ", ".
    dns: []u8 = &.{},
};

/// A saved connection (a profile).
pub const Saved = struct {
    path: [:0]u8,
    id: []u8 = &.{},
    /// "802-11-wireless", "802-3-ethernet" and the like.
    kind: []u8 = &.{},
    ssid: []u8 = &.{},
};

/// What joining a Wi-Fi network needs.
pub const Security = enum { open, psk, sae, wep, enterprise };

pub fn security(ap: *const AccessPoint) Security {
    // NM80211ApSecurityFlags' key management bits.
    const m = ap.wpa | ap.rsn;
    if (m & 0x100 != 0) return .psk;
    if (m & 0x400 != 0) return .sae;
    if (m & (0x200 | 0x2000) != 0) return .enterprise;
    // Privacy without WPA is WEP; OWE (0x800) needs nothing typed.
    if (m == 0 and ap.flags & 1 != 0) return .wep;
    return .open;
}

/// Objects of one interface by path.
fn Objects(comptime T: type) type {
    return struct {
        items: std.ArrayList(T) = .empty,
        const Self = @This();

        pub fn get(s: *Self, path: []const u8) ?*T {
            for (s.items.items) |*x| {
                if (eql(u8, x.path, path)) return x;
            }
            return null;
        }

        pub fn add(s: *Self, path: []const u8) ?*T {
            if (s.get(path)) |x| return x;
            const p = gpa.dupeSentinel(u8, path, 0) catch return null;
            s.items.append(gpa, .{ .path = p }) catch {
                gpa.free(p);
                return null;
            };
            return &s.items.items[s.items.items.len - 1];
        }

        fn remove(s: *Self, path: []const u8) void {
            for (s.items.items, 0..) |*x, i| {
                if (!eql(u8, x.path, path)) continue;
                free(x);
                _ = s.items.orderedRemove(i);
                return;
            }
        }

        pub fn clear(s: *Self) void {
            for (s.items.items) |*x| free(x);
            s.items.clearRetainingCapacity();
        }

        fn free(x: *T) void {
            const info = @typeInfo(T).@"struct";
            inline for (info.field_names, info.field_types) |name, t| {
                if (t == []u8 or t == [:0]u8) gpa.free(@field(x, name));
            }
        }
    };
}

/// A Wi-Fi network being joined, until it connects or fails.
const Join = struct {
    ssid: []u8,
    /// Its saved connection was used.
    saved: bool = false,
    secured: bool = false,
    /// The active connection, once NetworkManager answers, and the
    /// connection it saved for a new network.
    active: ?[:0]u8 = null,
    added: ?[:0]u8 = null,
    /// The active connection has been seen.
    seen: bool = false,
};

pub const State = enum { no_bus, unknown, running, absent };

pub const Nm = struct {
    conn: ?*c.DBusConnection = null,
    fd: i32 = -1,
    state: State = .no_bus,
    wake_fd: i32 = -1,
    wifi_enabled: bool = false,
    /// False when a wireless switch or airplane mode turns Wi-Fi off.
    wifi_hardware: bool = true,
    devices: Objects(Device) = .{},
    aps: Objects(AccessPoint) = .{},
    actives: Objects(Active) = .{},
    ip4s: Objects(Ip4) = .{},
    saved: Objects(Saved) = .{},
    joining: ?Join = null,
    /// Set when wifid manages the network instead of NetworkManager.
    wifid: ?*wifid.Client = null,
    /// The last failure, for the page to show.
    err: ?[]const u8 = null,
    err_buf: [240]u8 = undefined,

    /// Connects to wifid when it is there, else to the system bus and
    /// asks NetworkManager for its objects. `n` must not move.
    pub fn open(n: *Nm, wake_fd: i32) void {
        n.wake_fd = wake_fd;
        if (wifid.Client.open()) |w| {
            n.wifid = w;
            n.fd = w.epoll;
            n.state = .unknown;
            return;
        }
        const conn = c.dbus_bus_get_private(c.DBUS_BUS_SYSTEM, null) orelse return;
        n.conn = conn;
        c.dbus_connection_set_dispatch_status_function(conn, onDispatchStatus, n, null);
        c.dbus_connection_set_exit_on_disconnect(conn, 0);
        var fd: c_int = -1;
        if (c.dbus_connection_get_unix_fd(conn, &fd) != 0) n.fd = fd;
        n.state = .unknown;
        _ = c.dbus_connection_add_filter(conn, onSignal, n, null);
        for ([_][*:0]const u8{
            "type='signal',sender='org.freedesktop.NetworkManager',interface='org.freedesktop.DBus.ObjectManager'",
            "type='signal',sender='org.freedesktop.NetworkManager',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged'",
            "type='signal',sender='org.freedesktop.NetworkManager',interface='org.freedesktop.NetworkManager.Settings.Connection',member='Updated'",
            "type='signal',sender='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.freedesktop.NetworkManager'",
        }) |rule| c.dbus_bus_add_match(conn, rule, null);
        n.start();
        n.pump();
    }

    /// The socket is readable: reads and handles what came.
    pub fn ready(n: *Nm) void {
        if (n.wifid) |w| return w.ready(n);
        const conn = n.conn orelse return;
        _ = c.dbus_connection_read_write(conn, 0);
        n.pump();
        if (c.dbus_connection_get_is_connected(conn) == 0) {
            // The bus went away: poll a descriptor that is never readable.
            const dead = c.eventfd(0, c.EFD_CLOEXEC);
            if (dead >= 0 and n.fd >= 0) {
                _ = c.dup2(dead, n.fd);
                _ = c.close(dead);
            }
            n.lost();
            n.state = .no_bus;
        }
    }

    fn onDispatchStatus(_: ?*c.DBusConnection, status: c.DBusDispatchStatus, data: ?*anyopaque) callconv(.c) void {
        const n: *Nm = @ptrCast(@alignCast(data));
        if (status != c.DBUS_DISPATCH_DATA_REMAINS or n.wake_fd < 0) return;
        const one: u64 = 1;
        _ = c.write(n.wake_fd, &one, 8);
    }

    fn pump(n: *Nm) void {
        const conn = n.conn orelse return;
        while (c.dbus_connection_dispatch(conn) == c.DBUS_DISPATCH_DATA_REMAINS) {}
        c.dbus_connection_flush(conn);
        n.checkJoin();
    }

    pub fn fail(n: *Nm, comptime fmt: []const u8, args: anytype) void {
        n.err = std.fmt.bufPrint(&n.err_buf, fmt, args) catch "Something went wrong.";
    }

    // ---- what the page asks about ----

    /// What manages the network, for the page to name.
    pub fn service(n: *const Nm) []const u8 {
        return if (n.wifid != null) "wifid" else "NetworkManager";
    }

    /// The first Wi-Fi device NetworkManager manages.
    pub fn wifiDevice(n: *Nm) ?*Device {
        for (n.devices.items.items) |*d| {
            if (d.kind == wifi and d.managed()) return d;
        }
        return null;
    }

    /// The strongest access point of network `ssid`.
    pub fn best(n: *Nm, ssid: []const u8) ?*AccessPoint {
        var found: ?*AccessPoint = null;
        for (n.aps.items.items) |*ap| {
            if (!eql(u8, ap.ssid, ssid)) continue;
            if (found == null or ap.strength > found.?.strength) found = ap;
        }
        return found;
    }

    pub fn savedFor(n: *Nm, ssid: []const u8) ?*Saved {
        for (n.saved.items.items) |*s| {
            if (eql(u8, s.kind, "802-11-wireless") and eql(u8, s.ssid, ssid)) return s;
        }
        return null;
    }

    /// The network the Wi-Fi device uses or is joining, else "".
    pub fn activeSsid(n: *Nm) []const u8 {
        const d = n.wifiDevice() orelse return "";
        if (!d.connected() and !d.connecting()) return "";
        const ap = n.aps.get(d.active_ap) orelse return "";
        return ap.ssid;
    }

    pub fn ip4Of(n: *Nm, d: *const Device) ?*Ip4 {
        return n.ip4s.get(d.ip4);
    }

    // ---- NetworkManager coming and going ----

    fn start(n: *Nm) void {
        const m = c.dbus_message_new_method_call(nm, "/org/freedesktop", om_iface, "GetManagedObjects") orelse return;
        n.send(m, .{ .kind = .objects });
    }

    pub fn lost(n: *Nm) void {
        n.state = .absent;
        n.devices.clear();
        n.aps.clear();
        n.actives.clear();
        n.ip4s.clear();
        n.saved.clear();
        n.dropJoin();
    }

    // ---- calls ----

    const Reply = struct {
        /// Set by `send`.
        n: *Nm = undefined,
        kind: enum { objects, settings, join, wired, op, ignore },
        path: ?[:0]u8 = null,
        /// A join that added a connection: the reply has its path first.
        added: bool = false,
        /// What an `op` that fails shows.
        fail_text: []const u8 = "Something went wrong.",
    };

    fn method(path: []const u8, iface: [*:0]const u8, name: [*:0]const u8) ?*c.DBusMessage {
        var pb: [256]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&pb, "{s}", .{path}, 0) catch return null;
        return c.dbus_message_new_method_call(nm, p.ptr, iface, name);
    }

    /// Sends `m` (and unrefs it); `r` handles the reply.
    fn send(n: *Nm, m: *c.DBusMessage, r: Reply) void {
        defer c.dbus_message_unref(m);
        const conn = n.conn orelse return;
        var pending: ?*c.DBusPendingCall = null;
        if (c.dbus_connection_send_with_reply(conn, m, &pending, c.DBUS_TIMEOUT_INFINITE) == 0) return;
        const p = pending orelse return;
        defer c.dbus_pending_call_unref(p);
        const data = gpa.create(Reply) catch return;
        data.* = r;
        data.n = n;
        _ = c.dbus_pending_call_set_notify(p, onReply, data, freeReply);
        c.dbus_connection_flush(conn);
    }

    fn freeReply(data: ?*anyopaque) callconv(.c) void {
        const r: *Reply = @ptrCast(@alignCast(data));
        if (r.path) |p| gpa.free(p);
        gpa.destroy(r);
    }

    fn onReply(pending: ?*c.DBusPendingCall, data: ?*anyopaque) callconv(.c) void {
        const r: *Reply = @ptrCast(@alignCast(data));
        const n = r.n;
        const m = c.dbus_pending_call_steal_reply(pending) orelse return;
        defer c.dbus_message_unref(m);
        const failed = c.dbus_message_get_type(m) == c.DBUS_MESSAGE_TYPE_ERROR;
        const en = c.dbus_message_get_error_name(m);
        const err_name: []const u8 = if (failed and en != null) std.mem.span(en) else "";
        const denied = std.mem.endsWith(u8, err_name, "PermissionDenied") or std.mem.endsWith(u8, err_name, "AccessDenied");
        switch (r.kind) {
            .objects => {
                n.lost();
                if (!failed) {
                    n.state = .running;
                    n.readObjects(m);
                }
            },
            .settings => if (!failed) n.readSettings(r.path.?, m),
            .join => if (failed) {
                if (denied) {
                    n.dropJoin();
                    n.fail("You are not allowed to change the network settings.", .{});
                } else n.joinFailed();
            } else if (n.joining) |*j| {
                var it: c.DBusMessageIter = undefined;
                if (c.dbus_message_iter_init(m, &it) != 0) {
                    if (r.added) {
                        j.added = gpa.dupeSentinel(u8, string(&it), 0) catch null;
                        _ = c.dbus_message_iter_next(&it);
                    }
                    j.active = gpa.dupeSentinel(u8, string(&it), 0) catch null;
                }
                n.checkJoin();
            },
            // No connection suits the device: make one for it.
            .wired => if (failed) n.addAndActivate(r.path.?, "/", null, null, .{ .kind = .op, .fail_text = "Could not connect the wired network." }),
            .op => if (failed) {
                n.err = if (denied) "You are not allowed to change the network settings." else r.fail_text;
            },
            .ignore => {},
        }
    }

    /// Turns Wi-Fi on or off.
    pub fn setWifi(n: *Nm, on: bool) void {
        n.err = null;
        if (n.wifid) |w| return w.call(n, "io.wifid.SetWifiEnabled", .{ .enabled = on }, .op, "Could not turn Wi-Fi on or off.");
        const m = c.dbus_message_new_method_call(nm, nm_path, props_iface, "Set") orelse return;
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        appendBasic(&it, c.DBUS_TYPE_STRING, nm);
        appendBasic(&it, c.DBUS_TYPE_STRING, "WirelessEnabled");
        var v: c.DBusMessageIter = undefined;
        _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_VARIANT, "b", &v);
        var x: c.dbus_bool_t = @intFromBool(on);
        _ = c.dbus_message_iter_append_basic(&v, c.DBUS_TYPE_BOOLEAN, @ptrCast(&x));
        _ = c.dbus_message_iter_close_container(&it, &v);
        n.send(m, .{ .kind = .op, .fail_text = "Could not turn Wi-Fi on or off." });
    }

    /// Asks the Wi-Fi devices to look for networks now.
    pub fn scan(n: *Nm) void {
        if (n.wifid) |w| return w.call(n, "io.wifid.Scan", .{}, .ignore, "");
        for (n.devices.items.items) |*d| {
            if (d.kind != wifi or !d.managed()) continue;
            const m = method(d.path, "org.freedesktop.NetworkManager.Device.Wireless", "RequestScan") orelse continue;
            var it: c.DBusMessageIter = undefined;
            c.dbus_message_iter_init_append(m, &it);
            var opts: c.DBusMessageIter = undefined;
            _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "{sv}", &opts);
            _ = c.dbus_message_iter_close_container(&it, &opts);
            n.send(m, .{ .kind = .ignore });
        }
    }

    /// Joins Wi-Fi network `ssid`: with its saved connection when there
    /// is one and no `password` is given, else with a new connection,
    /// which NetworkManager saves.
    pub fn join(n: *Nm, ssid: []const u8, password: ?[]const u8) void {
        n.err = null;
        const d = n.wifiDevice() orelse return;
        const ap = n.best(ssid) orelse return n.fail("\u{201c}{s}\u{201d} is out of range.", .{ssid});
        n.dropJoin();
        const name = gpa.dupe(u8, ssid) catch return;
        const sec = security(ap);
        n.joining = .{ .ssid = name, .secured = sec != .open };
        // wifid saves a new network once it is joined, and uses the saved
        // password when none is given.
        if (n.wifid) |w| {
            n.joining.?.saved = password == null and n.savedFor(ssid) != null;
            return w.call(n, "io.wifid.Connect", .{ .ssid = ssid, .passphrase = password }, .join, "");
        }
        if (password == null) if (n.savedFor(ssid)) |s| {
            n.joining.?.saved = true;
            const m = c.dbus_message_new_method_call(nm, nm_path, nm, "ActivateConnection") orelse return;
            var it: c.DBusMessageIter = undefined;
            c.dbus_message_iter_init_append(m, &it);
            appendBasic(&it, c.DBUS_TYPE_OBJECT_PATH, s.path.ptr);
            appendBasic(&it, c.DBUS_TYPE_OBJECT_PATH, d.path.ptr);
            appendBasic(&it, c.DBUS_TYPE_OBJECT_PATH, ap.path.ptr);
            n.send(m, .{ .kind = .join });
            return;
        };
        var pb: [128]u8 = undefined;
        const psk: ?[*:0]const u8 = if (password) |pw| (std.fmt.bufPrintSentinel(&pb, "{s}", .{pw}, 0) catch return).ptr else null;
        const key_mgmt: ?[*:0]const u8 = if (psk == null) null else if (sec == .sae) "sae" else "wpa-psk";
        n.addAndActivate(d.path, ap.path.ptr, key_mgmt, psk, .{ .kind = .join, .added = true });
        // The password is not kept.
        std.crypto.secureZero(u8, &pb);
    }

    /// AddAndActivateConnection: a connection NetworkManager completes
    /// for the device and access point, with a WPA password when given.
    fn addAndActivate(n: *Nm, device: [:0]const u8, specific: [*:0]const u8, key_mgmt: ?[*:0]const u8, psk: ?[*:0]const u8, r: Reply) void {
        const m = c.dbus_message_new_method_call(nm, nm_path, nm, "AddAndActivateConnection") orelse return;
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        var settings: c.DBusMessageIter = undefined;
        _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "{sa{sv}}", &settings);
        if (psk) |pw| {
            var e: c.DBusMessageIter = undefined;
            _ = c.dbus_message_iter_open_container(&settings, c.DBUS_TYPE_DICT_ENTRY, null, &e);
            appendBasic(&e, c.DBUS_TYPE_STRING, "802-11-wireless-security");
            var sec: c.DBusMessageIter = undefined;
            _ = c.dbus_message_iter_open_container(&e, c.DBUS_TYPE_ARRAY, "{sv}", &sec);
            appendStringEntry(&sec, "key-mgmt", key_mgmt.?);
            appendStringEntry(&sec, "psk", pw);
            _ = c.dbus_message_iter_close_container(&e, &sec);
            _ = c.dbus_message_iter_close_container(&settings, &e);
        }
        _ = c.dbus_message_iter_close_container(&it, &settings);
        appendBasic(&it, c.DBUS_TYPE_OBJECT_PATH, device.ptr);
        appendBasic(&it, c.DBUS_TYPE_OBJECT_PATH, specific);
        n.send(m, r);
    }

    /// Connects a wired device with the connection NetworkManager thinks
    /// best, or a new one.
    pub fn connectDevice(n: *Nm, d: *const Device) void {
        n.err = null;
        if (n.wifid) |w| {
            // A saved wired profile, else wifid's own default one.
            var profile: []const u8 = "Wired";
            for (n.saved.items.items) |s| {
                if (eql(u8, s.kind, "802-3-ethernet")) profile = s.id;
            }
            return w.call(n, "io.wifid.Activate", .{ .profile = profile, .device = d.iface }, .op, "Could not connect the wired network.");
        }
        const m = c.dbus_message_new_method_call(nm, nm_path, nm, "ActivateConnection") orelse return;
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        appendBasic(&it, c.DBUS_TYPE_OBJECT_PATH, "/");
        appendBasic(&it, c.DBUS_TYPE_OBJECT_PATH, d.path.ptr);
        appendBasic(&it, c.DBUS_TYPE_OBJECT_PATH, "/");
        n.send(m, .{ .kind = .wired, .path = gpa.dupeSentinel(u8, d.path, 0) catch return });
    }

    /// Disconnects a device; it stays so until connected again.
    pub fn disconnect(n: *Nm, d: *const Device) void {
        n.err = null;
        if (n.wifid) |w| return w.call(n, "io.wifid.Disconnect", .{ .device = d.iface }, .op, "Could not disconnect.");
        const m = method(d.path, device_iface, "Disconnect") orelse return;
        n.send(m, .{ .kind = .op, .fail_text = "Could not disconnect." });
    }

    /// Deletes a saved connection.
    pub fn forget(n: *Nm, s: *const Saved) void {
        n.err = null;
        if (n.wifid) |w| return w.call(n, "io.wifid.DeleteProfile", .{ .id = s.id }, .op, "Could not forget the network.");
        const m = method(s.path, connection_iface, "Delete") orelse return;
        n.send(m, .{ .kind = .op, .fail_text = "Could not forget the network." });
    }

    // ---- joining ----

    /// Follows the network being joined: done when its active connection
    /// is activated, failed when it goes away first.
    fn checkJoin(n: *Nm) void {
        const j = if (n.joining) |*x| x else return;
        const path = j.active orelse return;
        if (n.actives.get(path)) |a| {
            j.seen = true;
            if (a.state == 2) return n.dropJoin();
            if (a.state < 3) return;
        } else if (!j.seen) return;
        n.joinFailed();
    }

    pub fn joinFailed(n: *Nm) void {
        const j = n.joining orelse return;
        // A connection saved with a wrong password is not kept.
        if (j.added) |p| if (method(p, connection_iface, "Delete")) |m| n.send(m, .{ .kind = .ignore });
        if (j.saved) {
            n.fail("Could not connect to \u{201c}{s}\u{201d}. If its password has changed, forget it and join it again.", .{j.ssid});
        } else if (j.secured) {
            n.fail("Could not join \u{201c}{s}\u{201d}. Check the password and try again.", .{j.ssid});
        } else n.fail("Could not join \u{201c}{s}\u{201d}.", .{j.ssid});
        n.dropJoin();
    }

    pub fn dropJoin(n: *Nm) void {
        const j = n.joining orelse return;
        gpa.free(j.ssid);
        if (j.active) |p| gpa.free(p);
        if (j.added) |p| gpa.free(p);
        n.joining = null;
    }

    // ---- the objects ----

    fn readObjects(n: *Nm, m: *c.DBusMessage) void {
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(m, &it) == 0 or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&arr)) {
            var e: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&arr, &e);
            const path = string(&e);
            _ = c.dbus_message_iter_next(&e);
            n.addInterfaces(path, &e);
        }
    }

    /// An object's interfaces, a{sa{sv}}.
    fn addInterfaces(n: *Nm, path: []const u8, ifaces: *c.DBusMessageIter) void {
        if (c.dbus_message_iter_get_arg_type(ifaces) != c.DBUS_TYPE_ARRAY) return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(ifaces, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&arr)) {
            var e: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&arr, &e);
            const iface = string(&e);
            _ = c.dbus_message_iter_next(&e);
            n.apply(path, iface, &e, true);
        }
    }

    /// Properties `it` of interface `iface` of the object at `path`;
    /// `create` makes the object when it is new.
    fn apply(n: *Nm, path: []const u8, iface: []const u8, it: *c.DBusMessageIter, create: bool) void {
        if (!std.mem.startsWith(u8, iface, nm)) return;
        const kind = iface[nm.len..];
        if (kind.len == 0) {
            applyManager(n, it);
        } else if (eql(u8, kind, ".Device") or eql(u8, kind, ".Device.Wireless")) {
            if (if (create) n.devices.add(path) else n.devices.get(path)) |d| applyDevice(d, it);
        } else if (eql(u8, kind, ".AccessPoint")) {
            if (if (create) n.aps.add(path) else n.aps.get(path)) |ap| applyAp(ap, it);
        } else if (eql(u8, kind, ".Connection.Active")) {
            if (if (create) n.actives.add(path) else n.actives.get(path)) |a| applyActive(a, it);
        } else if (eql(u8, kind, ".IP4Config")) {
            if (if (create) n.ip4s.add(path) else n.ip4s.get(path)) |x| applyIp4(x, it);
        } else if (create and eql(u8, kind, ".Settings.Connection")) {
            _ = n.saved.add(path);
            n.fetchSettings(path);
        }
    }

    fn removeInterfaces(n: *Nm, path: []const u8, names: *c.DBusMessageIter) void {
        if (c.dbus_message_iter_get_arg_type(names) != c.DBUS_TYPE_ARRAY) return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(names, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_STRING) : (_ = c.dbus_message_iter_next(&arr)) {
            const iface = string(&arr);
            if (!std.mem.startsWith(u8, iface, nm)) continue;
            const kind = iface[nm.len..];
            if (eql(u8, kind, ".Device")) n.devices.remove(path) else if (eql(u8, kind, ".AccessPoint")) {
                n.aps.remove(path);
            } else if (eql(u8, kind, ".Connection.Active")) n.actives.remove(path) else if (eql(u8, kind, ".IP4Config")) {
                n.ip4s.remove(path);
            } else if (eql(u8, kind, ".Settings.Connection")) n.saved.remove(path);
        }
    }

    /// A saved connection's settings are not properties: GetSettings
    /// reads them.
    fn fetchSettings(n: *Nm, path: []const u8) void {
        const m = method(path, connection_iface, "GetSettings") orelse return;
        n.send(m, .{ .kind = .settings, .path = gpa.dupeSentinel(u8, path, 0) catch return });
    }

    /// A GetSettings reply, a{sa{sv}}.
    fn readSettings(n: *Nm, path: []const u8, m: *c.DBusMessage) void {
        const s = n.saved.get(path) orelse return;
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(m, &it) == 0 or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&arr)) {
            var e: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&arr, &e);
            const section = string(&e);
            _ = c.dbus_message_iter_next(&e);
            var p = Props.init(&e) orelse continue;
            var key: []const u8 = undefined;
            var v: c.DBusMessageIter = undefined;
            while (p.next(&key, &v)) {
                if (eql(u8, section, "connection")) {
                    if (eql(u8, key, "id")) setString(&s.id, string(&v)) else if (eql(u8, key, "type")) setString(&s.kind, string(&v));
                } else if (eql(u8, section, "802-11-wireless") and eql(u8, key, "ssid")) setString(&s.ssid, bytes(&v));
            }
        }
    }

    fn onSignal(_: ?*c.DBusConnection, msg: ?*c.DBusMessage, data: ?*anyopaque) callconv(.c) c.DBusHandlerResult {
        const n: *Nm = @ptrCast(@alignCast(data));
        const m = msg.?;
        if (c.dbus_message_get_type(m) != c.DBUS_MESSAGE_TYPE_SIGNAL) return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
        const path: []const u8 = std.mem.span(c.dbus_message_get_path(m) orelse return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED);
        if (c.dbus_message_is_signal(m, connection_iface, "Updated") != 0) {
            n.fetchSettings(path);
            return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
        }
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(m, &it) == 0) return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
        if (c.dbus_message_is_signal(m, "org.freedesktop.DBus", "NameOwnerChanged") != 0) {
            if (!eql(u8, string(&it), nm)) return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
            _ = c.dbus_message_iter_next(&it);
            _ = c.dbus_message_iter_next(&it);
            if (string(&it).len > 0) n.start() else n.lost();
        } else if (c.dbus_message_is_signal(m, om_iface, "InterfacesAdded") != 0) {
            const obj = string(&it);
            _ = c.dbus_message_iter_next(&it);
            n.addInterfaces(obj, &it);
        } else if (c.dbus_message_is_signal(m, om_iface, "InterfacesRemoved") != 0) {
            const obj = string(&it);
            _ = c.dbus_message_iter_next(&it);
            n.removeInterfaces(obj, &it);
        } else if (c.dbus_message_is_signal(m, props_iface, "PropertiesChanged") != 0) {
            const iface = string(&it);
            _ = c.dbus_message_iter_next(&it);
            n.apply(path, iface, &it, false);
        }
        return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
    }
};

// ---- properties ----

fn applyManager(n: *Nm, it: *c.DBusMessageIter) void {
    var p = Props.init(it) orelse return;
    var key: []const u8 = undefined;
    var v: c.DBusMessageIter = undefined;
    while (p.next(&key, &v)) {
        if (eql(u8, key, "WirelessEnabled")) {
            n.wifi_enabled = boolean(&v, n.wifi_enabled);
        } else if (eql(u8, key, "WirelessHardwareEnabled")) n.wifi_hardware = boolean(&v, n.wifi_hardware);
    }
}

fn applyDevice(d: *Device, it: *c.DBusMessageIter) void {
    var p = Props.init(it) orelse return;
    var key: []const u8 = undefined;
    var v: c.DBusMessageIter = undefined;
    while (p.next(&key, &v)) {
        if (eql(u8, key, "Interface")) setString(&d.iface, string(&v)) else if (eql(u8, key, "DeviceType")) {
            d.kind = basic(u32, &v, c.DBUS_TYPE_UINT32) orelse d.kind;
        } else if (eql(u8, key, "State")) {
            d.state = basic(u32, &v, c.DBUS_TYPE_UINT32) orelse d.state;
        } else if (eql(u8, key, "Ip4Config")) setString(&d.ip4, string(&v)) else if (eql(u8, key, "ActiveAccessPoint")) {
            setString(&d.active_ap, string(&v));
        }
    }
}

fn applyAp(ap: *AccessPoint, it: *c.DBusMessageIter) void {
    var p = Props.init(it) orelse return;
    var key: []const u8 = undefined;
    var v: c.DBusMessageIter = undefined;
    while (p.next(&key, &v)) {
        if (eql(u8, key, "Ssid")) setString(&ap.ssid, bytes(&v)) else if (eql(u8, key, "Strength")) {
            ap.strength = basic(u8, &v, c.DBUS_TYPE_BYTE) orelse ap.strength;
        } else if (eql(u8, key, "Flags")) {
            ap.flags = basic(u32, &v, c.DBUS_TYPE_UINT32) orelse ap.flags;
        } else if (eql(u8, key, "WpaFlags")) {
            ap.wpa = basic(u32, &v, c.DBUS_TYPE_UINT32) orelse ap.wpa;
        } else if (eql(u8, key, "RsnFlags")) ap.rsn = basic(u32, &v, c.DBUS_TYPE_UINT32) orelse ap.rsn;
    }
}

fn applyActive(a: *Active, it: *c.DBusMessageIter) void {
    var p = Props.init(it) orelse return;
    var key: []const u8 = undefined;
    var v: c.DBusMessageIter = undefined;
    while (p.next(&key, &v)) {
        if (eql(u8, key, "State")) a.state = basic(u32, &v, c.DBUS_TYPE_UINT32) orelse a.state;
    }
}

fn applyIp4(x: *Ip4, it: *c.DBusMessageIter) void {
    var p = Props.init(it) orelse return;
    var key: []const u8 = undefined;
    var v: c.DBusMessageIter = undefined;
    while (p.next(&key, &v)) {
        if (eql(u8, key, "Gateway")) {
            setString(&x.gateway, string(&v));
        } else if (eql(u8, key, "AddressData")) {
            var buf: [64]u8 = undefined;
            setString(&x.address, joinAddresses(&v, &buf, true));
        } else if (eql(u8, key, "NameserverData")) {
            var buf: [256]u8 = undefined;
            setString(&x.dns, joinAddresses(&v, &buf, false));
        }
    }
}

/// The "address" entries of an aa{sv}, separated by ", "; `first` takes
/// only the first, with its "prefix" as "/24".
fn joinAddresses(v: *c.DBusMessageIter, buf: []u8, first: bool) []const u8 {
    if (c.dbus_message_iter_get_arg_type(v) != c.DBUS_TYPE_ARRAY) return "";
    var w: std.Io.Writer = .fixed(buf);
    var arr: c.DBusMessageIter = undefined;
    c.dbus_message_iter_recurse(v, &arr);
    while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_ARRAY) : (_ = c.dbus_message_iter_next(&arr)) {
        var e = Props.init(&arr) orelse break;
        var key: []const u8 = undefined;
        var ev: c.DBusMessageIter = undefined;
        var address: []const u8 = "";
        var prefix: ?u32 = null;
        while (e.next(&key, &ev)) {
            if (eql(u8, key, "address")) address = string(&ev) else if (eql(u8, key, "prefix")) prefix = basic(u32, &ev, c.DBUS_TYPE_UINT32);
        }
        if (address.len == 0) continue;
        if (w.end > 0) w.writeAll(", ") catch break;
        w.writeAll(address) catch break;
        if (first) {
            if (prefix) |px| w.print("/{d}", .{px}) catch {};
            break;
        }
    }
    return w.buffered();
}

/// The bytes of an ay, such as an SSID.
fn bytes(it: *c.DBusMessageIter) []const u8 {
    if (c.dbus_message_iter_get_arg_type(it) != c.DBUS_TYPE_ARRAY or c.dbus_message_iter_get_element_type(it) != c.DBUS_TYPE_BYTE) return "";
    var sub: c.DBusMessageIter = undefined;
    c.dbus_message_iter_recurse(it, &sub);
    var p: [*c]const u8 = null;
    var len: c_int = 0;
    c.dbus_message_iter_get_fixed_array(&sub, @ptrCast(&p), &len);
    return if (p != null and len > 0) p[0..@intCast(len)] else "";
}

/// A dictionary entry {sv} with a string value.
fn appendStringEntry(it: *c.DBusMessageIter, key: [*:0]const u8, value: [*:0]const u8) void {
    var e: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(it, c.DBUS_TYPE_DICT_ENTRY, null, &e);
    appendBasic(&e, c.DBUS_TYPE_STRING, key);
    var v: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(&e, c.DBUS_TYPE_VARIANT, "s", &v);
    appendBasic(&v, c.DBUS_TYPE_STRING, value);
    _ = c.dbus_message_iter_close_container(&e, &v);
    _ = c.dbus_message_iter_close_container(it, &e);
}

test "access points' flags say what joining needs" {
    const t = std.testing;
    const ap = struct {
        fn of(flags: u32, wpa: u32, rsn: u32) AccessPoint {
            return .{ .path = undefined, .flags = flags, .wpa = wpa, .rsn = rsn };
        }
    };
    // WPA2 and WPA3 together (transition mode) join with a WPA password.
    try t.expectEqual(Security.psk, security(&ap.of(1, 0, 0x588)));
    try t.expectEqual(Security.sae, security(&ap.of(1, 0, 0x488)));
    try t.expectEqual(Security.enterprise, security(&ap.of(1, 0, 0x288)));
    try t.expectEqual(Security.wep, security(&ap.of(1, 0, 0)));
    try t.expectEqual(Security.open, security(&ap.of(0, 0, 0)));
    // Enhanced Open needs nothing typed.
    try t.expectEqual(Security.open, security(&ap.of(1, 0, 0x888)));
}
