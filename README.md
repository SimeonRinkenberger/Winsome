# Smaccer

Windows-style **snap layouts** for macOS. Drag any window toward the top of a
screen and a layout picker slides down; drop the window on a zone to snap it
there — full screen, halves, thirds, two-thirds, or quarters. No more
pixel-hunting the menu bar to get a window to fill the screen, which is
especially painful when one display sits below another.

## How to use

1. Grab any window by its title bar and start dragging.
2. The picker drops down from the top of a screen when either:
   - you drag the window onto a **different screen** — it appears right away,
     anywhere on that screen, or
   - on the window's own screen, you move the cursor into the **top half** of
     the screen.
3. Hover a zone — it highlights and a translucent preview shows exactly where
   the window will land.
4. Release the mouse to snap the window into that zone.

Release anywhere outside the picker and nothing happens — it's a normal drag.
The picker always appears on the screen the *cursor* is on, so with stacked
displays you never have to touch the exact boundary between them.

Dragging a **screen-filling window** shrinks it under your cursor to a
carry-friendly size (Windows-style restore): the size it had before Smaccer
snapped it full, or one that fits your smallest display. No more hauling a
4K-sized window across monitors.

Layouts, left to right: full screen · left/right halves · top/bottom halves ·
⅔ + ⅓ · thirds · quarters.

## Menu bar

Smaccer lives in the menu bar (grid icon) with no Dock icon:

- **Snap Layouts Enabled** — toggle the whole behavior on/off.
- **Launch at Login** — start Smaccer automatically.
- **Quit Smaccer**

## Build & install

```bash
./install.sh   # builds, installs to /Applications, launches
./build.sh     # just builds dist/Smaccer.app
```

Requires the Xcode command line tools (any recent Swift). No dependencies.

## Permissions

Smaccer needs **Accessibility** access (System Settings → Privacy & Security →
Accessibility) to see window positions and move windows. It prompts on first
launch and starts working the moment access is granted — no relaunch needed.

The build script signs with your Apple Development certificate when one is
available, so the permission survives rebuilds. If no certificate is found it
falls back to ad-hoc signing — then macOS treats every rebuild as a new
binary: if snapping stops working after an update, remove Smaccer from the
Accessibility list (− button) and add it back, or run
`tccutil reset Accessibility com.simeon.smaccer` and relaunch.

## Tips

- macOS's own edge tiling (Sequoia+) still works alongside Smaccer. If you
  find the native full-screen tile preview fighting you at the very top edge,
  you can turn it off in System Settings → Desktop & Dock → "Drag windows to
  screen edges to tile them". Smaccer doesn't need it.
- Resource use is negligible: no polling, no timers at idle. Work only happens
  during an actual drag, and window lookups are throttled and time-boxed.

## Uninstall

Quit Smaccer from the menu bar, delete `/Applications/Smaccer.app`, and remove
it from the Accessibility list. If "Launch at Login" was on, toggling it off
before quitting removes the login item (or remove it in System Settings →
General → Login Items).
