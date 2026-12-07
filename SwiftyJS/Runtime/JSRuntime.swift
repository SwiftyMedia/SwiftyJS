//
//  JSRuntime.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation
import JavaScriptCore
import os

/// Headless JavaScript environment on JavaScriptCore, with its own VM and serial queue so runtimes run in parallel
/// Adds native timers, `atob`, `TextEncoder`, `crypto` and more, plus an optional browser shim (`window`, `document`, ...)
public final class JSRuntime: @unchecked Sendable {
    /// Runtime setup
    public struct Options: Sendable {
        /// Label for the runtime's queue, context and log lines
        public var name: String
        /// What the global scope provides
        public var environment: JSEnvironment
        /// Starting quality of service; `raisePriority(to:)` can raise it later
        public var qos: DispatchQoS
        /// CPU seconds one evaluation or call may use before JavaScriptCore throws; `nil` (default) means no limit
        /// Uses a private JavaScriptCore function, so it's only compiled in with `SWIFTYJS_EXECUTION_TIME_LIMIT=1`
        /// (see `supportsExecutionTimeLimit`), otherwise ignored; without it a stuck call can only be abandoned
        public var executionTimeLimit: TimeInterval?

        public init(
            name: String = "SwiftyJS",
            environment: JSEnvironment = .browser(),
            qos: DispatchQoS = .userInitiated,
            executionTimeLimit: TimeInterval? = nil
        ) {
            self.name = name
            self.environment = environment
            self.qos = qos
            self.executionTimeLimit = executionTimeLimit
        }
    }

    /// Runtime label, from `Options.name`
    public let name: String

    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<UInt8>()
    /// Timeouts get their own queue; global queues get no new thread while stuck scripts keep every core busy
    private static let watchdog = DispatchQueue(label: "swiftyjs.watchdog", qos: .userInteractive)
    private let startUptime = DispatchTime.now().uptimeNanoseconds

    // Queue-confined state
    private var context: JSContext?
    private var fireTimer: JSValue?
    private var timers: [Int: DispatchWorkItem] = [:]
    private var lastException: JSValue?
    private var poisoned = false
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let priority: OSAllocatedUnfairLock<DispatchQoS.QoSClass>

    /// Behind a lock so `close()` can fail waiting calls even while the queue is stuck
    private struct State {
        var closed = false
        var nextWaiter: UInt64 = 0
        /// Calls still waiting for a result; each one fails itself with `.closed`
        var waiting: [UInt64: @Sendable () -> Void] = [:]
    }

    public init(options: Options = Options()) throws {
        name = options.name
        priority = OSAllocatedUnfairLock(initialState: options.qos.qosClass)
        queue = DispatchQueue(label: "swiftyjs.runtime.\(options.name)", qos: options.qos)
        queue.setSpecific(key: queueKey, value: 1)
        try queue.sync { try setUp(environment: options.environment) }
        if let limit = options.executionTimeLimit {
            try queue.sync { try applyExecutionTimeLimit(limit) }
        }
    }

    deinit {
        // Queued blocks retain the runtime, so nothing else can touch `timers` here
        for item in timers.values { item.cancel() }
    }

    // MARK: - Public API

    /// Evaluates `script` and returns a copy of its completion value
    public func evaluate(_ script: String, sourceURL: String? = nil) async throws -> JSSnapshot {
        try await perform { [self] context in
            let value = try checked { evaluateRaw(script, sourceURL: sourceURL, in: context) }
            return try JSSnapshot.capture(value, in: context)
        }
    }

    /// Evaluates `script` for side effects only; skips copying the result
    public func run(_ script: String, sourceURL: String? = nil) async throws {
        try await perform { [self] context in
            _ = try checked { evaluateRaw(script, sourceURL: sourceURL, in: context) }
        }
    }

