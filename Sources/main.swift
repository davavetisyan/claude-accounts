// Claude Accounts — a menu-bar switcher that opens the Claude desktop app or
// Claude Code as a given account, each with its own isolated login.
//
// Isolation:
//   Desktop app : separate Electron data folder (--user-data-dir)
//   Claude Code : separate CLAUDE_CONFIG_DIR
// The "default" account uses the normal folders and is never modified.
// Connectors: claude.ai connectors live with each account on the server; local
// desktop extensions and Claude Code MCP servers/plugins/skills/settings are
// copied from the default setup when an account is added (and on "Sync").
// Login tokens are never copied.

import SwiftUI
import AppKit

// MARK: - Paths

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let appSupport = home.appendingPathComponent("Library/Application Support")
    // CA_TEST_MAIN / CA_TEST_ROOT: point at scratch folders (tests only).
    static let env = ProcessInfo.processInfo.environment
    static let defaultDesktop = env["CA_TEST_MAIN"].map { URL(fileURLWithPath: $0) }
        ?? appSupport.appendingPathComponent("Claude")
    static let defaultCLI = home.appendingPathComponent(".claude")
    static let defaultCLIJSON = home.appendingPathComponent(".claude.json")
    static let root = env["CA_TEST_ROOT"].map { URL(fileURLWithPath: $0) }
        ?? appSupport.appendingPathComponent("ClaudeAccounts")
    static let accountsFile = root.appendingPathComponent("accounts.json")
    static let claudeApp = "/Applications/Claude.app"
    static let claudeBinary = "/Applications/Claude.app/Contents/MacOS/Claude"

    static func desktopDir(_ a: Account) -> URL? {
        a.isDefault ? nil : root.appendingPathComponent("profiles/\(a.slug)/desktop")
    }
    static func cliDir(_ a: Account) -> URL? {
        a.isDefault ? nil : home.appendingPathComponent(".claude-\(a.slug)")
    }
}

// MARK: - Model

struct Account: Codable, Identifiable, Hashable {
    var id = UUID()
    var email: String
    var slug: String
    var isDefault = false
    var signedIn: Bool?          // optional so older accounts.json files still load
    var importedFor: String?     // account id whose sessions/settings were copied in

    static func slug(for email: String) -> String {
        let s = email.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return String(s).split(separator: "-").joined(separator: "-")
    }
}

@MainActor
final class Store: ObservableObject {
    static let shared = Store()

    @Published var accounts: [Account] = []
    @Published var running: Set<UUID> = []
    @Published var message: String?
    @Published var pendingSignIn: UUID?     // account the next claude:// link goes to
    private var pendingExpiry = Date.distantPast
    private var timer: Timer?
    private var signInTimer: Timer?
    private var signInTicks = 0

