//
//  ResourceTests.swift
//  SwiftyJSTests
//
//  Created by 686udjie on 07/12/2026.
//

import Foundation
import Testing
@testable import SwiftyJS

/// Priority, memory and re-hinting: what keeps SwiftyJS light for its host app
@Suite("Priority, memory and re-hints")
struct ResourceTests {
    // MARK: - Priority

    @Test func runtimeWorkRunsAtItsPriority() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare, qos: .utility))
        #expect(try await runtime.perform { _ in qos_class_self() } == QOS_CLASS_UTILITY)

        runtime.raisePriority(to: .userInitiated)
        #expect(runtime.qos == .userInitiated)
        #expect(try await runtime.perform { _ in qos_class_self() } == QOS_CLASS_USER_INITIATED)

        // Never lowered
        runtime.raisePriority(to: .background)
        #expect(runtime.qos == .userInitiated)
    }

    @Test func compileRunsAtTheCallersPriority() async throws {
        let program = try await PlayerProgram.compile(playerJs: FakePlayer.source(), priority: .utility)
        #expect(program.runtime.qos == .utility)

        // Playback waiting on a transform raises the runtime
        let output = try await Task(priority: .userInitiated) { try await program.transformN("abcdef") }.value
        #expect(output == FakePlayer.transformN("abcdef"))
        #expect(program.runtime.qos == .userInitiated)
    }

    @Test func aCallerJoiningAPrewarmRaisesIt() async throws {
        let store = PlayerProgramStore(respondsToMemoryPressure: false)
        store.prewarm(hash: "fake0001") {
            try await Task.sleep(nanoseconds: 100_000_000)
            return FakePlayer.source()
        }
        for _ in 0..<200 where await !store.isCompiling(hash: "fake0001") {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let program = try await Task(priority: .userInitiated) {
            try await store.program(hash: "fake0001") {
                Issue.record("the running prewarm should be joined")
                return ""
            }
        }.value
        #expect(program.runtime.qos == .userInitiated)
    }

    @Test func prewarmStaysInTheBackground() async throws {
        let store = PlayerProgramStore(respondsToMemoryPressure: false)
        store.prewarm(hash: "fake0001") { FakePlayer.source() }
        var program: PlayerProgram?
        for _ in 0..<1000 where program == nil {
            program = await store.cachedProgram(hash: "fake0001")
            if program == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        #expect(program?.runtime.qos == .utility)
    }

    // MARK: - Memory

    @Test func olderPlayersRetireWhenIdle() async throws {
        let store = PlayerProgramStore(retireAfter: 0.1, respondsToMemoryPressure: false)
        let old = try await store.program(hash: "h1") { FakePlayer.source() }
        _ = try await store.program(hash: "h2") { FakePlayer.source() }
        #expect(await store.cachedProgram(hash: "h1") != nil)

        // Polled, since a busy machine can run the retire timer late
        var retired = false
        for _ in 0..<100 where !retired {
            try await Task.sleep(nanoseconds: 50_000_000)
            retired = await store.cachedProgram(hash: "h1") == nil
        }
        #expect(retired)
        #expect(await store.cachedProgram(hash: "h2") != nil)
        // A caller still holding the retired program can finish with it
        #expect(try await old.transformN("abcdef") == FakePlayer.transformN("abcdef"))
    }

    @Test func aPlayerInUseIsNotRetired() async throws {
        let store = PlayerProgramStore(retireAfter: 0.2, respondsToMemoryPressure: false)
        _ = try await store.program(hash: "h1") { FakePlayer.source() }
        _ = try await store.program(hash: "h2") { FakePlayer.source() }
        // h1 stays most recently used, so h2 retires instead
        var retired = false
        for _ in 0..<100 where !retired {
            try await Task.sleep(nanoseconds: 50_000_000)
            _ = try await store.program(hash: "h1") { FakePlayer.source() }
            retired = await store.cachedProgram(hash: "h2") == nil
        }
        #expect(retired)
        #expect(await store.cachedProgram(hash: "h1") != nil)
    }

    @Test func memoryPressureDropsPlayers() async throws {
        let store = PlayerProgramStore(retireAfter: nil, respondsToMemoryPressure: false)
        _ = try await store.program(hash: "h1") { FakePlayer.source() }
        let current = try await store.program(hash: "h2") { FakePlayer.source() }
        store.prepareRuntime()
        for _ in 0..<1000 where await !store.hasPreparedRuntime {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        await store.relieve(.warning)
        #expect(await store.cachedProgram(hash: "h1") == nil)
        #expect(await store.cachedProgram(hash: "h2") === current)
        #expect(await !store.hasPreparedRuntime)

        await store.relieve(.critical)
        #expect(await store.cachedProgram(hash: "h2") == nil)
        #expect(try await current.transformN("abcdef") == FakePlayer.transformN("abcdef"))
    }

    // MARK: - Re-hints

    @Test func newHintsReuseTheLoadedPlayer() async throws {
        let store = PlayerProgramStore(respondsToMemoryPressure: false)
        let loads = Loads()
        let load: @Sendable () async throws -> String = {
            loads.add()
            return FakePlayer.source()
        }
        let first = try await store.program(hash: "fake0001", load: load)
        #expect(first.report.signatureSource == .landmark)

        let hints = PlayerHints(sig: "Ea(8,1544,INPUT)", nClass: "Ca")
        let second = try await store.program(hash: "fake0001", hints: hints, load: load)
        #expect(loads.count == 1)
        #expect(second !== first)
        #expect(second.runtime === first.runtime)
        #expect(second.hints == hints)
        #expect(second.report.signatureSource == .hint)
        #expect(second.report.nSource == .hint)
        #expect(await store.cachedProgram(hash: "fake0001") === second)
        #expect(try await store.program(hash: "fake0001", hints: hints, load: load) === second)
        // No hints: whatever's loaded
        #expect(try await store.program(hash: "fake0001", load: load) === second)

        // Both keep working side by side in one runtime
        let sig = PlayerProgram.sampleSignature
        #expect(try await first.decipherSignature(sig) == FakePlayer.decipher(sig))
        #expect(try await second.decipherSignature(sig) == FakePlayer.decipher(sig))
        #expect(try await second.transformN("qwerty") == FakePlayer.transformN("qwerty"))
    }

    @Test func worseHintsNeverLoseATransform() async throws {
        // Without the landmark, only hints can find the signature
        let good = PlayerHints(signature: .function("function(s){return Ea(8,1544,s)}"), nTransform: .urlClass("Ca"))
        let first = try await PlayerProgram.compile(playerJs: FakePlayer.source(withLandmark: false), hints: good)
        #expect(first.canDecipherSignature)

        let stale = try await first.rehinted(PlayerHints(sig: "Zz(INPUT)", nClass: "Zz"))
        #expect(stale.report.signatureSource == .hint)
        #expect(stale.report.nClass == "Ca")
        let sig = PlayerProgram.sampleSignature
        #expect(try await stale.decipherSignature(sig) == FakePlayer.decipher(sig))
    }

    @Test func releasingAProgramKeepsItsSiblingsWorking() async throws {
        var first: PlayerProgram? = try await PlayerProgram.compile(playerJs: FakePlayer.source())
        let second = try await first!.rehinted(PlayerHints(sig: "Ea(8,1544,INPUT)", nClass: "Ca"))
        let runtime = second.runtime
        first = nil
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(!runtime.isClosed)
        #expect(try await second.transformN("abcdef") == FakePlayer.transformN("abcdef"))
    }

    @Test func theRuntimeClosesWithItsLastProgram() async throws {
        var program: PlayerProgram? = try await PlayerProgram.compile(playerJs: FakePlayer.source())
        let runtime = program!.runtime
        program = nil
        for _ in 0..<1000 where !runtime.isClosed {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(runtime.isClosed)
    }

    private final class Loads: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }
}
