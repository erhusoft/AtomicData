// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0
//
// Zero-dependency Swift compiler macro plugin for AtomicData (same JSON-over-stdio protocol as AtomicMacros).
// Implements @Model, @_PersistedProperty, @Attribute, @Relationship, @Transient, #Unique, #Index, and @ModelActor.

import Foundation

#if os(Windows)
import ucrt
_ = _setmode(0, _O_BINARY)
_ = _setmode(1, _O_BINARY)
#endif

typealias JSON = [String: Any]

func readMessage() -> JSON? {
    func read(_ count: Int) -> Data? {
        var data = Data()
        while data.count < count {
            guard let more = try? FileHandle.standardInput.read(upToCount: count - data.count), !more.isEmpty else { return nil }
            data.append(more)
        }
        return data
    }
    guard let header = read(8) else { return nil }
    let count = header.reversed().reduce(0) { $0 << 8 | Int($1) }
    return read(count).flatMap { try? JSONSerialization.jsonObject(with: $0) as? JSON }
}

func send(_ message: JSON) {
    guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
    var count = UInt64(data.count).littleEndian
    FileHandle.standardOutput.write(withUnsafeBytes(of: &count) { Data($0) } + data)
}

struct MacroError: Error { let message: String }

func source(_ syntax: Any?) -> String? { (syntax as? JSON)?["source"] as? String }

// MARK: - Lightweight Swift Declaration Lexer / Parser

/// Skips a comment or string literal starting at `index`. Returns the new index if skipped, else `nil`.
func skipTriviaOrString(_ chars: [Character], from start: Int) -> Int? {
    var i = start
    func startsWith(_ s: String) -> Bool {
        let arr = Array(s)
        guard i + arr.count <= chars.count else { return false }
        for k in 0..<arr.count where chars[i + k] != arr[k] { return false }
        return true
    }
    if startsWith("//") {
        while i < chars.count, !chars[i].isNewline { i += 1 }
        return i
    }
    if startsWith("/*") {
        var nested = 0
        repeat {
            if startsWith("/*") { nested += 1; i += 2 }
            else if startsWith("*/") { nested -= 1; i += 2 }
            else { i += 1 }
        } while nested > 0 && i < chars.count
        return i
    }
    if chars[i] == "\"" || (chars[i] == "#" && chars[i...].drop(while: { $0 == "#" }).first == "\"") {
        let first = i
        while i < chars.count, chars[i] == "#" { i += 1 }
        let hashes = String(chars[first..<i])
        let quotes = startsWith("\"\"\"") ? "\"\"\"" : "\""
        i += quotes.count
        let closing = quotes + hashes
        while i < chars.count, !startsWith(closing) {
            if hashes.isEmpty, chars[i] == "\\" { i += 1 }
            i += 1
        }
        return min(i + closing.count, chars.count)
    }
    return nil
}

struct ParsedAttribute {
    var name: String
    var args: String // inside (...) if present
}

struct ParsedVar {
    var name: String
    var type: String?
    var defaultValue: String?
    var attributes: [ParsedAttribute]
    var isStatic: Bool
    var isComputed: Bool

    func attribute(_ name: String) -> ParsedAttribute? {
        attributes.first { $0.name == name || $0.name.hasSuffix("." + name) }
    }

    var isTransient: Bool { attribute("Transient") != nil }
    var isPersisted: Bool { !isStatic && !isComputed && !isTransient && !name.hasPrefix("_") }
}

