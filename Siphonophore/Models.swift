import SwiftUI
import CoreTransferable

// MARK: - Disks

enum DiskKind: String, Codable {
    case internalDisk, external, network, folder, file
}

/// A mounted disk (volume): internal drive, external drive, card, or network share.
/// Also used for a single folder or file chosen as a source or destination.
struct Volume: Identifiable, Hashable {
    let id: String          // the disk's path, e.g. "/Volumes/A001"
    let url: URL
    var name: String
    var totalBytes: Int64
    var availableBytes: Int64
    var kind: DiskKind
    var canEject: Bool

    var symbol: String {
        switch kind {
        case .internalDisk: "internaldrive.fill"
        case .external: "externaldrive.fill"
        case .network: "server.rack"
        case .folder: "folder.fill"
        case .file: "doc.fill"
        }
    }

    var isDisk: Bool { kind != .folder && kind != .file }

    var usedBytes: Int64 { Swift.max(0, totalBytes - availableBytes) }
    /// Where this item lives, e.g. "in Footage on ATF-WRANGLE-05".
    var parentName: String { url.deletingLastPathComponent().lastPathComponent }
    var usedFraction: Double { totalBytes > 0 ? Double(usedBytes) / Double(totalBytes) : 0 }

    static func key(for url: URL) -> String {
        var path = url.standardizedFileURL.resolvingSymlinksInPath().path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    static let resourceKeys: [URLResourceKey] = [
        .isVolumeKey, .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
        .volumeAvailableCapacityForImportantUsageKey, .volumeIsEjectableKey, .volumeIsRemovableKey,
        .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsRootFileSystemKey,
    ]

    /// Returns nil when the URL is not the top of a disk (e.g. a folder or a file).
    init?(url rawURL: URL) {
        let url = rawURL.resolvingSymlinksInPath()
        guard let rv = try? url.resourceValues(forKeys: Set(Self.resourceKeys)), rv.isVolume == true else { return nil }
        self.url = url
        self.id = Self.key(for: url)
        self.name = rv.volumeName ?? url.lastPathComponent
        self.totalBytes = Int64(rv.volumeTotalCapacity ?? 0)
        if let important = rv.volumeAvailableCapacityForImportantUsage, important > 0 {
            self.availableBytes = important
        } else {
            self.availableBytes = Int64(rv.volumeAvailableCapacity ?? 0)
        }
        let isRoot = rv.volumeIsRootFileSystem == true
        let ejectable = rv.volumeIsEjectable == true || rv.volumeIsRemovable == true
        if rv.volumeIsLocal == false {
            kind = .network
        } else if isRoot || (rv.volumeIsInternal == true && !ejectable) {
            kind = .internalDisk
        } else {
            kind = .external
        }
        canEject = !isRoot && kind != .internalDisk
    }

    /// What's remembered about a Sources/Destinations item between launches.
    struct Saved: Codable {
        var role: Role
        var path: String
        var name: String
        var kind: DiskKind
        var canEject: Bool
    }

    func saved(as role: Role) -> Saved {
        Saved(role: role, path: url.path, name: name, kind: kind, canEject: canEject)
    }

    /// A remembered item that isn't connected right now (shown greyed out as "Not connected").
    init(saved: Saved) {
        url = URL(fileURLWithPath: saved.path)
        id = Self.key(for: url)
        name = saved.name
        kind = saved.kind
        canEject = saved.canEject
        totalBytes = 0
        availableBytes = 0
    }

    /// A folder or file (not a whole disk). Files are only allowed when `allowFile` is true.
    init?(itemURL rawURL: URL, allowFile: Bool) {
        let url = rawURL.resolvingSymlinksInPath()
        guard let rv = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .isVolumeKey]),
              rv.isVolume != true else { return nil }
        let isFolder = rv.isDirectory == true
        if !isFolder && !allowFile { return nil }
        self.url = url
        self.id = Self.key(for: url)
        self.name = url.lastPathComponent
        self.kind = isFolder ? .folder : .file
        self.totalBytes = Int64(rv.fileSize ?? 0)
        self.availableBytes = 0
        self.canEject = false
    }
}

enum Role: String, Codable {
    case source, destination

    var title: String { self == .source ? "Sources" : "Destinations" }
    var singular: String { self == .source ? "source" : "destination" }
}

/// What gets dragged around: a disk, either from inside the app (as text)
/// or a disk icon dragged in from Finder (as a file URL).
struct DiskDrop: Transferable {
    static let prefix = "siphonophore-disk:"
    let url: URL

