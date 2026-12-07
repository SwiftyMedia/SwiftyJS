//
//  StoreTests.swift
//  SwiftyJSTests
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation
import Testing
@testable import SwiftyJS

@Suite("Store, cache and recovery")
struct StoreTests {
    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("swiftyjs-\(UUID().uuidString)")
    }

    @Test func savedHintsReplaceTheSearchOnTheNextLaunch() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = PlayerProgramStore(hintCacheDirectory: directory)
        let found = try await first.program(hash: "fake0001") {
            FakePlayer.source()
        }
        #expect(found.report.signatureSource == .landmark)

        // Without the landmark, the player can only find its signature through saved hints
        let second = PlayerProgramStore(hintCacheDirectory: directory)
        let reused = try await second.program(hash: "fake0001") {
            FakePlayer.source(withLandmark: false)
        }
        #expect(reused.report.signatureSource == .hint)
        #expect(reused.report.nSource == .hint)
        #expect(try await reused.decipherSignature(PlayerProgram.sampleSignature) == FakePlayer.decipher(PlayerProgram.sampleSignature))
    }

    @Test func recompilesAfterTheRuntimeIsShutDown() async throws {
        let store = PlayerProgramStore()
        let first = try await store.program(hash: "fake0001") {
            FakePlayer.source()
        }
        first.runtime.poison()
        #expect(!first.isUsable)
        #expect(await store.cachedProgram(hash: "fake0001") == nil)

        let second = try await store.program(hash: "fake0001") {
            FakePlayer.source()
        }
        #expect(second !== first)
        #expect(second.isUsable)
        #expect(try await second.transformN("abcdef") == FakePlayer.transformN("abcdef"))
        await #expect(throws: JSRuntimeError.closed) { try await first.runtime.evaluate("1") }
    }

    @Test func usesThePreparedRuntime() async throws {
        let store = PlayerProgramStore()
        store.prepareRuntime()
        for _ in 0..<1000 where await !store.hasPreparedRuntime {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(await store.hasPreparedRuntime)
        let program = try await store.program(hash: "fake0001") {
            FakePlayer.source()
        }
        #expect(program.canDecipherSignature)
        // A replacement gets prepared for the next compile
        for _ in 0..<1000 where await !store.hasPreparedRuntime {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(await store.hasPreparedRuntime)
    }

    @Test func memoKeepsRecentValues() {
        let memo = Memo(limit: 2)
        memo.storeN("a", "1")
        memo.storeN("b", "2")
        // a and b move to the previous generation
        memo.storeN("c", "3")
        // a gets promoted
        #expect(memo.n("a") == "1")
        // c and a move back; b is dropped
        memo.storeN("d", "4")
        #expect(memo.n("a") == "1")
        #expect(memo.n("c") == "3")
        #expect(memo.n("d") == "4")
        #expect(memo.n("b") == nil)
    }

    @Test func rejectsSignaturesThatAreNotARearrangement() {
        let input = PlayerProgram.sampleSignature
        #expect(PlayerProgram.isValidSignature(FakePlayer.decipher(input), input: input))
        #expect(!PlayerProgram.isValidSignature(input, input: input))
        #expect(!PlayerProgram.isValidSignature("", input: input))
        #expect(!PlayerProgram.isValidSignature(String(input.prefix(10)), input: input))
        #expect(!PlayerProgram.isValidSignature(input.replacingOccurrences(of: "A", with: "#"), input: input))
    }

    @Test func deadlineReturnsFastResults() async throws {
        let value = try await withDeadline(seconds: 5) { 42 }
        #expect(value == 42)
    }

    @Test func callingAMissingOrNonFunctionThrows() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        try await runtime.run("var notAFunction = 1; var ns = { fn: function () { return 7; } };")
        await #expect(throws: JSRuntimeError.notCallable("missing")) { try await runtime.call("missing") }
        await #expect(throws: JSRuntimeError.notCallable("notAFunction")) { try await runtime.call("notAFunction") }
        #expect(try await runtime.call("ns.fn") == .number(7))
    }

    @Test func downloadFailuresAreNotRemembered() async throws {
        struct Offline: Error {}
        let store = PlayerProgramStore()
        await #expect(throws: Offline.self) {
            try await store.program(hash: "fake0001") { throw Offline() }
        }
        let program = try await store.program(hash: "fake0001") {
            FakePlayer.source()
        }
        #expect(program.isUsable)
    }

    @Test func brokenPlayersAreRemembered() async throws {
        let store = PlayerProgramStore()
        await #expect(throws: PlayerProgramError.self) {
            try await store.program(hash: "broken") { "var x = 1;" }
        }
        await #expect(throws: PlayerProgramError.self) {
            try await store.program(hash: "broken") {
                Issue.record("a remembered failure should not reload")
                return ""
            }
        }
    }

    @Test func invalidatingDuringACompileDropsItsResult() async throws {
        let store = PlayerProgramStore()
        let compiling = Task {
            try await store.program(hash: "fake0001") {
                try await Task.sleep(nanoseconds: 100_000_000)
                return FakePlayer.source()
            }
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await store.invalidate(hash: "fake0001")
        _ = try await compiling.value
        #expect(await store.cachedProgram(hash: "fake0001") == nil)
    }

    @Test func callLimitIgnoresTimeSpentQueued() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        try await runtime.run("function busy(ms) { var end = Date.now() + ms; while (Date.now() < end) {} return ms; }")
        // Three 150 ms calls queued at once: the last waits 300 ms but runs well inside its 250 ms limit
        async let first = runtime.call("busy", [.number(150)], limit: 0.25)
        async let second = runtime.call("busy", [.number(150)], limit: 0.25)
        async let third = runtime.call("busy", [.number(150)], limit: 0.25)
        let results = try await [first, second, third]
        #expect(results == [.number(150), .number(150), .number(150)])
        #expect(!runtime.isClosed)
    }

    @Test func callLimitClosesAStuckRuntime() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        // Bounded so the abandoned thread frees up after the test
        try await runtime.run("function spin() { var end = Date.now() + 2000; while (Date.now() < end) {} }")
        await #expect(throws: JSRuntimeError.timeout(0.1)) { try await runtime.call("spin", limit: 0.1) }
        #expect(runtime.isClosed)
    }

    @Test(.enabled(if: JSRuntime.supportsExecutionTimeLimit))
    func executionTimeLimitStopsRunawayScripts() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare, executionTimeLimit: 0.2))
        let started = Date()
        await #expect(throws: JSRuntimeError.self) { try await runtime.run("for (;;) {}") }
        #expect(Date().timeIntervalSince(started) < 2)
    }

    @Test(.disabled(if: JSRuntime.supportsExecutionTimeLimit))
    func executionTimeLimitIsIgnoredWithoutTheBuildFlag() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare, executionTimeLimit: 0.2))
        #expect(try await runtime.evaluate("1 + 1") == .number(2))
    }

    @Test func deadlineFollowsCallerCancellation() async throws {
        let task = Task { try await withDeadline(seconds: 30) { try await Task.sleep(nanoseconds: 10_000_000_000) } }
        task.cancel()
        let started = Date()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(Date().timeIntervalSince(started) < 1)
    }

    @Test func infiniteDeadlineDoesNotCrash() async throws {
        #expect(try await withDeadline(seconds: .infinity) { 1 } == 1)
    }
}
