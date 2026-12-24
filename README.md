# MMB

Multi Monitor Brightness is a lightweight Windows and Linux tray app for adjusting monitor brightness across multiple displays.

## Features

- **Popup:** Click the tray icon to open a frameless Fluent popup with a brightness slider for each monitor.
  - Adjust a slider by dragging, clicking, scrolling (5% steps), or keyboard (`Tab`/`Shift+Tab`, arrow keys, `PageUp`/`PageDown`, `Home`/`End`, `Space`/`Enter`, `Esc`).
- **Tray wheel:** Scroll the mouse wheel over the tray icon to change brightness instantly (StatusNotifierItem `Scroll` on Linux, low-level wheel hook on Windows).
- **Tooltip:** Hover over the tray icon to see the current brightness.
  - Shows a single line when all monitors match, or one line per monitor otherwise.
- **Sync monitors button:** Keeps all monitors at the same brightness. On by default.
- **System theme button:** Switches between light and dark mode (Windows theme registry on Windows; KDE `plasma-apply-colorscheme` / GNOME `gsettings` on Linux). The app also follows system color scheme and accent color automatically.
- **Multi-backend monitor control (Linux):**
  1. KDE Plasma 6 PowerDevil (`org.kde.ScreenBrightness` D-Bus with `SuppressIndicator`)
  2. Linux sysfs backlight (`/sys/class/backlight/*` via `systemd-logind` or direct write)
  3. Direct Linux DDC/CI over `/dev/i2c-*` with EDID `0xFC` monitor name parsing
- **Single-instance CLI (Linux):** Run `mmb --toggle` (or launch `mmb` again) to toggle the popup, or `mmb --quit` to exit cleanly.
- **Lightweight:** Written in 100% pure LLVM IR; drops offscreen pixel buffers immediately when the popup hides.

## Requirements

- **Windows:**
  - Segoe Fluent Icons font (falls back to Segoe MDL2 Assets)
  - Build toolchain: [`lml`](https://github.com/lml-pkg/lml), LLVM 23+ (`clang`, `lld-link`, `llvm-readobj`), and Windows SDK (`rc.exe`, `.lib`s)
- **Linux:**
  - GTK 3, Cairo, Pango, GLib/GIO (`libgtk-3-dev libcairo2-dev libpango1.0-dev libglib2.0-dev`)
  - Build toolchain: [`lml`](https://github.com/lml-pkg/lml), LLVM 23+ (`clang`, `ld.lld`, `llvm-readobj`)

## Build

Written in pure LLVM IR using [`lml`](https://github.com/lml-pkg/lml), [`lml-pkg/lml-std`](https://github.com/lml-pkg/lml-std), and [`lml-pkg/lml-ext`](https://github.com/lml-pkg/lml-ext).

```bash
# Lint, test, and build release binary (build/mmb.exe on Windows, build/mmb on Linux)
lml lint
lml test
lml build
```
