import SwiftUI

// History: every transfer that was verified, failed or cancelled, kept until the
// user clicks Clear History. Each entry is a snapshot of its card (with its checksum list, MHL).
// File: ~/Library/Application Support/Siphonophore/History.json (written atomically).
// Clearing History only clears this list: the MHL files in the log folder are kept.

struct SavedHistory: Codable {
    var version = 1
    /// Newest first.
    var entries: [TransferJob]
}

enum HistoryStore {
    /// Self-tests use SIPHON_HISTORY_FILE. Other self-tests (SIPHON_SNAPSHOT without it)
    /// don't save or load anything, so they never touch the real history.
    static var fileURL: URL? {
        let env = ProcessInfo.processInfo.environment
        if let test = env["SIPHON_HISTORY_FILE"] { return URL(fileURLWithPath: test) }
        if env["SIPHON_SNAPSHOT"] != nil { return nil }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Siphonophore/History.json")
    }

    private static let writer = DispatchQueue(label: "Siphonophore history saver", qos: .userInitiated)

    /// The saved history. If the file can't be read it's renamed (so it isn't lost) and
    /// `keptAs` says what it's called now.
    static func load() -> (entries: [TransferJob], keptAs: String?) {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return ([], nil) }
        do {
            return (try JSONDecoder().decode(SavedHistory.self, from: data).entries, nil)
        } catch {
            let kept = url.deletingLastPathComponent()
                .appendingPathComponent("History-unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: url, to: kept)
            return ([], kept.lastPathComponent)
        }
    }

    static func save(_ entries: [TransferJob], now: Bool = false) {
        guard let url = fileURL else { return }
        let work = {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(SavedHistory(entries: entries)).write(to: url, options: .atomic)
            } catch {
                NSLog("Siphonophore: couldn't save the history: \(error.localizedDescription)")
            }
        }
        if now { writer.sync(execute: work) } else { writer.async(execute: work) }
    }

    /// Waits until every save asked for so far is written (used when quitting).
    static func flush() { writer.sync {} }
}

extension TransferJob {
    /// "Took 12 min" (from first start to the end, pauses included).
    var durationText: String? {
        guard let start = startedAt, let end = endedAt, end > start else { return nil }
        return end.timeIntervalSince(start).durationText
    }

    /// What History shows under the names.
    var historyDetail: String {
        switch status {
        case .failed: return failure?.message ?? "Something went wrong."
        default: return detail
        }
    }
}

// MARK: - View

enum HistoryFilter: String, CaseIterable, Identifiable {
    case all, verified, problems
    var id: Self { self }
    var title: String {
        switch self {
        case .all: "All"
        case .verified: "Verified"
        case .problems: "Failed or Cancelled"
        }
    }
}

