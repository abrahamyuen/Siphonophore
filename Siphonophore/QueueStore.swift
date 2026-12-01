import Foundation

// Saves the transfer queue between launches, so quitting (or a crash) never loses it.
//
// Everything needed to carry on is saved: each card, the files it has already copied or
// verified (with their checksums, so Verify Again and MOVE's safety rule still work after
// a relaunch), and whether the queue was running.
// File: ~/Library/Application Support/Siphonophore/Queue.json (written atomically, so a
// half-written save can never replace a good one).

/// What's needed to carry on after a pause, failure or relaunch.
struct ResumeInfo: Codable, Sendable {
    var root: URL?
    var base: URL?
    /// Files already copied or verified (and any damaged copies to write again).
    var files: [String: FileRecord] = [:]
    /// Counts from before the pause, so "42 copied" stays right after resuming.
    var earlier = CopyProgress()
    /// A "Verify Again" card: only read the copies back.
    var verifyOnly = false
    /// Files the user chose to leave out (Skip).
    var skip: Set<String> = []
}

/// A verified card: where its copy is and every file's checksum (for Verify Again and MOVE).
struct FinishedCopy: Codable, Sendable {
    let root: URL
    let base: URL
    let files: [String: FileRecord]
}

struct SavedQueue: Codable, Sendable {
    var version = 1
    var jobs: [TransferJob]
    var resume: [UUID: ResumeInfo]
    var finished: [UUID: FinishedCopy]
    /// The queue was running (not paused, not waiting for Start All) when this was saved.
    var queueRunning: Bool
    /// Only these cards were started (their own ▶︎ button); nil = the whole queue.
    var solo: [UUID]? = nil
}

enum QueueStore {
    /// Self-tests use SIPHON_QUEUE_FILE. Other self-tests (SIPHON_SNAPSHOT without it) don't
    /// save or load anything, so they never touch the real queue.
    static var fileURL: URL? {
        let env = ProcessInfo.processInfo.environment
        if let test = env["SIPHON_QUEUE_FILE"] { return URL(fileURLWithPath: test) }
        if env["SIPHON_SNAPSHOT"] != nil { return nil }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Siphonophore/Queue.json")
    }

    private static let writer = DispatchQueue(label: "Siphonophore queue saver", qos: .userInitiated)

    enum LoadResult {
        case none
        case loaded(SavedQueue)
        /// The file couldn't be read; it was renamed so it isn't lost, and the queue starts empty.
        case unreadable(keptAs: String)
    }

    static func load() -> LoadResult {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return .none }
        do {
            return .loaded(try JSONDecoder().decode(SavedQueue.self, from: data))
        } catch {
            let stamp = Int(Date().timeIntervalSince1970)
            let kept = url.deletingLastPathComponent().appendingPathComponent("Queue-unreadable-\(stamp).json")
            try? FileManager.default.moveItem(at: url, to: kept)
            return .unreadable(keptAs: kept.lastPathComponent)
        }
    }

    /// Saves in the background (in order), or right now when the app is quitting.
    static func save(_ queue: SavedQueue, now: Bool = false) {
        guard let url = fileURL else { return }
        let work = {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(queue)
                try data.write(to: url, options: .atomic)
                #if DEBUG
                if ProcessInfo.processInfo.environment["SIPHON_SNAPSHOT"] != nil {
                    print("QUEUE SAVED \(data.count) bytes, \(queue.jobs.count) cards at \(Date().timeIntervalSince1970)")
                }
                #endif
            } catch {
                NSLog("Siphonophore: couldn't save the queue: \(error.localizedDescription)")
            }
        }
        if now { writer.sync(execute: work) } else { writer.async(execute: work) }
    }
}