    struct NotADisk: Error {}

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: \.url, importing: { DiskDrop(url: $0) })
        ProxyRepresentation(exporting: { prefix + $0.url.path }, importing: { (text: String) in
            guard text.hasPrefix(prefix) else { throw NotADisk() }
            return DiskDrop(url: URL(fileURLWithPath: String(text.dropFirst(prefix.count))))
        })
    }
}

// MARK: - Transfers

enum TransferMode: String, CaseIterable, Identifiable, Codable {
    case copy, move
    var id: Self { self }

    var title: String { self == .copy ? "COPY" : "MOVE" }
    var symbol: String { self == .copy ? "doc.on.doc.fill" : "arrow.right.doc.on.clipboard" }
    var color: Color { self == .copy ? Theme.accent : Theme.move }
}

enum TransferStatus: String, CaseIterable, Codable {
    case queued, copying, paused, verifying, verified, failed, cancelled

    var label: String {
        switch self {
        case .queued: "Queued"
        case .copying: "Copying"
        case .paused: "Paused"
        case .verifying: "Verifying"
        case .verified: "Verified"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        }
    }

    var symbol: String {
        switch self {
        case .queued: "clock"
        case .copying: "arrow.right.circle.fill"
        case .paused: "pause.circle.fill"
        case .verifying: "magnifyingglass.circle.fill"
        case .verified: "checkmark.seal.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .queued: Color(nsColor: .secondaryLabelColor)
        case .copying: Color(nsColor: .systemBlue)
        case .paused: Color(nsColor: .systemYellow)
        case .verifying: Color(nsColor: .systemTeal)
        case .verified: Color(nsColor: .systemGreen)
        case .failed: Color(nsColor: .systemRed)
        case .cancelled: Color(nsColor: .tertiaryLabelColor)
        }
    }

    /// Something is being read or written right now.
    var isActive: Bool { self == .copying || self == .verifying }
    /// Done, nothing more will happen to it.
    var isFinished: Bool { self == .verified }
    /// Nothing more will happen to it (verified, or cancelled by the user).
    var isDone: Bool { self == .verified || self == .cancelled }
}

/// What happens to a MOVE transfer's source files.
enum SourceCleanup: Equatable, Codable {
    /// Waiting for every copy of this source to be verified.
    case waiting
    /// Every copy is verified; the source is cleared when it's connected again.
    case waitingForSource
    /// Another copy of this source failed, so nothing is deleted.
    case keptAfterFailure
    case deleting
    case deleted(Int)
    /// Some files were deleted, some kept for safety.
    case partly(deleted: Int, kept: Int, reason: String)
    /// Nothing was deleted, and why.
    case refused(String)
}

/// One source copied to one destination: one card in the queue.
struct TransferJob: Identifiable, Codable {
    var id = UUID()
    var sourceName: String
    var sourceSymbol: String
    /// The source's path on this Mac.
    var sourceKey: String?
    /// The name the copy gets on the destination.
    var sourceFolderName: String
    var destinationName: String
    /// Where the copy goes: `<destination>/<source name>`.
    var destinationPath: String
    /// The destination disk or folder the user chose.
    var destinationKey: String?
    var mode: TransferMode
    var conflictRule: ConflictRule
    /// Fixed when the card is added to the queue (MOVE always uses full verification).
    var verification: VerificationMode = .full
    var status: TransferStatus
    /// Size of the source. Exact once `measured` is true.
    var totalBytes: Int64
    var totalFiles = 0
    var measured = false
    var copy = CopyProgress()
    var verifiedBytes: Int64 = 0
    /// Bytes per second, averaged over the last few seconds.
    var speed: Double = 0
    /// Why it failed, and what can be done (Retry / Skip / Cancel).
    var failure: CopyFailure? = nil
    var resumeStatus: TransferStatus? = nil
    var heldByQueue = false
    /// The checksum list (MHL) in the log folder, once verified.
    var mhlPath: String? = nil
    /// Something that went wrong without spoiling the copy (e.g. the MHL couldn't be saved).
    var note: String? = nil
    /// MOVE only: what has happened to the source files.
    var cleanup: SourceCleanup? = nil
    /// The last check was a "Verify Again".
    var checkedAgain = false
    /// When it was added to the queue, first started, and last finished (shown in History).
    var addedAt: Date? = nil
    var startedAt: Date? = nil
    var endedAt: Date? = nil
    /// Its entry in History (a Verify Again gets an entry of its own).
    var historyID: UUID? = nil

