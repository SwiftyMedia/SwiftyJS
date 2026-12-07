//
//  PlayerProgramTests.swift
//  SwiftyJSTests
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation
import Testing
@testable import SwiftyJS

/// Tiny YouTube-shaped player: IIFE over `_yt_player`, dispatcher signature function, `n`-rewriting URL class,
/// and the `alr` assembly function; touches `document` at top level like the real one
enum FakePlayer {
    static func source(withLandmark: Bool = true) -> String {
        let assembly = withLandmark
            ? #"var aQ=function(a,b,c){a=new g.Ca(a,!0);a.set("alr","yes");c&&(c=Ea(8,1544,Fa(1,7463,c)),a.set(b,Ga(32,6445,c)));return a};"#
            : ""
        return #"""
        var _yt_player={};(function(g){var window=this;
        var Hx={rev:function(a){a.reverse()},sp:function(a,b){a.splice(0,b)},sw:function(a,b){var c=a[0];a[0]=a[b%a.length];a[b%a.length]=c}};
        var Ea=function(a,b,c){if(a===8&&b===1544){c=c.split("");Hx.sw(c,3);Hx.rev(c);Hx.sp(c,2);return c.join("")}throw Error("bad dispatch")};
        var Fa=function(a,b,c){return decodeURIComponent(c)};
        var Ga=function(a,b,c){return encodeURIComponent(c)};
        var nfn=function(a){var b=a.split("");b.reverse();return b.join("")+"x"};
        g.Ca=function(a,b){this.params={};var q=a.split("?")[1]||"";
        q.split("&").forEach(function(p){var kv=p.split("=");this.params[kv[0]]=kv[1]},this);if(b&&this.params.n)this.params.n=nfn(this.params.n)};
        g.Ca.prototype.get=function(k){return this.params[k]};
        g.Ca.prototype.set=function(k,v){this.params[k]=v};
        g.Decoy=function(){this.v={}};g.Decoy.prototype.get=function(k){return this.v[k]};g.Decoy.prototype.set=function(k,v){this.v[k]=v};
        \#(assembly)
        var cfg={signatureTimestamp:20788,host:document.location.hostname,ua:navigator.userAgent};
        document.createElement("div").setAttribute("id","player");
        })(_yt_player);
        """#
    }

    /// The fake signature function, in Swift
    static func decipher(_ input: String) -> String {
        var chars = Array(input)
        let swap = 3 % chars.count
        chars.swapAt(0, swap)
        chars.reverse()
        return String(chars.dropFirst(2))
    }

    static func transformN(_ input: String) -> String {
        String(input.reversed()) + "x"
    }
}

@Suite("PlayerProgram")
struct PlayerProgramTests {
    @Test func derivesLandmarks() {
        let derived = PlayerLandmarks.derive(from: FakePlayer.source())
        #expect(derived.signatureExpression == "Ea(8,1544,INPUT)")
        #expect(derived.nClass == "Ca")
        #expect(derived.signatureTimestamp == 20788)

        let bare = PlayerLandmarks.derive(from: FakePlayer.source(withLandmark: false))
        #expect(bare.signatureExpression == nil)
        #expect(bare.nClass == nil)
    }

    @Test func compilesFromLandmarksWithoutHints() async throws {
        let program = try await PlayerProgram.compile(playerJs: FakePlayer.source(), playerHash: "fake0001")
        #expect(program.report.signatureSource == .landmark)
        #expect(program.report.nSource == .landmark)
        #expect(program.signatureTimestamp == 20788)

        let sig = PlayerProgram.sampleSignature
        #expect(try await program.decipherSignature(sig) == FakePlayer.decipher(sig))
        #expect(try await program.transformN("abcDEF123") == FakePlayer.transformN("abcDEF123"))
        // Memoised second call
        #expect(try await program.transformN("abcDEF123") == FakePlayer.transformN("abcDEF123"))
    }

    @Test func prefersHintsAndRecoversFromStaleOnes() async throws {
        let good = try await PlayerProgram.compile(
            playerJs: FakePlayer.source(),
            hints: PlayerHints(sig: "Ea(8,1544,INPUT)", nClass: "Ca", sts: 1)
        )
        #expect(good.report.signatureSource == .hint)
        #expect(good.report.nSource == .hint)
        #expect(good.signatureTimestamp == 1)

        let stale = try await PlayerProgram.compile(
            playerJs: FakePlayer.source(),
            hints: PlayerHints(sig: "Zz(1,2,INPUT)", nClass: "Decoy")
        )
        #expect(stale.report.signatureExpression == "Ea(8,1544,INPUT)")
        #expect(stale.report.signatureSource == .landmark)
        #expect(stale.report.nClass == "Ca")
        #expect(stale.report.nSource == .landmark)
    }

    @Test func discoversNClassWithoutLandmark() async throws {
        let program = try await PlayerProgram.compile(playerJs: FakePlayer.source(withLandmark: false))
        #expect(program.report.nClass == "Ca")
        #expect(program.report.nSource == .discovery)
        #expect(!program.canDecipherSignature)
        #expect(try await program.transformN("hello") == "ollehx")
        await #expect(throws: PlayerProgramError.signatureUnavailable) {
            _ = try await program.decipherSignature("abc")
        }
    }

    @Test func rejectsUnsafeHints() async throws {
        #expect(!PlayerHints.isSafeExpression("alert(1);x(INPUT)"))
        #expect(!PlayerHints.isSafeExpression("Ea(8,1544,INPUT);fetch(1)"))
        #expect(PlayerHints.isSafeExpression("$9(2,6487,INPUT)"))
        #expect(PlayerHints.isSafeExpression("Xy(INPUT)"))
        #expect(!PlayerHints.isSafeIdentifier("Ca;alert(1)"))
        let program = try await PlayerProgram.compile(
            playerJs: FakePlayer.source(),
            hints: PlayerHints(sig: "globalThis.pwned=1,Ea(8,1544,INPUT)", nClass: "Ca")
        )
        #expect(program.report.signatureSource == .landmark)
        #expect(try await program.evaluateInPlayerScope("typeof globalThis.pwned") == .string("undefined"))
    }

    @Test func failsCleanlyOnBrokenPlayers() async throws {
        await #expect(throws: PlayerProgramError.self) {
            _ = try await PlayerProgram.compile(playerJs: "var x = 1;")
        }
        do {
            _ = try await PlayerProgram.compile(playerJs: "var _yt_player={};(function(g){ undefinedApi.call(); })(_yt_player);")
            Issue.record("expected loadFailed")
        } catch let PlayerProgramError.loadFailed(reason) {
            #expect(reason.contains("undefinedApi"))
        }
    }

    @Test func signsCipherURLs() async throws {
        let program = try await PlayerProgram.compile(playerJs: FakePlayer.source())
        let encrypted = PlayerProgram.sampleSignature
        let base = "https://rr1---sn-x.googlevideo.com/videoplayback?expire=1&n=abcdef&itag=140"
        let cipher = "s=\(StreamURLSigner.encode(encrypted))&sp=sig&url=\(StreamURLSigner.encode(base))"
        let url = try await program.signedURL(fromCipher: cipher)
        let expectedSig = StreamURLSigner.encode(FakePlayer.decipher(encrypted))
        #expect(url == "https://rr1---sn-x.googlevideo.com/videoplayback?expire=1&n=fedcbax&itag=140&sig=\(expectedSig)")

        let plain = try await program.rewritingN(in: "https://h/videoplayback?a=1&n=xyz12&b=2")
        #expect(plain == "https://h/videoplayback?a=1&n=21zyxx&b=2")
        #expect(try await program.rewritingN(in: "https://h/videoplayback?a=1") == "https://h/videoplayback?a=1")
    }

    @Test func nFailurePolicies() throws {
        let url = "https://h/videoplayback?a=1&n=bad&b=2"
        #expect(try StreamURLSigner.applyN(original: "bad", transformed: nil, to: url, policy: .strip) == "https://h/videoplayback?a=1&b=2")
        #expect(try StreamURLSigner.applyN(original: "bad", transformed: nil, to: url, policy: .keep) == url)
        #expect(throws: PlayerProgramError.self) {
            _ = try StreamURLSigner.applyN(original: "bad", transformed: nil, to: url, policy: .fail)
        }
        #expect(try StreamURLSigner.applyN(original: "bad", transformed: nil, to: "https://h/v?n=bad", policy: .strip) == "https://h/v")
        #expect(try StreamURLSigner.applyN(original: "bad", transformed: nil, to: "https://h/v?a=1&n=bad", policy: .strip) == "https://h/v?a=1")
        #expect(StreamURLSigner.queryValue("n", in: "https://h/v?sn=1&n=2") == "2")
    }

    @Test func batchSolve() async throws {
        let program = try await PlayerProgram.compile(playerJs: FakePlayer.source())
        let sigs = [PlayerProgram.sampleSignature, String(PlayerProgram.sampleSignature.reversed())]
        let result = try await program.solve(signatures: sigs, nValues: ["aaa11", "bbb22", "aaa11"])
        #expect(result.signatures.count == 2)
        #expect(result.signatures[sigs[1]] == FakePlayer.decipher(sigs[1]))
        #expect(result.n == ["aaa11": "11aaax", "bbb22": "22bbbx"])
    }
}

@Suite("PlayerProgramStore")
struct PlayerProgramStoreTests {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    @Test func sharesOneCompileAndEvicts() async throws {
        let store = PlayerProgramStore(keep: 2)
        let loads = Counter()
        let load: @Sendable (String) -> @Sendable () async throws -> String = { _ in
            {
                loads.increment()
                return FakePlayer.source()
            }
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { _ = try await store.program(hash: "h1", load: load("h1")) }
            }
            try await group.waitForAll()
        }
        #expect(loads.count == 1)

        _ = try await store.program(hash: "h2", load: load("h2"))
        _ = try await store.program(hash: "h3", load: load("h3"))
        #expect(await store.cachedProgram(hash: "h1") == nil)
        #expect(await store.cachedProgram(hash: "h3") != nil)
    }

    @Test func remembersFailuresForCooldown() async throws {
        let store = PlayerProgramStore(failureCooldown: 60)
        let loads = Counter()
        let broken: @Sendable () async throws -> String = {
            loads.increment()
            return "nope"
        }
        for _ in 0..<3 {
            await #expect(throws: (any Error).self) { _ = try await store.program(hash: "bad", load: broken) }
        }
        #expect(loads.count == 1)
    }

    @Test func deadlineFires() async throws {
        await #expect(throws: DeadlineExceeded.self) {
            try await withDeadline(seconds: 0.05) {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                return 1
            }
        }
        #expect(try await withDeadline(seconds: 1) { 7 } == 7)
    }
}