    /// Calls the global function at `path` (`"fn"` or `"ns.fn"`)
    public func call(_ path: String, _ arguments: [JSSnapshot] = []) async throws -> JSSnapshot {
        try await perform { [self] context in
            let value = try callRaw(path, arguments.map { $0.makeValue(in: context) }, in: context)
            return try JSSnapshot.capture(value, in: context)
        }
    }

    /// Like `call`, but throws `.timeout` after `limit` seconds of running time (queue time doesn't count)
    /// A timeout closes the runtime, since a stuck script can't be stopped without `executionTimeLimit`
    public func call(_ path: String, _ arguments: [JSSnapshot] = [], limit: TimeInterval) async throws -> JSSnapshot {
        try await enqueue { [self] (once: Once<JSSnapshot>) in
            let watchdog = DispatchWorkItem { [weak self] in
                // Close first so the caller already sees `isClosed` when it gets `.timeout`
                once.resume(.failure(JSRuntimeError.timeout(limit))) { self?.poison() }
            }
            Self.watchdog.asyncAfter(deadline: .now() + max(0, limit), execute: watchdog)
            once.resume(Result {
                let context = try liveContext()
                let value = try callRaw(path, arguments.map { $0.makeValue(in: context) }, in: context)
                return try JSSnapshot.capture(value, in: context)
            })
            watchdog.cancel()
        }
    }

    /// Evaluates `script`; if it yields a promise, waits for it to settle
    public func evaluateAsync(
        _ script: String,
        sourceURL: String? = nil,
        timeout: TimeInterval = 30
    ) async throws -> JSSnapshot {
        try await enqueue { [self] (once: Once<JSSnapshot>) in
            do {
                let context = try liveContext()
                let value = try checked { evaluateRaw(script, sourceURL: sourceURL, in: context) }
                try settle(value, in: context, timeout: timeout, once: once)
            } catch {
                once.resume(.failure(error))
            }
        }
    }

    /// Calls the function at `path`; if it returns a promise, waits for it
    public func callAsync(
        _ path: String,
        _ arguments: [JSSnapshot] = [],
        timeout: TimeInterval = 30
    ) async throws -> JSSnapshot {
        try await enqueue { [self] (once: Once<JSSnapshot>) in
            do {
                let context = try liveContext()
                let value = try callRaw(path, arguments.map { $0.makeValue(in: context) }, in: context)
                try settle(value, in: context, timeout: timeout, once: once)
            } catch {
                once.resume(.failure(error))
            }
        }
    }

    /// Runs `body` on the runtime queue and throws any JS exception it leaves pending; don't keep `JSValue`s past `body`
    public func perform<T: Sendable>(_ body: @escaping @Sendable (JSContext) throws -> T) async throws -> T {
        try await enqueue { [self] (once: Once<T>) in
            once.resume(Result {
                let context = try liveContext()
                return try checked { try body(context) }
            })
        }
    }