    private init() {
        load()
        refreshRunning()
        refreshEmails(force: true)
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshRunning()
                self?.expireSignInIfNeeded()
                self?.refreshEmails()
                self?.enforceOneWindowPerAccount()
                self?.importAfterLogin()
                self?.syncAccounts()
            }
        }
    }

    // MARK: Sign-in routing
    // Browser sign-in ends with a claude:// link. macOS hands it to the main Claude
    // instance, so the account's own instance never sees it. While a sign-in is
    // pending, this app is the claude:// handler and forwards the link to the
    // right instance's PID with the same Apple Event macOS would send.

    func armSignIn(_ acc: Account) {
        guard !acc.isDefault else { return }
        pendingSignIn = acc.id
        pendingExpiry = Date().addingTimeInterval(600)
        DeepLinks.setHandler(toUs: true)
        startSignInWatch()
        Log.write("arm sign-in for \(acc.slug); claude:// handler is us: \(DeepLinks.weAreHandler)")
        message = "Waiting for \(acc.email): click “Continue with Google” in its window and finish sign-in."
        // Ask for the "control Claude" permission now, not after the browser step.
        DispatchQueue.global().asyncAfter(deadline: .now() + 4) { [weak self] in
            Task { @MainActor in
                if let self, let pid = self.pid(for: acc) {
                    DispatchQueue.global().async { DeepLinks.requestPermission(pid: pid) }
                }
            }
        }
    }
    func cancelSignIn() {
        signInTimer?.invalidate(); signInTimer = nil
        pendingSignIn = nil
        DeepLinks.setHandler(toUs: false)
        message = nil
    }
    /// While a sign-in waits: every second take claude:// back (each Claude copy claims
    /// it at startup). Claude then uses its in-app Google sign-in sheet, which returns to
    /// that very copy; a browser link, if any, still comes here and is forwarded.
    /// Every 3 s check whether the account is signed in, and stop waiting if so.
    private func startSignInWatch() {
        signInTimer?.invalidate()
        signInTicks = 0
        signInTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.signInTick() }
        }
    }
    private func signInTick() {
        guard let id = pendingSignIn, let acc = accounts.first(where: { $0.id == id }) else {
            signInTimer?.invalidate(); signInTimer = nil; return
        }
        signInTicks += 1
        if !DeepLinks.weAreHandler {
            DeepLinks.setHandler(toUs: true)
            Log.write("took claude:// back from Claude (tick \(signInTicks))")
        }
        if signInTicks % 3 == 0, isSignedIn(acc) {
            let email = Self.desktopEmail(acc) ?? acc.email
            Log.write("\(acc.slug) is signed in")
            if let i = accounts.firstIndex(where: { $0.id == id }) { accounts[i].signedIn = true; save() }
            detectedEmails[id] = email
            cancelSignIn()
            message = "Signed in as \(email)."
            importAfterLogin()
        }
    }

    private func expireSignInIfNeeded() {
        if pendingSignIn != nil && Date() > pendingExpiry {
            cancelSignIn()
            message = "Sign-in wait timed out. Right-click the account → Sign in to try again."
        }
    }

    func handleIncoming(_ link: String) {
        let shown = URL(string: link).map { "\($0.scheme ?? "")://\($0.host ?? "")\($0.path)" } ?? "?"
        Log.write("received link \(shown) (query hidden); pending: \(pendingSignIn != nil)")
        let target = pendingSignIn.flatMap { id in accounts.first { $0.id == id } }
        cancelSignIn()

        if let acc = target {
            guard let pid = pid(for: acc) else {
                message = "\(acc.email)'s Claude window isn't open. Open it, then Sign in again."
                return
            }
            do {
                try DeepLinks.send(link, toPID: pid)
                Log.write("sent link to \(acc.slug) pid \(pid)")
                if let i = accounts.firstIndex(where: { $0.id == acc.id }) { accounts[i].signedIn = true; save() }
                DeepLinks.bringToFront(pid)
                message = "Sign-in sent to \(acc.email)."
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self.refreshEmails(force: true) }
            } catch {
                Log.write("send to pid \(pid) failed: \(error)")
                message = "Couldn't pass the link to Claude (\(error.localizedDescription)). "
                    + "Allow “Claude Accounts” to control Claude in System Settings → Privacy & Security → Automation, then Sign in again."
            }
        } else if let url = URL(string: link) {
            // Not ours: give it to the normal Claude app.
            if let def = accounts.first(where: { $0.isDefault }), let pid = pid(for: def),
               (try? DeepLinks.send(link, toPID: pid)) != nil {
                DeepLinks.bringToFront(pid)
            } else {
                NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: Paths.claudeApp),
                                        configuration: NSWorkspace.OpenConfiguration())
            }
        }
    }

    // MARK: Sessions
    // Code and Cowork sessions are stored locally per account id under the data folder
    // of the window that ran them. Sessions made while this account was signed in to
    // the main app stay there; this copies them into the account's own folder
    // (the main app's copy is kept), then reopens the window so it loads them.

    /// After a login in any open account window: as soon as the window is signed in to an
    /// account whose sessions/settings weren't copied yet, copy them and reopen the window.
    private var importing: Set<UUID> = []
    private var lastSync = Date.distantPast
    private var syncing = false
    /// Two-way sync for every account already filled from the main app: every minute,
    /// right after one of their windows closes (force), and before a window opens.
    func syncAccounts(force: Bool = false, only: Account? = nil) {
        guard !syncing, force || Date().timeIntervalSince(lastSync) > 60 else { return }
        let jobs: [(String, URL, String)] = accounts.compactMap { a in
            guard !a.isDefault, only == nil || only?.id == a.id,
                  let dir = Paths.desktopDir(a), let uuid = a.importedFor,
                  Self.accountUUID(desktopDir: dir) == uuid else { return nil }
            return (a.slug, dir, uuid)
        }
        guard !jobs.isEmpty else { return }
        syncing = true; lastSync = Date()
        AccountState.queue.async {
            var done: [String] = [], skipped: [String] = []
            for (slug, dir, uuid) in jobs {
                if AccountState.syncBoth(dir: dir, uuid: uuid, slug: slug) { done.append(slug) } else { skipped.append(slug) }
            }
            DispatchQueue.main.async {
                self.syncing = false
                if force || !skipped.isEmpty {
                    Log.write("sync both ways: \(done.joined(separator: ", "))"
                              + (skipped.isEmpty ? "" : "; skipped (main app is signed in to it): \(skipped.joined(separator: ", "))"))
                }
            }
        }
    }

    func importAfterLogin() {
        for acc in accounts where !acc.isDefault && running.contains(acc.id) && !importing.contains(acc.id)
                                   && !signingOut.contains(acc.id) {
            guard let dir = Paths.desktopDir(acc), let uuid = Self.accountUUID(desktopDir: dir),
                  acc.importedFor != uuid else { continue }
            importing.insert(acc.id)
            if pendingSignIn == acc.id { cancelSignIn() }
            Log.write("login detected in \(acc.slug) (\(uuid)); copying its data")
            importSessions(acc, auto: true)
        }
    }

    // MARK: One window per account
    // An account may be signed in to only one place. An account window that signs in to
    // an account already used by the main app or by another account window is signed
    // out again (only its own login cookies are removed) and reopened at the sign-in page.
    // If the main app signs in to an account that has its own window, we only warn:
    // the main app is never signed out by this app. Sync for that account pauses meanwhile.
    private var signingOut: Set<UUID> = []
    private var warnedMainFor: String?

    func enforceOneWindowPerAccount() {
        let mainUUID = AccountState.mainAccountUUID()
        for acc in accounts where !acc.isDefault && running.contains(acc.id) && !signingOut.contains(acc.id) {
            guard let dir = Paths.desktopDir(acc), let uuid = Self.accountUUID(desktopDir: dir) else { continue }
            if acc.importedFor != uuid {
                // Newly signed in here: is this account already in use somewhere else?
                var owner: String?
                if mainUUID == uuid {
                    owner = "the main Claude app"
                } else if let other = accounts.first(where: { o in
                    // Owner = another window whose own data folder is signed in to this account
                    // right now. importedFor alone can be stale (that window may have switched
                    // to a different account since), so it doesn't count.
                    o.id != acc.id && !o.isDefault &&
                    Paths.desktopDir(o).flatMap { Self.accountUUID(desktopDir: $0) } == uuid
                }) {
                    owner = "\(displayEmail(other))'s window"
                }
                if let owner { signOutDuplicate(acc, uuid: uuid, owner: owner) }
            } else if mainUUID == uuid, warnedMainFor != uuid {
                warnedMainFor = uuid
                Log.write("main app signed in to \(acc.slug)'s account; warned, sync paused")
                alert("\(displayEmail(acc)) is already open in its own window",
                      "The main Claude app is now signed in to the same account. Sign the main app in to a different account, or quit \(displayEmail(acc))'s window. Syncing for this account is paused until then.")
            }
        }
        if let w = warnedMainFor, mainUUID != w { warnedMainFor = nil }
    }

    private func signOutDuplicate(_ acc: Account, uuid: String, owner: String) {
        guard let dir = Paths.desktopDir(acc) else { return }
        signingOut.insert(acc.id)
        Log.write("\(acc.slug) signed in to an account already used by \(owner); signing that window out")
        let pid = pid(for: acc)
        DispatchQueue.global().async {
            if let pid, let app = NSRunningApplication(processIdentifier: pid) {
                app.terminate()
                for _ in 0..<40 where !app.isTerminated { Thread.sleep(forTimeInterval: 0.5) }
            }
            let fm = FileManager.default
            for name in ["Cookies", "Cookies-journal"] { try? fm.removeItem(at: dir.appendingPathComponent(name)) }
            let cfg = dir.appendingPathComponent("config.json")
            if let d = try? Data(contentsOf: cfg),
               var o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                o.removeValue(forKey: "lastKnownAccountUuid")
                if let out = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted]) {
                    try? out.write(to: cfg, options: .atomic)
                }
            }
            DispatchQueue.main.async {
                if let i = self.accounts.firstIndex(where: { $0.id == acc.id }) {
                    self.accounts[i].signedIn = false; self.save()
                }
                self.detectedEmails[acc.id] = nil
                self.signingOut.remove(acc.id)
                Shell.run("/usr/bin/open", ["-n", "-a", Paths.claudeApp, "--args", "--user-data-dir=\(dir.path)"])
                if let a = self.accounts.first(where: { $0.id == acc.id }) { self.armSignIn(a) }
                self.alert("That account is already open in \(owner)",
                           "Each account can be open in only one place. \(acc.email)'s window was signed out. Sign it in with a different account.")
            }
        }
    }

    private func alert(_ title: String, _ text: String) {
        message = title
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert(); a.messageText = title; a.informativeText = text; a.alertStyle = .warning
            a.runModal()
        }
    }

    func markImported(_ acc: Account, _ uuid: String) {
        importing.remove(acc.id)
        guard let i = accounts.firstIndex(where: { $0.id == acc.id }) else { return }
        accounts[i].importedFor = uuid; accounts[i].signedIn = true; save()
    }

    /// Signed in = we saw it before, its email is readable, or Claude recorded an account id.
    func isSignedIn(_ acc: Account) -> Bool {
        if acc.isDefault || acc.signedIn == true || detectedEmails[acc.id] != nil { return true }
        guard let dir = Paths.desktopDir(acc) else { return true }
        return Self.accountUUID(desktopDir: dir) != nil || Self.desktopEmail(acc) != nil
    }

    static func accountUUID(desktopDir: URL) -> String? {
        guard let d = try? Data(contentsOf: desktopDir.appendingPathComponent("config.json")),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return o["lastKnownAccountUuid"] as? String
    }

    func importSessions(_ acc: Account, auto: Bool) {
        guard let dir = Paths.desktopDir(acc) else { return }
        let fm = FileManager.default
        // Wait a little after a fresh sign-in so the window has written its account id.
        let delay: Double = auto ? 5 : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard let uuid = Self.accountUUID(desktopDir: dir), !uuid.isEmpty else {
                if !auto { self.message = "Sign in to \(acc.email) first." }
                return
            }
            let pid = self.pid(for: acc)
            self.message = "Bringing over \(acc.email)'s sessions and settings…"
            AccountState.queue.async {
                if let pid, let app = NSRunningApplication(processIdentifier: pid) {
                    app.terminate()
                    for _ in 0..<40 where !app.isTerminated { Thread.sleep(forTimeInterval: 0.5) }
                }
                let backup = Paths.root.appendingPathComponent(
                    "backups/\(acc.slug)-\(Int(Date().timeIntervalSince1970))")
                let done = AccountState.importAll(into: dir, uuid: uuid, backup: backup)
                _ = fm
                Log.write("import \(acc.slug) (\(uuid)): \(done.joined(separator: ", ")); backup at \(backup.path)")
                DispatchQueue.main.async { self.markImported(acc, uuid) }
                DispatchQueue.main.async {
                    Shell.run("/usr/bin/open", ["-n", "-a", Paths.claudeApp, "--args", "--user-data-dir=\(dir.path)"])
                    self.message = "\(acc.email)'s sessions are in its window now."
                }
            }
        }
    }

    /// PID of the main Claude process for this account, if running.
    func pid(for acc: Account) -> pid_t? {
        let out = Shell.output("/bin/ps", ["-axww", "-o", "pid=,command="])
        for line in out.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard let sp = t.firstIndex(of: " "), let pid = pid_t(t[..<sp]) else { continue }
            let cmd = t[t.index(after: sp)...].trimmingCharacters(in: .whitespaces)
            guard cmd.hasPrefix(Paths.claudeBinary) else { continue }
            if let dir = Paths.desktopDir(acc) {
                if cmd.contains("--user-data-dir=\(dir.path)") { return pid }
            } else if !cmd.contains("--user-data-dir=") {
                return pid
            }
        }
        return nil
    }

    // Persistence
    func load() {
        if let data = try? Data(contentsOf: Paths.accountsFile),
           let list = try? JSONDecoder().decode([Account].self, from: data) {
            accounts = list
        } else {
            accounts = [Account(email: "Current account", slug: "default", isDefault: true)]
        }
        // The desktop app's own sign-in decides the shown email (see desktopEmail);
        // undo the earlier Claude Code-based label, which can be a different account.
        if let i = accounts.firstIndex(where: { $0.isDefault }),
           accounts[i].email == Self.signedInEmail(cliJSON: Paths.defaultCLIJSON) {
            accounts[i].email = "Current account"
        }
        save()
    }
    /// Email signed in to an account's desktop window, read from the claude.ai
    /// account cache in that window's IndexedDB (latest entry wins).
    static func desktopEmail(_ acc: Account) -> String? {
        let base = (Paths.desktopDir(acc) ?? Paths.defaultDesktop)
            .appendingPathComponent("IndexedDB/https_claude.ai_0.indexeddb.leveldb")
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: base.path) else { return nil }
        let files = names.filter { $0.hasSuffix(".log") || $0.hasSuffix(".ldb") }
            .map { base.appendingPathComponent($0) }
            .sorted {
                let a = (try? fm.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date) ?? .distantPast
                let b = (try? fm.attributesOfItem(atPath: $1.path)[.modificationDate] as? Date) ?? .distantPast
                return a > b
            }
        let re = try! NSRegularExpression(
            pattern: "email_addr[^A-Za-z0-9]{0,12}?(?:ess)?[^A-Za-z0-9]{0,12}?([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,})")
        for f in files {
            guard let data = try? Data(contentsOf: f) else { continue }
            let s = String(decoding: data.map { (0x20...0x7e).contains($0) ? $0 : 0x2e }, as: UTF8.self)
            let ms = re.matches(in: s, range: NSRange(s.startIndex..., in: s))
            if let m = ms.last, let r = Range(m.range(at: 1), in: s) { return String(s[r]) }
        }
        return nil
    }
    @Published var detectedEmails: [UUID: String] = [:]
    private var lastEmailScan = Date.distantPast
    func refreshEmails(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastEmailScan) > 15 else { return }
        lastEmailScan = Date()
        var map: [UUID: String] = [:]
        for a in accounts { if let e = Self.desktopEmail(a) { map[a.id] = e } }
        if map != detectedEmails { detectedEmails = map }
    }
    /// A name without "@" that isn't the default label is a nickname set with Rename…
    /// (e.g. "Work"): it is shown instead of the email, so screenshots and videos stay private.
    func nickname(_ a: Account) -> String? {
        let n = a.email.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !n.contains("@"), !(a.isDefault && n == "Current account") else { return nil }
        return n
    }
    func displayEmail(_ a: Account) -> String {
        if let n = nickname(a) { return n }
        guard var d = detectedEmails[a.id] else { return a.email }
        // Bytes before the email in Claude's storage can look like ".", "..O." etc.
        while let c = d.first, !c.isLetter && !c.isNumber { d.removeFirst() }
        if a.email.contains("@"), d.lowercased().hasSuffix(a.email.lowercased()) { return a.email }
        return d
    }

    static func signedInEmail(cliJSON: URL) -> String? {
        guard let d = try? Data(contentsOf: cliJSON),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let acct = o["oauthAccount"] as? [String: Any],
              let email = acct["emailAddress"] as? String, !email.isEmpty else { return nil }
        return email
    }
    func save() {
        try? FileManager.default.createDirectory(at: Paths.root, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(accounts).write(to: Paths.accountsFile, options: .atomic)
    }

    // Accounts
    func add(email raw: String) {
        let email = raw.trimmingCharacters(in: .whitespaces)
        guard !email.isEmpty else { return }
        let slug = Account.slug(for: email)
        guard !slug.isEmpty, slug != "default" else { message = "Invalid name"; return }
        guard !accounts.contains(where: { $0.slug == slug }) else { message = "Already added"; return }
        let acc = Account(email: email, slug: slug)
        accounts.append(acc); save()
        Provisioner.provision(acc, overwrite: false)
        message = "Added \(email). Click it, then sign in once."
    }
    func rename(_ acc: Account, to email: String) {
        guard let i = accounts.firstIndex(of: acc), !email.isEmpty else { return }
        accounts[i].email = email; save()   // slug (folders) stays the same
    }
    func remove(_ acc: Account) {
        guard !acc.isDefault else { return }
        accounts.removeAll { $0.id == acc.id }; save()
        message = "Removed from list. Its data folders were kept."
    }
    func sync(_ acc: Account) {
        guard !acc.isDefault else { return }
        Provisioner.provision(acc, overwrite: true)
        message = "Copied connectors/extensions/settings to \(acc.email). Restart that window to apply."
    }

    // Launching
    private var launching: Set<UUID> = []
    func openDesktop(_ acc: Account) {
        if let pid = pid(for: acc) {
            // Already open: bring that window forward instead of starting another copy.
            DeepLinks.bringToFront(pid)
            Log.write("open \(acc.slug): already running as pid \(pid), activated")
        } else if let dir = Paths.desktopDir(acc) {
            // A launch for this account is already queued: don't start a second copy.
            guard !launching.contains(acc.id) else { return }
            launching.insert(acc.id)
            Provisioner.provision(acc, overwrite: false)
            // Window is closed: if it's signed in to an account whose data wasn't copied yet, copy now;
            // otherwise sync with the main app. Runs on the sync queue, after any sync already running.
            let uuid = Self.accountUUID(desktopDir: dir)
            let importFor = uuid.flatMap { $0 != acc.importedFor ? $0 : nil }
            let syncFor = acc.importedFor
            if importFor != nil { importing.insert(acc.id) }
            AccountState.queue.async {
                if let uuid = importFor {
                    let backup = Paths.root.appendingPathComponent(
                        "backups/\(acc.slug)-\(Int(Date().timeIntervalSince1970))")
                    let done = AccountState.importAll(into: dir, uuid: uuid, backup: backup)
                    Log.write("open \(acc.slug): copied state for \(uuid) before launch: \(done.count) items")
                    DispatchQueue.main.async { self.markImported(acc, uuid) }
                } else if let uuid = syncFor, AccountState.syncBoth(dir: dir, uuid: uuid, slug: acc.slug) {
                    Log.write("open \(acc.slug): synced with main app before launch")
                }
                DispatchQueue.main.async {
                    Shell.run("/usr/bin/open", ["-n", "-a", Paths.claudeApp, "--args", "--user-data-dir=\(dir.path)"])
                    Log.write("open \(acc.slug): launched new copy")
                    self.launching.remove(acc.id)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.refreshRunning() }
                }
            }
        } else {
            Shell.run("/usr/bin/open", ["-a", Paths.claudeApp])
        }
        if !acc.isDefault && !isSignedIn(acc) { armSignIn(acc) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.refreshRunning() }
    }
    func openTerminal(_ acc: Account) {
        var script = "#!/bin/zsh -l\n"
        if let dir = Paths.cliDir(acc) {
            Provisioner.provision(acc, overwrite: false)
            script += "export CLAUDE_CONFIG_DIR=\"\(dir.path)\"\n"
        }
        script += "printf '\\e]0;Claude — \(acc.email.replacingOccurrences(of: "'", with: ""))\\a'\n"
        script += "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH\"\n"
        script += "cd \"$HOME\"\nclaude\nexec zsh -l\n"
        let file = Paths.root.appendingPathComponent("launch-\(acc.slug).command")
        try? FileManager.default.createDirectory(at: Paths.root, withIntermediateDirectories: true)
        try? script.write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        Shell.run("/usr/bin/open", ["-a", "Terminal", file.path])
    }
    func reveal(_ acc: Account) {
        let urls = [Paths.desktopDir(acc) ?? Paths.defaultDesktop, Paths.cliDir(acc) ?? Paths.defaultCLI]
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    // Which desktop instances are running
    func refreshRunning() {
        let out = Shell.output("/bin/ps", ["-axww", "-o", "command="])
        let mains = out.split(separator: "\n").map(String.init).filter { $0.hasPrefix(Paths.claudeBinary) }
        var set = Set<UUID>()
        for a in accounts {
            if let dir = Paths.desktopDir(a) {
                if mains.contains(where: { $0.contains("--user-data-dir=\(dir.path)") }) { set.insert(a.id) }
            } else if mains.contains(where: { !$0.contains("--user-data-dir=") }) {
                set.insert(a.id)
            }
        }
        if set != running {
            let closed = running.subtracting(set)
            running = set
            for id in closed { if let a = accounts.first(where: { $0.id == id }) { syncAccounts(force: true, only: a) } }
        }
    }
}

