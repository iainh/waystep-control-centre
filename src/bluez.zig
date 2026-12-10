//! Bluetooth through BlueZ (org.bluez on the system bus), as GNOME's and
//! KDE's Bluetooth settings use it: the adapters and devices BlueZ's
//! ObjectManager reports, kept up to date from its signals; turning the
//! adapter on and making it visible; searching, setting up (pairing),
//! connecting, trusting and forgetting devices; and a pairing agent
//! (org.bluez.Agent1) whose questions, such as whether a device shows the
//! same number, the page asks.
//!
//! It runs on the window's thread: `fd` is polled with the window's, and
//! `ready` reads and handles what came. Every call is asynchronous; its
//! reply is handled when it comes.

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;
const eql = std.mem.eql;

const bluez = "org.bluez";
const agent_path = "/org/waystep/ControlCentre/agent";
const props_iface = "org.freedesktop.DBus.Properties";
const om_iface = "org.freedesktop.DBus.ObjectManager";

pub const Adapter = struct {
    path: [:0]u8,
    alias: []u8 = &.{},
    powered: bool = false,
    discoverable: bool = false,
    discovering: bool = false,
    /// "on", "off", "off-blocked" (by rfkill) and the like.
    power_state: []u8 = &.{},

    fn deinit(a: *Adapter) void {
        gpa.free(a.path);
        gpa.free(a.alias);
        gpa.free(a.power_state);
    }
};

pub const Op = enum { connect, disconnect, pair, remove };

pub const Device = struct {
    path: [:0]u8,
    adapter: []u8 = &.{},
    address: []u8 = &.{},
    alias: []u8 = &.{},
    /// The device told its name; BlueZ's alias is otherwise its address.
    named: bool = false,
    /// BlueZ's icon name, such as "audio-headset" or "input-mouse".
    icon: []u8 = &.{},
    paired: bool = false,
    trusted: bool = false,
    connected: bool = false,
    battery: ?u8 = null,
    /// The signal strength while searching, in dBm.
    rssi: ?i16 = null,
    /// The Bluetooth SIG company ID of the first manufacturer data.
    company: ?u16 = null,
    /// A call on it has not answered yet.
    busy: ?Op = null,

    fn deinit(d: *Device) void {
        gpa.free(d.path);
        inline for (.{ "adapter", "address", "alias", "icon" }) |f| gpa.free(@field(d, f));
    }
};

/// A question from BlueZ while pairing, or a code to show.
pub const Prompt = struct {
    pub const Kind = enum {
        /// Type a PIN (old devices) or a six-digit number the device shows.
        pin_code,
        passkey,
        /// Whether the device shows `code`.
        confirm,
        /// Whether the device may pair.
        authorize,
        /// Type `code` on the device.
        display_pin,
        display_passkey,
    };
    kind: Kind,
    device: [:0]u8,
    code: [16]u8 = undefined,
    code_len: usize = 0,
    /// The call to answer; none for the codes to show.
    msg: ?*c.DBusMessage = null,

    pub fn codeText(p: *const Prompt) []const u8 {
        return p.code[0..p.code_len];
    }
};

pub const State = enum { no_bus, unknown, running, absent };

