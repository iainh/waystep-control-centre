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
| Keyboard | The layouts in use, in order, chosen from XKB's list with a search (`KeyboardLayouts`); the keys that switch layouts, what Caps Lock does, the Compose key and the alternate characters key (`KeyboardOptions`, keeping options set by hand); Num Lock at start; and key repeat (`KeyRepeat`, `KeyRepeatDelay`, `KeyRepeatRate`). |
| Mouse & Touchpad | The primary button and double-click delay; each kind's speed, acceleration, scroll speed, natural scrolling and middle click; whether the touchpad is on, tap to click, tap and drag, drag lock, disable while typing, how it scrolls, how it right-clicks and what a two-finger tap does. WayStep sets them on every device through libinput. |
| Network | Each wired connection, with its address, gateway and DNS, to connect or disconnect; turning Wi-Fi on and off; and the Wi-Fi networks nearby, strongest first, with a padlock on secured ones, to join, disconnect or forget. Joining a secured network the first time asks for its WPA password on the page; NetworkManager saves it, so the network is joined again by itself, and one that fails to join is not kept. WEP and enterprise (802.1X) networks are not set up here. It talks to NetworkManager over the system bus. |
| Bluetooth | Turning Bluetooth on and off and being visible to other devices; the devices set up, with whether they are connected and their battery, to connect, disconnect or forget; and devices nearby, found while the page shows and listed nearest first, to set up, answering the device's PIN or number question on the page. Devices set up are trusted, so they connect again by themselves. Each device shows its type's icon from the icon theme, and its type and maker; the maker's name comes from BlueZ's libbluetooth when it is installed. It talks to BlueZ over the system bus. |
| Sound | The output sounds play through, its volume, balance and mute; the input recorded from, its volume and mute; and each program playing sound, with its volume, mute and the output it plays through. It talks to PipeWire through its PulseAudio service (pipewire-pulse), or to PulseAudio, and changes apply at once. |
| Notifications | Whether WayStep shows notifications, Do Not Disturb (critical ones still show), the corner or edge they appear at, picked on a picture of the screen (`NotificationPosition`), and how long they stay (`NotificationTimeout`). A button sends a test notification. |
| Screen Lock | When the screen blanks (`ScreenBlankDelay`) and whether it dims first (`ScreenDim`), whether and how long after blanking it locks (`ScreenLock`, `ScreenLockDelay`), locking before sleep (`LockOnSuspend`) and the locker program (`LockCommand`, waystep-lock by default), with a warning when it isn't installed. Lock Now locks at once through logind. |
| Power | The battery's charge, what it is doing and the time left, and how much of its original charge it holds, from UPower; Preserve Battery Health, UPower's charge limit, where the battery supports one; the power mode (Performance, Balanced, Power Saver) when power-profiles-daemon runs, and whether low battery switches to Power Saver (`PowerSaverOnLowBattery`); the battery levels WayStep warns at and what it does when the battery is nearly empty (`LowBatteryLevel`, `CriticalBatteryLevel`, `CriticalBatteryAction`); how long without input before the computer suspends, on battery and plugged in (`SuspendOnBatteryDelay`, `SuspendOnACDelay`); and what the power button and closing the lid do (`PowerButtonAction`, `LidCloseAction`): suspend, hibernate where the computer can, shut down, lock the screen or nothing. |
| Account | The picture the login screen shows, chosen from WayStep's account pictures or any picture, cropped square to at most 256 pixels and kept as `~/.face`, readable by anyone so the login screen can show it; the full name, through AccountsService; and the password, through `passwd`, which asks PAM to check the current password and the new one's strength. With a fingerprint reader, such as a Mac's Touch ID, the fingerprints fprintd keeps for you: adding one, following the reader's steps, and removing one, which ask polkit and so the polkit agent for your password. It also says where Touch ID works, from the PAM services that use `pam_fprintd`, and whether it needs the password after a restart, from Aurora's `/etc/aurora/touchid.conf`; an administrator changes those. Without AccountsService the full name shows but can't be changed here; with it the picture goes to AccountsService too, which GNOME's and KDE's login screens read. |
| Users & Groups | The people who use the computer, from AccountsService, with their pictures, full names and whether each is an administrator or a standard user; adding a user, with a full name, an account name offered from it, a type and a password, which AccountsService is given as a crypt(3) hash made with libcrypt, as GNOME's Users panel gives it; deleting a user, keeping or deleting their home folder; and making another user an administrator or a standard user. It won't delete your own account or make the only administrator a standard user, and your own picture, name and password stay on the Account page, which a button opens. |
| Date & Time | The date and time, ticking, and the time zone, through systemd-timedated: setting the time automatically from the network, where timedated can; the date and time typed in when it is off; and the time zone, chosen from timedated's list with a search. They apply to everyone who uses the computer. |
| About | What the computer is, as macOS's About This Mac says: its model, processor, memory, operating system and kernel, from systemd-hostnamed and, where it says nothing, the firmware and `/proc`; and its name, which sets hostnamed's pretty name and a hostname made from it of lowercase letters, digits and hyphens, the name the network and the login screen's title bar show. |

It writes the defaults domains with the same code as WayStep's
`waystep-wdwrite`, `waystep-setbg` and `waystep-setstyle`, and a running
WayStep applies the change at once.

`--page displays|background|appearance|fonts|keyboard|mouse|network|bluetooth|sound|notifications|lock|power|account|users|datetime|about|apps` opens on a section.

## Building

It builds against [wstk](https://github.com/iainh/wstk), the WayStep Toolkit, which `zig build`
fetches at the version `build.zig.zon` pins (`zig build --fork=../wstk`
uses a checkout instead) and which provides the immediate-mode
widgets, fonts, raster images, defaults domains and themes, and reads
one protocol from a WayStep source tree beside it (`../waystep`).
Beyond their requirements it needs
`wayland-client`, `wayland-protocols` and libxcrypt. At run time the
Account page uses AccountsService, if it is installed, to change the full
name; Users & Groups needs it, and Date & Time and About need
systemd-timedated and systemd-hostnamed.

Changes to users, the date, time and time zone and the computer's name
ask polkit, so the session's polkit agent asks for an administrator's
password. A prompt dismissed leaves the page as it was.

```sh
zig build -Doptimize=ReleaseSafe --prefix /usr/local install
```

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
