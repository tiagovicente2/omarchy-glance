// Pure safety and validation helpers for notification history rendering and actions.
// Compatible with both QML JS imports and Node unit tests (via module.exports).

var MAX_APP_NAME = 256
var MAX_SUMMARY = 2048
var MAX_BODY = 32768
var MAX_URL = 4096
var MAX_IMAGE_PATH = 1024
var MAX_EXEC_ARGS = 32
var MAX_ACTIONS = 16
var MAX_EXEC_ACTIONS = 3
var MAX_CARD_ACTIONS = 6
var MAX_ACTION_LABEL = 256
var MAX_ACTION_ID = 256
var MAX_SOURCE = 253
var MAX_QUIET_BYTES = 262144
var MAX_HISTORY_ENTRIES = 30
var MAX_SCAN_ENTRIES = 250
var MAX_TOMBSTONE_KEYS = 500

var KEY_REGEX = /^[A-Za-z0-9_-]{1,120}$/
var ICON_NAME_REGEX = /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,255}$/
var KERNEL_PATHS = /^\/(?:proc|sys|dev)(?:\/|$)/
var RUN_PATHS = /^\/(?:var\/)?run(?:\/|$)/
var VIDEO_EXT_REGEX = /\.(?:mp4|mkv|webm|mov|avi)$/i
var IMAGE_EXT_REGEX = /\.(?:jpe?g|png|webp|gif)$/i
var MEDIA_EXT_REGEX = /\.(?:jpe?g|png|webp|gif|mp4|mkv|webm|mov|avi)$/i

function bounded(value, max) {
  return typeof value === "string" ? value.slice(0, max) : ""
}

function containsControlChars(value) {
  return /[\x00-\x1f\x7f-\x9f]/.test(String(value || ""))
}

function isValidKey(value) {
  return typeof value === "string" && KEY_REGEX.test(value)
}

function resolveEntryKey(entry, stamp, origId) {
  if (entry && entry.key !== undefined && entry.key !== null) {
    return isValidKey(entry.key) ? entry.key : ""
  }
  var tsPart = Math.floor(Number(stamp) || 0)
  var idPart = Math.floor(Number(origId) || 0)
  if (!isFinite(tsPart) || tsPart < 0 || !isFinite(idPart) || idPart < 0) return ""
  var derived = String(tsPart) + "-" + String(idPart)
  return isValidKey(derived) ? derived : ""
}

function isValidIconName(value) {
  return typeof value === "string" && ICON_NAME_REGEX.test(value)
}

function iconSlug(text) {
  return String(text || "").slice(0, MAX_APP_NAME).toLowerCase()
    .replace(/[^a-z0-9._-]+/g, "-").replace(/^[-.]+|[-.]+$/g, "").slice(0, 100)
}

function isSafeLookupName(value) {
  if (typeof value !== "string") return false
  var s = value.trim()
  if (!s || s.length > MAX_APP_NAME || containsControlChars(s)) return false
  if (s.charAt(0) === "/" || s.indexOf("/") >= 0 || s.indexOf("://") >= 0 || s.indexOf("..") >= 0) return false
  return true
}

function isFocusableApp(app) {
  if (typeof app !== "string") return false
  var name = app.trim()
  if (!name || name.length > MAX_APP_NAME || containsControlChars(name)) return false
  if (name === "notify-send" || name === "omarchy-action") return false
  return true
}

function safeGlyph(value) {
  var text = typeof value === "string" ? value : ""
  if (!text || text.length > 16 || containsControlChars(text)) return ""
  return text
}

