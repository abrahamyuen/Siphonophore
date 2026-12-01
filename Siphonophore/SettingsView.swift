import SwiftUI

protocol SettingOption: CaseIterable, Identifiable, Hashable, RawRepresentable where RawValue == String, AllCases: RandomAccessCollection {
    var title: String { get }
    var detail: String { get }
    var isDefault: Bool { get }
}

extension SettingOption {
    var id: String { rawValue }
}

enum ConcurrencyMode: String, SettingOption, Codable {
    case sourceToAll, oneDestination
    var title: String { self == .sourceToAll ? "One source to all destinations at once" : "One destination at a time" }
    var detail: String {
        self == .sourceToAll
            ? "Each source is read once and written to every destination together. Fastest when destinations are separate drives."
            : "Writes to one destination, then the next. Slower, but gentler on shared drives and network servers."
    }
    var isDefault: Bool { self == .sourceToAll }
}

enum ConflictRule: String, SettingOption, Codable {
    case skipOrRename, overwrite, newFolder
    var title: String {
        switch self {
        case .skipOrRename: "Skip if identical, otherwise rename"
        case .overwrite: "Overwrite"
        case .newFolder: "Put everything in a new folder"
        }
    }
    var detail: String {
        switch self {
        case .skipOrRename: "Files that already match (size, date and checksum) are skipped. Different files with the same name are saved as “Name (2)”."
        case .overwrite: "Files with the same name on the destination are replaced."
        case .newFolder: "If the destination folder already exists, a new one is made next to it, e.g. “A001_CARD (2)”."
        }
    }
    var isDefault: Bool { self == .skipOrRename }
}

enum VerificationMode: String, SettingOption, Codable {
    case full, quick
    var title: String { self == .full ? "Source & Destination" : "Quick" }
    var detail: String {
        self == .full
            ? "Every copy is read back and its checksum compared with the source. Safest; takes about twice as long."
            : "Only file sizes are compared. Fast, but won't catch damaged files. Don't use it before erasing a card."
    }
    var isDefault: Bool { self == .full }
}

enum ResumeMode: String, SettingOption, Codable {
    case ask, automatic
    var title: String { self == .ask ? "Ask me" : "Resume automatically" }
    var detail: String {
        self == .ask
            ? "Siphonophore asks before carrying on."
            : "Transfers carry on by themselves."
    }
    var isDefault: Bool { self == .ask }
}

enum ColumnsAtLaunch: String, SettingOption, Codable {
    case sameAsLastTime, empty
    var title: String { self == .sameAsLastTime ? "Same as last time" : "Start empty" }
    var detail: String {
        self == .sameAsLastTime
            ? "Your sources and destinations come back. Disks that aren't plugged in show as “Not connected” until you plug them in."
            : "Both columns start empty each time Siphonophore opens."
    }
    var isDefault: Bool { self == .sameAsLastTime }
}

struct SettingsView: View {
    var body: some View {
        TabView {
            TransfersSettings()
                .tabItem { Label("Transfers", systemImage: "arrow.left.arrow.right") }
            VerificationSettings()
                .tabItem { Label("Verification", systemImage: "checkmark.shield") }
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
        }
        .frame(width: 580)
    }
}

struct TransfersSettings: View {
    @AppStorage("concurrency") private var concurrency: ConcurrencyMode = .sourceToAll
    @AppStorage("conflictRule") private var conflict: ConflictRule = .skipOrRename

    var body: some View {
        Form {
            Section("Running transfers") {
                OptionList(selection: $concurrency)
            }
            Section {
                OptionList(selection: $conflict)
            } header: {
                Text("When a file already exists on the destination")
            } footer: {
                Text("Each transfer keeps the choice it had when it was added to the queue. “Identical” means the same size and date, confirmed by comparing xxHash64 checksums.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 470)
    }
}

struct VerificationSettings: View {
    @AppStorage("verification") private var verification: VerificationMode = .full
    @AppStorage("mhlOnDestination") private var mhlOnDestination = false

    var body: some View {
        Form {
            Section {
                OptionList(selection: $verification)
            } header: {
                Text("Verification")
            } footer: {
                Text("Checksums use xxHash64. Each transfer keeps the choice it had when it was added to the queue. MOVE always uses Source & Destination, because it deletes the source afterwards.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle(isOn: $mhlOnDestination) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Also save an MHL file on each destination")
                        Text("An MHL is a standard checksum list that other tools can check. It's always saved in Siphonophore's log folder too.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Log folder") {
                    HStack(spacing: 8) {
                        Text("~/Library/Application Support/Siphonophore/Logs")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Button("Show in Finder") {
                            let folder = MHL.logFolder
                            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(folder)
                        }
                        .controlSize(.small)
                    }
                }
            } header: {
                Text("Checksum files (MHL)")
            } footer: {
                Text("On a destination, the MHL goes in an “ascmhl” folder inside the copy, the standard place other MHL tools look.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 470)
    }
}

struct GeneralSettings: View {
    @AppStorage("notifications") private var notifications = true
    @AppStorage("resumeMode") private var resume: ResumeMode = .ask
    @AppStorage("columnsAtLaunch") private var columns: ColumnsAtLaunch = .sameAsLastTime
    @AppStorage(Updater.automaticKey) private var autoUpdates = true
    @State private var blocked = false

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $notifications) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Notify me when transfers finish or fail")
                        Text("Uses macOS notifications, so you'll see them even when the app is in the background.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if notifications && blocked {
                    HStack(spacing: 8) {
                        Label("macOS is blocking Siphonophore's notifications.", systemImage: "bell.slash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open System Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }
                }
            } header: {
                Text("Notifications")
            }
            Section {
                OptionList(selection: $resume)
            } header: {
                Text("When a disk reconnects, or Siphonophore reopens mid-transfer")
            } footer: {
                Text("Transfers stopped by a disk being pulled out, a server dropping, or quitting carry on from where they were. Files already verified are never copied again, and half-copied files are cleared away.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                OptionList(selection: $columns)
            } header: {
                Text("Sources and Destinations when Siphonophore opens")
            }
            Section {
                HStack {
                    Toggle(isOn: $autoUpdates) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Check for updates automatically")
                            Text("Once a day, Siphonophore looks at its GitHub page for a newer version. Nothing about you or your files is sent.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Check Now") { Updater.shared.checkNow() }
                }
            } header: {
                Text("Updates")
            }
        }
        .formStyle(.grouped)
        .frame(height: 560)
        .task(id: notifications) {
            if notifications { Notifier.requestPermissionIfNeeded() }
            blocked = await Notifier.isBlocked()
        }
    }
}

/// Radio-button list where every choice has a short explanation.
struct OptionList<Option: SettingOption>: View {
    @Binding var selection: Option

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(Option.allCases), id: \.self) { option in
                let selected = selection == option
                Button {
                    selection = option
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                            .font(.system(size: 14))
                            .foregroundStyle(selected ? Theme.accent : Color.secondary)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(option.title)
                                    .fontWeight(selected ? .semibold : .regular)
                                if option.isDefault {
                                    Text("Default")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                                }
                            }
                            Text(option.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 2)
    }
}
