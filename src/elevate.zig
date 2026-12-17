//! Running the root helper (helper.zig) through pkexec, so polkit's
//! agent asks for an administrator's password, as WayStep's activity
//! monitor does. pkexec is watched through the event loop, so the window
//! goes on drawing while the prompt waits. A prompt dismissed ends
//! quietly: the page stays as it was.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const helper = @import("helper.zig");
const client = toolkit.client;

const gpa = std.heap.c_allocator;

/// How a run of pkexec and the helper ended.
pub const Outcome = enum {
    done,
    /// The password prompt was dismissed: nothing is said.
    cancelled,
    /// polkit said no.
    not_authorized,
    /// The file to change is missing.
    missing,
    /// The file is not one the helper changes safely.
    unsafe,
    /// The startup disk is no longer in the list.
    unknown_volume,
    /// aurora-bless failed.
    bless_failed,
    /// The file changed meanwhile.
    changed,
    /// The helper refused its command line.
    refused,
    /// pkexec could not be started.
    no_pkexec,
    failed,

    /// The child's exit status, or null if a signal ended it.
    pub fn of(status: ?u8) Outcome {
        const code = status orelse return .failed;
        return switch (code) {
            // pkexec's own: dismissed, and not authorized.
            126 => .cancelled,
            127 => .not_authorized,
            exec_failed => .no_pkexec,
            else => switch (std.enums.fromInt(helper.Exit, code) orelse return .failed) {
                .done => .done,
                .missing => .missing,
                .unsafe => .unsafe,
                .unknown_volume => .unknown_volume,
                .bless_failed => .bless_failed,
                .changed => .changed,
                .usage, .unknown_service, .root_refused => .refused,
                .failed => .failed,
            },
        };
    }

    /// The sentence that ends a message about it.
    pub fn reason(o: Outcome) []const u8 {
        return switch (o) {
            .not_authorized => "You are not allowed to make this change.",
            .missing => "The file it changes is missing.",
            .unsafe => "The file it changes has been edited in a way it does not recognize, so it was left as it is.",
            .unknown_volume => "That disk is no longer there.",
            .bless_failed => "aurora-bless, which reads and sets it, failed.",
            .changed => "The file was changed meanwhile; try again.",
            .refused => "The administrator's helper refused the request.",
            .no_pkexec => "pkexec, which runs it as administrator, could not be started.",
            else => "Something went wrong.",
        };
    }

    /// The exit status of a child that could not run pkexec.
    pub const exec_failed = 120;
};

/// A child's exit status from waitpid's, or null if a signal ended it.
pub fn exitStatus(status: c_int) ?u8 {
    if (status & 0x7f != 0) return null;
    return @intCast((status >> 8) & 0xff);
}

/// The program that runs the helper as root. Tests point
/// WAYSTEP_CONTROL_CENTRE_PKEXEC at a stand-in.
fn pkexecPath() [*:0]const u8 {
    return c.getenv("WAYSTEP_CONTROL_CENTRE_PKEXEC") orelse "pkexec";
}