// MARK: - Copy connectors / extensions / settings (never credentials)

enum Provisioner {
    static let fm = FileManager.default

    static func provision(_ acc: Account, overwrite: Bool) {
        if let d = Paths.desktopDir(acc) { provisionDesktop(d, overwrite: overwrite) }
        if let c = Paths.cliDir(acc) { provisionCLI(c, overwrite: overwrite) }
    }

    static func provisionDesktop(_ dir: URL, overwrite: Bool) {
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // Local MCP servers + installed desktop extensions.
        for name in ["claude_desktop_config.json", "Claude Extensions", "Claude Extensions Settings"] {
            copy(Paths.defaultDesktop.appendingPathComponent(name), dir.appendingPathComponent(name), overwrite)
        }
    }

    static func provisionCLI(_ dir: URL, overwrite: Bool) {
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // Settings, instructions, commands, agents, skills, plugins, hooks. Not .credentials.json.
        for name in ["settings.json", "settings.local.json", "CLAUDE.md", "commands", "agents",
                     "skills", "plugins", "hooks", "keybindings.json", "statusline.sh"] {
            copy(Paths.defaultCLI.appendingPathComponent(name), dir.appendingPathComponent(name), overwrite)
        }
        // User-scope MCP servers live in ~/.claude.json; with CLAUDE_CONFIG_DIR that file
        // is <dir>/.claude.json. Merge ONLY mcpServers, keeping the target's own login.
        let target = dir.appendingPathComponent(".claude.json")
        guard let srcData = try? Data(contentsOf: Paths.defaultCLIJSON),
              let src = try? JSONSerialization.jsonObject(with: srcData) as? [String: Any],
              let servers = src["mcpServers"] as? [String: Any] else { return }
        var dst: [String: Any] = [:]
        if let d = try? Data(contentsOf: target),
           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { dst = obj }
        var merged = (dst["mcpServers"] as? [String: Any]) ?? [:]
        for (k, v) in servers where overwrite || merged[k] == nil { merged[k] = v }
        dst["mcpServers"] = merged
        if dst["hasCompletedOnboarding"] == nil { dst["hasCompletedOnboarding"] = true }
        if let out = try? JSONSerialization.data(withJSONObject: dst, options: [.prettyPrinted]) {
            try? out.write(to: target, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
    }

    static func copy(_ src: URL, _ dst: URL, _ overwrite: Bool) {
        guard fm.fileExists(atPath: src.path) else { return }
        if fm.fileExists(atPath: dst.path) {
            guard overwrite else { return }
            try? fm.removeItem(at: dst)
        }
        try? fm.copyItem(at: src, to: dst)
    }
}

// MARK: - claude:// link routing

enum DeepLinks {
    static let scheme = "claude" as CFString
    static let claudeBundleID = "com.anthropic.claudefordesktop" as CFString
    static var ourBundleID: CFString { (Bundle.main.bundleIdentifier ?? "local.claude-accounts") as CFString }

    /// Make this app (true) or the Claude app (false) the default claude:// handler.
    static func setHandler(toUs: Bool) {
        LSSetDefaultHandlerForURLScheme(scheme, toUs ? ourBundleID : claudeBundleID)
    }
    static var weAreHandler: Bool {
        guard let h = LSCopyDefaultHandlerForURLScheme(scheme)?.takeRetainedValue() as String? else { return false }
        return h.lowercased() == (ourBundleID as String).lowercased()
    }

    /// Deliver a URL to one specific Claude process, exactly like macOS's "open URL" event.
    static func send(_ link: String, toPID pid: pid_t) throws {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        let ev = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass),
                                        eventID: AEEventID(kAEGetURL),
                                        targetDescriptor: target,
                                        returnID: AEReturnID(kAutoGenerateReturnID),
                                        transactionID: AETransactionID(kAnyTransactionID))
        ev.setParam(NSAppleEventDescriptor(string: link), forKeyword: AEKeyword(keyDirectObject))
        _ = try ev.sendEvent(options: [.noReply], timeout: 10)
    }

