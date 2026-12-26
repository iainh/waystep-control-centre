//! waystep-control-centre: WayStep's settings in one window, in the manner
//! of Window Maker's WPrefs drawn with WayStep's WINGs, and laid out like
//! the classic macOS System Preferences: the sections as a grid of icons,
//! and a click opens one page, with a back button above it to return to
//! the grid. Changes apply as they are made, written to the same defaults
//! domains WayStep's tools write.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const raster = toolkit.raster;
const client = toolkit.client;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const Store = toolkit.store.Store;
const Displays = @import("pages/displays.zig").Page;
const Background = @import("pages/background.zig").Page;
const Appearance = @import("pages/appearance.zig").Page;
const Fonts = @import("pages/fonts.zig").Page;
const Apps = @import("pages/apps.zig").Page;
const Keyboard = @import("pages/keyboard.zig").Page;
const Mouse = @import("pages/mouse.zig").Page;
const Shortcuts = @import("pages/shortcuts.zig").Page;
const NotificationsPage = @import("pages/notifications.zig").Page;
const Lock = @import("pages/lock.zig").Page;
const Account = @import("pages/account.zig").Page;
const Sound = @import("pages/sound.zig").Page;
const Bluetooth = @import("pages/bluetooth.zig").Page;
const Network = @import("pages/network.zig").Page;
const Power = @import("pages/power.zig").Page;
const DateTime = @import("pages/datetime.zig").Page;
const About = @import("pages/about.zig").Page;
const Users = @import("pages/users.zig").Page;
const Startup = @import("pages/startup.zig").Page;
const Login = @import("pages/login.zig").Page;
const Windows = @import("pages/windows.zig").Page;
const Dock = @import("pages/dock.zig").Page;
const Desktop = @import("pages/desktop.zig").Page;
const sysbus = @import("sysbus.zig");

const gpa = std.heap.c_allocator;

/// The window's size at WINGs' default font, showing a page; the page
/// keeps its width.
const base_page_w = 592;
const base_height = 696;
const toolbar_back: ui.Color = .{ .r = 0xcc, .g = 0xcc, .b = 0xcc };
/// The grid's bands of sections alternate these shades, as System
/// Preferences' rows do.
const band_backs = [2]ui.Color{ .{ .r = 0xe4, .g = 0xe4, .b = 0xe4 }, .{ .r = 0xd8, .g = 0xd8, .b = 0xd8 } };
/// The section icons' size, and the narrowest a grid cell may be.
const icon_size = 48;
const min_cell_w = 96;

const Section = enum { displays, background, appearance, fonts, keyboard, shortcuts, mouse, network, bluetooth, sound, notifications, lock, power, account, users, datetime, startup, about, apps, login, windows, dock, desktop };

/// Each section's title and icon: the first of `names` the icon theme
/// draws, else its own `icon`.
const sections = [_]struct { section: Section, title: []const u8, names: []const []const u8, icon: []const u8 }{
    .{ .section = .displays, .title = "Displays", .names = &.{ "preferences-desktop-display", "video-display" }, .icon = @embedFile("icons/displays.xpm") },
    .{ .section = .background, .title = "Background", .names = &.{"preferences-desktop-wallpaper"}, .icon = @embedFile("icons/background.xpm") },
    .{ .section = .appearance, .title = "Appearance", .names = &.{ "preferences-desktop-theme", "preferences-desktop-appearance" }, .icon = @embedFile("icons/appearance.xpm") },
    .{ .section = .fonts, .title = "Fonts", .names = &.{"preferences-desktop-font"}, .icon = @embedFile("icons/fonts.xpm") },
    .{ .section = .keyboard, .title = "Keyboard", .names = &.{ "preferences-desktop-keyboard", "input-keyboard" }, .icon = @embedFile("icons/keyboard.xpm") },
    .{ .section = .shortcuts, .title = "Shortcuts", .names = &.{ "preferences-desktop-keyboard-shortcuts", "input-keyboard" }, .icon = @embedFile("icons/shortcuts.xpm") },
    .{ .section = .mouse, .title = "Mouse & Touchpad", .names = &.{ "preferences-desktop-peripherals", "input-mouse" }, .icon = @embedFile("icons/mouse.xpm") },
    .{ .section = .network, .title = "Network", .names = &.{ "preferences-system-network", "network-workgroup" }, .icon = @embedFile("icons/network.xpm") },
    .{ .section = .bluetooth, .title = "Bluetooth", .names = &.{ "preferences-system-bluetooth", "bluetooth" }, .icon = @embedFile("icons/bluetooth.xpm") },
    .{ .section = .sound, .title = "Sound", .names = &.{ "preferences-desktop-sound", "multimedia-volume-control" }, .icon = @embedFile("icons/sound.xpm") },
    .{ .section = .notifications, .title = "Notifications", .names = &.{ "preferences-desktop-notification", "preferences-system-notifications" }, .icon = @embedFile("icons/notifications.xpm") },
    .{ .section = .lock, .title = "Screen Lock", .names = &.{ "system-lock-screen", "preferences-desktop-screensaver" }, .icon = @embedFile("icons/lock.xpm") },
    .{ .section = .power, .title = "Power", .names = &.{ "preferences-system-power", "preferences-system-power-management" }, .icon = @embedFile("icons/power.xpm") },
    .{ .section = .account, .title = "Account", .names = &.{ "preferences-desktop-user", "system-users", "user-info" }, .icon = @embedFile("icons/account.xpm") },
    .{ .section = .users, .title = "Users & Groups", .names = &.{ "system-users", "preferences-system-users", "user-group-properties" }, .icon = @embedFile("icons/users.xpm") },
    .{ .section = .datetime, .title = "Date & Time", .names = &.{ "preferences-system-time", "preferences-system-date-time", "x-office-calendar" }, .icon = @embedFile("icons/datetime.xpm") },
    .{ .section = .startup, .title = "Startup Disk", .names = &.{ "drive-harddisk-system", "drive-harddisk" }, .icon = @embedFile("icons/startup.xpm") },
    .{ .section = .about, .title = "About", .names = &.{ "preferences-system-details", "help-about", "computer" }, .icon = @embedFile("icons/about.xpm") },
    .{ .section = .apps, .title = "Default Apps", .names = &.{"preferences-desktop-default-applications"}, .icon = @embedFile("icons/apps.xpm") },
    .{ .section = .login, .title = "Login Items", .names = &.{ "preferences-system-startup", "preferences-system-session" }, .icon = @embedFile("icons/login.xpm") },
    .{ .section = .windows, .title = "Windows", .names = &.{ "preferences-system-windows", "preferences-desktop-windows" }, .icon = @embedFile("icons/windows.xpm") },
    .{ .section = .dock, .title = "Dock & Icons", .names = &.{"preferences-desktop-icons"}, .icon = @embedFile("icons/dock.xpm") },
    .{ .section = .desktop, .title = "Desktop", .names = &.{ "preferences-desktop", "user-desktop" }, .icon = @embedFile("icons/desktop.xpm") },
};