    var progress: Double {
        switch status {
        case .verified: return 1
        case .verifying: return totalBytes > 0 ? min(1, Double(verifiedBytes) / Double(totalBytes)) : 0
        default:
            if resumeStatus == .verifying && status == .paused {
                return totalBytes > 0 ? min(1, Double(verifiedBytes) / Double(totalBytes)) : 0
            }
            guard totalBytes > 0 else { return copy.doneFiles > 0 && copy.doneFiles >= totalFiles ? 1 : 0 }
            return min(1, Double(copy.doneBytes) / Double(totalBytes))
        }
    }

    /// MOVE cards: what happened to the source files (shown on its own line).
    var sourceLine: (text: String, symbol: String)? {
        guard mode == .move, let cleanup else { return nil }
        if status == .failed { return ("Source kept: this copy failed", "hand.raised.fill") }
        if status == .cancelled { return ("Source kept: this copy was cancelled", "hand.raised.fill") }
        guard status == .verified else { return nil }
        switch cleanup {
        case .waiting:
            return ("Source kept until every copy is verified", "hourglass")
        case .waitingForSource:
            return ("Every copy is verified · the source is cleared when it's connected again", "hourglass")
        case .keptAfterFailure:
            return ("Source kept: a copy of it failed", "hand.raised.fill")
        case .deleting:
            return ("Deleting source files…", "trash")
        case .deleted(let n):
            return ("Source cleared: \(n) file\(n == 1 ? "" : "s") deleted", "trash")
        case .partly(let d, let k, let reason):
            return ("Source: \(d) file\(d == 1 ? "" : "s") deleted, \(k) kept (\(reason))", "exclamationmark.triangle.fill")
        case .refused(let reason):
            return ("Source kept: \(reason)", "hand.raised.fill")
        }
    }

    private var sizeText: String {
        measured ? "\(totalBytes.bytesText) · \(totalFiles) file\(totalFiles == 1 ? "" : "s")" : "Measuring…"
    }

    var detail: String {
        let pct = Int((progress * 100).rounded(.down))
        switch status {
        case .queued:
            if copy.doneFiles > 0 {
                return "Waiting to continue from \(pct)% · \(copy.doneBytes.bytesText) of \(totalBytes.bytesText)"
            }
            return "\(sizeText) · waiting its turn"
        case .copying:
            guard measured else { return "Looking through the files…" }
            var parts = ["\(copy.doneFiles) of \(totalFiles) files"]
            if speed > 0 {
                parts.append("\(Int64(speed).bytesText)/s")
                let left = Double(max(0, totalBytes - copy.doneBytes)) / speed
                parts.append("\(left.durationText) left")
            } else {
                parts.append("starting…")
            }
            if copy.skippedFiles > 0 { parts.append("\(copy.skippedFiles) already there") }
            return parts.joined(separator: " · ")
        case .paused:
            if resumeStatus == .verifying {
                return "Paused while checking · \(verifiedBytes.bytesText) of \(totalBytes.bytesText) checked"
            }
            return "Paused at \(pct)% · \(copy.doneBytes.bytesText) of \(totalBytes.bytesText)"
        case .verifying:
            guard verification == .full else { return "Checking the sizes of the copies…" }
            var parts = ["Reading the copy back · \(verifiedBytes.bytesText) of \(totalBytes.bytesText)"]
            if speed > 0 {
                parts.append("\(Int64(speed).bytesText)/s")
                let left = Double(max(0, totalBytes - verifiedBytes)) / speed
                parts.append("\(left.durationText) left")
            }
            return parts.joined(separator: " · ")
        case .verified:
            var parts = [sizeText]
            if !checkedAgain {
                if copy.copiedFiles > 0 || copy.skippedFiles == 0 { parts.append("\(copy.copiedFiles) copied") }
                if copy.skippedFiles > 0 { parts.append("\(copy.skippedFiles) skipped as identical") }
                if copy.renamedFiles > 0 { parts.append("\(copy.renamedFiles) saved as “Name (2)”") }
                if copy.leftOut > 0 { parts.append("\(copy.leftOut) left out (skipped by you)") }
            }
            switch verification {
            case .full: parts.append(checkedAgain ? "checked again: every checksum matches" : "every checksum matches")
            case .quick: parts.append("sizes match (quick check)")
            }
            if let note { parts.append(note) }
            return parts.joined(separator: " · ")
        case .failed:
            guard let failure else { return "Something went wrong." }
            guard failure.isDisconnect else { return failure.message }
            let automatic = UserDefaults.standard.string(forKey: "resumeMode") == ResumeMode.automatic.rawValue
            return failure.message + (automatic ? " Plug it back in and it will carry on by itself."
                                                : " Plug it back in to carry on (or click Retry once it's back).")
        case .cancelled:
            return "Cancelled · \(copy.doneFiles) of \(totalFiles) files done · what's copied stays on \(destinationName)"
        }
    }
}
