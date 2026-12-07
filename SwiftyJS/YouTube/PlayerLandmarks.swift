//
//  PlayerLandmarks.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation

/// Reads the signature call and `n` URL class from player source without running it
/// Landmark (as in Swiphie): `a=new g.Ca(a,!0);a.set("alr","yes");c&&(c=Ea(8,1544,Fa(1,7463,c)),...)`
public enum PlayerLandmarks {
    /// What was found in the source; nil where nothing matched
    public struct Derived: Sendable, Equatable {
        /// The signature call with `INPUT` as the placeholder, like `Ea(8,1544,INPUT)`
        public var signatureExpression: String?
        /// The URL class whose `get("n")` applies the n transform
        public var nClass: String?
        /// The player's `signatureTimestamp`
        public var signatureTimestamp: Int?
    }

    /// Where the patch hook goes: the end of the player's IIFE
    static let scopeMarker = "})(_yt_player);"

    /// Reads the signature call, `n` URL class and `signatureTimestamp` from `source`
    public static func derive(from source: String) -> Derived {
        var derived = Derived()
        derived.signatureTimestamp = signatureTimestamp(in: source)

        // alr is set in several places; the URL-assembly one has `new g.X(a,!0)` just before and the decipher call just after
        let utf8 = source.utf8
        var from = 0
        while let alr = find(#".set("alr","yes")"#, in: source, from: from) {
            from = alr + 1
            let start = utf8.index(utf8.startIndex, offsetBy: max(0, alr - 120))
            let end = utf8.index(utf8.startIndex, offsetBy: min(utf8.count, alr + 200))
            let window = String(source[start..<end])
            guard let classMatch = window.firstMatch(
                of: #/new\s+g\.([A-Za-z0-9$_]{1,12})\s*\([^,()]+,\s*!0\s*\)\s*;\s*[A-Za-z0-9$_]+\.set\("alr","yes"\)/#
            ) else { continue }
            let tail = window[classMatch.range.upperBound...].prefix(160)
            let signature = signatureCall(in: tail)
            if derived.nClass == nil || signature != nil {
                derived.nClass = String(classMatch.1)
                derived.signatureExpression = signature
            }
            if signature != nil { break }
        }
        return derived
    }

    /// `c&&(c=Ea(8,1544,Fa(1,7463,c)),...` or older `c&&(c=Xy(decodeURIComponent(c)),...`
    private static func signatureCall(in tail: Substring) -> String? {
        let dispatcher = #/^;?\s*[A-Za-z0-9$_]+&&\([A-Za-z0-9$_]+=([A-Za-z0-9$_]{1,12})\((\d+),(\d+),\s*[A-Za-z0-9$_]{1,12}\(\d+,\d+,/#
        if let match = tail.firstMatch(of: dispatcher) {
            return "\(match.1)(\(match.2),\(match.3),INPUT)"
        }
        if let match = tail.firstMatch(of: #/^;?\s*[A-Za-z0-9$_]+&&\([A-Za-z0-9$_]+=([A-Za-z0-9$_]{1,12})\(decodeURIComponent\(/#) {
            return "\(match.1)(INPUT)"
        }
        return nil
    }

    /// The `signatureTimestamp` the player sends with InnerTube requests
    public static func signatureTimestamp(in source: String) -> Int? {
        for needle in ["signatureTimestamp:", "signatureTimestamp\":", "signatureTimestamp"] {
            guard let offset = find(needle, in: source) else { continue }
            let utf8 = source.utf8
            let from = utf8.index(utf8.startIndex, offsetBy: offset)
            let to = utf8.index(from, offsetBy: min(48, utf8.distance(from: from, to: utf8.endIndex)))
            if let match = source[from..<to].firstMatch(of: #/signatureTimestamp["':\s]+(\d{4,6})/#) {
                return Int(match.1)
            }
        }
        return nil
    }

    /// Byte offset of the last `needle`; last because the IIFE closes at the end
    static func findLast(_ needle: String, in source: String) -> Int? {
        var found: Int?
        var from = 0
        while let offset = find(needle, in: source, from: from) {
            found = offset
            from = offset + 1
        }
        return found
    }

    /// Byte offset of the first `needle` at or after `from`
    static func find(_ needle: String, in source: String, from: Int = 0) -> Int? {
        var haystack = source
        var needle = needle
        return haystack.withUTF8 { hay in
            needle.withUTF8 { pin -> Int? in
                guard let hayBase = hay.baseAddress, let pinBase = pin.baseAddress,
                      from >= 0, from < hay.count, !pin.isEmpty else { return nil }
                guard let hit = memmem(hayBase + from, hay.count - from, pinBase, pin.count) else { return nil }
                return hayBase.distance(to: hit.assumingMemoryBound(to: UInt8.self))
            }
        }
    }
}
