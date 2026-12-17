//! waystep-control-centre-helper: the two changes the control centre
//! makes as root, run with pkexec, which asks polkit and so the session's
//! agent for an administrator's password. It does nothing else, uses no
//! toolkit and no libc, and trusts nothing it is given:
//!
//!     waystep-control-centre-helper bless list
//!     waystep-control-centre-helper bless set NAME [next]
//!     waystep-control-centre-helper bless clear-next
//!     waystep-control-centre-helper touchid SERVICE on|off
//!     waystep-control-centre-helper touchid after-boot yes|no
//!
//! `bless` runs /usr/bin/aurora-bless, which reads and sets the Mac's
//! startup disk in its NVRAM; reading it needs root too. `list` prints a
//! line for each startup disk: '*' if the computer starts up from it, '>'
//! if it does at the next restart (each else a space), a space and its
//! name. `set` takes only a name the list has, once.
//!
//! `touchid` turns Touch ID on or off for one of three PAM services,
//! sudo, polkit-1 and waystep-lock-fingerprint, by the one line that runs
//! pam_fprintd, and sets whether /etc/aurora/touchid.conf requires the
//! password after a restart. A file is replaced atomically, with its mode
//! and owner, and nothing in it changes but that line; one that is
//! missing, or that it cannot read with certainty, is left alone.
//!
//! `--root DIR` first runs it on a copy of the system under DIR, for
//! tests; it is refused when running as root, as under pkexec.
//! Its exit status is one of `Exit`.

const std = @import("std");
const linux = std.os.linux;

/// The helper's exit statuses, which the control centre turns into
/// messages. pkexec itself exits 126 when the user dismisses its prompt
/// and 127 when not authorized, so these stay below them.
pub const Exit = enum(u8) {
    done = 0,
    /// Not one of the commands, or an argument malformed.
    usage = 2,
    /// A PAM service other than the three.
    unknown_service = 3,
    /// The file to change is missing.
    missing = 4,
    /// The file is not one it can change with certainty.
    unsafe = 5,
    /// The startup disk named is not in aurora-bless's list, or is in it
    /// twice.
    unknown_volume = 6,
    /// aurora-bless is missing, failed, or said what it was not asked.
    bless_failed = 7,
    /// Reading or replacing the file failed.
    failed = 8,
    /// --root while running as root.
    root_refused = 9,
    /// The file changed while it was being changed.
    changed = 10,
};

/// The PAM services Touch ID can be turned on and off for.
pub const Service = enum {
    sudo,
    @"polkit-1",
    @"waystep-lock-fingerprint",

    /// The line that runs pam_fprintd, as Aurora writes it. sudo's and
    /// polkit's take a finger or else fall through to the password, as
    /// /usr/libexec/aurora/touchid-pam adds it. waystep-lock's service
    /// runs only pam_fprintd, beside the password check, and keeps the
    /// line waystep-lock installs: as `required`, pam_fprintd's own
    /// "no reader or print for now" is what the lock sees, and it waits
    /// and asks again.
    pub fn line(s: Service) []const u8 {
        return switch (s) {
            .sudo, .@"polkit-1" => "-auth      sufficient   pam_fprintd.so",
            .@"waystep-lock-fingerprint" => "-auth required pam_fprintd.so",
        };
    }
};

pub const bless_path = "/usr/bin/aurora-bless";
pub const touchid_conf = "/etc/aurora/touchid.conf";
const conf_key = "require_password_after_boot";

pub const Command = union(enum) {
    bless_list,
    bless_set: struct { name: []const u8, next: bool },
    bless_clear_next,
    touchid: struct { service: Service, on: bool },
    after_boot: bool,
};

pub const Parsed = struct {
    /// --root's directory, or "".
    root: []const u8 = "",
    cmd: Command,
};

pub const ParseResult = union(enum) { ok: Parsed, refused: Exit };

fn ok(root: []const u8, cmd: Command) ParseResult {
    return .{ .ok = .{ .root = root, .cmd = cmd } };
}

