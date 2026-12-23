//! About: as macOS's About This Mac, the computer's model, processor,
//! memory, operating system and kernel, from systemd-hostnamed
//! (org.freedesktop.hostname1) and, where it does not say, the firmware,
//! /proc and uname; and the computer's name, which sets hostnamed's
//! pretty name and a static hostname made from it of lowercase letters,
//! digits and hyphens, the name the network and the login screen's title
//! bar show. Renaming asks polkit, so the session's polkit agent may ask
//! for an administrator's password.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const dbus = @import("../dbus.zig");
const sysbus = @import("../sysbus.zig");

const gpa = std.heap.c_allocator;
const error_color: ui.Color = .{ .r = 0x90, .g = 0, .b = 0 };

const service = "org.freedesktop.hostname1";
const object = "/org/freedesktop/hostname1";

const Tag = enum(u32) { props, static, pretty };

pub const Page = struct {
    bus: *sysbus.Bus,
    state: enum { unknown, running, absent } = .unknown,
    asked: bool = false,
    /// What /proc, the firmware and uname say, read once.
    read_local: bool = false,
    pretty: []u8 = &.{},
    static: []u8 = &.{},
    model: []u8 = &.{},
    processor: []u8 = &.{},
    memory: []u8 = &.{},
    os: []u8 = &.{},
    kernel: []u8 = &.{},
    name: ui.TextField,
    /// The name field had the keyboard in the last pass.
    editing: bool = false,
    /// A rename waiting for hostnamed: the name typed, and the static
    /// hostname made from it.
    renaming: ?[]u8 = null,
    status: []const u8 = "",
    failed: bool = false,
    status_buf: [320]u8 = undefined,

    pub fn init(app: *App) Page {
        return .{ .bus = app.sysbus, .name = ui.TextField.init(app.ui.theme.fonts.normal, .{ .h = 22 }) };
    }

    pub fn setFonts(p: *Page, app: *App) void {
        p.name.setFont(app.ui.theme.fonts.normal);
    }

    pub fn enter(p: *Page) void {
        p.asked = false;
    }

    fn ask(p: *Page, app: *App) void {
        p.asked = true;
        if (!p.read_local) p.readLocal();
        app.sysbus.getAll(service, object, service, p, onReply, @intFromEnum(Tag.props));
    }

    /// What the computer says without hostnamed: the firmware's model,
    /// /proc's processor and memory, os-release and uname.
    fn readLocal(p: *Page) void {
        p.read_local = true;
        var buf: [16384]u8 = undefined;
        const dt = std.mem.trim(u8, readSmall("/sys/firmware/devicetree/base/model", &buf), " \n\x00");
        if (dt.len > 0) {
            dbus.setString(&p.model, dt);
        } else {
            var vb: [128]u8 = undefined;
            const vendor = std.mem.trim(u8, readSmall("/sys/devices/virtual/dmi/id/sys_vendor", &vb), " \n");
            const product = std.mem.trim(u8, readSmall("/sys/devices/virtual/dmi/id/product_name", &buf), " \n");
            var mb: [256]u8 = undefined;
            const m = if (vendor.len > 0 and !std.mem.startsWith(u8, product, vendor)) std.fmt.bufPrint(&mb, "{s} {s}", .{ vendor, product }) catch product else product;
            dbus.setString(&p.model, m);
        }
        var cb: [256]u8 = undefined;
        const cores = c.sysconf(c._SC_NPROCESSORS_CONF);
        var un: c.struct_utsname = undefined;
        const have_uname = c.uname(&un) == 0;
        var cpu = cpuName(readSmall("/proc/cpuinfo", &buf));
        if (cpu.len == 0 and have_uname) cpu = std.mem.sliceTo(&un.machine, 0);
        dbus.setString(&p.processor, if (cores > 1) std.fmt.bufPrint(&cb, "{s}, {d} cores", .{ cpu, cores }) catch cpu else cpu);
        const kb = memTotal(readSmall("/proc/meminfo", &buf));
        dbus.setString(&p.memory, if (kb > 0) std.fmt.bufPrint(&cb, "{d} GB", .{installedGb(kb)}) catch "" else "");
        dbus.setString(&p.os, osRelease(readSmall("/etc/os-release", &buf)));
        if (have_uname) dbus.setString(&p.kernel, std.fmt.bufPrint(&cb, "{s} {s}", .{ std.mem.sliceTo(&un.sysname, 0), std.mem.sliceTo(&un.release, 0) }) catch "");
    }

    fn say(p: *Page, msg: []const u8, failed: bool) void {
        p.status = msg;
        p.failed = failed;
    }

    fn onReply(p: *Page, tag: u32, r: sysbus.Reply) void {
        switch (@as(Tag, @enumFromInt(tag))) {
            .props => p.readProps(r),
            .static => {
                if (!r.ok()) return p.renameRefused(r);
                p.sendPretty();
            },
            .pretty => {
                if (!r.ok()) return p.renameRefused(r);
                const typed = p.renaming orelse return;
                p.renaming = null;
                defer gpa.free(typed);
                dbus.setString(&p.pretty, typed);
                dbus.setString(&p.static, staticName(&p.status_buf, typed));
                p.say("", false);
                p.asked = false;
            },
        }
    }

    fn readProps(p: *Page, r: sysbus.Reply) void {
        var it: c.DBusMessageIter = undefined;
        if (!r.args(&it)) {
            p.state = .absent;
            return;
        }
        p.state = .running;
        var props = dbus.Props.init(&it) orelse return;
        var key: []const u8 = undefined;
        var v: c.DBusMessageIter = undefined;
        var model: []const u8 = "";
        var kname: []const u8 = "";
        var krelease: []const u8 = "";
        while (props.next(&key, &v)) {
            const s = dbus.string(&v);
            if (std.mem.eql(u8, key, "PrettyHostname")) dbus.setString(&p.pretty, s);
            if (std.mem.eql(u8, key, "StaticHostname")) dbus.setString(&p.static, s);
            if (std.mem.eql(u8, key, "OperatingSystemPrettyName") and s.len > 0) dbus.setString(&p.os, s);
            if (std.mem.eql(u8, key, "HardwareModel")) model = s;
            if (std.mem.eql(u8, key, "KernelName")) kname = s;
            if (std.mem.eql(u8, key, "KernelRelease")) krelease = s;
        }
        // hostnamed writes the firmware's brackets as underscores; the
        // firmware's own words are used when they say the same.
        if (model.len > 0) dbus.setString(&p.model, unmangle(model, p.model));
        if (kname.len > 0 and krelease.len > 0) {
            var kb: [256]u8 = undefined;
            dbus.setString(&p.kernel, std.fmt.bufPrint(&kb, "{s} {s}", .{ kname, krelease }) catch krelease);
        }
        if (!p.editing and p.renaming == null) p.name.setText(gpa, p.shownName()) catch {};
    }

    fn shownName(p: *const Page) []const u8 {
        return if (p.pretty.len > 0) p.pretty else p.static;
    }

    /// Renames the computer: the static hostname first, as the network
    /// and the login screen use it, then the pretty name.
    fn rename(p: *Page, app: *App) void {
        const typed = std.mem.trim(u8, p.name.text.items, " \t");
        if (std.mem.eql(u8, typed, p.shownName()) or p.renaming != null) return;
        var sb: [64]u8 = undefined;
        const static = staticName(&sb, typed);
        if (static.len == 0) return p.say("Give the computer a name with at least one letter or digit.", true);
        p.renaming = gpa.dupe(u8, typed) catch return;
        p.say("", false);
        if (std.mem.eql(u8, static, p.static)) return p.sendPretty();
        var call = sysbus.Call.init(service, object, service, "SetStaticHostname") orelse return;
        call.string(static);
        call.boolean(true);
        app.sysbus.send(&call, true, p, onReply, @intFromEnum(Tag.static));
    }

    fn sendPretty(p: *Page) void {
        const typed = p.renaming orelse return;
        var call = sysbus.Call.init(service, object, service, "SetPrettyHostname") orelse return;
        call.string(typed);
        call.boolean(true);
        p.bus.send(&call, true, p, onReply, @intFromEnum(Tag.pretty));
    }

    /// A rename hostnamed did not make: the field shows the name as it
    /// is, with nothing said when the password prompt was dismissed.
    fn renameRefused(p: *Page, r: sysbus.Reply) void {
        if (p.renaming) |s| gpa.free(s);
        p.renaming = null;
        // A static hostname set before the refusal shows when read again.
        p.asked = false;
        if (!p.editing) p.name.setText(gpa, p.shownName()) catch {};
        if (!r.dismissed()) p.say(r.explain(&p.status_buf, "Could not rename the computer"), true);
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        if (!p.asked and u.painting()) p.ask(app);
        const small = u.theme.small;
        var l = try u.layout(area, .{ .spacing = .wide });

        const group = try l.group(l.root, .{});
        const model = if (p.model.len > 0) p.model else "This computer";
        const model_label = try l.label(group, model, .title, .{});
        const form = try l.form(group, .{ .spacing = .half });
        const rows = [_]struct { []const u8, []const u8 }{
            .{ "Processor", p.processor },
            .{ "Memory", p.memory },
            .{ "Operating system", p.os },
            .{ "Kernel", p.kernel },
        };
        var row_h: [rows.len]ui.Layout.FormRow = undefined;
        var value_h: [rows.len]ui.Layout.Handle = undefined;
        for (rows, 0..) |row, i| {
            row_h[i] = try l.formRow(form, row[0]);
            value_h[i] = try l.label(row_h[i].row, if (row[1].len > 0) row[1] else "Unknown", .normal, .{ .expand = true, .min_width = 0 });
        }

        const name_group = try l.group(l.root, .{});
        const name_form = try l.form(name_group, .{});
        const name_row = try l.formRow(name_form, "Computer name");
        const name_field = try l.field(name_row.row, .{ .expand = true });
        var hint_buf: [256]u8 = undefined;
        var sb: [64]u8 = undefined;
        const typed = std.mem.trim(u8, p.name.text.items, " \t");
        const host = if (p.editing or p.renaming != null) staticName(&sb, typed) else p.static;
        const hint = if (p.state == .absent)
            "systemd-hostnamed is not running, so the computer cannot be renamed here."
        else if (host.len == 0)
            "Use at least one letter or digit."
        else
            std.fmt.bufPrint(&hint_buf, "On the network this computer is \u{201c}{s}\u{201d}, the name the login screen's title bar shows.", .{host}) catch "";
        const hint_label = try l.wrapLabel(name_group, hint, .small, .{});
        _ = try l.glue(l.root);
        const note = if (p.status.len > 0) p.status else if (p.renaming != null) "Waiting for permission\u{2026}" else "";
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();

        u.frameBox(l.rect(group), "This Computer");
        u.label(l.rect(model_label), model, .{ .font = u.theme.title });
        for (rows, 0..) |row, i| {
            u.label(l.rect(row_h[i].label), row[0], .{});
            var fb: [256]u8 = undefined;
            const r = l.rect(value_h[i]);
            const text = if (row[1].len > 0) row[1] else "Unknown";
            u.label(r, ui.fit(u.theme.fonts.normal, text, r.w, &fb), .{ .color = if (row[1].len > 0) null else u.theme.palette.secondary });
        }

        u.frameBox(l.rect(name_group), "Name");
        u.label(l.rect(name_row.label), "Computer name", .{});
        const id = Id.of("ab-name", 0);
        if (p.state == .running) {
            const res = try u.textField(id, &p.name, l.rect(name_field), .{ .placeholder = p.static });
            // Renamed when Return is pressed or the field loses the keyboard.
            if (!u.measuring and (res == .submitted or (p.editing and !u.focused(id)))) p.rename(app);
            p.editing = u.focused(id);
        } else u.label(l.rect(name_field), p.shownName(), .{});
        u.label(l.rect(hint_label), hint, .{ .font = small, .wrap = true });
        u.label(l.rect(note_label), note, .{ .font = small, .wrap = true, .color = if (p.failed and p.status.len > 0) error_color else null });
    }
};

