import SwiftUI

// MARK: - Centre: all connected disks

struct DisksView: View {
    @Environment(AppModel.self) private var model

    private let columns = [GridItem(.adaptive(minimum: 170, maximum: 240), spacing: 14)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Connected Disks")
                        .font(.title3.weight(.semibold))
                    Text("Drag a disk onto Sources or Destinations. Double-click to open it in Finder; right-click for more, including Eject.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(model.volumes) { volume in
                        DiskCard(volume: volume)
                    }
                }
            }
            .padding(22)
        }
    }
}

struct DiskCard: View {
    @Environment(AppModel.self) private var model
    let volume: Volume
    @State private var hover = false

    var body: some View {
        let role = model.assignedRole(of: volume)
        VStack(spacing: 10) {
            Image(systemName: volume.symbol)
                .font(.system(size: 38))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(role == nil ? Color.secondary : Theme.accent)
                .frame(height: 50)
            VStack(spacing: 3) {
                Text(volume.name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(volume.availableBytes.bytesText) free of \(volume.totalBytes.bytesText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            SlimBar(value: volume.usedFraction, color: volume.usedFraction > 0.9 ? Color(nsColor: .systemRed) : Color.secondary.opacity(0.7), height: 4)
                .padding(.horizontal, 6)
            RoleBadge(role: role)
        }
        .padding(.horizontal, 12)
        .padding(.top, 18)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(hover ? Theme.cardHover : Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(role == nil ? Theme.cardStroke : Theme.accent.opacity(0.55), lineWidth: role == nil ? 1 : 1.5))
        .overlay(alignment: .topTrailing) {
            EjectingSpinner(volume: volume).padding(8)
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onHover { hover = $0 }
        .onTapGesture(count: 2) { model.openInFinder(volume) }
        .help("Double-click to open in Finder")
        .draggable(DiskDrop.prefix + volume.url.path) {
            DiskDragPreview(volume: volume)
        }
        .contextMenu {
            Button("Add as Source") { model.add([volume.url], to: .source) }
            Button("Add as Destination") { model.add([volume.url], to: .destination) }
            Divider()
            Button("Open in Finder") { model.openInFinder(volume) }
            if volume.canEject {
                Divider()
                Button("Eject “\(volume.name)”") { model.eject(volume) }
            }
        }
    }
}

struct RoleBadge: View {
    let role: Role?

    var body: some View {
        Text(role == .destination ? "DESTINATION" : "SOURCE")
            .font(.system(size: 9, weight: .bold))
            .tracking(0.8)
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(Theme.accent.opacity(0.15)))
            .opacity(role == nil ? 0 : 1)
    }
}

/// Small spinner shown while a disk is being ejected.
struct EjectingSpinner: View {
    @Environment(AppModel.self) private var model
    let volume: Volume

    var body: some View {
        if model.ejecting.contains(volume.id) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 24, height: 24)
                .help("Ejecting…")
        }
    }
}

struct DiskDragPreview: View {
    let volume: Volume

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: volume.symbol)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Theme.accent)
            Text(volume.name).font(.headline)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
    }
}

// MARK: - Side columns: Sources and Destinations

struct DiskColumn: View {
    @Environment(AppModel.self) private var model
    let role: Role
    @State private var targeted = false

