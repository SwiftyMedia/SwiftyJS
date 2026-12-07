//
//  JSSnapshot.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation
import JavaScriptCore

/// Sendable copy of a JavaScript value; typed arrays and ArrayBuffers become `.bytes`
public enum JSSnapshot: Sendable, Equatable {
    case undefined
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case bytes(Data)
    case array([JSSnapshot])
    case object([String: JSSnapshot])

    /// The string, or nil otherwise
    public var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// The number, or nil otherwise
    public var number: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    /// The boolean, or nil otherwise
    public var bool: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    /// Bytes of a typed array or ArrayBuffer, or nil otherwise
    public var bytes: Data? {
        if case .bytes(let value) = self { return value }
        return nil
    }

    /// The elements, or nil otherwise
    public var array: [JSSnapshot]? {
        if case .array(let value) = self { return value }
        return nil
    }

    /// Own enumerable properties, or nil otherwise
    public var object: [String: JSSnapshot]? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// True for `undefined` and `null`
    public var isNullish: Bool {
        self == .undefined || self == .null
    }

    /// Property of an object snapshot
    public subscript(key: String) -> JSSnapshot? {
        object?[key]
    }
}

extension JSSnapshot: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

// MARK: - Bridging (runtime queue only)

extension JSSnapshot {
    private static let maxDepth = 32
    /// Max values per snapshot, so a huge array or dense object graph fails fast instead of hanging
    static let maxValues = 1_000_000

    /// Copies `value` out of the VM; functions, symbols and cycles become `.undefined`
    /// Throws `.tooLarge` past `maxValues` values
    static func capture(_ value: JSValue?, in context: JSContext) throws -> JSSnapshot {
        guard let ctxRef = context.jsGlobalContextRef else { return .undefined }
        var walk = Walk(budget: maxValues)
        return try capture(value, in: context, ctxRef, depth: 0, &walk)
    }

    /// Values left to copy, plus the objects on the current path (to spot cycles)
    private struct Walk {
        var budget: Int
        var path: [JSValueRef] = []
    }

    private static func capture(
        _ value: JSValue?,
        in context: JSContext,
        _ ctxRef: JSGlobalContextRef,
        depth: Int,
        _ walk: inout Walk
    ) throws -> JSSnapshot {
        guard let value, depth <= maxDepth else { return .undefined }
        walk.budget -= 1
        guard walk.budget >= 0 else { throw JSRuntimeError.tooLarge(maxValues) }
        if value.isUndefined { return .undefined }
        if value.isNull { return .null }
        if value.isBoolean { return .bool(value.toBool()) }
        if value.isNumber { return .number(value.toDouble()) }
        if value.isString { return .string(value.toString() ?? "") }
        if value.isSymbol { return .undefined }

        guard let valueRef = value.jsValueRef else { return .undefined }
        if let bytes = typedArrayBytes(valueRef, ctxRef) {
            return .bytes(bytes)
        }
        guard value.isObject, !isFunction(valueRef, ctxRef) else { return .undefined }
        if walk.path.contains(where: { JSValueIsStrictEqual(ctxRef, $0, valueRef) }) { return .undefined }
        walk.path.append(valueRef)
        defer { walk.path.removeLast() }

        if value.isArray {
            let length = Int(value.forProperty("length")?.toUInt32() ?? 0)
            guard length <= walk.budget else { throw JSRuntimeError.tooLarge(maxValues) }
            var items: [JSSnapshot] = []
            items.reserveCapacity(length)
            for index in 0..<length {
                items.append(try capture(value.atIndex(index), in: context, ctxRef, depth: depth + 1, &walk))
            }
            return .array(items)
        }
        let keys = context.objectForKeyedSubscript("Object")?
            .invokeMethod("keys", withArguments: [value])?
            .toArray() as? [String] ?? []
        guard keys.count <= walk.budget else { throw JSRuntimeError.tooLarge(maxValues) }
        var dict: [String: JSSnapshot] = [:]
        for key in keys {
            dict[key] = try capture(value.forProperty(key), in: context, ctxRef, depth: depth + 1, &walk)
        }
        return .object(dict)
    }

    /// Makes a fresh JS value in `context`
    func makeValue(in context: JSContext) -> JSValue {
        switch self {
        case .undefined:
            return JSValue(undefinedIn: context)
        case .null:
            return JSValue(nullIn: context)
        case .bool(let value):
            return JSValue(bool: value, in: context)
        case .number(let value):
            return JSValue(double: value, in: context)
        case .string(let value):
            return JSValue(object: value, in: context)
        case .bytes(let data):
            return Self.makeUint8Array(data, in: context)
        case .array(let items):
            let array = JSValue(newArrayIn: context)!
            for (index, item) in items.enumerated() {
                array.setValue(item.makeValue(in: context), at: index)
            }
            return array
        case .object(let dict):
            let object = JSValue(newObjectIn: context)!
            for (key, item) in dict {
                object.setValue(item.makeValue(in: context), forProperty: key)
            }
            return object
        }
    }

    static func makeUint8Array(_ data: Data, in context: JSContext) -> JSValue {
        guard let ctxRef = context.jsGlobalContextRef else { return JSValue(undefinedIn: context) }
        var exception: JSValueRef?
        guard let object = JSObjectMakeTypedArray(ctxRef, kJSTypedArrayTypeUint8Array, data.count, &exception) else {
            return JSValue(undefinedIn: context)
        }
        if !data.isEmpty, let pointer = JSObjectGetTypedArrayBytesPtr(ctxRef, object, &exception) {
            data.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    pointer.copyMemory(from: base, byteCount: data.count)
                }
            }
        }
        return JSValue(jsValueRef: object, in: context)
    }

    static func typedArrayBytes(_ valueRef: JSValueRef?, _ ctxRef: JSGlobalContextRef?) -> Data? {
        guard let valueRef, let ctxRef else { return nil }
        var exception: JSValueRef?
        let type = JSValueGetTypedArrayType(ctxRef, valueRef, &exception)
        guard type != kJSTypedArrayTypeNone, let object = JSValueToObject(ctxRef, valueRef, &exception) else {
            return nil
        }
        if type == kJSTypedArrayTypeArrayBuffer {
            let length = JSObjectGetArrayBufferByteLength(ctxRef, object, &exception)
            guard length > 0, let pointer = JSObjectGetArrayBufferBytesPtr(ctxRef, object, &exception) else {
                return Data()
            }
            return Data(bytes: pointer, count: length)
        }
        let length = JSObjectGetTypedArrayByteLength(ctxRef, object, &exception)
        guard length > 0, let pointer = JSObjectGetTypedArrayBytesPtr(ctxRef, object, &exception) else {
            return Data()
        }
        let offset = JSObjectGetTypedArrayByteOffset(ctxRef, object, &exception)
        return Data(bytes: pointer.advanced(by: offset), count: length)
    }

    private static func isFunction(_ valueRef: JSValueRef, _ ctxRef: JSGlobalContextRef) -> Bool {
        guard JSValueIsObject(ctxRef, valueRef) else { return false }
        var exception: JSValueRef?
        guard let object = JSValueToObject(ctxRef, valueRef, &exception) else { return false }
        return JSObjectIsFunction(ctxRef, object)
    }
}