pub const Bluez = struct {
    conn: ?*c.DBusConnection = null,
    /// The connection's socket, polled with the window's.
    fd: i32 = -1,
    state: State = .no_bus,
    adapters: std.ArrayList(Adapter) = .empty,
    devices: std.ArrayList(Device) = .empty,
    prompt: ?Prompt = null,
    /// Counts the questions asked, so that the page sees a new one.
    prompt_serial: u32 = 0,
    /// Written when messages wait to be handled without the socket being
    /// readable (libdbus read them while sending).
    wake_fd: i32 = -1,
    /// The last failure, for the page to show.
    err: ?[]const u8 = null,
    err_buf: [200]u8 = undefined,

    /// Connects to the system bus and asks BlueZ for its objects. `b`
    /// must not move.
    pub fn open(b: *Bluez, wake_fd: i32) void {
        b.wake_fd = wake_fd;
        const conn = c.dbus_bus_get_private(c.DBUS_BUS_SYSTEM, null) orelse return;
        b.conn = conn;
        c.dbus_connection_set_dispatch_status_function(conn, onDispatchStatus, b, null);
        c.dbus_connection_set_exit_on_disconnect(conn, 0);
        var fd: c_int = -1;
        if (c.dbus_connection_get_unix_fd(conn, &fd) != 0) b.fd = fd;
        b.state = .unknown;
        _ = c.dbus_connection_add_filter(conn, onSignal, b, null);
        for ([_][*:0]const u8{
            "type='signal',sender='org.bluez',interface='org.freedesktop.DBus.ObjectManager'",
            "type='signal',sender='org.bluez',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged'",
            "type='signal',sender='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.bluez'",
        }) |rule| c.dbus_bus_add_match(conn, rule, null);
        const vtable: c.DBusObjectPathVTable = .{ .message_function = onAgent };
        _ = c.dbus_connection_register_object_path(conn, agent_path, &vtable, b);
        b.start();
        b.pump();
    }

    /// The socket is readable: reads and handles what came.
    pub fn ready(b: *Bluez) void {
        const conn = b.conn orelse return;
        _ = c.dbus_connection_read_write(conn, 0);
        b.pump();
        if (c.dbus_connection_get_is_connected(conn) == 0) {
            // The bus went away. Put a descriptor that is never readable
            // in its place, so that the window's poll does not spin on it.
            const dead = c.eventfd(0, c.EFD_CLOEXEC);
            if (dead >= 0 and b.fd >= 0) {
                _ = c.dup2(dead, b.fd);
                _ = c.close(dead);
            }
            b.lost();
            b.state = .no_bus;
        }
    }

    fn onDispatchStatus(_: ?*c.DBusConnection, status: c.DBusDispatchStatus, data: ?*anyopaque) callconv(.c) void {
        const b: *Bluez = @ptrCast(@alignCast(data));
        if (status != c.DBUS_DISPATCH_DATA_REMAINS or b.wake_fd < 0) return;
        const one: u64 = 1;
        _ = c.write(b.wake_fd, &one, 8);
    }

    /// Handles messages already read and sends what is queued.
    fn pump(b: *Bluez) void {
        const conn = b.conn orelse return;
        while (c.dbus_connection_dispatch(conn) == c.DBUS_DISPATCH_DATA_REMAINS) {}
        c.dbus_connection_flush(conn);
    }

    fn fail(b: *Bluez, comptime fmt: []const u8, args: anytype) void {
        b.err = std.fmt.bufPrint(&b.err_buf, fmt, args) catch "Something went wrong.";
    }

    pub fn clearError(b: *Bluez) void {
        b.err = null;
    }

    pub fn adapterIndex(b: *const Bluez, path: []const u8) ?usize {
        for (b.adapters.items, 0..) |a, i| if (eql(u8, a.path, path)) return i;
        return null;
    }

    pub fn deviceIndex(b: *const Bluez, path: []const u8) ?usize {
        for (b.devices.items, 0..) |d, i| if (eql(u8, d.path, path)) return i;
        return null;
    }

    /// The device's name for messages.
    pub fn nameOf(b: *const Bluez, path: []const u8) []const u8 {
        const i = b.deviceIndex(path) orelse return "the device";
        return b.devices.items[i].alias;
    }

    // ---- BlueZ coming and going ----

    fn start(b: *Bluez) void {
        if (b.call("/", om_iface, "GetManagedObjects", .objects, null)) |_| {} else |_| {}
        if (b.newCall(bluez, "/org/bluez", "org.bluez.AgentManager1", "RegisterAgent")) |m| {
            var it: c.DBusMessageIter = undefined;
            c.dbus_message_iter_init_append(m, &it);
            appendBasic(&it, c.DBUS_TYPE_OBJECT_PATH, agent_path);
            appendBasic(&it, c.DBUS_TYPE_STRING, "KeyboardDisplay");
            b.send(m, .{ .kind = .agent });
        }
    }

    fn lost(b: *Bluez) void {
        b.state = .absent;
        for (b.adapters.items) |*a| a.deinit();
        b.adapters.clearRetainingCapacity();
        for (b.devices.items) |*d| d.deinit();
        b.devices.clearRetainingCapacity();
        b.dropPrompt();
    }

    // ---- calls ----

    const Reply = struct {
        /// Set by `send`.
        b: *Bluez = undefined,
        kind: enum { objects, agent, op, power, set, ignore },
        op: Op = .connect,
        path: ?[:0]u8 = null,
    };

    fn newCall(_: *Bluez, dest: [*:0]const u8, path: [*:0]const u8, iface: [*:0]const u8, method: [*:0]const u8) ?*c.DBusMessage {
        return c.dbus_message_new_method_call(dest, path, iface, method);
    }

    /// Sends `m` (and unrefs it); `r` handles the reply.
    fn send(b: *Bluez, m: *c.DBusMessage, r: Reply) void {
        defer c.dbus_message_unref(m);
        const conn = b.conn orelse return;
        var pending: ?*c.DBusPendingCall = null;
        if (c.dbus_connection_send_with_reply(conn, m, &pending, c.DBUS_TIMEOUT_INFINITE) == 0) return;
        const p = pending orelse return;
        defer c.dbus_pending_call_unref(p);
        const data = gpa.create(Reply) catch return;
        data.* = r;
        data.b = b;
        _ = c.dbus_pending_call_set_notify(p, onReply, data, freeReply);
        c.dbus_connection_flush(conn);
    }

    fn call(b: *Bluez, path: [*:0]const u8, iface: [*:0]const u8, method: [*:0]const u8, kind: @FieldType(Reply, "kind"), op: ?struct { Op, []const u8 }) !void {
        const m = b.newCall(bluez, path, iface, method) orelse return error.OutOfMemory;
        var r: Reply = .{ .b = b, .kind = kind };
        if (op) |o| {
            r.op = o[0];
            r.path = try gpa.dupeSentinel(u8, o[1], 0);
        }
        b.send(m, r);
    }

    fn freeReply(data: ?*anyopaque) callconv(.c) void {
        const r: *Reply = @ptrCast(@alignCast(data));
        if (r.path) |p| gpa.free(p);
        gpa.destroy(r);
    }

    fn onReply(pending: ?*c.DBusPendingCall, data: ?*anyopaque) callconv(.c) void {
        const r: *Reply = @ptrCast(@alignCast(data));
        const b = r.b;
        const m = c.dbus_pending_call_steal_reply(pending) orelse return;
        defer c.dbus_message_unref(m);
        const failed = c.dbus_message_get_type(m) == c.DBUS_MESSAGE_TYPE_ERROR;
        const en = c.dbus_message_get_error_name(m);
        const err_name: []const u8 = if (failed and en != null) std.mem.span(en) else "";
        switch (r.kind) {
            .objects => if (failed) {
                b.lost();
            } else {
                b.lost();
                b.state = .running;
                b.readObjects(m);
            },
            .agent => if (!failed) {
                if (b.newCall(bluez, "/org/bluez", "org.bluez.AgentManager1", "RequestDefaultAgent")) |rq| {
                    var it: c.DBusMessageIter = undefined;
                    c.dbus_message_iter_init_append(rq, &it);
                    appendBasic(&it, c.DBUS_TYPE_OBJECT_PATH, agent_path);
                    b.send(rq, .{ .kind = .ignore });
                }
            },
            .power => if (failed) {
                if (std.mem.indexOf(u8, err_name, "Blocked") != null or std.mem.indexOf(u8, err_name, "NotReady") != null)
                    b.fail("Bluetooth is blocked by a wireless switch or airplane mode.", .{})
                else
                    b.fail("Could not turn Bluetooth on or off.", .{});
            },
            .set => if (failed) b.fail("Could not change the setting.", .{}),
            .ignore => {},
            .op => b.opDone(r.op, r.path.?, failed, err_name),
        }
    }

    fn opDone(b: *Bluez, op: Op, path: []const u8, failed: bool, err_name: []const u8) void {
        if (b.deviceIndex(path)) |i| b.devices.items[i].busy = null;
        if (op == .pair) if (b.prompt) |p| if (eql(u8, p.device, path)) b.dropPrompt();
        if (!failed) {
            // A device set up is trusted and connected, as GNOME does.
            if (op == .pair) {
                b.setTrusted(path, true);
                b.deviceOp(path, .connect);
            }
            return;
        }
        const name = b.nameOf(path);
        switch (op) {
            .connect => b.fail("Could not connect to \u{201c}{s}\u{201d}. Make sure it is on and nearby.", .{name}),
            .disconnect => b.fail("Could not disconnect \u{201c}{s}\u{201d}.", .{name}),
            .remove => b.fail("Could not forget \u{201c}{s}\u{201d}.", .{name}),
            .pair => if (std.mem.endsWith(u8, err_name, "Canceled") or std.mem.endsWith(u8, err_name, "Rejected")) {
                b.fail("Setting up \u{201c}{s}\u{201d} was cancelled.", .{name});
            } else if (!std.mem.endsWith(u8, err_name, "AlreadyExists")) {
                b.fail("Could not set up \u{201c}{s}\u{201d}. Make sure it is ready to pair.", .{name});
            },
        }
    }

    /// Sets a boolean property of an adapter or device.
    fn setBool(b: *Bluez, path: []const u8, iface: [*:0]const u8, name: [*:0]const u8, on: bool, kind: @FieldType(Reply, "kind")) void {
        var pb: [256]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&pb, "{s}", .{path}, 0) catch return;
        const m = b.newCall(bluez, p.ptr, props_iface, "Set") orelse return;
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        appendBasic(&it, c.DBUS_TYPE_STRING, iface);
        appendBasic(&it, c.DBUS_TYPE_STRING, name);
        var v: c.DBusMessageIter = undefined;
        _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_VARIANT, "b", &v);
        var x: c.dbus_bool_t = @intFromBool(on);
        _ = c.dbus_message_iter_append_basic(&v, c.DBUS_TYPE_BOOLEAN, @ptrCast(&x));
        _ = c.dbus_message_iter_close_container(&it, &v);
        b.send(m, .{ .b = b, .kind = kind });
    }

    pub fn setPowered(b: *Bluez, adapter: []const u8, on: bool) void {
        b.err = null;
        b.setBool(adapter, "org.bluez.Adapter1", "Powered", on, .power);
    }

    pub fn setDiscoverable(b: *Bluez, adapter: []const u8, on: bool) void {
        b.setBool(adapter, "org.bluez.Adapter1", "Discoverable", on, .set);
    }

    pub fn setTrusted(b: *Bluez, device: []const u8, on: bool) void {
        b.setBool(device, "org.bluez.Device1", "Trusted", on, .set);
    }

    /// Starts or stops searching for devices.
    pub fn discover(b: *Bluez, adapter: []const u8, on: bool) void {
        var pb: [256]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&pb, "{s}", .{adapter}, 0) catch return;
        b.call(p.ptr, "org.bluez.Adapter1", if (on) "StartDiscovery" else "StopDiscovery", .ignore, null) catch {};
    }

    /// Connects, disconnects, sets up or forgets a device.
    pub fn deviceOp(b: *Bluez, device: []const u8, op: Op) void {
        const i = b.deviceIndex(device) orelse return;
        const d = &b.devices.items[i];
        b.err = null;
        if (op == .remove) {
            var ab: [256]u8 = undefined;
            const ap = std.fmt.bufPrintSentinel(&ab, "{s}", .{d.adapter}, 0) catch return;
            const m = b.newCall(bluez, ap.ptr, "org.bluez.Adapter1", "RemoveDevice") orelse return;
            var it: c.DBusMessageIter = undefined;
            c.dbus_message_iter_init_append(m, &it);
            appendBasic(&it, c.DBUS_TYPE_OBJECT_PATH, d.path.ptr);
            b.send(m, .{ .b = b, .kind = .op, .op = .remove, .path = gpa.dupeSentinel(u8, d.path, 0) catch null });
        } else {
            const method: [*:0]const u8 = switch (op) {
                .connect => "Connect",
                .disconnect => "Disconnect",
                .pair => "Pair",
                .remove => unreachable,
            };
            b.call(d.path.ptr, "org.bluez.Device1", method, .op, .{ op, d.path }) catch return;
        }
        d.busy = op;
    }

    /// Stops setting up a device.
    pub fn cancelPairing(b: *Bluez, device: []const u8) void {
        var pb: [256]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&pb, "{s}", .{device}, 0) catch return;
        b.call(p.ptr, "org.bluez.Device1", "CancelPairing", .ignore, null) catch {};
    }

    // ---- the objects ----

    fn readObjects(b: *Bluez, m: *c.DBusMessage) void {
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(m, &it) == 0 or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&arr)) {
            var e: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&arr, &e);
            const path = string(&e);
            _ = c.dbus_message_iter_next(&e);
            b.addInterfaces(path, &e);
        }
    }

    /// An object's interfaces, a{sa{sv}}: adapters and devices first, then
    /// batteries, which belong to a device.
    fn addInterfaces(b: *Bluez, path: []const u8, ifaces: *c.DBusMessageIter) void {
        if (c.dbus_message_iter_get_arg_type(ifaces) != c.DBUS_TYPE_ARRAY) return;
        for (0..2) |round| {
            var arr: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(ifaces, &arr);
            while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&arr)) {
                var e: c.DBusMessageIter = undefined;
                c.dbus_message_iter_recurse(&arr, &e);
                const iface = string(&e);
                _ = c.dbus_message_iter_next(&e);
                if (round == 0 and eql(u8, iface, "org.bluez.Adapter1")) {
                    if (b.adapterIndex(path) == null) {
                        const p = gpa.dupeSentinel(u8, path, 0) catch return;
                        b.adapters.append(gpa, .{ .path = p }) catch gpa.free(p);
                    }
                    if (b.adapterIndex(path)) |i| applyAdapter(&b.adapters.items[i], &e);
                } else if (round == 0 and eql(u8, iface, "org.bluez.Device1")) {
                    if (b.deviceIndex(path) == null) {
                        const p = gpa.dupeSentinel(u8, path, 0) catch return;
                        b.devices.append(gpa, .{ .path = p }) catch gpa.free(p);
                    }
                    if (b.deviceIndex(path)) |i| applyDevice(&b.devices.items[i], &e);
                } else if (round == 1 and eql(u8, iface, "org.bluez.Battery1")) {
                    if (b.deviceIndex(path)) |i| applyBattery(&b.devices.items[i], &e);
                }
            }
        }
    }

    fn removeInterfaces(b: *Bluez, path: []const u8, names: *c.DBusMessageIter) void {
        if (c.dbus_message_iter_get_arg_type(names) != c.DBUS_TYPE_ARRAY) return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(names, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_STRING) : (_ = c.dbus_message_iter_next(&arr)) {
            const iface = string(&arr);
            if (eql(u8, iface, "org.bluez.Adapter1")) {
                if (b.adapterIndex(path)) |i| {
                    b.adapters.items[i].deinit();
                    _ = b.adapters.orderedRemove(i);
                }
            } else if (eql(u8, iface, "org.bluez.Device1")) {
                if (b.deviceIndex(path)) |i| {
                    if (b.prompt) |p| if (eql(u8, p.device, path)) b.dropPrompt();
                    b.devices.items[i].deinit();
                    _ = b.devices.orderedRemove(i);
                }
            } else if (eql(u8, iface, "org.bluez.Battery1")) {
                if (b.deviceIndex(path)) |i| b.devices.items[i].battery = null;
            }
        }
    }

    fn onSignal(_: ?*c.DBusConnection, msg: ?*c.DBusMessage, data: ?*anyopaque) callconv(.c) c.DBusHandlerResult {
        const b: *Bluez = @ptrCast(@alignCast(data));
        const m = msg.?;
        if (c.dbus_message_get_type(m) != c.DBUS_MESSAGE_TYPE_SIGNAL) return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(m, &it) == 0) return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
        if (c.dbus_message_is_signal(m, "org.freedesktop.DBus", "NameOwnerChanged") != 0) {
            if (!eql(u8, string(&it), bluez)) return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
            _ = c.dbus_message_iter_next(&it);
            _ = c.dbus_message_iter_next(&it);
            if (string(&it).len > 0) b.start() else b.lost();
        } else if (c.dbus_message_is_signal(m, om_iface, "InterfacesAdded") != 0) {
            const path = string(&it);
            _ = c.dbus_message_iter_next(&it);
            b.addInterfaces(path, &it);
        } else if (c.dbus_message_is_signal(m, om_iface, "InterfacesRemoved") != 0) {
            const path = string(&it);
            _ = c.dbus_message_iter_next(&it);
            b.removeInterfaces(path, &it);
        } else if (c.dbus_message_is_signal(m, props_iface, "PropertiesChanged") != 0) {
            const path: []const u8 = std.mem.span(c.dbus_message_get_path(m) orelse return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED);
            const iface = string(&it);
            _ = c.dbus_message_iter_next(&it);
            if (eql(u8, iface, "org.bluez.Adapter1")) {
                if (b.adapterIndex(path)) |i| applyAdapter(&b.adapters.items[i], &it);
            } else if (eql(u8, iface, "org.bluez.Device1")) {
                if (b.deviceIndex(path)) |i| {
                    const d = &b.devices.items[i];
                    applyDevice(d, &it);
                    // BlueZ drops the signal strength when the search ends.
                    _ = c.dbus_message_iter_next(&it);
                    if (c.dbus_message_iter_get_arg_type(&it) == c.DBUS_TYPE_ARRAY) {
                        var arr: c.DBusMessageIter = undefined;
                        c.dbus_message_iter_recurse(&it, &arr);
                        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_STRING) : (_ = c.dbus_message_iter_next(&arr)) {
                            if (eql(u8, string(&arr), "RSSI")) d.rssi = null;
                        }
                    }
                }
            } else if (eql(u8, iface, "org.bluez.Battery1")) {
                if (b.deviceIndex(path)) |i| applyBattery(&b.devices.items[i], &it);
            }
        }
        return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
    }

    // ---- the pairing agent ----

    fn onAgent(_: ?*c.DBusConnection, msg: ?*c.DBusMessage, data: ?*anyopaque) callconv(.c) c.DBusHandlerResult {
        const b: *Bluez = @ptrCast(@alignCast(data));
        const m = msg.?;
        if (c.dbus_message_get_type(m) != c.DBUS_MESSAGE_TYPE_METHOD_CALL) return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
        const member: []const u8 = std.mem.span(c.dbus_message_get_member(m) orelse return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED);
        var it: c.DBusMessageIter = undefined;
        const has_args = c.dbus_message_iter_init(m, &it) != 0;
        const device = if (has_args) string(&it) else "";
        if (has_args) _ = c.dbus_message_iter_next(&it);
        if (eql(u8, member, "Release")) {
            b.replyTo(m, null);
        } else if (eql(u8, member, "Cancel")) {
            b.dropPrompt();
            b.replyTo(m, null);
        } else if (eql(u8, member, "AuthorizeService")) {
            // A device already set up may use its services.
            const ok = if (b.deviceIndex(device)) |i| b.devices.items[i].paired or b.devices.items[i].trusted else false;
            b.replyTo(m, if (ok) null else "org.bluez.Error.Rejected");
        } else if (eql(u8, member, "DisplayPinCode")) {
            b.ask(.display_pin, device, string(&it), null);
            b.replyTo(m, null);
        } else if (eql(u8, member, "DisplayPasskey")) {
            var buf: [8]u8 = undefined;
            const n = basic(u32, &it, c.DBUS_TYPE_UINT32) orelse 0;
            b.ask(.display_passkey, device, std.fmt.bufPrint(&buf, "{d:0>6}", .{n}) catch "", null);
            b.replyTo(m, null);
        } else if (eql(u8, member, "RequestConfirmation")) {
            var buf: [8]u8 = undefined;
            const n = basic(u32, &it, c.DBUS_TYPE_UINT32) orelse 0;
            b.ask(.confirm, device, std.fmt.bufPrint(&buf, "{d:0>6}", .{n}) catch "", m);
        } else if (eql(u8, member, "RequestPinCode")) {
            b.ask(.pin_code, device, "", m);
        } else if (eql(u8, member, "RequestPasskey")) {
            b.ask(.passkey, device, "", m);
        } else if (eql(u8, member, "RequestAuthorization")) {
            b.ask(.authorize, device, "", m);
        } else return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
        if (b.conn) |conn| c.dbus_connection_flush(conn);
        return c.DBUS_HANDLER_RESULT_HANDLED;
    }

    fn ask(b: *Bluez, kind: Prompt.Kind, device: []const u8, code: []const u8, m: ?*c.DBusMessage) void {
        b.dropPrompt();
        const d = gpa.dupeSentinel(u8, device, 0) catch {
            if (m) |x| b.replyTo(x, "org.bluez.Error.Rejected");
            return;
        };
        var p: Prompt = .{ .kind = kind, .device = d, .msg = if (m) |x| c.dbus_message_ref(x) else null };
        p.code_len = @min(code.len, p.code.len);
        @memcpy(p.code[0..p.code_len], code[0..p.code_len]);
        b.prompt = p;
        b.prompt_serial +%= 1;
    }

    /// Answers the question being asked: `text` is the PIN or number typed.
    /// Declining a code being shown stops setting the device up.
    pub fn answer(b: *Bluez, accept: bool, text: []const u8) void {
        const p = b.prompt orelse return;
        if (p.msg) |m| {
            if (!accept) {
                b.replyTo(m, "org.bluez.Error.Rejected");
            } else switch (p.kind) {
                .pin_code => {
                    var buf: [17]u8 = undefined;
                    const z: [:0]const u8 = std.fmt.bufPrintSentinel(&buf, "{s}", .{text[0..@min(text.len, 16)]}, 0) catch "";
                    var zp: [*:0]const u8 = z.ptr;
                    b.replyWith(m, c.DBUS_TYPE_STRING, @ptrCast(&zp));
                },
                .passkey => if (std.fmt.parseInt(u32, std.mem.trim(u8, text, " "), 10)) |n| {
                    var v = n;
                    b.replyWith(m, c.DBUS_TYPE_UINT32, @ptrCast(&v));
                } else |_| b.replyTo(m, "org.bluez.Error.Rejected"),
                else => b.replyTo(m, null),
            }
        } else if (!accept) b.cancelPairing(p.device);
        b.dropPrompt();
        if (b.conn) |conn| c.dbus_connection_flush(conn);
    }

    /// Forgets the question; one still waiting is answered as cancelled.
    fn dropPrompt(b: *Bluez) void {
        const p = b.prompt orelse return;
        if (p.msg) |m| {
            if (c.dbus_message_get_no_reply(m) == 0 and b.conn != null) {
                if (c.dbus_message_new_error(m, "org.bluez.Error.Canceled", "Cancelled")) |r| {
                    _ = c.dbus_connection_send(b.conn, r, null);
                    c.dbus_message_unref(r);
                }
            }
            c.dbus_message_unref(m);
        }
        gpa.free(p.device);
        b.prompt = null;
    }

    fn replyTo(b: *Bluez, m: *c.DBusMessage, err_name: ?[*:0]const u8) void {
        const conn = b.conn orelse return;
        const r = (if (err_name) |e| c.dbus_message_new_error(m, e, "Rejected") else c.dbus_message_new_method_return(m)) orelse return;
        _ = c.dbus_connection_send(conn, r, null);
        c.dbus_message_unref(r);
        // The prompt's own reference is dropped without a second reply.
        b.answered(m);
    }

    /// The prompt's reference to `m`, answered now, is dropped, so that
    /// it is not answered again.
    fn answered(b: *Bluez, m: *c.DBusMessage) void {
        if (b.prompt == null) return;
        if (b.prompt.?.msg) |pm| if (pm == m) {
            c.dbus_message_unref(m);
            b.prompt.?.msg = null;
        };
    }

    fn replyWith(b: *Bluez, m: *c.DBusMessage, t: c_int, value: *const anyopaque) void {
        const conn = b.conn orelse return;
        const r = c.dbus_message_new_method_return(m) orelse return;
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(r, &it);
        _ = c.dbus_message_iter_append_basic(&it, t, value);
        _ = c.dbus_connection_send(conn, r, null);
        c.dbus_message_unref(r);
        b.answered(m);
    }
};