/// Reads the command line after the program's name, or the status to
/// exit with if it is not a command to carry out.
pub fn parse(all: []const []const u8) ParseResult {
    var args = all;
    var root: []const u8 = "";
    if (args.len >= 1 and std.mem.eql(u8, args[0], "--root")) {
        if (args.len < 2) return .{ .refused = .usage };
        root = args[1];
        if (root.len < 2 or root[0] != '/' or root.len > 1024) return .{ .refused = .usage };
        args = args[2..];
    }
    if (args.len < 2) return .{ .refused = .usage };
    if (std.mem.eql(u8, args[0], "bless")) {
        const sub = args[1];
        if (std.mem.eql(u8, sub, "list") and args.len == 2) return ok(root, .bless_list);
        if (std.mem.eql(u8, sub, "clear-next") and args.len == 2) return ok(root, .bless_clear_next);
        if (std.mem.eql(u8, sub, "set") and (args.len == 3 or args.len == 4)) {
            if (!volumeName(args[2])) return .{ .refused = .usage };
            if (args.len == 4 and !std.mem.eql(u8, args[3], "next")) return .{ .refused = .usage };
            return ok(root, .{ .bless_set = .{ .name = args[2], .next = args.len == 4 } });
        }
        return .{ .refused = .usage };
    }
    if (std.mem.eql(u8, args[0], "touchid")) {
        if (args.len != 3) return .{ .refused = .usage };
        const value = args[2];
        if (std.mem.eql(u8, args[1], "after-boot")) {
            if (std.mem.eql(u8, value, "yes")) return ok(root, .{ .after_boot = true });
            if (std.mem.eql(u8, value, "no")) return ok(root, .{ .after_boot = false });
            return .{ .refused = .usage };
        }
        const service = std.meta.stringToEnum(Service, args[1]) orelse return .{ .refused = .unknown_service };
        if (std.mem.eql(u8, value, "on")) return ok(root, .{ .touchid = .{ .service = service, .on = true } });
        if (std.mem.eql(u8, value, "off")) return ok(root, .{ .touchid = .{ .service = service, .on = false } });
        return .{ .refused = .usage };
    }
    return .{ .refused = .usage };
}

/// A name aurora-bless could print on one line: not empty, not too long,
/// no control characters, and not starting with '-' or a space.
fn volumeName(s: []const u8) bool {
    if (s.len == 0 or s.len > 255 or s[0] == '-' or s[0] == ' ') return false;
    for (s) |ch| if (ch < 0x20 or ch == 0x7f) return false;
    return true;
}

// ---- the text of the files ----

/// The largest file it changes: PAM services and touchid.conf are a few
/// hundred bytes.
pub const max_file = 64 * 1024;

pub const Edit = union(enum) {
    /// Already as asked: nothing is written.
    same,
    changed: []const u8,
    /// Not a file it can change with certainty.
    unsafe,
};

/// Builds the edited text in `out`.
const Out = struct {
    buf: []u8,
    n: usize = 0,

    fn add(o: *Out, s: []const u8) bool {
        if (o.n + s.len > o.buf.len) return false;
        @memcpy(o.buf[o.n..][0..s.len], s);
        o.n += s.len;
        return true;
    }

    fn done(o: *Out) Edit {
        return .{ .changed = o.buf[0..o.n] };
    }
};

/// A PAM service's text with its pam_fprintd line on or off.
///
/// On: a line already running pam_fprintd leaves it as it is; else the
/// line commented out by turning it off is uncommented; else `line` goes
/// in front of the first auth line. Off: the line running pam_fprintd is
/// commented out with a '#' in front, so turning it on again restores the
/// file as it was.
///
/// It refuses text with NUL bytes, carriage returns, a line continued
/// with '\', an @include (whose auth lines it cannot see), pam_fprintd
/// on a line that is not an auth line, or on more than one line.
pub fn setFingerprint(text: []const u8, line: []const u8, on: bool, out: []u8) Edit {
    if (std.mem.indexOfAny(u8, text, "\x00\r") != null) return .unsafe;
    // Offsets of the lines found.
    var first_auth: ?usize = null;
    var active: ?usize = null;
    var actives: usize = 0;
    var commented: ?usize = null;
    var it = Lines.init(text);
    while (it.next()) |l| {
        if (std.mem.endsWith(u8, std.mem.trimEnd(u8, l.text, " \t"), "\\")) return .unsafe;
        const body = l.text[0 .. std.mem.indexOfScalar(u8, l.text, '#') orelse l.text.len];
        var tokens = std.mem.tokenizeAny(u8, body, " \t");
        const first = tokens.next() orelse {
            // A comment: the line turning it off left, before any auth line.
            if (first_auth == null and l.text.len == line.len + 1 and l.text[0] == '#' and std.mem.eql(u8, l.text[1..], line))
                commented = l.start;
            continue;
        };
        if (first[0] == '@') return .unsafe;
        const auth = std.ascii.eqlIgnoreCase(first, "auth") or std.ascii.eqlIgnoreCase(first, "-auth");
        if (std.mem.indexOf(u8, body, "pam_fprintd") != null) {
            if (!auth) return .unsafe;
            actives += 1;
            active = l.start;
        }
        if (auth and first_auth == null) first_auth = l.start;
    }
    if (actives > 1) return .unsafe;
    var o: Out = .{ .buf = out };
    if (!on) {
        const at = active orelse return .same;
        if (!(o.add(text[0..at]) and o.add("#") and o.add(text[at..]))) return .unsafe;
        return o.done();
    }
    if (active != null) return .same;
    if (commented) |at| {
        if (!(o.add(text[0..at]) and o.add(text[at + 1 ..]))) return .unsafe;
        return o.done();
    }
    const at = first_auth orelse return .unsafe;
    if (!(o.add(text[0..at]) and o.add(line) and o.add("\n") and o.add(text[at..]))) return .unsafe;
    return o.done();
}

