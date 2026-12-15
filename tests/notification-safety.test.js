"use strict"

const test = require("node:test")
const assert = require("node:assert/strict")
const fs = require("node:fs")
const os = require("node:os")
const path = require("node:path")
const { execFileSync, spawnSync } = require("node:child_process")

const Safety = require("../NotificationSafety.js")

const REPO_ROOT = path.resolve(__dirname, "..")
const UNREAD_BIN = path.join(REPO_ROOT, "bin", "glance-unread")
const THUMB_BIN = path.join(REPO_ROOT, "bin", "glance-thumb")
const HISTORY_QML_PATH = path.join(REPO_ROOT, "NotificationHistory.qml")

function withTempDir(fn) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "glance-safety-test-"))
  try {
    return fn(dir)
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
}

function commandExists(cmd) {
  const res = spawnSync("which", [cmd], { encoding: "utf8" })
  return res.status === 0
}

// Extract a concatenated JS string literal property or command element from NotificationHistory.qml
function extractQmlStringBlock(qmlText, anchor, endMarker) {
  const start = qmlText.indexOf(anchor)
  assert.notEqual(start, -1, `anchor not found: ${anchor}`)
  const end = qmlText.indexOf(endMarker, start)
  assert.notEqual(end, -1, `endMarker not found: ${endMarker}`)
  const slice = qmlText.slice(start + anchor.length, end)
  const literals = []
  const re = /"((?:[^"\\]|\\.)*)"/g
  let m
  while ((m = re.exec(slice)) !== null) {
    literals.push(JSON.parse(`"${m[1]}"`))
  }
  return literals.join("")
}

test("localImagePath and localImageUrl enforce Security.js path rules", () => {
  assert.equal(Safety.localImagePath("/tmp/shot.png"), "/tmp/shot.png")
  assert.equal(Safety.localImagePath("/home/user/My Pics/shot 1.png"), "/home/user/My Pics/shot 1.png")
  assert.equal(Safety.localImagePath("/run/user/1000/shot.png"), "/run/user/1000/shot.png")
  assert.equal(Safety.localImagePath("file:///tmp/my%20pic.png"), "/tmp/my pic.png")
  assert.equal(Safety.localImagePath("FILE:///tmp/a.png"), "/tmp/a.png")
  assert.equal(Safety.localImagePath("image://icon//tmp/a.png"), "/tmp/a.png")
  assert.equal(Safety.localImageUrl("/tmp/my pic.png"), "file:///tmp/my%20pic.png")
  assert.equal(Safety.localImageUrl("file:///tmp/my%20pic.png"), "file:///tmp/my%20pic.png")

  const rejected = [
    "",
    null,
    undefined,
    123,
    "relative/path.png",
    "/dev/zero",
    "/dev/tty",
    "/dev/shm/hang.png",
    "/proc/self/fd/13",
    "/proc/self/environ",
    "/sys/class/net/lo",
    "/run/dbus/system_bus_socket",
    "/var/run/utmp",
    "/run/user/1000",
    "/run/user/1000/",
    "/tmp/../etc/passwd",
    "/tmp/./pic.png",
    "//etc/passwd",
    "/tmp/dir/",
    "file:////example.com/pic.png",
    "file://localhost/tmp/pic.png",
    "file:///tmp/pic.png?foo=1",
    "file:///tmp/pic.png#bar",
    "file:///tmp/%2e%2e/etc/passwd",
    "file:///tmp/%ZZ.png",
    "file:///tmp/bad%00.png",
    "/tmp/bad\n.png",
    "/tmp/bad\r.png",
    "/tmp/bad\u0000.png",
    "/tmp/bad\x1b.png",
    "/tmp/bad\x7f.png",
    "/tmp/bad\x9f.png",
    "https://example.com/pic.png",
    "http://example.com/pic.png",
    "image://qsimage/1/2",
    "image://other/provider",
    "image://icon/firefox",
    '<img src="https://evil.example/tracker.png">',
    '<img src="file:///tmp/pic.png">',
    "<img src=/tmp/pic.png >",
    "/" + "a".repeat(Safety.MAX_IMAGE_PATH)
  ]
  for (const input of rejected) {
    assert.equal(Safety.localImagePath(input), "", `expected rejection for ${JSON.stringify(input)}`)
    assert.equal(Safety.localImageUrl(input), "", `expected empty URL for ${JSON.stringify(input)}`)
  }
})

test("verifiedLocalImageUrl and resolvePreviewSource require regular-file verification", () => {
  const verified = {
    "/tmp/real.png": true,
    "/home/tiago/Videos/rec.mp4": true,
    // Even if tampered into verified map, kernel/traversal paths stay blocked:
    "/dev/zero": true,
    "/tmp/../etc/passwd.png": true
  }

  assert.equal(Safety.verifiedLocalImageUrl("/tmp/real.png", verified), "file:///tmp/real.png")
  assert.equal(Safety.verifiedLocalImageUrl("file:///tmp/real.png", verified), "file:///tmp/real.png")
  // FIFO-like unverified path is rejected before binding to Image.source
  assert.equal(Safety.verifiedLocalImageUrl("/tmp/fifo.png", verified), "")
  assert.equal(Safety.verifiedLocalImageUrl("/dev/shm/fifo.png", verified), "")
  assert.equal(Safety.verifiedLocalImageUrl("/dev/zero", verified), "")
  assert.equal(Safety.verifiedLocalImageUrl("/tmp/../etc/passwd.png", verified), "")
  assert.equal(Safety.verifiedLocalImageUrl("/tmp/real.png", null), "")

  assert.equal(Safety.resolvePreviewSource("/tmp/real.png", "", verified), "file:///tmp/real.png")
  assert.equal(Safety.resolvePreviewSource("", "/tmp/real.png", verified), "file:///tmp/real.png")
  assert.equal(Safety.resolvePreviewSource("", "/home/tiago/Videos/rec.mp4", verified), "")
  assert.equal(Safety.resolvePreviewSource("https://evil.example/tracker.png", "", verified), "")
  assert.equal(Safety.resolvePreviewSource("image://evil/x", "", verified), "")
  assert.equal(Safety.resolvePreviewSource("/tmp/fifo.png", "/tmp/fifo2.png", verified), "")
})

test("isValidKey and resolveEntryKey enforce strict key regex", () => {
  assert.equal(Safety.isValidKey("n1a2b3"), true)
  assert.equal(Safety.isValidKey("1700000000000-42"), true)
  assert.equal(Safety.isValidKey("A_b-C_9"), true)
  assert.equal(Safety.isValidKey("a".repeat(120)), true)

  for (const bad of [
    "",
    "a".repeat(121),
    "../secret",
    "a/b",
    "foo.json",
    "foo bar",
    "key\n",
    "<script>",
    null,
    undefined,
    123
  ]) {
    assert.equal(Safety.isValidKey(bad), false, `expected invalid key: ${JSON.stringify(bad)}`)
  }

  // Explicit invalid key must not fall back to derived timestamp-id key
  assert.equal(Safety.resolveEntryKey({ key: "../evil" }, 1700000000000, 1), "")
  assert.equal(Safety.resolveEntryKey({ key: "" }, 1700000000000, 1), "")
  // Missing key derives valid fallback
  assert.equal(Safety.resolveEntryKey({}, 1700000000000, 7), "1700000000000-7")
})

