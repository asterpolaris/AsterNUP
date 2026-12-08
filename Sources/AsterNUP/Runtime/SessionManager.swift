import AppKit
import Darwin

/// Tracks the actual running game apps. One live session per library entry; resuming reactivates the same instance.
///
/// An nxnative game is two processes. Launch Services starts the app's launcher (`Contents/MacOS/nxnative`), which sets up
/// the environment and runs the game host (`Contents/MacOS/dmhost`) as a child. The host owns the game's window ("the host
/// is the game's app from here on", nxnative `dm/mac/Launcher.swift`); the launcher, started with `DM_LAUNCHER=0`, has no
/// window and no event loop. So a session keeps both: the launcher says when the game has ended, and the host is the
/// process to bring forward, hide and ask to quit.
///
/// Getting this wrong costs frames, not just focus: a game window left behind AsterNUP (or on another Space) is covered,
/// macOS then fires its display link about once a second, and nxnative's frame step climbs to 2–3 vsyncs a frame
/// (nxnative docs/reference/frame-rate.md, "A game window another process starts opens behind other windows").
/// For any other app the host is the app itself.
final class SessionManager: ObservableObject {
    /// What Launch Services started (for an nxnative game, its launcher).
    @Published private(set) var running: [UUID: NSRunningApplication] = [:]
    /// The process that owns the game's window, once it has registered (nxnative's `dmhost`).
    @Published private(set) var hosts: [UUID: NSRunningApplication] = [:]
    /// The entry whose app was last frontmost (HOME returns from it, Resume goes back to it).
    @Published var lastActiveGame: UUID?
    var onGameExited: ((UUID, Int32?) -> Void)?
    var onGameActivated: ((UUID) -> Void)?
    private var observers: [NSObjectProtocol] = []
    /// Sessions that should get a game host (nxnative games): until it shows up, the launcher is not activated.
    private var expectHost: Set<UUID> = []
    /// Sessions AsterNUP has just started or resumed, to put in front if macOS left them behind.
    private var pendingForward: Set<UUID> = []

