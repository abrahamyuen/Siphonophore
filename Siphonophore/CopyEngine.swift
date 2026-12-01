import Foundation
import Darwin

// The copy engine. Foundation only (no SwiftUI), so it can also be tested on its own.
//
// Safety rules, in plain English:
// - A source is only ever opened for reading. Nothing on a source is written, renamed or deleted
//   here. (MOVE's deleting is done by AppModel, only after every copy has been verified.)
// - Every file is first written as "name.siphon-partial" and only renamed to its real
//   name once all of it has been written, so a half-copied file never looks complete.
// - The source's xxHash64 checksum is worked out while it's being read for copying.
//   Afterwards each copy is read back from the destination and its checksum compared
//   ("Source & Destination" verification), or just its size ("Quick").
// - Pausing stops in the middle of a file; that file's partial copy is deleted and the
//   file starts again from zero when the transfer resumes. Files already copied or
//   verified are never redone.
// - Each file is flushed to its disk (fsync) before it gets its real name, and the drive's
//   own cache is flushed (F_FULLFSYNC) before the copies are read back.
// - A disk pulled out, a full disk, or a file that can't be copied ends the destination with
//   a `CopyFailure` saying what kind of problem it was, so the app can offer Retry / Skip.
// - Leftover "*.siphon-partial" files (from a disk pulled out or the app being killed) are
//   cleaned out of the copy folder whenever a transfer starts or resumes.

/// What to do when a file with the same name already exists on the destination.
enum CopyConflict: Sendable {
    /// Skip it if it's identical (same size, date and checksum), otherwise save as "Name (2)".
    case skipOrRename
    /// Replace the existing file.
    case overwrite
    /// If the destination folder already exists, make "Folder (2)" next to it.
    case newFolder
}

/// How copies are checked after writing.
enum VerifyMode: Sendable {
    /// Read every copy back and compare its checksum with the source's.
    case full
    /// Only compare sizes.
    case quick
}

/// One file that has been copied (or found already there) on one destination.
struct FileRecord: Sendable, Equatable, Codable {
    enum State: String, Sendable, Codable { case copied, verified, damaged }
    /// Where the copy is, relative to the destination's `base` folder (may be "Name (2)").
    var destRel: String
    /// xxHash64 of the source file, worked out while it was read.
    var hash: UInt64
    var size: Int64
    /// The source file's modification date when it was read.
    var mtimeSec: Int
    var mtimeNsec: Int
    var state: State

    var modified: Date { Date(timeIntervalSince1970: Double(mtimeSec) + Double(mtimeNsec) / 1e9) }
}

/// One destination of a copy run (one queue card).
struct CopyTarget: Sendable {
    let jobID: UUID
    /// The disk or folder the user chose as a destination.
    let folder: URL
    let displayName: String
    let conflict: CopyConflict
    let verify: VerifyMode
    /// `<folder>/<source name>`, once worked out. Passed back in when resuming,
    /// so a "new folder" job keeps writing into the same new folder.
    var root: URL?
    /// The folder `FileRecord.destRel` is relative to (the root, or its parent for a single file).
    var base: URL?
    /// Files already finished, by path inside the source.
    var files: [String: FileRecord]
    /// Only read the copies back again (no copying; the source isn't needed).
    var verifyOnly = false
    /// Files (paths inside the source) the user chose to leave out ("Skip").
    var skip: Set<String> = []
}

/// Why a destination couldn't finish.
struct CopyFailure: Sendable, Codable, Equatable {
    enum Kind: String, Sendable, Codable {
        /// The source disk was pulled out or the server dropped.
        case sourceGone
        /// The destination disk was pulled out or the server dropped.
        case destinationGone
        /// Not enough space on the destination.
        case full
        /// Some files couldn't be copied; the rest are copied and verified. Skip leaves them out.
        case files
        /// A copy doesn't match the source (Retry writes it again; never skipped).
        case damaged
        case other
    }
    var kind: Kind
    var message: String
    /// The files (paths inside the source) the problem is about.
    var files: [String] = []

    var isDisconnect: Bool { kind == .sourceGone || kind == .destinationGone }
    var canSkip: Bool { kind == .files && !files.isEmpty }
}

struct CopyProgress: Sendable, Equatable, Codable {
    /// Files and bytes finished so far, including ones skipped as identical.
    var doneFiles = 0
    var doneBytes: Int64 = 0
    /// Bytes actually written in this run.
    var copiedBytes: Int64 = 0
    var copiedFiles = 0
    var skippedFiles = 0
    var renamedFiles = 0
    /// Files left out because the user clicked Skip.
    var leftOut = 0
    var currentFile: String?
    /// True once copying is over and the copies are being read back.
    var verifying = false
    var verifiedBytes: Int64 = 0
    /// Every byte read or written by this run (only goes up; used for the speed).
    var workBytes: Int64 = 0
}

enum CopyOutcome: Sendable {
    /// Copied and verified. `mhl` is the checksum list in the log folder;
    /// `warning` is something that went wrong but didn't spoil the copy.
    case completed(mhl: URL?, warning: String?)
    case stopped
    case failed(CopyFailure)
}

enum CopyEvent: Sendable {
    /// The source has been looked through: how many files and bytes it holds.
    case scanned(files: Int, bytes: Int64)
    /// Where a destination's copy will go.
    case root(UUID, root: URL, base: URL)
    case progress([UUID: CopyProgress])
    /// Files finished since the last event (so the app can save them as it goes).
    case records([UUID: [String: FileRecord]])
    /// One destination has finished, paused or failed. `files` is kept for resuming.
    case ended(UUID, CopyOutcome, CopyProgress, files: [String: FileRecord])
    /// The whole run is over (sent last, exactly once).
    case finished
}

// MARK: - Looking through the source

struct SourceItem: Sendable {
    enum Kind: Sendable { case file, folder, link }
    /// Path inside the source ("" when the source is a single file).
    let rel: String
    let kind: Kind
    let size: Int64
    let mode: mode_t
    let mtime: timespec
    let birthtime: timespec
}

struct SourceScan: Sendable {
    var items: [SourceItem] = []
    var isFile = false
    var files = 0
    var bytes: Int64 = 0
    /// Things that couldn't be read while looking (unreadable folders).
    var problems: [String] = []
}

