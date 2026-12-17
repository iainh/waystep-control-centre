//! Users & Groups: as macOS's Users & Groups and GNOME's Users panel,
//! through AccountsService (org.freedesktop.Accounts): the people who
//! use this computer, with their pictures, full names and whether they
//! are administrators; adding a user, with a password AccountsService is
//! given as a crypt(3) hash, as GNOME gives it; deleting one, keeping or
//! deleting their home folder; and making another user an administrator
//! or a standard user. You cannot delete yourself or demote the last
//! administrator. Your own picture, name and password are on the Account
//! page. Each change asks polkit, so the session's polkit agent may ask
//! for an administrator's password; the page keeps drawing while it does.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const dbus = @import("../dbus.zig");
const sysbus = @import("../sysbus.zig");

const gpa = std.heap.c_allocator;
const error_color: ui.Color = .{ .r = 0x90, .g = 0, .b = 0 };

const service = "org.freedesktop.Accounts";
const object = "/org/freedesktop/Accounts";
const user_iface = "org.freedesktop.Accounts.User";
/// A user's picture in the list, in logical pixels.
const face_side = 32;
/// AccountsService's account types.
const standard = 0;
const administrator = 1;
const type_names = [_][]const u8{ "Standard", "Administrator" };

pub const User = struct {
    path: [:0]u8,
    uid: u64 = 0,
    name: []u8 = &.{},
    real: []u8 = &.{},
    kind: i32 = standard,
    picture: ?*raster.Image = null,
    /// GetAll has answered.
    known: bool = false,

    fn deinit(u: *User) void {
        gpa.free(u.path);
        gpa.free(u.name);
        gpa.free(u.real);
        if (u.picture) |img| img.release();
    }

    fn shown(u: *const User) []const u8 {
        return if (u.real.len > 0) u.real else u.name;
    }
};

/// What a reply answers; `list` and `user` replies carry the list's
/// generation, so those of a list read before are dropped.
const Tag = enum(u8) { list, user, create, password, delete, kind };

fn tagOf(t: Tag, gen: u16, i: usize) u32 {
    return @as(u32, @intFromEnum(t)) << 24 | @as(u32, gen) << 8 | @as(u32, @intCast(i & 0xff));
}

const Panel = enum { none, add, delete };

