import SwiftUI
import AppKit
import Observation

enum CenterPane: String, CaseIterable, Identifiable {
    case disks, transfers, history
    var id: Self { self }
}

/// A disk/folder being dragged out of the Sources or Destinations column.
struct ColumnDrag: Equatable {
    let volume: Volume
    let role: Role
}

struct AppAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// "Carry on?" — asked when a disconnected disk comes back, or when the app reopens
/// with transfers that were running (Settings → General → "Ask me").
struct ResumePrompt: Identifiable {
    enum Reason { case reconnected, relaunched }
    let id = UUID()
    var reason: Reason
    var title: String
    var message: String
    var jobIDs: [UUID]
}

/// Everything the window shows: the disks, the chosen sources and
/// destinations, and the transfer queue (which really copies, see CopyEngine).
@MainActor
@Observable
final class AppModel {
    var volumes: [Volume] = []
    var sources: [Volume] = []
    var destinations: [Volume] = []
    var jobs: [TransferJob] = []
    /// Every verified, failed or cancelled transfer, newest first, until the user clears it.
    var history: [TransferJob] = []

    var center: CenterPane = .disks
    var mode: TransferMode = .copy
    var showMoveConfirm = false
    /// Off until Start All is clicked; turns itself off again when nothing is left to copy.
    var queueRunning = false
    var toast: String?
    var alert: AppAlert?
    var ejecting: Set<String> = []
    var columnDrag: ColumnDrag?
    var resumePrompt: ResumePrompt?

    @ObservationIgnored private var moveConfirmed = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    // The queue runner's bookkeeping (not shown directly, so not observed).
    @ObservationIgnored private var currentRun: CopyRun?
    @ObservationIgnored private var currentRunID: UUID?
    @ObservationIgnored private var runMembers: Set<UUID> = []
    @ObservationIgnored private var resumeInfo: [UUID: ResumeInfo] = [:]
    /// Verified cards: where their copy is and every file's checksum (for Verify Again and MOVE).
    @ObservationIgnored private var finished: [UUID: FinishedCopy] = [:]
    @ObservationIgnored private var speedSamples: [UUID: [(time: Date, bytes: Int64)]] = [:]
    @ObservationIgnored private var dragWatch: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// Cards verified in the run that's going on (for the "finished" notification).
    @ObservationIgnored private var runVerified: [UUID] = []
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    // Quitting while copying: stop cleanly (so no half-written file is left), then save.
    @ObservationIgnored private(set) var quitting = false
    @ObservationIgnored private var quitStopped: Set<UUID> = []
    @ObservationIgnored private var quitWasRunning = false
    /// The last "disconnected" notification per card, and how far the card had got then
    /// (so trying again while the disk is still out doesn't notify twice).
    /// Cards started on their own (their ▶︎ button) while the queue wasn't running: only these
    /// run, and the rest keep waiting for Start All. nil = the whole queue runs.
    private var soloIDs: Set<UUID>?
    @ObservationIgnored private var lastDisconnectNote: [UUID: (kind: CopyFailure.Kind, work: Int64)] = [:]