// ---- properties ----

/// The entries of an a{sv} at `it`.
const Props = struct {
    arr: c.DBusMessageIter,

    fn init(it: *c.DBusMessageIter) ?Props {
        if (c.dbus_message_iter_get_arg_type(it) != c.DBUS_TYPE_ARRAY) return null;
        var p: Props = undefined;
        c.dbus_message_iter_recurse(it, &p.arr);
        return p;
    }

    fn next(p: *Props, key: *[]const u8, value: *c.DBusMessageIter) bool {
        while (c.dbus_message_iter_get_arg_type(&p.arr) == c.DBUS_TYPE_DICT_ENTRY) {
            var e: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&p.arr, &e);
            _ = c.dbus_message_iter_next(&p.arr);
            key.* = string(&e);
            _ = c.dbus_message_iter_next(&e);
            if (c.dbus_message_iter_get_arg_type(&e) != c.DBUS_TYPE_VARIANT) continue;
            c.dbus_message_iter_recurse(&e, value);
            return true;
        }
        return false;
    }
};

fn setString(field: *[]u8, s: []const u8) void {
    const n = gpa.dupe(u8, s) catch return;
    gpa.free(field.*);
    field.* = n;
}

fn boolean(v: *c.DBusMessageIter, old: bool) bool {
    return (basic(u32, v, c.DBUS_TYPE_BOOLEAN) orelse return old) != 0;
}

