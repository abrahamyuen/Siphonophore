import Foundation

/// xxHash64, written in-house (no libraries). The same algorithm as the reference
/// implementation by Yann Collet (https://github.com/Cyan4973/xxHash), so its
/// results match `xxhsum` and every ASC MHL tool.
///
/// Used in pieces: call `update` with each chunk as it's read, then `digest()`.
/// `@_optimize(speed)` keeps the inner loop fast even in Debug builds.
struct XXHash64 {
    private static let p1: UInt64 = 0x9E37_79B1_85EB_CA87
    private static let p2: UInt64 = 0xC2B2_AE3D_27D4_EB4F
    private static let p3: UInt64 = 0x1656_67B1_9E37_79F9
    private static let p4: UInt64 = 0x85EB_CA77_C2B2_AE63
    private static let p5: UInt64 = 0x27D4_EB2F_1656_67C5

    private let seed: UInt64
    private var v1: UInt64, v2: UInt64, v3: UInt64, v4: UInt64
    private var total: UInt64 = 0
    /// Up to 31 bytes left over from the last `update`, waiting for a full 32-byte stripe.
    private var memory: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    private var memorySize = 0

    init(seed: UInt64 = 0) {
        self.seed = seed
        v1 = seed &+ Self.p1 &+ Self.p2
        v2 = seed &+ Self.p2
        v3 = seed
        v4 = seed &- Self.p1
    }

    @inline(__always) private static func rotl(_ x: UInt64, _ r: UInt64) -> UInt64 { (x << r) | (x >> (64 - r)) }
    @inline(__always) private static func round(_ acc: UInt64, _ input: UInt64) -> UInt64 {
        rotl(acc &+ input &* p2, 31) &* p1
    }
    @inline(__always) private static func mergeRound(_ acc: UInt64, _ val: UInt64) -> UInt64 {
        (acc ^ round(0, val)) &* p1 &+ p4
    }

    /// Hashes 32-byte stripes; returns how many bytes it used (a multiple of 32).
    @_optimize(speed)
    private static func stripes(_ p: UnsafeRawPointer, _ count: Int,
                                _ a: inout UInt64, _ b: inout UInt64, _ c: inout UInt64, _ d: inout UInt64) -> Int {
        // Written out by hand (no helper calls) so Debug builds are nearly as fast as Release.
        guard Int(bitPattern: p) % 8 == 0 else { return unalignedStripes(p, count, &a, &b, &c, &d) }
        var v1 = a, v2 = b, v3 = c, v4 = d
        let k1: UInt64 = 0x9E37_79B1_85EB_CA87, k2: UInt64 = 0xC2B2_AE3D_27D4_EB4F
        var q = p.assumingMemoryBound(to: UInt64.self)
        let stripeCount = count / 32
        var s = 0
        while s < stripeCount {
            var x = v1 &+ q[0] &* k2; v1 = ((x << 31) | (x >> 33)) &* k1
            x = v2 &+ q[1] &* k2; v2 = ((x << 31) | (x >> 33)) &* k1
            x = v3 &+ q[2] &* k2; v3 = ((x << 31) | (x >> 33)) &* k1
            x = v4 &+ q[3] &* k2; v4 = ((x << 31) | (x >> 33)) &* k1
            q += 4
            s += 1
        }
        let i = stripeCount * 32
        a = v1; b = v2; c = v3; d = v4
        return i
    }

    /// The same, for data that doesn't start on an 8-byte boundary (rare: only odd-sized pieces).
    @_optimize(speed)
    private static func unalignedStripes(_ p: UnsafeRawPointer, _ count: Int,
                                         _ a: inout UInt64, _ b: inout UInt64, _ c: inout UInt64, _ d: inout UInt64) -> Int {
        var v1 = a, v2 = b, v3 = c, v4 = d
        var i = 0
        while i + 32 <= count {
            v1 = round(v1, UInt64(littleEndian: p.loadUnaligned(fromByteOffset: i, as: UInt64.self)))
            v2 = round(v2, UInt64(littleEndian: p.loadUnaligned(fromByteOffset: i + 8, as: UInt64.self)))
            v3 = round(v3, UInt64(littleEndian: p.loadUnaligned(fromByteOffset: i + 16, as: UInt64.self)))
            v4 = round(v4, UInt64(littleEndian: p.loadUnaligned(fromByteOffset: i + 24, as: UInt64.self)))
            i += 32
        }
        a = v1; b = v2; c = v3; d = v4
        return i
    }