/// touchid.conf's text with require_password_after_boot set to `yes` or
/// no. A line setting it has its value replaced; without one, "no"
/// replaces the commented-out example line, as the file asks, or is added
/// at the end, and "yes", the default, changes nothing. It refuses NUL
/// bytes, a line that is neither a comment nor `key = value`, and the
/// setting set twice or followed by a '#'.
pub fn setAfterBoot(text: []const u8, yes: bool, out: []u8) Edit {
    if (std.mem.indexOfScalar(u8, text, 0) != null) return .unsafe;
    const value: []const u8 = if (yes) "yes" else "no";
    var setting: ?Lines.Line = null;
    var example: ?Lines.Line = null;
    var it = Lines.init(text);
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l.text, " \t\r");
        if (t.len == 0) continue;
        if (t[0] == '#') {
            const rest = std.mem.trimStart(u8, t[1..], " \t");
            if (std.mem.startsWith(u8, rest, conf_key) and std.mem.trimStart(u8, rest[conf_key.len..], " \t").len > 0 and
                std.mem.trimStart(u8, rest[conf_key.len..], " \t")[0] == '=') example = l;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, t, '=') orelse return .unsafe;
        if (!std.mem.eql(u8, std.mem.trim(u8, t[0..eq], " \t"), conf_key)) continue;
        // Whether '#' after the value starts a comment is aurora's to say.
        if (setting != null or std.mem.indexOfScalar(u8, t, '#') != null) return .unsafe;
        setting = l;
    }
    var o: Out = .{ .buf = out };
    if (setting) |l| {
        // The value: after '=' and its spaces, up to trailing spaces.
        const eq = std.mem.indexOfScalar(u8, l.text, '=').?;
        var v0 = eq + 1;
        while (v0 < l.text.len and (l.text[v0] == ' ' or l.text[v0] == '\t')) v0 += 1;
        const v1 = std.mem.trimEnd(u8, l.text, " \t\r").len;
        if (v0 <= v1 and std.mem.eql(u8, l.text[v0..v1], value)) return .same;
        const a = l.start + v0;
        const b = l.start + @max(v0, v1);
        if (!(o.add(text[0..a]) and o.add(value) and o.add(text[b..]))) return .unsafe;
        return o.done();
    }
    if (yes) return .same;
    if (example) |l| {
        if (!(o.add(text[0..l.start]) and o.add(conf_key ++ " = ") and o.add(value) and o.add(text[l.start + l.text.len ..]))) return .unsafe;
        return o.done();
    }
    if (!o.add(text)) return .unsafe;
    if (text.len > 0 and text[text.len - 1] != '\n' and !o.add("\n")) return .unsafe;
    if (!(o.add(conf_key ++ " = ") and o.add(value) and o.add("\n"))) return .unsafe;
    return o.done();
}

/// The lines of a text, with where each starts, without their '\n'.
const Lines = struct {
    text: []const u8,
    pos: usize = 0,

    const Line = struct { start: usize, text: []const u8 };

    fn init(text: []const u8) Lines {
        return .{ .text = text };
    }

    fn next(it: *Lines) ?Line {
        if (it.pos >= it.text.len) return null;
        const start = it.pos;
        const end = std.mem.indexOfScalarPos(u8, it.text, start, '\n') orelse it.text.len;
        it.pos = end + 1;
        return .{ .start = start, .text = it.text[start..end] };
    }
};

// ---- aurora-bless's output ----

pub const max_volumes = 32;

pub const Volume = struct { name: []const u8, marked: bool };