    /// Sync `perform` for callers already off the main thread
    public func performSync<T>(_ body: (JSContext) throws -> T) throws -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            let context = try liveContext()
            return try checked { try body(context) }
        }
        return try queue.sync {
            let context = try liveContext()
            return try checked { try body(context) }
        }
    }

    /// True once the runtime is closed or poisoned; every later call throws `.closed`
    public var isClosed: Bool { state.withLock { $0.closed } }

    /// QoS the runtime's work runs at
    public var qos: DispatchQoS.QoSClass { priority.withLock { $0 } }

    /// Raises running, queued and later work to `qos`; never lowers it
    public func raisePriority(to qos: DispatchQoS.QoSClass) {
        let raised = priority.withLock { current -> Bool in
            guard qos.rank > current.rank else { return false }
            current = qos
            return true
        }
        // An empty higher-QoS block makes GCD boost the whole queue until it runs
        if raised {
            queue.async(qos: DispatchQoS(qosClass: qos, relativePriority: 0), flags: .enforceQoS) {}
        }
    }

    /// Asks JavaScriptCore to collect garbage now, say on memory pressure
    public func collectGarbage() {
        submit { [self] in
            guard let ref = context?.jsGlobalContextRef else { return }
            JSGarbageCollect(ref)
        }
    }

    /// Cancels timers and frees the VM; waiting and later calls throw `.closed`
    public func close() {
        markClosed()
        submit { [self] in tearDown() }
    }

    /// Closes the runtime after a timeout; JavaScriptCore has no public way to interrupt running code
    func poison() {
        markClosed()
        submit { [self] in
            poisoned = true
            tearDown()
        }
    }

    /// Fails every waiting call now so none hangs behind a stuck script or a promise that never settles
    private func markClosed() {
        let waiting = state.withLock { state -> [@Sendable () -> Void] in
            state.closed = true
            defer { state.waiting.removeAll() }
            return Array(state.waiting.values)
        }
        for fail in waiting { fail() }
    }

    /// Queues `work`, which resumes the `Once` it gets; closing the runtime first resumes it with `.closed`
    private func enqueue<T: Sendable>(_ work: @escaping @Sendable (Once<T>) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let id = state.withLock { state -> UInt64 in
                state.nextWaiter += 1
                return state.nextWaiter
            }
            let once = Once(continuation) { [weak self] in
                _ = self?.state.withLock { $0.waiting.removeValue(forKey: id) }
            }
            let registered = state.withLock { state -> Bool in
                guard !state.closed else { return false }
                state.waiting[id] = { once.resume(.failure(JSRuntimeError.closed)) }
                return true
            }
            guard registered else {
                once.resume(.failure(JSRuntimeError.closed))
                return
            }
            submit { work(once) }
        }
    }

    /// Queues `work` at the runtime's current priority
    private func submit(_ work: @escaping @Sendable () -> Void) {
        queue.async(qos: DispatchQoS(qosClass: qos, relativePriority: 0), flags: .enforceQoS, execute: work)
    }

    // MARK: - Setup

    private func setUp(environment: JSEnvironment) throws {
        guard let virtualMachine = JSVirtualMachine(), let context = JSContext(virtualMachine: virtualMachine) else {
            throw JSRuntimeError.closed
        }
        context.name = name
        context.exceptionHandler = { [weak self] _, exception in
            self?.lastException = exception
        }
        self.context = context

        context.setObject(makeNatives(in: context), forKeyedSubscript: "__swiftyjs_native" as NSString)
        _ = try checked { context.evaluateScript(JSPrelude.core, withSourceURL: URL(string: "swiftyjs://prelude.js")) }
        fireTimer = context.objectForKeyedSubscript("__swiftyjs_fireTimer")
        context.evaluateScript("delete globalThis.__swiftyjs_fireTimer; delete globalThis.__swiftyjs_native;")

        if case .browser(let profile) = environment {
            _ = try checked {
                context.evaluateScript(BrowserShim.script(for: profile), withSourceURL: URL(string: "swiftyjs://browser.js"))
            }
        }
    }

    /// Whether this build can apply `Options.executionTimeLimit` (needs `SWIFTYJS_EXECUTION_TIME_LIMIT=1`)
    public static var supportsExecutionTimeLimit: Bool {
        #if SWIFTYJS_EXECUTION_TIME_LIMIT
        return setExecutionTimeLimit != nil
        #else
        return false
        #endif
    }

    #if SWIFTYJS_EXECUTION_TIME_LIMIT
    private typealias ShouldTerminate = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
    private typealias SetExecutionTimeLimit = @convention(c) (JSContextGroupRef?, Double, ShouldTerminate?, UnsafeMutableRawPointer?) -> Void

    /// `JSContextGroupSetExecutionTimeLimit`, if this JavaScriptCore exports it
    private static let setExecutionTimeLimit: SetExecutionTimeLimit? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else {
            return nil
        }
        return unsafeBitCast(symbol, to: SetExecutionTimeLimit.self)
    }()
    #endif

    private func applyExecutionTimeLimit(_ limit: TimeInterval) throws {
        guard let context, let ref = context.jsGlobalContextRef else { throw JSRuntimeError.closed }
        #if SWIFTYJS_EXECUTION_TIME_LIMIT
        guard let set = Self.setExecutionTimeLimit else {
            SwiftyJS.log(.warn, "[\(name)] execution time limit unavailable; stuck scripts can only be abandoned")
            return
        }
        // nil callback means "always terminate" once the limit is hit
        set(JSContextGetGroup(ref), max(0.001, limit), nil, nil)
        #else
        _ = ref
        SwiftyJS.log(.warn, "[\(name)] executionTimeLimit ignored: build with SWIFTYJS_EXECUTION_TIME_LIMIT=1 to enable it")
        #endif
    }

    private func tearDown() {
        for item in timers.values { item.cancel() }
        timers.removeAll()
        fireTimer = nil
        context?.exceptionHandler = nil
        context = nil
    }

    private func liveContext() throws -> JSContext {
        guard let context, !poisoned, !isClosed else { throw JSRuntimeError.closed }
        return context
    }

    // MARK: - Evaluation helpers (queue only)

    private func evaluateRaw(_ script: String, sourceURL: String?, in context: JSContext) -> JSValue? {
        if let sourceURL, let url = URL(string: sourceURL) {
            return context.evaluateScript(script, withSourceURL: url)
        }
        return context.evaluateScript(script)
    }

    private func callRaw(_ path: String, _ arguments: [JSValue], in context: JSContext) throws -> JSValue? {
        var owner: JSValue = context.globalObject
        var target: JSValue? = context.globalObject
        for component in path.split(separator: ".") {
            guard let current = target, !current.isUndefined, !current.isNull else { break }
            owner = current
            target = current.forProperty(String(component))
        }
        guard let function = target, Self.isFunction(function, in: context) else {
            throw JSRuntimeError.notCallable(path)
        }
        let argsArray = JSValue(newArrayIn: context)!
        for (index, argument) in arguments.enumerated() {
            argsArray.setValue(argument, at: index)
        }
        return try checked { function.invokeMethod("apply", withArguments: [owner, argsArray]) }
    }

    private func checked<T>(_ body: () throws -> T) throws -> T {
        lastException = nil
        let result = try body()
        if let exception = lastException {
            lastException = nil
            throw Self.error(from: exception)
        }
        return result
    }

    static func error(from exception: JSValue) -> JSRuntimeError {
        let message = exception.toString() ?? "unknown"
        let stack = exception.forProperty("stack")?.toString()
        return .exception(message: message, stack: stack == "undefined" ? nil : stack)
    }

    /// Resolves `once` with `value`, or with its settled result if it's thenable
    private func settle(_ value: JSValue?, in context: JSContext, timeout: TimeInterval, once: Once<JSSnapshot>) throws {
        guard let value, value.isObject, let then = value.forProperty("then"), Self.isFunction(then, in: context) else {
            once.resume(.success(try JSSnapshot.capture(value, in: context)))
            return
        }
        let onFulfilled: @convention(block) (JSValue?) -> Void = { result in
            guard let current = JSContext.current() else { return }
            once.resume(Result { try JSSnapshot.capture(result, in: current) })
        }
        let onRejected: @convention(block) (JSValue?) -> Void = { reason in
            once.resume(.failure(JSRuntimeError.rejected(Self.describe(reason))))
        }
        _ = try checked {
            value.invokeMethod("then", withArguments: [
                JSValue(object: onFulfilled, in: context) as Any,
                JSValue(object: onRejected, in: context) as Any
            ])
        }
        // Off the runtime queue so the timeout still fires if a timer callback gets stuck
        Self.watchdog.asyncAfter(deadline: .now() + timeout) {
            once.resume(.failure(JSRuntimeError.timeout(timeout)))
        }
    }

    static func isFunction(_ value: JSValue, in context: JSContext) -> Bool {
        guard let ctxRef = context.jsGlobalContextRef, let valueRef = value.jsValueRef,
              JSValueIsObject(ctxRef, valueRef), let object = JSValueToObject(ctxRef, valueRef, nil) else {
            return false
        }
        return JSObjectIsFunction(ctxRef, object)
    }

    static func describe(_ value: JSValue?) -> String {
        guard let value else { return "undefined" }
        if value.isObject, let message = value.forProperty("message"), message.isString {
            return message.toString() ?? "error"
        }
        return value.toString() ?? "undefined"
    }

    // MARK: - Natives

    private func makeNatives(in context: JSContext) -> JSValue {
        let natives = JSValue(newObjectIn: context)!
        let setTimer: @convention(block) (Int, Double) -> Void = { [weak self] id, delay in
            self?.scheduleTimer(id: id, delayMs: delay)
        }
        let clearTimer: @convention(block) (Int) -> Void = { [weak self] id in
            self?.timers.removeValue(forKey: id)?.cancel()
        }
        let now: @convention(block) () -> Double = { [startUptime] in
            Double(DispatchTime.now().uptimeNanoseconds - startUptime) / 1_000_000
        }
        let log: @convention(block) (String, String) -> Void = { [name] level, message in
            SwiftyJS.log(JSLogLevel(rawValue: level) ?? .info, "[\(name)] \(message)")
        }
        natives.setObject(setTimer, forKeyedSubscript: "setTimer" as NSString)
        natives.setObject(clearTimer, forKeyedSubscript: "clearTimer" as NSString)
        natives.setObject(now, forKeyedSubscript: "now" as NSString)
        natives.setObject(log, forKeyedSubscript: "log" as NSString)
        Natives.install(on: natives, in: context)
        return natives
    }

    private func scheduleTimer(id: Int, delayMs: Double) {
        timers.removeValue(forKey: id)?.cancel()
        let item = DispatchWorkItem(qos: DispatchQoS(qosClass: qos, relativePriority: 0), flags: .enforceQoS) { [weak self] in
            self?.runTimer(id: id)
        }
        timers[id] = item
        // Capped at 2^31-1 ms (about 24.8 days), the longest delay browsers support
        let delay = delayMs.isFinite ? min(max(0, delayMs), Double(Int32.max)) : 0
        queue.asyncAfter(deadline: .now() + .microseconds(Int(delay * 1000)), execute: item)
    }

    private func runTimer(id: Int) {
        timers.removeValue(forKey: id)
        guard context != nil, let fireTimer else { return }
        do {
            _ = try checked { fireTimer.call(withArguments: [id]) }
        } catch {
            SwiftyJS.log(.error, "[\(name)] timer \(id) threw: \(error.localizedDescription)")
        }
    }
}

