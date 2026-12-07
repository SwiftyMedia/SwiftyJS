//
//  PlayerProgram.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation
import JavaScriptCore

/// Errors from `PlayerProgram` and its URL helpers
public enum PlayerProgramError: Error, LocalizedError, Sendable, Equatable {
    /// Player didn't finish loading, usually a browser API the shim lacks
    case loadFailed(String)
    /// Neither transform could be found and checked
    case unsupportedPlayer(String)
    /// No working signature function in this player
    case signatureUnavailable
    /// No working n transform in this player
    case nTransformUnavailable
    /// A transform threw or returned an invalid value
    case transformFailed(String)
    /// Unusable `signatureCipher`, such as one with no `url`
    case invalidCipher(String)

    public var errorDescription: String? {
        switch self {
        case .loadFailed(let reason): return "Player failed to load: \(reason)"
        case .unsupportedPlayer(let reason): return "Unsupported player: \(reason)"
        case .signatureUnavailable: return "No working signature function for this player"
        case .nTransformUnavailable: return "No working n transform for this player"
        case .transformFailed(let reason): return "Transform failed: \(reason)"
        case .invalidCipher(let reason): return "Invalid signatureCipher: \(reason)"
        }
    }
}

/// One YouTube player build loaded in a `JSRuntime`, for deciphering signatures and transforming `n`
/// Uses the first of hint, source landmark or (for `n`) probed URL class that passes a self-check; memoised, thread-safe
public final class PlayerProgram: @unchecked Sendable {
    /// What `compile` found
    public struct Report: Sendable, Equatable {
        /// Where a transform came from: the given hints, the player source, or a probe of the player
        public enum Source: String, Sendable { case hint, landmark, discovery }

        /// The signature call that passed, like `Ea(8,1544,INPUT)`, or `function` for a function hint
        public var signatureExpression: String?
        /// Where the signature function came from; nil when none works
        public var signatureSource: Source?
        /// The URL class used for `n`, or `function` for a function hint
        public var nClass: String?
        /// Where the n transform came from; nil when none works
        public var nSource: Source?
        /// The player's `signatureTimestamp`, for the InnerTube player request
        public var signatureTimestamp: Int?
        /// Time to load the player and check both transforms; just the check for a re-hint
        public var loadMilliseconds: Double
    }

    /// The player build's hash, if given to `compile`
    public let playerHash: String?
    /// The hints this program was checked with, as given; nil if none were
    public let hints: PlayerHints?
    /// What `compile` found
    public let report: Report
    /// The player's `signatureTimestamp`, for the InnerTube player request
    public var signatureTimestamp: Int? { report.signatureTimestamp }
    /// Whether `decipherSignature` can work on this player
    public var canDecipherSignature: Bool { report.signatureSource != nil }
    /// Whether `transformN` can work on this player
    public var canTransformN: Bool { report.nSource != nil }
    /// False once a stuck transform shut the runtime down; `PlayerProgramStore` then recompiles on the next request
    public var isUsable: Bool { !runtime.isClosed }

    /// Default seconds one call into the player (transform or self-check) may run before the runtime is shut down
    static let callTimeout: TimeInterval = 5

    var runtime: JSRuntime { loaded.runtime }
    let memo = Memo()
    /// The loaded player, shared by every program re-hinted from it
    private let loaded: LoadedPlayer
    /// This program's transforms inside the shared runtime
    private let slot: String
    private let derived: PlayerLandmarks.Derived

    static let sampleSignature = "AOq0QJ8wRgIhAKe0Wz3Lsbp7Mok7XlYl6zrG1wFFI1d9kq8y6x5sWwmZAiEAqx0xxw8i1pbkYlcGjyIqC3kMS2TvnHcFzMmfjkPMf0M="
    static let sampleN = "KdrqFlzJXl9EcCwlmEy"

    /// The page the player thinks it runs on
    private static let pageURL = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"

    private static func sourceURL(for hash: String?) -> String {
        "https://www.youtube.com/s/player/\(hash ?? "unknown")/base.js"
    }