/// The volumes in `aurora-bless --list-volumes`' output: a line for each,
/// "*1) Name" for the one marked and " 2) Name" for the others, numbered
/// from 1 in order. Null when any line is not one of these.
pub fn parseVolumes(text: []const u8, out: *[max_volumes]Volume) ?[]Volume {
    var n: usize = 0;
    var it = Lines.init(text);
    while (it.next()) |l| {
        const s = l.text;
        if (s.len < 4 or (s[0] != '*' and s[0] != ' ')) return null;
        const close = std.mem.indexOf(u8, s, ") ") orelse return null;
        const num = std.fmt.parseInt(usize, s[1..close], 10) catch return null;
        if (num != n + 1 or n == max_volumes) return null;
        for (s[1..close]) |d| if (d < '0' or d > '9') return null;
        const name = s[close + 2 ..];
        if (name.len == 0) return null;
        out[n] = .{ .name = name, .marked = s[0] == '*' };
        n += 1;
    }
    return out[0..n];
}

/// Where `name` is in `vols`: the one volume with exactly that name, and
/// no other with the same name in another case, as aurora-bless matches
/// names; else null.
pub fn findVolume(vols: []const Volume, name: []const u8) ?usize {
    var found: ?usize = null;
    for (vols, 0..) |v, i| {
        if (!std.ascii.eqlIgnoreCase(v.name, name)) continue;
        if (found != null or !std.mem.eql(u8, v.name, name)) return null;
        found = i;
    }
    return found;
}

// ---- carrying it out ----

/// Paths under --root's directory, or as they are.
const Paths = struct {
    root: []const u8,
    buf: [2048]u8 = undefined,

    fn get(p: *Paths, path: []const u8) ?[:0]const u8 {
        return std.fmt.bufPrintSentinel(&p.buf, "{s}{s}", .{ p.root, path }, 0) catch null;
    }
};

fn say(msg: []const u8) void {
    _ = linux.write(2, "waystep-control-centre-helper: ".ptr, 31);
    _ = linux.write(2, msg.ptr, msg.len);
    _ = linux.write(2, "\n", 1);
}

fn carryOut(p: Parsed) Exit {
    var paths: Paths = .{ .root = p.root };
    switch (p.cmd) {
        .touchid => |t| {
            var pb: [64]u8 = undefined;
            const pam = std.fmt.bufPrint(&pb, "/etc/pam.d/{t}", .{t.service}) catch return .failed;
            const path = paths.get(pam) orelse return .usage;
            return editFile(path, .{ .fingerprint = .{ .line = t.service.line(), .on = t.on } });
        },
        .after_boot => |yes| {
            const path = paths.get(touchid_conf) orelse return .usage;
            return editFile(path, .{ .after_boot = yes });
        },
        .bless_list => return blessList(&paths),
        .bless_set => |s| return blessSet(&paths, s.name, s.next),
        .bless_clear_next => {
            const r = bless(&paths, &.{ "-y", "--clear-next" }) orelse return .bless_failed;
            return if (r.status == 0) .done else .bless_failed;
        },
    }
}

const Change = union(enum) {
    fingerprint: struct { line: []const u8, on: bool },
    after_boot: bool,
};

/// Reads a regular file of at most `max_file` bytes, not through a
/// symbolic link.
fn readFile(path: [:0]const u8, buf: *[max_file + 1]u8, st: ?*linux.Statx) union(enum) { ok: []const u8, err: Exit } {
    const rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .NOENT => return .{ .err = .missing },
        .LOOP => return .{ .err = .unsafe },
        else => return .{ .err = .failed },
    }
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var sx: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .UID = true, .GID = true, .SIZE = true, .INO = true }, &sx)) != .SUCCESS) return .{ .err = .failed };
    if (sx.mode & linux.S.IFMT != linux.S.IFREG) return .{ .err = .unsafe };
    if (st) |s| s.* = sx;
    var n: usize = 0;
    while (n < buf.len) {
        const got = linux.read(fd, buf[n..].ptr, buf.len - n);
        if (linux.errno(got) == .INTR) continue;
        if (linux.errno(got) != .SUCCESS) return .{ .err = .failed };
        if (got == 0) break;
        n += got;
    }
    if (n > max_file) return .{ .err = .unsafe };
    return .{ .ok = buf[0..n] };
}

