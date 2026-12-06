import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// The clock's calendar popup: a month grid with ISO week numbers, built to
// sit beside the weather panel — same hero-over-detail composition, same
// spacing scale, same small-caps labels.
//
// The grid is a read-out rather than a picker: today is the only marked
// day, and the only thing that moves is which month is on screen —
// chevrons, the scroll wheel, and the left/right arrow keys step it.
// The up/down arrow keys walk the notification list on the right instead
// (Enter opens the selected notification); today is one 't' away, or one
// Enter while no notification is selected.
//
// BarWidget.qml owns the bar label and hands this panel the button to
// anchor against.
Panel {
  id: root
  moduleName: "omarchy.clock"
  ipcTarget: "omarchy.clock"
  manageIpc: false

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  property var anchorItem: null

  // The bar tracks the widget mounted in its slot — BarWidget.qml — not this
  // nested panel. Everything the bar identifies a panel by has to be that
  // widget: the popout coordinator (and with it the open-panel dot under the
  // pill) compares against `slot.activeItem`, and switchPanelFrom looks the
  // slot up the same way.
  property var hostWidget: null
  readonly property var barIdentity: hostWidget || root

  // ---- Today. WallClock keeps this honest across midnight so the
  //      highlight rolls over without the panel being reopened.
  property date today: new Date()
  readonly property string todayKey: Model.keyForDate(today)

  // The month on screen. Stepping moves this and nothing else: the grid is
  // a read-out, not a picker, so there is no per-day cursor to keep in sync.
  property int viewYear: today.getFullYear()
  property int viewMonth: today.getMonth()

  // Local noon, not midnight: where daylight saving starts at midnight the
  // first of the month has no midnight, and it would read back as the month
  // before.
  readonly property date viewDate: new Date(viewYear, viewMonth, 1, 12)
  readonly property bool viewingCurrentMonth: viewYear === today.getFullYear() && viewMonth === today.getMonth()

  // Pinned to today, not to the month being browsed — stepping through the
  // calendar does not change how much of the year is gone.
  readonly property real yearDone: Model.yearProgress(today.getFullYear(), today.getMonth(), today.getDate())
  readonly property int yearDonePercent: Model.yearProgressPercent(today.getFullYear(), today.getMonth(), today.getDate())

  // Memento mori, for anyone who goes looking: double-tapping the year bar
  // asks for a birth year and a life expectancy, and a second bar tracks one
  // against the other. A birth year rather than an age, so it keeps counting
  // on its own. Without one the bar stays hidden.
  readonly property int birthYear: Model.parseBirthYear(setting("birthYear", 0), today.getFullYear())
  readonly property int age: Model.ageFromBirthYear(birthYear, today.getFullYear())
  readonly property int lifeExpectancy: Model.parseLifeExpectancy(setting("lifeExpectancy", 0))
  readonly property real lifeDone: Model.lifeProgress(age, lifeExpectancy)
  readonly property int lifeDonePercent: Model.lifeProgressPercent(age, lifeExpectancy)
  property bool editingLife: false

  // Unset falls through to the locale's own first day, so a fresh install
  // starts out matching the rest of the desktop rather than a hardcoded
  // convention. Clicking the grid's "W" heading writes the choice back to
  // shell.json.
  readonly property int weekStart: Model.normalizedWeekStart(setting("weekStartDay", null), labelLocale.firstDayOfWeek)
  // Names, date formats and the default week start follow the live Omarchy
  // language rather than the locale the shell started with, which only
  // catches up at the next restart.
  readonly property var labelLocale: Qt.locale(I18n.formatLocale)
  readonly property string nextWeekStartLabel: labelLocale.dayName(Model.toggledWeekStart(weekStart), Locale.LongFormat)
  readonly property var weekdays: Model.weekdayOrder(weekStart)
  readonly property var weeks: Model.monthGrid(viewYear, viewMonth, weekStart, todayKey, eventIndex)

  // Date patterns are the plugin's own catalog entries, so each language sets
  // its word order ("12 de novembro"). The month heading uses the standalone
  // name: the format name is genitive in Russian, Polish and Czech.
  readonly property string heroLabel: labelLocale.toString(today, strings.t("panel.dayMonthFormat"))
  readonly property string monthYearLabel: strings.t("panel.monthYear")
    .arg(labelLocale.standaloneMonthName(viewMonth, Locale.LongFormat))
    .arg(viewDate.toLocaleDateString(labelLocale, "yyyy"))
  readonly property string eventTimeFormat: labelLocale.timeFormat(Locale.ShortFormat)

  // ---- Events, read from whatever wrote the state file. The panel never
  //      learns where they came from: Google, khal, an ICS feed and a shell
  //      script all look identical from here.
  property var eventDoc: null
  property var eventIndex: ({})
  property bool eventVersionMismatch: false

  // Matches Glance's own refresh. Model.syncState allows four of these
  // to elapse before calling the file stale, so one missed run stays quiet.
  readonly property int syncIntervalSeconds: 300

  // On: refreshes ask the exporter to run `caldir pull` first, which it does
  // at most once per syncIntervalSeconds (the timer and every panel open), so
  // new events arrive without anything else running. Read-only: Glance never
  // pushes calendar changes.
  readonly property bool syncCalendars: Model.flag(setting("syncCalendars", true), true)

  // The adapter reads the local Caldir through the official caldir CLI.
  // It is bundled with the plugin and runs without owning provider credentials.
  readonly property string exporterPath: Model.commandPathFromUrl(
    Qt.resolvedUrl("sync/caldir-export"), "")
  property string exportError: ""
  property bool pullFailed: false
  property bool caldirMissing: false
  // "" when nothing is queued, else the strongest request that arrived while
  // an export was running ("force" beats "pull" beats "export").
  property string exportPendingMode: ""
  // Re-evaluated every minute through nowTick, so the file goes stale on
  // screen without anything else happening.
  readonly property string syncState: eventVersionMismatch
    ? "version"
    : Model.syncState(eventDoc, nowTick.getTime(), syncIntervalSeconds)

  // Set by BarWidget once the bar has injected real settings. Until then
  // setting() answers with fallbacks, so nothing may run the exporter.
  property bool settingsReady: false
  // One copy per shell runs the timer and the startup export (see
  // BarWidget.leads); without a host it runs its own.
  readonly property bool ownsSync: !hostWidget || hostWidget.leads === true

  // The day whose agenda is listed under the grid. The upstream clock had no
  // cursor at all, so this is the one place the fork departs from it.
  property string selectedDayKey: todayKey
  readonly property var selectedEvents: Model.eventsForDateKey(eventIndex, selectedDayKey)
  readonly property date selectedDate: Model.dateFromKey(selectedDayKey, today)
  readonly property string selectedDateLabel: labelLocale.toString(selectedDate, strings.t("panel.agendaDayFormat"))

  function selectDay(key) {
    root.selectedDayKey = String(key)
  }

  function applyEvents(raw) {
    var doc = null
    var mismatch = false

    if (raw) {
      try {
        var parsed = JSON.parse(raw)
        if (parsed && parsed.version === 1) {
          // Shape-checked and capped: anything can write this file.
          doc = Model.sanitizeEventsDocument(parsed)
        } else if (parsed && parsed.version !== undefined) {
          // Written by a newer sync than this widget understands. Say so
          // rather than render an empty month that reads as a quiet week.
          mismatch = true
        }
      } catch (error) {
        doc = null
      }
    }

    root.eventDoc = doc
    root.eventVersionMismatch = mismatch
    root.rebuildIndex()
  }

  // Flat, already filtered. BarWidget.qml reads this to work out what is
  // coming up next, so the bar label can count down without the popup ever
  // being opened.
  property var visibleEventList: []

  function rebuildIndex() {
    var all = root.eventDoc ? root.eventDoc.events : []
    root.visibleEventList = Model.visibleEvents(all, root.hiddenCalendars, {
      hideDeclined: root.hideDeclined
    })
    root.eventIndex = Model.indexEventsByDate(root.visibleEventList)
  }

  // Ticks every minute regardless of whether the day rolled over, which is
  // what a countdown needs. `today` deliberately only moves at midnight.
  property date nowTick: new Date()
  readonly property var upcomingEvent: Model.nextEventToday(visibleEventList, nowTick.getTime(), todayKey)
  readonly property string upcomingCountdown: Model.countdownText(
    Model.formatCountdown(Model.millisUntil(upcomingEvent, nowTick.getTime())), strings, Commons.I18n)

  // The year and life bars are the upstream clock's, kept but opt-in. What
  // most people want in that slot is what is coming up next, not how much of
  // the year is gone.
  readonly property bool showYearProgress: Model.flag(setting("showYearProgress", false), false)

  // Declined invitations stay in by default: you may still want to see what
  // you said no to, while the settings page can hide them explicitly.
  readonly property bool hideDeclined: Model.flag(setting("hideDeclined", false), false)

  // Hiding happens here rather than in the sync, so toggling a calendar back
  // on is instant instead of waiting for the next fetch. The sync keeps
  // pulling everything.
  //
  // Held as local state rather than read straight off `settings` on every
  // access. Persisting round-trips through shell.json and comes back
  // asynchronously, so a binding would still be serving the old value when a
  // second click arrives, and the first toggle would be silently undone.
  property var hiddenCalendars: []
  readonly property var knownCalendars: Model.calendarsInDocument(eventDoc)

  function adoptSettings() {
    var stored = setting("hiddenCalendars", [])
    root.hiddenCalendars = Array.isArray(stored) ? stored.slice() : []
  }

  function toggleCalendar(calendarId) {
    root.hiddenCalendars = Model.toggleHiddenCalendar(root.hiddenCalendars, calendarId)
    persistSettings({ hiddenCalendars: root.hiddenCalendars })
  }

  function toggleYearProgress() {
    persistSettings({ showYearProgress: !root.showYearProgress })
  }

  function setAnnounceLeadMinutes(minutes) {
    persistSettings({ announceLeadMinutes: minutes })
  }

  property bool settingsOpen: false

  function toggleHideDeclined() {
    persistSettings({ hideDeclined: !root.hideDeclined })
  }

  function toggleSyncCalendars() {
    var next = !root.syncCalendars
    persistSettings({ syncCalendars: next })
    // Turning sync on is a request to sync now, past the rate limit.
    if (next) Qt.callLater(function() { root.exportEvents("force") })
  }

  // Qt.openUrlExternally rather than the shell helper on purpose. That helper
  // runs `bash -lc`, and a meeting link is supplied by whoever sent the
  // invitation, so putting it through a shell would be a command injection.
  // Model.safeUrl also refuses anything that is not plain https.
  function openExternally(url) {
    if (!url) return
    Qt.openUrlExternally(url)
    root.close()
  }

  function openMeeting(event) {
    root.openExternally(Model.meetingUrlFor(event))
  }

  onHiddenCalendarsChanged: root.rebuildIndex()
  onHideDeclinedChanged: root.rebuildIndex()
  onSettingsChanged: root.adoptSettings()
  // Never from Component.onCompleted: the Loader builds this panel before the
  // bar has injected settings, and an export started then would pull even for
  // someone who turned sync off.
  onSettingsReadyChanged: Qt.callLater(root.startupExport)
  onOwnsSyncChanged: Qt.callLater(root.startupExport)

  // The leading copy exports once settings are real (and again when it
  // takes over the lead). The exporter's rate limit keeps this from pulling
  // more than once per interval.
  function startupExport() {
    if (root.settingsReady && root.ownsSync) root.exportEvents("pull")
  }
  Component.onCompleted: root.adoptSettings()


  // Guarded so the widget renders before the bar is injected (the bar-widget
  // contract instantiates it bare).
  readonly property color contentForeground: bar ? bar.foreground : Color.foreground
  readonly property string contentFontFamily: bar ? bar.fontFamily : Style.font.family

  // The locale's own short date and time, for "Last export".
  readonly property string syncedAtLabel: {
    var stamp = eventDoc && eventDoc.syncedAt ? Date.parse(eventDoc.syncedAt) : NaN
    return isNaN(stamp) ? "" : new Date(stamp).toLocaleString(labelLocale, Locale.ShortFormat)
  }

  readonly property int cellWidth: Style.space(52)
  readonly property int cellHeight: Style.space(34)
  readonly property int cellSpacing: Style.space(2)
  readonly property int weekColumnWidth: Style.space(32)
  readonly property int gutterWidth: Style.space(14)

  function open() {
    refresh()
    // --pull, which the exporter skips when the last pull is recent.
    root.exportEvents("pull")
    // The content is built on first open. Build it now so the notification
    // list can load and mark what it shows as seen.
    var content = panel.ensureContent()
    if (content) content.notificationHistory.refresh()
    else Qt.callLater(function() {
      if (panel.loadedContent) panel.loadedContent.notificationHistory.refresh()
    })
    if (root.hostWidget && typeof root.hostWidget.markSeen === "function") root.hostWidget.markSeen()
    root.controller.show()
    // Set after showing, not before: showing hands the popout coordinator
    // over, which closes whichever panel was open, and that close clears the
    // shared flag. Deferring means the panel taking over always wins, while
    // a handoff to a panel that does not manage the flag still leaves it
    // cleared rather than stuck on.
    Qt.callLater(function() {
      if (root.opened) setCenterHoverRevealSuppressed(true)
    })
  }

  function close() {
    setCenterHoverRevealSuppressed(false)
    // Dismissing the panel mid-edit would otherwise leave the inputs up,
    // waiting behind a closed popup for the next time it opens.
    if (root.editingLife) root.cancelEditingLife()
    root.controller.hide()
  }

  function toggle() {
    if (root.opened) root.close()
    else root.open()
  }

  function refreshNotifications() {
    var content = panel.loadedContent
    if (content && content.notificationHistory && typeof content.notificationHistory.reload === "function")
      content.notificationHistory.reload()
  }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.barIdentity, direction)
    return false
  }

  // Summoning by hotkey moves no pointer, so a hover the bar was still
  // holding must not keep the center indicators revealed behind the panel.
  function setCenterHoverRevealSuppressed(value) {
    if (root.bar && typeof root.bar.setCenterHoverRevealSuppressed === "function")
      root.bar.setCenterHoverRevealSuppressed(value)
    else if (root.bar && "centerHoverRevealSuppressed" in root.bar)
      root.bar.centerHoverRevealSuppressed = value
  }

  function refresh() {
    root.today = new Date()
    root.goToToday()
  }

  function showTodaysMonth() {
    root.viewYear = today.getFullYear()
    root.viewMonth = today.getMonth()
  }

  // Home: today's month and today's agenda.
  function goToToday() {
    root.showTodaysMonth()
    root.selectedDayKey = root.todayKey
  }

  function moveMonth(delta) {
    var next = Model.stepMonth(viewYear, viewMonth, delta)
    root.viewYear = next.year
    root.viewMonth = next.month
  }

  function moveYear(delta) {
    moveMonth(delta * 12)
  }

  // Applied locally first so the panel redraws on the click itself; the
  // shell.json write comes back through the bar as the same value. With no
  // writable entry (the widget is not in the layout) it stays a session-only
  // preference rather than doing nothing. The host widget builds its own
  // entry when the label format is cycled, so it has to be kept in step or
  // it would write this key straight back out from a stale copy.
  function persistSettings(values) {
    var entry = { id: root.moduleName }
    for (var existing in root.settings) if (existing !== "id") entry[existing] = root.settings[existing]
    for (var key in values) entry[key] = values[key]

    root.settings = entry
    if (root.hostWidget && "settings" in root.hostWidget) root.hostWidget.settings = entry
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function")
      root.bar.shell.updateEntryInline(root.moduleName, entry)
  }

  function setWeekStart(day) {
    var next = Model.normalizedWeekStart(day, root.weekStart)
    if (next === root.weekStart) return
    persistSettings({ weekStartDay: Model.weekStartSettingName(next) })
  }

  function startEditingLife() {
    root.editingLife = true
    Qt.callLater(function() {
      var content = panel.loadedContent
      if (!content) return
      var bornField = content.bornField
      var expectancyField = content.expectancyField
      bornField.text = root.birthYear > 0 ? String(root.birthYear) : ""
      expectancyField.text = String(root.lifeExpectancy)
      bornField.selectAll()
      bornField.forceActiveFocus()
    })
  }

  function cancelEditingLife() {
    root.editingLife = false
    Qt.callLater(function() { if (panel.loadedContent) panel.loadedContent.forceActiveFocus() })
  }

  // Shared by both fields: Tab hops to the other one, Enter commits the pair,
  // Escape drops the lot.
  function handleLifeKey(event, other) {
    if (event.key === Qt.Key_Escape) {
      root.cancelEditingLife()
      event.accepted = true
    } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      root.commitLife()
      event.accepted = true
    } else if (event.key === Qt.Key_Tab || event.key === Qt.Key_Backtab) {
      other.selectAll()
      other.forceActiveFocus()
      event.accepted = true
    }
  }

  // Double-tapping the life bar puts it away again. The expectancy stays in
  // the config so setting a birth year again brings your own number back
  // rather than the default.
  function clearLife() {
    if (root.birthYear <= 0) return
    persistSettings({ birthYear: 0 })
  }

  function commitLife() {
    var content = panel.loadedContent
    if (!content) return
    var bornField = content.bornField
    var expectancyField = content.expectancyField
    var born = Model.parseBirthYear(bornField.text, today.getFullYear())
    var span = Model.parseLifeExpectancy(expectancyField.text)
    if (born !== root.birthYear || span !== root.lifeExpectancy)
      persistSettings({ birthYear: born, lifeExpectancy: span })
    cancelEditingLife()
  }

  function toggleWeekStart() {
    setWeekStart(Model.toggledWeekStart(root.weekStart))
  }

  // Short day names in the Omarchy language.
  function weekdayLabel(weekday) {
    return String(labelLocale.dayName(weekday, Locale.ShortFormat)).toUpperCase()
  }

  // watchChanges is the point of this whole widget. The sync rewrites the
  // file every few minutes and the popup has to follow it without the shell
  // being restarted. There is deliberately no "already loaded" guard here:
  // one exists upstream in a similar plugin and it is exactly what made an
  // externally written file impossible to pick up.
  FileView {
    id: eventsFile
    path: (Quickshell.env("HOME") || "") + "/.local/state/omarchy/calendar-events.json"
    watchChanges: true
    printErrors: false
    onLoaded: root.applyEvents(text())
    onLoadFailed: root.applyEvents("")
    onFileChanged: reload()
  }

  // mode: "export" (no pull), "pull" (pull if the last one is older than
  // the interval; the exporter enforces that) or "force" (pull now, for when
  // sync was just turned on). With sync off every mode only exports.
  function exportEvents(mode) {
    if (!root.settingsReady) return
    var wanted = mode === "force" || mode === "pull" ? mode : "export"
    if (caldirExporter.running) {
      var rank = { "": 0, "export": 1, "pull": 2, "force": 3 }
      if (rank[wanted] > rank[root.exportPendingMode]) root.exportPendingMode = wanted
      return
    }
    // The last state stays up until the new run reports, so a run that
    // finds the lock busy (exit 75) changes nothing.
    root.exportStderr = ""
    caldirExporter.command = Model.exporterCommand(root.exporterPath, root.syncCalendars,
      wanted === "export" ? "" : wanted, root.syncIntervalSeconds)
    caldirExporter.running = true
  }

  function applyExportOutcome(outcome) {
    if (!outcome) return
    root.exportError = String(outcome.error || "")
    root.pullFailed = outcome.pullFailed === true
    root.caldirMissing = outcome.caldirMissing === true
  }

  property string exportStderr: ""

  Process {
    id: caldirExporter
    running: false
    stderr: StdioCollector {
      id: exporterStderr
      waitForEnd: true
      onStreamFinished: root.exportStderr = text
    }
    onExited: function(exitCode) {
      // Exit codes per sync/caldir-export: 0 ok, 3 caldir missing, 10 the
      // pull failed but what is on disk was exported, 75 another export holds
      // the lock (keep the current state; the next tick retries), else failed.
      var outcome = Model.exportOutcome(exitCode, String(exporterStderr.text || root.exportStderr || ""))
      if (outcome) {
        root.applyExportOutcome(outcome)
        // Every monitor shows the same state, whichever panel ran it.
        if (root.hostWidget && typeof root.hostWidget.shareExportOutcome === "function")
          root.hostWidget.shareExportOutcome(outcome)
      }
      if (root.exportPendingMode === "") return
      var next = root.exportPendingMode
      root.exportPendingMode = ""
      Qt.callLater(function() { root.exportEvents(next) })
    }
  }

  Timer {
    interval: root.syncIntervalSeconds * 1000
    running: root.settingsReady && root.ownsSync
    repeat: true
    onTriggered: root.exportEvents("pull")
  }

  WallClock {
    id: clock
    onDateChanged: {
      // Always, so the countdown moves even when the day has not.
      root.nowTick = clock.date
      if (Model.keyForDate(clock.date) === String(root.todayKey)) return
      // Midnight: whatever was following today keeps following it.
      var followMonth = root.viewingCurrentMonth
      var followSelection = root.selectedDayKey === root.todayKey
      root.today = clock.date
      if (followMonth) root.showTodaysMonth()
      if (followSelection) root.selectedDayKey = root.todayKey
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.barIdentity
    bar: root.bar
    open: root.opened
    centerOnBar: true
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(980))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight)

    // Lazy, like stock Omarchy's clock: built on the first open rather than
    // on every monitor at shell start. Data, timers and the exporter stay on
    // the Panel root above, so they run while this is unbuilt.
    content: PanelKeyCatcher {
      id: keyCatcher
      property alias bornField: bornField
      property alias expectancyField: expectancyField
      property alias notificationHistory: notificationHistory
      implicitHeight: calendarColumn.implicitHeight
      anchors.fill: parent
      blocked: root.editingLife
      onMoveRequested: function(dx, dy) {
        if (dy !== 0) {
          notificationHistory.moveCursor(dy)
          return
        }
        if (dx !== 0) root.moveMonth(dx)
      }
      onActivateRequested: function() {
        if (notificationHistory.handleActivate()) return
        root.goToToday()
      }
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (t === "[") root.moveMonth(-1)
        else if (t === "]") root.moveMonth(1)
        else if (t === "{") root.moveYear(-1)
        else if (t === "}") root.moveYear(1)
        else if (t === "t" || t === "T") root.goToToday()
        else if (t === "w" || t === "W") root.toggleWeekStart()
      }

      RowLayout {
        anchors.fill: parent
        spacing: Style.space(16)

        Flickable {
          id: calendarScroll
          Layout.fillWidth: true
          Layout.fillHeight: true
          Layout.preferredWidth: Style.space(560)
          Layout.minimumWidth: Style.space(300)
          contentWidth: calendarColumn.width
          contentHeight: calendarColumn.implicitHeight
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          interactive: contentHeight > height || contentWidth > width

          Column {
          id: calendarColumn
          // Never narrower than the grid. The popup width is capped to what
          // the screen allows, and a fixed seven-column grid would otherwise
          // lose its last days off the edge instead of scrolling.
          width: Math.max(calendarScroll.width, gridColumn.width)
          spacing: Style.space(8)

          // ---- Hero: today, centered. Once the view has stepped back
          //      it is also the way home — clicking the date you are
          //      looking for beats hunting for a reset button.
          Item {
            width: parent.width
            height: heroRow.height

            // Sits in the hero's right margin rather than in the row itself,
            // so turning it on and off never shifts the date off centre.
            PanelActionButton {
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              iconText: root.settingsOpen ? "󰅖" : "󰒓"
              tooltipText: root.settingsOpen ? strings.t("panel.backToCalendar") : strings.t("panel.settings")
              foreground: root.contentForeground
              fontFamily: root.contentFontFamily
              onClicked: root.settingsOpen = !root.settingsOpen
            }

            Row {
              id: heroRow
              anchors.horizontalCenter: parent.horizontalCenter
              spacing: Style.space(22)

              Text {
                // Baseline-aligned, not center-aligned: "July 26" carries a
                // descender, so centering the two boxes leaves the icon
                // sitting visibly low against the digits.
                anchors.baseline: heroDate.baseline
                text: "󰃭"
                color: heroMouse.containsMouse
                  ? Style.hoverStateColor(root.contentForeground, Color.accent)
                  : root.contentForeground
                font.family: root.contentFontFamily
                // Decorative, and deliberately outside the Style.font.*
                // scale. Sized so the glyph reads at the cap height of the
                // date beside it rather than towering over it.
                font.pixelSize: 48
              }

              Text {
                id: heroDate
                textFormat: Text.PlainText
                anchors.verticalCenter: parent.verticalCenter
                text: root.heroLabel
                color: heroMouse.containsMouse
                  ? Style.hoverStateColor(root.contentForeground, Color.accent)
                  : root.contentForeground
                font.family: root.contentFontFamily
                font.pixelSize: 52
                font.bold: true
              }
            }

            MouseArea {
              id: heroMouse
              x: heroRow.x
              y: heroRow.y
              width: heroRow.width
              height: heroRow.height
              enabled: !root.viewingCurrentMonth || root.selectedDayKey !== root.todayKey
              hoverEnabled: enabled
              cursorShape: Qt.PointingHandCursor
              onClicked: root.goToToday()

              PanelToolTip {
                visible: heroMouse.containsMouse
                text: strings.t("panel.backToToday")
                fontFamily: root.contentFontFamily
              }
            }
          }

          // ---- Year progress, doubling as the rule under the hero:
          //      a plain hairline said nothing, and whole days done
          //      over days in the year says the same thing louder.
          Item {
            visible: !root.settingsOpen
            width: parent.width
            height: yearBlock.y + yearBlock.height

            Item {
              id: yearBlock
              y: Style.space(6)
              anchors.horizontalCenter: parent.horizontalCenter
              width: gridColumn.width
              height: Math.max(yearLabel.implicitHeight, Style.space(10))

              TapHandler {
                enabled: root.showYearProgress && !root.editingLife
                onDoubleTapped: root.startEditingLife()
              }

              // ---- What is coming up, in the slot the year bar used to own.
              //      Reads as a sentence rather than a gauge, because the
              //      answer people want here is "what next", not "how far in".
              Row {
                visible: !root.showYearProgress
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(4)

                Rectangle {
                  anchors.verticalCenter: parent.verticalCenter
                  visible: root.upcomingEvent !== null
                  width: Style.space(4)
                  height: width
                  radius: width / 2
                  color: root.upcomingEvent ? root.upcomingEvent.color : "transparent"
                }

                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  width: parent.width - Style.space(70)
                  text: root.upcomingEvent ? root.upcomingEvent.title : strings.t("panel.nothingElseToday")
                  textFormat: Text.PlainText
                  color: root.upcomingEvent
                    ? root.contentForeground
                    : Qt.darker(root.contentForeground, 1.9)
                  font.family: root.contentFontFamily
                  font.pixelSize: Style.font.bodySmall
                  elide: Text.ElideRight
                }

                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  text: root.upcomingCountdown
                  color: Qt.darker(root.contentForeground, 1.4)
                  font.family: root.contentFontFamily
                  font.pixelSize: Style.font.bodySmall
                }
              }

              Row {
                visible: root.editingLife
                anchors.horizontalCenter: parent.horizontalCenter
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(10)

                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  text: strings.t("panel.born")
                  color: Qt.darker(root.contentForeground, 1.5)
                  font.family: root.contentFontFamily
                  font.pixelSize: Style.font.bodySmall
                  font.letterSpacing: 1
                }

                TextField {
                  id: bornField
                  width: Style.space(70)
                  anchors.verticalCenter: parent.verticalCenter
                  placeholderText: strings.t("panel.yearPlaceholder")
                  foreground: root.contentForeground
                  font.family: root.contentFontFamily
                  inputMethodHints: Qt.ImhDigitsOnly

                  Keys.onPressed: function(event) { root.handleLifeKey(event, expectancyField) }
                }

                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  anchors.verticalCenterOffset: 0
                  leftPadding: Style.space(6)
                  text: strings.t("panel.liveTo")
                  color: Qt.darker(root.contentForeground, 1.5)
                  font.family: root.contentFontFamily
                  font.pixelSize: Style.font.bodySmall
                  font.letterSpacing: 1
                }

                TextField {
                  id: expectancyField
                  width: Style.space(60)
                  anchors.verticalCenter: parent.verticalCenter
                  placeholderText: Commons.I18n.formatNumber(Model.DEFAULT_LIFE_EXPECTANCY)
                  foreground: root.contentForeground
                  font.family: root.contentFontFamily
                  inputMethodHints: Qt.ImhDigitsOnly

                  Keys.onPressed: function(event) { root.handleLifeKey(event, bornField) }
                }
              }

              Text {
                id: yearLabel
                textFormat: Text.PlainText
                visible: root.showYearProgress && !root.editingLife
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: Commons.I18n.formatNumber(root.today.getFullYear())
                color: Qt.darker(root.contentForeground, 1.5)
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.bodySmall
                font.letterSpacing: 1
              }

              Text {
                id: yearPercent
                textFormat: Text.PlainText
                visible: root.showYearProgress && !root.editingLife
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                text: Commons.I18n.formatNumber(root.yearDonePercent) + "%"
                color: root.contentForeground
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.bodySmall
              }

              Rectangle {
                id: yearTrack
                visible: root.showYearProgress && !root.editingLife
                anchors.left: yearLabel.right
                anchors.right: yearPercent.left
                anchors.leftMargin: Style.space(12)
                anchors.rightMargin: Style.space(12)
                anchors.verticalCenter: parent.verticalCenter
                height: Style.space(6)
                radius: Style.cornerRadius > 0 ? height / 2 : 0
                color: Qt.rgba(root.contentForeground.r, root.contentForeground.g, root.contentForeground.b, 0.12)

                Rectangle {
                  width: Math.round(parent.width * root.yearDone)
                  height: parent.height
                  radius: parent.radius
                  color: Style.selectedStateColor(root.contentForeground, Color.accent)

                  Behavior on width { NumberAnimation { duration: Style.duration(160); easing.type: Easing.OutCubic } }
                }
              }
            }
          }

          // ---- Memento mori. Only here once someone has gone looking and
          //      given an age; the same rail as the year above it, measured
          //      against a nominal lifetime.
          Item {
            visible: !root.settingsOpen && root.showYearProgress && root.birthYear > 0
            width: parent.width
            height: visible ? lifeBlock.height : 0

            Item {
              id: lifeBlock
              anchors.horizontalCenter: parent.horizontalCenter
              width: gridColumn.width
              height: Math.max(lifeLabel.implicitHeight, Style.space(10))

              Text {
                id: lifeLabel
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: strings.t("panel.life")
                color: Qt.darker(root.contentForeground, 1.5)
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.bodySmall
                font.letterSpacing: 1
              }

              Text {
                id: lifePercent
                textFormat: Text.PlainText
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                text: Commons.I18n.formatNumber(root.lifeDonePercent) + "%"
                color: root.contentForeground
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.bodySmall
              }

              Rectangle {
                anchors.left: lifeLabel.right
                anchors.right: lifePercent.left
                anchors.leftMargin: Style.space(12)
                anchors.rightMargin: Style.space(12)
                anchors.verticalCenter: parent.verticalCenter
                height: Style.space(6)
                radius: Style.cornerRadius > 0 ? height / 2 : 0
                color: Qt.rgba(root.contentForeground.r, root.contentForeground.g, root.contentForeground.b, 0.12)

                Rectangle {
                  width: Math.round(parent.width * root.lifeDone)
                  height: parent.height
                  radius: parent.radius
                  color: Style.selectedStateColor(root.contentForeground, Color.accent)

                  Behavior on width { NumberAnimation { duration: Style.duration(160); easing.type: Easing.OutCubic } }
                }
              }

              TapHandler {
                onDoubleTapped: root.clearLife()
              }

              MouseArea {
                id: lifeMouse
                anchors.fill: parent
                hoverEnabled: true
                acceptedButtons: Qt.NoButton

                PanelToolTip {
                  visible: lifeMouse.containsMouse
                  text: strings.t("panel.mementoMori")
                  fontFamily: root.contentFontFamily
                }
              }
            }
          }

          // ---- Month grid: week numbers down a gutter on the left, then
          //      the seven day columns. Always six rows, so the popup is
          //      exactly as tall in February as it is in August.
          Item {
            visible: !root.settingsOpen
            width: parent.width
            height: gridColumn.y + gridColumn.height

            WheelHandler {
              onWheel: function(event) {
                // Horizontal wheels and touchpad side-scrolls report y === 0;
                // without this they would every one read as "next month".
                if (event.angleDelta.y === 0) return
                root.moveMonth(event.angleDelta.y > 0 ? -1 : 1)
              }
            }

            Column {
              id: gridColumn
              // The meter above is a solid rule; the grid needs room to
              // read as its own block rather than hanging off it.
              y: Style.space(18)
              anchors.horizontalCenter: parent.horizontalCenter
              spacing: Style.space(3)

              Row {
                id: headerRow
                spacing: root.cellSpacing

                // The week-number heading doubles as the week-start toggle.
                // It is the one control in the panel whose meaning is not
                // self-evident, so it carries a tooltip naming the day the
                // click will switch to.
                Rectangle {
                  width: root.weekColumnWidth
                  height: Style.space(16)
                  radius: Style.cornerRadius
                  color: weekStartMouse.containsMouse
                    ? Style.hoverFillFor(root.contentForeground, Color.accent)
                    : "transparent"

                  Text {
                    anchors.centerIn: parent
                    text: strings.t("panel.weekHeading")
                    color: weekStartMouse.containsMouse
                      ? Style.hoverStateColor(root.contentForeground, Color.accent)
                      : Qt.darker(root.contentForeground, 1.9)
                    font.family: root.contentFontFamily
                    font.pixelSize: Style.font.caption
                    font.letterSpacing: 1
                    font.bold: true
                  }

                  MouseArea {
                    id: weekStartMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.toggleWeekStart()
                  }

                  PanelToolTip {
                    visible: weekStartMouse.containsMouse
                    text: strings.t("panel.startWeeksOn").arg(root.nextWeekStartLabel)
                    fontFamily: root.contentFontFamily
                  }
                }

                Item {
                  width: root.gutterWidth
                  height: Style.space(16)
                }

                Repeater {
                  model: root.weekdays

                  Text {
                    textFormat: Text.PlainText
                    required property var modelData
                    width: root.cellWidth
                    height: Style.space(16)
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                    text: root.weekdayLabel(modelData)
                    color: Qt.darker(root.contentForeground, 1.5)
                    font.family: root.contentFontFamily
                    font.pixelSize: Style.font.caption
                    font.letterSpacing: 1
                    font.bold: true
                  }
                }
              }

              Repeater {
                model: root.weeks

                Row {
                  required property var modelData
                  spacing: root.cellSpacing

                  Text {
                    textFormat: Text.PlainText
                    width: root.weekColumnWidth
                    height: root.cellHeight
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                    text: Commons.I18n.formatNumber(modelData.week)
                    color: Qt.darker(root.contentForeground, 1.9)
                    font.family: root.contentFontFamily
                    font.pixelSize: Style.font.caption
                  }

                  Item {
                    width: root.gutterWidth
                    height: root.cellHeight
                  }

                  Repeater {
                    model: modelData.days

                    Rectangle {
                      id: dayCell
                      required property var modelData

                      readonly property bool selected: modelData.key === root.selectedDayKey

                      width: root.cellWidth
                      height: root.cellHeight
                      radius: Style.cornerRadius
                      // Today is outlined, not filled: a lit-up block shouts
                      // over a grid this quiet. The selected day gets a faint
                      // wash instead, so the two marks never compete.
                      color: dayCell.selected
                        ? Qt.rgba(root.contentForeground.r, root.contentForeground.g, root.contentForeground.b, 0.10)
                        : "transparent"
                      border.width: modelData.today ? Style.spacing.hairline : 0
                      border.color: Style.normalBorderFor(root.contentForeground, Color.accent)

                      Text {
                        id: dayNumber
                        textFormat: Text.PlainText
                        anchors.centerIn: parent
                        // Lifted just enough to clear the dots, and only on
                        // days that have any, so an empty month does not
                        // shift under the cursor.
                        anchors.verticalCenterOffset: modelData.hasEvent ? -Style.space(3) : 0
                        text: Commons.I18n.formatNumber(modelData.day)
                        color: modelData.inMonth
                          ? (modelData.weekend ? Qt.darker(root.contentForeground, 1.45) : root.contentForeground)
                          : Qt.darker(root.contentForeground, 2.2)
                        font.family: root.contentFontFamily
                        font.pixelSize: Style.font.body
                        font.bold: modelData.today
                      }

                      Row {
                        anchors.horizontalCenter: parent.horizontalCenter
                        anchors.top: dayNumber.bottom
                        anchors.topMargin: Style.space(1)
                        spacing: Style.space(1)
                        visible: dayCell.modelData.hasEvent

                        Repeater {
                          model: dayCell.modelData.dots

                          Rectangle {
                            required property var modelData
                            width: Style.space(3)
                            height: width
                            radius: width / 2
                            color: modelData
                            opacity: dayCell.modelData.inMonth ? 0.9 : 0.4
                          }
                        }
                      }

                      TapHandler {
                        onTapped: root.selectDay(dayCell.modelData.key)
                      }
                    }
                  }
                }
              }
            }

            // Hairline down the week-number gutter, drawn only beside the
            // day rows so it does not cut through the header band. Placed
            // by x, so it follows the rows to the right edge when mirrored.
            Rectangle {
              readonly property real gutterOffset: root.weekColumnWidth + root.cellSpacing + Math.round((root.gutterWidth - width) / 2)
              x: LayoutMirroring.enabled
                ? gridColumn.x + gridColumn.width - gutterOffset - width
                : gridColumn.x + gutterOffset
              y: gridColumn.y + headerRow.height + gridColumn.spacing
              width: Style.spacing.hairline
              height: gridColumn.height - headerRow.height - gridColumn.spacing
              color: root.contentForeground
              opacity: 0.1
            }
          }

          // ---- Month stepping, spanning the grid it drives. The chevrons
          //      sit on the grid's outer bounds, the same edges the year
          //      rail above uses, so the row reads as the panel's other
          //      full-width rail instead of a cluster floating in space.
          //      The label is centered and fixed-width, so it holds still
          //      from "MAY" to "SEPTEMBER".
          Item {
            visible: !root.settingsOpen
            width: parent.width
            height: monthNav.height

            Item {
              id: monthNav
              anchors.horizontalCenter: parent.horizontalCenter
              width: gridColumn.width
              height: monthLabel.implicitHeight + Style.space(10)

              Text {
                id: monthLabel
                textFormat: Text.PlainText
                anchors.horizontalCenter: parent.horizontalCenter
                anchors.verticalCenter: parent.verticalCenter
                // Fixed width so the chevrons hold still between a
                // "MAY 2026" and a "SEPTEMBER 2026".
                width: Style.space(130)
                horizontalAlignment: Text.AlignHCenter
                text: root.monthYearLabel.toUpperCase()
                color: Qt.darker(root.contentForeground, 1.4)
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.body
                font.letterSpacing: 1
              }

              PanelActionButton {
                // Pulled out by the button's own padding so the glyph, not
                // its hit box, lines up with the "2026" on the year rail.
                anchors.left: parent.left
                anchors.leftMargin: -Style.space(8)
                anchors.verticalCenter: parent.verticalCenter
                // Mirrored layouts put "previous" on the right, so it points right.
                iconText: Commons.I18n.rightToLeft ? "󰅂" : "󰅁"
                tooltipText: strings.t("panel.previousMonth")
                foreground: root.contentForeground
                fontFamily: root.contentFontFamily
                onClicked: root.moveMonth(-1)
              }

              PanelActionButton {
                anchors.right: parent.right
                anchors.rightMargin: -Style.space(8)
                anchors.verticalCenter: parent.verticalCenter
                iconText: Commons.I18n.rightToLeft ? "󰅁" : "󰅂"
                tooltipText: strings.t("panel.nextMonth")
                foreground: root.contentForeground
                fontFamily: root.contentFontFamily
                onClicked: root.moveMonth(1)
              }
            }
          }

          // ---- The selected day's agenda. Headed by its own date, because
          //      the selection survives stepping to another month and an
          //      undated list would then be a quiet lie.
          Column {
            visible: !root.settingsOpen
            width: gridColumn.width
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: Style.space(4)

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: root.selectedDateLabel.toUpperCase()
              color: Qt.darker(root.contentForeground, 1.4)
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.caption
              font.letterSpacing: 1
              font.bold: true
            }

            Repeater {
              model: root.selectedEvents

              // The hover wash lives on this wrapper, never inside the Row. A
              // Row lays out every visible child, so an anchored background
              // added as a Row child fights the layout and ejects the content.
              Rectangle {
                id: eventRow
                required property var modelData

                readonly property string meetingUrl: Model.meetingUrlFor(modelData)
                readonly property bool declined: Model.isDeclined(modelData)
                // Only around the actual time. A Join button on next week's
                // meeting is noise that dilutes the one that matters.
                readonly property bool joinable: Model.isJoinableNow(modelData, root.nowTick.getTime(), root.todayKey)

                width: gridColumn.width
                height: eventBody.height + Style.space(2)
                radius: Style.cornerRadius
                color: "transparent"

                Rectangle {
                  id: joinButton
                  visible: eventRow.joinable
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  width: joinLabel.implicitWidth + Style.space(8)
                  height: joinLabel.implicitHeight + Style.space(3)
                  radius: height / 2
                  color: joinHover.hovered
                    ? Style.selectedStateColor(root.contentForeground, Color.accent)
                    : "transparent"
                  border.width: Style.spacing.hairline
                  border.color: joinHover.hovered
                    ? "transparent"
                    : Qt.darker(root.contentForeground, 2.0)

                  HoverHandler {
                    id: joinHover
                    cursorShape: Qt.PointingHandCursor
                  }

                  // Its own handler, declared on the button, so the grab
                  // happens here and the row's opener does not also fire.
                  TapHandler {
                    gesturePolicy: TapHandler.ReleaseWithinBounds
                    onTapped: root.openMeeting(eventRow.modelData)
                  }

                  Text {
                    id: joinLabel
                    anchors.centerIn: parent
                    text: strings.t("panel.join")
                    color: joinHover.hovered ? Color.background : Qt.darker(root.contentForeground, 1.4)
                    font.family: root.contentFontFamily
                    font.pixelSize: Style.font.caption
                  }
                }

                Row {
                  id: eventBody
                  anchors.left: parent.left
                  anchors.right: eventRow.joinable ? joinButton.left : parent.right
                  anchors.rightMargin: eventRow.joinable ? Style.space(3) : 0
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(4)

                Rectangle {
                  width: Style.space(2)
                  height: eventLines.height
                  radius: width / 2
                  color: eventRow.declined
                    ? Qt.darker(eventRow.modelData.color, 2.2)
                    : eventRow.modelData.color
                }

                Text {
                  width: Style.space(58)
                  text: eventRow.modelData.allDay
                    ? strings.t("panel.allDay")
                    : eventRow.modelData.continuation
                      ? strings.t("panel.ongoing")
                      : root.labelLocale.toString(new Date(eventRow.modelData.start), root.eventTimeFormat)
                  color: Qt.darker(root.contentForeground, eventRow.declined ? 2.2 : 1.5)
                  font.family: root.contentFontFamily
                  font.pixelSize: Style.font.bodySmall
                  font.strikeout: eventRow.declined
                }

                Column {
                  id: eventLines
                  width: eventBody.width - Style.space(68)
                  spacing: Style.space(1)

                  Text {
                    width: parent.width
                    text: eventRow.modelData.title
                    textFormat: Text.PlainText
                    color: eventRow.declined
                      ? Qt.darker(root.contentForeground, 2.0)
                      : root.contentForeground
                    font.family: root.contentFontFamily
                    font.pixelSize: Style.font.bodySmall
                    font.strikeout: eventRow.declined
                    elide: Text.ElideRight
                  }

                  Text {
                    width: parent.width
                    visible: text !== ""
                    text: eventRow.declined ? strings.t("panel.declined") : eventRow.modelData.location
                    textFormat: Text.PlainText
                    color: Qt.darker(root.contentForeground, 1.9)
                    font.family: root.contentFontFamily
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                  }
                }
                }
              }
            }

            // An empty day and a sync that never ran look identical unless
            // we say which one it is.
            Text {
              id: emptyState
              width: parent.width
              visible: root.selectedEvents.length === 0
              color: Qt.darker(root.contentForeground, 1.9)
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
              textFormat: Text.PlainText

              text: root.caldirMissing
                ? strings.t("panel.syncMissing")
                : root.exportError !== ""
                ? strings.t(root.pullFailed ? "panel.pullFailed" : "panel.exportFailed").arg(root.exportError)
                : root.syncState === "missing"
                  ? strings.t("panel.syncMissing")
                  : root.syncState === "version"
                    ? strings.t("panel.syncVersion")
                    : root.syncState === "stale"
                      ? strings.t("panel.syncStale")
                      : strings.t("panel.nothingScheduled")
            }

          }

          // ---- Settings, shown in place of the grid. Everything it changes
          //      is owned by this panel and persisted to shell.json here, so
          //      the view stays a pure read-and-emit surface.
          SettingsView {
            visible: root.settingsOpen
            width: gridColumn.width
            anchors.horizontalCenter: parent.horizontalCenter

            foreground: root.contentForeground
            fontFamily: root.contentFontFamily

            calendars: root.knownCalendars
            hiddenCalendars: root.hiddenCalendars
            showYearProgress: root.showYearProgress
            hideDeclined: root.hideDeclined
            syncCalendars: root.syncCalendars
            weekStartsMonday: root.weekStart === 1
            announceLeadMinutes: root.setting("announceLeadMinutes", 15)

            syncState: root.syncState
            exportError: root.exportError
            pullFailed: root.pullFailed
            caldirMissing: root.caldirMissing
            eventCount: root.eventDoc && root.eventDoc.events ? root.eventDoc.events.length : 0
            sourceLabel: root.eventDoc ? String(root.eventDoc.source || "") : ""
            syncedAt: root.syncedAtLabel

            onCalendarToggled: function(calendarId) { root.toggleCalendar(calendarId) }
            onYearProgressToggled: root.toggleYearProgress()
            onHideDeclinedToggled: root.toggleHideDeclined()
            onSyncCalendarsToggled: root.toggleSyncCalendars()
            onWeekStartToggled: root.toggleWeekStart()
            onLeadMinutesPicked: function(minutes) { root.setAnnounceLeadMinutes(minutes) }
          }
        }
        }

        Rectangle {
          Layout.fillHeight: true
          Layout.preferredWidth: Style.spacing.hairline
          color: root.contentForeground
          opacity: 0.12
        }

        NotificationHistory {
          id: notificationHistory
          bar: root.bar
          Layout.fillWidth: true
          Layout.fillHeight: true
          Layout.preferredWidth: Style.space(380)
          Layout.minimumWidth: Style.space(220)
          notificationService: {
            if (!root.bar || !root.bar.shell || typeof root.bar.shell.firstPartyServiceFor !== "function")
              return null
            var _services = root.bar.shell.services
            return root.bar.shell.firstPartyServiceFor("omarchy.notifications")
          }
          foreground: root.contentForeground
          fontFamily: root.contentFontFamily
          onNotificationActivated: root.close()
        }
      }
    }
  }
}
