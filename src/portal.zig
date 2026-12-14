//! The desktop portal's file chooser (org.freedesktop.portal.FileChooser),
//! asked on a thread of its own so the window keeps drawing while the
//! dialog is open. One request runs at a time; when it ends, `wake_fd`
//! is written and `take` returns the paths chosen.

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;

/// A folder, pictures to add, or one picture to use.
pub const Mode = enum { folder, pictures, picture };

/// Requests made, for unique handle tokens; only the chooser's thread
/// counts, one request at a time.
var requests: u32 = 0;

pub const Chooser = struct {
    /// Written when a request ends.
    wake_fd: i32,
    /// A request is running.
    busy: bool = false,
    /// What the request asked for, and what it found; set by the thread
    /// before `done`.
    mode: Mode = .folder,
    paths: std.ArrayList([:0]u8) = .empty,
    err: ?[]const u8 = null,
    done: std.atomic.Value(bool) = .init(false),

    /// Opens the chooser. Returns false when one is open already.
    pub fn open(ch: *Chooser, mode: Mode) bool {
        if (ch.busy) return false;
        ch.busy = true;
        ch.mode = mode;
        ch.err = null;
        ch.done.store(false, .release);
        const th = std.Thread.spawn(.{}, run, .{ch}) catch {
            ch.busy = false;
            ch.err = "Could not open the file chooser.";
            return false;
        };
        th.detach();
        return true;
    }

    /// The paths chosen, once the request has ended (the caller frees
    /// them and the list), with the error if it failed; null while it
    /// runs.
    pub const Result = struct { paths: std.ArrayList([:0]u8), err: ?[]const u8 };

    pub fn take(ch: *Chooser) ?Result {
        if (!ch.busy or !ch.done.load(.acquire)) return null;
        ch.busy = false;
        const r: Result = .{ .paths = ch.paths, .err = ch.err };
        ch.paths = .empty;
        return r;
    }

    fn run(ch: *Chooser) void {
        ch.err = request(ch) catch |e| switch (e) {
            error.NoBus => "There is no session bus for the file chooser.",
            error.NoPortal => "The desktop portal's file chooser is not available.",
            else => "The file chooser failed.",
        };
        ch.done.store(true, .release);
        const one: u64 = 1;
        _ = c.write(ch.wake_fd, &one, 8);
    }

    /// Asks the portal and waits for its Response. Null when it worked or
    /// was cancelled.
    fn request(ch: *Chooser) !?[]const u8 {
        // DBusError has bit fields, which Zig cannot declare; libdbus
        // takes NULL instead of one.
        const conn = c.dbus_bus_get_private(c.DBUS_BUS_SESSION, null) orelse return error.NoBus;
        defer {
            c.dbus_connection_close(conn);
            c.dbus_connection_unref(conn);
        }

        // The Request object the portal makes, known in advance from our
        // name and a token, so its Response cannot be missed.
        var token_buf: [48]u8 = undefined;
        requests += 1;
        const token = try std.fmt.bufPrintSentinel(&token_buf, "waystep_cc_{d}_{d}", .{ c.getpid(), requests }, 0);
        const unique = std.mem.span(c.dbus_bus_get_unique_name(conn));
        var handle_buf: [160]u8 = undefined;
        var handle = try std.fmt.bufPrintSentinel(&handle_buf, "/org/freedesktop/portal/desktop/request/{s}/{s}", .{ unique[1..], token }, 0);
        for (handle[40..]) |*b| if (b.* == '.') {
            b.* = '_';
        };
        try addMatch(conn, handle);

        const msg = c.dbus_message_new_method_call("org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop", "org.freedesktop.portal.FileChooser", "OpenFile") orelse return error.OutOfMemory;
        defer c.dbus_message_unref(msg);
        try appendOpenFile(msg, ch.mode, token);
        const reply = c.dbus_connection_send_with_reply_and_block(conn, msg, c.DBUS_TIMEOUT_USE_DEFAULT, null) orelse return error.NoPortal;
        defer c.dbus_message_unref(reply);
        // An older portal may name another Request object.
        var path_c: [*c]const u8 = null;
        if (c.dbus_message_get_args(reply, null, c.DBUS_TYPE_OBJECT_PATH, &path_c, c.DBUS_TYPE_INVALID) == 0) return error.Reply;
        var other_buf: [160]u8 = undefined;
        if (!std.mem.eql(u8, std.mem.span(path_c), handle)) {
            handle = try std.fmt.bufPrintSentinel(&other_buf, "{s}", .{std.mem.span(path_c)}, 0);
            try addMatch(conn, handle);
        }

        while (c.dbus_connection_read_write(conn, -1) != 0) {
            while (c.dbus_connection_pop_message(conn)) |m| {
                defer c.dbus_message_unref(m);
                if (c.dbus_message_is_signal(m, "org.freedesktop.portal.Request", "Response") == 0) continue;
                if (!std.mem.eql(u8, std.mem.span(c.dbus_message_get_path(m)), handle)) continue;
                try ch.readResponse(m);
                return null;
            }
        }
        return error.Disconnected;
    }

    /// Response(u response, a{sv} results): the "uris" chosen when
    /// response is 0.
    fn readResponse(ch: *Chooser, m: *c.DBusMessage) !void {
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(m, &it) == 0 or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_UINT32) return error.Reply;
        var response: u32 = 0;
        c.dbus_message_iter_get_basic(&it, &response);
        if (response != 0 or c.dbus_message_iter_next(&it) == 0) return;
        var dict: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &dict);
        while (c.dbus_message_iter_get_arg_type(&dict) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&dict)) {
            var entry: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&dict, &entry);
            var key: [*c]const u8 = null;
            c.dbus_message_iter_get_basic(&entry, @ptrCast(&key));
            if (!std.mem.eql(u8, std.mem.span(key), "uris")) continue;
            _ = c.dbus_message_iter_next(&entry);
            var variant: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&entry, &variant);
            if (c.dbus_message_iter_get_arg_type(&variant) != c.DBUS_TYPE_ARRAY) continue;
            var uris: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&variant, &uris);
            while (c.dbus_message_iter_get_arg_type(&uris) == c.DBUS_TYPE_STRING) : (_ = c.dbus_message_iter_next(&uris)) {
                var uri: [*c]const u8 = null;
                c.dbus_message_iter_get_basic(&uris, @ptrCast(&uri));
                const path = filePath(gpa, std.mem.span(uri)) catch continue orelse continue;
                ch.paths.append(gpa, path) catch gpa.free(path);
            }
        }
    }
};

