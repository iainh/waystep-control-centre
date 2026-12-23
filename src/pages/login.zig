//! Login Items: the programs that open when you log in, as macOS's Login
//! Items and GNOME's and KDE's Autostart settings list them. They are the
//! freedesktop autostart entries every desktop reads: desktop files in
//! ~/.config/autostart, which hide one of the same name in the system's
//! autostart directories ($XDG_CONFIG_DIRS/autostart). WayStep's session
//! target pulls in systemd's xdg-desktop-autostart.target, whose
//! generator runs each entry that applies to WayStep. Turning one off
//! writes Hidden=true in your own copy, as GNOME and KDE do, so the
//! system's files are never changed.
//!
//! Below them, the services WayStep's session starts, the user units
//! wanted by waystep-session.target, such as waystep-tray: as macOS's
//! Allow in the Background, each turned on or off through the systemd
//! user manager, as `systemctl --user enable` does.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const xdgmenu = toolkit.xdgmenu;
const raster = toolkit.raster;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const apps = @import("apps.zig");
const dbus = @import("../dbus.zig");
const Io = std.Io;

const gpa = std.heap.c_allocator;
const error_color: ui.Color = .{ .r = 0x90, .g = 0, .b = 0 };
const session_target = "waystep-session.target";
/// Where an administrator enables a user unit for everyone.
const global_unit_dirs = [_][]const u8{ "/etc/systemd/user", "/usr/local/lib/systemd/user", "/usr/lib/systemd/user" };
const icon_px = 24;

/// An autostart entry that applies to WayStep.
const Item = struct {
    /// The file's name, which is the same in every autostart directory.
    file: []const u8,
    name: []const u8,
    exec: []const u8,
    icon: ?*raster.Image,
    on: bool,
    /// The user has a file of this name.
    user: bool,
    /// The system's file of this name, which the user's hides.
    system: ?[]const u8,
};

/// A user unit WayStep's session starts when it is enabled.
const Service = struct {
    unit: [:0]const u8,
    name: []const u8,
    on: bool,
    /// Enabled for everyone, which only an administrator can undo.
    global: bool,
};

/// `data`, a desktop file, with Hidden=true when `hidden` and without
/// Hidden or X-GNOME-Autostart-enabled otherwise. GNOME's switch is
/// dropped either way: systemd does not read it, so a file it turned off
/// would run under WayStep while GNOME shows it off.
pub fn setHidden(alloc: std.mem.Allocator, data: []const u8, hidden: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var in_group = false;
    var found = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    var first = true;
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len > 0 and t[0] == '[') {
            in_group = std.mem.eql(u8, t, "[Desktop Entry]");
        } else if (in_group and t.len > 0 and t[0] != '#') {
            if (std.mem.indexOfScalar(u8, t, '=')) |eq| {
                const k = std.mem.trim(u8, t[0..eq], " \t");
                if (std.mem.eql(u8, k, "Hidden") or std.mem.eql(u8, k, "X-GNOME-Autostart-enabled")) continue;
            }
        }
        if (!first) try out.append(alloc, '\n');
        first = false;
        try out.appendSlice(alloc, line);
        if (in_group and !found) {
            found = true;
            if (hidden) try out.appendSlice(alloc, "\nHidden=true");
        }
    }
    if (!found) return error.NoDesktopEntry;
    return out.toOwnedSlice(alloc);
}

/// An Exec value that runs `cmd` through sh, as typed: quoted as the
/// desktop entry specification asks inside double quotes, then escaped
/// as its string values are, with % doubled.
pub fn execFor(alloc: std.mem.Allocator, cmd: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "sh -c \"");
    for (cmd) |ch| switch (ch) {
        '"', '`', '$' => try out.print(alloc, "\\\\{c}", .{ch}),
        '\\' => try out.appendSlice(alloc, "\\\\\\\\"),
        '%' => try out.appendSlice(alloc, "%%"),
        '\n', '\r' => try out.append(alloc, ' '),
        else => try out.append(alloc, ch),
    };
    try out.append(alloc, '"');
    return out.toOwnedSlice(alloc);
}

/// "Runs " and the command `exec` runs, without the field codes (%u, %f
/// and the like) that nothing fills in at login, in `buf`.
fn shownCommand(buf: []u8, exec: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("Runs ") catch return exec;
    var words = std.mem.tokenizeScalar(u8, exec, ' ');
    var first = true;
    while (words.next()) |word| {
        if (word.len == 2 and word[0] == '%' and word[1] != '%') continue;
        if (!first) w.writeByte(' ') catch break;
        first = false;
        w.writeAll(word) catch break;
    }
    return w.buffered();
}

