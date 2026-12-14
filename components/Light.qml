import QtQuick
import Quickshell.Io

// One light's hardware: where it is, how many levels it has, what it holds
// now and what we last wrote to it. The decisions are in Service.qml.
Item {
  id: light

  property string name: ""
  property string device: ""         // brightnessctl device name
  property string sysfsPath: ""      // /sys/class/<class>/<device>
  property int max: 0
  property int minRaw: 0             // floor in Auto (screen: 1, raw 0 is backlight off)

  readonly property bool ready: device !== "" && max > 0
  // A light with a few levels (the keyboard: 3 above off) runs on a stepped
  // curve and learns its offset in whole levels; 0 = smooth (the screen).
  readonly property int levels: max > 0 && max <= 10 ? max : 0
  // A raw difference that means someone else set it: 1 % on the screen,
  // any step on a light with few levels (the keyboard has 3).
  readonly property int tolerance: max > 50 ? Math.max(2, Math.round(max * 0.01)) : 0

  property int expectedRaw: -1       // what it holds if nobody else touched it; -1 = unknown
  property real currentPercent: 0
  property real targetPercent: -1

  function pct(raw) { return max > 0 ? 100 * raw / max : 0 }

  function readRaw() {
    file.reload()
    file.waitForJob()
    var raw = parseInt(String(file.text() || "").trim())
    return isFinite(raw) ? raw : -1
  }

  function readCurrent() {
    var raw = readRaw()
    if (raw >= 0) currentPercent = pct(raw)
    return raw
  }

  // A value other than the one we wrote: returns it, else -1.
  function changedByOthers() {
    if (!ready || expectedRaw < 0) return -1
    var cur = readCurrent()
    if (cur < 0 || Math.abs(cur - expectedRaw) <= tolerance) return -1
    expectedRaw = cur
    return cur
  }

  FileView {
    id: file
    path: light.sysfsPath ? light.sysfsPath + "/brightness" : ""
    blockLoading: true
    printErrors: false
  }
}
