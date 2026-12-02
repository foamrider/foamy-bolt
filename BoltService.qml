pragma Singleton
import QtQuick
import Quickshell.Io
import "kit"
import "Model.js" as Model

// Logitech device state for every bar instance of this plugin (4.5 draws one
// bar per monitor). A plugin-local qmldir singleton is one object per shell,
// so there is ONE Solaar helper (logitech_events.py) however many monitors
// there are: it listens for receiver notifications and produces the
// snapshots, so no second Python process is spawned for readings.
//
// The helper runs while at least one bar instance is a member of `scope`
// (FoamyMember in Panel.qml) and stops when the last one leaves. Commands go
// over its stdin; closing stdin (the shell going away) also stops it.
QtObject {
  id: service

  readonly property string scope: "foamy.bolt"
  readonly property int members: FoamyShared.memberCount(scope)
  readonly property bool wanted: members > 0
  // Fallback poll; device events update readings right away. Set by the leader.
  property int refreshSeconds: 300

  readonly property string helperPath: decodeURIComponent(Qt.resolvedUrl("logitech_events.py").toString().replace(/^file:\/\//, ""))
  // Arch installs Solaar under /usr/lib/python3.*/site-packages, which a PATH
  // shim (mise, uv, pyenv) misses; -I keeps user site-packages and PYTHON*
  // variables out. Tests override pythonCommand or helperCommand before the
  // first member joins.
  property string pythonCommand: "/usr/bin/python3"
  property var helperCommand: [pythonCommand, "-I", helperPath]

  property var payload: Model.loadingPayload()
  property real lastUpdatedAt: 0
  property string eventError: ""
  property string eventDetail: ""
  property bool refreshing: false
  property int failures: 0
  property int lastExitCode: 0
  property int starts: 0
  // This run sent an error snapshot (kept over the generic "stopped" error).
  property bool errorSnapshotThisRun: false
  // A run lasts from start() to its one completion (runEnded), however the
  // process ends: exit, crash, watchdog kill, or a command that never started.
  property bool runActive: false
  // The run is being ended (watchdog, bad output): ignore the rest of its output.
  property bool discardOutput: false
  // Unterminated stdout of this run, at most Model.maxLineLength characters.
  property string pendingOutput: ""
  // stop() asked this run to end. Quickshell keeps `running` true until the
  // helper has exited (up to a second while Solaar's listeners stop, killed
  // by stopTimer if it doesn't), so a bar that rejoins meanwhile (the bar
  // reloads) can't start it; its exit starts the next run instead of
  // counting as a failure.
  property bool stopRequested: false
  readonly property bool running: helper.running
  readonly property bool waiting: restartTimer.running

  onEventErrorChanged: if (eventError)
    console.warn("foamy.bolt: " + eventError)
  onEventDetailChanged: if (eventDetail)
    console.warn("foamy.bolt: " + eventDetail)
  onWantedChanged: wanted ? start() : stop()
  Component.onCompleted: if (wanted)
    start()
  // Quickshell 0.3.2 does not run Component.onDestruction in a singleton.
  // On quit and reload it destroys `helper` instead, which kills the process
  // with SIGKILL, also one whose main thread a Solaar call holds. If the
  // shell dies without that, the helper reads EOF on stdin and stops.

  function start() {
    if (!wanted || helper.running)
      return
    restartTimer.stop()
    helper.command = helperCommand
    errorSnapshotThisRun = false
    discardOutput = false
    pendingOutput = ""
    stopRequested = false
    runActive = true
    starts++
    helper.running = true
    if (runActive)
      watchdog.restart()
  }

  function stop() {
    restartTimer.stop()
    watchdog.stop()
    refreshing = false
    if (!helper.running)
      return
    stopRequested = true
    helper.running = false
    stopTimer.start()
  }

  // force: the user asked (Refresh, IPC), so a helper waiting out its
  // backoff starts now. Opening the popup only asks a running helper.
  function refresh(force) {
    if (!wanted)
      return
    if (helper.running) {
      refreshing = true
      helper.write("refresh\n")
    } else if (force) {
      refreshing = true
      start()
    }
  }

  // stdout arrives in chunks (the helper writes ASCII-only JSON lines), so no
  // more than one bounded partial line is ever kept.
  function handleOutput(data) {
    if (!runActive || discardOutput)
      return
    var split = Model.splitLines(pendingOutput, data, Model.maxLineLength)
    pendingOutput = split.rest
    for (var i = 0; i < split.lines.length && !discardOutput; i++)
      handleLine(split.lines[i])
    if (split.overflow && !discardOutput)
      invalidOutput()
  }

  function invalidOutput() {
    eventError = Model.eventError
    console.warn("foamy.bolt: invalid helper output")
    abortRun()
  }

  // Ends the current run now. A running helper is killed and its exit
  // completes the run; one that is already gone is completed here.
  function abortRun() {
    discardOutput = true
    if (helper.running)
      helper.signal(9)
    else
      runEnded(-1)
  }

  function handleLine(line) {
    var event
    try {
      event = Model.parseEvent(line)
    } catch (error) {
      invalidOutput()
      return
    }
    watchdog.restart()
    if (event.event === "status") {
      payload = event.payload
      errorSnapshotThisRun = ["error", "unavailable"].indexOf(event.payload.status) >= 0
      refreshing = false
      // Use the snapshot time; failed reads never look freshly updated.
      if (["ok", "partial", "absent"].indexOf(event.payload.status) >= 0 && event.payload.updatedAt > 0) {
        lastUpdatedAt = event.payload.updatedAt
        failures = 0
      }
    } else {
      eventError = event.error
      eventDetail = event.detail
    }
  }

  // The one completion path. exited() and then running→false both arrive for
  // a process that ran; only running→false for a command that couldn't
  // start. Whichever comes first ends the run, so recovery is scheduled once.
  function runEnded(code) {
    if (!runActive)
      return
    var requested = stopRequested
    runActive = false
    stopRequested = false
    discardOutput = false
    pendingOutput = ""
    watchdog.stop()
    stopTimer.stop()
    refreshing = false
    lastExitCode = code
    if (!wanted)
      return
    // Rejoined while stopping: the readings stay; start again from the event
    // loop, as start() from inside exited() would race its runningChanged.
    if (requested) {
      restartTimer.interval = 0
      restartTimer.restart()
      return
    }
    failures++
    if (code !== Model.exitUnavailable)
      eventError = Model.eventError
    // Nothing produces readings until the restart: show that instead of stale
    // devices (or an endless "Reading devices…"), unless the helper said why.
    payload = Model.payloadAfterExit(payload, errorSnapshotThisRun)
    restartTimer.interval = Model.restartDelay(failures, code)
    restartTimer.restart()
  }

  property Process helper: Process {
    stdinEnabled: true
    // Solaar's library imports GTK; the helper never draws, so keep it off the display.
    environment: ({
        WAYLAND_DISPLAY: null,
        DISPLAY: null
      })
    stdout: SplitParser {
      splitMarker: ""
      onRead: function (data) {
        service.handleOutput(data)
      }
    }
    // Solaar logs to stderr. Unread output would stay buffered in the shell
    // for the helper's lifetime, so read and drop it.
    stderr: SplitParser {
      splitMarker: ""
      onRead: function (data) {}
    }
    onExited: function (code) {
      service.runEnded(code)
    }
    onRunningChanged: if (!running)
      service.runEnded(-1)
  }

  // Backoff after a run ends: 30 s doubling to 10 min (5 min first when Solaar is missing).
  property Timer restartTimer: Timer {
    onTriggered: service.start()
  }

  // A heartbeat (every 10 s) bounds a stalled helper.
  property Timer watchdog: Timer {
    interval: 45000
    onTriggered: {
      service.eventError = Model.eventError
      service.abortRun()
    }
  }

  // SIGTERM is handled by the helper's main thread, which a stuck Solaar
  // call holds. Solaar's listeners stop together within about a second; one
  // that hangs is waited for 2 s. Past this the helper
  // is killed, or it would keep running and block every later start.
  property Timer stopTimer: Timer {
    interval: 5000
    onTriggered: if (service.helper.running)
      service.helper.signal(9)
  }

  property Timer poll: Timer {
    interval: Math.max(30, service.refreshSeconds) * 1000
    running: service.helper.running
    repeat: true
    onTriggered: service.helper.write("refresh\n")
  }
}
