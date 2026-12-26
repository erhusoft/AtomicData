// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Translates the part of a `Predicate` that SQLite can answer into a `WHERE` clause.
///
/// The clause is only ever used to *narrow* the rows read from the store; the context still runs the original predicate
/// in Swift over what comes back. So a translation may be looser than the predicate, never stricter, and anything it does
/// not understand is simply left out. `isExact` says when nothing was left out, which is what allows `ORDER BY`, `LIMIT`
/// and `COUNT(*)` to be answered by SQLite as well.
struct SQLFilter {
    var sql: String
    var arguments: [SQLValue]
    var isExact: Bool
}

enum PredicateSQL {
    /// Returns nil when no useful clause could be built (the whole table must be read).
    static func filter<T>(for predicate: Predicate<T>, columns: [AnyKeyPath: String]) -> SQLFilter? {
        var translator = Translator(columns: columns)
        guard let sql = translator.boolean(predicate.expression, lossy: true) else { return nil }
        return SQLFilter(sql: sql, arguments: translator.arguments, isExact: !translator.dropped)
    }

    private struct Translator {
        let columns: [AnyKeyPath: String]
        var arguments: [SQLValue] = []
        var dropped = false

        mutating func boolean(_ node: Any, lossy: Bool) -> String? {
            let name = typeName(node)
            let children = Mirror(reflecting: node).children
            func child(_ label: String) -> Any? { children.first { $0.label == label }?.value }

            switch name {
            case "Conjunction":
                guard let lhs = child("lhs"), let rhs = child("rhs") else { return nil }
                let mark = arguments.count
                let left = boolean(lhs, lossy: lossy)
                let leftArguments = Array(arguments[mark...])
                arguments.removeSubrange(mark...)
                let right = boolean(rhs, lossy: lossy)
                let rightArguments = Array(arguments[mark...])
                arguments.removeSubrange(mark...)
                switch (left, right) {
                case let (l?, r?):
                    arguments += leftArguments + rightArguments
                    return "(\(l) AND \(r))"
                case let (l?, nil) where lossy:
                    arguments += leftArguments; dropped = true
                    return l
                case let (nil, r?) where lossy:
                    arguments += rightArguments; dropped = true
                    return r
                default:
                    return nil
                }
            case "Disjunction":
                guard let lhs = child("lhs"), let rhs = child("rhs"),
                      let l = boolean(lhs, lossy: false), let r = boolean(rhs, lossy: false) else { return nil }
                return "(\(l) OR \(r))"
            case "Negation":
                guard let wrapped = child("wrapped"), let inner = boolean(wrapped, lossy: false) else { return nil }
                return "(NOT \(inner))"
            case "Equal", "NotEqual":
                guard let lhs = child("lhs"), let rhs = child("rhs") else { return nil }
                if isString(lhs) || isString(rhs) { return nil }
                guard let l = operand(lhs), let r = operand(rhs) else { return nil }
                return "(\(l) \(name == "Equal" ? "IS" : "IS NOT") \(r))"
            case "Comparison":
                guard let lhs = child("lhs"), let rhs = child("rhs"), let op = child("op"),
                      let symbol = comparisonSymbol(op),
                      let l = operand(lhs), let r = operand(rhs) else { return nil }
                return "(\(l) \(symbol) \(r))"
            case "KeyPath":
                guard let column = column(node) else { return nil }
                return "(\(column) != 0)"
            case "CollectionContainsCollection":
                guard let base = child("base"), child("other") != nil else { return nil }
                guard isString(base) else { return nil }
                return nil
            case "Value":
                guard let value = child("value") as? Bool else { return nil }
                return value ? "(1)" : "(0)"
            default:
                return nil
            }
        }

        private mutating func operand(_ node: Any) -> String? {
            switch typeName(node) {
            case "KeyPath":
                return column(node)
            case "NilLiteral":
                return "NULL"
            case "Value":
                guard let raw = Mirror(reflecting: node).children.first(where: { $0.label == "value" })?.value,
                      let value = sqlValue(raw) else { return nil }
                arguments.append(value)
                return "?"
            default:
                return nil
            }
        }

        private func column(_ node: Any) -> String? {
            let children = Mirror(reflecting: node).children
            guard let root = children.first(where: { $0.label == "root" })?.value, typeName(root) == "Variable",
                  let keyPath = children.first(where: { $0.label == "keyPath" })?.value as? AnyKeyPath,
                  let name = columns[keyPath] else { return nil }
            return name
        }

        private func isString(_ node: Any) -> Bool {
            guard let keyPath = Mirror(reflecting: node).children.first(where: { $0.label == "keyPath" })?.value else { return false }
            let valueType = String(describing: type(of: keyPath))
            return valueType.hasSuffix(", String>") || valueType.hasSuffix(", Optional<String>>")
        }

        private func comparisonSymbol(_ op: Any) -> String? {
            switch String(describing: op) {
            case "lessThan": "<"
            case "lessThanOrEqual": "<="
            case "greaterThan": ">"
            case "greaterThanOrEqual": ">="
            default: nil
            }
        }

        private func sqlValue(_ raw: Any) -> SQLValue? {
            let mirror = Mirror(reflecting: raw)
            if mirror.displayStyle == .optional {
                guard let wrapped = mirror.children.first?.value else { return .null }
                return sqlValue(wrapped)
            }
            return (raw as? any SQLPersistable)?.encodeSQL()
        }

        private func typeName(_ node: Any) -> String {
            let full = String(describing: type(of: node))
            return String(full.prefix { $0 != "<" })
        }
    }
}
