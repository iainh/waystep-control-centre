//! The user's fingerprints in fprintd (net.reactivated.Fprint), which
//! Touch ID on a Mac and other readers go through: listing them, adding
//! one and removing one, as GNOME's Users panel does. fprintd asks polkit,
//! so adding or removing a fingerprint brings up the polkit agent's
//! password prompt the first time.
//!
//! Each operation runs on a thread of its own with its own system bus
//! connection, so the window never waits for the reader or the prompt.
//! `wake_fd` is written whenever enrolment moves on and when the
//! operation ends; `take` then returns its result. One runs at a time.

const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");

const service = "net.reactivated.Fprint";
const manager_iface = "net.reactivated.Fprint.Manager";
const device_iface = "net.reactivated.Fprint.Device";
const error_prefix = "net.reactivated.Fprint.Error.";
/// Long enough for the bus to start fprintd.
const timeout = 10_000;
/// A call polkit may stop to ask for the password waits for the person.
const no_timeout = 0x7fffffff;

/// fprintd's finger names, in the order a new fingerprint is offered.
pub const fingers = [_]struct { name: [:0]const u8, label: []const u8 }{
    .{ .name = "right-index-finger", .label = "Right index finger" },
    .{ .name = "left-index-finger", .label = "Left index finger" },
    .{ .name = "right-thumb", .label = "Right thumb" },
    .{ .name = "left-thumb", .label = "Left thumb" },
    .{ .name = "right-middle-finger", .label = "Right middle finger" },
    .{ .name = "left-middle-finger", .label = "Left middle finger" },
    .{ .name = "right-ring-finger", .label = "Right ring finger" },
    .{ .name = "left-ring-finger", .label = "Left ring finger" },
    .{ .name = "right-little-finger", .label = "Right little finger" },
    .{ .name = "left-little-finger", .label = "Left little finger" },
};

/// The enrolled fingers, one bit per entry of `fingers`.
pub const Set = u16;

/// What the reader last said while enrolling.
pub const Step = enum(u8) {
    none,
    touch,
    passed,
    retry,
    too_short,
    not_centred,
    lift,
    too_fast,

    pub fn text(s: Step) []const u8 {
        return switch (s) {
            .none => "",
            .touch => "Touch the sensor with the finger.",
            .passed => "Lift your finger, then touch the sensor again.",
            .retry => "That touch could not be read. Try again.",
            .too_short => "That swipe was too short. Try again.",
            .not_centred => "Centre your finger on the sensor and try again.",
            .lift => "Lift your finger and try again.",
            .too_fast => "That was too fast. Try again.",
        };
    }
};

pub const Result = struct {
    /// fprintd runs and has a reader.
    present: bool = false,
    enrolled: Set = 0,
    /// What happened, for the status line; "" when nothing needs saying.
    message: []const u8 = "",
    failed: bool = false,
};

const Op = enum { list, enroll, delete };