/// One run of the helper at a time, and what it printed.
pub const Run = struct {
    disp: *client.Display,
    /// Drawn again when the helper ends.
    win: *client.Surface,
    pid: c.pid_t = 0,
    pidfd: i32 = -1,
    out_fd: i32 = -1,
    out: std.ArrayList(u8) = .empty,
    ctx: *anyopaque = undefined,
    done: *const fn (*anyopaque, Outcome, []const u8) void = undefined,

    pub fn busy(r: *const Run) bool {
        return r.pidfd >= 0;
    }

    /// Runs `pkexec HELPER args...`; `f(ctx, outcome, output)` is called
    /// when it ends, from the event loop. False if a run is going on or
    /// it could not be started, when `f` is not called. `r` must not move.
    pub fn start(r: *Run, args: []const [*:0]const u8, ctx: anytype, comptime f: fn (@TypeOf(ctx), Outcome, []const u8) void) bool {
        if (r.busy() or args.len > 6) return false;
        const Ctx = @TypeOf(ctx);
        r.ctx = @ptrCast(ctx);
        r.done = struct {
            fn call(p: *anyopaque, o: Outcome, out: []const u8) void {
                f(@as(Ctx, @ptrCast(@alignCast(p))), o, out);
            }
        }.call;
        var argv: [9:null]?[*:0]const u8 = @splat(null);
        argv[0] = pkexecPath();
        argv[1] = build_options.helper;
        for (args, 0..) |a, i| argv[2 + i] = a;
        var pipe: [2]c_int = undefined;
        if (c.pipe2(&pipe, c.O_CLOEXEC) != 0) return false;
        const null_fd = c.open("/dev/null", c.O_RDONLY | c.O_CLOEXEC);
        const pid = c.fork();
        if (pid == 0) {
            if (null_fd >= 0) _ = c.dup2(null_fd, 0);
            _ = c.dup2(pipe[1], 1);
            _ = c.execvp(argv[0].?, @ptrCast(&argv));
            c._exit(Outcome.exec_failed);
        }
        if (null_fd >= 0) _ = c.close(null_fd);
        _ = c.close(pipe[1]);
        if (pid < 0) {
            _ = c.close(pipe[0]);
            return false;
        }
        const rc = std.os.linux.pidfd_open(pid, 0);
        if (std.os.linux.errno(rc) != .SUCCESS) {
            // Not to be watched: waited for here instead.
            r.out_fd = pipe[0];
            r.pid = pid;
            r.finish();
            return true;
        }
        r.pid = pid;
        r.pidfd = @intCast(rc);
        r.out_fd = pipe[0];
        _ = c.fcntl(r.out_fd, c.F_SETFL, @as(c_int, c.O_NONBLOCK));
        r.out.clearRetainingCapacity();
        r.disp.watch(r.pidfd, r, onExit);
        r.disp.watch(r.out_fd, r, onOutput);
        return true;
    }

    fn onOutput(ctx: *anyopaque, _: i32) void {
        const r: *Run = @ptrCast(@alignCast(ctx));
        r.drain();
    }

    /// Reads what the helper printed so far; at its end, stops watching.
    fn drain(r: *Run) void {
        if (r.out_fd < 0) return;
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = c.read(r.out_fd, &buf, buf.len);
            if (n > 0) {
                // The list is a few hundred bytes; more is not the helper's.
                if (r.out.items.len < 64 * 1024) r.out.appendSlice(gpa, buf[0..@intCast(n)]) catch {};
                continue;
            }
            if (n < 0 and std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
            if (n < 0 and std.c._errno().* == @backingInt(std.c.E.AGAIN)) return;
            break;
        }
        r.disp.unwatch(r.out_fd);
        _ = c.close(r.out_fd);
        r.out_fd = -1;
    }

    fn onExit(ctx: *anyopaque, _: i32) void {
        const r: *Run = @ptrCast(@alignCast(ctx));
        r.finish();
    }

    fn finish(r: *Run) void {
        var status: c_int = 0;
        _ = c.waitpid(r.pid, &status, 0);
        // The helper has ended: what it printed is all there.
        if (r.out_fd >= 0) _ = c.fcntl(r.out_fd, c.F_SETFL, @as(c_int, 0));
        r.drain();
        if (r.pidfd >= 0) {
            r.disp.unwatch(r.pidfd);
            _ = c.close(r.pidfd);
            r.pidfd = -1;
        }
        r.done(r.ctx, Outcome.of(exitStatus(status)), r.out.items);
        r.win.redraw();
    }
};

test "pkexec's and the helper's exit statuses say what happened" {
    try std.testing.expectEqual(Outcome.done, Outcome.of(0));
    try std.testing.expectEqual(Outcome.cancelled, Outcome.of(126));
    try std.testing.expectEqual(Outcome.not_authorized, Outcome.of(127));
    try std.testing.expectEqual(Outcome.unsafe, Outcome.of(@intFromEnum(helper.Exit.unsafe)));
    try std.testing.expectEqual(Outcome.unknown_volume, Outcome.of(@intFromEnum(helper.Exit.unknown_volume)));
    try std.testing.expectEqual(Outcome.refused, Outcome.of(@intFromEnum(helper.Exit.unknown_service)));
    try std.testing.expectEqual(Outcome.refused, Outcome.of(@intFromEnum(helper.Exit.root_refused)));
    try std.testing.expectEqual(Outcome.no_pkexec, Outcome.of(Outcome.exec_failed));
    try std.testing.expectEqual(Outcome.failed, Outcome.of(1));
    try std.testing.expectEqual(Outcome.failed, Outcome.of(null));
    try std.testing.expectEqual(@as(?u8, 126), exitStatus(126 << 8));
    try std.testing.expectEqual(@as(?u8, null), exitStatus(9));
}