pub const Page = struct {
    bus: *sysbus.Bus,
    me: u64,
    state: enum { unknown, running, absent } = .unknown,
    asked: bool = false,
    gen: u16 = 0,
    users: std.ArrayList(User) = .empty,
    list: Ui.ListState = .{},
    /// The user selected, kept by uid as the list's order changes.
    selected: ?u64 = null,
    panel: Panel = .none,
    /// A change waiting for AccountsService, perhaps for a password.
    busy: bool = false,
    // Add User.
    full: ui.TextField,
    login: ui.TextField,
    /// The account name was typed, so it no longer follows the full name.
    login_typed: bool = false,
    password: ui.TextField,
    confirm: ui.TextField,
    new_kind: usize = standard,
    /// The new user's password, hashed, until AccountsService has it.
    hash: [c.CRYPT_OUTPUT_SIZE]u8 = undefined,
    hash_len: usize = 0,
    // Delete User.
    deleting: u64 = 0,
    delete_files: bool = false,
    /// The account type being set, for the selected user.
    kind_to: i32 = 0,
    kind_uid: u64 = 0,
    status: []const u8 = "",
    failed: bool = false,
    status_buf: [320]u8 = undefined,
    initial_font: ?*toolkit.font.WMFont = null,

    pub fn init(app: *App) Page {
        const f = app.ui.theme.fonts.normal;
        var p: Page = .{
            .bus = app.sysbus,
            .me = c.getuid(),
            .full = ui.TextField.init(f, .{ .h = 22 }),
            .login = ui.TextField.init(f, .{ .h = 22 }),
            .password = ui.TextField.init(f, .{ .h = 22 }),
            .confirm = ui.TextField.init(f, .{ .h = 22 }),
        };
        p.password.secure = true;
        p.confirm.secure = true;
        p.initial_font = app.ui.theme.fonts.boldOfSize(initialSize(app)) catch null;
        return p;
    }

    pub fn setFonts(p: *Page, app: *App) void {
        for ([_]*ui.TextField{ &p.full, &p.login, &p.password, &p.confirm }) |t| t.setFont(app.ui.theme.fonts.normal);
        if (p.initial_font) |f| f.release();
        p.initial_font = app.ui.theme.fonts.boldOfSize(initialSize(app)) catch null;
    }

    /// The page is shown: the users are read again.
    pub fn enter(p: *Page) void {
        p.asked = false;
    }

    fn refresh(p: *Page) void {
        p.asked = true;
        p.gen +%= 1;
        var call = sysbus.Call.init(service, object, service, "ListCachedUsers") orelse return;
        p.bus.send(&call, false, p, onReply, tagOf(.list, p.gen, 0));
    }

    fn say(p: *Page, msg: []const u8, failed: bool) void {
        p.status = msg;
        p.failed = failed;
    }

    /// A change AccountsService did not make: nothing to say when the
    /// password prompt was dismissed, else why.
    fn refused(p: *Page, r: sysbus.Reply, what: []const u8) void {
        if (r.dismissed()) return;
        p.say(r.explain(&p.status_buf, what), true);
    }

    fn byUid(p: *Page, uid: u64) ?*User {
        for (p.users.items) |*u| if (u.uid == uid and u.known) return u;
        return null;
    }

    fn admins(p: *const Page) usize {
        var n: usize = 0;
        for (p.users.items) |u| n += @intFromBool(u.known and u.kind == administrator);
        return n;
    }

    fn onReply(p: *Page, tag: u32, r: sysbus.Reply) void {
        const kind: Tag = @enumFromInt(tag >> 24);
        const gen: u16 = @truncate(tag >> 8);
        const index: usize = tag & 0xff;
        switch (kind) {
            .list => if (gen == p.gen) p.readList(r),
            .user => if (gen == p.gen and index < p.users.items.len) p.readUser(&p.users.items[index], r),
            .create => {
                var it: c.DBusMessageIter = undefined;
                if (!r.args(&it)) {
                    p.busy = false;
                    p.forgetHash();
                    return p.refused(r, "Could not add the user");
                }
                // The account is made; its password follows.
                var call = sysbus.Call.init(service, dbus.string(&it), user_iface, "SetPassword") orelse {
                    p.busy = false;
                    return p.forgetHash();
                };
                call.string(p.hash[0..p.hash_len]);
                call.string("");
                p.forgetHash();
                p.bus.send(&call, true, p, onReply, tagOf(.password, 0, 0));
            },
            .password => {
                p.busy = false;
                p.refresh();
                if (!r.ok()) {
                    // The account exists either way, so this is said even
                    // when the prompt was dismissed.
                    p.say(r.explain(&p.status_buf, "The user was added, but their password was not set"), true);
                    return;
                }
                p.closePanel();
                p.say("", false);
            },
            .delete => {
                p.busy = false;
                if (!r.ok()) return p.refused(r, "Could not delete the user");
                p.closePanel();
                p.selected = null;
                p.say("", false);
                p.refresh();
            },
            .kind => {
                p.busy = false;
                if (!r.ok()) return p.refused(r, "Could not change the account type");
                if (p.byUid(p.kind_uid)) |u| u.kind = p.kind_to;
                p.say("", false);
            },
        }
    }

    fn readList(p: *Page, r: sysbus.Reply) void {
        var it: c.DBusMessageIter = undefined;
        if (!r.args(&it) or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) {
            p.state = if (r.absent()) .absent else .running;
            return;
        }
        p.state = .running;
        for (p.users.items) |*u| u.deinit();
        p.users.clearRetainingCapacity();
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_OBJECT_PATH and p.users.items.len < 256) : (_ = c.dbus_message_iter_next(&arr)) {
            const path = gpa.dupeSentinel(u8, dbus.string(&arr), 0) catch continue;
            p.users.append(gpa, .{ .path = path }) catch gpa.free(path);
        }
        for (p.users.items, 0..) |u, i| p.bus.getAll(service, u.path, user_iface, p, onReply, tagOf(.user, p.gen, i));
    }

    fn readUser(p: *Page, u: *User, r: sysbus.Reply) void {
        _ = p;
        var it: c.DBusMessageIter = undefined;
        if (!r.args(&it)) return;
        var props = dbus.Props.init(&it) orelse return;
        var key: []const u8 = undefined;
        var v: c.DBusMessageIter = undefined;
        var icon: []const u8 = "";
        var system = false;
        while (props.next(&key, &v)) {
            if (std.mem.eql(u8, key, "Uid")) u.uid = dbus.basic(u64, &v, c.DBUS_TYPE_UINT64) orelse u.uid;
            if (std.mem.eql(u8, key, "UserName")) dbus.setString(&u.name, dbus.string(&v));
            if (std.mem.eql(u8, key, "RealName")) dbus.setString(&u.real, dbus.string(&v));
            if (std.mem.eql(u8, key, "AccountType")) u.kind = dbus.basic(i32, &v, c.DBUS_TYPE_INT32) orelse u.kind;
            if (std.mem.eql(u8, key, "IconFile")) icon = dbus.string(&v);
            if (std.mem.eql(u8, key, "SystemAccount")) system = dbus.boolean(&v, false);
        }
        // AccountsService lists only people's accounts, but says so too.
        if (system) return;
        u.known = true;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{icon}, 0) catch return;
        if (z.len > 0 and c.access(z.ptr, c.R_OK) == 0) u.picture = scaled(z, 2 * face_side) catch null;
    }

    fn forgetHash(p: *Page) void {
        std.crypto.secureZero(u8, &p.hash);
        p.hash_len = 0;
    }

    fn closePanel(p: *Page) void {
        p.panel = .none;
        for ([_]*ui.TextField{ &p.full, &p.login, &p.password, &p.confirm }) |t| {
            std.crypto.secureZero(u8, t.text.items);
            t.setText(gpa, "") catch {};
        }
        p.login_typed = false;
        p.new_kind = standard;
        p.delete_files = false;
    }

    /// Why Add User can't make the account yet, or null when it can:
    /// something still to type, or something typed `wrong`.
    const Problem = struct { text: []const u8, wrong: bool = false };

    fn addProblem(p: *const Page) ?Problem {
        const login = p.login.text.items;
        if (std.mem.trim(u8, p.full.text.items, " ").len == 0) return .{ .text = "Type the person's full name." };
        if (login.len == 0) return .{ .text = "Type an account name." };
        if (!validLogin(login)) return .{ .text = "An account name starts with a lowercase letter, has at most 32 lowercase letters, digits, hyphens and underscores, and no spaces.", .wrong = true };
        var zb: [40]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&zb, "{s}", .{login}, 0) catch return .{ .text = "That account name is too long.", .wrong = true };
        if (c.getpwnam(z.ptr) != null) return .{ .text = "That account name is already taken.", .wrong = true };
        if (p.password.text.items.len == 0) return .{ .text = "Type a password for the new user." };
        if (p.confirm.text.items.len == 0) return .{ .text = "Type the password again to confirm it." };
        if (!std.mem.eql(u8, p.password.text.items, p.confirm.text.items)) return .{ .text = "The passwords do not match.", .wrong = true };
        return null;
    }

    /// CreateUser, then SetPassword with the password's crypt(3) hash.
    fn create(p: *Page) void {
        p.hash_len = hashPassword(p.password.text.items, &p.hash) orelse
            return p.say("Could not make the password's hash: libcrypt has no default method.", true);
        var call = sysbus.Call.init(service, object, service, "CreateUser") orelse return p.forgetHash();
        call.string(p.login.text.items);
        call.string(std.mem.trim(u8, p.full.text.items, " "));
        call.int32(@intCast(p.new_kind));
        p.busy = true;
        p.say("", false);
        p.bus.send(&call, true, p, onReply, tagOf(.create, 0, 0));
    }

    fn delete(p: *Page) void {
        const u = p.byUid(p.deleting) orelse return;
        if (u.uid == p.me) return p.say("You cannot delete your own account.", true);
        if (u.kind == administrator and p.admins() <= 1) return p.say("This is the only administrator, so it cannot be deleted.", true);
        var call = sysbus.Call.init(service, object, service, "DeleteUser") orelse return;
        call.int64(@intCast(u.uid));
        call.boolean(p.delete_files);
        p.busy = true;
        p.say("", false);
        p.bus.send(&call, true, p, onReply, tagOf(.delete, 0, 0));
    }

    fn setKind(p: *Page, u: *User, kind: i32) void {
        if (u.uid == p.me) return p.say("Change your own account type from another administrator's account.", true);
        if (u.kind == administrator and kind != administrator and p.admins() <= 1)
            return p.say("This is the only administrator, so it stays one.", true);
        var call = sysbus.Call.init(service, u.path, user_iface, "SetAccountType") orelse return;
        call.int32(kind);
        p.kind_to = kind;
        p.kind_uid = u.uid;
        p.busy = true;
        p.say("", false);
        p.bus.send(&call, true, p, onReply, tagOf(.kind, 0, 0));
    }

    /// The users in the order shown: you first, then by name.
    fn order(p: *const Page, buf: []usize) []usize {
        var n: usize = 0;
        for (p.users.items, 0..) |u, i| {
            if (!u.known or n == buf.len) continue;
            buf[n] = i;
            n += 1;
        }
        const Ctx = struct {
            p: *const Page,
            fn lt(ctx: @This(), a: usize, b: usize) bool {
                const x = ctx.p.users.items[a];
                const y = ctx.p.users.items[b];
                if ((x.uid == ctx.p.me) != (y.uid == ctx.p.me)) return x.uid == ctx.p.me;
                return std.ascii.lessThanIgnoreCase(x.shown(), y.shown());
            }
        };
        std.mem.sort(usize, buf[0..n], Ctx{ .p = p }, Ctx.lt);
        return buf[0..n];
    }

    fn rowHeight(u: *const Ui) i32 {
        return @max(face_side + 8, u.theme.metrics.line_height + u.theme.metrics.small_height + 8);
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        if (!p.asked and u.painting()) p.refresh();
        switch (p.state) {
            .unknown => return message(app, area, "Asking AccountsService\u{2026}"),
            .absent => return message(app, area, "AccountsService is not installed or not running, so users cannot be added or changed here."),
            .running => {},
        }
        const small = u.theme.small;
        var order_buf: [256]usize = undefined;
        const shown = p.order(&order_buf);
        p.list.selected = null;
        if (p.selected) |uid| for (shown, 0..) |i, row| {
            if (p.users.items[i].uid == uid) p.list.selected = row;
        };
        const sel: ?*User = if (p.list.selected) |row| &p.users.items[shown[row]] else null;
        const sel_me = if (sel) |s| s.uid == p.me else false;

        var l = try u.layout(area, .{ .spacing = .wide });
        const group = try l.group(l.root, .{ .expand = true });
        const row_h = rowHeight(u);
        const list = try l.leaf(group, .{ .min = 12 * u.theme.metrics.line_height }, .{ .min = 3 * row_h + 4, .pref = 6 * row_h + 4 }, .{ .expand = true });
        const buttons = try l.row(group, .{ .spacing = .half });
        const add = try l.button(buttons, "Add User\u{2026}", .{ .min_width = 112 });
        const del = try l.button(buttons, "Delete User\u{2026}", .{ .min_width = 112 });
        _ = try l.glue(buttons);
        // What can be changed of the user selected: your own account on
        // the Account page, another's type here.
        const me_text = "Your picture, name and password are on the Account page.";
        var detail_label: ui.Layout.Handle = undefined;
        var detail: ui.Layout.Handle = undefined;
        if (sel_me) {
            const r = try l.row(group, .{});
            detail_label = try l.wrapLabel(r, me_text, .small, .{ .expand = true });
            detail = try l.button(r, "Open Account", .{ .min_width = 112, .@"align" = .center });
        } else if (sel != null) {
            const f = try l.form(group, .{});
            const fr = try l.formRow(f, "Account type");
            detail_label = fr.label;
            detail = try l.popUp(fr.row, &type_names, .{});
        }

        var add_h: AddLayout = undefined;
        // The panel as laid out: a click below may open one, which shows
        // from the next pass.
        const adding = p.panel == .add;
        const problem = if (adding) p.addProblem() else null;
        const add_text = if (problem) |x| x.text else "The new user can log in at once with this password.";
        if (adding) add_h = try addLayout(&l, add_text);
        var del_h: DeleteLayout = undefined;
        var question_buf: [200]u8 = undefined;
        const victim = if (p.panel == .delete) p.byUid(p.deleting) else null;
        if (p.panel == .delete and victim == null) p.panel = .none;
        const question = if (victim) |v| std.fmt.bufPrint(&question_buf, "Delete \u{201c}{s}\u{201d} ({s})? They can no longer log in.", .{ v.shown(), v.name }) catch "" else "";
        if (victim != null) del_h = try deleteLayout(&l, question);

        const note = if (p.status.len > 0) p.status else if (p.busy) "Waiting for permission\u{2026}" else "Administrators can change the computer's settings and other users' accounts.";
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();

        // Painted and handled.
        u.frameBox(l.rect(group), "Users");
        const res = u.list(Id.of("us-list", 0), l.rect(list), shown.len, &p.list, Ui.delegate(&RowCtx{ .p = p, .shown = shown }, RowCtx.draw), .{ .row_height = row_h });
        if (res.clicked) if (p.list.selected) |row| {
            p.selected = p.users.items[shown[row]].uid;
        };
        const idle = !p.busy and p.panel == .none;
        if (u.button(Id.of("us-add", 0), l.rect(add), "Add User\u{2026}", .{ .enabled = idle })) {
            p.closePanel();
            p.panel = .add;
            p.say("", false);
            u.focus = Id.of("us-full", 0);
        }
        if (u.button(Id.of("us-delete", 0), l.rect(del), "Delete User\u{2026}", .{ .enabled = idle and sel != null and !sel_me })) {
            p.panel = .delete;
            p.deleting = sel.?.uid;
            p.delete_files = false;
            p.say("", false);
        }
        if (sel_me) {
            u.label(l.rect(detail_label), me_text, .{ .font = small, .wrap = true });
            if (u.button(Id.of("us-account", 0), l.rect(detail), "Open Account", .{})) app.show(.account);
        } else if (sel) |s| {
            u.label(l.rect(detail_label), "Account type", .{});
            var k: usize = if (s.kind == administrator) administrator else standard;
            if (try u.popUp(Id.of("us-kind", 0), l.rect(detail), &k, .{ .items = &type_names, .enabled = !p.busy }) and !u.measuring)
                p.setKind(s, @intCast(k));
        }
        if (adding) try p.passAdd(u, &l, add_h, add_text, problem);
        if (victim != null) p.passDelete(u, &l, del_h, question);
        u.label(l.rect(note_label), note, .{ .font = small, .wrap = true, .color = if (p.failed and p.status.len > 0) error_color else null });
    }

    const RowCtx = struct {
        p: *Page,
        shown: []const usize,

        fn draw(ctx: *const RowCtx, u: *Ui, row: Ui.Row) void {
            ctx.p.drawUser(u, row, &ctx.p.users.items[ctx.shown[row.index]]);
        }
    };

    fn drawUser(p: *Page, u: *Ui, row: Ui.Row, user: *const User) void {
        const r = row.rect;
        // As tall as the name and login name beside it, at a larger font.
        const side = std.math.clamp(r.h - 8, face_side, 2 * face_side);
        const face: Rect = .{ .x = 6, .y = @divTrunc(r.h - side, 2), .w = side, .h = side };
        if (user.picture) |img| {
            u.image(img, face);
        } else {
            u.fill(face, u.theme.palette.gray);
            const name = user.shown();
            if (name.len > 0) {
                var buf: [8]u8 = undefined;
                const n = std.unicode.utf8ByteSequenceLength(name[0]) catch 1;
                const letter = std.ascii.upperString(&buf, name[0..@min(n, name.len)]);
                const f = p.initial_font orelse u.theme.fonts.bold;
                const fh: i32 = @intCast(f.height);
                u.text(f, face.x + @divTrunc(face.w - ui.textWidth(f, letter), 2), face.y + @divTrunc(face.h - fh, 2), u.theme.palette.dark_gray, letter);
            }
        }
        const kind = if (user.kind == administrator) "Administrator" else "Standard";
        const kw = ui.textWidth(u.theme.small, kind);
        const x = face.x + side + 10;
        const w = r.w - x - kw - 12;
        const lh = u.theme.metrics.line_height;
        const sh = u.theme.metrics.small_height;
        const top = @divTrunc(r.h - lh - sh, 2);
        var nb: [256]u8 = undefined;
        var title_buf: [256]u8 = undefined;
        const title = if (user.uid == p.me) std.fmt.bufPrint(&title_buf, "{s} (you)", .{user.shown()}) catch user.shown() else user.shown();
        u.label(.{ .x = x - 4, .y = top, .w = w, .h = lh }, ui.fit(u.theme.fonts.bold, title, w - 8, &nb), .{ .font = u.theme.fonts.bold });
        u.label(.{ .x = x - 4, .y = top + lh, .w = w, .h = sh }, user.name, .{ .font = u.theme.small, .color = u.theme.palette.dark_gray });
        u.text(u.theme.small, r.w - kw - 8, @divTrunc(r.h - @as(i32, @intCast(u.theme.small.height)), 2), if (row.selected) u.theme.palette.black else u.theme.palette.dark_gray, kind);
    }

    const Handle = ui.Layout.Handle;

    const AddLayout = struct {
        group: Handle,
        rows: [5]ui.Layout.FormRow,
        items: [5]Handle,
        problem: Handle,
        create: Handle,
        cancel: Handle,
    };

    const add_labels = [_][]const u8{ "Full name", "Account name", "Account type", "Password", "Confirm" };

    fn addLayout(l: *ui.Layout, text: []const u8) !AddLayout {
        var h: AddLayout = undefined;
        h.group = try l.group(l.root, .{});
        const form = try l.form(h.group, .{ .spacing = .half });
        for (add_labels, 0..) |name, i| {
            h.rows[i] = try l.formRow(form, name);
            h.items[i] = if (i == 2) try l.popUp(h.rows[i].row, &type_names, .{}) else try l.field(h.rows[i].row, .{ .expand = true });
        }
        const foot = try l.row(h.group, .{});
        h.problem = try l.wrapLabel(foot, text, .small, .{ .expand = true });
        h.create = try l.button(foot, "Add User", .{ .min_width = 90, .@"align" = .start });
        h.cancel = try l.button(foot, "Cancel", .{ .min_width = 90, .@"align" = .start });
        return h;
    }

    fn passAdd(p: *Page, u: *Ui, l: *ui.Layout, h: AddLayout, text: []const u8, problem: ?Problem) !void {
        u.frameBox(l.rect(h.group), "New User");
        const fields = [_]?*ui.TextField{ &p.full, &p.login, null, &p.password, &p.confirm };
        var submitted = false;
        for (add_labels, 0..) |name, i| {
            u.label(l.rect(h.rows[i].label), name, .{});
            if (fields[i]) |t| {
                const id = Id.of(if (i == 0) "us-full" else "us-field", i);
                const res = try u.textField(id, t, l.rect(h.items[i]), .{ .placeholder = if (i == 1) "lowercase, no spaces" else null });
                if (res == .submitted) submitted = true;
                if (res == .edited and i == 1) p.login_typed = p.login.text.items.len > 0;
                if (res == .edited and i == 0 and !p.login_typed) {
                    var b: [32]u8 = undefined;
                    p.login.setText(gpa, loginFor(&b, p.full.text.items)) catch {};
                }
            } else _ = try u.popUp(Id.of("us-new-kind", 0), l.rect(h.items[i]), &p.new_kind, .{ .items = &type_names });
        }
        // Only what is typed wrong is red; what is still to type is not.
        const wrong = if (problem) |x| x.wrong else false;
        u.label(l.rect(h.problem), text, .{ .font = u.theme.small, .wrap = true, .color = if (wrong) error_color else null });
        const ok = problem == null and !p.busy;
        if ((u.button(Id.of("us-create", 0), l.rect(h.create), "Add User", .{ .enabled = ok }) or (submitted and ok)) and !u.measuring) p.create();
        if (u.button(Id.of("us-cancel", 0), l.rect(h.cancel), "Cancel", .{ .enabled = !p.busy })) {
            p.closePanel();
            u.focus = null;
        }
    }

    const DeleteLayout = struct { group: Handle, question: Handle, keep: Handle, remove: Handle, delete: Handle, cancel: Handle };

    fn deleteLayout(l: *ui.Layout, question: []const u8) !DeleteLayout {
        var h: DeleteLayout = undefined;
        h.group = try l.group(l.root, .{});
        h.question = try l.wrapLabel(h.group, question, .normal, .{});
        h.keep = try l.wrapCheckBox(h.group, "Keep the home folder", .{});
        h.remove = try l.wrapCheckBox(h.group, "Delete the home folder and everything in it", .{});
        const foot = try l.row(h.group, .{ .spacing = .half });
        _ = try l.glue(foot);
        h.delete = try l.button(foot, "Delete User", .{ .min_width = 90 });
        h.cancel = try l.button(foot, "Cancel", .{ .min_width = 90 });
        return h;
    }

    fn passDelete(p: *Page, u: *Ui, l: *ui.Layout, h: DeleteLayout, question: []const u8) void {
        u.frameBox(l.rect(h.group), "Delete User");
        u.label(l.rect(h.question), question, .{ .wrap = true });
        if (u.radio(Id.of("us-keep", 0), l.rect(h.keep), "Keep the home folder", !p.delete_files)) p.delete_files = false;
        if (u.radio(Id.of("us-remove", 0), l.rect(h.remove), "Delete the home folder and everything in it", p.delete_files)) p.delete_files = true;
        if (u.button(Id.of("us-confirm-delete", 0), l.rect(h.delete), "Delete User", .{ .enabled = !p.busy }) and !u.measuring) p.delete();
        if (u.button(Id.of("us-cancel-delete", 0), l.rect(h.cancel), "Cancel", .{ .enabled = !p.busy })) p.closePanel();
    }
};