/// Resumes a continuation at most once, from any thread, then runs `onResume`
private final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private let onResume: @Sendable () -> Void

    init(_ continuation: CheckedContinuation<T, Error>, onResume: @escaping @Sendable () -> Void) {
        self.continuation = continuation
        self.onResume = onResume
    }

    /// Runs `before`, then resumes; returns false and runs nothing if already resumed
    @discardableResult
    func resume(_ result: Result<T, Error>, before: () -> Void = {}) -> Bool {
        let pending: CheckedContinuation<T, Error>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        guard let pending else { return false }
        before()
        pending.resume(with: result)
        onResume()
        return true
    }
}

extension DispatchQoS.QoSClass {
    /// QoS a task at `priority` runs at
    init(_ priority: TaskPriority) {
        switch priority.rawValue {
        case TaskPriority.userInitiated.rawValue...: self = .userInitiated
        case TaskPriority.medium.rawValue...: self = .default
        case TaskPriority.utility.rawValue...: self = .utility
        default: self = .background
        }
    }

    /// Lowest to highest, for comparing classes
    var rank: Int {
        switch self {
        case .background: return 1
        case .utility: return 2
        case .default: return 3
        case .userInitiated: return 4
        case .userInteractive: return 5
        case .unspecified: return 0
        @unknown default: return 0
        }
    }
}
