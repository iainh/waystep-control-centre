# WayStep Control Centre

`waystep-control-centre` changes WayStep's settings in one window, drawn
with WayStep's toolkit: its port of Window Maker's WINGs, in a look
borrowed from Haiku. Its layout follows the classic macOS System
Preferences: it opens on a grid of the sections' icons, in bands by kind,
drawn by the icon theme chosen on the Appearance page, or by its own
icons where the theme has none, and clicking one shows its page, with a
Back button above it to return to the grid. Each change of view fades
across while the window's height
slides to fit, unless WayStep's `DisableAnimations` is set. Changes apply
as they are made.

| Section | What it sets |
| --- | --- |
| Displays | Each display's resolution, refresh rate and scale, and how the displays are arranged, through wlr-output-management. Apply asks to keep the change and goes back after 15 seconds. A kept change is saved in WayStep's `OutputLayout`, under each monitor's make, model and serial number. |
| Background | `WorkspaceBack`: a colour, a two-colour gradient, or a picture, stretched, fitted, filling, centred or tiled. Pictures come from WayStep's Backgrounds, the system's wallpapers (`$XDG_DATA_DIRS/wallpapers` and `/backgrounds`, KDE wallpaper packages included), `~/Pictures`, and folders you add by typing their path; added folders are kept in `~/.config/waystep/ControlCentre`. |
| Appearance | The theme pack or style, loaded as `waystep-setstyle` loads it, optionally keeping your fonts, with a preview; the pointer's theme and size (`CursorTheme`, `CursorSize`); the icon theme, from the visible themes in the icon directories, set as GTK's `gtk-icon-theme-name` in `gtk-3.0` and `gtk-4.0`'s `settings.ini` and in GSettings, which WayStep's file manager and GTK programs use. |
| Fonts | The font programs use, first: GTK's `gtk-font-name` in `gtk-3.0` and `gtk-4.0`'s `settings.ini` and GSettings' `font-name`, in points. WayStep, its file manager and this window read it too and change at once, their layouts enlarged to fit a larger font. Then WayStep's own fonts for window titles, menus, icon titles, the Clip and large displays, as WPrefs sets them, in pixels. Each takes a family, bold, italic and a size. |
| Windows | How windows take the focus, from a click or the pointer (`FocusMode`), how long before the window under the pointer comes to the front (`RaiseDelay`), focusing new windows (`AutoFocus`) and whether a focusing click reaches the window (`IgnoreFocusClick`); where new windows go (`WindowPlacement`); showing contents while moving and resizing (`OpaqueMove`, `OpaqueResize`, `OpaqueMoveResizeKeyboard`), where the position and size show (`MoveDisplay`, `ResizeDisplay`), what dragging a maximized window does (`DragMaximizedWindow`), edge resistance or attraction (`EdgeResistance`, `Attraction`), the resize border and snapping (`ResizeEdgeWidth`, `ResizeSnapDistance`); tiling windows dragged to an edge or corner and the size of those zones (`WindowSnapping`, `SnapEdgeDetect`, `SnapCornerDetect`); and frames: shadows (`WindowShadows`), corner rounding (`FrameCornerRadius`), shading speed (`ShadeSpeed`), full screen on a title bar double click (`DbClickFullScreen`), title balloons (`WindowTitleBalloons`) and force-closing without asking (`DontConfirmKill`). |
| Dock & Icons | Showing the Dock, the Clip and drawers (`DisableDock`, `DisableClip`, `DisableDrawers`; WayStep shows them again only after a restart), merging the Clip into the Dock (`ClipMergedInDock`), keeping the Dock on the main display (`KeepDockOnPrimaryHead`) and opening docked programs with one click (`SingleClickLaunch`); the icons' size (`IconSize`), where minimized windows' icons go (`IconPosition`), keeping them arranged (`AutoArrangeIcons`), whether minimized windows get an icon (`DisableMiniwindows`) and their title balloons (`MiniwindowTitleBalloons`); and animation: on or off (`DisableAnimations`), the minimizing effect (`IconificationStyle`), icon speed (`IconSlideSpeed`) and bouncing icons (`DoNotMakeAppIconsBounce`, `BounceAppIconsWhenUrgent`). |
| Desktop | What going past the last workspace does (`CycleWorkspaces`, `AdvanceToNewWorkspace`), dragging windows past a screen edge to the next workspace (`DontLinkWorkspaces`), the workspace map (`EnableWorkspacePager`) and where a workspace's name shows (`WorkspaceNameDisplayPosition`); what each button and the wheel do on the empty desktop (`MouseLeftButtonAction`, `MouseMiddleButtonAction`, `MouseRightButtonAction`, `MouseWheelAction`); the hot corners, how long the pointer rests and how big a corner is (`HotCorners`, `HotCornerDelay`, `HotCornerEdge`), and the command each corner runs (`HotCornerActions`), saved on Return or on leaving its field; window switching (`StrictWindozeCycle`, `SwitchPanelOnlyOpen`, `CycleIgnoreMinimized`), menus (`ScrollableMenus`, `WrapMenus`, `AlignSubmenus`) and the alert (`BellMode`). |
| Keyboard | The layouts in use, in order, chosen from XKB's list with a search (`KeyboardLayouts`); the keys that switch layouts, what Caps Lock does, the Compose key and the alternate characters key (`KeyboardOptions`, keeping options set by hand); Num Lock at start; and key repeat (`KeyRepeat`, `KeyRepeatDelay`, `KeyRepeatRate`). Where the keyboard is lit, its backlight's brightness (`KeyboardBacklight`), whether the light sensor lights it only in low light, where there is a sensor (`KeyboardBacklightAuto`), and how long without input before it turns off (`KeyboardBacklightIdleDelay`). |
| Shortcuts | The keys for 30 of WayStep's commonest actions, grouped into windows, switching, workspaces and menus, each one of WayStep's key bindings (`CloseKey`, `OverviewKey`, `TileWindowsKey` and the like). Change, or a double click, records a new shortcut: the window asks WayStep for every key meanwhile, so a key WayStep already uses can be recorded too. Escape stops recording, Backspace leaves the action without a shortcut, and a shortcut another action had moves to the new one. Clear removes a shortcut and Restore Default puts WayStep's back. |
| Mouse & Touchpad | The primary button and double-click delay; each kind's speed, acceleration, scroll speed, natural scrolling and middle click; whether the touchpad is on, tap to click, tap and drag, drag lock, disable while typing, how it scrolls, how it right-clicks and what a two-finger tap does. WayStep sets them on every device through libinput. What a four-finger swipe each way does: the window overview, tiling the windows, the next or previous workspace, or nothing (`SwipeUpAction`, `SwipeDownAction`, `SwipeLeftAction`, `SwipeRightAction`). |
| Network | Each wired connection, with its address, gateway and DNS, to connect or disconnect; turning Wi-Fi on and off; and the Wi-Fi networks nearby, strongest first, with a padlock on secured ones, to join, disconnect or forget. Joining a secured network the first time asks for its WPA password on the page; NetworkManager or wifid saves it, so the network is joined again by itself, and one that fails to join is not kept. WEP and enterprise (802.1X) networks are not set up here. Where wifid runs instead, it talks to wifid through its socket, `/run/wifid/io.wifid`; otherwise to NetworkManager over the system bus. |
| Bluetooth | Turning Bluetooth on and off and being visible to other devices; the devices set up, with whether they are connected and their battery, to connect, disconnect or forget; and devices nearby, found while the page shows and listed nearest first, to set up, answering the device's PIN or number question on the page. Devices set up are trusted, so they connect again by themselves. Each device shows its type's icon from the icon theme, and its type and maker; the maker's name comes from BlueZ's libbluetooth when it is installed. It talks to BlueZ over the system bus. |
| Sound | The output sounds play through, its volume, balance and mute; the input recorded from, its volume and mute; and each program playing sound, with its volume, mute and the output it plays through. It talks to PipeWire through its PulseAudio service (pipewire-pulse), or to PulseAudio, and changes apply at once. |
| Notifications | Whether WayStep shows notifications, Do Not Disturb (critical ones still show), the corner or edge they appear at, picked on a picture of the screen (`NotificationPosition`), and how long they stay (`NotificationTimeout`). A button sends a test notification. |
| Screen Lock | When the screen blanks (`ScreenBlankDelay`) and whether it dims first (`ScreenDim`), whether and how long after blanking it locks (`ScreenLock`, `ScreenLockDelay`), locking before sleep (`LockOnSuspend`) and the locker program (`LockCommand`, waystep-lock by default), with a warning when it isn't installed. Lock Now locks at once through logind. |
| Power | The battery's charge, what it is doing and the time left, and how much of its original charge it holds, from UPower; Preserve Battery Health, UPower's charge limit, where the battery supports one; the power mode (Performance, Balanced, Power Saver) when power-profiles-daemon runs, and whether low battery switches to Power Saver (`PowerSaverOnLowBattery`); the battery levels WayStep warns at and what it does when the battery is nearly empty (`LowBatteryLevel`, `CriticalBatteryLevel`, `CriticalBatteryAction`); how long without input before the computer suspends, on battery and plugged in (`SuspendOnBatteryDelay`, `SuspendOnACDelay`); and what the power button and closing the lid do (`PowerButtonAction`, `LidCloseAction`): suspend, hibernate where the computer can, shut down, lock the screen or nothing. |
| Account | The picture the login screen shows, chosen from WayStep's account pictures or any picture, cropped square to at most 256 pixels and kept as `~/.face`, readable by anyone so the login screen can show it; the full name, through AccountsService; and the password, through `passwd`, which asks PAM to check the current password and the new one's strength. With a fingerprint reader, such as a Mac's Touch ID, the fingerprints fprintd keeps for you: adding one, following the reader's steps, and removing one, which ask polkit and so the polkit agent for your password. Check boxes turn Touch ID on and off for unlocking the screen, sudo and administrator prompts, by the one `pam_fprintd` line in `/etc/pam.d/waystep-lock-fingerprint`, `sudo` and `polkit-1`, and set whether it requires the password after a restart, Aurora's `require_password_after_boot` in `/etc/aurora/touchid.conf`, which applies from the next restart. These are the computer's, so each change asks for an administrator's password. Turning one off comments the line out with a `#`, and turning it on removes the `#` again, or adds `-auth sufficient pam_fprintd.so` in front of the service's first auth line, as Aurora's `touchid-pam` does; nothing else in the file changes. Off for the screen lock means waystep-lock's fingerprint check finds nothing to run and stops, so the lock takes only the password. Without AccountsService the full name shows but can't be changed here; with it the picture goes to AccountsService too, which GNOME's and KDE's login screens read. |
| Users & Groups | The people who use the computer, from AccountsService, with their pictures, full names and whether each is an administrator or a standard user; adding a user, with a full name, an account name offered from it, a type and a password, which AccountsService is given as a crypt(3) hash made with libcrypt, as GNOME's Users panel gives it; deleting a user, keeping or deleting their home folder; and making another user an administrator or a standard user. It won't delete your own account or make the only administrator a standard user, and your own picture, name and password stay on the Account page, which a button opens. |
| Login Items | The programs that open when you log in: the freedesktop autostart entries in `~/.config/autostart` and the system's `/etc/xdg/autostart` that apply to WayStep, which systemd's `xdg-desktop-autostart.target` runs for WayStep's session. Each has a check box; turning one off writes `Hidden=true` in your own copy, as GNOME and KDE do, so the system's files are never changed, and turning a system entry back on deletes a copy that only hid it. Add copies an installed application's desktop file there, or writes one for a command typed in, run with `sh -c`; Remove deletes your own entries. Below them, Allow in the Background lists the user services that `waystep-session.target` starts, such as waystep-tray, turned on and off through the systemd user manager as `systemctl --user enable` and `disable` do. One enabled for all users, under `/etc/systemd/user`, shows dimmed: only an administrator can turn it off. Changes apply at the next login. |
| Date & Time | The date and time, ticking, and the time zone, through systemd-timedated: setting the time automatically from the network, where timedated can; the date and time typed in when it is off; and the time zone, chosen from timedated's list with a search. They apply to everyone who uses the computer. |
| Startup Disk | On a Mac with Apple silicon running Aurora, and only where `aurora-bless` is installed: the disks the Mac can start up from, as large icons with their names, the one it starts up from selected. Only root can read the Mac's NVRAM, so the page opens locked, as macOS's panes do: clicking the lock asks for an administrator's password, which polkit keeps for a few minutes, and shows the disks. Clicking one makes it the startup disk, or, with Just for the next restart, the disk for the next restart only (`aurora-bless --next`), which Clear takes back. Restart asks first, then asks logind to restart. |
| About | What the computer is, as macOS's About This Mac says: its model, processor, memory, operating system and kernel, from systemd-hostnamed and, where it says nothing, the firmware and `/proc`; and its name, which sets hostnamed's pretty name and a hostname made from it of lowercase letters, digits and hyphens, the name the network and the login screen's title bar show. |

