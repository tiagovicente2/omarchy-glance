import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Effects
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "NotificationSafety.js" as Safety

Item {
  id: root

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  property var bar: null
  property var notificationService: null
  property color foreground: Commons.Color.foreground
  property string fontFamily: Style.font.family
  readonly property color dimForeground: Qt.darker(foreground, 1.4)
  readonly property color borderColor: Style.normalBorderFor(foreground, Commons.Color.accent)
  readonly property color hoverColor: Style.hoverFillFor(foreground, Commons.Color.accent)
  readonly property int cardRadius: notificationService && notificationService.cornerRadius !== undefined
    ? Number(notificationService.cornerRadius)
    : Style.cornerRadius

  // Capability checks: when running with Omarchy 4.6's live Service.qml,
  // entries, actions, DND, and dismissal bind directly in-process; when
  // notificationService is null or a narrow DND proxy (standalone/tests or
  // scoped plugin facade), fall back cleanly to disk/IPC.
  readonly property bool hasNativeEntries: Safety.hasNativeEntryStore(notificationService)
  readonly property bool hasNativeDnd: Safety.hasNativeDndControl(notificationService)
  readonly property bool hasNativeActions: !!notificationService
    && typeof notificationService.actionsOf === "function"
    && typeof notificationService.invokeAction === "function"

  property bool fallbackDnd: false
  readonly property bool doNotDisturb: hasNativeDnd
    ? notificationService.doNotDisturb === true
    : fallbackDnd
  property int serviceRefsRevision: 0
  property bool syncingFromService: false

  readonly property string stateHome: Quickshell.env("XDG_STATE_HOME") || ((Quickshell.env("HOME") || "") + "/.local/state")
  readonly property string glanceStateDir: stateHome + "/omarchy-glance"
  readonly property string thumbsDir: glanceStateDir + "/thumbs"
  readonly property string historyDir: (Quickshell.env("HOME") || "") + "/.local/state/omarchy/notifications/history"
  readonly property string popupDir: (Quickshell.env("HOME") || "") + "/.local/state/omarchy/notifications"
  readonly property string imagesDir: (Quickshell.env("HOME") || "") + "/.local/state/omarchy/notifications/images"

  readonly property string unreadBinPath: Qt.resolvedUrl("bin/glance-unread").toString().replace(/^file:\/\//, "")
  readonly property string thumbBinPath: Qt.resolvedUrl("bin/glance-thumb").toString().replace(/^file:\/\//, "")

  // Video path -> cached thumbnail file URL, filled in by glance-thumb.
  property var videoThumbs: ({})
  property var pendingThumbFiles: []
  property string thumbInput: ""
  // Verified regular local files checked by historyLoader, fileVerifier, or glance-thumb.
  property var verifiedFiles: ({})
  // Candidate paths already checked by fileVerifier so missing/non-regular paths are not re-probed.
  property var checkedFiles: ({})
  property var pendingVerifyPaths: []
  property string verifyInput: ""
  // Raw media references per key for in-place updates once fileVerifier confirms a file.
  property var rawEntriesByKey: ({})
  // The last loader payload or native signature. A reload that returns the same
  // data keeps the list as it is, so delegates and decoded previews are not rebuilt.
  property string lastHistoryPayload: ""
  // In-memory tombstone mirror so immediate reloads do not resurrect dismissed
  // entries before glance-unread finishes writing tombstone.json.
  property double localClearedBefore: 0
  property var localDismissedKeys: ({})

  signal notificationActivated()

  // Arrow keys navigate this list while the panel is open.
  property bool cursorActive: false
  property int cursorIndex: -1

  ListModel { id: historyModel }

  // Persistent unread tracking
  PersistentProperties {
    id: localState
    reloadableId: "omarchy-glance-notifications"
    property double lastSeen: 0
  }

  property double readMark: 0
  property double nowMs: Date.now()

  property bool discardPendingResults: false
  property bool reloadPending: false
  property int loadGeneration: 0
  property int activeLoadGeneration: 0

  function isTombstoned(key, stamp) {
    if (!Safety.isValidKey(key)) return true
    if (localDismissedKeys[key] === true) return true
    if (localClearedBefore > 0 && Number(stamp || 0) <= localClearedBefore) return true
    return false
  }

  function currentTombstone() {
    return {
      clearedBefore: root.localClearedBefore,
      dismissedKeys: Object.keys(root.localDismissedKeys)
    }
  }

  function applyTombstoneText(raw) {
    var tb = Safety.normalizeTombstone(raw)
    var changed = false
    if (tb.clearedBefore > root.localClearedBefore) {
      root.localClearedBefore = tb.clearedBefore
      changed = true
    }
    var nextKeys = Object.assign({}, root.localDismissedKeys)
    for (var i = 0; i < tb.dismissedKeys.length; i++) {
      var k = tb.dismissedKeys[i]
      if (nextKeys[k] !== true) {
        nextKeys[k] = true
        changed = true
      }
    }
    if (changed) {
      root.localDismissedKeys = nextKeys
      if (root.hasNativeEntries) {
        root.lastHistoryPayload = ""
        root.syncFromService()
      }
    }
  }

  function applyQuietText(raw) {
    var parsed = Safety.parseQuietState(raw)
    root.fallbackDnd = parsed ? parsed.dnd === true : false
  }

  function toggleDoNotDisturb() {
    var next = !root.doNotDisturb
    if (root.hasNativeDnd) {
      root.notificationService.setDoNotDisturb(next)
      return
    }
    root.fallbackDnd = next
    Quickshell.execDetached(["omarchy-shell", "-q", "notifications", "setDnd", next ? "on" : "off"])
  }

  function isAllowedThumbPath(path) {
    var safe = Safety.localImagePath(path)
    if (!safe || !Safety.isImageFile(safe)) return false
    return safe.indexOf(root.thumbsDir + "/") === 0
  }

  function refresh() {
    discardPendingResults = false
    nowMs = Date.now()
    root.deactivateCursor()

    readMark = Number(localState.lastSeen || 0)
    localState.lastSeen = nowMs
    Quickshell.execDetached(["bash", "-c",
      "unreadbin=\"$1\"; stamp=\"$2\"\n" +
      "[[ -x $unreadbin ]] && \"$unreadbin\" mark-seen \"$stamp\" >/dev/null 2>&1 || true",
      "--", unreadBinPath, String(Math.floor(nowMs))])
    reload()
  }

  function syncFromService() {
    if (!Safety.hasNativeEntryStore(root.notificationService) || root.syncingFromService) return
    root.syncingFromService = true
    loadGeneration += 1
    reloadPending = false
    try {
      var svc = root.notificationService
      var live = Array.isArray(svc.liveEntries) ? svc.liveEntries : []
      var hist = typeof svc.currentHistory === "function"
        ? svc.currentHistory()
        : (Array.isArray(svc.historyEntries) ? svc.historyEntries : [])
      var entries = Safety.collectNotificationEntries(live, hist, root.currentTombstone(), Safety.MAX_HISTORY_ENTRIES)
      var signature = Safety.entriesSignature(entries, root.dayOf)
      if (signature === root.lastHistoryPayload
          && (entries.length === 0 ? historyModel.count === 0 : historyModel.count > 0)) {
        return
      }
      root.lastHistoryPayload = signature

      var verifiedMap = Object.assign({}, root.verifiedFiles)
      var rawByKey = ({})
      var videoFiles = []
      historyModel.clear()

      for (var i = 0; i < entries.length; i++) {
        var entry = entries[i]
        rawByKey[entry.key] = {
          image: entry.image,
          preview: entry.preview,
          file: entry.file,
          execArgv: entry.execArgv,
          exec: entry.exec
        }

        var fileSrc = Safety.extractMediaFilePath(entry.file || entry.execArgv || entry.exec)
        if (fileSrc && verifiedMap[fileSrc] !== true) fileSrc = ""

        var previewSrc = Safety.verifiedLocalImageUrl(entry.preview, verifiedMap)
        if (!previewSrc && fileSrc) {
          if (!Safety.isVideoFile(fileSrc)) {
            previewSrc = Safety.verifiedLocalImageUrl(fileSrc, verifiedMap)
          } else if (root.videoThumbs[fileSrc]) {
            var thumbPath = Safety.localImagePath(root.videoThumbs[fileSrc])
            if (thumbPath && root.isAllowedThumbPath(thumbPath)) {
              verifiedMap[thumbPath] = true
              previewSrc = Safety.localImageUrl(thumbPath)
            }
          } else if (videoFiles.indexOf(fileSrc) === -1) {
            videoFiles.push(fileSrc)
          }
        }

        var safeImageUrl = Safety.verifiedLocalImageUrl(entry.image, verifiedMap)

        historyModel.append({
          key: entry.key,
          id: entry.id,
          originalId: entry.originalId,
          isLive: entry.isLive === true,
          senderPid: entry.senderPid,
          source: entry.source,
          app: entry.app,
          appIcon: entry.appIcon,
          summary: entry.summary,
          body: entry.body,
          image: safeImageUrl,
          preview: previewSrc,
          file: fileSrc,
          glyph: entry.glyph,
          exec: "",
          execArgv: entry.execArgv,
          execActions: entry.execActions,
          urgency: entry.urgency,
          timestamp: entry.timestamp,
          day: dayOf(entry.timestamp)
        })
      }

      root.verifiedFiles = verifiedMap
      root.rawEntriesByKey = rawByKey
      root.clampCursor()
      root.requestThumbs(videoFiles)

      var candidates = Safety.extractMediaCandidates(entries)
      var unverified = []
      for (var c = 0; c < candidates.length; c++) {
        var cand = candidates[c]
        if (verifiedMap[cand] !== true && root.checkedFiles[cand] !== true) {
          unverified.push(cand)
        }
      }
      if (unverified.length > 0) root.requestFileVerification(unverified)
    } finally {
      root.syncingFromService = false
    }
  }

  function reload() {
    if (Safety.hasNativeEntryStore(root.notificationService)) {
      root.syncFromService()
      return
    }
    if (historyLoader.running) {
      reloadPending = true
      return
    }
    discardPendingResults = false
    loadGeneration += 1
    activeLoadGeneration = loadGeneration
    historyLoader.command = ["bash", "-c",
      "popup=\"$1\"; hist=\"$2\"; glance_state=\"$3\"\n" +
      "umask 077\n" +
      "have_rp=0; enable -f /usr/lib/bash/realpath realpath 2>/dev/null && have_rp=1\n" +
      "scratch_root=\"$glance_state/tmp\"\n" +
      "[[ -d $glance_state && ! -L $glance_state && ! -L $scratch_root ]] && mkdir -p -m 700 -- \"$scratch_root\" 2>/dev/null\n" +
      "[[ -d $scratch_root && ! -L $scratch_root ]] || scratch_root=\"${XDG_RUNTIME_DIR:-/tmp}\"\n" +
      "work=$(mktemp -d \"$scratch_root/.load.XXXXXX\") || exit 0\n" +
      "trap 'rm -rf -- \"$work\"' EXIT\n" +
      "files=()\n" +
      "if [[ -d \"$popup\" && ! -L \"$popup\" ]]; then\n" +
      "  for fixed in \"$popup/live.json\" \"$popup/history.json\"; do\n" +
      "    if [[ -f \"$fixed\" && ! -L \"$fixed\" && -s \"$fixed\" ]]; then\n" +
      "      sz=$(stat -c %s -- \"$fixed\" 2>/dev/null || echo 0)\n" +
      "      (( sz > 0 && sz <= 5242880 )) && files+=(\"$fixed\")\n" +
      "    fi\n" +
      "  done\n" +
      "  while IFS= read -r f; do\n" +
      "    [[ -n \"$f\" && ! -L \"$f\" && -s \"$f\" ]] || continue\n" +
      "    sz=$(stat -c %s -- \"$f\" 2>/dev/null || echo 0)\n" +
      "    (( sz > 0 && sz <= 5242880 )) && files+=(\"$f\")\n" +
      "  done < <(find \"$popup\" -maxdepth 1 -type f -name '*.json' ! -name 'live.json' ! -name 'history.json' ! -name 'quiet.json' 2>/dev/null)\n" +
      "fi\n" +
      "if [[ -d \"$hist\" && ! -L \"$hist\" ]]; then\n" +
      "  while IFS= read -r f; do\n" +
      "    [[ -n \"$f\" && ! -L \"$f\" && -s \"$f\" ]] || continue\n" +
      "    sz=$(stat -c %s -- \"$f\" 2>/dev/null || echo 0)\n" +
      "    (( sz > 0 && sz <= 5242880 )) && files+=(\"$f\")\n" +
      "  done < <(find \"$hist\" -maxdepth 1 -type f -name '*.json' ! -name 'live.json' ! -name 'history.json' ! -name 'quiet.json' 2>/dev/null)\n" +
      "fi\n" +
      "valid_files=()\n" +
      "for f in \"${files[@]}\"; do\n" +
      "  jq -e . \"$f\" >/dev/null 2>&1 && valid_files+=(\"$f\")\n" +
      "done\n" +
      "if (( ${#valid_files[@]} == 0 )); then\n" +
      "  printf '{\"entries\":[],\"verifiedFiles\":[]}\\n'\n" +
      "  exit 0\n" +
      "fi\n" +
      "printf '%s\\n' '{\"clearedBefore\":0,\"dismissedKeys\":[]}' > \"$work/tomb.json\"\n" +
      "if [[ -n \"$glance_state\" && -d \"$glance_state\" && ! -L \"$glance_state\" && -f \"$glance_state/tombstone.json\" && ! -L \"$glance_state/tombstone.json\" ]]; then\n" +
      "  tsz=$(stat -c %s -- \"$glance_state/tombstone.json\" 2>/dev/null || echo 0)\n" +
      "  if (( tsz > 0 && tsz <= 262144 )); then\n" +
      "    tc=$(jq -c 'if type == \"object\" then {clearedBefore: ((.clearedBefore // 0) | if type == \"number\" and isfinite and . >= 0 then floor else 0 end), dismissedKeys: ((.dismissedKeys // []) | if type == \"array\" then map(select(type == \"string\" and test(\"^[A-Za-z0-9_-]{1,120}$\"))) | .[-500:] else [] end)} else {clearedBefore:0,dismissedKeys:[]} end' \"$glance_state/tombstone.json\" 2>/dev/null || true)\n" +
      "    [[ -n \"$tc\" ]] && printf '%s\\n' \"$tc\" > \"$work/tomb.json\"\n" +
      "  fi\n" +
      "fi\n" +
      "jq -c -s --slurpfile tombs \"$work/tomb.json\" '\n" +
      "  def to_entries:\n" +
      "    if type == \"array\" then .[]\n" +
      "    elif type == \"object\" then .\n" +
      "    else empty\n" +
      "    end;\n" +
      "  def valid_key:\n" +
      "    type == \"string\" and test(\"^[A-Za-z0-9_-]{1,120}$\");\n" +
      "  ($tombs[0] // {}) as $tomb\n" +
      "  | ($tomb.clearedBefore // 0) as $cleared\n" +
      "  | ($tomb.dismissedKeys // []) as $dismissed\n" +
      "  | [\n" +
      "      .[]?\n" +
      "      | to_entries\n" +
      "      | select(type == \"object\")\n" +
      "      | select(.key or .id or .originalId or .ts or .timestamp)\n" +
      "      | .timestamp = (\n" +
      "          if (.timestamp | type) == \"number\" and (.timestamp | isfinite) then (.timestamp | floor)\n" +
      "          elif (.ts | type) == \"number\" and (.ts | isfinite) then ((.ts * 1000) | floor)\n" +
      "          else 0\n" +
      "          end\n" +
      "        )\n" +
      "      | (if has(\"key\") and .key != null then .key\n" +
      "         else \"\\(.timestamp)-\\(.originalId // .id // 0)\"\n" +
      "         end) as $k\n" +
      "      | select($k | valid_key)\n" +
      "      | .key = $k\n" +
      "      | select($cleared <= 0 or .timestamp > $cleared)\n" +
      "      | select(($dismissed | index($k)) == null)\n" +
      "    ]\n" +
      "  | unique_by(.key)\n" +
      "  | sort_by(.timestamp)\n" +
      "  | reverse\n" +
      "  | .[0:30]\n" +
      "' \"${valid_files[@]}\" > \"$work/entries.json\" 2>/dev/null || printf '[]\\n' > \"$work/entries.json\"\n" +
      "[[ -s $work/entries.json ]] || printf '[]\\n' > \"$work/entries.json\"\n" +
      "urldecode() {\n" +
      "  local s=\"$1\" out=\"\" hex byte val\n" +
      "  while [[ $s =~ ^([^%]*)%([0-9A-Fa-f]{2})(.*)$ ]]; do\n" +
      "    out+=\"${BASH_REMATCH[1]}\"\n" +
      "    hex=\"${BASH_REMATCH[2]}\"\n" +
      "    val=$((16#$hex))\n" +
      "    if (( val < 32 || val == 127 || (val >= 128 && val <= 159) )); then return 1; fi\n" +
      "    printf -v byte \"\\\\x$hex\"\n" +
      "    out+=\"$byte\"\n" +
      "    s=\"${BASH_REMATCH[3]}\"\n" +
      "  done\n" +
      "  [[ $s == *%* ]] && return 1\n" +
      "  REPLY=\"$out$s\"\n" +
      "}\n" +
      "check_local_regular_file() {\n" +
      "  local p=\"$1\"\n" +
      "  p=\"${p#\"${p%%[![:space:]]*}\"}\"\n" +
      "  p=\"${p%\"${p##*[![:space:]]}\"}\"\n" +
      "  [[ -n \"$p\" && ${#p} -le 3072 ]] || return 1\n" +
      "  [[ \"$p\" == image://icon/* ]] && p=\"${p#image://icon/}\"\n" +
      "  if [[ \"${p,,}\" == file://* ]]; then\n" +
      "    [[ \"${p,,}\" == file:///* && \"$p\" != *[?#]* ]] || return 1\n" +
      "    urldecode \"${p:7}\" || return 1\n" +
      "    p=\"$REPLY\"\n" +
      "  fi\n" +
      "  [[ -n \"$p\" && ${#p} -le 1024 && \"$p\" == /* && \"$p\" != *[[:cntrl:]]* ]] || return 1\n" +
      "  [[ \"$p\" != *//* && \"$p\" != */ ]] || return 1\n" +
      "  local segs seg\n" +
      "  IFS=/ read -ra segs <<< \"${p:1}\"\n" +
      "  for seg in \"${segs[@]}\"; do\n" +
      "    [[ -n \"$seg\" && \"$seg\" != \".\" && \"$seg\" != \"..\" ]] || return 1\n" +
      "  done\n" +
      "  [[ ! \"$p\" =~ ^/(proc|sys|dev)(/|$) ]] || return 1\n" +
      "  if [[ \"$p\" =~ ^/(var/)?run(/|$) ]] && [[ ! \"$p\" =~ ^/run/user/[0-9]+/. ]]; then return 1; fi\n" +
      "  [[ -f \"$p\" && -r \"$p\" ]] || return 1\n" +
      "  local rp\n" +
      "  if (( have_rp )); then\n" +
      "    local -a rpa=()\n" +
      "    realpath -c -q -a rpa -- \"$p\" 2>/dev/null || return 1\n" +
      "    rp=${rpa[0]:-}\n" +
      "  else\n" +
      "    rp=$(command realpath -e -- \"$p\" 2>/dev/null) || return 1\n" +
      "  fi\n" +
      "  [[ -n $rp ]] || return 1\n" +
      "  [[ -f \"$rp\" && -r \"$rp\" ]] || return 1\n" +
      "  [[ ! \"$rp\" =~ ^/(proc|sys|dev)(/|$) ]] || return 1\n" +
      "  if [[ \"$rp\" =~ ^/(var/)?run(/|$) ]] && [[ ! \"$rp\" =~ ^/run/user/[0-9]+/. ]]; then return 1; fi\n" +
      "  REPLY=\"$p\"\n" +
      "}\n" +
      ": > \"$work/verified.txt\"\n" +
      "while IFS= read -r cand; do\n" +
      "  [[ -n \"$cand\" ]] || continue\n" +
      "  if check_local_regular_file \"$cand\"; then\n" +
      "    printf '%s\\n' \"$REPLY\" >> \"$work/verified.txt\"\n" +
      "  fi\n" +
      "done < <(\n" +
      "  jq -r '\n" +
      "    def exec_items:\n" +
      "      if type == \"array\" then .[]\n" +
      "      elif type == \"string\" then\n" +
      "        (if startswith(\"[\") then (fromjson? // [.]) else [.] end)\n" +
      "        | if type == \"array\" then .[] else empty end\n" +
      "      else empty\n" +
      "      end;\n" +
      "    .[]\n" +
      "    | (\n" +
      "        (.image // empty | strings),\n" +
      "        (.preview // empty | strings),\n" +
      "        (.file // empty | strings),\n" +
      "        (((.execArgv | exec_items), (.exec // empty | strings)) | strings |\n" +
      "          .,\n" +
      "          (\n" +
      "            gsub(\"(?i)https?://[^\\\\s\\\"'\\''\\\\r\\\\n]+\"; \" \")\n" +
      "            | (\n" +
      "                (scan(\"(?:^|\\\\s|--[a-z0-9_-]+=)([\\\"'\\''])((?i:file:///)(?!/)|/(?!/))([^\\\"'\\''\\\\r\\\\n]+?\\\\.(?i:jpe?g|png|webp|gif|mp4|mkv|webm|mov|avi))\\\\1(?=$|[\\\\s;])\") | .[1] + .[2]),\n" +
      "                (scan(\"(?:^|[\\\\s=])(((?i:file:///)(?!/)|/(?!/))[^\\\\s\\\"'\\''\\\\r\\\\n]+?\\\\.(?i:jpe?g|png|webp|gif|mp4|mkv|webm|mov|avi))(?=$|[\\\\s;])\") | .[0])\n" +
      "              )\n" +
      "          )\n" +
      "        )\n" +
      "      )\n" +
      "    | select(test(\"[\\r\\n]\") | not)\n" +
      "  ' \"$work/entries.json\" 2>/dev/null | awk '!seen[$0]++'\n" +
      ")\n" +
      "jq -cn --slurpfile e \"$work/entries.json\" --rawfile v \"$work/verified.txt\" \\\n" +
      "  '{entries: ($e[0] // []), verifiedFiles: ($v | split(\"\\n\") | map(select(length > 0)) | unique)}'",
      "--", popupDir, historyDir, glanceStateDir]
    historyLoader.running = true
  }

  function replaceHistory(raw) {
    if (Safety.hasNativeEntryStore(root.notificationService)) return
    if (discardPendingResults || activeLoadGeneration !== loadGeneration) return
    var payloadText = String(raw || "").trim()
    if (payloadText !== "" && payloadText === root.lastHistoryPayload && historyModel.count > 0) return
    root.lastHistoryPayload = payloadText
    historyModel.clear()
    var entries = []
    var verifiedMap = ({})
    var trimmed = String(raw || "").trim()
    if (trimmed) {
      try {
        var payload = JSON.parse(trimmed)
        if (payload && typeof payload === "object" && !Array.isArray(payload) && Array.isArray(payload.entries)) {
          entries = payload.entries
          if (Array.isArray(payload.verifiedFiles)) {
            for (var v = 0; v < payload.verifiedFiles.length; v++) {
              var vp = Safety.localImagePath(payload.verifiedFiles[v])
              if (vp) verifiedMap[vp] = true
            }
          }
        }
      } catch (parseErr) {
        console.warn("clock notifications: invalid history loader payload:", parseErr)
      }
    }
    root.verifiedFiles = verifiedMap

    var seenKeys = ({})
    var videoFiles = []
    for (var i = 0; i < entries.length && historyModel.count < Safety.MAX_HISTORY_ENTRIES; i++) {
      try {
        var entry = entries[i]
        if (!entry || typeof entry !== "object" || Array.isArray(entry)) continue
        var origId = Number(entry.originalId || entry.id || 0)
        if (!isFinite(origId) || origId < 0) origId = 0
        var stamp = Number(entry.timestamp || (entry.ts ? entry.ts * 1000 : 0) || 0)
        if (!isFinite(stamp) || stamp < 0) stamp = 0
        if (!stamp && typeof entry.key === "string") {
          var keyStamp = Number(entry.key.split("-")[0] || 0)
          if (isFinite(keyStamp) && keyStamp > 0) stamp = keyStamp
        }
        var key = Safety.resolveEntryKey(entry, stamp, origId)
        if (!key) continue
        if (root.isTombstoned(key, stamp)) continue
        if (seenKeys[key]) continue
        seenKeys[key] = true

        var fileSrc = Safety.extractMediaFilePath(entry.file || entry.execArgv || entry.exec)
        if (fileSrc && verifiedMap[fileSrc] !== true) fileSrc = ""

        var previewSrc = Safety.verifiedLocalImageUrl(entry.preview, verifiedMap)
        if (!previewSrc && fileSrc) {
          if (!Safety.isVideoFile(fileSrc)) {
            previewSrc = Safety.verifiedLocalImageUrl(fileSrc, verifiedMap)
          } else if (root.videoThumbs[fileSrc]) {
            var thumbPath = Safety.localImagePath(root.videoThumbs[fileSrc])
            if (thumbPath && root.isAllowedThumbPath(thumbPath)) {
              verifiedMap[thumbPath] = true
              previewSrc = Safety.localImageUrl(thumbPath)
            }
          } else if (videoFiles.indexOf(fileSrc) === -1) {
            videoFiles.push(fileSrc)
          }
        }

        var safeImageUrl = Safety.verifiedLocalImageUrl(entry.image, verifiedMap)
        var parsedArgv = Safety.parseExecArgv(entry.execArgv)
        var argvStr = parsedArgv
          ? JSON.stringify(parsedArgv)
          : (typeof entry.execArgv === "string" ? Safety.bounded(entry.execArgv, Safety.MAX_BODY) : "")
        var parsedExecActions = Safety.parseExecActions(entry.execActions)
        var execActionsStr = parsedExecActions ? JSON.stringify(parsedExecActions) : ""
        var pid = Number(entry.senderPid || 0)
        if (!isFinite(pid) || pid < 0) pid = 0

        historyModel.append({
          key: key,
          id: origId,
          originalId: origId,
          isLive: false,
          senderPid: Math.floor(pid),
          source: Safety.bounded(String(entry.source || ""), Safety.MAX_SOURCE),
          app: Safety.bounded(String(entry.app || ""), Safety.MAX_APP_NAME),
          appIcon: Safety.bounded(String(entry.appIcon || ""), Safety.MAX_APP_NAME),
          summary: Safety.bounded(String(entry.summary || ""), Safety.MAX_SUMMARY),
          body: Safety.bounded(String(entry.body || ""), Safety.MAX_BODY),
          image: safeImageUrl,
          preview: previewSrc,
          file: fileSrc,
          glyph: Safety.safeGlyph(entry.glyph),
          exec: "",
          execArgv: argvStr,
          execActions: execActionsStr,
          urgency: Number(entry.urgency || 1),
          timestamp: stamp,
          day: dayOf(stamp)
        })
      } catch (error) {
        console.warn("clock notifications: invalid history entry:", error)
      }
    }
    root.verifiedFiles = verifiedMap
    root.clampCursor()
    root.requestThumbs(videoFiles)
  }

  function dismissAll() {
    loadGeneration += 1
    discardPendingResults = true
    reloadPending = false

    var clearedAt = Math.floor(Date.now())
    localClearedBefore = Math.max(localClearedBefore, clearedAt)
    localDismissedKeys = ({})
    readMark = Math.max(readMark, clearedAt)
    localState.lastSeen = clearedAt

    // Dismiss live cards natively via Service.clearAll when available;
    // otherwise close cards on screen through the public notifications IPC.
    // The tombstone written below hides closed history rows here and in the
    // unread count without mutating Service.qml's internal history arrays.
    if (notificationService && typeof notificationService.clearAll === "function") {
      notificationService.clearAll("dismissed", true)
    } else {
      Quickshell.execDetached(["omarchy-shell", "-q", "notifications", "dismissAll"])
    }

    Quickshell.execDetached(["bash", "-c",
      "unreadbin=\"$1\"; stamp=\"$2\"\n" +
      "[[ -x $unreadbin ]] && \"$unreadbin\" clear-all \"$stamp\" >/dev/null 2>&1 || true",
      "--", unreadBinPath, String(clearedAt)])

    root.lastHistoryPayload = ""
    historyModel.clear()
    root.deactivateCursor()
  }

  function isFocusableApp(app) {
    return Safety.isFocusableApp(app)
  }

  function isVideoFile(path) {
    return Safety.isVideoFile(path)
  }

  function isImageFile(path) {
    return Safety.isImageFile(path)
  }

  function extractMediaFilePath(value) {
    return Safety.extractMediaFilePath(value)
  }

  function appInitial(appName) {
    var name = String(appName || "").trim()
    return name === "" ? "?" : name.charAt(0).toUpperCase()
  }

  function canOpen(entry) {
    return !!entry
  }

  function indexOfKey(key) {
    if (!key) return -1
    for (var i = 0; i < historyModel.count; i++) {
      if (String(historyModel.get(i).key || "") === key) return i
    }
    return -1
  }

  function dismissHistoryKey(key, wasLive, reason, skipServiceClose) {
    if (!Safety.isValidKey(key)) return

    localDismissedKeys[key] = true
    root.lastHistoryPayload = ""

    // Remove locally by key BEFORE calling into notificationService so a
    // synchronous onLiveEntriesChanged rebuild cannot shift indices and cause
    // a later remove(index) to delete the wrong card.
    var at = indexOfKey(key)
    if (at >= 0) historyModel.remove(at)
    root.clampCursor()

    if (!skipServiceClose && wasLive && notificationService && typeof notificationService.closeToast === "function") {
      notificationService.closeToast(key, reason || "dismissed", true)
    }

    Quickshell.execDetached(["bash", "-c",
      "unreadbin=\"$1\"; key=\"$2\"\n" +
      "[[ -x $unreadbin ]] && \"$unreadbin\" dismiss-key \"$key\" >/dev/null 2>&1 || true",
      "--", unreadBinPath, key])
  }

  function dismissHistoryEntry(index, reason, skipServiceClose) {
    if (index < 0 || index >= historyModel.count) return
    var entry = historyModel.get(index)
    if (!entry) return

    var key = String(entry.key || "")
    var wasLive = entry.isLive === true
    if (!Safety.isValidKey(key)) {
      root.lastHistoryPayload = ""
      historyModel.remove(index)
      root.clampCursor()
      return
    }

    dismissHistoryKey(key, wasLive, reason, skipServiceClose)
  }

  function senderActionsFor(key, revision) {
    if (!root.hasNativeActions || !key) return []
    try {
      return Safety.sanitizeSenderActions(root.notificationService.actionsOf(key, revision))
    } catch (e) {
      return []
    }
  }

  function cardActionsFor(execActions, key, isLive, revision) {
    var sender = isLive ? root.senderActionsFor(key, revision) : []
    return Safety.buildCardActions(execActions, sender)
  }

  function invokeNotificationAction(index, actionId) {
    if (index < 0 || index >= historyModel.count) return
    var entry = historyModel.get(index)
    if (!entry) return
    var id = String(actionId || "")
    if (!id || id.length > Safety.MAX_ACTION_ID || Safety.containsControlChars(id)) return

    var key = String(entry.key || "")
    var wasLive = entry.isLive === true
    var hasNativeInvoke = wasLive && notificationService && typeof notificationService.invokeAction === "function"

    dismissHistoryKey(key, wasLive, "activated", hasNativeInvoke)
    if (hasNativeInvoke) {
      notificationService.invokeAction(key, id)
    }
    notificationActivated()
  }

  function runNotificationExecAction(index, actionIndex) {
    if (index < 0 || index >= historyModel.count) return
    var entry = historyModel.get(index)
    if (!entry) return
    var actions = Safety.parseExecActions(entry.execActions)
    var idx = Math.floor(Number(actionIndex))
    if (!actions || !isFinite(idx) || idx < 0 || idx >= actions.length) return

    var key = String(entry.key || "")
    var wasLive = entry.isLive === true
    var hasNativeRunExec = wasLive && notificationService && typeof notificationService.runExecAction === "function"

    if (hasNativeRunExec) {
      dismissHistoryKey(key, wasLive, "activated", true)
      notificationService.runExecAction(key, idx)
    } else {
      var argv = Safety.parseExecArgv(actions[idx].argv)
      if (!argv) return
      dismissHistoryKey(key, wasLive, "activated", false)
      Util.execArgv(argv)
    }
    notificationActivated()
  }

  function focusNativeWindow(entry) {
    if (!entry || !notificationService || typeof notificationService.focusWindow !== "function") return false
    var win = null
    if (entry.senderPid > 0 && typeof notificationService.windowForPid === "function") {
      win = notificationService.windowForPid(entry.senderPid)
    }
    if (!win && entry.source && typeof notificationService.windowForSource === "function") {
      win = notificationService.windowForSource(entry.source)
    }
    if (!win) return false
    notificationService.focusWindow(win)
    return true
  }

  function parseExecArgv(value) {
    return Safety.parseExecArgv(value)
  }

  function openNotification(index) {
    if (index < 0 || index >= historyModel.count) return
    var row = historyModel.get(index)
    if (!row) return

    // Snapshot row fields upfront so no branch reuses a potentially shifted index.
    var entry = {
      key: String(row.key || ""),
      isLive: row.isLive === true,
      execArgv: row.execArgv,
      exec: row.exec,
      file: row.file,
      senderPid: Number(row.senderPid || 0),
      source: String(row.source || ""),
      app: String(row.app || "")
    }

    // 1. If an execArgv command is available, execute it safely first
    var argv = Safety.parseExecArgv(entry.execArgv)
    if (argv) {
      Util.execArgv(argv)
      dismissHistoryKey(entry.key, entry.isLive, "activated")
      notificationActivated()
      return
    }

    // 2. For live notifications, invoke the sender's default action (which
    //    also arms Service.qml's Hyprland urgent window-raising handshake)
    if (entry.isLive && notificationService && typeof notificationService.invokeSenderAction === "function") {
      if (notificationService.invokeSenderAction(entry.key, "default")) {
        dismissHistoryKey(entry.key, entry.isLive, "activated")
        notificationActivated()
        return
      }
    }

    // 3. Fallback: if a validated local media file is resolved, open via xdg-open --
    var filePath = Safety.localImagePath(entry.file)
    if (!filePath) {
      filePath = Safety.extractMediaFilePath(entry.execArgv || entry.exec)
    }
    if (filePath !== "" && root.verifiedFiles[filePath] === true) {
      Quickshell.execDetached(["xdg-open", "--", filePath])
      dismissHistoryKey(entry.key, entry.isLive, "activated")
      notificationActivated()
      return
    }

    // 4. Raise an existing window natively via Service.qml (PID or source),
    //    otherwise focus or launch the application safely
    if (focusNativeWindow(entry)) {
      dismissHistoryKey(entry.key, entry.isLive, "activated")
      notificationActivated()
      return
    }

    if (Safety.isFocusableApp(entry.app)) {
      launchApp(entry.app)
      dismissHistoryKey(entry.key, entry.isLive, "activated")
      notificationActivated()
      return
    }

    // 5. System / informational notifications (notify-send, omarchy-action without file, etc.):
    // Clicking acknowledges and dismisses the notification, closing Glance
    dismissHistoryKey(entry.key, entry.isLive, "activated")
    notificationActivated()
  }

  function launchApp(appName) {
    if (launchProc.running) return
    var name = String(appName || "").trim()
    if (!Safety.isFocusableApp(name)) return
    launchProc.command = ["bash", "-c", root.launchOrFocusScript, "--", name]
    launchProc.running = true
  }

  readonly property string launchOrFocusScript:
    "app=$1\n" +
    "if [[ -z $app || ${#app} -gt 256 || $app == *[[:cntrl:]]* ]]; then\n" +
    "  exit 0\n" +
    "fi\n" +
    "desktop=\n" +
    "app_lower=${app,,}\n" +
    "shopt -s nullglob\n" +
    "for dir in \"$HOME/.local/share/applications\" \"$HOME/.nix-profile/share/applications\" \"/usr/local/share/applications\" \"/usr/share/applications\"; do\n" +
    "  [[ -d $dir ]] || continue\n" +
    "  files=(\"$dir\"/*.desktop)\n" +
    "  (( ${#files[@]} > 0 )) || continue\n" +
    "  for file in \"${files[@]}\"; do\n" +
    "    [[ -f $file ]] || continue\n" +
    "    base=$(basename \"$file\" .desktop)\n" +
    "    if [[ $base == \"$app\" || ${base,,} == \"$app_lower\" ]]; then desktop=\"$file\"; break 2; fi\n" +
    "  done\n" +
    "  desktop=$(TARGET_APP=\"$app\" awk '\n" +
    "    BEGIN { target = tolower(ENVIRON[\"TARGET_APP\"]); in_entry = 0 }\n" +
    "    FNR == 1 { in_entry = 0 }\n" +
    "    /^\\[/ {\n" +
    "      if ($0 == \"[Desktop Entry]\") { in_entry = 1 }\n" +
    "      else { in_entry = 0 }\n" +
    "      next\n" +
    "    }\n" +
    "    in_entry && /^Name=/ {\n" +
    "      val = substr($0, 6)\n" +
    "      sub(/\\r$/, \"\", val)\n" +
    "      if (tolower(val) == target) { print FILENAME; exit 0 }\n" +
    "    }\n" +
    "  ' \"${files[@]}\" 2>/dev/null)\n" +
    "  [[ -n $desktop ]] && break\n" +
    "done\n" +
    "if [[ -z $desktop ]]; then\n" +
    "  escaped_app=$(printf '%s' \"$app\" | sed 's/[][(){}.+*?^$|\\\\]/\\\\&/g')\n" +
    "  omarchy-hyprland-focus-app \"$escaped_app\"\n" +
    "  exit 0\n" +
    "fi\n" +
    "id=$(basename \"$desktop\" .desktop)\n" +
    "wmclass=$(awk '\n" +
    "  BEGIN { in_entry = 0 }\n" +
    "  /^\\[/ {\n" +
    "    if ($0 == \"[Desktop Entry]\") { in_entry = 1 }\n" +
    "    else if (in_entry) { exit 0 }\n" +
    "    next\n" +
    "  }\n" +
    "  in_entry && /^StartupWMClass=/ {\n" +
    "    val = substr($0, 16)\n" +
    "    sub(/\\r$/, \"\", val)\n" +
    "    if (val != \"\") { print val; exit 0 }\n" +
    "  }\n" +
    "' \"$desktop\" 2>/dev/null)\n" +
    "address=$(hyprctl clients -j 2>/dev/null | GLANCE_ID=\"$id\" GLANCE_WMCLASS=\"$wmclass\" GLANCE_APP=\"$app\" jq -r '\n" +
    "  ([$ENV.GLANCE_ID, $ENV.GLANCE_WMCLASS, $ENV.GLANCE_APP] | map(select(type == \"string\" and length > 0) | ascii_downcase)) as $needles\n" +
    "  | first(\n" +
    "      .[]\n" +
    "      | select(\n" +
    "          ((.class // \"\") | ascii_downcase) as $cls\n" +
    "          | ($cls | length) > 0 and any($needles[]; . as $n | $cls | contains($n))\n" +
    "        )\n" +
    "    ).address // empty\n" +
    "')\n" +
    "if [[ $address =~ ^0x[0-9a-fA-F]+$ ]]; then\n" +
    "  hyprctl dispatch \"hl.dsp.focus({ window = \\\"address:$address\\\" })\" >/dev/null 2>&1 || \\\n" +
    "    hyprctl dispatch focuswindow \"address:$address\" >/dev/null\n" +
    "else\n" +
    "  setsid uwsm-app -- \"$id.desktop\" >/dev/null 2>&1 &\n" +
    "fi"

  Process {
    id: launchProc
    running: false
  }

  // Keyboard navigation
  function activateCursor() {
    if (historyModel.count === 0) return
    cursorActive = true
    clampCursor()
    if (cursorIndex < 0) cursorIndex = nextOpenable(-1, 1)
    positionCursor()
  }

  function selectCursor(index) {
    if (!canOpenAt(index)) return
    cursorActive = true
    cursorIndex = index
  }

  function deactivateCursor() {
    cursorActive = false
    cursorIndex = -1
  }

  function moveCursor(delta) {
    if (historyModel.count === 0) return
    cursorActive = true
    var from = cursorIndex >= 0 && cursorIndex < historyModel.count
      ? cursorIndex
      : (delta > 0 ? -1 : historyModel.count)
    var next = nextOpenable(from, delta)
    if (next >= 0) cursorIndex = next
    positionCursor()
  }

  function handleActivate() {
    activateCursor()
    if (cursorIndex < 0) return false
    openCursor()
    return true
  }

  function openCursor() {
    var index = cursorIndex
    deactivateCursor()
    openNotification(index)
  }

  function nextOpenable(from, step) {
    var stride = step > 0 ? 1 : -1
    for (var i = from + stride; i >= 0 && i < historyModel.count; i += stride)
      if (canOpenAt(i)) return i
    return -1
  }

  function canOpenAt(index) {
    return index >= 0 && index < historyModel.count && canOpen(historyModel.get(index))
  }

  function clampCursor() {
    if (historyModel.count === 0 || !cursorActive) {
      cursorIndex = -1
      return
    }
    if (canOpenAt(cursorIndex)) return
    cursorIndex = nextOpenable(-1, 1)
    if (cursorIndex < 0) cursorIndex = nextOpenable(historyModel.count, -1)
  }

  function positionCursor() {
    if (cursorActive && cursorIndex >= 0 && cursorIndex < historyModel.count)
      notificationList.positionViewAtIndex(cursorIndex, ListView.Contain)
  }

  readonly property int _appsRevision: DesktopEntries.applications ? DesktopEntries.applications.values.length : 0

  function resolveEntryIcon(iconName) {
    var value = String(iconName || "").trim()
    if (!Safety.isValidIconName(value)) return ""
    return Quickshell.iconPath(value, true)
  }

  function resolveDesktopIcon(deIcon) {
    var value = String(deIcon || "").trim()
    if (!value) return ""
    if (Safety.isValidIconName(value)) return Quickshell.iconPath(value, true)
    if (value.charAt(0) === "/") return Safety.localImageUrl(value)
    return ""
  }

  function resolveNotificationIcon(image, appIcon, app) {
    var dummy = root._appsRevision

    // 1. Direct image from notification (Security.js localImagePath rules + verified regular file)
    var img = String(image || "").trim()
    if (img !== "") {
      var imgUrl = Safety.verifiedLocalImageUrl(img, root.verifiedFiles)
      if (imgUrl) return imgUrl
    }

    // 2. Explicit appIcon (theme icon name only; never a path; + DesktopEntries lookup)
    var icon = String(appIcon || "").trim()
    if (Safety.isSafeLookupName(icon)) {
      var iconCandidates = Safety.themedIconCandidates(icon)
      for (var i = 0; i < iconCandidates.length; i++) {
        var iconPath = Quickshell.iconPath(iconCandidates[i], true)
        if (iconPath) return iconPath
      }
      var iconEntries = Safety.desktopLookupCandidates(icon, false)
      for (var j = 0; j < iconEntries.length; j++) {
        try {
          var entryFromIcon = DesktopEntries.heuristicLookup(iconEntries[j])
          if (entryFromIcon && entryFromIcon.icon) {
            var p = resolveDesktopIcon(entryFromIcon.icon)
            if (p) return p
          }
        } catch (_) {}
      }
    }

    // 3. Application name lookup (e.g. "ZapZap", "Zen", "Spotify"); never treat app as a path
    var appName = String(app || "").trim()
    if (Safety.isFocusableApp(appName) && appName !== "System" && Safety.isSafeLookupName(appName)) {
      var appIconCandidates = Safety.themedIconCandidates(appName)
      for (var k = 0; k < appIconCandidates.length; k++) {
        var direct = Quickshell.iconPath(appIconCandidates[k], true)
        if (direct) return direct
      }

      var appEntries = Safety.desktopLookupCandidates(appName, true)
      for (var m = 0; m < appEntries.length; m++) {
        try {
          var de = DesktopEntries.heuristicLookup(appEntries[m])
          if (de && de.icon) {
            var dePath = resolveDesktopIcon(de.icon)
            if (dePath) return dePath
          }
        } catch (_) {}
      }
    }

    return ""
  }

  function iconSource(value) {
    return resolveEntryIcon(value)
  }

  function readableBody(value) {
    return Safety.readableBody(value)
  }

  function dayOf(timestamp) {
    if (!timestamp || timestamp <= 0) return strings.t("notifications.earlier")
    var when = new Date(timestamp)
    var now = new Date(root.nowMs)
    var midnight = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime()
    if (timestamp >= midnight) return strings.t("notifications.today")
    if (timestamp >= midnight - 86400000) return strings.t("notifications.yesterday")
    var locale = Qt.locale(I18n.formatLocale)
    if (timestamp >= midnight - 6 * 86400000) return locale.toString(when, "dddd")
    if (when.getFullYear() === now.getFullYear()) return locale.toString(when, "d MMMM")
    return locale.toString(when, "d MMMM yyyy")
  }

  function timeLabel(timestamp) {
    var stamp = Number(timestamp || 0)
    if (!isFinite(stamp) || stamp <= 0) return ""
    var age = Math.max(0, root.nowMs - stamp)
    if (age < 60000) return strings.t("notifications.now")
    if (age < 3600000) return strings.t("notifications.minutesAgo").arg(Commons.I18n.formatNumber(Math.round(age / 60000)))
    return Qt.locale(I18n.formatLocale).toString(new Date(stamp), "HH:mm")
  }

  // Day sections are stored in the model when history loads, so rebuild them
  // when the Omarchy language changes.
  Connections {
    target: I18n
    function onFormatLocaleChanged() {
      root.lastHistoryPayload = ""
      root.reload()
    }
  }

  Connections {
    target: root.notificationService
    ignoreUnknownSignals: true
    function onLiveEntriesChanged() {
      if (root.hasNativeEntries) root.syncFromService()
    }
    function onHistoryEntriesChanged() {
      if (root.hasNativeEntries) root.syncFromService()
    }
    function onRefsRevisionChanged() {
      root.serviceRefsRevision += 1
    }
  }

  onNotificationServiceChanged: {
    root.serviceRefsRevision += 1
    root.lastHistoryPayload = ""
    root.reload()
  }

  onHasNativeEntriesChanged: {
    root.lastHistoryPayload = ""
    root.reload()
  }

  FileView {
    id: tombstoneFile
    path: root.hasNativeEntries ? (root.glanceStateDir + "/tombstone.json") : ""
    watchChanges: true
    printErrors: false
    onLoaded: root.applyTombstoneText(text())
    onLoadFailed: {}
    onFileChanged: reload()
  }

  FileView {
    id: quietFile
    path: !root.hasNativeDnd ? (root.popupDir + "/quiet.json") : ""
    watchChanges: true
    printErrors: false
    onLoaded: root.applyQuietText(text())
    onLoadFailed: root.fallbackDnd = false
    onFileChanged: reload()
  }

  function requestFileVerification(paths) {
    if (!paths || paths.length === 0) return
    if (fileVerifier.running) {
      root.pendingVerifyPaths = paths
      return
    }
    var nextChecked = Object.assign({}, root.checkedFiles)
    var toSend = []
    for (var i = 0; i < paths.length; i++) {
      var safe = Safety.localImagePath(paths[i])
      if (!safe || root.verifiedFiles[safe] === true || nextChecked[safe] === true) continue
      nextChecked[safe] = true
      toSend.push(safe)
    }
    root.checkedFiles = nextChecked
    if (toSend.length === 0) return
    // Paths travel over stdin, never argv, so notification data stays out of /proc.
    root.verifyInput = toSend.join("\n") + "\n"
    fileVerifier.command = ["bash", "-c", root.fileVerifierScript]
    fileVerifier.running = true
  }

  function applyVerifiedFiles(raw) {
    var lines = String(raw || "").split("\n")
    var nextVerified = Object.assign({}, root.verifiedFiles)
    var changed = false
    for (var i = 0; i < lines.length; i++) {
      // Preserve exact filename bytes (never trim trailing spaces) so a
      // verified "/tmp/a.png " can never trust an unchecked "/tmp/a.png".
      var p = Safety.localImagePath(lines[i])
      if (p && nextVerified[p] !== true) {
        nextVerified[p] = true
        changed = true
      }
    }
    if (!changed) return
    root.verifiedFiles = nextVerified

    var videoFiles = []
    for (var j = 0; j < historyModel.count; j++) {
      var row = historyModel.get(j)
      var rawEntry = root.rawEntriesByKey[row.key]
      if (!rawEntry) continue

      var fileSrc = Safety.extractMediaFilePath(rawEntry.file || rawEntry.execArgv || rawEntry.exec)
      if (fileSrc && nextVerified[fileSrc] !== true) fileSrc = ""
      if (fileSrc && row.file !== fileSrc) {
        historyModel.setProperty(j, "file", fileSrc)
      }

      var previewSrc = Safety.verifiedLocalImageUrl(rawEntry.preview, nextVerified)
      if (!previewSrc && fileSrc) {
        if (!Safety.isVideoFile(fileSrc)) {
          previewSrc = Safety.verifiedLocalImageUrl(fileSrc, nextVerified)
        } else if (root.videoThumbs[fileSrc]) {
          var thumbPath = Safety.localImagePath(root.videoThumbs[fileSrc])
          if (thumbPath && root.isAllowedThumbPath(thumbPath)) {
            nextVerified[thumbPath] = true
            previewSrc = Safety.localImageUrl(thumbPath)
          }
        } else if (videoFiles.indexOf(fileSrc) === -1) {
          videoFiles.push(fileSrc)
        }
      }
      if (previewSrc && row.preview !== previewSrc) {
        historyModel.setProperty(j, "preview", previewSrc)
      }

      var safeImageUrl = Safety.verifiedLocalImageUrl(rawEntry.image, nextVerified)
      if (safeImageUrl && row.image !== safeImageUrl) {
        historyModel.setProperty(j, "image", safeImageUrl)
      }
    }
    root.verifiedFiles = nextVerified
    if (videoFiles.length > 0) root.requestThumbs(videoFiles)
  }

  readonly property string fileVerifierScript:
    "have_rp=0; enable -f /usr/lib/bash/realpath realpath 2>/dev/null && have_rp=1\n" +
    "check_regular() {\n" +
    "  local p=\"$1\"\n" +
    "  [[ -n \"$p\" && ${#p} -le 1024 && \"$p\" == /* && \"$p\" != *[[:cntrl:]]* ]] || return 1\n" +
    "  [[ \"$p\" != *//* && \"$p\" != */ ]] || return 1\n" +
    "  local segs seg\n" +
    "  IFS=/ read -ra segs <<< \"${p:1}\"\n" +
    "  for seg in \"${segs[@]}\"; do\n" +
    "    [[ -n \"$seg\" && \"$seg\" != \".\" && \"$seg\" != \"..\" ]] || return 1\n" +
    "  done\n" +
    "  [[ ! \"$p\" =~ ^/(proc|sys|dev)(/|$) ]] || return 1\n" +
    "  if [[ \"$p\" =~ ^/(var/)?run(/|$) ]] && [[ ! \"$p\" =~ ^/run/user/[0-9]+/. ]]; then return 1; fi\n" +
    "  [[ -f \"$p\" && -r \"$p\" ]] || return 1\n" +
    "  local rp\n" +
    "  if (( have_rp )); then\n" +
    "    local -a rpa=()\n" +
    "    realpath -c -q -a rpa -- \"$p\" 2>/dev/null || return 1\n" +
    "    rp=${rpa[0]:-}\n" +
    "  else\n" +
    "    rp=$(command realpath -e -- \"$p\" 2>/dev/null) || return 1\n" +
    "  fi\n" +
    "  [[ -n $rp && -f \"$rp\" && -r \"$rp\" ]] || return 1\n" +
    "  [[ ! \"$rp\" =~ ^/(proc|sys|dev)(/|$) ]] || return 1\n" +
    "  if [[ \"$rp\" =~ ^/(var/)?run(/|$) ]] && [[ ! \"$rp\" =~ ^/run/user/[0-9]+/. ]]; then return 1; fi\n" +
    "  printf '%s\\n' \"$p\"\n" +
    "}\n" +
    "while IFS= read -r line; do\n" +
    "  [[ \"$line\" == \"--end--\" ]] && break\n" +
    "  [[ -n \"$line\" ]] || continue\n" +
    "  check_regular \"$line\" || true\n" +
    "done"

  Process {
    id: fileVerifier
    running: false
    stdinEnabled: true
    onStarted: fileVerifier.write(root.verifyInput + "--end--\n")
    onExited: {
      if (root.pendingVerifyPaths.length === 0) return
      var paths = root.pendingVerifyPaths
      root.pendingVerifyPaths = []
      Qt.callLater(function() { root.requestFileVerification(paths) })
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyVerifiedFiles(text)
    }
  }

  Timer {
    interval: 30000
    running: root.visible
    repeat: true
    onTriggered: root.nowMs = Date.now()
  }

  Process {
    id: historyLoader
    running: false
    onExited: {
      if (!root.reloadPending) return
      root.reloadPending = false
      Qt.callLater(root.reload)
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.replaceHistory(text)
    }
  }

  function requestThumbs(files) {
    if (!files || files.length === 0) return
    if (thumbLoader.running) {
      root.pendingThumbFiles = files
      return
    }
    // Paths go over stdin, not argv: argv is readable by other local users.
    root.thumbInput = files.join("\n") + "\n"
    thumbLoader.command = [root.thumbBinPath, "--stdin"]
    thumbLoader.running = true
  }

  function applyThumbs(raw) {
    var lines = String(raw || "").split("\n")
    var next = Object.assign({}, root.videoThumbs)
    var nextVerified = Object.assign({}, root.verifiedFiles)
    var changed = false
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i].trim()
      if (!line) continue
      try {
        var item = JSON.parse(line)
        var file = Safety.localImagePath(item.file)
        var thumb = Safety.localImagePath(item.thumb)
        if (!file || !Safety.isVideoFile(file) || !root.isAllowedThumbPath(thumb)) continue
        nextVerified[thumb] = true
        next[file] = Safety.localImageUrl(thumb)
        changed = true
      } catch (error) {}
    }
    if (!changed) return
    root.verifiedFiles = nextVerified
    root.videoThumbs = next
    for (var j = 0; j < historyModel.count; j++) {
      var row = historyModel.get(j)
      if (row.preview === "" && row.file !== "" && next[row.file])
        historyModel.setProperty(j, "preview", next[row.file])
    }
  }

  Process {
    id: thumbLoader
    running: false
    stdinEnabled: true
    // Quickshell cannot close a child's stdin, so a final "--end--" line ends
    // the list instead.
    onStarted: thumbLoader.write(root.thumbInput + "--end--\n")
    onExited: {
      if (root.pendingThumbFiles.length === 0) return
      var files = root.pendingThumbFiles
      root.pendingThumbFiles = []
      Qt.callLater(function() { root.requestThumbs(files) })
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyThumbs(text)
    }
  }

  Component.onCompleted: reload()

  ColumnLayout {
    anchors.fill: parent
    spacing: Style.space(10)

    RowLayout {
      Layout.fillWidth: true
      spacing: Style.space(8)

      Text {
        textFormat: Text.PlainText
        Layout.fillWidth: true
        text: strings.t("notifications.title")
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.title
        font.bold: true
        elide: Text.ElideRight
      }

      BorderSurface {
        id: dndButton
        Layout.preferredWidth: Math.max(Style.space(26), dndIcon.implicitWidth + Style.space(12))
        Layout.preferredHeight: Math.max(Style.space(26), dismissLabel.implicitHeight + Style.space(8))
        radius: Math.min(Style.space(6), root.cardRadius)
        color: root.doNotDisturb
          ? Style.selectedFillFor(root.foreground, Commons.Color.accent)
          : (dndMouse.containsMouse ? root.hoverColor : "transparent")
        borderSpec: Border.flat(root.doNotDisturb
          ? Style.selectedBorderFor(root.foreground, Commons.Color.accent)
          : root.borderColor, Style.normalBorderWidth)

        Text {
          id: dndIcon
          textFormat: Text.PlainText
          anchors.centerIn: parent
          text: root.doNotDisturb ? "󰂛" : "󰂚"
          color: root.doNotDisturb
            ? Style.selectedStateColor(root.foreground, Commons.Color.accent)
            : root.foreground
          opacity: root.doNotDisturb || dndMouse.containsMouse ? 1.0 : 0.75
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }

        MouseArea {
          id: dndMouse
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
          onClicked: root.toggleDoNotDisturb()
        }

        PanelToolTip {
          visible: dndMouse.containsMouse
          text: root.doNotDisturb ? strings.t("notifications.dndDisable") : strings.t("notifications.dndEnable")
          fontFamily: root.fontFamily
        }
      }

      BorderSurface {
        visible: historyModel.count > 0
        Layout.preferredWidth: dismissLabel.implicitWidth + Style.space(16)
        Layout.preferredHeight: Math.max(Style.space(26), dismissLabel.implicitHeight + Style.space(8))
        radius: Math.min(Style.space(6), root.cardRadius)
        color: dismissMouse.containsMouse ? root.hoverColor : "transparent"
        borderSpec: Border.flat(root.borderColor, Style.normalBorderWidth)

        Text {
          id: dismissLabel
          textFormat: Text.PlainText
          anchors.centerIn: parent
          text: strings.t("notifications.dismissAll")
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }

        MouseArea {
          id: dismissMouse
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
          onClicked: root.dismissAll()
        }
      }
    }

    Rectangle {
      Layout.fillWidth: true
      Layout.preferredHeight: Style.spacing.hairline
      color: root.borderColor
      opacity: 0.55
    }

    ListView {
      id: notificationList
      Layout.fillWidth: true
      Layout.fillHeight: true
      clip: true
      spacing: Style.space(8)
      model: historyModel
      visible: count > 0
      boundsBehavior: Flickable.StopAtBounds

      readonly property real lane: Style.space(8)
      ScrollBar.vertical: ScrollBar {
        id: listScroll
        policy: ScrollBar.AsNeeded
      }

      section.property: "day"
      section.criteria: ViewSection.FullString
      section.delegate: Item {
        id: daySection
        required property string section
        width: notificationList.width - notificationList.lane
        height: dayLabel.implicitHeight + Style.space(12)

        Text {
          id: dayLabel
          textFormat: Text.PlainText
          anchors.left: parent.left
          anchors.leftMargin: Style.space(2)
          anchors.bottom: parent.bottom
          anchors.bottomMargin: Style.space(4)
          text: daySection.section.toUpperCase()
          color: root.dimForeground
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          font.letterSpacing: 1
          font.bold: true
        }
      }

      delegate: BorderSurface {
        id: card

        required property int index
        required property string key
        required property bool isLive
        required property int senderPid
        required property string source
        required property string app
        required property string appIcon
        required property string summary
        required property string body
        required property string image
        required property string preview
        required property string file
        required property string glyph
        required property string execArgv
        required property string execActions
        required property int urgency
        required property double timestamp
        required property int originalId

        readonly property bool opens: root.canOpen(card)
        readonly property bool selected: root.cursorActive && card.index === root.cursorIndex
        readonly property string bodyText: root.readableBody(body)
        readonly property var cardActions: root.cardActionsFor(card.execActions, card.key, card.isLive, root.serviceRefsRevision)
        readonly property string resolvedIcon: root.resolveNotificationIcon(card.image, card.appIcon, card.app)
        readonly property string effectiveGlyph: {
          if (card.glyph !== "") return card.glyph
          if (card.summary.indexOf("Screen recording") !== -1 || root.isVideoFile(card.file)) return "󰻂"
          if (card.summary.indexOf("Screenshot") !== -1 || root.isImageFile(card.file)) return "󰹑"
          if (card.app === "notify-send" || card.app === "omarchy-action" || card.app === "" || card.app === "System") return "󰂚"
          return ""
        }
        readonly property bool unread: card.timestamp > root.readMark

        readonly property string previewSource: Safety.resolvePreviewSource(card.preview, card.file, root.verifiedFiles)
        readonly property bool hasPreview: previewSource !== "" && previewImg.status === Image.Ready

        width: notificationList.width - notificationList.lane
        implicitHeight: cardContent.implicitHeight + Style.space(20)
        radius: root.cardRadius

        HoverHandler { id: cardHover }
        readonly property bool hovered: cardHover.hovered

        color: card.selected
          ? Style.selectedFillFor(root.foreground, Commons.Color.accent)
          : (cardHover.hovered ? root.hoverColor : "transparent")
        borderSpec: Border.flat(card.selected
          ? Style.selectedBorderFor(root.foreground, Commons.Color.accent)
          : root.borderColor, Style.normalBorderWidth)

        // Urgent alert: accent bar on the leading edge
        Rectangle {
          visible: card.urgency === 2
          anchors.left: parent.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          anchors.margins: Style.space(6)
          width: Style.space(3)
          radius: width / 2
          color: Commons.Color.urgent
        }

        // Unread indicator: accent dot on the leading edge
        Rectangle {
          visible: card.unread && card.urgency !== 2
          anchors.left: parent.left
          anchors.leftMargin: Style.space(4)
          anchors.verticalCenter: parent.verticalCenter
          width: Style.space(5)
          height: width
          radius: width / 2
          color: Commons.Color.accent
        }

        MouseArea {
          id: cardMouse
          anchors.fill: parent
          acceptedButtons: Qt.LeftButton | Qt.RightButton
          enabled: true
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
          onEntered: root.selectCursor(card.index)
          onClicked: function(mouse) {
            if (mouse.button === Qt.RightButton) {
              root.dismissHistoryEntry(card.index)
            } else {
              root.openNotification(card.index)
            }
          }
        }

        RowLayout {
          id: cardContent
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.topMargin: Style.space(10)
          anchors.leftMargin: card.borderLeft + Style.space(12)
          anchors.rightMargin: card.borderRight + Style.space(12)
          spacing: Style.space(10)

          // Avatar / App Icon badge
          Item {
            id: avatar
            Layout.preferredWidth: Style.space(32)
            Layout.preferredHeight: Style.space(32)
            Layout.alignment: Qt.AlignTop

            Rectangle {
              anchors.fill: parent
              radius: Style.space(9)
              visible: !avatar.hasIcon
              color: root.foreground
              opacity: 0.12
            }

            Text {
              textFormat: Text.PlainText
              anchors.centerIn: parent
              visible: !avatar.hasIcon && card.effectiveGlyph !== ""
              text: card.effectiveGlyph
              font.family: root.fontFamily
              font.pixelSize: Style.font.icon
              color: root.foreground
              opacity: 0.85
            }

            Text {
              textFormat: Text.PlainText
              anchors.centerIn: parent
              visible: !avatar.hasIcon && card.effectiveGlyph === ""
              text: root.appInitial(card.app)
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              font.bold: true
              color: root.foreground
              opacity: 0.7
            }

            Image {
              id: cardIcon
              anchors.fill: parent
              source: card.resolvedIcon
              sourceSize.width: width * Screen.devicePixelRatio
              sourceSize.height: height * Screen.devicePixelRatio
              fillMode: Image.PreserveAspectFit
              asynchronous: true
              smooth: true
              visible: avatar.hasIcon
            }

            readonly property bool hasIcon: card.resolvedIcon !== "" && cardIcon.status !== Image.Error
          }

          // Content column
          ColumnLayout {
            Layout.fillWidth: true
            spacing: Style.space(2)

            // Header row: App Name (left) and Time / Dismiss button (right)
            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(6)

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: card.app !== "" ? card.app : strings.t("notifications.system")
                elide: Text.ElideRight
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                color: root.foreground
                opacity: 0.5
              }

              Item {
                Layout.preferredWidth: Math.max(whenText.implicitWidth, Style.space(18))
                Layout.preferredHeight: Math.max(whenText.implicitHeight, Style.space(18))
                Layout.alignment: Qt.AlignVCenter

                Text {
                  id: whenText
                  textFormat: Text.PlainText
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  visible: !cardHover.hovered
                  text: root.timeLabel(card.timestamp)
                  color: root.dimForeground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  opacity: 0.45
                }

                Rectangle {
                  id: dismissBtn
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  visible: cardHover.hovered
                  width: Style.space(18)
                  height: width
                  radius: width / 2
                  color: root.foreground
                  opacity: dismissHover.hovered ? 0.25 : 0.15

                  Text {
                    textFormat: Text.PlainText
                    anchors.centerIn: parent
                    text: "×"
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    color: root.foreground
                  }

                  HoverHandler { id: dismissHover }
                  TapHandler {
                    onTapped: root.dismissHistoryEntry(card.index)
                  }
                }
              }
            }

            // Summary / Title
            Text {
              textFormat: Text.PlainText
              Layout.fillWidth: true
              visible: card.summary !== ""
              text: card.summary
              font.family: "Liberation Sans"
              font.pixelSize: Style.font.body
              font.bold: true
              color: root.foreground
              elide: Text.ElideRight
              maximumLineCount: 1
            }

            // Body message
            Text {
              textFormat: Text.PlainText
              Layout.fillWidth: true
              visible: card.bodyText !== ""
              text: card.bodyText
              wrapMode: Text.WordWrap
              elide: Text.ElideRight
              maximumLineCount: 2
              font.family: "Liberation Sans"
              font.pixelSize: Style.font.caption
              color: root.foreground
              opacity: 0.75
            }

            // Preview image
            Item {
              id: previewBox
              Layout.fillWidth: true
              Layout.topMargin: Style.space(4)
              Layout.preferredHeight: card.hasPreview && width > 0 ? Math.min(width * 9 / 16, Style.space(104)) : 0
              visible: card.hasPreview
              clip: true

              Image {
                id: previewImg
                anchors.fill: parent
                source: card.previewSource
                sourceSize.width: Math.round(Math.max(1, width) * Screen.devicePixelRatio)
                fillMode: Image.PreserveAspectCrop
                asynchronous: true
                smooth: true

                layer.enabled: true
                layer.effect: MultiEffect {
                  maskEnabled: true
                  maskSource: previewMask
                  maskThresholdMin: 0.5
                  maskSpreadAtMin: 1.0
                }
              }

              Rectangle {
                id: previewMask
                anchors.fill: parent
                radius: Style.space(8)
                color: "black"
                visible: false
                layer.enabled: true
                layer.smooth: true
              }
            }

            // Notification action buttons (Omarchy --action exec actions & live sender actions)
            Flow {
              id: actionFlow
              Layout.fillWidth: true
              Layout.topMargin: Style.space(4)
              spacing: Style.space(6)
              visible: card.cardActions.length > 0

              Repeater {
                model: card.cardActions

                BorderSurface {
                  id: actionPill
                  required property var modelData
                  width: Math.min(actionFlow.width, actionLabel.implicitWidth + Style.space(14))
                  height: Math.max(Style.space(22), actionLabel.implicitHeight + Style.space(6))
                  radius: Math.min(Style.space(5), root.cardRadius)
                  color: actionMouse.containsMouse
                    ? Style.selectedFillFor(root.foreground, Commons.Color.accent)
                    : "transparent"
                  borderSpec: Border.flat(actionMouse.containsMouse
                    ? Style.selectedBorderFor(root.foreground, Commons.Color.accent)
                    : root.borderColor, Style.normalBorderWidth)

                  Text {
                    id: actionLabel
                    textFormat: Text.PlainText
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.leftMargin: Style.space(7)
                    anchors.rightMargin: Style.space(7)
                    horizontalAlignment: Text.AlignHCenter
                    text: actionPill.modelData.label
                    elide: Text.ElideRight
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    color: actionMouse.containsMouse
                      ? Style.selectedStateColor(root.foreground, Commons.Color.accent)
                      : root.foreground
                  }

                  MouseArea {
                    id: actionMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: {
                      if (actionPill.modelData.kind === "exec") {
                        root.runNotificationExecAction(card.index, actionPill.modelData.index)
                      } else {
                        root.invokeNotificationAction(card.index, actionPill.modelData.id)
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }

    Item {
      Layout.fillWidth: true
      Layout.fillHeight: true
      visible: historyModel.count === 0

      ColumnLayout {
        anchors.centerIn: parent
        spacing: Style.space(6)

        Text {
          textFormat: Text.PlainText
          Layout.alignment: Qt.AlignHCenter
          text: root.doNotDisturb ? "󰂛" : "󰂚"
          color: root.borderColor
          font.family: root.fontFamily
          font.pixelSize: Style.font.displayLarge
        }

        Text {
          textFormat: Text.PlainText
          Layout.alignment: Qt.AlignHCenter
          text: strings.t("notifications.empty")
          color: root.dimForeground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
        }
      }
    }
  }
}
