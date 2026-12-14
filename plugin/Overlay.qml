import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Dialogs
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Geometry.js" as Geometry
import "Editor.js" as Editor
import "Content.js" as Content
import "Readability.js" as Readability

// Hypertile overlay: view and edit tiling layouts at true scale. The keys
// are listed in README.md and in the rail (?).
//
// Pieces: ZoneItem (a zone), Divider (a boundary), Rail (the inspector),
// Thumb (a layout picture), Card and Chip (surfaces). Zone math is
// Geometry.js, edits are pure functions in Editor.js.
//
// Everything goes through hypertile-ctl (JSON in, JSON out): preview
// hot-swaps the layout in the compositor without touching disk, save
// writes ~/.config/hypr/layouts/<name>.lua and reloads. Discarding an edit
// previews the saved spec back; nothing reloads. The shell unloads this
// item when the overlay hides, so a fresh instance starts every open.
Item {
  id: root

  property var shell: null
  property var manifest: null
  property var service: null

  readonly property string home: Quickshell.env("HOME")
  readonly property string ctl: home + "/.local/bin/hypertile-ctl"
  readonly property string missingCtlText: service && !service.ready ? service.statusText
    : "Hypertile runtime is unavailable. Re-enable the plugin to retry setup."
  readonly property string runtimeDir: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/hypertile"
  readonly property string stateDir: (Quickshell.env("XDG_STATE_HOME") || (home + "/.local/state")) + "/hypertile"

  // Motion durations shared by every piece of the overlay.
  readonly property int motionFast: 120
  readonly property int motion: 160
  readonly property int motionSlow: 220

  readonly property var aspectPresets: [
    { label: "Free", value: null }, { label: "1:1", value: 1 }, { label: "4:3", value: 4 / 3 },
    { label: "3:2", value: 1.5 }, { label: "16:9", value: 16 / 9 }, { label: "21:9", value: 21 / 9 },
  ]

  property bool opened: false
  property string displayScreenName: ""
  property bool relocatingDisplay: false
  property bool moveMode: false
  TilePicker {
    id: tilePicker
    ctl: root.ctl
    onFinished: root.dismiss()
  }
  property bool dismissing: false
  SessionStatus { id: sessionReader; ctl: root.ctl; polling: root.opened && !root.dismissing && (!root.service || root.service.ready) }
  Connections {
    target: root.service
    function onReadyChanged() { if (root.opened && !root.dismissing) root.refresh() }
    function onErrorChanged() { if (root.opened) root.errorText = root.service.error }
  }
  readonly property var sessionStatus: sessionReader.data
  readonly property bool sessionAvailable: sessionReader.available
  readonly property bool sessionChecked: sessionReader.checked
  property bool showSessionDetails: false

  function setSessionEnabled(enabled) {
    runCtl(["session", enabled ? "enable" : "disable"],
      enabled ? "Enabling session saving…" : "Disabling session saving…",
      enabled ? "Session saving enabled" : "Session saving disabled")
  }

  function resumeSession() {
    runCtl(["session", "resume"], "Resuming session saving…", "Session saving resumed")
  }
  property var current: null       // hypertile-ctl current --json
  property var layouts: []         // hypertile-ctl list --json .layouts
  property var workspaces: []      // hypertile-ctl workspaces --json .workspaces
  property var windows: []         // hypertile-ctl windows --json .windows
  property string defaultLayout: ""
  property bool displaysMode: false
  property bool contentMode: false      // the rail's Scenes tab: zones are selected, not browsed
  property var contentCatalog: null     // hypertile-ctl scene catalog --json
  property bool catalogFailed: false    // last catalog attempt failed; browsing can proceed
  onContentCatalogChanged: Qt.callLater(root.runBrowse)
  onCatalogFailedChanged: if (catalogFailed) Qt.callLater(root.runBrowse)
  property int catalogFailures: 0
  property string catalogError: ""
  property bool namingScene: false
  property var pendingSwitch: null      // a layout/content replacement awaiting confirmation
  property bool switchConfirmed: false
  readonly property bool managedContent: {
    if (!contentCatalog) return false
    return Content.managed(contentCatalog.current)
  }
  property int viewIndex: 0
  property string errorText: ""
  onErrorTextChanged: {
    if (errorText !== "") { statusText = ""; errorTimer.restart() }
    else errorTimer.stop()
  }
  property string statusText: ""
  readonly property bool barSettingsOpen: settingsPanel.visible
  readonly property bool transferDialogOpen: importDialog.visible || exportDialog.visible
  property bool statusSticky: false   // a status that stays until replaced
  onStatusTextChanged: statusSticky = false

  // ---- editing state
  property bool editing: false
  property var draft: null
  property string draftName: ""
  property bool draftIsNew: false
  property bool dirty: false
  property var undoStack: []
  property string selected: ""
  property bool numbering: false
  property var numberingFill: []
  property bool naming: false
  property bool confirmingDiscard: false
  property bool previewPending: false
  property bool leaveAfterPreview: false
  property bool busy: false
  property bool pickerOpen: false
  property bool confirmingDelete: false
  property bool renaming: false
  property bool choosingNew: false
  property bool showingMore: false    // the viewed layout's ⋯ menu in the rail
  property bool peeking: false
  property bool nudging: false        // a run of Shift+arrow presses shares one undo entry
  property string pendingView: ""     // layout to view once the list is re-read

  // ---- preferences (persisted in ~/.local/state/hypertile/overlay.json)
  property bool dockLeft: false
  property bool showKeys: false
  property bool rulesSectionOpen: false
  property bool applySectionOpen: false       // Layouts: APPLY TO
  property bool zoneMoreOpen: false           // Edit: the zone's MORE options
  property bool appearanceSectionOpen: false  // Edit: gutters, border, corners
  property bool behaviourSectionOpen: false   // Edit: empty zones, a lone window
  property bool coachDismissed: false         // the first-run card on the Layouts tab

  // ---- drag state (one MouseArea does all hit-testing, so nothing is
  // destroyed under the pointer while the model changes)
  property var hoverDivider: null
  property var dragDivider: null
  property string hoverZone: ""

  readonly property var viewed: (layouts.length > 0 && viewIndex >= 0 && viewIndex < layouts.length) ? layouts[viewIndex] : null
  readonly property bool viewedIsBuiltin: viewed !== null && viewed.builtin === true
  readonly property var activeSpec: editing ? draft : (viewed ? viewed.spec : null)
  // The area this layout gets: the layout's own outer gap wins over the global.
  readonly property var area: Geometry.areaFor(current, activeSpec)
  readonly property var zones: (activeSpec && area) ? Geometry.zones(activeSpec, area, numbering ? numberingFill : undefined) : []
  // Zones by name, plus a list model of names that is updated in place, so
  // the zone items persist across edits and can animate to their new boxes.
  readonly property var zoneMap: {
    var m = ({})
    for (var i = 0; i < zones.length; i++) m[zones[i].name] = zones[i]
    return m
  }
  // Whether a zone's card has room for its own buttons; the rail offers
  // them only for zones too small to carry them.
  readonly property int zoneInset: Style.space(6)
  // Where the rail sits on the stage, for the zone cards to step around;
  // null while it is hidden or faded for a peek.
  readonly property var railRect: (rail.visible && !root.peeking) ? Qt.rect(rail.x, rail.y, rail.width, rail.height) : null
  function zoneRoomy(z) {
    return !!z && z.w - zoneInset * 2 > uiFont * 12 && z.h - zoneInset * 2 > uiFont * 6
  }
  readonly property var noZone: ({ name: "", x: 0, y: 0, w: 1, h: 1, fit: { x: 0, y: 0, w: 1, h: 1 }, fitted: false, numbers: [], stack: "v", spacer: false, neverSplit: false, pctW: 0, pctH: 0 })
  onZonesChanged: syncZoneModel()

  function syncZoneModel() {
    var want = {}
    for (var i = 0; i < zones.length; i++) want[zones[i].name] = true
    for (var j = zoneModel.count - 1; j >= 0; j--) if (!want[zoneModel.get(j).name]) zoneModel.remove(j)
    var have = {}
    for (var k = 0; k < zoneModel.count; k++) have[zoneModel.get(k).name] = true
    for (var z = 0; z < zones.length; z++) if (!have[zones[z].name]) zoneModel.append({ name: zones[z].name })
  }

  ListModel { id: zoneModel }

  readonly property var dividers: (editing && activeSpec && area) ? Editor.dividers(activeSpec, area) : []
  // "In use" means the layout the workspace is persisted on, not whatever
  // browsing has it showing at the moment.
  readonly property bool viewedIsActive: viewed !== null && committedLayout !== "" && layoutTarget(viewed) === committedLayout
  function workspaceSelector(w) {
    if (!w) return ""
    var name = String(w.name || "")
    var sel = String(w.selector || "")
    if (w.special || name === "special" || name.indexOf("special:") === 0
        || sel === "special" || sel.indexOf("special:") === 0 || sel.indexOf("name:special:") === 0) return ""
    if (sel !== "") return sel
    if (Number(w.id) > 0) return String(w.id)
    return name !== "" ? "name:" + name : ""
  }
  function workspaceLabel(w) {
    if (!w) return ""
    if (Number(w.id) > 0) return String(w.id)
    return String(w.name || w.selector || "").replace(/^name:/, "")
  }
  readonly property string workspaceId: (current && current.workspace) ? workspaceSelector(current.workspace) : ""
  readonly property var selectedZone: {
    if ((!editing && !contentMode) || selected === "") return null
    for (var i = 0; i < zones.length; i++) if (zones[i].name === selected) return zones[i]
    return null
  }
  readonly property var selectedRules: (editing && draft && selected !== "") ? Editor.rulesFor(draft, selected) : []
  readonly property var windowClasses: {
    var seen = {}, out = []
    for (var i = 0; i < windows.length; i++) {
      var c = windows[i].class
      if (c && !seen[c]) { seen[c] = true; out.push(c) }
    }
    out.sort()
    return out
  }
  readonly property var contentWindowClasses: {
    var seen = {}, out = []
    for (var i = 0; i < windows.length; i++) {
      var w = windows[i]
      if (String(w.workspace) === workspaceId && w.class && !seen[w.class]) {
        seen[w.class] = true; out.push(w.class)
      }
    }
    return out.sort()
  }
  readonly property var monitors: {
    var seen = {}, out = []
    for (var i = 0; i < workspaces.length; i++) {
      var m = workspaces[i].monitor
      if (m && !seen[m]) { seen[m] = true; out.push(m) }
    }
    return out
  }

  property color surfaceColor: Qt.rgba(Commons.Color.menu.background.r, Commons.Color.menu.background.g, Commons.Color.menu.background.b, 1)
  property color foreground: Readability.textColor(Commons.Color.menu.text, surfaceColor, 1)
  readonly property color mutedForeground: Readability.textColor(foreground, surfaceColor, 0.72)
  property color accent: Commons.Color.accent
  property color scrim: Commons.Color.menu.scrim
  property string fontFamily: Style.font.menuFamily

  // Type scale for the chrome. The shell's tokens are bar-sized, so on a
  // large display everything grows with the screen height instead.
  readonly property int uiFont: Math.max(Style.font.subtitle, Math.round(window.height * 0.010))
  readonly property int uiFontSmall: Math.max(Style.font.body, Math.round(uiFont * 0.82))
  readonly property int uiCaption: Math.max(Style.font.caption, Math.round(uiFont * 0.66))
  readonly property int uiTitle: Math.round(uiFont * 1.4)
  readonly property int uiPad: Math.max(Style.spacing.panelPadding, Math.round(uiFont * 0.75))
  readonly property int railWidth: uiFont * 20

  // Rounding. The shell's token mirrors Hyprland's decoration:rounding,
  // which is often 0; the overlay rounds regardless, and follows the theme
  // when it rounds more.
  readonly property int radiusCard: Math.max(Style.cornerRadius, Style.space(12))
  readonly property int radiusControl: Math.max(Style.cornerRadius, Style.space(7))

  function focusKeys() { keys.forceActiveFocus() }

  // Settings: the gear, or the bar widget's right-click (which lands on
  // the bar position).
  function showSettings() { settingsPanel.openAt("") }
  function showBarSettings() { settingsPanel.openAt("bar") }

  // ------------------------------------------------------------- scenes
  //
  // The Scenes tab: what each zone of the workspace's layout holds (local
  // windows, a remote desktop, one app, or nothing) and the saved scenes.
  // Assignments and scenes are the scene service's; the overlay asks
  // through hypertile-ctl scene and shows the catalog it re-reads while open.

  function contentFor(zone) { return Content.source(contentCatalog, workspaceId, zone, viewedIsActive) }
  function contentLabel(zone) { return Content.label(contentFor(zone)) }
  function contentChip(zone) { return Content.chip(contentFor(zone)) }

  // Icons and names for what a zone holds, from the desktop entries the
  // catalog lists. The shell's icon provider resolves theme names; a window
  // class is matched to an installed app, then to a desktop entry heuristically.
  readonly property string genericIcon: Quickshell.iconPath("application-x-executable", true)
  function resolveIcon(icon) {
    var v = String(icon || "")
    if (v === "") return genericIcon
    if (v.charAt(0) === "/") return "file://" + v
    var themed = Quickshell.iconPath(v, true)
    return themed !== "" ? themed : genericIcon
  }
  function catalogApp(desktopId, apps) {
    apps = apps || (contentCatalog && contentCatalog.apps) || []
    for (var i = 0; i < apps.length; i++) if (apps[i].desktop_id === desktopId) return apps[i]
    return null
  }
  function catalogAppForClass(cls, apps) {
    var want = String(cls || "").toLowerCase()
    if (want === "") return null
    apps = apps || (contentCatalog && contentCatalog.apps) || []
    for (var i = 0; i < apps.length; i++) if (String(apps[i].app_class || "").toLowerCase() === want) return apps[i]
    return null
  }
  function iconForApp(desktopId, apps) {
    var app = catalogApp(desktopId, apps)
    return resolveIcon(app ? app.icon : "")
  }
  function iconForClass(cls, apps) {
    var app = catalogAppForClass(cls, apps)
    if (app) return resolveIcon(app.icon)
    var entry = null
    try { entry = DesktopEntries.heuristicLookup(String(cls || "")) } catch (e) { entry = null }
    return resolveIcon(entry ? entry.icon : "")
  }
  function iconFor(source) {
    if (!source) return ""
    if (source.type === "app") return iconForApp(source.desktop_id)
    if (source.type === "local" && source.app_class) return iconForClass(source.app_class)
    return ""
  }
  function nameForClass(cls, apps) {
    var app = catalogAppForClass(cls, apps)
    if (app) return Content.displayName(app.name)
    var entry = null
    try { entry = DesktopEntries.heuristicLookup(String(cls || "")) } catch (e) { entry = null }
    return entry && entry.name ? entry.name : String(cls || "")
  }
  // Zones by where they sit ("Top left"), falling back to the layout's name
  // where positions would collide.
  readonly property var zoneLabels: Content.positionLabels(zones, area)
  function zoneLabel(name) { return zoneLabels[name] || name }
  // The picker row under the pointer, previewed in the selected zone's card.
  property var hoverMatch: null
  function ghost(match) { hoverMatch = match }
  function unghost(key) { if (hoverMatch && hoverMatch.key === key) hoverMatch = null }
  // The zone carrying a fill number, for the digit keys.
  function selectContentNumber(n) {
    for (var i = 0; i < zones.length; i++) if (zones[i].numbers.indexOf(n) !== -1) { selected = zones[i].name; return }
  }
  function contentName(source) {
    if (source && source.type === "local" && source.app_class) return nameForClass(source.app_class)
    return Content.label(source)
  }
  function layoutSpec(name) {
    for (var i = 0; i < layouts.length; i++) if (layouts[i].name === name) return layouts[i].spec
    return null
  }
  function focusSearch() { rail.focusSearch() }
  function nextContentZone() {
    var names = activeSpec ? Editor.leafNames(activeSpec) : []
    if (names.length) selected = names[(names.indexOf(selected) + 1) % names.length]
  }

  function showContent(on) {
    if (editing) return
    displaysMode = false
    contentMode = on
    namingScene = false
    hoverMatch = null
    pendingSwitch = null
    confirmingDelete = false
    choosingNew = false
    showingMore = false
    errorText = ""
    browseTimer.stop()
    revertBrowse()
    selectActive()
    selected = ""
    pollCatalog()
  }

  function showDisplays() {
    if (editing) return
    browseTimer.stop()
    revertBrowse()
    displaysMode = true
    contentMode = false
    peeking = false
    displaysPane.refresh()
  }

  function setDisplayConfirmationScreen(screen) {
    var name = String(screen.name || "")
    var remap = root.displayScreenName !== "" && root.displayScreenName !== name
    root.displayScreenName = name
    // Qt can silently move QWindow.screen when its wl_output disappears,
    // while the layer surface still belongs to the retired output. Assigning
    // that same screen again does not recreate it. Unmap explicitly before
    // retargeting, preserving the editor while releasing its input grab.
    if (remap && root.opened) {
      root.relocatingDisplay = true
      window.screen = screen
      Qt.callLater(function() {
        root.relocatingDisplay = false
        if (root.opened && !root.dismissing) Qt.callLater(root.focusKeys)
      })
    } else window.screen = screen
  }

  // Keep recovery controls on an output that will remain in the arrangement
  // and is awake: `avoid` names a connector about to sleep. Re-evaluate as Qt
  // adds/removes screens during the compositor transaction.
  function placeDisplayConfirmation(document, avoid) {
    var screens = Quickshell.screens
    if (!screens.length) return
    var desired = document || ((displaysPane.pending || displaysPane.busy) ? displaysPane.draft : null)
    var catalog = displaysPane.catalog
    function awake(screen) {
      if (avoid && screen.name === avoid) return false
      var live = catalog && (catalog.displays || []).find(function(d) { return d.connected && d.connector === screen.name })
      return !live || live.awake !== false
    }
    function usable(screen) {
      if (!awake(screen)) return false
      if (!desired) return true
      return desired.displays.some(function(d) { return d.connector === screen.name && d.enabled && !d.mirror_of && d.connected !== false })
    }
    if (window.screen && screens.indexOf(window.screen) !== -1 && usable(window.screen)) {
      root.setDisplayConfirmationScreen(window.screen)
      return
    }
    for (var i = 0; i < screens.length; ++i) {
      if (usable(screens[i])) { root.setDisplayConfirmationScreen(screens[i]); return }
    }
    if (!window.screen || screens.indexOf(window.screen) === -1) root.setDisplayConfirmationScreen(screens[0])
  }

  Connections {
    target: Quickshell
    function onScreensChanged() { Qt.callLater(function() { root.placeDisplayConfirmation() }) }
  }

  function pollCatalog() {
    if (!root.opened || root.dismissing || catalogProc.running || root.catalogFailures >= 3) return
    catalogProc.running = true
    catalogTimeout.restart()
  }

  function retryCatalog() {
    root.catalogFailures = 0
    pollCatalog()
  }

  function finishCatalog(text, stderr, code, status) {
    catalogTimeout.stop()
    if (!root.opened || root.dismissing) return
    var doc = null
    if (code === 0 && status === 0) {
      try { doc = JSON.parse(String(text || "")) } catch (e) {}
    }
    if (!doc || typeof doc !== "object" || Array.isArray(doc) || !Array.isArray(doc.scenes) || !Array.isArray(doc.apps)) {
      root.catalogFailures = (code === 126 || code === 127) ? 3 : root.catalogFailures + 1
      root.catalogFailed = true
      root.catalogError = (code === 0 && status === 0)
        ? "The scene service returned an unreadable workspace catalog."
        : ctlErrorMessage(stderr, code, status, "catalog")
      return
    }
    root.catalogFailures = 0
    root.catalogFailed = false
    root.catalogError = ""
    var old = root.contentCatalog ? root.contentCatalog.current : null
    root.contentCatalog = doc
    if (!root.busy) root.finishSceneFeedback(doc.current)
    if (old && doc.current && (old.phase !== doc.current.phase || JSON.stringify(old.document) !== JSON.stringify(doc.current.document))) {
      // A leased preview is not a persisted layout change.
      root.sceneCommitOnRefresh = root.liveLayout === root.committedLayout
      if (!currentProc.running) currentProc.running = true
    }
  }

  function sceneAction(action, name, workspace, confirmed) {
    if (root.busy) return
    var target = workspace ? String(workspace) : root.workspaceId
    var currentScene = root.contentCatalog ? root.contentCatalog.current : null
    if (action === "apply" && confirmed !== true && target === root.workspaceId && Content.sceneModified(currentScene)) {
      root.pendingSwitch = {sceneName: name, workspace: target, previousName: currentScene.document.name}
      root.namingScene = false
      root.selected = ""
      root.focusKeys()
      return
    }
    var args = ["scene", action]
    if (name) args.push(name)
    args.push("--workspace", workspace ? String(workspace) : workspaceId, "--json")
    var status = action === "apply" ? "Using " + name + "…"
      : action === "restore" ? "Restoring the previous arrangement…"
      : action === "save" ? "Saving " + name + "…"
      : action === "remove" ? "Deleting " + name + "…"
      : action === "retry" ? "Checking the pending content…"
      : action === "dismiss" ? "Dismissing the scene…"
      : "Updating the scene…"
    var done = action === "save" ? "Saved " + name : action === "remove" ? "Deleted " + name
      : action === "dismiss" ? "Scene dismissed; layout kept"
      : action === "apply" ? "Using " + name
      : action === "restore" ? "Previous arrangement restored"
      : action === "retry" ? "Content checked" : ""
    if (runCtl(args, status, done)) {
      if (["apply", "restore", "retry"].indexOf(action) !== -1) root.sceneFeedback = {done: done, operation: "", zone: ""}
      browseTimer.stop()
      commitOnRefresh = true
    }
  }

  function startSceneSave() {
    if (!contentMode || busy || !viewedIsActive) return
    namingScene = true
    errorText = ""
    var scene = contentCatalog ? contentCatalog.current : null
    rail.focusName((scene && scene.document && scene.document.name && scene.phase !== "restored") ? scene.document.name : "")
  }

  function confirmSceneName() { saveScene(rail.nameText) }

  function saveScene(name) {
    name = String(name || "").trim()
    if (!Editor.validName(name)) { errorText = "Scene name: letters, digits, _ and - only"; return }
    errorText = ""
    namingScene = false
    focusKeys()
    sceneAction("save", name)
  }

  function deleteScene(name) { sceneAction("remove", name) }

  function assignContent(type, app) {
    if (!selected || !viewedIsActive) { errorText = "Select a zone in the current layout"; return }
    var where = zoneLabel(selected)
    var name = app ? nameForClass(app, contentCatalog ? contentCatalog.apps : []) : ""
    var status = type === "empty" ? "Emptying " + where + "…" : app ? "Putting " + name + " in " + where + "…" : "Opening " + where + " to any window…"
    var done = type === "empty" ? where + " stays empty" : app ? "Put " + name + " in " + where : where + " takes any window"
    var args = ["scene", "content", "--workspace", workspaceId, "--zone", selected, "--type", type, "--json"]
    if (app) args.push("--app-class", app)
    if (runCtl(args, status, "Content update requested"))
      root.sceneFeedback = {done: done, operation: "", zone: selected}
  }

  function assignApp(app) {
    if (!selected || !viewedIsActive) { errorText = "Select a zone in the current layout"; return }
    var args = ["scene", "content", "--workspace", workspaceId, "--zone", selected, "--type", "app",
      "--desktop-id", app.desktop_id, "--app-class", app.app_class, "--json"]
    if (app.app_title) args.push("--app-title", app.app_title)
    if (runCtl(args, "Opening " + app.name + " in " + zoneLabel(selected) + "…", "App placement requested"))
      root.sceneFeedback = {done: "Put " + app.name + " in " + zoneLabel(selected), operation: "", zone: selected}
  }

  function pressContentCanvas(name, button) {
    if (button !== Qt.LeftButton) return
    if (name !== "") { root.selected = name; return }
    if (root.selected !== "") root.selected = ""
    else root.dismiss()
  }

  function selectContentNeighbor(dir) {
    if (!root.activeSpec) return
    var names = Editor.leafNames(root.activeSpec)
    if (names.length === 0) return
    if (root.selected === "") { root.selected = names[0]; return }
    var next = Editor.neighbor(root.activeSpec, root.area, root.selected, dir)
    if (next !== "") root.selected = next
  }

  // ------------------------------------------------------------ preferences

  FileView {
    id: prefsFile
    path: root.stateDir + "/overlay.json"
    watchChanges: false
    printErrors: false
    atomicWrites: true
    onLoaded: root.readPrefs(text())
  }

  function readPrefs(text) {
    var doc = null
    try { doc = JSON.parse(String(text || "")) } catch (e) { doc = null }
    if (!doc) return
    for (var i = 0; i < root.prefKeys.length; i++) {
      var key = root.prefKeys[i]
      if (doc[key] !== undefined) root[key] = doc[key] === true
    }
  }

  readonly property var prefKeys: ["dockLeft", "showKeys", "rulesSectionOpen", "applySectionOpen", "zoneMoreOpen",
    "appearanceSectionOpen", "behaviourSectionOpen", "coachDismissed"]
  function savePrefs() {
    var doc = {}
    for (var i = 0; i < root.prefKeys.length; i++) doc[root.prefKeys[i]] = root[root.prefKeys[i]]
    prefsFile.setText(JSON.stringify(doc))
  }

  function setPref(key, value) {
    root[key] = value
    savePrefs()
  }

  // ------------------------------------------------------------- lifecycle

  function open(payloadJson) {
    var payload = ({})
    try { payload = JSON.parse(payloadJson || "{}") || ({}) } catch (e) {}
    if (payload.settings === "bar" && root.opened) { root.showBarSettings(); return }
    if (payload.mode === "move" && payload.request) {
      root.moveMode = true
      root.dismissing = false
      tilePicker.open(payload.request)
      return
    }
    root.moveMode = false
    root.dismissing = false
    root.placeDisplayConfirmation()
    root.opened = true
    root.errorText = ""
    root.statusText = ""
    root.committedLayout = ""
    root.liveLayout = ""
    root.browseTarget = ""
    root.browseLaunched = ""
    root.commitOnRefresh = false
    root.sceneCommitOnRefresh = false
    root.dismissAfterApply = false
    root.choosingNew = false
    root.showingMore = false
    root.peeking = false
    prefsFile.reload()
    refresh()
    Qt.callLater(function() { keys.forceActiveFocus() })
    if (payload.settings === "bar") Qt.callLater(root.showBarSettings)
  }

  function close() {
    if (root.moveMode) {
      tilePicker.close()
      root.moveMode = false
      root.dismissing = true
      return
    }
    root.dismissing = true
    root.pendingSwitch = null
    root.sceneFeedback = null
    revertBrowse()
    revertEditDetached()
    root.opened = false
    root.editing = false
    root.numbering = false
    root.naming = false
    root.pickerOpen = false
    root.choosingNew = false
    root.confirmingDiscard = false
    root.peeking = false
  }

  function dismiss() {
    if (root.transferDialogOpen || importProc.running) return
    if (displaysPane.wallpaperEditor.dirty || displaysPane.wallpaperEditor.busy) {
      root.displaysMode = true
      displaysPane.wallpaperMode = true
      displaysPane.requestClose()
      return
    }
    if (root.displaysMode && (displaysPane.pending || displaysPane.dirty)) { displaysPane.requestClose(); return }
    // Unsaved edits get the prompt Esc gives, so a click outside or a close
    // request cannot leave the workspace on a preview nobody saved.
    if (root.editing && root.dirty && !root.managedContent && !root.dismissing) {
      root.numbering = false
      root.naming = false
      root.pickerOpen = false
      root.confirmingDiscard = true
      return
    }
    root.dismissing = true
    root.pendingSwitch = null
    root.sceneFeedback = null
    revertBrowse()
    if (root.shell && typeof root.shell.hide === "function")
      root.shell.hide((root.manifest && root.manifest.id) || "jmartin.hypertile")
    else close()
  }

  // --------------------------------------------------------------- data

  function refresh() {
    if (root.service && !root.service.ready) {
      root.statusText = root.service.statusText
      return
    }
    if (root.service) root.statusText = ""
    currentProc.running = true
    workspacesProc.running = true
    windowsProc.running = true
    defaultProc.running = true
    retryCatalog()
  }

  function parseJson(text, what) {
    try { return JSON.parse(String(text || "")) }
    catch (e) { root.errorText = "Could not parse " + what + ": " + e; return null }
  }

  function layoutTarget(entry) {
    return entry ? (entry.builtin ? entry.name : "lua:" + entry.name) : ""
  }

  function commitAppliedLayout(name) {
    root.committedLayout = name.indexOf("lua:") === 0 || ["dwindle", "scrolling", "master"].indexOf(name) !== -1 ? name : "lua:" + name
    root.liveLayout = root.committedLayout
  }

  function selectActive() {
    if (!root.current || !root.current.workspace) return
    var want = root.current.workspace.layout
    for (var i = 0; i < root.layouts.length; i++)
      if (layoutTarget(root.layouts[i]) === want) { root.viewIndex = i; return }
    if (root.viewIndex >= root.layouts.length) root.viewIndex = 0
  }

  function step(delta) {
    if (root.editing || root.layouts.length === 0) return
    viewAt((root.viewIndex + delta + root.layouts.length) % root.layouts.length)
  }

  function cycleFromShortcut(workspace, delta) {
    if (root.moveMode || root.displaysMode) return "handled"
    if (!root.opened || root.dismissing || root.editing || root.contentMode
        || String(workspace) !== root.workspaceId) return "unhandled"
    // Consume the shortcut during dialogs or an action as well: falling
    // through would change the real layout behind the overlay's selection.
    if (!root.busy && !root.transferDialogOpen && !root.barSettingsOpen && !root.naming && !root.renaming && !root.pendingSwitch
        && !root.choosingNew && !root.confirmingDelete) root.step(delta < 0 ? -1 : 1)
    return "handled"
  }

  // Browse to the layout at `index` in the list (arrows, or a click in the
  // rail's layout list).
  function viewAt(index) {
    if (root.editing || index < 0 || index >= root.layouts.length) return
    root.viewIndex = index
    root.statusText = ""
    root.confirmingDelete = false
    root.choosingNew = false
    root.showingMore = false
    browseTimer.restart()
  }

  // ------------------------------------------------------------ browsing
  //
  // The workspace follows the viewed layout while browsing, so the real
  // windows move under the overlay. Each switch is a compositor-only apply
  // (nothing persisted) debounced behind the keys, so holding an arrow
  // across five layouts switches once, to the one landed on. Enter
  // persists and closes; closing any other way puts the committed layout back.
  property string committedLayout: ""   // what the workspace's rule file says
  property string liveLayout: ""        // what the compositor is showing
  property string browseTarget: ""      // what browsing wants it to show
  property string browseLaunched: ""    // what the running switch is going to
  property string browseToken: ""       // controller lease for a workspace with assigned content
  property bool commitOnRefresh: false
  property bool sceneCommitOnRefresh: false
  property bool dismissAfterApply: false

  function browseTo(layout) {
    if (layout === "" || root.workspaceId === "") return
    if (root.contentMode || root.displaysMode) return
    // The layout list may arrive before the scene catalog. Remember the
    // latest selection while waiting to learn whether it needs a lease.
    root.browseTarget = layout
    runBrowse()
  }

  // A compositor-only switch of this workspace; nothing is persisted.
  function browseArgs(layout) {
    if (root.managedContent || root.browseToken !== "") {
      if (root.browseToken === "") root.browseToken = Editor.newId()
      return [root.ctl, "scene", "browse", layout, "--workspace", root.workspaceId, "--browse-token", root.browseToken, "--json"]
    }
    return [root.ctl, "apply", layout, "--workspace", root.workspaceId, "--no-persist", "--quiet"]
  }

  function runBrowse() {
    if (!root.opened || root.dismissing || root.editing || root.contentMode || root.displaysMode) return
    if (root.contentCatalog === null && !root.catalogFailed) return
    if (browseProc.running || root.browseTarget === "" || root.browseTarget === root.browseLaunched) return
    root.browseLaunched = root.browseTarget
    root.liveLayout = root.browseTarget
    browseProc.command = browseArgs(root.browseTarget)
    browseProc.running = true
  }

  // Runs while the overlay is being torn down (the shell unloads it on
  // hide), so the switch is detached rather than a child that would be
  // killed with the overlay.
  // The shell hides and unloads this item without asking, so an unsaved
  // edit preview is put back detached: a new draft by re-applying the
  // committed layout, an edited one by previewing its saved file again. The
  // short delay lets a preview still in flight land first.
  function revertEditDetached() {
    if (!root.editing || !root.dirty || root.managedContent || root.workspaceId === "") return
    previewTimer.stop()
    if (root.draftIsNew || !root.viewed || !root.viewed.spec) {
      var back = root.committedLayout !== "" ? root.committedLayout : layoutTarget(root.viewed)
      if (back === "") return
      Quickshell.execDetached(["sh", "-c", 'sleep 0.3; exec "$1" apply "$2" --workspace "$3" --no-persist --quiet', "sh", root.ctl, back, root.workspaceId])
      return
    }
    Quickshell.execDetached(["sh", "-c", 'sleep 0.3; "$1" dump "$2" | "$1" preview - --workspace "$3"', "sh", root.ctl, root.viewed.name, root.workspaceId])
  }

  function revertBrowse() {
    browseTimer.stop()
    // Cancel a selection still waiting for the catalog, even if no preview
    // has moved the workspace yet.
    root.browseTarget = root.committedLayout
    if (root.browseToken !== "") {
      var token = root.browseToken
      root.browseToken = ""
      root.liveLayout = root.committedLayout
      root.browseTarget = root.committedLayout
      root.browseLaunched = root.committedLayout
      Quickshell.execDetached([root.ctl, "scene", "browse-end", "--workspace", root.workspaceId, "--browse-token", token, "--json"])
      return
    }
    if (root.committedLayout === "" || root.liveLayout === "" || root.liveLayout === root.committedLayout || root.workspaceId === "") return
    root.liveLayout = root.committedLayout
    root.browseTarget = root.committedLayout
    root.browseLaunched = root.committedLayout
    Quickshell.execDetached(browseArgs(root.committedLayout))
  }

  Timer {
    id: browseTimer
    interval: 200
    onTriggered: if (!root.editing && root.viewed) root.browseTo(root.layoutTarget(root.viewed))
  }

  // Process completion owns feedback so successful stderr is never an error,
  // and every action receives its result after that feedback is set.
  component CtlProcess: Process {
    id: process
    property bool clearsError: true
    signal finished(int code, int status)
    stderr: StdioCollector { id: processErrors; waitForEnd: true }
    onExited: function(code, status) {
      root.reportCtlResult(processErrors.text, code, status, command[1], clearsError)
      finished(code, status)
    }
  }

  function ctlErrorMessage(text, code, status, action) {
    if (code === 126 || code === 127) return root.missingCtlText
    var t = String(text || "").trim().replace(/^hypertile-ctl: /, "")
    if (/Wait for the scene to finish/i.test(t)) return "The scene is still getting ready. Try again shortly."
    var message = action === "current" ? "Could not read the workspace. Check that Hyprland is running."
      : action === "catalog" ? "The scene service is unavailable."
      : "Could not complete the action."
    return message + (t !== "" ? "\nDetails: " + t : "")
  }

  function reportCtlResult(text, code, status, action, clearsError) {
    if (code !== 0 || status !== 0) root.errorText = ctlErrorMessage(text, code, status, action)
    else if (clearsError) root.errorText = ""
  }

  CtlProcess {
    id: browseProc
    onFinished: Qt.callLater(root.runBrowse)
  }

  readonly property bool viewedIsDefault: viewed !== null && defaultLayout === layoutTarget(viewed)
  readonly property bool viewedInCycle: viewed !== null && !(viewed.spec && viewed.spec.in_cycle === false)
  // Window corner radius this layout gives its tiled windows; the zone
  // cards use the same radius so the picture matches the workspace.
  readonly property int effectiveRounding: (activeSpec && activeSpec.rounding !== undefined) ? activeSpec.rounding : (current ? (current.rounding || 0) : 0)

  function chooseImport() {
    if (root.busy || root.editing || root.transferDialogOpen) return
    root.confirmingDelete = false
    root.choosingNew = false
    root.showingMore = false
    importDialog.open()
  }

  function chooseExport() {
    if (root.busy || root.editing || root.transferDialogOpen || !root.viewed || root.viewed.builtin) return
    root.confirmingDelete = false
    root.choosingNew = false
    root.showingMore = false
    exportDialog.layoutName = root.viewed.name
    exportDialog.selectedFile = "file://" + root.home.split("/").map(encodeURIComponent).join("/") + "/" + root.viewed.name + ".json"
    exportDialog.open()
  }

  function importLayout(path) {
    if (root.busy || root.editing || !path) return false
    root.busy = true
    root.errorText = ""
    root.statusText = "Importing layout…"
    importProc.command = [root.ctl, "import", path, "--json"]
    importProc.running = true
    return true
  }

  function finishImport(text, code, status) {
    root.busy = false
    root.statusText = ""
    // The CLI reports the saved name before reloading. A failed reload must
    // still reveal the imported file, rather than encourage a duplicate retry.
    var result = null
    try { result = JSON.parse(text) } catch (e) {}
    if (result && result.name) {
      root.pendingView = result.name
      root.refresh()
      if (code === 0 && status === 0) root.statusText = "Imported " + result.name
      else root.errorText = "Imported " + result.name + ", but could not reload Hyprland.\n" + root.errorText
    }
    root.focusKeys()
  }

  function exportLayout(name, path, overwrite) {
    if (root.busy || root.editing || !name || !path) return false
    var args = ["export", name, path]
    if (overwrite) args.push("--force")
    return runCtl(args, "Exporting " + name + "…", "Exported " + name + " to " + path)
  }

  // Keep the picker inside the layer surface so its keyboard grab cannot
  // leave a separate native dialog behind the fullscreen overlay.
  FileDialog {
    id: importDialog
    parentWindow: window.contentItem.Window.window
    options: FileDialog.DontUseNativeDialog
    popupType: Controls.Popup.Item
    title: "Import layout"
    nameFilters: ["Hypertile layouts (*.json)"]
    onAccepted: root.importLayout(decodeURIComponent(String(selectedFile).replace(/^file:\/\//, "")))
    onRejected: root.focusKeys()
  }

  FileDialog {
    id: exportDialog
    parentWindow: window.contentItem.Window.window
    options: FileDialog.DontUseNativeDialog
    popupType: Controls.Popup.Item
    property string layoutName: ""
    title: "Export layout"
    fileMode: FileDialog.SaveFile
    defaultSuffix: "json"
    nameFilters: ["Hypertile layouts (*.json)"]
    onAccepted: root.exportLayout(layoutName, decodeURIComponent(String(selectedFile).replace(/^file:\/\//, "")), true)
    onRejected: root.focusKeys()
  }

  CtlProcess {
    id: importProc
    stdout: StdioCollector { id: importOutput; waitForEnd: true }
    onFinished: function(code, status) { root.finishImport(importOutput.text, code, status) }
  }

  // Rename the viewed layout: its file, every workspace rule that points
  // at it, and the default follow the new name.
  function startRename() {
    if (!root.viewed || root.viewed.builtin || root.editing || root.busy) return
    if (root.browseToken !== "") revertBrowse()
    root.confirmingDelete = false
    root.choosingNew = false
    root.showingMore = false
    root.renaming = true
    root.errorText = ""
    rail.focusName(root.viewed.name)
  }

  // False when the name is refused; the error says why.
  function renameViewed(name) {
    if (!root.viewed || root.viewed.builtin || root.editing) return false
    name = String(name || "").trim()
    if (name === root.viewed.name) return true
    if (!Editor.validName(name)) { root.errorText = "Name: letters, digits, _ and - only"; return false }
    if (layoutNameTaken(name)) { root.errorText = "A layout called " + name + " already exists"; return false }
    root.errorText = ""
    root.pendingView = name
    return runCtl(["rename", root.viewed.name, name], "Renaming to " + name + "…", "Renamed to " + name)
  }

  function confirmRename() {
    if (!root.viewed || renameViewed(rail.nameText)) { root.renaming = false; focusKeys() }
  }

  // Delete the viewed layout's file. Workspaces whose rule points at it
  // fall back to the default; the default itself cannot be deleted.
  function deleteViewed() {
    if (!root.viewed || root.viewed.builtin || root.editing || root.viewedIsDefault) return
    root.confirmingDelete = false
    runCtl(["remove", root.viewed.name, "--force"], "Deleting " + root.viewed.name + "…", "Deleted " + root.viewed.name)
  }

  // Take the viewed layout out of (or put it back into) the SUPER+L cycle.
  // Saved straight to its file; the cycle reads the files, so no reload.
  function setInCycle(on) {
    if (!root.viewed || root.viewed.builtin || root.editing || root.busy) return
    var spec = Editor.clone(root.viewed.spec)
    if (on) delete spec.in_cycle
    else spec.in_cycle = false
    var doc = Editor.toDoc(root.viewed.name, spec)
    doc.stamp = Date.now()
    root.busy = true
    root.statusText = "Updating " + root.viewed.name + "…"
    cycleFile.setText(JSON.stringify(doc))
  }

  FileView {
    id: cycleFile
    path: root.runtimeDir + "/cycle.json"
    atomicWrites: true
    printErrors: false
    onSaved: { root.busy = false; root.runCtl(["save", path, "--no-reload"], "Updating…", "") }
    onSaveFailed: { root.busy = false; root.errorText = "Could not write " + path }
  }

  // One hypertile-ctl call at a time; false when one is already running.
  property var sceneFeedback: null
  function finishSceneFeedback(record) {
    var feedback = root.sceneFeedback
    if (!feedback || !record || !feedback.operation || record.operation !== feedback.operation) return
    var message = Content.actionFeedback(record, feedback.done, feedback.zone)
    root.statusText = message
    if (["ready", "restored", "partial", "needs-attention"].indexOf(record.phase) !== -1) root.sceneFeedback = null
  }
  function acceptSceneAction(text) {
    if (!root.sceneFeedback) return
    var record = null
    try { record = JSON.parse(text) } catch (e) {}
    root.statusText = "Scene update requested"
    if (!record || !record.operation) { root.sceneFeedback = null; return }
    root.sceneFeedback.operation = record.operation
    root.finishSceneFeedback(record)
  }
  property string ctlDone: ""
  function runCtl(args, status, done) {
    if (root.busy) return false
    root.busy = true
    root.pendingSwitch = null
    root.sceneFeedback = null
    root.errorText = ""
    root.statusText = status
    root.ctlDone = done === undefined ? "" : done
    ctlProc.command = [root.ctl].concat(args)
    ctlProc.running = true
    return true
  }

  // Enter: persist the viewed layout on this workspace and close. The
  // overlay's toast is the feedback while it is open (--quiet); the shell's
  // OSD is for switches made without it.
  function applyViewed(andClose) {
    if (!root.viewed) return
    if (root.managedContent && !root.viewedIsActive) { askSwitch([root.workspaceId], andClose === true); return }
    browseTimer.stop()
    if (!runCtl(["apply", layoutTarget(root.viewed), "--quiet"], "Using " + root.viewed.name + "…", "Now using " + root.viewed.name)) return
    root.commitOnRefresh = true
    root.dismissAfterApply = andClose === true
  }

  function applyTo(workspace, layoutName) {
    layoutName = layoutName || root.applyQueueLayout || layoutTarget(root.viewed)
    if (!layoutName) return
    workspace = String(workspace)
    var label = layoutName.replace(/^lua:/, "")
    if (contentWorkspace(workspace)) {
      if (!root.switchConfirmed) { askSwitch([workspace], false, layoutName); return }
      // The controller replaces the content along with the layout.
      if (runCtl(["scene", "layout", layoutName, "--workspace", workspace, "--json"], "Switching workspace " + workspace + " to " + label + "…", "Workspace " + workspace + " uses " + label)
          && workspace === root.workspaceId) root.commitOnRefresh = true
      return
    }
    runCtl(["apply", layoutName, "--workspace", workspace, "--quiet"], "Using " + label + " on workspace " + workspace + "…", "Workspace " + workspace + " uses " + label)
  }

  // Whether a workspace has content assigned to zones (a scene).
  function contentWorkspace(workspace) {
    if (String(workspace) === root.workspaceId && root.managedContent) return true
    if (!root.contentCatalog) return false
    if ((root.contentCatalog.active_workspaces || []).indexOf(workspace) !== -1) return true
    return false
  }

  // Using another layout on a workspace with assigned content replaces the
  // content (apps stay open), so it is asked about first.
  function askSwitch(workspaces, close, layoutName) {
    root.applyQueue = []
    root.confirmingDelete = false
    root.choosingNew = false
    root.showingMore = false
    root.pendingSwitch = { workspaces: workspaces.map(String), close: close === true,
      layoutName: layoutName || layoutTarget(root.viewed) }
  }

  function switchSummary() {
    var p = root.pendingSwitch
    if (!p) return ""
    if (p.sceneName) return "The changes to " + p.previousName + " are not saved. Using " + p.sceneName + " replaces this workspace's arrangement; apps stay open. Cancel and save the scene first to keep those changes."
    var managed = p.workspaces.filter(function(w) { return contentWorkspace(w) })
    var s = managed.length === 1 ? "Workspace " + managed[0] + " has content assigned to its zones. " : "Workspaces " + managed.join(", ") + " have content assigned to their zones. "
    s += "Every zone goes back to taking any window; apps stay open."
    return s + " Save the arrangement as a scene first to come back to it."
  }

  function confirmSwitch() {
    var p = root.pendingSwitch
    if (!p || root.busy) return
    if (p.sceneName) {
      root.pendingSwitch = null
      root.sceneAction("apply", p.sceneName, p.workspace, true)
      return
    }
    if (!p.layoutName) return
    root.pendingSwitch = null
    root.switchConfirmed = true
    root.applyQueueLayout = p.layoutName
    if (p.close) {
      browseTimer.stop()
      if (!runCtl(["scene", "layout", p.layoutName, "--workspace", root.workspaceId, "--json"], "Switching to " + p.layoutName.replace(/^lua:/, "") + "…", "Now using " + p.layoutName.replace(/^lua:/, ""))) { root.switchConfirmed = false; return }
      root.commitOnRefresh = true
      root.dismissAfterApply = true
      return
    }
    root.applyQueue = p.workspaces.slice(1)
    applyTo(p.workspaces[0])
  }

  // Every existing workspace on a monitor, one apply per workspace.
  property var applyQueue: []
  property string applyQueueLayout: ""
  function applyMonitor(monitor) {
    if (!root.viewed) return
    var ids = []
    for (var i = 0; i < root.workspaces.length; i++) {
      if (root.workspaces[i].monitor !== monitor) continue
      var sel = workspaceSelector(root.workspaces[i])
      if (sel !== "") ids.push(sel)
    }
    if (ids.length === 0) return
    if (!root.switchConfirmed) for (var j = 0; j < ids.length; j++) if (contentWorkspace(String(ids[j]))) { askSwitch(ids, false); return }
    root.applyQueue = ids.slice(1)
    applyTo(ids[0])
  }

  function setDefault() {
    if (!root.viewed) return
    runCtl(["default", layoutTarget(root.viewed)], "Making " + root.viewed.name + " the default…", root.viewed.name + " is the default")
  }

  function layoutNameTaken(name) {
    for (var i = 0; i < root.layouts.length; i++) if (root.layouts[i].name === name) return true
    return false
  }

  function uniqueLayoutName(base) {
    if (!layoutNameTaken(base)) return base
    for (var n = 2; n < 1000; n++) if (!layoutNameTaken(base + "-" + n)) return base + "-" + n
    return base + "-" + Date.now()
  }

  // ------------------------------------------------------------ editing

  // asNew: the draft is a new layout (named on save). blank: start from one
  // zone instead of a copy of the viewed layout.
  function startEdit(asNew, blank) {
    if (!root.current) return
    var fromBlank = blank === true || !root.viewed || !root.viewed.spec
    if (!asNew && fromBlank) return
    if (root.browseToken !== "") revertBrowse()
    root.draft = Editor.identify(fromBlank ? ({ name: "main", fill: ["main"] }) : root.viewed.spec, asNew === true)
    root.draftIsNew = asNew === true
    root.draftName = !root.draftIsNew ? root.viewed.name : (fromBlank ? uniqueLayoutName("new-layout") : uniqueLayoutName(root.viewed.name + "-copy"))
    root.undoStack = []
    root.dirty = false
    root.selected = fromBlank ? "main" : ""
    root.numbering = false
    root.naming = false
    root.pickerOpen = false
    root.confirmingDelete = false
    root.confirmingDiscard = false
    root.choosingNew = false
    root.showingMore = false
    root.nudging = false
    root.errorText = ""
    root.statusText = ""
    root.editing = true
    windowsProc.running = true
    // A new layout is a new name: preview it so this workspace shows it right away.
    if (root.draftIsNew) { root.dirty = true; schedulePreview() }
  }

  function pushUndo() {
    var next = root.undoStack.slice()
    next.push(JSON.stringify(root.draft))
    if (next.length > 100) next.shift()
    root.undoStack = next
  }

  function commit(spec) {
    root.draft = spec
    root.dirty = true
    root.confirmingDiscard = false
    schedulePreview()
  }

  // pushUndo + commit in one step for the property panels.
  function edit(spec) { root.nudging = false; pushUndo(); commit(spec) }

  function undo() {
    if (root.undoStack.length === 0) { root.statusText = "Nothing to undo"; return }
    var next = root.undoStack.slice()
    var last = next.pop()
    root.undoStack = next
    root.nudging = false
    root.draft = JSON.parse(last)
    root.dirty = true
    if (Editor.leafNames(root.draft).indexOf(root.selected) === -1) root.selected = ""
    schedulePreview()
  }

  function splitSelected(kind) {
    if (!root.editing || root.selected === "") { root.statusText = "Select a zone first"; return }
    edit(Editor.splitZone(root.draft, root.selected, kind))
  }

  function deleteZone(name) {
    if (!root.editing || name === "") return
    if (Editor.leafNames(root.draft).length <= 1) { root.statusText = "A layout needs at least one zone"; return }
    edit(Editor.deleteZone(root.draft, name))
    if (root.selected === name) root.selected = ""
  }

  function renameSelected(name) {
    if (!root.editing || root.selected === "") return false
    name = String(name || "").trim()
    if (name === root.selected) return true
    if (!Editor.validName(name)) { root.errorText = "Zone name: letters, digits, _ and - only"; return false }
    if (Editor.leafNames(root.draft).indexOf(name) !== -1) { root.errorText = "A zone called " + name + " already exists"; return false }
    root.errorText = ""
    var was = root.selected
    edit(Editor.renameZone(root.draft, was, name))
    root.selected = name
    return true
  }

  // Move the selection to the zone beside the selected one.
  function selectNeighbor(dir) {
    if (!root.editing || !root.draft) return
    var names = Editor.leafNames(root.draft)
    if (names.length === 0) return
    if (root.selected === "") { root.selected = names[0]; return }
    var next = Editor.neighbor(root.draft, root.area, root.selected, dir)
    if (next !== "") root.selected = next
  }

  // Shift+arrow: move the selected zone's edge by 1% of the area. A run of
  // presses is one undo step.
  function nudgeSelected(axis, delta) {
    if (!root.editing || root.selected === "") { root.statusText = "Select a zone first"; return }
    var next = Editor.nudge(root.draft, root.area, root.selected, axis, delta)
    if (next === root.draft) { root.statusText = "That edge is the screen's"; return }
    if (!root.nudging) { pushUndo(); root.nudging = true }
    commit(next)
  }

  // The size chip on a zone: select it and jump to the rail's width field.
  function editSize(name) {
    if (!root.editing) return
    root.selected = name
    root.pickerOpen = false
    rail.focusWidth()
  }

  // Exact size from the rail: `fraction` of the layout area on `axis`.
  function setSelectedExtent(axis, fraction) {
    if (!root.editing || root.selected === "") return
    var next = Editor.setZoneExtent(root.draft, root.area, root.selected, axis, fraction)
    if (next === root.draft) return
    edit(next)
  }

  function zoneProp(key, value) {
    if (!root.editing || root.selected === "") return
    var after = Editor.setZoneProp(root.draft, root.selected, key, value)
    if (after === root.draft) {
      if (key === "spacer") root.statusText = "At least one zone must take windows"
      return
    }
    edit(after)
  }

  // Windows, one window, or nothing (a spacer): one edit, one undo step.
  function zoneHolds(holds) {
    if (!root.editing || root.selected === "") return
    var leaf = Editor.findLeaf(root.draft, root.selected)
    if (!leaf || Editor.zoneHolds(leaf.node) === holds) return
    var after = Editor.setZoneHolds(root.draft, root.selected, holds)
    if (after === root.draft) {
      if (holds === "nothing") root.statusText = "At least one zone must take windows"
      return
    }
    edit(after)
  }

  function zoneCapacity(value) {
    if (!root.editing || root.selected === "") return
    edit(Editor.setCapacity(root.draft, root.selected, value))
  }

  function layoutProp(key, value) {
    if (!root.editing) return
    edit(Editor.setLayoutProp(root.draft, key, value))
  }

  function gap(which, value) {
    if (!root.editing) return
    edit(Editor.setGap(root.draft, which, value))
  }

  // Slider drags: the slider pushes one undo entry when the drag starts,
  // then every step updates the draft without another.
  function liveZoneProp(key, value) {
    if (!root.editing || root.selected === "") return
    commit(Editor.setZoneProp(root.draft, root.selected, key, value))
  }

  function liveGap(which, value) {
    if (!root.editing) return
    commit(Editor.setGap(root.draft, which, value))
  }

  function liveLayoutProp(key, value) {
    if (!root.editing) return
    commit(Editor.setLayoutProp(root.draft, key, value))
  }

  function togglePicker() {
    if (!root.pickerOpen) windowsProc.running = true
    root.pickerOpen = !root.pickerOpen
  }

  function addClassRule(cls) {
    if (!root.editing || root.selected === "") return
    root.pickerOpen = false
    edit(Editor.addRule(root.draft, { class: Editor.exactPattern(cls), slot: root.selected }))
  }

  function removeRule(index) {
    if (!root.editing) return
    edit(Editor.removeRule(root.draft, index))
  }

  function startNumbering() {
    if (!root.editing) return
    root.numbering = true
    root.numberingFill = []
    root.selected = ""
    root.pickerOpen = false
    root.statusText = ""
  }

  function numberZone(name) {
    if (Editor.fillableNames(root.draft).indexOf(name) === -1) { root.statusText = name + " is a spacer"; return }
    var leaf = Editor.findLeaf(root.draft, name)
    if (leaf && leaf.node.never_split === true && root.numberingFill.indexOf(name) !== -1) { root.statusText = name + " never splits: one window only"; return }
    var next = root.numberingFill.slice()
    next.push(name)
    root.numberingFill = next
  }

  // Zones that were not clicked follow the clicked ones in tree order, so
  // every zone keeps receiving windows; the toast says how many were added.
  function finishNumbering() {
    root.numbering = false
    if (root.numberingFill.length === 0) { root.statusText = "Numbering unchanged"; return }
    var clicked = root.numberingFill.slice()
    var fillable = Editor.fillableNames(root.draft)
    var added = 0
    for (var i = 0; i < fillable.length; i++) if (clicked.indexOf(fillable[i]) === -1) { clicked.push(fillable[i]); added++ }
    edit(Editor.setFill(root.draft, clicked))
    var n = root.numberingFill.length
    root.statusText = "Numbered " + n + (n === 1 ? " zone" : " zones") + (added > 0 ? "; " + added + " you did not click " + (added === 1 ? "follows" : "follow") + " as " + (n + 1) + (added > 1 ? "–" + (n + added) : "") : "")
  }

  function resizeDivider(d, px, py) {
    var pos = d.kind === "columns" ? px : py
    var ratio = (pos - d.start) / Math.max(1, d.span)
    root.draft = Editor.resizeSiblings(root.draft, d.path, d.index, ratio)
    root.dirty = true
    root.confirmingDiscard = false
    schedulePreview()
  }

  // ------------------------------------------------------------ preview

  // FileView skips a write whose text matches the file, and preview and
  // save wait for that write; a stamp keeps every document distinct (the
  // bridge ignores it).
  function docJson() {
    var doc = Editor.toDoc(root.draftName, root.draft)
    doc.stamp = Date.now()
    return JSON.stringify(doc)
  }

  function schedulePreview() { previewTimer.restart() }

  function doPreview() {
    if (!root.editing || !root.draft || root.workspaceId === "") return
    if (root.managedContent) return
    if (previewProc.running) { root.previewPending = true; return }
    editFile.setText(docJson())
  }

  Timer {
    id: previewTimer
    interval: 120
    onTriggered: root.doPreview()
  }

  FileView {
    id: editFile
    path: root.runtimeDir + "/edit.json"
    atomicWrites: true
    printErrors: false
    onSaved: previewProc.running = true
    onSaveFailed: root.errorText = "Could not write " + path
  }

  CtlProcess {
    id: previewProc
    command: [root.ctl, "preview", editFile.path, "--workspace", root.workspaceId]
    onFinished: function(code, status) {
      if (root.previewPending) {
        root.previewPending = false
        Qt.callLater(root.doPreview)
        return
      }
      if (root.leaveAfterPreview) {
        root.leaveAfterPreview = false
        root.leaveEdit("Changes discarded")
      }
    }
  }

  // --------------------------------------------------------------- save

  function requestSave() {
    if (!root.editing || root.busy) return
    if (root.numbering) finishNumbering()
    root.confirmingDiscard = false
    if (root.draftIsNew || root.naming) {
      root.naming = true
      rail.focusName(root.draftName)
      return
    }
    save()
  }

  function confirmName() { saveAs(rail.nameText) }

  // Save the draft under `name`; refused (with the error set) when the name
  // is invalid or belongs to another layout.
  function saveAs(name) {
    if (!root.editing || root.busy) return
    name = String(name || "").trim()
    if (!Editor.validName(name)) { root.errorText = "Name: letters, digits, _ and - only"; return }
    if ((root.draftIsNew || !root.viewed || name !== root.viewed.name) && layoutNameTaken(name)) { root.errorText = "A layout called " + name + " already exists"; return }
    root.errorText = ""
    root.draftName = name
    root.naming = false
    keys.forceActiveFocus()
    save()
  }

  function save() {
    root.busy = true
    root.statusText = "Saving " + root.draftName + "…"
    saveFile.setText(docJson())
  }

  FileView {
    id: saveFile
    path: root.runtimeDir + "/save.json"
    atomicWrites: true
    printErrors: false
    onSaved: saveProc.running = true
    onSaveFailed: { root.busy = false; root.errorText = "Could not write " + path }
  }

  CtlProcess {
    id: saveProc
    command: [root.ctl, "save", saveFile.path]
    onFinished: function(code, status) { root.finishSave(code, status) }
  }

  function finishSave(code, status) {
    root.busy = false
    if (code !== 0 || status !== 0) { root.statusText = ""; return }
    root.editing = false
    root.numbering = false
    root.naming = false
    root.pickerOpen = false
    root.confirmingDiscard = false
    root.dirty = false
    root.pendingView = root.draftName
    if (root.managedContent && "lua:" + root.draftName !== root.committedLayout) {
      root.statusText = "Saved " + root.draftName + ". Choose Use to replace assigned content."
      askSwitch([root.workspaceId], false, root.draftName)
      refresh()
      return
    }
    // The reload dropped the preview rule; put this workspace on the saved layout.
    root.commitOnRefresh = true
    runCtl(["apply", root.draftName, "--quiet"], "Saved " + root.draftName, "Saved " + root.draftName)
  }

  // Drop the draft. An existing layout previews its saved spec back (one
  // hot swap, nothing reloads); a new one puts the workspace back on the
  // layout it had.
  function discard() {
    if (!root.editing) return
    previewTimer.stop()
    root.confirmingDiscard = false
    root.numbering = false
    root.naming = false
    root.pickerOpen = false
    if (!root.dirty) { leaveEdit(""); return }
    // Managed workspaces never previewed the draft, so there is no runtime
    // change to undo and no reason to send a preview on the way out.
    if (root.managedContent) { leaveEdit("Changes discarded"); return }
    if (root.draftIsNew || !root.viewed || !root.viewed.spec) {
      var back = root.committedLayout !== "" ? root.committedLayout : layoutTarget(root.viewed)
      if (back === "" || root.workspaceId === "") { leaveEdit("Changes discarded"); return }
      root.liveLayout = back
      root.browseTarget = back
      root.browseLaunched = back
      root.busy = true
      root.statusText = "Discarding…"
      revertProc.command = browseArgs(back)
      revertProc.running = true
      return
    }
    root.draft = Editor.clone(root.viewed.spec)
    root.draftName = root.viewed.name
    root.busy = true
    root.statusText = "Discarding…"
    root.leaveAfterPreview = true
    root.previewPending = false
    if (previewProc.running) { root.previewPending = true; return }
    editFile.setText(docJson())
  }

  function leaveEdit(status) {
    previewTimer.stop()
    root.busy = false
    root.editing = false
    root.numbering = false
    root.naming = false
    root.pickerOpen = false
    root.confirmingDiscard = false
    root.dirty = false
    root.nudging = false
    root.selected = ""
    root.statusText = status
    root.refresh()
  }

  CtlProcess {
    id: revertProc
    onFinished: root.leaveEdit("Changes discarded")
  }

  // ---------------------------------------------------------- processes

  function acceptCurrent(text) {
    var doc = root.parseJson(text, "current --json")
    if (doc) root.current = doc
    var layout = (doc && doc.workspace) ? String(doc.workspace.layout || "") : ""
    if (layout !== "") {
      var idleBrowse = !browseProc.running && !browseTimer.running && root.browseToken === ""
        && root.browseTarget === root.browseLaunched && root.liveLayout === root.committedLayout
      if (root.committedLayout === "" || root.commitOnRefresh || (root.sceneCommitOnRefresh && idleBrowse)) root.committedLayout = layout
      root.commitOnRefresh = false
      root.sceneCommitOnRefresh = false
      if (!browseProc.running && !browseTimer.running && root.browseTarget === root.browseLaunched) {
        root.liveLayout = layout
        root.browseTarget = layout
        root.browseLaunched = layout
      }
    }
    listProc.running = true
  }

  CtlProcess {
    id: currentProc
    clearsError: false
    command: [root.ctl, "current", "--json"]
    stdout: StdioCollector { id: currentOutput; waitForEnd: true }
    onFinished: function(code, status) { if (code === 0 && status === 0) root.acceptCurrent(currentOutput.text) }
  }

  function acceptLayouts(text) {
    var doc = root.parseJson(text, "list --json")
    if (!doc || !Array.isArray(doc.layouts)) return
    var chosen = root.pendingView ? "lua:" + root.pendingView : layoutTarget(root.viewed)
    var ok = []
    for (var i = 0; i < doc.layouts.length; i++) if (doc.layouts[i].spec) ok.push(doc.layouts[i])
    ok.push({ name: "dwindle", builtin: true, spec: null })
    root.layouts = ok
    for (var p = 0; p < ok.length; p++) if (layoutTarget(ok[p]) === chosen) root.viewIndex = p
    if (!root.editing && root.pendingView === "" && !browseTimer.running && root.browseTarget === root.committedLayout) root.selectActive()
    root.pendingView = ""
  }

  CtlProcess {
    id: listProc
    clearsError: false
    command: [root.ctl, "list", "--json"]
    stdout: StdioCollector { id: listOutput; waitForEnd: true }
    onFinished: function(code, status) { if (code === 0 && status === 0) root.acceptLayouts(listOutput.text) }
  }

  Process {
    id: workspacesProc
    command: [root.ctl, "workspaces", "--json"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var doc = root.parseJson(text, "workspaces --json")
        if (doc && Array.isArray(doc.workspaces)) root.workspaces = doc.workspaces.filter(function(w) { return root.workspaceSelector(w) !== "" })
      }
    }
  }

  Process {
    id: windowsProc
    command: [root.ctl, "windows", "--json"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var doc = root.parseJson(text, "windows --json")
        if (doc && Array.isArray(doc.windows)) root.windows = doc.windows
      }
    }
  }

  Process {
    id: defaultProc
    command: [root.ctl, "default"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.defaultLayout = String(text || "").trim()
    }
  }

  // The scene catalog: the workspace's scene, the saved scenes, the
  // installed apps. Re-read every couple of seconds while open,
  // so the states in the Scenes tab follow the controller. Without the
  // scene service (an older install) there are no scenes; the Scenes
  // tab says so, and nothing else is affected.
  Process {
    id: catalogProc
    property bool timedOut: false
    command: [root.ctl, "scene", "catalog", "--json"].concat(root.workspaceId ? ["--workspace", root.workspaceId] : [])
      .concat(root.browseToken ? ["--browse-token", root.browseToken] : [])
    stdout: StdioCollector { id: catalogOutput; waitForEnd: true }
    stderr: StdioCollector { id: catalogErrors; waitForEnd: true }
    onStarted: timedOut = false
    onExited: function(code, status) {
      if (!timedOut) root.finishCatalog(catalogOutput.text, catalogErrors.text, code, status)
    }
  }

  Timer {
    id: catalogTimeout
    interval: 5000
    onTriggered: {
      catalogProc.timedOut = true
      catalogProc.running = false
      root.finishCatalog("", "Timed out waiting for the workspace catalog. Try again.", 1, 0)
    }
  }

  Timer {
    interval: 2000
    repeat: true
    running: root.opened && !root.dismissing && root.catalogFailures < 3
    onTriggered: root.pollCatalog()
  }

  // One generic runner for apply / default / rename / remove / save;
  // refreshes when done.
  CtlProcess {
    id: ctlProc
    stdout: StdioCollector { id: ctlOutput; waitForEnd: true }
    onFinished: function(code, status) {
      if (code === 0 && status === 0 && command[1] === "session") sessionReader.acceptCommand(ctlOutput.text)
      sessionReader.refresh()
      root.busy = false
      if (code !== 0 || status !== 0) {
        root.sceneFeedback = null
        root.commitOnRefresh = false
        root.dismissAfterApply = false
        root.applyQueue = []
        root.applyQueueLayout = ""
        root.switchConfirmed = false
        root.statusText = ""
        return
      }
      root.statusText = root.ctlDone
      if (command[1] === "export") { root.focusKeys(); return }
      root.acceptSceneAction(ctlOutput.text)
      if (root.applyQueue.length > 0) {
        var next = root.applyQueue.slice()
        var id = next.shift()
        root.applyQueue = next
        root.applyTo(id)
        return
      }
      root.switchConfirmed = false
      if (root.dismissAfterApply) {
        // The switch is persisted now: closing must not revert it.
        root.dismissAfterApply = false
        root.commitAppliedLayout(command[1] === "scene" ? command[3] : command[2])
        root.dismiss()
        return
      }
      root.applyQueueLayout = ""
      root.refresh()
    }
  }

  Timer {
    id: errorTimer
    interval: 6000
    onTriggered: root.errorText = ""
  }

  Timer {
    interval: 2200
    running: root.statusText !== "" && root.errorText === "" && !root.busy && !root.statusSticky
    onTriggered: root.statusText = ""
  }

  // ------------------------------------------------------------ keyboard

  function handleKey(event) {
    if (root.transferDialogOpen) return false
    var plain = !(event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier))
    var ctrl = event.modifiers & Qt.ControlModifier
    var shift = event.modifiers & Qt.ShiftModifier
    var k = event.key

    if (root.displaysMode) return displaysPane.handleKey(event)

    if (root.naming || root.renaming || root.namingScene) {
      if (k === Qt.Key_Escape) { root.naming = false; root.renaming = false; root.namingScene = false; root.errorText = ""; keys.forceActiveFocus(); return true }
      return false
    }

    if (k === Qt.Key_Space && plain && !shift) {
      if (!event.isAutoRepeat) root.peeking = true
      return true
    }

    if (k === Qt.Key_Question || (shift && k === Qt.Key_Slash)) { setPref("showKeys", !root.showKeys); return true }

    if (root.contentMode && !root.editing && !root.pendingSwitch && root.selected === "" && rail.handleSceneKey(event)) return true

    if (k === Qt.Key_Escape) {
      if (root.pendingSwitch) { root.pendingSwitch = null; return true }
      if (root.confirmingDelete) { root.confirmingDelete = false; return true }
      if (root.choosingNew) { root.choosingNew = false; return true }
      if (root.showingMore) { root.showingMore = false; return true }
      if (root.confirmingDiscard) { root.confirmingDiscard = false; return true }
      if (root.pickerOpen) { root.pickerOpen = false; return true }
      if (root.numbering) { finishNumbering(); return true }
      if (root.editing) {
        if (!root.dirty) { leaveEdit(""); return true }
        root.confirmingDiscard = true
        return true
      }
      dismiss()
      return true
    }

    if (root.pendingSwitch) {
      if (k === Qt.Key_Return || k === Qt.Key_Enter) { confirmSwitch(); return true }
      return true
    }

    if (root.choosingNew) {
      if (plain && k === Qt.Key_B) { startEdit(true, true); return true }
      if (plain && k === Qt.Key_C && root.viewed) { startEdit(true, false); return true }
      return true
    }

    if (root.confirmingDiscard) {
      if (plain && k === Qt.Key_D) { discard(); return true }
      if ((plain && k === Qt.Key_W) || (ctrl && k === Qt.Key_S)) { requestSave(); return true }
      if (k === Qt.Key_Return || k === Qt.Key_Enter) { root.confirmingDiscard = false; return true }
      return true
    }

    if (root.numbering) {
      if (k === Qt.Key_Return || k === Qt.Key_Enter) { finishNumbering(); return true }
      if (k === Qt.Key_Backspace) { var next = root.numberingFill.slice(); next.pop(); root.numberingFill = next; return true }
      return true
    }

    if (root.editing) {
      if (shift && plain) {
        if (k === Qt.Key_Right || k === Qt.Key_L) { nudgeSelected("w", 0.01); return true }
        if (k === Qt.Key_Left || k === Qt.Key_H) { nudgeSelected("w", -0.01); return true }
        if (k === Qt.Key_Down || k === Qt.Key_J) { nudgeSelected("h", 0.01); return true }
        if (k === Qt.Key_Up || k === Qt.Key_K) { nudgeSelected("h", -0.01); return true }
      }
      if (k === Qt.Key_Right || (plain && k === Qt.Key_L)) { selectNeighbor("right"); return true }
      if (k === Qt.Key_Left || (plain && k === Qt.Key_H)) { selectNeighbor("left"); return true }
      if (k === Qt.Key_Down || (plain && k === Qt.Key_J)) { selectNeighbor("down"); return true }
      if (k === Qt.Key_Up || (plain && k === Qt.Key_K)) { selectNeighbor("up"); return true }
      if (plain && k === Qt.Key_C) { splitSelected("columns"); return true }
      if (plain && k === Qt.Key_R) { splitSelected("rows"); return true }
      if ((plain && k === Qt.Key_X) || k === Qt.Key_Delete) { deleteZone(root.selected); return true }
      if (plain && k === Qt.Key_F) { startNumbering(); return true }
      if (plain && k === Qt.Key_U) { undo(); return true }
      if (plain && k === Qt.Key_S) { if (root.selectedZone) zoneProp("spacer", !root.selectedZone.spacer); return true }
      if ((plain && k === Qt.Key_W) || (ctrl && k === Qt.Key_S)) { requestSave(); return true }
      if (k === Qt.Key_Tab) {
        var names = Editor.leafNames(root.draft)
        if (names.length > 0) root.selected = names[(names.indexOf(root.selected) + 1) % names.length]
        return true
      }
      return true
    }

    // The Scenes tab: the keys select zones; the layout keys are the
    // Layouts tab's.
    if (root.contentMode) {
      if (k === Qt.Key_Tab) { nextContentZone(); return true }
      var dir = (k === Qt.Key_Left || (plain && k === Qt.Key_H)) ? "left"
        : (k === Qt.Key_Right || (plain && k === Qt.Key_L)) ? "right"
        : (k === Qt.Key_Up || (plain && k === Qt.Key_K)) ? "up"
        : (k === Qt.Key_Down || (plain && k === Qt.Key_J)) ? "down" : ""
      if (dir !== "" && (k === Qt.Key_Left || k === Qt.Key_Right || k === Qt.Key_Up || k === Qt.Key_Down)) { selectContentNeighbor(dir); return true }
      if (plain && rail.searchText === "" && k >= Qt.Key_1 && k <= Qt.Key_9) { selectContentNumber(k - Qt.Key_0); return true }
      // A printable key with a zone selected starts a search in the
      // picker, wherever the focus was (after a save, a click on chrome).
      if (plain && root.selected !== "" && root.viewedIsActive && event.text.length === 1 && event.text.trim() !== "") { rail.typeSearch(event.text); return true }
      if (dir !== "") { selectContentNeighbor(dir); return true }
      if (k === Qt.Key_Return || k === Qt.Key_Enter) { dismiss(); return true }
      if (plain && k === Qt.Key_R) { refresh(); return true }
      return true
    }
    if (k === Qt.Key_Right || k === Qt.Key_Down || (plain && (k === Qt.Key_L || k === Qt.Key_J))) { step(1); return true }
    if (k === Qt.Key_Left || k === Qt.Key_Up || (plain && (k === Qt.Key_H || k === Qt.Key_K))) { step(-1); return true }
    if (k === Qt.Key_Return || k === Qt.Key_Enter) { if (root.viewedIsActive) dismiss(); else applyViewed(true); return true }
    if (plain && k === Qt.Key_R) { refresh(); return true }
    if (plain && k === Qt.Key_E) { startEdit(false); return true }
    if (plain && k === Qt.Key_N) { root.confirmingDelete = false; root.showingMore = false; root.choosingNew = !root.choosingNew; return true }
    if (k === Qt.Key_F2) { startRename(); return true }
    if (k === Qt.Key_Delete || (plain && k === Qt.Key_D)) { root.choosingNew = false; root.showingMore = false; if (root.viewed && !root.viewed.builtin && !root.viewedIsDefault) root.confirmingDelete = !root.confirmingDelete; return true }
    return false
  }

  function handleKeyRelease(event) {
    if (event.key === Qt.Key_Space && !event.isAutoRepeat) { root.peeking = false; return true }
    return false
  }

  // ------------------------------------------------------------------- UI

  PanelWindow {
    id: window
    visible: (root.opened || scrimRect.opacity > 0) && !root.relocatingDisplay
    anchors { top: true; bottom: true; left: true; right: true }
    color: "transparent"
    exclusionMode: ExclusionMode.Ignore
    WlrLayershell.namespace: "hypertile"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive

    // Chrome keeps clear of the bar and of any other reserved edge.
    readonly property var reserved: (root.current && root.current.reserved) || ({})
    readonly property int edgeTop: (reserved.top || 0) + Style.spacing.huge
    readonly property int edgeBottom: (reserved.bottom || 0) + Style.spacing.huge
    readonly property int edgeRight: (reserved.right || 0) + Style.spacing.huge
    readonly property int edgeLeft: (reserved.left || 0) + Style.spacing.huge

    Rectangle {
      id: scrimRect
      anchors.fill: parent
      color: root.scrim
      // Lighter while browsing: the windows underneath are the preview.
      // Gone while peeking.
      opacity: !root.opened || root.peeking ? 0 : (root.editing ? 1 : 0.55)
      Behavior on opacity { NumberAnimation { duration: root.motion; easing.type: Easing.OutCubic } }
      Rectangle {
        anchors.fill: parent
        color: Util.alpha(Commons.Color.background, 0.18)
      }
    }

    // Everything but the scrim: fades and settles from a hair smaller.
    Item {
      id: stage
      anchors.fill: parent
      opacity: root.opened ? 1 : 0
      scale: root.opened ? 1 : 0.985
      transformOrigin: Item.Center
      Behavior on opacity { NumberAnimation { duration: root.motion; easing.type: Easing.OutCubic } }
      Behavior on scale { NumberAnimation { duration: root.motionSlow; easing.type: Easing.OutCubic } }

      Item {
        id: keys
        anchors.fill: parent
        focus: true
        onActiveFocusChanged: if (!activeFocus) root.peeking = false
        Keys.onPressed: function(event) { if (root.handleKey(event)) event.accepted = true }
        Keys.onReleased: function(event) { if (root.handleKeyRelease(event)) event.accepted = true }
      }

      // Single pointer handler for the whole layout area: zones select or
      // number, dividers drag, outside closes (view mode) or deselects.
      MouseArea {
        id: pointer
        enabled: !root.displaysMode
        anchors.fill: parent
        hoverEnabled: true
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        cursorShape: {
          var d = root.dragDivider || root.hoverDivider
          if (!d) return Qt.ArrowCursor
          return d.kind === "columns" ? Qt.SplitHCursor : Qt.SplitVCursor
        }
        readonly property int threshold: Style.space(10)

        function inArea(x, y) {
          var a = root.area
          return a && x >= a.x && x < a.x + a.w && y >= a.y && y < a.y + a.h
        }

        function zoneAt(x, y) {
          return ((root.editing || root.contentMode) && root.activeSpec && inArea(x, y)) ? Editor.leafAt(root.activeSpec, root.area, x, y) : ""
        }

        onPositionChanged: function(mouse) {
          if (root.dragDivider) { root.resizeDivider(root.dragDivider, mouse.x, mouse.y); return }
          root.hoverDivider = root.editing ? Editor.dividerAt(root.dividers, mouse.x, mouse.y, threshold) : null
          root.hoverZone = zoneAt(mouse.x, mouse.y)
        }
        onExited: { root.hoverDivider = null; root.hoverZone = "" }

        onPressed: function(mouse) {
          keys.forceActiveFocus()
          root.pickerOpen = false
          root.confirmingDelete = false
          root.choosingNew = false
          root.showingMore = false
          if (root.naming) root.naming = false
          if (root.renaming) root.renaming = false
          if (!root.editing) {
            if (root.contentMode) { root.pressContentCanvas(zoneAt(mouse.x, mouse.y), mouse.button); return }
            if (mouse.button === Qt.LeftButton) root.dismiss()
            return
          }
          if (mouse.button === Qt.LeftButton && !root.numbering) {
            var d = Editor.dividerAt(root.dividers, mouse.x, mouse.y, threshold)
            if (d) { root.pushUndo(); root.nudging = false; root.dragDivider = d; return }
          }
          var name = zoneAt(mouse.x, mouse.y)
          if (root.numbering) { if (name !== "") root.numberZone(name); return }
          if (mouse.button === Qt.RightButton) { if (name !== "") root.deleteZone(name); return }
          root.selected = name
          root.confirmingDiscard = false
        }

        onReleased: function(mouse) {
          if (root.dragDivider) {
            root.resizeDivider(root.dragDivider, mouse.x, mouse.y)
            root.dragDivider = null
            root.hoverDivider = Editor.dividerAt(root.dividers, mouse.x, mouse.y, threshold)
          }
        }
      }

      // Layout area outline, so gaps and the bar read as "outside".
      Rectangle {
        visible: !root.displaysMode && root.area !== null
        x: root.area ? root.area.x : 0
        y: root.area ? root.area.y : 0
        width: root.area ? root.area.w : 0
        height: root.area ? root.area.h : 0
        color: "transparent"
        border.width: 1
        border.color: Util.alpha(root.foreground, root.peeking ? 0.06 : 0.16)
      }

      Repeater {
        model: root.displaysMode ? null : zoneModel
        ZoneItem { overlay: root }
      }

      Repeater {
        model: root.displaysMode ? [] : root.dividers
        Divider { overlay: root }
      }

      // The inspector rail: header, actions, and the sections for this mode.
      // Docks on either side; fades while peeking.
      Rail {
        id: rail
        visible: !root.displaysMode
        overlay: root
        anchors.top: parent.top
        anchors.topMargin: window.edgeTop
        // Positioned by x rather than a left/right anchor: flipping the
        // side rebinds the two anchors one at a time, and while both are
        // set the rail is stretched across the screen and loses its width.
        x: root.dockLeft ? window.edgeLeft : parent.width - window.edgeRight - width
        maxHeight: window.height - window.edgeTop - window.edgeBottom
        opacity: root.peeking ? 0.12 : 1
        Behavior on opacity { NumberAnimation { duration: root.motionFast; easing.type: Easing.OutCubic } }
        transform: Translate {
          x: root.opened ? 0 : (root.dockLeft ? -Style.space(28) : Style.space(28))
          Behavior on x { NumberAnimation { duration: root.motionSlow; easing.type: Easing.OutCubic } }
        }
      }

      SettingsPanel {
        id: settingsPanel
        overlay: root
        x: rail.x
        y: window.edgeTop
      }

      // Opens from the rail's corner, so the tabs stay where they were.
      DisplaysPane {
        id: displaysPane
        overlay: root
        visible: root.displaysMode
        x: root.dockLeft ? window.edgeLeft : parent.width - window.edgeRight - width
        y: window.edgeTop
        dockLeft: root.dockLeft
        width: Math.min(root.uiFont * 78, parent.width - window.edgeLeft - window.edgeRight)
        height: Math.min(root.uiFont * 53, parent.height - window.edgeTop - window.edgeBottom)
        onLeave: function(scenes) { root.showContent(scenes) }
        onCloseRequested: root.dismiss()
      }

      // Status and errors, only while there is something to say.
      Card {
        id: toast
        overlay: root
        readonly property string text: root.errorText !== "" ? root.errorText : root.statusText
        // Keep the last message while fading out.
        property string shown: ""
        onTextChanged: if (text !== "") shown = text
        opacity: text !== "" && !root.peeking ? 1 : 0
        visible: opacity > 0
        Behavior on opacity { NumberAnimation { duration: root.motionFast; easing.type: Easing.OutCubic } }
        anchors.bottom: parent.bottom
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottomMargin: window.edgeBottom
        width: Math.min(toastText.implicitWidth + root.uiPad * 2, window.width - window.edgeLeft - window.edgeRight)
        height: toastText.implicitHeight + root.uiPad * 1.2
        urgent: root.errorText !== ""
        Text {
          id: toastText
          width: Math.min(implicitWidth, toast.width - root.uiPad * 2)
          wrapMode: Text.Wrap
          anchors.centerIn: parent
          textFormat: Text.PlainText
          text: toast.shown
          color: root.errorText !== "" ? Commons.Color.urgent : root.foreground
          font.family: root.fontFamily
          font.pixelSize: root.uiFontSmall
        }
      }
    }
  }

  // ------------------------------------------------------------ helpers

  function aspectPreset(a) {
    for (var i = 0; i < aspectPresets.length; i++) {
      var p = aspectPresets[i]
      if (p.value !== null && Math.abs(p.value - a) < 0.01) return p
    }
    return null
  }

  // The preset's exact value when `a` is within rounding of one.
  function aspectKey(a) {
    var p = aspectPreset(a)
    return p ? p.value : a
  }

  function aspectLabel(a) {
    var p = aspectPreset(a)
    return p ? p.label : (Math.round(a * 100) / 100) + ":1"
  }

  // Scriptable from the terminal: omarchy-shell hypertile <method> [args]
  IpcHandler {
    target: "hypertile"
    function close(): void { root.dismiss() }
    function moveTo(number: int): void { if (root.moveMode) tilePicker.chooseNumber(String(number)) }
    function next(): void { root.step(1) }
    function prev(): void { root.step(-1) }
    function cycle(workspace: string, delta: int): string { return root.cycleFromShortcut(workspace, delta) }
    function apply(): void { root.applyViewed(false) }
    function use(): void { root.applyViewed(true) }
    function deleteLayout(): void { root.deleteViewed() }
    function rename(name: string): void { root.renameViewed(name) }
    function importLayout(path: string): void { root.importLayout(path) }
    function exportLayout(path: string): void { if (root.viewed && !root.viewed.builtin) root.exportLayout(root.viewed.name, path, false) }
    function applyTo(workspace: string): void { root.applyTo(workspace) }
    function applyMonitor(monitor: string): void { root.applyMonitor(monitor) }
    function setDefault(): void { root.setDefault() }
    function inCycle(on: bool): void { root.setInCycle(on) }
    function dock(side: string): void { root.setPref("dockLeft", side === "left") }
    function more(on: bool): void { if (!root.editing && !root.contentMode) { root.choosingNew = false; root.confirmingDelete = false; root.showingMore = on } }
    function newPrompt(on: bool): void { if (!root.editing && !root.contentMode) { root.showingMore = false; root.confirmingDelete = false; root.choosingNew = on } }
    function pref(key: string, on: bool): void { if (root.prefKeys.indexOf(key) !== -1) root.setPref(key, on) }
    function settings(where: string): void { where === "bar" ? root.showBarSettings() : root.showSettings() }
    function closeSettings(): void { settingsPanel.close() }
    function holds(name: string, value: string): void { root.selected = name; root.zoneHolds(value) }
    function keysHint(on: bool): void { root.setPref("showKeys", on) }
    function peek(on: bool): void { root.peeking = on }
    function refresh(): void { root.refresh() }
    function content(on: bool): void { root.showContent(on) }
    function displays(): void { root.showDisplays() }
    function wallpapers(): void { root.showDisplays(); displaysPane.wallpaperMode = true }
    function wallpaperState(): string { return JSON.stringify({draft: displaysPane.wallpaperEditor.draft, saved: displaysPane.wallpaperEditor.saved, dirty: displaysPane.wallpaperEditor.dirty, error: displaysPane.wallpaperEditor.error}) }
    function wallpaperSet(key: string, value: string): void { if (["mode", "image", "fit"].indexOf(key) >= 0) displaysPane.wallpaperEditor.edit(key, value === "theme" && key === "image" ? null : value) }
    function wallpaperMember(output: string, selected: bool): void { displaysPane.wallpaperEditor.member(output, selected) }
    function wallpaperApply(): void { displaysPane.wallpaperEditor.apply() }
    function wallpaperReset(): void { displaysPane.wallpaperEditor.discard() }

    function displayState(): string { return JSON.stringify({draft: displaysPane.draft, pending: displaysPane.pending, dirty: displaysPane.dirty, confirmingDiscard: displaysPane.confirmingDiscard, error: displaysPane.error, selected: displaysPane.selectedIndex, screen: window.screen ? window.screen.name : null, panel: {x: displaysPane.x, y: displaysPane.y, width: displaysPane.width, height: displaysPane.height}, window: {width: window.width, height: window.height}}) }
    function displaySet(index: int, key: string, value: string): void {
      displaysPane.selectedIndex = index
      var parsed
      try { parsed = JSON.parse(value) } catch (e) { parsed = value }
      displaysPane.setDisplay(key, parsed)
    }
    function displaySelect(index: int): void { displaysPane.selectedIndex = index }
    function displayGroup(name: string, open: bool): void {
      if (name === "workspaces") displaysPane.workspacePreferencesExpanded = open
      else if (name === "position") displaysPane.positionExpanded = open
      else if (name === "wallpaper") displaysPane.wallpaperMode = open
    }
    function displayPreview(): void { displaysPane.preview() }
    function displayKeep(): void { if (displaysPane.pending) displaysPane.run(["keep", displaysPane.pending.token]) }
    function displayRevert(): void { displaysPane.revert() }
    function displayIdentify(connector: string): void { displaysPane.identify(connector) }
    function displayDiscard(): void { displaysPane.discardAndClose() }
    function assign(kind: string): void { root.assignContent(kind) }
    function assignApp(cls: string): void { root.assignContent("local", cls) }
    function scene(action: string, name: string): void { root.sceneAction(action, name) }
    function saveScene(name: string): void { root.saveScene(name) }
    function saveSceneAs(): void { root.startSceneSave() }
    function deleteScene(name: string): void { root.deleteScene(name) }
    function confirmSwitch(): void { root.confirmSwitch() }
    function search(text: string): void { rail.setSearch(text) }
    function pick(): void { rail.pickMatch() }
    function hover(index: int): void { rail.hoverMatch(index) }
    function focusSearch(): void { root.focusSearch() }
    function viewed(): string { return root.viewed ? root.viewed.name : "" }
    function view(name: string): void {
      if (root.editing) return
      for (var i = 0; i < root.layouts.length; i++) if (root.layoutTarget(root.layouts[i]) === name) { root.viewAt(i); return }
      for (var j = 0; j < root.layouts.length; j++) if (root.layouts[j].name === name) { root.viewAt(j); return }
    }
    // editing
    function edit(): void { root.startEdit(false) }
    function newLayout(): void { root.startEdit(true, false) }
    function newBlank(): void { root.startEdit(true, true) }
    function select(name: string): void { root.selected = name }
    function move(dir: string): void { root.selectNeighbor(dir) }
    function nudge(axis: string, delta: real): void { root.nudgeSelected(axis, delta) }
    function size(name: string, axis: string, fraction: real): void { root.selected = name; root.setSelectedExtent(axis, fraction) }
    function renameZone(name: string, to: string): void { root.selected = name; root.renameSelected(to) }
    function split(name: string, kind: string): void { root.selected = name; root.splitSelected(kind) }
    function remove(name: string): void { root.deleteZone(name) }
    function renumber(csv: string): void {
      if (!root.editing) return
      root.edit(Editor.setFill(root.draft, String(csv).split(",").map(function(s) { return s.trim() })))
    }
    function resize(pathCsv: string, index: int, ratio: real): void {
      if (!root.editing) return
      var path = String(pathCsv).trim() === "" ? [] : String(pathCsv).split(",").map(function(s) { return parseInt(s, 10) })
      root.edit(Editor.resizeSiblings(root.draft, path, index, ratio))
    }
    function zoneProp(name: string, key: string, value: string): void {
      root.selected = name
      var v = value === "" ? null : (value === "true" ? true : (value === "false" ? false : (isNaN(Number(value)) ? value : Number(value))))
      root.zoneProp(key, v)
    }
    function capacity(name: string, value: int): void { root.selected = name; root.zoneCapacity(value) }
    function layoutProp(key: string, value: string): void {
      var v = value === "" ? null : (isNaN(Number(value)) ? value : Number(value))
      root.layoutProp(key, v)
    }
    function gap(which: string, value: string): void { root.gap(which, value === "" ? null : Number(value)) }
    function addRule(cls: string, zone: string): void { root.selected = zone; root.addClassRule(cls) }
    function removeRule(index: int): void { root.removeRule(index) }
    function undo(): void { root.undo() }
    function saveAs(name: string): void { root.saveAs(name) }
    function discard(): void { root.discard() }
    function draft(): string { return root.draft ? JSON.stringify(root.draft) : "" }
    function state(): string {
      return JSON.stringify({ editing: root.editing, name: root.draftName, dirty: root.dirty, selected: root.selected,
        numbering: root.numbering, confirmingDiscard: root.confirmingDiscard, choosingNew: root.choosingNew, peeking: root.peeking,
        undo: root.undoStack.length, status: root.statusText, error: root.errorText,
        workspaces: root.workspaces.length, windows: root.windows.length, defaultLayout: root.defaultLayout,
        committed: root.committedLayout, live: root.liveLayout, dockLeft: root.dockLeft, showKeys: root.showKeys,
        showingMore: root.showingMore, settingsOpen: root.barSettingsOpen,
        area: root.area, contentMode: root.contentMode, query: rail.searchText, matches: rail.matchCount,
        namingScene: root.namingScene, pendingSwitch: root.pendingSwitch, catalogFailed: root.catalogFailed,
        scene: root.contentCatalog ? root.contentCatalog.current : null })
    }
  }
}
