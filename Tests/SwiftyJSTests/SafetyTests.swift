//
//  SafetyTests.swift
//  SwiftyJSTests
//
//  Created by 686udjie on 07/12/2026.
//

import Foundation
import Testing
@testable import SwiftyJS

/// Scripts that used to crash the host app or hang their callers
@Suite("Hostile input and shutdown")
struct SafetyTests {
    private static let busy = "function busy(ms) { var end = Date.now() + ms; while (Date.now() < end) {} return ms; }"

    @Test func hugeTimerDelaysDoNotCrash() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        try await runtime.run("setTimeout(function () {}, 1e16); setInterval(function () {}, Infinity); setTimeout(function () {}, -5)")
        #expect(try await runtime.evaluate("1 + 1") == .number(2))
    }

    @Test func hugeArraysThrowInsteadOfCrashing() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        for length in ["2 ** 31", "2 ** 32 - 1", "2e6"] {
            await #expect(throws: JSRuntimeError.tooLarge(JSSnapshot.maxValues)) {
                _ = try await runtime.evaluate("var a = []; a.length = \(length); a")
            }
        }
        #expect(try await runtime.evaluate("[1, [2, 3]]") == .array([1, .array([2, 3])]))
    }

    @Test func cyclesBecomeUndefinedAndSharedObjectsAreCopied() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        #expect(try await runtime.evaluate("var o = {name: 'x'}; o.me = o; o") == .object(["name": "x", "me": .undefined]))
        #expect(try await runtime.evaluate("var s = {v: 1}; ({a: s, b: [s]})") == .object(["a": .object(["v": 1]), "b": .array([.object(["v": 1])])]))
    }

    @Test func domObjectsComeBackQuickly() async throws {
        let runtime = try JSRuntime(options: .init(environment: .browser()))
        let start = Date()
        for script in ["document.body", "document", "window"] {
            do {
                _ = try await withDeadline(seconds: 10) { try await runtime.evaluate(script) }
            } catch JSRuntimeError.tooLarge {
                // Also fine; the point is that it returns
            }
        }
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(try await runtime.evaluate("1 + 1") == .number(2))
    }

    @Test func callsQueuedBehindAStuckCallFailFast() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        try await runtime.run(Self.busy + " function one() { return 1; }")
        let start = Date()
        let stuck = Task { try await runtime.call("busy", [.number(1500)], limit: 0.2) }
        try await Task.sleep(nanoseconds: 20_000_000)
        await #expect(throws: JSRuntimeError.closed) { _ = try await runtime.call("one", limit: 5) }
        await #expect(throws: JSRuntimeError.closed) { _ = try await runtime.evaluate("1") }
        #expect(Date().timeIntervalSince(start) < 1)
        await #expect(throws: JSRuntimeError.timeout(0.2)) { _ = try await stuck.value }
    }

    @Test func timeoutsFireWhileEveryCoreIsBusy() async throws {
        // A stuck script on every core used to hold the timeouts back until one of them finished
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let runtimes = try (0...cores).map { _ in try JSRuntime(options: .init(environment: .bare)) }
        for runtime in runtimes { try await runtime.run(Self.busy) }
        let start = Date()
        let calls = runtimes.map { runtime in
            Task { try await runtime.call("busy", [.number(1000)], limit: 0.1) }
        }
        for call in calls {
            await #expect(throws: JSRuntimeError.timeout(0.1)) { _ = try await call.value }
        }
        #expect(Date().timeIntervalSince(start) < 0.7)
    }

    @Test func closeEndsPendingAsyncCalls() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        let start = Date()
        let pending = Task { try await runtime.evaluateAsync("new Promise(function (r) { setTimeout(r, 2000); })", timeout: 5) }
        try await Task.sleep(nanoseconds: 50_000_000)
        runtime.close()
        await #expect(throws: JSRuntimeError.closed) { _ = try await pending.value }
        #expect(Date().timeIntervalSince(start) < 1)
        await #expect(throws: JSRuntimeError.closed) { _ = try await runtime.evaluate("1") }
    }

    @Test func aStuckHintCannotHangARehint() async throws {
        let program = try await PlayerProgram.compile(
            playerJs: FakePlayer.source(),
            playerHash: "fake0001",
            hints: nil,
            runtime: nil,
            callTimeout: 0.3
        )
        let stuck = PlayerHints(signature: .function("function (a) { var end = Date.now() + 1500; while (Date.now() < end) {} return a; }"))
        let start = Date()
        await #expect(throws: PlayerProgramError.self) { _ = try await program.rehinted(stuck) }
        #expect(Date().timeIntervalSince(start) < 1.2)
        #expect(!program.isUsable)
    }

    @Test func aStuckCompileIsRememberedForTheCooldown() async throws {
        let store = PlayerProgramStore(compileTimeout: 0.3, failureCooldown: 60, respondsToMemoryPressure: false)
        let loads = Calls()
        let stuckPlayer = "var __end = Date.now() + 1500; while (Date.now() < __end) {}\n" + FakePlayer.source()
        let load: @Sendable () async throws -> String = {
            loads.add()
            return stuckPlayer
        }
        let start = Date()
        await #expect(throws: PlayerProgramError.self) { _ = try await store.program(hash: "stuck001", load: load) }
        await #expect(throws: PlayerProgramError.self) { _ = try await store.program(hash: "stuck001", load: load) }
        #expect(loads.count == 1)
        #expect(Date().timeIntervalSince(start) < 1.2)
    }

    @Test func aSlowDownloadIsNotRemembered() async throws {
        let store = PlayerProgramStore(compileTimeout: 0.2, respondsToMemoryPressure: false)
        let loads = Calls()
        await #expect(throws: DeadlineExceeded.self) {
            _ = try await store.program(hash: "slow0001") {
                loads.add()
                try await Task.sleep(nanoseconds: 1_000_000_000)
                return FakePlayer.source()
            }
        }
        let program = try await store.program(hash: "slow0001") {
            loads.add()
            return FakePlayer.source()
        }
        #expect(program.isUsable)
        #expect(loads.count == 2)
    }
}

/// Counts calls from any thread
private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}