/// Parses a single `var` declaration (from `declSyntax` of memberAttribute / accessor / peer).
func parseSingleVar(_ src: String) -> ParsedVar? {
    let chars = Array(src)
    var i = 0
    var attrs: [ParsedAttribute] = []
    var isStatic = false

    func skipWS() {
        while i < chars.count {
            if let next = skipTriviaOrString(chars, from: i) { i = next; continue }
            if chars[i].isWhitespace { i += 1; continue }
            break
        }
    }

    func readIdent() -> String {
        let start = i
        while i < chars.count, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "`" { i += 1 }
        return String(chars[start..<i])
    }

    while i < chars.count {
        skipWS()
        guard i < chars.count else { return nil }
        if chars[i] == "@" {
            i += 1
            let nameStart = i
            while i < chars.count, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "." { i += 1 }
            let attrName = String(chars[nameStart..<i])
            var args = ""
            skipWS()
            if i < chars.count, chars[i] == "(" {
                let argStart = i + 1
                var depth = 0
                while i < chars.count {
                    if let next = skipTriviaOrString(chars, from: i) { i = next; continue }
                    if chars[i] == "(" { depth += 1 }
                    else if chars[i] == ")" {
                        depth -= 1
                        if depth == 0 {
                            args = String(chars[argStart..<i])
                            i += 1
                            break
                        }
                    }
                    i += 1
                }
            }
            attrs.append(ParsedAttribute(name: attrName, args: args))
            continue
        }
        let word = readIdent()
        if word.isEmpty { i += 1; continue }
        if word == "static" || word == "class" { isStatic = true; continue }
        if word == "var" { break }
        if word == "let" || word == "func" || word == "init" || word == "struct" || word == "enum" || word == "typealias" || word == "subscript" {
            return nil
        }
        // Skip access modifiers like private(set), internal, public, weak, unowned, nonisolated, etc.
        skipWS()
        if i < chars.count, chars[i] == "(" {
            var depth = 0
            while i < chars.count {
                if chars[i] == "(" { depth += 1 }
                else if chars[i] == ")" { depth -= 1; if depth == 0 { i += 1; break } }
                i += 1
            }
        }
    }

    skipWS()
    let name = readIdent()
    guard !name.isEmpty else { return nil }

    // Now scan `: Type`, `= defaultValue`, and detect computed `{ ... }`
    var typeStr: String?
    var valStr: String?
    var isComputed = false
    var depth = 0
    var angleDepth = 0
    var part = 0 // 0 = before : / =, 1 = type, 2 = value
    var buf = ""

    while i < chars.count {
        if let next = skipTriviaOrString(chars, from: i) {
            if part > 0 { buf += String(chars[i..<next]) }
            i = next
            continue
        }
        let c = chars[i]
        if c == "(" || c == "[" { depth += 1 }
        else if c == ")" || c == "]" { depth = max(0, depth - 1) }
        else if c == "<" && part == 1 { angleDepth += 1 }
        else if c == ">" && part == 1 && angleDepth > 0 { angleDepth -= 1 }
        else if c == "{" && depth == 0 && angleDepth == 0 {
            if part == 1 {
                typeStr = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                buf = ""
            } else if part == 2 {
                valStr = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                buf = ""
            }
            // Check if this accessor block is computed (not didSet/willSet) or any accessor block.
            let rest = String(chars[i...])
            if !rest.contains("didSet") && !rest.contains("willSet") {
                isComputed = true
            }
            break
        } else if c == ":" && depth == 0 && angleDepth == 0 && part == 0 {
            part = 1
            i += 1
            continue
        } else if c == "=" && depth == 0 && angleDepth == 0 && part < 2 {
            if part == 1 {
                typeStr = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                buf = ""
            }
            part = 2
            i += 1
            continue
        }
        if part > 0 { buf.append(c) }
        i += 1
    }
    let tail = buf.trimmingCharacters(in: .whitespacesAndNewlines)
    if !tail.isEmpty {
        if part == 1 { typeStr = tail }
        else if part == 2 { valStr = tail }
    }
    return ParsedVar(name: name, type: typeStr, defaultValue: valStr, attributes: attrs, isStatic: isStatic, isComputed: isComputed)
}

struct ParsedClass {
    var name: String
    var visibility: String // "public " or ""
    var isFinal: Bool
    var vars: [ParsedVar]
    var hasExplicitInit: Bool
    var uniqueConstraints: [[String]]
    var compositeIndices: [[String]]
}