    /// Bring one specific Claude copy to the front, with a window showing.
    /// Clicks in the notch panel don't make this app active, and macOS only lets the
    /// active app hand focus to another, so: activate ourselves, yield to the target,
    /// activate it, and send it "reopen" (what a Dock click sends) so a closed window
    /// comes back.
    @MainActor static func bringToFront(_ pid: pid_t) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        app.unhide()
        NSApp.activate()
        NSApp.yieldActivation(to: app)
        _ = app.activate(from: NSRunningApplication.current, options: [.activateAllWindows])
        sendReopen(pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                // macOS refused the hand-over (no recent click on this app): ask System Events,
                // which can bring a specific process forward. Asks for permission once.
                // Runs in the background: the first time, macOS waits for the permission answer.
                DispatchQueue.global(qos: .userInitiated).async {
                    let out = Shell.outputAndStatus("/usr/bin/osascript", ["-e",
                        "tell application \"System Events\" to set frontmost of (first process whose unix id is \(pid)) to true"])
                    Log.write("bring to front: pid \(pid) via System Events"
                              + (out.status == 0 ? "" : " failed: \(out.text.trimmingCharacters(in: .whitespacesAndNewlines))"))
                }
            }
        }
    }

    static func sendReopen(_ pid: pid_t) {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        let ev = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                        eventID: AEEventID(kAEReopenApplication),
                                        targetDescriptor: target,
                                        returnID: AEReturnID(kAutoGenerateReturnID),
                                        transactionID: AETransactionID(kAnyTransactionID))
        _ = try? ev.sendEvent(options: [.noReply], timeout: 5)
    }

    /// Shows the macOS "Claude Accounts wants to control Claude" prompt if not yet answered.
    static func requestPermission(pid: pid_t) {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        _ = AEDeterminePermissionToAutomateTarget(target.aeDesc, AEEventClass(kInternetEventClass),
                                                  AEEventID(kAEGetURL), true)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ n: Notification) {
        // Take claude:// links ourselves (before SwiftUI's own URL handling).
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
    }
    func applicationDidFinishLaunching(_ n: Notification) {
        Task { @MainActor in NotchController.shared.setEnabled(NotchController.enabled) }
        // Test hook: post "local.claude-accounts.open" with an account slug to click it.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("local.claude-accounts.open"),
                                                            object: nil, queue: .main) { n in
            guard let slug = n.object as? String else { return }
            Task { @MainActor in
                if let a = Store.shared.accounts.first(where: { $0.slug == slug }) { Store.shared.openDesktop(a) }
            }
        }
        // Leftover from a crash during a sign-in wait: hand links back to Claude.
        if DeepLinks.weAreHandler { DeepLinks.setHandler(toUs: false) }
    }
    func applicationWillTerminate(_ n: Notification) {
        if DeepLinks.weAreHandler { DeepLinks.setHandler(toUs: false) }
    }
    @objc func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let link = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue else { return }
        Task { @MainActor in Store.shared.handleIncoming(link) }
    }
}