test("icon-name and app-name helpers reject paths, URIs, markup, and control chars", () => {
  assert.equal(Safety.isValidIconName("zen-browser"), true)
  assert.equal(Safety.isValidIconName("org.telegram.desktop"), true)
  assert.equal(Safety.isValidIconName("App_1.0"), true)

  for (const badIcon of [
    "",
    "-leading-dash",
    ".leading-dot",
    "..",
    "../etc/passwd",
    "/dev/zero",
    "/proc/self/fd/13",
    "file:///tmp/a.png",
    "image://icon/firefox",
    "Google Chrome",
    "bad\nicon",
    "<img src=x>",
    "a".repeat(257)
  ]) {
    assert.equal(Safety.isValidIconName(badIcon), false, `expected invalid icon: ${JSON.stringify(badIcon)}`)
  }

  // Never treat app or appIcon paths/URIs as icon lookups
  for (const pathLike of [
    "/dev/zero",
    "/dev/tty",
    "/proc/self/fd/13",
    "/tmp/fifo.png",
    "file:///tmp/fifo.png",
    "image://provider/x",
    "../../etc/passwd",
    '<img src="https://evil.example/a.png">'
  ]) {
    assert.deepEqual(Safety.themedIconCandidates(pathLike), [])
    assert.deepEqual(Safety.desktopLookupCandidates(pathLike, true), [])
  }

  assert.deepEqual(Safety.themedIconCandidates("Google Chrome"), ["google-chrome"])
  assert.deepEqual(Safety.desktopLookupCandidates("Google Chrome", true), [
    "Google Chrome",
    "google chrome",
    "googlechrome"
  ])

  assert.equal(Safety.isFocusableApp("Firefox"), true)
  assert.equal(Safety.isFocusableApp("Google Chrome"), true)
  assert.equal(Safety.isFocusableApp(".*"), true) // safe: launchOrFocusScript uses fixed-string match
  assert.equal(Safety.isFocusableApp("notify-send"), false)
  assert.equal(Safety.isFocusableApp("omarchy-action"), false)
  assert.equal(Safety.isFocusableApp("App\nName"), false)
  assert.equal(Safety.isFocusableApp("App\rName"), false)
  assert.equal(Safety.isFocusableApp("App\x00Name"), false)
  assert.equal(Safety.isFocusableApp("App\x1bName"), false)
  assert.equal(Safety.isFocusableApp("   "), false)
  assert.equal(Safety.isFocusableApp("a".repeat(257)), false)
})

test("extractMediaFilePath blocks https URLs, markup, kernel paths, and traversal", () => {
  assert.equal(Safety.extractMediaFilePath("/tmp/shot.png"), "/tmp/shot.png")
  assert.equal(Safety.extractMediaFilePath(["imv", "/tmp/my shot.png"]), "/tmp/my shot.png")
  assert.equal(Safety.extractMediaFilePath('["imv","file:///tmp/my%20shot.png"]'), "/tmp/my shot.png")
  assert.equal(Safety.extractMediaFilePath(["sh", "-c", "imv '/tmp/shot 1.png'"]), "/tmp/shot 1.png")
  assert.equal(Safety.extractMediaFilePath(["sh", "-c", "mpv --file=/home/user/Videos/rec.mp4"]), "/home/user/Videos/rec.mp4")
  assert.equal(Safety.extractMediaFilePath(["sh", "-c", 'mpv --file="/home/user/Videos/my rec.mp4"']), "/home/user/Videos/my rec.mp4")

  // HTTPS / HTTP URLs must never match //example.com/pic.png
  assert.equal(Safety.extractMediaFilePath("https://example.com/pic.png"), "")
  assert.equal(Safety.extractMediaFilePath("http://example.com/clip.mp4"), "")
  assert.equal(Safety.extractMediaFilePath(["curl", "https://example.com/pic.png"]), "")
  assert.equal(Safety.extractMediaFilePath(["sh", "-c", "echo https://example.com/?img=/tmp/a.png"]), "")
  assert.equal(Safety.extractMediaFilePath(["sh", "-c", "echo /foo https://example.com/pic.png"]), "")

  // If https URL precedes a real local path, skip URL and match the real path
  assert.equal(
    Safety.extractMediaFilePath(["sh", "-c", "echo https://example.com/x.png && imv /tmp/real.png"]),
    "/tmp/real.png"
  )

  // Kernel, traversal, control chars, and markup-shaped inputs
  assert.equal(Safety.extractMediaFilePath(["imv", "/dev/shm/hang.png"]), "")
  assert.equal(Safety.extractMediaFilePath(["imv", "/proc/self/fd/1.png"]), "")
  assert.equal(Safety.extractMediaFilePath(["imv", "/tmp/../etc/a.png"]), "")
  assert.equal(Safety.extractMediaFilePath(["imv", "file:////evil.com/a.png"]), "")
  assert.equal(Safety.extractMediaFilePath(["imv", "/tmp/bad\n.png"]), "")
  assert.equal(Safety.extractMediaFilePath('<img src="https://evil.example/tracker.png">'), "")
  assert.equal(Safety.extractMediaFilePath('<img src="/tmp/a.png">'), "")
  assert.equal(Safety.extractMediaFilePath("<img src=/tmp/a.png >"), "")
})

test("parseExecArgv enforces stock Security.js limits", () => {
  assert.deepEqual(Safety.parseExecArgv(["imv", "/tmp/a.png"]), ["imv", "/tmp/a.png"])
  assert.deepEqual(Safety.parseExecArgv('["imv","/tmp/a.png"]'), ["imv", "/tmp/a.png"])
  assert.deepEqual(Safety.parseExecArgv(Array.from({ length: 32 }, (_, i) => i === 0 ? "cmd" : "arg")), [
    "cmd",
    ...Array.from({ length: 31 }, () => "arg")
  ])

  assert.equal(Safety.parseExecArgv([]), null)
  assert.equal(Safety.parseExecArgv("[]"), null)
  assert.equal(Safety.parseExecArgv("imv /tmp/a.png"), null)
  assert.equal(Safety.parseExecArgv(["-rf", "/"]), null)
  assert.equal(Safety.parseExecArgv(["", "arg"]), null)
  assert.equal(Safety.parseExecArgv(["cmd", "bad\u0000arg"]), null)
  assert.equal(Safety.parseExecArgv(["cmd", 42]), null)
  assert.equal(Safety.parseExecArgv(Array.from({ length: 33 }, () => "x")), null)
  assert.equal(Safety.parseExecArgv(["cmd", "x".repeat(Safety.MAX_URL + 1)]), null)
  assert.equal(Safety.parseExecArgv(JSON.stringify(["cmd", "a".repeat(Safety.MAX_BODY)])), null)
})

