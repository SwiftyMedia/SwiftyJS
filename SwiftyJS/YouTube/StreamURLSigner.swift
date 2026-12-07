//
//  StreamURLSigner.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation

/// Turns `signatureCipher` blobs and raw stream URLs into playable URLs
public extension PlayerProgram {
    /// What to do with a URL's `n` when the transform fails
    enum NFailurePolicy: Sendable {
        /// Leave the URL as is
        case keep
        /// Drop `n`; some players throttle a stale `n` harder than none
        case strip
        /// Throw `transformFailed`
        case fail
    }

    /// Deciphers `s` into `sp` (default `signature`) and rewrites `n`
    func signedURL(fromCipher cipherText: String, onNFailure: NFailurePolicy = .strip) async throws -> String {
        let params = StreamURLSigner.parseQuery(cipherText)
        guard let base = params["url"], !base.isEmpty else {
            throw PlayerProgramError.invalidCipher("missing url")
        }
        var url = base
        let nValue = StreamURLSigner.queryValue("n", in: url)

        var signatures: [String] = []
        if let encrypted = params["s"] { signatures.append(encrypted) }
        let solved = try await solve(signatures: signatures, nValues: nValue.map { [$0] } ?? [])

        if let encrypted = params["s"] {
            guard let signature = solved.signatures[encrypted] else {
                throw PlayerProgramError.signatureUnavailable
            }
            let name = params["sp"].flatMap { $0.isEmpty ? nil : $0 } ?? "signature"
            url = StreamURLSigner.appending(name, StreamURLSigner.encode(signature), to: url)
        }
        if let original = nValue {
            url = try StreamURLSigner.applyN(original: original, transformed: solved.n[original], to: url, policy: onNFailure)
        }
        return url
    }

    /// Rewrites `n` in a plain stream URL; URLs without `n` come back as is
    func rewritingN(in url: String, onNFailure: NFailurePolicy = .strip) async throws -> String {
        guard let original = StreamURLSigner.queryValue("n", in: url) else { return url }
        let transformed = try? await transformN(original)
        return try StreamURLSigner.applyN(original: original, transformed: transformed, to: url, policy: onNFailure)
    }
}

enum StreamURLSigner {
    /// `application/x-www-form-urlencoded` parse, last value wins
    static func parseQuery(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in text.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = decode(String(parts[0]))
            let value = parts.count > 1 ? decode(String(parts[1])) : ""
            result[key] = value
        }
        return result
    }

    static func decode(_ component: String) -> String {
        let spaced = component.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    /// Raw (still percent-encoded) value of `name` in `url`'s query
    static func queryValue(_ name: String, in url: String) -> String? {
        guard let range = parameterRange(name, in: url) else { return nil }
        let segment = url[range]
        guard let equals = segment.firstIndex(of: "=") else { return "" }
        return String(segment[segment.index(after: equals)...])
    }

    /// Range of `name=value` in the query, without its separator
    static func parameterRange(_ name: String, in url: String) -> Range<String.Index>? {
        guard let question = url.firstIndex(of: "?") else { return nil }
        let queryEnd = url.firstIndex(of: "#") ?? url.endIndex
        var start = url.index(after: question)
        while start < queryEnd {
            let end = url[start..<queryEnd].firstIndex(of: "&") ?? queryEnd
            let segment = url[start..<end]
            let key = segment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            if key == name { return start..<end }
            start = end < queryEnd ? url.index(after: end) : queryEnd
        }
        return nil
    }

    static func appending(_ name: String, _ encodedValue: String, to url: String) -> String {
        let separator = url.contains("?") ? (url.hasSuffix("?") || url.hasSuffix("&") ? "" : "&") : "?"
        return url + separator + name + "=" + encodedValue
    }

    static func applyN(original: String, transformed: String?, to url: String, policy: PlayerProgram.NFailurePolicy) throws -> String {
        guard let range = parameterRange("n", in: url) else { return url }
        if let transformed {
            var copy = url
            copy.replaceSubrange(range, with: "n=" + encode(transformed))
            return copy
        }
        switch policy {
        case .keep:
            return url
        case .fail:
            throw PlayerProgramError.transformFailed("n transform failed for \(original)")
        case .strip:
            var copy = url
            var removal = range
            if removal.upperBound < copy.endIndex, copy[removal.upperBound] == "&" {
                removal = removal.lowerBound..<copy.index(after: removal.upperBound)
            } else if removal.lowerBound > copy.startIndex, copy[copy.index(before: removal.lowerBound)] == "&" {
                removal = copy.index(before: removal.lowerBound)..<removal.upperBound
            }
            copy.removeSubrange(removal)
            if copy.hasSuffix("?") { copy.removeLast() }
            return copy
        }
    }
}
