//! Calls to the system services the Date & Time, About and Users & Groups
//! pages read and change: systemd-timedated, systemd-hostnamed and
//! AccountsService. They are made on the window's thread as nm.zig and
//! bluez.zig make theirs: `fd` is polled with the window's, `ready`
//! handles what came, and each reply goes to the page that asked, so the
//! window keeps drawing while polkit's agent asks for a password.
//!
//! A call that changes something allows interactive authorisation, so
//! the service's polkit check asks through the session's agent instead
//! of refusing.

const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");

const gpa = std.heap.c_allocator;

pub const props_iface = "org.freedesktop.DBus.Properties";

pub const Bus = struct {
    conn: ?*c.DBusConnection = null,
    fd: i32 = -1,
    wake_fd: i32 = -1,

    /// Connects to the system bus. `b` must not move.
    pub fn open(b: *Bus, wake_fd: i32) void {
        b.wake_fd = wake_fd;
        const conn = c.dbus_bus_get_private(c.DBUS_BUS_SYSTEM, null) orelse return;
        c.dbus_connection_set_exit_on_disconnect(conn, 0);
        c.dbus_connection_set_dispatch_status_function(conn, onDispatchStatus, b, null);
        var fd: c_int = -1;
        if (c.dbus_connection_get_unix_fd(conn, &fd) == 0) {
            c.dbus_connection_close(conn);
            c.dbus_connection_unref(conn);
            return;
        }
        b.conn = conn;
        b.fd = fd;
    }

    /// The socket is readable, or replies wait: handles them.
    pub fn ready(b: *Bus) void {
        const conn = b.conn orelse return;
        _ = c.dbus_connection_read_write(conn, 0);
        while (c.dbus_connection_dispatch(conn) == c.DBUS_DISPATCH_DATA_REMAINS) {}
        c.dbus_connection_flush(conn);
        if (c.dbus_connection_get_is_connected(conn) != 0) return;
        // The bus went away: poll a descriptor that is never readable.
        const dead = c.eventfd(0, c.EFD_CLOEXEC);
        if (dead >= 0 and b.fd >= 0) {
            _ = c.dup2(dead, b.fd);
            _ = c.close(dead);
        }
    }

    pub fn connected(b: *const Bus) bool {
        const conn = b.conn orelse return false;
        return c.dbus_connection_get_is_connected(conn) != 0;
    }

    fn onDispatchStatus(_: ?*c.DBusConnection, status: c.DBusDispatchStatus, data: ?*anyopaque) callconv(.c) void {
        const b: *Bus = @ptrCast(@alignCast(data));
        if (status != c.DBUS_DISPATCH_DATA_REMAINS or b.wake_fd < 0) return;
        const one: u64 = 1;
        _ = c.write(b.wake_fd, &one, 8);
    }

    /// Sends `call`, which it consumes; `f(ctx, tag, reply)` handles the
    /// answer, however long polkit's prompt takes. With `interactive`,
    /// polkit may ask for a password first. Without a bus, `f` is called
    /// at once with no answer.
    pub fn send(b: *Bus, call: *Call, interactive: bool, ctx: anytype, comptime f: fn (@TypeOf(ctx), u32, Reply) void, tag: u32) void {
        const Ctx = @TypeOf(ctx);
        const W = struct {
            fn handle(p: *anyopaque, t: u32, r: Reply) void {
                f(@as(Ctx, @ptrCast(@alignCast(p))), t, r);
            }
        };
        defer call.deinit();
        if (interactive) c.dbus_message_set_allow_interactive_authorization(call.m, 1);
        const conn = b.conn orelse return f(ctx, tag, .{ .msg = null });
        var pending: ?*c.DBusPendingCall = null;
        if (c.dbus_connection_send_with_reply(conn, call.m, &pending, c.DBUS_TIMEOUT_INFINITE) == 0) return f(ctx, tag, .{ .msg = null });
        const p = pending orelse return f(ctx, tag, .{ .msg = null });
        defer c.dbus_pending_call_unref(p);
        const data = gpa.create(Pending) catch return;
        data.* = .{ .ctx = @ptrCast(ctx), .f = W.handle, .tag = tag };
        _ = c.dbus_pending_call_set_notify(p, onReply, data, freePending);
        c.dbus_connection_flush(conn);
    }

    /// Sends Properties.GetAll for `iface` on `dest`'s `path`.
    pub fn getAll(b: *Bus, dest: [*:0]const u8, path: []const u8, iface: [:0]const u8, ctx: anytype, comptime f: fn (@TypeOf(ctx), u32, Reply) void, tag: u32) void {
        var call = Call.init(dest, path, props_iface, "GetAll") orelse return f(ctx, tag, .{ .msg = null });
        call.string(iface);
        b.send(&call, false, ctx, f, tag);
    }
};

const Pending = struct {
    ctx: *anyopaque,
    f: *const fn (*anyopaque, u32, Reply) void,
    tag: u32,
};

fn freePending(data: ?*anyopaque) callconv(.c) void {
    gpa.destroy(@as(*Pending, @ptrCast(@alignCast(data))));
}

fn onReply(pending: ?*c.DBusPendingCall, data: ?*anyopaque) callconv(.c) void {
    const p: *Pending = @ptrCast(@alignCast(data));
    const m = c.dbus_pending_call_steal_reply(pending);
    defer if (m) |x| c.dbus_message_unref(x);
    p.f(p.ctx, p.tag, .{ .msg = m });
}

