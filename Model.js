// Pure logic for Smart DragonLight: light scale, curves, decisions, settings.
// No QML here, so it can be tested with node (see tests/model.test.js).

var MAX_LUX = 10000

// Ambient light is 0-100 on a log scale of lux:
// 7.5 ≈ 1 lux, 26 ≈ 10 lux, 37 ≈ 30 lux, 50 ≈ 100 lux, 62 ≈ 300 lux, 75 ≈ 1000 lux.
var LIGHTS = ["screen", "keyboard"]

var DEFAULTS = {
  screen: {
    mode: "auto",        // "auto" | "manual" (left to your keys)
    // Tuned on a Surface Laptop 8 (lux:% 1:15 10:33 30:40 100:55 300:80 1000:100),
    // raised at the dark end compared with Smart Backlight's curve.
    curve: [[0, 15], [8, 15], [26, 33], [37, 40], [50, 55], [62, 80], [75, 100], [100, 100]],
    offset: 0            // % added to the curve; learned from the brightness keys
  },
  keyboard: {
    mode: "auto",
    // A staircase over the keyboard's levels (Surface: Off, Low, Mid, High = 0, 33, 67,
    // 100 %); each point holds its level until the next one. Smart Backlight's
    // bell as steps: Low in the dark (eyes adapted, below 3 lux), Mid in a dim
    // room (3-15 lux), Low in a lit room (15-40 lux), off from 40 lux, once the
    // keycaps are readable by room light.
    curve: [[0, 33], [15, 67], [30, 33], [40, 0], [100, 0]],
    offset: 0            // % added to the curve, in whole levels
  },
  minLevel: 1,           // % the screen never goes below in Auto (keys may go lower than the curve)
  band: 2.5,             // ambient units a change must exceed to count (2.5 ≈ 26 % in lux)
  riseHold: 3,           // seconds brighter light must hold before the screen follows
  fallHold: 6,           // seconds darker light must hold
  minStep: 2,            // % ; smaller corrections are skipped
  rampSeconds: 1         // length of one brightness change
}

function clamp(v, lo, hi) {
  return Math.max(lo, Math.min(hi, v))
}

// Lux to a 0-100 perceptual scale (log), so the dark end gets room.
function ambientFromLux(lux) {
  var l = Number(lux)
  if (!(l >= 0)) return 0
  return clamp(100 * Math.log(1 + l) / Math.log(1 + MAX_LUX), 0, 100)
}

function luxFromAmbient(ambient) {
  return Math.pow(1 + MAX_LUX, clamp(ambient, 0, 100) / 100) - 1
}

