//
//  PlayerHints.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation

/// Where the signature and `n` transforms are in one player build
/// From a registry (Swiphie) or `PlayerLandmarks`; `PlayerProgram` checks it before use
public struct PlayerHints: Sendable, Hashable, Codable {
    public enum Signature: Sendable, Hashable, Codable {
        /// Call in player scope with `INPUT` as the placeholder, like `Ea(8,1544,INPUT)`
        case expression(String)
        /// JavaScript function source, evaluated in player scope
        case function(String)
    }

    public enum NTransform: Sendable, Hashable, Codable {
        /// URL class on `_yt_player` whose `get("n")` applies the transform: `new g.Ca(url, true).get("n")`
        case urlClass(String)
        /// JavaScript function source, evaluated in player scope
        case function(String)
    }

    /// How to call the signature function
    public var signature: Signature?
    /// How to reach the `n` transform
    public var nTransform: NTransform?
    /// The player's `signatureTimestamp`, if known
    public var signatureTimestamp: Int?

    public init(signature: Signature? = nil, nTransform: NTransform? = nil, signatureTimestamp: Int? = nil) {
        self.signature = signature
        self.nTransform = nTransform
        self.signatureTimestamp = signatureTimestamp
    }

    /// Registry-style hints: `sig` like `Ea(8,1544,INPUT)`, `nClass` like `Ca`
    public init(sig: String?, nClass: String?, sts: Int? = nil) {
        self.init(
            signature: sig.map { .expression($0) },
            nTransform: nClass.map { .urlClass($0) },
            signatureTimestamp: sts
        )
    }

    /// Expressions and class names run as code, so only the shapes YouTube uses are allowed
    static func isSafeExpression(_ expression: String) -> Bool {
        expression.wholeMatch(of: #/[A-Za-z0-9$_]{1,12}\((?:-?\d{1,6},){0,4}INPUT(?:,-?\d{1,6}){0,4}\)/#) != nil
    }

    static func isSafeIdentifier(_ name: String) -> Bool {
        name.wholeMatch(of: #/[A-Za-z$_][A-Za-z0-9$_]{0,11}/#) != nil
    }
}