/// The grid's bands, as System Preferences groups its icons: how the
/// desktop looks, how WayStep behaves, the hardware, the accounts and
/// what they run, and the computer's connections and system, at most
/// five in each so a band fits one row at the window's width.
const bands = [_][]const Section{
    &.{ .appearance, .background, .fonts, .notifications, .shortcuts },
    &.{ .windows, .dock, .desktop },
    &.{ .displays, .keyboard, .mouse, .sound, .power },
    &.{ .account, .users, .lock, .login, .apps },
    &.{ .network, .bluetooth, .datetime, .startup, .about },
};

fn bandOf(section: Section) usize {
    for (bands, 0..) |b, i| if (std.mem.indexOfScalar(Section, b, section) != null) return i;
    unreachable;
}

pub const App = struct {
    disp: *client.Display,
    win: *client.Surface,
    ui: Ui,
    store: Store,
    lib: *toolkit.font.Library,
    /// The page shown, or none for the grid of all the sections.
    current: ?Section = null,
    /// The toolbar's height and the grid cells' size, measured from the
    /// font (see `layout`).
    toolbar_h: i32 = 44,
    cell_w: i32 = min_cell_w,
    cell_h: i32 = 96,
    /// The window's size: the page's width, as at WINGs' default font
    /// or wider for a page that needs more at a larger one, and its
    /// height showing a page.
    page_w: i32 = base_page_w,
    height: i32 = base_height,
    /// The pages exist, so they can be measured.
    ready: bool = false,
    /// How tall the current page needs to be, measured before each
    /// paint, and how far it is scrolled when the window is shorter.
    page_h: i32 = 0,
    page_top: usize = 0,
    /// The icon theme the section icons come from, each section's icon,
    /// and the icon on its band's gray and on a pressed cell's highlight.
    icon_theme: []u8,
    icon_src: [sections.len]*raster.Image,
    icons: [sections.len][2]*raster.Image,
    displays: Displays,
    background: Background,
    appearance: Appearance,
    fonts: Fonts,
    apps: Apps,
    keyboard: Keyboard,
    shortcuts: Shortcuts,
    mouse: Mouse,
    network: Network,
    bluetooth: Bluetooth,
    sound: Sound,
    notifications: NotificationsPage,
    lock: Lock,
    power: Power,
    account: Account,
    users: Users,
    datetime: DateTime,
    about: About,
    startup: Startup,
    login: Login,
    windows: Windows,
    dock: Dock,
    desktop: Desktop,
    /// The system bus, for the pages that talk to timedated, hostnamed
    /// and AccountsService.
    sysbus: *sysbus.Bus,
    /// GTK's settings, watched to follow a change to the font.
    gtk: toolkit.gtk_settings.Watcher,
    /// A one-second tick for pages that count down.
    timer_fd: i32,
    ticking: bool = false,
    /// Written by worker threads (thumbnails, the file chooser, the sound
    /// server) when they have something to show.
    wake_fd: i32,
    /// The view a click asked for, shown once the input pass ends.
    going: ??Section = null,
    /// A change of view in progress, as System Preferences changes
    /// panes: the old view fading out over the new one while the
    /// window's height slides to the new one's.
    fade: ?Fade = null,
    /// Ticks each frame of the fade.
    anim_fd: i32,
    /// Scaled pictures for painting the old view before a fade.
    cache: ui.Paint.ImageCache,

    const fade_ns = 250 * std.time.ns_per_ms;

    const Fade = struct {
        /// The old view's last frame.
        old: ui.Paint,
        from_h: i32,
        start: i128,
        /// How much of the old view still shows.
        alpha: f32 = 1,
    };

    /// The area pages lay themselves out in, below the toolbar.
    pub fn pageArea(app: *const App) Rect {
        return pageIn(app.pageView());
    }

    /// Everything below the toolbar's line, which scrolls when the page
    /// is too tall for it, so the page slides under the line itself.
    fn pageView(app: *const App) Rect {
        return .{ .y = app.toolbar_h, .w = app.page_w, .h = app.height - app.toolbar_h };
    }

    /// Where the page lies in `r`, the page view or its scrolled
    /// contents: inside its margins.
    fn pageIn(r: Rect) Rect {
        return .{ .x = r.x + 20, .y = r.y + page_top_margin, .w = r.w - 40, .h = r.h - page_top_margin - page_bottom_margin };
    }

    const page_top_margin = 12;
    const page_bottom_margin = 16;

    /// How far in from a check box a note about it is, so the note's text
    /// starts where the box's label does.
    pub fn noteIndent(u: *const Ui) i32 {
        // Less the room the label's width has around its text.
        return u.checkWidth("") - 8;
    }

    /// Sizes the toolbar for its button, and the grid's cells for their
    /// titles in the system font: wide enough for the widest word, and
    /// tall enough for the icon and two lines. The page keeps its width
    /// unless one of the pages needs more.
    fn layout(app: *App) void {
        const f = app.ui.theme.fonts.normal;
        var widest: i32 = 0;
        for (sections) |s| {
            var words = std.mem.tokenizeScalar(u8, s.title, ' ');
            while (words.next()) |w| widest = @max(widest, ui.textWidth(f, w));
        }
        app.toolbar_h = @max(44, app.ui.theme.metrics.button_height + 16);
        app.cell_w = @max(min_cell_w, widest + 16);
        app.cell_h = 8 + icon_size + 6 + 2 * @as(i32, @intCast(f.height)) + 8;
        app.page_w = @max(base_page_w, app.widestPage() + 40);
        app.height = base_height;
        // The zoom is fitted to the screen at the page's size, the larger.
        app.win.resize(app.page_w, app.height);
    }

    /// Sizes the window for what it shows: a page at the page's height,
    /// the grid at the grid's, as System Preferences fits each pane.
    fn fitWindow(app: *App) void {
        // A fade slides the height itself.
        if (app.fade != null) return;
        app.win.resize(app.page_w, if (app.current == null) app.gridHeight() else app.height);
    }

    /// How many cells fit across a band.
    fn gridColumns(app: *const App) usize {
        return @intCast(@max(1, @divTrunc(app.page_w - 2 * 12, app.cell_w)));
    }

    /// Whether the grid shows `section`: Startup Disk only with
    /// aurora-bless.
    fn shown(app: *const App, section: Section) bool {
        return section != .startup or app.startup.installed;
    }

    fn bandHeight(app: *const App, band: []const Section) i32 {
        var n: usize = 0;
        for (band) |s| n += @intFromBool(app.shown(s));
        const rows: i32 = @intCast(std.math.divCeil(usize, n, app.gridColumns()) catch 1);
        return 8 + rows * app.cell_h + 8;
    }

    fn gridHeight(app: *const App) i32 {
        var h = app.toolbar_h;
        for (bands) |b| h += app.bandHeight(b) + 1;
        return h;
    }

    /// Opens a section's page, or the grid for none, once the input pass
    /// that asked ends.
    pub fn show(app: *App, section: ?Section) void {
        app.going = section;
    }

    /// Changes the view, fading from the old one unless WayStep's
    /// DisableAnimations is set.
    fn switchTo(app: *App, section: ?Section) void {
        if (app.current == section) return;
        app.endFade();
        if (!app.store.readBool("DisableAnimations", false)) {
            if (ui.Paint.init(gpa, @intCast(app.win.width), @intCast(app.win.height), app.win.scale(), &app.cache)) |p| {
                app.fade = .{ .old = p, .from_h = app.win.height, .start = now() };
                const old = &app.fade.?.old;
                _ = paint(app, old);
            } else |_| {}
        }
        app.leavePages();
        app.current = section;
        app.page_top = 0;
        // The Power page reads the battery each second it shows, and
        // Date & Time's clock ticks; no other page counts down once it
        // is left.
        app.tick(section == .power or section == .datetime);
        if (section == .power) app.power.enter();
        if (section == .datetime) app.datetime.enter();
        if (section == .about) app.about.enter();
        if (section == .users) app.users.enter();
        if (section == .login) app.login.enter(app);
        if (app.fade != null) {
            var spec = std.mem.zeroes(c.struct_itimerspec);
            spec.it_value.tv_nsec = 16 * std.time.ns_per_ms;
            spec.it_interval.tv_nsec = 16 * std.time.ns_per_ms;
            _ = c.timerfd_settime(app.anim_fd, 0, &spec, null);
        }
        app.fitWindow();
        app.redraw();
    }

    fn endFade(app: *App) void {
        var f = app.fade orelse return;
        f.old.deinit();
        app.fade = null;
        const off = std.mem.zeroes(c.struct_itimerspec);
        _ = c.timerfd_settime(app.anim_fd, 0, &off, null);
        app.fitWindow();
    }

    fn now() i128 {
        var ts: c.struct_timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        return @as(i128, ts.tv_sec) * std.time.ns_per_s + ts.tv_nsec;
    }

    /// A frame of the fade: eased in and out, the window's height
    /// following.
    fn onAnim(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        const f = if (app.fade) |*f| f else return;
        const t: f32 = @floatCast(@min(1.0, @as(f64, @floatFromInt(now() - f.start)) / fade_ns));
        if (t >= 1) {
            app.endFade();
        } else {
            const e = t * t * (3 - 2 * t);
            f.alpha = 1 - e;
            const to: f32 = @floatFromInt(if (app.current == null) app.gridHeight() else app.height);
            const from: f32 = @floatFromInt(f.from_h);
            app.win.resize(app.page_w, @intFromFloat(@round(from + (to - from) * e)));
        }
        app.redraw();
    }

    /// Blends the old view's frame over the finished new one, `alpha`
    /// of it, where they meet: the same width, top-aligned.
    fn blendOld(p: *ui.Paint, old: *const ui.Paint, alpha: f32) void {
        if (p.scale != old.scale or p.deviceWidth() != old.deviceWidth()) return;
        const dst = p.raw();
        const src = old.raw();
        const n = @min(dst.len, src.len);
        const k: u16 = @intFromFloat(@round(alpha * 256));
        const V = 32;
        const kv: @Vector(V, u16) = @splat(k);
        const ikv: @Vector(V, u16) = @splat(256 - k);
        var i: usize = 0;
        while (i + V <= n) : (i += V) {
            const d: @Vector(V, u16) = @as(@Vector(V, u8), dst[i..][0..V].*);
            const s: @Vector(V, u16) = @as(@Vector(V, u8), src[i..][0..V].*);
            const out: @Vector(V, u8) = @truncate((d * ikv + s * kv) >> @splat(8));
            dst[i..][0..V].* = out;
        }
        while (i < n) : (i += 1) dst[i] = @truncate((@as(u16, dst[i]) * (256 - k) + @as(u16, src[i]) * k) >> 8);
    }

    /// The narrowest any page can be laid out without squeezing its
    /// controls, measured by a pass that paints nothing, as GTK sizes a
    /// window from its contents' minimum size.
    /// How tall the current page must be in the page area: measured at
    /// its width, and again beside a scroller when it does not fit.
    fn pageHeight(app: *App) i32 {
        var area = app.pageArea();
        var h = app.measurePage(area);
        if (h > area.h) {
            area.w -= ui.scroller_width + 4;
            h = app.measurePage(area);
        }
        return h;
    }

    fn measurePage(app: *App, area: Rect) i32 {
        const section = app.current orelse return 0;
        app.ui.beginMeasure();
        app.passPage(section, area) catch {};
        app.ui.end();
        return app.ui.measured.height.min;
    }

    fn widestPage(app: *App) i32 {
        if (!app.ready) return 0;
        const area = app.pageArea();
        var widest: i32 = 0;
        for (sections) |s| {
            app.ui.beginMeasure();
            app.passPage(s.section, area) catch {};
            app.ui.end();
            widest = @max(widest, app.ui.measured.width.min);
        }
        return widest;
    }

    /// Makes the fonts for the desktop's font and lays the window out for
    /// them: enlarged as far as the screen allows, the font making up the
    /// rest (see `ui.FontConfig.zoom`).
    fn fitFonts(app: *App) !void {
        const cfg = fontConfig(&app.store);
        var z = app.win.fitZoom(cfg.zoom());
        try app.ui.theme.setFonts(app.lib, cfg.atZoom(z));
        app.layout();
        // A wider window may no longer fit at that zoom.
        const fit = app.win.fitZoom(cfg.zoom());
        if (fit != z) {
            z = fit;
            try app.ui.theme.setFonts(app.lib, cfg.atZoom(z));
            app.layout();
        }
        app.fitWindow();
        app.disp.setZoom(z);
    }

    /// Starts or stops the one-second tick.
    pub fn tick(app: *App, on: bool) void {
        if (on == app.ticking) return;
        app.ticking = on;
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (on) {
            spec.it_value.tv_sec = 1;
            spec.it_interval.tv_sec = 1;
        }
        _ = c.timerfd_settime(app.timer_fd, 0, &spec, null);
    }

    /// Draws the window in accent `a`: its palette, and the section
    /// icons shown held on the selection colour.
    pub fn setAccent(app: *App, a: ui.Palette.Accent) void {
        app.ui.theme.palette = .withAccent(a);
        for (app.icon_src, 0..) |src, n| {
            const img = onBack(src, app.ui.theme.palette.selection) catch continue;
            app.icons[n][1].release();
            app.icons[n][1] = img;
        }
        app.redraw();
    }

    /// Loads the section icons from the icon theme, and flattens them
    /// onto their band's gray and the selection colour `held`, replacing
    /// the ones loaded before unless this is the `first` time. A theme
    /// icon an earlier section shows is not shown again: Account and
    /// Users & Groups both offer system-users. On an error the sections
    /// not reached keep their icons.
    fn loadIcons(app: *App, held: ui.Color, first: bool) !void {
        const st = &app.store;
        var lookup: toolkit.icon_theme.Lookup = .init(gpa, st.io, st.env, st.home(), app.icon_theme, &.{});
        defer lookup.deinit();
        var used: [sections.len][]const u8 = undefined;
        for (sections, 0..) |s, n| {
            const src = try sectionIcon(&lookup, s.names, s.icon, used[0..n], &used[n]);
            errdefer src.release();
            const on_band = try onBack(src, band_backs[bandOf(s.section) % 2]);
            errdefer on_band.release();
            const on_held = try onBack(src, held);
            if (!first) {
                app.icon_src[n].release();
                for (app.icons[n]) |img| img.release();
            }
            app.icon_src[n] = src;
            app.icons[n] = .{ on_band, on_held };
        }
    }

    /// The Startup Disk section's icon, which its page shows for each disk.
    pub fn startupIcon(app: *const App) *raster.Image {
        return app.icon_src[@backingInt(Section.startup)];
    }

    pub fn redraw(app: *App) void {
        app.win.redraw();
    }

    /// Draws the window in the desktop's font as it is now, as GTK
    /// programs follow a change to it: the layout is enlarged to fit a
    /// larger font (see `ui.FontConfig.zoom`).
    pub fn reloadFonts(app: *App) void {
        app.fitFonts() catch return;
        const f = app.ui.theme.fonts.normal;
        for ([_]*ui.TextField{ &app.fonts.search, &app.bluetooth.field, &app.network.password, &app.lock.command }) |t| t.setFont(f);
        app.account.setFonts(app);
        app.users.setFonts(app);
        app.datetime.setFonts(app);
        app.about.setFonts(app);
        app.login.setFonts(app);
        app.desktop.setFonts(app);
        // The page shows the font as it is now, its sample at the new zoom.
        app.fonts.select(app);
        app.redraw();
    }

    /// GTK's settings changed, perhaps the font or the icon theme.
    fn onGtkSettings(ctx: *anyopaque, _: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const st = &app.store;
        if (app.gtk.changed(gpa, st.io, st.env, st.home())) app.reloadFonts();
        const theme = toolkit.icon_theme.userTheme(gpa, st.io, st.env, st.home()) catch return;
        if (std.mem.eql(u8, theme, app.icon_theme)) return gpa.free(theme);
        gpa.free(app.icon_theme);
        app.icon_theme = theme;
        app.loadIcons(app.ui.theme.palette.selection, false) catch {};
        app.bluetooth.forgetIcons();
        app.login.forgetIcons(app);
        app.redraw();
    }

    fn pass(app: *App) !void {
        const u = &app.ui;
        const pal = &u.theme.palette;
        const width = app.page_w;
        // The toolbar: the back button, and the page's title in the middle.
        const tb_h = app.toolbar_h;
        u.fill(.{ .w = width, .h = tb_h - 1 }, toolbar_back);
        u.fill(.{ .y = tb_h - 1, .w = width, .h = 1 }, pal.dark_gray);
        const f = u.theme.fonts.normal;
        const bh = u.theme.metrics.button_height;
        const back_label = "Back";
        const arrow_w = 10;
        const back: Rect = .{ .x = 12, .y = @divTrunc(tb_h - bh, 2), .w = 14 + arrow_w + 6 + ui.textWidth(f, back_label) + 14, .h = bh };
        const on_page = app.current != null;
        if (u.button(Id.of("back", 0), back, "", .{ .enabled = on_page })) app.show(null);
        if (u.painting()) {
            const col = if (on_page) pal.black else pal.disabled;
            const fh: i32 = @intCast(f.height);
            const pushed: i32 = @intFromBool(u.active == Id.of("back", 0) and back.contains(u.pointer));
            ui.look.arrow(u.canvas(), .{ .x = back.x + 14 + pushed, .y = back.y + pushed, .w = arrow_w, .h = back.h }, .left, arrow_w, col);
            u.text(f, back.x + 14 + arrow_w + 6 + pushed, back.y + @divTrunc(bh - fh, 2) + pushed, col, back_label);
        }
        const title = if (app.current) |s| sections[@backingInt(s)].title else "Control Centre";
        const tf = u.theme.title;
        const th: i32 = @intCast(tf.height);
        u.text(tf, @divTrunc(width - ui.textWidth(tf, title), 2), @divTrunc(tb_h - th, 2), pal.black, title);

        const section = app.current orelse return app.passGrid();
        u.fill(.{ .y = tb_h, .w = width, .h = app.height - tb_h }, pal.gray);
        // The page, scrolling when the window is too short for it.
        const s = u.beginScroll(Id.of("page", 0), app.pageView(), page_top_margin + app.page_h + page_bottom_margin, &app.page_top);
        defer u.endScroll(s);
        try app.passPage(section, pageIn(s.content));
    }

    /// The sections as icons with their titles beneath, in bands of
    /// alternating gray; a click on one opens its page.
    fn passGrid(app: *App) void {
        const u = &app.ui;
        const pal = &u.theme.palette;
        const f = u.theme.fonts.normal;
        const cols = app.gridColumns();
        const cell_w = @divTrunc(app.page_w - 2 * 12, @as(i32, @intCast(cols)));
        var y = app.toolbar_h;
        for (bands, 0..) |band, b| {
            const band_h = app.bandHeight(band);
            u.fill(.{ .y = y, .w = app.page_w, .h = band_h }, band_backs[b % 2]);
            u.fill(.{ .y = y + band_h, .w = app.page_w, .h = 1 }, pal.shade);
            var n: usize = 0;
            for (band) |section| {
                if (!app.shown(section)) continue;
                defer n += 1;
                const i = @backingInt(section);
                const r: Rect = .{
                    .x = 12 + @as(i32, @intCast(n % cols)) * cell_w,
                    .y = y + 8 + @as(i32, @intCast(n / cols)) * app.cell_h,
                    .w = cell_w,
                    .h = app.cell_h,
                };
                const id = Id.of("section", i);
                _ = u.pressIn(id, r);
                if (u.dragging(id)) u.changed = true;
                const held = u.active == id and r.contains(u.pointer);
                if (u.released(id) and r.contains(u.pointer)) app.show(section);
                const icon: Rect = .{ .x = r.x + @divTrunc(cell_w - icon_size, 2), .y = r.y + 8, .w = icon_size, .h = icon_size };
                if (held) {
                    const hi = icon.inset(-4);
                    u.fill(hi, pal.selection);
                    if (u.painting()) u.canvas().outline(hi, pal.selection_edge);
                }
                u.image(app.icons[i][@intFromBool(held)], icon);
                if (u.painting()) ui.paintText(u.canvas(), f, r.x + 4, icon.y + icon_size + 6, cell_w - 8, .center, pal.black, true, sections[i].title);
            }
            y += band_h + 1;
        }
        // Below the grid while the window shrinks to it.
        u.fill(.{ .y = y, .w = app.page_w, .h = app.win.height - y }, pal.gray);
    }

    fn passPage(app: *App, section: Section, area: Rect) !void {
        switch (section) {
            .displays => try app.displays.pass(app, area),
            .background => try app.background.pass(app, area),
            .appearance => try app.appearance.pass(app, area),
            .fonts => try app.fonts.pass(app, area),
            .keyboard => try app.keyboard.pass(app, area),
            .shortcuts => try app.shortcuts.pass(app, area),
            .mouse => try app.mouse.pass(app, area),
            .network => try app.network.pass(app, area),
            .bluetooth => try app.bluetooth.pass(app, area),
            .sound => try app.sound.pass(app, area),
            .notifications => try app.notifications.pass(app, area),
            .lock => try app.lock.pass(app, area),
            .power => try app.power.pass(app, area),
            .account => try app.account.pass(app, area),
            .users => try app.users.pass(app, area),
            .datetime => try app.datetime.pass(app, area),
            .about => try app.about.pass(app, area),
            .startup => try app.startup.pass(app, area),
            .apps => try app.apps.pass(app, area),
            .login => try app.login.pass(app, area),
            .windows => try app.windows.pass(app, area),
            .dock => try app.dock.pass(app, area),
            .desktop => try app.desktop.pass(app, area),
        }
    }

    /// The page being left closes its pop-ups and stops counting down.
    fn leavePages(app: *App) void {
        app.displays.leave(app);
        app.bluetooth.leave();
        app.network.leave();
        app.shortcuts.leave(app);
    }

    fn paint(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        // Input between paints is handled at the height painted.
        app.page_h = app.pageHeight();
        app.ui.begin(.none, p.surface());
        app.pass() catch |e| std.log.err("drawing the window: {t}", .{e});
        app.ui.end();
        app.ui.changed = false;
        return null;
    }

    fn overlay(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        const r = app.ui.overlay(p.surface());
        if (app.fade) |*f| blendOld(p, &f.old, f.alpha);
        return r;
    }

    fn input(ctx: *anyopaque, ev: client.Input) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        // A shortcut being recorded takes the keys as they are, with
        // Super, and stops when the window loses the keyboard.
        if (app.shortcuts.isRecording()) switch (ev) {
            .key => |k| {
                if (!k.repeat) app.shortcuts.recordKey(app, k.sym, k.mods, k.code);
                app.win.redraw();
                return;
            },
            .focus => |on| if (!on) {
                app.shortcuts.stopRecording(app);
                app.win.redraw();
            },
            else => {},
        };
        const u = &app.ui;
        const e = client.uiEvent(u, ev) orelse return;
        u.begin(e, null);
        app.pass() catch |err| std.log.err("handling input: {t}", .{err});
        u.end();
        app.win.redrawAfter(u, e);
        if (app.going) |g| {
            app.going = null;
            app.switchTo(g);
        }
    }

    fn onClose(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.disp.quit();
    }

    fn onWake(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        app.background.wake(app);
        app.account.wake();
        app.bluetooth.bus.ready();
        app.network.bus.ready();
        app.sysbus.ready();
        app.win.redraw();
    }

    /// timedated, hostnamed or AccountsService sent something.
    fn onSysbus(ctx: *anyopaque, _: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.sysbus.ready();
        app.win.redraw();
    }

    /// NetworkManager or wifid sent something.
    fn onNetworkManager(ctx: *anyopaque, _: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.network.bus.ready();
        app.win.redraw();
    }

    /// BlueZ sent something.
    fn onBluez(ctx: *anyopaque, _: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.bluetooth.bus.ready();
        app.win.redraw();
    }

    fn onTick(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        app.displays.tick(app);
        if (app.current == .power) app.power.tick();
        app.win.redraw();
    }
};

