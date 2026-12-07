//
//  Natives.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation
import JavaScriptCore
import Security

/// Native helpers the prelude wraps into `atob`, `btoa`, `TextEncoder`, `TextDecoder` and `crypto.getRandomValues`
enum Natives {
    static func install(on natives: JSValue, in context: JSContext) {
        let btoa: @convention(block) (JSValue?) -> JSValue? = { input in
            guard let context = JSContext.current() else { return nil }
            let text = input?.toString() ?? ""
            var bytes: [UInt8] = []
            bytes.reserveCapacity(text.utf16.count)
            for unit in text.utf16 {
                guard unit <= 0xFF else {
                    context.exception = JSValue(newErrorFromMessage: "InvalidCharacterError: btoa input is not Latin-1", in: context)
                    return nil
                }
                bytes.append(UInt8(unit))
            }
            return JSValue(object: Data(bytes).base64EncodedString(), in: context)
        }

        let atob: @convention(block) (JSValue?) -> JSValue? = { input in
            guard let context = JSContext.current() else { return nil }
            guard let data = decodeBase64(input?.toString() ?? "") else {
                context.exception = JSValue(newErrorFromMessage: "InvalidCharacterError: atob input is not valid base64", in: context)
                return nil
            }
            return JSValue(object: latin1String(data), in: context)
        }

        let utf8Encode: @convention(block) (JSValue?) -> JSValue? = { input in
            guard let context = JSContext.current() else { return nil }
            let text = input.map { $0.isUndefined ? "" : ($0.toString() ?? "") } ?? ""
            return JSSnapshot.makeUint8Array(Data(text.utf8), in: context)
        }

        let utf8Decode: @convention(block) (JSValue?) -> JSValue? = { input in
            guard let context = JSContext.current() else { return nil }
            guard let input,
                  let data = JSSnapshot.typedArrayBytes(input.jsValueRef, context.jsGlobalContextRef) else {
                return JSValue(object: "", in: context)
            }
            // Like TextDecoder: invalid sequences become U+FFFD, never nil
            // swiftlint:disable:next optional_data_string_conversion
            return JSValue(object: String(decoding: data, as: UTF8.self), in: context)
        }

        let randomFill: @convention(block) (JSValue?) -> JSValue? = { input in
            guard let context = JSContext.current(), let input else { return nil }
            fillRandom(input, in: context)
            return input
        }

        natives.setObject(btoa, forKeyedSubscript: "btoa" as NSString)
        natives.setObject(atob, forKeyedSubscript: "atob" as NSString)
        natives.setObject(utf8Encode, forKeyedSubscript: "utf8Encode" as NSString)
        natives.setObject(utf8Decode, forKeyedSubscript: "utf8Decode" as NSString)
        natives.setObject(randomFill, forKeyedSubscript: "randomFill" as NSString)
    }

    /// Lenient base64 decode like `atob`: ignores whitespace, allows missing padding
    static func decodeBase64(_ text: String) -> Data? {
        var cleaned = text.filter { !$0.isWhitespace }
        if cleaned.count % 4 == 1 { return nil }
        while cleaned.count % 4 != 0 { cleaned.append("=") }
        return Data(base64Encoded: cleaned)
    }

    static func latin1String(_ data: Data) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(data.count)
        for byte in data {
            scalars.append(Unicode.Scalar(byte))
        }
        return String(scalars)
    }

    private static func fillRandom(_ value: JSValue, in context: JSContext) {
        guard let ctxRef = context.jsGlobalContextRef, let valueRef = value.jsValueRef else { return }
        var exception: JSValueRef?
        guard JSValueGetTypedArrayType(ctxRef, valueRef, &exception) != kJSTypedArrayTypeNone,
              let object = JSValueToObject(ctxRef, valueRef, &exception) else {
            context.exception = JSValue(newErrorFromMessage: "TypeMismatchError: expected a typed array", in: context)
            return
        }
        let length = JSObjectGetTypedArrayByteLength(ctxRef, object, &exception)
        guard length > 0, length <= 65_536, let base = JSObjectGetTypedArrayBytesPtr(ctxRef, object, &exception) else {
            if length > 65_536 {
                context.exception = JSValue(newErrorFromMessage: "QuotaExceededError: getRandomValues limit is 65536 bytes", in: context)
            }
            return
        }
        let offset = JSObjectGetTypedArrayByteOffset(ctxRef, object, &exception)
        let status = SecRandomCopyBytes(kSecRandomDefault, length, base.advanced(by: offset))
        if status != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            let pointer = base.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            for index in 0..<length {
                pointer[index] = UInt8.random(in: 0...255, using: &generator)
            }
        }
    }
}