/// The size of the first letter shown for a user without a picture,
/// half the picture's height as the row's text sets it.
fn initialSize(app: *const App) i32 {
    const m = app.ui.theme.metrics;
    return @max(18, @divTrunc(m.line_height + m.small_height, 2));
}

fn message(app: *App, area: Rect, text: []const u8) !void {
    const u = &app.ui;
    var l = try u.layout(area, .{});
    const g = try l.group(l.root, .{});
    const t = try l.wrapLabel(g, text, .normal, .{});
    l.solve();
    u.frameBox(l.rect(g), "Users");
    u.label(l.rect(t), text, .{ .wrap = true });
}

/// An account name useradd takes: a lowercase letter or underscore, then
/// lowercase letters, digits, hyphens and underscores, 32 at most.
fn validLogin(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    if (!std.ascii.isLower(s[0]) and s[0] != '_') return false;
    for (s) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-' and ch != '_') return false;
    return true;
}

/// The account name offered for full name `full`, as macOS offers one:
/// its letters and digits in lowercase, from the first letter.
fn loginFor(buf: []u8, full: []const u8) []const u8 {
    var n: usize = 0;
    for (full) |ch| {
        if (n == buf.len) break;
        if (n == 0 and !std.ascii.isAlphabetic(ch)) continue;
        if (!std.ascii.isAlphanumeric(ch)) continue;
        buf[n] = std.ascii.toLower(ch);
        n += 1;
    }
    return buf[0..n];
}

