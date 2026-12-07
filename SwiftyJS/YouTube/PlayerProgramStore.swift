//
//  PlayerProgramStore.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation

/// Keeps compiled players warm, one compile per hash at a time; call `prewarm` as soon as the hash is known
/// Programs from dropped players keep working for callers that still hold them
public actor PlayerProgramStore {
    /// One store shared across the process
    public static let shared = PlayerProgramStore()

    private struct Compile {
        let task: Task<PlayerProgram, Error>
        let handle: CompileHandle
    }

    private struct RehintKey: Hashable {
        let hash: String
        let hints: PlayerHints
    }

    private var programs: [String: PlayerProgram] = [:]
    /// Loaded hashes, least recently used first
    private var order: [String] = []
    private var lastUsed: [String: ContinuousClock.Instant] = [:]
    private var compiles: [String: Compile] = [:]
    private var rehints: [RehintKey: Task<PlayerProgram, Error>] = [:]
    private var failedRehints: Set<RehintKey> = []
    private var failures: [String: (error: Error, at: Date)] = [:]
    private var retirement: Task<Void, Never>?
    private let keep: Int
    private let compileTimeout: TimeInterval
    private let failureCooldown: TimeInterval
    private let retireAfter: TimeInterval?
    private let hintCache: HintCache?
    private let executionTimeLimit: TimeInterval?
    private let pressureWatcher: MemoryPressureWatcher?
    private var spare: JSRuntime?
    private var keepsSpare = false

    /// - Parameters:
    ///   - keep: Most compiled players kept loaded (at least 1)
    ///   - compileTimeout: Seconds allowed for the download, and again for the compile; a stuck compile counts as a failure
    ///   - failureCooldown: Seconds a failed compile is remembered before retrying
    ///   - retireAfter: Seconds an older player stays loaded unused once a newer one is in use; `nil` keeps up to `keep`
    ///   - hintCacheDirectory: Where passing hints are saved, so the next launch compiles with them; `nil` saves nothing
    ///   - executionTimeLimit: CPU seconds one script may run; needs a build flag, see `JSRuntime.Options.executionTimeLimit`
    ///   - respondsToMemoryPressure: On a memory warning keeps only the newest player; on a critical one drops all
    public init(
        keep: Int = 2,
        compileTimeout: TimeInterval = 20,
        failureCooldown: TimeInterval = 60,
        retireAfter: TimeInterval? = 30,
        hintCacheDirectory: URL? = nil,
        executionTimeLimit: TimeInterval? = nil,
        respondsToMemoryPressure: Bool = true
    ) {
        self.keep = max(1, keep)
        self.compileTimeout = compileTimeout
        self.failureCooldown = failureCooldown
        self.retireAfter = retireAfter.map { max(0, $0) }
        self.hintCache = hintCacheDirectory.map(HintCache.init(directory:))
        self.executionTimeLimit = executionTimeLimit
        self.pressureWatcher = respondsToMemoryPressure ? MemoryPressureWatcher() : nil
        pressureWatcher?.start { [weak self] level in
            Task { await self?.relieve(level) }
        }
    }

    /// The program for `hash`, compiled from `load` on first use; concurrent callers share one compile
    /// A broken player's error is rethrown for `failureCooldown` instead of reloading it per stream
    ///
    /// - Parameters:
    ///   - hints: Where the transforms are; new hints are checked in the loaded player without reloading it, `nil` takes it as is
    ///   - priority: Compile priority, the caller's when nil; a higher-priority caller that joins raises it
    public func program(
        hash: String,
        hints: PlayerHints? = nil,
        priority: TaskPriority? = nil,
        load: @escaping @Sendable () async throws -> String
    ) async throws -> PlayerProgram {
        let priority = priority ?? Task.currentPriority
        let base = try await loaded(hash: hash, hints: hints, priority: priority, load: load)
        guard let hints, base.hints != hints else { return base }
        return try await rehinted(base, hash: hash, hints: hints, priority: priority)
    }

    /// Starts compiling in the background; errors are logged, not thrown
    public nonisolated func prewarm(
        hash: String,
        hints: PlayerHints? = nil,
        priority: TaskPriority = .utility,
        load: @escaping @Sendable () async throws -> String
    ) {
        Task(priority: priority) {
            do {
                _ = try await self.program(hash: hash, hints: hints, priority: priority, load: load)
            } catch {
                SwiftyJS.log(.warn, "prewarm of player \(hash) failed: \(error.localizedDescription)")
            }
        }
    }

    /// Builds a runtime with the browser shim in the background, so the next compile only loads the player
    /// Call it at launch; the store then keeps one ready for later compiles
    public nonisolated func prepareRuntime() {
        Task(priority: .utility) {
            guard await self.wantsSpare() else { return }
            do {
                let runtime = try PlayerProgram.makeRuntime(executionTimeLimit: self.executionTimeLimit, qos: .utility)
                await self.keepSpare(runtime)
            } catch {
                SwiftyJS.log(.warn, "runtime prewarm failed: \(error.localizedDescription)")
            }
        }
    }

    /// True when a prepared runtime is waiting for the next compile
    public var hasPreparedRuntime: Bool { spare != nil }

    /// True while `hash` is compiling
    func isCompiling(hash: String) -> Bool { compiles[hash] != nil }

    /// Already-compiled program, without loading anything
    public func cachedProgram(hash: String) -> PlayerProgram? {
        programs[hash].flatMap { $0.isUsable ? $0 : nil }
    }

    /// Drops a program, say after googlevideo rejects its URLs
    public func invalidate(hash: String) {
        drop(hash)
        compiles[hash] = nil
        failures[hash] = nil
        failedRehints = failedRehints.filter { $0.hash != hash }
    }

    /// Drops every program and every remembered failure
    public func removeAll() {
        programs.removeAll()
        order.removeAll()
        lastUsed.removeAll()
        compiles.removeAll()
        failures.removeAll()
        failedRehints.removeAll()
        retirement?.cancel()
        retirement = nil
    }

    // MARK: - Loading

    /// The loaded program for `hash`, compiling it with `hints` if needed
    private func loaded(
        hash: String,
        hints: PlayerHints?,
        priority: TaskPriority,
        load: @escaping @Sendable () async throws -> String
    ) async throws -> PlayerProgram {
        if let ready = programs[hash] {
            if ready.isUsable {
                touch(hash)
                return ready
            }
            SwiftyJS.log(.warn, "player \(hash) runtime was shut down; recompiling")
            invalidate(hash: hash)
        }
        if let failure = failures[hash], Date().timeIntervalSince(failure.at) < failureCooldown {
            throw failure.error
        }
        if let compile = compiles[hash] {
            compile.handle.raise(to: DispatchQoS.QoSClass(priority))
            return try await compile.task.value
        }

        let timeout = compileTimeout
        let cache = hintCache
        let limit = executionTimeLimit
        let prepared = spare.flatMap { $0.isClosed ? nil : $0 }
        spare = nil
        let handle = CompileHandle(qos: DispatchQoS.QoSClass(priority))
        let task = Task<PlayerProgram, Error>(priority: priority) {
            // Build the runtime while the player downloads
            async let made: JSRuntime = {
                let runtime = try prepared ?? PlayerProgram.makeRuntime(executionTimeLimit: limit, qos: handle.qos)
                handle.set(runtime)
                return runtime
            }()
            let playerJs = try await withDeadline(seconds: timeout) { try await load() }
            let runtime = try await made
            do {
                let program = try await withDeadline(seconds: timeout) {
                    try await PlayerProgram.compile(
                        playerJs: playerJs,
                        playerHash: hash,
                        hints: hints ?? cache?.hints(for: hash),
                        runtime: runtime
                    )
                }
                cache?.save(program.verifiedHints, for: hash)
                return program
            } catch is DeadlineExceeded {
                // The player may still be running; shut it down and report it as broken so the cooldown applies
                runtime.poison()
                SwiftyJS.log(.error, "player \(hash) got stuck compiling; runtime shut down")
                throw PlayerProgramError.loadFailed("player got stuck compiling for over \(Int(timeout))s")
            }
        }
        compiles[hash] = Compile(task: task, handle: handle)
        let result = await task.result
        // invalidate(hash:) or removeAll() during the compile drops its result
        let current = compiles[hash]?.task == task
        if current { compiles[hash] = nil }
        if prepared != nil, keepsSpare { prepareRuntime() }
        switch result {
        case .success(let program):
            if current {
                failures[hash] = nil
                store(program, for: hash)
            }
            return program
        case .failure(let error):
            // Remember only broken or stuck players; a failed or slow download may work next time
            if current, error is PlayerProgramError { failures[hash] = (error, Date()) }
            throw error
        }
    }

    /// `base` checked against new `hints` in its runtime; callers with the same hints share one check
    /// If no transform passes, `base` keeps serving and those hints aren't tried again
    private func rehinted(
        _ base: PlayerProgram,
        hash: String,
        hints: PlayerHints,
        priority: TaskPriority
    ) async throws -> PlayerProgram {
        let key = RehintKey(hash: hash, hints: hints)
        if failedRehints.contains(key) { return base }
        if let task = rehints[key] { return try await task.value }

        let task = Task(priority: priority) { try await base.rehinted(hints) }
        rehints[key] = task
        let result = await task.result
        if rehints[key] == task { rehints[key] = nil }
        switch result {
        case .success(let program):
            // Replace `base` only if nothing dropped or replaced it meanwhile
            if programs[hash] === base {
                programs[hash] = program
                touch(hash)
                hintCache?.save(program.verifiedHints, for: hash)
            }
            return program
        case .failure(let error as PlayerProgramError) where base.isUsable:
            SwiftyJS.log(.warn, "player \(hash) failed with new hints, keeping the old ones: \(error.localizedDescription)")
            failedRehints.insert(key)
            return base
        case .failure(let error):
            throw error
        }
    }

    // MARK: - Spare runtime

    private func wantsSpare() -> Bool {
        keepsSpare = true
        return spare == nil
    }

    private func keepSpare(_ runtime: JSRuntime) {
        if spare == nil { spare = runtime } else { runtime.close() }
    }

    // MARK: - Memory

    /// How hard the system is asking for memory back
    enum MemoryPressure: Sendable {
        case warning, critical
    }

    /// A warning keeps only the most recently used player, critical drops all; the prepared runtime goes either way
    func relieve(_ pressure: MemoryPressure) {
        spare?.close()
        spare = nil
        let dropped: ArraySlice<String>
        switch pressure {
        case .warning: dropped = order.dropLast()
        case .critical: dropped = order[...]
        }
        for hash in dropped { drop(hash) }
        if let current = order.last { programs[current]?.runtime.collectGarbage() }
        SwiftyJS.log(.info, "memory \(pressure): dropped \(dropped.count) player(s)")
    }

    // MARK: - Bookkeeping

    private func store(_ program: PlayerProgram, for hash: String) {
        programs[hash] = program
        touch(hash)
        while order.count > keep {
            drop(order[0])
        }
    }

    private func touch(_ hash: String) {
        order.removeAll { $0 == hash }
        order.append(hash)
        lastUsed[hash] = .now
        scheduleRetirement()
    }

    private func drop(_ hash: String) {
        programs[hash] = nil
        order.removeAll { $0 == hash }
        lastUsed[hash] = nil
    }

    /// Wakes when the oldest idle player is due to retire
    private func scheduleRetirement() {
        guard let retireAfter, retirement == nil,
              let oldest = order.dropLast().compactMap({ lastUsed[$0] }).min() else { return }
        let wait = max(.zero, oldest + .seconds(retireAfter) - .now)
        retirement = Task(priority: .background) { [weak self] in
            do { try await Task.sleep(for: wait) } catch { return }
            await self?.retireIdle()
        }
    }

    /// Drops players unused for `retireAfter` seconds, except the most recent
    private func retireIdle() {
        retirement = nil
        guard let retireAfter else { return }
        let due = ContinuousClock.now - .seconds(retireAfter) + .milliseconds(5)
        for hash in order.dropLast() where (lastUsed[hash] ?? due) <= due {
            SwiftyJS.log(.info, "player \(hash) retired after \(Int(retireAfter))s unused")
            drop(hash)
        }
        scheduleRetirement()
    }
}

