# Live Wallpaper Control

Control Center tile for DMS that controls a running **linux-wallpaperengine-gui**.

![screenshot](screenshot.png)

- Turn live wallpapers on or off
- Switch to the previous or next wallpaper
- Pick a wallpaper from the library, with search and previews
- Local wallpaper-list cache, with a manual refresh button in the top-right corner

The plugin does not start `linux-wallpaperengine` itself. Every action goes through the GUI's local control socket, so it does not compete with the GUI for ownership of the wallpaper processes.

## Dependencies

- DMS (dux-shell) >= 2.1.0
- `linux-wallpaperengine-gui` running in the tray or as a window
- A GUI build that exposes the control socket (r335 is tested)
- The `linux-wallpaperengine` engine
- At least one wallpaper in Steam Workshop 431960

> If the `linuxWallpaperEngine` plugin is also enabled, disable it first so two plugins do not manage the engine at the same time.

## Installation / enabling

Plugin directory:

```text
~/.config/dms/plugins/liveWallpaperControl/
```

1. `dms ipc call plugin-scan scan`
2. Settings → Plugins → enable **Live Wallpaper Control**
3. Open Control Center edit mode and add the **Live Wallpaper Control** tile
4. Click the tile to toggle wallpapers; use the expand arrow for the detail page

## How it works

The GUI exposes a control socket at:

```text
$TMPDIR/linux-wallpaperengine-gui.sock
```

(usually `/tmp/linux-wallpaperengine-gui.sock`)

The plugin uses these GUI methods:

| Method | Purpose |
| --- | --- |
| `get-config` | Read screens and the current wallpaper |
| `load-wallpapers` | Fetch the wallpaper list, titles, and previews |
| `get-screens` | Get connected screens |
| `write-config` | Write the selected wallpaper back |
| `apply-wallpapers` | Apply wallpapers |
| `kill-all-wallpapers` | Stop wallpapers |

It also watches:

```text
~/.config/linux-wallpaperengine-gui/config.json
```

Changing the wallpaper in the GUI updates the DMS tile title automatically.

## Relationship to other wallpaper plugins

This plugin is a Control Center frontend for `linux-wallpaperengine-gui`. It does not start the engine, manage playlists, or change per-screen scenes itself; it sends requests to the GUI over its local socket. If the `linuxWallpaperEngine` plugin is enabled, disable it so two managers do not control the same engine.

## Switching rules

**Previous / Next** does the following:

1. Sort the wallpaper library by title.
2. Start from the current wallpaper on the first connected screen.
3. Set the `wallpaper` field for every connected screen to the target wallpaper.
4. If wallpapers are currently on, call `apply-wallpapers` immediately. If they are off, only save the selection.

Screens that are not connected keep their existing configuration and are not overwritten when they are reconnected.

## Choosing a wallpaper

The detail page contains the wallpaper list:

- Search by title or Workshop ID
- Preview image for each wallpaper
- The current wallpaper is highlighted
- Click a wallpaper to apply it (this also turns live wallpapers on)

## Cache and refresh

- The first time the plugin opens, it loads the full wallpaper library from the GUI and caches it in the DMS plugin state file.
- On the first open after each DMS start, the cache is refreshed silently in the background without blocking the UI.
- The refresh button in the top-right corner of the detail page re-scans the library. Use it after adding or removing wallpapers in Steam.
- A successful manual refresh shows a "Wallpaper list refreshed" toast.

Cache and runtime selection are stored in `~/.local/state/dms/plugins/liveWallpaperControl_state.json` under `wallpaperCache`, `lastId`, and `lastTitle`. The `enabled` preference remains in `~/.config/dms/plugin_settings.json`.

## Status detection

The plugin considers live wallpapers "on" when `/proc/*/exe` contains a process whose basename is `linux-wallpaperengine` (the `linux-wallpaperengine-gui` process is excluded).

## Translations

The plugin ships with:

```text
translations/zh_CN.json
translations/en.json
```

Every user-facing string goes through `I18n.trFor("liveWallpaperControl", ...)` and follows the DMS language setting.

## FAQ

**The tile says "GUI not running"**

Start `linux-wallpaperengine-gui` first. The plugin does not launch the Electron app automatically.

**The GUI still shows the old wallpaper after a switch**

The control socket only applies wallpapers; the GUI window does not necessarily refresh its view immediately. Reopen the GUI or switch pages to refresh it.

**The wallpaper comes back after turning it off**

A playlist may be running in the GUI, and its timer will apply a wallpaper again. Stop the playlist in the GUI first.

**The plugin stops working after a GUI update**

The control socket is an internal GUI interface and its method signatures can change between versions. First check that the socket exists:

```bash
ls -l /tmp/linux-wallpaperengine-gui.sock
```

## About the code

Parts of this plugin were written with the help of generative AI. The behavior has been tested locally and adjusted, but review the code before use or modification.
