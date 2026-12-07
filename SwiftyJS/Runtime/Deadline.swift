//
//  Deadline.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation

/// Thrown by `withDeadline` when the operation runs too long
public struct DeadlineExceeded: Error, LocalizedError, Sendable {
    public let seconds: TimeInterval
    public var errorDescription: String? { "Timed out after \(seconds)s" }
}

/// Runs `operation`; after `seconds`, cancels it and throws `DeadlineExceeded`
/// Code stuck in JavaScript keeps running; the caller just stops waiting
public func withDeadline<T: Sendable>(
    seconds: TimeInterval,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let gate = DeadlineGate<T>()
    let nanoseconds: UInt64 = seconds.isFinite ? UInt64(min(max(0, seconds), 1e9) * 1_000_000_000) : .max
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            gate.install(continuation)
            let work = Task {
                do {
                    gate.finish(.success(try await operation()))
                } catch {
                    gate.finish(.failure(error))
                }
            }
            let timer = Task {
                try await Task.sleep(nanoseconds: nanoseconds)
                if gate.finish(.failure(DeadlineExceeded(seconds: seconds))) {
                    work.cancel()
                }
            }
            gate.onFinish { work.cancel(); timer.cancel() }
        }
    } onCancel: {
        gate.finish(.failure(CancellationError()))
    }
}

private final class DeadlineGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var finished: Result<T, Error>?
    private var cleanup: (@Sendable () -> Void)?

    /// Stores the continuation, or resumes it at once if the gate already finished (early cancel)
    func install(_ continuation: CheckedContinuation<T, Error>) {
        let early: Result<T, Error>? = lock.withLock {
            if let finished { return finished }
            self.continuation = continuation
            return nil
        }
        if let early { continuation.resume(with: early) }
    }

    /// Runs `body` when the gate finishes, or right away if it already has
    func onFinish(_ body: @escaping @Sendable () -> Void) {
        let runNow: Bool = lock.withLock {
            if finished != nil { return true }
            cleanup = body
            return false
        }
        if runNow { body() }
    }

    @discardableResult
    func finish(_ result: Result<T, Error>) -> Bool {
        let (pending, body): (CheckedContinuation<T, Error>?, (@Sendable () -> Void)?) = lock.withLock {
            guard finished == nil else { return (nil, nil) }
            finished = result
            defer { continuation = nil; cleanup = nil }
            return (continuation, cleanup)
        }
        pending?.resume(with: result)
        body?()
        return pending != nil
    }
}
