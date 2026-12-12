//! Default Apps: the applications that open web links, mail, folders and
//! files, and the terminal, as GNOME's Default Apps and macOS's settings
//! choose them. The choices are the freedesktop ones every desktop reads:
//! [Default Applications] in the user's mimeapps.list, and the default
//! terminal specification's xdg-terminals.list. waystep-default, which
//! WayStep's menus and Dock run, reads both; xdg-open and the desktop
//! portal read mimeapps.list.

const std = @import("std");
const toolkit = @import("toolkit");
const xdgmenu = toolkit.xdgmenu;
const default = toolkit.tools.default;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const Io = std.Io;

const gpa = std.heap.c_allocator;

/// A default to choose: the MIME types it sets, most important first, or
/// the terminal.
const Role = struct { label: []const u8, mimes: []const []const u8 = &.{}, terminal: bool = false };

const roles = [_]Role{
    // waystep-default asks for https first, then http and text/html.
    .{ .label = "Web browser", .mimes = &.{ "x-scheme-handler/https", "x-scheme-handler/http", "text/html" } },
    .{ .label = "Mail", .mimes = &.{"x-scheme-handler/mailto"} },
    .{ .label = "Files", .mimes = &.{"inode/directory"} },
    .{ .label = "Terminal", .terminal = true },
    .{ .label = "Text editor", .mimes = &.{"text/plain"} },
    .{ .label = "Pictures", .mimes = &.{ "image/png", "image/jpeg", "image/gif", "image/webp" } },
    .{ .label = "Music", .mimes = &.{ "audio/mpeg", "audio/flac", "audio/ogg", "audio/x-vorbis+ogg" } },
    .{ .label = "Video", .mimes = &.{ "video/mp4", "video/webm", "video/x-matroska" } },
    .{ .label = "PDF documents", .mimes = &.{"application/pdf"} },
};

/// An installed application: its desktop file ID and what it declares.
const Entry = struct {
    id: []const u8,
    name: []const u8,
    mime_type: []const u8,
    categories: []const u8,
    no_display: bool,
};

const RoleState = struct {
    /// Indexes in `entries` of the applications offered.
    cands: std.ArrayList(usize) = .empty,
    /// The pop-up's items: "Not set" (or "Automatic"), then `cands`.
    names: std.ArrayList([]const u8) = .empty,
    /// 0 when nothing is set, else 1 + the index in `cands`.
    sel: usize = 0,
    /// The file the default comes from, when it is not the user's own.
    source: ?[]const u8 = null,
};

fn listHas(list: []const u8, item: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ';');
    while (it.next()) |x| if (std.mem.eql(u8, std.mem.trim(u8, x, " \t"), item)) return true;
    return false;
}

/// The key of a "key=value" line, trimmed; null for other lines.
fn keyOf(line: []const u8) ?[]const u8 {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    return std.mem.trim(u8, line[0..eq], " \t\r");
}

/// `data`, a mimeapps.list, with each of `mimes` in [Default
/// Applications] set to `id`, or removed when `id` is null. New entries
/// go first in the group; the rest of the file is kept as it is.
pub fn setDefaults(alloc: std.mem.Allocator, data: []const u8, mimes: []const []const u8, id: ?[]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var in_group = false;
    var found = false;
    var first = true;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len > 0 and t[0] == '[') {
            in_group = std.mem.eql(u8, t, "[Default Applications]");
        } else if (in_group and t.len > 0 and t[0] != '#') {
            if (keyOf(t)) |k| if (for (mimes) |m| {
                if (std.mem.eql(u8, k, m)) break true;
            } else false) continue;
        }
        if (!first) try out.append(alloc, '\n');
        first = false;
        try out.appendSlice(alloc, line);
        if (in_group and !found) {
            found = true;
            if (id) |i| for (mimes) |m| try out.print(alloc, "\n{s}={s};", .{ m, i });
        }
    }
    if (!found) if (id) |i| {
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(alloc, '\n');
        if (out.items.len > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, "[Default Applications]\n");
        for (mimes) |m| try out.print(alloc, "{s}={s};\n", .{ m, i });
    };
    return out.toOwnedSlice(alloc);
}

/// The desktop file ID an xdg-terminals.list line names, and whether it
/// excludes it ("-ID"); null for blank lines and comments.
fn terminalLine(line: []const u8) ?struct { id: []const u8, exclude: bool } {
    var id = std.mem.trim(u8, line, " \t\r");
    if (id.len == 0 or id[0] == '#') return null;
    const exclude = id[0] == '-';
    if (id[0] == '-' or id[0] == '+') id = id[1..];
    if (std.mem.indexOfScalar(u8, id, ':')) |colon| id = id[0..colon];
    return .{ .id = id, .exclude = exclude };
}