test("tombstone and readableBody helpers handle filtering and markup", () => {
  const tb = Safety.normalizeTombstone({
    clearedBefore: 1000,
    dismissedKeys: ["k1", "../bad", "k2", "k1"]
  })
  assert.deepEqual(tb, { clearedBefore: 1000, dismissedKeys: ["k1", "k2"] })

  assert.equal(Safety.isEntryDismissed("k3", 999, tb), true)
  assert.equal(Safety.isEntryDismissed("k3", 1000, tb), true)
  assert.equal(Safety.isEntryDismissed("k3", 1001, tb), false)
  assert.equal(Safety.isEntryDismissed("k2", 2000, tb), true)
  assert.equal(Safety.isEntryDismissed("../bad", 2000, tb), true)

  const zeroTb = Safety.normalizeTombstone({ clearedBefore: 0, dismissedKeys: ["k1"] })
  assert.equal(Safety.isEntryDismissed("k2", 0, zeroTb), false)
  assert.equal(Safety.isEntryDismissed("k1", 0, zeroTb), true)

  assert.equal(
    Safety.readableBody('Hello<img src="https://evil.example/x.png"><br/><b>World</b>'),
    "Hello\nWorld"
  )
})

test("bin/glance-unread enforces 0700/0600 permissions, symlink safety, and tombstones", () => {
  withTempDir((tmp) => {
    const stateHome = path.join(tmp, "state")
    const popupsDir = path.join(stateHome, "omarchy", "notifications")
    const histDir = path.join(popupsDir, "history")
    fs.mkdirSync(histDir, { recursive: true })

    fs.writeFileSync(
      path.join(popupsDir, "history.json"),
      JSON.stringify([
        { key: "k1", ts: 1000, summary: "One" },
        { key: "k2", ts: 2000, summary: "Two" },
        { key: "k3", ts: 3000, summary: "Three" },
        { key: "../bad", ts: 4000, summary: "Bad key" }
      ])
    )

    const env = { ...process.env, XDG_STATE_HOME: stateHome, HOME: tmp }

    const runUnread = (args) =>
      JSON.parse(execFileSync(UNREAD_BIN, args, { env, encoding: "utf8" }))

    // Initial unread count excludes invalid key "../bad"
    assert.deepEqual(runUnread(["unread"]), { ok: true, unread: 3 })

    // Verify private directory permissions (0700)
    const glanceState = path.join(stateHome, "omarchy-glance")
    assert.equal(fs.statSync(glanceState).mode & 0o777, 0o700)

    // Single dismiss removes k2 from unread count even before Service.qml rewrites history.json
    assert.deepEqual(runUnread(["dismiss-key", "k2"]), { ok: true, key: "k2" })
    assert.equal(fs.statSync(path.join(glanceState, "tombstone.json")).mode & 0o777, 0o600)
    assert.deepEqual(runUnread(["unread"]), { ok: true, unread: 2 })

    // Reject path-traversal key in dismiss-key
    const badDismiss = spawnSync(UNREAD_BIN, ["dismiss-key", "../evil"], { env, encoding: "utf8" })
    assert.notEqual(badDismiss.status, 0)

    // Clear all up to 2,500,000 ms (ts=2000 -> 2,000,000 ms; ts=3000 -> 3,000,000 ms)
    assert.deepEqual(runUnread(["clear-all", "2500000"]), { ok: true, clearedBefore: 2500000 })
    assert.equal(fs.statSync(path.join(glanceState, "seen")).mode & 0o777, 0o600)
    assert.deepEqual(runUnread(["unread"]), { ok: true, unread: 1 })

    // Clear all past all entries
    assert.deepEqual(runUnread(["clear-all", "3500000"]), { ok: true, clearedBefore: 3500000 })
    assert.deepEqual(runUnread(["unread"]), { ok: true, unread: 0 })

    // Symlinked seen file is replaced safely without writing through symlink
    const targetOutside = path.join(tmp, "outside.txt")
    fs.writeFileSync(targetOutside, "untouched\n")
    fs.unlinkSync(path.join(glanceState, "seen"))
    fs.symlinkSync(targetOutside, path.join(glanceState, "seen"))
    assert.deepEqual(runUnread(["mark-seen", "12345"]), { ok: true, seen: 12345 })
    assert.equal(fs.readFileSync(targetOutside, "utf8"), "untouched\n")
    assert.equal(fs.lstatSync(path.join(glanceState, "seen")).isSymbolicLink(), false)

    // Symlinked glance_state directory is refused
    fs.rmSync(glanceState, { recursive: true, force: true })
    const dirTarget = path.join(tmp, "sym-target")
    fs.mkdirSync(dirTarget)
    fs.symlinkSync(dirTarget, glanceState)
    const symRun = spawnSync(UNREAD_BIN, ["unread"], { env, encoding: "utf8" })
    assert.notEqual(symRun.status, 0)
  })
})

