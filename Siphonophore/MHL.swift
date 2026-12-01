import Foundation
import CryptoKit

// ASC MHL v2.0 checksum lists (https://theasc.com/society/ascmhl).
//
// - A copy of every verified transfer's list goes in Siphonophore's log folder.
// - Optionally, the list is also saved on the destination the standard way:
//   `<copy>/ascmhl/0001_<name>_<date>Z.mhl` plus `ascmhl_chain.xml`, so other
//   MHL tools (ascmhl, Hedge, Silverstack…) can check the copy later. A second run
//   onto the same folder adds generation 0002, and so on.
// Foundation + CryptoKit only (both built into macOS).

struct MHLEntry: Sendable {
    /// Path inside the copy (the MHL's root), with "/" between folders.
    let path: String
    let size: Int64
    let modified: Date
    let hash: UInt64
}

enum MHL {
    static let toolVersion = "1.0"

    /// ~/Library/Application Support/Siphonophore/Logs
    static var logFolder: URL {
        // Self-tests send their lists somewhere else, so the real log folder stays clean.
        if let test = ProcessInfo.processInfo.environment["SIPHON_LOG_DIR"] { return URL(fileURLWithPath: test) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Siphonophore/Logs", isDirectory: true)
    }

    /// Things that are never listed (the same things Siphonophore never copies, plus MHL's own folder).
    static let ignorePatterns = [
        ".DS_Store", "ascmhl", "ascmhl_chain.xml", "._*", ".Spotlight-V100", ".fseventsd", ".Trashes",
        ".TemporaryItems", ".DocumentRevisions-V100", "*\(CopyRun.partialSuffix)",
    ]

    /// MHL folders copied from a source are history, not content, so they aren't listed.
    static func isListed(_ path: String) -> Bool {
        !path.split(separator: "/").contains("ascmhl")
    }

    // MARK: Writing

    /// Saves the list in the log folder. Returns where it went.
    static func saveLog(_ entries: [MHLEntry], source: String, destination: String, created: Date) throws -> URL {
        let folder = logFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = formatter("yyyy-MM-dd_HHmmss", utc: false).string(from: created)
        let stem = safeName("\(stamp)_\(source)_to_\(destination)")
        var url = folder.appendingPathComponent(stem + ".mhl")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(stem) (\(n)).mhl")
            n += 1
        }
        try document(entries, created: created).write(to: url, options: .withoutOverwriting)
        return url
    }

    /// Saves the list inside the copy itself, as the next generation of its `ascmhl` history.
    static func saveOnDestination(_ entries: [MHLEntry], root: URL, created: Date) throws -> URL {
        let folder = root.appendingPathComponent("ascmhl", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fm = FileManager.default
        let existing = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        let last = existing.compactMap { name -> Int? in
            guard name.hasSuffix(".mhl"), let first = name.split(separator: "_").first else { return nil }
            return Int(first)
        }.max() ?? 0
        let generation = last + 1
        let stamp = formatter("yyyy-MM-dd_HHmmss", utc: true).string(from: created)
        let name = String(format: "%04d", generation) + "_" + safeName(root.lastPathComponent) + "_" + stamp + "Z.mhl"
        let url = folder.appendingPathComponent(name)
        let data = document(entries, created: created)
        try data.write(to: url, options: .withoutOverwriting)

        // The chain file lists every generation with a C4 fingerprint of it.
        let chainURL = folder.appendingPathComponent("ascmhl_chain.xml")
        let entry = """
          <hashlist sequencenr="\(generation)">
            <path>\(escape(name))</path>
            <c4>\(c4(data))</c4>
          </hashlist>

        """
        var chain: String
        if let old = try? String(contentsOf: chainURL, encoding: .utf8),
           let close = old.range(of: "</ascmhldirectory>", options: .backwards) {
            chain = old
            chain.insert(contentsOf: entry, at: close.lowerBound)
        } else {
            chain = """
            <?xml version="1.0" encoding="UTF-8"?>
            <ascmhldirectory xmlns="urn:ASC:MHL:DIRECTORY:v2.0">
            \(entry)</ascmhldirectory>

            """
        }
        try Data(chain.utf8).write(to: chainURL, options: .atomic)
        return url
    }

    /// The MHL file itself.
    static func document(_ entries: [MHLEntry], created: Date) -> Data {
        let date = iso8601.string(from: created)
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashlist version="2.0" xmlns="urn:ASC:MHL:v2.0">
          <creatorinfo>
            <creationdate>\(date)</creationdate>
            <hostname>\(escape(ProcessInfo.processInfo.hostName))</hostname>
            <tool version="\(toolVersion)">Siphonophore</tool>
          </creatorinfo>
          <processinfo>
            <process>transfer</process>
            <ignore>

        """
        for p in ignorePatterns { xml += "      <pattern>\(escape(p))</pattern>\n" }
        xml += """
            </ignore>
          </processinfo>
          <hashes>

        """
        for e in entries.filter({ isListed($0.path) }).sorted(by: { $0.path < $1.path }) {
            xml += """
                <hash>
                  <path size="\(e.size)" lastmodificationdate="\(iso8601.string(from: e.modified))">\(escape(e.path))</path>
                  <xxh64 action="original" hashdate="\(date)">\(XXHash64.hex(e.hash))</xxh64>
                </hash>

            """
        }
        xml += """
          </hashes>
        </hashlist>

        """
        return Data(xml.utf8)
    }

    // MARK: Reading

    /// Path → hash, from an MHL file.
    static func read(_ url: URL) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for block in text.components(separatedBy: "<hash>").dropFirst() {
            guard let p1 = block.range(of: "\">"), let p2 = block.range(of: "</path>"),
                  let h1 = block.range(of: "<xxh64"), let h1e = block.range(of: ">", range: h1.upperBound..<block.endIndex),
                  let h2 = block.range(of: "</xxh64>") else { continue }
            let path = String(block[p1.upperBound..<p2.lowerBound])
            result[unescape(path)] = String(block[h1e.upperBound..<h2.lowerBound])
        }
        return result
    }

    // MARK: Helpers

    /// C4 ID (SMPTE ST 2114): "c4" + SHA-512 in base 58, padded to 90 characters.
    static func c4(_ data: Data) -> String {
        let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
        var number = Array(SHA512.hash(data: data))
        var digits: [Character] = []
        while number.contains(where: { $0 != 0 }) {
            var remainder = 0
            for i in number.indices {
                let value = remainder * 256 + Int(number[i])
                number[i] = UInt8(value / 58)
                remainder = value % 58
            }
            digits.append(alphabet[remainder])
        }
        while digits.count < 88 { digits.append("1") }
        return "c4" + String(digits.reversed())
    }

    private static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        return f
    }()

    private static func formatter(_ format: String, utc: Bool) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = utc ? TimeZone(identifier: "UTC") : .current
        f.dateFormat = format
        return f
    }

    private static func safeName(_ s: String) -> String {
        String(s.map { "/:\\".contains($0) ? "_" : $0 })
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
