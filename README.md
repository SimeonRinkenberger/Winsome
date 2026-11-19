# Winsome

**Win**dows features, and **some** charm, for your Mac. A tiny macOS menu bar utility (one
icon, four panes) that brings over the Windows habits macOS is missing:

- the red close button actually **quits** an app when its last window closes;
- the green button **maximizes** (fills the screen) instead of going full screen;
- **snap layouts**: drag a window toward the top of a screen and drop it into
  halves, thirds, two-thirds or quarters;
- **each app and Chrome profile once in the Dock**, colored per profile;
- trackpad **edge motion** so drags never run out of trackpad, a four-finger
  swipe down that pastes, and F3 for a screenshot to the clipboard.

Winsome is RedQuits and Smaccer merged into one app (see *Upgrading* below).

## How it works

Winsome sits in the menu bar (a four-pane icon) and uses the macOS Accessibility API to
notice when you click a window's red close button. The window still closes
normally; Winsome then checks whether that was the app's last window, and if
so, sends the app the same graceful quit request as pressing Cmd-Q. Apps with
unsaved changes still get to ask about saving — nothing is ever force-killed.

## Menu options

- **Enabled** — pause/resume Winsome without quitting it.
- **Quit Only When Last Window Closes** — on by default (Windows-style: an app
  with several windows open only quits when the last one is closed). Turn it
  off to make *every* red-button click quit the whole app.
- **Green Button Maximizes** — on by default: clicking the green button fills
  the screen with the window (Windows-style maximize) instead of entering
  full screen, and clicking it again restores the previous size. ⌥-click and
  the button's hover menu keep their native macOS behavior, so real full
  screen is still one hover away.
- **Snap Layouts When Dragging** — on by default: drag any window by its
  title bar toward the top half of its screen, or onto a different screen,
  and a layout picker drops down. Hover a zone to preview where the window
  lands, release to snap it there. Layouts, left to right: full screen ·
  left/right halves · top/bottom halves · ⅔ + ⅓ · thirds · quarters. Release
  anywhere else and it's a normal drag. The picker always appears on the
  screen the *cursor* is on, so stacked displays never need precise aim.
  Dragging a screen-filling window shrinks it under the cursor to a
  carry-friendly size (Windows-style restore): its size before it was snapped
  full or maximized by the green button, or one that fits your smallest
  display. If macOS's own edge tiling fights you at the very top edge, turn
  off System Settings → Desktop & Dock → "Drag windows to screen edges to
  tile them".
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

  How it works: the Dock can't tell Chrome profiles apart, so Winsome runs a
  tiny helper process per open profile (`WinsomeTile`) whose whole job is to
  be that profile's icon. Consequence worth knowing: these icons also show up
  in ⌘-Tab. Helpers live under `~/Library/Application Support/Winsome/`.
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
- **Excluded Apps** — apps Winsome should never quit or resize. Finder is
  excluded by default. Click any running app in the list to toggle it.
- **Start at Login** — registers Winsome as a login item so it's always on.

**Enabled** pauses only the red/green button behaviors; snap layouts, Smart
Dock Icons and the trackpad and key extras have their own switches.

## Setup

Winsome needs **Accessibility** access (that's how it sees your clicks, lists
and raises other apps' windows, and moves the pointer):

System Settings → Privacy & Security → Accessibility → turn on **Winsome**.

It starts working within a couple of seconds of being granted access — no
relaunch needed. The menu bar icon shows ⚠ (exclamation mark) until access is
granted.

## Building

```sh
./build.sh            # builds build/Winsome.app
./build.sh install    # builds, installs to /Applications, and launches
```

Requires the Xcode Command Line Tools (`xcode-select --install`). The app is
ad-hoc signed, so after a rebuild macOS may silently drop its Accessibility
grant — re-toggle Winsome off and on in the Accessibility list if it stops
responding to clicks.

## Uninstalling

1. Click the four-pane menu bar icon → turn off **Start at Login** (if enabled) → **Quit Winsome**.
2. Delete `/Applications/Winsome.app` and `~/Library/Application Support/Winsome`.
3. Remove Winsome from System Settings → Privacy & Security → Accessibility.

## Upgrading from RedQuits and Smaccer

On its first launch Winsome copies RedQuits' settings (excluded apps, profile
colors, pinned profiles, edge motion) and Smaccer's on/off switch, moves the
pinned Chrome profile icons to its own folder without changing their place in
the Dock, and adds itself to login items. Then:

1. Quit and delete `RedQuits.app` and `Smaccer.app`.
2. Turn on **Winsome** in System Settings → Privacy & Security →
   Accessibility (it's a new app to macOS, so the old grants don't carry
   over), and remove RedQuits and Smaccer from that list.

## Troubleshooting

Watch what Winsome is doing:

```sh
log stream --predicate 'process == "Winsome"'
```

Dump every window Winsome can see (and its Dock icons) to `~/Library/Logs/Winsome.log`:

```sh
pkill -USR1 -x Winsome
```
