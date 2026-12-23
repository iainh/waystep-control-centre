//! Account: the picture and full name the login screen shows, and the
//! password, as GNOME's Users panel and macOS's Users & Groups set them.
//! The picture is cropped square and kept as ~/.face, which the login
//! screen reads, and given to AccountsService when it runs; the full name
//! is changed through AccountsService, which lets a user change their own
//! without a password. The password is changed with passwd. With a
//! fingerprint reader, Touch ID's fingerprints are added and removed
//! through fprintd, as macOS's Touch ID & Password does.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const raster = toolkit.raster;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const accounts = @import("../accounts.zig");
const dbus = @import("../dbus.zig");
const Chooser = @import("../portal.zig").Chooser;
const Change = @import("../passwd.zig").Change;
const fprint = @import("../fprint.zig");
const writePng = @import("../thumbs.zig").writePng;
const elevate = @import("../elevate.zig");

const gpa = std.heap.c_allocator;

/// The largest picture kept, as the login screen reduces it.
const face_side = 256;
/// The picture shown, and the stock pictures, in logical pixels.
const tile_side = 96;
const cell_side = 68;
const face_in_cell = 56;
const error_color: ui.Color = .{ .r = 0x90, .g = 0, .b = 0 };

/// A stock picture, from share/pixmaps/faces/waystep.
const Face = struct { path: [:0]u8, image: *raster.Image };