// MARK: - Account state copied from the main app (never login data)

/// Everything the main Claude app keeps locally for one account, so the account's own
/// window behaves as it did in the main app. Login data (cookies, website storage,
/// tokens, device ids) and caches are never copied: the window signs in by itself.
enum AccountState {
    static let fm = FileManager.default
    /// Every import and sync runs here, one at a time, so two of them never touch the
    /// same folders, sync-state file or trash at once.
    static let queue = DispatchQueue(label: "local.claude-accounts.sync", qos: .utility)
    static var main: URL { Paths.defaultDesktop }

    @discardableResult
    static func importAll(into dir: URL, uuid: String, backup: URL) -> [String] {
        var done: [String] = []
        let short = String(uuid.prefix(8))

        // Per-account folders, and shared folders: merged, a newer file in the window wins.
        let folders = ["claude-code-sessions/\(uuid)", "local-agent-mode-sessions/\(uuid)",
                       "plugin-list/\(uuid)", "spaces-present/\(short)",
                       "local-agent-mode-sessions/skills-plugin", "side-session-notes", "git-shadow",
                       "Claude Extensions", "Claude Extensions Settings", "terminal-shell-integration"]
        for rel in folders where sync(rel, into: dir, backup: backup) { done.append(rel) }

        // Which extensions are installed / blocked: the main app's list wins.
        for rel in ["extensions-installations.json", "extensions-blocklist.json"] {
            let s = main.appendingPathComponent(rel), d = dir.appendingPathComponent(rel)
            guard fm.fileExists(atPath: s.path) else { continue }
            save(backup: backup, rel, from: dir)
            try? fm.removeItem(at: d); try? fm.copyItem(at: s, to: d); done.append(rel)
        }

        // JSON files: merge only this account's part (or keys the window lacks).
        merge("mcp-user-tool-toggles.json", dir, backup) { d, s in
            if let v = s["v"] { d["v"] = v }
            var owners = d["owners"] as? [String: Any] ?? [:]
            if let mine = (s["owners"] as? [String: Any])?[uuid] { owners[uuid] = mine }
            d["owners"] = owners
        } .map { done.append($0) }
        merge("ccd-session-presets.json", dir, backup) { d, s in
            var by = d["byAccount"] as? [String: Any] ?? [:]
            if let mine = (s["byAccount"] as? [String: Any])?[uuid] { by[uuid] = mine }
            d["byAccount"] = by
        } .map { done.append($0) }
        merge("git-worktrees.json", dir, backup) { d, s in
            var w = d["worktrees"] as? [String: Any] ?? [:]
            for (k, v) in s["worktrees"] as? [String: Any] ?? [:] where w[k] == nil { w[k] = v }
            d["worktrees"] = w
            for k in s.keys where d[k] == nil { d[k] = s[k] }
        } .map { done.append($0) }
        merge("config.json", dir, backup) { d, s in
            for (k, v) in s where d[k] == nil && k != "lastKnownAccountUuid" { d[k] = v }
        } .map { done.append($0) }
        merge("claude_desktop_config.json", dir, backup) { d, s in
            var prefs = d["preferences"] as? [String: Any] ?? [:]
            for (k, v) in s["preferences"] as? [String: Any] ?? [:] { prefs[k] = v }
            d["preferences"] = prefs
            var servers = d["mcpServers"] as? [String: Any] ?? [:]
            for (k, v) in s["mcpServers"] as? [String: Any] ?? [:] where servers[k] == nil { servers[k] = v }
            if !servers.isEmpty { d["mcpServers"] = servers }
            for (k, v) in s where d[k] == nil { d[k] = v }
        } .map { done.append($0) }

        // Cowork VM and its tools: APFS clone (no extra disk space) if the window has none.
        for rel in ["vm_bundles", "claude-code-vm"] {
            let s = main.appendingPathComponent(rel), d = dir.appendingPathComponent(rel)
            guard fm.fileExists(atPath: s.path), !fm.fileExists(atPath: d.path) else { continue }
            _ = Shell.output("/bin/cp", ["-c", "-R", s.path, d.path])
            if fm.fileExists(atPath: d.path) { done.append(rel + " (clone)") }
        }
        return done
    }

    /// Keep one account identical in its own window and in the main app.
    /// New and changed files are copied both ways (newest wins). A file that was in both
    /// places at the last sync and is now gone from one side was deleted there, so it is
    /// removed from the other side too, unless that copy changed since the last sync.
    /// Removed files go to ClaudeAccounts/trash, never deleted outright.
    /// Skipped while the main app is signed in to that same account.
    static func syncBoth(dir: URL, uuid: String, slug: String) -> Bool {
        guard mainAccountUUID() != uuid else { return false }
        let short = String(uuid.prefix(8))
        // Only this account's own folders. Shared ones (side-session-notes, git-shadow) hold
        // every account's data; syncing them both ways per account would let one account's
        // sync delete or bring back another's files. importAll still copies them in, one way.
        let rels = ["claude-code-sessions/\(uuid)", "local-agent-mode-sessions/\(uuid)",
                    "plugin-list/\(uuid)", "spaces-present/\(short)"]
        let stateURL = Paths.root.appendingPathComponent("sync-state/\(slug)-\(uuid).json")
        var state = (try? JSONDecoder().decode(SyncState.self, from: Data(contentsOf: stateURL)))
            ?? SyncState(lastSync: 0, files: [:])
        let started = Date()
        let lastSync = Date(timeIntervalSince1970: state.lastSync)
        let trash = Paths.root.appendingPathComponent("trash/\(slug)-\(Int(started.timeIntervalSince1970))")
        var removed = 0

        for rel in rels {
            let m = main.appendingPathComponent(rel), w = dir.appendingPathComponent(rel)
            var mf = files(in: m), wf = files(in: w)
            let known = Set(state.files[rel] ?? [])

            // Deletions since the last sync.
            var delOnW: [String] = [], delOnM: [String] = []
            for f in known {
                if mf[f] == nil, let t = wf[f], t <= lastSync { delOnW.append(f) }
                if wf[f] == nil, let t = mf[f], t <= lastSync { delOnM.append(f) }
            }
            let total = delOnW.count + delOnM.count
            if total > 0 && (total > max(20, known.count / 2) || !exists(m) || !exists(w)) {
                Log.write("sync \(slug): \(total) deletions in \(rel) look wrong (folder missing or too many); not deleting")
                delOnW = []; delOnM = []
            }
            for (f, root, side) in delOnW.map({ ($0, w, "window") }) + delOnM.map({ ($0, m, "main") }) {
                let src = root.appendingPathComponent(f)
                let dst = trash.appendingPathComponent("\(side)/\(rel)/\(f)")
                try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                if (try? fm.moveItem(at: src, to: dst)) != nil {
                    removed += 1
                    pruneEmptyParents(of: src, upTo: root)
                }
                if side == "window" { wf[f] = nil } else { mf[f] = nil }
            }

            // Copy new and changed files both ways.
            if !mf.isEmpty || !wf.isEmpty {
                for (a, b) in [(m, w), (w, m)] where exists(a) {
                    if isDirectory(a) {
                        try? fm.createDirectory(at: b, withIntermediateDirectories: true)
                        _ = Shell.output("/usr/bin/rsync", ["-a", "--update", a.path + "/", b.path + "/"])
                    } else {
                        try? fm.createDirectory(at: b.deletingLastPathComponent(), withIntermediateDirectories: true)
                        _ = Shell.output("/usr/bin/rsync", ["-a", "--update", a.path, b.path])
                    }
                }
            }
            state.files[rel] = Array(Set(files(in: m).keys).intersection(files(in: w).keys))
        }
        state.lastSync = started.timeIntervalSince1970
        try? fm.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
        if removed > 0 { Log.write("sync \(slug): removed \(removed) deleted file(s); kept in \(trash.path)") }
        return true
    }

