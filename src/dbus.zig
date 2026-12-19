//! Reading and writing D-Bus messages with libdbus, for the system bus
//! services the pages talk to (BlueZ, NetworkManager).

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;

/// libdbus's DBusError, which C declares with bitfields that Zig cannot
/// translate: two strings, the flags in one word, and a pointer.
pub const Error = extern struct {
    name: [*c]const u8,
    message: [*c]const u8,
    flags: c_uint,
    padding: ?*anyopaque,
};

/// The entries of an a{sv} at `it`.
pub const Props = struct {
    arr: c.DBusMessageIter,

    pub fn init(it: *c.DBusMessageIter) ?Props {
        if (c.dbus_message_iter_get_arg_type(it) != c.DBUS_TYPE_ARRAY) return null;
        var p: Props = undefined;
        c.dbus_message_iter_recurse(it, &p.arr);
        return p;
    }

    pub fn next(p: *Props, key: *[]const u8, value: *c.DBusMessageIter) bool {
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

/// Replaces an allocated string; it stays as it was when out of memory.
pub fn setString(field: *[]u8, s: []const u8) void {
    const n = gpa.dupe(u8, s) catch return;
    gpa.free(field.*);
    field.* = n;
}

pub fn boolean(v: *c.DBusMessageIter, old: bool) bool {
    return (basic(u32, v, c.DBUS_TYPE_BOOLEAN) orelse return old) != 0;
}

/// The string or object path at `it`, else "".
pub fn string(it: *c.DBusMessageIter) []const u8 {
    const t = c.dbus_message_iter_get_arg_type(it);
    if (t != c.DBUS_TYPE_STRING and t != c.DBUS_TYPE_OBJECT_PATH) return "";
    var p: [*c]const u8 = null;
    c.dbus_message_iter_get_basic(it, @ptrCast(&p));
    return if (p != null) std.mem.span(p) else "";
}

pub fn basic(comptime T: type, it: *c.DBusMessageIter, t: c_int) ?T {
    if (c.dbus_message_iter_get_arg_type(it) != t) return null;
    var v: T = undefined;
    c.dbus_message_iter_get_basic(it, @ptrCast(&v));
    return v;
}

/// Appends a string or object path.
pub fn appendBasic(it: *c.DBusMessageIter, t: c_int, s: [*:0]const u8) void {
    var p = s;
    _ = c.dbus_message_iter_append_basic(it, t, @ptrCast(&p));
}