pub const Page = struct {
    uid: u32,
    /// The login name, and the full name as last saved.
    login: []u8,
    full: []u8,
    /// ~/.face.
    face_path: [:0]u8,
    /// AccountsService answered, so the full name can be changed.
    service: bool = false,
    /// The pictures and the account have been read: the first time the
    /// page is shown.
    loaded: bool = false,
    picture: ?*raster.Image = null,
    faces: std.ArrayList(Face) = .empty,
    list: Ui.ListState = .{},
    chooser: Chooser,
    name: ui.TextField,
    /// The name field had the keyboard in the last pass.
    editing: bool = false,
    current: ui.TextField,
    new: ui.TextField,
    confirm: ui.TextField,
    change: *Change,
    /// The first letter shown without a picture, as large as the login
    /// screen draws it for the tile's size.
    initial_font: ?*toolkit.font.WMFont = null,
    status: []const u8 = "",
    /// The status says something went wrong.
    failed: bool = false,
    reader: *fprint.Reader,
    /// What fprintd last said: whether there is a reader, the enrolled
    /// fingers, and what happened.
    touch: fprint.Result = .{},
    /// The finger Add Fingerprint offers, among those not enrolled.
    add_choice: usize = 0,
    /// Where Touch ID is used and when it needs the password, from the
    /// PAM services and Aurora's touchid.conf.
    uses: [use_places.len]bool = @splat(false),
    after_boot: bool = true,
    /// The root helper, which changes them as administrator, and the
    /// change it is making: a place, or after_boot_item, and its new value.
    run: elevate.Run,
    pending: ?struct { item: usize, on: bool } = null,
    status_buf: [320]u8 = undefined,

    pub fn init(app: *App) Page {
        const f = app.ui.theme.fonts.normal;
        const change = gpa.create(Change) catch @panic("out of memory");
        change.* = .{ .wake_fd = app.wake_fd };
        const reader = gpa.create(fprint.Reader) catch @panic("out of memory");
        reader.* = .{ .wake_fd = app.wake_fd };
        var p: Page = .{
            .uid = c.getuid(),
            .login = &.{},
            .full = &.{},
            .face_path = std.fmt.allocPrintSentinel(gpa, "{s}/.face", .{app.store.home()}, 0) catch @panic("out of memory"),
            .chooser = .{ .wake_fd = app.wake_fd },
            .name = ui.TextField.init(f, .{ .h = 22 }),
            .current = ui.TextField.init(f, .{ .h = 22 }),
            .new = ui.TextField.init(f, .{ .h = 22 }),
            .confirm = ui.TextField.init(f, .{ .h = 22 }),
            .change = change,
            .reader = reader,
            .run = .{ .disp = app.disp, .win = app.win },
        };
        for ([_]*ui.TextField{ &p.current, &p.new, &p.confirm }) |t| t.secure = true;
        p.initial_font = app.ui.theme.fonts.boldOfSize(48) catch null;
        // The names from the password database; AccountsService's full
        // name replaces it when the page is shown.
        if (c.getpwuid(p.uid)) |pw| {
            p.login = gpa.dupe(u8, std.mem.span(pw.*.pw_name)) catch &.{};
            const gecos: []const u8 = if (pw.*.pw_gecos != null) std.mem.span(pw.*.pw_gecos) else "";
            p.full = gpa.dupe(u8, gecos[0 .. std.mem.indexOfScalar(u8, gecos, ',') orelse gecos.len]) catch &.{};
        }
        return p;
    }

    /// Follows a change to the desktop's font.
    pub fn setFonts(p: *Page, app: *App) void {
        for ([_]*ui.TextField{ &p.name, &p.current, &p.new, &p.confirm }) |t| t.setFont(app.ui.theme.fonts.normal);
        if (p.initial_font) |f| f.release();
        p.initial_font = app.ui.theme.fonts.boldOfSize(48) catch null;
    }

    /// Reads the account and the pictures, once, when the page is first
    /// painted, so the window opens without waiting for them.
    fn load(p: *Page, app: *App) void {
        p.loaded = true;
        var icon: ?[]u8 = null;
        defer if (icon) |s| gpa.free(s);
        if (accounts.lookup(p.uid)) |found| {
            const u = found;
            p.service = true;
            if (u.real_name.len > 0) {
                gpa.free(p.full);
                p.full = u.real_name;
            } else gpa.free(u.real_name);
            icon = u.icon_file;
        }
        p.name.setText(gpa, p.full) catch {};
        p.loadPicture(icon);
        p.loadFaces(app);
        // fprintd answers on its own thread; the group shows once it has.
        _ = p.reader.list();
        p.readTouchIdSetup();
    }

    /// Which PAM services offer a fingerprint, and whether Touch ID waits
    /// for the password after a restart.
    fn readTouchIdSetup(p: *Page) void {
        var buf: [8192]u8 = undefined;
        for (use_places, 0..) |place, i| p.uses[i] = activeLine(readSmall(place.pam, &buf), "pam_fprintd.so");
        p.after_boot = needsPasswordAfterBoot(readSmall("/etc/aurora/touchid.conf", &buf));
    }

    /// The picture as the login screen finds it: AccountsService's, else
    /// ~/.face, else ~/.face.icon.
    fn loadPicture(p: *Page, icon: ?[]const u8) void {
        if (p.picture) |img| img.release();
        p.picture = null;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const icon_z = if (icon) |s| std.fmt.bufPrintSentinel(&buf, "{s}", .{s}, 0) catch "" else "";
        const icon_dot = std.fmt.allocPrintSentinel(gpa, "{s}.icon", .{p.face_path}, 0) catch return;
        defer gpa.free(icon_dot);
        for ([_][:0]const u8{ icon_z, p.face_path, icon_dot }) |path| {
            if (path.len == 0 or c.access(path.ptr, c.R_OK) != 0) continue;
            p.picture = scaled(path, 2 * tile_side) catch continue;
            return;
        }
    }

    /// The stock pictures: WayStep's, where this was built to install
    /// them and in $XDG_DATA_DIRS.
    fn loadFaces(p: *Page, app: *App) void {
        var dirs = app.store.systemDataDirs(gpa, "pixmaps/faces/waystep");
        defer {
            for (dirs.items) |d| gpa.free(d);
            dirs.deinit(gpa);
        }
        if (std.fs.path.dirname(build_options.pkgdatadir)) |share| {
            if (std.fs.path.join(gpa, &.{ share, "pixmaps/faces/waystep" })) |d| dirs.insert(gpa, 0, d) catch gpa.free(d) else |_| {}
        }
        const io = app.store.io;
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        for (dirs.items) |dir| {
            var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch continue;
            defer d.close(io);
            var it = d.iterate();
            while (it.next(io) catch null) |e| {
                if (!std.ascii.endsWithIgnoreCase(e.name, ".png")) continue;
                // The same picture in two places shows once.
                const seen = for (names.items) |n| {
                    if (std.mem.eql(u8, n, e.name)) break true;
                } else false;
                if (seen) continue;
                const path = std.fs.path.joinZ(gpa, &.{ dir, e.name }) catch continue;
                const img = scaled(path, 2 * face_in_cell) catch {
                    gpa.free(path);
                    continue;
                };
                names.append(gpa, gpa.dupe(u8, e.name) catch continue) catch {};
                p.faces.append(gpa, .{ .path = path, .image = img }) catch {
                    gpa.free(path);
                    img.release();
                };
            }
        }
        std.mem.sort(Face, p.faces.items, {}, struct {
            fn lt(_: void, a: Face, b: Face) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lt);
    }

    fn say(p: *Page, msg: []const u8, failed: bool) void {
        p.status = msg;
        p.failed = failed;
    }

    /// Makes `path` the user's picture: its middle square, at most
    /// `face_side`, written to ~/.face where anyone can read it, as the
    /// login screen must, and given to AccountsService.
    fn setPicture(p: *Page, path: [:0]const u8) void {
        writeFace(path, p.face_path) catch {
            p.say("Could not use that picture.", true);
            return;
        };
        p.publish(p.face_path);
    }

    /// Removes the picture, ~/.face and KDE's ~/.face.icon, so the login
    /// screen shows the name's first letter.
    fn removePicture(p: *Page) void {
        const icon_dot = std.fmt.allocPrintSentinel(gpa, "{s}.icon", .{p.face_path}, 0) catch return;
        defer gpa.free(icon_dot);
        for ([_][:0]const u8{ p.face_path, icon_dot }) |path| {
            if (c.unlink(path.ptr) != 0 and std.c._errno().* != @backingInt(std.c.E.NOENT)) {
                p.say("Could not remove the picture.", true);
                return;
            }
        }
        p.list.selected = null;
        p.publish("");
    }

    /// Gives AccountsService the picture (or none), and shows it.
    fn publish(p: *Page, icon: [:0]const u8) void {
        p.say("", false);
        if (p.service and !accounts.set(p.uid, "SetIconFile", icon.ptr))
            p.say("AccountsService did not take the picture; the login screen may show the old one.", true);
        p.loadPicture(null);
    }

    fn saveName(p: *Page) void {
        const typed = std.mem.trim(u8, p.name.text.items, " \t");
        if (std.mem.eql(u8, typed, p.full)) return;
        const z = gpa.dupeSentinel(u8, typed, 0) catch return;
        defer gpa.free(z);
        if (!accounts.set(p.uid, "SetRealName", z.ptr)) {
            p.say("AccountsService did not change the name.", true);
            return;
        }
        dbus.setString(&p.full, typed);
        p.say("", false);
    }

    fn changePassword(p: *Page) void {
        if (!p.change.start(p.current.text.items, p.new.text.items)) {
            p.say("Could not run passwd.", true);
            return;
        }
        p.say("Changing the password...", false);
    }

    /// A worker has finished, or moved on: the file chooser has closed,
    /// passwd has ended, or fprintd has said something.
    pub fn wake(p: *Page) void {
        if (p.reader.take()) |result| p.touch = result;
        if (p.chooser.take()) |result| {
            var r = result;
            defer {
                for (r.paths.items) |path| gpa.free(path);
                r.paths.deinit(gpa);
            }
            if (r.err) |e| p.say(e, true);
            if (r.paths.items.len > 0) {
                p.list.selected = null;
                p.setPicture(r.paths.items[0]);
            }
        }
        const outcome = p.change.take() orelse return;
        switch (outcome) {
            .changed => {
                p.say("Your password was changed.", false);
                for ([_]*ui.TextField{ &p.current, &p.new, &p.confirm }) |t| clear(t);
            },
            .wrong_password => {
                p.say("The current password is wrong.", true);
                clear(&p.current);
            },
            .rejected => |why| p.say(why, true),
            .failed => |why| p.say(why, true),
        }
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        if (!p.loaded and u.painting()) p.load(app);
        const small = u.theme.small;
        var l = try u.layout(area, .{ .spacing = .wide });

        // The picture beside the stock ones, and the buttons below them.
        const pic_group = try l.group(l.root, .{});
        const pic_row = try l.row(pic_group, .{ .spacing = .wide });
        const tile = try l.leaf(pic_row, .fixed(tile_side + 8), .fixed(tile_side + 8), .{ .@"align" = .start });
        const pic_col = try l.column(pic_row, .{ .expand = true });
        const grid = try l.leaf(pic_col, .{ .min = 3 * cell_side + 4 }, .fixed(3 * cell_side + 4), .{});
        const buttons = try l.row(pic_col, .{ .spacing = .half });
        const choose = try l.button(buttons, "Choose a Picture...", .{ .min_width = 112 });
        const remove = try l.button(buttons, "Remove Picture", .{ .min_width = 112 });
        const pic_hint = "The login screen shows this picture beside your name.";
        const pic_hint_label = try l.wrapLabel(pic_group, pic_hint, .small, .{});

        // The names.
        const name_group = try l.group(l.root, .{});
        const names = try l.form(name_group, .{});
        const full_row = try l.formRow(names, "Full name");
        const full_item = if (p.service) try l.field(full_row.row, .{ .expand = true }) else try l.label(full_row.row, p.shownName(), .normal, .{ .expand = true });
        const login_row = try l.formRow(names, "Login name");
        const login_label = try l.label(login_row.row, p.login, .normal, .{ .expand = true });
        const name_hint = if (p.service)
            "The login screen and the lock screen show your full name."
        else
            "Install AccountsService to change your full name here. Without it only an administrator can change it, with chfn.";
        const name_hint_label = try l.wrapLabel(name_group, name_hint, .small, .{});

        // The password.
        const pw_group = try l.group(l.root, .{});
        const pw_form = try l.form(pw_group, .{ .spacing = .half });
        const pw_labels = [_][]const u8{ "Current password", "New password", "Confirm" };
        var pw_rows: [3]ui.Layout.FormRow = undefined;
        var pw_fields: [3]ui.Layout.Handle = undefined;
        for (pw_labels, 0..) |name, i| {
            pw_rows[i] = try l.formRow(pw_form, name);
            pw_fields[i] = try l.field(pw_rows[i].row, .{ .expand = true });
        }
        const pw_foot = try l.row(pw_group, .{});
        const mismatch = p.confirm.text.items.len > 0 and !std.mem.eql(u8, p.new.text.items, p.confirm.text.items);
        const pw_hint = if (mismatch) "The new passwords do not match." else "Use the new password to log in and to unlock the screen.";
        const pw_hint_label = try l.wrapLabel(pw_foot, pw_hint, .small, .{ .expand = true });
        const change = try l.button(pw_foot, "Change Password", .{ .min_width = 120, .@"align" = .start });

        // Touch ID, with a reader.
        var touch: TouchLayout = undefined;
        if (p.touch.present) touch = try p.layoutTouch(&l);

        // A note across the page's foot.
        const note_label = try l.wrapLabel(l.root, p.status, .small, .{});
        l.solve();

        // Painted and handled.
        u.frameBox(l.rect(pic_group), "Picture");
        p.drawTile(u, l.rect(tile));
        const res = u.grid(Id.of("ac-faces", 0), l.rect(grid), p.faces.items.len, &p.list, Ui.delegate(p, drawFace), .{ .cell_width = cell_side, .cell_height = cell_side });
        if (res.clicked) if (p.list.selected) |i| p.setPicture(p.faces.items[i].path);
        if (u.button(Id.of("ac-choose", 0), l.rect(choose), "Choose a Picture...", .{ .enabled = !p.chooser.busy })) {
            p.say("", false);
            _ = p.chooser.open(.picture);
        }
        if (u.button(Id.of("ac-remove", 0), l.rect(remove), "Remove Picture", .{ .enabled = p.picture != null })) p.removePicture();
        u.label(l.rect(pic_hint_label), pic_hint, .{ .font = small, .wrap = true });

        u.frameBox(l.rect(name_group), "Name");
        u.label(l.rect(full_row.label), "Full name", .{});
        if (p.service) {
            const id = Id.of("ac-name", 0);
            const r = try u.textField(id, &p.name, l.rect(full_item), .{ .placeholder = p.login });
            // Saved when Return is pressed or the field loses the keyboard.
            if (r == .submitted or (p.editing and !u.focused(id))) p.saveName();
            p.editing = u.focused(id);
        } else u.label(l.rect(full_item), p.shownName(), .{});
        u.label(l.rect(login_row.label), "Login name", .{});
        u.label(l.rect(login_label), p.login, .{ .color = u.theme.palette.secondary });
        u.label(l.rect(name_hint_label), name_hint, .{ .font = small, .wrap = true });

        u.frameBox(l.rect(pw_group), "Password");
        const pw_targets = [_]*ui.TextField{ &p.current, &p.new, &p.confirm };
        var submitted = false;
        for (pw_labels, 0..) |name, i| {
            u.label(l.rect(pw_rows[i].label), name, .{});
            if (try u.textField(Id.of("ac-password", i), pw_targets[i], l.rect(pw_fields[i]), .{}) == .submitted) submitted = true;
        }
        u.label(l.rect(pw_hint_label), pw_hint, .{ .font = small, .wrap = true, .color = if (mismatch) error_color else null });
        const ready = !p.change.busy and p.new.text.items.len > 0 and std.mem.eql(u8, p.new.text.items, p.confirm.text.items);
        if (u.button(Id.of("ac-change", 0), l.rect(change), "Change Password", .{ .enabled = ready }) or (submitted and ready)) p.changePassword();

        if (p.touch.present) try p.passTouch(u, &l, &touch);

        u.label(l.rect(note_label), p.status, .{ .font = small, .wrap = true, .color = if (p.failed) error_color else null });
    }

    /// The Touch ID group's pieces: a row for each enrolled finger, then
    /// Add Fingerprint with its finger, or enrolment's progress.
    const TouchLayout = struct {
        group: ui.Layout.Handle,
        names: [fprint.fingers.len]ui.Layout.Handle,
        removes: [fprint.fingers.len]ui.Layout.Handle,
        none: ui.Layout.Handle,
        pick: ui.Layout.Handle,
        act: ui.Layout.Handle,
        status: ui.Layout.Handle,
        has_status: bool,
        uses_label: ui.Layout.Handle,
        checks: [use_places.len]ui.Layout.Handle,
        after_check: ui.Layout.Handle,
        hint: ui.Layout.Handle,
        /// The fingers not enrolled, as `pick` lists them: labels, and
        /// their entries in fprint.fingers.
        free_labels: [fprint.fingers.len][]const u8,
        free: [fprint.fingers.len]usize,
        free_len: usize,
        status_text: []const u8,
        status_buf: [160]u8,
    };

    fn layoutTouch(p: *Page, l: *ui.Layout) !TouchLayout {
        var t: TouchLayout = undefined;
        t.group = try l.group(l.root, .{});
        const list = try l.column(t.group, .{ .spacing = .half });
        var any = false;
        for (fprint.fingers, 0..) |f, i| {
            if (!p.isEnrolled(i)) continue;
            any = true;
            const r = try l.row(list, .{});
            t.names[i] = try l.label(r, f.label, .normal, .{ .expand = true });
            t.removes[i] = try l.button(r, "Remove", .{ .min_width = 80 });
        }
        if (!any) t.none = try l.label(list, "No fingerprints yet.", .normal, .{});

        t.free_len = 0;
        for (fprint.fingers, 0..) |f, i| {
            if (p.isEnrolled(i)) continue;
            t.free_labels[t.free_len] = f.label;
            t.free[t.free_len] = i;
            t.free_len += 1;
        }
        if (t.free_len > 0) p.add_choice = @min(p.add_choice, t.free_len - 1);
        const add = try l.row(t.group, .{ .spacing = .half });
        if (p.reader.enrolling()) {
            t.status_text = p.progress(&t.status_buf);
            t.pick = try l.wrapLabel(add, t.status_text, .normal, .{ .expand = true });
            t.act = try l.button(add, "Cancel", .{ .min_width = 112, .@"align" = .start });
        } else {
            t.status_text = p.touch.message;
            t.pick = try l.popUp(add, t.free_labels[0..t.free_len], .{ .expand = true });
            t.act = try l.button(add, "Add Fingerprint", .{ .min_width = 112 });
        }
        // fprintd's message, when it has one.
        t.has_status = !p.reader.enrolling() and t.status_text.len > 0;
        if (t.has_status) t.status = try l.wrapLabel(t.group, t.status_text, .small, .{});
        t.uses_label = try l.label(t.group, uses_title, .normal, .{});
        const checks = try l.column(t.group, .{ .spacing = .half });
        for (use_places, 0..) |place, i| t.checks[i] = try l.checkBox(checks, place.label, .{});
        t.after_check = try l.wrapCheckBox(t.group, after_boot_label, .{});
        t.hint = try l.wrapLabel(t.group, touch_hint, .small, .{});
        return t;
    }

    fn passTouch(p: *Page, u: *Ui, l: *ui.Layout, t: *TouchLayout) !void {
        const small = u.theme.small;
        u.frameBox(l.rect(t.group), "Touch ID");
        var any = false;
        for (fprint.fingers, 0..) |f, i| {
            if (!p.isEnrolled(i)) continue;
            any = true;
            u.label(l.rect(t.names[i]), f.label, .{});
            if (u.button(Id.of("ac-touch-remove", i), l.rect(t.removes[i]), "Remove", .{ .enabled = !p.reader.busy })) _ = p.reader.delete(i);
        }
        if (!any) u.label(l.rect(t.none), "No fingerprints yet.", .{ .color = u.theme.palette.secondary });

        if (p.reader.enrolling()) {
            u.label(l.rect(t.pick), t.status_text, .{ .wrap = true });
            if (u.button(Id.of("ac-touch-cancel", 0), l.rect(t.act), "Cancel", .{})) p.reader.stop();
        } else {
            _ = try u.popUp(Id.of("ac-touch-finger", 0), l.rect(t.pick), &p.add_choice, .{ .items = t.free_labels[0..t.free_len], .enabled = !p.reader.busy });
            const can_add = !p.reader.busy and t.free_len > 0;
            if (u.button(Id.of("ac-touch-add", 0), l.rect(t.act), "Add Fingerprint", .{ .enabled = can_add }))
                _ = p.reader.enroll(t.free[p.add_choice]);
            if (t.has_status) u.label(l.rect(t.status), t.status_text, .{ .font = small, .wrap = true, .color = if (p.touch.failed) error_color else null });
        }
        u.label(l.rect(t.uses_label), uses_title, .{});
        // While the helper runs, the boxes show the change it is making.
        const busy = p.run.busy();
        for (use_places, 0..) |place, i| {
            var on = p.uses[i];
            if (u.checkBox(Id.of("ac-touch-use", i), l.rect(t.checks[i]), place.label, &on) and !u.measuring and !busy) p.setTouch(i, on);
        }
        var after = p.after_boot;
        if (u.checkBox(Id.of("ac-touch-after-boot", 0), l.rect(t.after_check), after_boot_label, &after) and !u.measuring and !busy) p.setTouch(after_boot_item, after);
        u.label(l.rect(t.hint), touch_hint, .{ .font = small, .wrap = true });
    }

    fn isEnrolled(p: *const Page, i: usize) bool {
        return p.touch.enrolled & (@as(fprint.Set, 1) << @intCast(i)) != 0;
    }

    /// Enrolment's progress: the stage, out of how many when the reader
    /// says, and what to do next.
    fn progress(p: *const Page, buf: []u8) []const u8 {
        const r = p.reader;
        const step: fprint.Step = @enumFromInt(r.step.load(.acquire));
        if (step == .none) return "Waiting for the fingerprint reader\u{2026}";
        const passed = r.passed.load(.acquire);
        const stages = r.stages.load(.acquire);
        if (stages == 0) return step.text();
        return std.fmt.bufPrint(buf, "{s} ({d} of {d})", .{ step.text(), passed, stages }) catch step.text();
    }

    /// Turns Touch ID on or off for place `item`, or after_boot_item, as
    /// administrator. The box shows the change until the helper ends, and
    /// goes back if it did not make it.
    fn setTouch(p: *Page, item: usize, on: bool) void {
        p.say("", false);
        p.pending = .{ .item = item, .on = on };
        p.setItem(item, on);
        const started = if (item == after_boot_item)
            p.run.start(&.{ "touchid", "after-boot", if (on) "yes" else "no" }, p, onTouchSet)
        else
            p.run.start(&.{ "touchid", use_places[item].service, if (on) "on" else "off" }, p, onTouchSet);
        if (!started) {
            p.pending = null;
            p.setItem(item, !on);
            p.say("Could not run pkexec to ask for an administrator's password.", true);
        }
    }

    fn setItem(p: *Page, item: usize, on: bool) void {
        if (item == after_boot_item) p.after_boot = on else p.uses[item] = on;
    }

    fn onTouchSet(p: *Page, o: elevate.Outcome, _: []const u8) void {
        const done = p.pending orelse return;
        p.pending = null;
        if (o == .done) return;
        p.setItem(done.item, !done.on);
        if (o == .cancelled) return;
        p.say(std.fmt.bufPrint(&p.status_buf, "Touch ID was not changed. {s}", .{o.reason()}) catch "Touch ID was not changed.", true);
    }

    fn shownName(p: *const Page) []const u8 {
        return if (p.full.len > 0) p.full else "Not set";
    }

    /// The picture in a raised tile, as the login screen shows it; with
    /// none, the name's first letter, as the login screen draws it.
    fn drawTile(p: *Page, u: *Ui, r: Rect) void {
        u.fill(r, u.theme.palette.gray);
        u.relief(r, .raised);
        const inner: Rect = .{ .x = r.x + 4, .y = r.y + 4, .w = r.w - 8, .h = r.h - 8 };
        if (p.picture) |img| {
            // Fitted inside, as the login screen fits one that is not square.
            const big: i32 = @intCast(@max(img.width, img.height));
            const w = @divTrunc(inner.w * @as(i32, @intCast(img.width)), big);
            const h = @divTrunc(inner.h * @as(i32, @intCast(img.height)), big);
            u.image(img, .{ .x = inner.x + @divTrunc(inner.w - w, 2), .y = inner.y + @divTrunc(inner.h - h, 2), .w = w, .h = h });
            return;
        }
        const name = if (p.full.len > 0) p.full else p.login;
        if (name.len == 0) return;
        const n = std.unicode.utf8ByteSequenceLength(name[0]) catch 1;
        var buf: [8]u8 = undefined;
        const letter = std.ascii.upperString(&buf, name[0..@min(n, name.len)]);
        const f = p.initial_font orelse u.theme.title;
        const fh: i32 = @intCast(f.height);
        u.text(f, inner.x + @divTrunc(inner.w - ui.textWidth(f, letter), 2), inner.y + @divTrunc(inner.h - fh, 2), u.theme.palette.dark_gray, letter);
    }

    fn drawFace(p: *Page, u: *Ui, cell: Ui.Row) void {
        const r = cell.rect;
        const img = p.faces.items[cell.index].image;
        u.image(img, .{ .x = r.x + @divTrunc(r.w - face_in_cell, 2), .y = r.y + @divTrunc(r.h - face_in_cell, 2), .w = face_in_cell, .h = face_in_cell });
    }
};

/// The PAM services a fingerprint can answer, the helper's names for
/// them, and what each does.
const use_places = [_]struct { pam: [:0]const u8, service: [*:0]const u8, label: []const u8 }{
    .{ .pam = "/etc/pam.d/waystep-lock-fingerprint", .service = "waystep-lock-fingerprint", .label = "Unlocking the screen" },
    .{ .pam = "/etc/pam.d/sudo", .service = "sudo", .label = "sudo in a terminal" },
    .{ .pam = "/etc/pam.d/polkit-1", .service = "polkit-1", .label = "Administrator prompts" },
};
/// `setTouch`'s item for touchid.conf's require_password_after_boot.
const after_boot_item = use_places.len;
const uses_title = "Use Touch ID for:";
const after_boot_label = "Require the password after a restart";
const touch_hint = "Requiring the password after a restart applies from the next restart. These settings are for everyone who uses the computer, and changing them asks for an administrator's password. Everything else, such as the login screen, takes the password.";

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

/// Whether a line of `text` that isn't a comment mentions `needle`.
fn activeLine(text: []const u8, needle: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trimStart(u8, line, " \t");
        if (t.len == 0 or t[0] == '#') continue;
        if (std.mem.indexOf(u8, t, needle) != null) return true;
    }
    return false;
}

