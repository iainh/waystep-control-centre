//! The user's account in AccountsService (org.freedesktop.Accounts), which
//! GNOME, KDE and most login screens read and write: the full name and
//! the picture. polkit lets the active session's user change their own
//! without a password.

const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");

const gpa = std.heap.c_allocator;

const service = "org.freedesktop.Accounts";
const user_iface = "org.freedesktop.Accounts.User";
/// Long enough for the bus to start the service.
const timeout = 5000;

/// What AccountsService has for the user.
pub const User = struct {
    real_name: []u8,
    /// The picture's file, "" when there is none.
    icon_file: []u8,

    pub fn deinit(u: *User) void {
        gpa.free(u.real_name);
        gpa.free(u.icon_file);
    }
};

/// The user `uid` as AccountsService has them; null when it is not
/// installed or does not answer.
pub fn lookup(uid: u32) ?User {
    const conn = c.dbus_bus_get_private(c.DBUS_BUS_SYSTEM, null) orelse return null;
    defer close(conn);
    var buf: [128]u8 = undefined;
    const path = userPath(conn, uid, &buf) orelse return null;
    const m = c.dbus_message_new_method_call(service, path.ptr, "org.freedesktop.DBus.Properties", "GetAll") orelse return null;
    defer c.dbus_message_unref(m);
    var it: c.DBusMessageIter = undefined;
    c.dbus_message_iter_init_append(m, &it);
    dbus.appendBasic(&it, c.DBUS_TYPE_STRING, user_iface);
    const reply = c.dbus_connection_send_with_reply_and_block(conn, m, timeout, null) orelse return null;
    defer c.dbus_message_unref(reply);
    var u: User = .{ .real_name = &.{}, .icon_file = &.{} };
    var r: c.DBusMessageIter = undefined;
    if (c.dbus_message_iter_init(reply, &r) == 0) return u;
    var props = dbus.Props.init(&r) orelse return u;
    var key: []const u8 = undefined;
    var v: c.DBusMessageIter = undefined;
    while (props.next(&key, &v)) {
        if (std.mem.eql(u8, key, "RealName")) dbus.setString(&u.real_name, dbus.string(&v));
        if (std.mem.eql(u8, key, "IconFile")) dbus.setString(&u.icon_file, dbus.string(&v));
    }
    return u;
}

/// Calls the user's `method`, SetRealName or SetIconFile, with `value`.
/// Whether AccountsService made the change.
pub fn set(uid: u32, method: [*:0]const u8, value: [*:0]const u8) bool {
    const conn = c.dbus_bus_get_private(c.DBUS_BUS_SYSTEM, null) orelse return false;
    defer close(conn);
    var buf: [128]u8 = undefined;
    const path = userPath(conn, uid, &buf) orelse return false;
    const m = c.dbus_message_new_method_call(service, path.ptr, user_iface, method) orelse return false;
    defer c.dbus_message_unref(m);
    var it: c.DBusMessageIter = undefined;
    c.dbus_message_iter_init_append(m, &it);
    dbus.appendBasic(&it, c.DBUS_TYPE_STRING, value);
    const reply = c.dbus_connection_send_with_reply_and_block(conn, m, timeout, null) orelse return false;
    defer c.dbus_message_unref(reply);
    return c.dbus_message_get_type(reply) == c.DBUS_MESSAGE_TYPE_METHOD_RETURN;
}

/// FindUserById: the user's object, in `buf`.
fn userPath(conn: *c.DBusConnection, uid: u32, buf: []u8) ?[:0]const u8 {
    const m = c.dbus_message_new_method_call(service, "/org/freedesktop/Accounts", service, "FindUserById") orelse return null;
    defer c.dbus_message_unref(m);
    var it: c.DBusMessageIter = undefined;
    c.dbus_message_iter_init_append(m, &it);
    const id: i64 = uid;
    _ = c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_INT64, @ptrCast(&id));
    const reply = c.dbus_connection_send_with_reply_and_block(conn, m, timeout, null) orelse return null;
    defer c.dbus_message_unref(reply);
    var r: c.DBusMessageIter = undefined;
    if (c.dbus_message_iter_init(reply, &r) == 0) return null;
    const path = dbus.string(&r);
    if (path.len == 0) return null;
    return std.fmt.bufPrintSentinel(buf, "{s}", .{path}, 0) catch null;
}

fn close(conn: *c.DBusConnection) void {
    c.dbus_connection_close(conn);
    c.dbus_connection_unref(conn);
}