test("bin/glance-thumb restricts thumbnails to XDG videos dir, rejects FIFOs, and uses -protocol_whitelist file", () => {
  if (!commandExists("ffmpeg")) return

  withTempDir((tmp) => {
    const stateHome = path.join(tmp, "state")
    const configHome = path.join(tmp, "config")
    const videosDir = path.join(tmp, "Videos")
    const siblingDir = path.join(tmp, "VideosEvil")
    fs.mkdirSync(configHome, { recursive: true })
    fs.mkdirSync(videosDir, { recursive: true })
    fs.mkdirSync(siblingDir, { recursive: true })
    fs.writeFileSync(path.join(configHome, "user-dirs.dirs"), `XDG_VIDEOS_DIR="${videosDir}"\n`)

    const validVid = path.join(videosDir, "clip.mp4")
    const outsideVid = path.join(siblingDir, "outside.mp4")
    const homeVid = path.join(tmp, "home-direct.mp4")
    const symlinkEscape = path.join(videosDir, "escape.mp4")
    const fifoVid = path.join(videosDir, "hang.mp4")

    // Generate one tiny valid mp4 and copy it
    execFileSync(
      "ffmpeg",
      ["-f", "lavfi", "-i", "color=c=black:s=64x64:d=1", "-t", "0.5", validVid, "-y"],
      { stdio: "ignore" }
    )
    fs.copyFileSync(validVid, outsideVid)
    fs.copyFileSync(validVid, homeVid)
    fs.symlinkSync(outsideVid, symlinkEscape)
    execFileSync("mkfifo", [fifoVid])

    const env = { ...process.env, HOME: tmp, XDG_STATE_HOME: stateHome, XDG_CONFIG_HOME: configHome }

    // Outside videos dir, sibling prefix, symlink escape, and FIFO must all be skipped cleanly
    const out1 = execFileSync(
      THUMB_BIN,
      [validVid, outsideVid, homeVid, symlinkEscape, fifoVid],
      { env, encoding: "utf8" }
    ).trim()

    const lines1 = out1 ? out1.split("\n").map((l) => JSON.parse(l)) : []
    assert.equal(lines1.length, 1)
    assert.equal(lines1[0].file, validVid)
    assert.equal(fs.statSync(path.join(stateHome, "omarchy-glance", "thumbs")).mode & 0o777, 0o700)
    assert.equal(fs.statSync(lines1[0].thumb).mode & 0o777, 0o600)

    // Test when xdg-user-dir falls back to $HOME (no user-dirs.dirs): $HOME/home-direct.mp4 must be refused
    const emptyConfig = path.join(tmp, "empty-config")
    fs.mkdirSync(emptyConfig, { recursive: true })
    const outFallback = execFileSync(
      THUMB_BIN,
      [homeVid, validVid],
      { env: { ...env, XDG_CONFIG_HOME: emptyConfig }, encoding: "utf8" }
    ).trim()
    const fallbackLines = outFallback ? outFallback.split("\n").map((l) => JSON.parse(l)) : []
    assert.equal(fallbackLines.length, 1)
    assert.equal(fallbackLines[0].file, validVid)

    // Test the ffmpeg fallback path explicitly (mask ffmpegthumbnailer via custom bin dir)
    const fakeBin = path.join(tmp, "bin")
    fs.mkdirSync(fakeBin, { recursive: true })
    fs.writeFileSync(path.join(fakeBin, "ffmpegthumbnailer"), "#!/bin/sh\nexit 127\n", { mode: 0o644 })
    // Remove cache so ffmpeg runs fresh
    fs.rmSync(path.join(stateHome, "omarchy-glance", "thumbs"), { recursive: true, force: true })
    // Symlink every needed tool except ffmpegthumbnailer into fakeBin, or shadow PATH with a non-exec file + ffmpeg
    const cleanPath = `${fakeBin}:/usr/bin:/bin`
    // Note: non-executable file in fakeBin skips command -v ffmpegthumbnailer!
    const outFfmpeg = execFileSync(THUMB_BIN, [validVid], {
      env: { ...env, PATH: cleanPath },
      encoding: "utf8"
    }).trim()
    const ffmpegLines = outFfmpeg ? outFfmpeg.split("\n").map((l) => JSON.parse(l)) : []
    assert.equal(ffmpegLines.length, 1)
    assert.equal(fs.existsSync(ffmpegLines[0].thumb), true)

    // Also confirm the script passes a protocol whitelist to ffmpeg, and that
    // --stdin reads paths from stdin so they stay out of argv
    const thumbScript = fs.readFileSync(THUMB_BIN, "utf8")
    assert.match(thumbScript, /ffmpeg\b[^\n]*-protocol_whitelist\s+file\b/)
    const viaStdin = execFileSync(THUMB_BIN, ["--stdin"], {
      env,
      encoding: "utf8",
      input: `${validVid}\n/etc/passwd\n--end--\n`
    }).trim()
    const stdinLines = viaStdin ? viaStdin.split("\n").map((l) => JSON.parse(l)) : []
    assert.equal(stdinLines.length, 1)
    assert.equal(stdinLines[0].file, validVid)
  })
})

test("NotificationHistory.qml historyLoader checks regular files, rejects FIFOs/https, and honors tombstones", () => {
  const qml = fs.readFileSync(HISTORY_QML_PATH, "utf8")
  const loaderScript = extractQmlStringBlock(qml, 'historyLoader.command = ["bash", "-c",', '"--", popupDir')

  // Verify Component.onCompleted calls reload(), not refresh()
  assert.match(qml, /Component\.onCompleted:\s*reload\(\)/)
  // Verify nonexistent stock calls and internal history mutations stay absent:
  // Glance reads liveEntries/historyEntries reactively (never mutates them or
  // calls saveSoon), uses Service.qml's public methods when present, and keeps
  // the tombstone + public IPC fallback intact.
  assert.equal(qml.includes("clearHistory"), false)
  assert.equal(qml.includes("notifications clear"), false)
  assert.equal(qml.includes("saveSoon"), false)
  assert.equal(/notificationService\.(historyEntries|liveEntries)\s*=/.test(qml), false)
  assert.match(qml, /\["omarchy-shell", "-q", "notifications", "dismissAll"\]/)
  assert.match(qml, /"clear-all"|clear-all/)
  assert.match(qml, /dismiss-key/)
  // Verify openNotification runs parseExecArgv before xdg-open, drops entry.image, and passes --
  const openStart = qml.indexOf("function openNotification(")
  const openEnd = qml.indexOf("function launchApp(", openStart)
  const openFn = qml.slice(openStart, openEnd)
  assert.ok(openFn.indexOf("parseExecArgv") < openFn.indexOf("xdg-open"))
  assert.equal(openFn.includes("entry.image"), false)
  assert.match(openFn, /\["xdg-open",\s*"--",\s*filePath\]/)
  // Verify all Text elements explicitly set Text.PlainText
  const textBlocks = [...qml.matchAll(/\bText\s*\{[^}]*\}/gs)]
  assert.ok(textBlocks.length >= 10)
  for (const m of textBlocks) {
    assert.match(m[0], /textFormat:\s*Text\.PlainText/, `missing PlainText in: ${m[0]}`)
  }

  withTempDir((tmp) => {
    const stateHome = path.join(tmp, "state")
    const popupsDir = path.join(stateHome, "omarchy", "notifications")
    const histDir = path.join(popupsDir, "history")
    const glanceState = path.join(stateHome, "omarchy-glance")
    fs.mkdirSync(histDir, { recursive: true })
    fs.mkdirSync(glanceState, { recursive: true })

    const realPng = path.join(tmp, "real.png")
    const fifoPng = path.join(tmp, "fifo.png")
    const devLinkPng = path.join(tmp, "devlink.png")
    fs.writeFileSync(realPng, "PNGDATA")
    execFileSync("mkfifo", [fifoPng])
    fs.symlinkSync("/dev/zero", devLinkPng)

    fs.writeFileSync(
      path.join(glanceState, "tombstone.json"),
      JSON.stringify({ clearedBefore: 1500, dismissedKeys: ["k_dismissed"] })
    )

    fs.writeFileSync(
      path.join(popupsDir, "history.json"),
      JSON.stringify([
        { key: "k_old", timestamp: 1000, summary: "Cleared" },
        { key: "k_dismissed", timestamp: 2000, summary: "Dismissed" },
        { key: "../traversal", timestamp: 2500, summary: "Bad key" },
        {
          key: "k_real",
          timestamp: 3000,
          summary: "Real",
          image: realPng,
          execArgv: ["imv", realPng]
        },
        {
          key: "k_fifo",
          timestamp: 4000,
          summary: "FIFO",
          image: fifoPng,
          preview: devLinkPng,
          execArgv: ["curl", "https://evil.example/tracker.png"]
        }
      ])
    )

    const rawOut = execFileSync("bash", ["-c", loaderScript, "--", popupsDir, histDir, glanceState], {
      encoding: "utf8"
    })
    const parsed = JSON.parse(rawOut)
    assert.deepEqual(
      parsed.entries.map((e) => e.key),
      ["k_fifo", "k_real"]
    )
    assert.deepEqual(parsed.verifiedFiles, [realPng])
  })
})