/// Changes the file at `path` as `change` says: written to a new file
/// beside it with the old one's owner and mode, synced, and renamed over
/// it, so the file is always either the old one or the new one.
fn editFile(path: [:0]const u8, change: Change) Exit {
    var old_buf: [max_file + 1]u8 = undefined;
    var st: linux.Statx = undefined;
    const old = switch (readFile(path, &old_buf, &st)) {
        .ok => |t| t,
        .err => |e| return e,
    };
    var new_buf: [max_file + 256]u8 = undefined;
    const edit = switch (change) {
        .fingerprint => |f| setFingerprint(old, f.line, f.on, &new_buf),
        .after_boot => |yes| setAfterBoot(old, yes, &new_buf),
    };
    const new = switch (edit) {
        .same => return .done,
        .unsafe => {
            say("the file is not one this can change safely; it is left as it is");
            return .unsafe;
        },
        .changed => |t| t,
    };

    // The new file, beside the old one.
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return .usage;
    var rnd: [6]u8 = undefined;
    if (linux.errno(linux.getrandom(&rnd, rnd.len, 0)) != .SUCCESS) return .failed;
    var tmp_buf: [2100]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}/.{s}.wcc-{x}", .{ path[0..slash], path[slash + 1 ..], rnd }, 0) catch return .failed;
    const rc = linux.openat(linux.AT.FDCWD, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return .failed;
    const fd: linux.fd_t = @intCast(rc);
    const written = writeAll(fd, new) and
        linux.errno(linux.fchown(fd, st.uid, st.gid)) == .SUCCESS and
        linux.errno(linux.fchmod(fd, st.mode & 0o7777)) == .SUCCESS and
        linux.errno(linux.fsync(fd)) == .SUCCESS;
    _ = linux.close(fd);
    if (!written) {
        _ = linux.unlinkat(linux.AT.FDCWD, tmp, 0);
        return .failed;
    }
    // Not if someone else changed it meanwhile.
    var again_buf: [max_file + 1]u8 = undefined;
    var st2: linux.Statx = undefined;
    const same = switch (readFile(path, &again_buf, &st2)) {
        .ok => |t| std.mem.eql(u8, t, old) and st2.ino == st.ino,
        .err => false,
    };
    if (!same) {
        _ = linux.unlinkat(linux.AT.FDCWD, tmp, 0);
        return .changed;
    }
    if (linux.errno(linux.renameat(linux.AT.FDCWD, tmp, linux.AT.FDCWD, path)) != .SUCCESS) {
        _ = linux.unlinkat(linux.AT.FDCWD, tmp, 0);
        return .failed;
    }
    // The rename itself, kept.
    var dir_buf: [2048]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{if (slash == 0) "/" else path[0..slash]}, 0) catch return .done;
    const dfd = linux.openat(linux.AT.FDCWD, dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dfd) == .SUCCESS) {
        _ = linux.fsync(@intCast(dfd));
        _ = linux.close(@intCast(dfd));
    }
    return .done;
}

fn writeAll(fd: linux.fd_t, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(fd, data[off..].ptr, data.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => off += rc,
            .INTR => {},
            else => return false,
        }
    }
    return true;
}

/// aurora-bless's exit status and what it printed.
const Ran = struct {
    status: u8,
    out: []const u8,
};

var bless_out: [16 * 1024]u8 = undefined;

/// Runs aurora-bless with `args`, by its absolute path, with a plain
/// environment, nothing to read and its output kept. Null if it could
/// not be run, was killed, or printed too much.
fn bless(paths: *Paths, args: []const []const u8) ?Ran {
    const prog = paths.get(bless_path) orelse return null;
    var argv_z: [8][300:0]u8 = undefined;
    var argv: [10:null]?[*:0]const u8 = @splat(null);
    argv[0] = prog.ptr;
    if (args.len > argv_z.len) return null;
    for (args, 0..) |a, i| {
        const z = std.fmt.bufPrintSentinel(&argv_z[i], "{s}", .{a}, 0) catch return null;
        argv[i + 1] = z.ptr;
    }
    const envp = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C" };
    var pipe: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        _ = linux.close(pipe[0]);
        _ = linux.close(pipe[1]);
        return null;
    }
    if (pid_rc == 0) {
        const null_fd = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDONLY }, 0);
        if (linux.errno(null_fd) == .SUCCESS) _ = linux.dup2(@intCast(null_fd), 0);
        _ = linux.dup2(pipe[1], 1);
        _ = linux.execve(prog.ptr, &argv, &envp);
        linux.exit_group(127);
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    _ = linux.close(pipe[1]);
    var n: usize = 0;
    var too_much = false;
    while (true) {
        var scratch: [512]u8 = undefined;
        const dest: []u8 = if (n < bless_out.len) bless_out[n..] else &scratch;
        const got = linux.read(pipe[0], dest.ptr, dest.len);
        if (linux.errno(got) == .INTR) continue;
        if (linux.errno(got) != .SUCCESS or got == 0) break;
        if (n < bless_out.len) n += got else too_much = true;
    }
    _ = linux.close(pipe[0]);
    var status: i32 = 0;
    while (true) {
        const rc = linux.wait4(pid, &status, 0, null);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return null;
        break;
    }
    const st: u32 = @bitCast(status);
    if (!linux.W.IFEXITED(st) or too_much) return null;
    return .{ .status = linux.W.EXITSTATUS(st), .out = bless_out[0..n] };
}

