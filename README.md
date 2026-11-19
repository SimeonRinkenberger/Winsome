# RedQuits

A tiny macOS menu bar utility that makes the red close button actually **quit**
apps — the way closing a window works on Windows — instead of leaving them
running in the background. It can also make the green button **maximize** the
window (fill the screen, Windows-style) instead of taking it full screen, show
**each app and Chrome profile once in the Dock**, and give the
trackpad Windows-style **edge motion** so drags never run out of trackpad.

## How it works

RedQuits sits in the menu bar (⊗ icon) and uses the macOS Accessibility API to
notice when you click a window's red close button. The window still closes
normally; RedQuits then checks whether that was the app's last window, and if
so, sends the app the same graceful quit request as pressing Cmd-Q. Apps with
unsaved changes still get to ask about saving — nothing is ever force-killed.

## Menu options

- **Enabled** — pause/resume RedQuits without quitting it.
- **Quit Only When Last Window Closes** — on by default (Windows-style: an app
  with several windows open only quits when the last one is closed). Turn it
  off to make *every* red-button click quit the whole app.
- **Green Button Maximizes** — on by default: clicking the green button fills
  the screen with the window (Windows-style maximize) instead of entering
  full screen, and clicking it again restores the previous size. ⌥-click and
  the button's hover menu keep their native macOS behavior, so real full
  screen is still one hover away.
- **Smart Dock Icons** — on by default: every app and every Chrome profile
  appears in the Dock exactly once. Each open Chrome profile gets one icon in
  its own color, with the profile's name in large type above the page title
  (dimmed when all its windows are minimized, outlined when one of them is in
  front); hovering it shows the full profile name. Clicking the icon of
  whatever is already in front moves to its next window, or minimizes it if
  it has only one. Right-click a profile's icon for New Window in This
  Profile, its windows, the current window's tabs, and Minimize/Close. Other
  apps keep their normal right-click menu. Chrome's own icon stays too, since
  macOS always shows it for a running app.

  How it works: the Dock can't tell Chrome profiles apart, so RedQuits runs a
  tiny helper process per open profile (`RedQuitsTile`) whose whole job is to
  be that profile's icon. Consequence worth knowing: these icons also show up
  in ⌘-Tab. Helpers live under `~/Library/Application Support/RedQuits/`.
- **Chrome Profiles in Dock** — pins a profile's icon in one permanent spot.
  With no window open, clicking it opens the profile.
- **Control-Number Switches Windows** — on by default: ⌃1 through ⌃9 jump to
  your Chrome profiles in Dock order. Turn it off if another app needs those
  keys, such as Xcode's ⌃1 and ⌃6.
- **Trackpad Edge Motion** — on by default (*While Dragging*): when a finger
  sliding across the trackpad reaches its edge, the pointer keeps moving in
  that direction until the finger moves away or lifts — so dragging a window
  or a selection across the screen never runs out of trackpad. *While
  Dragging* only does this while the mouse button is held (including
  press-and-drag and three-finger drag); *Always* does it whenever a finger
  is at the edge. A finger only "arms" an edge after it has been inside the
  pad, so a thumb resting at the bottom edge while another finger moves does
  nothing. Speed is selectable. Finger positions come from Apple's private
  MultitouchSupport framework (the only way to know where a finger is).
- **Four-Finger Swipe Down Pastes** — on by default: swiping down with four
  fingers on the trackpad sends ⌘V. Uses the same trackpad listener as edge
  motion. If macOS's App Exposé is also set to a four-finger swipe down
  (System Settings → Trackpad → More Gestures), turn that off.
- **F3 Takes Screenshot to Clipboard** — on by default: F3 does ⌃⇧⌘4 (drag
  out an area; it's copied to the clipboard) instead of opening Mission
  Control. Only the Mission Control key is replaced: fn-F3 still sends a
  normal F3, and ⌃F3 and other modified presses are left alone.
- **Excluded Apps** — apps RedQuits should never quit or resize. Finder is
  excluded by default. Click any running app in the list to toggle it.
- **Start at Login** — registers RedQuits as a login item so it's always on.

**Enabled** pauses only the red/green button behaviors; Smart Dock Icons and
edge motion have their own switches.

## Setup

RedQuits needs **Accessibility** access (that's how it sees your clicks, lists
and raises other apps' windows, and moves the pointer):

System Settings → Privacy & Security → Accessibility → turn on **RedQuits**.

It starts working within a couple of seconds of being granted access — no
relaunch needed. The menu bar icon shows ⚠ (exclamation mark) until access is
granted.

## Building

```sh
./build.sh            # builds build/RedQuits.app
./build.sh install    # builds, installs to /Applications, and launches
```

Requires the Xcode Command Line Tools (`xcode-select --install`). The app is
ad-hoc signed, so after a rebuild macOS may silently drop its Accessibility
grant — re-toggle RedQuits off and on in the Accessibility list if it stops
responding to clicks.

## Uninstalling

1. Click the ⊗ menu bar icon → turn off **Start at Login** (if enabled) → **Quit RedQuits**.
2. Delete `/Applications/RedQuits.app` and `~/Library/Application Support/RedQuits`.
3. Remove RedQuits from System Settings → Privacy & Security → Accessibility.

## Troubleshooting

Watch what RedQuits is doing:

```sh
log stream --predicate 'process == "RedQuits"'
```

Dump every window RedQuits can see (and its Dock icons) to `~/Library/Logs/RedQuits.log`:

```sh
pkill -USR1 -x RedQuits
```
