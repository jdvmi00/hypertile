import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import qs.Commons
import qs.Ui
import "Session.js" as Session

// The layout on this monitor's active workspace, in the bar. Click opens
// the overlay; the wheel and middle-click cycle through the layouts. The label follows
// the focus and the config. hypertile-ctl pokes it after a switch, and
// hypertile-modes.lua after Omarchy's layout toggle (omarchy-shell
// hypertile-bar refresh), since neither raises a compositor event.
BarWidget {
  id: root
  moduleName: "jmartin.hypertile"

  readonly property string home: Quickshell.env("HOME")
  readonly property string ctl: home + "/.local/bin/hypertile-ctl"
  readonly property bool showLayoutName: setting("showLayoutName", true) !== false
  // nf-md-view_quilt with the title, nf-md-view_split_vertical in compact mode.
  readonly property string icon: showLayoutName ? "\u{F0575}" : "\u{F0BCC}"
  readonly property var setupService: bar && bar.shell ? bar.shell.serviceFor(moduleName) : null

  property string layout: ""         // as the compositor names it: lua:columns, dwindle
  property bool floating: false
  property int workspaceId: 0
  readonly property string label: floating ? "Floating" : displayName(layout)
  SessionStatus { id: sessionReader; ctl: root.ctl; polling: !root.setupService || root.setupService.ready }
  readonly property bool sessionAttention: Session.attention(sessionReader.data, sessionReader.available, sessionReader.checked)

  // A bar is built per monitor, so each instance describes the workspace
  // active on its own screen rather than the one holding keyboard focus.
  readonly property string screenName: root.QsWindow.window && root.QsWindow.window.screen
    ? String(root.QsWindow.window.screen.name || "") : ""

  // A read already in flight started before the event that asked for this
  // one, so it may report the layout the switch replaced. Run again when it
  // lands rather than dropping the request.
  property bool refreshPending: false
  // Set when the CLI cannot be started after automatic setup.
  property bool ctlMissing: false
  property bool stalled: false     // the last read was cut short by stallTimer

  function displayName(raw) {
    var s = String(raw || "")
    var m = s.match(/^lua:(.+)$/)
    if (m) return m[1]
    if (s === "") return ""
    return s.charAt(0).toUpperCase() + s.slice(1)
  }

  function refresh() {
    if (root.setupService && !root.setupService.ready) return
    if (queryProc.running) {
      refreshPending = true
      return
    }
    refreshPending = false
    queryProc.running = true
  }

  function openOverlay() {
    if (root.bar) root.bar.run("omarchy-shell shell toggle jmartin.hypertile")
  }

  function openBarSettings() {
    if (root.bar) root.bar.run("omarchy-shell shell summon jmartin.hypertile " + Util.shellQuote(JSON.stringify({settings: "bar"})))
  }

  function cycle(reverse) {
    if (root.setupService && !root.setupService.ready) return
    if (root.bar) root.bar.run(Util.shellQuote(root.ctl) + " cycle" + (reverse ? " --reverse" : "") + (root.workspaceId > 0 ? " --workspace " + root.workspaceId : ""))
  }

  // One switch per wheel notch; a fast flick is still one step at a time.
  property int wheelAccum: 0
  function wheel(delta) {
    wheelAccum += delta
    if (wheelAccum >= 120) { wheelAccum = 0; cycle(true) }
    else if (wheelAccum <= -120) { wheelAccum = 0; cycle(false) }
  }

  Component.onCompleted: refresh()
  onScreenNameChanged: refresh()
  onSetupServiceChanged: refresh()

  Connections {
    target: root.setupService
    function onReadyChanged() { root.refresh() }
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      if (!event || !event.name) return
      var name = String(event.name)
      // Focus moved (workspace, focusedmon), a workspace moved between
      // monitors, or a reload changed the default layout or the rules.
      if (name === "workspace" || name === "focusedmon" || name === "configreloaded" || name.indexOf("moveworkspace") === 0) debounce.restart()
    }
  }

  Timer {
    id: debounce
    interval: 80
    onTriggered: root.refresh()
  }

  Process {
    id: queryProc
    // The label only needs compositor state, not saved display preferences.
    command: [root.ctl, "workspaces", "--json", "--live"]
    onRunningChanged: {
      if (running) {
        root.stalled = false
        stallTimer.restart()
        return
      }
      stallTimer.stop()
      if (root.refreshPending) root.refresh()
    }
    onExited: function(code, status) {
      if (!root.stalled) root.ctlMissing = (status !== 0 || code < 0 || code >= 126)
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var list
        try {
          list = JSON.parse(text || "{}").workspaces
        } catch (e) {
          return
        }
        if (!Array.isArray(list)) return
        var pick = null
        for (var i = 0; i < list.length; i++) {
          var ws = list[i]
          if (!ws || !ws.active) continue
          if (root.screenName === "" || String(ws.monitor || "") === root.screenName) { pick = ws; break }
        }
        if (!pick) return
        root.layout = String(pick.layout || "")
        root.floating = pick.floating === true
        root.workspaceId = Number(pick.id) || 0
      }
    }
  }

  // A read that never returns would pin the label until the shell restarts,
  // since a running Process cannot be re-run. Give up on one that overstays.
  Timer {
    id: stallTimer
    interval: 5000
    onTriggered: { root.stalled = true; queryProc.running = false; debounce.restart() }
  }

  IpcHandler {
    target: "hypertile-bar"
    function refresh(): void { root.broadcast("refresh") }
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: (root.showLayoutName && !root.vertical && root.label !== "" ? root.icon + "  " + root.label : root.icon)
      + (root.showLayoutName && root.sessionAttention ? " !" : "")
    active: root.sessionAttention
    fontSize: root.showLayoutName ? Style.font.caption
      : Math.min(root.barSize - Style.space(4), Math.round(Style.font.caption * 1.6))
    horizontalMargin: 6
    tooltipText: root.setupService && !root.setupService.ready ? root.setupService.statusText
      : root.ctlMissing
      ? "Hypertile runtime is unavailable. Re-enable the plugin to retry setup."
      : (root.label !== "" ? root.label + " on workspace " + root.workspaceId + "\n" : "")
        + Session.summary(sessionReader.data, sessionReader.available, sessionReader.checked) + "\n"
        + "Click: layouts overlay · Scroll or middle-click: next layout\nRight-click: settings, at the menu bar position"
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.MiddleButton) root.cycle(false)
      else if (mouseButton === Qt.RightButton) root.openBarSettings()
      else root.openOverlay()
    }
    onWheelMoved: function(delta) { root.wheel(delta) }
  }
}