/// The startup disks, marked as the computer starts up from them now
/// (`next` false) or at the next restart.
fn volumes(paths: *Paths, next: bool, out: *[max_volumes]Volume, names: *[16 * 1024]u8) ?[]Volume {
    const r = bless(paths, if (next) &.{ "--list-volumes", "--next" } else &.{"--list-volumes"}) orelse return null;
    if (r.status != 0) return null;
    // Kept apart from the next run's output.
    @memcpy(names[0..r.out.len], r.out);
    return parseVolumes(names[0..r.out.len], out);
}

fn blessList(paths: *Paths) Exit {
    var a: [max_volumes]Volume = undefined;
    var b: [max_volumes]Volume = undefined;
    var ta: [16 * 1024]u8 = undefined;
    var tb: [16 * 1024]u8 = undefined;
    const now = volumes(paths, false, &a, &ta) orelse return .bless_failed;
    const next = volumes(paths, true, &b, &tb) orelse return .bless_failed;
    if (now.len != next.len) return .bless_failed;
    for (now, next) |x, y| {
        if (!std.mem.eql(u8, x.name, y.name)) return .bless_failed;
        const head = [3]u8{ if (x.marked) '*' else ' ', if (y.marked) '>' else ' ', ' ' };
        if (!(writeAll(1, &head) and writeAll(1, x.name) and writeAll(1, "\n"))) return .failed;
    }
    return .done;
}

fn blessSet(paths: *Paths, name: []const u8, next: bool) Exit {
    var vols: [max_volumes]Volume = undefined;
    var text: [16 * 1024]u8 = undefined;
    const list = volumes(paths, false, &vols, &text) orelse return .bless_failed;
    _ = findVolume(list, name) orelse {
        say("no startup disk has that name");
        return .unknown_volume;
    };
    var arg_buf: [300]u8 = undefined;
    const set = std.fmt.bufPrint(&arg_buf, "--set-boot={s}", .{name}) catch return .usage;
    const r = (if (next) bless(paths, &.{ "-y", "--next", set }) else bless(paths, &.{ "-y", set })) orelse return .bless_failed;
    if (r.status != 0) return .bless_failed;
    // It says which it starts up from now.
    const got = bless(paths, if (next) &.{ "--get-boot", "--next" } else &.{"--get-boot"}) orelse return .bless_failed;
    if (got.status != 0 or !std.mem.eql(u8, std.mem.trimEnd(u8, got.out, "\n"), name)) return .bless_failed;
    return .done;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var args: [8][]const u8 = undefined;
    var n: usize = 0;
    var it = init.args.iterate();
    _ = it.skip();
    while (it.next()) |a| {
        if (n == args.len) return @intFromEnum(Exit.usage);
        args[n] = a;
        n += 1;
    }
    const p = switch (parse(args[0..n])) {
        .refused => |e| return @intFromEnum(e),
        .ok => |p| p,
    };
    // Run as root, it changes only the real system.
    if (p.root.len > 0 and (linux.getuid() == 0 or linux.geteuid() == 0)) return @intFromEnum(Exit.root_refused);
    return @intFromEnum(carryOut(p));
}

const testing = std.testing;

test "the helper takes its commands" {
    try testing.expect(parse(&.{ "bless", "list" }).ok.cmd == .bless_list);
    try testing.expect(parse(&.{ "bless", "clear-next" }).ok.cmd == .bless_clear_next);
    const s = parse(&.{ "bless", "set", "Macintosh HD" }).ok.cmd.bless_set;
    try testing.expectEqualStrings("Macintosh HD", s.name);
    try testing.expect(!s.next);
    try testing.expect(parse(&.{ "bless", "set", "Gentoo", "next" }).ok.cmd.bless_set.next);
    const t = parse(&.{ "touchid", "polkit-1", "off" }).ok.cmd.touchid;
    try testing.expectEqual(Service.@"polkit-1", t.service);
    try testing.expect(!t.on);
    try testing.expect(parse(&.{ "touchid", "waystep-lock-fingerprint", "on" }).ok.cmd.touchid.on);
    try testing.expect(!parse(&.{ "touchid", "after-boot", "no" }).ok.cmd.after_boot);
    const r = parse(&.{ "--root", "/tmp/x", "touchid", "sudo", "on" }).ok;
    try testing.expectEqualStrings("/tmp/x", r.root);
    try testing.expectEqualStrings("", parse(&.{ "touchid", "sudo", "on" }).ok.root);
}