/// The first of `names` the icon theme draws, picked for the grid's size
/// and drawn at twice it, when it is SVG, for screens that scale; else
/// the section's own XPM `xpm`. Names in `taken` are passed over; the
/// name drawn, or "", goes in `name_out`.
fn sectionIcon(lookup: *toolkit.icon_theme.Lookup, names: []const []const u8, xpm: []const u8, taken: []const []const u8, name_out: *[]const u8) !*raster.Image {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    name_out.* = "";
    next: for (names) |name| {
        for (taken) |t| if (std.mem.eql(u8, t, name)) continue :next;
        const path = lookup.find(name, icon_size, &buf) orelse continue;
        const img = raster.loadImage(gpa, path, .{ .svg_size = 2 * icon_size }) catch continue;
        name_out.* = name;
        return img;
    }
    return raster.loadXpm(gpa, xpm);
}

/// `icon` flattened onto `back`.
fn onBack(icon: *raster.Image, back: ui.Color) !*raster.Image {
    const img = try raster.Image.create(gpa, icon.width, icon.height, false);
    raster.clearImage(img, raster.Color.rgb(back.r, back.g, back.b));
    raster.combineImages(img, icon);
    return img;
}

/// The desktop's font from GTK's settings, as GTK and Qt programs draw
/// with; else WINGs' SystemFont, BoldSystemFont and DefaultFontSize from
/// WMGLOBAL.
pub fn fontConfig(store: *Store) ui.FontConfig {
    if (toolkit.gtk_settings.fontConfig(gpa, store.io, store.env, store.home())) |g| return g;
    var cfg: ui.FontConfig = .{};
    if (store.read("WMGLOBAL", "SystemFont")) |v| {
        defer v.release();
        if (v.getString()) |s| cfg.system_font = gpa.dupe(u8, s) catch cfg.system_font;
    }
    if (store.read("WMGLOBAL", "BoldSystemFont")) |v| {
        defer v.release();
        if (v.getString()) |s| cfg.bold_system_font = gpa.dupe(u8, s) catch cfg.bold_system_font;
    }
    if (store.read("WMGLOBAL", "DefaultFontSize")) |v| {
        defer v.release();
        if (v.getString()) |s| if (std.fmt.parseInt(i32, s, 10)) |n| {
            if (n > 0) cfg.default_font_size = n;
        } else |_| {};
    }
    return cfg;
}