struct HistoryView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var filter: HistoryFilter = .all
    @State private var confirmClear = false

    var body: some View {
        let shown = filtered
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("History")
                        .font(.title3.weight(.semibold))
                    Text(summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Clear History…") { confirmClear = true }
                    .disabled(model.history.isEmpty)
                    .help("Empty this list (the checksum lists in the log folder are kept)")
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 10)

            if !model.history.isEmpty {
                HStack(spacing: 10) {
                    Picker("Show", selection: $filter) {
                        ForEach(HistoryFilter.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Search names", text: $search)
                            .textFieldStyle(.plain)
                        if !search.isEmpty {
                            Button {
                                search = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .help("Clear the search")
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(width: 220)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.cardStroke))
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 8)
            }

            if model.history.isEmpty {
                ContentUnavailableView("No history yet", systemImage: "clock.arrow.circlepath",
                                       description: Text("Every transfer that is verified, fails or is cancelled is listed here, with its checksum list, until you clear it."))
                    .frame(maxHeight: .infinity)
            } else if shown.isEmpty {
                ContentUnavailableView.search(text: search)
                    .frame(maxHeight: .infinity)
            } else {
                List {
                    ForEach(days(shown), id: \.day) { group in
                        Section {
                            ForEach(group.entries) { entry in
                                HistoryRow(entry: entry)
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.clear)
                                    .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                            }
                        } header: {
                            Text(dayTitle(group.day))
                                .font(.caption.weight(.bold))
                                .tracking(0.6)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 4)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .alert("Clear History?", isPresented: $confirmClear) {
            Button("Clear History", role: .destructive) { model.clearHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This empties the list. Nothing on your disks is touched, and the checksum lists (MHL) stay in the log folder.")
        }
    }

    private var filtered: [TransferJob] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return model.history.filter { entry in
            switch filter {
            case .all: break
            case .verified: guard entry.status == .verified else { return false }
            case .problems: guard entry.status != .verified else { return false }
            }
            guard !q.isEmpty else { return true }
            return [entry.sourceName, entry.destinationName, entry.destinationPath, entry.sourceKey ?? ""]
                .contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    private var summary: String {
        let n = model.history.count
        let failed = model.history.filter { $0.status == .failed }.count
        var parts = ["\(n) transfer\(n == 1 ? "" : "s")"]
        if failed > 0 { parts.append("\(failed) failed") }
        return parts.joined(separator: " · ") + " · kept until you clear it · double-click to show in Finder"
    }

    private func days(_ entries: [TransferJob]) -> [(day: Date, entries: [TransferJob])] {
        let cal = Calendar.current
        var result: [(day: Date, entries: [TransferJob])] = []
        for entry in entries {
            let day = cal.startOfDay(for: entry.endedAt ?? .distantPast)
            if result.last?.day == day { result[result.count - 1].entries.append(entry) } else { result.append((day, [entry])) }
        }
        return result
    }

    private func dayTitle(_ day: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(day) { return "TODAY" }
        if cal.isDateInYesterday(day) { return "YESTERDAY" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.wide).year()).uppercased()
    }
}

struct HistoryRow: View {
    @Environment(AppModel.self) private var model
    let entry: TransferJob
    @State private var hover = false

    var body: some View {
        HStack(spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: entry.sourceSymbol)
                    .font(.system(size: 24))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                Image(systemName: entry.status.symbol)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white, entry.status.color)
                    .background(Circle().fill(Theme.content).padding(1))
                    .offset(x: 4, y: 3)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Text(entry.sourceName)
                        .font(.system(size: 13, weight: .semibold))
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(entry.mode.color)
                    Text(entry.destinationName)
                        .font(.system(size: 13, weight: .semibold))
                    if entry.mode == .move {
                        Text("MOVE")
                            .font(.system(size: 9, weight: .heavy))
                            .tracking(0.6)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Theme.move))
                    }
                    Spacer(minLength: 12)
                    Text(timeText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                HStack(spacing: 8) {
                    Text(entry.status.label.uppercased())
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(entry.status.color)
                        .fixedSize()
                    Text(entry.historyDetail)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(entry.status == .failed ? AnyShapeStyle(entry.status.color) : AnyShapeStyle(.secondary))
                        .lineLimit(2)
                        .help(entry.historyDetail)
                }
                if let line = entry.sourceLine {
                    Label(line.text, systemImage: line.symbol)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.move)
                        .lineLimit(1)
                        .help(line.text)
                }
                Text(entry.destinationPath)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .help(entry.destinationPath)
            }

            HStack(spacing: 6) {
                if entry.mhlPath != nil {
                    CircleIconButton(symbol: "list.bullet.rectangle", help: "Show the checksum list (MHL) in Finder") {
                        model.showMHL(entry)
                    }
                }
                CircleIconButton(symbol: "folder", help: "Show the copy in Finder") {
                    model.showInFinder(entry)
                }
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .background(RoundedRectangle(cornerRadius: 11).fill(hover ? Theme.cardHover : Theme.card))
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(entry.status == .failed ? entry.status.color.opacity(0.45) : Theme.cardStroke)
        )
        .onHover { hover = $0 }
        .contentShape(RoundedRectangle(cornerRadius: 11))
        .onTapGesture(count: 2) { model.showInFinder(entry) }
        .contextMenu {
            Button("Show Destination in Finder") { model.showInFinder(entry) }
            Button("Show Source in Finder") { model.showInFinder(entry, source: true) }
                .disabled(entry.sourceKey == nil)
            if entry.mhlPath != nil {
                Button("Show Checksum List (MHL)") { model.showMHL(entry) }
            }
            Divider()
            Button("Remove from History") { model.removeFromHistory(entry.id) }
        }
    }

    /// "10:42 – 11:05 · took 23 min"
    private var timeText: String {
        guard let end = entry.endedAt else { return "" }
        var text = end.formatted(date: .omitted, time: .shortened)
        if let start = entry.startedAt, start < end {
            let from = start.formatted(date: .omitted, time: .shortened)
            if from != text { text = from + " – " + text }
        }
        if let took = entry.durationText { text += " · took \(took)" }
        return text
    }
}