/// `password`'s crypt(3) hash in libcrypt's default method (yescrypt on
/// most systems) with a fresh salt, as GNOME's Users panel makes it:
/// its length in `out`, or null when libcrypt can't.
fn hashPassword(password: []const u8, out: *[c.CRYPT_OUTPUT_SIZE]u8) ?usize {
    var salt: [c.CRYPT_GENSALT_OUTPUT_SIZE]u8 = undefined;
    if (c.crypt_gensalt_rn(null, 0, null, 0, &salt, salt.len) == null) return null;
    var pw: [512]u8 = undefined;
    defer std.crypto.secureZero(u8, &pw);
    const z = std.fmt.bufPrintSentinel(&pw, "{s}", .{password}, 0) catch return null;
    const data = gpa.create(c.struct_crypt_data) catch return null;
    defer {
        std.crypto.secureZero(u8, std.mem.asBytes(data));
        gpa.destroy(data);
    }
    data.* = std.mem.zeroes(c.struct_crypt_data);
    const h = c.crypt_rn(z.ptr, &salt, data, @sizeOf(c.struct_crypt_data)) orelse return null;
    const s = std.mem.span(@as([*:0]const u8, @ptrCast(h)));
    // A failed crypt_rn returns a string starting with '*'.
    if (s.len == 0 or s[0] == '*' or s.len >= out.len) return null;
    @memcpy(out[0..s.len], s);
    return s.len;
}