/// touchid.conf's require_password_after_boot: only "no" turns it off,
/// as aurora-touchid-rearm reads it.
fn needsPasswordAfterBoot(text: []const u8) bool {
    var needs = true;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0 or t[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, t, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, t[0..eq], " \t"), "require_password_after_boot")) continue;
        needs = !std.mem.eql(u8, std.mem.trim(u8, t[eq + 1 ..], " \t"), "no");
    }
    return needs;
}

test "Touch ID's setup is read from the uncommented lines" {
    const conf =
        \\#require_password_after_boot = no
        \\
    ;
    try std.testing.expect(needsPasswordAfterBoot(conf));
    try std.testing.expect(!needsPasswordAfterBoot("require_password_after_boot = no\n"));
    try std.testing.expect(needsPasswordAfterBoot("require_password_after_boot=maybe\n"));
    try std.testing.expect(!activeLine("# -auth sufficient pam_fprintd.so\nauth include system-auth\n", "pam_fprintd.so"));
    try std.testing.expect(activeLine("  -auth sufficient pam_fprintd.so\n", "pam_fprintd.so"));
}

fn clear(t: *ui.TextField) void {
    std.crypto.secureZero(u8, t.text.items);
    t.setText(gpa, "") catch {};
}

/// `path` fitted inside `side` x `side`, or as it is when smaller.
fn scaled(path: [:0]const u8, side: u32) !*raster.Image {
    const img = try raster.loadImage(gpa, path, .{});
    if (img.width <= side and img.height <= side) return img;
    defer img.release();
    const big = @max(img.width, img.height);
    return raster.smoothScaleImage(img, @max(1, img.width * side / big), @max(1, img.height * side / big), .mitchell);
}

/// Writes the middle square of the picture at `src`, at most
/// `face_side`, as a PNG at `dest` that anyone can read.
fn writeFace(src: [:0]const u8, dest: [:0]const u8) !void {
    const img = try raster.loadImage(gpa, src, .{});
    defer img.release();
    const side = @min(img.width, img.height);
    const square = try raster.getSubImage(img, (img.width - side) / 2, (img.height - side) / 2, side, side);
    defer square.release();
    const out = if (side > face_side) try raster.smoothScaleImage(square, face_side, face_side, .mitchell) else square.retain();
    defer out.release();
    try writePng(out, dest);
    _ = c.chmod(dest.ptr, 0o644);
}