test("NotificationHistory.qml launchOrFocusScript rejects control chars and avoids regex matching", () => {
  const qml = fs.readFileSync(HISTORY_QML_PATH, "utf8")
  const launchScript = extractQmlStringBlock(
    qml,
    "readonly property string launchOrFocusScript:",
    "Process {"
  )

  withTempDir((tmp) => {
    const appsDir = path.join(tmp, ".local", "share", "applications")
    const binDir = path.join(tmp, "bin")
    const logFile = path.join(tmp, "calls.log")
    fs.mkdirSync(appsDir, { recursive: true })
    fs.mkdirSync(binDir, { recursive: true })

    // Desktop file WITHOUT StartupWMClass
    fs.writeFileSync(
      path.join(appsDir, "my-app.desktop"),
      "[Desktop Entry]\nName=My App\nExec=my-app\n"
    )

    // Mock hyprctl, uwsm-app, omarchy-hyprland-focus-app
    fs.writeFileSync(
      path.join(binDir, "hyprctl"),
      `#!/usr/bin/env bash
if [[ "$1" == "clients" ]]; then
  printf '[{"class":"unrelated-terminal","address":"0xdeadbeef"}]\\n'
else
  printf 'hyprctl:%s\\n' "$*" >> "${logFile}"
fi
`,
      { mode: 0o755 }
    )
    fs.writeFileSync(
      path.join(binDir, "uwsm-app"),
      `#!/usr/bin/env bash
printf 'uwsm-app:%s\\n' "$*" >> "${logFile}"
`,
      { mode: 0o755 }
    )
    fs.writeFileSync(
      path.join(binDir, "omarchy-hyprland-focus-app"),
      `#!/usr/bin/env bash
printf 'focus-app:%s\\n' "$1" >> "${logFile}"
`,
      { mode: 0o755 }
    )

    const env = { ...process.env, HOME: tmp, PATH: `${binDir}:/usr/bin:/bin` }

    // 1. Control chars rejected immediately (nothing called)
    execFileSync("bash", ["-c", launchScript, "--", "My App\nEvil"], { env })
    assert.equal(fs.existsSync(logFile), false)

    // 2. Regex metacharacter app name ".*" must NOT match Name=My App and must escape before focus-app
    execFileSync("bash", ["-c", launchScript, "--", ".*"], { env })
    assert.equal(fs.readFileSync(logFile, "utf8").trim(), "focus-app:\\.\\*")

    // 3. Matching "My App" with empty StartupWMClass must NOT match unrelated-terminal via ||
    fs.unlinkSync(logFile)
    execFileSync("bash", ["-c", launchScript, "--", "My App"], { env })
    // wait briefly for background setsid uwsm-app to append? Run synchronously or wait up to 200ms
    const deadline = Date.now() + 500
    while (!fs.existsSync(logFile) && Date.now() < deadline) {
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10)
    }
    assert.equal(fs.readFileSync(logFile, "utf8").trim(), "uwsm-app:-- my-app.desktop")
  })
})

// Maintainer finding (marketplace #15001): notification text must never reach
// a child process's argv, which other local accounts can read in /proc.
test("historyLoader never puts notification text in child-process arguments", () => {
  const qml = fs.readFileSync(HISTORY_QML_PATH, "utf8")
  const loaderScript = extractQmlStringBlock(qml, 'historyLoader.command = ["bash", "-c",', '"--", popupDir')
  if (process.env.GLANCE_SKIP_STATIC !== "1") {
    assert.equal(/--argjson\s+entries|--arg\s+v\b|printf '%s\\n' "\$entries"/.test(loaderScript), false)
  }

  withTempDir((tmp) => {
    const popupsDir = path.join(tmp, "notifications")
    const histDir = path.join(popupsDir, "history")
    const glanceState = path.join(tmp, "glance")
    fs.mkdirSync(histDir, { recursive: true })
    fs.mkdirSync(glanceState, { recursive: true })
    const secret = "SECRET-" + process.pid + "-" + Date.now()
    const rows = []
    for (let i = 0; i < 30; i++) rows.push({ key: "k" + i, ts: 9999999999 - i, summary: secret, body: secret })
    fs.writeFileSync(path.join(popupsDir, "history.json"), JSON.stringify(rows))
    fs.writeFileSync(path.join(popupsDir, "live.json"), "[]")

    // Wrap every command the loader runs so each one logs its argv. Sampling
    // /proc instead misses short-lived children such as jq.
    const wrapDir = path.join(tmp, "wrap")
    const argvLog = path.join(tmp, "argv.log")
    fs.mkdirSync(wrapDir)
    for (const cmd of ["jq", "awk", "stat", "find", "realpath", "mktemp", "rm", "basename"]) {
      const real = spawnSync("bash", ["-c", `command -v ${cmd}`], { encoding: "utf8" }).stdout.trim()
      if (!real) continue
      fs.writeFileSync(path.join(wrapDir, cmd),
        `#!/bin/bash\nprintf '%s\\0' "$@" >> "${argvLog}"\nexec "${real}" "$@"\n`, { mode: 0o755 })
    }
    execFileSync("bash", ["-c", loaderScript, "--", popupsDir, histDir, glanceState], {
      env: { ...process.env, PATH: `${wrapDir}:${process.env.PATH}` },
      encoding: "utf8"
    })
    const logged = fs.existsSync(argvLog) ? fs.readFileSync(argvLog, "utf8") : ""
    assert.ok(logged.length > 0, "wrappers recorded the loader's commands")
    assert.equal(logged.includes(secret), false)
    // The private scratch directory is removed after each run.
    assert.deepEqual(fs.readdirSync(glanceState).filter((n) => n.startsWith(".load.")), [])
  })
})

