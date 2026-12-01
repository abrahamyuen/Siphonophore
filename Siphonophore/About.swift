import SwiftUI

/// Siphonophore → About Siphonophore: name, version, who made it, and the GitHub page.
enum AppInfo {
    static let website = URL(string: "https://github.com/abrahamyuen/Siphonophore")!
    static let author = "abrmy"
    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Version \(short) (Build \(build))"
    }
}

struct AboutView: View {
    var body: some View {
        HStack(alignment: .center, spacing: 26) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 128, height: 128)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                Text("Siphonophore")
                    .font(.system(size: 26, weight: .bold))
                Text(AppInfo.version)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text("Made by \(AppInfo.author)")
                    .font(.body)
                    .padding(.top, 4)
                Link("github.com/abrahamyuen/Siphonophore", destination: AppInfo.website)
                    .font(.body)
                Text("Verified file transfers for your Mac. Free and open source.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 30)
        .padding(.top, 26)
        .padding(.bottom, 22)
        .frame(width: 500)
    }
}

/// Replaces the standard About panel in the Siphonophore menu.
struct AboutCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("About Siphonophore") { openWindow(id: "about") }
    }
}
