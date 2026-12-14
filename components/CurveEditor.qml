import QtQuick
import qs.Commons
import qs.Commons as Commons
import "../Model.js" as Model

// Ambient light (x, log scale of lux) against a light's level (y). Drag a
// point to move it, double-click empty space to add one, right-click a point
// to remove it. The ends stay pinned to the edges. A marker shows where the
// room is now. With levels > 0 (the keyboard) the curve is a staircase: each
// point holds its level until the next one, and points snap to the levels.
Item {
  id: root

  property var curve: []
  property var ghostCurve: []        // the curve with the offset added, drawn dashed
  property real ambient: -1          // 0-100, -1 = unknown
  property real level: 0             // screen % now
  property bool dimmed: false        // curve not in use (mode is on/off)
  property color lineColor: Commons.Color.accent
  property color textColor: Commons.Color.popups.text
  property string fontFamily: Style.font.family
  property int levels: 0              // 0 = smooth; else the light's levels above off

  // Emitted while dragging (preview) and once on release (commit).
  signal edited(var curve)
  signal committed(var curve)

  property var draft: null
  property int dragIndex: -1
  property int hoverIndex: -1
  readonly property var shown: draft || curve
  readonly property real labelBand: Style.space(14)
  // Inset so handles on the edges are drawn whole.
  readonly property real inset: Style.space(7)
  readonly property real plotW: width - 2 * inset
  readonly property real plotH: height - labelBand - 2 * inset

  implicitHeight: Style.space(150)

  onShownChanged: canvas.requestPaint()
  onGhostCurveChanged: canvas.requestPaint()
  onAmbientChanged: canvas.requestPaint()
  onLevelChanged: canvas.requestPaint()
  onDimmedChanged: canvas.requestPaint()
  onHoverIndexChanged: canvas.requestPaint()
  onWidthChanged: canvas.requestPaint()
  onHeightChanged: canvas.requestPaint()
  onLevelsChanged: canvas.requestPaint()

  // The path through the points: straight lines, or steps with levels.
  function trace(ctx, pts, first) {
    for (var i = 0; i < pts.length; i++) {
      var x = px(pts[i][0]), y = py(pts[i][1])
      if (i === 0) { if (first) ctx.moveTo(x, y); else ctx.lineTo(x, y); continue }
      if (levels > 0) ctx.lineTo(x, py(pts[i - 1][1]))
      ctx.lineTo(x, y)
    }
  }

  function px(x) { return inset + x / 100 * plotW }
  function py(y) { return inset + (1 - y / 100) * plotH }

  Canvas {
    id: canvas
    anchors.fill: parent
    antialiasing: true

    onPaint: {
      var ctx = getContext("2d")
      ctx.reset()
      var w = root.plotW, h = root.plotH, o = root.inset
      var pts = Model.normalizeCurve(root.shown)
      var ink = root.textColor
      var line = root.lineColor

      // Grid: 25/50/75 % (or the light's levels), and lux decades.
      ctx.strokeStyle = Qt.rgba(ink.r, ink.g, ink.b, 0.10)
      ctx.lineWidth = 1
      ctx.beginPath()
      var rows = root.levels > 0 ? root.levels : 4
      for (var g = 1; g < rows; g++) {
        var gy = Math.round(o + h * g / rows) + 0.5
        ctx.moveTo(o, gy); ctx.lineTo(o + w, gy)
      }
      var decades = [1, 10, 100, 1000]
      for (var d = 0; d < decades.length; d++) {
        var gx = Math.round(root.px(Model.ambientFromLux(decades[d]))) + 0.5
        ctx.moveTo(gx, o); ctx.lineTo(gx, o + h)
      }
      ctx.stroke()
      ctx.strokeStyle = Qt.rgba(ink.r, ink.g, ink.b, 0.25)
      ctx.strokeRect(Math.round(o) + 0.5, Math.round(o) + 0.5, Math.round(w) - 1, Math.round(h) - 1)

      // Lux labels under the plot.
      ctx.fillStyle = Qt.rgba(ink.r, ink.g, ink.b, 0.6)
      ctx.font = Style.font.caption + "px \"" + root.fontFamily + "\""
      ctx.textBaseline = "bottom"
      var labels = [[0, "0"], [1, "1"], [10, "10"], [100, "100"], [1000, "1k"], [10000, "10k lux"]]
      for (var l = 0; l < labels.length; l++) {
        var lx = root.px(Model.ambientFromLux(labels[l][0]))
        ctx.textAlign = l === 0 ? "left" : (l === labels.length - 1 ? "right" : "center")
        ctx.fillText(labels[l][1], lx, root.height)
      }

      // The curve with the offset, behind.
      if (root.ghostCurve && root.ghostCurve.length >= 2) {
        var gpts = Model.normalizeCurve(root.ghostCurve)
        ctx.beginPath()
        root.trace(ctx, gpts, true)
        ctx.setLineDash([4, 3])
        ctx.strokeStyle = Qt.rgba(ink.r, ink.g, ink.b, 0.3)
        ctx.lineWidth = 1.5
        ctx.stroke()
        ctx.setLineDash([])
      }

      var alpha = root.dimmed ? 0.35 : 1

      // Fill and line.
      ctx.beginPath()
      ctx.moveTo(o, o + h)
      root.trace(ctx, pts, false)
      ctx.lineTo(o + w, o + h)
      ctx.closePath()
      ctx.fillStyle = Qt.rgba(line.r, line.g, line.b, 0.14 * alpha)
      ctx.fill()

      ctx.beginPath()
      root.trace(ctx, pts, true)
      ctx.strokeStyle = Qt.rgba(line.r, line.g, line.b, alpha)
      ctx.lineWidth = 2
      ctx.lineJoin = "round"
      ctx.stroke()

      // Handles.
      for (var k = 0; k < pts.length; k++) {
        var hot = k === root.dragIndex || k === root.hoverIndex
        var r = hot ? Style.space(6) : Style.space(4)
        ctx.beginPath()
        ctx.arc(root.px(pts[k][0]), root.py(pts[k][1]), r, 0, 2 * Math.PI)
        ctx.fillStyle = Qt.rgba(line.r, line.g, line.b, alpha)
        ctx.fill()
      }

      // Where the room is now.
      if (root.ambient >= 0) {
        var ax = Math.round(root.px(root.ambient)) + 0.5
        ctx.setLineDash([3, 3])
        ctx.strokeStyle = Qt.rgba(ink.r, ink.g, ink.b, 0.55)
        ctx.lineWidth = 1
        ctx.beginPath(); ctx.moveTo(ax, o); ctx.lineTo(ax, o + h); ctx.stroke()
        ctx.setLineDash([])
        ctx.beginPath()
        ctx.arc(ax, root.py(root.level), Style.space(5), 0, 2 * Math.PI)
        ctx.fillStyle = ink
        ctx.fill()
        ctx.lineWidth = 2
        ctx.strokeStyle = line
        ctx.stroke()
      }
    }
  }

  MouseArea {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    height: root.plotH + 2 * root.inset
    hoverEnabled: true
    acceptedButtons: Qt.LeftButton | Qt.RightButton
    preventStealing: true
    cursorShape: root.dragIndex >= 0 ? Qt.ClosedHandCursor
      : (root.hoverIndex >= 0 ? Qt.OpenHandCursor : Qt.CrossCursor)

    function hit(mouse) {
      return Model.hitPoint(root.shown, mouse.x - root.inset, mouse.y - root.inset, root.plotW, root.plotH, Style.space(10))
    }
    function toX(mx) { return Math.max(0, Math.min(100, (mx - root.inset) / root.plotW * 100)) }
    function toY(my) { return Math.max(0, Math.min(100, (1 - (my - root.inset) / root.plotH) * 100)) }

    onPressed: function(mouse) {
      var i = hit(mouse)
      if (mouse.button === Qt.RightButton) {
        if (i >= 0) root.committed(Model.removePoint(root.curve, i))
        return
      }
      root.dragIndex = i
      if (i >= 0) root.draft = Model.normalizeCurve(root.curve)
    }
    onPositionChanged: function(mouse) {
      if (root.dragIndex < 0) { root.hoverIndex = hit(mouse); return }
      root.draft = Model.movePoint(root.draft, root.dragIndex, toX(mouse.x), toY(mouse.y), root.levels)
      root.edited(root.draft)
    }
    onReleased: {
      if (root.dragIndex >= 0 && root.draft) root.committed(root.draft)
      root.dragIndex = -1
      root.draft = null
      canvas.requestPaint()
    }
    onDoubleClicked: function(mouse) {
      if (hit(mouse) >= 0) return
      root.committed(Model.addPoint(root.curve, toX(mouse.x), toY(mouse.y), root.levels))
    }
    onExited: root.hoverIndex = -1
  }
}