    init() {
        refreshVolumes()
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.refreshVolumes()
                    if note.name == NSWorkspace.didUnmountNotification { self.disksWentAway() }
                    if note.name == NSWorkspace.didMountNotification { self.disksCameBack() }
                }
            })
        }
        restoreColumns()
        restoreQueue()
        restoreHistory()
    }

    // MARK: - Disks

    func refreshVolumes() {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Volume.resourceKeys, options: [.skipHiddenVolumes]) ?? []
        let order: (DiskKind) -> Int = { kind in
            switch kind { case .internalDisk: 0; case .external: 1; case .network: 2; case .folder, .file: 3 }
        }
        volumes = urls.compactMap(Volume.init(url:)).sorted {
            order($0.kind) != order($1.kind) ? order($0.kind) < order($1.kind)
                : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        // Keep the sizes of chosen disks up to date.
        for i in sources.indices { if let v = volume(id: sources[i].id) { sources[i] = v } }
        for i in destinations.indices { if let v = volume(id: destinations[i].id) { destinations[i] = v } }
    }

    func volume(id: String) -> Volume? { volumes.first { $0.id == id } }
    func isMounted(_ v: Volume) -> Bool {
        v.isDisk ? volume(id: v.id) != nil : FileManager.default.fileExists(atPath: v.url.path)
    }

    func disks(for role: Role) -> [Volume] { role == .source ? sources : destinations }

    func assignedRole(of v: Volume) -> Role? {
        if sources.contains(where: { $0.id == v.id }) { return .source }
        if destinations.contains(where: { $0.id == v.id }) { return .destination }
        return nil
    }

    @discardableResult
    func add(_ urls: [URL], to role: Role) -> Bool {
        var added = false
        for url in urls {
            guard let v = volume(id: Volume.key(for: url)) ?? Volume(url: url)
                    ?? Volume(itemURL: url, allowFile: role == .source) else {
                showToast(role == .destination
                          ? "Destinations must be a disk or a folder — “\(url.lastPathComponent)” is a file."
                          : "Couldn't add “\(url.lastPathComponent)”.")
                continue
            }
            if let current = assignedRole(of: v) {
                if current == role {
                    showToast("\(v.name) is already a \(role.singular).")
                    continue
                }
                remove(v, from: current)
                showToast("Moved \(v.name) to \(role.title).")
            }
            if role == .source { sources.append(v) } else { destinations.append(v) }
            added = true
        }
        saveColumns()
        return added
    }

    func remove(_ v: Volume, from role: Role) {
        if role == .source { sources.removeAll { $0.id == v.id } } else { destinations.removeAll { $0.id == v.id } }
        saveColumns()
    }

    func clear(_ role: Role) {
        if role == .source { sources.removeAll() } else { destinations.removeAll() }
        saveColumns()
    }

    // MARK: - Remembering the Sources and Destinations columns

    /// Where the columns are remembered. Self-tests use their own key (SIPHON_COLUMNS_KEY),
    /// or nothing, so they never change the user's columns.
    private var columnsKey: String? {
        let env = ProcessInfo.processInfo.environment
        if let key = env["SIPHON_COLUMNS_KEY"] { return key }
        return env["SIPHON_SNAPSHOT"] == nil ? "savedColumns" : nil
    }

    /// Always remembered; Settings → General decides whether they come back at launch.
    private func saveColumns() {
        guard let key = columnsKey else { return }
        let items = sources.map { $0.saved(as: .source) } + destinations.map { $0.saved(as: .destination) }
        if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: key) }
    }

    private func restoreColumns() {
        guard let key = columnsKey,
              ColumnsAtLaunch(rawValue: UserDefaults.standard.string(forKey: "columnsAtLaunch") ?? "") ?? .sameAsLastTime == .sameAsLastTime,
              let data = UserDefaults.standard.data(forKey: key),
              let items = try? JSONDecoder().decode([Volume.Saved].self, from: data) else { return }
        for item in items {
            let url = URL(fileURLWithPath: item.path)
            let v: Volume
            if let mounted = volume(id: Volume.key(for: url)) {
                v = mounted
            } else if item.kind == .folder || item.kind == .file,
                      let found = Volume(itemURL: url, allowFile: item.kind == .file) {
                v = found
            } else {
                // Not plugged in (or not found): shown greyed out until it's back.
                v = Volume(saved: item)
            }
            guard assignedRole(of: v) == nil else { continue }
            if item.role == .source { sources.append(v) } else { destinations.append(v) }
        }
    }

    /// Called when an item starts being dragged out of a column. Shows the
    /// "drop here to remove" area until the mouse button is let go.
    func beginColumnDrag(_ v: Volume, from role: Role) {
        dragWatch?.cancel()
        dragWatch = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard NSEvent.pressedMouseButtons & 1 != 0, !Task.isCancelled else { return }
            self?.columnDrag = ColumnDrag(volume: v, role: role)
            while NSEvent.pressedMouseButtons & 1 != 0 && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
            }
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.columnDrag = nil
        }
    }

    func dropToRemove() -> Bool {
        guard let drag = columnDrag else { return false }
        remove(drag.volume, from: drag.role)
        columnDrag = nil
        return true
    }

    func chooseDisk(for role: Role) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = role == .source
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Volumes")
        panel.prompt = "Add"
        panel.message = role == .source
            ? "Choose disks, folders or files to copy from."
            : "Choose disks or folders to copy to."
        if panel.runModal() == .OK { add(panel.urls, to: role) }
    }

    /// Opens a disk or folder in a Finder window.
    func openInFinder(_ v: Volume) {
        if v.kind == .file {
            NSWorkspace.shared.activateFileViewerSelecting([v.url])
        } else {
            NSWorkspace.shared.open(v.url)
        }
    }

    /// Shows a transfer's destination in Finder. If that folder doesn't exist yet
    /// (e.g. the transfer hasn't started), shows the closest folder that does.
    func showInFinder(_ job: TransferJob, source: Bool = false) {
        let path = source ? (job.sourceKey ?? "") : job.destinationPath
        var url = URL(fileURLWithPath: path)
        let fm = FileManager.default
        while !fm.fileExists(atPath: url.path) && url.path != "/" {
            url.deleteLastPathComponent()
        }
        if path.isEmpty || url.path == "/" {
            showToast(source ? "The source isn't connected." : "This folder doesn't exist yet.")
            return
        }
        if url.path == path {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url)
            showToast("“\(URL(fileURLWithPath: path).lastPathComponent)” doesn't exist yet — showing \(url.lastPathComponent).")
        }
    }

    /// A running transfer that reads from or writes to this disk (or anything on it).
    func isBusy(_ v: Volume) -> TransferJob? {
        func uses(_ key: String?) -> Bool {
            guard let key else { return false }
            return key == v.id || key.hasPrefix(v.id.hasSuffix("/") ? v.id : v.id + "/")
        }
        return jobs.first { $0.status.isActive && (uses($0.sourceKey) || uses($0.destinationKey)) }
    }

    func eject(_ v: Volume) {
        if let job = isBusy(v) {
            alert = AppAlert(title: "\(v.name) is busy",
                             message: "It's being used by \(job.sourceName) → \(job.destinationName). Pause or remove that transfer before ejecting.")
            return
        }
        guard v.canEject, !ejecting.contains(v.id) else { return }
        ejecting.insert(v.id)
        let url = v.url, id = v.id, name = v.name
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: Error?
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: url) } catch { failure = error }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.ejecting.remove(id)
                    if let failure {
                        self.alert = AppAlert(title: "Couldn't eject \(name)",
                                              message: "\(failure.localizedDescription)\n\nCheck that no other app is using it.")
                    } else {
                        self.showToast("Ejected \(name).")
                        self.refreshVolumes()
                    }
                }
            }
        }
    }

    // MARK: - Mode

    func requestMode(_ newMode: TransferMode) {
        if newMode == .move && mode != .move && !moveConfirmed {
            showMoveConfirm = true
        } else {
            mode = newMode
        }
    }

    func confirmMove() {
        moveConfirmed = true
        mode = .move
    }

    // MARK: - Queue

    var mountedSources: [Volume] { sources.filter(isMounted) }
    var mountedDestinations: [Volume] { destinations.filter(isMounted) }
    var canQueue: Bool { !mountedSources.isEmpty && !mountedDestinations.isEmpty }

    var queueSummary: String {
        let s = mountedSources.count, d = mountedDestinations.count
        if s == 0 && d == 0 { return "Drag disks into Sources and Destinations" }
        if s == 0 { return "Add a source disk" }
        if d == 0 { return "Add a destination disk" }
        return "\(s) source\(s == 1 ? "" : "s") × \(d) destination\(d == 1 ? "" : "s") → \(s * d) transfer\(s * d == 1 ? "" : "s")"
    }

    var unfinishedCount: Int { jobs.filter { !$0.status.isDone }.count }
    /// Cards that Start All would start.
    var startableCount: Int { jobs.filter { $0.status == .queued || $0.status == .paused }.count }

    func queueTransfers() {
        guard canQueue else { return }
        let rule = ConflictRule(rawValue: UserDefaults.standard.string(forKey: "conflictRule") ?? "") ?? .skipOrRename
        let verification = VerificationMode(rawValue: UserDefaults.standard.string(forKey: "verification") ?? "") ?? .full
        var count = 0
        var newJobs: [TransferJob] = []
        for s in mountedSources {
            // The startup disk's path is "/", so use its name instead.
            let folderName = s.url.lastPathComponent == "/" ? s.name : s.url.lastPathComponent
            let estimate: Int64 = s.isDisk ? s.usedBytes : (s.kind == .file ? s.totalBytes : 0)
            for d in mountedDestinations {
                newJobs.append(TransferJob(
                    sourceName: s.name, sourceSymbol: s.symbol, sourceKey: s.id,
                    sourceFolderName: folderName,
                    destinationName: d.name,
                    destinationPath: d.url.appendingPathComponent(folderName).path,
                    destinationKey: d.url.path,
                    mode: mode, conflictRule: rule,
                    // MOVE deletes the source, so it always reads every copy back first.
                    verification: mode == .move ? .full : verification,
                    status: .queued,
                    totalBytes: estimate,
                    cleanup: mode == .move ? .waiting : nil,
                    addedAt: Date()))
                count += 1
            }
        }
        jobs.append(contentsOf: newJobs)
        measure(newJobs)
        saveNow()
        center = .transfers
        // Adding never starts copying. If the queue is already running, the new
        // cards simply wait their turn; otherwise they wait for Start All.
        let added = "Added \(count) transfer\(count == 1 ? "" : "s")"
        showToast(queueRunning ? "\(added) to the queue." : "\(added). Click Start All to begin.")
    }

    /// Works out the exact size and file count of new sources in the background,
    /// so queued cards can show them before they start.
    private func measure(_ newJobs: [TransferJob]) {
        for key in Set(newJobs.compactMap(\.sourceKey)) {
            let url = URL(fileURLWithPath: key)
            Task { [weak self] in
                let size = await Task.detached(priority: .utility) { () -> (files: Int, bytes: Int64)? in
                    guard let scan = try? SourceScanner.scan(url) else { return nil }
                    return (scan.files, scan.bytes)
                }.value
                guard let self, let size else { return }
                for i in self.jobs.indices where self.jobs[i].sourceKey == key && !self.jobs[i].measured {
                    var job = self.jobs[i]
                    job.totalFiles = size.files
                    job.totalBytes = size.bytes
                    job.measured = true
                    self.jobs[i] = job
                }
            }
        }
    }

    /// Pause All / Start All.
    /// Pause All pauses every card that is copying or waiting. Start All starts every
    /// paused or waiting card, including ones paused one by one. Failed cards are left
    /// alone (use Retry on the card).
    func toggleQueue() {
        if queueRunning {
            queueRunning = false
            for i in jobs.indices where jobs[i].status.isActive || jobs[i].status == .queued {
                var job = jobs[i]
                if job.status.isActive { job.resumeStatus = job.status }
                job.status = .paused
                job.heldByQueue = true
                job.speed = 0
                jobs[i] = job
            }
            currentRun?.stopAll()
            soloIDs = nil
        } else {
            guard startableCount > 0 else {
                showToast("Nothing to start. Add sources and destinations, then click Add to Queue.")
                return
            }
            for i in jobs.indices where jobs[i].status == .paused {
                var job = jobs[i]
                job.status = .queued
                job.heldByQueue = false
                jobs[i] = job
            }
            soloIDs = nil
            queueRunning = true
            Notifier.requestPermissionIfNeeded()
            schedule()
        }
        saveNow()
    }

    /// Starts these cards. If the queue isn't running, only they run (the rest keep waiting
    /// for Start All); if it is, they simply join it.
    func start(_ ids: [UUID]) {
        for id in ids {
            update(id) { $0.status = .queued; $0.failure = nil; $0.heldByQueue = false }
        }
        if !queueRunning {
            soloIDs = Set(ids)
        } else if soloIDs != nil {
            soloIDs?.formUnion(ids)
        }
        queueRunning = true
        Notifier.requestPermissionIfNeeded()
        schedule()
        saveNow()
    }

    /// Whether a waiting card's button starts it (the queue isn't running for it).
    func waitsForStart(_ job: TransferJob) -> Bool {
        job.status == .queued && (!queueRunning || (soloIDs.map { !$0.contains(job.id) } ?? false))
    }

    /// The pause / resume / retry button on one card.
    func togglePause(_ id: TransferJob.ID) {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        switch job.status {
        case .copying, .verifying:
            update(id) {
                $0.resumeStatus = $0.status
                $0.status = .paused
                $0.heldByQueue = false
                $0.speed = 0
            }
            stopInRun(id)
        case .queued:
            if waitsForStart(job) {
                start([id])
            } else {
                update(id) { $0.status = .paused; $0.heldByQueue = false }
            }
        case .paused:
            start([id])
        case .failed:
            retry(id)
        case .verified, .cancelled:
            break
        }
    }

    /// Retry: try a failed card again. Files already verified aren't copied again.
    func retry(_ id: TransferJob.ID) {
        guard jobs.first(where: { $0.id == id })?.status == .failed else { return }
        start([id])
    }

    /// Skip: leave out the files that couldn't be copied and finish the rest.
    func skip(_ id: TransferJob.ID) {
        guard let job = jobs.first(where: { $0.id == id }), job.status == .failed,
              let failure = job.failure, failure.canSkip else { return }
        resumeInfo[id, default: ResumeInfo()].skip.formUnion(failure.files)
        retry(id)
    }

    /// Cancel: stop this transfer for good. What's already copied stays on the destination
    /// (only half-written temporary files are cleared away). A MOVE source is kept.
    func cancel(_ id: TransferJob.ID) {
        guard let job = jobs.first(where: { $0.id == id }), !job.status.isDone else { return }
        stopInRun(id)
        update(id) {
            $0.status = .cancelled
            $0.failure = nil
            $0.speed = 0
            $0.heldByQueue = false
            $0.resumeStatus = nil
        }
        removeLeftovers(id)
        resumeInfo[id] = nil
        recordHistory(id)
        checkMove(job.sourceKey)
        schedule()
    }

    /// Clears half-written "*.siphon-partial" files out of a card's copy folder (in the background).
    private func removeLeftovers(_ id: TransferJob.ID) {
        guard let root = resumeInfo[id]?.root, let base = resumeInfo[id]?.base else { return }
        let isFile = root != base
        Task.detached(priority: .utility) { CopyRun.removeLeftoverPartials(root: root, isFile: isFile) }
    }

    /// Whether "Verify Again" can be used on this card.
    func canVerifyAgain(_ id: TransferJob.ID) -> Bool {
        jobs.first { $0.id == id }?.status == .verified && finished[id] != nil
    }

    /// Reads a verified card's copies back again and compares them with the checksums
    /// saved when it was copied. Doesn't need the source (it may have been moved).
    func verifyAgain(_ id: TransferJob.ID) {
        guard let job = jobs.first(where: { $0.id == id }), job.status == .verified, let copy = finished[id] else { return }
        var files = copy.files
        for key in files.keys where files[key]?.state == .verified { files[key]?.state = .copied }
        resumeInfo[id] = ResumeInfo(root: copy.root, base: copy.base, files: files, earlier: job.copy, verifyOnly: true)
        update(id) {
            $0.status = .queued
            $0.failure = nil
            $0.note = nil
            $0.verifiedBytes = 0
            $0.verification = .full
            $0.historyID = UUID()
            $0.startedAt = nil
        }
        start([id])
    }

    /// Shows the card's checksum list (MHL) in the log folder.
    func showMHL(_ job: TransferJob) {
        guard let path = job.mhlPath, FileManager.default.fileExists(atPath: path) else {
            showToast("The checksum list isn't there any more.")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func removeJob(_ id: TransferJob.ID) {
        stopInRun(id)
        if let job = jobs.first(where: { $0.id == id }), !job.status.isDone {
            removeLeftovers(id)
            // Removing a transfer that had started is cancelling it: it goes in History as Cancelled.
            if job.status != .failed && (job.startedAt != nil || job.copy.doneFiles > 0) {
                update(id) { $0.status = .cancelled; $0.speed = 0; $0.resumeStatus = nil }
                recordHistory(id)
            }
        }
        jobs.removeAll { $0.id == id }
        resumeInfo[id] = nil
        finished[id] = nil
        speedSamples[id] = nil
        schedule()
        saveNow()
    }

    func moveJobs(from offsets: IndexSet, to destination: Int) {
        jobs.move(fromOffsets: offsets, toOffset: destination)
        saveSoon()
    }

    func clearFinished() {
        for job in jobs where job.status.isDone && job.cleanup != .deleting { finished[job.id] = nil }
        jobs.removeAll { $0.status.isDone && $0.cleanup != .deleting }
        saveNow()
    }

    // MARK: - Queue runner

    /// Starts the next transfer(s) if nothing is running.
    /// "One source to all destinations": the first queued source, written to all of its
    /// queued destinations at once. "One destination at a time": just the first queued card.
    private func schedule() {
        guard queueRunning, currentRun == nil, !quitting else { return }
        // A card whose disk isn't plugged in can't start: it waits for the disk instead of
        // trying (and failing, with a second notification). It carries on when the disk is back.
        func eligible(_ job: TransferJob) -> Bool { job.status == .queued && (soloIDs?.contains(job.id) ?? true) }
        var waitingFor: Set<String> = []
        for job in jobs where eligible(job) {
            guard let gone = missingDisk(job) else { continue }
            update(job.id) {
                $0.status = .failed
                $0.failure = CopyFailure(kind: gone, message: self.disconnectMessage(job, gone))
            }
            waitingFor.insert(gone == .sourceGone ? job.sourceName : job.destinationName)
        }
        if !waitingFor.isEmpty {
            let names = waitingFor.sorted().joined(separator: ", ")
            showToast("\(names) isn't connected. Plug \(waitingFor.count == 1 ? "it" : "them") in to carry on.")
        }
        guard let first = jobs.first(where: eligible),
              let sourceKey = first.sourceKey else {
            // Nothing left to copy: the queue stops, so the next Add to Queue waits for Start All.
            queueRunning = false
            soloIDs = nil
            return
        }
        let concurrency = ConcurrencyMode(rawValue: UserDefaults.standard.string(forKey: "concurrency") ?? "") ?? .sourceToAll
        var members = [first]
        let verifyOnly = resumeInfo[first.id]?.verifyOnly == true
        if concurrency == .sourceToAll && !verifyOnly {
            // One card per destination, so two cards never write the same files at once.
            var destinations: Set<String?> = [first.destinationKey]
            for job in jobs where eligible(job) && job.id != first.id && resumeInfo[job.id]?.verifyOnly != true
                && job.sourceKey == sourceKey && !destinations.contains(job.destinationKey) {
                members.append(job)
                destinations.insert(job.destinationKey)
            }
        }

        let runID = UUID()
        let targets = members.map { job in
            CopyTarget(jobID: job.id,
                       folder: URL(fileURLWithPath: job.destinationKey ?? "/nonexistent"),
                       displayName: job.destinationName,
                       conflict: job.conflictRule.engineRule,
                       verify: job.verification == .full ? .full : .quick,
                       root: resumeInfo[job.id]?.root,
                       base: resumeInfo[job.id]?.base,
                       files: resumeInfo[job.id]?.files ?? [:],
                       verifyOnly: resumeInfo[job.id]?.verifyOnly == true,
                       skip: resumeInfo[job.id]?.skip ?? [])
        }
        runVerified = []
        for job in members {
            update(job.id) {
                $0.status = verifyOnly ? .verifying : .copying
                if $0.startedAt == nil { $0.startedAt = Date() }
                $0.failure = nil
                $0.speed = 0
                $0.resumeStatus = nil
                $0.heldByQueue = false
            }
            speedSamples[job.id] = nil
        }
        let run = CopyRun(source: URL(fileURLWithPath: sourceKey), sourceName: first.sourceFolderName,
                          targets: targets,
                          mhlOnDestination: UserDefaults.standard.bool(forKey: "mhlOnDestination")) { [weak self] event in
            // Events come from the copy thread; the window is only touched on the main thread.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(event, runID: runID) }
            }
        }
        currentRun = run
        currentRunID = runID
        runMembers = Set(members.map(\.id))
        run.start()
        saveNow()
    }

    private func stopInRun(_ id: TransferJob.ID) {
        guard let run = currentRun, runMembers.contains(id) else { return }
        run.stop(id)
        // Nobody left copying in this run? Stop it completely (also stops a long look-through).
        let stillCopying = jobs.contains { runMembers.contains($0.id) && $0.id != id && $0.status.isActive }
        if !stillCopying { run.stopAll() }
    }

    private func handle(_ event: CopyEvent, runID: UUID) {
        guard runID == currentRunID else { return }
        switch event {
        case .scanned(let files, let bytes):
            for id in runMembers {
                update(id) {
                    $0.totalFiles = files
                    $0.totalBytes = bytes
                    $0.measured = true
                }
            }
        case .root(let id, let root, let base):
            update(id) { $0.destinationPath = root.path }
            resumeInfo[id, default: ResumeInfo()].root = root
            resumeInfo[id, default: ResumeInfo()].base = base
        case .records(let all):
            // Saved as they finish, so even a crash doesn't lose them.
            for (id, records) in all where runMembers.contains(id) {
                resumeInfo[id, default: ResumeInfo()].files.merge(records) { $1 }
            }
            saveSoon()
        case .progress(let all):
            for (id, p) in all {
                // Copying has finished and the copies are being read back: start the speed afresh.
                if p.verifying, jobs.first(where: { $0.id == id })?.status == .copying {
                    speedSamples[id] = nil
                    update(id) { $0.status = .verifying; $0.speed = 0 }
                }
                let speed = measureSpeed(id, bytes: p.workBytes)
                let p = withEarlierRuns(p, id)
                update(id) {
                    $0.copy = p
                    $0.verifiedBytes = p.verifiedBytes
                    if let speed { $0.speed = speed }
                }
            }
        case .ended(let id, let outcome, let p, let files):
            runMembers.remove(id)
            let p = withEarlierRuns(p, id)
            let wasVerifyOnly = resumeInfo[id]?.verifyOnly == true
            resumeInfo[id, default: ResumeInfo()].earlier = p
            speedSamples[id] = nil
            let sourceKey = jobs.first { $0.id == id }?.sourceKey
            switch outcome {
            case .completed(let mhl, let warning):
                let info = resumeInfo[id]
                resumeInfo[id] = nil
                if let root = info?.root, let base = info?.base {
                    finished[id] = FinishedCopy(root: root, base: base, files: files)
                }
                update(id) {
                    $0.copy = p
                    $0.verifiedBytes = $0.totalBytes
                    $0.speed = 0
                    $0.status = .verified
                    $0.checkedAgain = wasVerifyOnly
                    if let mhl { $0.mhlPath = mhl.path }
                    $0.note = warning
                }
                lastDisconnectNote[id] = nil
                recordHistory(id)
                runVerified.append(id)
                checkMove(sourceKey)
            case .stopped:
                resumeInfo[id, default: ResumeInfo()].files = files
                update(id) {
                    $0.copy = p
                    $0.verifiedBytes = p.verifiedBytes
                    $0.speed = 0
                    if $0.status.isActive { $0.status = .paused }
                }
            case .failed(var failure):
                if wasVerifyOnly && failure.kind == .damaged {
                    // A copy checked again is damaged. Retry copies it from the source again
                    // (only the damaged files), so this is no longer a "check only" card.
                    resumeInfo[id, default: ResumeInfo()].verifyOnly = false
                    finished[id] = nil
                }
                resumeInfo[id, default: ResumeInfo()].files = files
                // The engine may give up before macOS has noticed a disk is gone; check again.
                if !failure.isDisconnect, let job = jobs.first(where: { $0.id == id }), let gone = missingDisk(job) {
                    failure = CopyFailure(kind: gone, message: disconnectMessage(job, gone))
                }
                // A cancelled card stays cancelled.
                guard jobs.first(where: { $0.id == id })?.status != .cancelled else { break }
                update(id) {
                    $0.copy = p
                    $0.verifiedBytes = p.verifiedBytes
                    $0.speed = 0
                    $0.status = .failed
                    $0.failure = failure
                }
                if let job = jobs.first(where: { $0.id == id }) { notifyFailure(job, failure) }
                recordHistory(id)
                checkMove(sourceKey)
            }
        case .finished:
            currentRun = nil
            currentRunID = nil
            runMembers = []
            notifyVerified(runVerified)
            runVerified = []
            schedule()
        }
        if case .progress = event { saveSoon() } else if case .records = event { saveSoon() } else { saveNow() }
    }

    // MARK: - MOVE

    /// MOVE's safety rule: a source's files are deleted only when every card copying that
    /// source (to every destination) is Verified. If any of them failed, nothing is deleted.
    /// Only files whose checksum was verified on every destination are deleted, and only if
    /// they haven't changed since they were copied. Folders and anything else are left alone.
    private func checkMove(_ sourceKey: String?) {
        guard let sourceKey else { return }
        let siblings = jobs.filter { $0.sourceKey == sourceKey }
        let pending = siblings.filter {
            $0.mode == .move && ($0.cleanup == .waiting || $0.cleanup == .keptAfterFailure || $0.cleanup == .waitingForSource)
        }
        guard !pending.isEmpty else { return }
        func setCleanup(_ c: SourceCleanup) {
            for job in pending {
                update(job.id) { $0.cleanup = c }
                recordHistory(job.id, refreshOnly: true)
            }
        }

        if siblings.contains(where: { $0.status != .verified }) {
            setCleanup(siblings.contains { $0.status == .failed || $0.status == .cancelled } ? .keptAfterFailure : .waiting)
            return
        }
        let copies = siblings.compactMap { finished[$0.id] }
        guard copies.count == siblings.count, let first = copies.first else {
            setCleanup(.refused("couldn't confirm every copy"))
            return
        }
        if sourceKey == "/" || sourceKey == NSHomeDirectory() {
            setCleanup(.refused("the startup disk and your home folder are never cleared"))
            return
        }
        // The source card isn't plugged in (e.g. after a relaunch): clear it when it's back.
        guard FileManager.default.fileExists(atPath: sourceKey) else {
            setCleanup(.waitingForSource)
            return
        }

        // Files verified on every destination, with where each copy is.
        var plan: [MoveItem] = []
        for (rel, rec) in first.files where rec.state == .verified {
            var places: [String] = []
            var everywhere = true
            for copy in copies {
                guard let other = copy.files[rel], other.state == .verified, other.hash == rec.hash, other.size == rec.size else {
                    everywhere = false
                    break
                }
                places.append(copy.base.appendingPathComponent(other.destRel).path)
            }
            if everywhere { plan.append(MoveItem(rel: rel, record: rec, copies: places)) }
        }
        let notEverywhere = Set(copies.flatMap { $0.files.keys }).count - plan.count

        setCleanup(.deleting)
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Self.deleteSourceFiles(sourceKey: sourceKey, plan: plan)
            }.value
            guard let self else { return }
            let kept = result.kept + notEverywhere
            let outcome: SourceCleanup
            if kept == 0 {
                outcome = .deleted(result.deleted)
            } else if result.deleted == 0 {
                outcome = .refused(result.reason ?? "not every file was verified on every destination")
            } else {
                outcome = .partly(deleted: result.deleted, kept: kept,
                                  reason: result.reason ?? "not verified on every destination")
            }
            for job in pending {
                self.update(job.id) { $0.cleanup = outcome }
                self.recordHistory(job.id, refreshOnly: true)
            }
            self.saveSoon()
        }
    }

    private struct MoveItem: Sendable {
        let rel: String
        let record: FileRecord
        /// Every verified copy of it.
        let copies: [String]
    }

    /// Deletes source files one by one, re-checking each just before: the source file must
    /// be exactly as it was when copied (size and date) and every copy must still be there.
    /// Only plain files are deleted (never folders, never with "delete everything inside").
    nonisolated private static func deleteSourceFiles(sourceKey: String, plan: [MoveItem]) -> (deleted: Int, kept: Int, reason: String?) {
        var deleted = 0, kept = 0
        var reason: String?
        for item in plan {
            let path = item.rel.isEmpty ? sourceKey : (sourceKey as NSString).appendingPathComponent(item.rel)
            var st = stat()
            if lstat(path, &st) != 0 && errno == ENOENT && Darwin.access(sourceKey, F_OK) == 0 {
                // Already gone (deleting was interrupted by a quit and is being finished now).
                deleted += 1
                continue
            }
            guard lstat(path, &st) == 0, st.isRegular, Int64(st.st_size) == item.record.size,
                  st.st_mtimespec.tv_sec == item.record.mtimeSec, st.st_mtimespec.tv_nsec == item.record.mtimeNsec else {
                kept += 1
                reason = reason ?? "changed since it was copied"
                continue
            }
            let copiesThere = item.copies.allSatisfy { copy in
                var c = stat()
                return lstat(copy, &c) == 0 && c.isRegular && Int64(c.st_size) == item.record.size
            }
            guard copiesThere else {
                kept += 1
                reason = reason ?? "a copy has gone missing"
                continue
            }
            if unlink(path) == 0 {
                deleted += 1
            } else {
                kept += 1
                reason = reason ?? (errno == EROFS || errno == EACCES || errno == EPERM
                                    ? "the source is read-only" : String(cString: strerror(errno)))
            }
        }
        return (deleted, kept, reason)
    }

    /// The engine counts each run from zero; add what earlier runs of this card did.
    private func withEarlierRuns(_ p: CopyProgress, _ id: UUID) -> CopyProgress {
        guard let earlier = resumeInfo[id]?.earlier else { return p }
        var p = p
        p.copiedFiles += earlier.copiedFiles
        p.skippedFiles += earlier.skippedFiles
        p.renamedFiles += earlier.renamedFiles
        return p
    }

    /// Average speed over the last 3 seconds; nil until there's enough to go on.
    private func measureSpeed(_ id: UUID, bytes: Int64) -> Double? {
        let now = Date()
        var samples = speedSamples[id, default: []]
        samples.append((now, bytes))
        while samples.count > 2, let first = samples.first, now.timeIntervalSince(first.time) > 3 {
            samples.removeFirst()
        }
        speedSamples[id] = samples
        guard let first = samples.first else { return nil }
        let dt = now.timeIntervalSince(first.time)
        guard dt >= 0.5 else { return nil }
        return max(0, Double(bytes - first.bytes) / dt)
    }

    /// Changes one card with a single update, so the window redraws once.
    private func update(_ id: TransferJob.ID, _ change: (inout TransferJob) -> Void) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        var job = jobs[i]
        change(&job)
        jobs[i] = job
        saveSoon()
    }

    // MARK: - Saving the queue

    /// Saves the queue a moment from now (many changes in a row make one save).
    private func saveSoon() {
        guard saveTask == nil, QueueStore.fileURL != nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil
            self.saveNow()
        }
    }

    /// Saves the queue. `immediately` waits until it's written (used when quitting).
    func saveNow(immediately: Bool = false) {
        saveTask?.cancel()
        saveTask = nil
        guard QueueStore.fileURL != nil else { return }
        var saved = jobs
        for i in saved.indices {
            saved[i].speed = 0
            if quitting && quitStopped.contains(saved[i].id) && saved[i].status == .paused {
                // Stopped only because the app quit: it carries on next time.
                saved[i].status = .queued
                saved[i].resumeStatus = nil
            }
        }
        QueueStore.save(SavedQueue(jobs: saved, resume: resumeInfo, finished: finished,
                                   queueRunning: quitting ? quitWasRunning : queueRunning,
                                   solo: soloIDs.map { Array($0) }),
                        now: immediately)
        if immediately { HistoryStore.flush() }
    }

    /// Puts back the queue from last time.
    private func restoreQueue() {
        let saved: SavedQueue
        switch QueueStore.load() {
        case .none:
            return
        case .unreadable(let keptAs):
            alert = AppAlert(title: "The saved queue couldn't be read",
                             message: "Siphonophore started with an empty queue. The old file was kept as “\(keptAs)” in ~/Library/Application Support/Siphonophore. Nothing on your disks was changed.")
            return
        case .loaded(let queue):
            saved = queue
        }
        jobs = saved.jobs.map { job in
            var job = job
            job.speed = 0
            if job.status.isActive {
                // It was copying when the app closed (or crashed): it carries on from where it was.
                job.status = .queued
                job.resumeStatus = nil
            }
            if job.cleanup == .deleting { job.cleanup = .waiting }
            return job
        }
        resumeInfo = saved.resume
        finished = saved.finished
        soloIDs = saved.solo.map { Set($0) }
        for job in saved.jobs where job.status.isActive {
            // It didn't stop cleanly (crash or power cut), so its counts weren't handed over:
            // carry on from what the card last showed.
            resumeInfo[job.id, default: ResumeInfo()].earlier = job.copy
        }
        guard !jobs.isEmpty else { return }
        center = .transfers

        // MOVE cards whose deleting hadn't finished (or whose source wasn't plugged in).
        for key in Set(jobs.filter { $0.mode == .move && ($0.cleanup == .waiting || $0.cleanup == .waitingForSource) }.compactMap(\.sourceKey)) {
            checkMove(key)
        }

        let waiting = jobs.filter { $0.status == .queued }.map(\.id)
        guard saved.queueRunning, !waiting.isEmpty else { return }
        let n = waiting.count
        let what = "\(n) transfer\(n == 1 ? "" : "s")"
        if resumeAutomatically {
            queueRunning = true
            showToast("Carrying on with \(what) from last time.")
            Task { [weak self] in
                // Give the window a moment to appear first.
                try? await Task.sleep(for: .seconds(1))
                self?.schedule()
            }
        } else {
            resumePrompt = ResumePrompt(reason: .relaunched,
                                        title: "Carry on where you left off?",
                                        message: "Siphonophore was copying when it closed. \(what.prefix(1).uppercased() + what.dropFirst()) can carry on from where \(n == 1 ? "it" : "they") stopped. Files already verified won't be copied again.",
                                        jobIDs: waiting)
        }
    }

    private var resumeAutomatically: Bool {
        UserDefaults.standard.string(forKey: "resumeMode") == ResumeMode.automatic.rawValue
    }

    // MARK: - Quitting

    /// Called when the app is asked to quit. If something is copying, asks first, then stops
    /// it cleanly (half-written files are deleted), saves the queue, and quits.
    func prepareToQuit() -> NSApplication.TerminateReply {
        let running = jobs.filter { $0.status.isActive }
        guard let run = currentRun, let runID = currentRunID, !running.isEmpty else {
            saveNow(immediately: true)
            return .terminateNow
        }
        if ProcessInfo.processInfo.environment["SIPHON_SNAPSHOT"] == nil {
            let n = running.count
            let alert = NSAlert()
            alert.messageText = "Quit while copying?"
            alert.informativeText = "\(n) transfer\(n == 1 ? " is" : "s are") running. \(n == 1 ? "It" : "They") will stop now and carry on from where \(n == 1 ? "it" : "they") left off when you open Siphonophore again. Files already verified won't be copied again."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Keep Copying")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        quitting = true
        quitWasRunning = queueRunning
        quitStopped = Set(running.map(\.id))
        // Stop between two chunks; the copy thread deletes each half-written file. Wait for it
        // here (normally a fraction of a second). If a disk has stopped answering, give up after
        // 8 seconds: any half-written file left behind is cleared away next time.
        run.stopAll()
        _ = run.waitUntilFinished(timeout: 8)
        // Its messages can't be delivered while quitting, so collect how each card ended directly.
        for e in run.endings where runMembers.contains(e.jobID) {
            handle(.ended(e.jobID, e.outcome, e.progress, files: e.files), runID: runID)
        }
        saveNow(immediately: true)
        return .terminateNow
    }

    // MARK: - Disks going away and coming back

    /// Which disk of a card isn't there (nil if both are).
    private func missingDisk(_ job: TransferJob) -> CopyFailure.Kind? {
        let fm = FileManager.default
        if let key = job.destinationKey, !fm.fileExists(atPath: key) { return .destinationGone }
        let checkOnly = resumeInfo[job.id]?.verifyOnly == true
        if !checkOnly, let key = job.sourceKey, !fm.fileExists(atPath: key) { return .sourceGone }
        return nil
    }

    private func disconnectMessage(_ job: TransferJob, _ kind: CopyFailure.Kind) -> String {
        kind == .destinationGone ? "\(job.destinationName) was disconnected." : "The source “\(job.sourceName)” was disconnected."
    }

    /// A disk was unmounted: failed cards that used it are now "waiting for the disk".
    private func disksWentAway() {
        for job in jobs where job.status == .failed {
            guard let failure = job.failure, !failure.isDisconnect, let gone = missingDisk(job) else { continue }
            update(job.id) { $0.failure = CopyFailure(kind: gone, message: self.disconnectMessage(job, gone)) }
        }
    }

    /// A disk was mounted: carry on with cards that stopped because it went away
    /// (or ask first, as set in Settings → General).
    private func disksCameBack() {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            // A disk can take a moment to be ready after it appears.
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            for key in Set(self.jobs.filter { $0.cleanup == .waitingForSource }.compactMap(\.sourceKey)) {
                self.checkMove(key)
            }
            let back = self.jobs.filter { $0.status == .failed && $0.failure?.isDisconnect == true && self.missingDisk($0) == nil }
            guard !back.isEmpty else { return }
            let disks = Set(back.map { $0.failure?.kind == .sourceGone ? $0.sourceName : $0.destinationName }).sorted()
            let names = disks.count == 1 ? disks[0] : disks.dropLast().joined(separator: ", ") + " and " + disks.last!
            let n = back.count
            let what = "\(n) transfer\(n == 1 ? "" : "s")"
            if self.resumeAutomatically {
                self.start(back.map(\.id))
                self.showToast("\(names) \(disks.count == 1 ? "is" : "are") back. Carrying on with \(what).")
                Notifier.post("\(names) \(disks.count == 1 ? "is" : "are") back", "Carrying on with \(what).", sound: false)
            } else if var prompt = self.resumePrompt, prompt.reason == .reconnected {
                prompt.jobIDs = Array(Set(prompt.jobIDs).union(back.map(\.id)))
                prompt.message = "\(names) \(disks.count == 1 ? "is" : "are") connected again. Carry on with \(prompt.jobIDs.count) transfers that stopped when it was disconnected?"
                self.resumePrompt = prompt
            } else if self.resumePrompt == nil {
                self.resumePrompt = ResumePrompt(
                    reason: .reconnected,
                    title: "\(names) \(disks.count == 1 ? "is" : "are") back",
                    message: "Carry on with \(what) that stopped when \(disks.count == 1 ? "it was" : "they were") disconnected? Files already verified won't be copied again.",
                    jobIDs: back.map(\.id))
            }
        }
    }

    /// "Carry On" in the resume question.
    func acceptResume() {
        guard let prompt = resumePrompt else { return }
        resumePrompt = nil
        let ids = prompt.jobIDs.filter { id in
            guard let job = jobs.first(where: { $0.id == id }) else { return false }
            return job.status == .failed || job.status == .queued || job.status == .paused
        }
        start(ids)
    }

    /// "Not Now": the cards wait (Retry on the card, or Start All, carries on later).
    func declineResume() {
        resumePrompt = nil
    }

    // MARK: - History

    /// Puts a card that was verified, failed or cancelled into History (or updates its entry).
    /// `refreshOnly`: only update an entry that's already there (e.g. MOVE's source line),
    /// keeping its place and time.
    func recordHistory(_ id: TransferJob.ID, refreshOnly: Bool = false) {
        guard var entry = jobs.first(where: { $0.id == id }),
              entry.status == .verified || entry.status == .failed || entry.status == .cancelled else { return }
        let key = entry.historyID ?? entry.id
        entry.id = key
        entry.speed = 0
        entry.heldByQueue = false
        entry.resumeStatus = nil
        if let i = history.firstIndex(where: { $0.id == key }) {
            if refreshOnly {
                entry.endedAt = history[i].endedAt
                history[i] = entry
            } else {
                entry.endedAt = Date()
                history.remove(at: i)
                history.insert(entry, at: 0)
            }
        } else {
            guard !refreshOnly else { return }
            entry.endedAt = Date()
            history.insert(entry, at: 0)
        }
        HistoryStore.save(history)
    }

    func removeFromHistory(_ id: UUID) {
        history.removeAll { $0.id == id }
        HistoryStore.save(history)
    }

    /// Empties History. The MHL files in the log folder are kept.
    func clearHistory() {
        history.removeAll()
        HistoryStore.save(history)
    }

    private func restoreHistory() {
        let loaded = HistoryStore.load()
        history = loaded.entries
        if let keptAs = loaded.keptAs, alert == nil {
            alert = AppAlert(title: "The history couldn't be read",
                             message: "Siphonophore started with an empty History. The old file was kept as “\(keptAs)” in ~/Library/Application Support/Siphonophore. Nothing on your disks was changed.")
        }
    }

    // MARK: - Notifications

    private func notifyFailure(_ job: TransferJob, _ failure: CopyFailure) {
        if failure.isDisconnect {
            // Already told about this disk, and the card hasn't got any further since: don't repeat it.
            let work = job.copy.doneBytes + job.verifiedBytes
            if let last = lastDisconnectNote[job.id], last.kind == failure.kind, last.work == work { return }
            lastDisconnectNote[job.id] = (failure.kind, work)
        }
        let title: String
        switch failure.kind {
        case .destinationGone: title = "\(job.destinationName) was disconnected"
        case .sourceGone: title = "\(job.sourceName) was disconnected"
        default: title = "Transfer failed: \(job.sourceName) → \(job.destinationName)"
        }
        Notifier.post(title, failure.message)
    }

    /// One notification per run: "A001 is copied and verified · to D1 and D2".
    private func notifyVerified(_ ids: [UUID]) {
        let done = jobs.filter { ids.contains($0.id) }
        guard let first = done.first else { return }
        let dests = done.map(\.destinationName)
        let to = dests.count == 1 ? dests[0] : dests.dropLast().joined(separator: ", ") + " and " + dests.last!
        if done.allSatisfy(\.checkedAgain) {
            Notifier.post("\(first.sourceName) checked again", "Every checksum on \(to) still matches.")
            return
        }
        var body = "To \(to) · \(first.totalBytes.bytesText) · \(first.totalFiles) file\(first.totalFiles == 1 ? "" : "s")"
        if first.verification == .quick { body += " · sizes checked (quick)" }
        Notifier.post("\(first.sourceName) is copied and verified", body)
    }

    // MARK: - Messages

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}

extension ConflictRule {
    var engineRule: CopyConflict {
        switch self {
        case .skipOrRename: .skipOrRename
        case .overwrite: .overwrite
        case .newFolder: .newFolder
        }
    }
}
