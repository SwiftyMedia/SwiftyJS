//
//  LivePlayerTests.swift
//  SwiftyJSTests
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation
import Testing
@testable import SwiftyJS

/// Network tests against real YouTube players; run with `SWIFTYJS_LIVE=1 swift test --filter Live`
enum Live {
    static var isEnabled: Bool { ProcessInfo.processInfo.environment["SWIFTYJS_LIVE"] == "1" }

    /// How many of the newest registry players to check (`SWIFTYJS_CORPUS`, default 8, capped at registry size)
    static var corpusSize: Int { Int(ProcessInfo.processInfo.environment["SWIFTYJS_CORPUS"] ?? "") ?? 8 }

    static let registryURL = URL(string: "https://raw.githubusercontent.com/SwiftyMedia/Swiphie/config.json/registry/player_configs.json")!

    struct RegistryEntry: Decodable {
        let sig: String?
        let nClass: String?
        let sts: Int?
    }

    static func currentPlayerHash() async throws -> String {
        let (data, _) = try await URLSession.shared.data(from: URL(string: "https://www.youtube.com/iframe_api")!)
        guard let text = String(bytes: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        guard let match = text.firstMatch(of: #/player\\?/([a-z0-9]{8})/#) else {
            throw URLError(.cannotParseResponse)
        }
        return String(match.1)
    }

    static func playerJs(hash: String) async throws -> String {
        let url = URL(string: "https://www.youtube.com/s/player/\(hash)/player_ias.vflset/en_GB/base.js")!
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        guard let js = String(bytes: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        return js
    }

    static func registry() async throws -> [String: RegistryEntry] {
        struct File: Decodable { let players: [String: RegistryEntry] }
        let (data, _) = try await URLSession.shared.data(from: registryURL)
        return try JSONDecoder().decode(File.self, from: data).players
    }
}

@Suite("Live players", .enabled(if: Live.isEnabled), .serialized)
struct LivePlayerTests {
    @Test func currentPlayerCompilesWithoutHints() async throws {
        let hash = try await Live.currentPlayerHash()
        let js = try await Live.playerJs(hash: hash)
        let program = try await PlayerProgram.compile(playerJs: js, playerHash: hash)
        print("player \(hash): \(js.utf8.count) bytes, report \(program.report)")
        #expect(program.canDecipherSignature)
        #expect(program.canTransformN)
        #expect(program.signatureTimestamp != nil)

        let clock = ContinuousClock()
        let started = clock.now
        for index in 0..<200 {
            _ = try await program.transformN("KdrqFlzJXl9EcC\(index)")
        }
        print("200 uncached n calls: \(clock.now - started)")
    }

    /// Swiphie validated registry entries on live streams; SwiftyJS's own derivation must match them
    @Test func derivationMatchesRegistryForRecentPlayers() async throws {
        let registry = try await Live.registry()
        let recent = registry.sorted { ($0.value.sts ?? 0) > ($1.value.sts ?? 0) }.prefix(Live.corpusSize)
        var checked = 0
        for (hash, entry) in recent {
            guard let js = try? await Live.playerJs(hash: hash) else {
                print("player \(hash): not downloadable, skipped")
                continue
            }
            let program = try await PlayerProgram.compile(playerJs: js, playerHash: hash)
            print("player \(hash) sts=\(entry.sts ?? 0): derived sig=\(program.report.signatureExpression ?? "nil") " +
                "n=\(program.report.nClass ?? "nil") in \(Int(program.report.loadMilliseconds))ms; " +
                "registry sig=\(entry.sig ?? "nil") n=\(entry.nClass ?? "nil")")
            #expect(program.report.signatureExpression == entry.sig, "sig mismatch for \(hash)")
            #expect(program.report.nClass == entry.nClass, "nClass mismatch for \(hash)")
            if let sts = entry.sts { #expect(program.signatureTimestamp == sts) }

            // Hinted compile must give identical outputs
            let hinted = try await PlayerProgram.compile(
                playerJs: js,
                playerHash: hash,
                hints: PlayerHints(sig: entry.sig, nClass: entry.nClass, sts: entry.sts)
            )
            #expect(hinted.report.signatureSource == .hint)
            #expect(hinted.report.nSource == .hint)
            let sample = PlayerProgram.sampleSignature
            #expect(try await hinted.decipherSignature(sample) == program.decipherSignature(sample))
            #expect(try await hinted.transformN("abcdefghijklmnop") == program.transformN("abcdefghijklmnop"))
            checked += 1
        }
        #expect(checked >= min(3, Live.corpusSize))
        print("checked \(checked) of \(Live.corpusSize) players")
    }
}
