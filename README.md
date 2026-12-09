# WayStep Control Centre

`waystep-control-centre` changes WayStep's settings in one window, drawn
with WayStep's port of Window Maker's WINGs toolkit. Its look follows
WPrefs; its layout follows GNOME Settings and macOS System Settings, with
sections in a sidebar and changes applied as they are made.

| Section | What it sets |
| --- | --- |
| Displays | Each display's resolution, refresh rate and scale, and how the displays are arranged, through wlr-output-management. Apply asks to keep the change and goes back after 15 seconds. A kept change is saved in WayStep's `OutputLayout`, under each monitor's make, model and serial number. |
| Background | `WorkspaceBack`: a colour, a two-colour gradient, or a picture from the Backgrounds directories or any file, stretched, fitted, filling, centred or tiled. |
| Appearance | The theme pack or style, loaded as `waystep-setstyle` loads it, optionally keeping your fonts, with a preview; the pointer's theme and size (`CursorTheme`, `CursorSize`). |

It writes the defaults domains with the same code as WayStep's
`waystep-wdwrite`, `waystep-setbg` and `waystep-setstyle`, and a running
WayStep applies the change at once.

`--page displays|background|appearance` opens on a section.

## Building

It builds against a WayStep source tree beside this one (`../waystep`, see
`build.zig.zon`), whose `src/toolkit.zig` exports the WINGs widgets,
fonts, raster images, defaults domains and themes. Beyond WayStep's own
requirements it needs `wayland-client` and `wayland-protocols`.

```sh
zig build -Doptimize=ReleaseSafe --prefix /usr/local install
```

Use the same `--prefix`, `-Ddatadir` and `-Dsysconfdir` as WayStep so it
finds WayStep's data and global defaults, or set `WAYSTEP_PKGDATADIR` and
`WAYSTEP_PKGCONFDIR`.

Licence: GPL-2.0-or-later, like WayStep. See `COPYING`.