fn applyAdapter(a: *Adapter, it: *c.DBusMessageIter) void {
    var p = Props.init(it) orelse return;
    var key: []const u8 = undefined;
    var v: c.DBusMessageIter = undefined;
    while (p.next(&key, &v)) {
        if (eql(u8, key, "Alias")) setString(&a.alias, string(&v)) else if (eql(u8, key, "Powered")) {
            a.powered = boolean(&v, a.powered);
        } else if (eql(u8, key, "Discoverable")) {
            a.discoverable = boolean(&v, a.discoverable);
        } else if (eql(u8, key, "Discovering")) {
            a.discovering = boolean(&v, a.discovering);
        } else if (eql(u8, key, "PowerState")) setString(&a.power_state, string(&v));
    }
}

fn applyDevice(d: *Device, it: *c.DBusMessageIter) void {
    var p = Props.init(it) orelse return;
    var key: []const u8 = undefined;
    var v: c.DBusMessageIter = undefined;
    while (p.next(&key, &v)) {
        if (eql(u8, key, "Alias")) setString(&d.alias, string(&v)) else if (eql(u8, key, "Name")) {
            d.named = true;
        } else if (eql(u8, key, "Address")) setString(&d.address, string(&v)) else if (eql(u8, key, "Icon")) {
            setString(&d.icon, string(&v));
        } else if (eql(u8, key, "Adapter")) setString(&d.adapter, string(&v)) else if (eql(u8, key, "Paired")) {
            d.paired = boolean(&v, d.paired);
        } else if (eql(u8, key, "Trusted")) {
            d.trusted = boolean(&v, d.trusted);
        } else if (eql(u8, key, "Connected")) {
            d.connected = boolean(&v, d.connected);
        } else if (eql(u8, key, "RSSI")) {
            d.rssi = basic(i16, &v, c.DBUS_TYPE_INT16) orelse d.rssi;
        } else if (eql(u8, key, "ManufacturerData") and c.dbus_message_iter_get_arg_type(&v) == c.DBUS_TYPE_ARRAY) {
            var arr: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&v, &arr);
            if (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_DICT_ENTRY) {
                var e: c.DBusMessageIter = undefined;
                c.dbus_message_iter_recurse(&arr, &e);
                d.company = basic(u16, &e, c.DBUS_TYPE_UINT16) orelse d.company;
            }
        }
    }
}

