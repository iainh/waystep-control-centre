//! Networks through wifid instead of NetworkManager: its io.wifid
//! interface, Varlink on /run/wifid/io.wifid. Each state wifid streams
//! from Monitor is written into Nm's objects in NetworkManager's terms, so
//! the Network page shows wifid as it shows NetworkManager, and the page's
//! actions become wifid's methods.
//!
//! It runs on the window's thread, as nm.zig does. `epoll` is the
//! descriptor the window polls; it holds the Monitor connection, one
//! connection for each call in flight (wifid answers a connection's calls
//! in turn, and Connect answers only once the network is joined), and a
//! timer that reconnects after wifid stops.

const std = @import("std");
const c = @import("c");
const nm = @import("nm.zig");
const setString = @import("dbus.zig").setString;

const gpa = std.heap.c_allocator;

pub const socket_path = "/run/wifid/io.wifid";

// The parts of io.wifid's State the page shows.
const Security = enum { open, wpa2_personal, wpa3_personal, wpa2_wpa3_personal, enterprise, wep, unsupported };
const Kind = enum { ethernet, wifi };

const State = struct {
    wifiEnabled: bool = false,
    devices: []const Device = &.{},
    networks: []const Network = &.{},
    profiles: []const Profile = &.{},
};

const Device = struct {
    name: []const u8,
    kind: Kind,
    state: enum { unavailable, disconnected, connecting, authenticating, configuring, connected, disconnecting, failed },
    ssid: ?[]const u8 = null,
    signal: ?u8 = null,
    security: ?Security = null,
    ipv4: ?struct {
        addresses: []const []const u8 = &.{},
        gateway: ?[]const u8 = null,
        dns: []const []const u8 = &.{},
    } = null,
};

const Network = struct { ssid: []const u8, security: Security, signal: u8 };
const Profile = struct { id: []const u8, kind: Kind, ssid: ?[]const u8 = null };

/// A Varlink reply: a state from Monitor, or an error's name.
const Reply = struct {
    parameters: ?struct { state: ?State = null } = null,
    @"error": ?[]const u8 = null,
};

const Call = struct {
    fd: i32,
    got: std.ArrayList(u8) = .empty,
    kind: CallKind,
    fail_text: []const u8,
};

pub const CallKind = enum { join, op, ignore };