fn addMatch(conn: *c.DBusConnection, handle: []const u8) !void {
    var buf: [256]u8 = undefined;
    const rule = try std.fmt.bufPrintSentinel(&buf, "type='signal',interface='org.freedesktop.portal.Request',member='Response',path='{s}'", .{handle}, 0);
    c.dbus_bus_add_match(conn, rule.ptr, null);
}

/// OpenFile(s parent_window, s title, a{sv} options).
fn appendOpenFile(msg: *c.DBusMessage, mode: Mode, token: [:0]const u8) !void {
    var it: c.DBusMessageIter = undefined;
    c.dbus_message_iter_init_append(msg, &it);
    try appendString(&it, "");
    try appendString(&it, switch (mode) {
        .folder => "Add a Folder of Pictures",
        .pictures => "Add Pictures",
        .picture => "Choose a Picture",
    });
    var opts: c.DBusMessageIter = undefined;
    if (c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "{sv}", &opts) == 0) return error.OutOfMemory;
    try option(&opts, "handle_token", "s", token);
    try option(&opts, "modal", "b", true);
    try option(&opts, "directory", "b", mode == .folder);
    try option(&opts, "multiple", "b", mode == .pictures);
    try option(&opts, "accept_label", "s", @as([:0]const u8, if (mode == .picture) "Choose" else "Add"));
    if (mode != .folder) {
        // filters a(sa(us)): one filter by MIME type (1) and pattern (0).
        var entry: c.DBusMessageIter = undefined;
        var variant: c.DBusMessageIter = undefined;
        var filters: c.DBusMessageIter = undefined;
        var filter: c.DBusMessageIter = undefined;
        var rules: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_open_container(&opts, c.DBUS_TYPE_DICT_ENTRY, null, &entry) == 0) return error.OutOfMemory;
        try appendString(&entry, "filters");
        if (c.dbus_message_iter_open_container(&entry, c.DBUS_TYPE_VARIANT, "a(sa(us))", &variant) == 0) return error.OutOfMemory;
        if (c.dbus_message_iter_open_container(&variant, c.DBUS_TYPE_ARRAY, "(sa(us))", &filters) == 0) return error.OutOfMemory;
        if (c.dbus_message_iter_open_container(&filters, c.DBUS_TYPE_STRUCT, null, &filter) == 0) return error.OutOfMemory;
        try appendString(&filter, "Pictures");
        if (c.dbus_message_iter_open_container(&filter, c.DBUS_TYPE_ARRAY, "(us)", &rules) == 0) return error.OutOfMemory;
        const kinds = [_]struct { u32, [:0]const u8 }{
            .{ 1, "image/png" },               .{ 1, "image/jpeg" },              .{ 1, "image/x-xpixmap" },
            .{ 1, "image/x-portable-pixmap" }, .{ 1, "image/x-portable-anymap" },
        };
        for (kinds) |k| {
            var rule: c.DBusMessageIter = undefined;
            if (c.dbus_message_iter_open_container(&rules, c.DBUS_TYPE_STRUCT, null, &rule) == 0) return error.OutOfMemory;
            if (c.dbus_message_iter_append_basic(&rule, c.DBUS_TYPE_UINT32, &k[0]) == 0) return error.OutOfMemory;
            try appendString(&rule, k[1]);
            _ = c.dbus_message_iter_close_container(&rules, &rule);
        }
        _ = c.dbus_message_iter_close_container(&filter, &rules);
        _ = c.dbus_message_iter_close_container(&filters, &filter);
        _ = c.dbus_message_iter_close_container(&variant, &filters);
        _ = c.dbus_message_iter_close_container(&entry, &variant);
        _ = c.dbus_message_iter_close_container(&opts, &entry);
    }
    _ = c.dbus_message_iter_close_container(&it, &opts);
}