extension PlayerProgram {
    /// The hints this program passed with, as savable call expressions and class names, not function sources
    var verifiedHints: PlayerHints {
        let sig = report.signatureSource == nil ? nil : report.signatureExpression.flatMap { $0 == "function" ? nil : $0 }
        let nClass = report.nSource == nil ? nil : report.nClass.flatMap { $0 == "function" ? nil : $0 }
        return PlayerHints(sig: sig, nClass: nClass, sts: report.signatureTimestamp)
    }
}

/// Hints per player hash in one small JSON file; only the newest entries are kept
final class HintCache: @unchecked Sendable {
    private let file: URL
    private let lock = NSLock()
    private let limit = 16

    private struct Entry: Codable {
        var sig: String?
        var nClass: String?
        var sts: Int?
        var savedAt: Date
    }

    init(directory: URL) {
        file = directory.appendingPathComponent("swiftyjs-hints.json")
    }

    func hints(for hash: String) -> PlayerHints? {
        lock.withLock {
            guard let entry = load()[hash], entry.sig != nil || entry.nClass != nil else { return nil }
            return PlayerHints(sig: entry.sig, nClass: entry.nClass, sts: entry.sts)
        }
    }

    func save(_ hints: PlayerHints, for hash: String) {
        var sig: String?
        if case .expression(let expression) = hints.signature { sig = expression }
        var nClass: String?
        if case .urlClass(let name) = hints.nTransform { nClass = name }
        guard sig != nil || nClass != nil else { return }
        lock.withLock {
            var entries = load()
            if let old = entries[hash], old.sig == sig, old.nClass == nClass, old.sts == hints.signatureTimestamp { return }
            entries[hash] = Entry(sig: sig, nClass: nClass, sts: hints.signatureTimestamp, savedAt: Date())
            if entries.count > limit {
                let oldest = entries.sorted { $0.value.savedAt < $1.value.savedAt }.prefix(entries.count - limit)
                for (key, _) in oldest { entries[key] = nil }
            }
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(entries).write(to: file, options: .atomic)
            } catch {
                SwiftyJS.log(.warn, "could not save player hints: \(error.localizedDescription)")
            }
        }
    }

    private func load() -> [String: Entry] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }
}

/// A compile's runtime and priority, so a late caller can raise it
private final class CompileHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var current: JSRuntime?
    private var wanted: DispatchQoS.QoSClass

    init(qos: DispatchQoS.QoSClass) {
        wanted = qos
    }

    var qos: DispatchQoS.QoSClass { lock.withLock { wanted } }

    func set(_ runtime: JSRuntime) {
        let qos = lock.withLock {
            current = runtime
            return wanted
        }
        runtime.raisePriority(to: qos)
    }

    func raise(to qos: DispatchQoS.QoSClass) {
        let runtime: JSRuntime? = lock.withLock {
            if qos.rank > wanted.rank { wanted = qos }
            return current
        }
        runtime?.raisePriority(to: qos)
    }
}

/// Forwards the system's memory warnings until it is released
private final class MemoryPressureWatcher: @unchecked Sendable {
    private let lock = NSLock()
    private var source: DispatchSourceMemoryPressure?

    func start(_ handler: @escaping @Sendable (PlayerProgramStore.MemoryPressure) -> Void) {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak source] in
            guard let event = source?.data else { return }
            handler(event.contains(.critical) ? .critical : .warning)
        }
        lock.withLock { self.source = source }
        source.activate()
    }

    deinit {
        source?.cancel()
    }
}