struct CopyError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum SourceScanner {
    /// Hidden macOS housekeeping that is never copied.
    static let skippedNames: Set<String> = [
        ".DS_Store", ".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100",
    ]

    static func isSkipped(_ name: String) -> Bool {
        skippedNames.contains(name) || name.hasPrefix("._") || name.hasSuffix(CopyRun.partialSuffix)
    }

    static func scan(_ root: URL, shouldStop: () -> Bool = { false }) throws -> SourceScan {
        var scan = SourceScan()
        var st = stat()
        guard lstat(root.path, &st) == 0 else {
            throw CopyError(message: "“\(root.lastPathComponent)” isn't available. Is the disk connected?")
        }
        if st.isRegular {
            scan.isFile = true
            scan.items = [SourceItem(rel: "", kind: .file, size: Int64(st.st_size), mode: st.st_mode,
                                     mtime: st.st_mtimespec, birthtime: st.st_birthtimespec)]
            scan.files = 1
            scan.bytes = Int64(st.st_size)
            return scan
        }
        guard st.isDirectory else {
            throw CopyError(message: "“\(root.lastPathComponent)” isn't a file or folder that can be copied.")
        }

        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var problems: [String] = []
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [], options: [],
                                                          errorHandler: { url, _ in
            problems.append(url.lastPathComponent)
            return true
        }) else {
            throw CopyError(message: "Couldn't look inside “\(root.lastPathComponent)”.")
        }
        while let url = walker.nextObject() as? URL {
            if shouldStop() { break }
            let name = url.lastPathComponent
            if isSkipped(name) {
                walker.skipDescendants()
                continue
            }
            var path = url.path
            if !path.hasPrefix(rootPath) { path = url.resolvingSymlinksInPath().path }
            guard path.hasPrefix(rootPath) else { continue }
            let rel = String(path.dropFirst(rootPath.count))
            var s = stat()
            guard lstat(path, &s) == 0 else {
                problems.append(rel)
                continue
            }
            let kind: SourceItem.Kind
            if s.isRegular { kind = .file }
            else if s.isDirectory { kind = .folder }
            else if s.isLink { kind = .link }
            else { continue } // sockets, pipes and other special files aren't copied
            scan.items.append(SourceItem(rel: rel, kind: kind, size: kind == .file ? Int64(s.st_size) : 0,
                                         mode: s.st_mode, mtime: s.st_mtimespec, birthtime: s.st_birthtimespec))
            if kind == .file {
                scan.files += 1
                scan.bytes += Int64(s.st_size)
            }
        }
        // Parents always come before what's inside them.
        scan.items.sort { $0.rel < $1.rel }
        scan.problems = problems
        return scan
    }
}

// MARK: - The copy run

/// Copies one source to one or more destinations on its own background thread, then
/// verifies every copy. The source is read once; each chunk is written to every
/// destination (and added to the checksum) at the same time.
final class CopyRun: @unchecked Sendable {
    static let partialSuffix = ".siphon-partial"
    static let chunkSize = 8 * 1024 * 1024

    private let source: URL
    /// The name the copy gets on each destination (usually the source's own name).
    private let sourceName: String
    private let targets: [CopyTarget]
    private let mhlOnDestination: Bool
    private let post: @Sendable (CopyEvent) -> Void

    private let lock = NSLock()
    private var stopRequests = Set<UUID>()
    private var stopEverything = false
    /// Guards progress numbers while several threads are reading at once.
    private let statsLock = NSLock()

    init(source: URL, sourceName: String, targets: [CopyTarget], mhlOnDestination: Bool = false,
         post: @escaping @Sendable (CopyEvent) -> Void) {
        self.source = source
        self.sourceName = sourceName
        self.targets = targets
        self.mhlOnDestination = mhlOnDestination
        self.post = post
    }

    /// How each destination ended, kept so the app can collect it straight away when quitting.
    struct Ending: Sendable {
        let jobID: UUID
        let outcome: CopyOutcome
        let progress: CopyProgress
        let files: [String: FileRecord]
    }
    private var endingsList: [Ending] = []
    private let finishedSignal = DispatchSemaphore(value: 0)
    var endings: [Ending] { lock.withLock { endingsList } }

    private func postEnded(_ id: UUID, _ outcome: CopyOutcome, _ progress: CopyProgress, files: [String: FileRecord]) {
        lock.withLock { endingsList.append(Ending(jobID: id, outcome: outcome, progress: progress, files: files)) }
        post(.ended(id, outcome, progress, files: files))
    }

