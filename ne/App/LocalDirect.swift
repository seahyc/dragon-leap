// "Local traffic stays local": addresses in the country this Mac is in skip the exit and leave
// through the local network. Not tied to any one country: the country comes from the physical
// network (asked outside the tunnel), and its address list from ipdeny.com, cached for a week.
// Works by carrying everything *except* that country through the exit (the peer's AllowedIPs),
// so the tunnel extension needs no change. IPv6 still goes through the exit.
import Foundation

enum LocalDirect {
    static let cacheDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/DragonLeap", isDirectory: true)

    /// Two-letter country of the physical network, asked through that interface (not the tunnel).
    static func country(interface ifname: String) -> String? {
        let out = Engine.run("/usr/bin/curl", ["-s", "-m", "5", "--interface", ifname, "https://www.cloudflare.com/cdn-cgi/trace"])
        let loc = out.split(separator: "\n").first { $0.hasPrefix("loc=") }.map { String($0.dropFirst(4)) }
        guard let loc, loc.count == 2, loc != "XX", loc != "T1" else { return nil }
        return loc.uppercased()
    }

    /// The country's IPv4 prefixes: the cache if under a week old, else a fresh download, else a stale cache.
    static func prefixes(_ cc: String) -> [String]? {
        let file = cacheDir.appendingPathComponent("\(cc.lowercased()).zone")
        let age = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { Date().timeIntervalSince($0) }
        if let age, age < 7 * 86400, let cached = read(file) { return cached }
        let url = "https://www.ipdeny.com/ipblocks/data/aggregated/\(cc.lowercased())-aggregated.zone"
        let tmp = cacheDir.appendingPathComponent("\(cc.lowercased()).zone.tmp")
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        // A timeout leaves a partial file behind, so only a download curl calls complete counts.
        let code = Engine.run("/usr/bin/curl", ["-s", "-f", "-m", "60", "-o", tmp.path, "-w", "%{exitcode}", url])
        if code.trimmingCharacters(in: .whitespacesAndNewlines) == "0", let fresh = read(tmp), fresh.count > 10 {
            _ = try? FileManager.default.removeItem(at: file)
            try? FileManager.default.moveItem(at: tmp, to: file)
            return fresh
        }
        return read(file)
    }

    private static func read(_ f: URL) -> [String]? {
        // A complete list ends in a newline; anything else was cut off mid-download.
        guard let text = try? String(contentsOf: f, encoding: .utf8), text.hasSuffix("\n") else { return nil }
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { parse($0) != nil }
        return lines.isEmpty ? nil : lines
    }

    static func parse(_ cidr: String) -> (UInt32, UInt32)? {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let bits = Int(parts[1]), (0...32).contains(bits) else { return nil }
        let o = parts[0].split(separator: ".").compactMap { UInt32($0) }
        guard o.count == 4, o.allSatisfy({ $0 < 256 }) else { return nil }
        let a = o[0] << 24 | o[1] << 16 | o[2] << 8 | o[3]
        let size: UInt64 = 1 << UInt64(32 - bits)
        let start = UInt32(UInt64(a) & ~(size - 1) & 0xFFFF_FFFF)
        return (start, UInt32(UInt64(start) + size - 1))
    }

    /// Every IPv4 prefix not covered by `cidrs`, as few prefixes as possible.
    static func complement(of cidrs: [String]) -> [String] {
        let ranges = cidrs.compactMap(parse).sorted { $0.0 < $1.0 }
        var out: [String] = []
        var next: UInt64 = 0
        for (s, e) in ranges {
            if UInt64(s) > next { out += toCIDRs(next, UInt64(s) - 1) }
            next = max(next, UInt64(e) + 1)
        }
        if next <= 0xFFFF_FFFF { out += toCIDRs(next, 0xFFFF_FFFF) }
        return out
    }

    static func toCIDRs(_ start: UInt64, _ end: UInt64) -> [String] {
        var out: [String] = []
        var s = start
        while s <= end {
            var size: UInt64 = s == 0 ? 1 << 32 : s & (~s + 1)   // largest block aligned at s
            while s + size - 1 > end { size >>= 1 }
            let bits = 32 - (size.trailingZeroBitCount)
            out.append("\(s >> 24 & 255).\(s >> 16 & 255).\(s >> 8 & 255).\(s & 255)/\(bits)")
            s += size
        }
        return out
    }
}
