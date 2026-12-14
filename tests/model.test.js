const assert = require("assert")
const M = require("../Model.js")
const near = (a, b, eps) => assert.ok(Math.abs(a - b) < (eps || 1e-6), a + " != " + b)

// scale
assert.strictEqual(M.ambientFromLux(0), 0)
near(M.ambientFromLux(10000), 100, 1e-9)
near(M.luxFromAmbient(M.ambientFromLux(67)), 67)
near(M.ambientFromLux(1), 7.5, 0.1)
near(M.ambientFromLux(100), 50.1, 0.1)

// monitor-sensor lines (iio-sensor-proxy)
assert.deepStrictEqual(M.parseMonitorLine("=== Has ambient light sensor (value: 20.000000, unit: lux)"), { kind: "has", lux: 20 })
assert.deepStrictEqual(M.parseMonitorLine("    Light changed: 7.500000 (lux)"), { kind: "lux", lux: 7.5 })
assert.strictEqual(M.parseMonitorLine("=== No ambient light sensor").kind, "none")
assert.strictEqual(M.parseMonitorLine("+++ Light sensor appeared").kind, "appeared")
assert.strictEqual(M.parseMonitorLine("--- Light sensor disappeared").kind, "gone")
assert.strictEqual(M.parseMonitorLine("--- iio-sensor-proxy vanished, waiting for it to appear").kind, "vanished")
assert.strictEqual(M.parseMonitorLine("+++ iio-sensor-proxy appeared").kind, "proxy")
assert.strictEqual(M.parseMonitorLine("    Waiting for iio-sensor-proxy to appear"), null)
assert.strictEqual(M.parseMonitorLine("Light changed: <img src=x>"), null)

// panel state from hyprctl monitors all -j
assert.strictEqual(M.panelState('[{"name":"eDP-1","disabled":false,"dpmsStatus":true}]'), "")
assert.strictEqual(M.panelState('[{"name":"eDP-1","disabled":false,"dpmsStatus":false}]'), "eDP-1 blanked")
assert.strictEqual(M.panelState('[{"name":"DP-1"},{"name":"eDP-1","disabled":true}]'), "eDP-1 disabled")
assert.strictEqual(M.panelState('[{"name":"DP-1"}]'), "no built-in panel")
assert.strictEqual(M.panelState("garbage"), "")       // unknown: don't block

// the screen's default curve reproduces the tuned lux:% points 1:15 10:33 30:40 100:55 300:80 1000:100
const d = M.parseSettings("{}")
for (const [lux, p] of [[1, 15], [10, 33], [30, 40], [100, 55], [300, 80], [1000, 100], [0, 15], [5000, 100]])
  near(M.curveAt(d.screen.curve, M.ambientFromLux(lux)), p, 1.2)
// the keyboard's staircase on a 3-level keyboard: L1 in the dark, L2 in a dim room,
// L1 in this room (20 lux), off from 40 lux
const kb = d.keyboard
const kLevel = (lux, light) => M.percentToRaw(M.targetFor(light || kb, M.ambientFromLux(lux), 0, 3), 3, 0)
for (const [lux, lv] of [[0, 1], [2, 1], [5, 2], [10, 2], [20, 1], [30, 1], [45, 0], [1000, 0]])
  assert.strictEqual(kLevel(lux), lv, lux + " lux")
// stepped: the level holds until the next point, no slope in between
assert.strictEqual(M.stepAt([[0, 33], [50, 100], [100, 0]], 49), 33)
assert.strictEqual(M.stepAt([[0, 33], [50, 100], [100, 0]], 50), 100)
assert.strictEqual(M.levelAt([[0, 0], [100, 100]], 50, 0), 50)
// a key press to L2 at 20 lux becomes an offset of one whole level that keeps L2 there
const kOff = M.offsetFor(kb, M.ambientFromLux(20), 100 * 2 / 3, 3)
near(kOff, 100 / 3)
assert.strictEqual(kLevel(20, Object.assign({}, kb, { offset: kOff })), 2)
// and off by hand (L1 -> off) is one level down
near(M.offsetFor(kb, M.ambientFromLux(20), 0, 3), -100 / 3)
// snapping to levels
assert.deepStrictEqual([10, 20, 50, 80, 99].map(y => M.snapLevel(y, 3)), [0, 33, 67, 67, 100])
assert.strictEqual(M.snapLevel(42.5, 0), 42.5)
assert.deepStrictEqual(M.movePoint(kb.curve, 1, 15, 90, 3)[1], [15, 100])
assert.deepStrictEqual(M.addPoint(kb.curve, 50, 40, 3).find(p => p[0] === 50), [50, 33])