fn applyBattery(d: *Device, it: *c.DBusMessageIter) void {
    var p = Props.init(it) orelse return;
    var key: []const u8 = undefined;
    var v: c.DBusMessageIter = undefined;
    while (p.next(&key, &v)) {
        if (eql(u8, key, "Percentage")) d.battery = basic(u8, &v, c.DBUS_TYPE_BYTE) orelse d.battery;
    }
}

// ---- what a device is ----

/// What BlueZ's icon name for a device (from its class or appearance)
/// says it is, as GNOME's Bluetooth panel names the types.
pub fn typeName(icon: []const u8) ?[]const u8 {
    const names = [_][2][]const u8{
        .{ "audio-headphones", "Headphones" },  .{ "audio-headset", "Headset" },
        .{ "audio-card", "Audio device" },      .{ "audio-speakers", "Speaker" },
        .{ "input-mouse", "Mouse" },            .{ "input-keyboard", "Keyboard" },
        .{ "input-gaming", "Game controller" }, .{ "input-tablet", "Tablet" },
        .{ "phone", "Phone" },                  .{ "computer", "Computer" },
        .{ "camera-photo", "Camera" },          .{ "camera-video", "Video camera" },
        .{ "video-display", "Display" },        .{ "multimedia-player", "Media player" },
        .{ "printer", "Printer" },              .{ "scanner", "Scanner" },
        .{ "network-wireless", "Network" },
    };
    for (names) |n| if (eql(u8, n[0], icon)) return n[1];
    return null;
}

