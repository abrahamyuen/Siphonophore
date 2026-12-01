import SwiftUI

struct TransfersView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Transfer Queue")
                        .font(.title3.weight(.semibold))
                    Text(summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !model.queueRunning && model.startableCount > 0 {
                    Label("Ready to start", systemImage: "play.circle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Theme.accent)
                        .fixedSize()
                        .help("Click Start All in the toolbar to begin copying")
                }
                Button("Clear Finished") { model.clearFinished() }
                    .disabled(!model.jobs.contains { $0.status.isDone })
                    .help("Remove verified and cancelled transfers from the list (nothing on disk is touched)")
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 10)

            if model.jobs.isEmpty {
                ContentUnavailableView("No transfers yet", systemImage: "tray",
                                       description: Text("Add sources and destinations, then click Add to Queue."))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List {
                        // The row key changes when a card grows or shrinks (error + buttons, MOVE line),
                        // so the list measures its height again instead of cutting it off.
                        ForEach(model.jobs, id: \.rowKey) { job in
                            JobCard(job: job)
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12))
                        }
                        .onMove { model.moveJobs(from: $0, to: $1) }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    // When the top card changes size (e.g. it fails and shows its choices), the list
                    // would otherwise keep its scroll spot and hide that card's top part.
                    .onChange(of: model.jobs.map(\.rowKey)) { old, new in
                        guard let top = new.first, top != old.first else { return }
                        DispatchQueue.main.async { proxy.scrollTo(top, anchor: .top) }
                    }
                }
            }
        }
    }

    private var summary: String {
        let running = model.jobs.filter { $0.status.isActive }.count
        let failed = model.jobs.filter { $0.status == .failed }.count
        var parts = ["\(model.jobs.count) transfer\(model.jobs.count == 1 ? "" : "s")"]
        if running > 0 { parts.append("\(running) running") }
        if failed > 0 { parts.append("\(failed) failed") }
        return parts.joined(separator: " · ") + " · drag to reorder · double-click to show in Finder"
    }
}

extension TransferJob {
    var rowKey: String { "\(id.uuidString)|\(status == .failed ? "f" : "")\(failure?.canSkip == true ? "s" : "")\(sourceLine == nil ? "" : "m")" }
}