pub const Reader = struct {
    /// Written when enrolment moves on and when an operation ends.
    wake_fd: i32,
    /// An operation is running.
    busy: bool = false,
    op: Op = .list,
    finger: usize = 0,
    result: Result = .{},
    /// fprintd's words, when `result.message` points to them.
    words: [256]u8 = undefined,
    done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    /// Enrolment's progress: stages passed out of `stages`, and the last
    /// step.
    passed: std.atomic.Value(u32) = .init(0),
    stages: std.atomic.Value(u32) = .init(0),
    step: std.atomic.Value(u8) = .init(0),

    /// Reads the enrolled fingers.
    pub fn list(r: *Reader) bool {
        return r.start(.list, 0);
    }

    /// Adds `fingers[finger]`.
    pub fn enroll(r: *Reader, finger: usize) bool {
        return r.start(.enroll, finger);
    }

    /// Removes `fingers[finger]`.
    pub fn delete(r: *Reader, finger: usize) bool {
        return r.start(.delete, finger);
    }

    /// Stops an enrolment; `take` then says so.
    pub fn stop(r: *Reader) void {
        r.cancel.store(true, .release);
    }

    pub fn enrolling(r: *const Reader) bool {
        return r.busy and r.op == .enroll;
    }

    /// The result, once the operation has ended; null while it runs.
    pub fn take(r: *Reader) ?Result {
        if (!r.busy or !r.done.load(.acquire)) return null;
        r.busy = false;
        return r.result;
    }

    fn start(r: *Reader, op: Op, finger: usize) bool {
        if (r.busy) return false;
        r.op = op;
        r.finger = finger;
        r.result = .{ .present = r.result.present, .enrolled = r.result.enrolled };
        r.done.store(false, .release);
        r.cancel.store(false, .release);
        r.passed.store(0, .release);
        r.stages.store(0, .release);
        r.step.store(@intFromEnum(Step.none), .release);
        r.busy = true;
        const th = std.Thread.spawn(.{}, run, .{r}) catch {
            r.busy = false;
            return false;
        };
        th.detach();
        return true;
    }

    fn wake(r: *Reader) void {
        const one: u64 = 1;
        _ = c.write(r.wake_fd, &one, 8);
    }

    fn run(r: *Reader) void {
        r.work() catch {};
        r.done.store(true, .release);
        r.wake();
    }

    fn work(r: *Reader) !void {
        const conn = c.dbus_bus_get_private(c.DBUS_BUS_SYSTEM, null) orelse return r.fail("The system bus is not running.");
        c.dbus_connection_set_exit_on_disconnect(conn, 0);
        defer {
            c.dbus_connection_close(conn);
            c.dbus_connection_unref(conn);
        }
        var path_buf: [256]u8 = undefined;
        const path = r.device(conn, &path_buf) orelse return;
        r.result.present = true;
        switch (r.op) {
            .list => {},
            .enroll => r.enrollOn(conn, path),
            .delete => r.deleteOn(conn, path),
        }
        r.listOn(conn, path);
    }

    /// The default reader's object, in `buf`; null with the result set
    /// when there is none.
    fn device(r: *Reader, conn: *c.DBusConnection, buf: []u8) ?[:0]const u8 {
        r.result.present = false;
        var call = Call.init(conn, "/net/reactivated/Fprint/Manager", manager_iface, "GetDefaultDevice") orelse return null;
        defer call.deinit();
        // No fprintd, or no reader: the page leaves Touch ID out.
        const reply = call.send(timeout) catch return null;
        defer c.dbus_message_unref(reply);
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply, &it) == 0) return null;
        return std.fmt.bufPrintSentinel(buf, "{s}", .{dbus.string(&it)}, 0) catch null;
    }

    fn listOn(r: *Reader, conn: *c.DBusConnection, path: [:0]const u8) void {
        var call = Call.init(conn, path, device_iface, "ListEnrolledFingers") orelse return;
        defer call.deinit();
        call.arg("");
        const reply = call.send(timeout) catch {
            if (call.isError("NoEnrolledPrints")) r.result.enrolled = 0 else if (r.result.message.len == 0) r.explain(&call);
            return;
        };
        defer c.dbus_message_unref(reply);
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply, &it) == 0 or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &arr);
        var set: Set = 0;
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_STRING) : (_ = c.dbus_message_iter_next(&arr)) {
            const name = dbus.string(&arr);
            for (fingers, 0..) |f, i| {
                if (std.mem.eql(u8, f.name, name)) set |= @as(Set, 1) << @intCast(i);
            }
        }
        r.result.enrolled = set;
    }

    /// Claims the reader for this user. False, with the result set, when
    /// it could not.
    fn claim(r: *Reader, conn: *c.DBusConnection, path: [:0]const u8) bool {
        var call = Call.init(conn, path, device_iface, "Claim") orelse return false;
        defer call.deinit();
        call.arg("");
        const reply = call.send(timeout) catch {
            r.explain(&call);
            return false;
        };
        c.dbus_message_unref(reply);
        return true;
    }

    fn release(conn: *c.DBusConnection, path: [:0]const u8) void {
        var call = Call.init(conn, path, device_iface, "Release") orelse return;
        defer call.deinit();
        if (call.send(timeout)) |reply| c.dbus_message_unref(reply) else |_| {}
    }

    fn deleteOn(r: *Reader, conn: *c.DBusConnection, path: [:0]const u8) void {
        if (!r.claim(conn, path)) return;
        defer release(conn, path);
        var call = Call.init(conn, path, device_iface, "DeleteEnrolledFinger") orelse return;
        defer call.deinit();
        call.arg(fingers[r.finger].name);
        call.interactive();
        const reply = call.send(no_timeout) catch return r.explain(&call);
        c.dbus_message_unref(reply);
        r.say("Fingerprint removed.", false);
    }

    fn enrollOn(r: *Reader, conn: *c.DBusConnection, path: [:0]const u8) void {
        r.stages.store(stageCount(conn, path), .release);
        if (!r.claim(conn, path)) return;
        defer release(conn, path);

        var rule_buf: [384]u8 = undefined;
        const rule = std.fmt.bufPrintSentinel(&rule_buf, "type='signal',interface='{s}',member='EnrollStatus',path='{s}'", .{ device_iface, path }, 0) catch return;
        c.dbus_bus_add_match(conn, rule.ptr, null);

        {
            var call = Call.init(conn, path, device_iface, "EnrollStart") orelse return;
            defer call.deinit();
            call.arg(fingers[r.finger].name);
            call.interactive();
            const reply = call.send(no_timeout) catch return r.explain(&call);
            c.dbus_message_unref(reply);
        }
        r.setStep(.touch);

        while (true) {
            if (r.cancel.load(.acquire)) {
                var call = Call.init(conn, path, device_iface, "EnrollStop") orelse return;
                defer call.deinit();
                if (call.send(timeout)) |reply| c.dbus_message_unref(reply) else |_| {}
                return r.say("Adding the fingerprint was cancelled.", false);
            }
            if (c.dbus_connection_read_write(conn, 200) == 0) return r.fail("fprintd went away.");
            while (c.dbus_connection_pop_message(conn)) |m| {
                defer c.dbus_message_unref(m);
                if (c.dbus_message_is_signal(m, device_iface, "EnrollStatus") == 0) continue;
                var it: c.DBusMessageIter = undefined;
                if (c.dbus_message_iter_init(m, &it) == 0) continue;
                var status_buf: [64]u8 = undefined;
                const status = std.fmt.bufPrint(&status_buf, "{s}", .{dbus.string(&it)}) catch continue;
                _ = c.dbus_message_iter_next(&it);
                const finished = dbus.boolean(&it, false);
                if (r.enrollStatus(status, finished)) return;
            }
        }
    }

    /// Follows one EnrollStatus. Returns true when enrolment is over.
    fn enrollStatus(r: *Reader, status: []const u8, finished: bool) bool {
        const steps = [_]struct { []const u8, Step }{
            .{ "enroll-stage-passed", .passed },
            .{ "enroll-retry-scan", .retry },
            .{ "enroll-swipe-too-short", .too_short },
            .{ "enroll-finger-not-centered", .not_centred },
            .{ "enroll-remove-and-retry", .lift },
            .{ "enroll-too-fast", .too_fast },
        };
        for (steps) |s| {
            if (!std.mem.eql(u8, status, s[0])) continue;
            if (s[1] == .passed) _ = r.passed.fetchAdd(1, .acq_rel);
            r.setStep(s[1]);
        }
        if (!finished) return false;
        const ends = [_]struct { []const u8, []const u8, bool }{
            .{ "enroll-completed", "Fingerprint added.", false },
            .{ "enroll-duplicate", "That finger is already enrolled.", true },
            // Aurora's libfprint: the enclave keeps prints for every OS
            // on the Mac, and macOS's count too.
            .{ "enroll-data-full", "The sensor has no room for another fingerprint. Remove one here or in macOS first.", true },
            .{ "enroll-disconnected", "The fingerprint reader went away.", true },
            .{ "enroll-failed", "The fingerprint could not be added. Try again.", true },
        };
        for (ends) |e| {
            if (!std.mem.eql(u8, status, e[0])) continue;
            r.say(e[1], e[2]);
            return true;
        }
        r.fail("The fingerprint could not be added.");
        return true;
    }

    fn setStep(r: *Reader, s: Step) void {
        r.step.store(@intFromEnum(s), .release);
        r.wake();
    }

    fn say(r: *Reader, msg: []const u8, failed: bool) void {
        r.result.message = msg;
        r.result.failed = failed;
    }

    fn fail(r: *Reader, msg: []const u8) void {
        r.say(msg, true);
    }

    /// Says why fprintd refused `call`.
    fn explain(r: *Reader, call: *Call) void {
        if (call.isError("AlreadyInUse"))
            return r.fail("The fingerprint reader is busy: the lock screen or a password prompt is using it.");
        if (call.isError("PermissionDenied") or call.isError("ClaimDevice"))
            return r.fail("Not authorised: authenticate when you are asked, to change fingerprints.");
        if (call.isError("PrintsNotDeletedFromDevice"))
            return r.fail("The fingerprint is still on the sensor; it was kept here so it can be removed later.");
        const words = if (call.err.message != null) std.mem.span(call.err.message) else "fprintd refused.";
        const n = @min(words.len, r.words.len);
        @memcpy(r.words[0..n], words[0..n]);
        r.fail(r.words[0..n]);
    }
};

