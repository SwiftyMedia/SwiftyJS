//
//  JSRuntimeError.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation

/// Errors thrown by `JSRuntime`
public enum JSRuntimeError: Error, LocalizedError, Sendable, Equatable {
    /// A script threw; `stack` is JavaScriptCore's stack string, if any
    case exception(message: String, stack: String?)
    /// A promise rejected
    case rejected(String)
    /// A promise or call didn't settle in time
    case timeout(TimeInterval)
    /// Runtime was closed, or a timed-out call poisoned it
    case closed
    /// Named function is missing or not callable
    case notCallable(String)
    /// Result has more values than one snapshot can hold; carries the limit
    case tooLarge(Int)

    public var errorDescription: String? {
        switch self {
        case .exception(let message, let stack):
            if let stack, !stack.isEmpty {
                return "JS exception: \(message)\n\(stack)"
            }
            return "JS exception: \(message)"
        case .rejected(let reason):
            return "JS promise rejected: \(reason)"
        case .timeout(let seconds):
            return "JS call timed out after \(seconds)s"
        case .closed:
            return "JS runtime is closed"
        case .notCallable(let name):
            return "\(name) is not a function"
        case .tooLarge(let limit):
            return "JS value has more than \(limit) values to copy"
        }
    }
}