/// `path` fitted inside `side` x `side`, or as it is when smaller.
fn scaled(path: [:0]const u8, side: u32) !*raster.Image {
    const img = try raster.loadImage(gpa, path, .{});
    if (img.width <= side and img.height <= side) return img;
    defer img.release();
    const big = @max(img.width, img.height);
    return raster.smoothScaleImage(img, @max(1, img.width * side / big), @max(1, img.height * side / big), .mitchell);
}

test "account names are checked and offered as useradd takes them" {
    const t = std.testing;
    try t.expect(validLogin("iain"));
    try t.expect(validLogin("_svc-1"));
    try t.expect(!validLogin("Iain"));
    try t.expect(!validLogin("1iain"));
    try t.expect(!validLogin("iain heggie"));
    try t.expect(!validLogin(&@as([33]u8, @splat('a'))));
    var b: [32]u8 = undefined;
    try t.expectEqualStrings("iainheggie", loginFor(&b, "Iain Heggie"));
    try t.expectEqualStrings("r2d2", loginFor(&b, " 3 R2-D2"));
}

test "a password is hashed with a fresh salt that crypt(3) checks" {
    var a: [c.CRYPT_OUTPUT_SIZE]u8 = undefined;
    var b: [c.CRYPT_OUTPUT_SIZE]u8 = undefined;
    const na = hashPassword("correct horse", &a).?;
    const nb = hashPassword("correct horse", &b).?;
    try std.testing.expect(a[0] == '$');
    try std.testing.expect(!std.mem.eql(u8, a[0..na], b[0..nb]));
    // Hashing again with the hash as the setting gives the same hash.
    var data = std.mem.zeroes(c.struct_crypt_data);
    a[na] = 0;
    const again = c.crypt_r("correct horse", @ptrCast(&a), &data);
    try std.testing.expectEqualStrings(a[0..na], std.mem.span(@as([*:0]const u8, @ptrCast(again))));
}