It writes the defaults domains with the same code as WayStep's
`waystep-wdwrite`, `waystep-setbg` and `waystep-setstyle`, and a running
WayStep applies the change at once.

`--page displays|background|appearance|fonts|keyboard|mouse|network|bluetooth|sound|notifications|lock|power|account|users|datetime|startup|about|apps|login` opens on a section.

## Building

It builds against [wstk](https://github.com/iainh/wstk), the WayStep Toolkit, which `zig build`
fetches at the version `build.zig.zon` pins (`zig build --fork=../wstk`
uses a checkout instead) and which provides the immediate-mode
widgets, fonts, raster images, defaults domains and themes, and the
client code of the wlroots output management protocol.
Beyond their requirements it needs
`wayland-client`, `wayland-protocols` and libxcrypt. At run time the
Account page uses AccountsService, if it is installed, to change the full
name; Users & Groups needs it, and Date & Time and About need
systemd-timedated and systemd-hostnamed.

Changes to users, the date, time and time zone and the computer's name
ask polkit, so the session's polkit agent asks for an administrator's
password. A prompt dismissed leaves the page as it was. So do the startup
disk and where Touch ID works, which only root can change: the control
centre runs its helper for them with `pkexec`, while the window goes on
drawing.

```sh
zig build -Doptimize=ReleaseSafe --prefix /usr/local install
```

This installs, beside the program, its root helper as
`libexec/waystep-control-centre-helper` and the polkit actions that let
`pkexec` run it as `share/polkit-1/actions/org.waystep.control-centre.policy`,
which names the helper by its installed path:
`org.waystep.control-centre.startup-disk` for its `bless` commands and
`org.waystep.control-centre.touchid` for its `touchid` ones. Active
sessions are asked for an administrator's password once, kept for a few
minutes. The helper links no toolkit and no libc and takes only:

- `bless list`, which prints each startup disk, marked as the one the
  computer starts up from and the one for the next restart;
- `bless set NAME [next]`, for a NAME `aurora-bless --list-volumes` lists
  exactly once, and `bless clear-next`, both running `/usr/bin/aurora-bless`
  with `-y`;
- `touchid sudo|polkit-1|waystep-lock-fingerprint on|off` and
  `touchid after-boot yes|no`.

It replaces a file atomically, a new file beside it with its owner and
mode, synced and renamed over it, and refuses one that is missing, a
symbolic link, or one it cannot read with certainty (an `@include`, a line
continued with `\`, `pam_fprintd` twice or not on an auth line, a setting
twice), as a broken PAM file can lock everyone out. Anything else is
refused, each with its own exit status. `--root DIR`, refused when it runs
as root, runs it on a copy of the system under DIR, for testing; the
control centre runs `$WAYSTEP_CONTROL_CENTRE_PKEXEC` instead of `pkexec`
when it is set, so tests can run the helper with it.

It finds WayStep's data and global defaults where it was built to look,
else in `$XDG_DATA_DIRS/waystep` and the matching `etc/waystep` or
`/etc/waystep`, so it runs from its build tree beside an installed
WayStep. `WAYSTEP_PKGDATADIR` and `WAYSTEP_PKGCONFDIR` override both.

Its icon, in `data/icons`, is drawn in the style of WayStep's own icons
and installs into the hicolor theme at 64, 128 and 256 pixels.

`data/avatars` holds thirteen account pictures in the same style: objects
in greys with one amber detail, 512 pixels square on a transparent
background, so the login screen's icon tile shows around them. They
install into `share/pixmaps/faces/waystep`, a folder of their own beside
other desktops' pictures.

Licence: GPL-2.0-or-later, like WayStep, icon and account pictures included. See `COPYING`.