    /// Waits (blocking) until the run is over. False if it took longer than `timeout` seconds.
    func waitUntilFinished(timeout: Double) -> Bool {
        let ok = finishedSignal.wait(timeout: .now() + timeout) == .success
        if ok { finishedSignal.signal() }
        return ok
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "Siphonophore copy: \(sourceName)"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Pause one destination. Takes effect within one chunk.
    func stop(_ jobID: UUID) { lock.withLock { _ = stopRequests.insert(jobID) } }
    func stopAll() { lock.withLock { stopEverything = true } }

    private func isStopped(_ jobID: UUID) -> Bool { lock.withLock { stopEverything || stopRequests.contains(jobID) } }
    private var everythingStopped: Bool { lock.withLock { stopEverything } }

    // MARK: Per-destination state

    private final class Dest {
        var spec: CopyTarget
        var root: URL
        var base: URL
        var progress = CopyProgress()
        var files: [String: FileRecord]
        var ended = false
        /// Bytes being checked right now for "is it identical?" (shown in the progress bar).
        var checking: Int64 = 0
        var verifyResult: VerifyResult = .ok
        /// Records changed since the last `.records` event (guarded by `statsLock`).
        var pending: [String: FileRecord] = [:]
        /// Files that couldn't be copied to this destination: (path inside the source, why).
        var problems: [(rel: String, reason: String)] = []
        /// A file written in this run, used to flush the drive's cache before verifying.
        var lastWritten: String?
        init(spec: CopyTarget, root: URL, base: URL) {
            self.spec = spec
            self.root = root
            self.base = base
            self.files = spec.files
        }
        var id: UUID { spec.jobID }
        func url(for item: SourceItem) -> URL { item.rel.isEmpty ? root : root.appendingPathComponent(item.rel) }
        func url(destRel: String) -> URL { base.appendingPathComponent(destRel) }
        /// Copied or found already there (a damaged copy has to be written again).
        func isDone(_ rel: String) -> Bool { files[rel].map { $0.state != .damaged } ?? false }
        /// Path of a copy relative to `base`.
        func destRel(_ url: URL) -> String {
            let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
            return url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : url.lastPathComponent
        }
    }

    private enum VerifyResult {
        case ok
        case stopped
        case failed(CopyFailure)
        /// (path inside the source, path of the copy)
        case damaged([(rel: String, destRel: String)])
    }

    private var dests: [Dest] = []
    private var lastPost = Date.distantPast
    /// Things in the source that couldn't be read while looking through it.
    private var scanProblems: [String] = []

    /// Saves a file's record and remembers it for the next `.records` event.
    private func record(_ d: Dest, _ rel: String, _ rec: FileRecord) {
        d.files[rel] = rec
        statsLock.withLock { d.pending[rel] = rec }
    }

    private func fail(_ d: Dest, _ kind: CopyFailure.Kind, _ message: String, files: [String] = []) {
        end(d, .failed(CopyFailure(kind: kind, message: message, files: files)))
    }

    private func end(_ d: Dest, _ outcome: CopyOutcome) {
        guard !d.ended else { return }
        d.ended = true
        d.progress.currentFile = nil
        postEnded(d.id, outcome, d.progress, files: d.files)
    }

    private func postProgress(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastPost) >= 0.25 else { return }
        lastPost = now
        var all: [UUID: CopyProgress] = [:]
        var records: [UUID: [String: FileRecord]] = [:]
        statsLock.withLock {
            for d in dests where !d.ended {
                var p = d.progress
                p.doneBytes += d.checking
                all[d.id] = p
                if !d.pending.isEmpty {
                    records[d.id] = d.pending
                    d.pending = [:]
                }
            }
        }
        if !records.isEmpty { post(.records(records)) }
        if !all.isEmpty { post(.progress(all)) }
    }

    private func sourceURL(for item: SourceItem) -> URL {
        item.rel.isEmpty ? source : source.appendingPathComponent(item.rel)
    }

    // MARK: Main loop

    private func run() {
        defer {
            post(.finished)
            finishedSignal.signal()
        }
        if targets.allSatisfy(\.verifyOnly) {
            verifyAgain()
            return
        }

        // 1. Look through the source.
        let scan: SourceScan
        do {
            scan = try SourceScanner.scan(source, shouldStop: { self.everythingStopped })
        } catch {
            let gone = access(source.path, F_OK) != 0
            for t in targets {
                let failure = CopyFailure(kind: gone ? .sourceGone : .other,
                                          message: gone ? "The source “\(sourceName)” isn't connected." : error.localizedDescription)
                postEnded(t.jobID, .failed(failure), CopyProgress(), files: t.files)
            }
            return
        }
        if everythingStopped {
            for t in targets { postEnded(t.jobID, .stopped, CopyProgress(), files: t.files) }
            return
        }
        scanProblems = scan.problems
        post(.scanned(files: scan.files, bytes: scan.bytes))

        // 2. Get each destination ready.
        let sourcePath = Self.realPath(source)
        for t in targets {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: t.folder.path, isDirectory: &isDir), isDir.boolValue else {
                let failure = CopyFailure(kind: .destinationGone, message: "\(t.displayName) isn't connected.")
                postEnded(t.jobID, .failed(failure), CopyProgress(), files: t.files)
                continue
            }
            let root = t.root ?? Self.resolveRoot(folder: t.folder, name: sourceName, conflict: t.conflict)
            let base = scan.isFile ? root.deletingLastPathComponent() : root
            let d = Dest(spec: t, root: root, base: base)
            dests.append(d)
            post(.root(d.id, root: root, base: base))

            // Never write into the source itself.
            let rootPath = (Self.realPath(t.folder) as NSString).appendingPathComponent(root.lastPathComponent)
            if rootPath == sourcePath || rootPath.hasPrefix(sourcePath + "/") || (!scan.isFile && sourcePath.hasPrefix(rootPath + "/")) {
                fail(d, .other, "The destination is inside the source (or the other way round). Siphonophore never writes into a source.")
                continue
            }

            // Half-written files left by a disk pulled out or the app being stopped.
            Self.removeLeftoverPartials(root: root, isFile: scan.isFile)

            // Files finished before a pause still count, as long as the source file hasn't changed since.
            var kept: [String: FileRecord] = [:]
            for item in scan.items where item.kind == .file {
                if t.skip.contains(item.rel) {
                    // Left out by the user: counts as done, but isn't copied or listed.
                    d.progress.leftOut += 1
                    d.progress.doneFiles += 1
                    d.progress.doneBytes += item.size
                    d.progress.verifiedBytes += item.size
                    continue
                }
                guard let rec = d.files[item.rel] else { continue }
                if rec.state == .damaged {
                    kept[item.rel] = rec
                    continue
                }
                guard rec.size == item.size, rec.mtimeSec == item.mtime.tv_sec, rec.mtimeNsec == item.mtime.tv_nsec else { continue }
                kept[item.rel] = rec
                d.progress.doneFiles += 1
                d.progress.doneBytes += item.size
                if rec.state == .verified { d.progress.verifiedBytes += item.size }
            }
            d.files = kept

            // Warn before copying if the destination can't hold what's left to copy.
            if let free = Self.freeSpace(t.folder) {
                var needed: Int64 = 0
                for item in scan.items where item.kind == .file && !d.isDone(item.rel) && !t.skip.contains(item.rel) {
                    var st = stat()
                    if d.files[item.rel] == nil, lstat(d.url(for: item).path, &st) == 0, st.isRegular, Int64(st.st_size) == item.size {
                        continue // probably already there (checked by checksum when its turn comes)
                    }
                    needed += item.size
                }
                if needed > free {
                    fail(d, .full, "\(t.displayName) doesn't have enough free space: this needs \(Self.bytesText(needed)) more, but only \(Self.bytesText(free)) is free. Free up space, then click Retry.")
                    continue
                }
            }

            // Folders first, so the structure is kept exactly (empty folders included).
            if !scan.isFile {
                do {
                    try makeFolder(root)
                    for item in scan.items where item.kind == .folder { try makeFolder(d.url(for: item)) }
                } catch {
                    fail(d, access(t.folder.path, F_OK) != 0 ? .destinationGone : .other, error.localizedDescription)
                    continue
                }
            }
        }
        postProgress(force: true)