    private init(
        playerHash: String?,
        hints: PlayerHints?,
        report: Report,
        derived: PlayerLandmarks.Derived,
        loaded: LoadedPlayer,
        slot: String
    ) {
        self.playerHash = playerHash
        self.hints = hints
        self.report = report
        self.derived = derived
        self.loaded = loaded
        self.slot = slot
    }

    deinit {
        loaded.release(slot)
    }

    // MARK: - Compile

    /// Loads `playerJs` and finds working transforms; throws only if it won't load or neither transform works
    /// Runs at `priority` (the caller's when nil), so a background prewarm stays off the cores playback needs
    public static func compile(
        playerJs: String,
        playerHash: String? = nil,
        hints: PlayerHints? = nil,
        profile: BrowserProfile = .default,
        executionTimeLimit: TimeInterval? = nil,
        priority: TaskPriority? = nil
    ) async throws -> PlayerProgram {
        let qos = DispatchQoS.QoSClass(priority ?? Task.currentPriority)
        let runtime = try makeRuntime(profile: profile, executionTimeLimit: executionTimeLimit, qos: qos)
        return try await compile(playerJs: playerJs, playerHash: playerHash, hints: hints, runtime: runtime, profile: profile)
    }

    /// Fresh runtime with the browser shim ready; read `JSRuntime.Options.executionTimeLimit` before passing a limit
    static func makeRuntime(
        profile: BrowserProfile = .default,
        executionTimeLimit: TimeInterval? = nil,
        qos: DispatchQoS.QoSClass = .userInitiated
    ) throws -> JSRuntime {
        try JSRuntime(options: .init(
            name: "player",
            environment: .browser(profile.at(pageURL)),
            qos: DispatchQoS(qosClass: qos, relativePriority: 0),
            executionTimeLimit: executionTimeLimit
        ))
    }

    /// Compiles into `prepared` (at its own priority) if still open, else into a new runtime at the caller's priority
    static func compile(
        playerJs: String,
        playerHash: String?,
        hints: PlayerHints?,
        runtime prepared: JSRuntime?,
        profile: BrowserProfile = .default,
        callTimeout: TimeInterval = callTimeout
    ) async throws -> PlayerProgram {
        let started = DispatchTime.now().uptimeNanoseconds
        let derived = PlayerLandmarks.derive(from: playerJs)
        let patched = try patch(playerJs)
        let runtime = try prepared.flatMap { $0.isClosed ? nil : $0 }
            ?? makeRuntime(profile: profile, qos: DispatchQoS.QoSClass(Task.currentPriority))
        let loaded = LoadedPlayer(runtime: runtime, label: playerHash ?? "?", callTimeout: callTimeout)

        do {
            try await runtime.run("var __swiftyjs_yt = {};")
            try await runtime.run(patched, sourceURL: sourceURL(for: playerHash))
            guard try await runtime.evaluate("typeof __swiftyjs_yt.scope") == .string("function") else {
                throw PlayerProgramError.loadFailed("player scope hook did not run")
            }
            try await runtime.run(helpers)
        } catch let error as PlayerProgramError {
            runtime.close()
            throw error
        } catch {
            runtime.close()
            throw PlayerProgramError.loadFailed(error.localizedDescription)
        }
        return try await check(
            loaded: loaded,
            playerHash: playerHash,
            candidates: Candidates(hints: hints, derived: derived, previous: nil),
            started: started
        )
    }

    /// The same player checked against `hints` in this runtime, without reloading it (a few ms)
    /// This program keeps working with its own transforms
    public func rehinted(_ hints: PlayerHints?) async throws -> PlayerProgram {
        guard isUsable else { throw PlayerProgramError.loadFailed("runtime was shut down") }
        runtime.raisePriority(to: DispatchQoS.QoSClass(Task.currentPriority))
        return try await Self.check(
            loaded: loaded,
            playerHash: playerHash,
            candidates: Candidates(hints: hints, derived: derived, previous: self),
            started: DispatchTime.now().uptimeNanoseconds
        )
    }

    /// `previous` is the program being re-hinted; what worked for it is tried after the new hints and landmarks,
    /// so a re-hint never loses a transform
    private struct Candidates {
        let hints: PlayerHints?
        let derived: PlayerLandmarks.Derived
        let previous: PlayerProgram?
    }