/// num-enroll-stages, or 0 when the reader does not say.
fn stageCount(conn: *c.DBusConnection, path: [:0]const u8) u32 {
    var call = Call.init(conn, path, "org.freedesktop.DBus.Properties", "Get") orelse return 0;
    defer call.deinit();
    call.arg(device_iface);
    call.arg("num-enroll-stages");
    const reply = call.send(timeout) catch return 0;
    defer c.dbus_message_unref(reply);
    var it: c.DBusMessageIter = undefined;
    if (c.dbus_message_iter_init(reply, &it) == 0 or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_VARIANT) return 0;
    var v: c.DBusMessageIter = undefined;
    c.dbus_message_iter_recurse(&it, &v);
    const n = dbus.basic(i32, &v, c.DBUS_TYPE_INT32) orelse return 0;
    return if (n > 0) @intCast(n) else 0;
}

/// libdbus's DBusError, which C declares with bitfields that Zig cannot
/// translate: two strings, the flags in one word, and a pointer.
const Error = extern struct {
    name: [*c]const u8,
    message: [*c]const u8,
    flags: c_uint,
    padding: ?*anyopaque,
};

/// One method call to fprintd, and the error it answered with.
const Call = struct {
    conn: *c.DBusConnection,
    m: *c.DBusMessage,
    it: c.DBusMessageIter = undefined,
    err: Error = undefined,

    fn init(conn: *c.DBusConnection, path: [:0]const u8, iface: [:0]const u8, method: [:0]const u8) ?Call {
        var call: Call = .{ .conn = conn, .m = c.dbus_message_new_method_call(service, path.ptr, iface.ptr, method.ptr) orelse return null };
        c.dbus_error_init(@ptrCast(&call.err));
        return call;
    }

    fn deinit(call: *Call) void {
        c.dbus_message_unref(call.m);
        c.dbus_error_free(@ptrCast(&call.err));
    }

    fn arg(call: *Call, s: [:0]const u8) void {
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(call.m, &it);
        dbus.appendBasic(&it, c.DBUS_TYPE_STRING, s.ptr);
    }

    /// polkit may ask for the password before answering.
    fn interactive(call: *Call) void {
        c.dbus_message_set_allow_interactive_authorization(call.m, 1);
    }

    /// The reply; error.Failed when fprintd answered with an error,
    /// error.NoAnswer when it did not answer.
    fn send(call: *Call, ms: c_int) !*c.DBusMessage {
        if (c.dbus_connection_send_with_reply_and_block(call.conn, call.m, ms, @ptrCast(&call.err))) |reply| return reply;
        const name = if (call.err.name != null) std.mem.span(call.err.name) else "";
        return if (std.mem.startsWith(u8, name, error_prefix)) error.Failed else error.NoAnswer;
    }

    fn isError(call: *const Call, short: []const u8) bool {
        if (call.err.name == null) return false;
        const name = std.mem.span(call.err.name);
        return std.mem.startsWith(u8, name, error_prefix) and std.mem.eql(u8, name[error_prefix.len..], short);
    }
};

test "enrolment follows fprintd's statuses to the end" {
    var r: Reader = .{ .wake_fd = -1 };
    try std.testing.expect(!r.enrollStatus("enroll-stage-passed", false));
    try std.testing.expect(!r.enrollStatus("enroll-retry-scan", false));
    try std.testing.expectEqual(@as(u32, 1), r.passed.load(.acquire));
    try std.testing.expectEqual(@intFromEnum(Step.retry), r.step.load(.acquire));
    // A full enclave is not a finger to try again with.
    try std.testing.expect(r.enrollStatus("enroll-data-full", true));
    try std.testing.expect(r.result.failed);
    try std.testing.expect(std.mem.indexOf(u8, r.result.message, "no room") != null);
    try std.testing.expect(r.enrollStatus("enroll-completed", true));
    try std.testing.expect(!r.result.failed);
}