/// The static hostname for computer name `name`, in `buf`: lowercase
/// letters and digits, other characters as single hyphens, apostrophes
/// left out, as macOS makes "Iains-MacBook-Pro" of "Iain's MacBook Pro";
/// at most 63 characters.
pub fn staticName(buf: []u8, name: []const u8) []const u8 {
    var n: usize = 0;
    var hyphen = false;
    var i: usize = 0;
    const max = @min(buf.len, 63);
    while (i < name.len and n < max) : (i += 1) {
        const ch = name[i];
        if (ch == '\'') continue;
        if (std.mem.startsWith(u8, name[i..], "\u{2019}")) {
            i += 2;
            continue;
        }
        if (std.ascii.isAlphanumeric(ch)) {
            if (hyphen and n > 0 and n + 1 < max) {
                buf[n] = '-';
                n += 1;
            }
            hyphen = false;
            buf[n] = std.ascii.toLower(ch);
            n += 1;
        } else hyphen = true;
    }
    return buf[0..n];
}

/// hostnamed's model `model`, where it turned characters it does not
/// keep into underscores, as the firmware's `firmware` has it when that
/// says the same; else as it is.
fn unmangle(model: []const u8, firmware: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, model, '_') == null or firmware.len < model.len) return model;
    outer: for (0..firmware.len - model.len + 1) |i| {
        for (model, 0..) |ch, j| if (ch != '_' and ch != firmware[i + j]) continue :outer;
        return firmware[i..][0..model.len];
    }
    return model;
}