fn appendString(it: *c.DBusMessageIter, s: [:0]const u8) !void {
    var p: [*c]const u8 = s.ptr;
    if (c.dbus_message_iter_append_basic(it, c.DBUS_TYPE_STRING, @ptrCast(&p)) == 0) return error.OutOfMemory;
}

/// One {sv} entry: a string or a boolean.
fn option(opts: *c.DBusMessageIter, key: [:0]const u8, comptime sig: [:0]const u8, value: anytype) !void {
    var entry: c.DBusMessageIter = undefined;
    var variant: c.DBusMessageIter = undefined;
    if (c.dbus_message_iter_open_container(opts, c.DBUS_TYPE_DICT_ENTRY, null, &entry) == 0) return error.OutOfMemory;
    try appendString(&entry, key);
    if (c.dbus_message_iter_open_container(&entry, c.DBUS_TYPE_VARIANT, sig.ptr, &variant) == 0) return error.OutOfMemory;
    if (comptime std.mem.eql(u8, sig, "b")) {
        const b: c.dbus_bool_t = @intFromBool(value);
        if (c.dbus_message_iter_append_basic(&variant, c.DBUS_TYPE_BOOLEAN, &b) == 0) return error.OutOfMemory;
    } else try appendString(&variant, value);
    _ = c.dbus_message_iter_close_container(&entry, &variant);
    _ = c.dbus_message_iter_close_container(opts, &entry);
}

/// The local path of a file:// URI, percent-decoded; null for any other
/// URI. The caller frees it.
pub fn filePath(alloc: std.mem.Allocator, uri: []const u8) !?[:0]u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return null;
    // file://host/path: only a local host.
    var rest = uri[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const host = rest[0..slash];
    if (host.len > 0 and !std.mem.eql(u8, host, "localhost")) return null;
    rest = rest[slash..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '%' and i + 2 < rest.len) {
            if (std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16)) |b| {
                try out.append(alloc, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(alloc, rest[i]);
    }
    return try out.toOwnedSliceSentinel(alloc, 0);
}

test "file URIs from the portal become paths" {
    const t = std.testing;
    const p = (try filePath(t.allocator, "file:///home/me/My%20Pictures/caf%C3%A9.jpg")).?;
    defer t.allocator.free(p);
    try t.expectEqualStrings("/home/me/My Pictures/café.jpg", p);
    try t.expectEqual(@as(?[:0]u8, null), try filePath(t.allocator, "file://server/share/a.png"));
    try t.expectEqual(@as(?[:0]u8, null), try filePath(t.allocator, "https://example.com/a.png"));
}