/// The maker with Bluetooth SIG company ID `id`, from BlueZ's own table
/// in libbluetooth when it is installed, shortened: "Logitech" for
/// "Logitech International SA".
pub fn maker(id: u16) ?[]const u8 {
    const Lookup = *const fn (c_int) callconv(.c) ?[*:0]const u8;
    const S = struct {
        var tried = false;
        var lookup: ?Lookup = null;
    };
    if (!S.tried) {
        S.tried = true;
        if (std.DynLib.open("libbluetooth.so.3")) |lib| {
            var l = lib;
            S.lookup = l.lookup(Lookup, "bt_compidtostr");
        } else |_| {}
    }
    const f = S.lookup orelse return null;
    const name = std.mem.span(f(id) orelse return null);
    if (eql(u8, name, "not assigned") or eql(u8, name, "internal use")) return null;
    return shortCompany(name);
}

/// A company's name without its legal form: up to the first comma, less
/// words such as "Inc." and "Corporation" at its end.
pub fn shortCompany(name: []const u8) []const u8 {
    const forms = [_][]const u8{ "Inc.", "Inc", "Corporation", "Corp.", "Co.", "Ltd.", "Ltd", "Limited", "LLC", "SA", "S.A.", "AG", "GmbH", "AB", "A/S", "Oy", "B.V.", "N.V.", "International", "Group", "Holdings" };
    var s = name[0 .. std.mem.indexOf(u8, name, ", ") orelse name.len];
    while (std.mem.lastIndexOfScalar(u8, s, ' ')) |sp| {
        const last = s[sp + 1 ..];
        for (forms) |f| {
            if (eql(u8, last, f)) break;
        } else break;
        s = std.mem.trimEnd(u8, s[0..sp], " ,");
    }
    return s;
}

