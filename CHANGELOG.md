# Changelog

## 1.2.6 - 2026-11-30

- Minimizing with the float switch on no longer bounces through the Dock. `windowShouldMiniaturize` was not a delegate method and never ran.
- Minimize with the float switch on scales a snapshot toward the Dock. The real window is ordered out and is not miniaturized, so it does not fly back.
- The floating start and close buttons share a light rounded background, use the launch teal and a brighter red, and darken and grow slightly under the pointer.

## 1.2.5 - 2026-11-30

- Minimizing the window while 「启动成功后缩小为悬浮图标」 is on shows the floating mascot and does not leave a miniaturized window in the Dock. With the switch off, minimize stays the normal macOS behavior.
- The main-window header shows the transparent mascot. The Dock, Finder, and app switcher still use the blue rounded icon.
- The floating mascot slowly bobs, tilts, and breathes, and holds still while it is dragged.

## 1.2.4 - 2026-11-30

- Enlarged the window-header mark to 48 points and cropped it to the blue rounded square, so it no longer sits in an empty margin.
- Rebuilt AppIcon.icns with the standard PNG sizes and a TOC chunk, and set CFBundleIconName alongside CFBundleIconFile, so the Dock, Finder, and app switcher can use the hard-hat icon.
- Tinted the floating play and stop glyphs with the same white and red as the main-window buttons.
- Made the floating character 1.5 times larger (96-point panel, 78-point icon) and cropped its transparent padding so the character fills that slot.

## 1.2.3 - 2026-11-30

- Aligned the play and stop glyphs with the button titles, using the same box, inset, and centering on the main window and the floating icon.
- Replaced the Dock, Finder, and window-header icon with the blue hard-hat mark, and use the transparent character only for the floating panel.

## 1.2.2 - 2026-11-30

- Hover buttons stack under the floating icon and the icon stays put. A switch, 「启动成功后缩小为悬浮图标」, defaults on and can keep the full window after a successful start.

## 1.2.1 - 2026-11-30

- The floating icon now appears after a successful start. The main window is hidden on the next turn, after SwiftUI has applied the success state, and it is hidden again if that update shows it. A saved position off the visible screens is discarded. The footer reads version, then author, then email.

## 1.2.0 - 2026-11-30

- After a successful one-click start, the window collapses to a draggable floating icon. Hover shows 一键启动 and 一键关闭. Shutdown and a new start return to the full window; a failed start stays there. Double-click or the Dock icon also restores the full window. The icon is plain AppKit, so it builds with Command Line Tools only.
- Renamed the visible app to Claude 启动助手. The bundle id is unchanged.
- Show the author and email beside the version.

## 1.1.8 - 2026-11-30

- Fixed a false failure after Clash had already come back. One-click start was also saving Clash Verge’s WebKit and AppKit helper processes; `open` on those .xpc bundles exits 1, so restore was marked failed even though Clash Verge.app reopened and TUN was on. Only real .app bundles are saved or reopened, old session files are cleaned on load, and success is the Clash app actually running (and the 198.18 interface when TUN was on). The wait is at most 15 seconds.

## 1.1.7 - 2026-11-30

- One-click shutdown restores Clash after Claude has quit and Tailscale’s own status is down, only when that Clash was running and was closed by one-click start. The remembered state is `~/Library/Application Support/ClaudeLauncher/clash-restore.json`. Service-mode TUN is turned back on through the local controller, and the same Clash app is reopened. If Tailscale does not go down in time, Clash stays off.

## 1.1.6 - 2026-11-26

- Restyled 「一键启动」 and 「一键关闭」 as short rectangles with a 7pt corner radius. Launch is a quiet accent fill; shutdown is a tinted outline instead of a solid red pill. Removed the caption under the buttons; that note is now the shutdown button’s help text. Shutdown behavior is unchanged.

## 1.1.5 - 2026-11-26

- Made 「一键关闭」 the same size and weight as 「一键启动」: both are filled buttons, side by side at the top. Shutdown uses a red fill. Shutdown behavior is unchanged.

## 1.1.4 - 2026-11-26

- Added a one-click shutdown. It quits Claude, runs `tailscale down` (WantRunning false, saved exit node kept, no `--reset`), then quits Tailscale.app.
- Shutdown confirms `BackendState` is no longer Running. It does not turn Clash or its TUN back on.
- The system VPN switch can stay on because Tailscale rewrites On Demand. Traffic stops using the exit node once the backend is down.

## 1.1.3 - 2026-11-26

- Tailscale readiness now comes from `tailscale status --json`: the backend is Running, this Mac is online, and an exit node is selected and online. The system VPN switch is ignored, because On Demand can report Connected while the backend is Stopped.
- Open Tailscale.app when it is not running. A stopped backend is brought up with `tailscale up`, keeping the saved exit node. The non-default-flags error is retried with the command Tailscale prints, and `--reset` is not used.
- Clash Verge Rev service mode: ask the local mihomo controller to turn TUN off, then stop if a 198.18.x interface or default route is still present. Macs without that service are unchanged.
- The region check remains the only hard stop. Timezone, DNS, and IPv6 checks warn without blocking launch.
- Write each step to `~/Library/Logs/ClaudeLauncher/launcher.log` without secrets.

## 1.1.2 - 2026-11-11

- Added a standard About window with version, copyright, and contact details.
- Displayed the release version in the main window.
- Kept native Dock minimization and movable macOS window behavior.

## 1.1.1 - 2026-11-11

- Replaced the accessory panel with a standard macOS window.
- Fixed Dock minimization and title bar dragging.

## 1.1.0 - 2026-11-11

- Added the ordered one-click workflow and manual launch path.
- Removed browser-based IP checks.
- Renamed the app to Claude 启动器.