        // 3. Copy the files, in order.
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.chunkSize, alignment: 16_384)
        defer { buffer.deallocate() }

        for item in scan.items {
            for d in dests where !d.ended && isStopped(d.id) { end(d, .stopped) }
            if dests.allSatisfy(\.ended) { break }

            switch item.kind {
            case .folder:
                continue
            case .link:
                for d in dests where !d.ended { copyLink(item, to: d) }
                continue
            case .file:
                break
            }

            var writers: [(Dest, URL, Bool)] = []
            var checks: [(Dest, [URL], URL?)] = []
            for d in dests where !d.ended && !d.isDone(item.rel) && !d.spec.skip.contains(item.rel) {
                switch plan(item, d) {
                case .write(let url, let renamed):
                    writers.append((d, url, renamed))
                case .check(let candidates, let free):
                    checks.append((d, candidates, free))
                case .fail(let message):
                    // Just this file can't go there; carry on with the rest.
                    d.problems.append((item.rel, message))
                }
            }
            if !checks.isEmpty {
                guard let more = checkIdentical(item, checks, writers: writers.map(\.0)) else { continue }
                writers += more
            }
            if !writers.isEmpty { copyFile(item, to: writers, buffer: buffer) }
            postProgress()
        }
        for d in dests where !d.ended && isStopped(d.id) { end(d, .stopped) }

        // 4. Read every copy back.
        verifyAll()

        // 5. Finish: save the checksum lists, give folders their original dates, then report.
        for d in dests where !d.ended {
            switch d.verifyResult {
            case .stopped:
                end(d, .stopped)
            case .failed(let failure):
                end(d, .failed(failure))
            case .damaged(let names):
                fail(d, .damaged, damagedMessage(names.map(\.destRel), d), files: names.map(\.rel))
            case .ok:
                if !scanProblems.isEmpty {
                    let n = scanProblems.count
                    fail(d, .other, "Copied and verified, but \(n) folder\(n == 1 ? "" : "s") couldn't be read from the source: \(scanProblems.prefix(3).joined(separator: ", "))\(n > 3 ? "…" : "")")
                    continue
                }
                if !d.problems.isEmpty {
                    fail(d, .files, problemsMessage(d), files: d.problems.map(\.rel))
                    continue
                }
                let (mhl, warning) = saveMHL(d, onDestination: mhlOnDestination && !scan.isFile)
                if !scan.isFile {
                    for item in scan.items.reversed() where item.kind == .folder { Self.setTimes(d.url(for: item).path, item) }
                    if let rootTimes = try? SourceScanner.rootTimes(source) { Self.setTimes(d.root.path, rootTimes) }
                }
                end(d, .completed(mhl: mhl, warning: warning))
            }
        }
    }

    /// "Verify Again": reads back copies made earlier. The source isn't needed.
    private func verifyAgain() {
        for t in targets {
            guard let root = t.root, let base = t.base else {
                postEnded(t.jobID, .failed(CopyFailure(kind: .other, message: "There's nothing to check yet.")), CopyProgress(), files: t.files)
                continue
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: base.path, isDirectory: &isDir), isDir.boolValue else {
                let kind: CopyFailure.Kind = access(t.folder.path, F_OK) != 0 ? .destinationGone : .other
                let message = kind == .destinationGone ? "\(t.displayName) isn't connected." : "The copy on \(t.displayName) isn't there any more."
                postEnded(t.jobID, .failed(CopyFailure(kind: kind, message: message)), CopyProgress(), files: t.files)
                continue
            }
            let d = Dest(spec: t, root: root, base: base)
            for rec in d.files.values where rec.state != .damaged {
                d.progress.doneFiles += 1
                d.progress.doneBytes += rec.size
                if rec.state == .verified { d.progress.verifiedBytes += rec.size }
            }
            dests.append(d)
        }
        verifyAll()
        for d in dests where !d.ended {
            switch d.verifyResult {
            case .stopped: end(d, .stopped)
            case .failed(let failure): end(d, .failed(failure))
            case .damaged(let names): fail(d, .damaged, damagedMessage(names.map(\.destRel), d), files: names.map(\.rel))
            case .ok: end(d, .completed(mhl: nil, warning: nil))
            }
        }
    }

    private func damagedMessage(_ names: [String], _ d: Dest) -> String {
        let what = d.spec.verify == .full ? "doesn't match the source" : "is missing or the wrong size"
        if names.count == 1 {
            return "“\(names[0])” on \(d.spec.displayName) \(what) — the copy is damaged. Click Retry to copy it again."
        }
        let list = names.prefix(3).joined(separator: ", ") + (names.count > 3 ? "…" : "")
        let whatMany = d.spec.verify == .full ? "don't match the source" : "are missing or the wrong size"
        return "\(names.count) files on \(d.spec.displayName) \(whatMany) (\(list)). Click Retry to copy them again."
    }

    private func problemsMessage(_ d: Dest) -> String {
        let n = d.problems.count
        if n == 1 {
            return "“\(d.problems[0].rel.isEmpty ? sourceName : d.problems[0].rel)” couldn't be copied to \(d.spec.displayName): \(d.problems[0].reason) Everything else is copied and verified."
        }
        let list = d.problems.prefix(3).map { $0.rel.isEmpty ? sourceName : $0.rel }.joined(separator: ", ") + (n > 3 ? "…" : "")
        return "\(n) files couldn't be copied to \(d.spec.displayName) (\(list)). First problem: \(d.problems[0].reason) Everything else is copied and verified."
    }

    // MARK: Deciding where a file goes

    private enum Plan {
        case write(URL, renamed: Bool)
        /// Files with the same name, size and date are already there: compare checksums to decide.
        /// `free` is where the file goes if none of them is identical.
        case check([URL], free: URL?)
        case fail(String)
    }

    private func plan(_ item: SourceItem, _ d: Dest) -> Plan {
        // A copy this card made that failed verification is replaced in place.
        if let rec = d.files[item.rel], rec.state == .damaged {
            let url = d.url(destRel: rec.destRel)
            return .write(url, renamed: url != d.url(for: item))
        }
        let base = d.url(for: item)
        if d.spec.conflict == .overwrite {
            var st = stat()
            if lstat(base.path, &st) == 0 && st.isDirectory {
                return .fail("a folder with the same name is in the way.")
            }
            return .write(base, renamed: false)
        }
        // Skip if identical, otherwise the first free "Name (2)", "Name (3)"…
        // An identical "Name (2)" from an earlier run also counts as already there.
        var candidates: [URL] = []
        var candidate = base
        for n in 2...10_001 {
            var st = stat()
            if lstat(candidate.path, &st) != 0 {
                return candidates.isEmpty ? .write(candidate, renamed: n > 2) : .check(candidates, free: candidate)
            }
            if st.isRegular && Self.isIdentical(st, item) { candidates.append(candidate) }
            candidate = Self.numbered(base, n)
        }
        if !candidates.isEmpty { return .check(candidates, free: nil) }
        return .fail("there are already too many files with that name.")
    }

    /// First test for "identical": same size and same modification date (2 seconds of
    /// leeway for FAT/exFAT cards). `checkIdentical` then confirms it with the checksum.
    static func isIdentical(_ st: stat, _ item: SourceItem) -> Bool {
        guard Int64(st.st_size) == item.size else { return false }
        let a = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
        let b = Double(item.mtime.tv_sec) + Double(item.mtime.tv_nsec) / 1e9
        return abs(a - b) <= 2
    }

    /// Reads the source and the look-alike files on the destinations at the same time
    /// and compares checksums. Identical ones are skipped (and count as verified).
    /// Returns the destinations that still need the file written, or nil if the
    /// source couldn't be read.
    private func checkIdentical(_ item: SourceItem, _ checks: [(Dest, [URL], URL?)], writers: [Dest]) -> [(Dest, URL, Bool)]? {
        // Job 0 reads the source; the rest each read one file on a destination.
        var paths = [sourceURL(for: item).path]
        var owner: [Int] = [-1]
        for (i, check) in checks.enumerated() {
            for url in check.1 {
                paths.append(url.path)
                owner.append(i)
            }
        }
        var results = [HashResult](repeating: .stopped, count: paths.count)
        var read = [Int64](repeating: 0, count: paths.count)
        for (d, _, _) in checks { d.progress.currentFile = item.rel.isEmpty ? source.lastPathComponent : item.rel }

        results.withUnsafeMutableBufferPointer { resultsBuf in
            read.withUnsafeMutableBufferPointer { readBuf in
                let resultsBase = resultsBuf.baseAddress!, readBase = readBuf.baseAddress!
                DispatchQueue.concurrentPerform(iterations: paths.count) { i in
                    let dest = i == 0 ? nil : checks[owner[i]].0
                    let shouldStop: () -> Bool = dest.map { d in { self.isStopped(d.id) } } ?? { self.everythingStopped }
                    resultsBase[i] = Self.hashFile(paths[i], shouldStop: shouldStop) { n in
                        self.statsLock.withLock {
                            readBase[i] += Int64(n)
                            if let dest {
                                // Show the biggest amount read so far for this destination.
                                var most: Int64 = 0
                                for j in 1..<paths.count where owner[j] == owner[i] { most = max(most, readBase[j]) }
                                dest.checking = min(most, item.size)
                            }
                        }
                        if i == 0 { self.postProgress() }
                    }
                }
            }
        }

        statsLock.withLock {
            for (d, _, _) in checks {
                d.checking = 0
            }
            for j in 1..<paths.count { checks[owner[j]].0.progress.workBytes += read[j] }
        }

        guard case .ok(let sourceHash, let sourceSize) = results[0], sourceSize == item.size else {
            if everythingStopped { return [] }
            let wanted = checks.map(\.0) + writers
            if case .failed(let err) = results[0] {
                sourceReadFailed(item, errno: err, for: wanted)
            } else {
                sourceReadFailed(item, errno: EAGAIN, changed: true, for: wanted)
            }
            return nil
        }

        var writers: [(Dest, URL, Bool)] = []
        for (i, (d, _, free)) in checks.enumerated() {
            if isStopped(d.id) {
                end(d, .stopped)
                continue
            }
            var match: URL?
            for j in 1..<paths.count where owner[j] == i {
                if case .ok(let h, let size) = results[j], h == sourceHash, size == item.size {
                    match = URL(fileURLWithPath: paths[j])
                    break
                }
            }
            if let match {
                d.progress.skippedFiles += 1
                d.progress.doneFiles += 1
                d.progress.doneBytes += item.size
                d.progress.verifiedBytes += item.size
                record(d, item.rel, FileRecord(destRel: d.destRel(match), hash: sourceHash, size: item.size,
                                               mtimeSec: item.mtime.tv_sec, mtimeNsec: item.mtime.tv_nsec, state: .verified))
            } else if let free {
                writers.append((d, free, free != d.url(for: item)))
            } else {
                d.problems.append((item.rel, "there are already too many files with that name."))
            }
        }
        return writers
    }

    /// "A001.MOV" → "A001 (2).MOV", "A001_CARD" → "A001_CARD (2)".
    static func numbered(_ url: URL, _ n: Int) -> URL {
        let name = url.lastPathComponent as NSString
        let ext = name.pathExtension
        let stem = ext.isEmpty ? name as String : name.deletingPathExtension
        let newName = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
        return url.deletingLastPathComponent().appendingPathComponent(newName)
    }

    static func resolveRoot(folder: URL, name: String, conflict: CopyConflict) -> URL {
        let root = folder.appendingPathComponent(name)
        guard conflict == .newFolder else { return root }
        var candidate = root
        var n = 2
        var st = stat()
        while lstat(candidate.path, &st) == 0 {
            candidate = numbered(root, n)
            n += 1
        }
        return candidate
    }

    // MARK: Writing

    private func makeFolder(_ url: URL) throws {
        var st = stat()
        if lstat(url.path, &st) == 0 {
            if st.isDirectory { return }
            throw CopyError(message: "A file called “\(url.lastPathComponent)” is in the way where a folder should go.")
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw CopyError(message: "Couldn't make the folder “\(url.lastPathComponent)”: \(error.localizedDescription)")
        }
    }

    private func copyLink(_ item: SourceItem, to d: Dest) {
        let dest = d.url(for: item)
        var st = stat()
        guard lstat(dest.path, &st) != 0,
              let target = try? FileManager.default.destinationOfSymbolicLink(atPath: sourceURL(for: item).path) else { return }
        _ = symlink(target, dest.path)
    }

    private final class Writer {
        let dest: Dest
        let final: URL
        let partial: String
        let renamed: Bool
        var fd: Int32 = -1
        var written: Int64 = 0
        /// This file couldn't be written here (the destination may carry on with other files).
        var failed = false
        init(dest: Dest, final: URL, renamed: Bool) {
            self.dest = dest
            self.final = final
            self.partial = final.path + CopyRun.partialSuffix
            self.renamed = renamed
        }
    }

    /// Takes away a writer that stopped part-way: deletes its partial file and
    /// removes its half-written bytes from the progress.
    private func discard(_ w: Writer) {
        if w.fd >= 0 { close(w.fd) }
        w.fd = -1
        unlink(w.partial)
        w.dest.progress.doneBytes -= w.written
        w.dest.progress.copiedBytes -= w.written
        w.written = 0
    }

    private func copyFile(_ item: SourceItem, to targets: [(Dest, URL, Bool)], buffer: UnsafeMutableRawPointer) {
        let srcPath = sourceURL(for: item).path
        let src = open(srcPath, O_RDONLY)
        guard src >= 0 else {
            sourceReadFailed(item, errno: errno, for: targets.map(\.0))
            return
        }
        defer { close(src) }
        _ = fcntl(src, F_NOCACHE, 1)

        var writers: [Writer] = []
        for (d, url, renamed) in targets {
            let w = Writer(dest: d, final: url, renamed: renamed)
            w.fd = open(w.partial, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            if w.fd < 0 {
                writeFailed(d, errno, item, url)
                continue
            }
            _ = fcntl(w.fd, F_NOCACHE, 1)
            d.progress.currentFile = item.rel.isEmpty ? url.lastPathComponent : item.rel
            writers.append(w)
        }

        let fds = UnsafeMutableBufferPointer<Int32>.allocate(capacity: writers.count + 1)
        let errs = UnsafeMutableBufferPointer<Int32>.allocate(capacity: writers.count + 1)
        let hasher = UnsafeMutablePointer<XXHash64>.allocate(capacity: 1)
        hasher.initialize(to: XXHash64())
        defer { fds.deallocate(); errs.deallocate(); hasher.deinitialize(count: 1); hasher.deallocate() }
        var totalRead: Int64 = 0

        while true {
            // Pause requests take effect here, between chunks.
            for w in writers where isStopped(w.dest.id) {
                discard(w)
                end(w.dest, .stopped)
            }
            writers.removeAll { $0.dest.ended }
            if writers.isEmpty { return }

            let n = Self.readFully(src, buffer, Self.chunkSize)
            if n < 0 {
                let err = errno
                for w in writers { discard(w) }
                sourceReadFailed(item, errno: err, for: writers.map(\.dest))
                return
            }
            if n == 0 { break }
            totalRead += Int64(n)

            for (i, w) in writers.enumerated() { fds[i] = w.fd; errs[i] = 0 }
            let count = writers.count
            let fdsBase = fds.baseAddress!, errsBase = errs.baseAddress!
            // Every destination writes the same chunk at the same time, while one more
            // thread adds it to the checksum. The chunk was read once for all of them.
            DispatchQueue.concurrentPerform(iterations: count + 1) { i in
                if i == count {
                    hasher.pointee.update(UnsafeRawPointer(buffer), count: n)
                } else {
                    errsBase[i] = Self.writeFully(fdsBase[i], buffer, n)
                }
            }
            for (i, w) in writers.enumerated() {
                if errs[i] != 0 {
                    discard(w)
                    w.failed = true
                    writeFailed(w.dest, errs[i], item, w.final)
                } else {
                    w.written += Int64(n)
                    w.dest.progress.doneBytes += Int64(n)
                    w.dest.progress.copiedBytes += Int64(n)
                    w.dest.progress.workBytes += Int64(n)
                }
            }
            writers.removeAll { $0.dest.ended || $0.failed }
            postProgress()
        }

        // The source changed size while it was being read: don't trust this copy.
        if totalRead != item.size {
            for w in writers { discard(w) }
            sourceReadFailed(item, errno: EAGAIN, changed: true, for: writers.map(\.dest))
            return
        }
        let hash = hasher.pointee.digest()

        // The whole file is written: close, copy its details, then give it its real name.
        for w in writers {
            let d = w.dest
            // Make sure every byte has reached the disk before the file gets its real name.
            // (Some network servers don't support this; that's not an error.)
            var err: Int32 = 0
            if fsync(w.fd) != 0, errno != ENOTSUP, errno != EINVAL { err = errno }
            if close(w.fd) != 0, err == 0 { err = errno }
            w.fd = -1
            if err != 0 {
                discard(w)
                writeFailed(d, err, item, w.final)
                continue
            }
            _ = copyfile(srcPath, w.partial, nil, copyfile_flags_t(COPYFILE_XATTR))
            _ = chmod(w.partial, item.mode & 0o777)
            Self.setTimes(w.partial, item)
            if rename(w.partial, w.final.path) != 0 {
                let err = errno
                discard(w)
                writeFailed(d, err, item, w.final)
                continue
            }
            d.lastWritten = w.final.path
            // A damaged copy written again was already counted when it was first copied.
            if d.files[item.rel]?.state != .damaged {
                d.progress.copiedFiles += 1
                if w.renamed { d.progress.renamedFiles += 1 }
            }
            d.progress.doneFiles += 1
            record(d, item.rel, FileRecord(destRel: d.destRel(w.final), hash: hash, size: totalRead,
                                           mtimeSec: item.mtime.tv_sec, mtimeNsec: item.mtime.tv_nsec, state: .copied))
        }
    }

    /// A file couldn't be written. Problems with just this file (too big for the disk's format,
    /// a name the disk can't store) are noted and copying carries on; problems with the whole
    /// destination (full, pulled out, read-only) end it.
    private func writeFailed(_ d: Dest, _ err: Int32, _ item: SourceItem, _ url: URL) {
        let name = url.lastPathComponent
        switch err {
        case EFBIG:
            d.problems.append((item.rel, "it's too big for the disk's format (FAT32 disks can't hold files of 4 GB or more)."))
        case ENAMETOOLONG:
            d.problems.append((item.rel, "its name is too long for that disk."))
        case EINVAL, EILSEQ:
            d.problems.append((item.rel, "that disk can't store a file with this name (it may contain characters like : or ?)."))
        case ENOSPC, EDQUOT:
            fail(d, .full, "\(d.spec.displayName) is full. Free up space, then click Retry.")
        default:
            if Self.isGoneError(err) && Self.waitUntilGone(d.spec.folder) {
                fail(d, .destinationGone, "\(d.spec.displayName) was disconnected while copying “\(name)”.")
            } else {
                fail(d, .other, Self.writeMessage(err, d.spec.displayName, name))
            }
        }
    }

    /// A source file couldn't be read. If the whole source has gone (card pulled out, server
    /// dropped), every destination stops. Otherwise just this file is noted for the destinations
    /// that wanted it, and copying carries on with the rest.
    private func sourceReadFailed(_ item: SourceItem, errno err: Int32, changed: Bool = false, for wanted: [Dest]) {
        if access(source.path, F_OK) != 0 || (!changed && Self.isGoneError(err) && Self.waitUntilGone(source)) {
            for d in dests where !d.ended {
                fail(d, .sourceGone, "The source “\(sourceName)” was disconnected while copying.")
            }
            return
        }
        let reason: String
        if changed {
            reason = "it changed while it was being copied."
        } else if err == EACCES || err == EPERM {
            reason = "Siphonophore isn't allowed to read it."
        } else if err == ENOENT {
            reason = "it was deleted from the source while copying."
        } else {
            reason = "it couldn't be read from the source (\(String(cString: strerror(err))))."
        }
        for d in wanted where !d.ended { d.problems.append((item.rel, reason)) }
    }

    /// Errors that mean a disk or server may have gone away.
    static func isGoneError(_ err: Int32) -> Bool {
        [EIO, ENXIO, ENODEV, ENOENT, ESTALE, ENETDOWN, ENETUNREACH, ENETRESET, ECONNRESET, ECONNABORTED,
         EHOSTDOWN, EHOSTUNREACH, ETIMEDOUT, ENOTCONN, EBADF, EAUTH].contains(err)
    }

    /// After an error that may mean "disk pulled out": macOS takes a moment to notice the disk
    /// has gone, so wait up to 3 seconds for its folder to disappear. True if it has gone.
    static func waitUntilGone(_ url: URL) -> Bool {
        for _ in 0..<12 {
            if access(url.path, F_OK) != 0 { return true }
            usleep(250_000)
        }
        return access(url.path, F_OK) != 0
    }

    // MARK: Verifying

    /// Reads back every copy that hasn't been verified yet, all destinations at the same time.
    private func verifyAll() {
        let active = dests.filter { !$0.ended }
        guard !active.isEmpty else { return }
        statsLock.withLock {
            for d in active {
                d.progress.verifying = true
                d.progress.currentFile = nil
            }
        }
        postProgress(force: true)

        // Ask each drive to empty its own write cache onto the disk before reading back.
        for d in active {
            guard let path = d.lastWritten else { continue }
            let fd = open(path, O_RDONLY)
            if fd >= 0 {
                _ = fcntl(fd, F_FULLFSYNC)
                close(fd)
            }
        }

        let group = DispatchGroup()
        for d in active {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                d.verifyResult = self.verify(d)
                group.leave()
            }
        }
        while group.wait(timeout: .now() + 0.25) == .timedOut {
            postProgress(force: true)
        }
        postProgress(force: true)
    }

    /// Runs on its own thread, one per destination. Only touches its own `Dest`
    /// (progress numbers under `statsLock`, since `postProgress` reads them).
    private func verify(_ d: Dest) -> VerifyResult {
        let todo = d.files.filter { $0.value.state == .copied }.sorted { $0.key < $1.key }
        var damaged: [(rel: String, destRel: String)] = []
        for (rel, rec) in todo {
            if isStopped(d.id) { return .stopped }
            let path = d.url(destRel: rec.destRel).path
            statsLock.withLock { d.progress.currentFile = rec.destRel }
            let good: Bool
            switch d.spec.verify {
            case .quick:
                var st = stat()
                if lstat(path, &st) == 0 {
                    good = st.isRegular && Int64(st.st_size) == rec.size
                } else if errno == ENOENT {
                    good = false
                } else {
                    return readBackFailed(d, errno, rec.destRel)
                }
            case .full:
                var counted: Int64 = 0
                let result = Self.hashFile(path, shouldStop: { self.isStopped(d.id) }) { n in
                    counted += Int64(n)
                    self.statsLock.withLock {
                        d.progress.verifiedBytes += Int64(n)
                        d.progress.workBytes += Int64(n)
                    }
                }
                // Count the file by its real size, however much of it was read.
                statsLock.withLock { d.progress.verifiedBytes -= counted }
                switch result {
                case .stopped:
                    return .stopped
                case .failed(let err) where err == ENOENT:
                    good = false
                case .failed(let err):
                    return readBackFailed(d, err, rec.destRel)
                case .ok(let hash, let size):
                    good = hash == rec.hash && size == rec.size
                }
            }
            if !good && access(d.spec.folder.path, F_OK) != 0 {
                // "Missing" because the whole disk has gone, not because the copy is damaged.
                return .failed(CopyFailure(kind: .destinationGone, message: "\(d.spec.displayName) was disconnected while checking the copies."))
            }
            statsLock.withLock { d.progress.verifiedBytes += rec.size }
            var updated = rec
            updated.state = good ? .verified : .damaged
            record(d, rel, updated)
            if !good {
                damaged.append((rel, rec.destRel))
                statsLock.withLock {
                    d.progress.doneFiles -= 1
                    d.progress.doneBytes -= rec.size
                }
            }
        }
        statsLock.withLock { d.progress.currentFile = nil }
        return damaged.isEmpty ? .ok : .damaged(damaged)
    }

    private func readBackFailed(_ d: Dest, _ err: Int32, _ destRel: String) -> VerifyResult {
        if Self.isGoneError(err) && Self.waitUntilGone(d.spec.folder) {
            return .failed(CopyFailure(kind: .destinationGone, message: "\(d.spec.displayName) was disconnected while checking the copies."))
        }
        return .failed(CopyFailure(kind: .other, message: Self.readBackMessage(err, d.spec.displayName, destRel)))
    }

    // MARK: Checksum lists

    private func saveMHL(_ d: Dest, onDestination: Bool) -> (URL?, String?) {
        let entries = d.files.values.filter { $0.state == .verified }.map {
            MHLEntry(path: $0.destRel, size: $0.size, modified: $0.modified, hash: $0.hash)
        }
        let now = Date()
        var warnings: [String] = []
        var log: URL?
        do {
            log = try MHL.saveLog(entries, source: sourceName, destination: d.spec.displayName, created: now)
        } catch {
            warnings.append("couldn't save the checksum list in the log folder (\(error.localizedDescription))")
        }
        if onDestination {
            do {
                _ = try MHL.saveOnDestination(entries, root: d.root, created: now)
            } catch {
                warnings.append("couldn't save the MHL on \(d.spec.displayName) (\(error.localizedDescription))")
            }
        }
        return (log, warnings.isEmpty ? nil : warnings.joined(separator: "; "))
    }

    // MARK: Low-level helpers

    enum HashResult {
        case ok(UInt64, size: Int64)
        case stopped
        case failed(Int32)
    }

    /// Reads a whole file (bypassing the Mac's cache, so a copy is really read from its disk)
    /// and works out its xxHash64. `onBytes` is called after each piece.
    static func hashFile(_ path: String, shouldStop: () -> Bool, onBytes: (Int) -> Void) -> HashResult {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return .failed(errno) }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        let size = 4 * 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16_384)
        defer { buffer.deallocate() }
        var hasher = XXHash64()
        var total: Int64 = 0
        while true {
            if shouldStop() { return .stopped }
            let n = readFully(fd, buffer, size)
            if n < 0 { return .failed(errno) }
            if n == 0 { break }
            hasher.update(UnsafeRawPointer(buffer), count: n)
            total += Int64(n)
            onBytes(n)
        }
        return .ok(hasher.digest(), size: total)
    }

    /// Deletes "*.siphon-partial" files (only those) inside a copy folder: half-written files
    /// left behind when a disk was pulled out or the app was stopped. Returns how many.
    @discardableResult
    static func removeLeftoverPartials(root: URL, isFile: Bool) -> Int {
        var removed = 0
        func remove(_ path: String) {
            var st = stat()
            if lstat(path, &st) == 0, st.isRegular, unlink(path) == 0 { removed += 1 }
        }
        if isFile {
            remove(root.path + partialSuffix)
            return removed
        }
        var st = stat()
        guard lstat(root.path, &st) == 0, st.isDirectory,
              let walker = FileManager.default.enumerator(atPath: root.path) else { return 0 }
        while let rel = walker.nextObject() as? String {
            if rel.hasSuffix(partialSuffix) { remove((root.path as NSString).appendingPathComponent(rel)) }
        }
        return removed
    }

    /// Free space on the disk holding `folder` (nil if it can't be told).
    static func freeSpace(_ folder: URL) -> Int64? {
        var fs = statfs()
        guard statfs(folder.path, &fs) == 0 else { return nil }
        let free = Int64(fs.f_bavail) * Int64(fs.f_bsize)
        return free > 0 ? free : nil
    }

    static func bytesText(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    /// The one true path of something that exists (e.g. /tmp → /private/tmp).
    static func realPath(_ url: URL) -> String {
        guard let p = realpath(url.path, nil) else { return url.standardizedFileURL.path }
        defer { free(p) }
        return String(cString: p)
    }

    private static func readFully(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ size: Int) -> Int {
        var total = 0
        while total < size {
            let r = read(fd, buf + total, size - total)
            if r < 0 {
                if errno == EINTR { continue }
                return -1
            }
            if r == 0 { break }
            total += r
        }
        return total
    }

    /// Returns 0 on success, or the error number.
    private static func writeFully(_ fd: Int32, _ buf: UnsafeRawPointer, _ size: Int) -> Int32 {
        var total = 0
        while total < size {
            let w = write(fd, buf + total, size - total)
            if w < 0 {
                if errno == EINTR { continue }
                return errno
            }
            total += w
        }
        return 0
    }

    static func setTimes(_ path: String, _ item: SourceItem) {
        var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW)), item.mtime]
        _ = utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW)
        let created = Date(timeIntervalSince1970: Double(item.birthtime.tv_sec) + Double(item.birthtime.tv_nsec) / 1e9)
        try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: path)
    }

    static func writeMessage(_ err: Int32, _ destName: String, _ fileName: String) -> String {
        switch err {
        case ENOSPC, EDQUOT:
            return "\(destName) is full. Free up space, then click Retry."
        case EIO, ENXIO, ENODEV, ENOENT, ESTALE, ENETDOWN, ENETUNREACH, EHOSTDOWN, EHOSTUNREACH, ETIMEDOUT:
            return "\(destName) stopped responding while writing “\(fileName)”. Is it still connected?"
        case EACCES, EPERM, EROFS:
            return "Siphonophore isn't allowed to write to \(destName) (it may be read-only)."
        default:
            return "Couldn't write “\(fileName)” to \(destName): \(String(cString: strerror(err)))."
        }
    }

    static func readBackMessage(_ err: Int32, _ destName: String, _ fileName: String) -> String {
        switch err {
        case EIO, ENXIO, ENODEV, ESTALE, ENETDOWN, ENETUNREACH, EHOSTDOWN, EHOSTUNREACH, ETIMEDOUT:
            return "\(destName) stopped responding while checking “\(fileName)”. Is it still connected?"
        default:
            return "Couldn't read “\(fileName)” back from \(destName) to check it: \(String(cString: strerror(err)))."
        }
    }
}

extension SourceScanner {
    /// Dates of the source folder itself, so the copy's top folder can match.
    static func rootTimes(_ root: URL) throws -> SourceItem {
        var st = stat()
        guard lstat(root.path, &st) == 0 else { throw CopyError(message: "gone") }
        return SourceItem(rel: "", kind: .folder, size: 0, mode: st.st_mode, mtime: st.st_mtimespec, birthtime: st.st_birthtimespec)
    }
}

extension stat {
    var isRegular: Bool { (st_mode & S_IFMT) == S_IFREG }
    var isDirectory: Bool { (st_mode & S_IFMT) == S_IFDIR }
    var isLink: Bool { (st_mode & S_IFMT) == S_IFLNK }
}