/// The processor's name in /proc/cpuinfo.
fn cpuName(text: []const u8) []const u8 {
    for ([_][]const u8{ "model name", "Hardware", "cpu model", "cpu" }) |field| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.mem.eql(u8, std.mem.trim(u8, line[0..colon], " \t"), field)) continue;
            const v = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (v.len > 0) return v;
        }
    }
    return "";
}

/// MemTotal in /proc/meminfo, in kB.
fn memTotal(text: []const u8) u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "MemTotal:")) continue;
        var words = std.mem.tokenizeAny(u8, line["MemTotal:".len..], " \t");
        return std.fmt.parseInt(u64, words.next() orelse return 0, 10) catch 0;
    }
    return 0;
}

/// The memory installed, in GB, from what the kernel has of it: the
/// firmware and the kernel keep some, so it is rounded up as memory is
/// sold.
fn installedGb(kb: u64) u64 {
    const gib = std.math.divCeil(u64, kb, 1024 * 1024) catch 1;
    const step: u64 = if (gib <= 4) 1 else if (gib <= 16) 2 else if (gib <= 64) 4 else 8;
    return (std.math.divCeil(u64, gib, step) catch 1) * step;
}

/// PRETTY_NAME in os-release.
fn osRelease(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "PRETTY_NAME=")) continue;
        return std.mem.trim(u8, line["PRETTY_NAME=".len..], "\"' \t");
    }
    return "";
}

