// Mochi Desktop: a floating pixel cat that sits anywhere on your screen and
// tells you what every Claude Code chat is doing.
//
// Each chat (through the pet-mod plugin) writes a small file to
// ~/.claude/mochi/sessions/<chat>.json with its status and recent events.
// Mochi reads them all every second, shows the most urgent status, and pops a
// bubble and a Mac notification when something new happens, from every chat
// (projects and chats with no folder alike). Drag her anywhere; click her for
// the notifications; right-click for the menu.

import AppKit
import AVFoundation
import Carbon
import IOKit
import ServiceManagement
import Speech
import UserNotifications

// MARK: - What the chats report

enum Status: String {
    case idle, running, ready, blocked, ended
    case needsInput = "needs-input"

    /// The most urgent status wins when several chats are open
    var urgency: Int {
        switch self {
        case .needsInput: return 5
        case .blocked: return 4
        case .running: return 3
        case .ready: return 2
        case .idle: return 1
        case .ended: return 0
        }
    }

    var color: NSColor {
        switch self {
        case .idle, .ended: return NSColor(hex: 0xAE3EC9)
        case .running: return NSColor(hex: 0x1C7ED6)
        case .needsInput: return NSColor(hex: 0xE03131)
        case .ready: return NSColor(hex: 0x2F9E44)
        case .blocked: return NSColor(hex: 0x495057)
        }
    }

    var label: String {
        switch self {
        case .idle, .ended: return "Resting"
        case .running: return "Working"
        case .needsInput: return "Needs you"
        case .ready: return "Ready"
        case .blocked: return "Blocked"
        }
    }
}

struct Event: Decodable {
    let kind: String
    let text: String
    /// One short line on what it was: a summary of Claude's answer, or why it stopped
    let detail: String?
    let seconds: Int?
    let at: Double?

    /// The words to show: the summary when there is one, else the plain text
    var summary: String { detail.flatMap { $0.isEmpty ? nil : $0 } ?? text }

    /// "✓ garden · 12s", "✗ garden stopped · 4s", "⚙ garden"
    func headline(_ chat: String) -> String {
        let took = seconds.map { " · \($0)s" } ?? ""
        switch (kind, text) {
        case ("turn", "Stopped"): return "✗ \(chat) stopped\(took)"
        case ("helper", _): return "• \(chat) helper\(took)"
        default: return "\(icons[kind] ?? "•") \(chat)\(took)"
        }
    }
}

struct Report: Decodable {
    let title: String?
    let link: String?
    let waiting: String?
    let status: String
    let log: [Event]?
    let updatedAt: Double?
    /// The tool call waiting for your OK, and when it started waiting: what Allow and Deny answer
    let requestId: String?
    let askedAt: Double?
    /// The whole of what the tool call does, in a line: the full command or path
    let detail: String?
    /// The session's permission mode as the plugin last saw it: 'auto' when Auto is on
    let mode: String?
}

struct Chat {
    let id: String
    let title: String
    let status: Status
    let log: [Event]
    let updatedAt: Double
    /// Opens this chat in the Claude app; terminal chats have none
    let link: String?
    /// What Claude wants your OK for, in a few words
    let waiting: String
    /// Active in the last few hours: only these set Mochi's mood
    var isRecent = true
    /// The tool call waiting for your OK, and when it started waiting, for Allow and Deny here
    var requestId = ""
    var askedAt: Double = 0
    var detail = ""
    /// The session's permission mode: 'auto' when Auto is on
    var mode = ""
    /// The chat's plugin can switch modes (Accept edits, Auto); a chat started before that plugin cannot
    var canSwitchMode = false
    /// Which app this chat is from. Cursor chats sit in the same list and briefs as Claude's
    var host: CompanionHost = .claude
    var isOpen: Bool { status != .ended }
}

/// Of the chats waiting for your OK, the one that has waited longest
func oldestWaiting(_ chats: [Chat]) -> Chat? {
    func since(_ chat: Chat) -> Double { chat.askedAt > 0 ? chat.askedAt : chat.updatedAt }
    return chats.filter { $0.status == .needsInput && $0.isOpen && $0.isRecent }.min { since($0) < since($1) }
}

/// Cursor's public jump to an existing agent: `cursor://anysphere.cursor-deeplink/agent?id=`
func cursorAgentLink(id: String, workspace: String? = nil) -> String {
    var items = [URLQueryItem(name: "id", value: id)]
    if let workspace, !workspace.isEmpty {
        items.append(URLQueryItem(name: "workspace", value: workspace))
    }
    var parts = URLComponents()
    parts.scheme = "cursor"
    parts.host = "anysphere.cursor-deeplink"
    parts.path = "/agent"
    parts.queryItems = items
    return parts.url?.absoluteString ?? "cursor://anysphere.cursor-deeplink/agent?id=\(id)"
}

/// The folder a Cursor project slug came from: `Users-emma-Documents-Claude-Mods` is `/Users/emma/Documents/Claude Mods`
func cursorWorkspacePath(fromProject encoded: String, fileManager fm: FileManager = .default) -> String? {
    guard encoded != "empty-window", !encoded.isEmpty else { return nil }
    let parts = encoded.split(separator: "-").map(String.init)
    guard !parts.isEmpty else { return nil }
    return matchCursorPath(parts, from: URL(fileURLWithPath: "/"), fileManager: fm)
}

func matchCursorPath(_ parts: [String], from root: URL, fileManager fm: FileManager) -> String? {
    if parts.isEmpty { return root.path == "/" ? nil : root.path }
    let kids = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
    for n in stride(from: parts.count, through: 1, by: -1) {
        let want = parts.prefix(n).joined(separator: "-")
        for kid in kids {
            let key = kid.lastPathComponent.replacingOccurrences(of: " ", with: "-")
            guard key.compare(want, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame else { continue }
            let rest = Array(parts.dropFirst(n))
            if rest.isEmpty { return kid.path }
            let isDir = (try? kid.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            if isDir, let nested = matchCursorPath(rest, from: kid, fileManager: fm) { return nested }
        }
    }
    return nil
}

func cursorAgentID(from url: URL) -> String? {
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    if let id = items.first(where: { $0.name == "id" })?.value, !id.isEmpty { return id }
    if url.host == "chat" {
        let id = url.lastPathComponent
        return id.isEmpty ? nil : id
    }
    return nil
}

func openCursorChat(_ url: URL) {
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let workspace = items.first(where: { $0.name == "workspace" })?.value
    let id = cursorAgentID(from: url)
    let jump: () -> Void = {
        if let id, let agent = URL(string: cursorAgentLink(id: id)) {
            NSWorkspace.shared.open(agent)
        } else {
            NSWorkspace.shared.open(url)
        }
    }
    if let workspace, FileManager.default.fileExists(atPath: workspace),
       let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: cursorBundleID) {
        let folder = URL(fileURLWithPath: workspace)
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open([folder], withApplicationAt: app, configuration: cfg) { _, _ in
            DispatchQueue.main.async(execute: jump)
        }
        return
    }
    jump()
}

/// Brings Claude or Cursor to the front on that chat
func openChat(_ link: String?) {
    guard let link, let url = URL(string: link) else { return }
    if url.scheme == "kirocrew" {
        NSWorkspace.shared.open(url)
        return
    }
    // "mochi-kiro://open?folder=<path>": the chat's project, opened in Kiro, which brings its window forward
    if url.scheme == "mochi-kiro" {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: kiroBundleID) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        let folder = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "folder" }?.value
        var isDir: ObjCBool = false
        if let folder, FileManager.default.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue {
            NSWorkspace.shared.open([URL(fileURLWithPath: folder)], withApplicationAt: app, configuration: cfg)
        } else {
            NSWorkspace.shared.openApplication(at: app, configuration: cfg)
        }
        return
    }
    // "mochi-app://<bundle id>": an app that has no link to the one item, so it is brought to the front
    if url.scheme == "mochi-app", let bundle = url.host {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: app, configuration: cfg)
        return
    }
    if url.scheme == "cursor" {
        openCursorChat(url)
        return
    }
    guard url.scheme == "claude" else { return }
    NSWorkspace.shared.open(url)
}

/// "now", "5m", "2h"
func ago(_ ms: Double?) -> String {
    let seconds = max(0, Date().timeIntervalSince1970 - (ms ?? 0) / 1000)
    if seconds < 60 { return "now" }
    if seconds < 3600 { return "\(Int(seconds / 60))m" }
    return "\(Int(seconds / 3600))h"
}

/// Cuts text to a length, ending with "…"
func clip(_ text: String, _ max: Int) -> String {
    text.count > max ? String(text.prefix(max - 1)).trimmingCharacters(in: .whitespaces) + "…" : text
}

/// Each chat's own colour, the same on every launch: a dot on its cards and its line in the list
func chatColor(_ id: String) -> NSColor {
    var hash: UInt32 = 2166136261 // FNV-1a, steady across launches (Swift's hashValue is not)
    for byte in id.utf8 { hash = (hash ^ UInt32(byte)) &* 16777619 }
    return NSColor(hue: CGFloat(hash % 360) / 360, saturation: 0.65, brightness: 0.9, alpha: 1)
}

/// Draws a chat's colour dot, 8 points wide, centred on a point
func drawDot(_ color: NSColor, at center: NSPoint) {
    color.setFill()
    NSBezierPath(ovalIn: NSRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)).fill()
}

/// Deletes the .json files in a folder that have not been changed for `days` days. Returns how many it deleted.
@discardableResult
func pruneOldFiles(in folder: URL, olderThan days: Double) -> Int {
    let fm = FileManager.default
    let cutoff = Date().addingTimeInterval(-days * 24 * 3600)
    let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    var deleted = 0
    for url in files where url.pathExtension == "json" {
        guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              modified < cutoff else { continue }
        if (try? fm.removeItem(at: url)) != nil { deleted += 1 }
    }
    return deleted
}

/// Tools that only look at things: a request for these is not shown as a card, and does not ring
let readOnlyTools: Set<String> = ["Read", "Grep", "Glob", "LS", "NotebookRead", "TodoWrite", "ToolSearch"]
/// Commands that only look at things, and the git commands that do
let readOnlyCommands: Set<String> = ["ls", "cat", "head", "tail", "grep", "rg", "find", "pwd", "echo", "wc", "which",
                                     "stat", "file", "diff", "tree", "du", "df", "date", "whoami", "type"]
let readOnlyGit: Set<String> = ["status", "log", "diff", "show", "branch", "remote"]

/// Whether a request needs you, judged from what Claude is waiting to do (the same words as its card):
/// a command or tool that changes something does; one that only looks does not. Questions always do.
func needsYou(waiting: String) -> Bool {
    if waiting.hasPrefix("Run: ") {
        let words = waiting.dropFirst(5).split(separator: " ").map(String.init)
        guard let first = words.first else { return true }
        if readOnlyCommands.contains(first) { return false }
        if first == "git", words.count > 1, readOnlyGit.contains(words[1]) { return false }
        return true
    }
    if waiting.hasPrefix("Use ") {
        return !readOnlyTools.contains(String(waiting.dropFirst(4)))
    }
    return true
}

/// The kinds of thing Mochi may pop up for: a chat that needs your OK, finished work, a usage warning, or one of her thoughts
enum Notice { case approval, finished, usage, thought }

/// Whether a notice may pop up. With "only tell me when something needs my approval" on, approvals and her
/// thoughts (such as how long is left in your 5-hour window) still pop up; finished work and usage warnings do not
func noticeAllowed(_ notice: Notice, onlyApprovals: Bool) -> Bool {
    notice == .approval || notice == .thought || !onlyApprovals
}

/// Whether she is quiet at `now` (seconds since 1970): quiet until the time she was set to, and never when that is 0
func quietAt(until: Double, now: Double) -> Bool { now < until }

/// Whether a chat last active at `updated` (milliseconds) is in her list: any chat from the last seven days, the same as the tidying
func isListed(updated: Double, now: Double) -> Bool { now - updated < 7 * 24 * 3600 * 1000 }

/// Quiet with no end: she stays quiet until you turn her sounds back on (1 January 2100, seconds since 1970)
let quietForever: Double = 4_102_444_800

/// The menu line that shows when she stops being quiet: "until 14:05", or no time at all when she is quiet until you turn her back on
func quietEndsText(until: Double) -> String {
    until >= quietForever ? "" : Date(timeIntervalSince1970: until).formatted(date: .omitted, time: .shortened)
}

/// Which group a chat sits in on her list: 0 running now, 1 needs you, 2 finished, 3 resting
func listGroup(_ status: Status) -> Int {
    switch status {
    case .running: return 0
    case .needsInput, .blocked: return 1
    case .ready: return 2
    default: return 3
    }
}

/// A chat approving on its own: running, in Auto mode. Finished chats in Auto are not counted
func approvingOnItsOwn(_ chat: Chat) -> Bool {
    chat.isOpen && chat.status == .running && chat.mode == "auto"
}

/// The mode a chat is in: the Claude app's own record when it has one, since the plugin's report only
/// carries the mode after a permission request
func effectiveMode(app: String?, report: String?) -> String {
    if let app, !app.isEmpty { return app }
    return report ?? ""
}

/// Whether a chat in the Claude app had activity in the last two minutes, so it counts as running
func isActiveNow(updated: Double, now: Double) -> Bool { now - updated < 2 * 60 * 1000 }

/// A chat with the plugin loaded: running when it was active just now, unless it is waiting for you; otherwise its own status
func liveStatus(_ reported: Status, activeNow: Bool) -> Status {
    reported != .needsInput && activeNow ? .running : reported
}

/// A chat that stopped goes back to normal after ten minutes, so Mochi does not stay grey for a chat nobody is watching
func settledStatus(_ status: Status, updated: Double, now: Double) -> Status {
    status == .blocked && now - updated >= 10 * 60 * 1000 ? .ready : status
}

/// How many of a chat's news lines show: only the latest, unless the chat is expanded
func listShownEvents(total: Int, expanded: Bool) -> Int { expanded ? total : min(total, 1) }

/// The list's heading: her name, and how many chats need you
func boardTitle(needing: Int) -> String {
    switch needing {
    case 0: return "Mochi"
    case 1: return "Mochi · 1 waiting"
    default: return "Mochi · \(needing) waiting"
    }
}

/// The line naming the chats running right now
func runningText(titles: [String]) -> String {
    titles.isEmpty ? "Nothing running right now" : "Running: " + titles.map { clip($0, 32) }.joined(separator: ", ")
}

/// The line naming the chat that finished most recently, and when
func finishedText(title: String?, updated: Double?) -> String {
    guard let title, let updated else { return "Nothing finished lately" }
    return "Finished: \(clip(title, 32)) · \(ago(updated))"
}

/// The word a chat's box gives its state: waiting chats say "Waiting", never "Needs you"
func listStateLabel(_ status: Status) -> String {
    status == .needsInput ? "Waiting" : status.label
}

/// The line under the heading: the chats approving on their own, or else the open chats
func boardSubtitle(approving: Int, open: Int) -> String {
    if approving > 0 { return "\(approving) chat\(approving == 1 ? "" : "s") approving on their own" }
    return "\(open) open chat\(open == 1 ? "" : "s")"
}

/// Whether a group is listed even when empty: only Running now, so it is always at the top of the list
func groupAlwaysShown(_ index: Int) -> Bool { index == 0 }

/// How many finished chats her list shows: only the latest ten
let finishedLimit = 10

/// The newest items first, at most `limit` of them
func recentFirst<T>(_ items: [T], updated: (T) -> Double, limit: Int) -> [T] {
    Array(items.sorted { updated($0) > updated($1) }.prefix(limit))
}

/// The plugin's reports never delete themselves: a chat's report goes after a week untouched, and its answer
/// file after two weeks, so Mochi's files stay small
func pruneOldSessions() {
    pruneOldFiles(in: sessionsFolder, olderThan: 7)
    pruneOldFiles(in: answersFolder, olderThan: 14)
}

let icons = ["turn": "✓", "helper": "•", "task": "⚙", "routine": "⏰", "message": "✉"]
let sessionsFolder = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/mochi/sessions")
/// Mochi's answer to each chat's Allow or Deny, one file per chat
let answersFolder = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/mochi/answers")
/// The plugin's side of Allow and Deny: Mochi's presence, and the answers she writes for a chat
let mochiFolder = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/mochi")

/// Whole seconds left to answer a card: the request was made at askedAt (milliseconds), the window is in milliseconds
func answerSecondsLeft(askedAt: Double, now: Double, window: Double) -> Int {
    max(0, Int(ceil((askedAt + window - now) / 1000)))
}

/// The approval keys to list in the menu for the chat a key would answer: none without a card, the allow and
/// deny keys for any card, and the mode keys only when that chat can switch modes
func approvalShortcutLines(_ waiting: Chat?) -> [String] {
    guard let waiting else { return [] }
    var lines = ["Allow    ⌃⌥1", "Deny    ⌃⌥2"]
    if waiting.canSwitchMode { lines += ["Accept edits    ⌃⌥3", "Auto    ⌃⌥4"] }
    return lines
}

/// Which chat a key answers. The menu test's pretend request, when its card shows, so a test never answers a
/// real chat. Otherwise the one chat whose card shows, and none when several do: a key could then answer a
/// chat you have not read. `waiting` is how many cards show.
func keyTarget(_ chats: [Chat], showing ids: Set<String>, testID: String?) -> (chat: Chat?, waiting: Int) {
    let waiting = chats.filter { !$0.requestId.isEmpty && ids.contains($0.requestId) }
    if let testID, let test = waiting.first(where: { $0.requestId == testID }) { return (test, 1) }
    return (waiting.count == 1 ? waiting[0] : nil, waiting.count)
}

/// Writes a small JSON file in one go, so the plugin never reads half of it
/// A line in ~/.claude/mochi/mochi.log, with the time, so a failed step can be found afterwards.
/// The log is started afresh when it passes 200 KB.
func mochiLog(_ text: String) {
    let url = mochiFolder.appendingPathComponent("mochi.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(text)\n"
    if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 200_000 {
        try? FileManager.default.removeItem(at: url)
    }
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        try? handle.close()
    } else {
        try? Data(line.utf8).write(to: url)
    }
}

func writeJSON(_ object: [String: Any], to url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let data = try? JSONSerialization.data(withJSONObject: object) { try? data.write(to: url, options: .atomic) }
}

/// The Claude app's own record of one chat: its title, and its summary of the last turn
struct AppSession: Decodable {
    struct Summary: Decodable {
        let status_category: String?
        let status_detail: String?
        let needs_action: String?
        let summarizes_uuid: String?
    }
    let sessionId: String
    let cliSessionId: String?
    let title: String?
    let lastActivityAt: Double?
    /// The mode the Claude app has the chat in: "default", "acceptEdits", "auto" and so on
    let permissionMode: String?
    let isArchived: Bool?
    let postTurnSummary: Summary?
}

/// Where the Claude app keeps its chats: one folder per account and organisation
let appSessionsFolder = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")

/// The app's records, re-read only when a file changes
var appCache: [URL: (Date, AppSession)] = [:]

/// Every chat in the Claude app, from its own records, whether or not it loaded the mod
func readAppSessions() -> [AppSession] {
    let fm = FileManager.default
    var found: [AppSession] = []
    var seenFiles = Set<URL>()
    let accounts = (try? fm.contentsOfDirectory(at: appSessionsFolder, includingPropertiesForKeys: nil)) ?? []
    for account in accounts {
        let orgs = (try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? []
        for org in orgs {
            let files = (try? fm.contentsOfDirectory(at: org, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for url in files where url.pathExtension == "json" && url.lastPathComponent.hasPrefix("local_") {
                seenFiles.insert(url)
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                if let cached = appCache[url], cached.0 == modified { found.append(cached.1); continue }
                guard let data = try? Data(contentsOf: url),
                      let session = try? JSONDecoder().decode(AppSession.self, from: data) else { continue }
                appCache[url] = (modified, session)
                found.append(session)
            }
        }
    }
    appCache = appCache.filter { seenFiles.contains($0.key) }
    return found
}

/// Every chat, project or not: the mod's live reports, and every chat the Claude app knows of
func readChats() -> [Chat] {
    let now = Date().timeIntervalSince1970 * 1000
    let recent = 6 * 3600 * 1000.0 // only chats active this recently set Mochi's mood

    // The mod's live reports, from the last 12 hours
    var live: [String: Chat] = [:]
    let files = (try? FileManager.default.contentsOfDirectory(at: sessionsFolder, includingPropertiesForKeys: nil)) ?? []
    for url in files where url.pathExtension == "json" {
        guard let data = try? Data(contentsOf: url),
              let report = try? JSONDecoder().decode(Report.self, from: data),
              let status = Status(rawValue: report.status),
              now - (report.updatedAt ?? 0) < 12 * 3600 * 1000,
              !([.idle, .ended].contains(status) && (report.log ?? []).isEmpty) // resting or ended, nothing to report: left out
        else { continue }
        let id = url.deletingPathExtension().lastPathComponent
        live[id] = Chat(id: id, title: report.title ?? "Claude",
                        status: settledStatus(status, updated: report.updatedAt ?? 0, now: now), log: report.log ?? [],
                        updatedAt: report.updatedAt ?? 0, link: report.link, waiting: report.waiting ?? "",
                        isRecent: now - (report.updatedAt ?? 0) < recent,
                        requestId: report.requestId ?? "", askedAt: report.askedAt ?? 0, detail: report.detail ?? "",
                        mode: report.mode ?? "", canSwitchMode: report.mode != nil)
    }

    var chats: [Chat] = []
    for session in readAppSessions() where session.isArchived != true {
        let updated = session.lastActivityAt ?? 0
        guard isListed(updated: updated, now: now) else { continue }
        let link = "claude://code/continue?session=\(session.sessionId)&source=mochi"
        let title = session.title ?? "Claude chat"

        // A chat with the mod loaded: its live status, under the app's title
        if let cli = session.cliSessionId, let mine = live.removeValue(forKey: cli) {
            // A busy agent may not report "working", so a chat active just now counts as running, unless it waits for you
            chats.append(Chat(id: mine.id, title: title, status: liveStatus(mine.status, activeNow: isActiveNow(updated: updated, now: now)), log: mine.log,
                              updatedAt: max(mine.updatedAt, updated), link: mine.link ?? link,
                              waiting: mine.waiting, isRecent: mine.isRecent,
                              requestId: mine.requestId, askedAt: mine.askedAt, detail: mine.detail,
                              mode: effectiveMode(app: session.permissionMode, report: mine.mode), canSwitchMode: mine.canSwitchMode))
            continue
        }

        // Any other chat: the app's own summary of its last turn
        let summary = session.postTurnSummary
        let needs = summary?.needs_action ?? ""
        let category = summary?.status_category ?? ""
        // Waiting for you comes first; otherwise a chat active in the last couple of minutes is running
        let status: Status = !needs.isEmpty ? .needsInput
            : isActiveNow(updated: updated, now: now) ? .running
            : category == "blocked" ? settledStatus(.blocked, updated: updated, now: now)
            : category == "completed" ? .ready
            : .idle
        var log: [Event] = []
        if let summary, let detail = summary.status_detail, !detail.isEmpty {
            let text = !needs.isEmpty ? "Needs you" : category == "blocked" ? "Stopped" : "Done"
            log.append(Event(kind: "turn", text: text, detail: needs.isEmpty ? detail : needs, seconds: nil, at: updated))
        }
        // A chat that is resting with nothing to report is left out: its link is not one Mochi can trust
        if status == .idle && log.isEmpty { continue }
        chats.append(Chat(id: session.sessionId, title: title, status: status, log: log, updatedAt: updated,
                          link: link, waiting: needs, isRecent: now - updated < recent,
                          mode: effectiveMode(app: session.permissionMode, report: "")))
    }

    // Terminal chats the app does not know of
    chats.append(contentsOf: live.values)
    chats.append(contentsOf: readCursorChats(now: Date(timeIntervalSince1970: now / 1000)))
    return chats
}

// MARK: - Mochi's pixels (the same 16x16 cat as in the Claude window)

let grid = [
    "................",
    "..K..........K..",
    ".KBK........KBK.",
    ".KPBK......KBPK.",
    ".KBBBKKKKKKBBBK.",
    ".KBBBBBBBBBBBBK.",
    "KBBLBBBBBBBBLBBK",
    "KBBEWBBBBBBEWBBK",
    "KBBeeBBBBBBeeBBK",
    "KBPBBBBKKBBBBPBK",
    "KBBBBBBBBBBBBBBK",
    ".KBBDBBBBBBDBBK.",
    "..KKBBLLLLBBKK..",
    "..KBBKBLLBKBBK..",
    "..KBBK.KK.KBBK..",
    "...KK......KK...",
]
/// A look for Mochi: the colours of her body and her eyes. The shape never changes.
struct Skin {
    let name: String
    let palette: [Character: NSColor]
    let face: NSColor
    let eye: NSColor
}

let skins: [Skin] = [
    Skin(name: "Classic orange", palette: [
        "K": NSColor(hex: 0x3B2A20), "B": NSColor(hex: 0xF4A259), "L": NSColor(hex: 0xFFE0B5),
        "P": NSColor(hex: 0xFF8FAB), "D": NSColor(hex: 0xD9822B)], face: NSColor(hex: 0xF4A259), eye: NSColor(hex: 0x2B2118)),
    Skin(name: "Midnight black", palette: [
        "K": NSColor(hex: 0x101014), "B": NSColor(hex: 0x3A3A48), "L": NSColor(hex: 0x5B5B6E),
        "P": NSColor(hex: 0x8A5A7A), "D": NSColor(hex: 0x2A2A36)], face: NSColor(hex: 0x3A3A48), eye: NSColor(hex: 0xF5D547)),
    Skin(name: "Snow white", palette: [
        "K": NSColor(hex: 0x6B6B78), "B": NSColor(hex: 0xF5F7FA), "L": NSColor(hex: 0xFFFFFF),
        "P": NSColor(hex: 0xFFB3C6), "D": NSColor(hex: 0xDFE4EA)], face: NSColor(hex: 0xF5F7FA), eye: NSColor(hex: 0x3B82F6)),
    Skin(name: "Tuxedo", palette: [
        "K": NSColor(hex: 0x1A1A1A), "B": NSColor(hex: 0xF8F8F8), "L": NSColor(hex: 0xFFFFFF),
        "P": NSColor(hex: 0xFFB3C6), "D": NSColor(hex: 0x2B2B2B)], face: NSColor(hex: 0xF8F8F8), eye: NSColor(hex: 0x2B2B2B)),
    Skin(name: "Mint", palette: [
        "K": NSColor(hex: 0x2B4A44), "B": NSColor(hex: 0x8FD9B6), "L": NSColor(hex: 0xD4F5E4),
        "P": NSColor(hex: 0xFFA8C5), "D": NSColor(hex: 0x5FBF96)], face: NSColor(hex: 0x8FD9B6), eye: NSColor(hex: 0x1F3D37)),
    Skin(name: "Lavender galaxy", palette: [
        "K": NSColor(hex: 0x2A1B4A), "B": NSColor(hex: 0xB197FC), "L": NSColor(hex: 0xE5DBFF),
        "P": NSColor(hex: 0xFF8FD8), "D": NSColor(hex: 0x7950F2)], face: NSColor(hex: 0xB197FC), eye: NSColor(hex: 0x2A1B4A)),
    // Halloween: a soft pumpkin with a cream belly, pink cheeks and big dark eyes, added last so the chats' skins above do not change
    Skin(name: "Halloween", palette: [
        "K": NSColor(hex: 0x5A2A10), "B": NSColor(hex: 0xFF9A3C), "L": NSColor(hex: 0xFFE7C2),
        "P": NSColor(hex: 0xFF8AB0), "D": NSColor(hex: 0xE8731F)], face: NSColor(hex: 0xFF9A3C), eye: NSColor(hex: 0x2B1A10)),
    // Christmas: ten skins added after Halloween, so the chats' skins above do not change
    Skin(name: "Santa red", palette: [
        "K": NSColor(hex: 0x5C1A1A), "B": NSColor(hex: 0xD62828), "L": NSColor(hex: 0xFF6B6B),
        "P": NSColor(hex: 0xFFC2C2), "D": NSColor(hex: 0xA61E1E)], face: NSColor(hex: 0xD62828), eye: NSColor(hex: 0x2B1A1A)),
    Skin(name: "Evergreen", palette: [
        "K": NSColor(hex: 0x1B3A24), "B": NSColor(hex: 0x2F7D4A), "L": NSColor(hex: 0x58B07A),
        "P": NSColor(hex: 0xFF8FAB), "D": NSColor(hex: 0x1F5C36)], face: NSColor(hex: 0x2F7D4A), eye: NSColor(hex: 0x12261A)),
    Skin(name: "Gingerbread", palette: [
        "K": NSColor(hex: 0x4A2A12), "B": NSColor(hex: 0xC98B4E), "L": NSColor(hex: 0xE8B880),
        "P": NSColor(hex: 0xF4A3A3), "D": NSColor(hex: 0x9A6236)], face: NSColor(hex: 0xC98B4E), eye: NSColor(hex: 0x2B1A10)),
    Skin(name: "Candy cane", palette: [
        "K": NSColor(hex: 0x7A1A1A), "B": NSColor(hex: 0xFFFFFF), "L": NSColor(hex: 0xFFFFFF),
        "P": NSColor(hex: 0xFFB3C6), "D": NSColor(hex: 0xE03131)], face: NSColor(hex: 0xFFFFFF), eye: NSColor(hex: 0x2B2118)),
    Skin(name: "Frosted blue", palette: [
        "K": NSColor(hex: 0x2B4A6B), "B": NSColor(hex: 0xA5D8FF), "L": NSColor(hex: 0xDDF1FF),
        "P": NSColor(hex: 0xFFB3C6), "D": NSColor(hex: 0x74B8E8)], face: NSColor(hex: 0xA5D8FF), eye: NSColor(hex: 0x1B3557)),
    Skin(name: "Reindeer", palette: [
        "K": NSColor(hex: 0x3E2414), "B": NSColor(hex: 0xB07A4A), "L": NSColor(hex: 0xD9A77A),
        "P": NSColor(hex: 0xFFB3A7), "D": NSColor(hex: 0x7A4E2C)], face: NSColor(hex: 0xB07A4A), eye: NSColor(hex: 0x1E120A)),
    Skin(name: "Tinsel gold", palette: [
        "K": NSColor(hex: 0x6B4A0B), "B": NSColor(hex: 0xF5C84C), "L": NSColor(hex: 0xFFE38A),
        "P": NSColor(hex: 0xFF9F7A), "D": NSColor(hex: 0xD9A21B)], face: NSColor(hex: 0xF5C84C), eye: NSColor(hex: 0x3A2A08)),
    Skin(name: "Peppermint", palette: [
        "K": NSColor(hex: 0x8A2B4A), "B": NSColor(hex: 0xFFD6E5), "L": NSColor(hex: 0xFFFFFF),
        "P": NSColor(hex: 0xFF7FA0), "D": NSColor(hex: 0xE8577E)], face: NSColor(hex: 0xFFD6E5), eye: NSColor(hex: 0x5A1A33)),
    Skin(name: "Winter night", palette: [
        "K": NSColor(hex: 0x0E1530), "B": NSColor(hex: 0x2E3F78), "L": NSColor(hex: 0x4C5FA0),
        "P": NSColor(hex: 0xFF8FD8), "D": NSColor(hex: 0x1C2A55)], face: NSColor(hex: 0x2E3F78), eye: NSColor(hex: 0xFFF2A8)),
    Skin(name: "Sugar plum", palette: [
        "K": NSColor(hex: 0x3B1F55), "B": NSColor(hex: 0xB084D8), "L": NSColor(hex: 0xDCC4F0),
        "P": NSColor(hex: 0xFFB3E0), "D": NSColor(hex: 0x7E4FA8)], face: NSColor(hex: 0xB084D8), eye: NSColor(hex: 0x2A1040)),
]

/// The Halloween witch hat in her grid squares (above her head is negative y): brim, cone, bent tip, band and buckle
let halloweenHat: [(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, hex: Int)] = [
    (3, 0, 10, 1, 0x4B2A7A),      // brim
    (5, -1, 6, 1, 0x5E37A0),      // base of the cone
    (6, -2, 4, 1, 0x5E37A0),
    (6.5, -3, 3, 1, 0x5E37A0),
    (7, -4, 2, 1, 0x5E37A0),
    (8, -5, 2, 1, 0x4B2A7A),      // the tip bends over
    (9, -5.5, 1.5, 1, 0x4B2A7A),
    (5, -1, 6, 0.5, 0xFF7A1A),    // band
    (7.5, -1, 1, 0.5, 0xFFD166),  // buckle
]

/// The skins chats are given at random, before Halloween was added; a new skin is never handed to a chat by its id
let chatSkinCount = 6

/// The skin Mochi wears; remembered between launches
var skinIndex: Int {
    get { min(max(UserDefaults.standard.integer(forKey: "skinIndex"), 0), skins.count - 1) }
    set { UserDefaults.standard.set(newValue, forKey: "skinIndex") }
}
/// Set when a skin is picked from the right-click menu. Then that skin's colours win over a body colour painted in Mochi Studio
var skinPicked: Bool {
    get { UserDefaults.standard.bool(forKey: "skinPicked") }
    set { UserDefaults.standard.set(newValue, forKey: "skinPicked") }
}
/// Her body colour: the picked skin's, unless Mochi Studio paints a body and no skin was picked since
func bodyColour(look: MochiLook, skin: Skin, picked: Bool) -> NSColor {
    if !picked, let body = look.bodyColor { return body }
    return skin.face
}
var palette: [Character: NSColor] {
    var colours = skins[skinIndex].palette
    colours["B"] = bodyColour(look: currentLook, skin: skins[skinIndex], picked: skinPicked)
    return colours
}
var face: NSColor { bodyColour(look: currentLook, skin: skins[skinIndex], picked: skinPicked) }
var eye: NSColor { skins[skinIndex].eye }

/// How Mochi Studio has dressed her. Missing or unreadable means the defaults.
struct MochiLook: Decodable {
    var body: String?
    var eyes: String?
    var accessory: String?
    var name: String?
    var speed: Double?
    /// Her face, painted in Mochi Studio: 16 rows of 16 letters. Missing or wrong size means the default cat.
    var pixels: [String]?

    /// The grid she draws: the painted one when it is the right size, otherwise the default
    var art: [String] {
        guard let pixels, (8...64).contains(pixels.count), pixels.allSatisfy({ $0.count == pixels.count }) else { return grid }
        return pixels
    }

    var bodyColor: NSColor? {
        guard let body, let v = UInt32(body, radix: 16) else { return nil }
        return NSColor(hex: Int(v))
    }
    static func read() -> MochiLook {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/mochi/look.json")
        guard let data = try? Data(contentsOf: url), let look = try? JSONDecoder().decode(MochiLook.self, from: data) else {
            return MochiLook()
        }
        return look
    }
}

/// Mochi's look as last read from Mochi Studio, refreshed every second
var currentLook = MochiLook()

/// Whether she looks tired from your plan usage: from 70%, her eyes are half-closed (no shine)
var usageTired = false

func pixelColor(_ cell: Character, _ status: Status, blinking: Bool) -> NSColor? {
    switch cell {
    case "E": return status == .blocked || blinking || currentLook.eyes == "sleepy" ? face : eye
    case "W": return status == .blocked || blinking || currentLook.eyes == "sleepy" ? face : status == .ready ? eye : .white
    case "e": return status == .ready ? face : eye
    case ".": return nil
    default: return palette[cell]
    }
}

/// Which of the skins a chat wears: the same on every launch, from its id
func chatSkinIndex(_ id: String, count: Int) -> Int {
    guard count > 0 else { return 0 }
    var hash: UInt32 = 2166136261
    for byte in id.utf8 { hash = (hash ^ UInt32(byte)) &* 16777619 }
    return Int(hash % UInt32(count))
}

/// What a chat's cat wears, chosen in the skin editor. Shell -1 means the skin picked from the chat's id
struct ChatLook: Codable, Equatable {
    var shell = -1
    var hat = 0
    var eyewear = 0
    var extra = 0
}

let shellColours: [(name: String, hex: Int)] = [
    ("Amber", 0xF4A259), ("Coral", 0xEF6F6C), ("Rose", 0xF28DB2), ("Plum", 0x9B5DE5), ("Indigo", 0x5C6BC0),
    ("Sky", 0x4DA8DA), ("Teal", 0x2EC4B6), ("Mint", 0x8FD9B6), ("Lime", 0xA3C94A), ("Slate", 0x7B8494),
]
let hatNames = ["None", "Top hat", "Party hat", "Crown"]
let eyewearNames = ["None", "Glasses", "Sunglasses", "Monocle"]
let extraNames = ["None", "Bow tie", "Scarf", "Bell"]

/// Pieces drawn over the cat, 16 by 16 like her face. K ink, R red, Y gold, P pink; a dot is empty
let hatArt: [[String]] = [
    [],
    ["......KKKK......", "......KKKK......", "......KRRK......", "....KKKKKKKK...."] + Array(repeating: "................", count: 12),
    ["................", ".......YY.......", "......YPPY......", ".....YPYYPY.....", "....YYYYYYYY...."] + Array(repeating: "................", count: 11),
    ["................", "................", "....Y..YY..Y....", "....YYYYYYYY...."] + Array(repeating: "................", count: 12),
]
let eyewearArt: [[String]] = [
    [],
    Array(repeating: "................", count: 6) + ["..KKKK....KKKK..", "..K..KKKKKK..K..", "..K..K....K..K..", "..KKKK....KKKK.."] + Array(repeating: "................", count: 6),
    Array(repeating: "................", count: 6) + ["..KKKK....KKKK..", "..KKKKKKKKKKKK..", "..KKKK....KKKK..", "................"] + Array(repeating: "................", count: 6),
    Array(repeating: "................", count: 6) + ["..........YYYY..", ".........Y....Y.", ".........Y....Y.", "..........YYYY.."] + Array(repeating: "................", count: 6),
]
let extraArt: [[String]] = [
    [],
    Array(repeating: "................", count: 12) + [".....RR....RR...", "......RRKRR....."] + ["................", "................"],
    Array(repeating: "................", count: 12) + ["..KKRRRRRRRRKK..", "..KBRR.......K.."] + ["................", "................"],
    Array(repeating: "................", count: 12) + [".......YY.......", ".......YY......."] + ["................", "................"],
]

/// The skin a chat wears: the one its id picks, with the editor's shell colour over it when one is chosen
func chatSkin(id: String, look: ChatLook) -> Skin {
    let base = skins[chatSkinIndex(id, count: chatSkinCount)]
    guard look.shell >= 0, look.shell < shellColours.count else { return base }
    let shell = NSColor(hex: shellColours[look.shell].hex)
    var palette = base.palette
    palette["B"] = shell
    palette["L"] = shell.blended(withFraction: 0.45, of: .white) ?? shell
    palette["D"] = shell.blended(withFraction: 0.2, of: .black) ?? shell
    palette["K"] = shell.blended(withFraction: 0.65, of: .black) ?? base.palette["K"]
    return Skin(name: base.name, palette: palette, face: shell, eye: NSColor(hex: 0x2B2118))
}

/// A random look for the "Surprise me" button; the same seed gives the same look
func randomChatLook(seed: Int) -> ChatLook {
    var state = UInt64(truncatingIfNeeded: seed) &* 6364136223846793005 &+ 1442695040888963407
    func next(_ count: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(count))
    }
    return ChatLook(shell: next(shellColours.count), hat: next(hatNames.count), eyewear: next(eyewearNames.count), extra: next(extraNames.count))
}

let chatLooksURL = mochiFolder.appendingPathComponent("chatskins.json")
func readChatLooks(from url: URL = chatLooksURL) -> [String: ChatLook] {
    guard let data = try? Data(contentsOf: url), let looks = try? JSONDecoder().decode([String: ChatLook].self, from: data) else { return [:] }
    return looks
}
func saveChatLooks(_ looks: [String: ChatLook], to url: URL = chatLooksURL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let data = try? JSONEncoder().encode(looks) { try? data.write(to: url, options: .atomic) }
}
/// What every chat wears, loaded at launch and saved on each change
var chatLooks: [String: ChatLook] = readChatLooks()

/// Draws 16 by 16 art over a square
private func drawOverlay(_ art: [String], in rect: NSRect) {
    let cell = rect.width / 16
    let ink: [Character: NSColor] = ["K": NSColor(hex: 0x2B2118), "R": NSColor(hex: 0xE5484D), "Y": NSColor(hex: 0xF5C84C), "P": NSColor(hex: 0xFF8FAB)]
    for (y, row) in art.enumerated() {
        for (x, ch) in row.enumerated() {
            guard let color = ink[ch] else { continue }
            color.setFill()
            NSRect(x: rect.minX + CGFloat(x) * cell, y: rect.minY + CGFloat(y) * cell, width: cell, height: cell).insetBy(dx: -0.15, dy: -0.15).fill()
        }
    }
}

/// A chat's small pixel cat: its skin, then its hat, eyewear and extra on top; eyes shut while it rests
func drawCatAvatar(_ skin: Skin, look: ChatLook = ChatLook(), in rect: NSRect, resting: Bool) {
    let cell = rect.width / 16
    for (y, row) in grid.enumerated() {
        for (x, ch) in row.enumerated() {
            let color: NSColor?
            switch ch {
            case ".": color = nil
            case "E", "e": color = resting ? skin.face : skin.eye
            case "W": color = resting ? skin.face : .white
            default: color = skin.palette[ch]
            }
            guard let color else { continue }
            color.setFill()
            NSRect(x: rect.minX + CGFloat(x) * cell, y: rect.minY + CGFloat(y) * cell, width: cell, height: cell).insetBy(dx: -0.15, dy: -0.15).fill()
        }
    }
    if look.extra > 0, look.extra < extraArt.count { drawOverlay(extraArt[look.extra], in: rect) }
    if look.eyewear > 0, look.eyewear < eyewearArt.count { drawOverlay(eyewearArt[look.eyewear], in: rect) }
    if look.hat > 0, look.hat < hatArt.count { drawOverlay(hatArt[look.hat], in: rect) }
}

/// Whether a chat's Allow and Deny card shows: a chat in Auto approves on its own, so it gets none
func showsApprovalCard(_ chat: Chat) -> Bool { chat.mode != "auto" }

/// Whether a choice you make on the test request shows its card: Auto shows only the sparkles, with no card
func choiceCardShows(for decision: String) -> Bool { decision != "auto" }

// MARK: - Mochi's window

let baseWindowSize = NSSize(width: 130, height: 178)
let scale: CGFloat = 5
let petSize = CGFloat(16) * scale

/// User-configured scale for Mochi, her usage pill, buttons, and badges (0.5 to 1.5)
var mochiScale: CGFloat {
    get {
        let saved = UserDefaults.standard.double(forKey: "mochiScale")
        return saved > 0 ? min(1.5, max(0.5, CGFloat(saved))) : 0.7
    }
    set {
        UserDefaults.standard.set(Double(min(1.5, max(0.5, newValue))), forKey: "mochiScale")
    }
}

/// The Agents box: each agent running now, with its task and how long it has run. It redraws as the runs change
/// What a row's icons and links do
enum AutomationAction { case open, hide, undo, pause, resume, confirmDelete, cancelDelete, delete, unhide, unhideAll, showHidden, closeHidden, closeBox }

/// The icons a row offers on its right: open if it has a link, hide always, and for a Kiro Crew job pause or resume and delete
func automationIcons(link: String?, key: String, kiroJob: String?, kiroPaused: Bool, canRunKiroCrew: Bool) -> [(String, AutomationAction, Bool)] {
    var out: [(String, AutomationAction, Bool)] = []
    if link != nil { out.append(("arrow.up.right.square", .open, false)) }
    if !key.isEmpty { out.append(("eye.slash", .hide, false)) }
    if kiroJob != nil, canRunKiroCrew {
        out.append(kiroPaused ? ("play.fill", .resume, false) : ("pause.fill", .pause, false))
        out.append(("trash", .confirmDelete, true))
    }
    return out
}

/// A small SF Symbol, centred in a rect, for the row actions
func drawSymbol(_ name: String, in rect: NSRect, color: NSColor, size: CGFloat = 12) {
    let config = NSImage.SymbolConfiguration(pointSize: size, weight: .medium).applying(NSImage.SymbolConfiguration(paletteColors: [color]))
    guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
    let s = image.size
    image.draw(in: NSRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height),
               from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
}

/// Agents and schedules: what runs without you typing, from Claude, Cursor and Kiro. Running now, coming up today, and the last day.
/// Pointing at a row swaps its time for its actions: open, hide, and for Kiro Crew jobs pause or resume and delete
final class AgentsBoxView: NSView {
    static let width: CGFloat = 340
    var runs: [AgentRun] = []
    var snapshot = AutomationSnapshot()
    var now = Date()
    var checkedAt: Date?
    /// Which app the rows are for; nil shows all three
    var filter: AutomationApp?
    /// What you hid, the rows just hidden that still offer Undo, and the row asking whether to delete
    var hiddenItems: [HiddenAutomation] = []
    var undoKeys: Set<String> = []
    var confirmKey: String?
    var showingHidden = false
    /// Whether Kiro Crew's command line is installed, so its jobs can be paused and deleted from here
    var canRunKiroCrew = false
    var onRefresh: (() -> Void)?
    var onFilter: (() -> Void)?
    var onAction: ((AutomationAction, String) -> Void)?
    private var rowItems: [(NSRect, String, String?)] = []
    private var actionHits: [(NSRect, AutomationAction, String)] = []
    private var hoveredKey: String?
    private var filterRects: [(NSRect, AutomationApp?)] = []
    private var refreshRect = NSRect.zero
    private let pad: CGFloat = 16
    private var inner: CGFloat { Self.width - pad * 2 }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    func fittingHeight() -> CGFloat { render(draw: false) }
    override func draw(_ dirtyRect: NSRect) { render(draw: true) }

    private var hiddenKeys: Set<String> { Set(hiddenItems.map(\.key)) }
    private func shown(_ rows: [AutomationRow], limit: Int) -> [AutomationRow] {
        let hide = hiddenKeys
        return Array(rows.filter { (filter == nil || $0.app == filter) && (!hide.contains($0.key) || undoKeys.contains($0.key)) }.prefix(limit))
    }

    /// One header line (title, filters, hidden count, Refresh), then one list: running first in blue, a thin line,
    /// what is still to come today, then the last 24 hours. Empty parts never show
    @discardableResult
    private func render(draw: Bool) -> CGFloat {
        rowItems = []
        actionHits = []
        var y: CGFloat = 12
        let titleW = drawLine("Agents", .systemFont(ofSize: 13.5, weight: .semibold), .labelColor, x: pad, y: y + 2, width: 80, draw: draw)
        if showingHidden {
            drawCloseCross(x: pad + inner - 22, y: y, draw: draw)
            return renderHidden(from: y + 28, draw: draw)
        }
        // The filters: All, then each app's badge
        filterRects = []
        var x = pad + titleW + 8
        let chipFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        for app in [nil, AutomationApp.claude, .cursor, .kiro, .antigravity] as [AutomationApp?] {
            let w: CGFloat = app == nil ? drawLine("All", chipFont, .labelColor, x: 0, y: 0, width: 0, draw: false) + 14 : 24
            let rect = NSRect(x: x, y: y + 1, width: w, height: 20)
            let on = filter == app
            if draw {
                (on ? NSColor.labelColor : NSColor.labelColor.withAlphaComponent(0.07)).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
                if let app { drawAppBadge(app, in: NSRect(x: rect.midX - 6, y: rect.midY - 6, width: 12, height: 12)) }
            }
            if app == nil { drawLine("All", chipFont, on ? .windowBackgroundColor : .labelColor, x: rect.minX, y: y + 3, width: w, align: .center, draw: draw) }
            filterRects.append((rect, app))
            x += w + 4
        }
        // The cross on the far right closes the box; Refresh sits before it, and the hidden count before that
        drawCloseCross(x: pad + inner - 22, y: y, draw: draw)
        refreshRect = NSRect(x: pad + inner - 48, y: y, width: 22, height: 22)
        if draw {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: refreshRect, xRadius: 6, yRadius: 6).fill()
            drawSymbol("arrow.clockwise", in: refreshRect, color: .secondaryLabelColor, size: 11)
        }
        let hiddenCount = hiddenItems.filter { filter == nil || automationApp($0.app) == filter }.count
        if hiddenCount > 0 {
            linkText("\(hiddenCount) hidden", action: .showHidden, key: "", rightEdge: refreshRect.minX - 8, y: y + 4, draw: draw, size: 11)
        }
        y += 30
        // The last 24 hours: scheduled runs and agents that finished, newest first, each once
        var seen = Set<String>()
        let past = (snapshot.recent + snapshot.agentRuns.filter { $0.tone != .running }).sorted { $0.at > $1.at }.filter { seen.insert($0.key + "|\($0.at.timeIntervalSince1970)").inserted }
        let groups = [shown(snapshot.running, limit: 6), shown(snapshot.upcoming, limit: 6), shown(past, limit: 8)].filter { !$0.isEmpty }
        if groups.isEmpty {
            drawLine("Nothing in the last 24 hours", .systemFont(ofSize: 12), .tertiaryLabelColor, x: pad, y: y, width: inner, draw: draw)
            y += 22
        }
        for (index, rows) in groups.enumerated() {
            if index > 0 {
                if draw {
                    NSColor.labelColor.withAlphaComponent(0.1).setFill()
                    NSRect(x: pad, y: y + 2, width: inner, height: 0.5).fill()
                }
                y += 6
            }
            for row in rows { y = drawRow(row, y: y, draw: draw) }
        }
        y += 4
        let checked = checkedAt.map { "checked " + shortWhen($0, now: now) } ?? "checking…"
        drawLine("Last 24 h · " + checked, .systemFont(ofSize: 10.5), .secondaryLabelColor, x: pad, y: y, width: inner, draw: draw)
        return y + 24
    }

    /// The Hidden list: everything you hid, each with Show, then Show all
    private func renderHidden(from start: CGFloat, draw: Bool) -> CGFloat {
        var y = start
        drawLine("Hidden · \(hiddenItems.count)", .systemFont(ofSize: 11, weight: .semibold), .secondaryLabelColor, x: pad, y: y, width: inner * 0.6, draw: draw)
        linkText("Done", action: .closeHidden, key: "", rightEdge: pad + inner, y: y, draw: draw, size: 11)
        y += 18
        if hiddenItems.isEmpty {
            drawLine("Nothing is hidden", .systemFont(ofSize: 12), .tertiaryLabelColor, x: pad, y: y + 4, width: inner, draw: draw)
            y += 28
        }
        for item in hiddenItems {
            let rect = NSRect(x: pad, y: y, width: inner, height: 40)
            let hovered = hoveredKey == item.key
            if draw {
                NSColor.labelColor.withAlphaComponent(0.06).setFill()
                NSRect(x: pad, y: y, width: inner, height: 0.5).fill()
                if hovered {
                    NSColor.labelColor.withAlphaComponent(0.05).setFill()
                    NSBezierPath(roundedRect: rect.insetBy(dx: -6, dy: 2), xRadius: 8, yRadius: 8).fill()
                }
                drawAppBadge(automationApp(item.app) ?? .claude, in: NSRect(x: pad, y: y + 11, width: 18, height: 18))
            }
            let iconsW: CGFloat = hovered ? 28 : 0
            drawLine(clip(item.title, 40), .systemFont(ofSize: 12.5, weight: .semibold), .labelColor, x: pad + 28, y: y + 5, width: inner - 36 - iconsW, draw: draw)
            drawLine(item.detail, .systemFont(ofSize: 11), .secondaryLabelColor, x: pad + 28, y: y + 21, width: inner - 36 - iconsW, draw: draw)
            if hovered { icon("eye", action: .unhide, key: item.key, x: pad + inner - 24, y: y + 8, draw: draw, on: true) }
            rowItems.append((rect, item.key, nil))
            y += 40
        }
        if draw {
            NSColor.labelColor.withAlphaComponent(0.1).setFill()
            NSRect(x: pad, y: y + 2, width: inner, height: 0.5).fill()
        }
        drawLine("Hidden items still run in their app", .systemFont(ofSize: 11.5), .secondaryLabelColor, x: pad, y: y + 9, width: inner - 70, draw: draw)
        if !hiddenItems.isEmpty { linkText("Show all", action: .unhideAll, key: "", rightEdge: pad + inner, y: y + 9, draw: draw) }
        return y + 38
    }

    /// A blue text link on the right, such as Show or Undo
    private func linkText(_ text: String, action: AutomationAction, key: String, rightEdge: CGFloat, y: CGFloat, draw: Bool, size: CGFloat = 11.5) {
        let font = NSFont.systemFont(ofSize: size, weight: .semibold)
        let w = drawLine(text, font, .labelColor, x: 0, y: 0, width: 0, draw: false) + 2
        drawLine(text, font, .linkColor, x: rightEdge - w, y: y, width: w, align: .right, draw: draw)
        actionHits.append((NSRect(x: rightEdge - w - 6, y: y - 4, width: w + 12, height: size + 10), action, key))
    }

    /// A 24-point icon button
    private func icon(_ symbol: String, action: AutomationAction, key: String, x: CGFloat, y: CGFloat, draw: Bool, red: Bool = false, on: Bool = false) {
        let rect = NSRect(x: x, y: y, width: 24, height: 24)
        if draw {
            if on {
                (red ? NSColor(hex: 0xE03131).withAlphaComponent(0.12) : NSColor.labelColor.withAlphaComponent(0.1)).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            }
            drawSymbol(symbol, in: rect, color: red ? NSColor(hex: 0xE03131) : .secondaryLabelColor)
        }
        actionHits.append((rect, action, key))
    }

    /// The icons a row offers: open if it has a link, hide always, and for a Kiro Crew job pause or resume and delete
    private func actions(for row: AutomationRow) -> [(String, AutomationAction, Bool)] {
        automationIcons(link: row.link, key: row.key, kiroJob: row.kiroJob, kiroPaused: row.kiroPaused, canRunKiroCrew: canRunKiroCrew)
    }

    /// The cross that closes the box: a 22-point target, drawn like the brief's
    private func drawCloseCross(x: CGFloat, y: CGFloat, draw: Bool) {
        let rect = NSRect(x: x, y: y, width: 22, height: 22)
        if draw {
            let cross = rect.insetBy(dx: 7, dy: 7)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: cross.minX, y: cross.minY)); path.line(to: NSPoint(x: cross.maxX, y: cross.maxY))
            path.move(to: NSPoint(x: cross.maxX, y: cross.minY)); path.line(to: NSPoint(x: cross.minX, y: cross.maxY))
            path.lineWidth = 1.5
            NSColor.secondaryLabelColor.setStroke()
            path.stroke()
        }
        actionHits.append((rect, .closeBox, ""))
    }

    /// What kind of run a row is, in a word or two; scheduled tasks show none
    private func kind(of row: AutomationRow) -> String? {
        ["Agent": "agent", "Subagent": "subagent", "Cloud agent": "cloud agent", "Kiro Crew": "kiro crew"][row.detail]
    }

    /// One row on one line: badge, title, kind, and the time or state on the right. Pointing at it swaps the right side
    /// for its actions; a hidden row offers Undo; Delete asks in the row
    private func drawRow(_ row: AutomationRow, y start: CGFloat, draw: Bool) -> CGFloat {
        let y = start
        let rect = NSRect(x: pad, y: y, width: inner, height: 24)
        if undoKeys.contains(row.key) {
            if draw {
                NSColor.labelColor.withAlphaComponent(0.05).setFill()
                NSBezierPath(roundedRect: rect.insetBy(dx: -6, dy: 0), xRadius: 7, yRadius: 7).fill()
            }
            drawLine("Hidden from Mochi", .systemFont(ofSize: 12), .secondaryLabelColor, x: pad + 4, y: y + 5, width: inner * 0.7, draw: draw)
            linkText("Undo", action: .undo, key: row.key, rightEdge: pad + inner - 4, y: y + 5, draw: draw, size: 12)
            return y + 24
        }
        if confirmKey == row.key {
            let box = rect.insetBy(dx: -6, dy: 0)
            if draw {
                NSColor(hex: 0xE03131).withAlphaComponent(0.07).setFill()
                NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).fill()
                drawAppBadge(row.app, in: NSRect(x: pad, y: y + 4.5, width: 15, height: 15))
            }
            drawLine("Delete in Kiro Crew?", .systemFont(ofSize: 12), .labelColor, x: pad + 23, y: y + 5, width: inner - 150, draw: draw)
            let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
            let deleteRect = NSRect(x: pad + inner - 52, y: y + 2, width: 50, height: 20)
            let cancelRect = NSRect(x: deleteRect.minX - 58, y: y + 2, width: 52, height: 20)
            if draw {
                NSColor(hex: 0xE03131).setFill()
                NSBezierPath(roundedRect: deleteRect, xRadius: 6, yRadius: 6).fill()
                NSColor.labelColor.withAlphaComponent(0.08).setFill()
                NSBezierPath(roundedRect: cancelRect, xRadius: 6, yRadius: 6).fill()
            }
            drawLine("Delete", font, .white, x: deleteRect.minX, y: deleteRect.minY + 3, width: deleteRect.width, align: .center, draw: draw)
            drawLine("Cancel", font, .labelColor, x: cancelRect.minX, y: cancelRect.minY + 3, width: cancelRect.width, align: .center, draw: draw)
            actionHits.append((deleteRect, .delete, row.key))
            actionHits.append((cancelRect, .cancelDelete, row.key))
            return y + 24
        }
        let hovered = hoveredKey == row.key
        let icons = hovered ? actions(for: row) : []
        if draw {
            if hovered {
                NSColor.labelColor.withAlphaComponent(0.05).setFill()
                NSBezierPath(roundedRect: rect.insetBy(dx: -6, dy: 0), xRadius: 7, yRadius: 7).fill()
            }
            drawAppBadge(row.app, in: NSRect(x: pad, y: y + 4.5, width: 15, height: 15))
        }
        let rightFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let rightW = icons.isEmpty ? drawLine(row.right, rightFont, .labelColor, x: 0, y: 0, width: 0, draw: false) + 2 : CGFloat(icons.count) * 24
        let kindText = kind(of: row)
        let kindFont = NSFont.systemFont(ofSize: 10.5)
        let kindW = kindText.map { drawLine($0, kindFont, .labelColor, x: 0, y: 0, width: 0, draw: false) + 10 } ?? 0
        let titleRoom = inner - 23 - rightW - kindW - 6
        let titleW = drawLine(row.title, .systemFont(ofSize: 12, weight: .semibold), .labelColor, x: pad + 23, y: y + 4, width: titleRoom, draw: draw)
        if draw, hovered, row.link != nil {
            underline(from: pad + 23, width: min(titleW, titleRoom), y: y + 19, color: .labelColor)
        }
        if let kindText {
            drawLine(kindText, kindFont, .tertiaryLabelColor, x: pad + inner - rightW - kindW, y: y + 5.5, width: kindW - 6, align: .right, draw: draw)
        }
        if icons.isEmpty {
            drawLine(row.right, rightFont, automationToneColor(row.tone), x: pad + inner - rightW, y: y + 5, width: rightW, align: .right, draw: draw)
        } else {
            var ix = pad + inner - CGFloat(icons.count) * 24 + 2
            for (symbol, action, red) in icons {
                icon(symbol, action: action, key: row.key, x: ix, y: y, draw: draw, red: red)
                ix += 24
            }
        }
        rowItems.append((rect, row.key, row.link))
        return y + 24
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover(self)
    }
    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let key = rowItems.first { $0.0.contains(point) }?.1
        if key != hoveredKey {
            hoveredKey = key
            needsDisplay = true
        }
    }
    override func mouseExited(with event: NSEvent) {
        hoveredKey = nil
        needsDisplay = true
    }
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let hit = actionHits.first(where: { $0.0.contains(point) }) {
            onAction?(hit.1, hit.2)
            return
        }
        if !showingHidden, refreshRect.contains(point) { onRefresh?(); return }
        if !showingHidden, let hit = filterRects.first(where: { $0.0.contains(point) }) {
            filter = hit.1
            onFilter?()
            return
        }
        if !showingHidden, let item = rowItems.first(where: { $0.0.contains(point) }), item.2 != nil {
            onAction?(.open, item.1)
        }
    }
}
/// How many chats need you, are working, and finished lately: what her ring and pill show
struct StatusCounts: Equatable {
    var needs = 0
    var working = 0
    var done = 0
    var total: Int { needs + working + done }
}

/// Counts the open, recent chats by the three states she shows; resting and stopped chats are left out
func statusCounts(_ chats: [Chat]) -> StatusCounts {
    var counts = StatusCounts()
    for chat in chats where chat.isOpen && chat.isRecent {
        switch chat.status {
        case .needsInput: counts.needs += 1
        case .running: counts.working += 1
        case .ready: counts.done += 1
        default: break
        }
    }
    return counts
}

/// The three states' colours, the same on her ring, her pill and the status language
let needsInk = NSColor(hex: 0xC2255C)
let workingInk = NSColor(hex: 0x1C7ED6)
let doneInk = NSColor(hex: 0x2B8A3E)

/// Her ring as arcs: each state's share of the circle, most urgent first from 12 o'clock, a small gap between them.
/// Each arc is (state, start, sweep) in degrees, clockwise from the top
func ringArcs(_ counts: StatusCounts, gap: Double = 8) -> [(state: Status, start: Double, sweep: Double)] {
    let parts: [(Status, Int)] = [(.needsInput, counts.needs), (.running, counts.working), (.ready, counts.done)].filter { $0.1 > 0 }
    guard counts.total > 0 else { return [] }
    let gaps = parts.count > 1 ? gap * Double(parts.count) : 0
    var start = 0.0
    var arcs: [(state: Status, start: Double, sweep: Double)] = []
    for (state, count) in parts {
        let sweep = (360 - gaps) * Double(count) / Double(counts.total)
        arcs.append((state, start, sweep))
        start += sweep + (parts.count > 1 ? gap : 0)
    }
    return arcs
}

/// The menu bar list: needs you, then working, then done, each newest first; empty groups are left out
func menuBarSections(_ chats: [Chat]) -> [(title: String, chats: [Chat])] {
    let open = chats.filter { $0.isOpen && $0.isRecent }
    let groups: [(String, Status)] = [("Needs you", .needsInput), ("Working", .running), ("Done", .ready)]
    return groups.compactMap { title, status in
        let members = open.filter { $0.status == status }.sorted { $0.updatedAt > $1.updatedAt }
        return members.isEmpty ? nil : (title, Array(members.prefix(6)))
    }
}

/// The menu bar picture: her small face, then a rose diamond with the count that needs you and a blue ring with
/// the count working; with nothing to count, only her face
func menuBarImage(_ counts: StatusCounts) -> NSImage {
    let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    var parts: [(Status, NSAttributedString)] = []
    if counts.needs > 0 { parts.append((.needsInput, NSAttributedString(string: "\(counts.needs)", attributes: [.font: font, .foregroundColor: NSColor.labelColor]))) }
    if counts.working > 0 { parts.append((.running, NSAttributedString(string: "\(counts.working)", attributes: [.font: font, .foregroundColor: NSColor.labelColor]))) }
    let width = 16 + parts.reduce(CGFloat(0)) { $0 + 6 + 10 + 3 + $1.1.size().width }
    let image = NSImage(size: NSSize(width: width, height: 18), flipped: true) { _ in
        drawCatAvatar(Skin(name: "", palette: palette, face: face, eye: eye), in: NSRect(x: 0, y: 1, width: 16, height: 16), resting: false)
        var x: CGFloat = 16
        for (state, text) in parts {
            x += 6
            let icon = NSRect(x: x, y: 4, width: 10, height: 10)
            if state == .needsInput {
                let diamond = NSBezierPath()
                diamond.move(to: NSPoint(x: icon.midX, y: icon.minY))
                diamond.line(to: NSPoint(x: icon.maxX, y: icon.midY))
                diamond.line(to: NSPoint(x: icon.midX, y: icon.maxY))
                diamond.line(to: NSPoint(x: icon.minX, y: icon.midY))
                diamond.close()
                needsInk.setFill()
                diamond.fill()
            } else {
                let ring = NSBezierPath(ovalIn: icon.insetBy(dx: 1, dy: 1))
                ring.lineWidth = 2
                workingInk.setStroke()
                ring.stroke()
            }
            text.draw(at: NSPoint(x: x + 13, y: 9 - text.size().height / 2))
            x += 10 + 3 + text.size().width
        }
        return true
    }
    image.isTemplate = false
    return image
}

/// Whether her status ring shows: only while the pointer is near her
func ringShows(nearby: Bool) -> Bool { nearby }

final class MochiView: NSView {
    var status: Status = .idle
    var unread = 0
    /// Auto is on in a live chat: she shows gold sparkles around her, and nothing changes in the other modes
    var autoMode = false
    /// Minutes left on a running chat's estimate, for the circle on her left
    var taskMinutesLeft: Int?
    /// The agents running now, for the dots on her left, and where each dot is so a click can find it
    var activeAgents: [AgentRun] = []
    var agentRects: [NSRect] = []
    var originYForDots: CGFloat = 0
    var onAgentsClick: (() -> Void)?
    /// How far a running chat is through its estimate, for the ring round her status badge; nil when none
    var ringFraction: Double?
    /// The chats by state, for the ring round her and the pill under her
    var counts = StatusCounts()
    /// When a chat last finished, for the green ring
    var finishedAt: Date?
    /// Plan usage, shown as a small label under her
    var usage: Usage?
    /// Which app she is connected to. The other one's usage stays off her
    var host: CompanionHost = .claude
    /// The last Cursor or Claude that was in front. Other apps leave this as it is, so the cube stays on the pill
    var shownHost: CompanionHost?
    var cursorUsage: CursorUsage?
    /// Kiro's credits, and whether Kiro is the app in front. The pill shows them only while it is
    var kiroUsage: KiroUsage?
    var kiroFront = false
    /// Antigravity's quota, and whether Antigravity is the app in front
    var antigravityUsage: AntigravityUsage?
    var antigravityFront = false
    /// Whether Kiro, Antigravity, Cursor and Claude are open
    var kiroRunning = false
    var antigravityRunning = false
    var cursorRunning = false
    var claudeRunning = false
    /// Kiro is on the pill while it is in front, and while it is open and the pill would otherwise show Cursor,
    /// or Claude's old reading with Claude closed
    var kiroOnPill: Bool {
        !antigravityFront && kiroUsage != nil && (kiroFront || (kiroRunning && (shownHost == .cursor || !claudeRunning)))
    }
    /// Antigravity is on the pill while it is in front, or while it is open and neither Kiro nor Claude is in front
    var antigravityOnPill: Bool {
        !kiroFront && antigravityUsage != nil && (antigravityFront || (antigravityRunning && !kiroOnPill && (shownHost == .cursor || !claudeRunning)))
    }
    /// With Cursor open too, the pill shows Kiro and Cursor together
    var showsBoth: Bool { kiroOnPill && cursorRunning && cursorUsage != nil }
    var showsKiro: Bool { kiroOnPill && !showsBoth }
    var showsAntigravity: Bool { antigravityOnPill && !kiroOnPill }
    /// Antigravity is open alongside at least one other app (Claude, Cursor, or Kiro) that has a reading
    var showsMultiWithAntigravity: Bool {
        guard antigravityUsage != nil, antigravityRunning || antigravityFront else { return false }
        return (claudeRunning && usage != nil) || (cursorRunning && cursorUsage != nil) || (kiroRunning && kiroUsage != nil)
    }
    /// Kiro and Claude are both open (Cursor too, if it is): the pill lists every open app, so Claude no longer hides Kiro.
    /// A closed app drops off it. With Antigravity open, the Antigravity layout above does the same job
    var showsOpenApps: Bool {
        !showsMultiWithAntigravity && !antigravityFront && claudeRunning && usage != nil && kiroRunning && kiroUsage != nil
    }
    /// The pill lists several apps, with or without Antigravity
    var showsMultiApps: Bool { showsMultiWithAntigravity || showsOpenApps }
    var currentDailyPace: DailyPace {
        if (antigravityOnPill || showsMultiWithAntigravity), let antigravityUsage {
            return antigravityUsage.dailyPace()
        }
        if let usage, shownHost == .claude || !cursorRunning {
            return weeklyDailyPace(usedPercent: usage.week, resets: usage.weekResets)
        }
        if let cursorUsage {
            return weeklyDailyPace(usedPercent: cursorUsage.percent, resets: cursorUsage.resets)
        }
        return .onPace
    }
    var power: PowerReading?
    /// Where the usage label is drawn, so a click on it can be told from a click on her
    var usagePill: NSRect = .zero
    var onUsageClick: (() -> Void)?
    /// The two buttons under her, and whether Mochi is listening
    var quickRect: NSRect = .zero
    var scrollRect: NSRect = .zero
    /// The diary button: opens "This week"
    var onScroll: (() -> Void)?
    var talkRect: NSRect = .zero
    var recording = false
    /// The cursor is over her, and whether the note box is open
    var nearby = false
    var forceShow = false
    var onQuickNote: (() -> Void)?
    var onTalk: (() -> Void)?
    var tick = 0
    var onClick: (() -> Void)?
    var onMove: (() -> Void)?
    var onMenu: ((NSEvent) -> Void)?
    private var grab: NSPoint?
    var isDragging: Bool { grab != nil }
    private var dragged = false
    /// Her status badge: clicking it while a chat needs you opens that chat
    private var badgeRect = NSRect.zero
    var onBadgeClick: (() -> Void)?
    var uiScale: CGFloat = mochiScale
    private let baseWidth: CGFloat = baseWindowSize.width

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.scaleBy(x: uiScale, y: uiScale)
        defer { ctx.restoreGState() }
        let t = Double(tick) / 12 * (currentLook.speed ?? 1)
        let blinking = status != .ready && status != .blocked && tick % 48 >= 46

        // How she moves: trots while working, hops when ready, wiggles when she needs you
        var lift: CGFloat = 0
        var tilt: CGFloat = 0
        switch status {
        case .running: lift = CGFloat(abs(sin(t * 7)) * 4)
        case .ready: lift = CGFloat(max(0, sin(t * 4)) * 10)
        case .needsInput: tilt = CGFloat(sin(t * 8) * 0.09)
        case .idle, .ended: lift = CGFloat(sin(t * 2) * 1.2)
        case .blocked: break
        }

        // She looks tired from the usage still on the pill, or the battery below 30%
        let mark = pillHost(front: shownHost, hasClaude: usage != nil, hasCursor: cursorUsage != nil,
                             cursorFresh: cursorUsageIsFresh(cursorUsage))
        let frontUsage: Int = {
            if showsMultiApps {
                return max(showsMultiWithAntigravity ? (antigravityUsage?.usedPercent ?? 0) : 0,
                           claudeRunning ? (usage.map { max($0.fiveHour, $0.week) } ?? 0) : 0,
                           cursorRunning ? (cursorUsage?.percent ?? 0) : 0,
                           kiroRunning ? (kiroUsage?.usedPercent ?? 0) : 0)
            }
            return showsBoth ? max(kiroUsage?.usedPercent ?? 0, cursorUsage?.percent ?? 0) : showsKiro ? (kiroUsage?.usedPercent ?? 0) : showsAntigravity ? (antigravityUsage?.usedPercent ?? 0) : mark == .cursor ? (cursorUsage?.percent ?? 0) : mark == .claude ? (usage.map { max($0.fiveHour, $0.week) } ?? 0) : 0
        }()
        usageTired = max(frontUsage, power.map { 100 - $0.percent } ?? 0) >= 70

        let originX = (baseWidth - petSize) / 2
        let originY = 46 - lift // the usage label above her, the two buttons below
        // The ring hides until the pointer comes near her
        if ringShows(nearby: nearby || forceShow) { drawStatusRing(at: NSPoint(x: baseWidth / 2, y: 46 + petSize / 2)) }
        ctx.saveGState()
        ctx.translateBy(x: originX + petSize / 2, y: originY + petSize / 2)
        ctx.rotate(by: tilt)
        ctx.translateBy(x: -petSize / 2, y: -petSize / 2)
        drawPixels(currentLook.art, blinking: blinking)
        if usageTired {
            // A lid: the top half of each eye in the body colour, so she looks half-closed
            face.setFill()
            for col in [3, 11] { NSRect(x: CGFloat(col) * scale, y: 7 * scale, width: 2 * scale, height: scale / 2).fill() }
        }
        drawAccessory(currentLook.accessory ?? "none")
        if skins[skinIndex].name == "Halloween" { drawHalloweenCostume() }
        ctx.restoreGState()
        let pace = currentDailyPace
        if pace == .over {
            // Sweat drop beside Mochi's right ear when over-using today
            let sx = originX + petSize - 10, sy = originY + 8
            let drop = NSBezierPath()
            drop.move(to: NSPoint(x: sx + 5, y: sy))
            drop.curve(to: NSPoint(x: sx + 9.5, y: sy + 9), controlPoint1: NSPoint(x: sx + 7, y: sy + 3.5), controlPoint2: NSPoint(x: sx + 9.5, y: sy + 6.5))
            drop.curve(to: NSPoint(x: sx + 5, y: sy + 13.5), controlPoint1: NSPoint(x: sx + 9.5, y: sy + 11.5), controlPoint2: NSPoint(x: sx + 7.5, y: sy + 13.5))
            drop.curve(to: NSPoint(x: sx + 0.5, y: sy + 9), controlPoint1: NSPoint(x: sx + 2.5, y: sy + 13.5), controlPoint2: NSPoint(x: sx + 0.5, y: sy + 11.5))
            drop.curve(to: NSPoint(x: sx + 5, y: sy), controlPoint1: NSPoint(x: sx + 0.5, y: sy + 6.5), controlPoint2: NSPoint(x: sx + 3, y: sy + 3.5))
            drop.close()
            NSColor(hex: 0x5AC8FA).setFill()
            drop.fill()
        } else if pace == .under {
            // Gold 4-point sparkle above Mochi's right ear when spare daily quota is available
            let cx = originX + petSize - 8, cy = originY + 5
            let star = NSBezierPath()
            star.move(to: NSPoint(x: cx, y: cy - 7.5))
            star.line(to: NSPoint(x: cx + 2, y: cy - 2))
            star.line(to: NSPoint(x: cx + 7.5, y: cy))
            star.line(to: NSPoint(x: cx + 2, y: cy + 2))
            star.line(to: NSPoint(x: cx, y: cy + 7.5))
            star.line(to: NSPoint(x: cx - 2, y: cy + 2))
            star.line(to: NSPoint(x: cx - 7.5, y: cy))
            star.line(to: NSPoint(x: cx - 2, y: cy - 2))
            star.close()
            NSColor(hex: 0xFFD43B).setFill()
            star.fill()
        }
        if autoMode { drawSparkles(around: NSPoint(x: originX + petSize / 2, y: originY + petSize / 2)) }

        // A count badge only when something needs you: no badge means nothing waits on you
        if counts.needs > 0 {
            drawNeedsBadge(counts.needs, at: NSPoint(x: originX + petSize - 2, y: originY + 4))
            badgeRect = NSRect(x: originX + petSize - 13, y: originY - 7, width: 22, height: 22)
        } else {
            badgeRect = .zero
        }
        originYForDots = originY
        drawAgentDots()
        if let taskMinutesLeft {
            drawCountCircle(taskMinutesLeft, color: NSColor(hex: 0x0A6CF0), at: NSPoint(x: originX + 4, y: originY + 6))
        }
        if unread > 0 { drawUnread(at: NSPoint(x: originX + 4, y: taskMinutesLeft == nil ? originY + 6 : originY + 24)) }
        if usage != nil || cursorUsage != nil || power != nil || kiroOnPill || antigravityOnPill {
            drawUsagePill()
            if mark == .claude, !kiroOnPill, !antigravityOnPill, !showsOpenApps, let minutesLeft = lowTimeMinutes(resets: usage?.fiveHourResets, now: Date()) {
                drawCountdown(minutesLeft, at: NSPoint(x: usagePill.maxX - 1, y: usagePill.midY))
            }
        }
        // The two buttons show only when the cursor is near her, or while the note box is open or listening;
        // otherwise the summary pill sits in their place
        if nearby || forceShow || recording {
            drawButtons()
        } else {
            drawSummaryPill()
            quickRect = .zero
            talkRect = .zero
            scrollRect = .zero
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover(self)
    }

    override func mouseEntered(with event: NSEvent) {
        nearby = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        nearby = false
        needsDisplay = true
    }

    /// Two round buttons under her: a quick note to start a session, and talk to Mochi (red while listening)
    private func drawButtons() {
        let y: CGFloat = 160
        let center = baseWidth / 2
        let spread: CGFloat = 36
        quickRect = NSRect(x: center - spread - 13, y: y - 13, width: 26, height: 26)
        talkRect = NSRect(x: center - 13, y: y - 13, width: 26, height: 26)
        scrollRect = NSRect(x: center + spread - 13, y: y - 13, width: 26, height: 26)
        let ink = NSColor(white: 0.25, alpha: 1)
        NSColor.white.withAlphaComponent(0.92).setFill()
        NSBezierPath(ovalIn: quickRect).fill()
        if recording { NSColor(hex: 0xE03131).setFill() } else { NSColor.white.withAlphaComponent(0.92).setFill() }
        NSBezierPath(ovalIn: talkRect).fill()

        // The quick note: a pencil
        ink.setStroke()
        let pencil = NSBezierPath()
        pencil.move(to: NSPoint(x: quickRect.midX - 4, y: quickRect.midY + 4))
        pencil.line(to: NSPoint(x: quickRect.midX + 4, y: quickRect.midY - 4))
        pencil.lineWidth = 2.2
        pencil.lineCapStyle = .round
        pencil.stroke()

        // Talk: a microphone
        (recording ? NSColor.white : ink).setStroke()
        let cx = talkRect.midX, cy = talkRect.midY
        let mic = NSBezierPath(roundedRect: NSRect(x: cx - 3, y: cy - 6, width: 6, height: 9), xRadius: 3, yRadius: 3)
        mic.lineWidth = 1.6
        mic.stroke()
        let stem = NSBezierPath()
        stem.move(to: NSPoint(x: cx, y: cy + 3))
        stem.line(to: NSPoint(x: cx, y: cy + 6))
        stem.move(to: NSPoint(x: cx - 3, y: cy + 6))
        stem.line(to: NSPoint(x: cx + 3, y: cy + 6))
        stem.lineWidth = 1.6
        stem.lineCapStyle = .round
        stem.stroke()

        // The diary: a sheet with a rolled top, in the same ink
        NSColor.white.withAlphaComponent(0.92).setFill()
        NSBezierPath(ovalIn: scrollRect).fill()
        ink.setStroke()
        let sx = scrollRect.midX, sy = scrollRect.midY
        let sheet = NSBezierPath(roundedRect: NSRect(x: sx - 6, y: sy - 4, width: 12, height: 13), xRadius: 2, yRadius: 2)
        sheet.lineWidth = 1.5
        sheet.stroke()
        let roll = NSBezierPath(roundedRect: NSRect(x: sx - 8, y: sy - 8, width: 16, height: 6), xRadius: 3, yRadius: 3)
        roll.lineWidth = 1.5
        roll.stroke()
        let lines = NSBezierPath()
        lines.move(to: NSPoint(x: sx - 3, y: sy + 1)); lines.line(to: NSPoint(x: sx + 3, y: sy + 1))
        lines.move(to: NSPoint(x: sx - 3, y: sy + 5)); lines.line(to: NSPoint(x: sx + 3, y: sy + 5))
        lines.lineWidth = 1.2
        lines.stroke()
    }

    /// Her face, pixel by pixel. A 16 by 16 face is drawn with smoothed corners and diagonals (four pixels
    /// per square); a finer face is drawn as it was painted.
    private func drawPixels(_ art: [String], blinking: Bool) {
        let n = art.count
        if n != 16 {
            let cell = petSize / CGFloat(n)
            for (y, row) in art.enumerated() {
                for (x, ch) in row.enumerated() {
                    guard var color = pixelColor(ch, status, blinking: blinking) else { continue }
                    if status == .blocked { color = color.blended(withFraction: 0.75, of: .gray) ?? color }
                    color.setFill()
                    NSRect(x: CGFloat(x) * cell, y: CGFloat(y) * cell, width: cell, height: cell).insetBy(dx: -0.1, dy: -0.1).fill()
                }
            }
            return
        }
        let rows = art.map { Array($0) }
        let half = scale / 2
        for y in rows.indices {
            for x in rows[y].indices {
                let p = rows[y][x]
                let a = y > 0 ? rows[y - 1][x] : p
                let b = x < rows[y].count - 1 ? rows[y][x + 1] : p
                let c = x > 0 ? rows[y][x - 1] : p
                let d = y < rows.count - 1 ? rows[y + 1][x] : p
                let corners: [Character] = [
                    c == a && c != d && a != b ? a : p,
                    a == b && a != c && b != d ? b : p,
                    d == c && d != b && c != a ? c : p,
                    b == d && b != a && d != c ? d : p,
                ]
                for (i, cell) in corners.enumerated() {
                    guard var color = pixelColor(cell, status, blinking: blinking) else { continue }
                    if status == .blocked { color = color.blended(withFraction: 0.75, of: .gray) ?? color }
                    color.setFill()
                    let sx = CGFloat(x * 2 + i % 2) * half
                    let sy = CGFloat(y * 2 + i / 2) * half
                    NSRect(x: sx, y: sy, width: half, height: half).insetBy(dx: -0.1, dy: -0.1).fill()
                }
            }
        }
    }

    /// The little status dot by her ear: dots, a clock, a check, a cross or a "z"
    /// An accessory from Mochi Studio, drawn in her own grid squares (5 points each)
    private func drawAccessory(_ name: String) {
        func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
            NSRect(x: x * scale, y: y * scale, width: w * scale, height: h * scale)
        }
        switch name {
        case "bow":
            NSColor(hex: 0x1C7ED6).setFill()
            NSBezierPath(ovalIn: box(5, 1.5, 3, 2.5)).fill()
            NSBezierPath(ovalIn: box(8, 1.5, 3, 2.5)).fill()
        case "hat":
            NSColor(hex: 0x3A3A48).setFill()
            NSBezierPath(rect: box(4, -1, 8, 1.2)).fill()
            NSBezierPath(rect: box(5.5, -4, 5, 3.2)).fill()
        case "scarf":
            NSColor(hex: 0xE03131).setFill()
            NSBezierPath(rect: box(3, 11, 10, 1.6)).fill()
            NSBezierPath(rect: box(10, 12.2, 2, 2.2)).fill()
        default: break
        }
    }

    /// The Halloween skin's costume: a purple witch hat with an orange band and a gold buckle, sitting between her ears
    private func drawHalloweenCostume() {
        for piece in halloweenHat {
            NSColor(hex: piece.hex).setFill()
            NSBezierPath(rect: NSRect(x: piece.x * scale, y: piece.y * scale, width: piece.w * scale, height: piece.h * scale)).fill()
        }
    }

    /// Gold sparkles around her, drawn only while Auto is on. (x, y) is her centre.
    private func drawSparkles(around center: NSPoint) {
        NSColor(hex: 0xFFC43D).setFill()
        for (dx, dy, size) in [(-58.0, -45.0, 7.0), (50.0, -38.0, 5.0), (-50.0, 20.0, 4.5), (48.0, 30.0, 6.5)] {
            let x = center.x + CGFloat(dx), y = center.y + CGFloat(dy), s = CGFloat(size)
            let star = NSBezierPath()
            star.move(to: NSPoint(x: x, y: y - s))
            star.line(to: NSPoint(x: x + s / 3, y: y - s / 3))
            star.line(to: NSPoint(x: x + s, y: y))
            star.line(to: NSPoint(x: x + s / 3, y: y + s / 3))
            star.line(to: NSPoint(x: x, y: y + s))
            star.line(to: NSPoint(x: x - s / 3, y: y + s / 3))
            star.line(to: NSPoint(x: x - s, y: y))
            star.line(to: NSPoint(x: x - s / 3, y: y - s / 3))
            star.close()
            star.fill()
        }
    }

    /// The ring round her: each state's share of your chats, in its colour, most urgent first from the top
    private func drawStatusRing(at center: NSPoint) {
        let arcs = ringArcs(counts)
        guard !arcs.isEmpty else { return }
        let r: CGFloat = 55
        let track = NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        track.lineWidth = 5
        NSColor.labelColor.withAlphaComponent(0.08).setStroke()
        track.stroke()
        for arc in arcs {
            let path = NSBezierPath()
            let steps = max(2, Int(arc.sweep / 4))
            for i in 0...steps {
                // Clockwise from the top on screen: the view is flipped, so y grows downward
                let angle = (-90 + arc.start + arc.sweep * Double(i) / Double(steps)) * .pi / 180
                let point = NSPoint(x: center.x + r * CGFloat(cos(angle)), y: center.y + r * CGFloat(sin(angle)))
                if i == 0 { path.move(to: point) } else { path.line(to: point) }
            }
            path.lineWidth = 5
            path.lineCapStyle = .round
            (arc.state == .needsInput ? needsInk : arc.state == .running ? workingInk : doneInk).setStroke()
            path.stroke()
        }
    }

    /// The rose badge with how many chats need you
    private func drawNeedsBadge(_ count: Int, at center: NSPoint) {
        let r: CGFloat = 10
        let dot = NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        needsInk.setFill()
        dot.fill()
        NSColor.white.setStroke()
        dot.lineWidth = 2
        dot.stroke()
        let text = NSAttributedString(string: count > 9 ? "9+" : "\(count)", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .heavy), .foregroundColor: NSColor.white,
        ])
        let size = text.size()
        text.draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
    }

    /// The pill under her: a shape and a number for each state, so it reads at a glance; none when all are zero
    private func drawSummaryPill() {
        let items: [(Status, Int)] = [(.needsInput, counts.needs), (.running, counts.working), (.ready, counts.done)].filter { $0.1 > 0 }
        guard !items.isEmpty else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        let texts = items.map { NSAttributedString(string: "\($0.1)", attributes: [.font: font, .foregroundColor: NSColor(hex: 0x2B2025)]) }
        let itemWidths = texts.map { 12 + 3 + $0.size().width }
        let width = itemWidths.reduce(0, +) + CGFloat(items.count - 1) * 8 + 16
        let pill = NSRect(x: (baseWidth - width) / 2, y: 150, width: width, height: 20)
        NSColor.white.withAlphaComponent(0.88).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 10, yRadius: 10).fill()
        var x = pill.minX + 8
        for (i, item) in items.enumerated() {
            let icon = NSRect(x: x, y: pill.midY - 6, width: 12, height: 12)
            switch item.0 {
            case .needsInput:
                let diamond = NSBezierPath()
                diamond.move(to: NSPoint(x: icon.midX, y: icon.minY))
                diamond.line(to: NSPoint(x: icon.maxX, y: icon.midY))
                diamond.line(to: NSPoint(x: icon.midX, y: icon.maxY))
                diamond.line(to: NSPoint(x: icon.minX, y: icon.midY))
                diamond.close()
                needsInk.setFill()
                diamond.fill()
            case .running:
                let ring = NSBezierPath(ovalIn: icon.insetBy(dx: 1.5, dy: 1.5))
                ring.lineWidth = 2
                workingInk.setStroke()
                ring.stroke()
            default:
                let check = NSBezierPath()
                check.move(to: NSPoint(x: icon.minX + 1.5, y: icon.midY + 0.5))
                check.line(to: NSPoint(x: icon.minX + 4.5, y: icon.maxY - 2))
                check.line(to: NSPoint(x: icon.maxX - 1, y: icon.minY + 2))
                check.lineWidth = 2.2
                check.lineCapStyle = .round
                check.lineJoinStyle = .round
                doneInk.setStroke()
                check.stroke()
            }
            let size = texts[i].size()
            texts[i].draw(at: NSPoint(x: x + 15, y: pill.midY - size.height / 2))
            x += itemWidths[i] + 8
        }
    }

    private func drawBadge(at center: NSPoint) {
        let r: CGFloat = 9
        let ring = NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        status.color.setFill()
        ring.fill()
        NSColor.white.setStroke()
        ring.lineWidth = 2
        ring.stroke()

        let glyph: String
        switch status {
        case .running: glyph = ["·  ", "·· ", "···"][(tick / 4) % 3]
        case .needsInput: glyph = "!"
        case .ready: glyph = "✓"
        case .blocked: glyph = "✕"
        case .idle, .ended: glyph = "z"
        }
        let text = NSAttributedString(string: glyph, attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .heavy), .foregroundColor: NSColor.white,
        ])
        let size = text.size()
        text.draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
    }

    /// Claude's spark, Cursor's cube, and a battery. The percent stays beside each mark.
    /// A host with no reading yet keeps the last reading on the pill.
    private func drawUsagePill() {
        enum Bit { case spark, cube, ghost, antigravity, battery(Int), text(String), dot, paceUp, paceDown }
        let mark = pillHost(front: shownHost, hasClaude: usage != nil, hasCursor: cursorUsage != nil,
                             cursorFresh: cursorUsageIsFresh(cursorUsage))
        var stress = 0
        var rows: [[Bit]] = []
        if showsMultiApps {
            var apps: [(Bit, String, Int)] = []
            if showsMultiWithAntigravity, let antigravityUsage { apps.append((.antigravity, antigravityUsage.compactPillText, antigravityUsage.usedPercent)) }
            if claudeRunning, let usage { apps.append((.spark, "\(max(usage.fiveHour, usage.week))", max(usage.fiveHour, usage.week))) }
            if cursorRunning, let cursorUsage { apps.append((.cube, "\(cursorUsage.percent)", cursorUsage.percent)) }
            if kiroRunning, let kiroUsage { apps.append((.ghost, "\(kiroUsage.usedPercent)", kiroUsage.usedPercent)) }
            for (_, _, val) in apps { stress = max(stress, val) }
            if let power { stress = max(stress, 100 - power.percent) }
            if apps.count <= 2 {
                var one: [Bit] = []
                for (icon, label, _) in apps { one.append(icon); one.append(.text(label)) }
                if let power { one.append(.battery(power.percent)); one.append(.text("\(power.percent)")) }
                rows = [one]
            } else {
                var r1: [Bit] = []
                for (icon, label, _) in apps.prefix(3) { r1.append(icon); r1.append(.text(label)) }
                var r2: [Bit] = []
                for (icon, label, _) in apps.dropFirst(3) { r2.append(icon); r2.append(.text(label)) }
                if let power { r2.append(.battery(power.percent)); r2.append(.text("\(power.percent)")) }
                rows = r2.isEmpty ? [r1] : [r1, r2]
            }
        } else if mark == .claude, !kiroOnPill, !antigravityOnPill, let usage {
            rows.append([.spark, .text("\(usage.fiveHour)%"), .dot, .text("\(usage.week)%")])
            stress = max(usage.fiveHour, usage.week)
        } else if showsAntigravity, let antigravityUsage, antigravityUsage.groupUsedPercents.count >= 2 {
            let g = antigravityUsage.groupUsedPercents
            rows.append([.antigravity, .text("\(g[0])%"), .dot, .text("\(g[1])%")])
            stress = max(stress, antigravityUsage.usedPercent)
        }
        var tail: [Bit] = []
        // Kiro shows percent used, like Cursor and Claude. With Kiro and Cursor both open they share the top row
        // and the battery goes below, since all three do not fit in her width
        if showsMultiApps {
            // already built rows above
        } else if showsBoth, let kiroUsage, let cursorUsage {
            rows.append([.ghost, .text("\(kiroUsage.usedPercent)%"), .dot, .cube, .text("\(cursorUsage.percent)%")])
            stress = max(kiroUsage.usedPercent, cursorUsage.percent)
        } else if showsKiro, let kiroUsage {
            tail.append(.ghost)
            tail.append(.text("\(kiroUsage.usedPercent)%"))
            stress = max(stress, kiroUsage.usedPercent)
        } else if showsAntigravity, let antigravityUsage, antigravityUsage.groupUsedPercents.count < 2 {
            tail.append(.antigravity)
            tail.append(.text("\(antigravityUsage.usedPercent)%"))
            stress = max(stress, antigravityUsage.usedPercent)
        } else if mark == .cursor, let cursorUsage {
            tail.append(.cube)
            tail.append(.text("\(cursorUsage.percent)%"))
            stress = max(stress, cursorUsage.percent)
        }
        if !showsMultiApps, let power {
            tail.append(.battery(power.percent))
            tail.append(.text("\(power.percent)%"))
            stress = max(stress, 100 - power.percent)
        }
        if !tail.isEmpty { rows.append(tail) }
        guard !rows.isEmpty else { return }
        if currentDailyPace == .over { rows[0].append(.paceUp) }
        else if currentDailyPace == .under { rows[0].append(.paceDown) }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        var gap: CGFloat = 4
        var pillPad: CGFloat = 16
        func bitWidth(_ bit: Bit) -> CGFloat {
            switch bit {
            case .spark, .battery: return 16
            case .cube, .ghost, .antigravity: return 14
            case .dot: return 3
            case .paceUp, .paceDown: return 9
            case .text(let words): return (words as NSString).size(withAttributes: [.font: font]).width
            }
        }
        func rowWidth(_ row: [Bit]) -> CGFloat {
            row.reduce(0) { $0 + bitWidth($1) } + gap * CGFloat(max(0, row.count - 1))
        }
        // Kiro and Cursor together: one row with the battery, the % signs left out and the spacing tighter, as long as it
        // fits her width. Each number sits after its app's mark, so no dot is needed between them
        if showsMultiApps {
            gap = 3
            pillPad = 12
            // Several apps and the battery can be wider than her window: keep each mark with its number and
            // move whatever does not fit onto the next row, so nothing is cut off at the edges
            var groups: [[Bit]] = []
            for bit in rows.flatMap({ $0 }) {
                switch bit {
                case .text, .paceUp, .paceDown:
                    if groups.isEmpty { groups.append([bit]) } else { groups[groups.count - 1].append(bit) }
                default: groups.append([bit])
                }
            }
            let room = baseWidth - 6 - pillPad
            var packed: [[Bit]] = []
            for group in groups {
                if let last = packed.last, !last.isEmpty, rowWidth(last + group) > room {
                    packed.append(group)
                } else if packed.isEmpty {
                    packed.append(group)
                } else {
                    packed[packed.count - 1].append(contentsOf: group)
                }
            }
            rows = packed
        } else if showsBoth, let kiroUsage, let cursorUsage, let power {
            let one: [Bit] = [.ghost, .text("\(kiroUsage.usedPercent)"), .cube, .text("\(cursorUsage.percent)"),
                              .battery(power.percent), .text("\(power.percent)")]
            gap = 3
            if rowWidth(one) + 12 <= baseWidth - 6 {
                rows = [one]
                pillPad = 12
            } else {
                gap = 4
            }
        }
        let lineHeight: CGFloat = 16
        let width = min(baseWidth - 6, (rows.map(rowWidth).max() ?? 0) + pillPad)
        let height = lineHeight * CGFloat(rows.count) + 8
        let pill = NSRect(x: (baseWidth - width) / 2, y: 8, width: width, height: height)
        usagePill = pill
        Usage.color(stress).withAlphaComponent(0.9).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 8, yRadius: 8).fill()
        NSColor.white.set()
        var y = pill.minY + 4
        for row in rows {
            var x = pill.midX - rowWidth(row) / 2
            for bit in row {
                let w = bitWidth(bit)
                switch bit {
                case .spark: drawClaudeSpark(in: NSRect(x: x, y: y, width: 16, height: 16))
                case .cube: drawCursorCube(in: NSRect(x: x, y: y, width: 14, height: 16), crease: Usage.color(stress).withAlphaComponent(0.9))
                case .ghost: drawKiroGhost(in: NSRect(x: x, y: y, width: 14, height: 16), eyes: Usage.color(stress).withAlphaComponent(0.9))
                case .antigravity: drawAntigravityMark(in: NSRect(x: x, y: y, width: 14, height: 16), color: .white)
                case .battery(let percent): drawPillBattery(percent, in: NSRect(x: x, y: y, width: 16, height: 16))
                case .dot:
                    NSBezierPath(ovalIn: NSRect(x: x, y: y + 6.5, width: 3, height: 3)).fill()
                case .paceUp:
                    let tri = NSBezierPath()
                    tri.move(to: NSPoint(x: x + 4.5, y: y + 3.5))
                    tri.line(to: NSPoint(x: x + 9, y: y + 11.5))
                    tri.line(to: NSPoint(x: x, y: y + 11.5))
                    tri.close()
                    NSColor.white.setFill()
                    tri.fill()
                case .paceDown:
                    let tri = NSBezierPath()
                    tri.move(to: NSPoint(x: x, y: y + 4.5))
                    tri.line(to: NSPoint(x: x + 9, y: y + 4.5))
                    tri.line(to: NSPoint(x: x + 4.5, y: y + 12.5))
                    tri.close()
                    NSColor.white.setFill()
                    tri.fill()
                case .text(let words):
                    let text = NSAttributedString(string: words, attributes: [.font: font, .foregroundColor: NSColor.white])
                    text.draw(at: NSPoint(x: x, y: y + 1))
                }
                x += w + gap
            }
            y += lineHeight
        }
    }

    /// Kiro's ghost, a stand-in until the official mark is added
    private func drawKiroGhost(in rect: NSRect, eyes: NSColor) {
        drawKiroGhostShape(in: rect, body: .white, eyes: eyes)
    }
    /// A battery whose fill is the charge left
    private func drawPillBattery(_ percent: Int, in rect: NSRect) {
        let s = rect.width / 16
        func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
            NSRect(x: rect.minX + x * s, y: rect.minY + y * s, width: w * s, height: h * s)
        }
        let body = NSBezierPath(roundedRect: box(0.8, 4.2, 12.2, 7.6), xRadius: 1.7 * s, yRadius: 1.7 * s)
        body.lineWidth = 1.4 * s
        body.stroke()
        NSBezierPath(roundedRect: box(13.4, 6.4, 1.8, 3.2), xRadius: 0.6 * s, yRadius: 0.6 * s).fill()
        let inner = 9.0 * CGFloat(min(100, max(0, percent))) / 100
        if inner > 0.4 {
            NSBezierPath(roundedRect: box(2.4, 5.8, inner, 4.4), xRadius: 0.7 * s, yRadius: 0.7 * s).fill()
        }
    }

    /// A blue dot for each agent running now, in a column on her left; a click on them opens the list
    private func drawAgentDots() {
        agentRects = []
        for (i, _) in activeAgents.prefix(4).enumerated() {
            let center = NSPoint(x: 9, y: originYForDots + 14 + CGFloat(i) * 16)
            let pulse = CGFloat(abs(sin(Double(tick) / 6))) * 4
            NSColor(hex: 0x1C7ED6).withAlphaComponent(0.25).setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - 6 - pulse, y: center.y - 6 - pulse, width: 12 + pulse * 2, height: 12 + pulse * 2)).fill()
            NSColor(hex: 0x1C7ED6).setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10)).fill()
            agentRects.append(NSRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20))
        }
    }

    /// A ring round the status badge: blue as a running chat fills its estimate, and green for a minute after one finishes
    private func drawProgressRing(at center: NSPoint) {
        let r: CGFloat = 13
        let circle = NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        if ringShowsFinished(finishedAt: finishedAt, now: Date()) {
            let ring = NSBezierPath(ovalIn: circle)
            ring.lineWidth = 3
            NSColor(hex: 0x2F9E44).setStroke()
            ring.stroke()
            return
        }
        guard let fraction = ringFraction else { return }
        let track = NSBezierPath(ovalIn: circle)
        track.lineWidth = 3
        NSColor.labelColor.withAlphaComponent(0.12).setStroke()
        track.stroke()
        // Points round the circle from the top, clockwise on screen (the view is flipped, so y grows downward)
        let arc = NSBezierPath()
        let steps = max(2, Int(ringSweepDegrees(fraction) / 4))
        for i in 0...steps {
            let angle = (-90 + ringSweepDegrees(fraction) * Double(i) / Double(steps)) * .pi / 180
            let point = NSPoint(x: center.x + r * CGFloat(cos(angle)), y: center.y + r * CGFloat(sin(angle)))
            if i == 0 { arc.move(to: point) } else { arc.line(to: point) }
        }
        arc.lineWidth = 3
        arc.lineCapStyle = .round
        NSColor(hex: 0x0A6CF0).setStroke()
        arc.stroke()
    }

    /// The countdown to the end of the 5-hour window: a small circle, orange then red, with the minutes left
    private func drawCountdown(_ minutes: Int, at center: NSPoint) {
        drawCountCircle(minutes, color: countdownIsUrgent(minutes) ? NSColor(hex: 0xE03131) : NSColor(hex: 0xF08C00), at: center)
    }

    /// A small coloured circle with a number in it
    private func drawCountCircle(_ minutes: Int, color: NSColor, at center: NSPoint) {
        let r: CGFloat = 9
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)).fill()
        let text = NSAttributedString(string: "\(minutes)", attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .heavy), .foregroundColor: NSColor.white,
        ])
        let size = text.size()
        text.draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
    }

    /// How many things finished that you have not looked at yet
    private func drawUnread(at center: NSPoint) {
        let r: CGFloat = 8
        NSColor(hex: 0xE03131).setFill()
        NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)).fill()
        let text = NSAttributedString(string: unread > 9 ? "9+" : "\(unread)", attributes: [
            .font: NSFont.systemFont(ofSize: 9, weight: .bold), .foregroundColor: NSColor.white,
        ])
        let size = text.size()
        text.draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
    }

    // Drag her anywhere; a click without a drag opens the notifications
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let mouse = NSEvent.mouseLocation
        grab = NSPoint(x: mouse.x - window.frame.origin.x, y: mouse.y - window.frame.origin.y)
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let grab else { return }
        let mouse = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(x: mouse.x - grab.x, y: mouse.y - grab.y))
        dragged = true
        onMove?()
    }

    override func mouseUp(with event: NSEvent) {
        if !dragged {
            let raw = convert(event.locationInWindow, from: nil)
            let point = NSPoint(x: raw.x / uiScale, y: raw.y / uiScale)
            if quickRect.insetBy(dx: -4, dy: -4).contains(point) { onQuickNote?() }
            else if talkRect.insetBy(dx: -4, dy: -4).contains(point) { onTalk?() }
            else if scrollRect.insetBy(dx: -4, dy: -4).contains(point) { onScroll?() }
            else if usagePill.insetBy(dx: -4, dy: -4).contains(point) { onUsageClick?() }
            else if agentRects.contains(where: { $0.contains(point) }) { onAgentsClick?() }
            else if status == .needsInput, badgeRect.insetBy(dx: -3, dy: -3).contains(point), let onBadgeClick { onBadgeClick() }
            else { onClick?() }
        }
        if dragged, let origin = window?.frame.origin {
            UserDefaults.standard.set([origin.x, origin.y], forKey: "origin")
        }
        grab = nil
    }

    override func rightMouseDown(with event: NSEvent) { onMenu?(event) }
}

extension Notification.Name {
    static let mochiMoved = Notification.Name("mochiMoved")
}

// MARK: - The speech bubble and the notification list

/// One line of the bubble: bold lines are headings, coloured by their chat's status
struct Line {
    let text: String
    var bold = false
    var color: NSColor? = nil
    var indent: CGFloat = 0
    var dim = false
    /// Clicking this line opens that chat in Claude
    var link: String? = nil
    /// The chat's own colour, as a dot before the line
    var dot: NSColor? = nil
}

/// Lets a view know when the pointer moves over it, even when its window is not in front
func trackHover(_ view: NSView) {
    view.trackingAreas.forEach { view.removeTrackingArea($0) }
    view.addTrackingArea(NSTrackingArea(rect: view.bounds,
                                        options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                        owner: view, userInfo: nil))
}

/// A thin line under text, drawn while the pointer is over a link
func underline(from x: CGFloat, width: CGFloat, y: CGFloat, color: NSColor) {
    color.setStroke()
    let path = NSBezierPath()
    path.move(to: NSPoint(x: x, y: y))
    path.line(to: NSPoint(x: x + width, y: y))
    path.lineWidth = 1
    path.stroke()
}

final class BubbleView: NSView {
    var lines: [Line] = []
    /// The line under the pointer, when it is a link
    var hovered: Int?
    var accent: NSColor = .systemBlue
    override var isFlipped: Bool { true }

    static let font = NSFont.systemFont(ofSize: 12)
    static let bold = NSFont.systemFont(ofSize: 12, weight: .semibold)

    func fittingSize(maxWidth: CGFloat) -> NSSize {
        let widest = lines.map { line in
            NSAttributedString(string: line.text, attributes: [.font: line.bold ? Self.bold : Self.font]).size().width + line.indent
                + (line.dot == nil ? 0 : 12)
        }.max() ?? 0
        return NSSize(width: min(maxWidth, widest + 24), height: CGFloat(lines.count) * 18 + 16)
    }

    override func draw(_ dirtyRect: NSRect) {
        for (i, line) in lines.enumerated() {
            if let dot = line.dot { drawDot(dot, at: NSPoint(x: 12 + line.indent + 4, y: 8 + CGFloat(i) * 18 + 9)) }
            let line = line.dot == nil ? line
                : Line(text: line.text, bold: line.bold, color: line.color, indent: line.indent + 12, dim: line.dim, link: line.link)
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let color = line.color ?? (line.dim ? NSColor.secondaryLabelColor : NSColor.labelColor)
            NSAttributedString(string: line.text, attributes: [
                .font: line.bold ? Self.bold : Self.font,
                .foregroundColor: color,
                .paragraphStyle: style,
            ]).draw(in: NSRect(x: 12 + line.indent, y: 8 + CGFloat(i) * 18,
                               width: bounds.width - 24 - line.indent, height: 18))
            if i == hovered {
                let width = min(NSAttributedString(string: line.text, attributes: [.font: line.bold ? Self.bold : Self.font]).size().width,
                                bounds.width - 24 - line.indent)
                underline(from: 12 + line.indent, width: width, y: 8 + CGFloat(i) * 18 + 16, color: color)
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover(self)
    }

    /// Underlines a chat's line while the pointer is over it
    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = Int((point.y - 8) / 18)
        let link = point.y >= 8 && lines.indices.contains(row) && lines[row].link != nil ? row : nil
        if link != hovered {
            hovered = link
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        hovered = nil
        needsDisplay = true
    }

    /// Clicking a chat's line opens it in Claude; anywhere else closes the bubble
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = Int((point.y - 8) / 18)
        if point.y >= 8, lines.indices.contains(row), let link = lines[row].link { openChat(link) }
        window?.orderOut(nil)
    }

    override func resetCursorRects() {
        for (i, line) in lines.enumerated() where line.link != nil {
            addCursorRect(NSRect(x: 0, y: 8 + CGFloat(i) * 18, width: bounds.width, height: 18), cursor: .pointingHand)
        }
    }
}

/// The rounded box behind the bubble; the lines scroll inside it
/// A reset offer: how many resets you have, and the moment you must use them by
struct ResetOffer {
    let count: Int
    let useBy: Date
}

/// Whole days left to use a reset offer, rounding a part day up. Nil once it has passed
func resetOfferDaysLeft(useBy: Date, now: Date) -> Int? {
    let left = useBy.timeIntervalSince(now)
    guard left > 0 else { return nil }
    return Int(ceil(left / 86400))
}

/// Reads "yyyy-mm-dd, count" into an offer, usable until the end of that day. Nil if it does not read
func parseResetOffer(_ text: String, calendar: Calendar = .current) -> ResetOffer? {
    let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.count == 2, let count = Int(parts[1]), count > 0 else { return nil }
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd"
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    guard let day = formatter.date(from: parts[0]),
          let end = calendar.date(byAdding: DateComponents(day: 1, second: -1), to: day) else { return nil }
    return ResetOffer(count: count, useBy: end)
}

/// Whether her three buttons show: when the pointer is within 60 points of her window, and hidden otherwise
func buttonsShowFor(pointer: NSPoint, frame: NSRect) -> Bool {
    frame.insetBy(dx: -60, dy: -60).contains(pointer)
}

/// The /usage text, whether Claude printed it directly or wrapped it in a JSON result
func usageReportText(_ output: String) -> String {
    if output.contains("Current session") { return output }
    func find(_ any: Any) -> String? {
        if let text = any as? String, text.contains("Current session") { return text }
        if let list = any as? [Any] {
            for item in list { if let found = find(item) { return found } }
        }
        if let object = any as? [String: Any] {
            for value in object.values { if let found = find(value) { return found } }
        }
        return nil
    }
    for line in output.split(separator: "\n") {
        guard let data = String(line).data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data),
              let found = find(json) else { continue }
        return found
    }
    if let data = output.data(using: .utf8),
       let json = try? JSONSerialization.jsonObject(with: data),
       let found = find(json) { return found }
    return output
}

/// Reads one line of /usage, such as "Current session: 58% used · resets Oct 19 at 6:40pm". The reset time may be missing
func usageReading(in output: String, line: String) -> (percent: Int, resets: String?)? {
    let plain = output.replacingOccurrences(of: "\u{001B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
    guard let regex = try? NSRegularExpression(pattern: "\(line): (\\d+)% used(?: · resets ([^\\n]+))?"),
          let match = regex.firstMatch(in: plain, range: NSRange(plain.startIndex..., in: plain)),
          let percent = Range(match.range(at: 1), in: plain) else { return nil }
    let resets = Range(match.range(at: 2), in: plain).map { String(plain[$0]) }
    return (Int(plain[percent]) ?? 0, resets)
}

/// A colour that follows light or dark mode, for the glass: one value in light, one in dark
func adaptiveColor(_ light: NSColor, _ dark: NSColor) -> NSColor {
    NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .vibrantDark]) != nil ? dark : light
    }
}

/// Draws one line of text, or only measures it, and returns its width
@discardableResult
func drawLine(_ text: String, _ font: NSFont, _ color: NSColor, x: CGFloat, y: CGFloat, width: CGFloat,
              align: NSTextAlignment = .left, draw: Bool) -> CGFloat {
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    style.alignment = align
    let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    if draw { string.draw(in: NSRect(x: x, y: y, width: width, height: font.pointSize + 6)) }
    return string.size().width
}

/// One compact usage row: label, percent, green bar, time on the right
@discardableResult
func drawUsageMeterRow(name: String, percent: Int, time: String, color: NSColor, x: CGFloat, y: CGFloat, width: CGFloat, draw: Bool) -> CGFloat {
    let nameW: CGFloat = 44
    let percentW: CGFloat = 36
    let timeW: CGFloat = 52
    let gap: CGFloat = 8
    drawLine(name, .systemFont(ofSize: 12), .secondaryLabelColor, x: x, y: y, width: nameW, draw: draw)
    drawLine("\(percent)%", .systemFont(ofSize: 13, weight: .semibold), .labelColor, x: x + nameW + gap, y: y - 1, width: percentW, draw: draw)
    let barX = x + nameW + percentW + gap * 2
    let barW = max(24, width - (barX - x) - timeW - gap)
    if draw {
        let track = NSRect(x: barX, y: y + 5, width: barW, height: 6)
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
        color.setFill()
        let filled = max(percent > 0 ? 6 : 0, track.width * CGFloat(min(100, max(0, percent))) / 100)
        NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: min(filled, track.width), height: 6),
                     xRadius: 3, yRadius: 3).fill()
    }
    drawLine(time, .systemFont(ofSize: 12), .secondaryLabelColor, x: x + width - timeW, y: y, width: timeW, align: .right, draw: draw)
    return y + 22
}

/// A row in Kiro's box: label, value, bar, time on the right. Every row uses the same columns, so the bars line up
@discardableResult
func drawKiroMeterRow(name: String, value: String, fraction: Double, time: String, color: NSColor, x: CGFloat, y: CGFloat, width: CGFloat, draw: Bool) -> CGFloat {
    let nameW: CGFloat = 44
    let valueW: CGFloat = 52
    let timeW: CGFloat = 52
    let gap: CGFloat = 8
    drawLine(name, .systemFont(ofSize: 12), .secondaryLabelColor, x: x, y: y, width: nameW, draw: draw)
    drawLine(value, .systemFont(ofSize: 13, weight: .semibold), .labelColor, x: x + nameW + gap, y: y - 1, width: valueW, draw: draw)
    let barX = x + nameW + valueW + gap * 2
    let barW = max(24, width - (barX - x) - timeW - gap)
    if draw {
        let track = NSRect(x: barX, y: y + 5, width: barW, height: 6)
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
        color.setFill()
        let clamped = min(1, max(0, fraction))
        let filled = max(clamped > 0 ? 6 : 0, track.width * CGFloat(clamped))
        NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: min(filled, track.width), height: 6),
                     xRadius: 3, yRadius: 3).fill()
    }
    drawLine(time, .systemFont(ofSize: 12), .secondaryLabelColor, x: x + width - timeW, y: y, width: timeW, align: .right, draw: draw)
    return y + 22
}

/// One reading on the usage graph: 5-hour and week percents, at a time in milliseconds
struct UsagePoint {
    let at: Double
    let fiveHour: Int
    let week: Int
}

/// Keeps the first and last reading, and evenly spaced ones in between, so the graph stays readable
func thinUsagePoints(_ points: [UsagePoint], limit: Int = 48) -> [UsagePoint] {
    guard points.count > limit, limit > 2 else { return points }
    let last = points.count - 1
    var out: [UsagePoint] = [points[0]]
    for i in 1..<(limit - 1) {
        let idx = Int((Double(i) * Double(last) / Double(limit - 1)).rounded())
        if idx > 0, idx < last, out.last?.at != points[idx].at { out.append(points[idx]) }
    }
    out.append(points[last])
    return out
}

/// One reading per hour: the latest sample at or before that hour ends
func hourlyUsagePoints(_ points: [UsagePoint], now: Date = Date(), hours: Int = 6) -> [UsagePoint] {
    let cal = Calendar.current
    guard hours > 0, let thisHour = cal.dateInterval(of: .hour, for: now)?.start else { return [] }
    let sorted = points.sorted { $0.at < $1.at }
    var i = 0
    var last: UsagePoint?
    var out: [UsagePoint] = []
    for h in 0..<hours {
        guard let hourStart = cal.date(byAdding: .hour, value: h - (hours - 1), to: thisHour),
              let hourEnd = cal.date(byAdding: .hour, value: 1, to: hourStart) else { continue }
        let endMs = hourEnd.timeIntervalSince1970 * 1000
        while i < sorted.count, sorted[i].at < endMs {
            last = sorted[i]
            i += 1
        }
        if let last {
            out.append(UsagePoint(at: hourStart.timeIntervalSince1970 * 1000, fiveHour: last.fiveHour, week: last.week))
        }
    }
    return out
}

/// The line in the usage box. A reading from the last six hours stays as that six-hour line.
/// Older readings keep their own times, so a file that stopped updating is not drawn as if it were today.
func usageProgress(_ points: [UsagePoint], now: Date = Date(), hours: Int = 6) -> [UsagePoint] {
    let sorted = points.sorted { $0.at < $1.at }
    guard let newest = sorted.last else { return [] }
    let age = now.timeIntervalSince1970 * 1000 - newest.at
    if age <= Double(hours) * 3600 * 1000 {
        let recent = hourlyUsagePoints(sorted, now: now, hours: hours)
        return recent.count >= 2 ? recent : sorted
    }
    return thinUsagePoints(sorted)
}

/// Readings for the last six hours, one per hour. A live point is added when it is newer than the file
func usageHistory(from url: URL, live: UsagePoint? = nil, now: Date = Date(),
                  window: TimeInterval = 6 * 3600) -> [UsagePoint] {
    var points: [UsagePoint] = []
    if let data = try? Data(contentsOf: url),
       let file = try? JSONDecoder().decode(UsageFile.self, from: data) {
        points = file.samples.map {
            UsagePoint(at: $0.t, fiveHour: Int(($0.u.fh ?? 0).rounded()), week: Int(($0.u.sd ?? 0).rounded()))
        }
    }
    if let live, points.last.map({ $0.at < live.at - 1 }) ?? true { points.append(live) }
    return hourlyUsagePoints(points.sorted { $0.at < $1.at }, now: now, hours: Int(window / 3600))
}

func cursorUsageHistory(from url: URL, live: UsagePoint? = nil, now: Date = Date(),
                        window: TimeInterval = 6 * 3600) -> [UsagePoint] {
    var points: [UsagePoint] = []
    if let data = try? Data(contentsOf: url),
       let file = try? JSONDecoder().decode(CursorHistoryFile.self, from: data) {
        points = file.samples.map { UsagePoint(at: $0.t, fiveHour: $0.percent, week: $0.percent) }
    }
    if let live, points.last.map({ $0.at < live.at - 1 }) ?? true { points.append(live) }
    return hourlyUsagePoints(points.sorted { $0.at < $1.at }, now: now, hours: Int(window / 3600))
}

/// Claude's saved readings, newest last, without folding them into the last six hours
func usageSamples(from url: URL, live: UsagePoint? = nil) -> [UsagePoint] {
    var points: [UsagePoint] = []
    if let data = try? Data(contentsOf: url),
       let file = try? JSONDecoder().decode(UsageFile.self, from: data) {
        points = file.samples.map {
            UsagePoint(at: $0.t, fiveHour: Int(($0.u.fh ?? 0).rounded()), week: Int(($0.u.sd ?? 0).rounded()))
        }
    }
    if let live, points.last.map({ $0.at < live.at - 1 }) ?? true { points.append(live) }
    return points.sorted { $0.at < $1.at }
}

/// Cursor's saved readings, newest last, without folding them into the last six hours
func cursorUsageSamples(from url: URL, live: UsagePoint? = nil) -> [UsagePoint] {
    var points: [UsagePoint] = []
    if let data = try? Data(contentsOf: url),
       let file = try? JSONDecoder().decode(CursorHistoryFile.self, from: data) {
        points = file.samples.map { UsagePoint(at: $0.t, fiveHour: $0.percent, week: $0.percent) }
    }
    if let live, points.last.map({ $0.at < live.at - 1 }) ?? true { points.append(live) }
    return points.sorted { $0.at < $1.at }
}

func recordCursorUsageSample(_ usage: CursorUsage, folder: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/mochi")) {
    let file = folder.appendingPathComponent("cursor-usage-history.json")
    var samples = (try? JSONDecoder().decode(CursorHistoryFile.self, from: Data(contentsOf: file)))?.samples ?? []
    if let last = samples.last, last.percent == usage.percent, usage.at - last.t < 2 * 60 * 1000 { return }
    samples.append(.init(t: usage.at, percent: usage.percent))
    if samples.count > 400 { samples = Array(samples.suffix(400)) }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    if let data = try? JSONEncoder().encode(CursorHistoryFile(samples: samples)) {
        try? data.write(to: file)
    }
}

/// "3:40 PM" today, otherwise "7 Nov"
func usageGraphCaption(_ at: Double, now: Date = Date()) -> String {
    let date = Date(timeIntervalSince1970: at / 1000)
    if Calendar.current.isDate(date, inSameDayAs: now) {
        let time = DateFormatter()
        time.dateFormat = "h:mm a"
        return time.string(from: date)
    }
    let day = DateFormatter()
    day.dateFormat = "d MMM"
    return day.string(from: date)
}

/// A filled line of percents across time. The view must be flipped, so 100% sits at the top of the rect
func drawUsageGraph(points: [UsagePoint], value: (UsagePoint) -> Int, in rect: NSRect, color: NSColor) {
    guard points.count >= 2 else { return }
    let start = points.first!.at, span = max(1, points.last!.at - start)
    func point(_ sample: UsagePoint) -> NSPoint {
        let x = rect.minX + CGFloat((sample.at - start) / span) * rect.width
        let y = rect.minY + (1 - CGFloat(min(100, max(0, value(sample)))) / 100) * rect.height
        return NSPoint(x: x, y: y)
    }
    let line = NSBezierPath()
    line.move(to: point(points[0]))
    for sample in points.dropFirst() { line.line(to: point(sample)) }
    let fill = line.copy() as! NSBezierPath
    fill.line(to: NSPoint(x: rect.maxX, y: rect.maxY))
    fill.line(to: NSPoint(x: rect.minX, y: rect.maxY))
    fill.close()
    color.withAlphaComponent(0.18).setFill()
    fill.fill()
    line.lineWidth = 1.6
    line.lineJoinStyle = .round
    color.setStroke()
    line.stroke()
}

/// The usage box graph: tracks, the lines, and the dates at each end. Returns the y under it
func drawUsageGraphBlock(points: [UsagePoint], host: CompanionHost, x: CGFloat, y: CGFloat, width: CGFloat, draw: Bool, title: String? = nil) -> CGFloat {
    guard points.count >= 2 else { return y }
    let heading = title ?? (host == .cursor ? "Included, last 6 hours" : "Last 6 hours")
    drawLine(heading, .systemFont(ofSize: 11, weight: .medium), .secondaryLabelColor, x: x, y: y, width: width, draw: draw)
    var legendX = x + width
    if host == .claude {
        legendX -= 52
        drawLine("Week", .systemFont(ofSize: 10), .secondaryLabelColor, x: legendX, y: y, width: 52, align: .right, draw: draw)
        legendX -= 58
        drawLine("5-hour", .systemFont(ofSize: 10), Usage.color(points.last?.fiveHour ?? 0), x: legendX, y: y, width: 52, align: .right, draw: draw)
    }
    let graph = NSRect(x: x, y: y + 18, width: width, height: 72)
    if draw {
        NSColor.labelColor.withAlphaComponent(0.06).setFill()
        NSBezierPath(roundedRect: graph, xRadius: 8, yRadius: 8).fill()
        for mark in [70, 90] {
            let gy = graph.minY + (1 - CGFloat(mark) / 100) * graph.height
            NSColor.labelColor.withAlphaComponent(0.08).setStroke()
            let dash = NSBezierPath()
            dash.move(to: NSPoint(x: graph.minX + 6, y: gy))
            dash.line(to: NSPoint(x: graph.maxX - 6, y: gy))
            dash.setLineDash([3, 3], count: 2, phase: 0)
            dash.lineWidth = 1
            dash.stroke()
        }
        if host == .claude {
            drawUsageGraph(points: points, value: \.week, in: graph, color: NSColor(hex: 0x1C7ED6))
            drawUsageGraph(points: points, value: \.fiveHour, in: graph, color: Usage.color(points.last?.fiveHour ?? 0))
        } else {
            drawUsageGraph(points: points, value: \.week, in: graph, color: Usage.color(points.last?.week ?? 0))
        }
    }
    drawLine(usageGraphCaption(points.first!.at), .systemFont(ofSize: 10), .tertiaryLabelColor,
             x: x, y: graph.maxY + 4, width: width / 2, draw: draw)
    drawLine(usageGraphCaption(points.last!.at), .systemFont(ofSize: 10), .tertiaryLabelColor,
             x: x, y: graph.maxY + 4, width: width, align: .right, draw: draw)
    return graph.maxY + 20
}

/// A small rounded button: a filled accent one, or an outlined one
func drawButton(_ rect: NSRect, _ title: String, filled: Bool, draw: Bool) {
    guard draw else { return }
    let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
    if filled {
        NSColor.controlAccentColor.setFill()
        path.fill()
    } else {
        path.lineWidth = 0.5
        NSColor.labelColor.withAlphaComponent(0.25).setStroke()
        path.stroke()
    }
    drawLine(title, .systemFont(ofSize: 12, weight: .medium), filled ? .white : .labelColor,
             x: rect.minX, y: rect.minY + 3, width: rect.width, align: .center, draw: true)
}

/// Whole minutes left in the 5-hour window, only in its last 60 minutes: 60 down to 0. Nil otherwise
func lowTimeMinutes(resets: Date?, now: Date) -> Int? {
    guard let resets else { return nil }
    let left = resets.timeIntervalSince(now)
    guard left > 0, left <= 60 * 60 else { return nil }
    return Int(left / 60)
}

/// A countdown on one chat, from when it started to when it is up
struct ChatTimer {
    let title: String
    let start: Date
    let end: Date
}

/// What a mochi:// link asks for: a countdown on a chat, or stopping one
enum MochiLink: Equatable {
    case countdown(chat: String, minutes: Int)
    case stop(chat: String?)
    case brief(kind: String)
}

/// Reads "mochi://countdown?chat=Redo%20the%20search&minutes=47" or "mochi://stop?chat=..." into a request
func parseMochiLink(_ url: URL) -> MochiLink? {
    guard url.scheme == "mochi", let host = url.host else { return nil }
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
    switch host {
    case "countdown":
        guard let chat = value("chat"), !chat.isEmpty, let minutes = Int(value("minutes") ?? ""), minutes > 0 else { return nil }
        return .countdown(chat: chat, minutes: minutes)
    case "stop":
        return .stop(chat: value("chat"))
    case "brief":
        // "mochi://brief?kind=morning" or "mochi://brief?kind=evening"; morning when none is given
        return .brief(kind: value("kind") == "evening" ? "evening" : "morning")
    default:
        return nil
    }
}

/// The chat a name means: the open chat whose title contains it, most recent first
func chatNamed(_ name: String, in chats: [Chat]) -> Chat? {
    let key = name.lowercased()
    return chats.filter { $0.isOpen && $0.title.lowercased().contains(key) }.max { $0.updatedAt < $1.updatedAt }
}

/// How long a chat's last finished turn took, in seconds: the estimate for its next run. Nil when none is known
func taskEstimate(_ log: [Event]) -> Int? {
    let recent = log.filter { $0.seconds != nil }.sorted { ($0.at ?? 0) > ($1.at ?? 0) }.prefix(5)
    return recent.compactMap(\.seconds).max()
}

/// The timer line for a running chat: how long it has run, and the time left on its estimate
func taskTimerText(elapsed: Int, estimate: Int?) -> String {
    let ran = max(1, elapsed / 60)
    guard let estimate else { return "Running for \(ran) min · no estimate yet" }
    if elapsed <= estimate {
        return "Running for \(ran) min · about \(max(1, Int(ceil(Double(estimate - elapsed) / 60)))) min left"
    }
    return "Running for \(ran) min"
}

/// How far through its estimate a run is, from 0 to 1
func taskProgress(elapsed: Int, estimate: Int?) -> Double {
    guard let estimate, estimate > 0 else { return 0 }
    return min(1, Double(elapsed) / Double(estimate))
}

/// How far round the ring a fraction goes, in degrees: 0 to 360
func ringSweepDegrees(_ fraction: Double) -> Double {
    min(360, max(0, fraction * 360))
}

/// The window level for the brief: pinned sits above the other floating windows, otherwise the usual floating level
func briefLevel(pinned: Bool) -> NSWindow.Level { pinned ? .statusBar : .floating }

/// Notification cards, the chat list and her thoughts show only while notifications are not hidden
func cardMayShow(hidden: Bool) -> Bool { !hidden }

/// Whether the brief stays on top of other windows; remembered between launches
var briefOnTop: Bool {
    get { UserDefaults.standard.bool(forKey: "briefOnTop") }
    set { UserDefaults.standard.set(newValue, forKey: "briefOnTop") }
}

/// The brief the pointer shows: the morning brief until 6:00 PM, the wrap-up from then on
func briefHoverKind(now: Date) -> String { wrapUpDue(now: now) ? "evening" : "morning" }

/// The brief hides once the pointer has been away for three seconds
func briefHideDue(awaySince: Date?, now: Date) -> Bool {
    guard let awaySince else { return false }
    return now.timeIntervalSince(awaySince) >= 3
}

/// Whether the pointer is close enough to Mochi, or on the brief, to keep the brief showing
func pointerNearBrief(pointer: NSPoint, mochi: NSRect, brief: NSRect, margin: CGFloat) -> Bool {
    mochi.insetBy(dx: -margin, dy: -margin).contains(pointer) || brief.contains(pointer)
}

/// Where a card goes under Mochi: centred on her, below her when there is room, above otherwise, and kept on screen
func briefOrigin(under mochi: NSRect, width: CGFloat, height: CGFloat, screen: NSRect) -> NSPoint {
    let x = min(max(mochi.midX - width / 2, screen.minX + 4), screen.maxX - width - 4)
    var y = mochi.minY - height - 6
    if y < screen.minY + 4 { y = mochi.maxY + 6 }
    return NSPoint(x: x, y: y)
}

/// Whether the ring shows the green "done" state: for a minute after a chat finishes
func ringShowsFinished(finishedAt: Date?, now: Date) -> Bool {
    guard let finishedAt else { return false }
    return now.timeIntervalSince(finishedAt) < 60
}

/// Minutes left on the estimate for Mochi's circle. Nil when there is no estimate, or it has passed
func taskCircleMinutes(elapsed: Int, estimate: Int?) -> Int? {
    guard let estimate, elapsed < estimate else { return nil }
    return max(1, Int(ceil(Double(estimate - elapsed) / 60)))
}

/// The countdown turns red in the last 30 minutes of the 5-hour window, and is orange before that
func countdownIsUrgent(_ minutes: Int) -> Bool { minutes <= 30 }

/// The state of her usage, from the fuller of the two limits
func usageState(worst: Int) -> String {
    worst >= 100 ? "Out of usage" : worst >= 90 ? "Almost out" : worst >= 70 ? "Getting high" : "On track"
}

/// Her usage box: one line for each limit and for the battery, then when it was checked and Refresh
final class UsagePanelView: NSView {
    static let width: CGFloat = 320
    var usage: Usage?
    /// Which app the box is for. Claude's limits and Cursor's limits are never shown together
    var host: CompanionHost = .claude
    /// Cursor's included usage, and a short reason when it could not be read
    var cursor: CursorUsage?
    var cursorProblem = ""
    /// Kiro's credits. When this is on, the box shows them and nothing from Claude or Cursor
    var kiro: KiroUsage?
    var kiroMode = false
    /// Antigravity's quota. When this is on, the box shows Antigravity's model group limits
    var antigravity: AntigravityUsage?
    var antigravityMode = false
    /// Unified multi-app mode when Antigravity is open alongside Claude, Cursor, or Kiro
    var multiAppMode = false
    var multiClaude: Usage?
    var multiCursor: CursorUsage?
    var multiKiro: KiroUsage?
    /// Cursor's reading, when Kiro and Cursor are both open; it gets its own row under Kiro's
    var kiroCursor: CursorUsage?
    /// The Mac's power draw right now, and how much energy today has added up to
    var power: PowerReading?
    var wattHours: Double = 0
    /// A reset offer to show in the box, when there is one still open
    var resetOffer: ResetOffer?
    /// Recorded percents, drawn as the progress line under the meters
    var progress: [UsagePoint] = []
    /// True while Claude is being asked for a fresh reading
    var checking = false
    /// When the box opened, so the click that opened it does not close it
    var openedAt = Date.distantPast
    /// The last check, in a few words: "Checked 2:14 PM"
    var footnote = ""
    var onRefresh: (() -> Void)?
    private var refreshRect = NSRect.zero

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The height the box needs, measured the same way it is drawn
    func fittingHeight() -> CGFloat { render(draw: false) }

    override func draw(_ dirtyRect: NSRect) { render(draw: true) }

    @discardableResult
    private func render(draw: Bool) -> CGFloat {
        if multiAppMode, let antigravity { return renderMultiApp(antigravity, draw: draw) }
        if kiroMode, let kiro { return renderKiro(kiro, draw: draw) }
        if antigravityMode, let antigravity { return renderAntigravity(antigravity, draw: draw) }
        let pad: CGFloat = 12
        let inner = Self.width - pad * 2
        var y: CGFloat = 10
        let shownUsage = host == .claude ? usage : nil
        let shownCursor = host == .cursor ? cursor : nil
        if shownUsage == nil && shownCursor == nil && power == nil {
            let message = host == .cursor && !cursorProblem.isEmpty ? cursorProblem : "No usage reading yet. Send a message and I'll get one."
            drawLine(message, .systemFont(ofSize: 12), .tertiaryLabelColor, x: pad, y: y, width: inner, draw: draw)
            return y + 32
        }

        let worst = shownUsage.map { max($0.fiveHour, $0.week) } ?? shownCursor?.percent ?? power.map { 100 - $0.percent } ?? 0
        let title = host == .cursor ? "Cursor" : "Claude"
        if draw { drawAppBadge(host == .cursor ? .cursor : .claude, in: NSRect(x: pad, y: y + 1, width: 15, height: 15)) }
        let titleW = drawLine(title, .systemFont(ofSize: 13, weight: .semibold), .labelColor, x: pad + 21, y: y, width: inner * 0.4, draw: draw)
        if host == .cursor, let plan = shownCursor?.plan, plan != "Cursor" {
            drawLine(plan, .systemFont(ofSize: 12, weight: .medium), .secondaryLabelColor, x: pad + 21 + titleW + 6, y: y + 1, width: 100, draw: draw)
        }
        let state = usageState(worst: worst)
        y += 24

        if let usage = shownUsage {
            y = drawUsageMeterRow(name: "5-hour", percent: usage.fiveHour, time: Usage.until(usage.fiveHourResets) ?? "",
                                  color: Usage.color(usage.fiveHour), x: pad, y: y, width: inner, draw: draw) + 6
            y = drawUsageMeterRow(name: "Week", percent: usage.week, time: Usage.until(usage.weekResets) ?? "",
                                  color: Usage.color(usage.week), x: pad, y: y, width: inner, draw: draw) + 6
        }
        if let cursor = shownCursor {
            y = drawUsageMeterRow(name: "Week", percent: cursor.percent, time: Usage.until(cursor.resets) ?? "",
                                  color: Usage.color(cursor.percent), x: pad, y: y, width: inner, draw: draw) + 6
        } else if host == .cursor, !cursorProblem.isEmpty {
            drawLine(cursorProblem, .systemFont(ofSize: 12), .secondaryLabelColor, x: pad, y: y, width: inner, draw: draw)
            y += 22
        }
        if let power {
            y = drawUsageMeterRow(name: "Power", percent: power.percent, time: power.minutes.map(shortPowerClock) ?? "",
                                  color: Usage.color(100 - power.percent), x: pad, y: y, width: inner, draw: draw) + 6
        }
        if progress.count >= 2 {
            let newest = progress.map(\.at).max() ?? 0
            let fresh = Date().timeIntervalSince1970 * 1000 - newest <= 6 * 3600 * 1000
            let title = fresh ? (host == .cursor ? "Included, last 6 hours" : "Last 6 hours") : "Recorded progress"
            y = drawUsageGraphBlock(points: progress, host: host, x: pad, y: y, width: inner, draw: draw, title: title) + 8
        }

        return drawStateLine(state: state, worst: worst, y: y, pad: pad, inner: inner, draw: draw)
    }
    /// The box's last line: the state in its colour, when it was read, and Refresh as an icon
    private func drawStateLine(state: String, worst: Int, y: CGFloat, pad: CGFloat, inner: CGFloat, draw: Bool) -> CGFloat {
        let prefixes = ["Checked ", "Last read ", "Updated "]
        let known = prefixes.contains { footnote.hasPrefix($0) }
        let when = prefixes.reduce(footnote) { text, prefix in text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text }
        let stateW = drawLine(checking ? "Checking…" : state, .systemFont(ofSize: 11.5, weight: .semibold),
                              checking ? .secondaryLabelColor : Usage.color(worst), x: pad, y: y + 3, width: inner - 40, draw: draw)
        if !checking, !when.isEmpty {
            drawLine("· " + (known ? when : footnote), .systemFont(ofSize: 11.5), .secondaryLabelColor, x: pad + stateW + 4, y: y + 3,
                     width: inner - stateW - 44, draw: draw)
        }
        refreshRect = NSRect(x: pad + inner - 22, y: y, width: 22, height: 22)
        if draw {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: refreshRect, xRadius: 6, yRadius: 6).fill()
            drawSymbol("arrow.clockwise", in: refreshRect, color: .secondaryLabelColor, size: 11)
        }
        return y + 30
    }

    /// Kiro's box: a row each for Kiro, Cursor (when open too) and the battery, all on the same columns, then the state line
    private func renderKiro(_ kiro: KiroUsage, draw: Bool) -> CGFloat {
        let pad: CGFloat = 12
        let inner = Self.width - pad * 2
        var y: CGFloat = 10
        let used = kiro.usedPercent
        let worst = max(used, kiroCursor?.percent ?? 0)
        let days = kiro.daysLeft().map { "\($0) d" } ?? ""
        y = drawKiroMeterRow(name: "Kiro", value: kiro.leftText, fraction: kiro.limit > 0 ? kiro.left / kiro.limit : 0, time: days,
                             color: Usage.color(used), x: pad, y: y, width: inner, draw: draw)
        if let cursor = kiroCursor {
            y = drawKiroMeterRow(name: "Cursor", value: "\(cursor.percent)%", fraction: Double(cursor.percent) / 100,
                                 time: Usage.until(cursor.resets) ?? "", color: Usage.color(cursor.percent),
                                 x: pad, y: y, width: inner, draw: draw)
        }
        if let power {
            y = drawKiroMeterRow(name: "Power", value: "\(power.percent)%", fraction: Double(power.percent) / 100,
                                 time: power.minutes.map(shortPowerClock) ?? "", color: Usage.color(100 - power.percent),
                                 x: pad, y: y, width: inner, draw: draw)
        }
        return drawStateLine(state: usageState(worst: worst), worst: worst, y: y, pad: pad, inner: inner, draw: draw)
    }

    private func drawCardShell(_ rect: NSRect, draw: Bool) {
        guard draw else { return }
        NSColor.labelColor.withAlphaComponent(0.055).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
        NSColor.labelColor.withAlphaComponent(0.08).setStroke()
        let border = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        border.lineWidth = 0.75
        border.stroke()
    }

    private func drawCompactHeader(title: String, subtitle: String, worst: Int, pad: CGFloat, inner: CGFloat, y: CGFloat, draw: Bool, icon: ((NSRect) -> Void)? = nil) -> CGFloat {
        var tx = pad
        if let icon {
            if draw { icon(NSRect(x: pad, y: y + 1, width: 14, height: 16)) }
            tx += 20
        }
        let titleW = drawLine(title, .systemFont(ofSize: 13, weight: .semibold), .labelColor, x: tx, y: y, width: inner * 0.45, draw: draw)
        drawLine(subtitle, .systemFont(ofSize: 11.5), .tertiaryLabelColor, x: tx + titleW + 5, y: y + 1, width: 40, draw: draw)
        let stateText = checking ? "Checking…" : usageState(worst: worst)
        let stateColor = checking ? .secondaryLabelColor : Usage.color(worst)
        let badgeFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let badgeW = (stateText as NSString).size(withAttributes: [.font: badgeFont]).width + 14
        let badgeRect = NSRect(x: pad + inner - badgeW, y: y - 1, width: badgeW, height: 18)
        if draw {
            stateColor.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: badgeRect, xRadius: 9, yRadius: 9).fill()
            (stateText as NSString).draw(at: NSPoint(x: badgeRect.minX + 7, y: badgeRect.minY + 2),
                                         withAttributes: [.font: badgeFont, .foregroundColor: stateColor])
        }
        return y + 24
    }

    private func drawSlimMetric(label: String, percent: Int, reset: String, x: CGFloat, y: CGFloat, width: CGFloat, draw: Bool) {
        let pctColor: NSColor = percent > 0 ? .labelColor : .tertiaryLabelColor
        let wLabel = drawLine(label, .systemFont(ofSize: 11), .secondaryLabelColor, x: x, y: y, width: 36, draw: draw)
        drawLine("\(percent)%", .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold), pctColor,
                 x: x + wLabel + 4, y: y - 0.5, width: 34, draw: draw)
        drawLine(reset, .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), .tertiaryLabelColor,
                 x: x + width - 46, y: y + 0.5, width: 46, align: .right, draw: draw)
        if draw {
            let track = NSRect(x: x, y: y + 16, width: width, height: 4)
            NSColor.labelColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
            if percent > 0 {
                Usage.color(percent).setFill()
                let filled = max(4, track.width * CGFloat(min(100, percent)) / 100)
                NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: min(filled, track.width), height: 4),
                             xRadius: 2, yRadius: 2).fill()
            }
        }
    }

    private func drawCompactFooter(y: CGFloat, pad: CGFloat, inner: CGFloat, draw: Bool) -> CGFloat {
        var fx = pad
        if let power {
            let batColor = Usage.color(100 - power.percent)
            if draw {
                let bat = NSRect(x: fx, y: y + 5, width: 15, height: 10)
                batColor.setStroke()
                let body = NSBezierPath(roundedRect: NSRect(x: bat.minX, y: bat.minY + 1, width: 12, height: 8), xRadius: 2, yRadius: 2)
                body.lineWidth = 1.1
                body.stroke()
                batColor.setFill()
                NSBezierPath(roundedRect: NSRect(x: bat.minX + 1.8, y: bat.minY + 2.8, width: 8.4 * CGFloat(min(100, max(0, power.percent))) / 100, height: 4.4),
                             xRadius: 1, yRadius: 1).fill()
                NSBezierPath(roundedRect: NSRect(x: bat.maxX - 2.2, y: bat.minY + 3.5, width: 1.5, height: 3), xRadius: 0.5, yRadius: 0.5).fill()
            }
            fx += 19
            let pw = drawLine("\(power.percent)%", .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold), .labelColor,
                              x: fx, y: y + 3, width: 42, draw: draw)
            fx += pw + 4
        }
        let when = ["Checked ", "Last read ", "Updated "].reduce(footnote) { $0.hasPrefix($1) ? String($0.dropFirst($1.count)) : $0 }
        if !checking, !when.isEmpty {
            let prefix = power != nil ? "· " : ""
            drawLine(prefix + when, .systemFont(ofSize: 11.5), .secondaryLabelColor, x: fx, y: y + 3, width: inner - (fx - pad) - 28, draw: draw)
        }
        refreshRect = NSRect(x: pad + inner - 22, y: y, width: 22, height: 22)
        if draw {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: refreshRect, xRadius: 6, yRadius: 6).fill()
            drawSymbol("arrow.clockwise", in: refreshRect, color: .secondaryLabelColor, size: 11)
        }
        return y + 28
    }

    /// Unified multi-app box: single flat Antigravity card (no nested boxes/lines) + 2-column cards for Claude, Cursor, Kiro
    private func renderMultiApp(_ agy: AntigravityUsage, draw: Bool) -> CGFloat {
        let pad: CGFloat = 12
        let inner = Self.width - pad * 2
        let worst = max(agy.usedPercent,
                        multiClaude.map { max($0.fiveHour, $0.week) } ?? 0,
                        multiCursor?.percent ?? 0,
                        multiKiro?.usedPercent ?? 0)
        var y = drawCompactHeader(title: "Usage", subtitle: "used", worst: worst, pad: pad, inner: inner, y: 10, draw: draw)

        // Single flat Antigravity card (no inner boxes or divider lines)
        let cardPad: CGFloat = 9
        let maxBuckets = agy.groups.map(\.buckets.count).max() ?? 1
        let agyH: CGFloat = 46 + CGFloat(maxBuckets) * 28 + 4
        drawCardShell(NSRect(x: pad, y: y, width: inner, height: agyH), draw: draw)
        if draw { drawAntigravityMark(in: NSRect(x: pad + cardPad, y: y + 8, width: 13, height: 15), color: .labelColor) }
        drawLine("Antigravity", .systemFont(ofSize: 12.5, weight: .semibold), .labelColor, x: pad + cardPad + 18, y: y + 8, width: inner - 40, draw: draw)
        let agyCols = min(2, max(1, agy.groups.count))
        let colGap: CGFloat = 12
        let subW = (inner - cardPad * 2 - colGap * CGFloat(agyCols - 1)) / CGFloat(agyCols)
        for (c, group) in agy.groups.prefix(2).enumerated() {
            let gx = pad + cardPad + CGFloat(c) * (subW + colGap)
            let shortGroup = group.name
                .replacingOccurrences(of: " Models", with: "")
                .replacingOccurrences(of: " models", with: "")
                .replacingOccurrences(of: " and ", with: " & ")
            drawLine(shortGroup, .systemFont(ofSize: 11.5, weight: .semibold), .labelColor, x: gx, y: y + 29, width: subW, draw: draw)
            let ordered = group.buckets.sorted { ($0.window.lowercased() == "5h" ? 0 : 1) < ($1.window.lowercased() == "5h" ? 0 : 1) }
            var by = y + 48
            for bucket in ordered {
                let win = bucket.window.lowercased() == "5h" ? "5h" : (bucket.window.lowercased() == "weekly" ? "Week" : clip(bucket.name, 6))
                drawSlimMetric(label: win, percent: bucket.usedPercent, reset: Usage.until(bucket.resetTime) ?? "—",
                               x: gx, y: by, width: subW, draw: draw)
                by += 28
            }
        }
        y += agyH + 8

        // Other open apps in a 2-column card grid
        enum AppCard { case claude(Usage), cursor(CursorUsage), kiro(KiroUsage) }
        var cards: [AppCard] = []
        if let multiClaude { cards.append(.claude(multiClaude)) }
        if let multiCursor { cards.append(.cursor(multiCursor)) }
        if let multiKiro { cards.append(.kiro(multiKiro)) }

        let gridGap: CGFloat = 8
        let cardW = (inner - gridGap) / 2
        var idx = 0
        while idx < cards.count {
            let pair = Array(cards[idx..<min(idx + 2, cards.count)])
            let rowH: CGFloat = pair.contains(where: { if case .claude = $0 { return true }; return false }) ? 86 : 74
            for (c, card) in pair.enumerated() {
                let cx = pad + CGFloat(c) * (cardW + gridGap)
                drawCardShell(NSRect(x: cx, y: y, width: cardW, height: rowH), draw: draw)
                switch card {
                case .claude(let u):
                    if draw { drawAppBadge(.claude, in: NSRect(x: cx + cardPad, y: y + 8, width: 14, height: 14)) }
                    drawLine("Claude", .systemFont(ofSize: 12, weight: .semibold), .labelColor, x: cx + cardPad + 19, y: y + 8, width: cardW - 32, draw: draw)
                    drawSlimMetric(label: "5h", percent: u.fiveHour, reset: Usage.until(u.fiveHourResets) ?? "—", x: cx + cardPad, y: y + 28, width: cardW - cardPad * 2, draw: draw)
                    drawSlimMetric(label: "Week", percent: u.week, reset: Usage.until(u.weekResets) ?? "—", x: cx + cardPad, y: y + 56, width: cardW - cardPad * 2, draw: draw)
                case .cursor(let cu):
                    if draw { drawAppBadge(.cursor, in: NSRect(x: cx + cardPad, y: y + 8, width: 14, height: 14)) }
                    drawLine("Cursor", .systemFont(ofSize: 12, weight: .semibold), .labelColor, x: cx + cardPad + 19, y: y + 8, width: cardW - 32, draw: draw)
                    drawSlimMetric(label: "Week", percent: cu.percent, reset: Usage.until(cu.resets) ?? "—", x: cx + cardPad, y: y + 28, width: cardW - cardPad * 2, draw: draw)
                    if !cu.spent.isEmpty {
                        drawLine(cu.spent, .systemFont(ofSize: 10.5), .secondaryLabelColor, x: cx + cardPad, y: y + 54, width: cardW - cardPad * 2, draw: draw)
                    }
                case .kiro(let k):
                    if draw { drawKiroGhostShape(in: NSRect(x: cx + cardPad, y: y + 7, width: 13, height: 15), body: .labelColor, eyes: .windowBackgroundColor) }
                    drawLine("Kiro", .systemFont(ofSize: 12, weight: .semibold), .labelColor, x: cx + cardPad + 18, y: y + 8, width: cardW - 32, draw: draw)
                    let days = k.daysLeft().map { "\($0)d" } ?? "—"
                    drawSlimMetric(label: "Used", percent: k.usedPercent, reset: days, x: cx + cardPad, y: y + 28, width: cardW - cardPad * 2, draw: draw)
                    drawLine("\(k.leftText) left", .systemFont(ofSize: 10.5), .secondaryLabelColor, x: cx + cardPad, y: y + 54, width: cardW - cardPad * 2, draw: draw)
                }
            }
            y += rowH + 8
            idx += 2
        }

        return drawCompactFooter(y: y, pad: pad, inner: inner, draw: draw)
    }

    /// Antigravity's box (v4): compact 2-column model group cards, status pill, and combined battery + time footer
    private func renderAntigravity(_ agy: AntigravityUsage, draw: Bool) -> CGFloat {
        let pad: CGFloat = 12
        let inner = Self.width - pad * 2
        let worst = agy.usedPercent
        var y = drawCompactHeader(title: "Antigravity", subtitle: "used", worst: worst, pad: pad, inner: inner, y: 10, draw: draw) {
            drawAntigravityMark(in: $0, color: .labelColor)
        }

        let cols = min(2, max(1, agy.groups.count))
        let colGap: CGFloat = 8
        let cardW = cols == 2 ? (inner - colGap) / 2 : inner
        let cardPad: CGFloat = 9

        var rowIndex = 0
        while rowIndex < agy.groups.count {
            let rowGroups = Array(agy.groups[rowIndex..<min(rowIndex + cols, agy.groups.count)])
            let maxBuckets = rowGroups.map(\.buckets.count).max() ?? 1
            let cardH: CGFloat = 24 + CGFloat(maxBuckets) * 28 + 4
            for (c, group) in rowGroups.enumerated() {
                let cx = pad + CGFloat(c) * (cardW + colGap)
                drawCardShell(NSRect(x: cx, y: y, width: cardW, height: cardH), draw: draw)
                let shortGroup = group.name
                    .replacingOccurrences(of: " Models", with: "")
                    .replacingOccurrences(of: " models", with: "")
                    .replacingOccurrences(of: " and ", with: " & ")
                drawLine(shortGroup, .systemFont(ofSize: 12, weight: .semibold), .labelColor,
                         x: cx + cardPad, y: y + 7, width: cardW - cardPad * 2, draw: draw)

                let ordered = group.buckets.sorted { ($0.window.lowercased() == "5h" ? 0 : 1) < ($1.window.lowercased() == "5h" ? 0 : 1) }
                var by = y + 26
                for bucket in ordered {
                    let win = bucket.window.lowercased() == "5h" ? "5h" : (bucket.window.lowercased() == "weekly" ? "Week" : clip(bucket.name, 6))
                    drawSlimMetric(label: win, percent: bucket.usedPercent, reset: Usage.until(bucket.resetTime) ?? "—",
                                   x: cx + cardPad, y: by, width: cardW - cardPad * 2, draw: draw)
                    by += 28
                }
            }
            y += cardH + 8
            rowIndex += cols
        }

        return drawCompactFooter(y: y, pad: pad, inner: inner, draw: draw)
    }
    // A click on Refresh asks for a fresh reading; anywhere else closes the box.
    // The click that opened the box is ignored, so it can stay up long enough to read.
    override func mouseDown(with event: NSEvent) {
        if Date().timeIntervalSince(openedAt) < 0.4 { return }
        let point = convert(event.locationInWindow, from: nil)
        if refreshRect.contains(point) {
            if !checking { onRefresh?() }
            return
        }
        window?.orderOut(nil)
    }
}

/// The morning brief, the 8 PM wrap-up or the agent list: big-number tiles, rows, a week chart and top chats, with a cross to close it
final class BriefView: NSView {
    static let width: CGFloat = 380
    var content = BriefContent()
    var onClose: (() -> Void)?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func fittingHeight() -> CGFloat { render(draw: false) }
    override func draw(_ dirtyRect: NSRect) { render(draw: true) }

    private var closeRect: NSRect { NSRect(x: bounds.width - 32, y: 16, width: 16, height: 16) }
    /// The pin sits just left of the cross; a pinned brief stays above other windows
    private var pinRect: NSRect { NSRect(x: bounds.width - 56, y: 16, width: 16, height: 16) }
    var pinned = false
    var onPin: (() -> Void)?
    /// The latest-session rows that open a chat, with their links, and the one under the pointer
    private var latestHits: [(NSRect, String)] = []
    private var hovered: Int?
    /// The schedule rows, the one under the pointer, and their icons. Each row is "<section>|<key>", so a task in both
    /// lists lights up only where the pointer is
    private var scheduleItems: [(NSRect, String, String?)] = []
    private var scheduleHover: String?
    private var actionHits: [(NSRect, AutomationAction, String)] = []
    /// Shared with the Agents and schedules box: rows just hidden, the row asking whether to delete, and whether Kiro Crew is there
    var undoKeys: Set<String> = []
    var confirmKey: String?
    var canRunKiroCrew = false
    var onAction: ((AutomationAction, String) -> Void)?
    /// "All chats" in the compact brief's Latest heading
    var onAllChats: (() -> Void)?
    private var allChatsRect = NSRect.zero
    /// Toggle between Expanded (with 7-day pacing graph) and Compact (bars + tip) for the Antigravity quota block
    var onToggleQuota: (() -> Void)?
    private var quotaToggleRect = NSRect.zero
    /// The top-chat rows that open a chat, and the one under the pointer

    /// Duet's plum for small labels, lighter in Dark mode so it still reads on the glass
    private var duetPlum: NSColor { adaptiveColor(NSColor(hex: 0x9C6B84), NSColor(hex: 0xD9A9BE)) }

    @discardableResult
    /// The compact morning brief: greeting and date on one line, the day's numbers on the next, then Today and Latest
    private func renderCompact(draw: Bool) -> CGFloat {
        let pad: CGFloat = 18
        let inner = Self.width - pad * 2
        var y: CGFloat = 14
        scheduleItems = []
        actionHits = []
        latestHits = []
        allChatsRect = .zero
        quotaToggleRect = .zero
        let title = content.title.hasSuffix(".") ? String(content.title.dropLast()) : content.title
        drawLine(title, .systemFont(ofSize: 18, weight: .semibold), .labelColor, x: pad, y: y, width: inner - 150, draw: draw)
        drawLine(content.date, .systemFont(ofSize: 11, weight: .semibold), duetPlum, x: pad, y: y + 6, width: inner - 58, align: .right, draw: draw)
        drawPinAndCross(draw: draw)
        y += 30
        var x = pad
        var numbers: [(String, String)] = []
        if let working = content.workingToday {
            numbers.append((clockText(working), "working"))
            if content.waitingToday > 0 { numbers.append((clockText(content.waitingToday), "waiting")) }
        }
        numbers += content.stats.map { ($0.value, $0.label.lowercased()) }
        let valueFont = NSFont.systemFont(ofSize: 13, weight: .semibold), labelFont = NSFont.systemFont(ofSize: 12)
        for (value, label) in numbers {
            let vw = drawLine(value, valueFont, .labelColor, x: 0, y: 0, width: 0, draw: false)
            let lw = drawLine(label, labelFont, .labelColor, x: 0, y: 0, width: 0, draw: false)
            if x > pad, x + vw + 4 + lw > pad + inner { x = pad; y += 20 }
            drawLine(value, valueFont, .labelColor, x: x, y: y, width: vw + 2, draw: draw)
            drawLine(label, labelFont, .secondaryLabelColor, x: x + vw + 4, y: y + 1, width: lw + 2, draw: draw)
            x += vw + 4 + lw + 14
        }
        y += 24
        if draw {
            NSColor.labelColor.withAlphaComponent(0.1).setFill()
            NSRect(x: pad, y: y, width: inner, height: 0.5).fill()
        }
        y += 8
        if let quota = content.antigravityQuota, let metrics = AntigravityQuotaMetrics.compute(from: quota, isEvening: content.isEvening) {
            y = drawAntigravityQuotaBlock(quota: quota, metrics: metrics, y: y, draw: draw) + 10
        }
        if !content.today.isEmpty || content.hiddenCount > 0 {
            drawLine("Today", .systemFont(ofSize: 11, weight: .semibold), duetPlum, x: pad, y: y, width: inner / 2, draw: draw)
            if content.hiddenCount > 0 {
                briefLink("\(content.hiddenCount) hidden", action: .showHidden, key: "", rightEdge: pad + inner, y: y - 1, draw: draw)
            }
            y += 18
            for (i, row) in content.today.enumerated() {
                y = drawCompactRow(row, id: "t\(i)|\(row.key)|\(row.left)", y: y, draw: draw)
            }
            y += 6
        }
        if !content.week.isEmpty, content.week.contains(where: { $0.seconds > 0 }) {
            y = drawCompactWeek(y: y, draw: draw) + 6
        }
        if !content.latest.isEmpty {
            drawLine("Latest", .systemFont(ofSize: 11, weight: .semibold), duetPlum, x: pad, y: y, width: inner / 2, draw: draw)
            let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
            let w = drawLine("All chats", font, .labelColor, x: 0, y: 0, width: 0, draw: false) + 2
            drawLine("All chats", font, .linkColor, x: pad + inner - w, y: y, width: w, align: .right, draw: draw)
            allChatsRect = NSRect(x: pad + inner - w - 6, y: y - 3, width: w + 12, height: 20)
            y += 18
            for row in content.latest {
                let rect = NSRect(x: pad, y: y - 2, width: inner, height: 21)
                let isHovered = row.link != nil && hovered == latestHits.count
                if draw, let app = row.app { drawAppBadge(app, in: NSRect(x: pad + 1, y: y + 1, width: 15, height: 15)) }
                let rightFont = NSFont.systemFont(ofSize: 11)
                let rightW = drawLine(row.right, rightFont, .labelColor, x: 0, y: 0, width: 0, draw: false) + 2
                let nameW = drawLine(row.left, .systemFont(ofSize: 12), .labelColor, x: pad + 24, y: y, width: inner - 28 - rightW, draw: draw)
                if draw, isHovered { underline(from: pad + 24, width: min(nameW, inner - 28 - rightW), y: y + 16, color: .labelColor) }
                drawLine(row.right, rightFont, .secondaryLabelColor, x: pad + inner - rightW, y: y + 1, width: rightW, align: .right, draw: draw)
                if let link = row.link { latestHits.append((rect, link)) }
                y += 21
            }
        }
        if let footer = content.footer {
            drawLine(footer, .systemFont(ofSize: 11.5), .secondaryLabelColor, x: pad, y: y + 4, width: inner, draw: draw)
            y += 22
        }
        return y + 10
    }

    /// Draws the Antigravity quota tracker block inside the Morning Brief and Daily Wrap-up
    private func drawAntigravityQuotaBlock(quota: AntigravityUsage, metrics m: AntigravityQuotaMetrics, y start: CGFloat, draw: Bool) -> CGFloat {
        let pad: CGFloat = 18
        let inner = Self.width - pad * 2
        var y = start
        let expanded = UserDefaults.standard.object(forKey: "mochi.briefQuotaExpanded") as? Bool ?? true

        // Section header row: icon + label on left, toggle + delta on right
        if draw {
            drawAntigravityMark(in: NSRect(x: pad, y: y + 1, width: 10, height: 12), color: NSColor(hex: 0x4DA3FF))
        }
        drawLine("Antigravity quota", .systemFont(ofSize: 11, weight: .semibold), duetPlum, x: pad + 15, y: y, width: inner * 0.45, draw: draw)

        let toggleText = expanded ? "Compact" : "Graph"
        let toggleFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        let toggleW = ceil((toggleText as NSString).size(withAttributes: [.font: toggleFont]).width) + 2
        let toggleX = pad + inner - toggleW
        drawLine(toggleText, toggleFont, .linkColor, x: toggleX, y: y + 0.5, width: toggleW, align: .right, draw: draw)
        quotaToggleRect = NSRect(x: toggleX - 6, y: y - 3, width: toggleW + 12, height: 19)

        let deltaFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        let deltaW = ceil((m.deltaText as NSString).size(withAttributes: [.font: deltaFont]).width) + 2
        drawLine(m.deltaText, deltaFont, .secondaryLabelColor, x: toggleX - 10 - deltaW, y: y + 0.5, width: deltaW, align: .right, draw: draw)
        y += 18

        // Subcard sizing
        let cp: CGFloat = 11
        let cw = inner - cp * 2
        let tipFont = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        let tipAttr = tipAttributedString(metrics: m, font: tipFont)
        let tipBounds = tipAttr.boundingRect(with: NSSize(width: cw - 16, height: 80), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let tipH = max(24, ceil(tipBounds.height) + 11)
        let graphH: CGFloat = expanded ? 92 : 0
        let cardH: CGFloat = cp + 22 + 3 * 24 + 14 + graphH + (expanded ? 8 : 2) + tipH + cp

        let cardRect = NSRect(x: pad, y: y, width: inner, height: cardH)
        if draw {
            let fill = adaptiveColor(NSColor.black.withAlphaComponent(0.032), NSColor.white.withAlphaComponent(0.055))
            let stroke = adaptiveColor(NSColor.black.withAlphaComponent(0.08), NSColor.white.withAlphaComponent(0.095))
            let path = NSBezierPath(roundedRect: cardRect, xRadius: 12, yRadius: 12)
            fill.setFill()
            path.fill()
            path.lineWidth = 0.75
            stroke.setStroke()
            path.stroke()
        }

        var cy = y + cp

        // Pill + reset countdown
        let pillText = String(format: "%.2f× %@", m.paceRatio, m.statusLabel)
        let pillFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        let pillW = ceil((pillText as NSString).size(withAttributes: [.font: pillFont]).width) + 16
        let pillRect = NSRect(x: pad + cp, y: cy, width: pillW, height: 18)
        if draw {
            m.pillBackground.setFill()
            NSBezierPath(roundedRect: pillRect, xRadius: 9, yRadius: 9).fill()
        }
        drawLine(pillText, pillFont, m.pillForeground, x: pillRect.minX, y: pillRect.minY + 2, width: pillRect.width, align: .center, draw: draw)

        let resetFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        let resetLine = m.claudeRemainingText.map { "G \(m.remainingText) · C/G \($0)" } ?? "Resets in \(m.remainingText)"
        drawLine(resetLine, resetFont, .secondaryLabelColor, x: pillRect.maxX + 6, y: cy + 2, width: cw - pillW - 6, align: .right, draw: draw)
        cy += 24

        // Three compact progress bars
        let trackColor = adaptiveColor(NSColor.black.withAlphaComponent(0.11), NSColor.white.withAlphaComponent(0.14))
        let tickColor = adaptiveColor(NSColor(hex: 0x1D1D1F), NSColor.white.withAlphaComponent(0.92))
        let claudeColor = NSColor(hex: 0xA78BFA)

        func drawBarRow(label: String, bold: Bool, used: Int, rightSub: String, color: NSColor, tickPct: Double?) {
            let lFont = NSFont.systemFont(ofSize: 11, weight: bold ? .semibold : .medium)
            drawLine(label, lFont, bold ? .labelColor : .secondaryLabelColor, x: pad + cp, y: cy, width: cw * 0.48, draw: draw)
            let rightText = "\(used)% used · \(rightSub)"
            let rFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
            drawLine(rightText, rFont, .secondaryLabelColor, x: pad + cp + cw * 0.42, y: cy + 0.5, width: cw * 0.58, align: .right, draw: draw)
            let barY = cy + 16
            let barRect = NSRect(x: pad + cp, y: barY, width: cw, height: 5.5)
            if draw {
                trackColor.setFill()
                NSBezierPath(roundedRect: barRect, xRadius: 2.75, yRadius: 2.75).fill()
                if used > 0 {
                    let fw = max(4, cw * CGFloat(min(100, used)) / 100.0)
                    color.setFill()
                    NSBezierPath(roundedRect: NSRect(x: barRect.minX, y: barRect.minY, width: fw, height: barRect.height), xRadius: 2.75, yRadius: 2.75).fill()
                }
                if let tickPct {
                    let tx = barRect.minX + cw * CGFloat(min(1, max(0, tickPct / 100.0)))
                    tickColor.setFill()
                    NSBezierPath(roundedRect: NSRect(x: tx - 1, y: barRect.minY - 2.5, width: 2, height: 10.5), xRadius: 1, yRadius: 1).fill()
                }
            }
            cy += 24
        }

        drawBarRow(label: "Gemini · Weekly", bold: true, used: m.geminiWeekUsed, rightSub: "\(m.geminiWeekLeft)% left", color: m.barColor, tickPct: m.elapsedPercent)
        let g5Color: NSColor = m.gemini5hUsed >= 85 ? NSColor(hex: 0xE03131) : (m.gemini5hUsed >= 65 ? NSColor(hex: 0xF08C00) : NSColor(hex: 0x30C24B))
        drawBarRow(label: "Gemini · 5-Hour", bold: false, used: m.gemini5hUsed, rightSub: "\(m.gemini5hLeft)% left", color: g5Color, tickPct: nil)
        let cSub = m.claudeHasBonusReset ? "bonus · 5h \(m.claude5hLeft)%" : "5h \(m.claude5hLeft)% left"
        drawBarRow(label: "Claude & GPT", bold: false, used: m.claudeWeekUsed, rightSub: cSub, color: claudeColor, tickPct: m.claudeElapsedPercent)

        // Cycle elapsed micro caption
        let capFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        let capText: String
        if m.hasBonusReset {
            capText = String(format: "Bonus reset · %.1f%% elapsed", m.elapsedPercent)
        } else if m.elapsedDays < 0.5 {
            capText = String(format: "Renewed · %.1f%% elapsed", m.elapsedPercent)
        } else {
            capText = String(format: "Cycle %.1f%% elapsed", m.elapsedPercent)
        }
        drawLine(capText, capFont, .tertiaryLabelColor, x: pad + cp, y: cy - 1, width: cw * 0.58, draw: draw)
        drawLine(m.resetClockText, capFont, .tertiaryLabelColor, x: pad + cp + cw * 0.58, y: cy - 1, width: cw * 0.42, align: .right, draw: draw)
        cy += 14

        // Mini 7-day pacing graph (Expanded only)
        if expanded {
            if draw {
                NSColor.labelColor.withAlphaComponent(0.08).setFill()
                NSRect(x: pad + cp, y: cy, width: cw, height: 0.5).fill()
            }
            cy += 6
            drawLine("Gemini 7-day forecast", .systemFont(ofSize: 10.5, weight: .semibold), .secondaryLabelColor, x: pad + cp, y: cy, width: cw * 0.48, draw: draw)
            let legendFont = NSFont.systemFont(ofSize: 9.5, weight: .medium)
            drawLine("This · Rst · Next · Off", legendFont, .tertiaryLabelColor, x: pad + cp + cw * 0.45, y: cy + 0.5, width: cw * 0.55, align: .right, draw: draw)
            cy += 15
            if draw {
                drawPaceGraph(metrics: m, in: NSRect(x: pad + cp, y: cy, width: cw, height: 68))
            }
            cy += 74
        } else {
            cy += 2
        }

        // Actionable one-line budget tip
        let tipRect = NSRect(x: pad + cp, y: cy, width: cw, height: tipH)
        if draw {
            m.tipBackground.setFill()
            let tp = NSBezierPath(roundedRect: tipRect, xRadius: 8, yRadius: 8)
            tp.fill()
            tp.lineWidth = 0.6
            m.tipBorder.setStroke()
            tp.stroke()
            tipAttr.draw(in: NSRect(x: tipRect.minX + 8, y: tipRect.minY + 5.5, width: tipRect.width - 16, height: tipRect.height - 9))
        }

        return y + cardH
    }

    private func tipAttributedString(metrics m: AntigravityQuotaMetrics, font: NSFont) -> NSAttributedString {
        let boldFont = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 1.5
        let out = NSMutableAttributedString()
        let baseAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: m.tipForeground, .paragraphStyle: para]
        let boldAttrs: [NSAttributedString.Key: Any] = [.font: boldFont, .foregroundColor: m.tipForeground, .paragraphStyle: para]
        if m.hasBonusReset {
            out.append(NSAttributedString(string: "Bonus reset! Safe cap: ", attributes: baseAttrs))
            out.append(NSAttributedString(string: String(format: "%.1f%%/active day", m.dailyBudget), attributes: boldAttrs))
            out.append(NSAttributedString(string: " (proj. ~\(Int(m.projectedAtReset.rounded()))% at \(m.resetClockText)).", attributes: baseAttrs))
        } else if m.isEvening {
            out.append(NSAttributedString(string: "Tomorrow's cap: ", attributes: baseAttrs))
            out.append(NSAttributedString(string: String(format: "%.1f%%/day", m.dailyBudget), attributes: boldAttrs))
            out.append(NSAttributedString(string: " (proj. \(Int(m.projectedAtReset.rounded()))% at reset, off Sat PM–Sun AM).", attributes: baseAttrs))
        } else {
            out.append(NSAttributedString(string: "Safe cap: ", attributes: baseAttrs))
            out.append(NSAttributedString(string: String(format: "%.1f%%/active day", m.dailyBudget), attributes: boldAttrs))
            out.append(NSAttributedString(string: " (off Sat PM–Sun AM).", attributes: baseAttrs))
        }
        if m.claudeWeekLeft >= 20 {
            out.append(NSAttributedString(string: " Route tests & reviews to Claude/GPT (", attributes: baseAttrs))
            out.append(NSAttributedString(string: "\(m.claudeWeekLeft)% left", attributes: boldAttrs))
            out.append(NSAttributedString(string: ").", attributes: baseAttrs))
        }
        return out
    }

    private func drawPaceGraph(metrics m: AntigravityQuotaMetrics, in rect: NSRect) {
        let padL: CGFloat = 24, padR: CGFloat = 6, padT: CGFloat = 11, padB: CGFloat = 15
        let cw = rect.width - padL - padR
        let ch = rect.height - padT - padB
        let maxY: CGFloat = 110
        let sx: (Double) -> CGFloat = { day in rect.minX + padL + CGFloat(min(7, max(0, day)) / 7.0) * cw }
        let sy: (Double) -> CGFloat = { pct in rect.minY + padT + ch - (CGFloat(min(Double(maxY), max(0, pct))) / maxY) * ch }

        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: m.now)
        let horizonEnd = todayStart.addingTimeInterval(7 * 86_400)
        let nowDay = max(0, min(1, m.now.timeIntervalSince(todayStart) / 86_400.0))
        let resetDay = m.resetTime.timeIntervalSince(todayStart) / 86_400.0

        let thisColor: NSColor = m.hasBonusReset ? NSColor(hex: 0x22B8CF) : m.barColor
        let nextColor = NSColor(hex: 0x4DA3FF)
        let resetColor = NSColor(hex: 0x51CF66)

        // Subtle Today column highlight ([0, 1])
        adaptiveColor(thisColor.withAlphaComponent(0.06), thisColor.withAlphaComponent(0.075)).setFill()
        NSRect(x: sx(0), y: sy(105), width: sx(1) - sx(0), height: sy(0) - sy(105)).fill()

        // Shaded Off-day band (Sat 12:00 → Sun 12:00) inside the forward 7-day window
        let offBandFill = adaptiveColor(NSColor.black.withAlphaComponent(0.055), NSColor.white.withAlphaComponent(0.06))
        let offLabelAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 7.5, weight: .medium), .foregroundColor: NSColor.tertiaryLabelColor]
        for (osDate, oeDate) in AntigravityQuotaMetrics.offWindowIntervals(within: todayStart, to: horizonEnd, calendar: cal) {
            let os = max(0, min(7, osDate.timeIntervalSince(todayStart) / 86_400.0))
            let oe = max(0, min(7, oeDate.timeIntervalSince(todayStart) / 86_400.0))
            let ox = sx(os)
            let ow = sx(oe) - ox
            if ow > 1 {
                offBandFill.setFill()
                NSRect(x: ox, y: sy(105), width: ow, height: sy(0) - sy(105)).fill()
                if ow >= 18 {
                    let lbl = "Off" as NSString
                    let sz = lbl.size(withAttributes: offLabelAttrs)
                    lbl.draw(at: NSPoint(x: ox + (ow - sz.width) / 2, y: sy(103)), withAttributes: offLabelAttrs)
                }
            }
        }

        // Horizontal gridlines (0, 50, 100)
        let gridColor = adaptiveColor(NSColor.black.withAlphaComponent(0.07), NSColor.white.withAlphaComponent(0.09))
        let vGridColor = adaptiveColor(NSColor.black.withAlphaComponent(0.045), NSColor.white.withAlphaComponent(0.06))
        let labelAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor]
        for v in [0.0, 50.0, 100.0] {
            let gy = sy(v)
            gridColor.setFill()
            NSRect(x: rect.minX + padL, y: gy, width: cw, height: 0.6).fill()
            let s = "\(Int(v))" as NSString
            let sz = s.size(withAttributes: labelAttrs)
            s.draw(at: NSPoint(x: rect.minX + padL - sz.width - 4, y: gy - sz.height / 2), withAttributes: labelAttrs)
        }

        // Local midnight vertical gridlines (Days 1..6)
        vGridColor.setFill()
        for day in 1...6 {
            NSRect(x: sx(Double(day)), y: sy(105), width: 0.5, height: sy(0) - sy(105)).fill()
        }

        // Subtle green even-pace reference for the NEXT cycle (flat across Off window)
        if resetDay >= 0 && resetDay < 6.9 {
            let refPath = NSBezierPath()
            let nextTotalActive = max(1.0, AntigravityQuotaMetrics.activeDays(from: m.resetTime, to: m.resetTime.addingTimeInterval(7 * 86_400), calendar: cal))
            refPath.move(to: NSPoint(x: sx(resetDay), y: sy(0)))
            let steps = Int(ceil((7.0 - resetDay) * 4.0))
            for i in 1...max(1, steps) {
                let d = min(7.0, resetDay + Double(i) * 0.25)
                let t = todayStart.addingTimeInterval(d * 86_400)
                let act = AntigravityQuotaMetrics.activeDays(from: m.resetTime, to: t, calendar: cal)
                refPath.line(to: NSPoint(x: sx(d), y: sy(min(105, (act / nextTotalActive) * 100.0))))
            }
            refPath.lineWidth = 1.0
            refPath.setLineDash([2.5, 3], count: 2, phase: 0)
            NSColor(hex: 0x30C24B).withAlphaComponent(0.35).setStroke()
            refPath.stroke()
        }

        // Helper to draw a daily step forecast across [startDate, endDate]
        func drawStepForecast(from startDate: Date, startVal: Double, to endDate: Date, ratePerActiveDay: Double, clampMax: Double, color: NSColor, fillAlpha: CGFloat, showEndLabel: Bool, stepLabels: Bool) -> Double {
            guard endDate > startDate else { return startVal }
            let startD = max(0, min(7, startDate.timeIntervalSince(todayStart) / 86_400.0))
            let endD = max(0, min(7, endDate.timeIntervalSince(todayStart) / 86_400.0))
            guard endD > startD + 0.002 else { return startVal }

            let linePath = NSBezierPath()
            linePath.move(to: NSPoint(x: sx(startD), y: sy(startVal)))
            var level = startVal
            var curDayIdx = max(0, Int(floor(startD)))
            var labelQueue: [(Double, Double, String)] = [] // (midD, yVal, text)

            while curDayIdx < 7 {
                let sD = max(startD, Double(curDayIdx))
                let eD = min(endD, Double(curDayIdx + 1))
                if eD > sD + 0.002 {
                    let sDate = todayStart.addingTimeInterval(sD * 86_400)
                    let eDate = todayStart.addingTimeInterval(eD * 86_400)
                    let offParts = AntigravityQuotaMetrics.offWindowIntervals(within: sDate, to: eDate, calendar: cal)
                    if !offParts.isEmpty && (eD - sD) > 0.25 {
                        // Split segment at off-window boundaries so line visually stays flat across Off
                        let bounds: [Date] = [sDate] + offParts.flatMap { [$0.0, $0.1] } + [eDate]
                        for idx in stride(from: 0, to: bounds.count - 1, by: 1) {
                            let bs = bounds[idx], be = bounds[idx + 1]
                            guard be > bs.addingTimeInterval(120) else { continue }
                            let act = AntigravityQuotaMetrics.activeDays(from: bs, to: be, calendar: cal)
                            let nextLevel = min(clampMax, level + act * ratePerActiveDay)
                            let bsd = bs.timeIntervalSince(todayStart) / 86_400.0
                            let bed = be.timeIntervalSince(todayStart) / 86_400.0
                            if abs(nextLevel - level) > 0.05 { linePath.line(to: NSPoint(x: sx(bsd), y: sy(nextLevel))) }
                            linePath.line(to: NSPoint(x: sx(bed), y: sy(nextLevel)))
                            level = nextLevel
                        }
                    } else {
                        let act = AntigravityQuotaMetrics.activeDays(from: sDate, to: eDate, calendar: cal)
                        let nextLevel = min(clampMax, level + act * ratePerActiveDay)
                        if abs(nextLevel - level) > 0.05 {
                            linePath.line(to: NSPoint(x: sx(sD), y: sy(nextLevel)))
                        }
                        linePath.line(to: NSPoint(x: sx(eD), y: sy(nextLevel)))
                        level = nextLevel
                        if stepLabels && (eD - sD) >= 0.3 {
                            labelQueue.append(((sD + eD) / 2.0, level, "~\(Int(level.rounded()))%"))
                        }
                    }
                }
                if eD >= endD - 0.001 { break }
                curDayIdx += 1
            }

            let areaPath = linePath.copy() as! NSBezierPath
            areaPath.line(to: NSPoint(x: sx(endD), y: sy(0)))
            areaPath.line(to: NSPoint(x: sx(startD), y: sy(0)))
            areaPath.close()
            color.withAlphaComponent(fillAlpha).setFill()
            areaPath.fill()

            linePath.lineWidth = 1.5
            linePath.lineJoinStyle = .miter
            linePath.setLineDash([3.5, 2.5], count: 2, phase: 0)
            color.setStroke()
            linePath.stroke()

            let lblAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .semibold), .foregroundColor: color]
            if stepLabels {
                let remainingSpanD = endD - startD
                if remainingSpanD < 1.0 {
                    // Tight window before reset: draw only the final projected total cleanly beside the step
                    let ns = "~\(Int(level.rounded()))%" as NSString
                    let sz = ns.size(withAttributes: lblAttrs)
                    let prefersRight = sx(endD) + 5 + sz.width <= sx(7)
                    let tx = prefersRight ? sx(endD) + 5 : max(sx(0) + 2, sx(endD) - sz.width - 2)
                    let ty = level >= 75
                        ? min(sy(0) - sz.height - 2, sy(level) + 3)
                        : max(rect.minY + 11, sy(level) - sz.height - 2)
                    ns.draw(at: NSPoint(x: tx, y: ty), withAttributes: lblAttrs)
                } else {
                    var lastMaxX: CGFloat = -1000
                    for (midD, yVal, txt) in labelQueue {
                        let ns = txt as NSString
                        let sz = ns.size(withAttributes: lblAttrs)
                        let tx = min(sx(endD) - sz.width - 1, max(sx(startD) + 1, sx(midD) - sz.width / 2))
                        guard tx >= lastMaxX + 4 else { continue }
                        let ty = yVal >= 85
                            ? min(sy(0) - sz.height - 2, sy(yVal) + 3)
                            : max(rect.minY + 11, sy(yVal) - sz.height - 1.5)
                        ns.draw(at: NSPoint(x: tx, y: ty), withAttributes: lblAttrs)
                        lastMaxX = tx + sz.width
                    }
                }
            }
            if showEndLabel {
                let ns = "~\(Int(level.rounded()))%" as NSString
                let sz = ns.size(withAttributes: lblAttrs)
                let tx = min(sx(7) - sz.width - 2, max(sx(0) + 2, sx(endD) - sz.width - 2))
                let ty = max(rect.minY + 10, sy(level) - sz.height - 2)
                ns.draw(at: NSPoint(x: tx, y: ty), withAttributes: lblAttrs)
            }
            return level
        }

        // Actual curve for Today (00:00 → Now)
        let tPts = m.todayCurvePoints
        if tPts.count >= 2 {
            let linePath = NSBezierPath()
            var curY = tPts[0].1
            linePath.move(to: NSPoint(x: sx(tPts[0].0), y: sy(curY)))
            for pt in tPts.dropFirst() {
                let nextY = max(curY, pt.1)
                linePath.line(to: NSPoint(x: sx(pt.0), y: sy(curY)))
                if nextY != curY {
                    linePath.line(to: NSPoint(x: sx(pt.0), y: sy(nextY)))
                    curY = nextY
                }
            }
            linePath.lineWidth = 1.9
            linePath.lineJoinStyle = .miter
            linePath.lineCapStyle = .round
            thisColor.setStroke()
            linePath.stroke()
        }

        // Vertical "Now" line + clock time at top
        let nowX = sx(nowDay), nowY = sy(Double(m.geminiWeekUsed))
        let nowLine = NSBezierPath()
        nowLine.move(to: NSPoint(x: nowX, y: sy(0)))
        nowLine.line(to: NSPoint(x: nowX, y: sy(105)))
        nowLine.lineWidth = 0.9
        nowLine.setLineDash([2, 2], count: 2, phase: 0)
        thisColor.withAlphaComponent(0.65).setStroke()
        nowLine.stroke()

        let clockFmt = DateFormatter()
        clockFmt.dateFormat = "HH:mm"
        let nowLabel = clockFmt.string(from: m.now) as NSString
        let nowAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .semibold), .foregroundColor: thisColor]
        let nsz = nowLabel.size(withAttributes: nowAttrs)

        let hasResetInWindow = resetDay >= 0 && resetDay <= 7.0
        let rx = sx(resetDay)
        let rAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .semibold), .foregroundColor: resetColor]
        let fullRLabel = "Reset \(clockFmt.string(from: m.resetTime))" as NSString
        let shortRLabel = clockFmt.string(from: m.resetTime) as NSString
        let fullRSz = fullRLabel.size(withAttributes: rAttrs)

        // Position `Now` and `Reset` top labels without ever overlapping
        var nowXLabel = max(sx(0), min(sx(7) - nsz.width, nowX - nsz.width / 2))
        var chosenRLabel = fullRLabel
        var rsz = fullRSz
        var rtx = max(sx(0), min(sx(7) - rsz.width, rx - rsz.width / 2))
        if hasResetInWindow {
            let minGap: CGFloat = 6
            let centeredCollides = (nowXLabel + nsz.width + minGap > rtx) && (rtx + rsz.width + minGap > nowXLabel)
            if centeredCollides {
                // Anchor Now to the left of nowX, and Reset to the right of rx
                nowXLabel = max(sx(0), nowX - nsz.width - 2)
                rtx = min(sx(7) - rsz.width, rx + 2)
                // If still tight, push Reset past Now's right edge; shorten to HH:mm if it would clip
                if rtx < nowXLabel + nsz.width + minGap {
                    rtx = nowXLabel + nsz.width + minGap
                    if rtx + rsz.width > sx(7) {
                        chosenRLabel = shortRLabel
                        rsz = shortRLabel.size(withAttributes: rAttrs)
                        rtx = min(sx(7) - rsz.width, nowXLabel + nsz.width + minGap)
                    }
                }
            }
        }
        nowLabel.draw(at: NSPoint(x: nowXLabel, y: rect.minY), withAttributes: nowAttrs)

        // Current-cycle forecast (Now → ResetTime)
        let curEndDate = min(m.resetTime, horizonEnd)
        let curEndVal = drawStepForecast(
            from: m.now,
            startVal: Double(m.geminiWeekUsed),
            to: curEndDate,
            ratePerActiveDay: m.projRate,
            clampMax: 108.0,
            color: thisColor,
            fillAlpha: 0.14,
            showEndLabel: false,
            stepLabels: true
        )

        // Green Reset vertical line + endpoint dot if Reset falls inside the 7-day window
        if hasResetInWindow {
            let rLine = NSBezierPath()
            rLine.move(to: NSPoint(x: rx, y: sy(0)))
            rLine.line(to: NSPoint(x: rx, y: sy(105)))
            rLine.lineWidth = 1.2
            rLine.setLineDash([2.5, 2], count: 2, phase: 0)
            resetColor.withAlphaComponent(0.85).setStroke()
            rLine.stroke()

            chosenRLabel.draw(at: NSPoint(x: rtx, y: rect.minY), withAttributes: rAttrs)

            let endDot = NSBezierPath(ovalIn: NSRect(x: rx - 2.3, y: sy(curEndVal) - 2.3, width: 4.6, height: 4.6))
            resetColor.setFill()
            endDot.fill()
            adaptiveColor(.white, NSColor(hex: 0x1E2026)).setStroke()
            endDot.lineWidth = 1.0
            endDot.stroke()

            // Next-cycle forecast starting fresh from 0% right after Reset
            if horizonEnd > m.resetTime {
                _ = drawStepForecast(
                    from: m.resetTime,
                    startVal: 0,
                    to: horizonEnd,
                    ratePerActiveDay: m.projRate,
                    clampMax: 108.0,
                    color: nextColor,
                    fillAlpha: 0.11,
                    showEndLabel: true,
                    stepLabels: false
                )
            }
        }

        // "Now" dot with ring
        let ringColor = adaptiveColor(.white, NSColor(hex: 0x1E2026))
        let dot = NSBezierPath(ovalIn: NSRect(x: nowX - 3.3, y: nowY - 3.3, width: 6.6, height: 6.6))
        thisColor.setFill()
        dot.fill()
        ringColor.setStroke()
        dot.lineWidth = 1.4
        dot.stroke()

        // X-axis weekday labels starting with Today on the left (e.g. Today, Wed 30, Thu 31)
        let wdFmt = DateFormatter()
        wdFmt.dateFormat = "EEE d"
        let resetDayIdx = Int(floor(resetDay))
        for dayIdx in 0..<7 {
            let isToday = (dayIdx == 0)
            let isReset = (dayIdx == resetDayIdx && resetDay >= 0 && resetDay < 7.0)
            let dayDate = todayStart.addingTimeInterval(Double(dayIdx) * 86_400)
            let text: String
            let color: NSColor
            let weight: NSFont.Weight
            if isToday {
                text = "Today"
                color = thisColor
                weight = .bold
            } else if isReset {
                text = wdFmt.string(from: dayDate)
                color = resetColor
                weight = .semibold
            } else {
                text = wdFmt.string(from: dayDate)
                color = .tertiaryLabelColor
                weight = .regular
            }
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 7.6, weight: weight), .foregroundColor: color]
            let ns = text as NSString
            let sz = ns.size(withAttributes: attrs)
            let midX = (sx(Double(dayIdx)) + sx(Double(dayIdx + 1))) / 2.0
            let tx = max(sx(0), min(sx(7) - sz.width, midX - sz.width / 2.0))
            ns.draw(at: NSPoint(x: tx, y: rect.maxY - sz.height - 0.5), withAttributes: attrs)
        }
    }

    /// The wrap-up's week in a short chart: each day's working time, Antigravity, Claude, Cursor and Kiro stacked
    private func drawCompactWeek(y start: CGFloat, draw: Bool) -> CGFloat {
        let pad: CGFloat = 18
        let inner = Self.width - pad * 2
        var y = start
        drawLine("This week", .systemFont(ofSize: 11, weight: .semibold), duetPlum, x: pad, y: y, width: inner * 0.35, draw: draw)
        let agyBlue = NSColor(hex: 0x4DA3FF)
        let claudeOrange = NSColor(hex: 0xE07A5F)
        let cursorGreen = NSColor(hex: 0x30C24B)
        let hasAgy = content.week.contains { $0.antigravitySeconds > 0 }
        let hasKiro = content.week.contains { $0.kiroSeconds > 0 }
        var legendItems: [(String, NSColor)] = []
        if hasAgy { legendItems.append(("Antigravity", agyBlue)) }
        legendItems.append(("Claude", claudeOrange))
        legendItems.append(("Cursor", cursorGreen))
        if hasKiro { legendItems.append(("Kiro", kiroTeal)) }
        let lFont = NSFont.systemFont(ofSize: 10)
        var right = pad + inner
        for (i, (name, color)) in legendItems.reversed().enumerated() {
            if i > 0 {
                drawLine("·", lFont, .tertiaryLabelColor, x: right - 8, y: y + 1, width: 8, align: .center, draw: draw)
                right -= 8
            }
            let w = ceil((name as NSString).size(withAttributes: [.font: lFont]).width) + 1
            drawLine(name, lFont, color, x: right - w, y: y + 1, width: w, align: .right, draw: draw)
            right -= w
        }
        y += 18
        let barArea: CGFloat = 40
        let slot = inner / CGFloat(content.week.count)
        let peak = max(1, content.week.map(\.seconds).max() ?? 1)
        let baseY = y + barArea
        for (i, bar) in content.week.enumerated() {
            let x = pad + CGFloat(i) * slot
            let height = bar.seconds > 0 ? max(4, CGFloat(bar.seconds) / CGFloat(peak) * barArea) : 0
            let barX = x + slot * 0.2, barW = slot * 0.6
            if draw {
                if height > 0 {
                    NSGraphicsContext.saveGraphicsState()
                    NSBezierPath(roundedRect: NSRect(x: barX, y: baseY - height, width: barW, height: height), xRadius: 5, yRadius: 5).addClip()
                    var top = baseY
                    for (seconds, color) in [(bar.antigravitySeconds, agyBlue), (bar.claudeSeconds, claudeOrange), (bar.cursorSeconds, cursorGreen), (bar.kiroSeconds, kiroTeal)] where seconds > 0 {
                        let h = height * CGFloat(seconds) / CGFloat(max(1, bar.seconds))
                        top -= h
                        color.withAlphaComponent(bar.isToday ? 1 : 0.72).setFill()
                        NSRect(x: barX, y: top, width: barW, height: h).fill()
                    }
                    NSGraphicsContext.restoreGraphicsState()
                } else {
                    NSColor.labelColor.withAlphaComponent(0.1).setFill()
                    NSBezierPath(roundedRect: NSRect(x: barX, y: baseY - 3, width: barW, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
                }
            }
            drawLine(String(bar.label.prefix(3)), .systemFont(ofSize: 10, weight: bar.isToday ? .semibold : .regular),
                     bar.isToday ? .labelColor : .tertiaryLabelColor, x: x, y: baseY + 3, width: slot, align: .center, draw: draw)
        }
        return baseY + 18
    }

    /// One row of the compact Today list: hover shows its actions, a hidden row offers Undo, and Delete asks in the row
    private func drawCompactRow(_ row: BriefRow, id: String, y start: CGFloat, draw: Bool) -> CGFloat {
        let pad: CGFloat = 18
        let inner = Self.width - pad * 2
        let y = start
        let rowRect = NSRect(x: pad, y: y - 2, width: inner, height: 21)
        if !row.key.isEmpty, undoKeys.contains(row.key) {
            if draw {
                NSColor.labelColor.withAlphaComponent(0.05).setFill()
                NSBezierPath(roundedRect: rowRect.insetBy(dx: -6, dy: 0), xRadius: 7, yRadius: 7).fill()
            }
            drawLine("Hidden from Mochi", .systemFont(ofSize: 11.5), .secondaryLabelColor, x: pad + 2, y: y, width: inner * 0.7, draw: draw)
            briefLink("Undo", action: .undo, key: row.key, rightEdge: pad + inner - 2, y: y, draw: draw)
            return y + 21
        }
        if !row.key.isEmpty, confirmKey == row.key {
            if draw {
                NSColor(hex: 0xE03131).withAlphaComponent(0.07).setFill()
                NSBezierPath(roundedRect: rowRect.insetBy(dx: -6, dy: -1), xRadius: 7, yRadius: 7).fill()
                if let app = row.app { drawAppBadge(app, in: NSRect(x: pad + 1, y: y + 1, width: 15, height: 15)) }
            }
            drawLine("Delete in Kiro Crew?", .systemFont(ofSize: 12), .labelColor, x: pad + 24, y: y, width: inner - 150, draw: draw)
            let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
            let deleteRect = NSRect(x: pad + inner - 52, y: y - 2, width: 50, height: 19)
            let cancelRect = NSRect(x: deleteRect.minX - 58, y: y - 2, width: 52, height: 19)
            if draw {
                NSColor(hex: 0xE03131).setFill()
                NSBezierPath(roundedRect: deleteRect, xRadius: 6, yRadius: 6).fill()
                NSColor.labelColor.withAlphaComponent(0.08).setFill()
                NSBezierPath(roundedRect: cancelRect, xRadius: 6, yRadius: 6).fill()
            }
            drawLine("Delete", font, .white, x: deleteRect.minX, y: deleteRect.minY + 2, width: deleteRect.width, align: .center, draw: draw)
            drawLine("Cancel", font, .labelColor, x: cancelRect.minX, y: cancelRect.minY + 2, width: cancelRect.width, align: .center, draw: draw)
            actionHits.append((deleteRect, .delete, row.key))
            actionHits.append((cancelRect, .cancelDelete, row.key))
            return y + 21
        }
        let hovered = scheduleHover == id
        let icons = hovered ? automationIcons(link: row.link, key: row.key, kiroJob: row.kiroJob, kiroPaused: row.kiroPaused,
                                              canRunKiroCrew: canRunKiroCrew) : []
        if draw {
            if hovered {
                NSColor.labelColor.withAlphaComponent(0.05).setFill()
                NSBezierPath(roundedRect: rowRect.insetBy(dx: -6, dy: 0), xRadius: 7, yRadius: 7).fill()
            }
            if let app = row.app { drawAppBadge(app, in: NSRect(x: pad + 1, y: y + 1, width: 15, height: 15)) }
        }
        let rightFont = NSFont.systemFont(ofSize: 11, weight: .medium)
        let rightW = icons.isEmpty ? drawLine(row.right, rightFont, .labelColor, x: 0, y: 0, width: 0, draw: false) + 2 : CGFloat(icons.count) * 22
        let nameW = drawLine(row.left, .systemFont(ofSize: 12), .labelColor, x: pad + 24, y: y, width: inner - 28 - rightW, draw: draw)
        if draw, hovered, row.link != nil {
            underline(from: pad + 24, width: min(nameW, inner - 28 - rightW), y: y + 16, color: .labelColor)
        }
        if icons.isEmpty {
            drawLine(row.right, rightFont, row.rightColor ?? .secondaryLabelColor, x: pad + inner - rightW, y: y + 1, width: rightW, align: .right, draw: draw)
        } else {
            var ix = pad + inner - CGFloat(icons.count) * 22 + 2
            for (symbol, action, red) in icons {
                let rect = NSRect(x: ix, y: y - 2, width: 20, height: 20)
                if draw { drawSymbol(symbol, in: rect, color: red ? NSColor(hex: 0xE03131) : .secondaryLabelColor, size: 11) }
                actionHits.append((rect, action, row.key))
                ix += 22
            }
        }
        scheduleItems.append((rowRect, id, row.link))
        return y + 21
    }

    private func drawPinAndCross(draw: Bool) {
        guard draw else { return }
        let pinColour = pinned ? (content.duet ? duetPlum : NSColor.labelColor) : NSColor.tertiaryLabelColor
        let pinSymbol = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: "Keep on top")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
                .applying(NSImage.SymbolConfiguration(paletteColors: [pinColour])))
        pinSymbol?.draw(in: pinRect.insetBy(dx: 1, dy: 1))
        let cross = closeRect.insetBy(dx: 3, dy: 3)
        let path = NSBezierPath()
        path.move(to: NSPoint(x: cross.minX, y: cross.minY)); path.line(to: NSPoint(x: cross.maxX, y: cross.maxY))
        path.move(to: NSPoint(x: cross.maxX, y: cross.minY)); path.line(to: NSPoint(x: cross.minX, y: cross.maxY))
        path.lineWidth = 1.6
        (content.duet ? duetPlum : NSColor.secondaryLabelColor).setStroke()
        path.stroke()
    }

    private func render(draw: Bool) -> CGFloat {
        if content.compact { return renderCompact(draw: draw) }
        let pad: CGFloat = 18
        let inner = Self.width - pad * 2
        var y: CGFloat = 16
        if content.duet {
            drawLine(content.date.uppercased(), .systemFont(ofSize: 11, weight: .semibold), duetPlum, x: pad, y: y, width: inner - 30, draw: draw)
            drawLine(content.title, .systemFont(ofSize: 26, weight: .semibold), .labelColor, x: pad, y: y + 16, width: inner - 30, draw: draw)
            y += 58
        } else {
            drawLine(content.title, .systemFont(ofSize: 17, weight: .semibold), .labelColor, x: pad, y: y, width: inner - 120, draw: draw)
            drawLine(content.date, .systemFont(ofSize: 12), .secondaryLabelColor, x: pad, y: y + 3, width: inner - 60, align: .right, draw: draw)
            y += 34
        }
        if draw {
            let pinColour = pinned ? (content.duet ? duetPlum : NSColor.labelColor) : NSColor.tertiaryLabelColor
            let pinSymbol = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: "Keep on top")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [pinColour])))
            pinSymbol?.draw(in: pinRect.insetBy(dx: 1, dy: 1))
            let cross = closeRect.insetBy(dx: 3, dy: 3)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: cross.minX, y: cross.minY)); path.line(to: NSPoint(x: cross.maxX, y: cross.maxY))
            path.move(to: NSPoint(x: cross.maxX, y: cross.minY)); path.line(to: NSPoint(x: cross.minX, y: cross.maxY))
            path.lineWidth = 1.6
            (content.duet ? duetPlum : NSColor.secondaryLabelColor).setStroke()
            path.stroke()
        }

        if let headline = content.headline {
            drawLine(headline.big, .systemFont(ofSize: 34, weight: .semibold), .labelColor, x: pad, y: y, width: inner, draw: draw)
            y += 42
            drawLine(headline.sub, .systemFont(ofSize: 12), .secondaryLabelColor, x: pad, y: y, width: inner, draw: draw)
            y += 26
        }

        // The big-number tiles
        if !content.stats.isEmpty {
            let gap: CGFloat = 8
            let width = (inner - gap * CGFloat(content.stats.count - 1)) / CGFloat(content.stats.count)
            for (i, stat) in content.stats.enumerated() {
                let x = pad + CGFloat(i) * (width + gap)
                let tileHeight: CGFloat = content.duet ? 66 : 62
                if draw {
                    stat.fill.setFill()
                    NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: tileHeight), xRadius: content.duet ? 22 : 14, yRadius: content.duet ? 22 : 14).fill()
                }
                drawLine(stat.value, .systemFont(ofSize: 24, weight: .semibold), stat.ink, x: x + 12, y: y + 8, width: width - 16, draw: draw)
                drawLine(stat.label, .systemFont(ofSize: 12), stat.ink, x: x + 12, y: y + 38, width: width - 16, draw: draw)
            }
            y += (content.duet ? 66 : 62) + 14
        }


        for (text, color) in content.lines {
            drawLine(text, .systemFont(ofSize: 13), color, x: pad, y: y, width: inner, draw: draw)
            y += 22
        }

        // The morning's schedule from Claude and Kiro, then what was missed
        scheduleItems = []
        actionHits = []
        let scheduleSections = [("Today's schedule", content.schedule), ("Agent runs · last 24 h", content.agentRuns), ("Missed in the last day", content.missed)]
        for (index, (title, rows)) in scheduleSections.enumerated() {
            // Under the schedule: how many you hid, so they never just vanish
            if index == 1, content.hiddenCount > 0 {
                if draw {
                    NSColor.labelColor.withAlphaComponent(0.1).setFill()
                    NSRect(x: pad, y: y - 4, width: inner, height: 0.5).fill()
                }
                drawLine("\(content.hiddenCount) hidden", .systemFont(ofSize: 11.5), .secondaryLabelColor, x: pad, y: y + 2, width: inner * 0.6, draw: draw)
                briefLink("Show", action: .showHidden, key: "", rightEdge: pad + inner, y: y + 2, draw: draw)
                y += 26
            }
            // A section with nothing in it is left out
            if rows.isEmpty { continue }
            let heading = title == "Today's schedule" ? "\(title) · \(rows.count)" : title
            drawLine(heading, .systemFont(ofSize: 12, weight: .semibold), content.duet ? duetPlum : .secondaryLabelColor, x: pad, y: y, width: inner, draw: draw)
            y += 22
            for row in rows {
                let rowRect = NSRect(x: pad, y: y - 2, width: inner, height: 24)
                // Just hidden: the row becomes its own Undo for a few seconds
                if !row.key.isEmpty, undoKeys.contains(row.key) {
                    if draw {
                        NSColor.labelColor.withAlphaComponent(0.05).setFill()
                        NSBezierPath(roundedRect: rowRect.insetBy(dx: -6, dy: 0), xRadius: 7, yRadius: 7).fill()
                    }
                    drawLine("Hidden from Mochi", .systemFont(ofSize: 12), .secondaryLabelColor, x: pad + 2, y: y + 1, width: inner * 0.7, draw: draw)
                    briefLink("Undo", action: .undo, key: row.key, rightEdge: pad + inner - 2, y: y + 1, draw: draw)
                    y += 26
                    continue
                }
                // Delete asks in the row
                if !row.key.isEmpty, confirmKey == row.key {
                    let box = rowRect.insetBy(dx: -6, dy: 0)
                    if draw {
                        NSColor(hex: 0xE03131).withAlphaComponent(0.07).setFill()
                        NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).fill()
                        if let app = row.app { drawAppBadge(app, in: NSRect(x: pad + 1, y: y + 1, width: 18, height: 18)) }
                    }
                    drawLine("Delete in Kiro Crew?", .systemFont(ofSize: 12.5), .labelColor, x: pad + 28, y: y + 1, width: inner - 160, draw: draw)
                    let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
                    let deleteRect = NSRect(x: pad + inner - 56, y: y - 1, width: 54, height: 20)
                    let cancelRect = NSRect(x: deleteRect.minX - 62, y: y - 1, width: 56, height: 20)
                    if draw {
                        NSColor(hex: 0xE03131).setFill()
                        NSBezierPath(roundedRect: deleteRect, xRadius: 6, yRadius: 6).fill()
                        NSColor.labelColor.withAlphaComponent(0.08).setFill()
                        NSBezierPath(roundedRect: cancelRect, xRadius: 6, yRadius: 6).fill()
                    }
                    drawLine("Delete", font, .white, x: deleteRect.minX, y: deleteRect.minY + 2, width: deleteRect.width, align: .center, draw: draw)
                    drawLine("Cancel", font, .labelColor, x: cancelRect.minX, y: cancelRect.minY + 2, width: cancelRect.width, align: .center, draw: draw)
                    actionHits.append((deleteRect, .delete, row.key))
                    actionHits.append((cancelRect, .cancelDelete, row.key))
                    y += 26
                    continue
                }
                let hoverID = "\(index)|\(row.key)|\(row.left)"
                let hovered = scheduleHover == hoverID
                let icons = hovered ? automationIcons(link: row.link, key: row.key, kiroJob: row.kiroJob, kiroPaused: row.kiroPaused,
                                                      canRunKiroCrew: canRunKiroCrew) : []
                if draw {
                    if hovered {
                        NSColor.labelColor.withAlphaComponent(0.05).setFill()
                        NSBezierPath(roundedRect: rowRect.insetBy(dx: -6, dy: 0), xRadius: 7, yRadius: 7).fill()
                    }
                    if let app = row.app { drawAppBadge(app, in: NSRect(x: pad + 1, y: y + 1, width: 18, height: 18)) }
                }
                let rightFont = NSFont.systemFont(ofSize: 12)
                let rightW = icons.isEmpty ? drawLine(row.right, rightFont, .labelColor, x: 0, y: 0, width: 0, draw: false) + 2 : CGFloat(icons.count) * 24
                let nameWidth = drawLine(row.left, .systemFont(ofSize: 13), .labelColor, x: pad + 28, y: y, width: inner - 32 - rightW, draw: draw)
                if draw, hovered, row.link != nil {
                    underline(from: pad + 28, width: min(nameWidth, inner - 32 - rightW), y: y + 18, color: .labelColor)
                }
                if icons.isEmpty {
                    drawLine(row.right, rightFont, row.rightColor ?? .secondaryLabelColor, x: pad + inner - rightW, y: y + 1, width: rightW, align: .right, draw: draw)
                } else {
                    var ix = pad + inner - CGFloat(icons.count) * 24 + 2
                    for (symbol, action, red) in icons {
                        let rect = NSRect(x: ix, y: y - 1, width: 22, height: 22)
                        if draw { drawSymbol(symbol, in: rect, color: red ? NSColor(hex: 0xE03131) : .secondaryLabelColor, size: 11.5) }
                        actionHits.append((rect, action, row.key))
                        ix += 24
                    }
                }
                scheduleItems.append((rowRect, hoverID, row.link))
                y += 26
            }
            y += 6
        }
        // The latest sessions, newest first
        if !content.latest.isEmpty {
            drawLine("Latest sessions", .systemFont(ofSize: 12, weight: .semibold), content.duet ? duetPlum : .secondaryLabelColor, x: pad, y: y, width: inner, draw: draw)
            y += 22
            latestHits = []
            for (i, row) in content.latest.enumerated() {
                if draw { drawRowMarker(row, x: pad, y: y) }
                let nameWidth = drawLine(row.left, .systemFont(ofSize: 13), .labelColor, x: pad + 24, y: y, width: inner - 24, draw: draw)
                if draw, hovered == i, row.link != nil {
                    underline(from: pad + 24, width: nameWidth, y: y + 18, color: .labelColor)
                }
                if row.link != nil { latestHits.append((NSRect(x: pad, y: y, width: inner, height: 20), row.link!)) }
                drawLine(row.right, .systemFont(ofSize: 12), .secondaryLabelColor, x: pad, y: y + 1, width: inner, align: .right, draw: draw)
                y += 22
            }
            y += 8
        }

        // The week: working time per day, Claude below and Cursor on top when both were active
        if !content.week.isEmpty {
            drawLine("This week", .systemFont(ofSize: 12, weight: .semibold), .secondaryLabelColor, x: pad, y: y, width: inner * 0.5, draw: draw)
            let agyBlue = NSColor(hex: 0x4DA3FF)
            let claudeLegend = content.duet ? NSColor(hex: 0xE07A5F) : NSColor(hex: 0xF4A259)
            let cursorGreen = NSColor(hex: 0x30C24B)
            let hasAgy = content.week.contains { $0.antigravitySeconds > 0 }
            let hasKiro = content.week.contains { $0.kiroSeconds > 0 }
            var legendItems: [(String, NSColor)] = []
            if hasAgy { legendItems.append(("Antigravity", agyBlue)) }
            legendItems.append(("Claude", claudeLegend))
            legendItems.append(("Cursor", hasAgy ? cursorGreen : NSColor(hex: 0x7C6BB0)))
            if hasKiro { legendItems.append(("Kiro", kiroTeal)) }
            let font = NSFont.systemFont(ofSize: 10)
            var right = pad + inner
            for (i, (name, color)) in legendItems.reversed().enumerated() {
                if i > 0 {
                    drawLine("·", font, .tertiaryLabelColor, x: right - 10, y: y + 1, width: 10, align: .center, draw: draw)
                    right -= 10
                }
                let w = ceil((name as NSString).size(withAttributes: [.font: font]).width) + 1
                drawLine(name, font, color, x: right - w, y: y + 1, width: w, align: .right, draw: draw)
                right -= w
            }
            y += 22
            let slot = inner / CGFloat(content.week.count)
            let peak = max(1, content.week.map(\.seconds).max() ?? 1)
            let baseY = y + 56
            for (i, bar) in content.week.enumerated() {
                let x = pad + CGFloat(i) * slot
                let height = bar.seconds > 0 ? max(4, CGFloat(bar.seconds) / CGFloat(peak) * 56) : 0
                let barW = slot * 0.6
                let barX = x + slot * 0.2
                if draw {
                    if height > 0 {
                        let agyH = height * CGFloat(bar.antigravitySeconds) / CGFloat(max(1, bar.seconds))
                        let claudeH = height * CGFloat(bar.claudeSeconds) / CGFloat(max(1, bar.seconds))
                        let kiroH = height * CGFloat(bar.kiroSeconds) / CGFloat(max(1, bar.seconds))
                        let cursorH = max(0, height - agyH - claudeH - kiroH)
                        NSGraphicsContext.saveGraphicsState()
                        NSBezierPath(roundedRect: NSRect(x: barX, y: baseY - height, width: barW, height: height), xRadius: 5, yRadius: 5).addClip()
                        var curY = baseY
                        let segments: [(CGFloat, NSColor)] = [
                            (agyH, agyBlue),
                            (claudeH, claudeLegend),
                            (cursorH, hasAgy ? cursorGreen : NSColor(hex: 0x7C6BB0)),
                            (kiroH, kiroTeal),
                        ]
                        for (segH, segColor) in segments where segH > 0.3 {
                            segColor.setFill()
                            NSRect(x: barX, y: curY - segH, width: barW, height: segH).fill()
                            curY -= segH
                        }
                        NSGraphicsContext.restoreGraphicsState()
                    } else {
                        NSColor.labelColor.withAlphaComponent(0.1).setFill()
                        NSBezierPath(roundedRect: NSRect(x: barX, y: baseY - 3, width: barW, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
                    }
                }
                drawLine(bar.label, .systemFont(ofSize: 11, weight: bar.isToday ? .semibold : .regular),
                         bar.isToday ? .labelColor : .secondaryLabelColor, x: x, y: baseY + 4, width: slot, align: .center, draw: draw)
            }
            y += 56 + 28
        }

        if let footer = content.footer {
            y += 4
            if content.duet {
                if draw {
                    adaptiveColor(NSColor(hex: 0xF3E9EE), NSColor.white.withAlphaComponent(0.08)).setFill()
                    NSBezierPath(roundedRect: NSRect(x: pad, y: y, width: inner, height: 34), xRadius: 17, yRadius: 17).fill()
                }
                drawLine(footer, .systemFont(ofSize: 13), adaptiveColor(NSColor(hex: 0x6E5566), NSColor(hex: 0xD6C6D0)), x: pad + 14, y: y + 8, width: inner - 28, draw: draw)
                y += 42
            } else {
                drawLine(footer, .systemFont(ofSize: 12), .secondaryLabelColor, x: pad, y: y, width: inner, draw: draw)
                y += 22
            }
        }
        return y + 12
    }

    /// A row's marker: the chat's own pixel cat with its skin, or a coloured dot when the row has no chat
    private func drawRowMarker(_ row: BriefRow, x: CGFloat, y: CGFloat) {
        if row.kiro {
            drawKiroGhostShape(in: NSRect(x: x + 1, y: y + 1, width: 16, height: 18), body: kiroTeal, eyes: .white)
        } else if let id = row.chatID {
            let look = chatLooks[id] ?? ChatLook()
            drawCatAvatar(chatSkin(id: id, look: look), look: look, in: NSRect(x: x, y: y + 1, width: 18, height: 18), resting: false)
        } else {
            row.dot.setFill()
            NSBezierPath(ovalIn: NSRect(x: x, y: y + 6, width: 8, height: 8)).fill()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover(self)
    }

    /// A blue text link on the right of a schedule row, such as Undo
    private func briefLink(_ text: String, action: AutomationAction, key: String, rightEdge: CGFloat, y: CGFloat, draw: Bool) {
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let w = drawLine(text, font, .labelColor, x: 0, y: 0, width: 0, draw: false) + 2
        drawLine(text, font, .linkColor, x: rightEdge - w, y: y, width: w, align: .right, draw: draw)
        actionHits.append((NSRect(x: rightEdge - w - 6, y: y - 3, width: w + 12, height: 22), action, key))
    }
    // Underlines the session under the pointer, so it reads as a link; a schedule row also shows its icons
    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = latestHits.firstIndex { $0.0.contains(point) }
        let scheduled = scheduleItems.first { $0.0.contains(point) }?.1
        if row != hovered || scheduled != scheduleHover {
            hovered = row
            scheduleHover = scheduled
            needsDisplay = true
        }
    }
    override func mouseExited(with event: NSEvent) {
        hovered = nil
        scheduleHover = nil
        needsDisplay = true
    }

    // The cross closes the card; a session row opens that real chat in Claude; nothing else closes it
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if closeRect.insetBy(dx: -6, dy: -6).contains(point) { onClose?(); return }
        if pinRect.insetBy(dx: -6, dy: -6).contains(point) { onPin?(); return }
        if let hit = actionHits.first(where: { $0.0.contains(point) }) { onAction?(hit.1, hit.2); return }
        if allChatsRect.contains(point) { onAllChats?(); return }
        if quotaToggleRect.contains(point) { onToggleQuota?(); return }
        if let hit = latestHits.first(where: { $0.0.contains(point) }) { openChat(hit.1); return }
        if let hit = scheduleItems.first(where: { $0.0.contains(point) }), let link = hit.2 { openChat(link) }
    }
}

/// Her chat list, laid out like the mock: a summary, the two limits as cards, and each chat as a box under the group it
/// belongs to, with Allow and Deny under the chat that waits for you
final class ChatListView: NSView {
    /// Wide enough that names, news and buttons fit on one line each, with no sideways scrolling
    static let width: CGFloat = 520
    static let titleFont = NSFont.systemFont(ofSize: 14, weight: .medium)
    /// The blue for running text and its chip: deep on light glass, bright on dark glass
    static let runningInk = adaptiveColor(NSColor(hex: 0x0A4FA8), NSColor(hex: 0x9CC9FF))
    /// The orange for a chat that is working now, like the reference's "Drafting"
    static let workingInk = adaptiveColor(NSColor(hex: 0xC4500A), NSColor(hex: 0xFFA94D))
    static let runningChip = adaptiveColor(NSColor(hex: 0x0A6CF0).withAlphaComponent(0.14), NSColor(hex: 0x0A6CF0).withAlphaComponent(0.3))
    /// Each chat sits on a faint glass card, with a light edge
    static let glassCard = adaptiveColor(NSColor.white.withAlphaComponent(0.42), NSColor.white.withAlphaComponent(0.09))
    static let glassEdge = adaptiveColor(NSColor.white.withAlphaComponent(0.7), NSColor.white.withAlphaComponent(0.16))
    /// Room on the right for the scrollbar, so it never covers the text
    static let gutter: CGFloat = 22
    static let groups: [(heading: String, color: NSColor)] = [
        ("Running now", runningInk),
        ("", Status.needsInput.color), // no heading: each box says "Needs you" itself
        ("Finished", Status.ready.color),
        ("Resting", .secondaryLabelColor),
    ]

    var chats: [Chat] = []
    var usage: Usage?
    /// Which app she is connected to. The other one's usage card is left out
    var host: CompanionHost = .claude
    /// Cursor's included usage for this cycle, when it has been read
    var cursor: CursorUsage?
    var power: PowerReading?
    var wattHours: Double = 0
    var title = "Mochi"
    var titleColor: NSColor = .labelColor
    var subtitle = ""
    var footer: String?
    /// The running and the last finished session, as lines under the heading
    var activityLines: [(String, NSColor)] = []
    /// The chats whose older news is open, by id
    var expanded = Set<String>()
    /// When each running chat was first seen running, for its timer
    var runningSince: [String: Date] = [:]
    /// The countdowns started from a mochi:// link, by chat
    var countdowns: [String: ChatTimer] = [:]
    var onAnswer: ((Chat, String) -> Void)?
    /// Asked when the list must be sized again, such as after "Show earlier"
    var onRelayout: (() -> Void)?

    enum Hit { case open(String), answer(Chat, String), expand(String), skin(Chat) }
    /// Asked to open the skin editor for a chat
    var onEditSkin: ((Chat) -> Void)?
    /// Where each click goes, in drawing order; the last one under the pointer wins, so a button beats the box around it
    private var hits: [(rect: NSRect, hit: Hit)] = []

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The height the list needs, measured the same way it is drawn
    func fittingHeight() -> CGFloat { render(draw: false) }

    override func draw(_ dirtyRect: NSRect) { render(draw: true) }

    @discardableResult
    private func render(draw: Bool) -> CGFloat {
        hits = []
        let pad: CGFloat = 14
        let inner = Self.width - pad - Self.gutter
        var y: CGFloat = 14

        // Her name, and the open chats and notes beside it
        label(title, .systemFont(ofSize: 15, weight: .medium), titleColor, x: pad, y: y, width: inner * 0.6, draw: draw)
        label(subtitle, .systemFont(ofSize: 13), .secondaryLabelColor, x: pad, y: y + 2, width: inner, align: .right, draw: draw)
        y += 28

        // Which session is running now, and which one finished last
        for (text, color) in activityLines {
            label(text, .systemFont(ofSize: 13, weight: .medium), color, x: pad, y: y, width: inner, draw: draw)
            y += 21
        }
        y += 6

        if chats.isEmpty {
            label("Start a Claude or Cursor chat and I'll tell you how it goes!", .systemFont(ofSize: 13), .secondaryLabelColor,
                  x: pad, y: y, width: inner, draw: draw)
            y += 22
        }

        // Each group in turn, most urgent first, then the most recent
        let ordered = chats.sorted {
            if $0.isOpen != $1.isOpen { return $0.isOpen }
            if $0.isRecent != $1.isRecent { return $0.isRecent }
            if $0.status.urgency != $1.status.urgency { return $0.status.urgency > $1.status.urgency }
            return $0.updatedAt > $1.updatedAt
        }
        for (index, group) in Self.groups.enumerated() {
            var members = ordered.filter { listGroup($0.status) == index }
            // Finished shows only the latest few, so older ones do not crowd the list
            if index == 2 { members = recentFirst(members, updated: \.updatedAt, limit: finishedLimit) }
            // Running now is always there, at the top, even when nothing is running
            guard !members.isEmpty || groupAlwaysShown(index) else { continue }
            y += 8
            if !group.heading.isEmpty {
                let headingFont = NSFont.systemFont(ofSize: 13, weight: .medium)
                if index == 0 {
                    let width = label(group.heading, headingFont, group.color, x: pad, y: y, width: inner, draw: false)
                    if draw {
                        Self.runningChip.setFill()
                        NSBezierPath(roundedRect: NSRect(x: pad, y: y - 2, width: width + 16, height: 22), xRadius: 8, yRadius: 8).fill()
                    }
                    label(group.heading, headingFont, group.color, x: pad + 8, y: y, width: inner, draw: draw)
                } else {
                    label(group.heading, headingFont, group.color, x: pad, y: y, width: inner, draw: draw)
                }
                y += 24
            }
            if members.isEmpty {
                label("Nothing running right now", .systemFont(ofSize: 13), .secondaryLabelColor, x: pad, y: y, width: inner, draw: draw)
                y += 24
            }
            for chat in members {
                y = box(chat, accent: group.color, top: y, pad: pad, inner: inner, draw: draw)
            }
        }

        // The connected app's limits, then power
        if usage != nil || cursor != nil || power != nil { y += 6 }
        if host == .cursor, let cursor {
            y = drawUsageMeterRow(name: "Cursor", percent: cursor.percent, time: Usage.until(cursor.resets) ?? "",
                                  color: Usage.color(cursor.percent), x: pad, y: y, width: inner, draw: draw) + 6
        } else if let usage {
            y = drawUsageMeterRow(name: "5-hour", percent: usage.fiveHour, time: Usage.until(usage.fiveHourResets) ?? "",
                                  color: Usage.color(usage.fiveHour), x: pad, y: y, width: inner, draw: draw) + 6
            y = drawUsageMeterRow(name: "Week", percent: usage.week, time: Usage.until(usage.weekResets) ?? "",
                                  color: Usage.color(usage.week), x: pad, y: y, width: inner, draw: draw) + 6
        }
        if let power {
            y = drawUsageMeterRow(name: "Power", percent: power.percent, time: power.minutes.map(powerClock) ?? "",
                                  color: Usage.color(100 - power.percent), x: pad, y: y, width: inner, draw: draw) + 6
        }
        if let usage, let back = usage.backText {
            label("⏳ \(back)", .systemFont(ofSize: 13, weight: .medium), Usage.color(100), x: pad, y: y, width: inner, draw: draw)
            y += 22
        }

        if let footer {
            y += 8
            label(footer, .systemFont(ofSize: 13), .secondaryLabelColor, x: pad, y: y, width: inner, align: .center, draw: draw)
            y += 22
        }
        return y + 10
    }

    /// One chat: its name, state and time, its latest news, and Allow and Deny when it waits for you.
    /// Returns the bottom edge of the box
    /// One chat on a glass card. It is measured first, so the card sits under the text, then drawn
    private func box(_ chat: Chat, accent: NSColor, top: CGFloat, pad: CGFloat, inner: CGFloat, draw: Bool) -> CGFloat {
        if draw {
            let saved = hits
            let bottom = layoutBox(chat, accent: accent, top: top, pad: pad, inner: inner, draw: false)
            hits = saved
            // An inbox row: a hairline under it, starting at the text
            NSColor.labelColor.withAlphaComponent(0.1).setFill()
            NSRect(x: pad + 62, y: bottom - 0.5, width: inner - 62 - 10, height: 0.5).fill()
        }
        return layoutBox(chat, accent: accent, top: top, pad: pad, inner: inner, draw: draw)
    }

    private func layoutBox(_ chat: Chat, accent: NSColor, top: CGFloat, pad: CGFloat, inner: CGFloat, draw: Bool) -> CGFloat {
        let boxIndex = hits.count
        let contentRight = pad + inner - 10
        let textX = pad + 62
        let textWidth = contentRight - textX
        var cy = top + 10

        // Her pixel cat on the left, then the name with the time at the right, like an inbox row
        if draw {
            let look = chatLooks[chat.id] ?? ChatLook()
            drawCatAvatar(chatSkin(id: chat.id, look: look), look: look, in: NSRect(x: pad + 10, y: top + 10, width: 40, height: 40),
                          resting: !chat.isOpen || chat.status == .idle)
        }
        // Clicking her cat opens the skin editor for this chat
        hits.append((rect: NSRect(x: pad + 8, y: top + 8, width: 44, height: 44), hit: .skin(chat)))
        let timeText = ago(chat.updatedAt)
        let timeWidth = label(timeText, .systemFont(ofSize: 13), .secondaryLabelColor, x: contentRight - 120, y: cy, width: 120, align: .right, draw: draw)
        label(chat.title, .systemFont(ofSize: 15, weight: .semibold), .labelColor, x: textX, y: cy, width: max(40, textWidth - timeWidth - 10), draw: draw)
        cy += 22

        // The state under the name: orange while it works, rose when it needs you; an Auto chat says so
        let auto = chat.isOpen && chat.mode == "auto"
        if chat.isOpen, chat.status == .running || chat.status == .needsInput || auto {
            let word = chat.status == .running ? "✦ Working…" : chat.status == .needsInput ? "Needs you" : "Ready"
            let colour = chat.status == .running ? Self.workingInk : chat.status == .needsInput ? Status.needsInput.color : NSColor.secondaryLabelColor
            let source = chat.host == .cursor ? "Cursor · " : ""
            label(source + (auto ? "Auto · " : "") + word, .systemFont(ofSize: 13, weight: .medium), colour, x: textX, y: cy, width: textWidth, draw: draw)
            cy += 20
        }

        // A countdown you started: the minutes left, and a bar that fills to the end
        if let countdown = countdowns[chat.id] {
            let total = countdown.end.timeIntervalSince(countdown.start)
            let left = countdown.end.timeIntervalSinceNow
            let text = left > 0 ? "Countdown: \(Int(ceil(left / 60))) min left" : "Countdown: time\'s up"
            label(text, .systemFont(ofSize: 12, weight: .medium), Self.runningInk, x: textX, y: cy, width: textWidth, draw: draw)
            cy += 19
            if draw, total > 0 {
                let track = NSRect(x: textX, y: cy + 2, width: textWidth, height: 4)
                NSColor.labelColor.withAlphaComponent(0.1).setFill()
                NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
                Self.runningInk.setFill()
                let done = min(1, max(0, 1 - left / total))
                NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: track.width * CGFloat(done), height: 4), xRadius: 2, yRadius: 2).fill()
            }
            cy += 12
        }

        // A running chat: how long it has run, and how much of its estimate is used
        if chat.isOpen, chat.status == .running, let started = runningSince[chat.id] {
            let elapsed = Int(Date().timeIntervalSince(started))
            let estimate = taskEstimate(chat.log)
            label(taskTimerText(elapsed: elapsed, estimate: estimate), .systemFont(ofSize: 12, weight: .medium), Self.runningInk,
                  x: textX, y: cy, width: textWidth, draw: draw)
            cy += 19
            if draw {
                let track = NSRect(x: textX, y: cy + 2, width: textWidth, height: 4)
                NSColor.labelColor.withAlphaComponent(0.1).setFill()
                NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
                Self.runningInk.setFill()
                let filled = track.width * CGFloat(taskProgress(elapsed: elapsed, estimate: estimate))
                NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: filled, height: 4), xRadius: 2, yRadius: 2).fill()
            }
            cy += 12
        }

        if chat.status == .needsInput, !chat.waiting.isEmpty {
            label(clip(chat.waiting, 90), .systemFont(ofSize: 14), .labelColor, x: textX, y: cy, width: textWidth, draw: draw)
            cy += 22
        }

        // Only the latest news unless the chat is expanded
        let latest = chat.log.sorted { ($0.at ?? 0) > ($1.at ?? 0) }
        let expandedNow = expanded.contains(chat.id)
        if latest.isEmpty {
            label("Nothing yet", .systemFont(ofSize: 13), .secondaryLabelColor, x: textX, y: cy, width: textWidth, draw: draw)
            cy += 20
        }
        for event in latest.prefix(listShownEvents(total: latest.count, expanded: expandedNow)) {
            let took = event.seconds.map { " · \($0)s" } ?? ""
            label("\(icons[event.kind] ?? "•") \(clip(event.summary, 70))\(took) · \(ago(event.at))",
                  .systemFont(ofSize: 13), .secondaryLabelColor, x: textX, y: cy, width: textWidth, draw: draw)
            cy += 20
        }
        if latest.count > 1 {
            let more = expandedNow ? "Show less" : "Show \(latest.count - 1) earlier"
            let width = label(more, .systemFont(ofSize: 13, weight: .medium), Self.runningInk,
                              x: textX, y: cy, width: textWidth, draw: draw)
            hits.append((rect: NSRect(x: textX, y: cy, width: width + 4, height: 20), hit: .expand(chat.id)))
            cy += 20
        }

        // Allow and Deny under the chat that waits for you
        if chat.isOpen, chat.status == .needsInput, !chat.requestId.isEmpty {
            cy += 4
            let deny = NSRect(x: contentRight - 120 - 6 - 84, y: cy, width: 84, height: 24)
            let allow = NSRect(x: contentRight - 120, y: cy, width: 120, height: 24)
            button(deny, "Deny ⌃⌥2", filled: false, draw: draw)
            button(allow, "Allow once ⌃⌥1", filled: true, draw: draw)
            hits.append((rect: deny, hit: .answer(chat, "deny")))
            hits.append((rect: allow, hit: .answer(chat, "allow")))
            cy += 30
        }
        cy += 6

        // The whole box opens the chat, and the rounded border goes around it
        let box = NSRect(x: pad, y: top, width: inner, height: cy - top)
        if let link = chat.link { hits.insert((rect: box, hit: .open(link)), at: boxIndex) }
        return box.maxY
    }

    private func button(_ rect: NSRect, _ title: String, filled: Bool, draw: Bool) {
        drawButton(rect, title, filled: filled, draw: draw)
    }

    private func label(_ text: String, _ font: NSFont, _ color: NSColor, x: CGFloat, y: CGFloat, width: CGFloat,
                       align: NSTextAlignment = .left, draw: Bool) -> CGFloat {
        drawLine(text, font, color, x: x, y: y, width: width, align: align, draw: draw)
    }

    // Clicks: a button or "Show earlier" first, then the chat's box, and anywhere else closes the list
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = hits.last(where: { $0.rect.contains(point) })?.hit else {
            window?.orderOut(nil)
            return
        }
        switch hit {
        case .open(let link):
            openChat(link)
            window?.orderOut(nil)
        case .answer(let chat, let decision):
            onAnswer?(chat, decision)
            window?.orderOut(nil)
        case .expand(let id):
            if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
            onRelayout?()
        case .skin(let chat):
            onEditSkin?(chat)
        }
    }
}

/// The skin editor for one chat: a big preview, then shell, hat, eyewear and extras to pick from
final class SkinEditorView: NSView {
    static let size = NSSize(width: 380, height: 640)
    private let chatID: String
    private let chatTitle: String
    var onChange: (() -> Void)?
    var onClose: (() -> Void)?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    enum Action { case shell(Int), hat(Int), eyewear(Int), extra(Int), surprise, done }
    private var hits: [(NSRect, Action)] = []
    private var look: ChatLook { chatLooks[chatID] ?? ChatLook() }

    init(chatID: String, title: String) {
        self.chatID = chatID
        self.chatTitle = title
        super.init(frame: NSRect(origin: .zero, size: Self.size))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private static let accent = NSColor(hex: 0xE8651A)
    private static let tile = adaptiveColor(NSColor.white.withAlphaComponent(0.55), NSColor.white.withAlphaComponent(0.1))

    override func draw(_ dirtyRect: NSRect) {
        hits = []
        let pad: CGFloat = 22
        let inner = Self.size.width - pad * 2
        drawLine("Chat skin", .systemFont(ofSize: 15, weight: .semibold), .labelColor, x: pad, y: 18, width: inner, align: .center, draw: true)

        // The big preview
        let card = NSRect(x: pad, y: 52, width: inner, height: 150)
        Self.tile.setFill()
        NSBezierPath(roundedRect: card, xRadius: 20, yRadius: 20).fill()
        drawCatAvatar(chatSkin(id: chatID, look: look), look: look, in: NSRect(x: card.midX - 55, y: card.minY + 20, width: 110, height: 110), resting: false)
        drawLine(chatTitle, .systemFont(ofSize: 18, weight: .semibold), .labelColor, x: pad, y: 212, width: inner, align: .center, draw: true)

        // Shell colours: the chat's own first, then the ten colours
        drawLine("Shell", .systemFont(ofSize: 13, weight: .medium), .secondaryLabelColor, x: pad, y: 250, width: inner, draw: true)
        let base = chatSkin(id: chatID, look: ChatLook()).face
        let colours = [base] + shellColours.map { NSColor(hex: $0.hex) }
        let step = inner / CGFloat(colours.count)
        for (i, colour) in colours.enumerated() {
            let rect = NSRect(x: pad + CGFloat(i) * step + (step - 22) / 2, y: 274, width: 22, height: 22)
            colour.setFill()
            NSBezierPath(ovalIn: rect).fill()
            if look.shell == i - 1 { ring(NSBezierPath(ovalIn: rect.insetBy(dx: -3, dy: -3))) }
            hits.append((rect.insetBy(dx: -3, dy: -3), .shell(i - 1)))
        }

        optionRow("Hat", names: hatNames, selected: look.hat, top: 316, pad: pad, inner: inner,
                  variant: { ChatLook(shell: self.look.shell, hat: $0) }, action: { .hat($0) })
        optionRow("Eyewear", names: eyewearNames, selected: look.eyewear, top: 408, pad: pad, inner: inner,
                  variant: { ChatLook(shell: self.look.shell, eyewear: $0) }, action: { .eyewear($0) })
        optionRow("Extras", names: extraNames, selected: look.extra, top: 500, pad: pad, inner: inner,
                  variant: { ChatLook(shell: self.look.shell, extra: $0) }, action: { .extra($0) })

        let surprise = NSRect(x: pad, y: 596, width: inner - 96, height: 32)
        let done = NSRect(x: pad + inner - 88, y: 596, width: 88, height: 32)
        drawButton(surprise, "Surprise me", filled: false, draw: true)
        drawButton(done, "Done", filled: true, draw: true)
        hits.append((surprise, .surprise))
        hits.append((done, .done))
    }

    private func ring(_ path: NSBezierPath) {
        Self.accent.setStroke()
        path.lineWidth = 2
        path.stroke()
    }

    /// A row of tiles, each showing her cat with that one piece on
    private func optionRow(_ heading: String, names: [String], selected: Int, top: CGFloat, pad: CGFloat, inner: CGFloat,
                           variant: (Int) -> ChatLook, action: (Int) -> Action) {
        drawLine(heading, .systemFont(ofSize: 13, weight: .medium), .secondaryLabelColor, x: pad, y: top, width: inner, draw: true)
        let gap: CGFloat = 8
        let width = (inner - gap * CGFloat(names.count - 1)) / CGFloat(names.count)
        for i in names.indices {
            let rect = NSRect(x: pad + CGFloat(i) * (width + gap), y: top + 24, width: width, height: 56)
            Self.tile.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12).fill()
            if i == 0 {
                drawLine("None", .systemFont(ofSize: 12), .secondaryLabelColor, x: rect.minX, y: rect.midY - 8, width: rect.width, align: .center, draw: true)
            } else {
                let look = variant(i)
                drawCatAvatar(chatSkin(id: chatID, look: look), look: look, in: NSRect(x: rect.midX - 20, y: rect.midY - 20, width: 40, height: 40), resting: false)
            }
            if i == selected { ring(NSBezierPath(roundedRect: rect.insetBy(dx: -1, dy: -1), xRadius: 13, yRadius: 13)) }
            hits.append((rect, action(i)))
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let action = hits.last(where: { $0.0.contains(point) })?.1 else { return }
        var now = look
        switch action {
        case .shell(let i): now.shell = i
        case .hat(let i): now.hat = i
        case .eyewear(let i): now.eyewear = i
        case .extra(let i): now.extra = i
        case .surprise: now = randomChatLook(seed: Int.random(in: 0..<1_000_000))
        case .done: onClose?(); return
        }
        chatLooks[chatID] = now == ChatLook() ? nil : now
        saveChatLooks(chatLooks)
        needsDisplay = true
        onChange?()
    }
}

final class BubbleFrame: NSView {
    var accent: NSColor = .systemBlue
    let scroll = NSScrollView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.autoresizingMask = [.width, .height]
        scroll.frame = bounds.insetBy(dx: 4, dy: 4)
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // Nothing to draw: the Liquid Glass behind is the box
}

func floatingPanel(size: NSSize) -> NSPanel {
    let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    panel.hidesOnDeactivate = false
    return panel
}

// MARK: - Notification cards beside Mochi

/// One notification beside Mochi: a coloured edge, a bold title, one line of
/// detail, and a small ✕. Clicking the card opens the chat; the ✕ just closes it.
/// Where a card's title starts: after the chat's pixel cat, or its colour dot, or at the edge when it has neither
func cardTitleX(hasCat: Bool, hasDot: Bool) -> CGFloat { hasCat ? 46 : hasDot ? 34 : 22 }

/// Draws the cat a chat wears, in a square, for the cards
func drawChatCat(_ id: String, in rect: NSRect) {
    let look = chatLooks[id] ?? ChatLook()
    drawCatAvatar(chatSkin(id: id, look: look), look: look, in: rect, resting: false)
}

final class CardView: NSView {
    let title: String
    let body: String
    let accent: NSColor
    var onOpen: (() -> Void)?
    var onClose: (() -> Void)?
    /// Whether the pointer is over the card, so its title shows it can be opened
    var hovering = false
    /// The chat's own colour, as a dot before the title; usage cards have none
    var dot: NSColor?
    /// The chat whose cat, with its skin, shows before the title
    var chatID: String?
    override var isFlipped: Bool { true }

    static let size = NSSize(width: 300, height: 56)
    static let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    static let bodyFont = NSFont.systemFont(ofSize: 11.5)

    init(title: String, body: String, accent: NSColor) {
        self.title = title
        self.body = body
        self.accent = accent
        super.init(frame: NSRect(origin: .zero, size: Self.size))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var closeBox: NSRect { NSRect(x: bounds.width - 28, y: 8, width: 18, height: 18) }

    override func draw(_ dirtyRect: NSRect) {
        // The Liquid Glass behind draws the card itself; no coloured bar is drawn on the edge

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let titleX = cardTitleX(hasCat: chatID != nil, hasDot: dot != nil)
        if let chatID { drawChatCat(chatID, in: NSRect(x: 14, y: 14, width: 26, height: 26)) } else if let dot { drawDot(dot, at: NSPoint(x: 26, y: 19)) }
        NSAttributedString(string: title, attributes: [
            .font: Self.titleFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
        ]).draw(in: NSRect(x: titleX, y: 10, width: bounds.width - 30 - titleX, height: 18))
        if hovering {
            let width = min(NSAttributedString(string: title, attributes: [.font: Self.titleFont]).size().width, bounds.width - 30 - titleX)
            underline(from: titleX, width: width, y: 27, color: NSColor.labelColor)
        }
        NSAttributedString(string: body, attributes: [
            .font: Self.bodyFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style,
        ]).draw(in: NSRect(x: titleX, y: 29, width: bounds.width - 12 - titleX, height: 17))
        NSAttributedString(string: "✕", attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.tertiaryLabelColor,
        ]).draw(at: NSPoint(x: closeBox.minX + 4, y: closeBox.minY + 2))
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if closeBox.contains(point) { onClose?() } else { onOpen?() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover(self)
    }

    override func mouseEntered(with event: NSEvent) { setHovering(true) }
    override func mouseExited(with event: NSEvent) { setHovering(false) }
    override func mouseMoved(with event: NSEvent) { setHovering(true) }

    private func setHovering(_ on: Bool) {
        guard hovering != on else { return }
        hovering = on
        needsDisplay = true
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A chat waiting for your OK, with Allow and Deny under it. It stays until you answer, its time runs out,
/// or the chat moves on. Clicking the title opens the chat to read it first.
/// The question on an approval card, the way Claude's own dialog asks it: "Allow garden to run a command?"
func approvalQuestion(chat: String, waiting: String) -> String {
    let action: String
    if waiting.hasPrefix("Run: ") { action = "run a command" }
    else if waiting.hasPrefix("Edit ") { action = "edit " + waiting.dropFirst(5) }
    else if waiting.hasPrefix("Open ") { action = "open " + waiting.dropFirst(5) }
    else if waiting.hasPrefix("Use ") { action = "use " + waiting.dropFirst(4) }
    else if waiting.isEmpty { action = "go ahead" }
    else { action = waiting.prefix(1).lowercased() + waiting.dropFirst() }
    return "Allow \(chat) to \(action)?"
}

/// A chat waiting for your OK, laid out like Claude's own permission dialog: the question, a line under it,
/// the whole command in a box, then Deny and Allow once with their keys. It stays until you answer, its time
/// runs out, or the chat moves on. Clicking anywhere else on it opens the chat to read it first.
final class ApprovalView: NSView {
    let title: String
    /// The line under the question: the countdown while the card can still be answered
    var subtitle: String
    let body: String
    let accent: NSColor
    var onOpen: (() -> Void)?
    var onClose: (() -> Void)?
    /// "allow" or "deny"
    var onAnswer: ((String) -> Void)?
    /// The chat's own colour, as a dot before the title
    var dot: NSColor?
    /// The chat whose cat, with its skin, shows before the question
    var chatID: String?
    override var isFlipped: Bool { true }

    static let size = NSSize(width: 420, height: 214)
    private static let allowColor = NSColor(hex: 0x2F9E44)
    private var denyBox: NSRect { NSRect(x: 22, y: 172, width: 150, height: 28) }
    private var allowBox: NSRect { NSRect(x: bounds.width - 22 - 170, y: 172, width: 170, height: 28) }
    private var closeBox: NSRect { NSRect(x: bounds.width - 28, y: 10, width: 18, height: 18) }

    /// Whether this chat can switch modes; only then does the card list the mode keys
    let offersModes: Bool

    init(title: String, subtitle: String, body: String, accent: NSColor, offersModes: Bool = true) {
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.accent = accent
        self.offersModes = offersModes
        super.init(frame: NSRect(origin: .zero, size: Self.size))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {

        // The question, in up to two lines, then a line under it
        let wrap = NSMutableParagraphStyle()
        wrap.lineBreakMode = .byWordWrapping
        let titleX = cardTitleX(hasCat: chatID != nil, hasDot: dot != nil)
        if let chatID { drawChatCat(chatID, in: NSRect(x: 14, y: 14, width: 28, height: 28)) } else if let dot { drawDot(dot, at: NSPoint(x: 27, y: 21)) }
        NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .semibold), .foregroundColor: NSColor.labelColor, .paragraphStyle: wrap,
        ]).draw(in: NSRect(x: titleX, y: 12, width: bounds.width - 34 - titleX, height: 36))
        NSAttributedString(string: subtitle, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: wrap,
        ]).draw(in: NSRect(x: 22, y: 50, width: bounds.width - 44, height: 16))

        // The whole command or path, in a box, as Claude's dialog shows it
        let code = NSRect(x: 22, y: 74, width: bounds.width - 44, height: 66)
        NSColor.labelColor.withAlphaComponent(0.07).setFill()
        NSBezierPath(roundedRect: code, xRadius: 8, yRadius: 8).fill()
        let charWrap = NSMutableParagraphStyle()
        charWrap.lineBreakMode = .byCharWrapping
        NSAttributedString(string: body, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular), .foregroundColor: NSColor.labelColor,
            .paragraphStyle: charWrap,
        ]).draw(in: code.insetBy(dx: 10, dy: 8))

        // The two mode answers, only in a chat whose plugin can switch modes: otherwise they would do nothing
        if offersModes {
            NSAttributedString(string: "⌃⌥3 allow and accept edits   ·   ⌃⌥4 allow and switch to Auto", attributes: [
                .font: NSFont.systemFont(ofSize: 10.5), .foregroundColor: NSColor.tertiaryLabelColor,
            ]).draw(at: NSPoint(x: 22, y: 148))
        }

        // Deny on the left, Allow once on the right, each with its key in a small chip
        drawButton(denyBox, "Deny", key: "⌃⌥2", fill: NSColor.labelColor.withAlphaComponent(0.08), outline: nil)
        drawButton(allowBox, "Allow once", key: "⌃⌥1", fill: Self.allowColor.withAlphaComponent(0.12), outline: Self.allowColor)

        NSAttributedString(string: "✕", attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.tertiaryLabelColor,
        ]).draw(at: NSPoint(x: closeBox.minX + 4, y: closeBox.minY + 2))
    }

    private func drawButton(_ box: NSRect, _ word: String, key: String, fill: NSColor, outline: NSColor?) {
        let shape = NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8)
        fill.setFill()
        shape.fill()
        if let outline {
            outline.setStroke()
            shape.lineWidth = 1.5
            shape.stroke()
        }
        let label = NSAttributedString(string: word, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: NSColor.labelColor,
        ])
        let size = label.size()
        label.draw(at: NSPoint(x: box.minX + 12, y: box.midY - size.height / 2))
        let chipText = NSAttributedString(string: key, attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor,
        ])
        let chipSize = chipText.size()
        let chip = NSRect(x: box.maxX - chipSize.width - 18, y: box.midY - 9, width: chipSize.width + 10, height: 18)
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: chip, xRadius: 4, yRadius: 4).fill()
        chipText.draw(at: NSPoint(x: chip.minX + 5, y: chip.midY - chipSize.height / 2))
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if closeBox.contains(point) { onClose?() }
        else if allowBox.contains(point) { onAnswer?("allow") }
        else if denyBox.contains(point) { onAnswer?("deny") }
        else { onOpen?() }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - This week: what happened each day, kept in ~/.claude/mochi/days.json

/// One chat's turns on one day
struct ChatDay: Codable {
    var title: String
    var turns: Int
    /// Seconds the chat spent working, and waiting for you, on this day, counted while Mochi was open
    var working: Int? = nil
    var waiting: Int? = nil
}

/// What happened on one day: turns finished, approvals you gave, the highest 5-hour usage, and each chat's turns
struct DayRecord: Codable {
    var turns = 0
    var allowed = 0
    var declined = 0
    var peak = 0
    var antigravityWorking = 0
    var chats: [String: ChatDay] = [:]

    init() {}

    /// Tolerant of missing keys, so a record written by an older Mochi still reads
    init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        turns = try saved.decodeIfPresent(Int.self, forKey: .turns) ?? 0
        allowed = try saved.decodeIfPresent(Int.self, forKey: .allowed) ?? 0
        declined = try saved.decodeIfPresent(Int.self, forKey: .declined) ?? 0
        peak = try saved.decodeIfPresent(Int.self, forKey: .peak) ?? 0
        antigravityWorking = try saved.decodeIfPresent(Int.self, forKey: .antigravityWorking) ?? 0
        chats = try saved.decodeIfPresent([String: ChatDay].self, forKey: .chats) ?? [:]
    }
}

/// Every recorded day, by its date ("2026-10-16")
typealias DayLog = [String: DayRecord]

let dayFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .current
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter
}()

/// The day a date falls on, in your time zone
func dayKey(_ date: Date) -> String { dayFormatter.string(from: date) }

/// The seven dates, Monday to Sunday, of the week that contains `date`
func weekDates(containing date: Date) -> [Date] {
    var calendar = Calendar.current
    calendar.firstWeekday = 2 // weeks start on Monday
    let start = calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? date
    return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
}

/// Counts one finished turn for a chat on a day
func recordTurn(_ log: inout DayLog, day: String, chatID: String, title: String) {
    var record = log[day] ?? DayRecord()
    record.turns += 1
    var chat = record.chats[chatID] ?? ChatDay(title: title, turns: 0)
    chat.title = title
    chat.turns += 1
    record.chats[chatID] = chat
    log[day] = record
}

/// Counts one second of a chat's time on its day: waiting for you, or working
func recordSecond(_ log: inout DayLog, day: String, chatID: String, title: String, waiting: Bool) {
    var record = log[day] ?? DayRecord()
    var chat = record.chats[chatID] ?? ChatDay(title: title, turns: 0)
    chat.title = title
    if waiting { chat.waiting = (chat.waiting ?? 0) + 1 } else { chat.working = (chat.working ?? 0) + 1 }
    record.chats[chatID] = chat
    log[day] = record
}

/// One agent Claude has run: its task, when it started, and when it last did something
struct AgentRun {
    let id: String
    let task: String
    let started: Date
    let lastActivity: Date
    /// The chat that started the agent: its session folder's name
    var session: String = ""
}

/// How long a run has gone on, in words: "42s", "4m 10s"
func elapsedText(_ seconds: Int) -> String {
    let seconds = max(0, seconds)
    return seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
}

/// One agent's line in the Agents box: how long it has run, and when it last did something
func agentLine(_ run: AgentRun, now: Date) -> String {
    "running \(elapsedText(Int(now.timeIntervalSince(run.started)))) · active \(elapsedText(Int(now.timeIntervalSince(run.lastActivity)))) ago"
}

/// Reads an agent's first line: the task it was given, and when that was. Nil if the line does not read
func agentTask(fromLine line: String) -> (task: String, at: Date)? {
    guard let data = line.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let message = object["message"] as? [String: Any],
          let stamp = object["timestamp"] as? String else { return nil }
    let text: String?
    if let plain = message["content"] as? String {
        text = plain
    } else if let parts = message["content"] as? [[String: Any]] {
        text = parts.compactMap { $0["text"] as? String }.first
    } else {
        text = nil
    }
    let format = ISO8601DateFormatter()
    format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard let text, let at = format.date(from: stamp) else { return nil }
    let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
    return (clip(firstLine, 60), at)
}

/// Whether an agent counts as running: it did something in the last two minutes
func agentActive(lastActivity: Date, now: Date) -> Bool {
    now.timeIntervalSince(lastActivity) < 120
}

/// Finds the agents Claude has run in the last six hours, newest first, from their own transcripts
func readAgents(now: Date, within: TimeInterval = 6 * 3600, limit: Int = 8) -> [AgentRun] {
    let fm = FileManager.default
    let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
    var runs: [AgentRun] = []
    for project in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
        for session in (try? fm.contentsOfDirectory(at: project, includingPropertiesForKeys: nil)) ?? [] {
            let folder = session.appendingPathComponent("subagents")
            let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files where file.pathExtension == "jsonl" {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                guard now.timeIntervalSince(modified) < within,
                      let handle = FileHandle(forReadingAtPath: file.path) else { continue }
                let head = String(data: handle.readData(ofLength: 8192), encoding: .utf8) ?? ""
                handle.closeFile()
                guard let firstLine = head.split(separator: "\n", maxSplits: 1).first,
                      let found = agentTask(fromLine: String(firstLine)) else { continue }
                let id = file.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "agent-", with: "")
                runs.append(AgentRun(id: id, task: found.task, started: found.at, lastActivity: modified, session: session.lastPathComponent))
            }
        }
    }
    return Array(runs.sorted { $0.lastActivity > $1.lastActivity }.prefix(limit))
}

/// Whether the wrap-up may show: from 6:00 PM on
func wrapUpDue(now: Date, calendar: Calendar = .current) -> Bool {
    calendar.component(.hour, from: now) >= 18
}

/// The brief due right now: "2026-10-22 AM" at 8:00 AM, "2026-10-22 PM" at 6:00 PM, once per slot. Nil otherwise
func briefSlot(now: Date, lastShown: String?, calendar: Calendar = .current) -> String? {
    // Due from 8 AM, and the wrap-up from 6 PM; each once a day, so a missed minute (asleep, paused) still shows it later
    let hour = calendar.component(.hour, from: now)
    guard hour >= 8 else { return nil }
    let slot = dayKey(now) + (hour >= 18 ? " PM" : " AM")
    return slot == lastShown ? nil : slot
}

/// One big number in a tile: its value, label, and the two colours it is drawn in
struct BriefStat { let value: String; let label: String; let ink: NSColor; let fill: NSColor }
/// A row with a coloured dot: a chat on the left and what it needs on the right
struct BriefRow { let left: String; let right: String; let dot: NSColor; var link: String? = nil; var chatID: String? = nil; var kiro = false
    /// A scheduled task's app, drawn as its mark, and the colour of its state on the right
    var app: AutomationApp? = nil
    var rightColor: NSColor? = nil
    /// For a scheduled task: what Hide remembers, and the Kiro Crew job to pause, resume or delete
    var key: String = ""
    var kiroJob: String? = nil
    var kiroPaused = false }
/// The width of a waiting chat's reason chip: its text at 12 points, with 8 points of room each side
func waitingChipWidth(_ reason: String) -> CGFloat {
    ceil((reason as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width) + 16
}
/// One day's bar in the week chart: total working time, split by host when both were active
struct BriefBar {
    let label: String
    let seconds: Int
    let claudeSeconds: Int
    let cursorSeconds: Int
    let isToday: Bool
    /// Kiro's share, drawn on top of Cursor's
    var kiroSeconds = 0
    /// Antigravity's share
    var antigravitySeconds = 0
}
/// A chat in the top list, with its working time today

/// Everything a brief card shows; the card draws whichever parts are filled
struct BriefContent {
    /// Drawn in the Duet look: cream, a large greeting, soft pastel tiles
    var duet = false
    var title = ""
    var date = ""
    var headline: (big: String, sub: String)?
    var stats: [BriefStat] = []
    /// The seven most recently active sessions, newest first
    var latest: [BriefRow] = []
    var lines: [(String, NSColor)] = []
    var week: [BriefBar] = []
    var footer: String?
    /// The morning brief's schedule for today, and the runs missed in the last day
    var schedule: [BriefRow] = []
    var missed: [BriefRow] = []
    /// The morning brief's agent runs from the last day, and how many agents and tasks you hid from Mochi
    var agentRuns: [BriefRow] = []
    var hiddenCount = 0
    /// The compact morning brief: what is running, what ran and what is to come today, in one list
    var compact = false
    var today: [BriefRow] = []
    /// The wrap-up's working and waiting time today, shown on the compact numbers line
    var workingToday: Int?
    var waitingToday = 0
    /// Live Antigravity quota tracker for Morning Brief & Daily Wrap-up
    var antigravityQuota: AntigravityUsage?
    var isEvening = false
}

/// A title for a compact row: no "Cursor ·" in front, since the badge says the app, and no stray "\\n"
func briefTitle(_ title: String) -> String {
    var text = title.hasPrefix("Cursor · ") ? String(title.dropFirst("Cursor · ".count)) : title
    text = text.replacingOccurrences(of: "\\n", with: " ").replacingOccurrences(of: "\n", with: " ")
    while text.contains("  ") { text = text.replacingOccurrences(of: "  ", with: " ") }
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? "Untitled" : trimmed
}

/// The most recently active sessions, newest first, up to the limit.
/// Claude and Cursor each keep at least one row when both have chats, so one app cannot hide the other.
func latestSessions(_ chats: [Chat], limit: Int = 7) -> [Chat] {
    let sorted = chats.sorted { $0.updatedAt > $1.updatedAt }
    let claude = sorted.filter { $0.host != .cursor }
    let cursor = sorted.filter { $0.host == .cursor }
    guard limit >= 2, !claude.isEmpty, !cursor.isEmpty else {
        return Array(sorted.prefix(limit))
    }
    var picked: [Chat] = []
    var i = 0, j = 0
    while picked.count < limit && (i < claude.count || j < cursor.count) {
        let slotsLeft = limit - picked.count
        let needCursor = j < cursor.count && !picked.contains(where: { $0.host == .cursor }) && slotsLeft == 1
        let needClaude = i < claude.count && !picked.contains(where: { $0.host != .cursor }) && slotsLeft == 1
        let takeCursor: Bool
        if needCursor { takeCursor = true }
        else if needClaude { takeCursor = false }
        else if i >= claude.count { takeCursor = true }
        else if j >= cursor.count { takeCursor = false }
        else { takeCursor = cursor[j].updatedAt >= claude[i].updatedAt }
        if takeCursor { picked.append(cursor[j]); j += 1 }
        else { picked.append(claude[i]); i += 1 }
    }
    return picked.sorted { $0.updatedAt > $1.updatedAt }
}

/// The morning brief ("morning") or the 6 PM wrap-up ("evening"): big numbers first, then what needs you, the week and the top chats
func briefContent(kind: String, chats: [Chat], log: DayLog, now: Date, offer: ResetOffer?, cursorByDay: [String: Int]? = nil, kiro: KiroBrief? = nil,
                  antigravity: AntigravityBrief? = nil, antigravityQuota: AntigravityUsage? = nil, automations: AutomationSnapshot? = nil, hiddenCount: Int = 0) -> BriefContent {
    // Duet's soft pastels: rose for what needs you, blue for what runs, sage for what is done
    // Light tints in Light mode, deep tints in Dark mode, so they follow the Mac's appearance
    let red = (ink: adaptiveColor(NSColor(hex: 0x7A4658), NSColor(hex: 0xF3C9D6)), fill: adaptiveColor(NSColor(hex: 0xF6D9D5), NSColor(hex: 0x4A2E36)))
    let blue = (ink: adaptiveColor(NSColor(hex: 0x3E5A70), NSColor(hex: 0xBCD6EA)), fill: adaptiveColor(NSColor(hex: 0xDCE8F2), NSColor(hex: 0x2A3A48)))
    let green = (ink: adaptiveColor(NSColor(hex: 0x4F6B3C), NSColor(hex: 0xC9E0B4)), fill: adaptiveColor(NSColor(hex: 0xE4EDD9), NSColor(hex: 0x2F3D28)))
    let plain = (ink: NSColor.labelColor, fill: adaptiveColor(NSColor(hex: 0xFFFFFF).withAlphaComponent(0.6), NSColor.white.withAlphaComponent(0.08)))
    func working(_ record: DayRecord) -> Int { record.chats.values.reduce(0) { $0 + ($1.working ?? 0) } }
    func waited(_ record: DayRecord) -> Int { record.chats.values.reduce(0) { $0 + ($1.waiting ?? 0) } }
    let day = DateFormatter()
    day.dateFormat = "EEE d MMM"
    var content = BriefContent()
    content.duet = true
    content.date = day.string(from: now)
    let waiting = chats.filter { $0.status == .needsInput }
    let running = chats.filter { $0.status == .running }
    if kind == "morning" {
        content.title = "Good morning."
        // Yesterday counts Claude, Cursor and Kiro the same way as the wrap-up. On a Monday it is last week's Sunday,
        // so Cursor's transcripts are read for the week that holds yesterday
        let yesterdayDate = now.addingTimeInterval(-86_400)
        let yesterdayKey = dayKey(yesterdayDate)
        let transcripts = cursorByDay ?? cursorTranscriptSecondsByDay(containing: yesterdayDate)
        let yesterday = dayWorkingTotal(on: yesterdayKey, log: log, cursorTranscripts: transcripts, kiroByDay: kiro?.secondsByDay, antigravityByDay: antigravity?.secondsByDay)
        let runningCount = running.count + (antigravity?.sessions.filter { $0.status == .running }.count ?? 0) + (kiro?.sessions.filter { $0.status == .running }.count ?? 0)
        content.stats = [
            BriefStat(value: "\(waiting.count)", label: "Waiting", ink: red.ink, fill: red.fill),
            BriefStat(value: "\(runningCount)", label: "Running", ink: blue.ink, fill: blue.fill),
            BriefStat(value: clockText(yesterday), label: "Yesterday", ink: green.ink, fill: green.fill),
        ]
    } else {
        content.title = "Today's wrap-up."
        let transcripts = cursorByDay ?? cursorTranscriptSecondsByDay(containing: now)
        let todayKey = dayKey(now)
        let today = log[todayKey] ?? DayRecord()
        let todayWorking = dayWorkingTotal(on: todayKey, log: log, cursorTranscripts: transcripts, kiroByDay: kiro?.secondsByDay, antigravityByDay: antigravity?.secondsByDay)
        content.headline = (clockText(todayWorking), "working today · \(clockText(waited(today))) waiting for you")
        content.workingToday = todayWorking
        content.waitingToday = waited(today)
        content.stats = [
            BriefStat(value: "\(today.turns)", label: "Finished", ink: plain.ink, fill: plain.fill),
            BriefStat(value: "\(today.allowed)", label: "Approvals", ink: plain.ink, fill: plain.fill),
        ]
        let names = DateFormatter()
        names.dateFormat = "EEE"
        content.week = weekDates(containing: now).map { date in
            let key = dayKey(date)
            let record = log[key] ?? DayRecord()
            let claude = dayWorking(record, host: .claude)
            let cursor = cursorWorking(on: key, log: log, transcriptTotals: transcripts)
            let kiroTime = kiro?.secondsByDay[key] ?? 0
            let agyTime = max(record.antigravityWorking, antigravity?.secondsByDay[key] ?? 0)
            return BriefBar(label: names.string(from: date), seconds: claude + cursor + kiroTime + agyTime,
                            claudeSeconds: claude, cursorSeconds: cursor, isToday: key == todayKey, kiroSeconds: kiroTime, antigravitySeconds: agyTime)
        }
    }
    if kind == "morning", let automations {
        func briefRow(_ row: AutomationRow, detail: Bool) -> BriefRow {
            let time = shortWhen(row.at, now: now)
            return BriefRow(left: clip(row.title, 26), right: detail ? "\(time) · \(row.right)" : row.right, dot: .clear,
                            link: row.link, app: row.app, rightColor: automationToneColor(row.tone),
                            key: row.key, kiroJob: row.kiroJob, kiroPaused: row.kiroPaused)
        }
        content.schedule = automations.today.prefix(6).map { briefRow($0, detail: true) }
        content.missed = automations.missed.prefix(3).map { briefRow($0, detail: true) }
        content.agentRuns = automations.agentRuns.prefix(5).map { row in
            var out = briefRow(row, detail: false)
            if row.tone == .running {
                out = BriefRow(left: out.left, right: (row.detail == "Cloud agent" ? "Cloud · running " : "Running · ") + row.right, dot: .clear,
                               link: row.link, app: row.app, rightColor: automationToneColor(.running), key: row.key)
            }
            return out
        }
        content.hiddenCount = hiddenCount
    }
    content.latest = latestSessions(chats).map { chat in
        BriefRow(left: clip(chat.title, 26), right: "\(listStateLabel(chat.status)) · \(ago(chat.updatedAt))", dot: chat.status.color, link: chat.link, chatID: chat.id)
    }
    if let kiro, !kiro.sessions.isEmpty {
        let others = latestSessions(chats).map { chat in
            (at: chat.updatedAt,
             row: BriefRow(left: clip(chat.title, 26), right: "\(listStateLabel(chat.status)) · \(ago(chat.updatedAt))", dot: chat.status.color, link: chat.link, chatID: chat.id),
             app: chat.host == .cursor ? 1 : 0)
        }
        content.latest = mergeLatestWithKiro(others, kiro: kiro.sessions)
    }
    if kind == "morning" || kind == "evening" {
        content.compact = true
        content.hiddenCount = hiddenCount
        content.antigravityQuota = antigravityQuota
        content.isEvening = (kind == "evening")
        content.today = compactToday(chats: chats, kiro: kiro, antigravity: antigravity, automations: automations, now: now)
        content.latest = compactLatest(chats: chats, kiro: kiro, antigravity: antigravity)
    }
    if let offer, let days = resetOfferDaysLeft(useBy: offer.useBy, now: now) {
        content.footer = "Reset offer: \(offer.count) left, \(days) day\(days == 1 ? "" : "s")"
    }
    return content
}

/// The compact brief's Today: what is running now (agents and chats, each once), then today's schedule in time order,
/// then runs missed yesterday and agents that finished in the last day
func compactToday(chats: [Chat], kiro: KiroBrief?, antigravity: AntigravityBrief? = nil, automations: AutomationSnapshot?, now: Date, limit: Int = 6) -> [BriefRow] {
    var rows: [BriefRow] = []
    var runningChats = chats.filter { $0.status == .running }
    for run in automations?.agentRuns ?? [] where run.tone == .running {
        rows.append(BriefRow(left: clip(briefTitle(run.title), 34), right: run.right, dot: .clear, link: run.link, app: run.app,
                             rightColor: automationToneColor(.running), key: run.key))
        // A Cursor agent working now is also a chat; it shows once, as the run
        if run.key.hasPrefix("cursor:agent:") {
            let id = "cursor-" + run.key.dropFirst("cursor:agent:".count)
            runningChats.removeAll { $0.id == id }
        }
    }
    for session in antigravity?.sessions ?? [] where session.status == .running {
        rows.append(BriefRow(left: clip(session.title, 34), right: "now", dot: .clear, link: "mochi-app://" + antigravityBundleID,
                             app: .antigravity, rightColor: automationToneColor(.running)))
    }
    for chat in runningChats {
        rows.append(BriefRow(left: clip(briefTitle(chat.title), 34), right: "now", dot: .clear, link: chat.link,
                             app: chat.host == .cursor ? .cursor : .claude, rightColor: automationToneColor(.running)))
    }
    for session in kiro?.sessions ?? [] where session.status == .running {
        rows.append(BriefRow(left: clip(session.title, 34), right: "now", dot: .clear, link: kiroSessionLink(session), app: .kiro,
                             rightColor: automationToneColor(.running)))
    }
    guard let automations else { return Array(rows.prefix(limit)) }
    let clock = DateFormatter()
    clock.timeStyle = .short
    clock.dateStyle = .none
    func scheduled(_ row: AutomationRow) -> BriefRow {
        let time = clock.string(from: row.at)
        let right: String
        switch row.tone {
        case .ok: right = time + " ✓"
        case .missed: right = time + " Missed"
        case .muted: right = "Paused"
        default: right = time
        }
        return BriefRow(left: clip(briefTitle(row.title), 34), right: right, dot: .clear, link: row.link, app: row.app,
                        rightColor: automationToneColor(row.tone), key: row.key, kiroJob: row.kiroJob, kiroPaused: row.kiroPaused)
    }
    rows += automations.today.map(scheduled)
    let dayStart = Calendar.current.startOfDay(for: now)
    rows += automations.missed.filter { $0.at < dayStart }.prefix(2).map { row in
        BriefRow(left: clip(briefTitle(row.title), 34), right: shortWhen(row.at, now: now) + " Missed", dot: .clear, link: row.link,
                 app: row.app, rightColor: automationToneColor(.missed), key: row.key, kiroJob: row.kiroJob, kiroPaused: row.kiroPaused)
    }
    rows += automations.agentRuns.filter { $0.tone != .running }.map { row in
        BriefRow(left: clip(briefTitle(row.title), 34), right: shortWhen(row.at, now: now) + " ✓", dot: .clear, link: row.link,
                 app: row.app, rightColor: automationToneColor(.ok), key: row.key)
    }
    return Array(rows.prefix(limit))
}

/// The compact brief's Latest: the chats you touched last that are not running, from Antigravity, Claude, Cursor and Kiro
func compactLatest(chats: [Chat], kiro: KiroBrief?, antigravity: AntigravityBrief? = nil, limit: Int = 4) -> [BriefRow] {
    let idle = chats.filter { $0.status != .running }
    var items: [(at: Double, row: BriefRow)] = latestSessions(idle, limit: limit).map { chat in
        (at: chat.updatedAt,
         row: BriefRow(left: clip(briefTitle(chat.title), 34), right: ago(chat.updatedAt), dot: chat.status.color, link: chat.link,
                       chatID: chat.id, app: chat.host == .cursor ? .cursor : .claude))
    }
    for session in (kiro?.sessions ?? []) where session.status != .running {
        let ms = session.updatedAt.timeIntervalSince1970 * 1000
        items.append((at: ms,
                      row: BriefRow(left: clip(briefTitle(session.title), 34), right: ago(ms), dot: .clear,
                                    link: kiroSessionLink(session), app: .kiro)))
    }
    for session in (antigravity?.sessions ?? []) where session.status != .running {
        let ms = session.updatedAt.timeIntervalSince1970 * 1000
        items.append((at: ms,
                      row: BriefRow(left: clip(briefTitle(session.title), 34), right: ago(ms), dot: .clear,
                                    link: "mochi-app://" + antigravityBundleID, app: .antigravity)))
    }
    return Array(items.sorted { $0.at > $1.at }.prefix(limit).map(\.row))
}

/// A time as words: "3h 40m", "22m", or "under a minute"
func clockText(_ seconds: Int) -> String {
    let minutes = seconds / 60
    if minutes < 1 { return seconds > 0 ? "under a minute" : "0m" }
    return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
}

/// Counts one answer you gave: allowed, or declined
func recordAnswer(_ log: inout DayLog, day: String, allowed: Bool) {
    var record = log[day] ?? DayRecord()
    if allowed { record.allowed += 1 } else { record.declined += 1 }
    log[day] = record
}

/// Keeps the highest 5-hour usage seen on a day. Returns true when that changed the record.
@discardableResult
func recordPeak(_ log: inout DayLog, day: String, percent: Int) -> Bool {
    var record = log[day] ?? DayRecord()
    guard percent > record.peak else { return false }
    record.peak = percent
    log[day] = record
    return true
}

/// The totals over some days, with the chats ordered by their turns
struct WeekTotals {
    var turns = 0
    var allowed = 0
    var declined = 0
    var chats: [(id: String, title: String, turns: Int)] = []
}

func weekTotals(_ log: DayLog, days: [String]) -> WeekTotals {
    var totals = WeekTotals()
    var perChat: [String: (title: String, turns: Int)] = [:]
    for key in days {
        guard let record = log[key] else { continue }
        totals.turns += record.turns
        totals.allowed += record.allowed
        totals.declined += record.declined
        for (id, chat) in record.chats {
            perChat[id] = (chat.title, (perChat[id]?.turns ?? 0) + chat.turns)
        }
    }
    totals.chats = perChat.map { (id: $0.key, title: $0.value.title, turns: $0.value.turns) }
        .sorted { $0.turns > $1.turns }
    return totals
}

let daysFile = mochiFolder.appendingPathComponent("days.json")

func readDayLog() -> DayLog {
    guard let data = try? Data(contentsOf: daysFile),
          let log = try? JSONDecoder().decode(DayLog.self, from: data) else { return [:] }
    return log
}

/// Writes the log, keeping the last 120 days so the file stays small
func writeDayLog(_ log: DayLog) {
    let cutoff = dayKey(Date().addingTimeInterval(-120 * 86_400))
    let kept = log.filter { $0.key >= cutoff }
    try? FileManager.default.createDirectory(at: mochiFolder, withIntermediateDirectories: true)
    if let data = try? JSONEncoder().encode(kept) { try? data.write(to: daysFile, options: .atomic) }
}

/// Twelve weeks of days, oldest first, each a Monday to Sunday. The last week is the one containing `now`.
func diaryWeeks(now: Date, weeks: Int = 12) -> [[Date]] {
    guard let monday = weekDates(containing: now).first else { return [] }
    var calendar = Calendar.current
    calendar.firstWeekday = 2
    return (0..<weeks).map { w in
        let start = calendar.date(byAdding: .day, value: -7 * (weeks - 1 - w), to: monday) ?? monday
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }
}

/// What the diary says: days with turns out of the days so far, the busiest day, and the streak up to today
struct DiaryStats {
    var active = 0
    var total = 0
    var busiestKey: String?
    var busiestTurns = 0
    var streak = 0
}

func diaryStats(_ log: DayLog, now: Date) -> DiaryStats {
    var stats = DiaryStats()
    let today = dayKey(now)
    let keys = diaryWeeks(now: now).flatMap { $0 }.map { dayKey($0) }.filter { $0 <= today }
    stats.total = keys.count
    for key in keys {
        let turns = log[key]?.turns ?? 0
        if turns > 0 { stats.active += 1 }
        if turns > stats.busiestTurns {
            stats.busiestTurns = turns
            stats.busiestKey = key
        }
    }
    // The streak counts back from today; today may have no turns yet, so an empty today does not break it
    for key in keys.reversed() {
        if (log[key]?.turns ?? 0) > 0 {
            stats.streak += 1
        } else if key != today {
            break
        }
    }
    return stats
}

/// The week panel, with two tabs. "This week": the week's counts, a bar for each day, that day's peak 5-hour
/// usage, and the busiest chats. "Diary": twelve weeks as squares, the darker the busier.
final class WeekView: NSView {
    static let size = NSSize(width: 380, height: 540)
    private(set) var log: DayLog
    private(set) var usage: Usage?
    private(set) var now: Date
    private let colorFor: (String) -> NSColor
    var tab = 0 // 0 is "This week", 1 is "Diary", 2 is "Time"
    var onClose: (() -> Void)?
    override var isFlipped: Bool { true }

    init(log: DayLog, usage: Usage?, now: Date, colorFor: @escaping (String) -> NSColor) {
        self.log = log
        self.usage = usage
        self.now = now
        self.colorFor = colorFor
        super.init(frame: NSRect(origin: .zero, size: Self.size))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Takes the newest day record, usage and time, so the chart moves while the panel is open
    func update(log: DayLog, usage: Usage?, now: Date) {
        self.log = log
        self.usage = usage
        self.now = now
        needsDisplay = true
    }

    private var closeBox: NSRect { NSRect(x: bounds.width - 30, y: 12, width: 16, height: 16) }
    private var tabBoxes: [NSRect] {
        [NSRect(x: 22, y: 10, width: 100, height: 28), NSRect(x: 130, y: 10, width: 100, height: 28), NSRect(x: 238, y: 10, width: 100, height: 28)]
    }
    /// The tabs take the top of the panel; the content is drawn below them
    private static let contentTop: CGFloat = 40
    private static let dayNames = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    private static let turnColor = NSColor(hex: 0xF4A259)
    private static let allowedColor = NSColor(hex: 0x2F9E44)
    private static let ink = NSColor(hex: 0x3B2A20)
    private static let muted = NSColor(hex: 0x7A8192)
    /// Her own colours, from no turns to the busiest: belly cream, then her body orange, then her darker stripes
    private static let peach = ["EEE9E2", "FFE0B5", "F9B57A", "F4A259", "D9822B"]

    private static func peachColor(_ level: Int) -> NSColor {
        NSColor(hex: Int(peach[level], radix: 16) ?? 0)
    }

    private static func level(_ turns: Int) -> Int {
        turns == 0 ? 0 : turns <= 5 ? 1 : turns <= 10 ? 2 : turns <= 15 ? 3 : 4
    }

    override func draw(_ dirtyRect: NSRect) {
        drawTabs()
        drawCross()
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.translateBy(x: 0, y: Self.contentTop)
        if tab == 0 { drawThisWeek() } else if tab == 1 { drawDiary() } else { drawTime() }
        context.restoreGState()
    }

    private func drawTabs() {
        let names = ["This week", "Diary", "Time"]
        for (i, box) in tabBoxes.enumerated() {
            let selected = i == tab
            (selected ? Self.turnColor : NSColor(hex: 0xE9ECF1)).setFill()
            NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).fill()
            centered(names[i], in: box, font: .systemFont(ofSize: 13, weight: .semibold),
                     color: selected ? .white : Self.muted)
        }
    }

    private func drawCross() {
        let cross = closeBox.insetBy(dx: 3, dy: 3)
        let path = NSBezierPath()
        path.move(to: NSPoint(x: cross.minX, y: cross.minY)); path.line(to: NSPoint(x: cross.maxX, y: cross.maxY))
        path.move(to: NSPoint(x: cross.maxX, y: cross.minY)); path.line(to: NSPoint(x: cross.minX, y: cross.maxY))
        path.lineWidth = 1.6
        Self.muted.setStroke()
        path.stroke()
    }

    /// Today's time per chat: working and waiting for you, the week's working total, and what it counts
    private func drawTime() {
        let record = log[dayKey(now)] ?? DayRecord()
        let rows = record.chats.map { (id: $0.key, title: $0.value.title, working: $0.value.working ?? 0, waiting: $0.value.waiting ?? 0) }
            .filter { $0.working + $0.waiting > 0 }
            .sorted { $0.working + $0.waiting > $1.working + $1.waiting }
        let working = rows.reduce(0) { $0 + $1.working }
        let waiting = rows.reduce(0) { $0 + $1.waiting }
        let week = weekDates(containing: now).reduce(0) { total, day in
            total + (log[dayKey(day)]?.chats.values.reduce(0) { $0 + ($1.working ?? 0) } ?? 0)
        }
        let pad: CGFloat = 22
        let inner = bounds.width - pad * 2

        // Two tiles: working and waiting for you, today
        let tileWidth = (inner - 10) / 2
        for (i, tile) in [("Working", working), ("Waiting for you", waiting)].enumerated() {
            let x = pad + CGFloat(i) * (tileWidth + 10)
            Self.tileFill.setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: 8, width: tileWidth, height: 56), xRadius: 12, yRadius: 12).fill()
            drawLine(tile.0, .systemFont(ofSize: 12), Self.timeText, x: x + 10, y: 16, width: tileWidth - 20, draw: true)
            drawLine(clockText(tile.1), .systemFont(ofSize: 18, weight: .medium), Self.ink, x: x + 10, y: 32, width: tileWidth - 20, draw: true)
        }

        // The week day by day: working time on each day, today in orange, its time above each bar
        let days = weekDates(containing: now)
        let dayTotals = days.map { day in log[dayKey(day)]?.chats.values.reduce(0) { $0 + ($1.working ?? 0) } ?? 0 }
        let peak = max(1, dayTotals.max() ?? 1)
        let slot = inner / 7
        let baseY: CGFloat = 190
        let barHeight: CGFloat = 80
        drawLine("This week, day by day", .systemFont(ofSize: 12, weight: .medium), Self.timeText, x: pad, y: 72, width: inner, draw: true)
        for (i, day) in days.enumerated() {
            let x = pad + CGFloat(i) * slot
            let total = dayTotals[i]
            let height = max(2, CGFloat(total) / CGFloat(peak) * barHeight)
            let isToday = dayKey(day) == dayKey(now)
            (isToday ? Self.turnColor : NSColor(hex: 0x0A6CF0).withAlphaComponent(0.7)).setFill()
            NSBezierPath(roundedRect: NSRect(x: x + slot * 0.2, y: baseY - height, width: slot * 0.6, height: height), xRadius: 5, yRadius: 5).fill()
            if total > 0 {
                drawLine(clockText(total), .systemFont(ofSize: 11, weight: .medium), Self.ink,
                         x: x, y: baseY - height - 16, width: slot, align: .center, draw: true)
            }
            drawLine(Self.dayNames[i], .systemFont(ofSize: 12, weight: isToday ? .semibold : .regular),
                     isToday ? Self.ink : Self.timeText, x: x, y: baseY + 4, width: slot, align: .center, draw: true)
        }

        // Each chat today: its time, and a bar for its share of the busiest chat
        drawLine("Today by chat", .systemFont(ofSize: 12, weight: .medium), Self.timeText, x: pad, y: 222, width: inner, draw: true)
        var y: CGFloat = 244
        if rows.isEmpty {
            drawLine("Nothing timed today yet. Time counts while a chat is working or waiting for you.",
                     .systemFont(ofSize: 13), Self.timeText, x: pad, y: y, width: inner, draw: true)
        }
        let busiest = max(1, rows.map { $0.working + $0.waiting }.max() ?? 1)
        for row in rows {
            let total = row.working + row.waiting
            drawLine(row.title, .systemFont(ofSize: 13, weight: .medium), Self.ink, x: pad, y: y, width: inner - 90, draw: true)
            drawLine(clockText(total), .systemFont(ofSize: 13), Self.timeText, x: pad, y: y, width: inner, align: .right, draw: true)
            let track = NSRect(x: pad, y: y + 22, width: inner, height: 6)
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
            colorFor(row.id).setFill()
            let fill = track.width * CGFloat(total) / CGFloat(busiest)
            NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: fill, height: 6), xRadius: 3, yRadius: 3).fill()
            y += 42
        }

        // The footer: the week's working time, and what is counted
        let footerY = bounds.height - Self.contentTop - 34
        drawLine("This week: \(clockText(week)) working", .systemFont(ofSize: 12), Self.timeText, x: pad, y: footerY, width: inner, draw: true)
        drawLine("Counted while Mochi is open", .systemFont(ofSize: 11), Self.timeText, x: pad, y: footerY + 16, width: inner, draw: true)
    }

    private static let tileFill = NSColor.labelColor.withAlphaComponent(0.06)
    /// Darker grey for the Time tab, so its labels read clearly on the glass
    private static let timeText = NSColor(hex: 0x3F4553)

    private func drawThisWeek() {
        let days = weekDates(containing: now)
        let keys = days.map { dayKey($0) }
        let today = dayKey(now)
        let totals = weekTotals(log, days: keys)

        let range = "\(Self.dayOfMonth(days[0])) to \(Self.dayOfMonth(days[6])) \(Self.monthName(days[6]))"
        draw("Week of \(range)", at: NSPoint(x: 22, y: 6), font: .systemFont(ofSize: 16, weight: .semibold), color: Self.ink)
        draw("\(totals.turns) turns across \(totals.chats.count) chats", at: NSPoint(x: 22, y: 28),
             font: .systemFont(ofSize: 12), color: Self.muted)

        // Three counts, as tiles
        let tiles = [("Turns", totals.turns), ("Allowed", totals.allowed), ("Declined", totals.declined)]
        for (i, tile) in tiles.enumerated() {
            let box = NSRect(x: 22 + CGFloat(i) * 116, y: 56, width: 106, height: 52)
            NSColor(hex: 0xEEF1F6).setFill()
            NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).fill()
            centered("\(tile.1)", in: NSRect(x: box.minX, y: box.minY + 7, width: box.width, height: 22),
                     font: .systemFont(ofSize: 18, weight: .semibold), color: Self.ink)
            centered(tile.0, in: NSRect(x: box.minX, y: box.minY + 31, width: box.width, height: 16),
                     font: .systemFont(ofSize: 11), color: Self.muted)
        }

        // Each day: turns and approvals allowed as bars, and that day's peak 5-hour usage as a pill
        draw("Each day", at: NSPoint(x: 22, y: 122), font: .systemFont(ofSize: 13, weight: .semibold), color: Self.ink)
        let base: CGFloat = 278
        let slot = (bounds.width - 44) / 7
        let tallest = CGFloat(max(1, keys.compactMap { log[$0]?.turns }.max() ?? 1))
        let scale = 100 / tallest
        for (i, key) in keys.enumerated() {
            let cx = 22 + slot * (CGFloat(i) + 0.5)
            if key > today {
                centered("·", in: NSRect(x: cx - 10, y: base - 20, width: 20, height: 16), font: .systemFont(ofSize: 14), color: Self.muted)
            } else if let record = log[key] {
                let turnsBar = NSRect(x: cx - 13, y: base - CGFloat(record.turns) * scale, width: 12, height: CGFloat(record.turns) * scale)
                let allowedBar = NSRect(x: cx + 1, y: base - CGFloat(record.allowed) * scale, width: 12, height: CGFloat(record.allowed) * scale)
                Self.turnColor.setFill()
                NSBezierPath(roundedRect: turnsBar, xRadius: 4, yRadius: 4).fill()
                Self.allowedColor.setFill()
                NSBezierPath(roundedRect: allowedBar, xRadius: 4, yRadius: 4).fill()
                if record.turns > 0 {
                    centered("\(record.turns)", in: NSRect(x: cx - 15, y: turnsBar.minY - 15, width: 16, height: 13),
                             font: .systemFont(ofSize: 10, weight: .semibold), color: Self.ink)
                }
                if record.allowed > 0 {
                    centered("\(record.allowed)", in: NSRect(x: cx + 1, y: allowedBar.minY - 15, width: 14, height: 13),
                             font: .systemFont(ofSize: 10, weight: .semibold), color: Self.ink)
                }
                if record.peak > 0 {
                    let pill = NSRect(x: cx - 18, y: base + 22, width: 36, height: 16)
                    Usage.color(record.peak).setFill()
                    NSBezierPath(roundedRect: pill, xRadius: 8, yRadius: 8).fill()
                    centered("\(record.peak)%", in: pill, font: .systemFont(ofSize: 9, weight: .bold), color: .white)
                }
            }
            centered(Self.dayNames[i], in: NSRect(x: cx - 18, y: base + 4, width: 36, height: 14),
                     font: .systemFont(ofSize: 11, weight: .semibold), color: Self.ink)
        }
        NSColor(hex: 0xDDE2EA).setFill()
        NSRect(x: 22, y: base, width: bounds.width - 44, height: 1).fill()

        // The busiest chats, each in its own colour
        draw("Most active chats", at: NSPoint(x: 22, y: 320), font: .systemFont(ofSize: 13, weight: .semibold), color: Self.ink)
        let rows = Array(totals.chats.prefix(4))
        if rows.isEmpty {
            draw("Nothing recorded this week yet.", at: NSPoint(x: 22, y: 346), font: .systemFont(ofSize: 12), color: Self.muted)
        }
        let most = CGFloat(max(1, rows.first?.turns ?? 1))
        for (i, chat) in rows.enumerated() {
            let y = 344 + CGFloat(i) * 26
            colorFor(chat.id).setFill()
            NSBezierPath(ovalIn: NSRect(x: 22, y: y + 4, width: 10, height: 10)).fill()
            draw(clip(chat.title, 20), at: NSPoint(x: 40, y: y), font: .systemFont(ofSize: 12, weight: .medium), color: Self.ink)
            let track = NSRect(x: 180, y: y + 7, width: 150, height: 6)
            NSColor(hex: 0xE4E8EE).setFill()
            NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
            var fill = track
            fill.size.width = track.width * CGFloat(chat.turns) / most
            colorFor(chat.id).setFill()
            NSBezierPath(roundedRect: fill, xRadius: 3, yRadius: 3).fill()
            centered("\(chat.turns)", in: NSRect(x: 336, y: y, width: 30, height: 16), font: .systemFont(ofSize: 11), color: Self.muted)
        }

        // Her limit, from the same usage she shows above her
        if let usage {
            let resets = usage.weekResets.map { Self.resetText($0) } ?? "soon"
            draw("Week limit: \(usage.week)% used, resets \(resets)", at: NSPoint(x: 22, y: 452),
                 font: .systemFont(ofSize: 11), color: Self.muted)
        }
    }

    private func drawDiary() {
        let today = dayKey(now)
        let weeks = diaryWeeks(now: now)
        let stats = diaryStats(log, now: now)

        draw("Mochi's diary", at: NSPoint(x: 22, y: 6), font: .systemFont(ofSize: 16, weight: .semibold), color: Self.ink)
        draw("Every square is a day. The darker, the busier.", at: NSPoint(x: 22, y: 28),
             font: .systemFont(ofSize: 12), color: Self.timeText)

        let cell: CGFloat = 21, gap: CGFloat = 5
        let gx: CGFloat = 46, gy: CGFloat = 80
        // Month names, above the first week of each month
        var lastMonth = ""
        for (w, week) in weeks.enumerated() {
            let month = Self.monthName(week[0])
            if Calendar.current.component(.day, from: week[0]) <= 7 && month != lastMonth {
                lastMonth = month
                draw(String(month.prefix(3)), at: NSPoint(x: gx + CGFloat(w) * (cell + gap), y: gy - 18),
                     font: .systemFont(ofSize: 11, weight: .semibold), color: Self.ink)
            }
        }
        // Weekday names, down the left
        for (i, name) in ["Mon", "Wed", "Fri", "Sun"].enumerated() {
            let row = [0, 2, 4, 6][i]
            centered(name, in: NSRect(x: 18, y: gy + CGFloat(row) * (cell + gap), width: 26, height: cell),
                     font: .systemFont(ofSize: 10), color: Self.timeText)
        }
        // The squares
        for (w, week) in weeks.enumerated() {
            for (i, date) in week.enumerated() {
                let key = dayKey(date)
                let rect = NSRect(x: gx + CGFloat(w) * (cell + gap), y: gy + CGFloat(i) * (cell + gap), width: cell, height: cell)
                if key > today {
                    NSColor(hex: 0xC9D0DA).setStroke()
                    let outline = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5)
                    outline.lineWidth = 1.5
                    outline.stroke()
                    continue
                }
                let turns = log[key]?.turns ?? 0
                Self.peachColor(Self.level(turns)).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
                if let busiest = stats.busiestKey, busiest == key {
                    // The busiest day gets her outline and a little face
                    Self.ink.setStroke()
                    let frame = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5)
                    frame.lineWidth = 2
                    frame.stroke()
                    Self.ink.setFill()
                    NSRect(x: rect.minX + 6, y: rect.minY + 7, width: 3, height: 3).fill()
                    NSRect(x: rect.maxX - 9, y: rect.minY + 7, width: 3, height: 3).fill()
                    NSRect(x: rect.minX + 7, y: rect.minY + 13, width: 7, height: 2).fill()
                }
            }
        }

        // Legend, then the stats as tiles
        let legendY = gy + 7 * (cell + gap) + 10
        draw("less", at: NSPoint(x: 22, y: legendY), font: .systemFont(ofSize: 11), color: Self.timeText)
        for i in 0..<5 {
            Self.peachColor(i).setFill()
            NSBezierPath(roundedRect: NSRect(x: 58 + CGFloat(i) * 20, y: legendY + 2, width: 14, height: 14), xRadius: 4, yRadius: 4).fill()
        }
        draw("more", at: NSPoint(x: 164, y: legendY), font: .systemFont(ofSize: 11), color: Self.timeText)

        let busiestText: String
        if let key = stats.busiestKey, let date = dayFormatter.date(from: key) {
            busiestText = "\(Self.shortDay(date))"
        } else {
            busiestText = "none yet"
        }
        let tiles = [("Active days", "\(stats.active) of \(stats.total)"), ("Busiest", busiestText), ("Streak", "\(stats.streak) days")]
        for (i, tile) in tiles.enumerated() {
            let box = NSRect(x: 22 + CGFloat(i) * 116, y: 330, width: 106, height: 52)
            NSColor(hex: 0xEEF1F6).setFill()
            NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).fill()
            centered(tile.1, in: NSRect(x: box.minX, y: box.minY + 7, width: box.width, height: 22),
                     font: .systemFont(ofSize: 15, weight: .semibold), color: Self.ink)
            centered(tile.0, in: NSRect(x: box.minX, y: box.minY + 31, width: box.width, height: 16),
                     font: .systemFont(ofSize: 11), color: Self.timeText)
        }
        if let key = stats.busiestKey, let date = dayFormatter.date(from: key) {
            draw("Busiest day: \(Self.shortDay(date)) with \(stats.busiestTurns) turns.", at: NSPoint(x: 22, y: 400),
                 font: .systemFont(ofSize: 12), color: Self.timeText)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if closeBox.insetBy(dx: -6, dy: -6).contains(point) {
            onClose?()
            return
        }
        for (i, box) in tabBoxes.enumerated() where box.contains(point) {
            tab = i
            needsDisplay = true
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func draw(_ text: String, at point: NSPoint, font: NSFont, color: NSColor) {
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]).draw(at: point)
    }

    private func centered(_ text: String, in rect: NSRect, font: NSFont, color: NSColor) {
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let size = string.size()
        string.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }

    private static func dayOfMonth(_ date: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "d"; f.locale = Locale(identifier: "en_US_POSIX"); return f.string(from: date)
    }

    private static func monthName(_ date: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "MMMM"; f.locale = Locale(identifier: "en_US_POSIX"); return f.string(from: date)
    }

    private static func shortDay(_ date: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "EEE d MMM"; f.locale = Locale(identifier: "en_US_POSIX"); return f.string(from: date)
    }

    private static func resetText(_ date: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "EEEE HH:mm"; f.locale = Locale(identifier: "en_US_POSIX"); return f.string(from: date)
    }
}

// MARK: - Mochi's little thoughts: a bubble now and then, about her time left or a fact

/// One thought: what it says in bold, what it says under that, and which icon it wears
struct Thought: Equatable {
    enum Kind: Equatable { case timeLeft, lowTime, ready, fact }
    let kind: Kind
    let big: String
    let small: String
}

/// Facts for the thoughts. Check each one before it ships.
let funFacts = [
    "Cats sleep 12 to 16 hours a day. I'm on duty anyway.",
    "Octopuses have three hearts. Plenty of room for a nap.",
    "Honey does not spoil. Edible honey was found in Egyptian tombs.",
]

/// A time as the bubble shows it: "4 h 52 min" or "6 min"
func timeLeftText(_ seconds: Double) -> String {
    let minutes = Int(seconds / 60)
    return minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min" : "\(minutes) min"
}

/// The thought to show, or nil when there is nothing to say. `roll` (0 to 1) picks among the thoughts that
/// could be said now, and `factIndex` picks the fact. Her time left shows only while the 5-hour window has
/// a reset still ahead of `now`.
func pickThought(usage: Usage?, readyChats: Int, now: Date, roll: Double, factIndex: Int) -> Thought? {
    var options: [Thought] = []
    if let usage, let resets = usage.fiveHourResets, resets > now {
        let left = timeLeftText(resets.timeIntervalSince(now))
        if usage.fiveHour >= 90 {
            options.append(Thought(kind: .lowTime, big: "\(left) left", small: "at \(usage.fiveHour)% of your 5-hour window. Maybe stretch?"))
        } else {
            options.append(Thought(kind: .timeLeft, big: "\(left) left", small: "in your 5-hour window. Plenty, go on!"))
        }
    }
    if readyChats > 0 {
        options.append(Thought(kind: .ready, big: "\(readyChats) chat\(readyChats == 1 ? "" : "s") ready for you",
                               small: "I'll keep the rest warm. No rush."))
    }
    if !funFacts.isEmpty {
        let index = min(max(factIndex, 0), funFacts.count - 1)
        options.append(Thought(kind: .fact, big: "Did you know?", small: funFacts[index]))
    }
    guard !options.isEmpty else { return nil }
    return options[min(options.count - 1, Int(max(0, min(roll, 0.999)) * Double(options.count)))]
}

/// The bubble above her: a white thought with its icon, two lines of text, and three dots leading to her
final class ThoughtView: NSView {
    /// As small as the notification cards: the same width, and a short bubble
    static let size = NSSize(width: 300, height: 64)
    let thought: Thought
    var onDismiss: (() -> Void)?
    override var isFlipped: Bool { true }

    init(thought: Thought) {
        self.thought = thought
        super.init(frame: NSRect(origin: .zero, size: Self.size))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var accent: NSColor {
        switch thought.kind {
        case .timeLeft: return NSColor(hex: 0x2F9E44)
        case .lowTime: return NSColor(hex: 0xE03131)
        case .ready: return NSColor(hex: 0x1C7ED6)
        case .fact: return NSColor(hex: 0xF4A259)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let body = NSRect(x: 2, y: 2, width: bounds.width - 4, height: 46)
        let shape = NSBezierPath(roundedRect: body, xRadius: 16, yRadius: 16)
        NSColor.white.setFill()
        shape.fill()
        NSColor(hex: 0xE6D5B8).setStroke()
        shape.lineWidth = 1.5
        shape.stroke()

        // The icon, in a small circle of its own colour
        accent.withAlphaComponent(0.22).setFill()
        NSBezierPath(ovalIn: NSRect(x: 12, y: body.midY - 16, width: 32, height: 32)).fill()
        drawIcon(center: NSPoint(x: 28, y: body.midY))

        let big = NSAttributedString(string: thought.big, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor(hex: 0x3B2A20),
        ])
        big.draw(at: NSPoint(x: 54, y: 9))
        let small = NSMutableParagraphStyle()
        small.lineBreakMode = .byTruncatingTail
        NSAttributedString(string: thought.small, attributes: [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(hex: 0x8A7866), .paragraphStyle: small,
        ]).draw(in: NSRect(x: 54, y: 26, width: body.width - 66, height: 16))

        // Two small dots leading down to her
        NSColor.white.setFill()
        NSColor(hex: 0xE6D5B8).setStroke()
        for (radius, y, dx) in [(3.5, 53.0, 0.0), (2.2, 60.0, -6.0)] {
            let dot = NSBezierPath(ovalIn: NSRect(x: bounds.width * 0.4 + dx - radius, y: y - radius, width: radius * 2, height: radius * 2))
            dot.lineWidth = 1.5
            dot.fill()
            dot.stroke()
        }
    }

    private func drawIcon(center c: NSPoint) {
        accent.setFill()
        accent.setStroke()
        switch thought.kind {
        case .timeLeft:
            let clock = NSBezierPath(ovalIn: NSRect(x: c.x - 10, y: c.y - 10, width: 20, height: 20))
            clock.lineWidth = 2.5
            clock.stroke()
            let hands = NSBezierPath()
            hands.move(to: c); hands.line(to: NSPoint(x: c.x, y: c.y - 6))
            hands.move(to: c); hands.line(to: NSPoint(x: c.x + 5, y: c.y + 2))
            hands.lineWidth = 2.5
            hands.stroke()
        case .lowTime:
            let flame = NSBezierPath()
            flame.move(to: NSPoint(x: c.x, y: c.y - 11))
            flame.line(to: NSPoint(x: c.x + 9, y: c.y + 2)); flame.line(to: NSPoint(x: c.x + 4, y: c.y + 10))
            flame.line(to: NSPoint(x: c.x - 4, y: c.y + 10)); flame.line(to: NSPoint(x: c.x - 9, y: c.y + 2))
            flame.close()
            flame.fill()
        case .ready:
            NSBezierPath(roundedRect: NSRect(x: c.x - 11, y: c.y - 9, width: 22, height: 16), xRadius: 6, yRadius: 6).fill()
        case .fact:
            let star = NSBezierPath()
            for k in 0..<10 {
                let r: CGFloat = k % 2 == 0 ? 11 : 5
                let a = -CGFloat.pi / 2 + CGFloat(k) * CGFloat.pi / 5
                let point = NSPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
                if k == 0 { star.move(to: point) } else { star.line(to: point) }
            }
            star.close()
            star.fill()
        }
    }

    override func mouseDown(with event: NSEvent) { onDismiss?() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Plan usage, as the Claude app last saw it

struct UsageFile: Decodable {
    struct Sample: Decodable {
        struct Used: Decodable { let fh: Double?; let sd: Double? }
        let t: Double
        let u: Used
    }
    let samples: [Sample]
}

/// The live reading the mod writes each time Claude reports usage
struct LiveUsageFile: Decodable {
    let fiveHour: Double?
    let fiveHourResetsAt: String?
    let week: Double?
    let weekResetsAt: String?
    let at: Double
}

/// How much of your plan is used: the 5-hour window and the week, in percent, when each resets, and when it was read
struct Usage {
    let fiveHour: Int
    let week: Int
    let at: Double
    var fiveHourResets: Date? = nil
    var weekResets: Date? = nil

    /// The newest reading: the mod's live one, or else what the Claude app last saved
    static func read(now: Date = Date()) -> Usage? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let live = usageFile(home.appendingPathComponent(".claude/mochi/usage.json"))
        let history = usageHistory(home.appendingPathComponent("Library/Application Support/Claude/plan-usage-history.json"))
        return mergedUsage(live: live, history: history, now: now)
    }

    /// The limit you have hit, if any: when you can use Claude again (nil date: reached, reset time unknown)
    var blocked: (what: String, until: Date?)? {
        let five: (String, Date?)? = fiveHour >= 100 ? ("5-hour limit", fiveHourResets) : nil
        let wk: (String, Date?)? = week >= 100 ? ("Weekly limit", weekResets) : nil
        switch (five, wk) {
        case let (a?, b?): return a.1 == nil || b.1 == nil ? (b.0, nil) : (a.1! > b.1! ? a : b) // both: the later one
        case let (a?, nil): return a
        case let (nil, b?): return b
        default: return nil
        }
    }

    /// "3:40 PM", "tomorrow 8:00 AM", "Mon 8:00 AM"
    static func clock(_ date: Date) -> String {
        let time = DateFormatter()
        time.dateFormat = "h:mm a"
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return time.string(from: date) }
        if calendar.isDateInTomorrow(date) { return "tomorrow " + time.string(from: date) }
        let day = DateFormatter()
        day.dateFormat = "EEE"
        return day.string(from: date) + " " + time.string(from: date)
    }

    /// "Back at 3:40 PM · in 2h 10m", or just "Limit reached" when no reset time is known
    var backText: String? {
        guard let blocked else { return nil }
        guard let until = blocked.until else { return "\(blocked.what) reached" }
        return "Back at \(Usage.clock(until)) · in \(Usage.until(until) ?? "0m")"
    }

    /// "2h 10m", "35m"
    static func until(_ date: Date?) -> String? {
        guard let date else { return nil }
        let minutes = max(0, Int(date.timeIntervalSinceNow / 60))
        if minutes >= 24 * 60 { return "\(minutes / (24 * 60))d \((minutes / 60) % 24)h" }
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    /// "▰▰▰▱▱" for a percentage
    static func bar(_ percent: Int) -> String {
        let filled = min(5, max(0, Int((Double(percent) / 20).rounded(.up))))
        return String(repeating: "▰", count: filled) + String(repeating: "▱", count: 5 - filled)
    }

    static func color(_ percent: Int) -> NSColor {
        percent >= 90 ? NSColor(hex: 0xE03131) : percent >= 70 ? NSColor(hex: 0xF08C00) : NSColor(hex: 0x2F9E44)
    }

    /// "5h ▰▰▱▱▱ 34% (resets 2h 10m) · Week ▰▱▱▱▱ 12% · now"
    var line: String {
        let five = Usage.until(fiveHourResets).map { " (resets \($0))" } ?? ""
        let wk = Usage.until(weekResets).map { " (resets \($0))" } ?? ""
        return "5h \(Usage.bar(fiveHour)) \(fiveHour)%\(five)  ·  Week \(Usage.bar(week)) \(week)%\(wk)  ·  \(ago(at))"
    }
}

// MARK: - Kiro credits, from the usage check Kiro already writes to its own log

let kiroBundleID = "dev.kiro.desktop"

/// Claude's spark: four rounded bars through the centre
func drawClaudeSpark(in rect: NSRect) {
    let path = NSBezierPath()
    let bar = NSRect(x: rect.midX - rect.width * 0.053, y: rect.midY - rect.height * 0.425, width: rect.width * 0.106, height: rect.height * 0.85)
    for degrees in [0, 45, 90, 135] as [CGFloat] {
        let piece = NSBezierPath(roundedRect: bar, xRadius: bar.width / 2, yRadius: bar.width / 2)
        let turn = NSAffineTransform()
        turn.translateX(by: rect.midX, yBy: rect.midY)
        turn.rotate(byDegrees: degrees)
        turn.translateX(by: -rect.midX, yBy: -rect.midY)
        path.append(turn.transform(piece))
    }
    path.fill()
}

/// Cursor's official 2D cube from cursor.com/brand. Even-odd cuts the arrow out of the hexagon
func drawCursorCube(in rect: NSRect, crease _: NSColor) {
    // viewBox 0 0 466.73 532.09 — General Logos/Cube/SVG/CUBE_2D
    let p = NSBezierPath()
    p.move(to: NSPoint(x: 457.43, y: 125.94))
    p.line(to: NSPoint(x: 244.42, y: 2.96))
    p.curve(to: NSPoint(x: 222.30, y: 2.96), controlPoint1: NSPoint(x: 237.58, y: -0.99), controlPoint2: NSPoint(x: 229.14, y: -0.99))
    p.line(to: NSPoint(x: 9.30, y: 125.94))
    p.curve(to: NSPoint(x: 0.00, y: 142.05), controlPoint1: NSPoint(x: 3.55, y: 129.26), controlPoint2: NSPoint(x: 0.00, y: 135.40))
    p.line(to: NSPoint(x: 0.00, y: 390.04))
    p.curve(to: NSPoint(x: 9.30, y: 406.15), controlPoint1: NSPoint(x: 0.00, y: 396.69), controlPoint2: NSPoint(x: 3.55, y: 402.83))
    p.line(to: NSPoint(x: 222.31, y: 529.13))
    p.curve(to: NSPoint(x: 244.43, y: 529.13), controlPoint1: NSPoint(x: 229.15, y: 533.08), controlPoint2: NSPoint(x: 237.59, y: 533.08))
    p.line(to: NSPoint(x: 457.44, y: 406.15))
    p.curve(to: NSPoint(x: 466.74, y: 390.04), controlPoint1: NSPoint(x: 463.19, y: 402.83), controlPoint2: NSPoint(x: 466.74, y: 396.69))
    p.line(to: NSPoint(x: 466.74, y: 142.05))
    p.curve(to: NSPoint(x: 457.44, y: 125.94), controlPoint1: NSPoint(x: 466.74, y: 135.40), controlPoint2: NSPoint(x: 463.19, y: 129.26))
    p.close()
    // The arrow cut
    p.move(to: NSPoint(x: 444.05, y: 151.99))
    p.line(to: NSPoint(x: 238.42, y: 508.15))
    p.curve(to: NSPoint(x: 233.36, y: 506.79), controlPoint1: NSPoint(x: 237.03, y: 510.55), controlPoint2: NSPoint(x: 233.36, y: 509.57))
    p.line(to: NSPoint(x: 233.36, y: 273.58))
    p.curve(to: NSPoint(x: 226.83, y: 262.27), controlPoint1: NSPoint(x: 233.36, y: 268.92), controlPoint2: NSPoint(x: 230.87, y: 264.61))
    p.line(to: NSPoint(x: 24.87, y: 145.67))
    p.curve(to: NSPoint(x: 26.23, y: 140.61), controlPoint1: NSPoint(x: 22.47, y: 144.28), controlPoint2: NSPoint(x: 23.45, y: 140.61))
    p.line(to: NSPoint(x: 437.49, y: 140.61))
    p.curve(to: NSPoint(x: 444.06, y: 152.00), controlPoint1: NSPoint(x: 443.33, y: 140.61), controlPoint2: NSPoint(x: 446.98, y: 146.94))
    p.close()
    p.windingRule = .evenOdd
    NSGraphicsContext.saveGraphicsState()
    let fit = NSAffineTransform()
    fit.translateX(by: rect.minX, yBy: rect.minY)
    fit.scaleX(by: rect.width / 466.73, yBy: rect.height / 532.09)
    fit.concat()
    p.fill()
    NSGraphicsContext.restoreGraphicsState()
}

/// Kiro's colour in the briefs
let kiroTeal = NSColor(hex: 0x4FA3A5)

/// Kiro's ghost, a stand-in until the official mark is added: a rounded body with a wavy hem and two eyes.
/// Drawn in a flipped view, top down
func drawKiroGhostShape(in rect: NSRect, body: NSColor, eyes: NSColor) {
    let sx = rect.width / 14, sy = rect.height / 16
    func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: rect.minX + x * sx, y: rect.minY + y * sy) }
    let path = NSBezierPath()
    path.move(to: pt(2, 13.5))
    path.line(to: pt(2, 7))
    path.curve(to: pt(7, 1.5), controlPoint1: pt(2, 3.8), controlPoint2: pt(3.8, 1.5))
    path.curve(to: pt(12, 7), controlPoint1: pt(10.2, 1.5), controlPoint2: pt(12, 3.8))
    path.line(to: pt(12, 13.5))
    path.line(to: pt(10.4, 12.2))
    path.line(to: pt(8.7, 13.6))
    path.line(to: pt(7, 12.2))
    path.line(to: pt(5.3, 13.6))
    path.line(to: pt(3.6, 12.2))
    path.close()
    body.setFill()
    path.fill()
    eyes.setFill()
    NSBezierPath(ovalIn: NSRect(x: pt(4.3, 5.6).x, y: pt(4.3, 5.6).y, width: 2 * sx, height: 2 * sy)).fill()
    NSBezierPath(ovalIn: NSRect(x: pt(7.7, 5.6).x, y: pt(7.7, 5.6).y, width: 2 * sx, height: 2 * sy)).fill()
}

/// Kiro itself, or one of its helpers
func isKiroBundle(_ bundleID: String?) -> Bool {
    guard let bundleID else { return false }
    return bundleID == kiroBundleID || bundleID.hasPrefix(kiroBundleID + ".")
}

/// Credits left on Kiro's bonus grant, read from a `GetUsageLimitsCommand` line in Kiro's own log.
/// Nothing here needs a login: Kiro writes the reading as you use it.
struct KiroUsage: Equatable {
    var left: Double
    var limit: Double
    var expires: Date?
    var at: Date

    /// How much of the starting amount is gone, 0 to 100
    var usedPercent: Int {
        guard limit > 0 else { return 0 }
        return min(100, max(0, Int((100 * (limit - left) / limit).rounded())))
    }
    /// "3,963"
    var leftText: String { kiroNumber(left) }
    /// Whole days until the credits expire, counting a part day as a day
    func daysLeft(now: Date = Date()) -> Int? {
        guard let expires else { return nil }
        return max(0, Int((expires.timeIntervalSince(now) / 86400).rounded(.up)))
    }
}

func kiroNumber(_ value: Double) -> String {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    formatter.maximumFractionDigits = 0
    formatter.locale = Locale(identifier: "en_US")
    return formatter.string(from: NSNumber(value: value.rounded())) ?? "\(Int(value.rounded()))"
}

/// One log line: `2026-11-15 18:57:08.988 [info] {"commandName":"GetUsageLimitsCommand","output":{...}}`.
/// The active bonus grants count as the balance; with none, the main allowance does.
func parseKiroUsage(line: String) -> KiroUsage? {
    guard line.contains("GetUsageLimitsCommand"), let brace = line.firstIndex(of: "{"),
          let json = try? JSONSerialization.jsonObject(with: Data(line[brace...].utf8)) as? [String: Any],
          json["commandName"] as? String == "GetUsageLimitsCommand",
          let output = json["output"] as? [String: Any],
          let item = (output["usageBreakdownList"] as? [[String: Any]])?.first else { return nil }
    let stamp = DateFormatter()
    stamp.locale = Locale(identifier: "en_US_POSIX")
    stamp.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    let at = stamp.date(from: String(line.prefix(23))) ?? Date()
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func date(_ any: Any?) -> Date? { (any as? String).flatMap { iso.date(from: $0) } }
    let bonuses = (item["bonuses"] as? [[String: Any]] ?? []).filter {
        ($0["status"] as? String) == "ACTIVE" && (jsonNumber($0["usageLimit"]) ?? 0) > 0
    }
    if !bonuses.isEmpty {
        let limit = bonuses.reduce(0.0) { $0 + (jsonNumber($1["usageLimit"]) ?? 0) }
        let used = bonuses.reduce(0.0) { $0 + (jsonNumber($1["currentUsage"]) ?? 0) }
        let expiry = bonuses.compactMap { date($0["expiresAt"]) }.min()
        return KiroUsage(left: max(0, limit - used), limit: limit, expires: expiry, at: at)
    }
    let limit = jsonNumber(item["usageLimitWithPrecision"]) ?? jsonNumber(item["usageLimit"]) ?? 0
    let used = jsonNumber(item["currentUsageWithPrecision"]) ?? jsonNumber(item["currentUsage"]) ?? 0
    guard limit > 0 else { return nil }
    return KiroUsage(left: max(0, limit - used), limit: limit, expires: date(item["nextDateReset"] ?? output["nextDateReset"]), at: at)
}

/// The newest reading in Kiro's log files. Only the end of each file is read.
func readKiroUsage(logs: URL = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support/Kiro/logs")) -> KiroUsage? {
    let fm = FileManager.default
    var files: [(URL, Date)] = []
    for session in (try? fm.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil)) ?? [] {
        for window in (try? fm.contentsOfDirectory(at: session, includingPropertiesForKeys: nil)) ?? [] where window.lastPathComponent.hasPrefix("window") {
            let file = window.appendingPathComponent("exthost/kiro.kiroAgent/q-client.log")
            if let when = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                files.append((file, when))
            }
        }
    }
    var best: KiroUsage?
    for (file, _) in files.sorted(by: { $0.1 > $1.1 }).prefix(6) {
        guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
        defer { try? handle.close() }
        let size = handle.seekToEndOfFile()
        handle.seek(toFileOffset: size > 1_000_000 ? size - 1_000_000 : 0)
        let text = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).reversed() where line.contains("GetUsageLimitsCommand") {
            if let found = parseKiroUsage(line: String(line)) {
                if best == nil || found.at > best!.at { best = found }
                break
            }
        }
    }
    return best
}

// MARK: - Antigravity usage, from `agy usage --json`

let antigravityBundleID = "com.google.antigravity"

/// Antigravity itself, or one of its helpers
func isAntigravityBundle(_ bundleID: String?, appName: String? = nil) -> Bool {
    if let bundleID, bundleID == antigravityBundleID || bundleID.hasPrefix(antigravityBundleID + ".") {
        return true
    }
    if let appName, appName == "Antigravity" || appName.hasPrefix("Antigravity ") {
        return true
    }
    return false
}

/// One quota bucket inside an Antigravity model group (for example, Gemini Models weekly limit)
struct AntigravityBucket: Equatable, Codable {
    var id: String
    var name: String
    var window: String
    var remainingFraction: Double
    var resetTime: Date?

    var usedPercent: Int {
        min(100, max(0, Int(((1.0 - remainingFraction) * 100).rounded())))
    }
}

struct AntigravityGroup: Equatable, Codable {
    var name: String
    var description: String
    var buckets: [AntigravityBucket]

    var usedPercent: Int { buckets.map(\.usedPercent).max() ?? 0 }

    /// Weekly bucket used percent (falls back to peak if no weekly bucket is present)
    var weeklyUsedPercent: Int {
        buckets.first { $0.window.lowercased() == "weekly" }?.usedPercent ?? usedPercent
    }
}

enum DailyPace { case over, onPace, under }

func weeklyDailyPace(usedPercent: Int, resets: Date?, now: Date = Date()) -> DailyPace {
    guard let resets, resets > now else { return .onPace }
    let cycle: TimeInterval = 7 * 86_400
    let cycleStart = resets.addingTimeInterval(-cycle)
    let totalActive = max(1.0, AntigravityQuotaMetrics.activeDays(from: cycleStart, to: resets))
    let activeElapsed = AntigravityQuotaMetrics.activeDays(from: cycleStart, to: min(now, resets))
    let expected = Int(((activeElapsed / totalActive) * 100.0).rounded())
    let delta = usedPercent - expected
    if delta > 12 { return .over }
    if delta < -12 { return .under }
    return .onPace
}

/// Account quota usage from `agy usage --json`, persisted in ~/.claude/mochi/antigravity-usage.json
struct AntigravityUsage: Equatable, Codable {
    var groups: [AntigravityGroup]
    var at: Date

    var allBuckets: [AntigravityBucket] { groups.flatMap(\.buckets) }

    /// Weekly used percent for each model group (e.g. [Gemini, Claude & GPT])
    var groupUsedPercents: [Int] { groups.map(\.weeklyUsedPercent) }

    /// Stress / color level: lowest-used group peak, so Mochi stays green while at least one pool is available
    var usedPercent: Int { groupUsedPercents.min() ?? 0 }

    /// Daily pacing based on the usable group's weekly bucket
    func dailyPace(now: Date = Date()) -> DailyPace {
        let weekly = groups.compactMap { g -> AntigravityBucket? in
            g.buckets.first { $0.window.lowercased() == "weekly" && $0.resetTime != nil }
        }
        guard let best = weekly.min(by: { $0.usedPercent < $1.usedPercent }) else { return .onPace }
        return weeklyDailyPace(usedPercent: best.usedPercent, resets: best.resetTime, now: now)
    }

    /// Compact label for multi-app pill (e.g. "37/100")
    var compactPillText: String {
        groupUsedPercents.isEmpty ? "0" : groupUsedPercents.map(String.init).joined(separator: "/")
    }

    static var cacheFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/mochi/antigravity-usage.json")
    }

    static func read() -> AntigravityUsage? {
        guard let data = try? Data(contentsOf: cacheFile) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(AntigravityUsage.self, from: data)
    }

    func save() {
        let folder = Self.cacheFile.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(self) {
            try? data.write(to: Self.cacheFile)
        }
        AntigravityQuotaHistory.record(self)
    }
}

/// Compact snapshot persisted in ~/.claude/mochi/antigravity-usage-history.json for pacing curves & deltas
struct AntigravityQuotaSnapshot: Codable, Equatable {
    var at: Date
    var geminiWeekUsed: Int
    var gemini5hUsed: Int
    var claudeWeekUsed: Int
    var claude5hLeft: Int
    var resetTime: Date?
    var claudeResetTime: Date? = nil
}

enum AntigravityQuotaHistory {
    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/mochi/antigravity-usage-history.json")
    }

    static func read() -> [AntigravityQuotaSnapshot] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([AntigravityQuotaSnapshot].self, from: data)) ?? []
    }

    static func write(_ items: [AntigravityQuotaSnapshot]) {
        let folder = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(items) {
            try? data.write(to: fileURL)
        }
    }

    static func snapshot(from usage: AntigravityUsage) -> AntigravityQuotaSnapshot? {
        let gGroup = usage.groups.first { $0.name.lowercased().contains("gemini") } ?? usage.groups.first
        guard let gGroup else { return nil }
        let gWeek = gGroup.buckets.first { $0.window.lowercased() == "weekly" } ?? gGroup.buckets.first
        let g5h = gGroup.buckets.first { $0.window.lowercased().contains("5") || $0.name.lowercased().contains("5") }
        let cGroup = usage.groups.first { $0.name.lowercased().contains("claude") || $0.name.lowercased().contains("gpt") }
        let cWeek = cGroup?.buckets.first { $0.window.lowercased() == "weekly" } ?? cGroup?.buckets.first
        let c5h = cGroup?.buckets.first { $0.window.lowercased().contains("5") || $0.name.lowercased().contains("5") }
        return AntigravityQuotaSnapshot(
            at: usage.at,
            geminiWeekUsed: gWeek?.usedPercent ?? 0,
            gemini5hUsed: g5h?.usedPercent ?? 0,
            claudeWeekUsed: cWeek?.usedPercent ?? 0,
            claude5hLeft: c5h.map { 100 - $0.usedPercent } ?? (cWeek.map { 100 - $0.usedPercent } ?? 100),
            resetTime: gWeek?.resetTime,
            claudeResetTime: cWeek?.resetTime
        )
    }

    static func record(_ usage: AntigravityUsage) {
        guard let snap = snapshot(from: usage) else { return }
        var items = read()
        if let last = items.last,
           snap.at.timeIntervalSince(last.at) < 300,
           last.geminiWeekUsed == snap.geminiWeekUsed,
           last.gemini5hUsed == snap.gemini5hUsed,
           last.claudeWeekUsed == snap.claudeWeekUsed {
            return
        }
        items.append(snap)
        let cutoff = snap.at.addingTimeInterval(-14 * 86_400)
        items = items.filter { $0.at >= cutoff }
        if items.count > 2000 { items = Array(items.suffix(2000)) }
        write(items)
    }
}

struct AntigravityQuotaMetrics {
    var geminiWeekUsed: Int
    var geminiWeekLeft: Int
    var gemini5hUsed: Int
    var gemini5hLeft: Int
    var claudeWeekUsed: Int
    var claudeWeekLeft: Int
    var claude5hLeft: Int
    var resetTime: Date
    var claudeResetTime: Date?
    var claudeRemainingText: String?
    var claudeElapsedDays: Double
    var claudeElapsedPercent: Double
    var claudeCurvePoints: [(Double, Double)]
    var claudePreBonusSegments: [[(Double, Double)]]
    var claudeBonusResetDays: [Double]
    var claudeHasBonusReset: Bool { !claudeBonusResetDays.isEmpty }
    var resetClockText: String
    var remainingText: String
    var elapsedDays: Double
    var elapsedPercent: Double
    var paceRatio: Double
    var projectedAtReset: Double
    var dailyBudget: Double
    var statusLabel: String
    var deltaText: String
    var isEvening: Bool
    var curvePoints: [(Double, Double)]
    var todayCurvePoints: [(Double, Double)]
    var now: Date
    var projRate: Double
    var preBonusSegments: [[(Double, Double)]]
    var bonusResetDays: [Double]
    var hasBonusReset: Bool { !bonusResetDays.isEmpty }
    var offWindowDays: [(Double, Double)]
    var targetCurvePoints: [(Double, Double)]
    var dailyActiveFractions: [Double]
    var barColor: NSColor
    var projColor: NSColor
    var pillBackground: NSColor
    var pillForeground: NSColor
    var tipBackground: NSColor
    var tipBorder: NSColor
    var tipForeground: NSColor

    /// Recurring weekly off-window: Saturday 12:00 PM through Sunday 12:00 PM local time (24h = 1.0 off day)
    static func offWindowIntervals(within start: Date, to end: Date, calendar cal: Calendar = .current) -> [(Date, Date)] {
        guard end > start else { return [] }
        var out: [(Date, Date)] = []
        var day = cal.startOfDay(for: start)
        while day < end {
            if cal.component(.weekday, from: day) == 7 { // Saturday
                if let offStart = cal.date(byAdding: .hour, value: 12, to: day),
                   let offEnd = cal.date(byAdding: .hour, value: 36, to: day) {
                    let s = max(start, offStart)
                    let e = min(end, offEnd)
                    if e > s { out.append((s, e)) }
                }
            }
            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return out
    }

    /// Active (working) days between `start` and `end`, subtracting any overlap with the Sat 12:00 → Sun 12:00 off window
    static func activeDays(from start: Date, to end: Date, calendar cal: Calendar = .current) -> Double {
        guard end > start else { return 0 }
        let total = end.timeIntervalSince(start)
        let off = offWindowIntervals(within: start, to: end, calendar: cal).reduce(0.0) { $0 + $1.1.timeIntervalSince($1.0) }
        return max(0, (total - off) / 86_400.0)
    }

    static func compute(from usage: AntigravityUsage, isEvening: Bool, now: Date = Date()) -> AntigravityQuotaMetrics? {
        guard let current = AntigravityQuotaHistory.snapshot(from: usage),
              let resetTime = current.resetTime else { return nil }
        let cal = Calendar.current
        let cycle: TimeInterval = 7 * 86_400
        let cycleStart = resetTime.addingTimeInterval(-cycle)
        let elapsedSec = max(0, min(cycle, now.timeIntervalSince(cycleStart)))
        let elapsedDays = elapsedSec / 86_400.0
        let remainingSec = max(0, resetTime.timeIntervalSince(now))
        let remD = Int(remainingSec) / 86_400
        let remH = (Int(remainingSec) % 86_400) / 3600

        // Active-day schedule subtracting Saturday 12:00 → Sunday 12:00 off window
        let totalActiveDays = max(1.0, activeDays(from: cycleStart, to: resetTime, calendar: cal))
        let activeElapsedDays = activeDays(from: cycleStart, to: min(now, resetTime), calendar: cal)
        let activeRemainingDays = max(0.05, activeDays(from: max(now, cycleStart), to: resetTime, calendar: cal))
        let elapsedFrac = max(0.01, activeElapsedDays / totalActiveDays)
        let elapsedPct = elapsedFrac * 100.0

        let offWindowDays = offWindowIntervals(within: cycleStart, to: resetTime, calendar: cal).map {
            (max(0, min(7, $0.0.timeIntervalSince(cycleStart) / 86_400.0)),
             max(0, min(7, $0.1.timeIntervalSince(cycleStart) / 86_400.0)))
        }
        var targetPts: [(Double, Double)] = [(0, 0)]
        for hour in stride(from: 6, through: 7 * 24, by: 6) {
            let t = cycleStart.addingTimeInterval(Double(hour) * 3600)
            let d = Double(hour) / 24.0
            let pct = (activeDays(from: cycleStart, to: t, calendar: cal) / totalActiveDays) * 100.0
            targetPts.append((d, pct))
        }
        let dailyActiveFractions: [Double] = (0..<7).map { day in
            let s = cycleStart.addingTimeInterval(Double(day) * 86_400)
            let e = cycleStart.addingTimeInterval(Double(day + 1) * 86_400)
            return activeDays(from: s, to: e, calendar: cal)
        }

        // Read same-periodic-cycle history first so we can separate a periodic reset from a mid-cycle bonus reset
        let history = AntigravityQuotaHistory.read()
        let sameGeminiCycle = history.filter { item in
            guard let rt = item.resetTime else { return false }
            return abs(rt.timeIntervalSince(resetTime)) < 60 && item.at >= cycleStart
        }

        let gUsed = current.geminiWeekUsed
        let gLeft = max(0, 100 - gUsed)

        // Detect mid-cycle bonus resets (used% drops >= 15% while periodic resetTime is unchanged)
        var bonusResetOffset = 0
        var bonusResetDays: [Double] = []
        var latestBonusResetAt: Date? = nil
        var preBonusSegments: [[(Double, Double)]] = []
        var activeSeg: [(Double, Double)] = []
        if let first = sameGeminiCycle.first, first.at > cycleStart {
            activeSeg.append((0, 0))
        } else {
            activeSeg.append((0, 0))
        }
        var prevUsed = 0
        for item in sameGeminiCycle where item.at > cycleStart && item.at < now {
            let d = max(0, min(7, item.at.timeIntervalSince(cycleStart) / 86_400.0))
            if prevUsed - item.geminiWeekUsed >= 15 {
                // Mid-cycle bonus reset! Close previous segment and start a fresh post-bonus segment
                bonusResetOffset += (prevUsed - item.geminiWeekUsed)
                bonusResetDays.append(d)
                latestBonusResetAt = item.at
                if activeSeg.count >= 2 { preBonusSegments.append(activeSeg) }
                activeSeg = [(d, Double(item.geminiWeekUsed))]
            } else {
                activeSeg.append((d, Double(item.geminiWeekUsed)))
            }
            prevUsed = max(prevUsed, item.geminiWeekUsed)
            if latestBonusResetAt == item.at { prevUsed = item.geminiWeekUsed }
        }
        if prevUsed - gUsed >= 15 {
            bonusResetOffset += (prevUsed - gUsed)
            bonusResetDays.append(elapsedDays)
            latestBonusResetAt = now
            if activeSeg.count >= 2 { preBonusSegments.append(activeSeg) }
            activeSeg = [(elapsedDays, Double(gUsed))]
        } else {
            activeSeg.append((elapsedDays, Double(gUsed)))
        }
        let pts = activeSeg

        // Use total cumulative consumption across the cycle (pre-bonus + post-bonus) for true daily burn rate,
        // while projecting the CURRENT post-bonus bucket from `gUsed` to the periodic `resetTime`.
        let cumulativeUsed = bonusResetOffset + gUsed
        let deltaVsPace = cumulativeUsed - Int(elapsedPct.rounded())
        let evenDailyRate = 100.0 / totalActiveDays
        let empiricalRate = (Double(cumulativeUsed) + 2.0 * evenDailyRate) / (activeElapsedDays + 2.0)
        let confidence = min(1.0, activeElapsedDays / 2.0)
        let projRate = evenDailyRate * (1.0 - confidence) + empiricalRate * confidence
        let proj = min(150.0, Double(gUsed) + activeRemainingDays * projRate)
        let ratio = activeElapsedDays < 1.0 ? (projRate / evenDailyRate) : (Double(cumulativeUsed) / elapsedPct)
        let dailyBudget = Double(gLeft) / activeRemainingDays

        // Claude & GPT's own 7-day cycle — completely independent periodic & bonus reset tracking
        let cReset = current.claudeResetTime
        let cCycleStart = cReset?.addingTimeInterval(-cycle)
        let cElapsedSec = cCycleStart.map { max(0, min(cycle, now.timeIntervalSince($0))) } ?? elapsedSec
        let cElapsedDays = cElapsedSec / 86_400.0
        let cRemainingText: String? = cReset.map { r in
            let s = max(0, Int(r.timeIntervalSince(now)))
            return "\(s / 86_400)d \((s % 86_400) / 3600)h"
        }
        let cElapsedPct: Double
        if let cReset, let cCycleStart {
            let cTotalActive = max(1.0, activeDays(from: cCycleStart, to: cReset, calendar: cal))
            let cActiveElapsed = activeDays(from: cCycleStart, to: min(now, cReset), calendar: cal)
            cElapsedPct = max(0.5, (cActiveElapsed / cTotalActive) * 100.0)
        } else {
            cElapsedPct = max(0.5, (cElapsedSec / cycle) * 100.0)
        }

        let sameClaudeCycle: [AntigravityQuotaSnapshot]
        if let cReset, let cCycleStart {
            sameClaudeCycle = history.filter { item in
                guard let rt = item.claudeResetTime else { return false }
                return abs(rt.timeIntervalSince(cReset)) < 60 && item.at >= cCycleStart
            }
        } else {
            sameClaudeCycle = []
        }

        var cPreBonusSegments: [[(Double, Double)]] = []
        var cBonusResetDays: [Double] = []
        var latestClaudeBonusResetAt: Date? = nil
        var cActiveSeg: [(Double, Double)] = []
        if cReset != nil, let cCycleStart {
            var cPrevUsed = 0
            if cCycleStart <= cycleStart {
                let atStart = sameClaudeCycle.last { $0.at <= cycleStart }?.claudeWeekUsed
                    ?? sameClaudeCycle.first?.claudeWeekUsed
                    ?? current.claudeWeekUsed
                cActiveSeg.append((0, Double(atStart)))
                cPrevUsed = atStart
            } else {
                let startDay = max(0, min(7, cCycleStart.timeIntervalSince(cycleStart) / 86_400.0))
                cActiveSeg.append((startDay, 0))
            }
            for item in sameClaudeCycle where item.at > cycleStart && item.at < now {
                let d = max(0, min(7, item.at.timeIntervalSince(cycleStart) / 86_400.0))
                if cPrevUsed - item.claudeWeekUsed >= 15 {
                    cBonusResetDays.append(d)
                    latestClaudeBonusResetAt = item.at
                    if cActiveSeg.count >= 2 { cPreBonusSegments.append(cActiveSeg) }
                    cActiveSeg = [(d, Double(item.claudeWeekUsed))]
                    cPrevUsed = item.claudeWeekUsed
                } else {
                    cActiveSeg.append((d, Double(item.claudeWeekUsed)))
                    cPrevUsed = max(cPrevUsed, item.claudeWeekUsed)
                }
            }
            if cPrevUsed - current.claudeWeekUsed >= 15 {
                cBonusResetDays.append(elapsedDays)
                latestClaudeBonusResetAt = now
                if cActiveSeg.count >= 2 { cPreBonusSegments.append(cActiveSeg) }
                cActiveSeg = [(elapsedDays, Double(current.claudeWeekUsed))]
            } else {
                cActiveSeg.append((elapsedDays, Double(current.claudeWeekUsed)))
            }
        }
        let cPts = cActiveSeg

        let statusLabel: String
        let barColor: NSColor
        var projColor: NSColor
        let pillBg: NSColor
        let pillFg: NSColor
        let tipBg: NSColor
        let tipBorder: NSColor
        let tipFg: NSColor

        if !bonusResetDays.isEmpty && proj <= 112 {
            statusLabel = "bonus"
            barColor = NSColor(hex: 0x22B8CF)
            projColor = NSColor(hex: 0x22B8CF)
            pillBg = adaptiveColor(NSColor(hex: 0x1098AD).withAlphaComponent(0.14), NSColor(hex: 0x22B8CF).withAlphaComponent(0.20))
            pillFg = adaptiveColor(NSColor(hex: 0x0B7285), NSColor(hex: 0x66D9E8))
            tipBg = adaptiveColor(NSColor(hex: 0x1098AD).withAlphaComponent(0.10), NSColor(hex: 0x22B8CF).withAlphaComponent(0.13))
            tipBorder = adaptiveColor(NSColor(hex: 0x1098AD).withAlphaComponent(0.25), NSColor(hex: 0x22B8CF).withAlphaComponent(0.30))
            tipFg = adaptiveColor(NSColor(hex: 0x0B5E6E), NSColor(hex: 0xC5F6FA))
        } else if deltaVsPace < -12 {
            statusLabel = "under pace"
            barColor = NSColor(hex: 0x4DA3FF)
            projColor = NSColor(hex: 0x4DA3FF)
            pillBg = adaptiveColor(NSColor(hex: 0x1C7ED6).withAlphaComponent(0.13), NSColor(hex: 0x5AC8FA).withAlphaComponent(0.18))
            pillFg = adaptiveColor(NSColor(hex: 0x1864AB), NSColor(hex: 0x5AC8FA))
            tipBg = adaptiveColor(NSColor(hex: 0x1C7ED6).withAlphaComponent(0.10), NSColor(hex: 0x4DA3FF).withAlphaComponent(0.13))
            tipBorder = adaptiveColor(NSColor(hex: 0x1C7ED6).withAlphaComponent(0.24), NSColor(hex: 0x4DA3FF).withAlphaComponent(0.30))
            tipFg = adaptiveColor(NSColor(hex: 0x154E85), NSColor(hex: 0xC4E2FF))
        } else if deltaVsPace > 12 {
            statusLabel = "over pace"
            barColor = NSColor(hex: 0xF08C00)
            projColor = NSColor(hex: 0xF08C00)
            pillBg = adaptiveColor(NSColor(hex: 0xF08C00).withAlphaComponent(0.14), NSColor(hex: 0xFFB340).withAlphaComponent(0.18))
            pillFg = adaptiveColor(NSColor(hex: 0xB86500), NSColor(hex: 0xFFB340))
            tipBg = adaptiveColor(NSColor(hex: 0xF08C00).withAlphaComponent(0.11), NSColor(hex: 0xF08C00).withAlphaComponent(0.14))
            tipBorder = adaptiveColor(NSColor(hex: 0xF08C00).withAlphaComponent(0.28), NSColor(hex: 0xFFB340).withAlphaComponent(0.30))
            tipFg = adaptiveColor(NSColor(hex: 0x8A4F00), NSColor(hex: 0xFFE0A3))
        } else {
            statusLabel = "on pace"
            barColor = NSColor(hex: 0x30C24B)
            projColor = proj > 112 ? NSColor(hex: 0xF08C00) : NSColor(hex: 0x30C24B)
            pillBg = adaptiveColor(NSColor(hex: 0x2F9E44).withAlphaComponent(0.13), NSColor(hex: 0x30C24B).withAlphaComponent(0.18))
            pillFg = adaptiveColor(NSColor(hex: 0x227834), NSColor(hex: 0x51CF66))
            tipBg = proj > 112
                ? adaptiveColor(NSColor(hex: 0xF08C00).withAlphaComponent(0.11), NSColor(hex: 0xF08C00).withAlphaComponent(0.14))
                : adaptiveColor(NSColor(hex: 0x2F9E44).withAlphaComponent(0.10), NSColor(hex: 0x2F9E44).withAlphaComponent(0.13))
            tipBorder = proj > 112
                ? adaptiveColor(NSColor(hex: 0xF08C00).withAlphaComponent(0.28), NSColor(hex: 0xFFB340).withAlphaComponent(0.30))
                : adaptiveColor(NSColor(hex: 0x2F9E44).withAlphaComponent(0.24), NSColor(hex: 0x30C24B).withAlphaComponent(0.28))
            tipFg = proj > 112
                ? adaptiveColor(NSColor(hex: 0x8A4F00), NSColor(hex: 0xFFE0A3))
                : adaptiveColor(NSColor(hex: 0x1E5F2C), NSColor(hex: 0xC7F2CF))
        }

        let startOfToday = cal.startOfDay(for: now)
        let deltaFloor = latestBonusResetAt.map { max($0, startOfToday) } ?? startOfToday
        let cDeltaFloor = latestClaudeBonusResetAt.map { max($0, startOfToday) } ?? startOfToday
        // Today's actual Gemini weekly curve mapped onto [0, 1] since local midnight (respecting any bonus reset today)
        let todayFloor = latestBonusResetAt.map { max($0, startOfToday) } ?? startOfToday
        let todaySamples = sameGeminiCycle.filter { $0.at >= todayFloor && $0.at <= now }
        var todayPts: [(Double, Double)] = []
        if let first = todaySamples.first {
            let startD = max(0, min(1, first.at.timeIntervalSince(startOfToday) / 86_400.0))
            if latestBonusResetAt != nil && latestBonusResetAt! >= startOfToday {
                todayPts.append((0, 0))
            } else {
                todayPts.append((0, Double(first.geminiWeekUsed)))
            }
            todayPts.append((startD, Double(first.geminiWeekUsed)))
            for item in todaySamples.dropFirst() {
                let d = max(0, min(1, item.at.timeIntervalSince(startOfToday) / 86_400.0))
                todayPts.append((d, Double(item.geminiWeekUsed)))
            }
        } else {
            todayPts.append((0, latestBonusResetAt != nil && latestBonusResetAt! >= startOfToday ? 0 : Double(gUsed)))
        }
        todayPts.append((max(0, min(1, now.timeIntervalSince(startOfToday) / 86_400.0)), Double(gUsed)))
        let deltaText: String
        if let latestBonusResetAt, latestBonusResetAt >= startOfToday {
            deltaText = "+\(gUsed)% G after bonus"
        } else if isEvening {
            let gRef = sameGeminiCycle.first { $0.at >= deltaFloor } ?? sameGeminiCycle.last { $0.at < deltaFloor }
            let cRef = sameClaudeCycle.first { $0.at >= cDeltaFloor } ?? sameClaudeCycle.last { $0.at < cDeltaFloor }
            let dg = gRef.map { max(0, gUsed - $0.geminiWeekUsed) } ?? gUsed
            let dc = cRef.map { max(0, current.claudeWeekUsed - $0.claudeWeekUsed) } ?? current.claudeWeekUsed
            deltaText = "+\(dg)% G, +\(dc)% C today"
        } else {
            let ref = sameGeminiCycle.last { $0.at < deltaFloor }
            if let ref {
                let dg = max(0, gUsed - ref.geminiWeekUsed)
                deltaText = "+\(dg)% overnight"
            } else {
                deltaText = "+\(gUsed)% this cycle"
            }
        }

        let resetFmt = DateFormatter()
        resetFmt.dateFormat = "EEE HH:mm"

        return AntigravityQuotaMetrics(
            geminiWeekUsed: gUsed,
            geminiWeekLeft: gLeft,
            gemini5hUsed: current.gemini5hUsed,
            gemini5hLeft: max(0, 100 - current.gemini5hUsed),
            claudeWeekUsed: current.claudeWeekUsed,
            claudeWeekLeft: max(0, 100 - current.claudeWeekUsed),
            claude5hLeft: current.claude5hLeft,
            resetTime: resetTime,
            claudeResetTime: cReset,
            claudeRemainingText: cRemainingText,
            claudeElapsedDays: cElapsedDays,
            claudeElapsedPercent: cElapsedPct,
            claudeCurvePoints: cPts,
            claudePreBonusSegments: cPreBonusSegments,
            claudeBonusResetDays: cBonusResetDays,
            resetClockText: resetFmt.string(from: resetTime),
            remainingText: "\(remD)d \(remH)h",
            elapsedDays: elapsedDays,
            elapsedPercent: elapsedPct,
            paceRatio: ratio,
            projectedAtReset: proj,
            dailyBudget: dailyBudget,
            statusLabel: statusLabel,
            deltaText: deltaText,
            isEvening: isEvening,
            curvePoints: pts,
            todayCurvePoints: todayPts,
            now: now,
            projRate: projRate,
            preBonusSegments: preBonusSegments,
            bonusResetDays: bonusResetDays,
            offWindowDays: offWindowDays,
            targetCurvePoints: targetPts,
            dailyActiveFractions: dailyActiveFractions,
            barColor: barColor,
            projColor: projColor,
            pillBackground: pillBg,
            pillForeground: pillFg,
            tipBackground: tipBg,
            tipBorder: tipBorder,
            tipForeground: tipFg
        )
    }
}

/// Smooth curved Antigravity arch mark, drawn in a flipped view
func drawAntigravityMark(in rect: NSRect, color: NSColor) {
    let sx = rect.width / 14, sy = rect.height / 16
    func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: rect.minX + x * sx, y: rect.minY + y * sy) }
    let path = NSBezierPath()
    path.move(to: pt(7.0, 2.0))
    path.curve(to: pt(12.4, 13.2), controlPoint1: pt(9.2, 2.0), controlPoint2: pt(10.7, 9.6))
    path.curve(to: pt(11.0, 13.6), controlPoint1: pt(12.8, 13.7), controlPoint2: pt(11.9, 14.0))
    path.curve(to: pt(7.0, 8.6), controlPoint1: pt(9.6, 12.5), controlPoint2: pt(8.5, 8.6))
    path.curve(to: pt(3.0, 13.6), controlPoint1: pt(5.5, 8.6), controlPoint2: pt(4.4, 12.5))
    path.curve(to: pt(1.6, 13.2), controlPoint1: pt(2.1, 14.0), controlPoint2: pt(1.2, 13.7))
    path.curve(to: pt(7.0, 2.0), controlPoint1: pt(3.3, 9.6), controlPoint2: pt(4.8, 2.0))
    path.close()
    color.setFill()
    path.fill()
}

func agyToolPath() -> String? {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let candidates = [
        "\(home)/.local/bin/agy",
        "/usr/local/bin/agy",
        "/opt/homebrew/bin/agy",
        "/Applications/Antigravity.app/Contents/Resources/app/bin/agy",
    ]
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
}

func parseAntigravityUsage(data: Data, at: Date = Date()) -> AntigravityUsage? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let command = root["command"] as? [String: Any],
          let payload = command["data"] as? [String: Any],
          let rawGroups = payload["groups"] as? [[String: Any]] else { return nil }
    let isoFrac = ISO8601DateFormatter()
    isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let isoPlain = ISO8601DateFormatter()

    var groups: [AntigravityGroup] = []
    for rawGroup in rawGroups {
        let groupName = rawGroup["name"] as? String ?? "Antigravity"
        let groupDesc = rawGroup["description"] as? String ?? ""
        let rawBuckets = rawGroup["buckets"] as? [[String: Any]] ?? []
        var buckets: [AntigravityBucket] = []
        for rawBucket in rawBuckets {
            guard let remaining = jsonNumber(rawBucket["remaining_fraction"]) else { continue }
            let id = rawBucket["id"] as? String ?? groupName
            let name = rawBucket["name"] as? String ?? "Limit"
            let window = rawBucket["window"] as? String ?? ""
            let reset = (rawBucket["reset_time"] as? String).flatMap { isoFrac.date(from: $0) ?? isoPlain.date(from: $0) }
            buckets.append(AntigravityBucket(id: id, name: name, window: window,
                                             remainingFraction: min(1, max(0, remaining)), resetTime: reset))
        }
        if !buckets.isEmpty {
            groups.append(AntigravityGroup(name: groupName, description: groupDesc, buckets: buckets))
        }
    }
    guard !groups.isEmpty else { return nil }
    return AntigravityUsage(groups: groups, at: at)
}

func fetchAntigravityUsage() -> AntigravityUsage? {
    guard let tool = agyToolPath() else { return nil }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = ["usage", "--json"]
    process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
    let pipe = Pipe()
    let errors = Pipe()
    process.standardOutput = pipe
    process.standardError = errors
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: killer)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    _ = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    killer.cancel()
    guard process.terminationStatus == 0, let parsed = parseAntigravityUsage(data: data) else { return nil }
    parsed.save()
    return parsed
}

// MARK: - Kiro credits between Kiro's own readings

let kiroLogsFolder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Kiro/logs")

/// The credits one Kiro chat turn used, from a `usage_summary` line in a session's `messages.jsonl`
func kiroTurnCredits(line: Substring) -> (at: Date, credits: Double)? {
    guard line.contains("\"usage_summary\""),
          let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
          let stamp = (json["timestamp"] as? String).flatMap({ kiroISO.date(from: $0) }),
          let payload = json["payload"] as? [String: Any], payload["type"] as? String == "usage_summary" else { return nil }
    let turns = payload["promptTurnSummaries"] as? [[String: Any]] ?? []
    let credits = turns.filter { ($0["unit"] as? String ?? "credit") == "credit" }.reduce(0.0) { $0 + (jsonNumber($1["usage"]) ?? 0) }
    return (stamp, credits)
}

/// Kiro's balance in real time. Kiro writes an official reading to its log only now and then, but every chat turn
/// records the credits it used as it ends. So the balance is the last reading less the turns since; each new reading
/// starts the count again. Only the new end of each chat file is read. Use from one queue at a time.
final class KiroLiveCredits {
    private var anchor: KiroUsage?
    private var logStamp = ""
    private var files: [String: (offset: UInt64, credits: Double, last: Date?)] = [:]
    private let logs: URL
    private let sessions: URL

    init(logs: URL = kiroLogsFolder, sessions: URL = kiroSessionsFolder) {
        self.logs = logs
        self.sessions = sessions
    }

    /// Kiro's log files and their sizes and times, so the log is only read again when it changed
    private func logFingerprint() -> String {
        let fm = FileManager.default
        var parts: [String] = []
        for session in (try? fm.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil)) ?? [] {
            for window in (try? fm.contentsOfDirectory(at: session, includingPropertiesForKeys: nil)) ?? [] where window.lastPathComponent.hasPrefix("window") {
                let file = window.appendingPathComponent("exthost/kiro.kiroAgent/q-client.log")
                guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
                parts.append("\(file.path):\(values.fileSize ?? 0):\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)")
            }
        }
        return parts.sorted().joined(separator: "|")
    }

    func update() -> KiroUsage? {
        let stamp = logFingerprint()
        if stamp != logStamp || anchor == nil {
            logStamp = stamp
            if let fresh = readKiroUsage(logs: logs), anchor == nil || fresh.at != anchor!.at {
                anchor = fresh
                files = [:]
            }
        }
        guard let anchor else { return nil }
        let fm = FileManager.default
        var spent = 0.0
        var latest = anchor.at
        for workspace in (try? fm.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil)) ?? [] {
            for folder in (try? fm.contentsOfDirectory(at: workspace, includingPropertiesForKeys: nil)) ?? [] where folder.lastPathComponent.hasPrefix("sess_") {
                let file = folder.appendingPathComponent("messages.jsonl")
                guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                      let modified = values.contentModificationDate, modified >= anchor.at else { continue }
                let size = UInt64(values.fileSize ?? 0)
                var state = files[file.path] ?? (offset: 0, credits: 0, last: nil)
                if size < state.offset { state = (offset: 0, credits: 0, last: nil) } // the file was rewritten
                if size > state.offset, let handle = try? FileHandle(forReadingFrom: file) {
                    handle.seek(toFileOffset: state.offset)
                    let data = handle.readData(ofLength: Int(size - state.offset))
                    try? handle.close()
                    // Only whole lines; a line still being written is read next time
                    if let end = data.lastIndex(of: UInt8(ascii: "\n")) {
                        let chunk = data[data.startIndex...end]
                        for line in String(decoding: chunk, as: UTF8.self).split(separator: "\n") {
                            guard let turn = kiroTurnCredits(line: line), turn.at > anchor.at else { continue }
                            state.credits += turn.credits
                            state.last = max(state.last ?? turn.at, turn.at)
                        }
                        state.offset += UInt64(chunk.count)
                    }
                }
                files[file.path] = state
                spent += state.credits
                if let last = state.last { latest = max(latest, last) }
            }
        }
        return KiroUsage(left: max(0, anchor.left - spent), limit: anchor.limit, expires: anchor.expires, at: latest)
    }
}

// MARK: - Agents, schedules and automations from Claude, Cursor and Kiro

enum AutomationApp: Equatable { case claude, cursor, kiro, antigravity }

/// A task an app runs on a schedule. Claude's come from the desktop app's `scheduled-tasks.json`, Kiro's from Kiro Crew's `crons.json`
struct ScheduledTask {
    let app: AutomationApp
    let id: String
    let name: String
    var cron: String? = nil
    var fireAt: Date? = nil
    var every: TimeInterval? = nil
    var enabled = true
    var paused = false
    var lastRun: Date? = nil
    var created: Date? = nil
    var failed = false
    /// Where a click goes: the task's latest run in Claude, or the job in Kiro Crew
    var link: String? = nil
}

/// A Cursor cloud agent: only its name and times are read
struct CloudAgentRun { let name: String; let started: Date; let lastActivity: Date; var id = "" }

/// A cron line: minute, hour, day of month, month, day of week. Numbers, `*`, ranges, lists and steps; no names
struct CronSpec {
    let minutes: Set<Int>, hours: Set<Int>, days: Set<Int>, months: Set<Int>, weekdays: Set<Int>
    let anyDay: Bool, anyWeekday: Bool

    init?(_ text: String) {
        let parts = text.split(separator: " ").map(String.init)
        guard parts.count == 5,
              let m = CronSpec.field(parts[0], 0...59), let h = CronSpec.field(parts[1], 0...23),
              let d = CronSpec.field(parts[2], 1...31), let mo = CronSpec.field(parts[3], 1...12),
              let w = CronSpec.field(parts[4], 0...7) else { return nil }
        minutes = m; hours = h; days = d; months = mo
        weekdays = Set(w.map { $0 == 7 ? 0 : $0 })
        anyDay = parts[2] == "*"; anyWeekday = parts[4] == "*"
    }

    static func field(_ text: String, _ range: ClosedRange<Int>) -> Set<Int>? {
        var out = Set<Int>()
        for piece in text.split(separator: ",") {
            let stepParts = piece.split(separator: "/", maxSplits: 1).map(String.init)
            let step = stepParts.count == 2 ? Int(stepParts[1]) : 1
            guard let step, step > 0 else { return nil }
            var low = range.lowerBound, high = range.upperBound
            if stepParts[0] != "*" {
                let bounds = stepParts[0].split(separator: "-", maxSplits: 1).compactMap { Int($0) }
                guard !bounds.isEmpty, bounds.count == stepParts[0].split(separator: "-").count else { return nil }
                low = bounds[0]; high = bounds.count == 2 ? bounds[1] : (stepParts.count == 2 ? range.upperBound : bounds[0])
            }
            guard range.contains(low), range.contains(high), low <= high else { return nil }
            out.formUnion(stride(from: low, through: high, by: step))
        }
        return out.isEmpty ? nil : out
    }

    /// Cron's day rule: when both day fields are set, either one matching is enough
    func dayMatches(_ day: Int, weekday: Int) -> Bool {
        if anyDay && anyWeekday { return true }
        if anyDay { return weekdays.contains(weekday) }
        if anyWeekday { return days.contains(day) }
        return days.contains(day) || weekdays.contains(weekday)
    }

    /// Every time it fires from `start` up to `end`, in local time, at most `limit`
    func fires(from start: Date, to end: Date, calendar: Calendar = .current, limit: Int = 200) -> [Date] {
        var out: [Date] = []
        var day = calendar.startOfDay(for: start)
        while day < end && out.count < limit {
            let parts = calendar.dateComponents([.year, .month, .day, .weekday], from: day)
            if months.contains(parts.month!), dayMatches(parts.day!, weekday: parts.weekday! - 1) {
                for hour in hours.sorted() {
                    for minute in minutes.sorted() {
                        guard let at = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) else { continue }
                        if at >= start && at < end { out.append(at) }
                    }
                }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return Array(out.prefix(limit))
    }

    /// "Every day at 10:00", "Thu, Fri at 09:00, 17:00", or "Some days at 09:00"
    func describe() -> String {
        let times = hours.sorted().flatMap { h in minutes.sorted().map { String(format: "%02d:%02d", h, $0) } }
        let at = times.count <= 3 ? " at " + times.joined(separator: ", ") : ", \(times.count) times a day"
        if anyDay && anyWeekday && months.count == 12 { return "Every day" + at }
        if anyDay && months.count == 12 {
            let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
            if weekdays == [1, 2, 3, 4, 5] { return "Weekdays" + at }
            return weekdays.sorted().map { names[$0] }.joined(separator: ", ") + at
        }
        return "Some days" + at
    }
}

/// When a task runs between two times: its cron, its one fire time, or its repeat interval
func scheduledFires(_ task: ScheduledTask, from start: Date, to end: Date) -> [Date] {
    if let cron = task.cron, let spec = CronSpec(cron) { return spec.fires(from: start, to: end) }
    if let at = task.fireAt { return at >= start && at < end ? [at] : [] }
    if let every = task.every, every >= 60 {
        var next = (task.lastRun ?? task.created ?? start).addingTimeInterval(every)
        var out: [Date] = []
        while next < end && out.count < 200 {
            if next >= start { out.append(next) }
            next = next.addingTimeInterval(every)
        }
        return out
    }
    return []
}

/// How a task's schedule reads in a row
func scheduleText(_ task: ScheduledTask) -> String {
    if let cron = task.cron { return CronSpec(cron)?.describe() ?? "On a schedule" }
    if let at = task.fireAt { return "Once, " + shortWhen(at) }
    if let every = task.every { return every >= 3600 ? "Every \(Int(every / 3600)) h" : "Every \(Int(every / 60)) min" }
    return "When you run it"
}

/// "10:00 AM", "Yesterday 10:00 AM" or "6 Nov 10:00 AM"
func shortWhen(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    let clock = DateFormatter()
    clock.timeStyle = .short
    clock.dateStyle = .none
    if calendar.isDate(date, inSameDayAs: now) { return clock.string(from: date) }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
        return "Yesterday " + clock.string(from: date)
    }
    let day = DateFormatter()
    day.dateFormat = "d MMM"
    return day.string(from: date) + " " + clock.string(from: date)
}

/// "in 42m", "in 8h 42m"
func untilText(_ seconds: TimeInterval) -> String {
    let minutes = max(0, Int((seconds / 60).rounded(.up)))
    return minutes < 60 ? "in \(minutes)m" : "in \(minutes / 60)h \(minutes % 60)m"
}

/// Links back to the app each row came from. Every app has its own scheme; an app with no link to the item is just opened.
/// Computed, because the bundle IDs are set further down this file
var claudeAppLink: String { "mochi-app://" + claudeBundleID }
var cursorAppLink: String { "mochi-app://" + cursorBundleID }
/// Letters, digits and "-_." pass through a link's query as they are; anything else is percent-encoded
let linkSafe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
func claudeSessionLink(_ local: String) -> String { "claude://code/continue?session=\(local)&source=mochi" }
func cursorCloudAgentLink(_ id: String) -> String {
    "cursor://anysphere.cursor-deeplink/background-agent?bcId=" + (id.addingPercentEncoding(withAllowedCharacters: linkSafe) ?? id)
}
func kiroCrewLink(slot: String?) -> String {
    guard let slot, !slot.isEmpty, let encoded = slot.addingPercentEncoding(withAllowedCharacters: linkSafe) else { return "kirocrew://" }
    return "kirocrew://chat?sid=" + encoded
}

/// Claude's chats by their Claude Code session, and each scheduled task's newest run, from the app's own session files
struct ClaudeRunIndex {
    var localByCli: [String: String] = [:]
    var latestRunByTask: [String: String] = [:]
}

func readClaudeRunIndex(root: URL = FileManager.default.homeDirectoryForCurrentUser
                          .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")) -> ClaudeRunIndex {
    let fm = FileManager.default
    var index = ClaudeRunIndex()
    var newest: [String: Double] = [:]
    for account in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
        for space in (try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
            for file in (try? fm.contentsOfDirectory(at: space, includingPropertiesForKeys: nil)) ?? []
            where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let local = json["sessionId"] as? String else { continue }
                if let cli = json["cliSessionId"] as? String { index.localByCli[cli] = local }
                if let task = json["scheduledTaskId"] as? String, !task.isEmpty, (json["isArchived"] as? Bool) != true {
                    let at = jsonNumber(json["lastActivityAt"]) ?? jsonNumber(json["createdAt"]) ?? 0
                    if at >= newest[task, default: -1] {
                        newest[task] = at
                        index.latestRunByTask[task] = local
                    }
                }
            }
        }
    }
    return index
}

/// A run counts as missed once it is this late and the task has not run since it was due
let missedGrace: TimeInterval = 15 * 60

func ranSince(_ task: ScheduledTask, _ due: Date) -> Bool { (task.lastRun ?? .distantPast) >= due }

/// Claude's scheduled tasks. Only the name, schedule, on/off flag and run times are read, never the task's prompt
func readClaudeScheduledTasks(root: URL = FileManager.default.homeDirectoryForCurrentUser
                                .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")) -> [ScheduledTask] {
    let fm = FileManager.default
    var found: [String: ScheduledTask] = [:]
    for account in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
        for space in (try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
            let file = space.appendingPathComponent("scheduled-tasks.json")
            guard let data = try? Data(contentsOf: file),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tasks = json["scheduledTasks"] as? [[String: Any]] else { continue }
            for item in tasks {
                guard let id = item["id"] as? String else { continue }
                let name = (item["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
                var task = ScheduledTask(app: .claude, id: id, name: name)
                task.cron = item["cronExpression"] as? String
                task.fireAt = jsonNumber(item["fireAt"]).map { Date(timeIntervalSince1970: $0 / 1000) }
                task.enabled = item["enabled"] as? Bool ?? true
                task.lastRun = (item["lastRunAt"] as? String).flatMap { kiroISO.date(from: $0) }
                task.created = jsonNumber(item["createdAt"]).map { Date(timeIntervalSince1970: $0 / 1000) }
                found[id] = task
            }
        }
    }
    return found.values.sorted { $0.name < $1.name }
}

/// A time Kiro wrote as seconds or milliseconds
func kiroStamp(_ any: Any?) -> Date? {
    guard let value = jsonNumber(any), value > 0 else { return nil }
    return Date(timeIntervalSince1970: value > 100_000_000_000 ? value / 1000 : value)
}

/// Kiro Crew's scheduled jobs. Only the name, schedule, state and run times are read, never the job's message
func readKiroCrons(file: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".kiro/crew/crons.json")) -> [ScheduledTask] {
    guard let data = try? Data(contentsOf: file),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let jobs = json["jobs"] as? [[String: Any]] else { return [] }
    return jobs.compactMap { job in
        guard let id = job["id"] as? String else { return nil }
        var task = ScheduledTask(app: .kiro, id: id, name: (job["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Kiro job")
        let schedule = job["schedule"] as? [String: Any] ?? [:]
        switch schedule["kind"] as? String {
        case "cron": task.cron = schedule["cron_expr"] as? String
        case "every": task.every = jsonNumber(schedule["every_secs"])
        case "at": task.fireAt = kiroStamp(schedule["at_ts"])
        default: break
        }
        task.enabled = job["enabled"] as? Bool ?? true
        task.paused = (job["user_paused"] as? Bool ?? false) || (job["auto_paused"] as? Bool ?? false)
        task.lastRun = kiroStamp(job["last_run_ts"])
        task.created = kiroStamp(job["created_ts"])
        if let status = (job["last_status"] as? String)?.lowercased() { task.failed = status.contains("fail") || status.contains("error") }
        task.link = kiroCrewLink(slot: job["session_key"] as? String)
        return task
    }
}

/// Cursor's cloud agents from its state database, read only. Only the agent list is asked for; the sign-in token stays in Cursor
func readCursorCloudAgents(db: URL = FileManager.default.homeDirectoryForCurrentUser
                            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")) -> [CloudAgentRun] {
    guard FileManager.default.fileExists(atPath: db.path) else { return [] }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = ["-readonly", "-json", "-cmd", ".timeout 2000", db.path,
                         "SELECT value FROM ItemTable WHERE key LIKE 'cloudAgentRepository.agents.%';"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()
    do { try process.run() } catch { return [] }
    let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: killer)
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    killer.cancel()
    return parseCursorCloudAgents(output)
}

/// sqlite3's `-json` rows, each holding one JSON list of agents
func parseCursorCloudAgents(_ output: Data) -> [CloudAgentRun] {
    guard let rows = try? JSONSerialization.jsonObject(with: output) as? [[String: Any]] else { return [] }
    var runs: [CloudAgentRun] = []
    for row in rows {
        guard let text = row["value"] as? String,
              let list = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] else { continue }
        for agent in list {
            guard let created = jsonNumber(agent["createdAt"]) else { continue }
            let active = jsonNumber(agent["lastMessageActivityAtMs"]) ?? jsonNumber(agent["updatedAt"]) ?? created
            let name = (agent["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Cloud agent"
            runs.append(CloudAgentRun(name: name, started: Date(timeIntervalSince1970: created / 1000),
                                      lastActivity: Date(timeIntervalSince1970: active / 1000), id: agent["bcId"] as? String ?? ""))
        }
    }
    return runs
}

/// Kiro Crew's own runs: sessions in Crew's workspaces that are in progress
func readKiroCrewRuns(root: URL = kiroSessionsFolder) -> [KiroSession] {
    let fm = FileManager.default
    var found: [KiroSession] = []
    for workspace in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] where workspace.lastPathComponent != "cli" {
        for folder in (try? fm.contentsOfDirectory(at: workspace, includingPropertiesForKeys: nil)) ?? [] where folder.lastPathComponent.hasPrefix("sess_") {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("session.json")),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["status"] as? String == "in_progress",
                  let path = (json["workspacePaths"] as? [String])?.first,
                  path.contains("/.kiro/") || path.contains("kirocrew-workspace"),
                  let updated = (json["lastModifiedAt"] as? String).flatMap({ kiroISO.date(from: $0) }) else { continue }
            let title = (json["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Kiro Crew run"
            found.append(KiroSession(id: folder.lastPathComponent, title: title, status: .running, updatedAt: updated, folder: folder))
        }
    }
    return found
}

/// A Cursor agent run on this Mac, from its transcript in ~/.cursor/projects: only its task line and times are read
struct CursorAgentRun {
    let id: String
    let title: String
    let started: Date
    let lastActivity: Date
    let isSubagent: Bool
    let link: String
}

/// The text of a Cursor transcript's first message
func cursorFirstMessageText(head: String) -> String {
    guard let line = head.split(separator: "\n", maxSplits: 1).first,
          let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
          let message = json["message"] as? [String: Any] else { return "" }
    if let text = message["content"] as? String { return text }
    return (message["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.first ?? ""
}

/// A run's title from its task: the task's bold heading if it has one, otherwise its first line that is not a header such as
/// "Full Repository Path: /Users/…" or a timestamp. Markdown marks are taken out
func cursorRunTitle(head: String, isSubagent: Bool) -> String {
    var text = cursorFirstMessageText(head: head)
    if let open = text.range(of: "<user_query>") {
        let rest = text[open.upperBound...]
        text = String(rest.range(of: "</user_query>").map { rest[..<$0.lowerBound] } ?? rest)
    }
    let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { line in
        guard !line.isEmpty, !line.hasPrefix("<timestamp>") else { return false }
        // "Key: /a/path" or "Key:" alone is a header, not the task
        if let colon = line.firstIndex(of: ":"), line.distance(from: line.startIndex, to: colon) <= 32 {
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.isEmpty || value.hasPrefix("/") || value.hasPrefix("~") || value.hasPrefix("`") { return false }
        }
        return true
    }
    let pick = lines.first { $0.hasPrefix("**") && $0.hasSuffix("**") && $0.count > 4 } ?? lines.first ?? ""
    let clean = pick.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
    return cursorQueryText(Substring(clean)) ?? (isSubagent ? "Cursor subagent" : "Cursor agent")
}

/// Cursor's agents from the last day: each agent writing now, and every subagent. Finished main agents are chats, in the chat list
func readCursorAgentRuns(now: Date = Date(), within: TimeInterval = 86_400, root: URL = cursorProjectsFolder) -> [CursorAgentRun] {
    let fm = FileManager.default
    var runs: [CursorAgentRun] = []
    for project in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
        let transcripts = project.appendingPathComponent("agent-transcripts")
        guard let sessions = try? fm.contentsOfDirectory(at: transcripts, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
        var workspace: String?? = nil
        for session in sessions where (try? session.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let id = session.lastPathComponent
            var files: [(URL, Bool)] = [(session.appendingPathComponent("\(id).jsonl"), false)]
            for file in (try? fm.contentsOfDirectory(at: session.appendingPathComponent("subagents"), includingPropertiesForKeys: nil)) ?? []
            where file.pathExtension == "jsonl" { files.append((file, true)) }
            for (file, isSubagent) in files {
                guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey]),
                      let modified = values.contentModificationDate else { continue }
                // A main agent counts only while it is working; a subagent counts for the whole day
                let age = now.timeIntervalSince(modified)
                guard isSubagent ? age < within : agentActive(lastActivity: modified, now: now) else { continue }
                if workspace == nil { workspace = .some(cursorWorkspacePath(fromProject: project.lastPathComponent)) }
                let head = cursorTranscriptEnds(url: file, headBytes: 8192, tailBytes: 1).head
                runs.append(CursorAgentRun(id: file.deletingPathExtension().lastPathComponent, title: cursorRunTitle(head: head, isSubagent: isSubagent),
                                           started: values.creationDate ?? modified, lastActivity: modified, isSubagent: isSubagent,
                                           link: cursorAgentLink(id: id, workspace: workspace ?? nil)))
            }
        }
    }
    return runs.sorted { $0.lastActivity > $1.lastActivity }
}

/// Everything read from disk for the box, refreshed in the background
struct AutomationSources {
    var tasks: [ScheduledTask] = []
    var cloud: [CloudAgentRun] = []
    var crew: [KiroSession] = []
    var claude = ClaudeRunIndex()
    /// Claude's agents from the last day, finished ones included, for the morning brief's Agent runs
    var claudeAgents: [AgentRun] = []
    /// Cursor's agents and subagents on this Mac from the last day
    var cursorAgents: [CursorAgentRun] = []
}

func readAutomationSources() -> AutomationSources {
    let index = readClaudeRunIndex()
    let claudeTasks = readClaudeScheduledTasks().map { task -> ScheduledTask in
        var task = task
        task.link = index.latestRunByTask[task.id].map(claudeSessionLink) ?? claudeAppLink
        return task
    }
    return AutomationSources(tasks: claudeTasks + readKiroCrons(), cloud: readCursorCloudAgents(), crew: readKiroCrewRuns(), claude: index,
                             claudeAgents: readAgents(now: Date(), within: 86_400, limit: 20), cursorAgents: readCursorAgentRuns())
}

enum AutomationTone { case running, upcoming, ok, missed, muted }

func appKey(_ app: AutomationApp) -> String {
    switch app {
    case .claude: return "claude"
    case .cursor: return "cursor"
    case .kiro: return "kiro"
    case .antigravity: return "antigravity"
    }
}
func automationApp(_ key: String) -> AutomationApp? {
    ["claude": .claude, "cursor": .cursor, "kiro": .kiro, "antigravity": .antigravity][key]
}
func taskKey(_ task: ScheduledTask) -> String { appKey(task.app) + ":task:" + task.id }

/// Something hidden from Mochi. It still runs in its app; Mochi only stops showing it. Kept with its name, so the
/// Hidden list can show it even when it has not come up lately
struct HiddenAutomation: Codable, Equatable {
    let key: String
    let title: String
    let app: String
    let detail: String
}

var hiddenAutomationsFile: URL { mochiFolder.appendingPathComponent("hidden-automations.json") }

func readHiddenAutomations(_ url: URL = hiddenAutomationsFile) -> [HiddenAutomation] {
    guard let data = try? Data(contentsOf: url) else { return [] }
    return (try? JSONDecoder().decode([HiddenAutomation].self, from: data)) ?? []
}

func writeHiddenAutomations(_ items: [HiddenAutomation], to url: URL = hiddenAutomationsFile) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let data = try? JSONEncoder().encode(items) { try? data.write(to: url, options: .atomic) }
}

/// The snapshot without what you hid
func withoutHidden(_ snap: AutomationSnapshot, hidden: Set<String>) -> AutomationSnapshot {
    guard !hidden.isEmpty else { return snap }
    func keep(_ rows: [AutomationRow]) -> [AutomationRow] { rows.filter { !hidden.contains($0.key) } }
    return AutomationSnapshot(running: keep(snap.running), upcoming: keep(snap.upcoming), recent: keep(snap.recent),
                              today: keep(snap.today), missed: keep(snap.missed), agentRuns: keep(snap.agentRuns))
}

/// Kiro Crew's own command line. Mochi runs it to pause, resume or delete a job, never edits Kiro Crew's files
var kirocrewBinary: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".kiro/crew/kirocrew-bin/kirocrew") }
enum KiroCronCommand: String { case pause, resume, remove }

/// Job IDs are short letters and digits, such as "b09c4bcf"; anything else is not passed on. It may not start with "-",
/// so kirocrew can never read it as an option
func kiroJobIDValid(_ id: String) -> Bool {
    guard let first = id.first, first.isASCII, first.isLetter || first.isNumber, id.count <= 64 else { return false }
    return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
}

func kiroCronArguments(_ command: KiroCronCommand, job: String) -> [String]? {
    kiroJobIDValid(job) ? ["cron", command.rawValue, job] : nil
}

/// Runs one `kirocrew cron` command off the main thread, as separate arguments with no shell, and reports back on the main thread
func runKiroCron(_ command: KiroCronCommand, job: String, binary: URL = kirocrewBinary, done: @escaping (Bool) -> Void) {
    guard let arguments = kiroCronArguments(command, job: job), FileManager.default.isExecutableFile(atPath: binary.path) else {
        done(false)
        return
    }
    DispatchQueue.global(qos: .userInitiated).async {
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        var ok = false
        do {
            try process.run()
            let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: killer)
            process.waitUntilExit()
            killer.cancel()
            ok = process.terminationStatus == 0
        } catch {
            ok = false
        }
        DispatchQueue.main.async { done(ok) }
    }
}

struct AutomationRow {
    let app: AutomationApp
    let title: String
    let detail: String
    let right: String
    let tone: AutomationTone
    let at: Date
    var link: String? = nil
    /// What Hide remembers: one key per task, agent or job, the same on every row it appears in
    var key: String = ""
    /// A Kiro Crew job's ID, so its row can pause, resume or delete it, and whether it is paused now
    var kiroJob: String? = nil
    var kiroPaused = false
}

/// What the box and the morning brief show: running now, coming up today, the last day, today's whole schedule, and what was missed
struct AutomationSnapshot {
    var running: [AutomationRow] = []
    var upcoming: [AutomationRow] = []
    var recent: [AutomationRow] = []
    var today: [AutomationRow] = []
    var missed: [AutomationRow] = []
    /// Agent runs in the last day: running ones first, then finished ones, newest first
    var agentRuns: [AutomationRow] = []
}

func automationSnapshot(sources: AutomationSources, agents: [AgentRun], now: Date, calendar: Calendar = .current) -> AutomationSnapshot {
    var snap = AutomationSnapshot()
    // Running now: Claude's agents, Cursor's cloud agents and Kiro Crew's runs that did something lately
    for run in agents where agentActive(lastActivity: run.lastActivity, now: now) {
        snap.running.append(AutomationRow(app: .claude, title: run.task, detail: "Agent",
                                          right: elapsedText(Int(now.timeIntervalSince(run.started))), tone: .running, at: run.started,
                                          link: sources.claude.localByCli[run.session].map(claudeSessionLink) ?? claudeAppLink,
                                          key: "claude:agent:" + run.id))
    }
    for run in sources.cursorAgents where agentActive(lastActivity: run.lastActivity, now: now) {
        snap.running.append(AutomationRow(app: .cursor, title: run.title, detail: run.isSubagent ? "Subagent" : "Agent",
                                          right: elapsedText(Int(now.timeIntervalSince(run.started))), tone: .running, at: run.started,
                                          link: run.link, key: "cursor:agent:" + run.id))
    }
    for agent in sources.cloud where now.timeIntervalSince(agent.lastActivity) < 180 {
        snap.running.append(AutomationRow(app: .cursor, title: agent.name, detail: "Cloud agent",
                                          right: elapsedText(Int(now.timeIntervalSince(agent.started))), tone: .running, at: agent.started,
                                          link: agent.id.isEmpty ? cursorAppLink : cursorCloudAgentLink(agent.id),
                                          key: "cursor:cloud:" + (agent.id.isEmpty ? agent.name : agent.id)))
    }
    for run in sources.crew where now.timeIntervalSince(run.updatedAt) < 600 {
        snap.running.append(AutomationRow(app: .kiro, title: run.title, detail: "Kiro Crew", right: "running", tone: .running, at: run.updatedAt,
                                          link: kiroCrewLink(slot: nil), key: "kiro:crew:" + run.id))
    }
    snap.running.sort { $0.at > $1.at }

    let dayStart = calendar.startOfDay(for: now)
    let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? now.addingTimeInterval(86_400)
    let dayAgo = now.addingTimeInterval(-86_400)
    for task in sources.tasks {
        let off = !task.enabled || task.paused
        // A one-off task that already ran, or a Claude task that was switched off, has nothing more to show
        if !task.enabled && task.app == .claude { 
            if let last = task.lastRun, last >= dayAgo {
                snap.recent.append(AutomationRow(app: task.app, title: task.name, detail: shortWhen(last, now: now), right: "✓ Ran", tone: .ok, at: last, link: task.link, key: taskKey(task), kiroJob: task.app == .kiro ? task.id : nil, kiroPaused: !task.enabled || task.paused))
            }
            continue
        }
        let schedule = scheduleText(task)
        for fire in scheduledFires(task, from: dayStart, to: dayEnd) {
            if off {
                snap.today.append(AutomationRow(app: task.app, title: task.name, detail: schedule + " · paused", right: "Paused", tone: .muted, at: fire, link: task.link, key: taskKey(task), kiroJob: task.app == .kiro ? task.id : nil, kiroPaused: !task.enabled || task.paused))
                if fire >= now {
                    snap.upcoming.append(AutomationRow(app: task.app, title: task.name, detail: schedule + " · paused", right: "Paused", tone: .muted, at: fire, link: task.link, key: taskKey(task), kiroJob: task.app == .kiro ? task.id : nil, kiroPaused: !task.enabled || task.paused))
                }
            } else if fire >= now {
                let row = AutomationRow(app: task.app, title: task.name, detail: schedule, right: untilText(fire.timeIntervalSince(now)), tone: .upcoming, at: fire, link: task.link, key: taskKey(task), kiroJob: task.app == .kiro ? task.id : nil, kiroPaused: !task.enabled || task.paused)
                snap.today.append(row)
                snap.upcoming.append(row)
            } else if ranSince(task, fire) {
                snap.today.append(AutomationRow(app: task.app, title: task.name, detail: shortWhen(fire, now: now), right: "✓ Ran", tone: .ok, at: fire, link: task.link, key: taskKey(task), kiroJob: task.app == .kiro ? task.id : nil, kiroPaused: !task.enabled || task.paused))
            } else if now.timeIntervalSince(fire) > missedGrace {
                snap.today.append(AutomationRow(app: task.app, title: task.name, detail: shortWhen(fire, now: now), right: "Missed", tone: .missed, at: fire, link: task.link, key: taskKey(task), kiroJob: task.app == .kiro ? task.id : nil, kiroPaused: !task.enabled || task.paused))
            } else {
                snap.today.append(AutomationRow(app: task.app, title: task.name, detail: shortWhen(fire, now: now), right: "Due", tone: .upcoming, at: fire, link: task.link, key: taskKey(task), kiroJob: task.app == .kiro ? task.id : nil, kiroPaused: !task.enabled || task.paused))
            }
        }
        // A paused Kiro Crew job stays in Coming up, even with no run left today, so it can be resumed or deleted
        if off, !snap.upcoming.contains(where: { $0.key == taskKey(task) }) {
            let next = scheduledFires(task, from: now, to: now.addingTimeInterval(8 * 86_400)).first ?? dayEnd
            snap.upcoming.append(AutomationRow(app: task.app, title: task.name, detail: schedule + " · paused", right: "Paused", tone: .muted, at: next,
                                               link: task.link, key: taskKey(task), kiroJob: task.app == .kiro ? task.id : nil, kiroPaused: true))
        }
        guard !off else { continue }
        // The last day: each run, and each time it was due but did not run
        if let last = task.lastRun, last >= dayAgo {
            snap.recent.append(AutomationRow(app: task.app, title: task.name, detail: shortWhen(last, now: now),
                                             right: task.failed ? "Failed" : "✓ Ran", tone: task.failed ? .missed : .ok, at: last, link: task.link, key: taskKey(task), kiroJob: task.app == .kiro ? task.id : nil, kiroPaused: !task.enabled || task.paused))
        }
        let created = task.created ?? .distantPast
        for fire in scheduledFires(task, from: dayAgo, to: now.addingTimeInterval(-missedGrace)) where fire > created && !ranSince(task, fire) {
            let row = AutomationRow(app: task.app, title: task.name, detail: "Due " + shortWhen(fire, now: now) + " · didn't run",
                                    right: "Missed", tone: .missed, at: fire, link: task.link, key: taskKey(task), kiroJob: task.app == .kiro ? task.id : nil, kiroPaused: !task.enabled || task.paused)
            snap.recent.append(row)
            snap.missed.append(row)
        }
    }
    for agent in sources.cloud where now.timeIntervalSince(agent.lastActivity) >= 180 && agent.lastActivity >= dayAgo {
        let minutes = max(1, Int(agent.lastActivity.timeIntervalSince(agent.started) / 60))
        snap.recent.append(AutomationRow(app: .cursor, title: agent.name, detail: "Cloud agent · \(minutes)m",
                                         right: ago(agent.lastActivity.timeIntervalSince1970 * 1000), tone: .muted, at: agent.lastActivity,
                                         link: agent.id.isEmpty ? cursorAppLink : cursorCloudAgentLink(agent.id),
                                         key: "cursor:cloud:" + (agent.id.isEmpty ? agent.name : agent.id)))
    }
    snap.upcoming.sort { $0.at < $1.at }
    snap.today.sort { $0.at < $1.at }
    snap.recent.sort { $0.at > $1.at }
    snap.missed.sort { $0.at > $1.at }
    // Agent runs: what is running now, then each agent that finished in the last day
    var finished: [AutomationRow] = []
    let runningKeys = Set(snap.running.map(\.key))
    for run in sources.claudeAgents where !agentActive(lastActivity: run.lastActivity, now: now) && run.lastActivity >= dayAgo {
        let key = "claude:agent:" + run.id
        guard !runningKeys.contains(key) else { continue }
        finished.append(AutomationRow(app: .claude, title: run.task, detail: "Agent", right: shortWhen(run.lastActivity, now: now), tone: .muted,
                                      at: run.lastActivity, link: sources.claude.localByCli[run.session].map(claudeSessionLink) ?? claudeAppLink, key: key))
    }
    for run in sources.cursorAgents where run.isSubagent && !agentActive(lastActivity: run.lastActivity, now: now) && run.lastActivity >= dayAgo {
        finished.append(AutomationRow(app: .cursor, title: run.title, detail: "Subagent", right: shortWhen(run.lastActivity, now: now), tone: .muted,
                                      at: run.lastActivity, link: run.link, key: "cursor:agent:" + run.id))
    }
    for agent in sources.cloud where now.timeIntervalSince(agent.lastActivity) >= 180 && agent.lastActivity >= dayAgo {
        finished.append(AutomationRow(app: .cursor, title: agent.name, detail: "Cloud agent", right: shortWhen(agent.lastActivity, now: now), tone: .muted,
                                      at: agent.lastActivity, link: agent.id.isEmpty ? cursorAppLink : cursorCloudAgentLink(agent.id),
                                      key: "cursor:cloud:" + (agent.id.isEmpty ? agent.name : agent.id)))
    }
    snap.agentRuns = snap.running + finished.sorted { $0.at > $1.at }
    return snap
}

func automationToneColor(_ tone: AutomationTone) -> NSColor {
    switch tone {
    case .running: return NSColor(hex: 0x1C7ED6)
    case .upcoming: return .labelColor
    case .ok: return NSColor(hex: 0x2F9E44)
    case .missed: return NSColor(hex: 0xE8590C)
    case .muted: return .secondaryLabelColor
    }
}

/// The app's mark on a small rounded square in its own colour
func drawAppBadge(_ app: AutomationApp, in rect: NSRect) {
    if app == .antigravity {
        NSColor.white.setFill()
        let badge = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.28, yRadius: rect.width * 0.28)
        badge.fill()
        NSColor.black.withAlphaComponent(0.12).setStroke()
        badge.lineWidth = 0.6
        badge.stroke()
        let icon = rect.insetBy(dx: rect.width * 0.18, dy: rect.height * 0.16)
        let sx = icon.width / 14, sy = icon.height / 16
        func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: icon.minX + x * sx, y: icon.minY + y * sy) }
        let path = NSBezierPath()
        path.move(to: pt(7.0, 2.0))
        path.curve(to: pt(12.4, 13.2), controlPoint1: pt(9.2, 2.0), controlPoint2: pt(10.7, 9.6))
        path.curve(to: pt(11.0, 13.6), controlPoint1: pt(12.8, 13.7), controlPoint2: pt(11.9, 14.0))
        path.curve(to: pt(7.0, 8.6), controlPoint1: pt(9.6, 12.5), controlPoint2: pt(8.5, 8.6))
        path.curve(to: pt(3.0, 13.6), controlPoint1: pt(5.5, 8.6), controlPoint2: pt(4.4, 12.5))
        path.curve(to: pt(1.6, 13.2), controlPoint1: pt(2.1, 14.0), controlPoint2: pt(1.2, 13.7))
        path.curve(to: pt(7.0, 2.0), controlPoint1: pt(3.3, 9.6), controlPoint2: pt(4.8, 2.0))
        path.close()
        if let grad = NSGradient(colors: [NSColor(hex: 0x3B82F6), NSColor(hex: 0x34A853), NSColor(hex: 0xFBBC04), NSColor(hex: 0xEA4335)]) {
            grad.draw(in: path, angle: 65)
        } else {
            NSColor(hex: 0x3B82F6).setFill()
            path.fill()
        }
        return
    }
    let fill: NSColor = app == .claude ? NSColor(hex: 0xD97757) : app == .cursor ? NSColor(hex: 0x1E1E1E) : NSColor(hex: 0x7C4DFF)
    fill.setFill()
    NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.28, yRadius: rect.width * 0.28).fill()
    let icon = rect.insetBy(dx: rect.width * 0.2, dy: rect.height * 0.2)
    NSColor.white.set()
    switch app {
    case .claude: drawClaudeSpark(in: icon)
    case .cursor: drawCursorCube(in: NSRect(x: icon.minX + icon.width * 0.06, y: icon.minY, width: icon.width * 0.88, height: icon.height), crease: fill)
    case .kiro: drawKiroGhostShape(in: icon, body: .white, eyes: fill)
    case .antigravity: break
    }
}

// MARK: - Antigravity sessions, for the morning brief and the wrap-up

struct AntigravitySession {
    let id: String
    let title: String
    let status: Status
    let updatedAt: Date
}

struct AntigravityBrief {
    let sessions: [AntigravitySession]
    let secondsByDay: [String: Int]
    static let empty = AntigravityBrief(sessions: [], secondsByDay: [:])
}

func parseAntigravityTimestamp(_ raw: String?) -> Date? {
    guard let raw, !raw.isEmpty else { return nil }
    let normalized = raw.replacingOccurrences(of: " ", with: "T")
    let isoFrac = ISO8601DateFormatter()
    isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = isoFrac.date(from: normalized) { return d }
    let isoPlain = ISO8601DateFormatter()
    return isoPlain.date(from: normalized)
}

func readAntigravityBrief(now: Date = Date()) -> AntigravityBrief {
    let db = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity/conversation_summaries.db")
    guard FileManager.default.fileExists(atPath: db.path) else { return .empty }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [
        "-cmd", ".timeout 1000", "-json", db.path,
        "SELECT conversation_id, title, preview, last_user_input_time, last_modified_time, not_fully_idle, step_count FROM conversation_summaries WHERE parent_conversation_id = '' ORDER BY last_modified_time DESC LIMIT 40;"
    ]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch { return .empty }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0,
          let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return .empty }

    var sessions: [AntigravitySession] = []
    var secondsByDay: [String: Int] = [:]
    for row in rows {
        guard let id = row["conversation_id"] as? String,
              let updatedAt = parseAntigravityTimestamp(row["last_modified_time"] as? String) else { continue }
        let rawTitle = (row["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = (row["preview"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = !rawTitle.isEmpty ? rawTitle : (!preview.isEmpty ? preview : "Antigravity chat")
        let idleFlag = (row["not_fully_idle"] as? NSNumber)?.intValue ?? 0
        let status: Status = (idleFlag != 0 && now.timeIntervalSince(updatedAt) < 300) ? .running : .ready
        sessions.append(AntigravitySession(id: id, title: title, status: status, updatedAt: updatedAt))

        let userAt = parseAntigravityTimestamp(row["last_user_input_time"] as? String)
        let steps = (row["step_count"] as? NSNumber)?.intValue ?? 0
        let span = userAt.map { Int(updatedAt.timeIntervalSince($0)) } ?? 0
        let active = max(min(7200, span), min(5400, max(60, steps * 8)))
        secondsByDay[dayKey(updatedAt), default: 0] += active
    }
    return AntigravityBrief(sessions: sessions, secondsByDay: secondsByDay)
}

// MARK: - Kiro sessions, for the morning brief and the wrap-up

let kiroSessionsFolder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".kiro/sessions")

/// One Kiro chat, from its `session.json`: only the title, state and times are read
struct KiroSession {
    let id: String
    let title: String
    let status: Status
    let updatedAt: Date
    let folder: URL
    /// The project the chat ran in, so a click can open it in Kiro
    var workspace: String? = nil
}

/// Kiro has no link to one chat, so a click opens the chat's project in Kiro; with no project, it brings Kiro forward
func kiroSessionLink(_ session: KiroSession) -> String {
    guard let workspace = session.workspace, !workspace.isEmpty else { return "mochi-app://" + kiroBundleID }
    var parts = URLComponents()
    parts.scheme = "mochi-kiro"
    parts.host = "open"
    parts.queryItems = [URLQueryItem(name: "folder", value: workspace)]
    return parts.url?.absoluteString ?? "mochi-app://" + kiroBundleID
}

/// Kiro's states, in Mochi's words. Nil for a session that was never used
func kiroStatus(_ raw: String?) -> Status? {
    switch raw {
    case "in_progress": return .running
    case "failed": return .blocked
    case .some: return .idle
    case nil: return nil
    }
}

/// Your own chats only: Kiro Crew's workers and empty "New Session" stubs stay out of the briefs
func isOwnKiroSession(workspace: String?, status: String?) -> Bool {
    guard status != nil else { return false }
    if let workspace, workspace.contains("/.kiro/") || workspace.contains("kirocrew-workspace") { return false }
    return true
}

let kiroISO: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()

func readKiroSessions(root: URL = kiroSessionsFolder) -> [KiroSession] {
    let fm = FileManager.default
    var found: [KiroSession] = []
    for workspace in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] where workspace.lastPathComponent != "cli" {
        for folder in (try? fm.contentsOfDirectory(at: workspace, includingPropertiesForKeys: nil)) ?? [] where folder.lastPathComponent.hasPrefix("sess_") {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("session.json")),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let raw = json["status"] as? String
            guard isOwnKiroSession(workspace: (json["workspacePaths"] as? [String])?.first, status: raw),
                  let status = kiroStatus(raw),
                  let updated = (json["lastModifiedAt"] as? String).flatMap({ kiroISO.date(from: $0) }) else { continue }
            let title = (json["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Kiro chat"
            found.append(KiroSession(id: folder.lastPathComponent, title: title, status: status, updatedAt: updated, folder: folder,
                                     workspace: (json["workspacePaths"] as? [String])?.first))
        }
    }
    return found.sorted { $0.updatedAt > $1.updatedAt }
}

/// The time of each message in a Kiro chat. Each line starts `{"id":…,"timestamp":"…"`, so only its start is read
func kiroMessageStamps(in file: URL) -> [Date] {
    guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
    let key = "\"timestamp\":\""
    var stamps: [Date] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        let head = line.prefix(240)
        guard let open = head.range(of: key), let close = head[open.upperBound...].firstIndex(of: "\"") else { continue }
        if let date = kiroISO.date(from: String(head[open.upperBound..<close])) { stamps.append(date) }
    }
    return stamps
}

/// Kiro working time for each day of this week, measured the same way as Cursor's: first to last message of each chat
/// on a day, joined where chats overlap
func kiroSecondsByDay(containing date: Date, sessions: [KiroSession]) -> [String: Int] {
    let keys = weekDates(containing: date).map { dayKey($0) }
    let bounds: [(String, Date, Date)] = keys.compactMap { key in
        guard let start = dayStart(key) else { return nil }
        return (key, start, start.addingTimeInterval(86_400))
    }
    guard let weekStart = bounds.first?.1 else { return [:] }
    var rangesByDay = Dictionary(uniqueKeysWithValues: keys.map { ($0, [(Date, Date)]()) })
    for session in sessions where session.updatedAt >= weekStart {
        let stamps = kiroMessageStamps(in: session.folder.appendingPathComponent("messages.jsonl"))
        for (key, start, end) in bounds {
            if let range = cursorTranscriptRangeOnDay(stamps: stamps, dayStart: start, dayEnd: end) {
                rangesByDay[key, default: []].append(range)
            }
        }
    }
    var totals: [String: Int] = [:]
    for key in keys {
        let merged = mergeDateRanges(rangesByDay[key] ?? [])
        totals[key] = merged.isEmpty ? 0 : min(86_400, secondsFromMergedRanges(merged))
    }
    return totals
}

/// What the briefs show from Kiro: its chats, and its working time this week
struct KiroBrief {
    var sessions: [KiroSession] = []
    var secondsByDay: [String: Int] = [:]
}

/// This week's Kiro time, plus last week's when yesterday was in it, so a Monday morning still has Sunday
func readKiroBrief(now: Date) -> KiroBrief {
    let sessions = readKiroSessions()
    var seconds = kiroSecondsByDay(containing: now, sessions: sessions)
    let yesterday = now.addingTimeInterval(-86_400)
    if seconds[dayKey(yesterday)] == nil {
        seconds.merge(kiroSecondsByDay(containing: yesterday, sessions: sessions)) { current, _ in current }
    }
    return KiroBrief(sessions: sessions, secondsByDay: seconds)
}

/// Adds Kiro's chats to the latest sessions, newest first. An app with chats but no row gets its newest one, in place
/// of the oldest row from an app that still has another, so Claude, Cursor and Kiro each keep one
func mergeLatestWithKiro(_ others: [(at: Double, row: BriefRow, app: Int)], kiro: [KiroSession], limit: Int = 7) -> [BriefRow] {
    let kiroRows = kiro.prefix(limit).map { session in
        (at: session.updatedAt.timeIntervalSince1970 * 1000,
         row: BriefRow(left: clip(session.title, 26), right: "\(listStateLabel(session.status)) · \(ago(session.updatedAt.timeIntervalSince1970 * 1000))",
                       dot: session.status.color, link: kiroSessionLink(session), kiro: true),
         app: 2)
    }
    let all = (others + kiroRows).sorted { $0.at > $1.at }
    var picked = Array(all.prefix(limit))
    for app in [0, 1, 2] where !picked.contains(where: { $0.app == app }) {
        guard let newest = all.first(where: { $0.app == app }) else { continue }
        let counts = Dictionary(grouping: picked, by: \.app).mapValues(\.count)
        if let drop = picked.indices.reversed().first(where: { counts[picked[$0].app, default: 0] > 1 }) {
            picked.remove(at: drop)
            picked.append(newest)
        }
    }
    return picked.sorted { $0.at > $1.at }.map(\.row)
}

// MARK: - Cursor usage, from the dashboard call Cursor already uses

/// Included usage for the current Cursor cycle. The percent is included spend over the plan limit, which is
/// the figure Cursor's own usage sentence uses. Auto and API stay beside it, because those percents measure
/// something else.
struct CursorUsage {
    var plan: String
    var percent: Int
    var autoPercent: Int?
    var apiPercent: Int?
    var spent: String
    var onDemand: String
    var period: String
    var resets: Date?
    var at: Double

    /// "64% this week" on a weekly plan, otherwise "64% included"
    var headline: String { period == "This week" ? "\(percent)% this week" : "\(percent)% included" }

    /// "$12.88 of $20 · Auto 4% · API 3%"
    var poolsLine: String {
        var parts: [String] = []
        if !spent.isEmpty { parts.append(spent) }
        var pools: [String] = []
        if let autoPercent { pools.append("Auto \(autoPercent)%") }
        if let apiPercent { pools.append("API \(apiPercent)%") }
        if !pools.isEmpty { parts.append(pools.joined(separator: " · ")) }
        if !onDemand.isEmpty { parts.append(onDemand) }
        return parts.joined(separator: " · ")
    }

    /// "Resets in 3d", or "Reset time unknown"
    var resetLine: String { Usage.until(resets).map { "Resets in \($0)" } ?? "Reset time unknown" }

    /// The pools and the reset, for a wide row
    var detail: String { poolsLine.isEmpty ? resetLine : "\(poolsLine) · \(resetLine)" }

    /// The last reading Mochi saved, from ~/.claude/mochi/cursor-usage.json
    static func read() -> CursorUsage? {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/mochi/cursor-usage.json")
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(CursorUsageFile.self, from: data) else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        return CursorUsage(plan: saved.plan, percent: saved.percent, autoPercent: saved.autoPercent, apiPercent: saved.apiPercent,
                            spent: saved.spent, onDemand: saved.onDemand, period: saved.period,
                            resets: saved.resetsAt.flatMap { iso.date(from: $0) ?? plain.date(from: $0) }, at: saved.at)
    }

    func save() {
        let iso = ISO8601DateFormatter()
        let file = CursorUsageFile(plan: plan, percent: percent, autoPercent: autoPercent, apiPercent: apiPercent,
                                    spent: spent, onDemand: onDemand, period: period,
                                    resetsAt: resets.map { iso.string(from: $0) }, at: at)
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/mochi")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(file) {
            try? data.write(to: folder.appendingPathComponent("cursor-usage.json"))
        }
        recordCursorUsageSample(self, folder: folder)
    }
}

struct CursorHistoryFile: Codable {
    struct Sample: Codable {
        let t: Double
        let percent: Int
    }
    var samples: [Sample]
}

struct CursorUsageFile: Codable {
    let plan: String
    let percent: Int
    let autoPercent: Int?
    let apiPercent: Int?
    let spent: String
    let onDemand: String
    let period: String
    let resetsAt: String?
    let at: Double
}

/// The app Mochi is keeping in view. The other one is hidden
enum CompanionHost { case claude, cursor }

let cursorBundleID = "com.todesktop.230313mzl4w4u92"
let claudeBundleID = "com.anthropic.claudefordesktop"
let mochiBundleID = "local.claude-mods.mochi"

/// How a front app should change the pill. Mochi herself, and no front app, leave it as it is
enum UsageFront { case same, claude, cursor, other }

/// Cursor's own helpers count as Cursor, and Claude's as Claude. A helper named "Cursor Helper"
/// counts too, so a plugin window does not take the reading off the pill. XPC services and other
/// non-regular apps leave the pill alone — typing often fronts CursorUIViewService for a moment
func usageFront(bundleID: String?, appName: String? = nil, regular: Bool = true) -> UsageFront {
    guard let bundleID else { return .same }
    if bundleID == mochiBundleID { return .same }
    if bundleID == cursorBundleID || bundleID.hasPrefix(cursorBundleID + ".") { return .cursor }
    if bundleID == claudeBundleID || bundleID.hasPrefix(claudeBundleID + ".") { return .claude }
    if let appName {
        if appName == "Cursor" || appName.hasPrefix("Cursor ") { return .cursor }
        if appName == "Claude" || appName.hasPrefix("Claude ") { return .claude }
    }
    // Menu extras, input services, and helpers are not a real switch away from Cursor or Claude
    if !regular || bundleID.contains(".xpc.") || bundleID.hasPrefix("com.apple.TextInputUI") {
        return .same
    }
    return .other
}

/// Cursor or Claude when that app came to the front. Nil for every other app, so a browser does not switch her
func companionHost(bundleID: String?) -> CompanionHost? {
    switch usageFront(bundleID: bundleID) {
    case .cursor: return .cursor
    case .claude: return .claude
    case .same, .other: return nil
    }
}

/// The app to hide for this connection: Claude while she is with Cursor, and Cursor while she is with Claude
func bundleToHide(_ host: CompanionHost) -> String {
    host == .cursor ? claudeBundleID : cursorBundleID
}

let cursorProjectsFolder = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".cursor/projects")

/// One question from a Cursor transcript tag, trimmed for a session title
func cursorQueryText(_ raw: Substring) -> String? {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "\n", with: " ")
    return text.isEmpty ? nil : clip(text, 48)
}

/// The first question in a Cursor agent transcript
func cursorUserQuery(fromHead head: String) -> String? {
    guard let start = head.range(of: "<user_query>"),
          let end = head.range(of: "</user_query>", range: start.upperBound..<head.endIndex) else { return nil }
    return cursorQueryText(head[start.upperBound..<end.lowerBound])
}

/// The latest question in a Cursor transcript snippet (head, tail, or both)
func lastCursorUserQuery(in text: String) -> String? {
    var last: String?
    var search = text.startIndex
    while let start = text.range(of: "<user_query>", range: search..<text.endIndex) {
        guard let end = text.range(of: "</user_query>", range: start.upperBound..<text.endIndex) else { break }
        if let query = cursorQueryText(text[start.upperBound..<end.lowerBound]) { last = query }
        search = end.upperBound
    }
    return last
}

/// The latest `<timestamp>` in a Cursor transcript snippet
func lastCursorTranscriptStamp(in text: String) -> Date? {
    var last: Date?
    var search = text.startIndex
    while let open = text.range(of: "<timestamp>", range: search..<text.endIndex) {
        guard let close = text.range(of: "</timestamp>", range: open.upperBound..<text.endIndex) else { break }
        if let date = parseCursorTranscriptStamp(String(text[open.upperBound..<close.lowerBound])) { last = date }
        search = close.upperBound
    }
    return last
}

/// Head and tail of a transcript: the first question lives at the start, the latest at the end
func cursorTranscriptEnds(url: URL, headBytes: Int = 8192, tailBytes: Int = 32768) -> (head: String, tail: String) {
    guard let handle = FileHandle(forReadingAtPath: url.path) else { return ("", "") }
    defer { try? handle.close() }
    let head = String(data: handle.readData(ofLength: headBytes), encoding: .utf8) ?? ""
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    guard size > tailBytes else { return (head, head) }
    handle.seek(toFileOffset: UInt64(size - tailBytes))
    let tail = String(data: handle.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return (head, tail)
}

/// A Cursor agent that has written in the last two minutes is still working
func cursorChatStatus(modified: Date, now: Date) -> Status {
    now.timeIntervalSince(modified) < 120 ? .running : .ready
}

/// One Cursor agent chat from its transcript file. Nil when the file has no question
func cursorChat(id: String, project: String, head: String, modified: Date, created: Date, now: Date, tail: String = "") -> Chat? {
    let blob = tail.isEmpty ? head : head + tail
    let query = lastCursorUserQuery(in: blob) ?? cursorUserQuery(fromHead: head) ?? "Cursor chat"
    let stamped = lastCursorTranscriptStamp(in: blob)
    let active: Date
    if let stamped, stamped.timeIntervalSince(now) <= 120 {
        active = stamped
    } else {
        active = modified
    }
    let status = cursorChatStatus(modified: active, now: now)
    let at = (status == .running ? created : active).timeIntervalSince1970 * 1000
    let recent = 6 * 3600.0
    return Chat(id: "cursor-\(id)", title: "Cursor · \(query)", status: status,
                log: [Event(kind: "turn", text: status == .running ? "Working" : "Done",
                            detail: project, seconds: nil, at: at)],
                updatedAt: active.timeIntervalSince1970 * 1000,
                link: cursorAgentLink(id: id, workspace: cursorWorkspacePath(fromProject: project)), waiting: "",
                isRecent: now.timeIntervalSince(active) < recent, host: .cursor)
}

/// Cursor agent chats from ~/.cursor/projects, newest first. Sub-agents are left out
func readCursorChats(now: Date = Date(), root: URL = cursorProjectsFolder) -> [Chat] {
    let fm = FileManager.default
    var chats: [Chat] = []
    let projects = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    for project in projects {
        let folder = project.appendingPathComponent("agent-transcripts")
        let sessions = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for session in sessions {
            let keys = (try? session.resourceValues(forKeys: [.isDirectoryKey]))
            guard keys?.isDirectory == true else { continue }
            let id = session.lastPathComponent
            let file = session.appendingPathComponent("\(id).jsonl")
            let info = try? file.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let modified = info?.contentModificationDate ?? .distantPast
            guard now.timeIntervalSince(modified) < 7 * 24 * 3600 else { continue }
            let ends = cursorTranscriptEnds(url: file)
            guard !ends.head.isEmpty else { continue }
            let created = info?.creationDate ?? modified
            if let chat = cursorChat(id: id, project: project.lastPathComponent, head: ends.head, modified: modified,
                                     created: created, now: now, tail: ends.tail) {
                chats.append(chat)
            }
        }
    }
    return chats.sorted { $0.updatedAt > $1.updatedAt }
}

/// Start of a calendar day from its `days.json` key
func dayStart(_ key: String) -> Date? { dayFormatter.date(from: key) }

let cursorTranscriptStamp: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .current
    formatter.dateFormat = "EEEE, MMM d, yyyy, h:mm a"
    return formatter
}()

/// Parses `<timestamp>Saturday, Nov 7, 2026, 6:40 PM (UTC+7)</timestamp>` from a transcript line
func parseCursorTranscriptStamp(_ text: String) -> Date? {
    var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if let open = cleaned.range(of: "(UTC") {
        cleaned = String(cleaned[..<open.lowerBound]).trimmingCharacters(in: .whitespaces)
    }
    return cursorTranscriptStamp.date(from: cleaned)
}

/// Every `<timestamp>` stamp in a Cursor agent transcript
func cursorTranscriptStamps(in url: URL) -> [Date] {
    guard let data = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    var stamps: [Date] = []
    var search = data.startIndex
    let openTag = "<timestamp>"
    let closeTag = "</timestamp>"
    while let open = data.range(of: openTag, range: search..<data.endIndex) {
        let after = open.upperBound
        guard let close = data.range(of: closeTag, range: after..<data.endIndex) else { break }
        let raw = String(data[after..<close.lowerBound])
        if let date = parseCursorTranscriptStamp(raw) { stamps.append(date) }
        search = close.upperBound
    }
    return stamps
}

/// First and last stamp on a day, padded slightly after the last message
func cursorTranscriptRangeOnDay(stamps: [Date], dayStart start: Date, dayEnd end: Date) -> (Date, Date)? {
    let onDay = stamps.filter { $0 >= start && $0 < end }.sorted()
    guard let first = onDay.first, let last = onDay.last else { return nil }
    let clipEnd = min(last.addingTimeInterval(120), end)
    guard clipEnd > first else { return nil }
    return (first, clipEnd)
}

func mergeDateRanges(_ ranges: [(Date, Date)]) -> [(Date, Date)] {
    let sorted = ranges.sorted { $0.0 < $1.0 }
    guard let first = sorted.first else { return [] }
    var merged: [(Date, Date)] = []
    var current = first
    for next in sorted.dropFirst() {
        if next.0 <= current.1.addingTimeInterval(300) {
            current.1 = max(current.1, next.1)
        } else {
            merged.append(current)
            current = next
        }
    }
    merged.append(current)
    return merged
}

func secondsFromMergedRanges(_ ranges: [(Date, Date)]) -> Int {
    ranges.reduce(0) { $0 + max(60, Int($1.1.timeIntervalSince($1.0))) }
}

/// Every Cursor agent transcript on disk: main session plus sub-agents
func eachCursorTranscriptFile(root: URL = cursorProjectsFolder, visit: (URL) -> Void) {
    let fm = FileManager.default
    for project in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
        let transcripts = project.appendingPathComponent("agent-transcripts")
        guard let sessions = try? fm.contentsOfDirectory(at: transcripts, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
        for session in sessions {
            guard (try? session.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            let id = session.lastPathComponent
            let main = session.appendingPathComponent("\(id).jsonl")
            if fm.fileExists(atPath: main.path) { visit(main) }
            let sub = session.appendingPathComponent("subagents")
            for file in (try? fm.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "jsonl" {
                visit(file)
            }
        }
    }
}

/// Cursor working seconds per day for the week that contains `date`, from transcript timestamps on disk
func cursorTranscriptSecondsByDay(containing date: Date, root: URL = cursorProjectsFolder) -> [String: Int] {
    let keys = weekDates(containing: date).map { dayKey($0) }
    let bounds: [(String, Date, Date)] = keys.compactMap { key in
        guard let start = dayStart(key) else { return nil }
        return (key, start, start.addingTimeInterval(86_400))
    }
    var rangesByDay = Dictionary(uniqueKeysWithValues: keys.map { ($0, [(Date, Date)]()) })
    eachCursorTranscriptFile(root: root) { file in
        let stamps = cursorTranscriptStamps(in: file)
        for (key, start, end) in bounds {
            if let range = cursorTranscriptRangeOnDay(stamps: stamps, dayStart: start, dayEnd: end) {
                rangesByDay[key, default: []].append(range)
            }
        }
    }
    var totals: [String: Int] = [:]
    for key in keys {
        let merged = mergeDateRanges(rangesByDay[key] ?? [])
        totals[key] = min(86_400, secondsFromMergedRanges(merged))
    }
    return totals
}

/// Working seconds for one host on one day, from `days.json`
func dayWorking(_ record: DayRecord, host: CompanionHost) -> Int {
    record.chats.reduce(0) { total, pair in
        let isCursor = pair.key.hasPrefix("cursor-")
        guard (host == .cursor) == isCursor else { return total }
        return total + (pair.value.working ?? 0)
    }
}

/// All working time on a day: Claude, Cursor, Kiro and Antigravity. The morning brief's Yesterday and the wrap-up's today both use it
func dayWorkingTotal(on day: String, log: DayLog, cursorTranscripts: [String: Int], kiroByDay: [String: Int]?, antigravityByDay: [String: Int]? = nil) -> Int {
    let record = log[day] ?? DayRecord()
    let agy = max(record.antigravityWorking, antigravityByDay?[day] ?? 0)
    return dayWorking(record, host: .claude) + cursorWorking(on: day, log: log, transcriptTotals: cursorTranscripts)
        + (kiroByDay?[day] ?? 0) + agy
}
/// Cursor working time for a day: live tally from Mochi, or transcript spans when Mochi was not open
func cursorWorking(on day: String, log: DayLog, transcriptTotals: [String: Int]) -> Int {
    let record = log[day] ?? DayRecord()
    return max(dayWorking(record, host: .cursor), transcriptTotals[day] ?? 0)
}

/// Claude and Cursor each hide unless that app is the one in front. A browser hides both.
/// Nil hides nothing, so a missing front app does not tuck them away
func appsToHide(frontBundleID: String?, appName: String? = nil, regular: Bool = true) -> [String] {
    switch usageFront(bundleID: frontBundleID, appName: appName, regular: regular) {
    case .same: return []
    case .cursor: return [claudeBundleID]
    case .claude: return [cursorBundleID]
    case .other: return [claudeBundleID, cursorBundleID]
    }
}

/// A JSON number, whether it was written as `1` or `1.5`
func jsonNumber(_ any: Any?) -> Double? {
    (any as? NSNumber)?.doubleValue ?? (any as? String).flatMap(Double.init)
}

/// The reading in ~/.claude/mochi/usage.json. Whole-number percents are still numbers.
func usageFile(_ url: URL) -> Usage? {
    guard let data = try? Data(contentsOf: url),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let at = jsonNumber(json["at"]) else { return nil }
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let plain = ISO8601DateFormatter()
    func date(_ key: String) -> Date? {
        guard let text = json[key] as? String else { return nil }
        return iso.date(from: text) ?? plain.date(from: text)
    }
    return Usage(fiveHour: Int((jsonNumber(json["fiveHour"]) ?? 0).rounded()),
                 week: Int((jsonNumber(json["week"]) ?? 0).rounded()), at: at,
                 fiveHourResets: date("fiveHourResetsAt"), weekResets: date("weekResetsAt"))
}

/// The newest Claude history sample that actually has a percent
func usageHistory(_ url: URL) -> (at: Double, five: Double?, week: Double?)? {
    guard let data = try? Data(contentsOf: url),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let samples = json["samples"] as? [[String: Any]] else { return nil }
    var best: (at: Double, five: Double?, week: Double?)?
    for sample in samples {
        guard let at = jsonNumber(sample["t"]), let used = sample["u"] as? [String: Any] else { continue }
        let five = jsonNumber(used["fh"])
        let week = jsonNumber(used["sd"])
        guard five != nil || week != nil else { continue }
        if at > (best?.at ?? 0) { best = (at, five, week) }
    }
    return best
}

/// A Cursor reading newer than this is still the one the pill may show. Older than this, Claude's reading is the live one.
func cursorUsageIsFresh(_ usage: CursorUsage?, now: Date = Date(), limit: TimeInterval = 20 * 60) -> Bool {
    guard let usage else { return false }
    return now.timeIntervalSince1970 * 1000 - usage.at < limit * 1000
}

/// Picks the reading to show. A blank history sample is ignored. A sample from before a reset that has passed does not restore the old percent.
func mergedUsage(live: Usage?, history: (at: Double, five: Double?, week: Double?)?, now: Date) -> Usage? {
    var usage = live
    if let history, history.five != nil || history.week != nil, history.at > (live?.at ?? 0) {
        func take(_ value: Double?, reset: Date?) -> Int {
            guard let value else { return 0 }
            if let reset, history.at < reset.timeIntervalSince1970 * 1000 { return 0 }
            return Int(value.rounded())
        }
        usage = Usage(fiveHour: take(history.five, reset: live?.fiveHourResets), week: take(history.week, reset: live?.weekResets),
                      at: history.at, fiveHourResets: live?.fiveHourResets, weekResets: live?.weekResets)
    }
    guard var usage else { return nil }
    if let reset = usage.fiveHourResets, reset < now {
        usage = Usage(fiveHour: 0, week: usage.week, at: usage.at, fiveHourResets: nil, weekResets: usage.weekResets)
    }
    if let reset = usage.weekResets, reset < now {
        usage = Usage(fiveHour: usage.fiveHour, week: 0, at: usage.at, fiveHourResets: usage.fiveHourResets, weekResets: nil)
    }
    return usage
}

/// The usage the pill draws. Cursor in front shows Cursor's percent, including an older one, until the next reading arrives.
func pillHost(front: CompanionHost?, hasClaude: Bool, hasCursor: Bool, cursorFresh: Bool = true) -> CompanionHost? {
    switch front {
    case .cursor where hasCursor: return .cursor
    case .claude where hasClaude: return .claude
    case .cursor where hasClaude: return .claude
    case .claude where hasCursor: return .cursor
    default:
        _ = cursorFresh
        return nil
    }
}

// MARK: - Power: the Mac's draw, and the energy used today

/// What the battery is doing now. Watts is the machine's draw. Minutes is time left on battery, or time to full while charging
struct PowerReading {
    var watts: Double
    var percent: Int
    var minutes: Int?
    var charging: Bool
    var plugged: Bool

    /// "7.5 W", "Charging", or "Plugged in"
    var headline: String {
        if charging { return "Charging" }
        if plugged && watts < 0.5 { return "Plugged in" }
        return powerWattsText(watts)
    }

    /// "99% · 5h 11m left"
    var detail: String {
        var parts = ["\(percent)%"]
        if let minutes {
            parts.append(charging ? "\(powerClock(minutes)) to full" : "\(powerClock(minutes)) left")
        }
        return parts.joined(separator: " · ")
    }
}

/// "7.5 W", or "12 W" from 10 watts up
func powerWattsText(_ watts: Double) -> String {
    watts >= 10 ? String(format: "%.0f W", watts.rounded()) : String(format: "%.1f W", watts)
}

/// "0.4 Wh", or "12 Wh" from 10 watt-hours up
func powerHoursText(_ wattHours: Double) -> String {
    wattHours >= 10 ? String(format: "%.0f Wh", wattHours.rounded()) : String(format: "%.1f Wh", wattHours)
}

/// "5h 11m", or "40m"
/// "3 h" or "40m", for a short row
func shortPowerClock(_ minutes: Int) -> String {
    minutes >= 60 ? "\(minutes / 60) h" : "\(minutes)m"
}
func powerClock(_ minutes: Int) -> String {
    minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
}

/// Battery power in watts. Amperage is milliamps, negative while discharging, and voltage is millivolts
func powerWatts(milliamps: Int64, millivolts: Int64) -> Double {
    Double(-milliamps) * Double(millivolts) / 1_000_000
}

/// Today's energy. A gap of five minutes or more is the Mac asleep, so those watts are not counted
struct PowerLog {
    var day: String
    var wattHours: Double
    var at: Date

    static func read() -> PowerLog? {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/mochi/power.json")
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(PowerFile.self, from: data) else { return nil }
        return PowerLog(day: saved.day, wattHours: saved.wattHours, at: Date(timeIntervalSince1970: saved.at))
    }

    func save() {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/mochi")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = PowerFile(day: day, wattHours: wattHours, at: at.timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(file) {
            try? data.write(to: folder.appendingPathComponent("power.json"))
        }
    }

    /// Adds the draw since the last sample. Returns whether the total changed
    mutating func add(watts: Double, now: Date) -> Bool {
        let today = dayKey(now)
        if day != today {
            day = today
            wattHours = 0
            at = now
            return true
        }
        let gap = now.timeIntervalSince(at)
        at = now
        guard gap > 0, gap < 5 * 60, watts > 0 else { return false }
        wattHours += watts * gap / 3600
        return true
    }
}

struct PowerFile: Codable {
    let day: String
    let wattHours: Double
    let at: Double
}

/// The battery, read from the Mac. Nil on a machine with no battery
func readPower() -> PowerReading? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }

    func value(_ key: String) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
    func number(_ key: String) -> Int64? { (value(key) as? NSNumber)?.int64Value }
    guard let capacity = number("CurrentCapacity") else { return nil }
    let full = number("MaxCapacity") ?? 0
    let percent: Int
    if full > 0, full <= 100 {
        percent = min(100, Swift.max(0, Int((Double(capacity) / Double(full) * 100).rounded())))
    } else if capacity >= 0, capacity <= 100 {
        percent = Int(capacity)
    } else if full > 0 {
        percent = min(100, Swift.max(0, Int((Double(capacity) / Double(full) * 100).rounded())))
    } else {
        return nil
    }

    var watts = powerWatts(milliamps: number("InstantAmperage") ?? 0, millivolts: number("Voltage") ?? 0)
    if let telemetry = value("PowerTelemetryData") as? [String: Any],
       let load = telemetry["SystemLoad"] as? NSNumber, load.doubleValue > 0 {
        watts = load.doubleValue / 1000
    }
    var charging = (value("IsCharging") as? NSNumber)?.boolValue ?? false
    if let charger = value("ChargerData") as? [String: Any], let flag = charger["IsCharging"] as? NSNumber {
        charging = flag.boolValue
    }
    let plugged = (value("ExternalConnected") as? NSNumber)?.boolValue ?? false
    let minutes = number("TimeRemaining").flatMap { $0 > 0 && $0 < 24 * 60 ? Int($0) : nil }
    return PowerReading(watts: max(0, watts), percent: percent, minutes: minutes, charging: charging, plugged: plugged)
}

/// "premium" from Cursor's saved membership, as a short label when the plan name has not come back yet
func cursorPlanLabel(_ raw: String) -> String {
    switch raw.lowercased() {
    case "premium": return "Premium"
    case "pro": return "Pro"
    case "pro_plus", "pro-plus": return "Pro+"
    case "free", "free_trial": return "Free"
    case "business", "team": return "Business"
    case "enterprise": return "Enterprise"
    case "ultra": return "Ultra"
    case "hobby": return "Hobby"
    case "": return "Cursor"
    default:
        return raw.prefix(1).uppercased() + raw.dropFirst()
    }
}

/// A JSON number, or a number written as text. Cursor's dashboard sometimes sends large amounts as strings
func cursorNumber(_ any: Any?) -> Double? {
    switch any {
    case let number as NSNumber: return number.doubleValue
    case let text as String: return Double(text.replacingOccurrences(of: ",", with: ""))
    default: return nil
    }
}

/// A cycle boundary: epoch milliseconds, epoch seconds, or an ISO date
func cursorDate(_ any: Any?) -> Date? {
    if let number = cursorNumber(any), number > 1_000_000_000 {
        return Date(timeIntervalSince1970: number > 10_000_000_000 ? number / 1000 : number)
    }
    if let text = any as? String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
    return nil
}

/// "$12.88", or "$20" when the cents are a whole dollar
func cursorMoney(_ cents: Double) -> String {
    let dollars = cents / 100
    if abs(dollars - dollars.rounded()) < 0.001 { return "$\(Int(dollars.rounded()))" }
    return String(format: "$%.2f", dollars)
}

/// Reads GetCurrentPeriodUsage. Nil when the body has no included amount and no percent
func parseCursorUsage(_ data: Data, plan: String, at: Date) -> CursorUsage? {
    guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
    return parseCursorUsage(json: json, plan: plan, at: at)
}

func parseCursorUsage(json: Any, plan: String, at: Date) -> CursorUsage? {
    guard let root = json as? [String: Any], let planUsage = root["planUsage"] as? [String: Any] else { return nil }
    let included = cursorNumber(planUsage["includedSpend"])
    let totalSpend = cursorNumber(planUsage["totalSpend"])
    let limit = cursorNumber(planUsage["limit"])
    let reported = cursorNumber(planUsage["totalPercentUsed"])
    let used = included ?? totalSpend
    let percent: Int
    if let used, let limit, limit > 0 {
        percent = min(100, max(0, Int((used / limit * 100).rounded())))
    } else if let reported {
        percent = min(100, max(0, Int(reported.rounded())))
    } else {
        return nil
    }
    let start = cursorDate(root["billingCycleStart"])
    let end = cursorDate(root["billingCycleEnd"])
    let days = start.flatMap { start in end.map { $0.timeIntervalSince(start) / 86400 } }
    let period = (days.map { $0 > 5 && $0 < 9 } ?? false) ? "This week" : "Included"
    let spent = (used != nil && limit != nil && (limit ?? 0) > 0) ? "\(cursorMoney(used!)) of \(cursorMoney(limit!))" : ""
    let spendLimit = root["spendLimitUsage"] as? [String: Any]
    let extra = cursorNumber(spendLimit?["individualUsed"]).flatMap { $0 > 0 ? $0 : nil }
        ?? cursorNumber(spendLimit?["pooledUsed"]).flatMap { $0 > 0 ? $0 : nil }
    return CursorUsage(plan: plan, percent: percent,
                        autoPercent: cursorNumber(planUsage["autoPercentUsed"]).map { Int($0.rounded()) },
                        apiPercent: cursorNumber(planUsage["apiPercentUsed"]).map { Int($0.rounded()) },
                        spent: spent, onDemand: extra.map { "On-demand \(cursorMoney($0))" } ?? "",
                        period: period, resets: end, at: at.timeIntervalSince1970 * 1000)
}

/// The plan name from GetPlanInfo, when the body has one
func cursorPlanName(_ data: Data) -> String? {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let info = json["planInfo"] as? [String: Any],
          let name = info["planName"] as? String, !name.isEmpty else { return nil }
    return name
}

/// One value from Cursor's state database, read only. The key has to be one Mochi asks for.
/// The access token stays in Cursor. Mochi does not read it or the Keychain.
func cursorStateValue(_ key: String) -> String? {
    let allowed = ["cursorAuth/stripeMembershipType"]
    guard allowed.contains(key) else { return nil }
    let db = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
    guard FileManager.default.fileExists(atPath: db.path) else { return nil }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = ["-readonly", "-cmd", ".timeout 2000", db.path, "SELECT value FROM ItemTable WHERE key='\(key)';"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()
    do { try process.run() } catch { return nil }
    let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: killer)
    let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    process.waitUntilExit()
    killer.cancel()
    let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
}

/// What a Cursor usage check came back with
struct CursorFetch {
    var usage: CursorUsage?
    var problem: String?
}

/// How long to wait between Cursor usage polls. Failures retry quickly; Cursor in front stays near live.
func cursorRefreshMinInterval(cursorFront: Bool, lastFailed: Bool) -> TimeInterval {
    if lastFailed { return 8 }
    if cursorFront { return 12 }
    return 60
}

/// Whether another Cursor usage poll is due.
func shouldRefreshCursor(now: Date, attemptedAt: Date?, cursorFront: Bool, lastFailed: Bool, busy: Bool, force: Bool) -> Bool {
    if busy { return false }
    if force { return true }
    guard let attempted = attemptedAt else { return true }
    return now.timeIntervalSince(attempted) >= cursorRefreshMinInterval(cursorFront: cursorFront, lastFailed: lastFailed)
}

/// Whether Cursor (or a Cursor helper) is the front app right now
func isCursorFrontNow() -> Bool {
    let app = NSWorkspace.shared.frontmostApplication
    return usageFront(bundleID: app?.bundleIdentifier, appName: app?.localizedName,
                      regular: app?.activationPolicy == .regular) == .cursor
}

/// A Cursor dashboard call, retried when the network or server hiccups
func cursorPostWithRetry(_ token: String, path: String, attempts: Int = 3) -> (code: Int, body: Data)? {
    for attempt in 0..<attempts {
        if let result = cursorPost(token, path: path) { return result }
        if attempt + 1 < attempts { Thread.sleep(forTimeInterval: 1.5) }
    }
    return nil
}

/// Cursor's login stays in Cursor. Mochi does not read it, the Keychain, or the dashboard.
func refreshCursorUsage(_ done: @escaping (CursorFetch) -> Void) {
    done(CursorFetch())
}

/// One read of a Cursor dashboard call. The body is empty. Nothing but the status and the reply comes back
func cursorPost(_ token: String, path: String) -> (code: Int, body: Data)? {
    guard let url = URL(string: "https://api2.cursor.sh" + path) else { return nil }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpBody = Data("{}".utf8)
    request.timeoutInterval = 20
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
    let wait = DispatchSemaphore(value: 0)
    var result: (Int, Data)?
    URLSession.shared.dataTask(with: request) { data, response, _ in
        result = ((response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data())
        wait.signal()
    }.resume()
    guard wait.wait(timeout: .now() + 25) == .success else { return nil }
    return result.map { (code: $0.0, body: $0.1) }
}

// MARK: - Asking Claude for fresh usage: `claude -p "/usage"`

/// Finds the Claude command-line tool the app ships with (the newest version), or the one on the PATH
func claudeToolPath() -> String? {
    let local = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/claude").path
    if FileManager.default.isExecutableFile(atPath: local) { return local }
    let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude/claude-code")
    let versions = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    for version in versions.sorted(by: >) {
        let dir = root.appendingPathComponent(version)
        if let found = FileManager.default.enumerator(atPath: dir.path)?.compactMap({ $0 as? String })
            .first(where: { $0.hasSuffix("claude.app/Contents/MacOS/claude") }) {
            return dir.appendingPathComponent(found).path
        }
    }
    return ["/usr/local/bin/claude", "/opt/homebrew/bin/claude"].first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// Reads "Oct 9 at 1:39pm (Asia/Saigon)" into a date
func parseResetDate(_ text: String) -> Date? {
    guard let open = text.firstIndex(of: "("), let close = text.firstIndex(of: ")") else { return nil }
    let zone = TimeZone(identifier: String(text[text.index(after: open)..<close])) ?? .current
    // "1:59am" must read as AM: the formatter only matches the upper-case markers
    let stamp = String(text[..<open]).trimmingCharacters(in: .whitespaces)
        .replacingOccurrences(of: "am", with: "AM").replacingOccurrences(of: "pm", with: "PM")
    let year = Calendar.current.component(.year, from: Date())
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = zone
    f.amSymbol = "AM"; f.pmSymbol = "PM"
    // "1:39PM" and the on-the-hour "2AM" both occur
    for format in ["yyyy MMM d 'at' h:mma", "yyyy MMM d 'at' ha"] {
        f.dateFormat = format
        if let date = f.date(from: "\(year) \(stamp)") { return date }
    }
    return nil
}

/// Asks Claude for the exact usage, the same way you would by typing /usage, and saves it for Mochi
func refreshUsageFromClaude(_ done: @escaping (Bool) -> Void) {
    DispatchQueue.global(qos: .utility).async {
        guard let tool = claudeToolPath() else { done(false); return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["-p", "/usage"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let pipe = Pipe()
        let errors = Pipe()
        process.standardOutput = pipe
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice // never wait for keyboard input
        do { try process.run() } catch { done(false); return }
        // Never wait more than 30 seconds
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: killer)
        let output = (String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
            + (String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
        process.waitUntilExit()
        killer.cancel()

        // After a reset, /usage says "Current session: 0% used" with no reset time, so the time is optional
        let text = usageReportText(output)
        guard let fiveRead = usageReading(in: text, line: "Current session"),
              let weekRead = usageReading(in: text, line: "Current week[^:]*")
        else {
            mochiLog("usage refresh failed exit \(process.terminationStatus)")
            done(false); return
        }
        let fiveNow = (fiveRead.percent, fiveRead.resets.flatMap(parseResetDate))
        let weekNow = (weekRead.percent, weekRead.resets.flatMap(parseResetDate))

        let iso = ISO8601DateFormatter()
        let report: [String: Any] = [
            "fiveHour": fiveNow.0,
            "fiveHourResetsAt": fiveNow.1.map { iso.string(from: $0) } ?? NSNull(),
            "week": weekNow.0,
            "weekResetsAt": weekNow.1.map { iso.string(from: $0) } ?? NSNull(),
            "at": Date().timeIntervalSince1970 * 1000,
        ]
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/mochi")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: report) {
            try? data.write(to: folder.appendingPathComponent("usage.json"))
        }
        mochiLog("usage \(fiveNow.0)% session, \(weekNow.0)% week")
        done(true)
    }
}

// MARK: - The app

/// Keys that work from any app, even when Mochi is not in front: Control-Option-N for a quick note,
/// Control-Option-M to talk. They are registered with the system, so they need no extra permission.
enum Shortcuts {
    static var actions: [UInt32: () -> Void] = [:]
    /// What macOS said for each shortcut when Mochi registered it, by shortcut id
    static var results: [String: Int] = [:]
    private static var installed = false

    static func add(_ id: UInt32, key: Int, modifiers: Int = optionKey, _ action: @escaping () -> Void) {
        if !installed {
            installed = true
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            _ = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                guard let event else { return OSStatus(eventNotHandledErr) }
                var pressed = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
                DispatchQueue.main.async { mochiLog("shortcut \(pressed.id) pressed"); Shortcuts.actions[pressed.id]?() }
                return noErr
            }, 1, &spec, nil, nil)
        }
        actions[id] = action
        var ref: EventHotKeyRef?
        let hotKey = EventHotKeyID(signature: 0x4D4F4348, id: id) // 'MOCH'
        // 0 means macOS accepted the shortcut; anything else is an error code, written to shortcuts.json
        results["\(id)"] = Int(RegisterEventHotKey(UInt32(key), UInt32(modifiers), hotKey, GetApplicationEventTarget(), 0, &ref))
    }
}

final class Mochi: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSMenuDelegate {
    let window = floatingPanel(size: NSSize(width: (baseWindowSize.width * mochiScale).rounded(), height: (baseWindowSize.height * mochiScale).rounded()))
    let view = MochiView()
    let bubble = floatingPanel(size: NSSize(width: 260, height: 40))
    let bubbleView = BubbleView()
    /// Her chat list, shown in the bubble above her
    let chatList = ChatListView()
    /// The countdowns started from a mochi:// link, by chat
    var countdowns: [String: ChatTimer] = [:]
    /// The chats running at the last check, to tell when one stops
    var previouslyRunning = Set<String>()
    /// When a chat last finished, for the green ring
    var lastFinishedAt: Date?
    /// Every agent read recently, running or not
    var allAgents: [AgentRun] = []
    /// Schedules, cloud agents and Kiro Crew runs, re-read in the background at most every 30 seconds
    var automationSources = AutomationSources()
    var automationsAt: Date?
    var automationsBusy = false
    /// What you hid from Mochi, kept in ~/.claude/mochi/hidden-automations.json
    var hiddenAutomations: [HiddenAutomation] = readHiddenAutomations()
    /// Rows just hidden that still offer Undo, and the row asking whether to delete: the same in the box and the brief
    var automationUndoKeys: Set<String> = []
    var automationConfirmKey: String?
    let agentsBox = AgentsBoxView()
    /// The morning brief and the 6 PM wrap-up, under her until you close them
    lazy var briefPanel = floatingPanel(size: NSSize(width: BriefView.width, height: 120))
    /// When the pointer last left the area around Mochi and the brief, while the brief shows
    var briefAwaySince: Date?
    /// Set when the cross closes the brief: the pointer must leave Mochi before it can show again by hover
    var briefSuppressed = false
    /// The card now open, and which brief it shows ("morning" or "evening") so it can keep itself current
    var currentBrief: BriefView?
    var briefLiveKind: String?
    /// When each running chat was first seen running, for its timer
    var runningSince: [String: Date] = [:]
    /// Her usage status box, shown in the bubble above her
    let usagePanel = UsagePanelView()
    let bubbleFrame = BubbleFrame(frame: NSRect(x: 0, y: 0, width: 260, height: 40))
    /// The Liquid Glass the list and speech bubble sit on
    lazy var bubbleGlass: NSView = makeGlass(size: bubbleFrame.frame.size, content: bubbleFrame, radius: 18)
    /// The tallest the bubble gets before it scrolls
    let bubbleMaxHeight: CGFloat = 440
    var seen = Set<String>()
    var firstLook = true
    var needed = Set<String>()
    var hideBubble: Timer?
    var chats: [Chat] = []
    /// The last usage warning given, so each level is said once: 80 then 100, for each window
    /// True while a usage check is running; when the last one finished
    var usageBusy = false
    var usageCheckedAt: Date?
    /// Whether you were out of usage at the last look, to tell when it comes back
    var wasBlocked = false
    var warnedFiveHour = 0
    var warnedWeek = 0
    var usage: Usage?
    /// Cursor while Cursor is in front, Claude while Claude is in front
    var host: CompanionHost = .claude
    /// Cursor's included usage, and why the last check failed when it did
    var cursorUsage: CursorUsage?
    var cursorProblem = ""
    var cursorBusy = false
    /// Kiro's credits, read from its log while Kiro is in front
    var kiroUsage: KiroUsage?
    var kiroBusy = false
    /// Antigravity's quota, read from `agy usage --json`
    var antigravityUsage: AntigravityUsage?
    var antigravityBusy = false
    var antigravityCheckedAt: Date?
    let antigravityQueue = DispatchQueue(label: "local.claude-mods.mochi.antigravity", qos: .utility)
    /// Counts Kiro's credits between its own readings, on its own queue
    let kiroLive = KiroLiveCredits()
    let kiroQueue = DispatchQueue(label: "local.claude-mods.mochi.kiro", qos: .utility)
    /// Kiro's chats and time for the briefs, re-read in the background at most every 30 seconds
    var kiroBriefCache: KiroBrief?
    var kiroBriefAt = Date.distantPast
    var kiroBriefBusy = false
    /// Antigravity's chats and time for the briefs, re-read in the background at most every 30 seconds
    var antigravityBriefCache: AntigravityBrief?
    var antigravityBriefAt = Date.distantPast
    var antigravityBriefBusy = false
    var cursorCheckedAt: Date?
    var cursorAttemptedAt: Date?
    var cursorFilePolledAt = Date.distantPast
    /// The Mac's draw, and today's energy, saved every half minute
    var power: PowerReading?
    var powerLog = PowerLog.read() ?? PowerLog(day: dayKey(Date()), wattHours: 0, at: Date())
    var powerSavedAt = Date.distantPast

    /// The Allow and Deny cards by the tool call they answer, and the calls already answered, so none comes back
    /// Each day's turns, approvals and peak usage, for "This week"; saved a few seconds after a change
    var dayLog: DayLog = readDayLog()
    var dayLogDirty = false
    var dayLogSavedAt = Date.distantPast
    /// The open "This week" panel, if any
    var weekPanel: NSPanel?
    var skinPanel: NSPanel?
    weak var weekView: WeekView?
    /// Her thought bubble, when one is up, and when she may next think out loud
    var thoughtPanel: NSPanel?
    var nextThoughtAt = Date().addingTimeInterval(5 * 60)
    var approvals: [String: NSPanel] = [:]
    /// The card view inside each approval panel, so its countdown can be updated
    var approvalViews: [String: ApprovalView] = [:]
    /// A pretend chat waiting for your OK, from "Test the approval keys" in her menu. Nothing real is approved.
    var testChat: Chat?
    var answered = Set<String>()
    /// How long after a chat asks she may still answer for it. The plugin waits 8 seconds in all, so
    /// this ends a second sooner, and her buttons go before the plugin stops waiting for them
    static let answerWindow: Double = 7_000
    /// Whether she shows Allow and Deny for a chat that waits for your OK; on by default, switched off in her menu
    var approveHere: Bool {
        get { UserDefaults.standard.object(forKey: "approveHere") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "approveHere") }
    }

    /// The notification cards beside Mochi, newest first
    var cards: [NSPanel] = []
    static let maxCards = 5

    /// On by default: she only pops up for a chat that needs your OK. Finished work, usage warnings and her
    /// thoughts still go to her list and her pill, not to a card, sound or Mac notification.
    var notificationsHidden: Bool {
        get { UserDefaults.standard.bool(forKey: "notificationsHidden") }
        set { UserDefaults.standard.set(newValue, forKey: "notificationsHidden") }
    }
    var onlyApprovals: Bool {
        get { UserDefaults.standard.object(forKey: "onlyApprovals") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "onlyApprovals") }
    }
    /// Mac notifications are on unless you switch them off in her menu
    var macNotifications: Bool {
        get { UserDefaults.standard.object(forKey: "macNotifications") as? Bool ?? false } // cards beside Mochi instead
        set { UserDefaults.standard.set(newValue, forKey: "macNotifications") }
    }
    /// macOS could not register Mochi for notifications; fall back to a plain one
    var notificationsUnavailable = false

    /// The sound she makes when a chat needs you: one of the Mac's own, or "None"
    static let sounds = ["Purr", "Glass", "Ping", "Submarine", "Hero", "Tink"]
    var needsSound: String {
        get { UserDefaults.standard.string(forKey: "needsSound") ?? "Purr" }
        set { UserDefaults.standard.set(newValue, forKey: "needsSound") }
    }

/// The reset offer you entered, kept on this Mac; nil when there is none
var resetOffer: ResetOffer? {
    get {
        let defaults = UserDefaults.standard
        guard let useBy = defaults.object(forKey: "resetOfferUseBy") as? Double else { return nil }
        return ResetOffer(count: defaults.integer(forKey: "resetOfferCount"), useBy: Date(timeIntervalSince1970: useBy))
    }
    set {
        let defaults = UserDefaults.standard
        if let newValue {
            defaults.set(newValue.useBy.timeIntervalSince1970, forKey: "resetOfferUseBy")
            defaults.set(newValue.count, forKey: "resetOfferCount")
        } else {
            defaults.removeObject(forKey: "resetOfferUseBy")
            defaults.removeObject(forKey: "resetOfferCount")
        }
    }
}

/// When she stops being quiet, in seconds since 1970. 0 when she is not quiet.
var quietUntil: Double {
    get { UserDefaults.standard.double(forKey: "quietUntil") }
    set { UserDefaults.standard.set(newValue, forKey: "quietUntil") }
}

/// Mochi's sounds play at a fifth of the Mac's volume, and not at all while she is quiet
func playAtTwoThirds(_ sound: NSSound?) {
    guard !quietAt(until: quietUntil, now: Date().timeIntervalSince1970) else { return }
    sound?.volume = 1.0 / 5.0
    sound?.play()
}

/// Plays the "a chat needs you" sound, whatever the notification settings
    func playNeedsSound() {
        guard needsSound != "None" else { return }
        playAtTwoThirds(NSSound(named: NSSound.Name(needsSound)))
    }

    /// Whether macOS opens Mochi when you log in (System Settings → General → Login Items)
    var opensAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func setOpensAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Mochi: could not change Open at login: \(error)")
        }
        UserDefaults.standard.set(on, forKey: "openAtLoginChosen")
    }

    /// A mochi:// link from Terminal or another app: "open \"mochi://countdown?chat=Redo%20the%20search&minutes=47\""
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { handleMochiLink(url) }
    }

    func handleMochiLink(_ url: URL) {
        guard let link = parseMochiLink(url) else {
            mochiLog("link: not understood \(url.absoluteString)")
            return
        }
        switch link {
        case .countdown(let name, let minutes):
            guard let chat = chatNamed(name, in: chats) else {
                showCard(title: "No chat to count down", body: "No open chat called \(name)", color: Status.blocked.color, link: nil)
                return
            }
            let now = Date()
            countdowns[chat.id] = ChatTimer(title: chat.title, start: now, end: now.addingTimeInterval(Double(minutes) * 60))
            mochiLog("countdown: \(minutes) min for \(chat.title)")
            showCard(title: "Countdown: \(chat.title)", body: "\(minutes) min. I\'ll tell you when it\'s up.", color: Status.running.color, link: chat.link, dot: chatColor(chat.id), chatID: chat.id)
        case .brief(let kind):
            showBrief(kind, now: Date())
        case .stop(let name):
            let key = name?.lowercased() ?? ""
            guard let entry = countdowns.first(where: { key.isEmpty || $0.value.title.lowercased().contains(key) }) else {
                showCard(title: "No countdown to stop", body: "Nothing is counting down right now.", color: Status.idle.color, link: nil)
                return
            }
            countdowns[entry.key] = nil
            mochiLog("countdown: stopped for \(entry.value.title)")
            showCard(title: "Countdown stopped: \(entry.value.title)", body: "Mochi won\'t tell you when it\'s up.", color: Status.idle.color, link: nil)
        }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        // Only one Mochi at a time: if she is already running, this copy bows out
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty { NSApp.terminate(nil); return }

        // Open at login unless you switched it off in her menu
        if UserDefaults.standard.object(forKey: "openAtLoginChosen") == nil || UserDefaults.standard.bool(forKey: "openAtLoginChosen") {
            if !opensAtLogin { setOpensAtLogin(true) }
        }

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] _, error in
            if error != nil { self?.notificationsUnavailable = true }
        }

        window.contentView = view
        bubbleFrame.scroll.documentView = bubbleView
        chatList.onAnswer = { [weak self] chat, decision in self?.answerApproval(chat, decision) }
        chatList.onRelayout = { [weak self] in self?.showList() }
        chatList.onEditSkin = { [weak self] chat in self?.showSkinEditor(chat) }
        usagePanel.onRefresh = { [weak self] in self?.showUsageDetails() }
        bubbleFrame.autoresizingMask = [.width, .height]
        bubble.contentView = bubbleGlass
        bubble.hasShadow = false // the glass draws its own soft edge

        // Where you left her last time, or the bottom-right corner
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        if let saved = UserDefaults.standard.array(forKey: "origin") as? [CGFloat], saved.count == 2 {
            window.setFrameOrigin(NSPoint(x: saved[0], y: saved[1]))
        } else {
            window.setFrameOrigin(NSPoint(x: screen.maxX - 150, y: screen.minY + 40))
        }
        window.orderFrontRegardless()

        view.onClick = { [weak self] in self?.toggleNotifications() }
        view.onAgentsClick = { [weak self] in self?.showAgents() }
        view.onUsageClick = { [weak self] in
            mochiLog("usage pill clicked")
            self?.showUsageDetails()
        }
        view.onQuickNote = { [weak self] in self?.toggleNote() }
        view.onTalk = { [weak self] in self?.toggleTalk() }
        view.onScroll = { [weak self] in self?.toggleWeek() }
        view.onMenu = { [weak self] event in self?.showMenu(event) }
        view.onMove = { [weak self] in
            guard let self else { return }
            if self.bubble.isVisible { self.placeBubble() }
            if !self.cards.isEmpty || self.briefPanel.isVisible { self.placeCards() }
            if self.note.isVisible { self.placeNote() }
        }
        Shortcuts.add(1, key: kVK_F5, modifiers: 0) { [weak self] in self?.toggleNote() }
        Shortcuts.add(2, key: kVK_F6, modifiers: 0) { [weak self] in self?.toggleTalk() }
        Shortcuts.add(3, key: kVK_ANSI_J) { [weak self] in self?.jumpToWaiting() }
        Shortcuts.add(4, key: kVK_F7, modifiers: 0) { [weak self] in self?.answerWaiting("allow") }
        Shortcuts.add(5, key: kVK_F8, modifiers: 0) { [weak self] in self?.answerWaiting("deny") }
        Shortcuts.add(6, key: kVK_F9, modifiers: 0) { [weak self] in self?.answerWaiting("acceptEdits") }
        Shortcuts.add(7, key: kVK_F10, modifiers: 0) { [weak self] in self?.answerWaiting("auto") }
        // The same four answers on Control-Option 1 to 4, which work without holding Fn (the F-keys above
        // are media keys on a Mac unless Fn is held)
        Shortcuts.add(8, key: kVK_ANSI_1, modifiers: controlKey | optionKey) { [weak self] in self?.answerWaiting("allow") }
        Shortcuts.add(9, key: kVK_ANSI_2, modifiers: controlKey | optionKey) { [weak self] in self?.answerWaiting("deny") }
        Shortcuts.add(10, key: kVK_ANSI_3, modifiers: controlKey | optionKey) { [weak self] in self?.answerWaiting("acceptEdits") }
        Shortcuts.add(11, key: kVK_ANSI_4, modifiers: controlKey | optionKey) { [weak self] in self?.answerWaiting("auto") }
        // Which shortcuts macOS accepted, in shortcuts.json: 0 is accepted, anything else is an error code
        let names = ["1": "quick note F5", "2": "talk F6", "3": "jump Option-J", "4": "allow F7",
                     "5": "deny F8", "6": "accept edits F9", "7": "auto F10", "8": "allow Control-Option-1",
                     "9": "deny Control-Option-2", "10": "accept edits Control-Option-3", "11": "auto Control-Option-4"]
        writeJSON(Dictionary(uniqueKeysWithValues: Shortcuts.results.map { (names[$0.key] ?? $0.key, $0.value as Any) }),
                  to: mochiFolder.appendingPathComponent("shortcuts.json"))
        view.onBadgeClick = { [weak self] in self?.jumpToWaiting() }
        // Old reports pile up otherwise, and she reads every one each second
        DispatchQueue.global(qos: .utility).async { pruneOldSessions() }
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            DispatchQueue.global(qos: .utility).async { pruneOldSessions() }
        }
        NotificationCenter.default.addObserver(forName: .mochiMoved, object: nil, queue: .main) { [weak self] _ in
            self?.placeBubble()
            self?.placeCards()
            if self?.briefPanel.isVisible == true { self?.placeBrief() }
            if self?.note.isVisible == true { self?.placeNote() }
        }

        Timer.scheduledTimer(withTimeInterval: 1.0 / 12, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.view.tick += 1
            // The buttons show while the pointer is near her, whatever the hover events did
            self.view.nearby = buttonsShowFor(pointer: NSEvent.mouseLocation, frame: self.window.frame)
            self.view.needsDisplay = true
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.look() }
        // Keep the usage numbers fresh in the background, so a click shows them at once
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.followHost(app)
        }
        // Seed the pill from the last saved readings before the first network check
        if let known = Usage.read() { usage = known; view.usage = known }
        if let known = CursorUsage.read() { cursorUsage = known; view.cursorUsage = known }
        if let known = AntigravityUsage.read() { antigravityUsage = known; view.antigravityUsage = known }
        refreshAntigravityQuietly()
        followHost(NSWorkspace.shared.frontmostApplication)
        // Until Cursor or Claude has been in front this session, keep the last saved reading on the pill
        if view.shownHost == nil {
            if cursorUsage != nil { view.shownHost = .cursor }
            else if usage != nil { view.shownHost = .claude }
        }
        // Cursor writes a new percent about once a minute. Claude's plan usage is not polled.
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.pollCursorUsageFile()
        }
        // Kiro's credits follow each chat turn: checked every 3 seconds while Kiro is open
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            if self?.view.kiroRunning == true { self?.refreshKiroQuietly() }
        }
        // Antigravity quota: checked every minute while Antigravity is open (or every 3 minutes in background)
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.view.antigravityRunning || (self.antigravityCheckedAt.map { Date().timeIntervalSince($0) >= 180 } ?? true) {
                self.refreshAntigravityQuietly()
            }
        }
        look()
    }

    /// Reads every chat, picks the most urgent status, and announces anything new
    /// Reads the battery and adds this second's draw to today's energy
    func samplePower(now: Date = Date()) {
        guard let reading = readPower() else { return }
        power = reading
        view.power = reading
        if powerLog.add(watts: reading.watts, now: now), now.timeIntervalSince(powerSavedAt) > 30 {
            powerLog.save()
            powerSavedAt = now
        }
        let today = powerLog.day == dayKey(now) ? powerLog.wattHours : 0
        usagePanel.power = reading
        usagePanel.wattHours = today
        chatList.power = reading
        chatList.wattHours = today
        if bubble.isVisible {
            usagePanel.needsDisplay = true
            chatList.needsDisplay = true
        }
    }

    func look() {
        if view.isDragging { return }
        currentLook = MochiLook.read()
        chats = readChats()
        if let testChat { chats.append(testChat) }
        checkUsage()
        samplePower()
        let frontApp = NSWorkspace.shared.frontmostApplication
        followHost(frontApp)
        updateKiroRunning()
        // Claude stays hidden unless she is the app in front, and the pill keeps Cursor's saved reading
        let front = usageFront(bundleID: frontApp?.bundleIdentifier, appName: frontApp?.localizedName,
                               regular: frontApp?.activationPolicy == .regular)
        if front != .claude {
            NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).forEach { $0.hide() }
            if let fresh = CursorUsage.read() {
                if cursorUsage == nil || fresh.at > (cursorUsage?.at ?? 0) { cursorUsage = fresh }
            }
        }
        settleUsagePill()
        pollCursorUsageFile()
        maybeRefreshCursorUsage()
        view.host = host
        if let cursorUsage { view.cursorUsage = cursorUsage }
        view.status = chats.filter { $0.isOpen && $0.isRecent }.max(by: { $0.status.urgency < $1.status.urgency })?.status ?? .idle
        // When each chat was first seen running, for its timer; forgotten once it stops
        let running = Set(chats.filter { $0.status == .running }.map(\.id))
        for chat in chats where chat.status == .running && runningSince[chat.id] == nil {
            let latestMs = chat.log.compactMap(\.at).max() ?? chat.updatedAt
            let candidate = Date(timeIntervalSince1970: latestMs / 1000)
            let age = Date().timeIntervalSince(candidate)
            runningSince[chat.id] = (age > 0 && age < 1800) ? candidate : Date()
        }
        runningSince = runningSince.filter { running.contains($0.key) }
        if view.antigravityRunning {
            let agy = antigravityBriefData()
            if agy.sessions.contains(where: { $0.status == .running }) {
                let today = dayKey(Date())
                var record = dayLog[today] ?? DayRecord()
                record.antigravityWorking += 1
                dayLog[today] = record
                dayLogDirty = true
            }
        }
        // Mochi's circle: the first running chat that still has time left on its estimate
        view.taskMinutesLeft = chats.lazy.compactMap { chat -> Int? in
            guard chat.status == .running, let started = self.runningSince[chat.id] else { return nil }
            return taskCircleMinutes(elapsed: Int(Date().timeIntervalSince(started)), estimate: taskEstimate(chat.log))
        }.first
        // The ring round her badge: how far the first running chat with an estimate has got, and green when one finishes
        var fraction: Double?
        for chat in chats where chat.status == .running {
            guard let started = runningSince[chat.id], let estimate = taskEstimate(chat.log) else { continue }
            fraction = taskProgress(elapsed: Int(Date().timeIntervalSince(started)), estimate: estimate)
            break
        }
        view.ringFraction = fraction
        view.counts = statusCounts(chats)
        refreshMenuBar()
        let stopped = previouslyRunning.subtracting(running)
        if chats.contains(where: { stopped.contains($0.id) && $0.status == .ready }) { lastFinishedAt = Date() }
        previouslyRunning = running
        view.finishedAt = lastFinishedAt
        // The agents running now, read every few seconds from their own transcripts
        if Int(Date().timeIntervalSince1970) % 5 == 0 {
            allAgents = readAgents(now: Date())
        }
        view.activeAgents = allAgents.filter { agentActive(lastActivity: $0.lastActivity, now: Date()) }
        refreshAgentsBox()
        refreshBrief()
        refreshBriefVisibility()
        refreshWeek()
        // The morning brief at 8:00 AM and the wrap-up at 6:00 PM, once each
        if let slot = briefSlot(now: Date(), lastShown: UserDefaults.standard.string(forKey: "lastBriefSlot")) {
            UserDefaults.standard.set(slot, forKey: "lastBriefSlot")
            showBrief(slot.hasSuffix("AM") ? "morning" : "evening", now: Date())
        }
        // A countdown that is up: say so once, then forget it. While one runs, its minutes take the circle
        for (id, countdown) in countdowns where countdown.end <= Date() {
            countdowns[id] = nil
            let minutes = Int(countdown.end.timeIntervalSince(countdown.start) / 60)
            showCard(title: "Time\'s up: \(countdown.title)", body: "Your \(minutes) min countdown has finished.", color: Status.ready.color, link: nil, dot: chatColor(id), chatID: id)
            playNeedsSound()
        }
        if let next = countdowns.values.min(by: { $0.end < $1.end }) {
            view.taskMinutesLeft = max(1, Int(ceil(next.end.timeIntervalSinceNow / 60)))
        }
        // Sparkles only while a live chat is in Auto
        view.autoMode = chats.contains(where: approvingOnItsOwn)

        var fresh: [(Event, Chat)] = []
        for chat in chats {
            for event in chat.log {
                let key = "\(chat.id)|\(event.at ?? 0)|\(event.text)"
                if seen.insert(key).inserted, !firstLook { fresh.append((event, chat)) }
            }
            // A chat that just started waiting for you
            if chat.status == .needsInput, needsYou(waiting: chat.waiting), needed.insert(chat.id).inserted, !firstLook {
                let why = chat.waiting.isEmpty ? "Waiting for your OK" : chat.waiting
                // With Allow and Deny to answer on, their card carries the question instead
                if !approveHere || chat.requestId.isEmpty {
                    showCard(title: "⏰ \(chat.title) needs you", body: why, color: Status.needsInput.color,
                             link: chat.link, dot: chatColor(chat.id), chatID: chat.id)
                }
                notify(title: "⏰ \(chat.title) needs you", body: why, link: chat.link, silent: true)
                playNeedsSound()
            }
            if chat.status != .needsInput { needed.remove(chat.id) }
        }
        firstLook = false

        refreshChatList()
        // Each second a chat is working or waiting for you counts toward today, while Mochi is open
        for chat in chats where chat.status == .running || chat.status == .needsInput {
            recordSecond(&dayLog, day: dayKey(Date()), chatID: chat.id, title: chat.title, waiting: chat.status == .needsInput)
            dayLogDirty = true
        }
        // Each new finished turn counts toward its day, for "This week"
        for (event, chat) in fresh where event.kind == "turn" {
            let when = Date(timeIntervalSince1970: (event.at ?? Date().timeIntervalSince1970 * 1000) / 1000)
            recordTurn(&dayLog, day: dayKey(when), chatID: chat.id, title: chat.title)
            dayLogDirty = true
        }
        if dayLogDirty, Date().timeIntervalSince(dayLogSavedAt) > 5 {
            writeDayLog(dayLog)
            dayLogDirty = false
            dayLogSavedAt = Date()
        }

        // While she is quiet, or only approvals are wanted, finished work gets no card, sound or Mac notification;
        // the count still goes up
        let quiet = quietAt(until: quietUntil, now: Date().timeIntervalSince1970)
        let finishedShows = !quiet && noticeAllowed(.finished, onlyApprovals: onlyApprovals)
        if !fresh.isEmpty {
            view.unread += fresh.count
            // A card beside Mochi for every new thing, oldest first so the newest lands on top
            for (event, chat) in fresh.sorted(by: { ($0.0.at ?? 0) < ($1.0.at ?? 0) }) where finishedShows {
                let color = event.text == "Stopped" ? Status.blocked.color : chat.status.color
                showCard(title: event.headline(chat.title), body: event.summary, color: color, link: chat.link,
                         dot: chatColor(chat.id), chatID: chat.id)
            }
            if finishedShows { playAtTwoThirds(NSSound(named: "Pop")) }
        }
        // One Mac notification per new event, oldest first
        for (event, chat) in fresh.sorted(by: { ($0.0.at ?? 0) < ($1.0.at ?? 0) }) where finishedShows {
            notify(title: event.headline(chat.title), body: event.summary, link: chat.link)
        }
        syncApprovals()
        if view.status == .needsInput { hideThought() }
        maybeThink()
    }

    /// Opens the chat that has waited longest for your OK; says so when none is waiting
    func jumpToWaiting() {
        guard let chat = oldestWaiting(chats) else {
            say("No chat needs you right now", color: Status.ready.color)
            return
        }
        if chat.link == nil {
            say("⏰ \(chat.title) needs you in its terminal", color: Status.needsInput.color)
        } else {
            openChat(chat.link)
        }
    }

    /// A card when usage passes 80% or reaches 100% of the 5-hour window or the week
    func checkUsage() {
        if cursorUsage == nil { cursorUsage = CursorUsage.read() }
        guard let now = Usage.read() else { return }
        let isFirst = usage == nil
        usage = now
        view.usage = now
        settleUsagePill()
        if recordPeak(&dayLog, day: dayKey(Date()), percent: now.fiveHour) { dayLogDirty = true }
        func level(_ percent: Int) -> Int { percent >= 100 ? 100 : percent >= 80 ? 80 : 0 }
        let five = level(now.fiveHour), week = level(now.week)
        if isFirst { warnedFiveHour = five; warnedWeek = week; wasBlocked = now.blocked != nil; return } // no warning for what was already so at launch
        let usageShows = host == .claude && noticeAllowed(.usage, onlyApprovals: onlyApprovals)
        // You ran out: say when you can continue
        if usageShows, let back = now.backText, !wasBlocked {
            showCard(title: "⏳ \(now.blocked?.what ?? "Limit") reached", body: back,
                     color: Usage.color(100), link: nil)
            warnedFiveHour = max(warnedFiveHour, five); warnedWeek = max(warnedWeek, week)
        } else if usageShows, five > warnedFiveHour, five < 100 {
            showCard(title: "⚠️ 5-hour usage at \(now.fiveHour)%", body: "Week: \(now.week)% used",
                     color: Usage.color(now.fiveHour), link: nil)
        } else if usageShows, week > warnedWeek, week < 100 {
            showCard(title: "⚠️ Weekly usage at \(now.week)%",
                     body: "5-hour window: \(now.fiveHour)% used", color: Usage.color(now.week), link: nil)
        }
        // The limit lifted: you can continue
        if usageShows, wasBlocked, now.blocked == nil {
            showCard(title: "✅ Claude is back", body: "Your usage reset. You can continue!",
                     color: Status.ready.color, link: nil)
            playAtTwoThirds(NSSound(named: "Glass"))
        }
        wasBlocked = now.blocked != nil
        warnedFiveHour = five < warnedFiveHour ? five : max(warnedFiveHour, five) // a new window starts the warnings over
        warnedWeek = week < warnedWeek ? week : max(warnedWeek, week)
    }

    /// The front app stays visible. Claude hides when Claude is not that app, and Cursor does the same.
    /// Mochi herself, helpers, and any other app leave the last reading on the pill
    func followHost(_ app: NSRunningApplication?) {
        followHost(app?.bundleIdentifier, name: app?.localizedName, regular: app?.activationPolicy == .regular)
    }

    func followHost(_ bundleID: String?, name: String? = nil, regular: Bool = true) {
        let switched = usageFront(bundleID: bundleID, appName: name, regular: regular)
        if switched == .same { return }
        setKiroFront(isKiroBundle(bundleID)) // Kiro changes only her pill; Claude and Cursor are handled below as before
        setAntigravityFront(isAntigravityBundle(bundleID, appName: name))
        if switched == .cursor, host == .cursor { return }
        if switched == .claude, host == .claude { return }
        if switched == .other {
            for bundle in appsToHide(frontBundleID: bundleID, appName: name, regular: regular) {
                NSRunningApplication.runningApplications(withBundleIdentifier: bundle).forEach { $0.hide() }
            }
            return
        }
        let next: CompanionHost = switched == .cursor ? .cursor : .claude
        let changed = next != host
        host = next
        settleUsagePill()
        view.host = host
        if let cursorUsage { view.cursorUsage = cursorUsage }
        view.needsDisplay = true
        let shownBundle = next == .cursor ? cursorBundleID : claudeBundleID
        NSRunningApplication.runningApplications(withBundleIdentifier: shownBundle).forEach { $0.unhide() }
        if changed {
            mochiLog(next == .cursor ? "connected to Cursor" : "connected to Claude")
            if next == .cursor { refreshCursorQuietly() }
            if bubble.isVisible {
                if bubbleFrame.scroll.documentView === chatList {
                    fillChatList()
                    showList()
                } else if bubbleFrame.scroll.documentView === usagePanel {
                    renderUsagePanel(fresh: false, updating: false)
                }
            }
        }
        for bundle in appsToHide(frontBundleID: bundleID, appName: name, regular: regular) {
            NSRunningApplication.runningApplications(withBundleIdentifier: bundle).forEach { $0.hide() }
        }
    }

    /// Click the usage label: shows the numbers Mochi already has at once, then refreshes Claude and Cursor
    func showUsageDetails() {
        if view.showsMultiWithAntigravity { showMultiAppDetails(); return }
        if view.kiroOnPill { showKiroDetails(); return }
        if view.antigravityOnPill { showAntigravityDetails(); return }
        if let known = Usage.read() { usage = known; view.usage = known }
        if cursorUsage == nil { cursorUsage = CursorUsage.read() }
        renderUsagePanel(fresh: false, updating: true)
        let group = DispatchGroup()
        var claudeOK = false
        var cursorOK = false
        group.enter()
        refreshUsageQuietly { ok in claudeOK = ok; group.leave() }
        group.enter()
        refreshCursorQuietly(force: true) { ok in cursorOK = ok; group.leave() }
        group.notify(queue: .main) { [weak self] in
            self?.renderUsagePanel(fresh: claudeOK || cursorOK, updating: false)
        }
    }

    /// Asks Claude for usage in the background. Skipped if the last check was under 30 seconds ago,
    /// so a flurry of clicks never starts a flurry of checks.
    func refreshUsageQuietly(_ done: ((Bool) -> Void)? = nil) {
        if usageBusy { done?(false); return }
        if let last = usageCheckedAt, Date().timeIntervalSince(last) < 30 {
            done?(true)
            return
        }
        usageBusy = true
        refreshUsageFromClaude { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                self.usageBusy = false
                if ok { self.usageCheckedAt = Date() }
                if let fresh = Usage.read() { self.usage = fresh; self.view.usage = fresh }
                self.view.needsDisplay = true
                done?(ok)
            }
        }
    }

    /// Kiro came to the front or left it. Credits are read when it opens and while it stays in front; never when it is not
    func setKiroFront(_ front: Bool) {
        guard view.kiroFront != front else { return }
        view.kiroFront = front
        view.needsDisplay = true
        mochiLog(front ? "pill: Kiro" : "pill: Kiro hidden")
        if front { refreshKiroQuietly() }
    }

    /// Notices Kiro, Antigravity and Cursor opening and closing. Kiro's credits are read when it opens; once closed, they leave the pill
    func updateKiroRunning() {
        let kiro = !NSRunningApplication.runningApplications(withBundleIdentifier: kiroBundleID).isEmpty
        let antigravity = !NSRunningApplication.runningApplications(withBundleIdentifier: antigravityBundleID).isEmpty
        let cursor = !NSRunningApplication.runningApplications(withBundleIdentifier: cursorBundleID).isEmpty
        let claude = !NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).isEmpty
        if view.cursorRunning != cursor { view.cursorRunning = cursor; view.needsDisplay = true }
        if view.claudeRunning != claude { view.claudeRunning = claude; view.needsDisplay = true }
        if view.antigravityRunning != antigravity {
            view.antigravityRunning = antigravity
            view.needsDisplay = true
            mochiLog(antigravity ? "Antigravity open" : "Antigravity closed")
            if antigravity { refreshAntigravityQuietly(force: true) }
        }
        if view.kiroRunning != kiro {
            view.kiroRunning = kiro
            view.needsDisplay = true
            mochiLog(kiro ? "Kiro open" : "Kiro closed")
            if kiro { refreshKiroQuietly() }
        }
    }

    func setAntigravityFront(_ front: Bool) {
        guard view.antigravityFront != front else { return }
        view.antigravityFront = front
        view.needsDisplay = true
        mochiLog(front ? "pill: Antigravity" : "pill: Antigravity hidden")
        if front { refreshAntigravityQuietly() }
    }

    func refreshAntigravityQuietly(force: Bool = false, _ done: ((Bool) -> Void)? = nil) {
        if antigravityBusy { done?(false); return }
        if !force, let last = antigravityCheckedAt, Date().timeIntervalSince(last) < 20 {
            done?(true)
            return
        }
        antigravityBusy = true
        antigravityQueue.async { [weak self] in
            let found = fetchAntigravityUsage()
            DispatchQueue.main.async {
                guard let self else { return }
                self.antigravityBusy = false
                if let found {
                    self.antigravityCheckedAt = Date()
                    let changed = found != self.antigravityUsage
                    self.antigravityUsage = found
                    self.view.antigravityUsage = found
                    self.view.needsDisplay = true
                    if changed {
                        mochiLog("antigravity usage \(found.usedPercent)%")
                        self.updateOpenAntigravityBox(found)
                        self.updateOpenMultiAppBox()
                    }
                }
                done?(found != nil)
            }
        }
    }

    func updateOpenAntigravityBox(_ agy: AntigravityUsage) {
        guard bubble.isVisible, bubbleFrame.scroll.documentView === usagePanel, usagePanel.antigravityMode, !usagePanel.checking else { return }
        let clock = DateFormatter()
        clock.dateFormat = Calendar.current.isDateInToday(agy.at) ? "h:mm a" : "d MMM, h:mm a"
        usagePanel.antigravity = agy
        usagePanel.footnote = "Updated \(clock.string(from: agy.at))"
        usagePanel.needsDisplay = true
    }

    func showAntigravityDetails() {
        renderAntigravityPanel(updating: true)
        refreshAntigravityQuietly(force: true) { [weak self] ok in
            self?.renderAntigravityPanel(updating: false, fresh: ok)
        }
    }

    func updateOpenMultiAppBox() {
        guard bubble.isVisible, bubbleFrame.scroll.documentView === usagePanel, usagePanel.multiAppMode, !usagePanel.checking,
              let agy = antigravityUsage ?? AntigravityUsage.read() else { return }
        let clock = DateFormatter()
        clock.dateFormat = Calendar.current.isDateInToday(agy.at) ? "h:mm a" : "d MMM, h:mm a"
        usagePanel.antigravity = agy
        usagePanel.multiClaude = view.claudeRunning ? usage : nil
        usagePanel.multiCursor = view.cursorRunning ? (cursorUsage ?? CursorUsage.read()) : nil
        usagePanel.multiKiro = view.kiroRunning ? kiroUsage : nil
        usagePanel.footnote = "Updated \(clock.string(from: agy.at))"
        usagePanel.needsDisplay = true
    }

    func showMultiAppDetails() {
        renderMultiAppPanel(updating: true)
        let group = DispatchGroup()
        var anyOK = false
        group.enter()
        refreshAntigravityQuietly(force: true) { ok in if ok { anyOK = true }; group.leave() }
        if view.claudeRunning {
            group.enter()
            refreshUsageQuietly { ok in if ok { anyOK = true }; group.leave() }
        }
        if view.cursorRunning {
            group.enter()
            refreshCursorQuietly(force: true) { ok in if ok { anyOK = true }; group.leave() }
        }
        if view.kiroRunning {
            group.enter()
            refreshKiroQuietly { ok in if ok { anyOK = true }; group.leave() }
        }
        group.notify(queue: .main) { [weak self] in
            self?.renderMultiAppPanel(updating: false, fresh: anyOK)
        }
    }

    func renderMultiAppPanel(updating: Bool, fresh: Bool = false) {
        guard let agy = antigravityUsage ?? AntigravityUsage.read() else {
            showUsageDetails()
            return
        }
        let clock = DateFormatter()
        clock.dateFormat = Calendar.current.isDateInToday(agy.at) ? "h:mm a" : "d MMM, h:mm a"
        usagePanel.multiAppMode = true
        usagePanel.kiroMode = false
        usagePanel.antigravityMode = false
        usagePanel.antigravity = agy
        usagePanel.multiClaude = view.claudeRunning ? (usage ?? Usage.read()) : nil
        usagePanel.multiCursor = view.cursorRunning ? (cursorUsage ?? CursorUsage.read()) : nil
        usagePanel.multiKiro = view.kiroRunning ? kiroUsage : nil
        usagePanel.power = power
        usagePanel.openedAt = Date()
        usagePanel.checking = updating
        usagePanel.footnote = updating ? "Checking now…" : "\(fresh ? "Checked" : "Last read") \(clock.string(from: agy.at))"
        if briefPanel.isVisible { briefPanel.orderOut(nil) }
        let worst = max(agy.usedPercent,
                        usagePanel.multiClaude.map { max($0.fiveHour, $0.week) } ?? 0,
                        usagePanel.multiCursor?.percent ?? 0,
                        usagePanel.multiKiro?.usedPercent ?? 0)
        showUsagePanel(accent: Usage.color(worst))
        hideBubble?.invalidate()
        guard !updating else { return }
        hideBubble = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
            self?.bubble.orderOut(nil)
            self?.placeCards()
        }
    }

    func renderAntigravityPanel(updating: Bool, fresh: Bool = false) {
        guard let agy = antigravityUsage ?? AntigravityUsage.read() else {
            say("No Antigravity usage reading yet. Make sure `agy` is signed in.", color: Status.idle.color)
            return
        }
        let clock = DateFormatter()
        clock.dateFormat = Calendar.current.isDateInToday(agy.at) ? "h:mm a" : "d MMM, h:mm a"
        usagePanel.multiAppMode = false
        usagePanel.kiroMode = false
        usagePanel.antigravityMode = true
        usagePanel.antigravity = agy
        usagePanel.power = power
        usagePanel.openedAt = Date()
        usagePanel.checking = updating
        usagePanel.footnote = updating ? "Checking now…" : "\(fresh ? "Checked" : "Last read") \(clock.string(from: agy.at))"
        if briefPanel.isVisible { briefPanel.orderOut(nil) }
        showUsagePanel(accent: Usage.color(agy.usedPercent))
        hideBubble?.invalidate()
        guard !updating else { return }
        hideBubble = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
            self?.bubble.orderOut(nil)
            self?.placeCards()
        }
    }

    /// Reads Kiro's log in the background and puts the newest credits on the pill
    func refreshKiroQuietly(_ done: ((Bool) -> Void)? = nil) {
        if kiroBusy { done?(false); return }
        kiroBusy = true
        let live = kiroLive
        kiroQueue.async { [weak self] in
            let found = live.update()
            DispatchQueue.main.async {
                guard let self else { return }
                self.kiroBusy = false
                if let found, found != self.kiroUsage {
                    self.kiroUsage = found
                    self.view.kiroUsage = found
                    self.view.needsDisplay = true
                    self.updateOpenKiroBox(found)
                }
                done?(found != nil)
            }
        }
    }

    /// The usage box follows the live count while it is open on Kiro
    func updateOpenKiroBox(_ kiro: KiroUsage) {
        guard bubble.isVisible, bubbleFrame.scroll.documentView === usagePanel, usagePanel.kiroMode, !usagePanel.checking else { return }
        let clock = DateFormatter()
        clock.dateFormat = Calendar.current.isDateInToday(kiro.at) ? "h:mm a" : "d MMM, h:mm a"
        usagePanel.kiro = kiro
        usagePanel.kiroCursor = view.showsBoth ? cursorUsage : nil
        usagePanel.footnote = "Updated \(clock.string(from: kiro.at))"
        usagePanel.needsDisplay = true
    }

    /// A click on the pill while Kiro is in front: the credits at once, then a fresh read
    func showKiroDetails() {
        renderKiroPanel(updating: true)
        let group = DispatchGroup()
        var kiroOK = false
        group.enter()
        refreshKiroQuietly { ok in kiroOK = ok; group.leave() }
        if view.showsBoth {
            group.enter()
            refreshCursorQuietly(force: true) { _ in group.leave() }
        }
        group.notify(queue: .main) { [weak self] in self?.renderKiroPanel(updating: false, fresh: kiroOK) }
    }

    func renderKiroPanel(updating: Bool, fresh: Bool = false) {
        guard let kiro = kiroUsage else {
            say("No Kiro credit reading yet. Use Kiro and I'll pick one up.", color: Status.idle.color)
            return
        }
        let clock = DateFormatter()
        clock.dateFormat = Calendar.current.isDateInToday(kiro.at) ? "h:mm a" : "d MMM, h:mm a"
        usagePanel.multiAppMode = false
        usagePanel.kiroMode = true
        usagePanel.antigravityMode = false
        usagePanel.kiro = kiro
        usagePanel.kiroCursor = view.showsBoth ? cursorUsage : nil
        usagePanel.power = power
        usagePanel.openedAt = Date()
        usagePanel.checking = updating
        usagePanel.footnote = updating ? "Checking now…" : "\(fresh ? "Checked" : "Last read") \(clock.string(from: kiro.at))"
        if briefPanel.isVisible { briefPanel.orderOut(nil) }
        showUsagePanel(accent: Usage.color(max(kiro.usedPercent, usagePanel.kiroCursor?.percent ?? 0)))
        hideBubble?.invalidate()
        guard !updating else { return }
        hideBubble = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
            self?.bubble.orderOut(nil)
            self?.placeCards()
        }
    }

    /// The pill shows Cursor's percent while Cursor is in front. Claude's reading stays off that pill.
    func settleUsagePill() {
        let show: CompanionHost
        if host == .cursor, cursorUsage != nil {
            show = .cursor
        } else if host == .claude, usage != nil {
            show = .claude
        } else if cursorUsage != nil {
            show = .cursor
        } else if usage != nil {
            show = .claude
        } else {
            return
        }
        if view.shownHost != show {
            view.shownHost = show
            view.needsDisplay = true
            mochiLog(show == .cursor ? "pill: Cursor" : "pill: Claude")
        }
    }

    /// Picks up a newer `cursor-usage.json` about once a minute without opening Keychain
    func pollCursorUsageFile(now: Date = Date()) {
        guard now.timeIntervalSince(cursorFilePolledAt) >= 60 else { return }
        cursorFilePolledAt = now
        guard let fresh = CursorUsage.read() else { return }
        let oldAt = cursorUsage?.at ?? 0
        guard fresh.at > oldAt || cursorUsage == nil else { return }
        cursorUsage = fresh
        view.cursorUsage = fresh
        view.needsDisplay = true
        if bubble.isVisible, bubbleFrame.scroll.documentView === usagePanel {
            usagePanel.needsDisplay = true
        }
    }

    /// Polls Cursor for usage when the timer in `look()` says it is due
    func maybeRefreshCursorUsage(now: Date = Date()) {
        let failed = !cursorProblem.isEmpty
        let front = isCursorFrontNow() || host == .cursor
        guard shouldRefreshCursor(now: now, attemptedAt: cursorAttemptedAt, cursorFront: front,
                                  lastFailed: failed, busy: cursorBusy, force: false) else { return }
        refreshCursorQuietly()
    }

    /// Asks Cursor for usage in the background. While Cursor is in front, polls about every 12 seconds;
    /// in the background, about every minute; after a failure, retries about every 8 seconds.
    func refreshCursorQuietly(force: Bool = false, _ done: ((Bool) -> Void)? = nil) {
        let failed = !cursorProblem.isEmpty
        let front = isCursorFrontNow() || host == .cursor
        if !force, !shouldRefreshCursor(now: Date(), attemptedAt: cursorAttemptedAt, cursorFront: front,
                                        lastFailed: failed, busy: cursorBusy, force: false) {
            done?(false)
            return
        }
        if cursorBusy { done?(false); return }
        cursorAttemptedAt = Date()
        cursorBusy = true
        refreshCursorUsage { [weak self] fetch in
            DispatchQueue.main.async {
                guard let self else { return }
                self.cursorBusy = false
                let usageChanged = fetch.usage != nil
                let hadProblem = !self.cursorProblem.isEmpty
                let problemChanged = fetch.problem != nil && fetch.problem != self.cursorProblem
                if let usage = fetch.usage {
                    self.cursorCheckedAt = Date()
                    self.cursorUsage = usage
                    self.cursorProblem = ""
                    mochiLog("cursor usage \(usage.percent)% \(usage.plan)")
                } else if let problem = fetch.problem {
                    if problemChanged { mochiLog("cursor usage: \(problem)") }
                    self.cursorProblem = problem
                } else {
                    self.cursorProblem = ""
                }
                if let cursorUsage = self.cursorUsage { self.view.cursorUsage = cursorUsage }
                self.chatList.cursor = self.host == .cursor ? self.cursorUsage : nil
                self.view.needsDisplay = true
                guard usageChanged || problemChanged || hadProblem else { done?(fetch.usage != nil); return }
                if self.bubble.isVisible, self.host == .cursor, self.bubbleFrame.scroll.documentView === self.chatList {
                    self.showList()
                } else if self.bubble.isVisible, self.host == .cursor, self.bubbleFrame.scroll.documentView === self.usagePanel {
                    self.renderUsagePanel(fresh: fetch.usage != nil, updating: false)
                }
                done?(fetch.usage != nil)
            }
        }
    }

    /// The glass panel: Claude's limits and Cursor's included usage, and how fresh the reading is
    func renderUsagePanel(fresh: Bool, updating: Bool = false) {
        usagePanel.multiAppMode = false
        usagePanel.kiroMode = false
        usagePanel.antigravityMode = false
        let cursor = host == .cursor ? (cursorUsage ?? CursorUsage.read()) : nil
        let shown = host == .claude ? usage : nil
        guard shown != nil || cursor != nil || (host == .cursor && !cursorProblem.isEmpty) || power != nil else {
            say("No usage reading yet. Send a message and I'll get one.", color: Status.idle.color)
            return
        }
        let worst = shown.map { max($0.fiveHour, $0.week) } ?? cursor?.percent ?? power.map { 100 - $0.percent } ?? 0
        let readingAt = Date(timeIntervalSince1970: (shown?.at ?? cursor?.at ?? Date().timeIntervalSince1970 * 1000) / 1000)
        let clock = DateFormatter()
        clock.dateFormat = Calendar.current.isDateInToday(readingAt) ? "h:mm a" : "d MMM, h:mm a"
        let when = clock.string(from: readingAt)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let samples: [UsagePoint]
        if host == .cursor {
            let live = cursor.map { UsagePoint(at: $0.at, fiveHour: $0.percent, week: $0.percent) }
            samples = cursorUsageSamples(from: home.appendingPathComponent(".claude/mochi/cursor-usage-history.json"), live: live)
        } else {
            let live = shown.map { UsagePoint(at: $0.at, fiveHour: $0.fiveHour, week: $0.week) }
            samples = usageSamples(from: home.appendingPathComponent("Library/Application Support/Claude/plan-usage-history.json"), live: live)
        }
        usagePanel.host = host
        usagePanel.usage = shown
        usagePanel.cursor = cursor
        usagePanel.cursorProblem = host == .cursor ? cursorProblem : ""
        usagePanel.resetOffer = host == .claude ? resetOffer : nil
        usagePanel.power = power
        usagePanel.wattHours = powerLog.day == dayKey(Date()) ? powerLog.wattHours : 0
        usagePanel.progress = usageProgress(samples)
        usagePanel.openedAt = Date()
        usagePanel.checking = updating
        if updating {
            usagePanel.footnote = "Checking now…"
        } else if host == .cursor, !cursorProblem.isEmpty, cursor == nil {
            usagePanel.footnote = cursorProblem
        } else if host == .cursor, !cursorProblem.isEmpty {
            usagePanel.footnote = "Last read \(when)"
        } else if host == .cursor, let ok = cursorCheckedAt, Date().timeIntervalSince(ok) > 90 {
            usagePanel.footnote = "Last successful read \(when) — rechecking…"
        } else {
            usagePanel.footnote = fresh ? "Checked \(when)" : "Last read \(when)"
        }
        if briefPanel.isVisible { briefPanel.orderOut(nil) }
        showUsagePanel(accent: Usage.color(worst))
        mochiLog("usage box shown: \(usageState(worst: worst)), \(updating ? "checking" : fresh ? "fresh" : "last read")")
        // It stays up long enough to read the progress line, and stays open while a fresh reading is on its way
        hideBubble?.invalidate()
        guard !updating else { return }
        let stay: TimeInterval = usagePanel.progress.count >= 2 ? 45 : 15
        hideBubble = Timer.scheduledTimer(withTimeInterval: stay, repeats: false) { [weak self] _ in
            self?.bubble.orderOut(nil)
            self?.placeCards()
        }
    }

    /// A notification card beside Mochi; it fades out on its own after a while
    func showCard(title: String, body: String, color: NSColor, link: String?, seconds: Double = 5, dot: NSColor? = nil, chatID: String? = nil) {
        guard cardMayShow(hidden: notificationsHidden) else { return }
        mochiLog("card: \(title) | \(body)")
        let panel = floatingPanel(size: CardView.size)
        panel.acceptsMouseMovedEvents = true // so the title underlines under the pointer
        panel.hasShadow = false // the glass draws its own soft edge
        let card = CardView(title: title, body: body, accent: color)
        card.dot = dot
        card.chatID = chatID
        let glass = glassBackground(for: card, tint: color)
        card.onOpen = { [weak self, weak panel] in
            openChat(link)
            if let panel { self?.dismiss(panel) }
        }
        card.onClose = { [weak self, weak panel] in if let panel { self?.dismiss(panel) } }
        panel.contentView = glass
        panel.alphaValue = 0

        cards.insert(panel, at: 0)
        // The cap never pushes out an Allow and Deny card: a chat waiting for you stays put
        while cards.count > Self.maxCards, let oldest = cards.last(where: { panel in !approvals.values.contains(panel) }) {
            dismiss(oldest)
        }
        placeCards()
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = 1 }

        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self, weak panel] _ in
            if let panel { self?.dismiss(panel) }
        }
    }

    /// macOS Liquid Glass behind a card, the same glass the system's own notifications use,
    /// lightly tinted by the card's colour
    func glassBackground(for card: NSView, tint: NSColor) -> NSView {
        let glass = makeGlass(size: card.frame.size, content: card, radius: 18)
        tintGlass(glass, tint)
        return glass
    }

    /// Liquid Glass holding a view; frosted glass on Macs too old for it
    func makeGlass(size: NSSize, content: NSView, radius: CGFloat) -> NSView {
        let frame = NSRect(origin: .zero, size: size)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.style = .regular
            glass.cornerRadius = radius
            if #available(macOS 27.0, *) { glass.effectIsInteractive = true } // it responds as the pointer moves over it
            glass.contentView = content
            return glass
        }
        let frosted = NSVisualEffectView(frame: frame)
        frosted.material = .hudWindow
        frosted.blendingMode = .behindWindow
        frosted.state = .active
        frosted.wantsLayer = true
        frosted.layer?.cornerRadius = radius
        frosted.layer?.masksToBounds = true
        content.frame = frame
        content.autoresizingMask = [.width, .height]
        frosted.addSubview(content)
        return frosted
    }

    /// A faint wash of colour through the glass
    func tintGlass(_ view: NSView, _ color: NSColor) {
        if #available(macOS 26.0, *), let glass = view as? NSGlassEffectView {
            glass.tintColor = color.withAlphaComponent(0.12)
        }
    }

    func dismiss(_ panel: NSPanel) {
        guard let index = cards.firstIndex(of: panel) else { return }
        cards.remove(at: index)
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; panel.animator().alphaValue = 0 }) {
            panel.orderOut(nil)
        }
        placeCards()
    }

    // MARK: - Allow and Deny from Mochi

    /// Each chat waiting for your OK gets an Allow and Deny card while its tool call can still be answered.
    /// A card goes once you answer, the chat moves on, or the time runs out. Also tells the plugin she is here.
    func syncApprovals() {
        let now = Date().timeIntervalSince1970 * 1000
        let asking = approveHere ? chats.filter {
            $0.status == .needsInput && !$0.requestId.isEmpty && now - $0.askedAt < Self.answerWindow
                && needsYou(waiting: $0.waiting) && !answered.contains($0.requestId) && showsApprovalCard($0)
        } : []
        answered = answered.filter { id in chats.contains { $0.requestId == id } }
        let ids = Set(asking.map { $0.requestId })
        for id in Array(approvals.keys) where !ids.contains(id) { closeApproval(id) }
        for chat in asking where approvals[chat.requestId] == nil { showApproval(chat) }
        // The countdown: how long is left to answer each card
        for chat in asking {
            let left = answerSecondsLeft(askedAt: chat.askedAt, now: now, window: Self.answerWindow)
            approvalViews[chat.requestId]?.subtitle = left == 1 ? "Answer in 1 second, or Claude asks you itself."
                : "Answer in \(left) seconds, or Claude asks you itself."
            approvalViews[chat.requestId]?.needsDisplay = true
        }

        // The plugin waits for her answer only while she is here and showing the request
        if approveHere {
            // "auto" says whether she is showing the Auto sparkles, so a test can check what she shows
            writeJSON(["at": now, "pending": asking.map { $0.requestId }, "auto": view.autoMode],
                      to: mochiFolder.appendingPathComponent("presence.json"))
        }
    }

    func showApproval(_ chat: Chat) {
        mochiLog("card shown for \(chat.title) (\(chat.requestId)): \(!chat.detail.isEmpty ? chat.detail : chat.waiting)")
        let id = chat.requestId
        let panel = floatingPanel(size: ApprovalView.size)
        panel.acceptsMouseMovedEvents = true
        panel.hasShadow = false // the glass draws its own soft edge
        // The whole command or path when Claude sent it, else the short line
        let why = !chat.detail.isEmpty ? chat.detail : chat.waiting.isEmpty ? "Waiting for your OK" : chat.waiting
        let card = ApprovalView(title: approvalQuestion(chat: chat.title, waiting: chat.waiting),
                                subtitle: "Answer in 7 seconds, or Claude asks you itself.",
                                body: why, accent: Status.needsInput.color, offersModes: chat.canSwitchMode)
        card.dot = chatColor(chat.id)
        card.chatID = chat.id
        card.onOpen = { openChat(chat.link) } // the card stays, so you can read the chat and then answer
        card.onClose = { [weak self] in self?.closeApproval(id) }
        card.onAnswer = { [weak self] decision in
            mochiLog("\(decision): clicked on \(chat.title) (\(chat.requestId))")
            self?.answerApproval(chat, decision)
        }
        panel.contentView = glassBackground(for: card, tint: Status.needsInput.color)
        panel.alphaValue = 0

        approvals[id] = panel
        approvalViews[id] = card
        cards.insert(panel, at: 0)
        placeCards()
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = 1 }
    }

    /// Takes an Allow and Deny card away, and never offers that tool call again
    func closeApproval(_ id: String) {
        answered.insert(id)
        approvalViews.removeValue(forKey: id)
        guard let panel = approvals.removeValue(forKey: id) else { return }
        dismiss(panel)
    }

    /// F7 allows and F8 denies the request of the chat that has waited longest for your OK: the one nearest its time limit
    func answerWaiting(_ decision: String) {
        let target = keyTarget(chats, showing: Set(approvals.keys), testID: testChat?.requestId)
        guard let chat = target.chat else {
            if target.waiting > 1 {
                mochiLog("\(decision): \(target.waiting) cards showing, not answered")
                showCard(title: "\(target.waiting) chats are waiting", body: "Click Allow or Deny on the one you mean.",
                         color: Status.needsInput.color, link: nil)
            } else {
                mochiLog("\(decision): no card showing, nothing to answer")
            }
            return
        }
        // A chat started before the plugin could switch modes would ignore Accept edits and Auto: say so instead
        if decision == "acceptEdits" || decision == "auto", !chat.canSwitchMode, chat.id != "mochi-test" {
            mochiLog("\(decision): \(chat.title) runs an older plugin that cannot switch modes, not answered")
            showCard(title: "\(chat.title) can't switch modes", body: "Start a new chat to load the latest plugin. Allow and Deny still work.",
                     color: Status.blocked.color, link: chat.link)
            return
        }
        mochiLog("\(decision): answering \(chat.title) (\(chat.requestId))")
        answerApproval(chat, decision)
    }

    /// Writes your answer for the chat's waiting tool call; the plugin picks it up and carries on
    func answerApproval(_ chat: Chat, _ decision: String) {
        if chat.id == "mochi-test" { finishTest(chat, decision); return }
        recordAnswer(&dayLog, day: dayKey(Date()), allowed: decision != "deny")
        dayLogDirty = true
        let answer: [String: Any] = [
            "requestId": chat.requestId, "decision": decision, "at": Date().timeIntervalSince1970 * 1000,
        ]
        writeJSON(answer, to: mochiFolder.appendingPathComponent("answers/\(chat.id).json"))
        closeApproval(chat.requestId)
    }

    /// Starts the pretend request: her real Allow and Deny card appears for 20 seconds, and the keys answer it
    /// Opens the morning brief on demand, the same card as at 8:00 AM
    @objc func menuMorningBrief() { showBrief("morning", now: Date()) }

    /// The pin on the brief card: pins it above other windows, or lets it sit at the usual level again
    func toggleBriefOnTop() {
        briefOnTop.toggle()
        briefPanel.level = briefLevel(pinned: briefOnTop)
        currentBrief?.pinned = briefOnTop
        currentBrief?.needsDisplay = true
    }

    @objc func menuTestApproval() {
        mochiLog("test request started from the menu")
        let now = Date().timeIntervalSince1970 * 1000
        let id = "test-\(Int(now))"
        // askedAt is in the future, so the card lasts 20 seconds instead of 7
        testChat = Chat(id: "mochi-test", title: "Mochi test", status: .needsInput, log: [], updatedAt: now, link: nil,
                        waiting: "Test", isRecent: true, requestId: id, askedAt: now + 13_000,
                        detail: "$ echo hello (a test: nothing runs)", mode: "", canSwitchMode: true)
        look()
        DispatchQueue.main.asyncAfter(deadline: .now() + 21) { [weak self] in
            if self?.testChat?.requestId == id { self?.testChat = nil }
        }
    }

    /// The key or button you pressed on the pretend request: shows what you chose, approves nothing,
    /// and for Auto shows the sparkles for 10 seconds
    func finishTest(_ chat: Chat, _ decision: String) {
        mochiLog("test answered: \(decision)")
        let names = ["allow": "Allow", "deny": "Deny", "acceptEdits": "Accept edits", "auto": "Auto"]
        closeApproval(chat.requestId)
        if choiceCardShows(for: decision) {
            showCard(title: "Test: you chose \(names[decision] ?? decision)", body: "The keys work. Nothing was approved.",
                     color: Status.ready.color, link: nil)
        }
        if decision == "auto" {
            testChat = Chat(id: "mochi-test", title: "Mochi test", status: .idle, log: [], updatedAt: Date().timeIntervalSince1970 * 1000,
                            link: nil, waiting: "", isRecent: true, mode: "auto")
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.testChat = nil }
        } else {
            testChat = nil
        }
        look()
    }

    /// Every 20 to 40 minutes she thinks out loud, when nothing needs you and she is not quiet. Otherwise she
    /// tries again in two minutes.
    func maybeThink() {
        let now = Date()
        guard now >= nextThoughtAt, thoughtPanel == nil else { return }
        let quiet = quietAt(until: quietUntil, now: now.timeIntervalSince1970)
        guard approvals.isEmpty, view.status != .needsInput, !quiet, noticeAllowed(.thought, onlyApprovals: onlyApprovals) else {
            nextThoughtAt = now.addingTimeInterval(120)
            return
        }
        nextThoughtAt = now.addingTimeInterval(Double.random(in: 20...40) * 60)
        let ready = chats.filter { $0.status == .ready && $0.isOpen && $0.isRecent }.count
        guard let thought = pickThought(usage: usage, readyChats: ready, now: now,
                                        roll: Double.random(in: 0..<1), factIndex: Int.random(in: 0..<funFacts.count)) else { return }
        showThought(thought)
    }

    /// Her bubble: it fades in above her, stays about six seconds, and goes when you click it
    func showThought(_ thought: Thought) {
        guard cardMayShow(hidden: notificationsHidden) else { return }
        mochiLog("thought: \(thought.big) | \(thought.small)")
        let content = ThoughtView(thought: thought)
        content.onDismiss = { [weak self] in self?.hideThought() }
        let panel = floatingPanel(size: ThoughtView.size)
        panel.hasShadow = true
        panel.contentView = content
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.25; panel.animator().alphaValue = 1 }
        thoughtPanel = panel
        placeCards() // it takes its place in the stack, so it never covers a card
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak panel] in
            if let panel, self?.thoughtPanel === panel { self?.hideThought() }
        }
    }

    func hideThought() {
        guard let panel = thoughtPanel else { return }
        thoughtPanel = nil
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; panel.animator().alphaValue = 0 }) { [weak self] in
            panel.orderOut(nil)
            self?.placeCards()
        }
    }

    /// The scroll beside her: opens "This week", or closes it when it is open
    func toggleWeek() {
        if let weekPanel, weekPanel.isVisible {
            weekPanel.orderOut(nil)
            self.weekPanel = nil
            placeCards()
            return
        }
        let content = WeekView(log: dayLog, usage: usage, now: Date(), colorFor: { chatColor($0) })
        weekView = content
        content.onClose = { [weak self] in
            self?.weekPanel?.orderOut(nil)
            self?.weekPanel = nil
            self?.placeCards()
        }
        let panel = floatingPanel(size: WeekView.size)
        panel.contentView = makeGlass(size: WeekView.size, content: content, radius: 18)
        panel.orderFrontRegardless()
        weekPanel = panel
        placeCards() // the week panel takes its place in the stack, beside the cards
    }

    /// The chat list (when open) and the cards stack beside Mochi as one block, the list nearest her,
    /// then the newest card. Above her when there is room, otherwise below; the whole block stays on screen
    func placeCards() {
        let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let gap: CGFloat = 12 // room between cards, so their glass edges never touch
        var stack: [NSPanel] = cards
        if bubble.isVisible { stack.insert(bubble, at: 0) }
        if let thoughtPanel { stack.insert(thoughtPanel, at: 0) }
        if let weekPanel, weekPanel.isVisible { stack.insert(weekPanel, at: 0) }
        // The morning brief or wrap-up takes the place nearest her, so it never covers the cards
        let briefShown = briefPanel.isVisible
        if briefShown { stack.insert(briefPanel, at: 0) }
        // The usage box stays nearest her, so the brief does not take its place
        if bubble.isVisible, bubbleFrame.scroll.documentView === usagePanel {
            stack.removeAll { $0 === bubble }
            stack.insert(bubble, at: 0)
        }
        func stackHeight(_ panels: [NSPanel]) -> CGFloat {
            panels.map { $0.frame.height }.reduce(0, +) + CGFloat(max(panels.count - 1, 0)) * gap
        }
        // A stack taller than the screen cannot fit, and the brief would be pushed off it: the brief then sits under her alone
        let briefAlone = briefShown && stackHeight(stack) > screen.height - 8
        if briefAlone { stack.removeAll { $0 === briefPanel } }
        if briefAlone {
            briefPanel.setFrameOrigin(briefOrigin(under: window.frame, width: briefPanel.frame.width, height: briefPanel.frame.height, screen: screen))
        }
        guard !stack.isEmpty else { return }
        let heights = stack.map { $0.frame.height }
        let total = stackHeight(stack)

        // Above Mochi when there is room, otherwise below; the one with more room wins
        let roomAbove = screen.maxY - window.frame.maxY - 4
        let roomBelow = window.frame.minY - screen.minY - 4
        let goAbove = roomAbove >= total || roomAbove >= roomBelow

        var bottom = goAbove ? window.frame.maxY + 2 : window.frame.minY - 2 - total
        bottom = min(max(bottom, screen.minY + 4), screen.maxY - 4 - total)

        // Above Mochi the nearest item sits lowest; below her it sits highest
        var cursor = goAbove ? bottom : bottom + total
        for (panel, height) in zip(stack, heights) {
            let width = panel.frame.width
            let x = min(max(window.frame.midX - width / 2, screen.minX + 4), screen.maxX - width - 4)
            let y = goAbove ? cursor : cursor - height
            panel.setFrameOrigin(NSPoint(x: x, y: y))
            cursor = goAbove ? cursor + height + gap : cursor - height - gap
        }
    }

    /// Turns speech into text with the Mac's own recognition while it runs
final class Dictation {
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    var isRunning: Bool { engine.isRunning }

    /// Asks for permission the first time; `onText` gets the words so far, `onStop` runs when listening ends
    func start(onText: @escaping (String) -> Void, onStop: @escaping () -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            guard status == .authorized else { DispatchQueue.main.async { onStop() }; return }
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    guard granted, let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { onStop(); return }
                    self.begin(with: recognizer, onText: onText, onStop: onStop)
                }
            }
        }
    }

    private func begin(with recognizer: SFSpeechRecognizer, onText: @escaping (String) -> Void, onStop: @escaping () -> Void) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        self.request = request
        let input = engine.inputNode
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            onStop()
            return
        }
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                if let result { onText(result.bestTranscription.formattedString) }
                if error != nil || result?.isFinal == true {
                    self?.stop()
                    onStop()
                }
            }
        }
    }

    func stop() {
        guard engine.isRunning else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        request = nil
    }
}

/// The small text box for a quick note; it takes the keyboard, and Escape closes it
final class NotePanel: NSPanel {
    var onCancel: (() -> Void)?
    var onSubmit: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
    // Return sends the note, even when the text box is not the one taking keys
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { onSubmit?() } else { super.keyDown(with: event) }
    }
}

/// A notification in the corner of the screen and in Notification Center
    func notify(title: String, body: String, link: String?, silent: Bool = false) {
        guard macNotifications else { return }
        if notificationsUnavailable {
            let script = "display notification \(appleScriptString(body)) with title \(appleScriptString("Mochi · " + title))"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            try? process.run()
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = silent ? nil : .default // her own sound plays instead when a chat needs you
        if let link { content.userInfo = ["link": link] }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// Show the banner even though Mochi is the app in front
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list, .sound])
    }

    /// Clicking a Mochi notification opens that chat in Claude
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        openChat(response.notification.request.content.userInfo["link"] as? String)
        done()
    }

    /// A speech bubble above her for a few seconds
    func say(_ text: String, color: NSColor, link: String? = nil) {
        say([Line(text: text, link: link)], color: color)
    }

    /// A bubble with several lines, up for longer when there is more to read
    func say(_ lines: [Line], color: NSColor, seconds: Double = 6) {
        bubbleView.lines = lines
        bubbleView.accent = color
        showBubble()
        hideBubble?.invalidate()
        hideBubble = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.bubble.orderOut(nil)
            self?.placeCards()
        }
    }

    /// Click Mochi: every project and chat, what it is doing, and its latest news; click the list to close it
    func toggleNotifications() {
        guard cardMayShow(hidden: notificationsHidden) else { return }
        if bubble.isVisible { bubble.orderOut(nil); placeCards(); return }
        hideBubble?.invalidate()
        view.unread = 0

        fillChatList()
        showList()
        bubbleFrame.scroll.contentView.scroll(to: .zero) // the running chats are at the top
        bubbleFrame.scroll.reflectScrolledClipView(bubbleFrame.scroll.contentView)
    }

    /// Gives the chat list the current chats, and its heading and footer
    func fillChatList() {
        let open = chats.filter(\.isOpen).count
        let needing = chats.filter { $0.status == .needsInput }.count
        let approving = chats.filter(approvingOnItsOwn).count
        chatList.chats = chats
        chatList.host = host
        chatList.usage = host == .claude ? usage : nil
        chatList.cursor = host == .cursor ? (cursorUsage ?? CursorUsage.read()) : nil
        chatList.power = power
        chatList.wattHours = powerLog.day == dayKey(Date()) ? powerLog.wattHours : 0
        chatList.title = boardTitle(needing: needing)
        chatList.titleColor = view.status.color
        chatList.subtitle = chats.isEmpty ? "No chats yet" : boardSubtitle(approving: approving, open: open)
        chatList.footer = chats.contains(where: { $0.link != nil }) ? "Click a chat to open it" : nil
        chatList.runningSince = runningSince
        chatList.countdowns = countdowns
        let running = chats.filter { $0.isOpen && $0.status == .running }.map(\.title)
        let finished = chats.filter { $0.status == .ready }.max { $0.updatedAt < $1.updatedAt }
        chatList.activityLines = [
            (runningText(titles: running), ChatListView.runningInk),
            (finishedText(title: finished?.title, updated: finished?.updatedAt), Status.ready.color),
        ]
    }

    /// While the list is open it follows the chats, once a second: a chat starting, working or finishing shows at once.
    /// The bubble only resizes when the list's height changes, so the scroll position holds
    func refreshChatList() {
        guard bubble.isVisible, bubbleFrame.scroll.documentView === chatList else { return }
        fillChatList()
        if chatList.fittingHeight() != chatList.frame.height {
            showList()
        } else {
            chatList.needsDisplay = true
        }
    }

    func showBubble() {
        bubbleFrame.scroll.documentView = bubbleView
        let size = bubbleView.fittingSize(maxWidth: 460)
        // The lines take their full height; the bubble stops growing and scrolls past the cap
        bubble.setContentSize(NSSize(width: size.width + 8, height: min(size.height, bubbleMaxHeight) + 8))
        bubbleView.frame = NSRect(origin: .zero, size: size)
        bubbleFrame.accent = bubbleView.accent
        tintGlass(bubbleGlass, bubbleView.accent)
        bubbleView.scroll(.zero) // start at the top, the newest
        bubbleView.needsDisplay = true
        bubble.invalidateCursorRects(for: bubbleView)
        bubble.acceptsMouseMovedEvents = true // so a chat's line underlines under the pointer
        bubble.orderFrontRegardless()
        placeCards()
    }

    /// Shows her chat list in the bubble, sized to fit, scrolling past the cap
    /// Opens the skin editor for a chat, in the middle of the screen; every pick shows in the list at once
    func showSkinEditor(_ chat: Chat) {
        skinPanel?.orderOut(nil)
        let editor = SkinEditorView(chatID: chat.id, title: chat.title)
        editor.onChange = { [weak self] in self?.chatList.needsDisplay = true }
        editor.onClose = { [weak self] in
            self?.skinPanel?.orderOut(nil)
            self?.skinPanel = nil
        }
        let panel = floatingPanel(size: SkinEditorView.size)
        panel.contentView = makeGlass(size: SkinEditorView.size, content: editor, radius: 20)
        let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        panel.setFrameOrigin(NSPoint(x: screen.midX - SkinEditorView.size.width / 2, y: screen.midY - SkinEditorView.size.height / 2))
        panel.level = .statusBar
        panel.orderFrontRegardless()
        skinPanel = panel
        mochiLog("skin editor: opened for \(chat.title)")
    }

    /// Her face and two counts in the menu bar; it never gets covered by a window
    lazy var statusItem: NSStatusItem = {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        return item
    }()
    var menuBarCounts: StatusCounts?

    /// Redraws the menu bar picture, only when the counts change
    func refreshMenuBar() {
        let counts = statusCounts(chats)
        guard counts != menuBarCounts else { return }
        menuBarCounts = counts
        statusItem.button?.image = menuBarImage(counts)
        mochiLog("menu bar: \(counts.needs) need you, \(counts.working) working; visible \(statusItem.isVisible), button \(statusItem.button != nil), window \(statusItem.button?.window?.frame ?? .zero)")
        statusItem.button?.toolTip = "Mochi: \(counts.needs) need you, \(counts.working) working, \(counts.done) done"
    }

    /// The list under the menu bar item, built fresh each time it opens
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        menu.removeAllItems()
        let sections = menuBarSections(chats)
        if sections.isEmpty {
            menu.addItem(withTitle: "Nothing needs you", action: nil, keyEquivalent: "").isEnabled = false
        }
        for section in sections {
            let heading = menu.addItem(withTitle: section.title.uppercased(), action: nil, keyEquivalent: "")
            heading.isEnabled = false
            for chat in section.chats {
                let detail = chat.status == .needsInput ? clip(chat.waiting.isEmpty ? "Waiting for you" : chat.waiting, 32)
                    : chat.status == .running ? "working" : ago(chat.updatedAt)
                let item = menu.addItem(withTitle: "\(clip(chat.title, 28))  ·  \(detail)", action: #selector(menuBarOpenChat(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = chat.link
            }
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: "Open the chat box", action: #selector(menuBarOpenList), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show Mochi", action: #selector(menuBarShowMochi), keyEquivalent: "").target = self
    }

    @objc func menuBarOpenChat(_ item: NSMenuItem) { openChat(item.representedObject as? String) }
    @objc func menuBarOpenList() { showList() }
    @objc func menuBarShowMochi() {
        window.orderFrontRegardless()
        placeCards()
    }

    func showList() {
        presentInBubble(chatList, height: chatList.fittingHeight(), width: ChatListView.width, accent: view.status.color)
    }

    /// Shows her usage status box in the bubble
    func showUsagePanel(accent: NSColor) {
        presentInBubble(usagePanel, height: usagePanel.fittingHeight(), width: UsagePanelView.width, accent: accent)
    }

    /// Puts a view in the bubble at its size: the glass, its content and the scroll view all take the same size
    func presentInBubble(_ content: NSView, height: CGFloat, width: CGFloat, accent: NSColor) {
        content.frame = NSRect(x: 0, y: 0, width: width, height: height)
        bubbleFrame.scroll.documentView = content
        let size = NSSize(width: width + 8, height: min(height, bubbleMaxHeight) + 8)
        bubble.setContentSize(size)
        bubbleGlass.frame = NSRect(origin: .zero, size: size)
        bubbleFrame.frame = NSRect(origin: .zero, size: size)
        bubbleFrame.accent = accent
        tintGlass(bubbleGlass, accent)
        content.needsDisplay = true
        bubble.level = content === usagePanel ? .statusBar : .floating
        bubble.orderFrontRegardless()
        mochiLog("bubble: shown \(Int(width))x\(Int(height)) at \(bubble.frame), content \(content.frame), scroll \(bubbleFrame.scroll.documentView?.frame ?? .zero)")
        placeCards()
    }

    /// The chat list and the cards share one place beside Mochi, so they never cover each other
    func placeBubble() { placeCards() }

    // MARK: - Quick note and talk

    lazy var noteField: NSTextField = {
        let field = NSTextField(frame: NSRect(x: 12, y: 9, width: 256, height: 22))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = "Write a note to start a session"
        field.target = self
        field.action = #selector(sendNote)
        return field
    }()

    lazy var note: NotePanel = {
        let size = NSSize(width: 280, height: 40)
        let panel = NotePanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let box = NSView(frame: NSRect(origin: .zero, size: size))
        box.addSubview(noteField)
        panel.contentView = makeGlass(size: size, content: box, radius: 14)
        panel.onCancel = { [weak self] in self?.closeNote() }
        panel.onSubmit = { [weak self] in self?.sendNote() }
        return panel
    }()

    let dictation = Dictation()

    /// The pencil button: opens the note box, or closes it if it is open
    func toggleNote() {
        if note.isVisible { closeNote(); return }
        placeNote()
        NSApp.activate(ignoringOtherApps: true)
        note.makeKeyAndOrderFront(nil)
        note.makeFirstResponder(noteField)
        view.forceShow = true
        view.needsDisplay = true
    }

    /// Stops listening and hides the note box; whatever was written stays in it
    func closeNote() {
        dictation.stop()
        setRecording(false)
        note.orderOut(nil)
        view.forceShow = false
        view.needsDisplay = true
    }

    /// The microphone button: types what you say into the note box, until you press it again or send
    func toggleTalk() {
        if dictation.isRunning { dictation.stop(); setRecording(false); return }
        if !note.isVisible { toggleNote() }
        let before = noteField.stringValue
        setRecording(true)
        dictation.start(onText: { [weak self] words in
            guard let self else { return }
            self.noteField.stringValue = [before, words].filter { !$0.isEmpty }.joined(separator: " ")
        }, onStop: { [weak self] in self?.setRecording(false) })
        // The microphone press can take the keys away from the box; hand them back so Enter still sends
        NSApp.activate(ignoringOtherApps: true)
        note.makeKeyAndOrderFront(nil)
        note.makeFirstResponder(noteField)
    }

    func setRecording(_ on: Bool) {
        view.recording = on
        view.needsDisplay = true
    }

    /// Shows the brief under her, centred, kept on screen, until you close it with its cross
    func showBrief(_ kind: String, now: Date) {
        // The wrap-up is for the end of the day: before 6:00 PM it stays hidden, even when opened by hand
        if kind == "evening", !wrapUpDue(now: now) {
            mochiLog("brief: wrap-up held until 6:00 PM")
            return
        }
        refreshAutomationSources()
        presentUnderHer(briefContent(kind: kind, chats: chats, log: dayLog, now: now, offer: resetOffer, kiro: kiroBriefData(now: now),
                                     antigravity: antigravityBriefData(now: now), antigravityQuota: antigravityUsage ?? AntigravityUsage.read(),
                                     automations: visibleAutomations(now: now), hiddenCount: hiddenAutomations.count), live: kind)
        mochiLog("brief: \(kind) shown")
    }

    /// The agents running now, each with its task, how long it has run and when it last did something
    /// Re-reads schedules and cloud agents off the main thread; `force` skips the 30-second wait
    func refreshAutomationSources(force: Bool = false, _ done: (() -> Void)? = nil) {
        if automationsBusy { done?(); return }
        if !force, let at = automationsAt, Date().timeIntervalSince(at) < 30 { done?(); return }
        automationsBusy = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fresh = readAutomationSources()
            DispatchQueue.main.async {
                guard let self else { return }
                self.automationSources = fresh
                self.automationsAt = Date()
                self.automationsBusy = false
                done?()
            }
        }
    }
    func currentAutomations(now: Date = Date()) -> AutomationSnapshot {
        automationSnapshot(sources: automationSources, agents: allAgents, now: now)
    }
    /// What the brief shows: everything except what you hid
    func visibleAutomations(now: Date = Date()) -> AutomationSnapshot {
        withoutHidden(currentAutomations(now: now), hidden: Set(hiddenAutomations.map(\.key)).subtracting(automationUndoKeys))
    }
    /// A row's icon, link or button in the Agents and schedules box
    func handleAutomationAction(_ action: AutomationAction, key: String) {
        let snap = currentAutomations()
        let row = (snap.running + snap.upcoming + snap.recent + snap.today + snap.missed + snap.agentRuns).first { $0.key == key }
        switch action {
        case .open:
            openChat(row?.link)
        case .hide:
            guard let row, !hiddenAutomations.contains(where: { $0.key == key }) else { break }
            hiddenAutomations.append(HiddenAutomation(key: key, title: row.title, app: appKey(row.app), detail: row.detail))
            writeHiddenAutomations(hiddenAutomations)
            automationUndoKeys.insert(key)
            mochiLog("automations: hid \(key)")
            Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.automationUndoKeys.remove(key)
                self.syncAutomationActions()
            }
        case .undo, .unhide:
            hiddenAutomations.removeAll { $0.key == key }
            writeHiddenAutomations(hiddenAutomations)
            automationUndoKeys.remove(key)
            mochiLog("automations: showed \(key) again")
        case .unhideAll:
            hiddenAutomations = []
            writeHiddenAutomations(hiddenAutomations)
            agentsBox.showingHidden = false
        case .showHidden:
            agentsBox.showingHidden = true
            automationConfirmKey = nil
        case .closeHidden:
            agentsBox.showingHidden = false
        case .closeBox:
            automationConfirmKey = nil
            agentsBox.showingHidden = false
            bubble.orderOut(nil)
            placeCards()
            mochiLog("agents: closed")
            return
        case .confirmDelete:
            automationConfirmKey = key
        case .cancelDelete:
            automationConfirmKey = nil
        case .pause, .resume, .delete:
            guard let job = row?.kiroJob else { break }
            let command: KiroCronCommand = action == .pause ? .pause : action == .resume ? .resume : .remove
            let name = row?.title ?? "the job"
            automationConfirmKey = nil
            mochiLog("automations: kirocrew cron \(command.rawValue) \(job)")
            runKiroCron(command, job: job) { [weak self] ok in
                guard let self else { return }
                if !ok {
                    self.say("Kiro Crew couldn't \(command == .remove ? "delete" : command.rawValue) “\(name)”. Is Kiro Crew running?", color: Status.blocked.color)
                }
                self.refreshAutomationSources(force: true) { self.syncAutomationActions() }
            }
        }
        syncAutomationActions()
    }
    /// Pushes Undo, the delete question and the hidden list to the box and the brief, and redraws both
    func syncAutomationActions() {
        agentsBox.undoKeys = automationUndoKeys
        agentsBox.confirmKey = automationConfirmKey
        agentsBox.hiddenItems = hiddenAutomations
        currentBrief?.undoKeys = automationUndoKeys
        currentBrief?.confirmKey = automationConfirmKey
        refreshAgentsBox()
        refreshBrief()
    }
    @objc func menuAgents() { showAgents() }
    func showAgents() {
        if agentsBox.onRefresh == nil {
            agentsBox.onRefresh = { [weak self] in self?.refreshAutomationSources(force: true) { self?.refreshAgentsBox() } }
            agentsBox.onFilter = { [weak self] in self?.refreshAgentsBox() }
            agentsBox.onAction = { [weak self] action, key in self?.handleAutomationAction(action, key: key) }
        }
        agentsBox.showingHidden = false
        automationConfirmKey = nil
        agentsBox.confirmKey = nil
        agentsBox.undoKeys = automationUndoKeys
        agentsBox.hiddenItems = hiddenAutomations
        agentsBox.canRunKiroCrew = FileManager.default.isExecutableFile(atPath: kirocrewBinary.path)
        refreshAutomationSources { [weak self] in self?.refreshAgentsBox() }
        agentsBox.snapshot = currentAutomations()
        agentsBox.checkedAt = automationsAt
        agentsBox.runs = view.activeAgents
        agentsBox.now = Date()
        bubble.acceptsMouseMovedEvents = true // so a row underlines under the pointer
        presentInBubble(agentsBox, height: agentsBox.fittingHeight(), width: AgentsBoxView.width, accent: Status.running.color)
        mochiLog("agents: \(view.activeAgents.count) shown")
    }

    /// Keeps the Agents box in step with the runs while it is open
    func refreshAgentsBox() {
        guard bubble.isVisible, bubbleFrame.scroll.documentView === agentsBox else { return }
        refreshAutomationSources()
        agentsBox.snapshot = currentAutomations()
        agentsBox.hiddenItems = hiddenAutomations
        agentsBox.checkedAt = automationsAt
        agentsBox.runs = view.activeAgents
        agentsBox.now = Date()
        let height = agentsBox.fittingHeight()
        if abs(height - agentsBox.frame.height) > 0.5 {
            presentInBubble(agentsBox, height: height, width: AgentsBoxView.width, accent: Status.running.color)
        } else {
            agentsBox.needsDisplay = true
        }
    }

    /// Puts a card under her, centred and kept on screen, until its cross closes it
    func presentUnderHer(_ content: BriefContent, live kind: String? = nil) {
        let brief = BriefView(frame: NSRect(x: 0, y: 0, width: BriefView.width, height: 120))
        brief.content = content
        let height = brief.fittingHeight()
        brief.frame = NSRect(x: 0, y: 0, width: BriefView.width, height: height)
        brief.onClose = { [weak self] in self?.briefPanel.orderOut(nil); self?.briefLiveKind = nil; self?.briefSuppressed = true; self?.placeCards() }
        brief.pinned = briefOnTop
        brief.onPin = { [weak self] in self?.toggleBriefOnTop() }
        brief.onAction = { [weak self] action, key in
            guard let self else { return }
            if action == .showHidden {
                // Show from the brief opens Agents and schedules on the hidden list
                self.showAgents()
                self.agentsBox.showingHidden = true
                self.refreshAgentsBox()
                return
            }
            self.handleAutomationAction(action, key: key)
        }
        brief.canRunKiroCrew = FileManager.default.isExecutableFile(atPath: kirocrewBinary.path)
        brief.onAllChats = { [weak self] in
            guard let self else { return }
            self.view.unread = 0
            self.fillChatList()
            self.showList()
        }
        brief.onToggleQuota = { [weak self] in
            guard let self else { return }
            let cur = UserDefaults.standard.object(forKey: "mochi.briefQuotaExpanded") as? Bool ?? true
            UserDefaults.standard.set(!cur, forKey: "mochi.briefQuotaExpanded")
            self.refreshBrief()
        }
        brief.undoKeys = automationUndoKeys
        brief.confirmKey = automationConfirmKey
        briefPanel.contentView = makeGlass(size: NSSize(width: BriefView.width, height: height), content: brief, radius: 20)
        briefPanel.setContentSize(NSSize(width: BriefView.width, height: height))
        briefPanel.acceptsMouseMovedEvents = true
        currentBrief = brief
        briefLiveKind = kind
        briefPanel.level = briefLevel(pinned: briefOnTop)
        briefPanel.orderFrontRegardless()
        placeCards() // the brief joins the stack, so the cards move aside for it
    }

    /// While the morning brief or the wrap-up is open, its numbers and lists update every second
    /// Kiro's part of the briefs. The first call reads it at once; later ones use the last read and refresh it in the background
    func kiroBriefData(now: Date = Date()) -> KiroBrief {
        guard let cached = kiroBriefCache else {
            let fresh = readKiroBrief(now: now)
            kiroBriefCache = fresh
            kiroBriefAt = now
            return fresh
        }
        if now.timeIntervalSince(kiroBriefAt) >= 30, !kiroBriefBusy {
            kiroBriefBusy = true
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let fresh = readKiroBrief(now: now)
                DispatchQueue.main.async {
                    self?.kiroBriefCache = fresh
                    self?.kiroBriefAt = Date()
                    self?.kiroBriefBusy = false
                }
            }
        }
        return cached
    }
    func antigravityBriefData(now: Date = Date()) -> AntigravityBrief {
        if antigravityBriefCache == nil || now.timeIntervalSince(antigravityBriefAt) >= 30, !antigravityBriefBusy {
            antigravityBriefBusy = true
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let fresh = readAntigravityBrief(now: now)
                DispatchQueue.main.async {
                    self?.antigravityBriefCache = fresh
                    self?.antigravityBriefAt = Date()
                    self?.antigravityBriefBusy = false
                }
            }
        }
        return antigravityBriefCache ?? .empty
    }
    func refreshBrief() {
        guard let kind = briefLiveKind, briefPanel.isVisible, let brief = currentBrief else { return }
        refreshAutomationSources()
        brief.content = briefContent(kind: kind, chats: chats, log: dayLog, now: Date(), offer: resetOffer, kiro: kiroBriefData(),
                                     antigravity: antigravityBriefData(), antigravityQuota: antigravityUsage ?? AntigravityUsage.read(),
                                     automations: visibleAutomations(), hiddenCount: hiddenAutomations.count)
        let height = brief.fittingHeight()
        if height != briefPanel.frame.height {
            brief.frame = NSRect(x: 0, y: 0, width: BriefView.width, height: height)
            briefPanel.setContentSize(NSSize(width: BriefView.width, height: height))
            placeBrief()
        }
        brief.needsDisplay = true
    }

    /// The brief hides on its own until the pointer comes near Mochi or the brief; closing it with the cross ends this.
    /// Once the pointer leaves, the brief waits a few seconds before it hides, so there is time to reach it
    func refreshBriefVisibility() {
        // The usage box is what was asked for. The brief stays away until that box closes.
        if bubble.isVisible, bubbleFrame.scroll.documentView === usagePanel {
            if briefPanel.isVisible {
                briefPanel.orderOut(nil)
                placeCards()
            }
            return
        }
        let near = pointerNearBrief(pointer: NSEvent.mouseLocation, mochi: window.frame,
                                    brief: briefPanel.isVisible ? briefPanel.frame : .zero, margin: 120)
        // Nothing open: the pointer near her shows the brief for now, unless the cross closed it and the pointer has not left since
        if briefLiveKind == nil {
            if !near { briefSuppressed = false } else if !briefSuppressed {
                showBrief(briefHoverKind(now: Date()), now: Date())
                mochiLog("brief: shown from the pointer near Mochi")
            }
            return
        }
        if near {
            briefAwaySince = nil
            if !briefPanel.isVisible {
                mochiLog("brief: shown, pointer near Mochi")
                briefPanel.orderFrontRegardless()
                placeCards()
            }
        } else if briefPanel.isVisible {
            if briefAwaySince == nil { briefAwaySince = Date() }
            if briefHideDue(awaySince: briefAwaySince, now: Date()) {
                mochiLog("brief: hidden, pointer away")
                briefAwaySince = nil
                briefPanel.orderOut(nil)
                placeCards()
            }
        }
    }

    /// Keeps the week panel's chart in step with the day record while it is open
    func refreshWeek() {
        guard let weekView, let weekPanel, weekPanel.isVisible else { return }
        weekView.update(log: dayLog, usage: usage, now: Date())
    }

    /// Keeps the brief card centred under her, so it moves with her
    func placeBrief() {
        placeCards()
    }

    /// Sends the note as a new Claude Code session; Claude opens with it written in
    @objc func sendNote() {
        let text = noteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=#?")
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "claude://code/new?source=mochi&q=\(encoded)") else { return }
        closeNote()
        noteField.stringValue = ""
        NSWorkspace.shared.open(url)
    }

    /// Under the buttons, near the pencil, so the box opens where you pressed; above Mochi when there is no room below
    func placeNote() {
        let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let size = note.frame.size
        var x = window.frame.minX + 4
        var y = window.frame.minY - size.height - 4
        if y < screen.minY + 4 { y = window.frame.maxY + 4 }
        x = min(max(x, screen.minX + 4), screen.maxX - size.width - 4)
        note.setFrameOrigin(NSPoint(x: x, y: y))
    }

    func showMenu(_ event: NSEvent) {
        let menu = NSMenu()
        // The shortcuts in one submenu, so the top of the menu stays clean
        let shortcuts = NSMenu()
        for line in ["Quick note    F5", "Talk    F6", "Jump to the chat that needs you    ⌥J"] {
            shortcuts.addItem(withTitle: line, action: nil, keyEquivalent: "").isEnabled = false
        }
        let approvalLines = approvalShortcutLines(keyTarget(chats, showing: Set(approvals.keys), testID: testChat?.requestId).chat)
        if !approvalLines.isEmpty {
            shortcuts.addItem(.separator())
            for line in approvalLines { shortcuts.addItem(withTitle: line, action: nil, keyEquivalent: "").isEnabled = false }
        }
        shortcuts.addItem(.separator())
        shortcuts.addItem(withTitle: "Test the approval keys", action: #selector(menuTestApproval), keyEquivalent: "").target = self
        let shortcutsItem = menu.addItem(withTitle: "Shortcuts", action: nil, keyEquivalent: "")
        shortcutsItem.submenu = shortcuts
        menu.addItem(.separator())
        if host == .claude, let usage = Usage.read() {
            menu.addItem(withTitle: "Usage: 5-hour \(usage.fiveHour)% · week \(usage.week)% (\(ago(usage.at)))", action: nil, keyEquivalent: "").isEnabled = false
            if let back = usage.backText { menu.addItem(withTitle: "⏳ \(back)", action: nil, keyEquivalent: "").isEnabled = false }
            menu.addItem(.separator())
        }
        if host == .cursor, let cursor = cursorUsage ?? CursorUsage.read() {
            menu.addItem(withTitle: "Cursor: \(cursor.headline) · \(cursor.plan)", action: nil, keyEquivalent: "").isEnabled = false
            menu.addItem(.separator())
        }
        if let power {
            let today = powerLog.day == dayKey(Date()) ? powerLog.wattHours : 0
            menu.addItem(withTitle: "Power: \(power.headline) · \(power.detail) · today \(powerHoursText(today))", action: nil, keyEquivalent: "").isEnabled = false
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: "Morning brief", action: #selector(menuMorningBrief), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Agents and schedules", action: #selector(menuAgents), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Close all boxes", action: #selector(menuCloseAllBoxes), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Show notifications", action: #selector(menuNotifications), keyEquivalent: "").target = self
        let hideItem = menu.addItem(withTitle: "Hide notifications", action: #selector(menuToggleHideNotifications), keyEquivalent: "")
        hideItem.target = self
        hideItem.state = notificationsHidden ? .on : .off
        let onlyItem = menu.addItem(withTitle: "Only tell me when something needs my approval", action: #selector(menuToggleOnlyApprovals), keyEquivalent: "")
        onlyItem.target = self
        onlyItem.state = onlyApprovals ? .on : .off
        menu.addItem(withTitle: "Move to bottom-right corner", action: #selector(menuReset), keyEquivalent: "").target = self
        let skinItem = menu.addItem(withTitle: "Skin", action: nil, keyEquivalent: "")
        let skinMenu = NSMenu()
        for (i, skin) in skins.enumerated() {
            let item = skinMenu.addItem(withTitle: skin.name, action: #selector(menuPickSkin(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = i == skinIndex ? .on : .off
        }
        skinItem.submenu = skinMenu
        let sizeItem = menu.addItem(withTitle: "Size (\(Int((mochiScale * 100).rounded()))%)", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        let sliderHost = NSView(frame: NSRect(x: 0, y: 0, width: 170, height: 32))
        let slider = NSSlider(value: Double(mochiScale), minValue: 0.5, maxValue: 1.5, target: self, action: #selector(menuScaleSlider(_:)))
        slider.frame = NSRect(x: 16, y: 6, width: 138, height: 20)
        slider.isContinuous = true
        sliderHost.addSubview(slider)
        let sliderItem = NSMenuItem()
        sliderItem.view = sliderHost
        sizeMenu.addItem(sliderItem)
        sizeMenu.addItem(.separator())
        for pct in [50, 70, 85, 100, 125, 150] {
            let item = sizeMenu.addItem(withTitle: "\(pct)%", action: #selector(menuPickScale(_:)), keyEquivalent: "")
            item.target = self
            item.tag = pct
            item.state = abs(Int((mochiScale * 100).rounded()) - pct) <= 2 ? .on : .off
        }
        sizeItem.submenu = sizeMenu
        let toggle = menu.addItem(withTitle: "Also show Mac notifications (top-right corner)", action: #selector(menuToggleNotifications), keyEquivalent: "")
        toggle.target = self
        toggle.state = macNotifications ? .on : .off
        let approve = menu.addItem(withTitle: "Allow or deny from Mochi", action: #selector(menuToggleApprove), keyEquivalent: "")
        approve.target = self
        approve.state = approveHere ? .on : .off
        let soundItem = menu.addItem(withTitle: "Sound when a chat needs you", action: nil, keyEquivalent: "")
        let soundMenu = NSMenu()
        for name in Self.sounds + ["None"] {
            let item = soundMenu.addItem(withTitle: name, action: #selector(menuPickSound(_:)), keyEquivalent: "")
            item.target = self
            item.state = name == needsSound ? .on : .off
        }
        soundItem.submenu = soundMenu
        let now = Date().timeIntervalSince1970
        if quietAt(until: quietUntil, now: now) {
            let ends = quietEndsText(until: quietUntil)
            let title = ends.isEmpty ? "Sounds back on" : "Sounds back on (quiet until \(ends))"
            menu.addItem(withTitle: title, action: #selector(menuSetQuiet(_:)), keyEquivalent: "").target = self
        } else {
            let hour = menu.addItem(withTitle: "Quiet for 1 hour", action: #selector(menuSetQuiet(_:)), keyEquivalent: "")
            hour.target = self
            hour.tag = 1
            let forever = menu.addItem(withTitle: "Quiet until I turn sounds back on", action: #selector(menuSetQuiet(_:)), keyEquivalent: "")
            forever.target = self
            forever.tag = 2
        }
        let offerTitle = resetOffer == nil ? "Add a reset offer…" : "Change reset offer…"
        menu.addItem(withTitle: offerTitle, action: #selector(menuResetOffer), keyEquivalent: "").target = self
        if resetOffer != nil {
            menu.addItem(withTitle: "Remove reset offer", action: #selector(menuRemoveResetOffer), keyEquivalent: "").target = self
        }
        let login = menu.addItem(withTitle: "Open at login", action: #selector(menuToggleLogin), keyEquivalent: "")
        login.target = self
        login.state = opensAtLogin ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Mochi", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    @objc func menuToggleNotifications() { macNotifications.toggle() }

    /// Turns Allow and Deny on or off; with it off, the plugin never waits for her
    @objc func menuToggleApprove() { approveHere.toggle(); syncApprovals() }

    @objc func menuToggleLogin() { setOpensAtLogin(!opensAtLogin) }

    /// Only approvals pop up, or everything: finished work, usage warnings and her thoughts too
    @objc func menuToggleOnlyApprovals() {
        onlyApprovals.toggle()
        mochiLog("notices: only approvals \(onlyApprovals ? "on" : "off")")
    }

    /// Puts on the chosen skin at once and remembers it
    @objc func menuPickSkin(_ item: NSMenuItem) {
        skinIndex = item.tag
        skinPicked = true
        view.needsDisplay = true
    }

    /// Picks the "needs you" sound and plays it once so you hear it
    @objc func menuPickSound(_ item: NSMenuItem) {
        needsSound = item.title
        playNeedsSound()
    }

    /// Quiet for an hour (tag 1), quiet until you turn her back on (tag 2), or sounds back on (any other tag, when she is quiet).
    /// Quiet means no sounds, and no cards or Mac notifications for finished work
    @objc func menuSetQuiet(_ item: NSMenuItem) {
        if quietAt(until: quietUntil, now: Date().timeIntervalSince1970) {
            quietUntil = 0
            mochiLog("quiet: ended from the menu")
        } else if item.tag == 2 {
            quietUntil = quietForever
            mochiLog("quiet: until turned back on, from the menu")
        } else {
            quietUntil = Date().timeIntervalSince1970 + 3600
            mochiLog("quiet: for an hour, from the menu")
        }
    }

    /// Asks for a reset offer as "yyyy-mm-dd, count", the day to use it by and how many resets you have
    @objc func menuResetOffer() {
        let alert = NSAlert()
        alert.messageText = "Reset offer"
        alert.informativeText = "Type the last day to use it, as yyyy-mm-dd, then a comma and how many resets you have."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "2026-10-22, 1"
        if let resetOffer {
            let day = DateFormatter()
            day.dateFormat = "yyyy-MM-dd"
            field.stringValue = "\(day.string(from: resetOffer.useBy)), \(resetOffer.count)"
        }
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let offer = parseResetOffer(field.stringValue) else {
            mochiLog("reset offer: could not read \(field.stringValue)")
            showCard(title: "Reset offer not saved", body: "Type a date and a count, like 2026-10-22, 1", color: Status.blocked.color, link: nil)
            return
        }
        resetOffer = offer
        mochiLog("reset offer: \(offer.count) until \(offer.useBy)")
    }

    /// Takes the reset offer off the box
    @objc func menuRemoveResetOffer() {
        resetOffer = nil
        mochiLog("reset offer: removed")
    }

    @objc func menuNotifications() { if !bubble.isVisible { toggleNotifications() } }

    /// Closes every open box: the brief, the week panel, the chat list, her thoughts and the cards
    @objc func menuCloseAllBoxes() {
        briefPanel.orderOut(nil)
        briefLiveKind = nil
        weekPanel?.orderOut(nil)
        weekPanel = nil
        bubble.orderOut(nil)
        thoughtPanel?.orderOut(nil)
        for panel in cards { panel.orderOut(nil) }
        cards.removeAll()
        placeCards()
    }

    /// Hides every notification card, the chat list and her thoughts; hiding closes the ones on screen now
    @objc func menuToggleHideNotifications() {
        notificationsHidden.toggle()
        guard notificationsHidden else { return }
        for panel in cards { panel.orderOut(nil) }
        cards.removeAll()
        bubble.orderOut(nil)
        placeCards()
    }

    @objc func menuReset() {
        let screen = NSScreen.main?.visibleFrame ?? .zero
        window.setFrameOrigin(NSPoint(x: screen.maxX - 150, y: screen.minY + 40))
        UserDefaults.standard.removeObject(forKey: "origin")
        placeBubble()
    }

    func applyScale(_ raw: CGFloat) {
        let s = min(1.5, max(0.5, raw))
        mochiScale = s
        view.uiScale = s
        let mid = NSPoint(x: window.frame.midX, y: window.frame.midY)
        let newSize = NSSize(width: (baseWindowSize.width * s).rounded(), height: (baseWindowSize.height * s).rounded())
        let newOrigin = NSPoint(x: (mid.x - newSize.width / 2).rounded(), y: (mid.y - newSize.height / 2).rounded())
        window.setFrame(NSRect(origin: newOrigin, size: newSize), display: true)
        view.frame = NSRect(origin: .zero, size: newSize)
        view.needsDisplay = true
        UserDefaults.standard.set([newOrigin.x, newOrigin.y], forKey: "origin")
        if bubble.isVisible { placeBubble() }
        if !cards.isEmpty || briefPanel.isVisible { placeCards() }
        if note.isVisible { placeNote() }
    }

    @objc func menuPickScale(_ sender: NSMenuItem) {
        applyScale(CGFloat(sender.tag) / 100.0)
    }

    @objc func menuScaleSlider(_ sender: NSSlider) {
        applyScale(CGFloat(sender.doubleValue))
    }
}

/// Text quoted for AppleScript
func appleScriptString(_ text: String) -> String {
    "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

extension NSColor {
    convenience init(hex: Int) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

// `Mochi --refresh-usage` asks Claude for fresh usage, saves it, prints it, then quits
if CommandLine.arguments.contains("--refresh-usage") {
    let waiting = DispatchSemaphore(value: 0)
    var ok = false
    refreshUsageFromClaude { ok = $0; waiting.signal() }
    waiting.wait()
    print(ok ? "Refreshed" : "Could not refresh")
    if let usage = Usage.read() {
        print("Usage  " + usage.line)
        if let back = usage.backText { print("⏳ " + back) }
    }
    exit(0)
}

// `Mochi --usage` prints the plan usage she shows, then quits
if CommandLine.arguments.contains("--usage") {
    if let usage = Usage.read() {
        print("Usage  " + usage.line)
        if let back = usage.backText { print("⏳ " + back) }
    } else {
        print("No usage saved by the Claude app yet")
    }
    if let agy = fetchAntigravityUsage() ?? AntigravityUsage.read() {
        let reset = agy.allBuckets.compactMap(\.resetTime).min().flatMap { Usage.until($0) }.map { " (resets in \($0))" } ?? ""
        print("Antigravity  \(agy.usedPercent)% used\(reset)")
    }
    exit(0)
}

// `Mochi --chats` prints every chat she sees, then quits (for checking from a terminal)
if CommandLine.arguments.contains("--chats") {
    for chat in readChats().sorted(by: { $0.updatedAt > $1.updatedAt }) {
        let latest = chat.log.max(by: { ($0.at ?? 0) < ($1.at ?? 0) })
        print("\(chat.isRecent ? "●" : "○") \(clip(chat.title, 30).padding(toLength: 30, withPad: " ", startingAt: 0)) \(chat.status.label.padding(toLength: 10, withPad: " ", startingAt: 0)) \(ago(chat.updatedAt).padding(toLength: 4, withPad: " ", startingAt: 0)) \(latest.map { clip($0.summary, 50) } ?? "")")
    }
    exit(0)
}

// `Mochi --login-status` prints whether she opens at login, then quits (for checking from a terminal)
if CommandLine.arguments.contains("--login-status") {
    let names: [SMAppService.Status: String] = [
        .enabled: "on", .notRegistered: "off", .requiresApproval: "waiting for your approval", .notFound: "not found",
    ]
    print("Open at login: \(names[SMAppService.mainApp.status] ?? "unknown")")
    exit(0)
}

let app = NSApplication.shared
let delegate = Mochi()
app.delegate = delegate
app.setActivationPolicy(.accessory) // no Dock icon, no menu bar: just Mochi
app.run()