    struct SyncState: Codable { var lastSync: Double; var files: [String: [String]] }

    private static func exists(_ u: URL) -> Bool { fm.fileExists(atPath: u.path) }
    private static func isDirectory(_ u: URL) -> Bool {
        var d: ObjCBool = false; return fm.fileExists(atPath: u.path, isDirectory: &d) && d.boolValue
    }
    /// Relative path -> modification date of every regular file under root (root itself if a file).
    private static func files(in root: URL) -> [String: Date] {
        var out: [String: Date] = [:]
        guard exists(root) else { return out }
        if !isDirectory(root) {
            out["."] = (try? fm.attributesOfItem(atPath: root.path)[.modificationDate] as? Date) ?? .distantPast
            return out
        }
        let base = root.standardizedFileURL.path + "/"
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: keys) else { return out }
        for case let u as URL in e {
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            let p = u.standardizedFileURL.path
            guard p.hasPrefix(base) else { continue }
            out[String(p.dropFirst(base.count))] = v.contentModificationDate ?? .distantPast
        }
        return out
    }
    private static func pruneEmptyParents(of file: URL, upTo root: URL) {
        var d = file.deletingLastPathComponent().standardizedFileURL
        let stop = root.standardizedFileURL.path
        while d.path.hasPrefix(stop + "/"),
              let items = try? fm.contentsOfDirectory(atPath: d.path), items.filter({ $0 != ".DS_Store" }).isEmpty {
            try? fm.removeItem(at: d); d = d.deletingLastPathComponent()
        }
    }

    static func mainAccountUUID() -> String? {
        guard let d = try? Data(contentsOf: main.appendingPathComponent("config.json")),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return o["lastKnownAccountUuid"] as? String
    }

    /// rsync one item from the main app into the window's folder; false if main has none.
    private static func sync(_ rel: String, into dir: URL, backup: URL) -> Bool {
        let s = main.appendingPathComponent(rel), d = dir.appendingPathComponent(rel)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: s.path, isDirectory: &isDir) else { return false }
        save(backup: backup, rel, from: dir)
        try? fm.createDirectory(at: d.deletingLastPathComponent(), withIntermediateDirectories: true)
        if isDir.boolValue {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            _ = Shell.output("/usr/bin/rsync", ["-a", "--update", s.path + "/", d.path + "/"])
        } else {
            _ = Shell.output("/usr/bin/rsync", ["-a", "--update", s.path, d.path])
        }
        return true
    }

    private static func merge(_ rel: String, _ dir: URL, _ backup: URL,
                              _ body: (inout [String: Any], [String: Any]) -> Void) -> String? {
        let s = main.appendingPathComponent(rel), d = dir.appendingPathComponent(rel)
        guard let sd = try? Data(contentsOf: s),
              let so = try? JSONSerialization.jsonObject(with: sd) as? [String: Any] else { return nil }
        var dobj: [String: Any] = [:]
        if let dd = try? Data(contentsOf: d),
           let o = try? JSONSerialization.jsonObject(with: dd) as? [String: Any] { dobj = o }
        save(backup: backup, rel, from: dir)
        body(&dobj, so)
        guard let out = try? JSONSerialization.data(withJSONObject: dobj, options: [.prettyPrinted]) else { return nil }
        try? out.write(to: d, options: .atomic)
        return rel
    }

    private static func save(backup: URL, _ rel: String, from dir: URL) {
        let p = dir.appendingPathComponent(rel)
        guard fm.fileExists(atPath: p.path) else { return }
        let b = backup.appendingPathComponent(rel)
        guard !fm.fileExists(atPath: b.path) else { return }
        try? fm.createDirectory(at: b.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = Shell.output("/bin/cp", ["-c", "-R", p.path, b.path])
    }
}

// MARK: - Log (~/Library/Application Support/ClaudeAccounts/relay.log; never logs link queries)

