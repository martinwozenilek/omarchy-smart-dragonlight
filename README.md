# Smart DragonLight

An [Omarchy](https://omarchy.org) shell plugin that sets the screen brightness and the keyboard backlight of **Snapdragon laptops** from their ambient light sensor, each on a curve you can drag. Your keys don't fight it: they shift the curve.

It is a copy of [Smart Backlight](https://github.com/DavidClawson/omarchy-smart-backlight) by its contributors (MIT), reworked for laptops whose light sensor Linux only reaches through `iio-sensor-proxy`. On Snapdragon X machines with the ADSP/libssc sensor stack (the Surface Laptop 8 this was made on, and likely other Surface and Snapdragon laptops) the sensor is **not** in `/sys/bus/iio/devices/`, so Smart Backlight and other sysfs readers find nothing.

<table>
  <tr>
    <td valign="top"><img src="docs/panel.png" alt="The panel showing the screen's curve" width="318"></td>
    <td valign="top"><img src="docs/keyboard.png" alt="The panel showing the keyboard's stepped curve" width="318"></td>
  </tr>
</table>

- **Screen and keyboard, linked.** Both follow the same reading of the room, each on its own curve, so they change together.
- **Follows the room, calmly.** A change in the light has to be bigger than a band around the light the lights are set for (about ±26 % in lux) and hold for 3 s (brighter) or 6 s (darker). The room's flicker or a hand over the sensor never moves them, and each screen change is a short fade.
- **A curve for each, that you can drag.** Ambient light on a log scale of lux against level. The screen's default was tuned on a Surface Laptop 8: 1 lux → 15 %, 10 → 33 %, 30 → 40 %, 100 → 55 %, 300 → 80 %, 1000 lux → 100 %. The keyboard's is a staircase over its levels (Off, Low, Mid, High), each point holding its level until the next one, and points snap to the levels as you drag them. Its default is Smart Backlight's bell as steps: Low in the dark (below 3 lux, your eyes have adjusted), Mid in a dim room (3–15 lux), Low in a lit room (15–40 lux), and Off from 40 lux, when the keycaps are readable.
- **Your keys shift the curve.** Change a light yourself in Auto and the difference to its curve becomes an offset (in whole levels for the keyboard), like GNOME does. The light keeps following the room from there, and the offset is kept across logins. The dashed line in the panel shows the curve with the offset; *Back to the curve* drops it.
- **Two modes for each:** Auto, and Manual (left to your keys; with both in Manual the sensor is released). What you set in Manual is not learned: switching back to Auto takes the light back to its curve, with the offset it had.
- **Stays out of the way.** No changes while the built-in panel is blanked (the lock screen's DPMS off, which also turns the keyboard light off) or disabled (lid closed with an external monitor). The sensor is released while the lid is closed, and copes with `iio-sensor-proxy` stopping and starting around suspend.
- **Nothing polls.** It sleeps until `monitor-sensor` reports a change, the screen's backlight sends a uevent, logind reports the lid, or your input pauses for 2 s (to look at the keyboard's level once). Timers run only while a decision or a fade is under way.

Click the sun icon in the bar to open the panel; the Screen / Keyboard switch picks which light it shows. Right-click the icon to switch both lights between Auto and Manual.

### The keyboard backlight on a Surface

- **Omarchy's keys work with it:** Ctrl + screen brightness up/down (and `XF86KbdBrightness*` keys where a keyboard has them) run `omarchy-brightness-keyboard`, which goes through Linux. A level set that way in Auto becomes the keyboard's offset, about 2 s after your last input. The LED sends no uevent, so the plugin reads the level once whenever your input pauses for 2 s (Wayland's idle notification, not a timer), and also right before each change it makes.
- **The Surface's own keyboard-light key doesn't:** the keyboard handles it in its firmware, and Linux never sees the level (sysfs may say 1 while the keyboard is dark). The plugin sets the keyboard's level again, even when sysfs already shows it, when you switch the keyboard to Auto and on the first reading after start, resume or opening the lid; otherwise a level from that key lasts until the light moves the keyboard to another level.
- **The idle fade is the keyboard's own:** it fades out when you stop typing and comes back on a touch, at the last level the plugin set. A write while it has faded doesn't wake it. The plugin has no idle fade of its own.

## Install

```sh
omarchy plugin add https://github.com/martinwozenilek/omarchy-smart-dragonlight --enable
```

## Requirements

- `iio-sensor-proxy` with an ambient light sensor, and its `monitor-sensor` tool. Check:

  ```sh
  monitor-sensor --light     # "=== Has ambient light sensor (value: …, unit: lux)", then a line per change
  ```

  On Snapdragon laptops the sensor needs the ADSP sensor stack (`libssc`) and an `iio-sensor-proxy` built with it, which is not in Arch yet. On a Surface Laptop 8 with Omarchy, that is the sensor package from [omacom/omarchy-pkgs#5511](https://github.com/omacom/omarchy-pkgs/pull/5511).
- A built-in screen backlight in `/sys/class/backlight/` (the one `omarchy-hw-display` picks), a keyboard backlight in `/sys/class/leds/*kbd_backlight*` (on a Surface Laptop 8: `microsoft::kbd_backlight`, 3 levels), or both.
- `brightnessctl`, `udevadm`, `gdbus`, `busctl`, `hyprctl` and `stdbuf`, which Omarchy ships. Brightness is set through logind, so no root or udev rules are needed.

If iio-sensor-proxy shows no light sensor for a minute, the plugin logs a warning and stays idle. External monitors are left alone.

Tested on a Microsoft Surface Laptop 8 (15", Snapdragon X2 Elite), including lock and unlock, suspend and resume, and closing the lid. If it works, or doesn't, on your machine, please open an issue with the model.

**Laptop with the sensor in `/sys/bus/iio/devices/` (most Intel and AMD laptops, MacBooks)?** Use [Smart Backlight](https://github.com/DavidClawson/omarchy-smart-backlight), which reads that directly.

## Settings

The panel writes to `~/.local/state/smartdragonlight/settings.json`, and the plugin picks up edits to that file immediately.

| Key | Default | Meaning |
|---|---|---|
| `screen.mode`, `keyboard.mode` | `"auto"` | `"auto"` or `"manual"` |
| `screen.curve`, `keyboard.curve` | see above | `[ambient, level]` points, both 0–100; the keyboard's are steps, its levels at 0, 33, 67 and 100 |
| `screen.offset`, `keyboard.offset` | `0` | % added to the curve, learned from your keys (the keyboard's in whole levels: 33.3 per level) |
| `minLevel` | `1` | The screen never goes below this in Auto (the keyboard may go off) |
| `band` | `2.5` | Ambient changes smaller than this (on the 0–100 ambient scale) are ignored; 2.5 ≈ 26 % in lux |
| `riseHold` | `3` | Seconds brighter light must hold before the lights follow |
| `fallHold` | `6` | Seconds darker light must hold |
| `minStep` | `2` | Screen corrections smaller than this (%) are skipped |
| `rampSeconds` | `1` | Length of one screen fade (the keyboard switches at once) |

Ambient light is on a log scale of lux: 7.5 ≈ 1 lux, 26 ≈ 10, 37 ≈ 30, 50 ≈ 100, 62 ≈ 300, 75 ≈ 1000, 100 = 10,000 (daylight).

## Commands

| Command | What it does |
|---|---|
| `omarchy-shell smartdragonlight status` | Prints the sensor's state, lux, and each light's mode, current and target level and offset, as JSON |
| `omarchy-shell smartdragonlight resetOffset keyboard` | Drops the offset learned from your keys: `screen`, `keyboard` or `all` |
| `omarchy-shell smartdragonlight mode all manual` | Sets the mode of `screen`, `keyboard` or `all`: `auto` or `manual` |

## How it works

- **Sensor:** runs `stdbuf -oL monitor-sensor --light`, which claims the light sensor from iio-sensor-proxy and prints a line per change. iio-sensor-proxy only sends changes, so in steady light nothing arrives, and nothing needs to. Around suspend iio-sensor-proxy may stop and start again. After a resume it can come back before the ADSP's light sensor does, and the signal that the sensor is back doesn't always arrive, so while it waits the plugin restarts `monitor-sensor` every 2 s for a minute, then every 30 s.
- **Your changes:** `udevadm monitor` reports every write to the screen's backlight. A second after the last one, the plugin reads the backlight; a value it didn't write is yours, and becomes the offset. A key pressed during a fade stops the fade. The keyboard's LED sends no uevents: its value is read when your input has paused for 2 s, right before each change the plugin would make, and when the panel opens.
- **Lid:** `gdbus monitor` on logind's `LidClosed`. While the lid is closed, `monitor-sensor` is stopped, which releases the sensor and lets the ADSP stop sampling it. When the lid opens, it acts on the first reading.
- **Panel off:** right before each decision it asks `hyprctl monitors all -j`, and leaves both lights alone while `eDP-*` is blanked or disabled, and the keyboard while the session is locked: the lock screen turns the keyboard light off and back on itself. When you unlock, it claims the sensor afresh (it can get stuck on an old value over a lock) and about 3 s later sets both for the light in the room.

## Development

The logic that doesn't touch the screen or hardware (light scale, curve, decisions, `monitor-sensor` lines, settings, curve editing) is in `Model.js`, with tests:

```sh
node tests/model.test.js
omarchy plugin validate .
```

Set `SMARTDRAGONLIGHT_DEBUG=1` in the shell's environment for detailed logs. Normal events are logged at info level: `journalctl --user -f | grep smartdragonlight`.

After changing any QML file, the bar widget's or the service's, restart the shell (`omarchy restart shell`): reloading plugins keeps the old QML cached. Changes to the settings file apply on their own.

## License

MIT, see [LICENSE](LICENSE). Based on [Smart Backlight](https://github.com/DavidClawson/omarchy-smart-backlight), © 2026 Smart Backlight contributors.
