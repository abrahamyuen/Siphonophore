import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model

        HStack(spacing: 0) {
            DiskColumn(role: .source)
                .frame(width: 260)
            Divider()
            VStack(spacing: 0) {
                Group {
                    switch model.center {
                    case .disks: DisksView()
                    case .transfers: TransfersView()
                    case .history: HistoryView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                BottomBar()
            }
            .background(Theme.content)
            .overlay {
                if let drag = model.columnDrag {
                    RemoveDropZone(drag: drag)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: model.columnDrag)
            Divider()
            DiskColumn(role: .destination)
                .frame(width: 260)
        }
        .frame(minWidth: 1000, minHeight: 600)
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                Text(toast)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.cardStroke))
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                    .padding(.bottom, 84)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.3), value: model.toast)
        .toolbar {
            ToolbarItem(placement: .principal) {
                CenterSwitch(selection: $model.center, labels: [
                    "Disks",
                    model.unfinishedCount > 0 ? "Transfers (\(model.unfinishedCount))" : "Transfers",
                    "History",
                ])
                .frame(width: 340)
                .help("Disks: everything connected · Transfers: the queue · History: finished transfers")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    model.toggleQueue()
                } label: {
                    Label(model.queueRunning ? "Pause All" : "Start All",
                          systemImage: model.queueRunning ? "pause.fill" : "play.fill")
                }
                .labelStyle(.titleAndIcon)
                .disabled(!model.queueRunning && model.startableCount == 0)
                .help(model.queueRunning ? "Pause every transfer that is copying or waiting"
                      : "Start every waiting or paused transfer")

                SettingsLink {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Settings")
            }
        }
        .modifier(SteadyToolbarBackground())
        .alert(item: $model.alert) { alert in
            Alert(title: Text(alert.title), message: Text(alert.message))
        }
        .alert(model.resumePrompt?.title ?? "", isPresented: Binding(
            get: { model.resumePrompt != nil },
            set: { if !$0 { model.resumePrompt = nil } }
        ), presenting: model.resumePrompt) { _ in
            Button("Carry On") { model.acceptResume() }
            Button("Not Now", role: .cancel) { model.declineResume() }
        } message: { prompt in
            Text(prompt.message)
        }
        .alert("Switch to MOVE?", isPresented: $model.showMoveConfirm) {
            Button("Use MOVE", role: .destructive) { model.confirmMove() }
            Button("Keep COPY", role: .cancel) {}
        } message: {
            Text("MOVE deletes the files from the source disk after every destination copy has been verified. If any copy fails, nothing is deleted.")
        }
    }
}

/// Appears over the centre while something is dragged out of a column.
struct RemoveDropZone: View {
    @Environment(AppModel.self) private var model
    let drag: ColumnDrag
    @State private var targeted = false

    var body: some View {
        let red = Color(nsColor: .systemRed)
        VStack(spacing: 10) {
            Image(systemName: "minus.circle")
                .font(.system(size: 40, weight: .light))
            Text("Drop here to remove “\(drag.volume.name)” from \(drag.role.title)")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            Text("Nothing on the disk is deleted.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(targeted ? red : Color.primary)
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.content.opacity(0.88))
        .background(.ultraThinMaterial)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                .foregroundStyle(targeted ? red : Color.secondary.opacity(0.5))
                .padding(14)
        )
        .animation(.easeOut(duration: 0.12), value: targeted)
        .dropDestination(for: DiskDrop.self) { _, _ in
            model.dropToRemove()
        } isTargeted: { targeted = $0 }
    }
}

/// Bottom of the centre column: COPY/MOVE switch and Add to Queue.
struct BottomBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            if model.mode == .move {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text("MOVE mode: source files are deleted after every destination copy is verified.")
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(Theme.move)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(Theme.move.opacity(0.13))
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(spacing: 14) {
                ModeSwitch()
                Spacer()
                Text(model.queueSummary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button {
                    model.queueTransfers()
                } label: {
                    Label("Add to Queue", systemImage: "plus")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .tint(model.mode.color)
                .controlSize(.large)
                .fixedSize()
                .disabled(!model.canQueue)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .animation(.easeInOut(duration: 0.2), value: model.mode)
    }
}

/// Big, clearly different COPY / MOVE switch.
struct ModeSwitch: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 2) {
            ForEach(TransferMode.allCases) { m in
                let selected = model.mode == m
                Button {
                    model.requestMode(m)
                } label: {
                    Label(m.title, systemImage: m.symbol)
                        .font(.system(size: 12, weight: .heavy))
                        .tracking(0.6)
                        .foregroundStyle(selected ? AnyShapeStyle(Color.white) : AnyShapeStyle(.secondary))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(selected ? m.color : Color.clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(m == .copy ? "COPY: the source is left untouched" : "MOVE: the source is cleared after verification")
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
        .fixedSize()
        .animation(.easeInOut(duration: 0.15), value: model.mode)
    }
}

/// On macOS 26 and later the toolbar band fills in (lighter, with a line under it) whenever the mouse
/// is over it. Keep it the same as the content below at all times, so nothing flickers on hover.
struct SteadyToolbarBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content
        }
    }
}

/// Disks · Transfers · History switch in the toolbar. All segments are the same width, with the
/// same margin all round inside its bubble (like Start All), and no grey hover bar.
struct CenterSwitch: View {
    @Binding var selection: CenterPane
    let labels: [String]
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(CenterPane.allCases.enumerated()), id: \.element) { index, pane in
                let selected = selection == pane
                Text(index < labels.count ? labels[index] : "")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                    .background {
                        if selected {
                            Capsule()
                                .fill(Color.primary.opacity(0.13))
                                .matchedGeometryEffect(id: "pill", in: pill)
                        }
                    }
                    .contentShape(Capsule())
                    .onTapGesture { selection = pane }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { selection = pane }
            }
        }
        .padding(4)
        .background {
            // macOS 26 puts toolbar items in a glass bubble already; older macOS gets a plain track.
            if #unavailable(macOS 26) {
                Capsule().fill(Color.primary.opacity(0.07))
            }
        }
        .animation(.snappy(duration: 0.22), value: selection)
    }
}