/// A method call being built.
pub const Call = struct {
    m: *c.DBusMessage,
    it: c.DBusMessageIter = undefined,

    pub fn init(dest: [*:0]const u8, path: []const u8, iface: [*:0]const u8, method: [*:0]const u8) ?Call {
        var pb: [256]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&pb, "{s}", .{path}, 0) catch return null;
        var call: Call = .{ .m = c.dbus_message_new_method_call(dest, p.ptr, iface, method) orelse return null };
        c.dbus_message_iter_init_append(call.m, &call.it);
        return call;
    }

    fn deinit(call: *Call) void {
        c.dbus_message_unref(call.m);
    }

    /// Appends a string; one with a NUL in it, which D-Bus can't carry,
    /// goes as far as the NUL.
    pub fn string(call: *Call, s: []const u8) void {
        var buf: [512]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse s.len]}, 0) catch "";
        dbus.appendBasic(&call.it, c.DBUS_TYPE_STRING, z.ptr);
        std.crypto.secureZero(u8, &buf);
    }

    pub fn boolean(call: *Call, v: bool) void {
        const x: c.dbus_bool_t = @intFromBool(v);
        _ = c.dbus_message_iter_append_basic(&call.it, c.DBUS_TYPE_BOOLEAN, @ptrCast(&x));
    }

    pub fn int32(call: *Call, v: i32) void {
        _ = c.dbus_message_iter_append_basic(&call.it, c.DBUS_TYPE_INT32, @ptrCast(&v));
    }

    pub fn int64(call: *Call, v: i64) void {
        _ = c.dbus_message_iter_append_basic(&call.it, c.DBUS_TYPE_INT64, @ptrCast(&v));
    }
};

/// A service's answer, or none when the bus could not deliver the call.
pub const Reply = struct {
    msg: ?*c.DBusMessage,

    pub fn ok(r: Reply) bool {
        const m = r.msg orelse return false;
        return c.dbus_message_get_type(m) == c.DBUS_MESSAGE_TYPE_METHOD_RETURN;
    }

    /// The answer's first argument, when it succeeded.
    pub fn args(r: Reply, it: *c.DBusMessageIter) bool {
        if (!r.ok()) return false;
        return c.dbus_message_iter_init(r.msg.?, it) != 0;
    }

    pub fn errorName(r: Reply) []const u8 {
        const m = r.msg orelse return "";
        const n = c.dbus_message_get_error_name(m);
        return if (n != null) std.mem.span(n) else "";
    }

    /// The error's own words, else "".
    pub fn errorText(r: Reply) []const u8 {
        if (r.errorName().len == 0) return "";
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(r.msg.?, &it) == 0) return "";
        return dbus.string(&it);
    }

    /// polkit said no, as it does when the password prompt is dismissed:
    /// the page stays as it was, with nothing to say.
    pub fn dismissed(r: Reply) bool {
        return isDismissal(r.errorName());
    }

    /// The service is not installed or not running.
    pub fn absent(r: Reply) bool {
        if (r.msg == null) return true;
        const n = r.errorName();
        return std.mem.eql(u8, n, "org.freedesktop.DBus.Error.ServiceUnknown") or
            std.mem.eql(u8, n, "org.freedesktop.DBus.Error.NameHasNoOwner") or
            std.mem.eql(u8, n, "org.freedesktop.DBus.Error.Spawn.ServiceNotFound");
    }

    /// Why a call failed, in `buf`, for a page's status line: the
    /// service's words when it gave some.
    pub fn explain(r: Reply, buf: []u8, what: []const u8) []const u8 {
        if (r.msg == null) return std.fmt.bufPrint(buf, "{s}: the system bus did not answer.", .{what}) catch what;
        if (std.mem.eql(u8, r.errorName(), "org.freedesktop.DBus.Error.InteractiveAuthorizationRequired"))
            return std.fmt.bufPrint(buf, "{s}: no password prompt is running to ask for an administrator's password.", .{what}) catch what;
        const words = r.errorText();
        if (words.len == 0) return std.fmt.bufPrint(buf, "{s}.", .{what}) catch what;
        return std.fmt.bufPrint(buf, "{s}: {s}", .{ what, words }) catch what;
    }
};

/// The errors polkit's refusal comes back as: systemd's services answer
/// AccessDenied, AccountsService PermissionDenied, and polkit itself
/// Cancelled when the check was called off.
fn isDismissal(name: []const u8) bool {
    const names = [_][]const u8{
        "org.freedesktop.DBus.Error.AccessDenied",
        "org.freedesktop.Accounts.Error.PermissionDenied",
        "org.freedesktop.PolicyKit1.Error.Cancelled",
        "org.freedesktop.PolicyKit1.Error.NotAuthorized",
    };
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

test "polkit's refusals are dismissals and other errors are not" {
    try std.testing.expect(isDismissal("org.freedesktop.DBus.Error.AccessDenied"));
    try std.testing.expect(isDismissal("org.freedesktop.Accounts.Error.PermissionDenied"));
    try std.testing.expect(!isDismissal("org.freedesktop.DBus.Error.InvalidArgs"));
    try std.testing.expect(!isDismissal("org.freedesktop.DBus.Error.InteractiveAuthorizationRequired"));
}