test "the helper refuses anything else" {
    const cases = [_]struct { []const []const u8, Exit }{
        .{ &.{}, .usage },
        .{ &.{"bless"}, .usage },
        .{ &.{ "bless", "list", "x" }, .usage },
        .{ &.{ "bless", "set" }, .usage },
        .{ &.{ "bless", "set", "" }, .usage },
        .{ &.{ "bless", "set", "--next" }, .usage },
        .{ &.{ "bless", "set", "A\nB" }, .usage },
        .{ &.{ "bless", "set", "A", "later" }, .usage },
        .{ &.{ "bless", "set", "A", "next", "x" }, .usage },
        .{ &.{ "bless", "clear-next", "x" }, .usage },
        .{ &.{ "bless", "reboot" }, .usage },
        .{ &.{ "touchid", "sudo" }, .usage },
        .{ &.{ "touchid", "sudo", "yes" }, .usage },
        .{ &.{ "touchid", "sudo", "on", "x" }, .usage },
        .{ &.{ "touchid", "login", "on" }, .unknown_service },
        .{ &.{ "touchid", "../shadow", "on" }, .unknown_service },
        .{ &.{ "touchid", "system-auth", "off" }, .unknown_service },
        .{ &.{ "touchid", "after-boot", "on" }, .usage },
        .{ &.{ "touchid", "after-boot", "maybe" }, .usage },
        .{ &.{ "--root", "relative", "bless", "list" }, .usage },
        .{ &.{ "--root", "/" , "bless", "list" }, .usage },
        .{ &.{"--root"}, .usage },
        .{ &.{ "bless", "list", "--root", "/tmp/x" }, .usage },
        .{ &.{ "rm", "-rf" }, .usage },
    };
    for (cases) |t| try testing.expectEqual(t[1], parse(t[0]).refused);
}

// Aurora's files as they are installed.
const sudo_pam = "# File autogenerated by pamd_mimic in pam eclass\n\n\n" ++
    "# Touch ID (aurora-sep): a fingerprint, or else the password.\n" ++
    "-auth      sufficient   pam_fprintd.so\n" ++
    "auth\tsubstack\t\tsystem-auth\n" ++
    "account\tsubstack\t\tsystem-auth\n" ++
    "session\tsubstack\t\tsystem-auth\n";
const lock_pam =
    \\#
    \\# PAM configuration for waystep-lock's fingerprint unlock, which runs
    \\# beside the password check while the screen is locked. Without
    \\# pam_fprintd (fprintd), the lock takes only the password.
    \\#
    \\
    \\-auth required pam_fprintd.so
    \\
;

fn expectChanged(want: []const u8, e: Edit) !void {
    try testing.expectEqualStrings(want, e.changed);
}

test "Touch ID's line is commented out, and uncommented again" {
    var a: [1024]u8 = undefined;
    var b: [1024]u8 = undefined;
    for ([_]struct { []const u8, Service }{ .{ sudo_pam, .sudo }, .{ lock_pam, .@"waystep-lock-fingerprint" } }) |t| {
        const off = setFingerprint(t[0], t[1].line(), false, &a).changed;
        try testing.expectEqual(t[0].len + 1, off.len);
        try testing.expect(std.mem.indexOf(u8, off, "\n#" ++ "-auth") != null);
        try testing.expect(setFingerprint(off, t[1].line(), false, &b) == .same);
        try expectChanged(t[0], setFingerprint(off, t[1].line(), true, &b));
        try testing.expect(setFingerprint(t[0], t[1].line(), true, &b) == .same);
    }
}

test "Touch ID's line goes in front of the first auth line" {
    var a: [1024]u8 = undefined;
    const plain = "#%PAM-1.0\n\nauth       include      system-auth\naccount    include      system-auth\n";
    try expectChanged("#%PAM-1.0\n\n-auth      sufficient   pam_fprintd.so\nauth       include      system-auth\naccount    include      system-auth\n", setFingerprint(plain, Service.@"polkit-1".line(), true, &a));
    // Account lines first: still before the first auth line.
    try expectChanged("account include x\n-auth      sufficient   pam_fprintd.so\nauth include x\n", setFingerprint("account include x\nauth include x\n", Service.sudo.line(), true, &a));
    // Off when it is not there changes nothing.
    try testing.expect(setFingerprint(plain, Service.sudo.line(), false, &a) == .same);
}