struct JobCard: View {
    @Environment(AppModel.self) private var model
    let job: TransferJob
    @State private var hover = false

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tertiary)
                .opacity(hover ? 1 : 0.5)
                .help("Drag to reorder")

            ZStack(alignment: .bottomTrailing) {
                Image(systemName: job.sourceSymbol)
                    .font(.system(size: 26))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 38, height: 38)
                Image(systemName: job.status.symbol)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white, job.status.color)
                    .background(Circle().fill(Theme.content).padding(1))
                    .offset(x: 4, y: 3)
            }

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Text(job.sourceName)
                        .font(.system(size: 13, weight: .semibold))
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(job.mode.color)
                    Text(job.destinationName)
                        .font(.system(size: 13, weight: .semibold))
                    if job.mode == .move {
                        Text("MOVE")
                            .font(.system(size: 9, weight: .heavy))
                            .tracking(0.6)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Theme.move))
                    }
                    Spacer(minLength: 12)
                    Text(job.destinationPath)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help(job.destinationPath)
                }
                SlimBar(value: job.progress, color: job.status.color)
                HStack(spacing: 8) {
                    Text(job.status.label.uppercased())
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(job.status.color)
                        .fixedSize()
                    if job.status != .failed {
                        Text(job.detail)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(job.status.isActive ? (job.copy.currentFile.map { "\(job.status == .copying ? "Copying" : "Checking") \($0)" } ?? job.detail) : job.detail)
                    }
                    Spacer()
                    if job.status != .queued {
                        Text("\(Int((job.progress * 100).rounded(.down)))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if job.status == .failed {
                    FailureChoices(job: job)
                }
                if let line = job.sourceLine {
                    Label(line.text, systemImage: line.symbol)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.move)
                        .lineLimit(1)
                        .help(line.text)
                }
            }

            HStack(spacing: 6) {
                primaryButton
                CircleIconButton(symbol: "xmark", help: "Remove from queue") {
                    model.removeJob(job.id)
                }
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .background(RoundedRectangle(cornerRadius: 11).fill(hover ? Theme.cardHover : Theme.card))
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(job.status == .failed ? job.status.color.opacity(0.5)
                              : job.mode == .move ? Theme.move.opacity(0.35) : Theme.cardStroke)
        )
        .onHover { hover = $0 }
        .contentShape(RoundedRectangle(cornerRadius: 11))
        .onTapGesture(count: 2) { model.showInFinder(job) }
        .contextMenu {
            Button("Show Destination in Finder") { model.showInFinder(job) }
            Button("Show Source in Finder") { model.showInFinder(job, source: true) }
                .disabled(job.sourceKey == nil)
            if job.mhlPath != nil {
                Button("Show Checksum List (MHL)") { model.showMHL(job) }
            }
            Divider()
            switch job.status {
            case .queued where model.waitsForStart(job): Button("Start") { model.togglePause(job.id) }
            case .copying, .verifying, .queued: Button("Pause") { model.togglePause(job.id) }
            case .paused: Button("Resume") { model.togglePause(job.id) }
            case .failed:
                Button("Retry") { model.retry(job.id) }
                if let failure = job.failure, failure.canSkip {
                    Button("Skip \(failure.files.count == 1 ? "This File" : "These Files")") { model.skip(job.id) }
                }
            case .verified:
                Button("Verify Again") { model.verifyAgain(job.id) }
                    .disabled(!model.canVerifyAgain(job.id))
            case .cancelled:
                EmptyView()
            }
            if !job.status.isDone {
                Button("Cancel Transfer") { model.cancel(job.id) }
            }
            Button("Remove from Queue") { model.removeJob(job.id) }
        }
    }

    @ViewBuilder
    private var primaryButton: some View {
        switch job.status {
        case .queued where model.waitsForStart(job):
            CircleIconButton(symbol: "play.fill", help: "Start this transfer (the others keep waiting for Start All)", tint: Theme.accent) { model.togglePause(job.id) }
        case .copying, .verifying, .queued:
            CircleIconButton(symbol: "pause.fill", help: "Pause this transfer") { model.togglePause(job.id) }
        case .paused:
            CircleIconButton(symbol: "play.fill", help: "Resume this transfer", tint: Theme.accent) { model.togglePause(job.id) }
        case .failed:
            CircleIconButton(symbol: "arrow.clockwise", help: "Retry this transfer", tint: Theme.accent) { model.togglePause(job.id) }
        case .verified, .cancelled:
            Color.clear.frame(width: 24, height: 24)
        }
    }
}

/// Under a failed card: what went wrong, and what can be done about it.
struct FailureChoices: View {
    @Environment(AppModel.self) private var model
    let job: TransferJob

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(job.detail)
                .font(.caption)
                .foregroundStyle(job.status.color)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                Button {
                    model.retry(job.id)
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                }
                .help(job.failure?.isDisconnect == true
                      ? "Try again now (the disk must be connected)"
                      : "Try again. Files already verified aren't copied again.")
                if let failure = job.failure, failure.canSkip {
                    let n = failure.files.count
                    Button {
                        model.skip(job.id)
                    } label: {
                        Label(n == 1 ? "Skip This File" : "Skip \(n) Files", systemImage: "forward")
                    }
                    .help("Leave \(n == 1 ? "this file" : "these files") out and finish the transfer. \(n == 1 ? "It isn't" : "They aren't") copied, listed in the MHL, or deleted by MOVE.")
                }
                Button {
                    model.cancel(job.id)
                } label: {
                    Label("Cancel Transfer", systemImage: "xmark")
                }
                .help("Stop this transfer for good. What's already copied stays on the destination.")
            }
            .controlSize(.small)
            .labelStyle(.titleAndIcon)
        }
    }
}