// Regression: the loader's scratch files must not live where `glance-unread
// watch` looks, or deleting them reports a change, which reloads the list,
// which makes new scratch files: the list flickered about 26 times a second.
test("historyLoader scratch files do not trigger the notification watcher", () => {
  if (!commandExists("inotifywait")) return
  const qml = fs.readFileSync(HISTORY_QML_PATH, "utf8")
  const loaderScript = extractQmlStringBlock(qml, 'historyLoader.command = ["bash", "-c",', '"--", popupDir')

  withTempDir((tmp) => {
    const stateHome = path.join(tmp, "state")
    const popupsDir = path.join(stateHome, "omarchy", "notifications")
    const histDir = path.join(popupsDir, "history")
    const glanceState = path.join(stateHome, "omarchy-glance")
    fs.mkdirSync(histDir, { recursive: true })
    fs.mkdirSync(glanceState, { recursive: true, mode: 0o700 })
    fs.writeFileSync(path.join(popupsDir, "history.json"), JSON.stringify([{ key: "k1", ts: 9999999999, summary: "x" }]))
    fs.writeFileSync(path.join(popupsDir, "live.json"), "[]")

    // Watch exactly what `glance-unread watch` watches while the loader runs.
    const script = `
      inotifywait -m -q -e close_write -e moved_to -e delete --format '%e %w%f' "$1" "$2" "$3" > "$4" 2>/dev/null &
      w=$!
      sleep 0.3
      for i in 1 2 3; do bash -c "$LOADER" -- "$1" "$2" "$3" > /dev/null; done
      sleep 0.3
      kill "$w" 2>/dev/null; wait "$w" 2>/dev/null
      true`
    const events = path.join(tmp, "events.log")
    execFileSync("bash", ["-c", script, "--", popupsDir, histDir, glanceState, events], {
      env: { ...process.env, LOADER: loaderScript, XDG_STATE_HOME: stateHome },
      encoding: "utf8"
    })
    assert.equal(fs.readFileSync(events, "utf8").trim(), "")
    assert.deepEqual(fs.readdirSync(path.join(glanceState, "tmp")), [])
  })
})

// Regression: opening the panel writes Glance's own state (seen marker, lock),
// so the watcher must not watch that folder, or every open reloads the list
// again and image previews flicker.
test("glance-unread watch ignores Glance's own state folder", () => {
  if (!commandExists("inotifywait")) return
  withTempDir((tmp) => {
    const env = { ...process.env, XDG_STATE_HOME: tmp, HOME: tmp }
    const script = `
      "$1" watch > "$2" &
      w=$!
      sleep 0.4
      "$1" mark-seen > /dev/null
      "$1" dismiss-key abc_1 > /dev/null
      sleep 0.4
      kill "$w" 2>/dev/null; pkill -P "$w" 2>/dev/null; wait "$w" 2>/dev/null
      true`
    const out = path.join(tmp, "watch.out")
    execFileSync("bash", ["-c", script, "--", UNREAD_BIN, out], { env, encoding: "utf8" })
    assert.equal(fs.readFileSync(out, "utf8").trim(), "")
  })
})

// Regression: a reload that returns the same payload must not rebuild the
// list, so decoded image previews stay on screen.
test("NotificationHistory.replaceHistory skips identical payloads", () => {
  const qml = fs.readFileSync(HISTORY_QML_PATH, "utf8")
  const fn = qml.slice(qml.indexOf("function replaceHistory("), qml.indexOf("historyModel.clear()", qml.indexOf("function replaceHistory(")))
  assert.match(fn, /payloadText === root\.lastHistoryPayload && historyModel\.count > 0\) return/)
  // Local edits reset the cache so the next load always applies.
  assert.match(qml.slice(qml.indexOf("function dismissAll("), qml.indexOf("function isFocusableApp(")), /lastHistoryPayload = ""/)
  assert.match(qml.slice(qml.indexOf("function dismissHistoryKey("), qml.indexOf("function senderActionsFor(")), /lastHistoryPayload = ""/)
})

test("native service capability detection distinguishes full Service.qml, DND proxy, and null", () => {
  assert.equal(Safety.hasNativeEntryStore(null), false)
  assert.equal(Safety.hasNativeEntryStore({}), false)
  assert.equal(Safety.hasNativeDndControl(null), false)
  assert.equal(Safety.hasNativeDndControl({}), false)

  // Narrow PluginFirstPartyServiceApi proxy: DND only, no entry arrays
  const dndProxy = { doNotDisturb: false, setDoNotDisturb() {} }
  assert.equal(Safety.hasNativeEntryStore(dndProxy), false)
  assert.equal(Safety.hasNativeDndControl(dndProxy), true)

  // Full native omarchy.notifications Service.qml
  const fullService = {
    liveEntries: [],
    historyEntries: [],
    currentHistory() { return [] },
    doNotDisturb: true,
    setDoNotDisturb() {}
  }
  assert.equal(Safety.hasNativeEntryStore(fullService), true)
  assert.equal(Safety.hasNativeDndControl(fullService), true)
})

test("parseExecActions, sanitizeSenderActions, and buildCardActions validate and bound actions", () => {
  const validExec = [
    { label: "Open folder", argv: ["xdg-open", "/tmp"] },
    { label: "Copy", argv: ["wl-copy", "hello"] }
  ]
  assert.deepEqual(Safety.parseExecActions(JSON.stringify(validExec)), validExec)
  assert.deepEqual(Safety.parseExecActions(validExec), validExec)

  // Reject malformed / oversized / unsafe execActions
  assert.equal(Safety.parseExecActions(""), null)
  assert.equal(Safety.parseExecActions("[]"), null)
  assert.equal(Safety.parseExecActions([{ label: "", argv: ["true"] }]), null)
  assert.equal(Safety.parseExecActions([{ label: "Bad\nLabel", argv: ["true"] }]), null)
  assert.equal(Safety.parseExecActions([{ label: "Dash", argv: ["-rf", "/"] }]), null)
  assert.equal(
    Safety.parseExecActions([
      { label: "1", argv: ["a"] },
      { label: "2", argv: ["b"] },
      { label: "3", argv: ["c"] },
      { label: "4", argv: ["d"] }
    ]),
    null
  )

  // Sender actions exclude default/settings, deduplicate, and strip control chars
  const sender = Safety.sanitizeSenderActions([
    { id: "default", text: "Open" },
    { id: "settings", text: "Settings" },
    { id: "cfg", text: "Settings" },
    { id: "reply", text: "Reply\nNow" },
    { id: "reply", text: "Duplicate" },
    { id: "bad\nid", text: "Nope" },
    { id: "archive", text: "<b>Archive</b>" }
  ])
  assert.deepEqual(sender, [
    { id: "reply", text: "Reply Now" },
    { id: "archive", text: "<b>Archive</b>" }
  ])

  const combined = Safety.buildCardActions(JSON.stringify(validExec), sender)
  assert.equal(combined.length, 4)
  assert.deepEqual(
    combined.map((c) => ({ kind: c.kind, label: c.label })),
    [
      { kind: "exec", label: "Open folder" },
      { kind: "exec", label: "Copy" },
      { kind: "action", label: "Reply Now" },
      { kind: "action", label: "<b>Archive</b>" }
    ]
  )
})

