import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import "Model.js" as Model
import "components"

// Smart DragonLight. Sets the built-in screen's backlight and the keyboard
// backlight from the ambient light sensor on laptops where that sensor is only
// reachable through iio-sensor-proxy (Snapdragon: the ADSP/libssc sensor
// stack), not in /sys/bus/iio/devices/.
//
// Nothing here polls. It wakes on:
//   - `monitor-sensor --light`: one line per change in the light, and when
//     iio-sensor-proxy goes away and comes back (suspend);
//   - `udevadm monitor` for the screen's backlight: a level set by someone else
//     (the brightness keys) becomes an offset on the screen's curve;
//   - `gdbus monitor` on logind: the sensor is released while the lid is closed;
//   - short timers, only while a decision or a fade is under way.
//   - the keyboard's LED sends no uevents, so its level is read once 2 s after
//     your last input (Wayland's idle notification: an event, not a timer),
//     right before each change we would make, and when the panel opens. A
//     level set with Omarchy's keys becomes the keyboard's offset.
// A change in the room must hold a few seconds (shorter when it gets brighter)
// and be bigger than a band around the light the lights are set for, so a hand
// over the sensor or the room's flicker never moves them.
Item {
  id: root

  // Injected by omarchy-shell.
  property var shell: null

  readonly property string stateDir: Quickshell.env("HOME") + "/.local/state/smartdragonlight"
  readonly property string settingsPath: stateDir + "/settings.json"
  property var settings: Model.parseSettings("")

  readonly property var screenLight: screen
  readonly property var keyboardLight: keyboard
  function light(name) { return name === "keyboard" ? keyboard : screen }

  readonly property bool ready: screen.ready || keyboard.ready
  // Set by the bar widget: Omarchy tells bar widgets that the session is locked
  // (bar.sessionLocked), while a service's shell.sessionLocked stays false.
  property bool locked: false
  readonly property bool screenAuto: screen.ready && settings.screen.mode === "auto"
  readonly property bool keyboardAuto: keyboard.ready && settings.keyboard.mode === "auto"

  // The sensor.
  //   starting, waiting (no light sensor yet), claimed, gone (proxy away:
  //   suspend), lid (released, lid closed), manual (no light in Auto), missing
  property string sensorState: "starting"
  property real lux: -1
  readonly property real ambient: lux >= 0 ? Model.ambientFromLux(lux) : -1
  property real appliedAmbient: -1    // the room the lights are set for; -1 = act on the next reading
  property bool everClaimed: false
  property int retries: 0
  property bool lidClosed: false
  property bool lidKnown: false
  property int holdDir: 0
  property string lastAction: "started"
  property string panelBlockedLogged: ""

  readonly property bool wantSensor: ready && lidKnown && !lidClosed && (screenAuto || keyboardAuto)

  // Detail logging only with SMARTDRAGONLIGHT_DEBUG=1 in the shell's environment.
  readonly property bool debug: Quickshell.env("SMARTDRAGONLIGHT_DEBUG") === "1"
  function log(msg) { if (root.debug) console.log("smartdragonlight " + msg) }
  function info(msg) { root.lastAction = msg; console.info("smartdragonlight: " + msg) }

  // ----------------------------------------------------------- public API
  function setMode(name, mode) { updateLight(name, { mode: mode }) }

  function updateLight(name, patch) {
    var next = JSON.parse(JSON.stringify(root.settings))
    for (var k in patch) next[name][k] = patch[k]
    save(next)
  }

  function updateSettings(patch) {
    var next = JSON.parse(JSON.stringify(root.settings))
    for (var k in patch) next[k] = patch[k]
    save(next)
  }

  // Try a curve live without saving it (while a point is being dragged).
  function previewCurve(name, curve) {
    var next = JSON.parse(JSON.stringify(root.settings))
    next[name].curve = Model.normalizeCurve(curve, Model.DEFAULTS[name].curve)
    root.settings = next
  }

  function resetCurve(name) { updateLight(name, { curve: Model.DEFAULTS[name].curve }) }

  function resetOffset(name) {
    info(name + " offset cleared")
    updateLight(name, { offset: 0 })
  }

  // The panel calls this when it opens, so a level just set by hand shows.
  function refresh() {
    if (!ramp.running) checkManual(screen)
    checkManual(keyboard)
    screen.readCurrent()
    keyboard.readCurrent()
  }

  function save(next) {
    var parsed = Model.parseSettings(JSON.stringify(next))
    root.settings = parsed
    settingsFile.setText(JSON.stringify(parsed, null, 2) + "\n")
  }

  // A level we did not write is the user's choice: in Auto it becomes the
  // light's offset to its curve. True if there was one. The keyboard is left
  // alone while locked: the lock screen turns it off and back on itself.
  function checkManual(l) {
    if (l === keyboard && root.locked) return false
    var cur = l.changedByOthers()
    if (cur < 0) return false
    l.targetPercent = l.pct(cur)
    var ls = root.settings[l.name]
    if (ls.mode !== "auto") return true
    var a = root.appliedAmbient >= 0 ? root.appliedAmbient : root.ambient
    if (a < 0) return true
    var off = Math.round(Model.offsetFor(ls, a, l.pct(cur), l.levels) * 10) / 10
    info(l.name + " set by hand to " + Math.round(l.pct(cur)) + "%: offset now " + (off > 0 ? "+" : "") + off + "%")
    updateLight(l.name, { offset: off })
    return true
  }

  // ------------------------------------------------------------ decisions
  function evaluate() {
    if (root.sensorState !== "claimed" || root.lux < 0 || settle.running) return
    if (root.appliedAmbient < 0) {       // first reading after start, wake or lid open: act at once
      hold.stop()
      apply()
      return
    }
    var dir = Model.direction(root.ambient, root.appliedAmbient, root.settings.band)
    if (dir === 0) {
      if (hold.running) log("back within the band: waiting cancelled")
      hold.stop()
      return
    }
    if (hold.running && root.holdDir === dir) return
    root.holdDir = dir
    hold.interval = 1000 * (dir > 0 ? root.settings.riseHold : root.settings.fallHold)
    log((dir > 0 ? "brighter" : "darker") + ": waiting " + hold.interval + " ms")
    hold.restart()
  }

  // Asks Hyprland whether the panel can be seen first: nothing is read or
  // written while it is blanked (the lock screen's DPMS off, which also turns
  // the keyboard light off) or disabled (clamshell).
  property var pending: null
  // The keyboard's own light key (on a Surface) changes the level without
  // Linux seeing it, so sysfs may say 1 while the keyboard is dark. Writing the
  // same value again reaches the keyboard: done when it is switched to Auto and
  // on the first decision after start, resume, unlock or opening the lid.
  property bool keyboardForce: true
  function apply() {
    if (root.lux < 0 || ramp.running) return
    root.pending = { ambient: root.ambient, lux: root.lux, force: root.keyboardForce || root.appliedAmbient < 0 }
    if (!panelCheck.running) panelCheck.running = true
  }

  function panelChecked(text) {
    var p = root.pending
    root.pending = null
    if (!p) return
    var blocked = Model.panelState(text)
    if (blocked) {
      if (root.panelBlockedLogged !== blocked) info(blocked + ": not changing the lights")
      root.panelBlockedLogged = blocked
      return     // appliedAmbient stays: the unlock or the next change in the room tries again
    }
    root.panelBlockedLogged = ""
    if (applyKeyboard(p.ambient, p.lux, p.force)) root.keyboardForce = false
    if (root.screenAuto) applyScreen(p.ambient, p.lux)
    else root.appliedAmbient = p.ambient
  }

  // The keyboard has a few levels and fades out by itself when idle (on a
  // Surface, inside the keyboard, unseen by Linux; a write while it is faded
  // shows on the next touch): one write, no fade.
  // True when it ran (the forced write, if asked for, is done).
  function applyKeyboard(a, lux, force) {
    if (!root.keyboardAuto || root.locked) return false
    checkManual(keyboard)
    var t = Model.targetFor(root.settings.keyboard, a, 0, keyboard.levels)
    var raw = Model.percentToRaw(t, keyboard.max, keyboard.minRaw)
    keyboard.targetPercent = t
    var cur = keyboard.readCurrent()
    if (cur < 0) return false
    if (raw === cur && !force) {
      if (keyboard.expectedRaw < 0) keyboard.expectedRaw = cur
      return true
    }
    info("keyboard: " + Math.round(lux) + " lux: level " + cur + " -> " + raw + (raw === cur ? " (set again)" : ""))
    keyboard.expectedRaw = raw
    keyboard.currentPercent = keyboard.pct(raw)
    Quickshell.execDetached(["brightnessctl", "-q", "-d", keyboard.device, "set", String(raw)])
    return true
  }

  function applyScreen(a, lux) {
    if (ramp.running) return
    checkManual(screen)
    var cur = screen.readCurrent()
    var t = Model.targetFor(root.settings.screen, a, root.settings.minLevel, screen.levels)
    var raw = Model.percentToRaw(t, screen.max, screen.minRaw)
    screen.targetPercent = t
    if (Math.abs(screen.pct(raw) - screen.pct(cur)) < root.settings.minStep) {
      log(Math.round(lux) + " lux: screen " + Math.round(t) + "% is close enough to " + Math.round(screen.pct(cur)) + "%")
      root.appliedAmbient = a
      if (screen.expectedRaw < 0) screen.expectedRaw = cur
      return
    }
    root.appliedAmbient = a
    info("screen: " + Math.round(lux) + " lux: " + Math.round(screen.pct(cur)) + "% -> " + Math.round(screen.pct(raw)) + "%")
    ramp.steps = Model.rampSteps(cur, raw, Math.max(1, Math.round(root.settings.rampSeconds * 10)))
    screen.expectedRaw = cur
    ramp.restart()
  }

  // ------------------------------------------------------------- sensor
  function startSensor() {
    retry.stop()
    if (root.wantSensor && !sensor.running) sensor.running = true
  }

  function stopSensor(state) {
    retry.stop()
    settle.stop()
    hold.stop()
    root.sensorState = state
    root.lux = -1
    if (sensor.running) sensor.running = false
  }

  // Ask iio-sensor-proxy again: a fresh monitor-sensor claims afresh. After a
  // resume the proxy is back before the ADSP's light sensor, and the signal
  // that it has arrived doesn't always come (seen on a Surface Laptop 8).
  // Every 2 s for a minute, then every 30 s; never on a laptop that hasn't
  // shown a light sensor in this session.
  function retryLater() {
    root.lux = -1
    hold.stop()
    if (sensor.running) sensor.running = false
    root.retries++
    if (!root.everClaimed && root.retries > 30) {
      root.sensorState = "missing"
      console.warn("smartdragonlight: iio-sensor-proxy shows no ambient light sensor; idle")
      return
    }
    retry.interval = root.retries <= 30 ? 2000 : 30000
    retry.restart()
  }

  function onSensorLine(line) {
    var e = Model.parseMonitorLine(line)
    if (!e) return
    if (e.kind === "has") {
      if (root.sensorState !== "claimed") info("light sensor claimed")
      root.sensorState = "claimed"
      root.everClaimed = true
      root.retries = 0
      root.lux = e.lux
      // A few seconds of fresh readings before the first change (the value in
      // this line may be an old one); after an unlock you are waiting: one.
      settle.interval = root.reclaiming ? 1000 : 3000
      root.reclaiming = false
      settle.restart()
    } else if (e.kind === "lux") {
      if (root.sensorState !== "claimed") return
      root.lux = e.lux
      log("reading " + e.lux + " lux")
      evaluate()
    } else if (e.kind === "none" || e.kind === "gone") {
      if (root.sensorState === "claimed") info("light sensor gone, waiting for it")
      root.sensorState = "waiting"
      retryLater()
    } else if (e.kind === "appeared") {
      log("light sensor appeared")
      root.retries = 0
      retryLater()            // claim it afresh
    } else if (e.kind === "vanished") {
      if (root.sensorState === "claimed") info("iio-sensor-proxy stopped (suspend?), waiting")
      root.sensorState = "gone"
      root.lux = -1
      settle.stop()
      hold.stop()
    }
  }

  onWantSensorChanged: {
    if (wantSensor) {
      root.appliedAmbient = -1
      root.retries = 0
      root.sensorState = "starting"
      startSensor()
    } else if (root.ready && root.lidKnown) {
      stopSensor(root.lidClosed ? "lid" : "manual")
      if (root.lidClosed) info("lid closed: sensor released")
    }
  }

  // While locked, the panel may be blanked (nothing is written) and the keyboard
  // is left alone, so the room can change unanswered. monitor-sensor prints only
  // changes: in steady light no reading would follow the unlock, so decide anew.
  onLockedChanged: {
    if (locked) { unlocked.stop(); return }
    reclaimSensor()
    unlocked.restart()
  }

  // Over a lock the sensor can stop sending while iio-sensor-proxy keeps
  // answering with its last value (seen on a Surface Laptop 8: 9 lux in the
  // dark). Only releasing and claiming it again brings fresh readings.
  property bool reclaiming: false
  function reclaimSensor() {
    if (!root.wantSensor || root.sensorState === "missing") return
    settle.stop()
    hold.stop()
    root.reclaiming = true
    root.sensorState = "waiting"
    root.lux = -1
    root.retries = 0
    sensor.running = false
    retry.interval = 1000        // the proxy must see the release first
    retry.restart()
  }

  function followUnlock() {
    if (ramp.running) { unlocked.restart(); return }
    console.info("smartdragonlight: unlocked: setting the lights for the room")
    checkManual(screen)          // against the room they were set for
    checkManual(keyboard)
    root.appliedAmbient = -1     // act once the sensor, claimed afresh, has settled
    evaluate()
  }

  onLidClosedChanged: if (!lidClosed && lidKnown) log("lid opened")

  // A mode, curve or offset change: follow it (debounced while a point is
  // dragged). A light switched to Manual is left where it is. A light switched
  // back to Auto adopts its present level, so what you set in Manual is not
  // taken as an offset, and then follows its curve again.
  property var lastModes: ({})
  onSettingsChanged: {
    for (var i = 0; i < Model.LIGHTS.length; i++) {
      var name = Model.LIGHTS[i]
      var m = settings[name].mode
      if (lastModes[name] !== undefined && lastModes[name] !== m && m === "auto") {
        var l = light(name)
        if (l.ready) l.expectedRaw = l.readCurrent()
        if (name === "keyboard") root.keyboardForce = true
        log(name + " back to Auto at raw " + l.expectedRaw)
      }
    }
    lastModes = { screen: settings.screen.mode, keyboard: settings.keyboard.mode }
    if (settings.screen.mode !== "auto") ramp.stop()
    if (root.lux >= 0 && root.sensorState === "claimed") reapply.restart()
  }

  // ------------------------------------------------------------- lights
  Light {
    id: screen
    name: "screen"
    minRaw: 1
  }

  Light {
    id: keyboard
    name: "keyboard"
  }

  // A keyboard level set with Omarchy's keys shows no event; look once when
  // input has paused for 2 s (a key press is input too). Off while locked.
  IdleMonitor {
    id: inputPause
    enabled: root.keyboardAuto && !root.locked
    respectInhibitors: false
    timeout: 2
    onIsIdleChanged: if (isIdle) root.checkManual(keyboard)
  }

  // ------------------------------------------------------------- processes
  Process {
    id: discover
    running: true
    command: ["bash", "-c",
      "d=$(omarchy-hw-display 2>/dev/null) || d=; [ -e \"/sys/class/backlight/$d\" ] || d=$(ls /sys/class/backlight | head -1); " +
      "[ -n \"$d\" ] && echo \"screen $d $(cat /sys/class/backlight/$d/max_brightness)\"; " +
      "for l in /sys/class/leds/*kbd_backlight*; do [ -e \"$l\" ] && { echo \"keyboard ${l##*/} $(cat \"$l/max_brightness\")\"; break; }; done; " +
      "busctl --timeout=2 get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager LidClosed 2>/dev/null"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var lines = String(text || "").trim().split("\n")
        var lid = false
        for (var i = 0; i < lines.length; i++) {
          var f = lines[i].split(" ")
          var ok = f.length >= 3 && /^[A-Za-z0-9_.:-]+$/.test(f[1])
          if (f[0] === "screen" && ok) {
            screen.device = f[1]
            screen.sysfsPath = "/sys/class/backlight/" + f[1]
            screen.max = parseInt(f[2]) || 0
          } else if (f[0] === "keyboard" && ok) {
            keyboard.device = f[1]
            keyboard.sysfsPath = "/sys/class/leds/" + f[1]
            keyboard.max = parseInt(f[2]) || 0
          } else if (lines[i] === "b true") lid = true
        }
        var saved = String(settingsFile.text() || "")
        if (saved.trim()) root.settings = Model.parseSettings(saved)
        if (!root.ready) {
          console.warn("smartdragonlight: no screen or keyboard backlight found; idle")
          return
        }
        console.info("smartdragonlight: "
          + "screen " + (screen.ready ? screen.device + " (max " + screen.max + ", " + root.settings.screen.mode + ")" : "none")
          + ", keyboard " + (keyboard.ready ? keyboard.device + " (max " + keyboard.max + ", " + root.settings.keyboard.mode + ")" : "none")
          + (lid ? ", lid closed" : ""))
        root.lidClosed = lid
        root.lidKnown = true
        if (lid) root.sensorState = "lid"   // wantSensor stays false, so onWantSensorChanged won't say it
        lidWatch.running = true
        if (screen.ready) backlightWatch.running = true
        screen.readCurrent()
        keyboard.readCurrent()
      }
    }
  }

  Process {
    id: sensor
    command: ["stdbuf", "-oL", "monitor-sensor", "--light"]
    stdout: SplitParser { onRead: function(line) { root.onSensorLine(line) } }
    onExited: function(code) {
      // Stopped by us (lid, mode, retry), or it died: then try again shortly.
      if (root.wantSensor && !retry.running && root.sensorState !== "missing") {
        log("monitor-sensor exited (" + code + ")")
        root.sensorState = "waiting"
        root.lux = -1
        retry.interval = 5000
        retry.restart()
      }
    }
  }

  // Every write to the screen's backlight (ours too) is a uevent; check a
  // second after the last one, so a held key or our own fade gives one check.
  Process {
    id: backlightWatch
    command: ["stdbuf", "-oL", "udevadm", "monitor", "--udev", "--subsystem-match=backlight"]
    stdout: SplitParser {
      onRead: function(line) { if (String(line).indexOf(" change ") >= 0 && !ramp.running) manual.restart() }
    }
    onExited: if (root.ready) watchRestart.restart()
  }

  Process {
    id: lidWatch
    command: ["gdbus", "monitor", "--system", "--dest", "org.freedesktop.login1", "--object-path", "/org/freedesktop/login1"]
    stdout: SplitParser {
      onRead: function(line) {
        var m = String(line).match(/'LidClosed': <(true|false)>/)
        if (m) root.lidClosed = m[1] === "true"
      }
    }
    onExited: if (root.ready) watchRestart.restart()
  }

  Process {
    id: panelCheck
    command: ["hyprctl", "monitors", "all", "-j"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.panelChecked(text)
    }
  }

  Process { id: writer }

  FileView {
    id: settingsFile
    path: root.settingsPath
    blockLoading: true
    atomicWrites: true
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: root.settings = Model.parseSettings(text())
    onLoadFailed: {
      Quickshell.execDetached(["mkdir", "-p", root.stateDir])
      setText(JSON.stringify(Model.DEFAULTS, null, 2) + "\n")
    }
  }

  // ------------------------------------------------------------- timers
  // Each runs only while something is pending.
  Timer { id: retry; onTriggered: root.startSensor() }
  Timer { id: settle; interval: 3000; onTriggered: root.evaluate() }
  // Leaves the lock screen time to turn the panel and the keyboard light back on.
  Timer { id: unlocked; interval: 1500; onTriggered: root.followUnlock() }
  Timer { id: reapply; interval: 300; onTriggered: root.apply() }
  Timer { id: manual; interval: 1000; onTriggered: if (!ramp.running) root.checkManual(screen) }
  Timer {
    id: watchRestart
    interval: 5000
    onTriggered: {
      if (!lidWatch.running) lidWatch.running = true
      if (screen.ready && !backlightWatch.running) backlightWatch.running = true
    }
  }

  Timer {
    id: hold
    onTriggered: {
      var dir = root.holdDir
      root.holdDir = 0
      if (root.lux >= 0 && Model.direction(root.ambient, root.appliedAmbient, root.settings.band) === dir) root.apply()
      else root.log("the room changed again while waiting: no change")
    }
  }

  // Ten steps a second, only while the screen fades. Before each step the
  // backlight is read: a key pressed mid-fade stops it and counts as yours.
  Timer {
    id: ramp
    property var steps: []
    interval: 100
    repeat: true
    onTriggered: {
      if (writer.running) return
      var raw = screen.readRaw()
      if (raw >= 0 && Math.abs(raw - screen.expectedRaw) > screen.tolerance) {
        stop()
        root.log("screen brightness changed by someone else during the fade")
        manual.restart()
        return
      }
      var next = steps.shift()
      if (next === undefined) { stop(); return }
      writer.command = ["brightnessctl", "-q", "-d", screen.device, "set", String(next)]
      writer.running = true
      screen.expectedRaw = next
      screen.currentPercent = screen.pct(next)
      if (steps.length === 0) stop()
    }
  }

  // For scripts:
  //   omarchy-shell smartdragonlight status                 JSON: the room, each light's level, offset, mode
  //   omarchy-shell smartdragonlight resetOffset keyboard   screen | keyboard | all
  //   omarchy-shell smartdragonlight mode screen manual     screen | keyboard | all, auto | manual
  ShellIpc {
    target: "smartdragonlight"
    function status(): string {
      screen.readCurrent()
      keyboard.readCurrent()
      function one(l) {
        if (!l.ready) return null
        var s = root.settings[l.name]
        return { mode: s.mode, percent: Math.round(l.currentPercent), target: Math.round(l.targetPercent),
                 raw: l.expectedRaw, max: l.max, offset: s.offset }
      }
      return JSON.stringify({
        sensor: root.sensorState, lidClosed: root.lidClosed, locked: root.locked,
        lux: root.lux, ambient: Math.round(root.ambient * 10) / 10,
        appliedAmbient: Math.round(root.appliedAmbient * 10) / 10,
        screen: one(screen), keyboard: one(keyboard), lastAction: root.lastAction
      })
    }
    function resetOffset(name: string): string {
      var names = name === "all" ? Model.LIGHTS : [name]
      for (var i = 0; i < names.length; i++) {
        if (Model.LIGHTS.indexOf(names[i]) < 0) return "unknown light"
        root.resetOffset(names[i])
      }
      return "offset cleared"
    }
    function mode(name: string, m: string): string {
      if (m !== "auto" && m !== "manual") return "unknown mode"
      var names = name === "all" ? Model.LIGHTS : [name]
      for (var i = 0; i < names.length; i++) {
        if (Model.LIGHTS.indexOf(names[i]) < 0) return "unknown light"
        root.setMode(names[i], m)
      }
      return m
    }
  }
}