/// The start of the file at `path`, or "" when it can't be read.
fn readSmall(path: [:0]const u8, buf: []u8) []const u8 {
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return "";
    defer _ = c.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const got = c.read(fd, buf[n..].ptr, buf.len - n);
        if (got <= 0) break;
        n += @intCast(got);
    }
    return buf[0..n];
}

test "a computer's name makes a hostname of letters, digits and hyphens" {
    const t = std.testing;
    var b: [64]u8 = undefined;
    try t.expectEqualStrings("iains-macbook-pro", staticName(&b, "Iain's MacBook Pro"));
    try t.expectEqualStrings("iains-macbook-pro", staticName(&b, "Iain\u{2019}s MacBook Pro"));
    try t.expectEqualStrings("caf-2", staticName(&b, "  Caf\u{e9} #2! "));
    try t.expectEqualStrings("", staticName(&b, "\u{2603}"));
    try t.expectEqual(@as(usize, 63), staticName(&b, &@as([80]u8, @splat('a'))).len);
}

test "hostnamed's underscores are the firmware's brackets" {
    const t = std.testing;
    try t.expectEqualStrings("MacBook Pro (16-inch, M4 Pro)", unmangle("MacBook Pro _16-inch, M4 Pro_", "Apple MacBook Pro (16-inch, M4 Pro)"));
    try t.expectEqualStrings("ThinkPad_X1", unmangle("ThinkPad_X1", "Apple MacBook Pro (16-inch, M4 Pro)"));
    try t.expectEqualStrings("Apple M4 Pro", cpuName("processor\t: 0\nmodel name\t: Apple M4 Pro\n"));
    try t.expectEqual(@as(u64, 48), installedGb(48578560));
    try t.expectEqual(@as(u64, 16), installedGb(16 * 1024 * 1024 - 400_000));
    try t.expectEqual(@as(u64, 8), installedGb(7_800_000));
    try t.expectEqualStrings("Gentoo Linux", osRelease("NAME=Gentoo\nPRETTY_NAME=\"Gentoo Linux\"\n"));
}