    /// Picks the transforms for a new slot in `loaded`
    private static func check(
        loaded: LoadedPlayer,
        playerHash: String?,
        candidates: Candidates,
        started: UInt64
    ) async throws -> PlayerProgram {
        let runtime = loaded.runtime
        let slot = loaded.nextSlot()
        let (hints, derived, previous) = (candidates.hints, candidates.derived, candidates.previous)
        var report = Report(loadMilliseconds: 0)
        do {
            _ = try await loaded.call("__swiftyjs_yt.open", [.string(slot)])
            report.signatureTimestamp = hints?.signatureTimestamp ?? derived.signatureTimestamp
            try await pickSignature(from: candidates, player: loaded, slot: slot, report: &report)
            try await pickN(from: candidates, player: loaded, slot: slot, report: &report)
        } catch {
            loaded.release(slot)
            if previous == nil { runtime.close() }
            throw error as? PlayerProgramError ?? PlayerProgramError.loadFailed(error.localizedDescription)
        }
        report.loadMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000

        guard report.signatureSource != nil || report.nSource != nil else {
            loaded.release(slot)
            if previous == nil { runtime.close() }
            throw PlayerProgramError.unsupportedPlayer("no signature or n transform passed the self-check")
        }
        SwiftyJS.log(.info, "player \(playerHash ?? "?") \(previous == nil ? "ready" : "re-hinted") in " +
            "\(Int(report.loadMilliseconds))ms " +
            "sig=\(report.signatureExpression ?? "none")(\(report.signatureSource?.rawValue ?? "-")) " +
            "n=\(report.nClass ?? "none")(\(report.nSource?.rawValue ?? "-"))")
        return PlayerProgram(
            playerHash: playerHash,
            hints: hints,
            report: report,
            derived: derived,
            loaded: loaded,
            slot: slot
        )
    }

    /// Adds `__swiftyjs_yt.scope`, a direct `eval` in the player's IIFE, so hints compile after load and a bad one can't break it
    static func patch(_ playerJs: String) throws -> String {
        guard let offset = PlayerLandmarks.findLast(PlayerLandmarks.scopeMarker, in: playerJs) else {
            throw PlayerProgramError.unsupportedPlayer("no _yt_player scope marker")
        }
        let utf8 = playerJs.utf8
        let split = utf8.index(utf8.startIndex, offsetBy: offset)
        let hook = ";__swiftyjs_yt.scope=function(__swiftyjs_src){return eval(__swiftyjs_src)};"
        return String(playerJs[..<split]) + hook + String(playerJs[split...])
    }

    private static func pickSignature(
        from sources: Candidates,
        player: LoadedPlayer,
        slot: String,
        report: inout Report
    ) async throws {
        struct Candidate {
            let source: String
            let label: String
            let origin: Report.Source
        }
        var candidates: [Candidate] = []
        func add(_ signature: PlayerHints.Signature?, origin: Report.Source) {
            switch signature {
            case .expression(let expression) where PlayerHints.isSafeExpression(expression):
                candidates.append(Candidate(source: functionSource(for: expression), label: expression, origin: origin))
            case .function(let source):
                candidates.append(Candidate(source: "(\(source))", label: "function", origin: origin))
            default:
                break
            }
        }
        add(sources.hints?.signature, origin: .hint)
        add(sources.derived.signatureExpression.map { .expression($0) }, origin: .landmark)
        if let previous = sources.previous, previous.report.signatureSource == .hint {
            add(previous.hints?.signature, origin: .hint)
        }
        var tried: Set<String> = []
        for candidate in candidates where tried.insert(candidate.source).inserted {
            let result = try await player.call(
                "__swiftyjs_yt.trySig",
                [.string(slot), .string(candidate.source), .string(sampleSignature)]
            )
            if let output = result.string, isValidSignature(output, input: sampleSignature) {
                try await commit(slot, "sig", in: player)
                report.signatureExpression = candidate.label
                report.signatureSource = candidate.origin
                return
            }
            SwiftyJS.log(.warn, "signature candidate \(candidate.label) failed self-check: \(result)")
        }
    }