test "PAM files it cannot read with certainty are refused" {
    var a: [1024]u8 = undefined;
    const line = Service.sudo.line();
    const bad = [_][]const u8{
        // No auth line to go in front of.
        "account include system-auth\n",
        "",
        // Continued lines, includes, NULs and carriage returns.
        "auth \\\n include system-auth\n",
        "@include common-auth\nauth required pam_unix.so\n",
        "auth include system-auth\x00\n",
        "auth include system-auth\r\n",
        // pam_fprintd twice, or not as an auth line.
        "-auth sufficient pam_fprintd.so\nauth sufficient pam_fprintd.so\nauth include x\n",
        "account required pam_fprintd.so\nauth include x\n",
    };
    for (bad[0..2]) |t| {
        try testing.expect(setFingerprint(t, line, true, &a) == .unsafe);
        try testing.expect(setFingerprint(t, line, false, &a) == .same);
    }
    for (bad[2..]) |t| {
        try testing.expect(setFingerprint(t, line, true, &a) == .unsafe);
        try testing.expect(setFingerprint(t, line, false, &a) == .unsafe);
    }
    // Too long for the output.
    var small: [8]u8 = undefined;
    try testing.expect(setFingerprint("auth include x\n", line, true, &small) == .unsafe);
}

test "require_password_after_boot is set in place, from the example line, or at the end" {
    var a: [2048]u8 = undefined;
    var b: [2048]u8 = undefined;
    const conf = "# Touch ID\n#   yes (default)\n#require_password_after_boot = yes\n";
    const off = setAfterBoot(conf, false, &a).changed;
    try testing.expectEqualStrings("# Touch ID\n#   yes (default)\nrequire_password_after_boot = no\n", off);
    try expectChanged("# Touch ID\n#   yes (default)\nrequire_password_after_boot = yes\n", setAfterBoot(off, true, &b));
    try testing.expect(setAfterBoot(off, false, &b) == .same);
    // Yes is the default: nothing to write.
    try testing.expect(setAfterBoot(conf, true, &b) == .same);
    try testing.expect(setAfterBoot("", true, &b) == .same);
    try expectChanged("x = 1\nrequire_password_after_boot = no\n", setAfterBoot("x = 1", false, &b));
    try expectChanged("  require_password_after_boot=no  \n", setAfterBoot("  require_password_after_boot=maybe  \n", false, &b));
    try testing.expect(setAfterBoot("require_password_after_boot = yes # why\n", false, &b) == .unsafe);
    try expectChanged("require_password_after_boot\t=\tyes\n", setAfterBoot("require_password_after_boot\t=\tno\n", true, &b));
    // Unreadable lines and the setting twice are refused.
    try testing.expect(setAfterBoot("require_password_after_boot no\n", false, &b) == .unsafe);
    try testing.expect(setAfterBoot("require_password_after_boot = no\nrequire_password_after_boot = yes\n", true, &b) == .unsafe);
    try testing.expect(setAfterBoot("x\x00\n", true, &b) == .unsafe);
}

test "aurora-bless's list of volumes is read strictly" {
    var v: [max_volumes]Volume = undefined;
    const list = parseVolumes("*1) Macintosh HD\n 2) Gentoo\n 3) Arch Linux ARM\n", &v).?;
    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqualStrings("Macintosh HD", list[0].name);
    try testing.expect(list[0].marked and !list[1].marked);
    try testing.expectEqualStrings("Arch Linux ARM", list[2].name);
    try testing.expectEqual(@as(usize, 0), parseVolumes("", &v).?.len);
    try testing.expect(parseVolumes(" 2) A\n", &v) == null);
    try testing.expect(parseVolumes("*1) A\n*1) B\n", &v) == null);
    try testing.expect(parseVolumes("Error: no\n", &v) == null);
    try testing.expect(parseVolumes(" 1) \n", &v) == null);
    try testing.expect(parseVolumes(" +1) A\n", &v) == null);
    try testing.expectEqual(@as(?usize, 1), findVolume(list, "Gentoo"));
    try testing.expectEqual(@as(?usize, null), findVolume(list, "gentoo"));
    try testing.expectEqual(@as(?usize, null), findVolume(list, "Gent"));
    const twice = parseVolumes(" 1) Linux\n*2) linux\n", &v).?;
    try testing.expectEqual(@as(?usize, null), findVolume(twice, "Linux"));
}
