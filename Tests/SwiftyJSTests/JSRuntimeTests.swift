//
//  JSRuntimeTests.swift
//  SwiftyJSTests
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation
import Testing
@testable import SwiftyJS

@Suite("JSRuntime")
struct JSRuntimeTests {
    @Test func evaluatesValues() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        #expect(try await runtime.evaluate("1 + 2") == .number(3))
        #expect(try await runtime.evaluate("'a' + 'b'") == .string("ab"))
        #expect(try await runtime.evaluate("null") == .null)
        #expect(try await runtime.evaluate("[1, 'x', true]") == .array([1, "x", true]))
        #expect(try await runtime.evaluate("({a: 1, b: {c: 'd'}})") == .object(["a": 1, "b": .object(["c": "d"])]))
    }

    @Test func throwsScriptExceptions() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        do {
            _ = try await runtime.evaluate("throw new TypeError('boom')")
            Issue.record("expected a throw")
        } catch let JSRuntimeError.exception(message, _) {
            #expect(message.contains("boom"))
        }
        // Runtime stays usable after an exception
        #expect(try await runtime.evaluate("40 + 2") == .number(42))
    }

    @Test func callsFunctionsWithArguments() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        try await runtime.run("var ns = { k: 3, mul: function (a) { return a * this.k; } }; function join(a, b) { return a + '-' + b; }")
        #expect(try await runtime.call("join", ["x", 2]) == .string("x-2"))
        #expect(try await runtime.call("ns.mul", [5]) == .number(15))
        await #expect(throws: JSRuntimeError.notCallable("missing.fn")) {
            _ = try await runtime.call("missing.fn")
        }
    }

    @Test func bridgesBytes() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        #expect(try await runtime.evaluate("new Uint8Array([1, 2, 255])") == .bytes(Data([1, 2, 255])))
        #expect(try await runtime.evaluate("new Uint8Array([1, 2, 3, 4]).subarray(1, 3)") == .bytes(Data([2, 3])))
        #expect(try await runtime.evaluate("new Uint8Array([9, 8]).buffer") == .bytes(Data([9, 8])))
        try await runtime.run(
            "function sum(u8) { var s = 0; for (var i = 0; i < u8.length; i++) s += u8[i]; " +
                "return s + ':' + (u8 instanceof Uint8Array); }"
        )
        #expect(try await runtime.call("sum", [.bytes(Data([10, 20, 30]))]) == .string("60:true"))
    }

    @Test func awaitsPromisesAndTimers() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        let value = try await runtime.evaluateAsync("new Promise(function (r) { setTimeout(function () { r('late'); }, 20); })")
        #expect(value == .string("late"))

        let ticks = try await runtime.evaluateAsync("""
            new Promise(function (resolve) {
              var n = 0;
              var id = setInterval(function () { if (++n === 3) { clearInterval(id); resolve(n); } }, 1);
            })
            """)
        #expect(ticks == .number(3))

        let cleared = try await runtime.evaluateAsync("""
            new Promise(function (resolve) {
              var fired = false;
              var id = setTimeout(function () { fired = true; }, 5);
              clearTimeout(id);
              setTimeout(function () { resolve(fired); }, 30);
            })
            """)
        #expect(cleared == .bool(false))

        let micro = try await runtime.evaluateAsync("new Promise(function (r) { queueMicrotask(function () { r('micro'); }); })")
        #expect(micro == .string("micro"))
    }

    @Test func rejectsAndTimesOut() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        await #expect(throws: JSRuntimeError.rejected("nope")) {
            _ = try await runtime.evaluateAsync("Promise.reject(new Error('nope'))")
        }
        await #expect(throws: JSRuntimeError.timeout(0.05)) {
            _ = try await runtime.evaluateAsync("new Promise(function () {})", timeout: 0.05)
        }
    }

    @Test func providesWebBasics() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        #expect(try await runtime.evaluate("btoa('hi\\u00ff')") == .string("aGn/"))
        #expect(try await runtime.evaluate("atob('aGn/')") == .string("hi\u{ff}"))
        #expect(try await runtime.evaluate("atob('aGk')") == .string("hi"))
        #expect(try await runtime.evaluate("new TextDecoder().decode(new TextEncoder().encode('héllo €'))") == .string("héllo €"))
        #expect(try await runtime.evaluate("new TextEncoder().encode('é')") == .bytes(Data([0xC3, 0xA9])))
        #expect(try await runtime.evaluate("crypto.getRandomValues(new Uint8Array(32)).length") == .number(32))
        #expect(try await runtime.evaluate("/^[0-9a-f-]{36}$/.test(crypto.randomUUID())") == .bool(true))
        #expect(try await runtime.evaluate("typeof performance.now() === 'number' && performance.now() >= 0") == .bool(true))
        #expect(try await runtime.evaluate("typeof __swiftyjs_native + typeof __swiftyjs_fireTimer") == .string("undefinedundefined"))
        do {
            _ = try await runtime.evaluate("btoa('\\u20ac')")
            Issue.record("expected InvalidCharacterError")
        } catch let JSRuntimeError.exception(message, _) {
            #expect(message.contains("InvalidCharacterError"))
        }
    }

    @Test func browserEnvironmentLooksLikeAPage() async throws {
        let runtime = try JSRuntime(options: .init(environment: .browser(.default.at("https://www.youtube.com/watch?v=abc"))))
        #expect(try await runtime.evaluate("window === globalThis && self === window && top === window") == .bool(true))
        #expect(try await runtime.evaluate("location.hostname + location.pathname + location.search") == .string("www.youtube.com/watch?v=abc"))
        #expect(try await runtime.evaluate("navigator.userAgent.indexOf('Safari') > 0") == .bool(true))
        #expect(try await runtime.evaluate("document.getElementsByTagName('body').length") == .number(1))
        #expect(try await runtime.evaluate("""
            var d = document.createElement('div'); d.setAttribute('id', 'x'); document.body.appendChild(d);
            d.getAttribute('id') + ':' + (d.parentNode === document.body)
            """) == .string("x:true"))
        #expect(try await runtime.evaluate("document.cookie = 'a=1; path=/'; document.cookie = 'b=2'; document.cookie") == .string("a=1; b=2"))
        #expect(try await runtime.evaluate("localStorage.setItem('k', 1); localStorage.getItem('k')") == .string("1"))
        let event = try await runtime.evaluateAsync("""
            new Promise(function (r) { window.addEventListener('message', function (e) { r(e.data); }); window.postMessage('ping', '*'); })
            """)
        #expect(event == .string("ping"))
    }

    @Test func runtimesAreIndependentAndConcurrent() async throws {
        let first = try JSRuntime(options: .init(name: "a", environment: .bare))
        let second = try JSRuntime(options: .init(name: "b", environment: .bare))
        try await first.run("var shared = 'first'")
        #expect(try await second.evaluate("typeof shared") == .string("undefined"))

        try await first.run("function work(n) { var x = 0; for (var i = 0; i < 1000; i++) x += i * n; return x; }")
        let results = try await withThrowingTaskGroup(of: JSSnapshot.self) { group in
            for n in 0..<50 {
                group.addTask { try await first.call("work", [.number(Double(n))]) }
            }
            var all: [JSSnapshot] = []
            for try await value in group { all.append(value) }
            return all
        }
        #expect(results.count == 50)
    }

    @Test func closedRuntimeRejectsCalls() async throws {
        let runtime = try JSRuntime(options: .init(environment: .bare))
        runtime.close()
        await #expect(throws: JSRuntimeError.closed) {
            _ = try await runtime.evaluate("1")
        }
    }

    @Test func reportsVersion() {
        #expect(SwiftyJS.version == "0.0.1")
    }
}