fn usage() u8 {
    std.debug.print(
        \\Usage: waystep-control-centre [--page displays|background|appearance|fonts|keyboard|shortcuts|mouse|network|bluetooth|sound|notifications|lock|power|account|users|datetime|startup|about|apps|login|windows|dock|desktop]
        \\
        \\Changes WayStep's displays, background, theme, fonts, how windows,
        \\the Dock and the desktop behave, keyboard, keyboard shortcuts,
        \\mouse and touchpad, network, Bluetooth, sound,
        \\notifications, screen lock, power, your account, users, date and
        \\time, the startup disk, default applications and the programs that
        \\open at login, and says what the computer is.
        \\
    , .{});
    return 1;
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    var start: ?Section = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            std.debug.print("waystep-control-centre {s}\n", .{build_options.version});
            return 0;
        } else if (std.mem.eql(u8, a, "--page") and i + 1 < args.len) {
            i += 1;
            start = std.meta.stringToEnum(Section, args[i]) orelse return usage();
        } else return usage();
    }
    return run(init, start) catch |e| {
        std.debug.print("waystep-control-centre: {t}\n", .{e});
        return 1;
    };
}

fn run(init: std.process.Init, start: ?Section) !u8 {
    toolkit.proplist.setCaseSensitive(false);
    const app = try gpa.create(App);
    app.store = Store.init(gpa, init.io, init.environ_map, .{ .prog = "waystep-control-centre", .version = build_options.version, .pkgdatadir = build_options.pkgdatadir, .pkgconfdir = build_options.pkgconfdir });
    ui.scroller_arrows.* = .read(gpa, init.io, init.environ_map);
    const accent = ui.readAccent(gpa, init.io, init.environ_map);
    app.lib = try gpa.create(toolkit.font.Library);
    app.lib.* = try toolkit.font.Library.init(gpa, .{});
    app.gtk = .init(gpa, init.io, init.environ_map, app.store.home());
    app.current = start;
    app.icon_theme = try toolkit.icon_theme.userTheme(gpa, init.io, init.environ_map, app.store.home());
    try app.loadIcons(ui.Palette.withAccent(accent).selection, true);
    app.timer_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
    app.ticking = false;
    app.ready = false;
    app.page_w = base_page_w;
    app.page_h = 0;
    app.page_top = 0;
    app.wake_fd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
    app.anim_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
    app.going = null;
    app.fade = null;
    app.cache = .{ .gpa = gpa };
    app.disp = try client.Display.connect();
    app.win = try app.disp.window(.{ .ctx = app, .paint = App.paint, .overlay = App.overlay, .ui = &app.ui, .input = App.input, .close = App.onClose }, "WayStep Control Centre", "waystep-control-centre", base_page_w, base_height);
    // Its size follows its contents: the compositor does not resize it.
    app.win.setFixed();
    // The first configure, with the screen's bounds the zoom must fit.
    _ = c.wl_display_roundtrip(app.disp.display);
    // Made for WINGs' default font, then for the desktop's.
    app.ui = try Ui.init(gpa, app.lib, .{});
    app.ui.theme.palette = .withAccent(accent);
    try app.fitFonts();
    app.displays = Displays.init(app);
    app.background = Background.init(app);
    app.appearance = Appearance.init(app);
    app.fonts = Fonts.init(app);
    app.apps = Apps.init(app);
    app.keyboard = Keyboard.init(app);
    app.shortcuts = Shortcuts.init(app);
    app.mouse = Mouse.init(app);
    app.network = Network.init(app);
    app.bluetooth = Bluetooth.init(app);
    app.sound = Sound.init(app);
    app.notifications = NotificationsPage.init(app);
    app.lock = Lock.init(app);
    app.power = Power.init(app);
    app.power.open(app);
    app.account = Account.init(app);
    app.sysbus = try gpa.create(sysbus.Bus);
    app.sysbus.* = .{};
    app.sysbus.open(app.wake_fd);
    app.users = Users.init(app);
    app.datetime = DateTime.init(app);
    app.about = About.init(app);
    app.startup = Startup.init(app);
    app.login = Login.init(app);
    app.windows = Windows.init(app);
    app.dock = Dock.init(app);
    app.desktop = Desktop.init(app);
    // Laid out again, now the pages can say how wide they need to be.
    app.ready = true;
    try app.fitFonts();
    app.disp.watch(app.gtk.fd, app, App.onGtkSettings);
    app.disp.watch(app.timer_fd, app, App.onTick);
    if (start == .power or start == .datetime) app.tick(true);
    app.disp.watch(app.wake_fd, app, App.onWake);
    app.disp.watch(app.anim_fd, app, App.onAnim);
    app.disp.watch(app.network.bus.fd, app, App.onNetworkManager);
    app.disp.watch(app.bluetooth.bus.fd, app, App.onBluez);
    if (app.sysbus.fd >= 0) app.disp.watch(app.sysbus.fd, app, App.onSysbus);
    app.disp.run();
    return 0;
}

test {
    _ = @import("helper.zig");
    _ = @import("elevate.zig");
    _ = @import("pages/appearance.zig");
    _ = @import("pages/background.zig");
    _ = @import("pages/fonts.zig");
    _ = @import("pages/apps.zig");
    _ = @import("pages/keyboard.zig");
    _ = @import("pages/shortcuts.zig");
    _ = @import("pages/power.zig");
    _ = @import("bluez.zig");
    _ = @import("nm.zig");
    _ = @import("wifid.zig");
    _ = @import("thumbs.zig");
    _ = @import("portal.zig");
    _ = @import("passwd.zig");
    _ = @import("fprint.zig");
    _ = @import("pages/account.zig");
    _ = @import("preview.zig");
    _ = @import("sysbus.zig");
    _ = @import("pages/datetime.zig");
    _ = @import("pages/about.zig");
    _ = @import("pages/users.zig");
    _ = @import("pages/login.zig");
}
