//! Changing the user's password with passwd, as GNOME's Users panel does:
//! passwd runs on a thread of its own, without a terminal, and its
//! prompts are answered as they come, so PAM checks the current password
//! and the new one's strength (pam_pwquality, pam_passwdqc) as it would
//! at a terminal. When it ends, `wake_fd` is written and `take` returns
//! how it went.

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;

pub const Outcome = union(enum) {
    changed,
    wrong_password,
    /// PAM refused the new password; why, in passwd's words.
    rejected: []const u8,
    failed: []const u8,
};

pub const Change = struct {
    /// Written when passwd ends.
    wake_fd: i32,
    /// passwd is running.
    busy: bool = false,
    current: []u8 = &.{},
    new: []u8 = &.{},
    outcome: Outcome = .changed,
    /// passwd's words that `outcome` points to.
    message: [256]u8 = undefined,
    done: std.atomic.Value(bool) = .init(false),

    /// Starts changing the password from `current` to `new`, copied.
    /// Returns false when a change is running already.
    pub fn start(ch: *Change, current: []const u8, new: []const u8) bool {
        if (ch.busy) return false;
        ch.current = gpa.dupe(u8, current) catch return false;
        ch.new = gpa.dupe(u8, new) catch {
            ch.forget();
            return false;
        };
        ch.busy = true;
        ch.done.store(false, .release);
        const th = std.Thread.spawn(.{}, run, .{ch}) catch {
            ch.forget();
            ch.busy = false;
            return false;
        };
        th.detach();
        return true;
    }

    /// How the change went, once passwd has ended; null while it runs.
    pub fn take(ch: *Change) ?Outcome {
        if (!ch.busy or !ch.done.load(.acquire)) return null;
        ch.busy = false;
        return ch.outcome;
    }

    fn forget(ch: *Change) void {
        for ([_]*[]u8{ &ch.current, &ch.new }) |s| {
            std.crypto.secureZero(u8, s.*);
            gpa.free(s.*);
            s.* = &.{};
        }
    }

    fn run(ch: *Change) void {
        ch.outcome = ch.converse() catch .{ .failed = "Could not run passwd." };
        ch.forget();
        ch.done.store(true, .release);
        const one: u64 = 1;
        _ = c.write(ch.wake_fd, &one, 8);
    }

    fn converse(ch: *Change) !Outcome {
        // A write to passwd after it has quit fails rather than stopping
        // the program; passwd itself gets the usual signals.
        var pipe_sig: c.sigset_t = undefined;
        _ = c.sigemptyset(&pipe_sig);
        _ = c.sigaddset(&pipe_sig, c.SIGPIPE);
        _ = c.pthread_sigmask(c.SIG_BLOCK, &pipe_sig, null);

        var in: [2]c_int = undefined;
        var out: [2]c_int = undefined;
        if (c.pipe2(&in, c.O_CLOEXEC) != 0) return error.Pipe;
        if (c.pipe2(&out, c.O_CLOEXEC) != 0) {
            _ = c.close(in[0]);
            _ = c.close(in[1]);
            return error.Pipe;
        }
        defer _ = c.close(in[1]);
        defer _ = c.close(out[0]);

        var fa: c.posix_spawn_file_actions_t = undefined;
        _ = c.posix_spawn_file_actions_init(&fa);
        defer _ = c.posix_spawn_file_actions_destroy(&fa);
        _ = c.posix_spawn_file_actions_adddup2(&fa, in[0], 0);
        _ = c.posix_spawn_file_actions_adddup2(&fa, out[1], 1);
        _ = c.posix_spawn_file_actions_adddup2(&fa, out[1], 2);
        var attr: c.posix_spawnattr_t = undefined;
        _ = c.posix_spawnattr_init(&attr);
        defer _ = c.posix_spawnattr_destroy(&attr);
        // No terminal, so PAM asks on the pipes; English, so its prompts
        // can be told apart.
        var no_sigs: c.sigset_t = undefined;
        _ = c.sigemptyset(&no_sigs);
        _ = c.posix_spawnattr_setsigmask(&attr, &no_sigs);
        _ = c.posix_spawnattr_setflags(&attr, c.POSIX_SPAWN_SETSID | c.POSIX_SPAWN_SETSIGMASK);
        var path_buf: [1024]u8 = undefined;
        const path_env = std.fmt.bufPrintSentinel(&path_buf, "PATH={s}", .{if (c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin"}, 0) catch "PATH=/usr/bin:/bin";
        const argv = [_:null]?[*:0]const u8{"passwd"};
        const envp = [_:null]?[*:0]const u8{ "LC_ALL=C", path_env.ptr };
        var pid: c.pid_t = 0;
        const spawned = c.posix_spawnp(&pid, "passwd", &fa, &attr, @ptrCast(@constCast(&argv)), @ptrCast(@constCast(&envp)));
        _ = c.close(in[0]);
        _ = c.close(out[1]);
        if (spawned != 0) return .{ .failed = "passwd is not installed." };

        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        // Where the output since passwd was last answered starts.
        var mark: usize = 0;
        var conv: Conversation = .{};
        var quiet_ms: u32 = 0;
        var outcome: ?Outcome = null;
        while (outcome == null) {
            var pfd: c.struct_pollfd = .{ .fd = out[0], .events = c.POLLIN, .revents = 0 };
            const n = c.poll(&pfd, 1, 200);
            if (n > 0) {
                var buf: [1024]u8 = undefined;
                const got = c.read(out[0], &buf, buf.len);
                if (got <= 0) break;
                try text.appendSlice(gpa, buf[0..@intCast(got)]);
                quiet_ms = 0;
                if (text.items.len > 64 * 1024) outcome = .{ .failed = "passwd did not stop talking." };
                continue;
            }
            if (n < 0) continue;
            // Quiet: perhaps waiting for an answer.
            quiet_ms += 200;
            if (quiet_ms > 60_000) {
                outcome = .{ .failed = "passwd stopped answering." };
                break;
            }
            switch (conv.next(text.items[mark..])) {
                .wait => {},
                .current, .new => {
                    const answer = if (conv.last == .current) ch.current else ch.new;
                    if (!writeLine(in[1], answer)) break;
                    mark = text.items.len;
                    quiet_ms = 0;
                },
                .wrong => outcome = .wrong_password,
                .rejected => |why| outcome = .{ .rejected = ch.keep(why) },
            }
        }
        if (outcome != null) _ = c.kill(pid, c.SIGTERM);
        var status: c_int = 0;
        while (c.waitpid(pid, &status, 0) < 0 and std.c._errno().* == @backingInt(std.c.E.INTR)) {}
        if (outcome) |o| return o;
        if (c.WIFEXITED(status) and c.WEXITSTATUS(status) == 0) return .changed;
        if (conv.current_given and conv.new_given == 0) return .wrong_password;
        return .{ .failed = ch.keep(lastWords(text.items) orelse "passwd could not change the password.") };
    }

    /// `s` in `message`, which outlives passwd's output.
    fn keep(ch: *Change, s: []const u8) []const u8 {
        const n = @min(s.len, ch.message.len);
        @memcpy(ch.message[0..n], s[0..n]);
        return ch.message[0..n];
    }
};

fn writeLine(fd: c_int, s: []const u8) bool {
    var line: [520]u8 = undefined;
    if (s.len + 1 > line.len) return false;
    @memcpy(line[0..s.len], s);
    line[s.len] = '\n';
    defer std.crypto.secureZero(u8, &line);
    var off: usize = 0;
    while (off < s.len + 1) {
        const n = c.write(fd, line[off..].ptr, s.len + 1 - off);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

/// What passwd is asked, from its prompts: the current password, then
/// the new one and again to confirm it. A prompt for the new password
/// again means PAM refused it; one for the current password again, that
/// it was wrong.
const Conversation = struct {
    current_given: bool = false,
    new_given: u8 = 0,
    /// The first prompt for the new password, as it asked it.
    first_new: [128]u8 = undefined,
    first_new_len: usize = 0,
    last: enum { current, new } = .current,

    const Step = union(enum) { wait, current, new, wrong, rejected: []const u8 };

    /// What to do with the output since passwd was last answered, now
    /// that it is quiet. A slice in `rejected` points into `tail`.
    fn next(cv: *Conversation, tail: []const u8) Step {
        const nl = std.mem.lastIndexOfScalar(u8, tail, '\n');
        const prompt = std.mem.trimEnd(u8, tail[if (nl) |i| i + 1 else 0..], " \t\r");
        if (prompt.len == 0 or prompt[prompt.len - 1] != ':') return .wait;
        const before = tail[0 .. nl orelse 0];
        if (std.ascii.findIgnoreCase(prompt, "current") != null) {
            if (cv.current_given) return .wrong;
            cv.current_given = true;
            cv.last = .current;
            return .current;
        }
        const repeated = cv.new_given > 0 and std.mem.eql(u8, prompt, cv.first_new[0..cv.first_new_len]);
        if (repeated or cv.new_given >= 2) return .{ .rejected = reason(before) };
        if (cv.new_given == 0) {
            cv.first_new_len = @min(prompt.len, cv.first_new.len);
            @memcpy(cv.first_new[0..cv.first_new_len], prompt[0..cv.first_new_len]);
        }
        cv.new_given += 1;
        cv.last = .new;
        return .new;
    }
};

/// The first thing passwd said before asking again, such as "Weak
/// password: too short."
fn reason(text: []const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[line.len - 1] == ':' or std.mem.eql(u8, line, "Try again.")) continue;
        return line;
    }
    return "The new password was not accepted.";
}

/// The last thing passwd said that explains a failure, without its
/// name.
fn lastWords(text: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t");
        if (std.mem.startsWith(u8, line, "passwd: ")) line = line["passwd: ".len..];
        if (line.len == 0 or line[line.len - 1] == ':') continue;
        if (std.mem.startsWith(u8, line, "Changing password for") or std.mem.eql(u8, line, "password unchanged")) continue;
        found = line;
    }
    return found;
}

test "passwd's prompts are answered in turn, and a refused password is reported" {
    const t = std.testing;
    // pam_unix with pam_passwdqc, refusing the first new password.
    var cv: Conversation = .{};
    try t.expectEqual(.wait, std.meta.activeTag(cv.next("Changing password for me.\n")));
    try t.expectEqual(.current, std.meta.activeTag(cv.next("Current password: ")));
    try t.expectEqual(.new, std.meta.activeTag(cv.next("\nYou can now choose the new password.\n\nA valid password should be a mix.\n\nEnter new password: ")));
    const refused = cv.next("Weak password: too short.\nTry again.\n\nEnter new password: ");
    try t.expectEqualStrings("Weak password: too short.", refused.rejected);

    // pam_pwquality: accepted, then confirmed.
    cv = .{};
    try t.expectEqual(.current, std.meta.activeTag(cv.next("Current password: ")));
    try t.expectEqual(.new, std.meta.activeTag(cv.next("New password: ")));
    try t.expectEqual(.new, std.meta.activeTag(cv.next("Retype new password: ")));
    // pam_pwquality refusing after the confirmation.
    try t.expectEqualStrings("BAD PASSWORD: it is based on a dictionary word", cv.next("BAD PASSWORD: it is based on a dictionary word\nNew password: ").rejected);

    // Asked for the current password twice: it was wrong.
    cv = .{};
    _ = cv.next("(current) UNIX password: ");
    try t.expectEqual(.wrong, std.meta.activeTag(cv.next("Authentication failure\n(current) UNIX password: ")));
}

test "passwd's failure is told in its last words" {
    const t = std.testing;
    try t.expectEqualStrings("Authentication token manipulation error", lastWords("passwd: Authentication token manipulation error\npasswd: password unchanged\nChanging password for me.\n").?);
    try t.expectEqual(@as(?[]const u8, null), lastWords("Current password: "));
}