    private static func pickN(
        from sources: Candidates,
        player: LoadedPlayer,
        slot: String,
        report: inout Report
    ) async throws {
        var candidates: [(transform: PlayerHints.NTransform, origin: Report.Source)] = []
        func add(_ transform: PlayerHints.NTransform?, origin: Report.Source) {
            switch transform {
            case .urlClass(let name) where PlayerHints.isSafeIdentifier(name):
                candidates.append((.urlClass(name), origin))
            case .function(let source):
                candidates.append((.function(source), origin))
            default:
                break
            }
        }
        add(sources.hints?.nTransform, origin: .hint)
        add(sources.derived.nClass.map { .urlClass($0) }, origin: .landmark)
        if let previous = sources.previous, previous.report.nSource == .hint {
            add(previous.hints?.nTransform, origin: .hint)
        }
        if let previous = sources.previous, previous.report.nSource == .discovery {
            add(previous.report.nClass.map { .urlClass($0) }, origin: .discovery)
        }
        var tried: Set<PlayerHints.NTransform> = []
        for candidate in candidates where tried.insert(candidate.transform).inserted {
            switch candidate.transform {
            case .urlClass(let name):
                if try await tryNClass(name, slot: slot, in: player) {
                    report.nClass = name
                    report.nSource = candidate.origin
                    return
                }
            case .function(let source):
                let result = try await player.call(
                    "__swiftyjs_yt.tryNFunction",
                    [.string(slot), .string("(\(source))"), .string(sampleN)]
                )
                if let output = result.string, isValidN(output, input: sampleN) {
                    try await commit(slot, "n", in: player)
                    report.nClass = "function"
                    report.nSource = candidate.origin
                    return
                }
                SwiftyJS.log(.warn, "n function failed self-check: \(result)")
            }
        }
        let discovered = try await player.call("__swiftyjs_yt.discoverN", [.string(sampleN)])
        if let name = discovered.array?.first?.string, try await tryNClass(name, slot: slot, in: player) {
            report.nClass = name
            report.nSource = .discovery
        }
    }

    /// Checks one URL class and keeps it for `slot` if it passes
    private static func tryNClass(_ name: String, slot: String, in player: LoadedPlayer) async throws -> Bool {
        let result = try await player.call("__swiftyjs_yt.tryNClass", [.string(slot), .string(name), .string(sampleN)])
        if let output = result.string, isValidN(output, input: sampleN) {
            try await commit(slot, "n", in: player)
            return true
        }
        SwiftyJS.log(.warn, "n class \(name) failed self-check: \(result)")
        return false
    }

    /// Keeps the candidate Swift just checked, so one that failed the check is never used
    private static func commit(_ slot: String, _ which: String, in player: LoadedPlayer) async throws {
        _ = try await player.call("__swiftyjs_yt.commit", [.string(slot), .string(which)])
    }

    private static func functionSource(for expression: String) -> String {
        "(function(__swiftyjs_s){return \(expression.replacingOccurrences(of: "INPUT", with: "__swiftyjs_s"))})"
    }

    /// Deciphering only splices, swaps and reverses, so the output must differ and use only the input's characters
    static func isValidSignature(_ output: String, input: String) -> Bool {
        guard !output.isEmpty, output != input, output.count >= input.count - 10 else { return false }
        var counts: [Character: Int] = [:]
        for char in input { counts[char, default: 0] += 1 }
        for char in output {
            guard let count = counts[char], count > 0 else { return false }
            counts[char] = count - 1
        }
        return true
    }