/// `data`, an xdg-terminals.list, with `id` first and any other mention
/// of it (an exclusion included) gone; with `id` null, without any
/// terminal it chooses, so the next list or WayStep's own order decides.
/// Comments and exclusions of other terminals stay.
pub fn setTerminal(alloc: std.mem.Allocator, data: []const u8, id: ?[]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (id) |i| try out.print(alloc, "{s}\n", .{i});
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (terminalLine(line)) |l| {
            if (id) |i| {
                if (std.mem.eql(u8, l.id, i)) continue;
            } else if (!l.exclude) continue;
        } else if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        try out.print(alloc, "{s}\n", .{line});
    }
    return out.toOwnedSlice(alloc);
}

pub const Page = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    entries: std.ArrayList(Entry) = .empty,
    /// Desktop file IDs to indexes in `entries`.
    by_id: std.StringHashMapUnmanaged(usize) = .empty,
    states: [roles.len]RoleState = @splat(.{}),
    status: []const u8 = "",

    pub fn init(app: *App) Page {
        var p: Page = .{};
        p.scan(app);
        for (0..roles.len) |i| p.resolve(app, i);
        return p;
    }

    /// Reads the installed applications, a user's copy hiding the
    /// system's, as the menus do.
    fn scan(p: *Page, app: *App) void {
        const ar = p.arena.allocator();
        const dirs = xdgmenu.applicationDirs(ar, app.store.env, app.store.home()) catch return;
        const locale = xdgmenu.Locale.fromEnv(app.store.env);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        for (dirs) |d| p.scanDir(app, d, "", 0, locale, &seen);
    }

    fn scanDir(p: *Page, app: *App, dir: []const u8, prefix: []const u8, depth: u32, locale: xdgmenu.Locale, seen: *std.StringHashMapUnmanaged(void)) void {
        if (depth > 4) return;
        const ar = p.arena.allocator();
        const io = app.store.io;
        var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
        defer d.close(io);
        const path_env = app.store.env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
        var it = d.iterate();
        while (it.next(io) catch null) |de| {
            if (de.name.len == 0 or de.name[0] == '.') continue;
            const full = std.fs.path.join(ar, &.{ dir, de.name }) catch continue;
            var kind = de.kind;
            if (kind == .sym_link or kind == .unknown) kind = (Io.Dir.cwd().statFile(io, full, .{}) catch continue).kind;
            if (kind == .directory) {
                const sub = std.mem.concat(ar, u8, &.{ prefix, de.name, "-" }) catch continue;
                p.scanDir(app, full, sub, depth + 1, locale, seen);
                continue;
            }
            if (kind != .file or !std.mem.endsWith(u8, de.name, ".desktop")) continue;
            const id = std.mem.concat(ar, u8, &.{ prefix, de.name }) catch continue;
            // The first file with an ID hides the others, even when it
            // is hidden itself.
            if ((seen.getOrPut(gpa, id) catch continue).found_existing) continue;
            const data = Io.Dir.cwd().readFileAlloc(io, full, ar, .limited(1 << 20)) catch continue;
            const e = (xdgmenu.parse(ar, data, locale) catch continue) orelse continue;
            if (!std.mem.eql(u8, e.type, "Application") or e.hidden or e.exec == null) continue;
            if (e.try_exec) |prog| if (!xdgmenu.findInPath(path_env, prog)) continue;
            p.by_id.put(gpa, id, p.entries.items.len) catch continue;
            p.entries.append(gpa, .{
                .id = id,
                .name = e.name orelse id,
                .mime_type = e.mime_type,
                .categories = e.categories,
                .no_display = e.no_display,
            }) catch {};
        }
    }

    /// The user's configuration directory. Allocated in the page's arena.
    fn configHome(p: *Page, app: *App) ![]const u8 {
        if (app.store.env.get("XDG_CONFIG_HOME")) |d| if (d.len > 0 and d[0] == '/') return d;
        return std.fs.path.join(p.arena.allocator(), &.{ app.store.home(), ".config" });
    }

    /// Finds role `i`'s current default, as waystep-default finds it,
    /// and the applications offered for it.
    fn resolve(p: *Page, app: *App, i: usize) void {
        const role = roles[i];
        const st = &p.states[i];
        st.cands.clearRetainingCapacity();
        st.names.clearRetainingCapacity();
        st.sel = 0;
        st.source = null;

        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const cur_default = p.currentDefault(app, sa, role) catch null;
        if (cur_default) |cur| if (!std.mem.startsWith(u8, cur.file, p.configHome(app) catch "")) {
            st.source = p.arena.allocator().dupe(u8, cur.file) catch null;
        };

        for (p.entries.items, 0..) |e, n| {
            const fits = if (role.terminal)
                listHas(e.categories, "TerminalEmulator")
            else for (role.mimes) |m| {
                if (listHas(e.mime_type, m)) break true;
            } else false;
            // An application menus hide is offered only when it is the
            // default already.
            const is_current = if (cur_default) |cur| cur.entry == n else false;
            if ((fits and !e.no_display) or is_current) st.cands.append(gpa, n) catch {};
        }
        std.mem.sort(usize, st.cands.items, p, struct {
            fn lt(pg: *Page, a: usize, b: usize) bool {
                return std.ascii.lessThanIgnoreCase(pg.entries.items[a].name, pg.entries.items[b].name);
            }
        }.lt);
        st.names.append(gpa, if (role.terminal) "Automatic" else "Not set") catch {};
        for (st.cands.items, 0..) |n, k| {
            st.names.append(gpa, p.entries.items[n].name) catch {};
            if (cur_default) |cur| if (cur.entry == n) {
                st.sel = k + 1;
            };
        }
    }

    const Current = struct { entry: usize, file: []const u8 };

    /// The installed application the lists choose for `role`, and the
    /// list that chose it.
    fn currentDefault(p: *Page, app: *App, sa: std.mem.Allocator, role: Role) !?Current {
        const env = app.store.env;
        const home = app.store.home();
        const io = app.store.io;
        if (role.terminal) {
            for (try default.terminalsFiles(sa, env, home)) |file| {
                const data = Io.Dir.cwd().readFileAlloc(io, file, sa, .limited(1 << 20)) catch continue;
                var lines = std.mem.splitScalar(u8, data, '\n');
                while (lines.next()) |line| {
                    const l = terminalLine(line) orelse continue;
                    if (l.exclude) continue;
                    if (p.by_id.get(l.id)) |n| return .{ .entry = n, .file = file };
                }
            }
            return null;
        }
        const files = try default.mimeappsFiles(sa, env, home, try xdgmenu.applicationDirs(sa, env, home));
        for (role.mimes) |m| for (files) |file| {
            const data = Io.Dir.cwd().readFileAlloc(io, file, sa, .limited(1 << 20)) catch continue;
            var ids = std.mem.tokenizeScalar(u8, default.defaultsFor(data, m) orelse continue, ';');
            while (ids.next()) |raw| {
                if (p.by_id.get(std.mem.trim(u8, raw, " \t"))) |n| return .{ .entry = n, .file = file };
            }
        };
        return null;
    }

    /// Sets role `i` to its pop-up's choice in the user's own list.
    fn choose(p: *Page, app: *App, i: usize) void {
        const role = roles[i];
        const st = &p.states[i];
        const id: ?[]const u8 = if (st.sel == 0) null else p.entries.items[st.cands.items[st.sel - 1]].id;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const io = app.store.io;
        const dir = p.configHome(app) catch return;
        const name = if (role.terminal) "xdg-terminals.list" else "mimeapps.list";
        const path = std.fs.path.join(sa, &.{ dir, name }) catch return;
        const old = Io.Dir.cwd().readFileAlloc(io, path, sa, .limited(1 << 20)) catch "";
        const new = (if (role.terminal) setTerminal(sa, old, id) else setDefaults(sa, old, role.mimes, id)) catch return;
        p.status = "";
        write(io, dir, path, new) catch {
            p.status = "Could not save the default application.";
        };
        p.resolve(app, i);
        // Another list wins over the user's, such as a desktop's own.
        if (id != null and p.states[i].source != null and p.status.len == 0)
            p.status = "Another list on this system takes precedence over this choice.";
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        const intro = "The applications WayStep's menus and Dock open, and that other programs use to open links and files.";
        const intro_h = @max(30, u.wrapHeight(u.theme.small, area.w, intro));
        u.label(.{ .x = area.x, .y = area.y, .w = area.w, .h = intro_h }, intro, .{ .font = u.theme.small, .wrap = true });
        const y0 = area.y + intro_h + 8;
        // The labels in a column as wide as the widest; the note after the
        // pop-up as wide as its text, the pop-up narrower if need be.
        var labels: [roles.len][]const u8 = undefined;
        for (roles, 0..) |role, i| labels[i] = role.label;
        const fx = area.x + @max(136, u.labelsWidth(&labels) + 6);
        const note_w = u.labelWidth(u.theme.small, "No installed application");
        const pw = @max(160, @min(260, area.x + area.w - 12 - note_w - fx));
        const nx = fx + pw + 12;
        const field_h = u.theme.metrics.field_height;
        const label_dy = @divTrunc(field_h - u.theme.metrics.line_height, 2);
        const note_dy = @divTrunc(field_h - u.theme.metrics.small_height, 2);
        for (roles, 0..) |role, i| {
            const y = y0 + @as(i32, @intCast(i)) * (field_h + 10);
            const st = &p.states[i];
            u.label(.{ .x = area.x, .y = y + label_dy, .w = fx - 6 - area.x, .h = u.theme.metrics.line_height }, role.label, .{});
            if (try u.popUp(Id.of("app-role", i), .{ .x = fx, .y = y, .w = pw, .h = field_h }, &st.sel, .{ .items = st.names.items, .enabled = st.names.items.len > 1 })) p.choose(app, i);
            if (st.names.items.len <= 1)
                u.label(.{ .x = nx, .y = y + note_dy, .w = area.x + area.w - nx, .h = u.theme.metrics.small_height }, "No installed application", .{ .font = u.theme.small, .color = u.theme.palette.dark_gray })
            else if (st.source) |s|
                u.label(.{ .x = nx, .y = y + note_dy, .w = area.x + area.w - nx, .h = u.theme.metrics.small_height }, std.fs.path.basename(s), .{ .font = u.theme.small, .color = u.theme.palette.dark_gray });
        }
        if (p.status.len > 0) {
            const status_h = u.wrapHeight(u.theme.small, area.w, p.status);
            u.label(.{ .x = area.x, .y = area.y + area.h - status_h, .w = area.w, .h = status_h }, p.status, .{ .font = u.theme.small, .wrap = true, .color = .{ .r = 0x90, .g = 0, .b = 0 } });
        }
    }
};