// Stock Security.js localImagePath rules: accepts only clean absolute paths or
// file:/// URIs (plus image://icon/<abs-path>), rejecting kernel interfaces,
// non-user /run paths, control chars, and `.`/`..`/empty segments.
function localImagePath(raw) {
  var text = typeof raw === "string" && raw.length <= MAX_IMAGE_PATH * 3 ? raw : ""
  if (text.indexOf("image://icon/") === 0) text = text.slice("image://icon/".length)
  if (/^file:\/\//i.test(text)) {
    if (!/^file:\/\/\//i.test(text) || /[?#]/.test(text)) return ""
    try {
      text = decodeURIComponent(text.slice("file://".length))
    } catch (e) {
      return ""
    }
  }
  if (!text || text.length > MAX_IMAGE_PATH || text.charAt(0) !== "/" || containsControlChars(text)) return ""
  var parts = text.slice(1).split("/")
  for (var i = 0; i < parts.length; i++) {
    if (parts[i] === "" || parts[i] === "." || parts[i] === "..") return ""
  }
  if (KERNEL_PATHS.test(text)) return ""
  if (RUN_PATHS.test(text) && !/^\/run\/user\/[0-9]+\/./.test(text)) return ""
  return text
}

function localImageUrl(path) {
  var text = localImagePath(path)
  return text ? "file://" + text.split("/").map(encodeURIComponent).join("/") : ""
}

// Only emit a file:// URL when the target passed localImagePath AND was
// verified to be a readable regular file (never a FIFO, tty, or device node).
function verifiedLocalImageUrl(raw, verifiedFilesMap) {
  var path = localImagePath(raw)
  if (!path) return ""
  if (!verifiedFilesMap || verifiedFilesMap[path] !== true) return ""
  return localImageUrl(path)
}

function isVideoFile(path) {
  return typeof path === "string" && VIDEO_EXT_REGEX.test(path)
}

function isImageFile(path) {
  return typeof path === "string" && IMAGE_EXT_REGEX.test(path)
}

function isMediaFile(path) {
  return typeof path === "string" && MEDIA_EXT_REGEX.test(path)
}

function resolvePreviewSource(preview, file, verifiedFilesMap) {
  if (preview) {
    var previewUrl = verifiedLocalImageUrl(preview, verifiedFilesMap)
    if (previewUrl) return previewUrl
  }
  if (file && !isVideoFile(file)) {
    var fileUrl = verifiedLocalImageUrl(file, verifiedFilesMap)
    if (fileUrl) return fileUrl
  }
  return ""
}

function uniqueStrings(list) {
  var out = []
  for (var i = 0; i < list.length; i++) {
    if (list[i] && out.indexOf(list[i]) < 0) out.push(list[i])
  }
  return out
}

function themedIconCandidates(value) {
  if (!isSafeLookupName(value)) return []
  var name = value.trim()
  var candidates = [name, name.toLowerCase(), iconSlug(name)]
  var out = []
  for (var i = 0; i < candidates.length; i++) {
    if (isValidIconName(candidates[i])) out.push(candidates[i])
  }
  return uniqueStrings(out)
}

function desktopLookupCandidates(value, includeCompact) {
  if (!isSafeLookupName(value)) return []
  var name = value.trim()
  var list = [name, name.toLowerCase()]
  if (includeCompact) {
    var compact = name.toLowerCase().replace(/[^a-z0-9]+/g, "")
    if (compact) list.push(compact)
  }
  return uniqueStrings(list)
}

// Stock Security.js parseExecArgv rules: JSON array of 1..32 strings, bounded
// lengths, no NUL byte, and argv[0] cannot begin with '-'.
function parseExecArgv(value) {
  if (value === null || value === undefined) return null
  var parsed
  if (Array.isArray(value)) {
    // Bound array length before touching elements so hostile arrays never
    // trigger large JSON.stringify allocations on the GUI thread.
    if (value.length === 0 || value.length > MAX_EXEC_ARGS) return null
    parsed = value
  } else {
    var text = String(value || "")
    if (!text || text.length > MAX_BODY) return null
    try {
      parsed = JSON.parse(text)
    } catch (e) {
      return null
    }
    if (!Array.isArray(parsed) || parsed.length === 0 || parsed.length > MAX_EXEC_ARGS) return null
  }
  var out = []
  var totalChars = 0
  for (var i = 0; i < parsed.length; i++) {
    if (typeof parsed[i] !== "string" || parsed[i].length > MAX_URL || parsed[i].indexOf("\u0000") >= 0) return null
    totalChars += parsed[i].length
    if (totalChars > MAX_BODY) return null
    out.push(parsed[i])
  }
  if (!out[0] || out[0].charAt(0) === "-") return null
  return out
}

function extractMediaFilePath(value) {
  if (!value) return ""
  var items = []
  if (Array.isArray(value)) {
    items = value.slice(0, MAX_EXEC_ARGS)
  } else {
    var str = String(value).trim()
    if (!str || str.length > MAX_BODY) return ""
    if (str.charAt(0) === "[") {
      try {
        var parsed = JSON.parse(str)
        if (Array.isArray(parsed)) items = parsed.slice(0, MAX_EXEC_ARGS)
      } catch (_) {}
    }
    if (items.length === 0) items = [str]
  }

  // Quoted paths must be preceded by start-of-string, whitespace, or a long flag
  // (`--opt=`), avoiding HTML attributes like `src="/tmp/a.png"`. Unquoted
  // tokens may follow whitespace or `=` after http(s):// URLs are stripped so
  // https://example.com/a.png can never match //example.com/a.png.
  var quotedMediaRegex = /(?:^|\s|--[a-z0-9_-]+=)(["'])((?:file:\/\/\/(?!\/)|\/(?!\/))[^"'\r\n\0]+?\.(?:jpe?g|png|webp|gif|mp4|mkv|webm|mov|avi))\1(?=$|[\s;])/gi
  var tokenMediaRegex = /(?:^|[\s=])((?:file:\/\/\/(?!\/)|\/(?!\/))[^\s"'\r\n\0]+?\.(?:jpe?g|png|webp|gif|mp4|mkv|webm|mov|avi))(?=$|[\s;])/gi

  for (var i = 0; i < items.length; i++) {
    if (typeof items[i] !== "string") continue
    var itemStr = items[i].trim()
    if (!itemStr || itemStr.length > MAX_URL || containsControlChars(itemStr)) continue
    if (/^\s*<[a-z!/][^>]*>\s*$/i.test(itemStr)) continue

    var direct = localImagePath(itemStr)
    if (direct && isMediaFile(direct)) return direct

    var scrubbed = itemStr.replace(/https?:\/\/[^\s"'\r\n\0]+/gi, " ")

    quotedMediaRegex.lastIndex = 0
    var qm
    while ((qm = quotedMediaRegex.exec(scrubbed)) !== null) {
      if (qm[2]) {
        var qPath = localImagePath(qm[2])
        if (qPath && isMediaFile(qPath)) return qPath
      }
    }

    tokenMediaRegex.lastIndex = 0
    var tm
    while ((tm = tokenMediaRegex.exec(scrubbed)) !== null) {
      if (tm[1]) {
        var tPath = localImagePath(tm[1])
        if (tPath && isMediaFile(tPath)) return tPath
      }
    }
  }
  return ""
}

function normalizeTombstone(raw) {
  var obj = raw
  if (typeof raw === "string") {
    try {
      obj = JSON.parse(raw)
    } catch (e) {
      obj = null
    }
  }
  if (!obj || typeof obj !== "object" || Array.isArray(obj)) {
    return { clearedBefore: 0, dismissedKeys: [] }
  }
  var cleared = Number(obj.clearedBefore || 0)
  if (!isFinite(cleared) || cleared < 0) cleared = 0
  cleared = Math.floor(cleared)

  var keys = []
  if (Array.isArray(obj.dismissedKeys)) {
    for (var i = 0; i < obj.dismissedKeys.length; i++) {
      var k = obj.dismissedKeys[i]
      if (isValidKey(k) && keys.indexOf(k) < 0) keys.push(k)
    }
    if (keys.length > MAX_TOMBSTONE_KEYS) {
      keys = keys.slice(keys.length - MAX_TOMBSTONE_KEYS)
    }
  }
  return { clearedBefore: cleared, dismissedKeys: keys }
}

function isEntryDismissed(key, timestampMs, tombstone) {
  if (!isValidKey(key)) return true
  var tb = normalizeTombstone(tombstone)
  var stamp = Number(timestampMs || 0)
  if (!isFinite(stamp) || stamp < 0) stamp = 0
  if (tb.clearedBefore > 0 && stamp <= tb.clearedBefore) return true
  return tb.dismissedKeys.indexOf(key) >= 0
}

function readableBody(value) {
  return bounded(String(value || ""), MAX_BODY)
    .replace(/<img[^>]*>/gi, "")
    .replace(/<br\s*\/?\s*>/gi, "\n")
    .replace(/<[^>]+>/g, "")
    .trim()
}

function hasNativeEntryStore(service) {
  if (!service) return false
  return Array.isArray(service.liveEntries)
    || Array.isArray(service.historyEntries)
    || typeof service.currentHistory === "function"
}

function hasNativeDndControl(service) {
  if (!service) return false
  return typeof service.setDoNotDisturb === "function"
    && typeof service.doNotDisturb === "boolean"
}

function normalizeTimestamp(entry) {
  if (!entry || typeof entry !== "object") return 0
  if (typeof entry.timestamp === "number" && isFinite(entry.timestamp) && entry.timestamp >= 0) {
    return Math.floor(entry.timestamp)
  }
  if (typeof entry.ts === "number" && isFinite(entry.ts) && entry.ts >= 0) {
    return Math.floor(entry.ts * 1000)
  }
  if (typeof entry.key === "string") {
    var keyStamp = Number(entry.key.split("-")[0] || 0)
    if (isFinite(keyStamp) && keyStamp > 0) return Math.floor(keyStamp)
  }
  return 0
}

function parseExecActions(value) {
  if (value === null || value === undefined || value === "") return null
  var parsed
  if (Array.isArray(value)) {
    if (value.length === 0 || value.length > MAX_EXEC_ACTIONS) return null
    parsed = value
  } else {
    var text = String(value || "")
    if (!text || text.length > MAX_BODY) return null
    try {
      parsed = JSON.parse(text)
    } catch (e) {
      return null
    }
    if (!Array.isArray(parsed) || parsed.length === 0 || parsed.length > MAX_EXEC_ACTIONS) return null
  }

  var out = []
  for (var i = 0; i < parsed.length; i++) {
    var entry = parsed[i]
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) return null
    if (typeof entry.label !== "string") return null
    var label = entry.label.slice(0, MAX_ACTION_LABEL)
    if (!label.trim() || containsControlChars(label)) return null
    var argv = parseExecArgv(entry.argv)
    if (!argv) return null
    out.push({ label: label.trim(), argv: argv })
  }
  return out
}

function sanitizeSenderActions(actions) {
  if (!Array.isArray(actions)) return []
  var out = []
  var seen = Object.create(null)
  var limit = Math.min(actions.length, MAX_ACTIONS)
  for (var i = 0; i < limit; i++) {
    var a = actions[i]
    if (!a || typeof a !== "object") continue
    var id = typeof a.id === "string" ? a.id : (typeof a.identifier === "string" ? a.identifier : "")
    if (!id || id.length > MAX_ACTION_ID || containsControlChars(id)) continue
    if (id === "default" || /^settings$/i.test(id)) continue
    if (seen[id]) continue
    var rawText = typeof a.text === "string" && a.text.trim() ? a.text : id
    var label = bounded(rawText, MAX_ACTION_LABEL).replace(/[\x00-\x1f\x7f-\x9f]+/g, " ").trim()
    if (!label || /^settings$/i.test(label)) continue
    seen[id] = true
    out.push({ id: id, text: label })
  }
  return out
}

function buildCardActions(execActionsValue, senderActions) {
  var out = []
  var execList = parseExecActions(execActionsValue) || []
  for (var e = 0; e < execList.length && out.length < MAX_CARD_ACTIONS; e++) {
    out.push({ kind: "exec", index: e, label: execList[e].label, argv: execList[e].argv })
  }
  var senderList = sanitizeSenderActions(senderActions)
  for (var s = 0; s < senderList.length && out.length < MAX_CARD_ACTIONS; s++) {
    out.push({ kind: "action", id: senderList[s].id, label: senderList[s].text })
  }
  return out
}

function parseQuietState(raw) {
  var text = typeof raw === "string" ? raw.trim() : ""
  if (!text || text.length > MAX_QUIET_BYTES) return null
  var parsed
  try {
    parsed = JSON.parse(text)
  } catch (e) {
    return null
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return null
  return { dnd: parsed.dnd === true }
}

function parseSeenTimestamp(raw) {
  var text = typeof raw === "string" ? raw.trim() : ""
  if (!/^[0-9]{1,16}$/.test(text)) return 0
  var n = Number(text)
  return isFinite(n) && n >= 0 ? Math.floor(n) : 0
}

function collectNotificationEntries(liveEntries, historyEntries, tombstone, maxEntries) {
  var tb = normalizeTombstone(tombstone)
  var dismissedSet = Object.create(null)
  for (var d = 0; d < tb.dismissedKeys.length; d++) dismissedSet[tb.dismissedKeys[d]] = true

  var seen = Object.create(null)
  var candidates = []

  // First pass: inspect only identity + timestamp, bounded per source list so
  // floods never parse execArgv/execActions or copy 32 KB bodies for entries
  // outside the top display window.
  function scan(list, isLive, takeTail) {
    if (!Array.isArray(list) || list.length === 0) return
    var start = takeTail && list.length > MAX_SCAN_ENTRIES ? list.length - MAX_SCAN_ENTRIES : 0
    var end = takeTail ? list.length : Math.min(list.length, MAX_SCAN_ENTRIES)
    for (var i = start; i < end; i++) {
      var entry = list[i]
      if (!entry || typeof entry !== "object" || Array.isArray(entry)) continue
      if (entry.key === undefined && entry.id === undefined && entry.originalId === undefined
          && entry.ts === undefined && entry.timestamp === undefined) continue

      var origId = Number(entry.originalId || entry.id || 0)
      if (!isFinite(origId) || origId < 0) origId = 0
      origId = Math.floor(origId)

      var stamp = normalizeTimestamp(entry)
      var key = resolveEntryKey(entry, stamp, origId)
      if (!key) continue
      if (seen[key]) continue
      seen[key] = true

      if (tb.clearedBefore > 0 && stamp <= tb.clearedBefore) continue
      if (dismissedSet[key] === true) continue

      candidates.push({
        entry: entry,
        key: key,
        origId: origId,
        isLive: isLive === true,
        timestamp: stamp
      })
    }
  }

  // Service.qml keeps liveEntries oldest-first and historyEntries newest-first.
  scan(liveEntries, true, true)
  scan(historyEntries, false, false)

  candidates.sort(function(a, b) {
    if (b.timestamp !== a.timestamp) return b.timestamp - a.timestamp
    if (a.isLive !== b.isLive) return a.isLive ? -1 : 1
    return a.key < b.key ? -1 : (a.key > b.key ? 1 : 0)
  })

  var limit = maxEntries === undefined ? MAX_HISTORY_ENTRIES : maxEntries
  var keepCount = (typeof limit === "number" && isFinite(limit) && limit >= 0)
    ? Math.min(candidates.length, limit)
    : candidates.length

  var out = []
  for (var k = 0; k < keepCount; k++) {
    var item = candidates[k]
    var entry = item.entry

    var parsedArgv = parseExecArgv(entry.execArgv)
    var argvStr = parsedArgv
      ? JSON.stringify(parsedArgv)
      : (typeof entry.execArgv === "string" ? bounded(entry.execArgv, MAX_BODY) : "")

    var parsedExecActions = parseExecActions(entry.execActions)
    var execActionsStr = parsedExecActions ? JSON.stringify(parsedExecActions) : ""

    var pid = Number(entry.senderPid || 0)
    if (!isFinite(pid) || pid < 0) pid = 0
    pid = Math.floor(pid)

    var urgency = typeof entry.urgency === "number" && isFinite(entry.urgency) ? Math.floor(entry.urgency) : 1
    if (urgency < 0 || urgency > 2) urgency = 1

    out.push({
      key: item.key,
      id: item.origId,
      originalId: item.origId,
      isLive: item.isLive,
      senderPid: pid,
      source: bounded(String(entry.source || ""), MAX_SOURCE),
      app: bounded(String(entry.app || ""), MAX_APP_NAME),
      appIcon: bounded(String(entry.appIcon || ""), MAX_APP_NAME),
      summary: bounded(String(entry.summary || ""), MAX_SUMMARY),
      body: bounded(String(entry.body || ""), MAX_BODY),
      image: typeof entry.image === "string" ? bounded(entry.image, MAX_IMAGE_PATH * 3) : "",
      preview: typeof entry.preview === "string" ? bounded(entry.preview, MAX_IMAGE_PATH * 3) : "",
      file: typeof entry.file === "string" ? bounded(entry.file, MAX_IMAGE_PATH * 3) : "",
      exec: typeof entry.exec === "string" ? bounded(entry.exec, MAX_BODY) : "",
      glyph: safeGlyph(entry.glyph),
      execArgv: argvStr,
      execActions: execActionsStr,
      urgency: urgency,
      timestamp: item.timestamp
    })
  }
  return out
}

// Lightweight unread count for the bar's GUI thread: scans only identity and
// timestamp (capped at MAX_SCAN_ENTRIES per source list) with zero body copies
// or execArgv/execActions parsing.
function countUnreadEntries(liveEntries, historyEntries, seenMs, tombstone) {
  var seen = Number(seenMs || 0)
  if (!isFinite(seen) || seen < 0) seen = 0
  seen = Math.floor(seen)

  var tb = normalizeTombstone(tombstone)
  var dismissedSet = Object.create(null)
  for (var d = 0; d < tb.dismissedKeys.length; d++) dismissedSet[tb.dismissedKeys[d]] = true

  var seenKeys = Object.create(null)
  var count = 0

  function countList(list, takeTail) {
    if (!Array.isArray(list) || list.length === 0) return
    var start = takeTail && list.length > MAX_SCAN_ENTRIES ? list.length - MAX_SCAN_ENTRIES : 0
    var end = takeTail ? list.length : Math.min(list.length, MAX_SCAN_ENTRIES)
    for (var i = start; i < end; i++) {
      var entry = list[i]
      if (!entry || typeof entry !== "object" || Array.isArray(entry)) continue
      if (entry.key === undefined && entry.id === undefined && entry.originalId === undefined
          && entry.ts === undefined && entry.timestamp === undefined) continue

      var origId = Number(entry.originalId || entry.id || 0)
      if (!isFinite(origId) || origId < 0) origId = 0
      origId = Math.floor(origId)

      var stamp = normalizeTimestamp(entry)
      var key = resolveEntryKey(entry, stamp, origId)
      if (!key || seenKeys[key]) continue
      seenKeys[key] = true

      if (stamp <= seen) continue
      if (tb.clearedBefore > 0 && stamp <= tb.clearedBefore) continue
      if (dismissedSet[key] === true) continue
      count += 1
    }
  }

  countList(liveEntries, true)
  countList(historyEntries, false)
  return count
}

function extractMediaCandidates(entries) {
  if (!Array.isArray(entries)) return []
  var out = []
  var seen = Object.create(null)

  function pushPath(raw) {
    var p = localImagePath(raw)
    if (!p || seen[p]) return
    seen[p] = true
    out.push(p)
  }

  for (var i = 0; i < entries.length; i++) {
    var entry = entries[i]
    if (!entry || typeof entry !== "object") continue
    if (entry.image) pushPath(entry.image)
    if (entry.preview) pushPath(entry.preview)
    if (entry.file) pushPath(entry.file)
    var media = extractMediaFilePath(entry.file || entry.execArgv || entry.exec)
    if (media) pushPath(media)
  }
  return out
}

function entriesSignature(entries, dayFn) {
  if (!Array.isArray(entries) || entries.length === 0) return "[]"
  var parts = []
  for (var i = 0; i < entries.length; i++) {
    var e = entries[i]
    parts.push([
      e.key,
      e.timestamp,
      e.isLive ? 1 : 0,
      e.urgency,
      e.app,
      e.appIcon,
      e.source,
      e.senderPid,
      e.summary,
      e.body,
      e.glyph,
      e.execArgv,
      e.execActions,
      e.image,
      e.preview,
      e.file,
      typeof dayFn === "function" ? dayFn(e.timestamp) : ""
    ])
  }
  return JSON.stringify(parts)
}

if (typeof module !== "undefined" && module.exports) {
  module.exports = {
    MAX_APP_NAME: MAX_APP_NAME,
    MAX_SUMMARY: MAX_SUMMARY,
    MAX_BODY: MAX_BODY,
    MAX_URL: MAX_URL,
    MAX_IMAGE_PATH: MAX_IMAGE_PATH,
    MAX_EXEC_ARGS: MAX_EXEC_ARGS,
    MAX_ACTIONS: MAX_ACTIONS,
    MAX_EXEC_ACTIONS: MAX_EXEC_ACTIONS,
    MAX_CARD_ACTIONS: MAX_CARD_ACTIONS,
    MAX_ACTION_LABEL: MAX_ACTION_LABEL,
    MAX_ACTION_ID: MAX_ACTION_ID,
    MAX_SOURCE: MAX_SOURCE,
    MAX_QUIET_BYTES: MAX_QUIET_BYTES,
    MAX_HISTORY_ENTRIES: MAX_HISTORY_ENTRIES,
    MAX_SCAN_ENTRIES: MAX_SCAN_ENTRIES,
    MAX_TOMBSTONE_KEYS: MAX_TOMBSTONE_KEYS,
    KEY_REGEX: KEY_REGEX,
    ICON_NAME_REGEX: ICON_NAME_REGEX,
    bounded: bounded,
    containsControlChars: containsControlChars,
    isValidKey: isValidKey,
    resolveEntryKey: resolveEntryKey,
    isValidIconName: isValidIconName,
    iconSlug: iconSlug,
    isSafeLookupName: isSafeLookupName,
    isFocusableApp: isFocusableApp,
    safeGlyph: safeGlyph,
    localImagePath: localImagePath,
    localImageUrl: localImageUrl,
    verifiedLocalImageUrl: verifiedLocalImageUrl,
    isVideoFile: isVideoFile,
    isImageFile: isImageFile,
    isMediaFile: isMediaFile,
    resolvePreviewSource: resolvePreviewSource,
    themedIconCandidates: themedIconCandidates,
    desktopLookupCandidates: desktopLookupCandidates,
    parseExecArgv: parseExecArgv,
    parseExecActions: parseExecActions,
    sanitizeSenderActions: sanitizeSenderActions,
    buildCardActions: buildCardActions,
    extractMediaFilePath: extractMediaFilePath,
    normalizeTombstone: normalizeTombstone,
    isEntryDismissed: isEntryDismissed,
    readableBody: readableBody,
    hasNativeEntryStore: hasNativeEntryStore,
    hasNativeDndControl: hasNativeDndControl,
    normalizeTimestamp: normalizeTimestamp,
    parseQuietState: parseQuietState,
    parseSeenTimestamp: parseSeenTimestamp,
    collectNotificationEntries: collectNotificationEntries,
    countUnreadEntries: countUnreadEntries,
    extractMediaCandidates: extractMediaCandidates,
    entriesSignature: entriesSignature
  }
}
