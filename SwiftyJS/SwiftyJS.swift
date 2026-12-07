//
//  SwiftyJS.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation
import os

/// Severity of a runtime log line
public enum JSLogLevel: String, Sendable {
    case debug, info, warn, error
}

/// Library-wide settings
public enum SwiftyJS {
    /// Library version
    public static let version = "0.0.1"

    private static let logger = Logger(subsystem: "SwiftyJS", category: "runtime")
    private static let handlerLock = OSAllocatedUnfairLock<(@Sendable (JSLogLevel, String) -> Void)?>(initialState: nil)

    /// Receives runtime logs (console, timer errors, diagnostics); falls back to `os.Logger` when unset
    public static var logHandler: (@Sendable (JSLogLevel, String) -> Void)? {
        get { handlerLock.withLock { $0 } }
        set { handlerLock.withLock { $0 = newValue } }
    }

    static func log(_ level: JSLogLevel, _ message: String) {
        if let handler = logHandler {
            handler(level, message)
            return
        }
        switch level {
        case .debug: logger.debug("\(message, privacy: .public)")
        case .info: logger.info("\(message, privacy: .public)")
        case .warn: logger.notice("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        }
    }
}