/// A unit file's Description, and whether its [Install] section wants
/// it started with WayStep's session.
fn readUnit(data: []const u8) struct { description: ?[]const u8, wanted: bool } {
    var section: []const u8 = "";
    var description: ?[]const u8 = null;
    var wanted = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r");
        if (t.len == 0 or t[0] == '#' or t[0] == ';') continue;
        if (t[0] == '[') {
            section = t;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, t, '=') orelse continue;
        const k = std.mem.trim(u8, t[0..eq], " \t");
        const v = std.mem.trim(u8, t[eq + 1 ..], " \t");
        if (std.mem.eql(u8, section, "[Unit]") and std.mem.eql(u8, k, "Description")) description = v;
        if (std.mem.eql(u8, section, "[Install]") and std.mem.eql(u8, k, "WantedBy")) {
            var words = std.mem.tokenizeAny(u8, v, " \t");
            while (words.next()) |w| if (std.mem.eql(u8, w, session_target)) {
                wanted = true;
            };
        }
    }
    return .{ .description = description, .wanted = wanted };
}

pub const Page = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    items: std.ArrayList(Item) = .empty,
    item_list: Ui.ListState = .{},
    services: std.ArrayList(Service) = .empty,
    service_list: Ui.ListState = .{},
    /// The systemd user manager answered.
    systemd: bool = false,
    lookup: ?toolkit.icon_theme.Lookup = null,
    /// The Add panel shows: the installed applications, by name, those
    /// matching the search, and a command to type instead.
    adding: bool = false,
    choices: std.ArrayList(usize) = .empty,
    shown: std.ArrayList(usize) = .empty,
    choice_list: Ui.ListState = .{},
    search: ui.TextField,
    command: ui.TextField,
    status: []const u8 = "",
    failed: bool = false,
    status_buf: [320]u8 = undefined,

    pub fn init(app: *App) Page {
        var p: Page = .{
            .search = ui.TextField.init(app.ui.theme.fonts.normal, .{ .h = 22 }),
            .command = ui.TextField.init(app.ui.theme.fonts.normal, .{ .h = 22 }),
        };
        p.scan(app);
        p.scanServices(app);
        return p;
    }

    /// Reads the entries and services again, as they may have changed
    /// since the page last showed.
    pub fn enter(p: *Page, app: *App) void {
        p.scan(app);
        p.scanServices(app);
    }

    pub fn setFonts(p: *Page, app: *App) void {
        p.search.setFont(app.ui.theme.fonts.normal);
        p.command.setFont(app.ui.theme.fonts.normal);
    }

    /// The icon theme changed: the entries' icons are found again.
    pub fn forgetIcons(p: *Page, app: *App) void {
        if (p.lookup) |*l| l.deinit();
        p.lookup = null;
        p.scan(app);
    }

    fn say(p: *Page, comptime fmt: []const u8, args: anytype) void {
        p.status = std.fmt.bufPrint(&p.status_buf, fmt, args) catch "Could not save the change.";
        p.failed = true;
    }

    /// The user's configuration directory, in `alloc`.
    fn configHome(app: *App, alloc: std.mem.Allocator) ![]const u8 {
        if (app.store.env.get("XDG_CONFIG_HOME")) |d| if (d.len > 0 and d[0] == '/') return alloc.dupe(u8, d);
        return std.fs.path.join(alloc, &.{ app.store.home(), ".config" });
    }

    fn userDir(app: *App, alloc: std.mem.Allocator) ![]const u8 {
        return std.fs.path.join(alloc, &.{ try configHome(app, alloc), "autostart" });
    }

    /// The system's autostart directories, most important first.
    fn systemDirs(app: *App, alloc: std.mem.Allocator) ![]const []const u8 {
        var dirs: std.ArrayList([]const u8) = .empty;
        const list = app.store.env.get("XDG_CONFIG_DIRS") orelse "";
        var it = std.mem.tokenizeScalar(u8, if (list.len > 0) list else "/etc/xdg", ':');
        while (it.next()) |d| if (d[0] == '/') try dirs.append(alloc, try std.fs.path.join(alloc, &.{ d, "autostart" }));
        return dirs.items;
    }

    fn releaseItems(p: *Page) void {
        for (p.items.items) |it| if (it.icon) |img| img.release();
        p.items.clearRetainingCapacity();
    }

    /// Reads the autostart entries that apply to WayStep, as systemd's
    /// generator reads them: the user's file of a name, else the system's.
    fn scan(p: *Page, app: *App) void {
        const selected = if (p.item_list.selected) |i| if (i < p.items.items.len) gpa.dupe(u8, p.items.items[i].file) catch null else null else null;
        defer if (selected) |s| gpa.free(s);
        p.releaseItems();
        _ = p.arena.reset(.retain_capacity);
        const ar = p.arena.allocator();
        const io = app.store.io;
        const user_dir = userDir(app, ar) catch return;
        const sys_dirs = systemDirs(app, ar) catch return;
        const locale = xdgmenu.Locale.fromEnv(app.store.env);
        const shows = xdgmenu.Filter.fromEnv(app.store.env);

        var names: std.StringArrayHashMapUnmanaged(void) = .empty;
        defer names.deinit(gpa);
        for ([_][]const []const u8{ &.{user_dir}, sys_dirs }) |dirs| for (dirs) |dir| {
            var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch continue;
            defer d.close(io);
            var it = d.iterate();
            while (it.next(io) catch null) |de| {
                if (!std.mem.endsWith(u8, de.name, ".desktop")) continue;
                names.put(gpa, ar.dupe(u8, de.name) catch continue, {}) catch {};
            }
        };

        for (names.keys()) |file| {
            const user_data = Io.Dir.cwd().readFileAlloc(io, std.fs.path.join(ar, &.{ user_dir, file }) catch continue, ar, .limited(1 << 20)) catch null;
            var sys_path: ?[]const u8 = null;
            var sys_data: ?[]const u8 = null;
            for (sys_dirs) |dir| {
                const path = std.fs.path.join(ar, &.{ dir, file }) catch continue;
                sys_data = Io.Dir.cwd().readFileAlloc(io, path, ar, .limited(1 << 20)) catch continue;
                sys_path = path;
                break;
            }
            const ue = if (user_data) |d| xdgmenu.parse(ar, d, locale) catch null else null;
            const se = if (sys_data) |d| xdgmenu.parse(ar, d, locale) catch null else null;
            // The user's file decides; a system file hidden is gone for
            // everyone. A user's file may hold only Hidden=true, so what it
            // runs comes from the system's.
            const top = ue orelse se orelse continue;
            if (ue == null and top.hidden) continue;
            const other = if (ue != null) se else null;
            const exec = top.exec orelse if (other) |o| o.exec else null;
            const shown_entry: xdgmenu.DesktopEntry = .{
                .type = if (top.type.len > 0) top.type else if (other) |o| o.type else "",
                .name = top.name orelse if (other) |o| o.name else null,
                .exec = exec orelse continue,
                .try_exec = top.try_exec orelse if (other) |o| o.try_exec else null,
                .only_show_in = top.only_show_in orelse if (other) |o| o.only_show_in else null,
                .not_show_in = if (top.not_show_in.len > 0) top.not_show_in else if (other) |o| o.not_show_in else "",
            };
            var e = shown_entry;
            if (e.name == null) e.name = file;
            if (!shows.shows(e)) continue;
            const icon_name = top.icon orelse if (other) |o| o.icon else null;
            p.items.append(gpa, .{
                .file = file,
                .name = e.name.?,
                .exec = e.exec.?,
                .icon = if (icon_name) |n| p.loadIcon(app, n) else null,
                .on = !top.hidden,
                .user = user_data != null,
                .system = sys_path,
            }) catch {};
        }
        std.mem.sort(Item, p.items.items, {}, struct {
            fn lt(_: void, a: Item, b: Item) bool {
                return std.ascii.lessThanIgnoreCase(a.name, b.name);
            }
        }.lt);
        p.item_list.selected = null;
        if (selected) |s| for (p.items.items, 0..) |it, i| {
            if (std.mem.eql(u8, it.file, s)) p.item_list.selected = i;
        };
    }

    fn loadIcon(p: *Page, app: *App, name: []const u8) ?*raster.Image {
        if (name.len == 0) return null;
        if (name[0] == '/') {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0) catch return null;
            return raster.loadImage(gpa, z, .{ .svg_size = 2 * icon_px }) catch null;
        }
        const st = &app.store;
        if (p.lookup == null) p.lookup = .init(gpa, st.io, st.env, st.home(), app.icon_theme, &.{"AdwaitaLegacy"});
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = p.lookup.?.find(name, icon_px, &buf) orelse return null;
        return raster.loadImage(gpa, path, .{ .svg_size = 2 * icon_px }) catch null;
    }

    /// Turns entry `i` on or off in the user's own file, copying the
    /// system's to hide it.
    fn setOn(p: *Page, app: *App, i: usize, on: bool) void {
        const it = p.items.items[i];
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const io = app.store.io;
        p.status = "";
        const r: anyerror!void = blk: {
            const dir = userDir(app, sa) catch |e| break :blk e;
            const path = std.fs.path.join(sa, &.{ dir, it.file }) catch |e| break :blk e;
            const src = if (it.user) path else it.system.?;
            const data = Io.Dir.cwd().readFileAlloc(io, src, sa, .limited(1 << 20)) catch |e| break :blk e;
            // A copy that only hid the system's file goes, to show the
            // system's again.
            if (on and it.user and it.system != null) {
                const e = xdgmenu.parse(sa, data, .{}) catch null;
                if (e == null or e.?.exec == null) break :blk Io.Dir.cwd().deleteFile(io, path);
            }
            const new = setHidden(sa, data, !on) catch |e| break :blk e;
            break :blk apps.write(io, dir, path, new);
        };
        r catch |e| p.say("Could not change {s}: {t}.", .{ it.name, e });
        p.scan(app);
    }

    /// Adds the installed application `n` of the Default Apps page's list,
    /// as GNOME's Tweaks adds one: a copy of its desktop file.
    fn addApp(p: *Page, app: *App, n: usize) void {
        const e = app.apps.entries.items[n];
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const io = app.store.io;
        p.status = "";
        const r: anyerror!void = blk: {
            const dir = userDir(app, sa) catch |err| break :blk err;
            const data = Io.Dir.cwd().readFileAlloc(io, e.path, sa, .limited(1 << 20)) catch |err| break :blk err;
            const new = setHidden(sa, data, false) catch |err| break :blk err;
            break :blk apps.write(io, dir, std.fs.path.join(sa, &.{ dir, e.id }) catch |err| break :blk err, new);
        };
        r catch |err| p.say("Could not add {s}: {t}.", .{ e.name, err });
        p.adding = false;
        p.scan(app);
        p.select(e.id);
    }

    /// Adds a command typed in, run through sh, in a file named after
    /// its program.
    fn addCommand(p: *Page, app: *App) void {
        const cmd = std.mem.trim(u8, p.command.text.items, " \t");
        if (cmd.len == 0) return;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const io = app.store.io;
        p.status = "";
        var file: []const u8 = "";
        const r: anyerror!void = blk: {
            const dir = userDir(app, sa) catch |e| break :blk e;
            // The program's name, kept to letters, digits, - and _.
            const word = cmd[0 .. std.mem.indexOfAny(u8, cmd, " \t") orelse cmd.len];
            var slug: std.ArrayList(u8) = .empty;
            for (std.fs.path.basename(word)) |ch| slug.append(sa, if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_') ch else '-') catch |e| break :blk e;
            var n: usize = 1;
            while (true) : (n += 1) {
                file = (if (n == 1) std.fmt.allocPrint(sa, "waystep-{s}.desktop", .{slug.items}) else std.fmt.allocPrint(sa, "waystep-{s}-{d}.desktop", .{ slug.items, n })) catch |e| break :blk e;
                const path = std.fs.path.join(sa, &.{ dir, file }) catch |e| break :blk e;
                Io.Dir.cwd().access(io, path, .{}) catch break;
            }
            var name: std.ArrayList(u8) = .empty;
            for (cmd) |ch| switch (ch) {
                '\\' => name.appendSlice(sa, "\\\\") catch |e| break :blk e,
                '\n', '\r' => name.append(sa, ' ') catch |e| break :blk e,
                else => name.append(sa, ch) catch |e| break :blk e,
            };
            const exec = execFor(sa, cmd) catch |e| break :blk e;
            const data = std.fmt.allocPrint(sa, "[Desktop Entry]\nType=Application\nName={s}\nExec={s}\n", .{ name.items, exec }) catch |e| break :blk e;
            break :blk apps.write(io, dir, std.fs.path.join(sa, &.{ dir, file }) catch |e| break :blk e, data);
        };
        r catch |e| p.say("Could not add the command: {t}.", .{e});
        p.command.setText(gpa, "") catch {};
        p.adding = false;
        p.scan(app);
        p.select(file);
    }

    fn select(p: *Page, file: []const u8) void {
        for (p.items.items, 0..) |it, i| if (std.mem.eql(u8, it.file, file)) {
            p.item_list.selected = i;
        };
    }

    /// Deletes entry `i`, the user's own with no system file under it.
    fn remove(p: *Page, app: *App, i: usize) void {
        const it = p.items.items[i];
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        p.status = "";
        const path = std.fs.path.join(fba.allocator(), &.{ userDir(app, fba.allocator()) catch return, it.file }) catch return;
        Io.Dir.cwd().deleteFile(app.store.io, path) catch |e| p.say("Could not remove {s}: {t}.", .{ it.name, e });
        p.scan(app);
    }

    /// The applications to add, by name, as the Default Apps page found
    /// them, without the ones menus hide.
    fn listChoices(p: *Page, app: *App) void {
        p.choices.clearRetainingCapacity();
        for (app.apps.entries.items, 0..) |e, n| if (!e.no_display) p.choices.append(gpa, n) catch {};
        std.mem.sort(usize, p.choices.items, app, struct {
            fn lt(a: *App, x: usize, y: usize) bool {
                return std.ascii.lessThanIgnoreCase(a.apps.entries.items[x].name, a.apps.entries.items[y].name);
            }
        }.lt);
        p.filter(app);
    }

    fn filter(p: *Page, app: *App) void {
        const q = std.mem.trim(u8, p.search.text.items, " \t");
        p.shown.clearRetainingCapacity();
        for (p.choices.items) |n| {
            if (q.len == 0 or std.ascii.findIgnoreCase(app.apps.entries.items[n].name, q) != null) p.shown.append(gpa, n) catch {};
        }
        p.choice_list = .{ .selected = if (p.shown.items.len > 0) 0 else null };
    }

    // ---- the background services ----

    /// A private connection to the session bus, where the systemd user
    /// manager is.
    fn sessionBus() ?*c.DBusConnection {
        return c.dbus_bus_get_private(c.DBUS_BUS_SESSION, null);
    }

    fn closeBus(conn: *c.DBusConnection) void {
        c.dbus_connection_close(conn);
        c.dbus_connection_unref(conn);
    }

    fn managerCall(method: [*:0]const u8) ?*c.DBusMessage {
        return c.dbus_message_new_method_call("org.freedesktop.systemd1", "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager", method);
    }

    fn appendStrings(it: *c.DBusMessageIter, strings: []const [*:0]const u8) void {
        var arr: c.DBusMessageIter = undefined;
        _ = c.dbus_message_iter_open_container(it, c.DBUS_TYPE_ARRAY, "s", &arr);
        for (strings) |s| dbus.appendBasic(&arr, c.DBUS_TYPE_STRING, s);
        _ = c.dbus_message_iter_close_container(it, &arr);
    }

    fn appendBool(it: *c.DBusMessageIter, v: bool) void {
        var b: c.dbus_bool_t = @intFromBool(v);
        _ = c.dbus_message_iter_append_basic(it, c.DBUS_TYPE_BOOLEAN, @ptrCast(&b));
    }

    /// Lists the user units wanted by WayStep's session target, from
    /// every unit file the user manager knows.
    fn scanServices(p: *Page, app: *App) void {
        for (p.services.items) |s| {
            gpa.free(s.unit);
            gpa.free(s.name);
        }
        p.services.clearRetainingCapacity();
        p.systemd = false;
        const conn = sessionBus() orelse return;
        defer closeBus(conn);
        const m = managerCall("ListUnitFilesByPatterns") orelse return;
        defer c.dbus_message_unref(m);
        var args: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &args);
        appendStrings(&args, &.{});
        appendStrings(&args, &.{"*.service"});
        const reply = c.dbus_connection_send_with_reply_and_block(conn, m, 2000, null) orelse return;
        defer c.dbus_message_unref(reply);
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply, &it) == 0 or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return;
        p.systemd = true;

        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const io = app.store.io;
        const user_wants = std.fs.path.join(sa, &.{ configHome(app, sa) catch return, "systemd/user", session_target ++ ".wants" }) catch return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_STRUCT) : (_ = c.dbus_message_iter_next(&arr)) {
            var st: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&arr, &st);
            const path = dbus.string(&st);
            _ = c.dbus_message_iter_next(&st);
            const state = dbus.string(&st);
            const unit = std.fs.path.basename(path);
            // Templates, masked units and generated ones are not turned on
            // by the user.
            if (std.mem.endsWith(u8, unit, "@.service")) continue;
            if (std.mem.eql(u8, state, "masked") or std.mem.eql(u8, state, "generated") or std.mem.eql(u8, state, "transient")) continue;
            const data = Io.Dir.cwd().readFileAlloc(io, path, sa, .limited(1 << 20)) catch continue;
            const u = readUnit(data);
            if (!u.wanted) continue;
            const global = for (global_unit_dirs) |dir| {
                const link = std.fs.path.join(sa, &.{ dir, session_target ++ ".wants", unit }) catch continue;
                if (Io.Dir.cwd().access(io, link, .{})) |_| break true else |_| {}
            } else false;
            const mine = if (std.fs.path.join(sa, &.{ user_wants, unit })) |link| if (Io.Dir.cwd().access(io, link, .{})) |_| true else |_| false else |_| false;
            const unit_z = gpa.dupeSentinel(u8, unit, 0) catch continue;
            const name = gpa.dupe(u8, u.description orelse unit) catch {
                gpa.free(unit_z);
                continue;
            };
            p.services.append(gpa, .{ .unit = unit_z, .name = name, .on = global or mine, .global = global }) catch {
                gpa.free(unit_z);
                gpa.free(name);
            };
        }
        std.mem.sort(Service, p.services.items, {}, struct {
            fn lt(_: void, a: Service, b: Service) bool {
                return std.ascii.lessThanIgnoreCase(a.name, b.name);
            }
        }.lt);
    }

    /// Enables or disables service `i` for the user, as `systemctl --user
    /// enable` or `disable` does, then has the manager reload.
    fn setService(p: *Page, app: *App, i: usize, on: bool) void {
        const s = p.services.items[i];
        p.status = "";
        blk: {
            const conn = sessionBus() orelse {
                p.say("Could not reach the systemd user manager.", .{});
                break :blk;
            };
            defer closeBus(conn);
            const m = managerCall(if (on) "EnableUnitFiles" else "DisableUnitFiles") orelse break :blk;
            defer c.dbus_message_unref(m);
            var args: c.DBusMessageIter = undefined;
            c.dbus_message_iter_init_append(m, &args);
            appendStrings(&args, &.{s.unit.ptr});
            appendBool(&args, false);
            if (on) appendBool(&args, false);
            var err: dbus.Error = undefined;
            c.dbus_error_init(@ptrCast(&err));
            defer c.dbus_error_free(@ptrCast(&err));
            const reply = c.dbus_connection_send_with_reply_and_block(conn, m, 5000, @ptrCast(&err)) orelse {
                const msg: []const u8 = if (err.message != null) std.mem.span(err.message) else "no reply";
                p.say("Could not turn {s} {s}: {s}", .{ s.name, if (on) "on" else "off", msg });
                break :blk;
            };
            c.dbus_message_unref(reply);
            const reload = managerCall("Reload") orelse break :blk;
            defer c.dbus_message_unref(reload);
            if (c.dbus_connection_send_with_reply_and_block(conn, reload, 5000, null)) |r| c.dbus_message_unref(r);
        }
        p.scanServices(app);
    }

    // ---- the page ----

    fn rowHeight(u: *const Ui) i32 {
        return @max(u.theme.metrics.row_height, icon_px + 2);
    }

    /// Whether a press in list `r` of `count` rows fell on a row's check
    /// box, which sits at its left, right of the scroller when it shows.
    fn onCheck(u: *const Ui, r: Rect, count: usize, row_h: i32) bool {
        const visible: usize = @intCast(@max(1, @divTrunc(r.h - 4, row_h)));
        const left = r.x + 2 + @as(i32, if (count > visible) ui.scroller_width - 1 else 0);
        return u.pointer.x < left + checkWidth(row_h);
    }

    fn checkWidth(row_h: i32) i32 {
        return 4 + @min(row_h, 20) + 2;
    }

    fn drawCheck(u: *Ui, r: Rect, on: bool, enabled: bool) void {
        const side = @min(r.h, 20);
        ui.look.checkBox(u.canvas(), &u.theme, .{ .x = r.x + 4, .y = r.y + @divTrunc(r.h - side, 2), .w = side, .h = side }, .{ .on = on, .enabled = enabled }, "");
    }

    fn drawItem(p: *Page, u: *Ui, row: Ui.Row) void {
        const it = p.items.items[row.index];
        const r = row.rect;
        drawCheck(u, r, it.on, true);
        var x = r.x + checkWidth(r.h) + 2;
        if (it.icon) |img| {
            const side = @min(icon_px, r.h - 2);
            u.image(img, .{ .x = x, .y = r.y + @divTrunc(r.h - side, 2), .w = side, .h = side });
        }
        x += icon_px + 6;
        const note = if (it.system != null) "For all users" else "";
        const nw = if (note.len > 0) ui.textWidth(u.theme.small, note) + 8 else 0;
        const fh: i32 = @intCast(u.theme.fonts.normal.height);
        u.label(.{ .x = x, .y = r.y + @divTrunc(r.h - fh, 2), .w = r.w - x - nw - 4, .h = fh }, it.name, .{ .color = if (it.on) null else u.theme.palette.secondary });
        if (note.len > 0) u.text(u.theme.small, r.x + r.w - nw, r.y + @divTrunc(r.h - @as(i32, @intCast(u.theme.small.height)), 2), u.theme.palette.secondary, note);
    }

    fn drawService(p: *Page, u: *Ui, row: Ui.Row) void {
        const s = p.services.items[row.index];
        const r = row.rect;
        drawCheck(u, r, s.on, !s.global);
        const x = r.x + checkWidth(r.h) + 2;
        const note: []const u8 = s.unit;
        const nw = ui.textWidth(u.theme.small, note) + 8;
        const fh: i32 = @intCast(u.theme.fonts.normal.height);
        u.label(.{ .x = x, .y = r.y + @divTrunc(r.h - fh, 2), .w = r.w - x - nw - 4, .h = fh }, s.name, .{});
        u.text(u.theme.small, r.x + r.w - nw, r.y + @divTrunc(r.h - @as(i32, @intCast(u.theme.small.height)), 2), u.theme.palette.secondary, note);
    }

    fn drawChoice(ctx: *const ChoiceRows, u: *Ui, row: Ui.Row) void {
        const e = ctx.app.apps.entries.items[ctx.p.shown.items[row.index]];
        const fh: i32 = @intCast(u.theme.fonts.normal.height);
        u.label(.{ .x = row.rect.x + 4, .y = row.rect.y + @divTrunc(row.rect.h - fh, 2), .w = row.rect.w - 8, .h = fh }, e.name, .{});
    }

    const ChoiceRows = struct { p: *Page, app: *App };

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        const small = u.theme.small;
        const row_h = rowHeight(u);
        const sel: ?Item = if (p.item_list.selected) |i| if (i < p.items.items.len) p.items.items[i] else null else null;

        var l = try u.layout(area, .{ .spacing = .wide });
        const items_group = try l.group(l.root, .{ .expand = true });
        const intro = "These open when you log in. Turn one off to keep it from opening without removing it.";
        const intro_label = try l.wrapLabel(items_group, intro, .small, .{});
        const item_list = try l.leaf(items_group, .{ .min = 12 * u.theme.metrics.line_height }, .{ .min = 3 * row_h + 4, .pref = 7 * row_h + 4 }, .{ .expand = true });
        var detail_buf: [320]u8 = undefined;
        const detail = if (sel) |it| shownCommand(&detail_buf, it.exec) else "";
        const detail_label = try l.wrapLabel(items_group, detail, .small, .{});
        const buttons = try l.row(items_group, .{ .spacing = .half });
        const add = try l.button(buttons, "Add\u{2026}", .{ .min_width = 96 });
        const del = try l.button(buttons, "Remove", .{ .min_width = 96 });
        _ = try l.glue(buttons);

        // The Add panel: an application, or a command.
        var panel_search: ui.Layout.Handle = undefined;
        var panel_list: ui.Layout.Handle = undefined;
        var panel_add: ui.Layout.Handle = undefined;
        var panel_cancel: ui.Layout.Handle = undefined;
        var panel_cmd_label: ui.Layout.Handle = undefined;
        var panel_cmd: ui.Layout.Handle = undefined;
        var panel_add_cmd: ui.Layout.Handle = undefined;
        // The panel as laid out: Add opens it from the next pass.
        const adding = p.adding;
        if (adding) {
            const panel = try l.column(items_group, .{ .spacing = .half });
            panel_search = try l.field(panel, .{ .expand = true });
            panel_list = try l.list(panel, 6, .{ .expand = true });
            const prow = try l.row(panel, .{ .spacing = .half });
            _ = try l.glue(prow);
            panel_cancel = try l.button(prow, "Cancel", .{ .min_width = 96 });
            panel_add = try l.button(prow, "Add", .{ .min_width = 96 });
            const crow = try l.row(panel, .{ .spacing = .half });
            panel_cmd_label = try l.label(crow, "Or a command", .normal, .{});
            panel_cmd = try l.field(crow, .{ .expand = true });
            panel_add_cmd = try l.button(crow, "Add Command", .{ .min_width = 112 });
        }

        const bg_group = try l.group(l.root, .{});
        const bg_intro = if (!p.systemd)
            "The systemd user manager is not running, so WayStep's session starts no services."
        else if (p.services.items.len == 0)
            "No installed service asks to start with WayStep's session."
        else
            "Services WayStep's session starts, such as the tray. One turned on for all users can only be turned off by an administrator.";
        const bg_intro_label = try l.wrapLabel(bg_group, bg_intro, .small, .{});
        const bg_rows: i32 = @intCast(@min(p.services.items.len, 5));
        const bg_list = if (bg_rows > 0) try l.leaf(bg_group, .{ .min = 12 * u.theme.metrics.line_height }, .fixed(bg_rows * row_h + 4), .{ .expand = true }) else null;

        const note = if (p.status.len > 0) p.status else "Changes take effect the next time you log in.";
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();

        // Painted and handled.
        u.frameBox(l.rect(items_group), "Open at Login");
        u.label(l.rect(intro_label), intro, .{ .font = small, .wrap = true });
        const lr = l.rect(item_list);
        const res = u.list(Id.of("li-items", 0), lr, p.items.items.len, &p.item_list, Ui.delegate(p, drawItem), .{ .row_height = row_h });
        if (p.items.items.len == 0) u.label(.{ .x = lr.x, .y = lr.y + @divTrunc(lr.h - u.theme.metrics.line_height, 2), .w = lr.w, .h = u.theme.metrics.line_height }, "Nothing opens at login.", .{ .alignment = .center, .color = u.theme.palette.secondary });
        if (res.clicked and onCheck(u, lr, p.items.items.len, row_h)) if (p.item_list.selected) |i| p.setOn(app, i, !p.items.items[i].on);
        u.label(l.rect(detail_label), detail, .{ .font = small, .wrap = true, .color = u.theme.palette.secondary });
        if (u.button(Id.of("li-add", 0), l.rect(add), "Add\u{2026}", .{ .enabled = !p.adding })) {
            p.adding = true;
            p.search.setText(gpa, "") catch {};
            p.listChoices(app);
            u.focus = Id.of("li-search", 0);
        }
        const removable = if (sel) |it| it.user and it.system == null else false;
        if (u.button(Id.of("li-remove", 0), l.rect(del), "Remove", .{ .enabled = removable and !p.adding })) p.remove(app, p.item_list.selected.?);
        if (adding) {
            if (try u.textField(Id.of("li-search", 0), &p.search, l.rect(panel_search), .{ .placeholder = "Search applications" }) == .edited) p.filter(app);
            const rows: ChoiceRows = .{ .p = p, .app = app };
            const cres = u.list(Id.of("li-choices", 0), l.rect(panel_list), p.shown.items.len, &p.choice_list, Ui.delegate(&rows, drawChoice), .{});
            const chosen = if (p.choice_list.selected) |i| if (i < p.shown.items.len) p.shown.items[i] else null else null;
            if (u.button(Id.of("li-cancel", 0), l.rect(panel_cancel), "Cancel", .{})) p.adding = false;
            if (chosen) |n| if (u.button(Id.of("li-add-app", 0), l.rect(panel_add), "Add", .{}) or cres.double_clicked) p.addApp(app, n);
            if (chosen == null) _ = u.button(Id.of("li-add-app", 0), l.rect(panel_add), "Add", .{ .enabled = false });
            u.label(l.rect(panel_cmd_label), "Or a command", .{});
            const cmd_res = try u.textField(Id.of("li-command", 0), &p.command, l.rect(panel_cmd), .{ .placeholder = "Such as syncthing serve" });
            const has_cmd = std.mem.trim(u8, p.command.text.items, " \t").len > 0;
            if (u.button(Id.of("li-add-command", 0), l.rect(panel_add_cmd), "Add Command", .{ .enabled = has_cmd }) or cmd_res == .submitted) p.addCommand(app);
        }

        u.frameBox(l.rect(bg_group), "Allow in the Background");
        u.label(l.rect(bg_intro_label), bg_intro, .{ .font = small, .wrap = true });
        if (bg_list) |h| {
            const br = l.rect(h);
            const bres = u.list(Id.of("li-services", 0), br, p.services.items.len, &p.service_list, Ui.delegate(p, drawService), .{ .row_height = row_h });
            if (bres.clicked and onCheck(u, br, p.services.items.len, row_h)) if (p.service_list.selected) |i| {
                const s = p.services.items[i];
                if (!s.global) p.setService(app, i, !s.on);
            };
        }
        u.label(l.rect(note_label), note, .{ .font = small, .wrap = true, .color = if (p.failed and p.status.len > 0) error_color else null });
    }
};