test("collectNotificationEntries and countUnreadEntries merge live + history, respect tombstones, and dedupe", () => {
  const live = [
    {
      key: "k_live",
      originalId: 10,
      senderPid: 4242,
      source: "app.slack.com",
      app: "Slack",
      summary: "Live update",
      body: "Fresh body",
      ts: 5000.25,
      urgency: 2,
      execActions: JSON.stringify([{ label: "Mark read", argv: ["true"] }])
    },
    { key: "../bad", summary: "Traversal", ts: 9000 }
  ]
  const history = [
    // Duplicate key of live entry: live copy must win
    { key: "k_live", app: "Slack", summary: "Stale copy", ts: 4000 },
    { key: "k_hist_new", app: "Mail", summary: "Unread mail", ts: 4500 },
    { key: "k_dismissed", app: "Chat", summary: "Dismissed", ts: 4800 },
    { key: "k_cleared", app: "Chat", summary: "Old cleared", ts: 1000 }
  ]
  const tombstone = { clearedBefore: 2000000, dismissedKeys: ["k_dismissed"] }

  const entries = Safety.collectNotificationEntries(live, history, tombstone, 30)
  assert.deepEqual(
    entries.map((e) => ({ key: e.key, isLive: e.isLive, summary: e.summary, ts: e.timestamp })),
    [
      { key: "k_live", isLive: true, summary: "Live update", ts: 5000250 },
      { key: "k_hist_new", isLive: false, summary: "Unread mail", ts: 4500000 }
    ]
  )
  assert.equal(entries[0].senderPid, 4242)
  assert.equal(entries[0].source, "app.slack.com")
  assert.equal(entries[0].urgency, 2)
  assert.equal(Safety.parseExecActions(entries[0].execActions)[0].label, "Mark read")

  // Unread counting across seen threshold
  assert.equal(Safety.countUnreadEntries(live, history, 0, tombstone), 2)
  assert.equal(Safety.countUnreadEntries(live, history, 4500000, tombstone), 1)
  assert.equal(Safety.countUnreadEntries(live, history, 5000250, tombstone), 0)

  // Unread counting is not truncated by the 30-entry display cap
  const many = Array.from({ length: 45 }, (_, i) => ({
    key: `bulk_${i}`,
    ts: 6000 + i,
    summary: `Msg ${i}`
  }))
  assert.equal(Safety.collectNotificationEntries([], many, null, 30).length, 30)
  assert.equal(Safety.countUnreadEntries([], many, 0, null), 45)

  // Signature stability
  const sig1 = Safety.entriesSignature(entries, (ts) => `d:${ts}`)
  const sig2 = Safety.entriesSignature(entries, (ts) => `d:${ts}`)
  const sig3 = Safety.entriesSignature(entries, (ts) => `other:${ts}`)
  assert.equal(sig1, sig2)
  assert.notEqual(sig1, sig3)
})

test("parseQuietState, parseSeenTimestamp, and extractMediaCandidates validate inputs", () => {
  assert.deepEqual(Safety.parseQuietState('{"dnd":true}\n'), { dnd: true })
  assert.deepEqual(Safety.parseQuietState('{"dnd":false}'), { dnd: false })
  assert.deepEqual(Safety.parseQuietState('{"dnd":"true"}'), { dnd: false })
  assert.equal(Safety.parseQuietState(""), null)
  assert.equal(Safety.parseQuietState("not json"), null)
  assert.equal(Safety.parseQuietState("[]"), null)
  assert.equal(Safety.parseQuietState(" ".repeat(Safety.MAX_QUIET_BYTES + 1)), null)

  assert.equal(Safety.parseSeenTimestamp("1700000000000\n"), 1700000000000)
  assert.equal(Safety.parseSeenTimestamp("0"), 0)
  assert.equal(Safety.parseSeenTimestamp("-1"), 0)
  assert.equal(Safety.parseSeenTimestamp("abc"), 0)
  assert.equal(Safety.parseSeenTimestamp("1".repeat(17)), 0)

  const candidates = Safety.extractMediaCandidates([
    {
      image: "/tmp/a.png",
      preview: "file:///tmp/b.jpg",
      execArgv: JSON.stringify(["imv", "/tmp/c.webp"])
    },
    {
      image: "https://evil.example/x.png",
      file: "/dev/zero",
      execArgv: JSON.stringify(["mpv", "/tmp/a.png"])
    }
  ])
  assert.deepEqual(candidates, ["/tmp/a.png", "/tmp/b.jpg", "/tmp/c.webp"])
})

test("NotificationHistory.qml fileVerifierScript verifies regular files over stdin and rejects FIFOs/devices", () => {
  const qml = fs.readFileSync(HISTORY_QML_PATH, "utf8")
  const verifierScript = extractQmlStringBlock(
    qml,
    "readonly property string fileVerifierScript:",
    "Process {"
  )

  // Regression: applyVerifiedFiles must never trim verified paths (a trailing-space
  // regular file "/tmp/pic.png " must not trust an unchecked FIFO "/tmp/pic.png").
  const applyStart = qml.indexOf("function applyVerifiedFiles(")
  const applyEnd = qml.indexOf("readonly property string fileVerifierScript:", applyStart)
  const applyFn = qml.slice(applyStart, applyEnd)
  assert.match(applyFn, /Safety\.localImagePath\(lines\[i\]\)/)
  assert.equal(applyFn.includes("lines[i].trim()"), false)

  withTempDir((tmp) => {
    const realPng = path.join(tmp, "shot.png")
    const spacedRealPng = path.join(tmp, "tricky.png ")
    const trimmedFifoPng = path.join(tmp, "tricky.png")
    const fifoPng = path.join(tmp, "hang.png")
    const devLink = path.join(tmp, "zero.png")
    fs.writeFileSync(realPng, "PNG")
    fs.writeFileSync(spacedRealPng, "PNG")
    execFileSync("mkfifo", [trimmedFifoPng])
    execFileSync("mkfifo", [fifoPng])
    fs.symlinkSync("/dev/zero", devLink)

    const input = [
      realPng,
      spacedRealPng,
      trimmedFifoPng,
      fifoPng,
      devLink,
      "/proc/self/environ",
      "/tmp/../etc/passwd",
      "--end--"
    ].join("\n") + "\n"

    const rawOut = execFileSync("bash", ["-c", verifierScript], {
      input,
      encoding: "utf8"
    })
    const lines = rawOut.split("\n").filter((l) => l.length > 0)
    assert.deepEqual(lines, [realPng, spacedRealPng])
    const verifiedMap = {}
    for (const line of lines) {
      const p = Safety.localImagePath(line)
      if (p) verifiedMap[p] = true
    }
    assert.equal(verifiedMap[spacedRealPng], true)
    assert.equal(verifiedMap[trimmedFifoPng], undefined)
  })
})

