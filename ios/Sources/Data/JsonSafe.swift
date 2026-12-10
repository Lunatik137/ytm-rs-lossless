import Foundation

enum JsonSafe {
    static func parseObject(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty,
              let raw = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              !(raw is NSNull) else {
            return nil
        }
        return raw as? [String: Any]
    }

    static func parseArray(_ data: Data) -> [Any]? {
        guard !data.isEmpty,
              let raw = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              !(raw is NSNull) else {
            return nil
        }
        return raw as? [Any]
    }

    static func parseAny(_ data: Data) -> Any? {
        guard !data.isEmpty else { return nil }
        let raw = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        if raw is NSNull { return nil }
        return raw
    }

    static func dict(_ value: Any?) -> [String: Any]? {
        guard let v = value, !(v is NSNull) else { return nil }
        return v as? [String: Any]
    }

    static func array(_ value: Any?) -> [Any]? {
        guard let v = value, !(v is NSNull) else { return nil }
        return v as? [Any]
    }

    static func dictArray(_ value: Any?) -> [[String: Any]] {
        guard let arr = array(value) else { return [] }
        return arr.compactMap { dict($0) }
    }

    static func string(_ value: Any?) -> String? {
        guard let v = value, !(v is NSNull) else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber {
            // Skip NSBoolean bridging
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue ? "true" : "false"
            }
            return n.stringValue
        }
        return nil
    }

    static func int(_ value: Any?) -> Int? {
        guard let v = value, !(v is NSNull) else { return nil }
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.intValue
        }
        if let s = v as? String {
            return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    static func int64(_ value: Any?) -> Int64? {
        guard let v = value, !(v is NSNull) else { return nil }
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.int64Value
        }
        if let s = v as? String {
            return Int64(s.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    static func double(_ value: Any?) -> Double? {
        guard let v = value, !(v is NSNull) else { return nil }
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.doubleValue
        }
        if let s = v as? String {
            return Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    static func bool(_ value: Any?) -> Bool? {
        guard let v = value, !(v is NSNull) else { return nil }
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
            return n.boolValue
        }
        if let s = v as? String {
            switch s.lowercased() {
            case "true": return true
            case "false": return false
            default: return nil
            }
        }
        return nil
    }
}