enum Log {
    static let url = Paths.root.appendingPathComponent("relay.log")
    static func write(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("\(stamp) \(line)\n".utf8)
        try? FileManager.default.createDirectory(at: Paths.root, withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }
}

// MARK: - Shell

enum Shell {
    static func run(_ path: String, _ args: [String]) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        try? p.run()
    }
    static func outputAndStatus(_ path: String, _ args: [String]) -> (text: String, status: Int32) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        guard (try? p.run()) != nil else { return ("could not start", -1) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (String(decoding: data, as: UTF8.self), p.terminationStatus)
    }
    static func output(_ path: String, _ args: [String]) -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Shared look

enum Look {
    /// Warm accent used for the app mark, the add button and info banners.
    static let accent = Color(red: 0.85, green: 0.47, blue: 0.34)
    static let accentDeep = Color(red: 0.74, green: 0.33, blue: 0.24)
    private static let palette: [[Color]] = [
        [Color(red: 0.98, green: 0.58, blue: 0.40), Color(red: 0.86, green: 0.36, blue: 0.30)],  // coral
        [Color(red: 0.47, green: 0.62, blue: 1.00), Color(red: 0.35, green: 0.40, blue: 0.93)],  // blue
        [Color(red: 0.40, green: 0.83, blue: 0.62), Color(red: 0.16, green: 0.63, blue: 0.50)],  // green
        [Color(red: 0.76, green: 0.52, blue: 1.00), Color(red: 0.54, green: 0.34, blue: 0.90)],  // violet
        [Color(red: 1.00, green: 0.78, blue: 0.36), Color(red: 0.94, green: 0.55, blue: 0.18)],  // amber
        [Color(red: 0.36, green: 0.80, blue: 0.92), Color(red: 0.18, green: 0.56, blue: 0.80)],  // teal
        [Color(red: 1.00, green: 0.50, blue: 0.68), Color(red: 0.86, green: 0.28, blue: 0.50)],  // pink
    ]
    /// Colors follow the account's place in the list, so neighbours never share one.
    static func gradient(index n: Int) -> LinearGradient {
        LinearGradient(colors: palette[max(n, 0) % palette.count], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

extension Store {
    /// Cheap check for the UI (no disk reads).
    func looksSignedIn(_ a: Account) -> Bool { a.isDefault || a.signedIn == true || detectedEmails[a.id] != nil }
    func statusText(_ a: Account) -> String {
        if pendingSignIn == a.id { return "Waiting for sign-in…" }
        let open = running.contains(a.id)
        if a.isDefault { return open ? "Main app · open" : "Main app" }
        if !looksSignedIn(a) { return "Not signed in yet" }
        return open ? "Open" : "Not open"
    }
    func dotColor(_ a: Account) -> Color? {
        if pendingSignIn == a.id { return .orange }
        return running.contains(a.id) ? Color(red: 0.20, green: 0.80, blue: 0.40) : nil
    }
    var openCount: Int { accounts.filter { running.contains($0.id) }.count }
}

struct AccountAvatar: View {
    @EnvironmentObject var store: Store
    let account: Account
    var size: CGFloat = 32
    var ring: Color = Color(nsColor: .windowBackgroundColor)
    var body: some View {
        let name = store.displayEmail(account)
        let showsName = name.contains("@") || store.nickname(account) != nil
        let letter = showsName ? name.first(where: { $0.isLetter || $0.isNumber }) : nil
        ZStack {
            Circle().fill(Look.gradient(index: store.accounts.firstIndex(where: { $0.id == account.id }) ?? 0))
            if let letter {
                Text(String(letter).uppercased())
                    .font(.system(size: size * 0.44, weight: .semibold, design: .rounded))
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.42, weight: .semibold))
            }
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .overlay(alignment: .bottomTrailing) {
            if let c = store.dotColor(account) {
                Circle().fill(c).frame(width: size * 0.32, height: size * 0.32)
                    .overlay(Circle().stroke(ring, lineWidth: 2))
                    .offset(x: 1, y: 1)
            }
        }
    }
}

struct CircleIconButton: View {
    let symbol: String
    let help: String
    var dark = false
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        let base: Color = dark ? .white : .primary
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                .foregroundStyle(base.opacity(hover ? 0.95 : 0.7))
                .frame(width: 28, height: 28)
                .background(Circle().fill(base.opacity(hover ? 0.16 : 0.07)))
        }
        .buttonStyle(.plain).onHover { hover = $0 }.help(help).accessibilityLabel(help)
    }
}

// MARK: - UI

struct AccountRow: View {
    @EnvironmentObject var store: Store
    let account: Account
    @State private var hover = false
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        HStack(spacing: 12) {
            AccountAvatar(account: account, size: 34)
            if editing {
                TextField("Name", text: $draft, onCommit: { store.rename(account, to: draft); editing = false })
                    .textFieldStyle(.roundedBorder)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.displayEmail(account))
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    Text(store.statusText(account)).font(.system(size: 11))
                        .foregroundStyle(store.pendingSignIn == account.id ? Color.orange : Color.secondary)
                }
                Spacer(minLength: 8)
                CircleIconButton(symbol: "terminal", help: "Open Claude Code in Terminal as this account") {
                    store.openTerminal(account)
                }
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 14).opacity(hover ? 1 : 0)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.primary.opacity(hover ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { if !editing { store.openDesktop(account) } }
        .help(account.isDefault ? "Open the main Claude app" : "Open Claude as this account")
        .contextMenu {
            Button("Open Claude app") { store.openDesktop(account) }
            Button("Open Claude Code in Terminal") { store.openTerminal(account) }
            if !account.isDefault {
                if store.pendingSignIn == account.id {
                    Button("Cancel sign-in wait") { store.cancelSignIn() }
                } else {
                    Button("Sign in (send next browser sign-in here)") {
                        store.openDesktop(account); store.armSignIn(account)
                    }
                }
            }
            Divider()
            Button("Rename (nickname instead of email)…") { draft = account.email; editing = true }
            if !account.isDefault {
                Button("Sync connectors & settings from default") { store.sync(account) }
                Button("Bring over sessions & settings from main Claude app") { store.importSessions(account, auto: false) }
            }
            Button("Show data folders in Finder") { store.reveal(account) }
            if !account.isDefault {
                Divider()
                Button("Remove from list") { store.remove(account) }
            }
        }
    }
}

struct MenuContent: View {
    @EnvironmentObject var store: Store
    @State private var newEmail = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            VStack(alignment: .center, spacing: 6) {
                VStack(spacing: 2) { ForEach(store.accounts) { AccountRow(account: $0) } }
                    .padding(4)
                    .background(card)
                Text("Click to open · Right-click for more").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            addField
            if let m = store.message { banner(m) }
            footer
        }
        .padding(14)
        .frame(width: 360)
    }

    private var card: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(LinearGradient(colors: [Look.accent, Look.accentDeep], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "person.2.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            }
            .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text("Claude Accounts").font(.system(size: 15, weight: .bold))
                Text("\(store.accounts.count) accounts · \(store.openCount) open")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 2)
    }

    private var addField: some View {
        HStack(spacing: 8) {
            Image(systemName: "envelope").font(.system(size: 12)).foregroundStyle(.secondary)
            TextField("Add an account by email", text: $newEmail)
                .textFieldStyle(.plain).font(.system(size: 12)).onSubmit(addAccount)
            Button(action: addAccount) {
                Image(systemName: "plus").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(newEmail.isEmpty ? Color.secondary.opacity(0.35) : Look.accent))
            }
            .buttonStyle(.plain).disabled(newEmail.isEmpty).help("Add account")
        }
        .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 6)
        .background(card)
    }

    private func banner(_ m: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(Look.accent)
            Text(m).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { store.message = nil } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain).help("Dismiss")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Look.accent.opacity(0.1)))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(get: { NotchController.enabled },
                                 set: { NotchController.shared.setEnabled($0) })) {
                Text("Show in notch").font(.system(size: 11))
            }
            .toggleStyle(.switch).controlSize(.mini)
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 2)
    }

    private func addAccount() { store.add(email: newEmail); newEmail = "" }
}

// MARK: - Notch panel ("Dynamic Island" for the Mac notch)
// A borderless panel around the camera notch. Collapsed it is a black shape that blends
// into the notch and lets clicks through; when the mouse reaches the notch it springs
// open into the account list. No notch (external display): a small pill at top center.

@MainActor
final class NotchModel: ObservableObject {
    @Published var expanded = false
    @Published var notch = CGSize(width: 200, height: 32)   // the camera cutout
    @Published var hasNotch = true
    nonisolated static let width: CGFloat = 380
    nonisolated static let ear: CGFloat = 8                              // curved corners at the screen edge
    nonisolated static let rowHeight: CGFloat = 44
    nonisolated static let header: CGFloat = 24
    func expandedHeight(rows: Int) -> CGFloat {
        notch.height + 6 + Self.header + CGFloat(rows) * (Self.rowHeight - 2) + 14
    }
}

/// Black notch shape: flush with the top edge, concave "ears" at the top corners,
/// rounded bottom corners.
struct NotchShape: Shape {
    var bottomRadius: CGFloat
    var ear: CGFloat = NotchModel.ear
    var animatableData: CGFloat { get { bottomRadius } set { bottomRadius = newValue } }
    func path(in r: CGRect) -> Path {
        let w = r.width, h = r.height, e = ear, b = min(bottomRadius, (w - 2 * e) / 2, h / 2)
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addQuadCurve(to: CGPoint(x: e, y: e), control: CGPoint(x: e, y: 0))
        p.addLine(to: CGPoint(x: e, y: h - b))
        p.addQuadCurve(to: CGPoint(x: e + b, y: h), control: CGPoint(x: e, y: h))
        p.addLine(to: CGPoint(x: w - e - b, y: h))
        p.addQuadCurve(to: CGPoint(x: w - e, y: h - b), control: CGPoint(x: w - e, y: h))
        p.addLine(to: CGPoint(x: w - e, y: e))
        p.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w - e, y: 0))
        p.closeSubpath()
        return p
    }
}