    static func isValidN(_ output: String, input: String) -> Bool {
        output != input && !output.hasPrefix("enhanced_except")
            && output.wholeMatch(of: #/[A-Za-z0-9_-]{5,}/#) != nil
    }

    // MARK: - Transforms

    /// Calls the player at the caller's priority
    private func call(_ path: String, _ arguments: [JSSnapshot]) async throws -> JSSnapshot {
        runtime.raisePriority(to: DispatchQoS.QoSClass(Task.currentPriority))
        return try await loaded.call(path, arguments)
    }

    /// Deciphers one `s` value from a `signatureCipher`
    public func decipherSignature(_ signature: String) async throws -> String {
        guard canDecipherSignature else { throw PlayerProgramError.signatureUnavailable }
        if let cached = memo.signature(signature) { return cached }
        let result = try await call("__swiftyjs_yt.runSig", [.string(slot), .string(signature)])
        guard let output = result.string, Self.isValidSignature(output, input: signature) else {
            throw PlayerProgramError.transformFailed("signature returned \(result)")
        }
        memo.storeSignature(signature, output)
        return output
    }

    /// Transforms one `n` value from a stream URL
    public func transformN(_ n: String) async throws -> String {
        guard canTransformN else { throw PlayerProgramError.nTransformUnavailable }
        if let cached = memo.n(n) { return cached }
        let result = try await call("__swiftyjs_yt.runN", [.string(slot), .string(n)])
        guard let output = result.string, Self.isValidN(output, input: n) else {
            throw PlayerProgramError.transformFailed("n returned \(result)")
        }
        memo.storeN(n, output)
        return output
    }

    /// Solves many values in one hop; failed entries are left out of the result
    public func solve(signatures: [String] = [], nValues: [String] = []) async throws -> (signatures: [String: String], n: [String: String]) {
        var sigOut: [String: String] = [:]
        var nOut: [String: String] = [:]
        var sigPending: [String] = []
        var nPending: [String] = []
        for sig in Set(signatures) {
            if let hit = memo.signature(sig) {
                sigOut[sig] = hit
            } else if canDecipherSignature {
                sigPending.append(sig)
            }
        }
        for value in Set(nValues) {
            if let hit = memo.n(value) {
                nOut[value] = hit
            } else if canTransformN {
                nPending.append(value)
            }
        }
        guard !sigPending.isEmpty || !nPending.isEmpty else { return (sigOut, nOut) }

        let result = try await call("__swiftyjs_yt.solve", [
            .string(slot),
            .array(sigPending.map { .string($0) }),
            .array(nPending.map { .string($0) })
        ])
        for (input, output) in zip(sigPending, result["s"]?.array ?? []) {
            if let value = output.string, Self.isValidSignature(value, input: input) {
                sigOut[input] = value
                memo.storeSignature(input, value)
            }
        }
        for (input, output) in zip(nPending, result["n"]?.array ?? []) {
            if let value = output.string, Self.isValidN(value, input: input) {
                nOut[input] = value
                memo.storeN(input, value)
            }
        }
        return (sigOut, nOut)
    }

    /// Escape hatch for tools and tests: evaluates `script` in player scope
    public func evaluateInPlayerScope(_ script: String) async throws -> JSSnapshot {
        try await call("__swiftyjs_yt.scope", [.string(script)])
    }

    // MARK: - JS helpers

    /// Each program has its own slot, so programs re-hinted from one load don't overwrite each other
    /// Candidates wait in `next` until Swift checks their output and commits them
    private static let helpers = #"""
    (function (Y) {
      'use strict';
      var P = globalThis._yt_player || {};
      var TEST_URL = 'https://rr1---sn-ab5l6nrr.googlevideo.com/videoplayback?expire=1&n=';
      var slots = {};
      function viaClass(C, n) { return new C(TEST_URL + encodeURIComponent(n), true).get('n'); }
      function str(v) { return typeof v === 'string' ? v : null; }
      function slot(id) { var s = slots[id]; if (!s) throw new Error('no slot ' + id); return s; }
      Y.open = function (id) { slots[id] = { next: {} }; };
      Y.release = function (id) { delete slots[id]; };
      Y.commit = function (id, which) { var s = slot(id); s[which] = s.next[which]; s.next = {}; };
      Y.trySig = function (id, src, sample) {
        try {
          var fn = Y.scope(src), out = fn(sample);
          if (typeof out === 'string') { slot(id).next.sig = fn; return out; }
          return null;
        } catch (e) { return 'error:' + e; }
      };
      Y.tryNClass = function (id, name, sample) {
        try {
          var C = P[name]; if (typeof C !== 'function') return null;
          var out = viaClass(C, sample);
          if (typeof out === 'string' && out !== sample) { slot(id).next.n = function (n) { return viaClass(C, n); }; return out; }
          return str(out);
        } catch (e) { return 'error:' + e; }
      };
      Y.tryNFunction = function (id, src, sample) {
        try {
          var fn = Y.scope(src), out = fn(sample);
          if (typeof out === 'string' && out !== sample) { slot(id).next.n = fn; return out; }
          return null;
        } catch (e) { return 'error:' + e; }
      };
      // Probe URL-like classes (prototype has get and set) for one whose
      // get('n') rewrites the value; only a handful qualify per player
      Y.discoverN = function (sample) {
        var hits = [], keys = Object.keys(P);
        for (var i = 0; i < keys.length; i++) {
          var C = P[keys[i]];
          if (typeof C !== 'function' || !C.prototype) continue;
          if (typeof C.prototype.get !== 'function' || typeof C.prototype.set !== 'function') continue;
          try {
            var out = viaClass(C, sample);
            if (typeof out === 'string' && out !== sample && /^[A-Za-z0-9_-]{5,}$/.test(out)) hits.push(keys[i]);
          } catch (e) {}
        }
        return hits;
      };
      Y.runSig = function (id, s) { return slot(id).sig(s); };
      Y.runN = function (id, n) { return slot(id).n(n); };
      Y.solve = function (id, sigs, ns) {
        var t = slot(id), s = [], n = [];
        for (var i = 0; i < sigs.length; i++) { try { s.push(str(t.sig(sigs[i]))); } catch (e) { s.push(null); } }
        for (var j = 0; j < ns.length; j++) { try { n.push(str(t.n(ns[j]))); } catch (e) { n.push(null); } }
        return { s: s, n: n };
      };
    })(__swiftyjs_yt);
    """#
}

/// One loaded player and its runtime, shared by programs re-hinted from it; the runtime closes when the last is released
final class LoadedPlayer: @unchecked Sendable {
    let runtime: JSRuntime
    let label: String
    let callTimeout: TimeInterval
    private let lock = NSLock()
    private var lastSlot = 0

    init(runtime: JSRuntime, label: String, callTimeout: TimeInterval) {
        self.runtime = runtime
        self.label = label
        self.callTimeout = callTimeout
    }

    /// Calls into the player; shuts the runtime down after `callTimeout` seconds running (queue time doesn't count),
    /// so a stuck transform or hint can't hang its callers
    func call(_ path: String, _ arguments: [JSSnapshot]) async throws -> JSSnapshot {
        do {
            return try await runtime.call(path, arguments, limit: callTimeout)
        } catch JSRuntimeError.timeout {
            SwiftyJS.log(.error, "player \(label) stuck in \(path); runtime shut down")
            throw PlayerProgramError.transformFailed("\(path) timed out after \(callTimeout)s")
        }
    }

    deinit {
        runtime.close()
    }

    func nextSlot() -> String {
        lock.withLock {
            lastSlot += 1
            return "p\(lastSlot)"
        }
    }

    /// Frees a program's transforms; holding `self` keeps the runtime open until the call runs
    func release(_ slot: String) {
        guard !runtime.isClosed else { return }
        Task(priority: .background) { [self] in
            _ = try? await runtime.call("__swiftyjs_yt.release", [.string(slot)])
        }
    }
}

/// Bounded result cache; players are deterministic, so entries never go stale
/// Two generations: a full current one becomes the previous, whose hits are promoted back
final class Memo: @unchecked Sendable {
    private let lock = NSLock()
    private var signatures = Generations()
    private var nValues = Generations()

    init(limit: Int = 512) {
        signatures = Generations(limit: limit)
        nValues = Generations(limit: limit)
    }

    func signature(_ key: String) -> String? { lock.withLock { signatures.get(key) } }
    func n(_ key: String) -> String? { lock.withLock { nValues.get(key) } }
    func storeSignature(_ key: String, _ value: String) { lock.withLock { signatures.set(key, value) } }
    func storeN(_ key: String, _ value: String) { lock.withLock { nValues.set(key, value) } }

    private struct Generations {
        var limit = 512
        var current: [String: String] = [:]
        var previous: [String: String] = [:]

        mutating func get(_ key: String) -> String? {
            if let hit = current[key] { return hit }
            guard let hit = previous[key] else { return nil }
            set(key, hit)
            return hit
        }

        mutating func set(_ key: String, _ value: String) {
            if current.count >= limit {
                previous = current
                current = [:]
            }
            current[key] = value
        }
    }
}