/// Parses a `class` declaration body for `@Model`.
func parseClass(_ src: String) throws -> ParsedClass {
    let chars = Array(src)
    var i = 0
    var visibility = ""
    var isFinal = false
    var className = ""

    func skipWS() {
        while i < chars.count {
            if let next = skipTriviaOrString(chars, from: i) { i = next; continue }
            if chars[i].isWhitespace { i += 1; continue }
            break
        }
    }
    func readWord() -> String {
        let s = i
        while i < chars.count, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "`" { i += 1 }
        return String(chars[s..<i])
    }

    // Header until opening `{`
    while i < chars.count {
        skipWS()
        guard i < chars.count else { break }
        if chars[i] == "{" { i += 1; break }
        if chars[i] == "@" {
            i += 1
            while i < chars.count, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "." { i += 1 }
            skipWS()
            if i < chars.count, chars[i] == "(" {
                var d = 0
                while i < chars.count {
                    if let next = skipTriviaOrString(chars, from: i) { i = next; continue }
                    if chars[i] == "(" { d += 1 }
                    else if chars[i] == ")" { d -= 1; if d == 0 { i += 1; break } }
                    i += 1
                }
            }
            continue
        }
        let w = readWord()
        if w == "public" || w == "open" { visibility = "public " }
        else if w == "final" { isFinal = true }
        else if w == "class" {
            skipWS()
            className = readWord()
            // Skip inheritance / where clause until `{`
            while i < chars.count {
                if let next = skipTriviaOrString(chars, from: i) { i = next; continue }
                if chars[i] == "{" { i += 1; break }
                i += 1
            }
            break
        } else if w.isEmpty {
            i += 1
        }
    }
    guard !className.isEmpty else {
        throw MacroError(message: "'@Model' can only be applied to a class declaration")
    }

    // Extract top-level statements/declarations inside the class body
    var memberDecls: [String] = []
    var braceDepth = 1
    var parenDepth = 0
    var currentStart = i
    var sawBodyToken = false

    func flushDecl(end: Int) {
        let piece = String(chars[currentStart..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !piece.isEmpty { memberDecls.append(piece) }
        currentStart = end
        sawBodyToken = false
    }

    while i < chars.count, braceDepth > 0 {
        if let next = skipTriviaOrString(chars, from: i) {
            i = next
            continue
        }
        let c = chars[i]
        if c == "{" {
            braceDepth += 1
            sawBodyToken = true
            i += 1
            continue
        }
        if c == "}" {
            braceDepth -= 1
            if braceDepth == 0 {
                flushDecl(end: i)
                break
            }
            if braceDepth == 1 && parenDepth == 0 {
                i += 1
                flushDecl(end: i)
                continue
            }
            i += 1
            continue
        }
        if c == "(" || c == "[" { parenDepth += 1; sawBodyToken = true; i += 1; continue }
        if c == ")" || c == "]" { parenDepth = max(0, parenDepth - 1); i += 1; continue }
        if braceDepth == 1 && parenDepth == 0 && (c == ";" || c.isNewline) {
            // Only flush if we've started a declaration and the next non-whitespace isn't a continuation
            // (and we aren't right after an @Attribute/@Relationship/@Transient line).
            if sawBodyToken {
                let candidate = String(chars[currentStart..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !isAttributeOnlyPrefix(candidate) && !endsWithContinuation(candidate) {
                    flushDecl(end: i)
                    i += 1
                    currentStart = i
                    continue
                }
            }
            i += 1
            continue
        }
        if !c.isWhitespace { sawBodyToken = true }
        i += 1
    }

    var vars: [ParsedVar] = []
    var hasExplicitInit = false
    var uniqueConstraints: [[String]] = []
    var compositeIndices: [[String]] = []

    for decl in memberDecls {
        if decl.hasPrefix("#Unique") {
            uniqueConstraints.append(contentsOf: parseKeyPathGroups(decl))
            continue
        }
        if decl.hasPrefix("#Index") {
            compositeIndices.append(contentsOf: parseKeyPathGroups(decl))
            continue
        }
        if isInitDecl(decl) {
            hasExplicitInit = true
            continue
        }
        if let parsed = parseSingleVar(decl) {
            vars.append(parsed)
        }
    }

    return ParsedClass(
        name: className,
        visibility: visibility,
        isFinal: isFinal,
        vars: vars,
        hasExplicitInit: hasExplicitInit,
        uniqueConstraints: uniqueConstraints,
        compositeIndices: compositeIndices
    )
}

func isAttributeOnlyPrefix(_ s: String) -> Bool {
    // True if the text so far consists only of `@Attr(...)` annotations (so the `var`/`func` is on the next line).
    let chars = Array(s)
    var i = 0
    var sawAttr = false
    while i < chars.count {
        if let next = skipTriviaOrString(chars, from: i) { i = next; continue }
        if chars[i].isWhitespace { i += 1; continue }
        if chars[i] == "@" {
            sawAttr = true
            i += 1
            while i < chars.count, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "." { i += 1 }
            while i < chars.count, chars[i].isWhitespace { i += 1 }
            if i < chars.count, chars[i] == "(" {
                var d = 0
                while i < chars.count {
                    if let next = skipTriviaOrString(chars, from: i) { i = next; continue }
                    if chars[i] == "(" { d += 1 }
                    else if chars[i] == ")" { d -= 1; if d == 0 { i += 1; break } }
                    i += 1
                }
            }
            continue
        }
        return false
    }
    return sawAttr
}

func endsWithContinuation(_ s: String) -> Bool {
    s.hasSuffix("=") || s.hasSuffix(",") || s.hasSuffix("+") || s.hasSuffix(":")
}

func isInitDecl(_ s: String) -> Bool {
    s.range(of: #"(^|\s)init(\?|!)?\s*\("#, options: .regularExpression) != nil
}

/// Parses `[\\.a, \\.b], [\\.c]` keypath groups inside `#Unique<T>(...)` or `#Index<T>(...)`.
func parseKeyPathGroups(_ src: String) -> [[String]] {
    var groups: [[String]] = []
    let chars = Array(src)
    var i = 0
    while i < chars.count {
        if chars[i] == "[" {
            let start = i + 1
            var d = 0
            while i < chars.count {
                if chars[i] == "[" { d += 1 }
                else if chars[i] == "]" {
                    d -= 1
                    if d == 0 {
                        let inner = String(chars[start..<i])
                        let names = inner.split(separator: ",").compactMap { piece -> String? in
                            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard let dot = trimmed.lastIndex(of: ".") else { return nil }
                            let prop = String(trimmed[trimmed.index(after: dot)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                            return prop.isEmpty ? nil : prop
                        }
                        if !names.isEmpty { groups.append(names) }
                        break
                    }
                }
                i += 1
            }
        }
        i += 1
    }
    return groups
}

// MARK: - Argument Parsing for @Attribute and @Relationship

func splitTopLevelArgs(_ args: String) -> [(label: String?, value: String)] {
    let chars = Array(args)
    var parts: [String] = []
    var start = 0, depth = 0, i = 0
    while i < chars.count {
        if let next = skipTriviaOrString(chars, from: i) { i = next; continue }
        let c = chars[i]
        if c == "(" || c == "[" || c == "{" { depth += 1 }
        else if c == ")" || c == "]" || c == "}" { depth = max(0, depth - 1) }
        else if c == "," && depth == 0 {
            parts.append(String(chars[start..<i]))
            start = i + 1
        }
        i += 1
    }
    if start < chars.count { parts.append(String(chars[start..<chars.count])) }
    return parts.compactMap { raw in
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Find top-level `:` for argument label
        let c = Array(trimmed)
        var d = 0
        for idx in 0..<c.count {
            if c[idx] == "(" || c[idx] == "[" { d += 1 }
            else if c[idx] == ")" || c[idx] == "]" { d = max(0, d - 1) }
            else if c[idx] == ":" && d == 0 {
                let lbl = String(c[0..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let val = String(c[(idx + 1)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if lbl.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                    return (lbl, val)
                }
                break
            }
        }
        return (nil, trimmed)
    }
}

func isOptionalType(_ type: String) -> Bool {
    let t = type.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.hasSuffix("?") || (t.hasPrefix("Optional<") && t.hasSuffix(">"))
}

// MARK: - Macro Expansions

func expandModelMember(_ src: String) throws -> String {
    let cls = try parseClass(src)
    let vis = cls.visibility
    let persisted = cls.vars.filter(\.isPersisted)

    var descriptors: [String] = []
    for v in persisted {
        let cleanName = v.name.trimmingCharacters(in: ["`"])
        if let relAttr = v.attribute("Relationship") {
            var deleteRule = ".nullify"
            var inverse = "nil"
            var originalName = "nil"
            var minCount = "0"
            var maxCount = "0"
            for arg in splitTopLevelArgs(relAttr.args) {
                switch arg.label {
                case "deleteRule": deleteRule = arg.value
                case "inverse":
                    if let dot = arg.value.lastIndex(of: ".") {
                        let inv = String(arg.value[arg.value.index(after: dot)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                        inverse = "\"\(inv)\""
                    }
                case "originalName": originalName = arg.value
                case "minimumModelCount": minCount = arg.value
                case "maximumModelCount": maxCount = arg.value
                default: break
                }
            }
            descriptors.append(
                "AtomicData._PropertyDescriptor.relationship(\"\(cleanName)\", \\\(cls.name).\(v.name), set: { $0.\(v.name) = $1 }, deleteRule: \(deleteRule), inverse: \(inverse), originalName: \(originalName), minimumModelCount: \(minCount), maximumModelCount: \(maxCount))"
            )
        } else {
            var options: [String] = []
            var originalName = "nil"
            var hashModifier = "nil"
            if let attr = v.attribute("Attribute") {
                for arg in splitTopLevelArgs(attr.args) {
                    if arg.label == nil {
                        options.append(arg.value)
                    } else if arg.label == "originalName" {
                        originalName = arg.value
                    } else if arg.label == "hashModifier" {
                        hashModifier = arg.value
                    }
                }
            }
            let optsLiteral = "[\(options.joined(separator: ", "))]"
            descriptors.append(
                "AtomicData._PropertyDescriptor.property(\"\(cleanName)\", \\\(cls.name).\(v.name), set: { $0.\(v.name) = $1 }, options: \(optsLiteral), originalName: \(originalName), hashModifier: \(hashModifier))"
            )
        }
    }

    let uniqueLiteral = cls.uniqueConstraints.map { grp in
        "[" + grp.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
    }.joined(separator: ", ")
    let indexLiteral = cls.compositeIndices.map { grp in
        "[" + grp.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
    }.joined(separator: ", ")

    let reqPrefix = cls.isFinal ? "" : "required "
    var extraDefaultInit = ""
    let allHaveDefaults = cls.vars.filter { !$0.isStatic && !$0.isComputed }.allSatisfy { v in
        v.defaultValue != nil || (v.type.map(isOptionalType) ?? false)
    }
    if !cls.hasExplicitInit && allHaveDefaults {
        extraDefaultInit = "\n\(vis)init() {}"
    }

    return """
    private let _$observationRegistrar = Observation.ObservationRegistrar()

    internal nonisolated func access<_AtomicMember>(keyPath: KeyPath<\(cls.name), _AtomicMember>) {
        _$observationRegistrar.access(self, keyPath: keyPath)
    }

    internal nonisolated func withMutation<_AtomicMember, _AtomicMutationResult>(
        keyPath: KeyPath<\(cls.name), _AtomicMember>,
        _ mutation: () throws -> _AtomicMutationResult
    ) rethrows -> _AtomicMutationResult {
        try _$observationRegistrar.withMutation(of: self, keyPath: keyPath, mutation)
    }

    \(vis)\(reqPrefix)init(_atomicEmpty: ()) {}\(extraDefaultInit)

    \(vis)static var _propertyDescriptors: [AtomicData._PropertyDescriptor<\(cls.name)>] {
        [
            \(descriptors.joined(separator: ",\n            "))
        ]
    }

    \(vis)static var uniqueConstraints: [[String]] { [\(uniqueLiteral)] }
    \(vis)static var compositeIndices: [[String]] { [\(indexLiteral)] }
    """
}

func expandModelMemberAttribute(_ memberSrc: String) -> String {
    guard let v = parseSingleVar(memberSrc), v.isPersisted else { return "" }
    return "@AtomicData._PersistedProperty"
}

func expandModelExtension(_ request: JSON) throws -> String {
    let typeName: String
    if let extended = source(request["extendedTypeSyntax"])?.trimmingCharacters(in: .whitespacesAndNewlines), !extended.isEmpty {
        typeName = extended
    } else {
        typeName = try parseClass(source(request["declSyntax"]) ?? "").name
    }
    return """
    extension \(typeName): AtomicData.PersistentModel, Observation.Observable, Swift.Hashable, Swift.Identifiable {}
    """
}

func expandPersistedPropertyPeer(_ memberSrc: String) throws -> String {
    guard let v = parseSingleVar(memberSrc) else { return "" }
    let clean = v.name.trimmingCharacters(in: ["`"])
    let backing = "_\(clean)"
    if let val = v.defaultValue {
        if let t = v.type {
            return "private var \(backing): \(t) = \(val)"
        }
        return "private var \(backing) = \(val)"
    }
    if let t = v.type {
        if isOptionalType(t) {
            return "private var \(backing): \(t) = nil"
        }
        return "private var \(backing): \(t)!"
    }
    throw MacroError(message: "Persisted property '\(v.name)' requires a type annotation or default value")
}

func expandPersistedPropertyAccessor(_ memberSrc: String) throws -> String {
    guard let v = parseSingleVar(memberSrc) else { return "" }
    let clean = v.name.trimmingCharacters(in: ["`"])
    let backing = "_\(clean)"
    return """
    {
        @storageRestrictions(initializes: \(backing))
        init(initialValue) {
            \(backing) = initialValue
        }
        get {
            access(keyPath: \\.\(v.name))
            return \(backing)
        }
        set {
            withMutation(keyPath: \\.\(v.name)) {
                \(backing) = newValue
            }
        }
    }
    """
}

func expandModelActorMember(_ src: String) -> String {
    let isPublic = src.range(of: #"(^|\s)public\s+actor\b"#, options: .regularExpression) != nil
    let vis = isPublic ? "public " : ""
    return """
    \(vis)nonisolated let modelExecutor: any AtomicData.ModelExecutor
    \(vis)nonisolated let modelContainer: AtomicData.ModelContainer

    \(vis)init(modelContainer: AtomicData.ModelContainer) {
        let modelContext = AtomicData.ModelContext(modelContainer)
        self.modelExecutor = AtomicData.DefaultSerialModelExecutor(modelContext: modelContext)
        self.modelContainer = modelContainer
    }
    """
}

func expandModelActorExtension(_ request: JSON) -> String {
    let typeName = source(request["extendedTypeSyntax"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return "extension \(typeName): AtomicData.ModelActor {}"
}

func expand(_ request: JSON) throws -> String {
    let macro = (request["macro"] as? JSON)?["typeName"] as? String
    let role = request["macroRole"] as? String
    let declSrc = source(request["declSyntax"]) ?? ""

    switch macro {
    case "PersistentModelMacro":
        switch role {
        case "member": return try expandModelMember(declSrc)
        case "memberAttribute":
            let memberSrc = source(request["memberDeclSyntax"]) ?? declSrc
            return expandModelMemberAttribute(memberSrc)
        case "extension": return try expandModelExtension(request)
        default: return ""
        }
    case "PersistedPropertyMacro":
        switch role {
        case "peer": return try expandPersistedPropertyPeer(declSrc)
        case "accessor": return try expandPersistedPropertyAccessor(declSrc)
        default: return ""
        }
    case "PersistentModelActorMacro":
        switch role {
        case "member": return expandModelActorMember(declSrc)
        case "extension": return expandModelActorExtension(request)
        default: return ""
        }
    case "AttributePropertyMacro", "RelationshipPropertyMacro", "TransientPropertyMacro",
         "UniqueConstraintsMacro", "IndexMacro":
        return ""
    default:
        throw MacroError(message: "unknown macro '\(macro ?? "")'")
    }
}

while let message = readMessage() {
    if message["getCapability"] != nil {
        send(["getCapabilityResult": ["capability": ["protocolVersion": 7]]])
        continue
    }
    guard let request = (message["expandAttachedMacro"] ?? message["expandFreestandingMacro"]) as? JSON else {
        send(["getCapabilityResult": ["capability": ["protocolVersion": 7]]])
        continue
    }
    do {
        let expanded = try expand(request)
        // For memberAttribute, returning empty string when no attribute is added must be handled cleanly.
        send(["expandMacroResult": ["expandedSource": expanded, "diagnostics": []] as JSON])
    } catch {
        let location = ((request["attributeSyntax"] ?? request["syntax"]) as? JSON)?["location"] as? JSON
        let diagnostic: JSON = [
            "message": (error as? MacroError)?.message ?? "\(error)",
            "severity": "error",
            "position": ["fileName": location?["fileName"] ?? "", "offset": location?["offset"] ?? 0] as JSON,
            "highlights": [], "notes": [], "fixIts": []
        ]
        send(["expandMacroResult": ["expandedSource": "", "diagnostics": [diagnostic]] as JSON])
    }
}