struct NotchRow: View {
    @EnvironmentObject var store: Store
    let account: Account
    var onPick: () -> Void
    @State private var hover = false
    var body: some View {
        HStack(spacing: 11) {
            AccountAvatar(account: account, size: 28, ring: .black)
            VStack(alignment: .leading, spacing: 1) {
                Text(store.displayEmail(account)).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
                Text(store.statusText(account)).font(.system(size: 10))
                    .foregroundStyle(store.pendingSignIn == account.id ? Color.orange : Color.white.opacity(0.5))
            }
            Spacer(minLength: 6)
            CircleIconButton(symbol: "terminal", help: "Claude Code in Terminal", dark: true) {
                store.openTerminal(account); onPick()
            }
        }
        .padding(.horizontal, 10).frame(height: NotchModel.rowHeight - 4)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(hover ? 0.10 : 0)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { store.openDesktop(account); onPick() }
    }
}

struct NotchView: View {
    @ObservedObject var model: NotchModel
    @EnvironmentObject var store: Store
    var onPick: () -> Void = {}
    var body: some View {
        let rows = store.accounts.count
        let w = model.expanded ? NotchModel.width : model.notch.width + 2 * NotchModel.ear
        let h = model.expanded ? model.expandedHeight(rows: rows) : model.notch.height
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                NotchShape(bottomRadius: model.expanded ? 24 : (model.hasNotch ? 9 : h / 2))
                    .fill(Color.black)
                    .shadow(color: .black.opacity(model.expanded ? 0.45 : 0), radius: 16, y: 8)
                if model.expanded {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("ACCOUNTS").font(.system(size: 10, weight: .semibold)).tracking(0.9)
                                .foregroundStyle(.white.opacity(0.4))
                            Spacer()
                            if store.openCount > 0 {
                                HStack(spacing: 5) {
                                    Circle().fill(Color(red: 0.20, green: 0.80, blue: 0.40)).frame(width: 6, height: 6)
                                    Text("\(store.openCount) open")
                                }
                                .font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.55))
                            }
                        }
                        .padding(.horizontal, 10).frame(height: NotchModel.header)
                        ForEach(store.accounts) { NotchRow(account: $0, onPick: onPick) }
                    }
                    .padding(.top, model.notch.height + 6)
                    .padding(.horizontal, NotchModel.ear + 8)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                }
            }
            .frame(width: w, height: h)
            .animation(.spring(response: 0.38, dampingFraction: 0.78), value: model.expanded)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class NotchController: NSObject {
    static let shared = NotchController()
    static var enabled: Bool { UserDefaults.standard.object(forKey: "showInNotch") as? Bool ?? true }

    let model = NotchModel()
    private var panel: NSPanel?
    private var timer: Timer?
    private var outsideSince: Date?
    private var notchRect = NSRect.zero      // screen coordinates of the collapsed shape

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "showInNotch")
        on ? start() : stop()
        Store.shared.objectWillChange.send()
    }

    private func start() {
        guard panel == nil else { return }
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)   // above the menu bar
        p.backgroundColor = .clear; p.isOpaque = false; p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.isMovable = false
        p.ignoresMouseEvents = true
        p.contentView = FirstMouseHostingView(rootView:
            NotchView(model: model, onPick: { [weak self] in self?.collapse() }).environmentObject(Store.shared))
        panel = p
        layout()
        p.orderFrontRegardless()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    private func stop() {
        timer?.invalidate(); timer = nil
        panel?.orderOut(nil); panel = nil
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func screensChanged() { layout() }

    /// The built-in display with the notch, or the main display.
    private var screen: NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main
    }

    private func layout() {
        guard let panel, let screen else { return }
        let f = screen.frame
        if let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea, screen.safeAreaInsets.top > 0 {
            model.hasNotch = true
            model.notch = CGSize(width: r.minX - l.maxX, height: screen.safeAreaInsets.top)
        } else {
            model.hasNotch = false
            model.notch = CGSize(width: 190, height: 22)
        }
        let midX = f.midX
        notchRect = NSRect(x: midX - model.notch.width / 2 - NotchModel.ear, y: f.maxY - model.notch.height,
                           width: model.notch.width + 2 * NotchModel.ear, height: model.notch.height)
        // Panel is as large as the open state; while collapsed it lets every click through.
        let h = model.expandedHeight(rows: max(Store.shared.accounts.count, 1)) + 40
        let w = NotchModel.width + 40
        panel.setFrame(NSRect(x: midX - w / 2, y: f.maxY - h, width: w, height: h), display: true)
    }

    private var openRect: NSRect {
        guard let screen else { return .zero }
        let h = model.expandedHeight(rows: Store.shared.accounts.count)
        return NSRect(x: screen.frame.midX - NotchModel.width / 2, y: screen.frame.maxY - h,
                      width: NotchModel.width, height: h)
    }

    private func tick() {
        let m = NSEvent.mouseLocation
        if !model.expanded {
            if notchRect.insetBy(dx: -4, dy: -3).contains(m) { expand() }
        } else if openRect.insetBy(dx: -12, dy: -12).contains(m) {
            outsideSince = nil
        } else if let t = outsideSince {
            if Date().timeIntervalSince(t) > 0.3 { collapse() }
        } else {
            outsideSince = Date()
        }
    }

    private func expand() {
        layout()
        Store.shared.refreshRunning()
        panel?.ignoresMouseEvents = false
        outsideSince = nil
        model.expanded = true
    }

    func collapse() {
        model.expanded = false
        panel?.ignoresMouseEvents = true
        outsideSince = nil
    }

    /// Renders the open panel to a PNG (for previews; needs no screen access).
    static func renderPreview(to path: String) {
        let m = NotchModel(); m.expanded = true; m.notch = CGSize(width: 200, height: 32)
        let view = NotchView(model: m).environmentObject(Store.shared)
            .frame(width: NotchModel.width + 60, height: m.expandedHeight(rows: Store.shared.accounts.count) + 40)
            .background(LinearGradient(colors: [Color(white: 0.85), Color(white: 0.7)], startPoint: .top, endPoint: .bottom))
        let r = ImageRenderer(content: view); r.scale = 2
        if let img = r.nsImage, let tiff = img.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }
}

@main
struct ClaudeAccountsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = Store.shared

    init() {
        // ClaudeAccounts --import <slug>: copy that account's state now (its window must be closed).
        let args = CommandLine.arguments
        // ClaudeAccounts --render-notch <png>: picture of the open notch panel.
        if let i = args.firstIndex(of: "--render-notch"), i + 1 < args.count {
            MainActor.assumeIsolated { NotchController.renderPreview(to: args[i + 1]) }
            exit(0)
        }
        // ClaudeAccounts --sync <window data dir> <account id> <slug>: one two-way sync (tests).
        if let i = args.firstIndex(of: "--sync"), i + 3 < args.count {
            let ok = AccountState.syncBoth(dir: URL(fileURLWithPath: args[i + 1]), uuid: args[i + 2], slug: args[i + 3])
            print(ok ? "synced" : "skipped: main app is signed in to this account")
            exit(0)
        }
        if let i = args.firstIndex(of: "--import"), i + 1 < args.count {
            let slug = args[i + 1]
            let dir = Paths.root.appendingPathComponent("profiles/\(slug)/desktop")
            guard let uuid = Store.accountUUID(desktopDir: dir) else { print("not signed in: \(slug)"); exit(1) }
            let backup = Paths.root.appendingPathComponent("backups/\(slug)-\(Int(Date().timeIntervalSince1970))")
            for item in AccountState.importAll(into: dir, uuid: uuid, backup: backup) { print("copied:", item) }
            print("backup:", backup.path)
            exit(0)
        }
    }

    var body: some Scene {
        // Main window: shown at launch and when the Dock icon is clicked.
        Window("Claude Accounts", id: "main") {
            MenuContent().environmentObject(store)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        MenuBarExtra {
            MenuContent().environmentObject(store)
        } label: {
            Image(systemName: "person.2.circle")
        }
        .menuBarExtraStyle(.window)
    }
}