test("countUnreadEntries and collectNotificationEntries bound scan cost and skip unused fields", () => {
  // countUnreadEntries must NEVER touch body, execArgv, or execActions
  const makePoisonedEntry = (key, ts) => {
    const entry = { key, ts }
    for (const field of ["body", "summary", "execArgv", "execActions", "image", "preview"]) {
      Object.defineProperty(entry, field, {
        enumerable: true,
        get() {
          throw new Error(`unexpected read of ${field} on ${key}`)
        }
      })
    }
    return entry
  }

  const poisonedLive = [makePoisonedEntry("p1", 5000), makePoisonedEntry("p2", 6000)]
  const poisonedHist = [makePoisonedEntry("p3", 4000)]
  assert.equal(Safety.countUnreadEntries(poisonedLive, poisonedHist, 4500000, null), 2)

  // Entry scan is strictly capped at MAX_SCAN_ENTRIES per list
  const flood = Array.from({ length: Safety.MAX_SCAN_ENTRIES + 500 }, (_, i) => ({
    key: `flood_${i}`,
    ts: 10000 - i
  }))
  assert.equal(Safety.countUnreadEntries([], flood, 0, null), Safety.MAX_SCAN_ENTRIES)

  // collectNotificationEntries only normalizes fields for the kept top-N entries
  const mixed = [
    { key: "top1", ts: 99999, summary: "Keep", body: "Kept" },
    makePoisonedEntry("below_cutoff", 1000)
  ]
  const kept = Safety.collectNotificationEntries([], mixed, null, 1)
  assert.equal(kept.length, 1)
  assert.equal(kept[0].key, "top1")

  // parseExecArgv / parseExecActions reject oversized arrays without serializing them
  const hugeArray = new Array(10000)
  hugeArray[0] = "cmd"
  assert.equal(Safety.parseExecArgv(hugeArray), null)
  assert.equal(Safety.parseExecActions(hugeArray), null)
})

test("NotificationHistory.qml dismisses by key before native calls to avoid stale-index deletion", () => {
  const qml = fs.readFileSync(HISTORY_QML_PATH, "utf8")
  const keyFnStart = qml.indexOf("function dismissHistoryKey(")
  const keyFnEnd = qml.indexOf("function dismissHistoryEntry(", keyFnStart)
  const keyFn = qml.slice(keyFnStart, keyFnEnd)

  // Local removal via indexOfKey must happen BEFORE notificationService.closeToast
  assert.ok(keyFn.indexOf("indexOfKey(key)") > 0)
  assert.ok(keyFn.indexOf("historyModel.remove(at)") < keyFn.indexOf("notificationService.closeToast"))

  // Action handlers and openNotification must dismiss by key, never by stale index
  const invokeFn = qml.slice(qml.indexOf("function invokeNotificationAction("), qml.indexOf("function runNotificationExecAction("))
  assert.match(invokeFn, /dismissHistoryKey\(/)
  assert.equal(invokeFn.includes("dismissHistoryEntry("), false)

  const execFn = qml.slice(qml.indexOf("function runNotificationExecAction("), qml.indexOf("function focusNativeWindow("))
  assert.match(execFn, /dismissHistoryKey\(/)
  assert.equal(execFn.includes("dismissHistoryEntry("), false)

  const openFn = qml.slice(qml.indexOf("function openNotification("), qml.indexOf("function launchApp("))
  assert.match(openFn, /dismissHistoryKey\(/)
  assert.equal(openFn.includes("dismissHistoryEntry("), false)
})

test("NotificationHistory.qml and BarWidget.qml wire native omarchy.notifications with clean fallback", () => {
  const historyQml = fs.readFileSync(HISTORY_QML_PATH, "utf8")
  const barQml = fs.readFileSync(path.join(REPO_ROOT, "BarWidget.qml"), "utf8")

  // Reactive native service wiring in NotificationHistory.qml
  assert.match(historyQml, /readonly property bool hasNativeEntries:\s*Safety\.hasNativeEntryStore\(notificationService\)/)
  assert.match(historyQml, /readonly property bool hasNativeDnd:\s*Safety\.hasNativeDndControl\(notificationService\)/)
  assert.match(historyQml, /ignoreUnknownSignals:\s*true/)
  assert.match(historyQml, /function onLiveEntriesChanged\(\)/)
  assert.match(historyQml, /function onHistoryEntriesChanged\(\)/)
  assert.match(historyQml, /function onRefsRevisionChanged\(\)/)
  assert.match(historyQml, /svc\.currentHistory\(\)/)
  assert.match(historyQml, /notificationService\.setDoNotDisturb\(/)
  assert.match(historyQml, /notificationService\.invokeAction\(/)
  assert.match(historyQml, /notificationService\.runExecAction\(/)
  assert.match(historyQml, /notificationService\.closeToast\(/)
  assert.match(historyQml, /notificationService\.clearAll\("dismissed", true\)/)
  assert.match(historyQml, /notificationService\.windowForPid\(/)
  assert.match(historyQml, /notificationService\.windowForSource\(/)
  assert.match(historyQml, /notificationService\.focusWindow\(/)
  assert.match(historyQml, /notificationService\.cornerRadius !== undefined/)

  // Reactive native unread tracking in BarWidget.qml with fallback gating & burst debounce
  assert.match(barQml, /readonly property bool hasNativeNotifications:\s*Safety\.hasNativeEntryStore\(notificationService\)/)
  assert.match(barQml, /Safety\.countUnreadEntries\(/)
  assert.match(barQml, /id:\s*nativeUnreadDebounce/)
  assert.match(barQml, /running:\s*root\.leads && root\.watchArmed && !root\.hasNativeNotifications/)
  assert.match(barQml, /running:\s*root\.leads && !watchProc\.running && !root\.hasNativeNotifications/)

  // i18n parity for new Do Not Disturb strings
  const en = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, "i18n", "en.json"), "utf8"))
  const ptBr = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, "i18n", "pt-BR.json"), "utf8"))
  assert.equal(typeof en["notifications.dndEnable"], "string")
  assert.equal(typeof en["notifications.dndDisable"], "string")
  assert.equal(typeof ptBr["notifications.dndEnable"], "string")
  assert.equal(typeof ptBr["notifications.dndDisable"], "string")
  assert.deepEqual(Object.keys(ptBr).sort(), Object.keys(en).sort())
})

test("Omarchy 4.5 / 4.6+ (Qt 6.12) compatibility: qualified Commons.Color, no restricted service lookups, pinned cargo git install", () => {
  const qmlFiles = fs.readdirSync(REPO_ROOT).filter((f) => f.endsWith(".qml"))
  assert.ok(qmlFiles.length > 0)

  for (const file of qmlFiles) {
    const src = fs.readFileSync(path.join(REPO_ROOT, file), "utf8")
    // Strip single-line comments before scanning code tokens
    const code = src.replace(/\/\/[^\n]*/g, "")

    // Every Color.<prop> reference must be qualified as Commons.Color.<prop>
    const bareColors = code.match(/(?<!Commons\.)\bColor\./g) || []
    assert.deepEqual(bareColors, [], `unqualified Color.* reference in ${file}`)

    // Third-party bar-widget plugins must not look up omarchy.* services
    assert.equal(
      /(?:firstPartyServiceFor|serviceFor)\s*\(\s*["']omarchy\./.test(code),
      false,
      `restricted service lookup in ${file}`
    )
  }

  const readme = fs.readFileSync(path.join(REPO_ROOT, "README.md"), "utf8")
  const cargoGitLines = readme.split("\n").filter((line) => /cargo\s+install\s+--git\b/.test(line))
  assert.ok(cargoGitLines.length > 0)
  for (const line of cargoGitLines) {
    assert.match(line, /--rev\s+[0-9a-f]{40}\b/, "cargo install --git must pin a 40-char --rev SHA on the same line")
  }
})