    var body: some View {
        let disks = model.disks(for: role)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(role.title.uppercased())
                    .font(.caption.weight(.bold))
                    .tracking(1)
                    .foregroundStyle(.secondary)
                if !disks.isEmpty {
                    Text("\(disks.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
                Spacer()
                if !disks.isEmpty {
                    Button("Clear") { model.clear(role) }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .help("Remove all \(role.title.lowercased()) (nothing on the disks is changed)")
                }
            }
            .frame(height: 20)
            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(disks) { volume in
                            ColumnDiskRow(volume: volume, role: role)
                        }
                        DropHint(role: role, compact: !disks.isEmpty, targeted: targeted)
                    }
                    // Fill the whole column so double-clicking empty space works.
                    .frame(minHeight: geo.size.height, alignment: .top)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { model.chooseDisk(for: role) }
                }
                .scrollIndicators(.never)
            }
        }
        .padding(14)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(targeted ? Theme.accent.opacity(0.07) : Theme.sidebar)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Theme.accent, lineWidth: 2)
                .padding(5)
                .opacity(targeted ? 1 : 0)
        )
        .animation(.easeOut(duration: 0.15), value: targeted)
        .dropDestination(for: DiskDrop.self) { items, _ in
            model.add(items.map(\.url), to: role)
        } isTargeted: { targeted = $0 }
    }
}

/// Dashed box at the bottom of a column: drop target hint, and a button
/// that opens the Finder browser.
struct DropHint: View {
    @Environment(AppModel.self) private var model
    let role: Role
    let compact: Bool
    let targeted: Bool
    @State private var hover = false

    var body: some View {
        let lit = targeted || hover
        Button {
            model.chooseDisk(for: role)
        } label: {
            Group {
                if compact {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Add more")
                            .font(.callout.weight(.medium))
                    }
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: role == .source ? "tray.and.arrow.up" : "tray.and.arrow.down")
                            .font(.system(size: 26, weight: .light))
                        Text(role == .source ? "Drag disks, folders\nor files here" : "Drag a disk or\nfolder here")
                            .font(.callout.weight(.medium))
                            .multilineTextAlignment(.center)
                        Text("or click to browse")
                            .font(.caption)
                    }
                }
            }
            .foregroundStyle(lit ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.tertiary))
            .frame(maxWidth: .infinity)
            .frame(height: compact ? 44 : 150)
            .background(RoundedRectangle(cornerRadius: 10).fill(hover ? Theme.accent.opacity(0.06) : Color.clear))
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                    .foregroundStyle(lit ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.quaternary))
            )
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(role == .source ? "Choose disks, folders or files to copy from" : "Choose disks or folders to copy to")
    }
}

struct ColumnDiskRow: View {
    @Environment(AppModel.self) private var model
    let volume: Volume
    let role: Role

    var body: some View {
        let mounted = model.isMounted(volume)
        HStack(spacing: 10) {
            Image(systemName: volume.symbol)
                .font(.system(size: 24))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(mounted ? Theme.accent : Color.secondary)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(volume.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle(mounted: mounted))
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(mounted ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color(nsColor: .systemOrange)))
            }
            Spacer(minLength: 0)
            EjectingSpinner(volume: volume)
            CircleIconButton(symbol: "xmark", help: "Remove from \(role.title)") {
                model.remove(volume, from: role)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.cardStroke))
        .opacity(mounted ? 1 : 0.6)
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onTapGesture(count: 2) { if mounted { model.openInFinder(volume) } }
        .help(volume.url.path)
        .onDrag {
            model.beginColumnDrag(volume, from: role)
            return NSItemProvider(object: (DiskDrop.prefix + volume.url.path) as NSString)
        } preview: {
            DiskDragPreview(volume: volume)
        }
        .contextMenu {
            Button(volume.kind == .file ? "Show in Finder" : "Open in Finder") { model.openInFinder(volume) }.disabled(!mounted)
            Button("Remove from \(role.title)") { model.remove(volume, from: role) }
            if mounted && volume.canEject {
                Divider()
                Button("Eject “\(volume.name)”") { model.eject(volume) }
            }
        }
    }

    private func subtitle(mounted: Bool) -> String {
        if !mounted { return volume.isDisk ? "Not connected" : "Not found" }
        switch volume.kind {
        case .folder: return "Folder in \(volume.parentName)"
        case .file: return "\(volume.totalBytes.bytesText) · in \(volume.parentName)"
        default: return role == .source ? "\(volume.usedBytes.bytesText) used" : "\(volume.availableBytes.bytesText) free"
        }
    }
}