    @_optimize(speed)
    mutating func update(_ data: UnsafeRawPointer, count: Int) {
        guard count > 0 else { return }
        total &+= UInt64(count)
        var p = data
        var left = count

        if memorySize + left < 32 {
            withUnsafeMutableBytes(of: &memory) { mem in
                (mem.baseAddress! + memorySize).copyMemory(from: p, byteCount: left)
            }
            memorySize += left
            return
        }
        if memorySize > 0 {
            let fill = 32 - memorySize
            var a = v1, b = v2, c = v3, d = v4
            withUnsafeMutableBytes(of: &memory) { mem in
                (mem.baseAddress! + memorySize).copyMemory(from: p, byteCount: fill)
                _ = Self.stripes(UnsafeRawPointer(mem.baseAddress!), 32, &a, &b, &c, &d)
            }
            v1 = a; v2 = b; v3 = c; v4 = d
            p += fill
            left -= fill
            memorySize = 0
        }
        if left >= 32 {
            var a = v1, b = v2, c = v3, d = v4
            let used = Self.stripes(p, left, &a, &b, &c, &d)
            v1 = a; v2 = b; v3 = c; v4 = d
            p += used
            left -= used
        }
        if left > 0 {
            withUnsafeMutableBytes(of: &memory) { mem in
                mem.baseAddress!.copyMemory(from: p, byteCount: left)
            }
            memorySize = left
        }
    }

    mutating func update(_ bytes: [UInt8]) {
        bytes.withUnsafeBytes { if let base = $0.baseAddress { update(base, count: $0.count) } }
    }

    func digest() -> UInt64 {
        var h: UInt64
        if total >= 32 {
            h = Self.rotl(v1, 1) &+ Self.rotl(v2, 7) &+ Self.rotl(v3, 12) &+ Self.rotl(v4, 18)
            h = Self.mergeRound(h, v1)
            h = Self.mergeRound(h, v2)
            h = Self.mergeRound(h, v3)
            h = Self.mergeRound(h, v4)
        } else {
            h = seed &+ Self.p5
        }
        h &+= total

        var mem = memory
        let size = memorySize
        withUnsafeBytes(of: &mem) { buf in
            let p = buf.baseAddress!
            var i = 0
            while i + 8 <= size {
                let k = Self.round(0, UInt64(littleEndian: p.loadUnaligned(fromByteOffset: i, as: UInt64.self)))
                h ^= k
                h = Self.rotl(h, 27) &* Self.p1 &+ Self.p4
                i += 8
            }
            if i + 4 <= size {
                h ^= UInt64(UInt32(littleEndian: p.loadUnaligned(fromByteOffset: i, as: UInt32.self))) &* Self.p1
                h = Self.rotl(h, 23) &* Self.p2 &+ Self.p3
                i += 4
            }
            while i < size {
                h ^= UInt64(p.load(fromByteOffset: i, as: UInt8.self)) &* Self.p5
                h = Self.rotl(h, 11) &* Self.p1
                i += 1
            }
        }
        h ^= h >> 33
        h &*= Self.p2
        h ^= h >> 29
        h &*= Self.p3
        h ^= h >> 32
        return h
    }

    /// The hash as 16 lower-case hex digits, the way xxhsum and ASC MHL write it.
    static func hex(_ value: UInt64) -> String {
        let s = String(value, radix: 16)
        return String(repeating: "0", count: 16 - s.count) + s
    }

    static func hash(_ bytes: [UInt8], seed: UInt64 = 0) -> UInt64 {
        var h = XXHash64(seed: seed)
        h.update(bytes)
        return h.digest()
    }

    // MARK: - Self-check

    /// Known answers from the reference implementation. Returns the failures (empty = all good).
    static func selfCheck() -> [String] {
        var failures: [String] = []
        let known: [(String, UInt64)] = [
            ("", 0xEF46_DB37_51D8_E999),
            ("a", 0xD24E_C4F1_A98C_6E5B),
            ("abc", 0x44BC_2CF5_AD77_0999),
            ("message digest", 0x066E_D728_FCEE_B3BE),
            ("abcdefghijklmnopqrstuvwxyz", 0xCFE1_F278_FA89_835C),
            ("Nobody inspects the spammish repetition", 0xFBCE_A83C_8A37_8BF1),
            ("The quick brown fox jumps over the lazy dog", 0x0B24_2D36_1FDA_71BC),
            ("12345678901234567890123456789012345678901234567890123456789012345678901234567890", 0xE04A_477F_19EE_145D),
        ]
        for (text, expected) in known {
            let got = hash(Array(text.utf8))
            if got != expected { failures.append("“\(text)”: got \(hex(got)), expected \(hex(expected))") }
        }
        // Feeding the same data in odd-sized pieces must give the same answer as all at once.
        var bytes = [UInt8](repeating: 0, count: 100_003)
        var x: UInt32 = 2_654_435_761
        for i in bytes.indices { x = x &* 1_103_515_245 &+ 12345; bytes[i] = UInt8(truncatingIfNeeded: x >> 16) }
        let whole = hash(bytes)
        for step in [1, 3, 7, 31, 32, 33, 4096, 65_537] {
            var h = XXHash64()
            var i = 0
            while i < bytes.count {
                let n = min(step, bytes.count - i)
                bytes.withUnsafeBytes { h.update($0.baseAddress! + i, count: n) }
                i += n
            }
            if h.digest() != whole { failures.append("pieces of \(step) bytes give a different answer") }
        }
        return failures
    }
}