pub const Client = struct {
    epoll: i32,
    timer: i32,
    monitor: i32 = -1,
    got: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(Call) = .empty,

    /// Connects to wifid and follows its state; null when wifid is not
    /// there, as on a computer with NetworkManager.
    pub fn open() ?*Client {
        const fd = connect() orelse return null;
        const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
        const timer = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
        const w = gpa.create(Client) catch null;
        if (ep < 0 or timer < 0 or w == null) {
            for ([_]i32{ fd, ep, timer }) |x| if (x >= 0) {
                _ = c.close(x);
            };
            return null;
        }
        w.?.* = .{ .epoll = ep, .timer = timer };
        watch(ep, timer);
        w.?.follow(fd);
        return w;
    }

    /// Asks `fd` for the state as it changes.
    fn follow(w: *Client, fd: i32) void {
        if (!send(fd, "io.wifid.Monitor", .{}, true)) {
            _ = c.close(fd);
            return w.later(2);
        }
        w.monitor = fd;
        watch(w.epoll, fd);
    }

    /// The epoll descriptor is readable: handles what came.
    pub fn ready(w: *Client, n: *nm.Nm) void {
        var events: [16]c.struct_epoll_event = undefined;
        const count = c.epoll_wait(w.epoll, &events, events.len, 0);
        if (count <= 0) return;
        for (events[0..@intCast(count)]) |ev| {
            const fd = ev.data.fd;
            if (fd == w.timer) {
                var ticks: u64 = 0;
                _ = c.read(w.timer, &ticks, 8);
                if (connect()) |s| w.follow(s) else w.later(2);
            } else if (fd == w.monitor) {
                w.readMonitor(n);
            } else w.readCall(n, fd);
        }
    }

    fn readMonitor(w: *Client, n: *nm.Nm) void {
        const open_ = fill(w.monitor, &w.got);
        while (std.mem.indexOfScalar(u8, w.got.items, 0)) |end| {
            const parsed = std.json.parseFromSlice(Reply, gpa, w.got.items[0..end], .{ .ignore_unknown_fields = true }) catch null;
            if (parsed) |p| {
                defer p.deinit();
                if (p.value.parameters) |params| if (params.state) |s| apply(n, s);
            }
            consume(&w.got, end + 1);
        }
        if (open_) return;
        // wifid stopped or restarted: try again shortly, as socket
        // activation starts it again for the first client.
        _ = c.close(w.monitor);
        w.monitor = -1;
        w.got.clearRetainingCapacity();
        n.lost();
        w.later(1);
    }

    fn later(w: *Client, seconds: i64) void {
        const t: c.struct_itimerspec = .{
            .it_interval = .{ .tv_sec = 0, .tv_nsec = 0 },
            .it_value = .{ .tv_sec = seconds, .tv_nsec = 0 },
        };
        _ = c.timerfd_settime(w.timer, 0, &t, null);
    }

    /// Calls `method` on a connection of its own; the reply is handled
    /// when it comes, by `kind`.
    pub fn call(w: *Client, n: *nm.Nm, method: []const u8, parameters: anytype, kind: CallKind, fail_text: []const u8) void {
        const fd = connect() orelse return failed(n, kind, fail_text, false);
        if (!send(fd, method, parameters, false)) {
            _ = c.close(fd);
            return failed(n, kind, fail_text, false);
        }
        w.calls.append(gpa, .{ .fd = fd, .kind = kind, .fail_text = fail_text }) catch {
            _ = c.close(fd);
            return failed(n, kind, fail_text, false);
        };
        watch(w.epoll, fd);
    }

    fn readCall(w: *Client, n: *nm.Nm, fd: i32) void {
        const i = for (w.calls.items, 0..) |x, i| {
            if (x.fd == fd) break i;
        } else return;
        const call_ = &w.calls.items[i];
        const open_ = fill(fd, &call_.got);
        const end = std.mem.indexOfScalar(u8, call_.got.items, 0);
        if (end == null and open_) return;
        var ok = false;
        var denied = false;
        if (end) |e| if (std.json.parseFromSlice(Reply, gpa, call_.got.items[0..e], .{ .ignore_unknown_fields = true }) catch null) |p| {
            defer p.deinit();
            ok = p.value.@"error" == null;
            denied = std.mem.endsWith(u8, p.value.@"error" orelse "", "PermissionDenied");
        };
        const done = call_.*;
        _ = w.calls.orderedRemove(i);
        var got = done.got;
        got.deinit(gpa);
        _ = c.close(fd);
        if (ok) {
            if (done.kind == .join) n.dropJoin();
        } else failed(n, done.kind, done.fail_text, denied);
    }
};

fn failed(n: *nm.Nm, kind: CallKind, fail_text: []const u8, denied: bool) void {
    const not_allowed = "You are not allowed to change the network settings.";
    switch (kind) {
        .ignore => {},
        .op => n.err = if (denied) not_allowed else fail_text,
        .join => if (denied) {
            n.dropJoin();
            n.err = not_allowed;
        } else n.joinFailed(),
    }
}

/// A non-blocking connection to wifid, or null.
fn connect() ?i32 {
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0);
    if (fd < 0) return null;
    var addr = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    @memcpy(@as([*]u8, @ptrCast(&addr.sun_path))[0..socket_path.len], socket_path);
    if (c.connect(fd, .{ .__sockaddr__ = @ptrCast(&addr) }, @sizeOf(c.struct_sockaddr_un)) != 0) {
        _ = c.close(fd);
        return null;
    }
    return fd;
}