// offset, clamping
const sc = d.screen
near(M.targetFor(Object.assign({}, sc, { offset: -20 }), M.ambientFromLux(1), d.minLevel), 1)   // 15 - 20, held at minLevel
near(M.targetFor(Object.assign({}, sc, { offset: 30 }), M.ambientFromLux(300), d.minLevel), 100, 1.2)
near(M.offsetFor(sc, M.ambientFromLux(30), 50), 10, 1.2)
near(M.targetFor(Object.assign({}, sc, { offset: M.offsetFor(sc, 37, 50) }), 37, 1), 50)

// band and direction
assert.strictEqual(M.direction(40, -1, 2.5), 1)
assert.strictEqual(M.direction(40, 39, 2.5), 0)
assert.strictEqual(M.direction(43, 40, 2.5), 1)
assert.strictEqual(M.direction(36, 40, 2.5), -1)
// the room's ±1 lux jitter at 20 lux stays inside the band
assert.strictEqual(M.direction(M.ambientFromLux(21), M.ambientFromLux(19), d.band), 0)
// a phone torch does not
assert.strictEqual(M.direction(M.ambientFromLux(214), M.ambientFromLux(20), d.band), 1)

// settings
const bad = M.parseSettings('{"screen":{"mode":"bogus","curve":[[1]],"offset":500},"keyboard":7,"rampSeconds":-1}')
assert.strictEqual(bad.screen.mode, "auto"); assert.strictEqual(bad.screen.curve.length, d.screen.curve.length)
assert.strictEqual(bad.screen.offset, 100); assert.strictEqual(bad.rampSeconds, 0)
assert.deepStrictEqual(bad.keyboard, M.DEFAULTS.keyboard)
assert.strictEqual(M.parseSettings("not json").screen.mode, "auto")
for (const m of ["manual", "on", "off"]) assert.strictEqual(M.parseSettings(JSON.stringify({ keyboard: { mode: m } })).keyboard.mode, "manual")
assert.deepStrictEqual(M.parseSettings("[]").screen.curve, M.DEFAULTS.screen.curve)
// 0.1's flat settings become the screen's
const old = M.parseSettings('{"mode":"off","offset":12.5,"curve":[[0,5],[100,9]],"band":3}')
assert.strictEqual(old.screen.mode, "manual"); assert.strictEqual(old.screen.offset, 12.5)
assert.deepStrictEqual(old.screen.curve, [[0, 5], [100, 9]]); assert.strictEqual(old.band, 3)
assert.deepStrictEqual(old.keyboard, M.DEFAULTS.keyboard)

// ramp
assert.deepStrictEqual(M.rampSteps(0, 100, 4), [25, 50, 75, 100])
assert.deepStrictEqual(M.rampSteps(100, 90, 1), [90])
assert.deepStrictEqual(M.rampSteps(10, 10, 0), [10])
assert.strictEqual(M.percentToRaw(100, 4095), 4095)
assert.strictEqual(M.percentToRaw(0, 4095, 1), 1)     // the screen never goes to raw 0: that is backlight off
assert.strictEqual(M.percentToRaw(0, 3), 0)           // the keyboard may go off
assert.strictEqual(M.percentToRaw(50, 3), 2)
assert.strictEqual(M.percentToRaw(40, 4095), 1638)

// curve editing
const c = M.DEFAULTS.screen.curve
let e = M.movePoint(c, 0, 30, 35)
assert.deepStrictEqual(e[0], [0, 35])                       // endpoint x pinned
e = M.movePoint(c, 2, 99, 70)
assert.deepStrictEqual(e[2], [36, 70])                      // clamped below the next point (37)
assert.strictEqual(M.addPoint(c, 45, 10).length, c.length + 1)
assert.strictEqual(M.addPoint(c, 26, 10).length, c.length)  // duplicate x ignored
assert.strictEqual(M.removePoint(c, 0).length, c.length)    // ends stay
assert.strictEqual(M.removePoint(c, 2).length, c.length - 1)
assert.strictEqual(M.hitPoint(c, 0, (1 - 15 / 100) * 100, 100, 100, 5), 0)

assert.strictEqual(M.formatLux(-1), "–")
assert.strictEqual(M.formatLux(1234), "1.2k")

console.log("all model tests pass")
