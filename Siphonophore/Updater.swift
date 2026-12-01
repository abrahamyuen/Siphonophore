import AppKit
import SwiftUI

/// Checks GitHub for a newer Siphonophore. It only reads the public "latest release" page of the
/// repository; nothing about you or your files is sent. When there is a newer version it says
/// what's new and offers to download the DMG (you then drag the app into Applications as usual).
@MainActor
final class Updater {
    static let shared = Updater()

    /// Settings → General → "Check for updates automatically" (on unless you turn it off).
    static let automaticKey = "checkForUpdatesAutomatically"
    private static let lastCheckKey = "lastUpdateCheck"
    private static let skippedKey = "skippedUpdateVersion"

    private let latestURL: URL = {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["SIPHON_UPDATE_URL"], let url = URL(string: test) { return url }
        #endif
        return URL(string: "https://api.github.com/repos/abrahamyuen/Siphonophore/releases/latest")!
    }()

    private var currentVersion: String {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["SIPHON_FAKE_VERSION"] { return test }
        #endif
        return Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    private var checking = false
    private var timer: Timer?

    /// Called once at launch: checks a few seconds after opening, then every few hours,
    /// but never more than once a day.
    func startAutomaticChecks() {
        let env = ProcessInfo.processInfo.environment
        if env["SIPHON_SNAPSHOT"] != nil { return }
        UserDefaults.standard.register(defaults: [Self.automaticKey: true])
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.checkIfDue() }
        timer = Timer.scheduledTimer(withTimeInterval: 4 * 3600, repeats: true) { _ in
            Task { @MainActor in Updater.shared.checkIfDue() }
        }
    }

    private func checkIfDue() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Self.automaticKey) else { return }
        var due = true
        if let last = defaults.object(forKey: Self.lastCheckKey) as? Date {
            due = Date().timeIntervalSince(last) > 24 * 3600
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["SIPHON_UPDATE_URL"] != nil { due = true }
        #endif
        if due { Task { await check(userAsked: false) } }
    }

    /// Siphonophore → Check for Updates…
    func checkNow() {
        Task { await check(userAsked: true) }
    }

    private func check(userAsked: Bool) async {
        guard !checking else { return }
        checking = true
        defer { checking = false }

        let result: Result<Release?, Error>
        do { result = .success(try await fetchLatest()) } catch { result = .failure(error) }
        UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)

        switch result {
        case .failure:
            if userAsked {
                show(title: "Couldn't check for updates",
                     message: "Siphonophore couldn't reach GitHub. Check your internet connection and try again.")
            }
        case .success(nil):
            if userAsked {
                show(title: "You're up to date",
                     message: "Siphonophore \(currentVersion) is the newest version.")
            }
        case .success(let release?):
            guard Self.isNewer(release.version, than: currentVersion) else {
                if userAsked {
                    show(title: "You're up to date",
                         message: "Siphonophore \(currentVersion) is the newest version.")
                }
                return
            }
            if !userAsked, UserDefaults.standard.string(forKey: Self.skippedKey) == release.version { return }
            offer(release, userAsked: userAsked)
        }
    }

    // MARK: - GitHub

    struct Release {
        let version: String
        let notes: String
        let download: URL
    }

    private struct GitHubRelease: Decodable {
        let tag_name: String
        let body: String?
        let html_url: URL
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
    }

    /// nil when GitHub has no published release yet.
    private func fetchLatest() async throws -> Release? {
        var request = URLRequest(url: latestURL, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Siphonophore", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 404 { return nil }
            guard (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        }
        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        if release.draft == true || release.prerelease == true { return nil }
        let dmg = release.assets.first { $0.name.lowercased().hasSuffix(".dmg") }
        return Release(version: Self.clean(release.tag_name),
                       notes: Self.plainText(release.body ?? ""),
                       download: dmg?.browser_download_url ?? release.html_url)
    }

    /// Release notes are written in GitHub's Markdown; show them without the formatting marks.
    static func plainText(_ markdown: String) -> String {
        markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var l = String(line)
                while l.hasPrefix("#") { l.removeFirst() }
                if l.hasPrefix("* ") { l = "- " + l.dropFirst(2) }
                return l.replacingOccurrences(of: "**", with: "")
                    .replacingOccurrences(of: "__", with: "")
                    .replacingOccurrences(of: "`", with: "")
                    .trimmingCharacters(in: .whitespaces)
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "v1.2" → "1.2"
    static func clean(_ tag: String) -> String {
        var t = tag.trimmingCharacters(in: .whitespaces)
        if t.lowercased().hasPrefix("v") { t.removeFirst() }
        return t
    }

    /// Compares "1.10" and "1.9" as numbers, part by part.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.split(whereSeparator: { !$0.isNumber }).map { Int($0) ?? 0 }
        }
        let a = parts(candidate), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: - Messages

    private func offer(_ release: Release, userAsked: Bool) {
        let alert = NSAlert()
        alert.messageText = "Siphonophore \(release.version) is available"
        var text = "You have version \(currentVersion)."
        if !release.notes.isEmpty {
            let notes = release.notes.count > 700 ? String(release.notes.prefix(700)) + "…" : release.notes
            text += "\n\nWhat's new:\n" + notes
        }
        text += "\n\nDownload opens the new DMG. Quit Siphonophore, then drag the new app into Applications to replace this one."
        alert.informativeText = text
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Later")
        if !userAsked { alert.addButton(withTitle: "Skip This Version") }
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(release.download)
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(release.version, forKey: Self.skippedKey)
        default:
            break
        }
    }

    private func show(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate()
        alert.runModal()
    }
}

/// Siphonophore menu → Check for Updates…
struct CheckForUpdatesCommand: View {
    var body: some View {
        Button("Check for Updates…") { Updater.shared.checkNow() }
    }
}