test "company names lose their legal form" {
    const t = std.testing;
    try t.expectEqualStrings("Apple", shortCompany("Apple, Inc."));
    try t.expectEqualStrings("Logitech", shortCompany("Logitech International SA"));
    try t.expectEqualStrings("iRobot", shortCompany("iRobot Corporation"));
    try t.expectEqualStrings("Google", shortCompany("Google"));
    // A one-word name stays, even when it looks like a legal form.
    try t.expectEqualStrings("Group", shortCompany("Group"));
    try t.expectEqualStrings("Bose", shortCompany("Bose Corporation"));
}

fn string(it: *c.DBusMessageIter) []const u8 {
    const t = c.dbus_message_iter_get_arg_type(it);
    if (t != c.DBUS_TYPE_STRING and t != c.DBUS_TYPE_OBJECT_PATH) return "";
    var p: [*c]const u8 = null;
    c.dbus_message_iter_get_basic(it, @ptrCast(&p));
    return if (p != null) std.mem.span(p) else "";
}

fn basic(comptime T: type, it: *c.DBusMessageIter, t: c_int) ?T {
    if (c.dbus_message_iter_get_arg_type(it) != t) return null;
    var v: T = undefined;
    c.dbus_message_iter_get_basic(it, @ptrCast(&v));
    return v;
}

fn appendBasic(it: *c.DBusMessageIter, t: c_int, s: [*:0]const u8) void {
    var p = s;
    _ = c.dbus_message_iter_append_basic(it, t, @ptrCast(&p));
}
