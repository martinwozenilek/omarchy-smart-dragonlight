import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model
import "components"

// Bar button for Smart DragonLight. Click opens a card with a Screen /
// Keyboard switch; each light has its mode, the offset learned from your keys
// and its curve. Shows what the sensor is doing; the screen also has its fade
// time. Right click switches both lights between Auto and Manual.
BarWidget {
  id: root
  moduleName: "smartdragonlight.ambient"
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  readonly property var service: bar && bar.shell ? bar.shell.serviceFor("smartdragonlight.ambient") : null
  // The service can't see the lock itself; see `locked` there.
  readonly property bool sessionLocked: !!(bar && bar.sessionLocked)
  function syncLocked() { if (service) service.locked = sessionLocked }
  onSessionLockedChanged: syncLocked()
  onServiceChanged: syncLocked()

  readonly property var prefs: service ? service.settings : Model.parseSettings("")
  readonly property var screenLight: service ? service.screenLight : null
  readonly property var keyboardLight: service ? service.keyboardLight : null
  readonly property bool hasKeyboard: !!keyboardLight && keyboardLight.ready
  readonly property bool hasScreen: !!screenLight && screenLight.ready
  readonly property bool anyAuto: (hasScreen && prefs.screen.mode === "auto") || (hasKeyboard && prefs.keyboard.mode === "auto")

  // Which light the card is showing.
  property string selected: "screen"
  readonly property string shown: hasKeyboard && (selected === "keyboard" || !hasScreen) ? "keyboard" : "screen"
  readonly property var light: prefs[shown]
  readonly property var channel: shown === "keyboard" ? keyboardLight : screenLight
  readonly property real level: channel ? channel.currentPercent : 0
  readonly property real offset: light.offset
  readonly property real floor: shown === "screen" ? prefs.minLevel : 0
  readonly property var shifted: light.curve.map(function(p) { return [p[0], Math.max(floor, Math.min(100, p[1] + offset))] })

  property bool popupOpen: false
  function close() { popupOpen = false }
  onPopupOpenChanged: if (popupOpen && service) service.refresh()

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  function seconds(v) { return Commons.I18n.formatNumber(v, v % 1 === 0 ? 0 : 1) }
  function percent(v) { return Commons.I18n.formatNumber(Math.round(v)) + "%" }
  function signedPercent(v) {
    var r = Math.round(v)
    return (r > 0 ? "+" : r < 0 ? "−" : "") + Commons.I18n.formatNumber(Math.abs(r)) + "%"
  }
  function modeLabel(mode) { return strings.t("mode." + mode) }
  // The screen in percent; a light with a few levels (the keyboard) by name:
  // Off, Low, Mid, High with 3 levels, else Off, L1, L2, ...
  function levelName(n, levels) {
    if (n <= 0) return strings.t("level.off")
    if (levels === 3) return strings.t(["level.low", "level.mid", "level.high"][Math.min(n, 3) - 1])
    return strings.t("level").arg(Commons.I18n.formatNumber(n))
  }
  function levelOf(l) {
    if (!l) return "–"
    if (root.lidClosed) return l.levels <= 0 ? root.percent(0) : root.levelName(0, l.levels)   // dark, whatever sysfs says
    if (l.levels <= 0) return root.percent(l.currentPercent)
    return root.levelName(Math.round(l.currentPercent * l.levels / 100), l.levels)
  }
  readonly property int levels: channel ? channel.levels : 0
  // The offset as the card says it: % on the screen, whole levels on the keyboard.
  readonly property string offsetText: {
    if (levels <= 0) return strings.t("status.offset").arg(signedPercent(offset))
    var n = Math.round(offset / 100 * levels)
    return strings.tn("status.offsetLevels", Math.abs(n)).arg((n > 0 ? "+" : "−") + Commons.I18n.formatNumber(Math.abs(n)))
  }

  // What the sensor side is doing, when it is worth saying.
  readonly property bool lidClosed: !!service && service.lidKnown && service.lidClosed
  readonly property string sensorText: {
    if (lidClosed) return strings.t("sensor.lid")
    if (!service || light.mode !== "auto") return ""
    var s = service.sensorState
    if (s === "claimed" || s === "starting") return ""
    return strings.t("sensor." + s)
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.anyAuto ? "\u{F00E1}" : "\u{F00DF}"
    tooltipText: {
      // Lid closed: the screen is off and the keyboard dark, whatever sysfs says.
      if (root.lidClosed) return strings.t("tooltip.lid")
      var lines = []
      if (root.hasScreen)
        lines.push(strings.t("tooltip.screen").arg(root.modeLabel(root.prefs.screen.mode)).arg(root.levelOf(root.screenLight)))
      if (root.hasKeyboard)
        lines.push(strings.t("tooltip.keyboard").arg(root.modeLabel(root.prefs.keyboard.mode)).arg(root.levelOf(root.keyboardLight)))
      return lines.join("\n")
    }
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton && root.service) {
        var m = root.anyAuto ? "manual" : "auto"
        root.service.setMode("screen", m)
        root.service.setMode("keyboard", m)
      } else {
        root.popupOpen = !root.popupOpen
      }
    }
  }

  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(320))
    contentHeight: popup.fittedContentHeight(column.implicitHeight)

    Column {
      id: column
      width: parent.width
      spacing: Style.space(10)

      Column {
        width: parent.width
        spacing: Style.space(2)
        Text {
          width: parent.width
          elide: Text.ElideRight
          textFormat: Text.PlainText
          text: strings.t("title")
          color: Commons.Color.popups.text
          font.family: Style.font.family
          font.pixelSize: Style.font.subtitle
          font.bold: true
        }
        Text {
          width: parent.width
          elide: Text.ElideRight
          textFormat: Text.PlainText
          text: strings.t("status.room").arg(Model.formatLux(root.lidClosed ? 0 : root.service ? root.service.lux : -1))
          color: Commons.Color.popups.text
          opacity: 0.8
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }
      }

      ButtonGroup {
        width: parent.width
        visible: root.hasKeyboard && root.hasScreen
        options: [
          { value: "screen", label: strings.t("light.screen") + "  " + root.levelOf(root.screenLight) },
          { value: "keyboard", label: strings.t("light.keyboard") + "  " + root.levelOf(root.keyboardLight) }
        ]
        value: root.shown
        foreground: Commons.Color.popups.text
        background: Commons.Color.popups.background
        onChanged: function(v) { root.selected = v }
      }

      ButtonGroup {
        width: parent.width
        options: [
          { value: "auto", label: strings.t("mode.auto") },
          { value: "manual", label: strings.t("mode.manual") }
        ]
        value: root.light.mode
        foreground: Commons.Color.popups.text
        background: Commons.Color.popups.background
        onChanged: function(v) { if (root.service) root.service.setMode(root.shown, v) }
      }

      Text {
        width: parent.width
        wrapMode: Text.WordWrap
        textFormat: Text.PlainText
        visible: text !== ""
        text: {
          if (root.sensorText) return root.sensorText
          if (root.light.mode === "manual") return strings.t("status.manual")
          if (Math.round(root.offset) !== 0) return root.offsetText
          return strings.t("status.keys." + root.shown)
        }
        color: Commons.Color.popups.text
        opacity: 0.7
        font.family: Style.font.family
        font.pixelSize: Style.font.body
      }

      Button {
        visible: root.light.mode === "auto" && Math.round(root.offset) !== 0
        text: strings.t("offset.reset")
        foreground: Commons.Color.popups.text
        bordered: true
        onClicked: if (root.service) root.service.resetOffset(root.shown)
      }

      CurveEditor {
        width: parent.width
        levels: root.levels
        curve: root.light.curve
        ghostCurve: Math.round(root.offset) !== 0 ? root.shifted : []
        ambient: root.service ? root.service.ambient : -1
        level: root.level
        dimmed: root.light.mode !== "auto"
        textColor: Commons.Color.popups.text
        onEdited: function(c) { if (root.service) root.service.previewCurve(root.shown, c) }
        onCommitted: function(c) { if (root.service) root.service.updateLight(root.shown, { curve: c }) }
      }

      Text {
        width: parent.width
        wrapMode: Text.WordWrap
        textFormat: Text.PlainText
        text: Math.round(root.offset) !== 0 ? strings.t("curve.hint") + " " + strings.t("curve.ghost") : strings.t("curve.hint")
        color: Commons.Color.popups.text
        opacity: 0.55
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
      }

      // The keyboard has a few levels and switches at once; only the screen fades.
      Column {
        width: parent.width
        spacing: Style.space(2)
        visible: root.shown === "screen"
        Text {
          textFormat: Text.PlainText
          text: rampSlider.liveValue <= 0 ? strings.t("fade.instant")
            : strings.t("fade.over").arg(root.seconds(Math.round(rampSlider.liveValue * 4) / 4))
          color: Commons.Color.popups.text
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }
        PanelSlider {
          id: rampSlider
          width: parent.width
          height: Style.space(22)
          bar: root.bar
          minimum: 0; maximum: 5; step: 0.25
          value: root.prefs.rampSeconds
          onReleased: function(v) { if (root.service) root.service.updateSettings({ rampSeconds: Math.round(v * 4) / 4 }) }
        }
      }

      Button {
        text: strings.t("curve.reset")
        foreground: Commons.Color.popups.text
        bordered: true
        onClicked: if (root.service) root.service.resetCurve(root.shown)
      }
    }
  }
}