/// Writes `data` to `path` in `dir` through a temporary file.
pub fn write(io: Io, dir: []const u8, path: []const u8, data: []const u8) !void {
    Io.Dir.cwd().createDirPath(io, dir) catch {};
    var buf: [4096]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&buf, "{s}.tmp", .{path});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = data });
    try Io.Dir.rename(Io.Dir.cwd(), tmp, Io.Dir.cwd(), path, io);
}

test "setting a default keeps the rest of mimeapps.list" {
    const t = std.testing;
    const a = t.allocator;
    const before =
        \\[Added Associations]
        \\text/html=old.desktop;
        \\
        \\[Default Applications]
        \\x-scheme-handler/http=old.desktop;
        \\image/png=viewer.desktop;
        \\text/html = old.desktop;
        \\
    ;
    const after = try setDefaults(a, before, &.{ "text/html", "x-scheme-handler/http" }, "new.desktop");
    defer a.free(after);
    try t.expectEqualStrings(
        \\[Added Associations]
        \\text/html=old.desktop;
        \\
        \\[Default Applications]
        \\text/html=new.desktop;
        \\x-scheme-handler/http=new.desktop;
        \\image/png=viewer.desktop;
        \\
    , after);
    // Not set: the keys go, the group stays.
    const cleared = try setDefaults(a, after, &.{ "text/html", "x-scheme-handler/http" }, null);
    defer a.free(cleared);
    try t.expectEqualStrings("[Added Associations]\ntext/html=old.desktop;\n\n[Default Applications]\nimage/png=viewer.desktop;\n", cleared);
    // No group yet, and no final newline.
    const added = try setDefaults(a, "[Added Associations]\na/b=x.desktop;", &.{"inode/directory"}, "fm.desktop");
    defer a.free(added);
    try t.expectEqualStrings("[Added Associations]\na/b=x.desktop;\n\n[Default Applications]\ninode/directory=fm.desktop;\n", added);
}

test "choosing a terminal puts it first in xdg-terminals.list" {
    const t = std.testing;
    const a = t.allocator;
    const before = "# mine\nfoot.desktop\n-kitty.desktop\n+kitty.desktop:new-window\n\nalacritty.desktop\n";
    const after = try setTerminal(a, before, "kitty.desktop");
    defer a.free(after);
    try t.expectEqualStrings("kitty.desktop\n# mine\nfoot.desktop\nalacritty.desktop\n", after);
    // Automatic: the terminals listed go; comments and exclusions stay.
    const auto = try setTerminal(a, "# mine\nfoot.desktop\n-xterm.desktop\n", null);
    defer a.free(auto);
    try t.expectEqualStrings("# mine\n-xterm.desktop\n", auto);
}