/// Writes one call. It is small and the connection new, so it goes in one
/// write. A passphrase in it is wiped from memory afterwards.
fn send(fd: i32, method: []const u8, parameters: anytype, more: bool) bool {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer {
        std.crypto.secureZero(u8, out.written());
        out.deinit();
    }
    out.writer.print("{f}", .{std.json.fmt(.{ .method = method, .parameters = parameters, .more = more }, .{})}) catch return false;
    out.writer.writeByte(0) catch return false;
    const msg = out.written();
    return c.write(fd, msg.ptr, msg.len) == @as(isize, @intCast(msg.len));
}

fn watch(ep: i32, fd: i32) void {
    var ev: c.struct_epoll_event = .{ .events = c.EPOLLIN, .data = .{ .fd = fd } };
    _ = c.epoll_ctl(ep, c.EPOLL_CTL_ADD, fd, &ev);
}

/// Reads what `fd` has into `buf`; false once it has closed or failed.
fn fill(fd: i32, buf: *std.ArrayList(u8)) bool {
    while (true) {
        buf.ensureUnusedCapacity(gpa, 4096) catch return false;
        const room = buf.unusedCapacitySlice();
        const r = c.read(fd, room.ptr, room.len);
        if (r > 0) {
            buf.items.len += @intCast(r);
        } else if (r == 0) {
            return false;
        } else {
            const e = c.__errno_location().*;
            if (e == c.EINTR) continue;
            return e == c.EAGAIN;
        }
    }
}

fn consume(buf: *std.ArrayList(u8), count: usize) void {
    std.mem.copyForwards(u8, buf.items, buf.items[count..]);
    buf.items.len -= count;
}

/// Replaces Nm's objects with wifid's state, in NetworkManager's terms:
/// devices by interface name, one access point for each network, and the
/// profiles as saved connections.
fn apply(n: *nm.Nm, s: State) void {
    n.state = .running;
    n.devices.clear();
    n.aps.clear();
    n.ip4s.clear();
    n.saved.clear();
    n.wifi_enabled = s.wifiEnabled;
    n.wifi_hardware = true;
    var pb: [300]u8 = undefined;
    for (s.networks) |net| addAp(n, net.ssid, net.signal, net.security);
    for (s.devices) |dev| {
        const d = n.devices.add(dev.name) orelse continue;
        setString(&d.iface, dev.name);
        d.kind = if (dev.kind == .wifi) nm.wifi else nm.ethernet;
        // NMDeviceState.
        d.state = switch (dev.state) {
            .unavailable => 20,
            .disconnected => 30,
            .connecting => 40,
            .authenticating => 50,
            .configuring => 70,
            .connected => 100,
            .disconnecting => 110,
            .failed => 120,
        };
        if (dev.ssid) |ssid| {
            // Just joined, the network may not be in the scan results yet.
            if (n.best(ssid) == null) addAp(n, ssid, dev.signal orelse 0, dev.security orelse .wpa2_personal);
            setString(&d.active_ap, std.fmt.bufPrint(&pb, "ap:{s}", .{ssid}) catch "");
        }
        const ip = dev.ipv4 orelse continue;
        const path = std.fmt.bufPrint(&pb, "ip4:{s}", .{dev.name}) catch continue;
        setString(&d.ip4, path);
        const x = n.ip4s.add(path) orelse continue;
        if (ip.addresses.len > 0) setString(&x.address, ip.addresses[0]);
        setString(&x.gateway, ip.gateway orelse "");
        var db: [256]u8 = undefined;
        var dns: std.Io.Writer = .fixed(&db);
        for (ip.dns, 0..) |a, i| dns.print("{s}{s}", .{ if (i > 0) ", " else "", a }) catch break;
        setString(&x.dns, dns.buffered());
    }
    for (s.profiles) |p| {
        const saved = n.saved.add(std.fmt.bufPrint(&pb, "profile:{s}", .{p.id}) catch continue) orelse continue;
        setString(&saved.id, p.id);
        setString(&saved.kind, if (p.kind == .wifi) "802-11-wireless" else "802-3-ethernet");
        setString(&saved.ssid, p.ssid orelse "");
    }
}

