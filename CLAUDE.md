# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Smart DragonLight is an Omarchy shell plugin (QML, runs inside the long-lived `omarchy-shell` Quickshell process). It sets the built-in screen's backlight and the keyboard backlight from the ambient light sensor on Snapdragon laptops, where the sensor is only reachable through `iio-sensor-proxy` (D-Bus), not `/sys/bus/iio/devices/`. It is a fresh copy (not a fork) of DavidClawson/omarchy-smart-backlight (MIT; keep its copyright line in `LICENSE`), reworked and tested on a Surface Laptop 8 (Snapdragon X2 Elite).

## Commands

```sh
node tests/model.test.js                       # all tests (plain asserts, no framework; first failure stops)
omarchy plugin validate .                      # manifest/schema check
omarchy agent look plugin .                    # render the bar icon offscreen, list QML errors (doesn't show the card)
omarchy restart shell                          # load QML changes (see below)
omarchy-shell smartdragonlight status          # live state as JSON
omarchy-shell smartdragonlight mode keyboard manual   # screen|keyboard|all, auto|manual
omarchy-shell smartdragonlight resetOffset all        # screen|keyboard|all
journalctl --user -f | grep smartdragonlight   # info-level events; SMARTDRAGONLIGHT_DEBUG=1 in the shell's env for detail
```

On the development machine the plugin is installed from GitHub (`omarchy plugin add https://github.com/martinwozenilek/omarchy-smart-dragonlight --enable`), a git clone in `~/.config/omarchy/plugins/smartdragonlight.ambient`, not this repo: a change here reaches the bar only after `git push` and `omarchy plugin update smartdragonlight.ambient`. To test unpushed changes, replace that folder with a symlink to this repo for the time being, and run `omarchy plugin add …` again afterwards. **`omarchy-shell shell reloadPlugins` keeps the old QML cached, for the service as well as the widget**: after changing any `.qml`, run `omarchy restart shell` before testing, or you test old code.

## Architecture

- **`Model.js`**: all pure logic, with no QML, so node can test it: the lux ↔ 0–100 "ambient" log scale, curves (smooth for the screen, stepped `stepAt` for lights with few levels), `targetFor`/`offsetFor` (offset snapped to whole levels when `levels > 0`), band `direction`, `parseMonitorLine` (the `monitor-sensor` output format), `panelState` (`hyprctl monitors all -j`), settings parsing with migration (flat 0.1 settings → `screen`; Smart Backlight's `on`/`off` → `manual`), and curve editing. Put new logic here and test it in `tests/model.test.js`.
- **`Service.qml`**: the decisions and every process. Event-driven by design, with no polling timers:
  - sensor: `stdbuf -oL monitor-sensor --light`. Restarting the process re-claims the sensor. After resume the light sensor can return later than iio-sensor-proxy, and its appear signal is unreliable, so while waiting the plugin restarts it every 2 s for a minute, then every 30 s.
  - screen manual changes: `udevadm monitor --subsystem-match=backlight` (uevents), checked 1 s after the last one.
  - keyboard manual changes: the LED sends **no uevents**. Its sysfs value is read when input pauses for 2 s (`IdleMonitor`), before each decision, and when the card opens.
  - lid: `gdbus monitor` on logind `LidClosed`. Closing it stops `monitor-sensor`, which releases the sensor.
  - unlock: the widget passes `bar.sessionLocked` to the service's `locked` (a service's own `shell.sessionLocked` is always false: Omarchy binds it only for full-bar plugins, so without the widget on the bar there is no lock signal). Turning false releases and re-claims the sensor (1 s apart) and makes a fresh decision about 3 s after the unlock (after the lock screen's `restore`). Needed because `monitor-sensor` prints only changes, so steady light brings no reading, and because the sensor can stall over a lock: iio-sensor-proxy then keeps answering with its last value (`LightLevel` too) until every client has released it.
  - decision flow: a reading leaves a band around `appliedAmbient` → hold timer (rise 3 s / fall 6 s) → `apply()` → `hyprctl` panel check → `applyKeyboard` (single `brightnessctl` write) and `applyScreen` (10-step ramp, aborted if someone else writes mid-ramp).
  - A light value that differs from `expectedRaw` is the user's change: in Auto it becomes that light's `offset` (persisted). Switching a light back to Auto **adopts** its current value first, so Manual changes are never learned.
- **`components/Light.qml`**: per-light hardware state (`device`, `max`, `levels` = max if ≤ 10 else 0, `expectedRaw`, `currentPercent`, sysfs reads). **`components/CurveEditor.qml`**: canvas editor; `levels > 0` draws a staircase and snaps points.
- **`SmartDragonLightWidget.qml`**: bar icon + `PopupCard` with a Screen/Keyboard switch. The mode buttons, curve and offset apply to the light the switch shows. The keyboard is shown as Off/Low/Mid/High (3 levels), the screen in %.
- Settings: `~/.local/state/smartdragonlight/settings.json` (`screen`/`keyboard`: `mode`, `curve`, `offset`; shared `band`, `riseHold`, `fallHold`, `minStep`, `rampSeconds`, `minLevel`). The service watches the file, so manual edits apply live.
- Strings: `i18n/en.json`, `i18n/de.json` (keep both in step; `strings.tn` for plurals). Text sinks use `Text.PlainText`.

## Hardware facts this code depends on (Surface Laptop 8)

- Screen: `/sys/class/backlight/backlight`, max 4095, written through `brightnessctl` (logind, no root).
- Keyboard: `microsoft::kbd_backlight`, max 3. The keyboard's **own light key and its idle fade happen in firmware and are invisible to Linux**: sysfs can say 1 while the keys are dark. Writing the same value again does reach the keyboard, so the plugin forces a keyboard write when it is switched to Auto and on the first decision after start, resume, unlock or lid open. A write while it has faded doesn't wake it. Omarchy's Ctrl + screen-brightness keys (`omarchy-brightness-keyboard`) do go through sysfs.
- The lock screen runs `omarchy-brightness-keyboard off; omarchy-brightness-display off` when it blanks, and `restore` on wake. The plugin reads and writes nothing while `eDP-*` is blanked or disabled, and nothing for the keyboard while the service's `locked` is true.

## Testing on hardware

To drive the bar or card, use `omarchy computer`. Screenshot the card before clicking inside it: if the card isn't open, a click at its coordinates lands in whatever window is underneath. The tool refuses to send desktop shortcuts. To simulate a keyboard key press, run `omarchy-brightness-keyboard --no-osd up`, then move the pointer (`omarchy computer move`) so the 2 s input-pause check fires.