    init() {
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.processEnded(app.processIdentifier)
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let id = self.session(owning: app) else { return }
            if !self.expectHost.contains(id) || self.hosts[id]?.processIdentifier == app.processIdentifier { self.pendingForward.remove(id) }
            self.lastActiveGame = id
            self.onGameActivated?(id)
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            _ = self.session(owning: app)   // records a game host as soon as it registers
        })
    }

    func isRunning(_ id: UUID) -> Bool {
        if let a = running[id], !a.isTerminated { return true }
        if let h = hosts[id], !h.isTerminated { return true }
        return false
    }

    /// The process with the game's window: the host once it is known, else what Launch Services started.
    func gameApp(_ id: UUID) -> NSRunningApplication? {
        if let h = hosts[id], !h.isTerminated { return h }
        if let a = running[id], let h = Self.child(of: a) { hosts[id] = h; return h }
        return running[id]
    }

    /// Every process of every running game (launchers and hosts), e.g. to leave them out of the memory check.
    var allPIDs: Set<pid_t> {
        Set(running.values.map(\.processIdentifier)).union(hosts.values.map(\.processIdentifier))
    }

    /// The entry a process belongs to. A game host seen for the first time (its parent is a session's launcher) is recorded.
    private func session(owning app: NSRunningApplication) -> UUID? {
        let pid = app.processIdentifier
        if let (id, _) = hosts.first(where: { $0.value.processIdentifier == pid }) { return id }
        if let (id, _) = running.first(where: { $0.value.processIdentifier == pid }) { return id }
        guard let ppid = Self.parentPID(pid), let (id, _) = running.first(where: { $0.value.processIdentifier == ppid }) else { return nil }
        hosts[id] = app
        return id
    }

    /// A session ends when its launcher and its host are both gone. A launcher that was killed leaves its host running,
    /// still holding the game's memory, so the host carries the session on.
    private func processEnded(_ pid: pid_t) {
        guard let id = running.first(where: { $0.value.processIdentifier == pid })?.key
                ?? hosts.first(where: { $0.value.processIdentifier == pid })?.key else { return }
        let survivor = [running[id], hosts[id]].compactMap { $0 }.first { $0.processIdentifier != pid && !$0.isTerminated }
        if let survivor {
            if running[id]?.processIdentifier == pid { running[id] = survivor; hosts[id] = survivor }   // the host outlived its launcher
            else { hosts[id] = nil }                                                                    // the launcher exits right after its host
            return
        }
        running[id] = nil
        hosts[id] = nil
        expectHost.remove(id)
        pendingForward.remove(id)
        if lastActiveGame == id { lastActiveGame = nil }
        onGameExited?(id, nil)
    }

    /// Re-adopt game apps that are already running (after AsterNUP restarts, or a game started from Finder).
    func adopt(_ entries: [GameEntry]) {
        for e in entries where !isRunning(e.id) {
            guard let url = e.appURL else { continue }
            let (app, host) = Self.processes(of: url)
            guard let app else { continue }
            running[e.id] = app
            hosts[e.id] = host
            if host != nil || e.kind == .managed { expectHost.insert(e.id) }
        }
    }

    /// Start the game, or bring the existing session forward.
    @MainActor
    func launchOrResume(_ e: GameEntry, environment: [String: String], arguments: [String]) async throws {
        // A copy of this game that is already running (started from Finder, or left by an earlier AsterNUP) is resumed,
        // not started a second time: two copies of an nxnative game don't fit in memory together.
        if !isRunning(e.id) { adopt([e]) }
        if isRunning(e.id) { bringToFront(e.id); return }
        guard let url = e.appURL, FileManager.default.fileExists(atPath: url.path) else {
            throw BackendError("The game app is missing at \(e.appPath ?? "?"). Rebuild it or choose the app again.")
        }
        let viaHost = e.kind == .managed
        let cfg = NSWorkspace.OpenConfiguration()
        // An nxnative launcher has no window: made the active app, it would only stand between AsterNUP and the game host,
        // which macOS 14+ then may not let activate itself. AsterNUP stays active and hands activation to the host.
        cfg.activates = !viaHost
        cfg.createsNewApplicationInstance = false
        cfg.environment = environment
        cfg.arguments = arguments
        cfg.addsToRecentItems = false
        // Cooperative activation (macOS 14+): an app becomes active only if the active one yields to it. Yield to the bundle
        // up front, so the game's own activation when its window opens is honoured.
        if let bid = e.bundleID ?? Bundle(url: url)?.bundleIdentifier { NSApp.yieldActivation(toApplicationWithBundleIdentifier: bid) }
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        running[e.id] = app
        hosts[e.id] = nil
        if viaHost { expectHost.insert(e.id) } else { expectHost.remove(e.id) }
        lastActiveGame = e.id
        pendingForward.insert(e.id)
        followUntilInFront(e.id)
    }

    /// Put a running game's window in front (Resume).
    func bringToFront(_ id: UUID) {
        lastActiveGame = id
        pendingForward.insert(id)
        // The host if there is one; a running nxnative game has registered its host long before, and an app with no
        // child (or a launcher still showing its own alert) is itself the one to bring forward.
        if let target = gameApp(id) { activate(target) }
        followUntilInFront(id)
    }

    /// HOME was pressed: stop pulling games to the front.
    func cancelPendingForward() { pendingForward.removeAll() }

    /// Hide a game's window (it keeps running).
    func hide(_ id: UUID) { gameApp(id)?.hide() }

    private func activate(_ target: NSRunningApplication) {
        target.unhide()
        NSApp.yieldActivation(to: target)
        target.activate()
    }

    /// For a while after a start or a resume, find the game's host and make sure its window ends up in front: the host
    /// registers a moment after its launcher, and its window can open after AsterNUP asked. Only acts while AsterNUP (or the
    /// game's own launcher) is the frontmost app, so it never takes focus from an app the player switched to.
    private func followUntilInFront(_ id: UUID) {
        Task { @MainActor [weak self] in
            let started = Date()
            while Date().timeIntervalSince(started) < 60 {
                guard let self, self.pendingForward.contains(id), self.isRunning(id) else { return }
                if self.hosts[id] == nil, let launcher = self.running[id], let h = SessionManager.child(of: launcher) { self.hosts[id] = h }
                // nxnative: activate the host, not the windowless launcher. If no host shows up (an app that is one process
                // after all), the app itself after a moment.
                let target = self.hosts[id] ?? ((!self.expectHost.contains(id) || Date().timeIntervalSince(started) > 2.5) ? self.running[id] : nil)
                let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if let target, front == target.processIdentifier { self.pendingForward.remove(id); return }
                if let target, front == nil || front == NSRunningApplication.current.processIdentifier || front == self.running[id]?.processIdentifier {
                    self.activate(target)
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            self?.pendingForward.remove(id)
        }
    }

    /// Graceful quit (the same as ⌘Q in the game). Returns false if the game is still running after the timeout.
    /// The request goes to the host: an nxnative launcher has no event loop, so it never sees a quit request (and killing
    /// it would leave the host running with the game's memory). Without a registered host, the launcher gets SIGTERM, which
    /// it forwards to its child.
    @MainActor
    func requestQuit(_ id: UUID, timeout: TimeInterval = 15) async -> Bool {
        guard isRunning(id) else { return true }
        pendingForward.remove(id)
        let target = gameApp(id)   // also looks for a host that hasn't been recorded yet
        if let h = hosts[id], !h.isTerminated { h.terminate() }
        else if let a = running[id], expectHost.contains(id), !SessionManager.childPIDs(of: a.processIdentifier).isEmpty {
            kill(a.processIdentifier, SIGTERM)   // a launcher whose host hasn't registered as an app: it forwards SIGTERM
        }
        else { target?.terminate() }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !isRunning(id) { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return !isRunning(id)
    }

    /// Force quit: the host first, so it can't outlive its launcher (the launcher then exits by itself), and any other
    /// child the launcher started.
    func forceQuit(_ id: UUID) {
        pendingForward.remove(id)
        if expectHost.contains(id), let a = running[id] { for pid in SessionManager.childPIDs(of: a.processIdentifier) { kill(pid, SIGKILL) } }
        gameApp(id)?.forceTerminate()
    }

    var frontmostGame: UUID? {
        guard let f = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = f.processIdentifier
        if let (id, _) = hosts.first(where: { $0.value.processIdentifier == pid }) { return id }
        return running.first(where: { $0.value.processIdentifier == pid })?.key
    }

    // MARK: Processes

    static func parentPID(_ pid: pid_t) -> pid_t? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size else { return nil }
        return pid_t(bsd.pbi_ppid)
    }

    /// Processes whose parent is `pid`.
    static func childPIDs(of pid: pid_t) -> [pid_t] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) + 64)
        let got = pids.withUnsafeMutableBufferPointer { proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size)) }
        guard got > 0 else { return [] }
        return pids.prefix(Int(got)).filter { $0 > 0 && parentPID($0) == pid }
    }

    /// The app a launcher runs as its child (nxnative's game host), once it has registered as an app.
    static func child(of launcher: NSRunningApplication) -> NSRunningApplication? {
        let lp = launcher.processIdentifier
        return NSWorkspace.shared.runningApplications.first { $0.processIdentifier != lp && !$0.isTerminated && parentPID($0.processIdentifier) == lp }
    }

    /// The running processes of an app bundle: the one Launch Services started, and the host it runs as a child, if any.
    /// A host whose launcher is gone is returned as the app.
    static func processes(of appURL: URL) -> (app: NSRunningApplication?, host: NSRunningApplication?) {
        let root = appURL.standardizedFileURL.path
        let mine = NSWorkspace.shared.runningApplications.filter { a in
            guard !a.isTerminated else { return false }
            if a.bundleURL?.standardizedFileURL.path == root { return true }
            return a.executableURL?.standardizedFileURL.path.hasPrefix(root + "/") == true
        }
        let pids = Set(mine.map(\.processIdentifier))
        guard let top = mine.first(where: { parentPID($0.processIdentifier).map { !pids.contains($0) } ?? true }) else { return (nil, nil) }
        let host = mine.first { $0.processIdentifier != top.processIdentifier && parentPID($0.processIdentifier) == top.processIdentifier }
        return (top, host)
    }
}