/// A network as an access point, with the flags NetworkManager would give
/// it, so nm.security reads what joining it needs.
fn addAp(n: *nm.Nm, ssid: []const u8, signal: u8, sec: Security) void {
    var pb: [300]u8 = undefined;
    const ap = n.aps.add(std.fmt.bufPrint(&pb, "ap:{s}", .{ssid}) catch return) orelse return;
    if (ap.ssid.len > 0 and ap.strength >= signal) return; // seen by another device, more strongly
    setString(&ap.ssid, ssid);
    ap.strength = signal;
    ap.flags = if (sec == .open) 0 else 1;
    ap.rsn = switch (sec) {
        .wpa2_personal, .wpa2_wpa3_personal => 0x100,
        .wpa3_personal => 0x400,
        .enterprise => 0x200,
        // WEP and WPA without RSN (TKIP only) both read as WEP, which
        // neither the page nor wifid sets up.
        .open, .wep, .unsupported => 0,
    };
}

test "wifid's state reads as NetworkManager's" {
    const t = std.testing;
    const json =
        \\{"wifiEnabled":true,"devices":[
        \\ {"name":"eth0","ifindex":3,"kind":"ethernet","mac":"","state":"unavailable","autoconnect":true},
        \\ {"name":"wlan0","ifindex":2,"kind":"wifi","mac":"","state":"connected","ssid":"Home","signal":71,"security":"wpa3_personal",
        \\  "ipv4":{"addresses":["192.168.4.29/22"],"gateway":"192.168.4.1","dns":["192.168.4.1","1.1.1.1"],"domains":[]},"autoconnect":true}],
        \\ "networks":[
        \\ {"device":"wlan0","ssid":"Cafe","security":"open","signal":40,"frequency":2412,"accessPoints":1,"known":false,"connected":false},
        \\ {"device":"wlan0","ssid":"Both","security":"wpa2_wpa3_personal","signal":60,"frequency":5745,"accessPoints":2,"known":false,"connected":false},
        \\ {"device":"wlan0","ssid":"Office","security":"enterprise","signal":30,"frequency":5180,"accessPoints":1,"known":false,"connected":false}],
        \\ "profiles":[{"id":"Home","kind":"wifi","ssid":"Home","hidden":false,"autoconnect":true,"priority":0,"ipv4Method":"dhcp","addresses":[],"dns":[],"domains":[],"hasSecret":true}]}
    ;
    const p = try std.json.parseFromSlice(State, gpa, json, .{ .ignore_unknown_fields = true });
    defer p.deinit();
    var n: nm.Nm = .{};
    defer n.lost();
    apply(&n, p.value);

    try t.expectEqual(nm.State.running, n.state);
    const wired = n.devices.get("eth0").?;
    try t.expectEqual(@as(u32, 20), wired.state); // shown as the cable unplugged
    const d = n.wifiDevice().?;
    try t.expect(d.connected());
    // Home is connected but not yet in the scan: it still shows, in use.
    try t.expectEqualStrings("Home", n.activeSsid());
    try t.expectEqual(nm.Security.sae, nm.security(n.best("Home").?));
    try t.expectEqual(@as(u8, 71), n.best("Home").?.strength);
    try t.expectEqualStrings("192.168.4.1, 1.1.1.1", n.ip4Of(d).?.dns);
    try t.expectEqualStrings("192.168.4.29/22", n.ip4Of(d).?.address);
    try t.expectEqual(nm.Security.open, nm.security(n.best("Cafe").?));
    // A mixed network takes a WPA password, as NetworkManager reports it.
    try t.expectEqual(nm.Security.psk, nm.security(n.best("Both").?));
    try t.expectEqual(nm.Security.enterprise, nm.security(n.best("Office").?));
    try t.expect(n.savedFor("Home") != null);
    try t.expect(n.savedFor("Cafe") == null);

    // The next state replaces this one rather than adding to it.
    apply(&n, .{ .wifiEnabled = false });
    try t.expectEqual(@as(usize, 0), n.devices.items.items.len);
    try t.expect(n.best("Cafe") == null);
    try t.expect(!n.wifi_enabled);
}