test "turning an entry off and on keeps the rest of its file" {
    const t = std.testing;
    const a = t.allocator;
    const before = "# comment\n[Desktop Entry]\nType=Application\nName=Foo\nX-GNOME-Autostart-enabled=false\nExec=foo\nHidden = false\n\n[Desktop Action new]\nHidden=keep\n";
    const off = try setHidden(a, before, true);
    defer a.free(off);
    try t.expectEqualStrings("# comment\n[Desktop Entry]\nHidden=true\nType=Application\nName=Foo\nExec=foo\n\n[Desktop Action new]\nHidden=keep\n", off);
    const on = try setHidden(a, off, false);
    defer a.free(on);
    try t.expectEqualStrings("# comment\n[Desktop Entry]\nType=Application\nName=Foo\nExec=foo\n\n[Desktop Action new]\nHidden=keep\n", on);
    try t.expectError(error.NoDesktopEntry, setHidden(a, "[Other]\nHidden=true\n", true));
}

test "a command is quoted for sh in Exec" {
    const t = std.testing;
    const a = t.allocator;
    const exec = try execFor(a, "echo \"$HOME\" `id` 50% \\ done");
    defer a.free(exec);
    try t.expectEqualStrings("sh -c \"echo \\\\\"\\\\$HOME\\\\\" \\\\`id\\\\` 50%% \\\\\\\\ done\"", exec);
}

test "a unit is wanted by the session target" {
    const t = std.testing;
    const u = readUnit("[Unit]\nDescription=Tray\n[Service]\nDescription=no\n[Install]\nWantedBy=default.target  waystep-session.target\n");
    try t.expect(u.wanted);
    try t.expectEqualStrings("Tray", u.description.?);
    try t.expect(!readUnit("[Unit]\nWantedBy=waystep-session.target\n[Install]\nWantedBy=waystep-session.target.wants\n").wanted);
}
