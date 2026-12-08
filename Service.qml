import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import "IdleModel.js" as IdleModel
import qs.Commons

Item {
  id: root

  // Adapted from Omarchy 4.6's omarchy.idle service (MIT, Tobias Lütke).
// Injected by omarchy-shell's cloned-service loader.
  property var shell: null

  readonly property string home: Quickshell.env("HOME")
  readonly property string stayAwakeStateDir: home + "/.local/state/omarchy/indicators"
  readonly property string stayAwakeStatePath: stayAwakeStateDir + "/stay-awake"
  readonly property int defaultScreensaverSeconds: 150
  readonly property int defaultLockSeconds: 300
  readonly property var idleConfig: shell && shell.shellConfig && shell.shellConfig.idle
    ? shell.shellConfig.idle : (shell && shell.idleConfig ? shell.idleConfig : ({}))
  readonly property int screensaverTimeoutSeconds: secondsFromConfig(idleConfig.screensaver, defaultScreensaverSeconds)
  readonly property int lockTimeoutSeconds: secondsFromConfig(idleConfig.lock, defaultLockSeconds)
  readonly property bool screensaverEnabled: screensaverTimeoutSeconds > 0
  readonly property bool lockEnabled: lockTimeoutSeconds > 0
  readonly property bool idleTimersEnabled: screensaverEnabled || lockEnabled
  readonly property int firstIdleTimeoutSeconds: IdleModel.firstIdleTimeout(screensaverTimeoutSeconds, lockTimeoutSeconds)
  readonly property int screensaverDelaySeconds: IdleModel.delayAfterFirstIdle(screensaverTimeoutSeconds, firstIdleTimeoutSeconds)
  readonly property int lockDelaySeconds: IdleModel.delayAfterFirstIdle(lockTimeoutSeconds, firstIdleTimeoutSeconds)
  readonly property bool idleEnabled: stayAwakeStateLoaded && !stayAwake && !appInhibited

  // A retimed IdleMonitor can reuse its notification's address and never rebind isIdle; pulsing it off sends the pointer through null.
  // While idle that pulse would read as the user coming back, so retiming waits until they have.
  function retimeIdleMonitor() {
    var timeout = Math.max(1, root.firstIdleTimeoutSeconds)
    if (idleMonitor.isIdle || idleMonitor.timeout === timeout) return

    idleMonitor.timeout = timeout
    if (root.idleEnabled) {
      root.logEvent("idle-monitor-rearm", "timeout=" + timeout)
      idleMonitorRearmTimer.restart()
    }
  }

  onFirstIdleTimeoutSecondsChanged: retimeIdleMonitor()

  property bool stayAwake: false
  property bool stayAwakeStateLoaded: false
  property bool hasPendingStayAwakePersist: false
  property bool pendingStayAwakePersist: false
  property bool idledThisCycle: false
  property bool screensaverStartedThisCycle: false
  property string lastEvent: "starting"
  property string lastEventAt: ""
  property bool beatSaverVisible: false
  property bool captureRequested: false
  property bool previewMode: false
  property real beatSaverBpm: 128.0
  property real beatSaverLevel: 0.0
  property real beatSaverPulse: 0.0
  property string beatSaverSource: "starting"
  property string beatSaverMode: "fallback"
  // Apps holding org.freedesktop.ScreenSaver inhibits. They suppress idle like
  // stay-awake without writing the user's stay-awake toggle.
  property var appInhibitors: []
  readonly property bool appInhibited: appInhibitors.length > 0

  function secondsFromConfig(value, fallback) {
    return IdleModel.secondsFromConfig(value, fallback)
  }

  function nowIso() {
    return new Date().toISOString()
  }

  function logEvent(event, details) {
    var suffix = details === undefined || details === null || details === "" ? "" : ": " + String(details)
    root.lastEventAt = nowIso()
    root.lastEvent = event + suffix
    console.log("omarchy idle " + root.lastEventAt + " " + root.lastEvent)
  }

  function runProcess(process, label, command) {
    if (process.running) {
      logEvent("process-skip", label + " already running")
      return false
    }
    logEvent("process-start", label + " " + command)
    process.command = ["bash", "-lc", command]
    process.running = true
    return true
  }

  function startBeatSaver(preview) {
    if (screensaverProcess.running) return false
    root.previewMode = preview
    root.beatSaverBpm = 128.0
    root.beatSaverLevel = 0.0
    root.beatSaverPulse = 0.0
    root.beatSaverSource = "starting"
    root.beatSaverMode = "fallback"
    root.captureRequested = true
    // Both entry points use the same fail-closed lock checks in the detector.
    return runProcess(screensaverProcess, "beat detector", 'exec python3 "$HOME/.config/omarchy/plugins/io.github.browinski.omarchy-beat-saver/BeatDetector.py"')
  }

  function stopBeatSaver() {
    root.captureRequested = false
    root.previewMode = false
    root.beatSaverVisible = false
    if (screensaverProcess.running) screensaverProcess.running = false
  }

  function launchScreensaver() {
    if (screensaverProcess.running) return
    root.screensaverStartedThisCycle = true
    screensaverLaunchGraceTimer.restart()
    root.startBeatSaver(false)
  }

  function showPreview() {
    return root.startBeatSaver(true) ? "preview requested" : "already running"
  }

  function hidePreview() {
    if (root.previewMode) root.stopBeatSaver()
  }

  function applyBeatData(line) {
    if (!root.captureRequested) return
    var data
    try { data = JSON.parse(String(line)) } catch (error) { return }
    if (!data || !isFinite(Number(data.bpm))) return
    root.beatSaverVisible = true
    root.beatSaverBpm = Math.max(40, Math.min(220, Number(data.bpm)))
    root.beatSaverLevel = Math.max(0, Math.min(1, Number(data.level) || 0))
    root.beatSaverSource = String(data.source || "no-audio-device")
    root.beatSaverMode = String(data.mode || "fallback")
    if (data.beat) root.beatSaverPulse = 1.0
  }

  function lockSystem(reason) {
    logEvent("lock-system", reason || "requested")
    root.stopBeatSaver()
    screensaverTimer.stop()
    lockTimer.stop()
    screensaverLaunchGraceTimer.stop()
    root.idledThisCycle = false
    root.screensaverStartedThisCycle = false
    runProcess(lockProcess, "lock", "omarchy-system-lock")
  }

  function startIdleCycle() {
    if (root.idledThisCycle) {
      logEvent("idle-cycle-already-running")
      return
    }

    logEvent("idle-cycle-start", "screensaver=" + root.screensaverTimeoutSeconds + " lock=" + root.lockTimeoutSeconds)
    root.idledThisCycle = true
    root.screensaverStartedThisCycle = false

    // Set this cycle's deadlines once: a bound interval would restart a pending
    // timer from the moment shell.json changes, locking early or late.
    if (root.screensaverEnabled) {
      if (root.screensaverDelaySeconds === 0) launchScreensaver()
      else {
        screensaverTimer.interval = root.screensaverDelaySeconds * 1000
        screensaverTimer.restart()
      }
    }

    if (root.lockEnabled) {
      if (root.lockDelaySeconds === 0) lockSystem("lock-timeout-immediate")
      else {
        lockTimer.interval = root.lockDelaySeconds * 1000
        lockTimer.restart()
      }
    }
  }

  function cancelIdleCycle(reason) {
    logEvent("idle-cycle-cancel", reason || "requested")
    screensaverTimer.stop()
    lockTimer.stop()
    screensaverLaunchGraceTimer.stop()

    if (root.idledThisCycle) runProcess(wakeProcess, "wake", "omarchy-system-wake")
    root.stopBeatSaver()

    root.idledThisCycle = false
    root.screensaverStartedThisCycle = false
  }

  function handleActiveSignal() {
    if (!root.idledThisCycle) return

    // Starting the screensaver can make the compositor report activity, so the
    // launch grace ignores it.
    if (root.screensaverStartedThisCycle && screensaverLaunchGraceTimer.running) {
      logEvent("idle-monitor-active", "screensaver cycle remains armed")
      return
    }

    userReturned()
  }

  function userReturned() {
    // Input the screensaver never sees (a bound media key, a touchscreen) still means the user is back.
    cancelIdleCycle("activity")
  }

  function handleScreensaverExited() {
    root.captureRequested = false
    root.previewMode = false
    root.beatSaverVisible = false
    // Closing while the user is active is a dismissal, even inside the launch grace.
    if (root.idleEnabled && root.idledThisCycle && root.screensaverStartedThisCycle && !idleMonitor.isIdle) {
      cancelIdleCycle("screensaver-dismissed")
    }
  }

  function handleIdleChanged() {
    logEvent("idle-monitor", idleMonitor.isIdle ? "idle" : "active")
    if (!root.idleEnabled || !root.idleTimersEnabled) return

    if (idleMonitor.isIdle) startIdleCycle()
    else handleActiveSignal()
  }

  function statusJson() {
    return JSON.stringify({
      enabled: root.idleEnabled,
      stayAwake: root.stayAwake,
      stayAwakeStateLoaded: root.stayAwakeStateLoaded,
      stayAwakeStatePath: root.stayAwakeStatePath,
      appInhibitors: root.appInhibitors,
      idle: idleMonitor.isIdle,
      inIdleCycle: root.idledThisCycle,
      screensaverStarted: root.screensaverStartedThisCycle,
      screensaver: root.screensaverTimeoutSeconds,
      lock: root.lockTimeoutSeconds,
      screensaverDelay: root.screensaverDelaySeconds,
      lockDelay: root.lockDelaySeconds,
      timers: {
        idleMonitorRearm: idleMonitorRearmTimer.running,
        screensaver: screensaverTimer.running,
        lock: lockTimer.running,
        screensaverLaunchGrace: screensaverLaunchGraceTimer.running
      },
      processes: {
        screensaver: screensaverProcess.running,
        lock: lockProcess.running,
        wake: wakeProcess.running
      },
      lastEvent: root.lastEvent,
      lastEventAt: root.lastEventAt
    })
  }

  function persistStayAwake(value) {
    var command = value
      ? "mkdir -p \"$HOME/.local/state/omarchy/indicators\" && touch \"$HOME/.local/state/omarchy/indicators/stay-awake\""
      : "rm -f \"$HOME/.local/state/omarchy/indicators/stay-awake\""

    if (stayAwakeStateWriter.running) {
      root.pendingStayAwakePersist = !!value
      root.hasPendingStayAwakePersist = true
      return
    }

    stayAwakeStateWriter.command = ["bash", "-lc", command]
    stayAwakeStateWriter.running = true
  }

  function refreshStayAwakeState() {
    if (!stayAwakeStateProbe.running) stayAwakeStateProbe.running = true
  }

  function applyStayAwake(value, persist, reason) {
    var enabled = !!value
    var changed = !root.stayAwakeStateLoaded || root.stayAwake !== enabled

    if (persist) persistStayAwake(enabled)

    root.stayAwake = enabled
    root.stayAwakeStateLoaded = true

    if (!changed) return enabled ? "disabled" : "enabled"

    logEvent("stay-awake", (enabled ? "enabled" : "disabled") + (reason ? " " + reason : ""))
    if (enabled) cancelIdleCycle("stay-awake")
    else Qt.callLater(root.handleIdleChanged)

    return enabled ? "disabled" : "enabled"
  }

  function setIdleEnabled(value) {
    return applyStayAwake(!value, true, "ipc")
  }

  function applyAppInhibitors(line) {
    var inhibitors
    try {
      inhibitors = JSON.parse(line).inhibitors
    } catch (error) {
      return
    }
    if (!Array.isArray(inhibitors)) return

    logEvent("app-inhibitors", inhibitors.map(function(inhibitor) { return inhibitor.app }).join(", ") || "none")
    root.appInhibitors = inhibitors
  }

  onAppInhibitedChanged: {
    if (appInhibited) {
      cancelIdleCycle("app-inhibit")
    } else {
      Qt.callLater(root.handleIdleChanged)
    }
  }

  // With both timeouts at 0 the monitor stops reporting, so nothing else would end a running cycle.
  onIdleTimersEnabledChanged: if (!idleTimersEnabled) cancelIdleCycle("idle-timers-disabled")

  IdleMonitor {
    id: idleMonitor
    enabled: root.idleEnabled && root.idleTimersEnabled && !idleMonitorRearmTimer.running
    respectInhibitors: true
    onIsIdleChanged: {
      root.handleIdleChanged()
      if (!isIdle) root.retimeIdleMonitor()
    }
  }

  Timer {
    id: idleMonitorRearmTimer
    interval: 150
    repeat: false
  }

  Timer {
    id: screensaverTimer
    repeat: false
    onTriggered: if (root.screensaverEnabled) root.launchScreensaver()
  }

  Timer {
    id: lockTimer
    repeat: false
    onTriggered: {
      if (!root.idleEnabled || !root.idledThisCycle || !root.lockEnabled) return
      // A deadline inside the launch grace must not lock a user who is already back.
      if (root.screensaverStartedThisCycle && screensaverLaunchGraceTimer.running && !idleMonitor.isIdle) root.userReturned()
      else root.lockSystem("lock-timeout")
    }
  }

  Timer {
    id: screensaverLaunchGraceTimer
    interval: 3000
    repeat: false
    onTriggered: {
      if (root.idleEnabled && root.idledThisCycle && root.screensaverStartedThisCycle && !idleMonitor.isIdle) root.userReturned()
    }
  }

  Process {
    id: screensaverProcess
    stdout: SplitParser {
      onRead: function(line) { root.applyBeatData(line) }
    }
    onExited: function(exitCode, exitStatus) {
      root.logEvent("process-exit", "beat detector exitCode=" + exitCode + " status=" + exitStatus)
      root.handleScreensaverExited()
    }
  }
  Process {
    id: lockProcess
    onExited: function(exitCode, exitStatus) { root.logEvent("process-exit", "lock exitCode=" + exitCode + " status=" + exitStatus) }
  }
  Process {
    id: wakeProcess
    onExited: function(exitCode, exitStatus) { root.logEvent("process-exit", "wake exitCode=" + exitCode + " status=" + exitStatus) }
  }

  Process {
    id: screensaverInhibitService
    command: ["/usr/bin/python3", Quickshell.env("OMARCHY_PATH") + "/shell/plugins/services/idle/screensaver.py"]
    // The helper exits when this pipe closes, so it cannot outlive the shell.
    stdinEnabled: true
    running: true
    stdout: SplitParser {
      onRead: function(line) { root.applyAppInhibitors(line) }
    }
    onExited: function(exitCode, exitStatus) {
      root.logEvent("process-exit", "screensaver-inhibit exitCode=" + exitCode + " status=" + exitStatus)
      root.appInhibitors = []
      if (exitCode !== 78) screensaverInhibitRestart.restart()
    }
  }

  Timer {
    id: screensaverInhibitRestart
    interval: 5000
    repeat: false
    onTriggered: screensaverInhibitService.running = true
  }

  Process {
    id: stayAwakeStateProbe
    command: ["bash", "-c", "mkdir -p \"$HOME/.local/state/omarchy/indicators\"; if [[ -f $HOME/.local/state/omarchy/indicators/stay-awake ]]; then echo yes; else echo no; fi"]
    stdout: SplitParser {
      onRead: function(line) { root.applyStayAwake(String(line).trim() === "yes", false, "state-file") }
    }
    onExited: function() { stayAwakeStateDirWatcher.reload() }
  }

  Process {
    id: stayAwakeStateWriter
    onExited: function() {
      if (root.hasPendingStayAwakePersist) {
        var pending = root.pendingStayAwakePersist
        root.hasPendingStayAwakePersist = false
        root.persistStayAwake(pending)
        return
      }

      root.refreshStayAwakeState()
    }
  }


  Variants {
    model: Quickshell.screens

    delegate: PanelWindow {
      id: beatSaverWindow
      required property var modelData
      screen: modelData
      visible: root.beatSaverVisible
      anchors { top: true; bottom: true; left: true; right: true }
      color: "#070711"
      exclusionMode: ExclusionMode.Ignore
      WlrLayershell.namespace: "io.github.browinski.omarchy-beat-saver"
      WlrLayershell.layer: WlrLayer.Overlay
      WlrLayershell.keyboardFocus: root.previewMode ? WlrKeyboardFocus.OnDemand : WlrKeyboardFocus.Exclusive

      Item {
        anchors.fill: parent
        focus: root.beatSaverVisible && !root.previewMode
        Keys.onPressed: function(event) {
          root.userReturned()
          event.accepted = true
        }
      }

      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.AllButtons
        hoverEnabled: true
        onPressed: if (root.previewMode) root.hidePreview(); else root.userReturned()
        onPositionChanged: if (!root.previewMode) root.userReturned()
      }

      Canvas {
        id: pulseCanvas
        anchors.fill: parent
        onPaint: {
          var ctx = getContext("2d")
          ctx.clearRect(0, 0, width, height)
          var cx = width / 2
          var cy = height / 2
          var base = Math.min(width, height) * 0.15
          var energy = root.beatSaverPulse * 0.55 + root.beatSaverLevel * 0.24
          for (var i = 0; i < 7; i++) {
            var radius = base + i * Math.min(width, height) * 0.055 + energy * 70
            ctx.beginPath()
            ctx.arc(cx, cy, radius, 0, Math.PI * 2)
            ctx.strokeStyle = i % 2 === 0 ? "rgba(96, 238, 255," + (0.25 - i * 0.022) + ")" : "rgba(187, 120, 255," + (0.27 - i * 0.022) + ")"
            ctx.lineWidth = i === 0 ? 2.5 + energy * 5 : 1.2
            ctx.stroke()
          }
          for (var j = 0; j < 72; j++) {
            var angle = (Math.PI * 2 * j / 72) - Math.PI / 2
            var inner = base * 1.72
            var outer = inner + 10 + root.beatSaverLevel * 115 * (0.25 + 0.75 * Math.abs(Math.sin(j * 12.9898)))
            var x1 = cx + Math.cos(angle) * inner
            var y1 = cy + Math.sin(angle) * inner
            var x2 = cx + Math.cos(angle) * outer
            var y2 = cy + Math.sin(angle) * outer
            ctx.beginPath()
            ctx.moveTo(x1, y1)
            ctx.lineTo(x2, y2)
            ctx.strokeStyle = j % 3 === 0 ? "rgba(96, 238, 255, 0.72)" : "rgba(187, 120, 255, 0.52)"
            ctx.lineWidth = j % 6 === 0 ? 2 : 1
            ctx.stroke()
          }
        }
      }

      Text {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.verticalCenter
        anchors.topMargin: Math.min(parent.width, parent.height) * 0.31
        text: Math.round(root.beatSaverBpm) + " BPM"
        color: "#e8e7ff"
        font.family: "monospace"
        font.pixelSize: Math.max(18, Math.min(parent.width, parent.height) * 0.026)
        font.letterSpacing: 4
      }

      Text {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.top: parent.verticalCenter
        anchors.topMargin: Math.min(parent.width, parent.height) * 0.36
        text: root.beatSaverMode === "detected" ? "FOLLOWING THE BEAT" : Math.round(root.beatSaverBpm) + " BPM FALLBACK"
        color: "#8986a8"
        font.family: "monospace"
        font.pixelSize: Math.max(10, Math.min(parent.width, parent.height) * 0.011)
        font.letterSpacing: 2
      }

      Timer {
        interval: 33
        repeat: true
        running: root.beatSaverVisible
        onTriggered: {
          root.beatSaverPulse *= 0.86
          if (root.beatSaverPulse < 0.025) root.beatSaverPulse = 0
          pulseCanvas.requestPaint()
        }
      }
    }
  }

  FileView {
    id: stayAwakeStateDirWatcher
    path: root.stayAwakeStateDir
    watchChanges: true
    printErrors: false
    onFileChanged: root.refreshStayAwakeState()
  }

  Component.onCompleted: {
    logEvent("service-ready")
    retimeIdleMonitor()
    refreshStayAwakeState()
  }

  ShellIpc {
    target: "beat-saver"

    function preview(): string {
      return root.showPreview()
    }

    function close(): string {
      root.hidePreview()
      return "preview closed"
    }
  }

  ShellIpc {
    target: "idle"

    function status(): string {
      return root.statusJson()
    }

    function debug(): string {
      return root.statusJson()
    }

    function enable(): string {
      return root.setIdleEnabled(true)
    }

    function disable(): string {
      return root.setIdleEnabled(false)
    }

    function toggle(): string {
      return root.setIdleEnabled(root.stayAwake)
    }
  }
}