// ------------------------------------------------------- monitor-sensor
// Lines of `monitor-sensor --light` (iio-sensor-proxy) we act on. Returns
// { kind, lux } or null for lines that don't matter.
//   === Has ambient light sensor (value: 21.000000, unit: lux)
//       Light changed: 7.000000 (lux)
//   === No ambient light sensor
//   +++ Light sensor appeared / --- Light sensor disappeared
//   +++ iio-sensor-proxy appeared / --- iio-sensor-proxy vanished, ...
function parseMonitorLine(line) {
  var s = String(line || "").trim()
  var m = s.match(/^=== Has ambient light sensor \(value: (-?[\d.]+)/)
  if (m) return { kind: "has", lux: Number(m[1]) }
  m = s.match(/^Light changed: (-?[\d.]+)/)
  if (m) return { kind: "lux", lux: Number(m[1]) }
  if (s.indexOf("=== No ambient light sensor") === 0) return { kind: "none" }
  if (s.indexOf("+++ Light sensor appeared") === 0) return { kind: "appeared" }
  if (s.indexOf("--- Light sensor disappeared") === 0) return { kind: "gone" }
  if (s.indexOf("--- iio-sensor-proxy vanished") === 0) return { kind: "vanished" }
  if (s.indexOf("+++ iio-sensor-proxy appeared") === 0) return { kind: "proxy" }
  return null
}

// The built-in panel in `hyprctl monitors all -j`: "" when it can be seen,
// else why not.
function panelState(json) {
  var mons
  try { mons = JSON.parse(String(json || "")) } catch (e) { return "" }   // unknown: assume on
  if (!Array.isArray(mons)) return ""
  for (var i = 0; i < mons.length; i++) {
    var m = mons[i] || {}
    if (String(m.name || "").indexOf("eDP") !== 0) continue
    if (m.disabled) return m.name + " disabled"
    if (m.dpmsStatus === false) return m.name + " blanked"
    return ""
  }
  return "no built-in panel"
}

// ------------------------------------------------------------- curve
// Linear interpolation through points sorted by ambient.
function curveAt(curve, ambient) {
  var pts = normalizeCurve(curve)
  var a = clamp(ambient, 0, 100)
  if (a <= pts[0][0]) return pts[0][1]
  for (var i = 1; i < pts.length; i++) {
    if (a <= pts[i][0]) {
      var p = pts[i - 1], q = pts[i]
      var span = q[0] - p[0]
      return span <= 0 ? q[1] : p[1] + (q[1] - p[1]) * (a - p[0]) / span
    }
  }
  return pts[pts.length - 1][1]
}

// A stepped curve (a light with a few levels): the level of the last point
// at or left of ambient.
function stepAt(curve, ambient) {
  var pts = normalizeCurve(curve)
  var a = clamp(ambient, 0, 100)
  var y = pts[0][1]
  for (var i = 0; i < pts.length; i++) if (pts[i][0] <= a) y = pts[i][1]
  return y
}

// levels > 0: a light with that many levels above off, on a stepped curve;
// 0: a smooth curve.
function levelAt(curve, ambient, levels) {
  return levels > 0 ? stepAt(curve, ambient) : curveAt(curve, ambient)
}

// The nearest level, in % (whole numbers: 0, 33, 67, 100 for 3 levels).
function snapLevel(y, levels) {
  var v = clamp(y, 0, 100)
  return levels > 0 ? Math.round(Math.round(v / 100 * levels) * 100 / levels) : v
}

// What Auto wants for the room: curve plus offset, within [floor, 100].
function targetFor(light, ambient, floor, levels) {
  return clamp(levelAt(light.curve, ambient, levels) + light.offset, floor || 0, 100)
}

// +1 / -1 when the room left the band around the light the screen is set
// for, else 0. Unknown (applied < 0): +1, so the first reading acts at once.
function direction(ambient, applied, band) {
  if (applied < 0) return 1
  var d = ambient - applied
  if (Math.abs(d) < band) return 0
  return d > 0 ? 1 : -1
}

// The offset that makes the curve give the level the user chose by hand.
// With levels, in whole levels.
function offsetFor(light, ambient, chosenPercent, levels) {
  var off = chosenPercent - levelAt(light.curve, ambient, levels)
  if (levels > 0) off = Math.round(off / 100 * levels) * 100 / levels
  return clamp(off, -100, 100)
}

function normalizeCurve(curve, fallback) {
  var out = []
  if (Array.isArray(curve)) {
    for (var i = 0; i < curve.length && out.length < 16; i++) {
      var c = curve[i]
      if (!Array.isArray(c) || c.length < 2) continue
      var x = Number(c[0]), y = Number(c[1])
      if (!isFinite(x) || !isFinite(y)) continue
      out.push([clamp(x, 0, 100), clamp(y, 0, 100)])
    }
  }
  if (out.length < 2) out = (fallback || DEFAULTS.screen.curve).map(function(p) { return p.slice() })
  out.sort(function(p, q) { return p[0] - q[0] })
  return out
}

function num(v, fallback, lo, hi) {
  var n = Number(v)
  return isFinite(n) ? clamp(n, lo, hi) : fallback
}

function isObject(v) { return !!v && typeof v === "object" && !Array.isArray(v) }

function parseLight(raw, d) {
  var r = isObject(raw) ? raw : {}
  return {
    // "on" and "off" (Smart Backlight's modes) count as manual.
    mode: r.mode === "auto" ? "auto" : ["manual", "on", "off"].indexOf(r.mode) >= 0 ? "manual" : d.mode,
    curve: normalizeCurve(r.curve, d.curve),
    offset: num(r.offset, d.offset, -100, 100)
  }
}

function parseSettings(text) {
  var r = {}
  try { r = JSON.parse(String(text || "")) || {} } catch (e) { r = {} }
  if (!isObject(r)) r = {}
  var d = DEFAULTS
  // 0.1 kept the screen's mode, curve and offset at the top level.
  var screen = r.screen
  if (!isObject(screen) && (r.mode !== undefined || r.curve !== undefined || r.offset !== undefined))
    screen = { mode: r.mode, curve: r.curve, offset: r.offset }
  return {
    screen: parseLight(screen, d.screen),
    keyboard: parseLight(r.keyboard, d.keyboard),
    minLevel: num(r.minLevel, d.minLevel, 1, 100),
    band: num(r.band, d.band, 0, 50),
    riseHold: num(r.riseHold, d.riseHold, 0, 60),
    fallHold: num(r.fallHold, d.fallHold, 0, 60),
    minStep: num(r.minStep, d.minStep, 0, 50),
    rampSeconds: num(r.rampSeconds, d.rampSeconds, 0, 10)
  }
}

// ------------------------------------------------------------- ramp
// The raw values of a ramp from start to target in `steps` steps.
function rampSteps(start, target, steps) {
  var n = Math.max(1, Math.round(steps))
  var out = []
  for (var i = 1; i <= n; i++) out.push(Math.round(start + (target - start) * i / n))
  return out
}

// minRaw keeps a light from reaching 0 (the screen: raw 0 is backlight off).
function percentToRaw(percent, max, minRaw) {
  return Math.max(minRaw || 0, Math.round(clamp(percent, 0, 100) * max / 100))
}

// ------------------------------------------------------------ curve editing
// The first and last points stay pinned at ambient 0 and 100 (only their
// level moves); interior points stay between their neighbours.

function copyCurve(curve) {
  return normalizeCurve(curve).map(function(p) { return p.slice() })
}

function movePoint(curve, index, x, y, levels) {
  var pts = copyCurve(curve)
  if (index < 0 || index >= pts.length) return pts
  var last = pts.length - 1
  var nx
  if (index === 0) nx = 0
  else if (index === last) nx = 100
  else nx = clamp(x, pts[index - 1][0] + 1, pts[index + 1][0] - 1)
  pts[index] = [Math.round(nx), Math.round(snapLevel(y, levels || 0))]
  return pts
}

function addPoint(curve, x, y, levels) {
  var pts = copyCurve(curve)
  if (pts.length >= 16) return pts
  var nx = Math.round(clamp(x, 1, 99))
  for (var i = 0; i < pts.length; i++) if (pts[i][0] === nx) return pts
  pts.push([nx, Math.round(snapLevel(y, levels || 0))])
  pts.sort(function(p, q) { return p[0] - q[0] })
  return pts
}

function removePoint(curve, index) {
  var pts = copyCurve(curve)
  if (index <= 0 || index >= pts.length - 1 || pts.length <= 2) return pts
  pts.splice(index, 1)
  return pts
}

// Index of the point nearest (px, py) in pixels within radius, else -1.
function hitPoint(curve, px, py, width, height, radius) {
  var pts = normalizeCurve(curve)
  var best = -1, bestD = radius * radius
  for (var i = 0; i < pts.length; i++) {
    var dx = pts[i][0] / 100 * width - px
    var dy = (1 - pts[i][1] / 100) * height - py
    var d = dx * dx + dy * dy
    if (d <= bestD) { bestD = d; best = i }
  }
  return best
}

function formatLux(lux) {
  if (!(lux >= 0)) return "–"
  if (lux >= 1000) return (Math.round(lux / 100) / 10) + "k"
  return String(Math.round(lux))
}

if (typeof module !== "undefined") {
  module.exports = {
    DEFAULTS: DEFAULTS, LIGHTS: LIGHTS, parseLight: parseLight, ambientFromLux: ambientFromLux, luxFromAmbient: luxFromAmbient,
    parseMonitorLine: parseMonitorLine, panelState: panelState,
    curveAt: curveAt, stepAt: stepAt, levelAt: levelAt, snapLevel: snapLevel, targetFor: targetFor, direction: direction, offsetFor: offsetFor,
    normalizeCurve: normalizeCurve, parseSettings: parseSettings,
    rampSteps: rampSteps, percentToRaw: percentToRaw,
    movePoint: movePoint, addPoint: addPoint, removePoint: removePoint,
    hitPoint: hitPoint, formatLux: formatLux
  }
}
