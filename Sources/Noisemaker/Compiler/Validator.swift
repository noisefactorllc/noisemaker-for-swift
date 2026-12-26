import Foundation

public struct CompilerIncomplete: Error, LocalizedError, CustomStringConvertible, Sendable {
    public let stage: String
    public let detail: String

    public init(stage: String, detail: String) {
        self.stage = stage
        self.detail = detail
    }

    public var description: String { "Native \(stage) incomplete: \(detail)" }
    public var errorDescription: String? { description }
}

/// A validator diagnostic with the locked upstream code, severity, message and
/// location when present on the source node.
public struct CompilerDiagnostic: Equatable, Sendable, CustomStringConvertible {
    public let code: String
    public let severity: String
    public let message: String
    public let location: SourceLocation?

    public init(code: String, severity: String, message: String, location: SourceLocation?) {
        self.code = code
        self.severity = severity
        self.message = message
        self.location = location
    }

    public var description: String {
        let place = location.map { " at line \($0.line) col \($0.column)" } ?? ""
        return "\(code) \(severity)\(place): \(message)"
    }
}

/// An invalid program: the validator reported at least one error. As upstream
/// compileGraph does, it carries every diagnostic, warnings included.
public struct CompilationError: Error, LocalizedError, CustomStringConvertible, Sendable {
    public let diagnostics: [CompilerDiagnostic]

    public init(diagnostics: [CompilerDiagnostic]) { self.diagnostics = diagnostics }

    public var description: String { diagnostics.map(\.description).joined(separator: "; ") }
    public var errorDescription: String? { description }

    static func check(_ validated: ParserValue) throws {
        let diagnostics = (validated.field("diagnostics")?.elements ?? []).map { item in
            let location = item.field("location").flatMap { location -> SourceLocation? in
                guard let line = location.field("line")?.number,
                      let column = location.field("column")?.number else { return nil }
                return SourceLocation(line: Int(line), column: Int(column))
            }
            return CompilerDiagnostic(code: item.field("code")?.string ?? "",
                                      severity: item.field("severity")?.string ?? "",
                                      message: item.field("message")?.string ?? "",
                                      location: location)
        }
        if diagnostics.contains(where: { $0.severity == "error" }) {
            throw CompilationError(diagnostics: diagnostics)
        }
    }
}

/// The source-ordered semantic step planner from `lang/validator.js`.
/// Unsupported dynamic expressions currently fail explicitly; they never
/// enter the expansion stage as a plausible but incorrectly evaluated value.
public enum NoisemakerValidator {
    public static func validate(_ ast: ParserValue, registry: EffectRegistry) throws -> ParserValue {
        var validator = Validator(registry: registry)
        return try validator.validate(ast)
    }

    private struct Validator {
        private static let stateValues: Set<String> = [
            "time", "frame", "mouse", "resolution", "seed", "a", "u1", "u2", "u3", "u4",
            "s1", "s2", "b1", "b2", "a1", "a2", "deltaTime"
        ]
        private static let allowedAutomationStringParams: Set<String> = [
            "midi.name", "midi.id", "audio.name", "audio.id"
        ]
        private static let automationFields: [String: [String]] = [
            "Oscillator": ["oscType", "min", "max", "speed", "offset", "seed"],
            "Midi": ["channel", "mode", "min", "max", "sensitivity", "name", "id", "cc", "nrpn", "zone", "members"],
            "Audio": ["band", "min", "max", "channel", "name", "id"]
        ]
        private static let maxAutomationDepth = 8
        private static let letMarks = [
            "_letKey", "_letScope", "_letOccurrence", "_letName",
            "_letCounted", "_heldByLet", "_letCallName", "_letIdOrigin"
        ]
        private static let randomFunctions: Set<String> = [
            "rand", "randInt", "pick", "chance", "randColor", "choices"
        ]
        let registry: EffectRegistry
        var tempIndex = 0
        var occurrences: [String: Int] = [:]
        var authoredIds: Set<String> = []
        var givenKeys: Set<String> = []
        var claimedKeyIds: Set<String> = []
        var diagnostics: [ParserValue] = []
        var symbols: [String: ParserValue] = [:]
        var searchOrder: [String] = []
        /// Names of the top-level lets that come after the current statement.
        var pendingLets: Set<String> = []
        /// Identifier reads that already have their S003 for a read before the
        /// let. Upstream keys them by node identity; parser positions are unique.
        var readsBeforeLet: Set<String> = []
        var reportedAutomationCycles: Set<String> = []
        var isLegacy1x = false
        var elementIdIndex: [String: Int] = [:]
        var duplicateIds: [[ParserValue]] = []
        var nextLetIdOrigin = 0
        var usedLetIds: Set<Double> = []
        var hasSeedDirective = false
        var programSeed: UInt32 = 0
        var seedScopes: [UInt32] = []
        var seedScopeOwn: [Bool] = []
        var draws = false
        var ifCount = 0
        var keyScope: [String] = []
        var valueKeys: [String] = []
        var valueAbsolute: [String?] = []
        var letCallPositions: Set<String> = []
        var letDeclarations: [String: Int] = [:]
        var letNames: [String: Set<String>] = [:]
        var reportedLetNames: Set<String> = []

        private var scopeSeed: UInt32 { seedScopes.last ?? programSeed }
        private var inOwnSeed: Bool { seedScopeOwn.last ?? false }

        private static func containsRandom(_ node: ParserValue?) -> Bool {
            guard let node, !node.isNull, !node.isUndefined else { return false }
            if let elements = node.elements {
                return elements.contains { containsRandom($0) }
            }
            switch node.type {
            case "Random":
                return true
            case "Binary":
                return containsRandom(node.field("left")) || containsRandom(node.field("right"))
            case "Unary":
                return containsRandom(node.field("arg"))
            case "ArrayLiteral":
                return containsRandom(node.field("elements"))
            case "Chain":
                return false
            case "Call":
                guard let callee = node.field("name")?.string else { return false }
                if randomFunctions.contains(callee) { return true }
                if ["vec2", "vec3", "vec4"].contains(callee) {
                    if containsRandom(node.field("args")) { return true }
                    if let kwFields = node.field("kwargs")?.fields {
                        return kwFields.contains { containsRandom($0.value) }
                    }
                }
                return false
            default:
                if let type = node.type, let fields = Self.automationFields[type] {
                    return fields.contains { containsRandom(node.field($0)) }
                }
                return false
            }
        }

        mutating func validate(_ ast: ParserValue) throws -> ParserValue {
            guard ast.type == "Program",
                  let namespace = ast.field("namespace"),
                  let search = namespace.field("searchOrder")?.elements,
                  let plans = ast.field("plans")?.elements else {
                throw CompilerIncomplete(stage: "validator", detail: "malformed parser program")
            }
            collectAuthoredIds(ast)
            let shadersDirective = ast.field("shaders")
            if let version = shadersDirective?.field("value")?.string,
               version.range(of: #"^1(?:\.(?:0|[1-9][0-9]*)){0,2}$"#, options: .regularExpression) != nil {
                isLegacy1x = true
            }
            if let seedNode = ast.field("seed"), !seedNode.isNull, !seedNode.isUndefined,
               let seedNumber = seedNode.field("value")?.number,
               seedNumber.isFinite, seedNumber >= 0, seedNumber <= Double(UInt32.max),
               seedNumber.rounded() == seedNumber {
                hasSeedDirective = true
                draws = true
                programSeed = UInt32(seedNumber)
            }
            searchOrder = try search.map { value in
                guard let name = value.string else {
                    throw CompilerIncomplete(stage: "validator", detail: "non-string search namespace")
                }
                return name
            }
            guard !searchOrder.isEmpty else {
                throw CompilerIncomplete(stage: "validator", detail: "missing search directive")
            }
            let vars = ast.field("vars")?.elements ?? []
            // Statements compile in order. Each one sees the lets written before
            // it, and the latest assignment of a name wins. Lets that come after
            // the last statement are still declared, so their own checks run.
            var nextVar = 0
            func declareVarsBefore(_ planIndex: Double, _ validator: inout Validator) throws {
                while nextVar < vars.count,
                      (vars[nextVar].hiddenField("planIndex")?.number ?? 0) <= planIndex {
                    try validator.declareVar(vars[nextVar])
                    nextVar += 1
                }
                validator.pendingLets = Set(vars[nextVar...].compactMap { $0.field("name")?.string })
            }
            var planned: [ParserValue] = []
            for (index, statement) in plans.enumerated() {
                try declareVarsBefore(Double(index), &self)
                if let plan = try compileStatement(statement) { planned.append(plan) }
            }
            try declareVarsBefore(.infinity, &self)
            // The reference settles duplicates after planning, in first-id
            // order. A repeated let literal already reported S011 instead.
            for group in duplicateIds {
                for node in group { reportDuplicateId(node) }
            }
            let render = ast.field("render")?.field("name") ?? .null
            var fields: [(String, ParserValue)] = [
                ("plans", .array(planned)), ("diagnostics", .array(diagnostics)),
                ("render", render), ("vars", .array(vars)),
                ("searchNamespaces", .array(searchOrder.map { .string($0) }))
            ]
            for name in ["seed", "gamut", "migration", "shaders"] {
                if let value = ast.field(name)?.field("value") { fields.append((name, value)) }
            }
            if draws { fields.append(("draws", .bool(true))) }
            if let comments = ast.field("trailingComments") { fields.append(("trailingComments", comments)) }
            return .object(fields)
        }

        private mutating func declareVar(_ variable: ParserValue) throws {
            guard variable.type == "VarAssign", let name = variable.field("name")?.string,
                  let expression = variable.field("expr") else {
                throw CompilerIncomplete(stage: "validator", detail: "malformed variable declaration")
            }
            recordLetCalls(expression)
            var value = try substitute(jsonClone(expression), resolving: [name])
            let isEffectExpr = (value.type == "Chain" || value.type == "Call") &&
                !(value.type == "Call" && ["vec2", "vec3", "vec4"].contains(value.field("name")?.string ?? ""))
            if isEffectExpr {
                let letKey = letKeyOf(name, kind: "effect")
                let letScope = keyScope.joined(separator: "/")
                value = markLetElements(value, letKey: letKey, letScope: letScope)
            }
            value = markLetIds(value)
            if value.isNull || value.isUndefined || (value.type == "Ident" &&
                ["null", "undefined"].contains(value.field("name")?.string ?? "")) {
                report("S004", variable)
                return
            }
            if value.type == "Ident", let identifier = value.field("name")?.string,
               symbols[identifier] == nil, !Self.stateValues.contains(identifier),
               registry.validatorOp(identifier) == nil,
               !searchOrder.contains(where: { registry.validatorOp("\($0).\(identifier)") != nil }) {
                report("S003", value)
                return
            }
            symbols[name] = value
        }

        private func locKey(_ node: ParserValue) -> String? {
            if let loc = node.field("loc"),
               let line = loc.field("line")?.number,
               let col = loc.field("col")?.number ?? loc.field("column")?.number {
                return "\(Int(line)):\(Int(col))"
            }
            if let position = node.sourcePosition {
                return "\(position.line):\(position.column)"
            }
            return nil
        }

        private func copyLetMarks(from source: ParserValue, to target: ParserValue) -> ParserValue {
            var result = target
            for mark in Self.letMarks {
                if let value = source.hiddenField(mark), !value.isUndefined {
                    result = result.addingHidden(mark, value)
                }
            }
            return result
        }

        private mutating func recordLetCalls(_ node: ParserValue) {
            if node.type == "Call", let key = locKey(node) {
                letCallPositions.insert(key)
            }
            for field in node.fields ?? [] { recordLetCalls(field.value) }
            for element in node.elements ?? [] { recordLetCalls(element) }
        }

        private func opNameOf(_ call: ParserValue) -> String? {
            guard let name = call.field("name")?.string else { return nil }
            let namespace = call.field("namespace")
            var candidates: [String] = []
            if let resolved = namespace?.field("resolved")?.string { candidates.append("\(resolved).\(name)") }
            let effectiveSearch = namespace?.field("searchOrder")?.elements?.compactMap(\.string) ?? searchOrder
            candidates += effectiveSearch.map { "\($0).\(name)" }
            return candidates.first { registry.validatorOp($0) != nil }
        }

        private func occurrenceNameOf(_ call: ParserValue) -> String {
            let rawName = call.field("name")?.string ?? ""
            guard let opName = opNameOf(call) else { return rawName }
            let keyOp = drawKeyEffectName(opName)
            if keyOp != opName, let dot = keyOp.lastIndex(of: ".") {
                return String(keyOp[keyOp.index(after: dot)...])
            }
            return rawName
        }

        private mutating func nextOccurrence(_ effectName: String) -> String {
            occurrences[effectName, default: 0] += 1
            return "\(effectName)_\(occurrences[effectName]!)"
        }

        private mutating func letKeyOf(_ name: String, kind: String) -> String {
            let scopeKey = "\(keyScope.joined(separator: "/"))|\(name)|\(kind)"
            let k = (letDeclarations[scopeKey] ?? 0) + 1
            letDeclarations[scopeKey] = k
            return k == 1 ? "let:\(name)" : "let:\(name)#\(k)"
        }

        private func isEffectValue(_ node: ParserValue?) -> Bool {
            guard let node, node.type == "Chain" || node.type == "Call" else { return false }
            let head = node.type == "Chain" ? node.field("chain")?.elements?.first : node
            return head?.type == "Call" && head?.field("name")?.string != nil
        }

        private func writtenInLet(_ node: ParserValue?) -> Bool {
            guard let node else { return false }
            let head = node.type == "Chain" ? node.field("chain")?.elements?.first : node
            guard let head else { return false }
            return head.hiddenField("_heldByLet")?.bool == true
                || locKey(head).map(letCallPositions.contains) == true
        }

        private mutating func reportLetName(_ at: ParserValue, name: String, message: String) {
            if let key = locKey(at) {
                let reportKey = "\(key)|\(name)"
                if reportedLetNames.contains(reportKey) { return }
                reportedLetNames.insert(reportKey)
            }
            report("S014", at, message)
        }

        private mutating func markLetCallSurfaceArgs(_ call: ParserValue) -> ParserValue {
            guard let opName = opNameOf(call),
                  let specs = registry.validatorOp(opName)?.field("args")?.elements else {
                return call
            }
            let aliases = registry.paramAliases.mapEntries?.first {
                $0.key.stringValue == opName
            }?.value.objectFields ?? []
            var aliasForCanonical: [String: [String]] = [:]
            for alias in aliases {
                if let canonical = alias.value.stringValue {
                    aliasForCanonical[canonical, default: []].append(alias.name)
                }
            }

            var posArgs = call.field("args")?.elements ?? []
            var kwFields = call.field("kwargs")?.fields?.map { ($0.name, $0.value) } ?? []
            let hasKwargs = call.field("kwargs") != nil
            var cursor = 0
            var changed = false

            for (index, spec) in specs.enumerated() {
                guard let key = spec.field("name")?.string,
                      let type = spec.field("type")?.string else { continue }
                if !hasKwargs { cursor = index }
                let aliasNames = aliasForCanonical[key] ?? []
                let kwIndex = kwFields.firstIndex { $0.0 == key || aliasNames.contains($0.0) }
                if let kwIndex {
                    if type == "surface" && isEffectValue(kwFields[kwIndex].1) {
                        kwFields[kwIndex].1 = markLetValue(kwFields[kwIndex].1)
                        changed = true
                    }
                } else if cursor < posArgs.count {
                    if type == "surface" && isEffectValue(posArgs[cursor]) {
                        posArgs[cursor] = markLetValue(posArgs[cursor])
                        changed = true
                    }
                    cursor += 1
                }
            }
            guard changed, let fields = call.fields else { return call }
            let updated: [(String, ParserValue)] = fields.map { field in
                if field.name == "args" { return ("args", .array(posArgs)) }
                if field.name == "kwargs" { return ("kwargs", .object(kwFields)) }
                return (field.name, field.value)
            }
            return copyLetMarks(from: call, to: .object(updated, position: call.sourcePosition,
                                                        subchainArgumentDiagnostics: call.subchainArgumentDiagnostics))
        }

        private mutating func markLetValue(_ node: ParserValue) -> ParserValue {
            if node.type == "Chain", let elements = node.field("chain")?.elements, let fields = node.fields {
                let mapped = elements.map { element -> ParserValue in
                    guard element.type == "Call" else { return element }
                    var c = element
                    if c.hiddenField("_letCounted")?.bool != true && c.hiddenField("_letKey") == nil {
                        c = c.addingHidden("_letCounted", .bool(true))
                        _ = nextOccurrence(occurrenceNameOf(c))
                    }
                    return markLetCallSurfaceArgs(c)
                }
                let updated = fields.map { $0.name == "chain" ? ("chain", ParserValue.array(mapped)) : ($0.name, $0.value) }
                return copyLetMarks(from: node, to: .object(updated, position: node.sourcePosition,
                                                            subchainArgumentDiagnostics: node.subchainArgumentDiagnostics))
            }
            if node.type == "Call" {
                var c = node
                if c.hiddenField("_letCounted")?.bool != true && c.hiddenField("_letKey") == nil {
                    c = c.addingHidden("_letCounted", .bool(true))
                    _ = nextOccurrence(occurrenceNameOf(c))
                }
                return markLetCallSurfaceArgs(c)
            }
            return node
        }

        private mutating func markLetElements(_ node: ParserValue, letKey: String, letScope: String) -> ParserValue {
            var elements: [ParserValue]
            let isChain = node.type == "Chain"
            if isChain {
                elements = node.field("chain")?.elements ?? []
            } else {
                elements = [node]
            }
            var ownIndices: [Int] = []
            for i in elements.indices {
                guard elements[i].type == "Call", elements[i].field("name")?.string != nil else { continue }
                var c = elements[i]
                if c.hiddenField("_letKey") == nil {
                    let occ = nextOccurrence(occurrenceNameOf(c))
                    c = c.addingHidden("_letKey", .string(letKey))
                        .addingHidden("_letScope", .string(letScope))
                        .addingHidden("_letOccurrence", .string(occ))
                    ownIndices.append(i)
                } else if c.hiddenField("_letCallName") != nil {
                    c = c.addingHidden("_letKey", .string(letKey))
                        .addingHidden("_letScope", .string(letScope))
                        .addingHidden("_letName", .undefined)
                    ownIndices.append(i)
                }
                c = markLetCallSurfaceArgs(c)
                elements[i] = c
            }

            // nameLetElements: assign names within the let.
            var names: Set<String> = []
            for i in ownIndices {
                let c = elements[i]
                if let id = c.field("kwargs")?.field("_id"),
                   id.type == "String", id.field("_varRef") == nil,
                   let value = id.field("value")?.string,
                   value.range(of: #"^[A-Za-z][A-Za-z0-9_]*$"#, options: .regularExpression) != nil,
                   !names.contains(value) {
                    elements[i] = c.addingHidden("_letName", .string(value))
                    names.insert(value)
                }
            }
            for i in ownIndices {
                let c = elements[i]
                if c.hiddenField("_letName")?.string != nil { continue }
                let occ = c.hiddenField("_letOccurrence")?.string ?? occurrenceNameOf(c)
                var name = occ
                while names.contains(name) { name += "'" }
                if name != occ {
                    reportLetName(c, name: name, message: "'\(occ)' is another element's _id: in this let, so this element draws as '\(name)'")
                }
                elements[i] = c.addingHidden("_letName", .string(name))
                names.insert(name)
            }
            letNames[Self.joinKey([letScope, letKey])] = names

            if isChain, let fields = node.fields {
                let updated = fields.map { $0.name == "chain" ? ("chain", ParserValue.array(elements)) : ($0.name, $0.value) }
                return copyLetMarks(from: node, to: .object(updated, position: node.sourcePosition,
                                                            subchainArgumentDiagnostics: node.subchainArgumentDiagnostics))
            }
            return elements[0]
        }

        private mutating func reportDuplicateId(_ node: ParserValue) {
            guard let id = node.field("value")?.string else { return }
            report("S010", node, "Duplicate _id: \"\(id)\": another element, compiled before this one, keeps it")
        }

        private mutating func markLetIds(_ node: ParserValue) -> ParserValue {
            if let elements = node.elements {
                return .array(elements.map { markLetIds($0) })
            }
            guard let fields = node.fields else { return node }
            let mapped: [(String, ParserValue)] = fields.map { field in
                if node.type == "Call", field.name == "kwargs", let kwFields = field.value.fields {
                    let mappedKw = kwFields.map { kw -> (String, ParserValue) in
                        let value = markLetIds(kw.value)
                        // An alias of a let keeps the original literal's identity.
                        guard kw.name == "_id", value.hiddenField("_letIdOrigin") == nil else {
                            return (kw.name, value)
                        }
                        nextLetIdOrigin += 1
                        return (kw.name, value.addingHidden("_letIdOrigin", .number(Double(nextLetIdOrigin))))
                    }
                    return (field.name, .object(mappedKw, position: field.value.sourcePosition))
                }
                return (field.name, markLetIds(field.value))
            }
            return copyLetMarks(from: node, to: .object(mapped, position: node.sourcePosition,
                                                        subchainArgumentDiagnostics: node.subchainArgumentDiagnostics))
        }

        private func resolveCall(_ call: ParserValue) -> ParserValue {
            guard call.type == "Call", let name = call.field("name")?.string,
                  let val = symbols[name] else { return call }
            if val.type == "Ident", let target = val.field("name")?.string, let fields = call.fields {
                let mapped = fields.map { $0.name == "name" ? ("name", ParserValue.string(target)) : ($0.name, $0.value) }
                return copyLetMarks(from: call, to: .object(mapped, position: call.sourcePosition,
                                                            subchainArgumentDiagnostics: call.subchainArgumentDiagnostics))
            }
            if val.type == "Call", let valName = val.field("name")?.string {
                let mergedArgs = (val.field("args")?.elements ?? []) + (call.field("args")?.elements ?? [])
                var mergedKw: [(String, ParserValue)] = val.field("kwargs")?.fields?.map { ($0.name, $0.value) } ?? []
                for kw in call.field("kwargs")?.fields ?? [] {
                    if let idx = mergedKw.firstIndex(where: { $0.0 == kw.name }) {
                        mergedKw[idx].1 = kw.value
                    } else {
                        mergedKw.append((kw.name, kw.value))
                    }
                }
                var fields: [(String, ParserValue)] = [
                    ("type", .string("Call")),
                    ("name", .string(valName)),
                    ("args", .array(mergedArgs))
                ]
                if !mergedKw.isEmpty || val.field("kwargs") != nil || call.field("kwargs") != nil {
                    fields.append(("kwargs", .object(mergedKw)))
                }
                if let loc = call.field("loc") ?? val.field("loc") {
                    fields.append(("loc", loc))
                }
                if let ns = call.field("namespace") ?? val.field("namespace") {
                    fields.append(("namespace", ns))
                }
                let built = ParserValue.object(fields, position: call.sourcePosition ?? val.sourcePosition,
                                               subchainArgumentDiagnostics: call.subchainArgumentDiagnostics)
                return copyLetMarks(from: val, to: built)
                    .addingHidden("_heldByLet", .bool(true))
                    .addingHidden("_letCallName", .string(name))
            }
            return call
        }

        private mutating func letKeyName(call: ParserValue, letKey: String, at: ParserValue) -> String {
            let own = call.hiddenField("_letName")?.string
                ?? call.hiddenField("_letOccurrence")?.string
                ?? occurrenceNameOf(call)
            guard let idNode = call.field("kwargs")?.field("_id"),
                  idNode.type == "String",
                  idNode.field("_varRef") == nil,
                  idNode.hiddenField("_letIdOrigin") == nil,
                  let rawId = idNode.field("value")?.string,
                  rawId.range(of: #"^[A-Za-z][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else {
                return own
            }
            if claimedKeyIds.contains(rawId) { return own }
            claimedKeyIds.insert(rawId)
            let names = letNames[letKey] ?? []
            var name = rawId
            while names.contains(name) { name += "'" }
            if name != rawId {
                reportLetName(at, name: name, message: "'\(rawId)' is the let's own name for an element, so this element draws as '\(name)'")
            }
            return name
        }

        private func readKey(_ node: ParserValue) -> String? {
            guard let position = node.sourcePosition, let name = node.field("name")?.string else { return nil }
            return "\(position.start):\(position.end):\(name)"
        }

        /// A statement that reads a variable before any let assigns it gets S003
        /// "Variable used before assignment" at the identifier. Other diagnostics
        /// for that identifier are not added.
        private mutating func reportReadsBeforeLet(_ node: ParserValue?) {
            guard !pendingLets.isEmpty, let node else { return }
            if let elements = node.elements {
                for element in elements { reportReadsBeforeLet(element) }
                return
            }
            guard let fields = node.fields else { return }
            if node.type == "Ident", let name = node.field("name")?.string,
               pendingLets.contains(name), symbols[name] == nil {
                if let key = readKey(node), readsBeforeLet.contains(key) { return }
                var ident: [(String, ParserValue)] = [("type", .string("Ident")), ("name", .string(name))]
                if let position = node.sourcePosition {
                    ident.append(("loc", .object([("line", .number(Double(position.line))),
                                                  ("column", .number(Double(position.column)))])))
                }
                report("S003", .object(ident))
                if let key = readKey(node) { readsBeforeLet.insert(key) }
                return
            }
            for field in fields { reportReadsBeforeLet(field.value) }
        }

        private mutating func compileStatement(_ statement: ParserValue) throws -> ParserValue? {
            switch statement.type {
            case "IfStmt":
                ifCount += 1
                let ifKey = "if_\(ifCount)"
                func inBranch(_ k: Int, _ body: ParserValue?, _ validator: inout Validator) throws -> ParserValue {
                    validator.keyScope.append("\(ifKey)/b\(k)")
                    defer { validator.keyScope.removeLast() }
                    return try validator.compileBlock(body)
                }
                reportReadsBeforeLet(statement.field("condition"))
                let condition = try evalCondition(statement.field("condition"))
                let thenBranch = try inBranch(0, statement.field("then"), &self)
                var elif: [ParserValue] = []
                var branch = 0
                for item in statement.field("elif")?.elements ?? [] {
                    branch += 1
                    reportReadsBeforeLet(item.field("condition"))
                    let elifCondition = try evalCondition(item.field("condition"))
                    elif.append(.object([("cond", elifCondition), ("then", try inBranch(branch, item.field("then"), &self))]))
                }
                let elseBranch = try inBranch(branch + 1, statement.field("else"), &self)
                return .object([("type", .string("Branch")), ("cond", condition), ("then", thenBranch),
                                ("elif", .array(elif)), ("else", elseBranch)])
            case "Break": return .object([("type", .string("Break"))])
            case "Continue": return .object([("type", .string("Continue"))])
            case "Return":
                var fields: [(String, ParserValue)] = [("type", .string("Return"))]
                if let value = statement.field("value") {
                    reportReadsBeforeLet(value)
                    fields.append(("value", try evalExpr(value)))
                }
                return .object(fields)
            default:
                return try compileChainStatement(statement)
            }
        }

        /// A `let` inside a block applies to the rest of that block only, so a
        /// block cannot change how statements outside it compile.
        private mutating func compileBlock(_ body: ParserValue?) throws -> ParserValue {
            var result: [ParserValue] = []
            var shadowed: [(String, ParserValue?)] = []
            for statement in body?.elements ?? [] {
                if statement.type == "VarAssign" {
                    if let name = statement.field("name")?.string, !shadowed.contains(where: { $0.0 == name }) {
                        shadowed.append((name, symbols[name]))
                    }
                    try declareVar(statement)
                    // Kept as the parser node, like the top-level `vars` entries.
                    result.append(statement)
                    continue
                }
                if let compiled = try compileStatement(statement) { result.append(compiled) }
            }
            for (name, previous) in shadowed { symbols[name] = previous }
            return .array(result)
        }

        private mutating func evalExpr(_ node: ParserValue) throws -> ParserValue {
            let expression = try substitute(jsonClone(node))
            if ["Chain", "Call"].contains(expression.type ?? "") {
                throw CompilerIncomplete(stage: "validator", detail: "control-flow chain expression")
            }
            if expression.type == "Member", let path = expression.field("path")?.elements?.compactMap(\.string),
               let resolved = resolveEnum(path) {
                if let number = resolved.number { return .object([("type", .string("Number")), ("value", .number(number))]) }
                return resolved
            }
            return expression
        }

        /// Upstream toBoolean: a number is true unless it is zero; other values use JS truthiness.
        private static func truthy(_ value: ParserValue) -> Bool {
            if let number = value.number { return number != 0 }
            if let flag = value.bool { return flag }
            if let text = value.string { return !text.isEmpty }
            return !value.isNull && !value.isUndefined
        }

        private mutating func evalCondition(_ node: ParserValue?) throws -> ParserValue {
            guard let node else { return .bool(false) }
            let expression = try evalExpr(node)
            switch expression.type {
            case "Number": return .bool(Self.truthy(expression.field("value") ?? .undefined))
            case "Boolean": return .bool(expression.field("value")?.bool == true)
            case "Func":
                guard validFunction(expression, parameter: nil) else { return .bool(false) }
                return .object([("fn", .taggedFunction("(state) => toBoolean(fn(state))"))])
            case "Ident":
                guard let name = expression.field("name")?.string else { return .bool(false) }
                if let symbol = symbols[name] { return try evalCondition(symbol) }
                if Self.stateValues.contains(name) {
                    return .object([("fn", .taggedFunction("(state)=>toBoolean(state[key])"))])
                }
                report("S003", expression)
                return .bool(false)
            case "Member":
                let path = expression.field("path")?.elements?.compactMap(\.string) ?? []
                if let resolved = resolveEnum(path) { return .bool(Self.truthy(resolved)) }
                report("S001", expression, "Unknown enum path: '\(path.isEmpty ? "unknown" : path.joined(separator: "."))'")
                return .bool(false)
            case "String", "Color", "ArrayLiteral", "OutputRef", "SourceRef":
                return .bool(false)
            default:
                throw CompilerIncomplete(stage: "validator", detail: "control-flow condition \(expression.type ?? "unknown")")
            }
        }

        private mutating func compileChainStatement(_ statement: ParserValue) throws -> ParserValue? {
            guard let calls = statement.field("chain")?.elements else {
                throw CompilerIncomplete(stage: "validator", detail: "non-chain statement")
            }
            reportReadsBeforeLet(statement.field("chain"))
            let write = statement.field("write")
            let write3d = statement.field("write3d")
            let present = { (value: ParserValue?) in value.map { !$0.isNull && !$0.isUndefined } ?? false }
            if !present(write) && !present(write3d) {
                report("S001", calls.first, "Chain must have explicit write() or write3d() target")
                return nil
            }
            let writeSurface: ParserValue
            if present(write) {
                guard let write, write.type == "OutputRef",
                      let writeName = write.field("name")?.string else {
                    throw CompilerIncomplete(stage: "validator", detail: "chain requires a 2D output write")
                }
                writeSurface = .object([("kind", .string("output")), ("name", .string(writeName))])
            } else {
                writeSurface = .null
            }
            let write3dSurface: ParserValue
            if present(write3d) {
                guard let write3d,
                      let tex3dName = write3d.field("tex3d")?.field("name")?.string ?? write3d.field("tex3d")?.string,
                      let geoName = write3d.field("geo")?.field("name")?.string ?? write3d.field("geo")?.string else {
                    throw CompilerIncomplete(stage: "validator", detail: "chain requires valid write3d target")
                }
                write3dSurface = .object([
                    ("tex3d", .object([("kind", .string("vol")), ("name", .string(tex3dName))])),
                    ("geo", .object([("kind", .string("geo")), ("name", .string(geoName))]))
                ])
            } else {
                write3dSurface = .null
            }
            var chain: [ParserValue] = []
            var current: Int? = nil
            try appendChainNodes(calls, current: &current, chain: &chain)
            let final = current.map { ParserValue.number(Double($0)) } ?? .null
            var fields: [(String, ParserValue)] = [
                ("chain", .array(chain)), ("write", writeSurface),
                ("write3d", write3dSurface), ("final", final), ("states", .array([]))
            ]
            if let comments = statement.field("leadingComments") { fields.append(("leadingComments", comments)) }
            return .object(fields)
        }

        private mutating func appendChainNodes(_ calls: [ParserValue], current: inout Int?,
                                               chain: inout [ParserValue]) throws {
            for original in calls {
                switch original.type {
                case "Call":
                    guard let step = try compileCall(original, current: current, chain: &chain) else { continue }
                    chain.append(step)
                    current = tempIndex - 1
                case "Read":
                    guard current == nil else {
                        report("S001", original, "read() is a starter node and cannot be chained inline. Use standalone read() to start a new chain.")
                        continue
                    }
                    guard let surface = toSurface(original.field("surface")) else {
                        report("S001", original, "read() requires a valid surface reference")
                        continue
                    }
                    let args = ParserValue.object([("tex", surface)])
                    let step = makeStep(op: "_read", args: args, from: nil, builtin: true,
                                        comments: original.field("leadingComments"))
                    chain.append(step)
                    current = tempIndex - 1
                case "Read3D":
                    guard current == nil else {
                        report("S001", original, "read3d() is a starter node and cannot be chained inline. Use standalone read3d() to start a new chain.")
                        continue
                    }
                    let tex3dNode = original.field("tex3d")
                    let geoNode = original.field("geo")
                    guard let tex3dName = tex3dNode?.field("name")?.string,
                          let geoName = geoNode?.field("name")?.string else {
                        report("S001", original, "read3d() as starter requires tex3d and geo references")
                        continue
                    }
                    let tex3dKind = tex3dNode?.type == "VolRef" ? "vol" : "tex3d"
                    var stepArgs: [(String, ParserValue)] = [
                        ("tex3d", .object([("kind", .string(tex3dKind)), ("name", .string(tex3dName))])),
                        ("geo", .object([("kind", .string("geo")), ("name", .string(geoName))]))
                    ]
                    if original.field("_skip")?.bool == true {
                        stepArgs.append(("_skip", .bool(true)))
                    }
                    let step = makeStep(op: "_read3d", args: .object(stepArgs), from: nil, builtin: true,
                                        comments: original.field("leadingComments"))
                    chain.append(step)
                    current = tempIndex - 1
                case "Write":
                    guard let surface = toSurface(original.field("surface")) else {
                        report("S001", original, "write() requires a valid surface reference")
                        continue
                    }
                    guard let input = current else {
                        report("S005", original, "write() requires an input - cannot be first in chain")
                        continue
                    }
                    let args = ParserValue.object([("tex", surface)])
                    let step = makeStep(op: "_write", args: args, from: input, builtin: true,
                                        comments: original.field("leadingComments"))
                    chain.append(step)
                    current = tempIndex - 1
                case "Write3D":
                    let tex3dNode = original.field("tex3d")
                    let geoNode = original.field("geo")
                    guard let tex3dName = tex3dNode?.field("name")?.string,
                          let geoName = geoNode?.field("name")?.string else {
                        report("S001", original, "write3d() requires tex3d and geo references")
                        continue
                    }
                    guard let input = current else {
                        report("S005", original, "write3d() requires an input - cannot be first in chain")
                        continue
                    }
                    let tex3dKind = tex3dNode?.type == "VolRef" ? "vol" : "tex3d"
                    let args = ParserValue.object([
                        ("tex3d", .object([("kind", .string(tex3dKind)), ("name", .string(tex3dName))])),
                        ("geo", .object([("kind", .string("geo")), ("name", .string(geoName))]))
                    ])
                    let step = makeStep(op: "_write3d", args: args, from: input, builtin: true,
                                        comments: original.field("leadingComments"))
                    chain.append(step)
                    current = tempIndex - 1
                case "Subchain":
                    for report in original.subchainArgumentDiagnostics {
                        var fields: [(String, ParserValue)] = [
                            ("code", .string(report.code)),
                            ("message", .string(report.message)),
                            ("severity", .string(report.severity)),
                            ("nodeId", original.field("id") ?? .undefined)
                        ]
                        if let location = report.location {
                            fields.append(("location", .object([
                                ("line", .number(Double(location.line))),
                                ("column", .number(Double(location.column)))
                            ])))
                        }
                        diagnostics.append(.object(fields))
                    }
                    guard let input = current else {
                        report("S005", original, "subchain() requires an input - cannot be first in chain")
                        continue
                    }
                    guard let body = original.field("body")?.elements else {
                        throw CompilerIncomplete(stage: "validator", detail: "subchain requires a body")
                    }
                    let args = ParserValue.object([
                        ("name", original.field("name") ?? .null),
                        ("id", original.field("id") ?? .null)
                    ])
                    chain.append(makeStep(op: "_subchain_begin", args: args, from: input,
                                          builtin: true, comments: original.field("leadingComments")))
                    current = tempIndex - 1
                    try appendChainNodes(body, current: &current, chain: &chain)
                    chain.append(makeStep(op: "_subchain_end", args: args, from: current,
                                          builtin: true, comments: nil))
                    current = tempIndex - 1
                default:
                    throw CompilerIncomplete(stage: "validator", detail: "chain node \(original.type ?? "unknown")")
                }
            }
        }

        /// Returns nil when upstream skips the call after an error diagnostic.
        private mutating func collectAuthoredIds(_ node: ParserValue) {
            if node.type == "PartDecl" { return }
            if let id = node.field("kwargs")?.field("_id") ?? node.field("_id"),
               id.type == "String", let value = id.field("value")?.string {
                authoredIds.insert(value)
            }
            for field in node.fields ?? [] { collectAuthoredIds(field.value) }
            for value in node.elements ?? [] { collectAuthoredIds(value) }
        }

        private mutating func elementNames(_ call: ParserValue, name: String) -> (String, String) {
            occurrences[name, default: 0] += 1
            let occurrence = "\(name)_\(occurrences[name]!)"
            if let id = call.field("kwargs")?.field("_id"), id.type == "String",
               let value = id.field("value")?.string,
               value.range(of: #"^[A-Za-z][A-Za-z0-9_]*$"#, options: .regularExpression) != nil,
               !claimedKeyIds.contains(value) {
                claimedKeyIds.insert(value)
                return (occurrence, value)
            }
            var key = occurrence
            while authoredIds.contains(key) || givenKeys.contains(key) { key += "'" }
            givenKeys.insert(key)
            if key != occurrence {
                report("S014", call, "'\(occurrence)' is another element's _id:, so this element draws as '\(key)'")
            }
            return (occurrence, key)
        }

        private static func mix32(_ x: UInt32) -> UInt32 {
            var z = x &+ 0x9E3779B9
            z = (z ^ (z >> 16)) &* 0x21F0AAAD
            z = (z ^ (z >> 15)) &* 0x735A2D97
            return z ^ (z >> 15)
        }

        private static func fnv1a32(_ text: String) -> UInt32 {
            var h: UInt32 = 0x811C9DC5
            for byte in text.utf8 {
                h ^= UInt32(byte)
                h = h &* 0x01000193
            }
            return h
        }

        private static func drawU32(seed: UInt32, key: String) -> UInt32 {
            mix32(mix32(seed) ^ fnv1a32(key))
        }

        private static func randIntFrom(_ u: UInt32, min rawMin: Double, max rawMax: Double) -> Double {
            var lo = Int64(rawMin)
            var hi = Int64(rawMax)
            if hi < lo { swap(&lo, &hi) }
            let range = hi - lo + 1
            return Double(lo + (Int64(u) % range))
        }

        private static func joinKey(_ segments: [String]) -> String {
            segments.filter { !$0.isEmpty }.joined(separator: "/")
        }

        private func onlyMigrationEntry(_ predicate: (GraphValue) -> Bool) -> GraphValue? {
            var matched: GraphValue? = nil
            for entry in registry.migrationEntries.arrayValue ?? [] where predicate(entry) {
                if matched != nil { return nil }
                matched = entry
            }
            return matched
        }

        private func opChain(_ op: String) -> [String] {
            var chain = [op]
            while true {
                let name = chain.last!
                guard let entry = onlyMigrationEntry({ entry in
                    let kind = entry.field("kind")?.stringValue
                    return (kind == "renameEffect" || kind == "mergeEffect") && entry.field("to")?.stringValue == name
                }), let from = entry.field("from")?.stringValue, !chain.contains(from) else {
                    return chain
                }
                chain.append(from)
            }
        }

        private func drawKeyEffectName(_ op: String) -> String {
            opChain(op).last ?? op
        }

        private func drawKeyParamName(_ op: String, _ param: String) -> String {
            let ops = Set(opChain(op))
            var name = param
            var seen: Set<String> = [name]
            while true {
                guard let entry = onlyMigrationEntry({ entry in
                    entry.field("kind")?.stringValue == "renameParam" &&
                    entry.field("op")?.stringValue.map(ops.contains) == true &&
                    entry.field("to")?.stringValue == name
                }), let from = entry.field("from")?.stringValue, !seen.contains(from) else {
                    return name
                }
                name = from
                seen.insert(name)
            }
        }

        private mutating func compileCall(_ original: ParserValue, current: Int?,
                                          chain: inout [ParserValue]) throws -> ParserValue? {
            let call = resolveCall(original)
            guard let name = call.field("name")?.string,
                  let positional = call.field("args")?.elements else {
                throw CompilerIncomplete(stage: "validator", detail: "malformed call")
            }
            let namespace = call.field("namespace")
            var candidateNames: [String] = []
            if let resolved = namespace?.field("resolved")?.string { candidateNames.append("\(resolved).\(name)") }
            let effectiveSearch = namespace?.field("searchOrder")?.elements?.compactMap(\.string) ?? searchOrder
            candidateNames += effectiveSearch.map { "\($0).\(name)" }
            guard let opName = candidateNames.first(where: { registry.validatorOp($0) != nil }) else {
                report("S001", original, "Unknown effect: '\(name)'")
                return nil
            }
            guard let op = registry.validatorOp(opName), let specs = op.field("args")?.elements else {
                throw CompilerIncomplete(stage: "validator", detail: "malformed validator op \(opName)")
            }
            let starter = registry.isStarter(opName)
            guard starter || current != nil else {
                report("S005", original)
                return nil
            }
            let heldByLet = original.hiddenField("_heldByLet")?.bool == true
                || call.hiddenField("_heldByLet")?.bool == true
                || locKey(original).map(letCallPositions.contains) == true
            let callLetKey = call.hiddenField("_letKey")?.string
            let callLetScope = call.hiddenField("_letScope")?.string ?? ""
            let letKey: String? = callLetKey.map { Self.joinKey([callLetScope, $0]) }
            let keyOp = drawKeyEffectName(opName)
            let occurrenceName: String
            if keyOp != opName, let dot = keyOp.lastIndex(of: ".") {
                occurrenceName = String(keyOp[keyOp.index(after: dot)...])
            } else {
                occurrenceName = name
            }
            let occurrence: String
            let keyName: String
            if !heldByLet {
                let names = elementNames(original, name: occurrenceName)
                occurrence = names.0
                keyName = names.1
            } else {
                occurrence = call.hiddenField("_letOccurrence")?.string ?? occurrenceName
                if let letKey {
                    keyName = letKeyName(call: call, letKey: letKey, at: original)
                } else {
                    keyName = occurrence
                }
            }
            var elementSeed: UInt32? = nil
            if let ownSeed = call.field("kwargs")?.field("_seed") {
                if Self.containsRandom(ownSeed) {
                    report("S013", original, "A random call cannot set _seed: it must be a literal")
                } else if ownSeed.type == "Number",
                          let seedValue = ownSeed.field("value")?.number,
                          seedValue.isFinite,
                          seedValue.rounded() == seedValue,
                          seedValue >= 0,
                          seedValue <= Double(UInt32.max) {
                    elementSeed = UInt32(seedValue)
                } else {
                    let diagNode = ownSeed.field("loc") != nil ? ownSeed : original
                    report("S012", diagNode, "_seed must be a whole number from 0 to 4294967295")
                }
            }
            let callSeed = elementSeed ?? scopeSeed
            let restartsKeys = elementSeed != nil
            let parentAbsolute = valueAbsolute.last ?? nil
            let absoluteKey = !restartsKeys && (letKey != nil || parentAbsolute == "seed" ||
                (heldByLet && parentAbsolute == "let"))
            let absoluteKind: String? = (restartsKeys || parentAbsolute == "seed") ? "seed" : (absoluteKey ? "let" : nil)
            let elementKey: String
            if restartsKeys {
                elementKey = keyOp
            } else if let letKey {
                elementKey = Self.joinKey([letKey, "\(keyOp)@\(keyName)"])
            } else if let parentKey = valueKeys.last {
                elementKey = "\(parentKey)/e:\(keyOp)"
            } else {
                elementKey = "\(keyOp)@\(keyName)"
            }
            let elementKeyHere: String
            if let callLetKey {
                elementKeyHere = Self.joinKey([callLetKey, "\(keyOp)@\(keyName)"])
            } else {
                elementKeyHere = elementKey
            }
            let ownSeedScope = restartsKeys || inOwnSeed
            let inherits = hasSeedDirective || ownSeedScope
            var authoredSeeds: [String] = []
            var inheritable: [(String, ParserValue)] = []
            let starterHasInput = starter && current != nil
            if starterHasInput && isLegacy1x { report("S005", original) }
            let from = (starterHasInput && isLegacy1x) ? nil : current
            var authoredInputs: [String] = []
            let keyword = call.field("kwargs")
            let originalKeyword = original.field("kwargs")
            var keywordFields = keyword?.fields ?? []
            // Resolve deprecated parameter aliases as upstream resolveParamAliases
            // does: the canonical name keeps its own value, and every alias warns.
            let aliases = registry.paramAliases.mapEntries?.first {
                $0.key.stringValue == opName
            }?.value.objectFields ?? []
            for alias in aliases {
                guard let oldIndex = keywordFields.firstIndex(where: { $0.name == alias.name }),
                      let newName = alias.value.stringValue else { continue }
                let oldValue = keywordFields[oldIndex].value
                if !keywordFields.contains(where: { $0.name == newName }) {
                    keywordFields.append(ParserField(name: newName, value: oldValue))
                }
                keywordFields.removeAll { $0.name == alias.name }
                report("S007", original, "param '\(alias.name)' is deprecated, use '\(newName)' instead. Aliases will be removed on 2028-06-01.")
            }
            var args: [(String, ParserValue)] = []
            var argSources: [(String, ParserValue)] = []
            var seen: Set<String> = []
            var cursor = 0
            var color: [String: ParserValue] = [:]
            for (index, spec) in specs.enumerated() {
                guard let key = spec.field("name")?.string,
                      let type = spec.field("type")?.string else {
                    throw CompilerIncomplete(stage: "validator", detail: "invalid argument spec for \(opName)")
                }
                let keywordNode = keywordFields.first(where: { $0.name == key })?.value
                if keyword == nil { cursor = index }
                if key == "r", type != "color", index + 2 < specs.count,
                   specs[index + 1].field("name")?.string == "g", specs[index + 2].field("name")?.string == "b",
                   cursor < positional.count,
                   let candidate = try Optional(substitute(positional[cursor])), candidate.type == "Color",
                   let channels = candidate.field("value")?.elements, channels.count >= 3 {
                    color = ["r": channels[0], "g": channels[1], "b": channels[2]]
                    cursor += 1
                }
                if keywordNode == nil, let value = color[key] {
                    args.append((key, value))
                    continue
                }
                var sourceNode = keywordNode
                if sourceNode == nil, cursor < positional.count {
                    sourceNode = positional[cursor]
                    cursor += 1
                }
                if starterHasInput && !isLegacy1x && sourceNode != nil &&
                   ["surface", "volume", "geometry"].contains(type) {
                    authoredInputs.append(key)
                }
                let node = try sourceNode.map { try substitute($0) }
                if keywordNode != nil { seen.insert(key) }
                let isSeedParam = key == "seed" || spec.field("inheritsSeed")?.bool == true
                if isSeedParam && inherits {
                    if node != nil {
                        authoredSeeds.append(key)
                    } else {
                        inheritable.append((key, spec))
                    }
                }
                let value = try resolveArgument(node, key: key, type: type, spec: spec,
                                                callName: name, opName: opName,
                                                elementKey: elementKey,
                                                elementKeyHere: elementKeyHere,
                                                absoluteKind: absoluteKind,
                                                callSeed: callSeed,
                                                ownSeedScope: ownSeedScope,
                                                argSources: &argSources, chain: &chain)
                args.append((key, value))
            }
            if keywordFields.contains(where: { $0.name == "_seed" }) {
                if let elementSeed {
                    args.append(("_seed", .number(Double(elementSeed))))
                }
                seen.insert("_seed")
            }
            var inheritedSeeds: [(String, ParserValue)] = []
            for (paramName, spec) in inheritable {
                guard let minVal = spec.field("min")?.number, minVal.isFinite,
                      let maxVal = spec.field("max")?.number, maxVal.isFinite else { continue }
                let ceilMin = minVal.rounded(.up)
                let floorMax = maxVal.rounded(.down)
                guard ceilMin >= -2147483648, ceilMin <= 2147483647,
                      floorMax >= -2147483648, floorMax <= 2147483647 else { continue }
                let drawKey = (restartsKeys || absoluteKey)
                    ? Self.joinKey([elementKey, drawKeyParamName(opName, paramName), "inherit"])
                    : Self.joinKey(keyScope + [elementKey, drawKeyParamName(opName, paramName), "inherit"])
                draws = true
                let derived = Self.randIntFrom(Self.drawU32(seed: callSeed, key: drawKey), min: ceilMin, max: floorMax)
                if let idx = args.firstIndex(where: { $0.0 == paramName }) {
                    args[idx] = (paramName, .number(derived))
                } else {
                    args.append((paramName, .number(derived)))
                }
                inheritedSeeds.append((paramName, .bool(true)))
            }
            if let skip = keywordFields.first(where: { $0.name == "_skip" })?.value {
                args.append(("_skip", .bool(skip.type == "Boolean" && skip.field("value")?.bool == true)))
                seen.insert("_skip")
            }
            var idDuplicate = false
            if let idNode = keywordFields.first(where: { $0.name == "_id" })?.value {
                seen.insert("_id")
                if idNode.type == "String", idNode.field("_varRef") == nil,
                   let rawId = idNode.field("value")?.string,
                   rawId.range(of: #"^[A-Za-z][A-Za-z0-9_]*$"#, options: .regularExpression) != nil {
                    args.append(("_id", .string(rawId)))
                    if !isLegacy1x, let origin = idNode.hiddenField("_letIdOrigin")?.number,
                       !usedLetIds.insert(origin).inserted {
                        report("S011", idNode, "_id: \"\(rawId)\" is in a 'let' value used more than once, so its uses would share one id")
                    } else if let index = elementIdIndex[rawId] {
                        idDuplicate = true
                        if isLegacy1x { reportDuplicateId(idNode) }
                        else { duplicateIds[index].append(idNode) }
                    } else {
                        elementIdIndex[rawId] = duplicateIds.count
                        duplicateIds.append([])
                    }
                } else {
                    report("S001", idNode, "_id: takes a string literal of letters, digits and '_' that starts with a letter")
                }
            }
            for field in keywordFields where !seen.contains(field.name) {
                report("S001", field.value, "Unknown argument '\(field.name)' for \(name)()")
            }
            let consumed = keyword == nil ? specs.count : cursor
            if consumed < positional.count {
                report("S009", positional[consumed], "Too many positional arguments for \(name)(): '\(name)' takes \(specs.count)")
            }
            let namespaceSnapshot = try snapshot(namespace)
            var step = makeStep(op: opName, args: .object(args), from: from,
                                builtin: false, comments: original.field("leadingComments"),
                                namespace: namespaceSnapshot, names: heldByLet ? nil : (occurrence, keyName))
            if originalKeyword != nil, let origFields = originalKeyword?.fields, !origFields.isEmpty {
                step = step.adding("rawKwargs", .object(origFields.map { ($0.name, $0.value) }))
            }
            if !argSources.isEmpty { step = step.adding("argSources", .object(argSources)) }
            if !authoredSeeds.isEmpty { step = step.adding("authoredSeeds", .array(authoredSeeds.map { .string($0) })) }
            if !inheritedSeeds.isEmpty { step = step.adding("inheritedSeeds", .object(inheritedSeeds)) }
            if starterHasInput && !isLegacy1x {
                step = step.adding("inlineStarter", .bool(true))
                if !authoredInputs.isEmpty {
                    step = step.adding("authoredInputs", .array(authoredInputs.map { .string($0) }))
                }
            }
            if idDuplicate {
                step = step.adding("idDuplicate", .bool(true))
            }
            return step
        }

        private mutating func resolveArgument(_ node: ParserValue?, key: String, type: String,
                                              spec: ParserValue, callName: String, opName: String,
                                              elementKey: String, elementKeyHere: String,
                                              absoluteKind: String?,
                                              callSeed: UInt32,
                                              ownSeedScope: Bool,
                                              argSources: inout [(String, ParserValue)],
                                              chain: inout [ParserValue]) throws -> ParserValue {
            let fallback = spec.field("default") ?? .undefined
            guard let node else {
                if type == "member", let path = fallback.string {
                    let parts = path.split(separator: ".").map(String.init)
                    if let resolved = resolveEnum(parts) {
                        if let number = resolved.number { return .number(number) }
                        if let boolean = resolved.bool { return .number(boolean ? 1 : 0) }
                    }
                }
                if type == "surface", let name = fallback.string {
                    let kind = name == "none" ? "output" : "pipeline"
                    return .object([("kind", .string(kind)), ("name", .string(name))])
                }
                if type == "volume" || type == "geometry", let name = fallback.string {
                    return .object([("kind", .string(type == "volume" ? "vol" : "geo")),
                                    ("name", .string(name))])
                }
                return fallback
            }
            if node.type == "ArrayLiteral" {
                guard let elements = node.field("elements")?.elements else {
                    throw CompilerIncomplete(stage: "validator", detail: "malformed array argument")
                }
                var values: [ParserValue] = []
                for element in elements {
                    if element.type == "Number", let raw = element.field("value") {
                        if raw.isNull {
                            values.append(.null)
                            continue
                        }
                        if let number = raw.number {
                            values.append(.number(number))
                            continue
                        }
                    }
                    report("S002", element, "Array element must be a number for '\(key)' in \(callName)()")
                    values.append(.number(0))
                }
                argSources.append((key, .string("array")))
                return .array(values)
            }
            if node.type == "String", ["boolean", "color", "vec3", "vec4", "surface"].contains(type) {
                report("S001", node, "String literal not allowed for \(type) parameter '\(key)'")
                return fallback
            }
            if type == "boolean" {
                if node.type == "Boolean", let value = node.field("value")?.bool { return .bool(value) }
                if node.type == "Number", let raw = node.field("value") {
                    if raw.isNull { return .bool(true) }
                    if let value = raw.number { return .bool(value != 0) }
                }
                if node.type == "Func" {
                    guard validFunction(node, parameter: key) else { return .bool(Self.truthy(fallback)) }
                    // _ast keeps the source text for the unparser.
                    return .object([("fn", .taggedFunction("(state) => !!fn(state)")), ("_ast", node)])
                }
                if node.type == "Ident", let name = node.field("name")?.string,
                   Self.stateValues.contains(name), spec.field("choices")?.field(name) == nil {
                    return .object([("fn", .taggedFunction("(state) => !!state[key]"))])
                }
                if node.type == "Ident", let name = node.field("name")?.string, !Self.stateValues.contains(name) {
                    report("S003", node)
                    return fallback
                }
                throw CompilerIncomplete(stage: "validator", detail: "boolean expression for \(opName).\(key)")
            }
            if type == "surface" {
                let surfaceNode = node.type == "Read" ? node.field("surface") : node
                if let surface = toSurface(surfaceNode) { return surface }
                if node.type == "Ident", let name = fallback.string {
                    return .object([("kind", .string(name == "none" ? "output" : "pipeline")),
                                    ("name", .string(name))])
                }
                if node.type == "Chain", let calls = node.field("chain")?.elements {
                    let inLet = writtenInLet(node)
                    valueKeys.append(Self.joinKey([inLet ? elementKey : elementKeyHere, drawKeyParamName(opName, key)]))
                    valueAbsolute.append(absoluteKind == "seed" ? "seed" : (inLet ? absoluteKind : nil))
                    seedScopes.append(callSeed)
                    seedScopeOwn.append(ownSeedScope)
                    defer {
                        valueKeys.removeLast()
                        valueAbsolute.removeLast()
                        seedScopes.removeLast()
                        seedScopeOwn.removeLast()
                    }
                    var inlineCurrent: Int? = nil
                    try appendChainNodes(calls, current: &inlineCurrent, chain: &chain)
                    guard let index = inlineCurrent else { return fallback }
                    return .object([("kind", .string("temp")), ("index", .number(Double(index)))])
                }
                if node.type == "Call" {
                    let inLet = writtenInLet(node)
                    valueKeys.append(Self.joinKey([inLet ? elementKey : elementKeyHere, drawKeyParamName(opName, key)]))
                    valueAbsolute.append(absoluteKind == "seed" ? "seed" : (inLet ? absoluteKind : nil))
                    seedScopes.append(callSeed)
                    seedScopeOwn.append(ownSeedScope)
                    defer {
                        valueKeys.removeLast()
                        valueAbsolute.removeLast()
                        seedScopes.removeLast()
                        seedScopeOwn.removeLast()
                    }
                    guard let inline = try compileCall(node, current: nil, chain: &chain) else { return fallback }
                    chain.append(inline)
                    guard let index = inline.field("temp")?.number else {
                        throw CompilerIncomplete(stage: "validator", detail: "inline surface has no temporary")
                    }
                    return .object([("kind", .string("temp")), ("index", .number(index))])
                }
                throw CompilerIncomplete(stage: "validator", detail: "surface expression for \(opName).\(key)")
            }
            if type == "volume" || type == "geometry" {
                guard let name = node.field("name")?.string else {
                    throw CompilerIncomplete(stage: "validator", detail: "volume/geometry expression for \(opName).\(key)")
                }
                return .object([("kind", .string(type == "volume" ? "vol" : "geo")),
                                ("name", .string(name))])
            }
            // vec2(x, y) on a vec2 parameter, and vec4(x, y, z, w) on a vec4
            // parameter. The loader registers vec4 parameters as `color`; their
            // default keeps its four components. Any other form, including a
            // wrong component count, takes the branches below.
            if node.type == "Call", let callee = node.field("name")?.string,
               let components = node.field("args")?.elements,
               components.count == (callee == "vec2" ? 2 : 4),
               (type == "vec2" && callee == "vec2") ||
                (type == "color" && callee == "vec4" && fallback.elements?.count == 4) {
                return .array(components.map { component in
                    if component.type == "Number", let raw = component.field("value") {
                        if raw.isNull { return .null }
                        if let value = raw.number { return .number(value) }
                    }
                    report("S002", component, "Argument out of range for '\(key)' in \(callName)()")
                    return .number(0)
                })
            }
            if type == "color" || type == "vec3" || type == "vec4" {
                if node.type == "Ident", let name = node.field("name")?.string, !Self.stateValues.contains(name) {
                    report("S003", node)
                    return fallback
                }
                if node.type == "Color", let value = node.field("value") {
                    if type == "vec3", let components = value.elements {
                        return .array(Array(components.prefix(3)))
                    }
                    return value
                }
                if (type == "vec3" || type == "vec4"), node.type == "Call",
                   node.field("name")?.string == type,
                   let components = node.field("args")?.elements,
                   components.count == (type == "vec3" ? 3 : 4) {
                    var values: [ParserValue] = []
                    var hasNonFinite = false
                    for rawComponent in components {
                        let component = type == "vec3" ? try substitute(rawComponent) : rawComponent
                        if component.type == "Number", let raw = component.field("value") {
                            if raw.isNull { values.append(.null); continue }
                            if let value = raw.number {
                                if value.isFinite {
                                    values.append(.number(value))
                                } else {
                                    report("S002", component, "Argument out of range for '\(key)' in \(callName)() (got \(jsNumber(value)), requires a finite number)")
                                    hasNonFinite = true
                                }
                                continue
                            }
                        }
                        if type == "vec3", let componentType = component.type,
                           Self.automationFields[componentType] != nil {
                            values.append(compileAutomationDescriptor(component, depth: 0))
                            continue
                        }
                        if type == "vec3" {
                            report("S002", component, "Argument out of range for '\(key)' in \(callName)()")
                            values.append(.number(0))
                            continue
                        }
                        throw CompilerIncomplete(stage: "validator", detail: "nonnumeric \(type) component")
                    }
                    if hasNonFinite {
                        return fallback.elements != nil
                            ? fallback
                            : (type == "vec3"
                                ? .array([.number(0), .number(0), .number(0)])
                                : .array([.number(0), .number(0), .number(0), .number(1)]))
                    }
                    return .array(values)
                }
                if type == "color", node.type == "Number",
                   let raw = node.field("value"), raw.isNull || raw.number != nil {
                    report("S002", node, "Argument out of range for '\(key)' in \(callName)()")
                    return fallback
                }
                throw CompilerIncomplete(stage: "validator", detail: "color/vector expression for \(opName).\(key)")
            }
            if type == "string" {
                if node.type == "String", let value = node.field("value") { return value }
                let choices = spec.field("choices").flatMap { $0.isUndefined || $0.isNull ? nil : $0 }
                if node.type == "Ident", let name = node.field("name")?.string, let choices {
                    if let choice = choices.field(name) { return choice }
                    report("S001", node, "Invalid choice '\(name)' for string parameter '\(key)'")
                    return fallback
                }
                report("S001", node, "String parameter '\(key)' requires a quoted string literal, got \(node.type ?? "undefined")")
                return fallback
            }
            if node.type == "Oscillator" || node.type == "Midi" || node.type == "Audio" {
                return compileAutomationDescriptor(node, depth: 0)
            }
            if let function = functionSource(node) {
                guard validFunction(node, parameter: key) else { return fallback }
                // _ast keeps the source text for the unparser.
                return .object([
                    ("fn", .taggedFunction(type == "int" ? "(state) => evaluate(state, callSeed)" : function)),
                    ("min", spec.field("min") ?? .undefined),
                    ("max", spec.field("max") ?? .undefined),
                    ("_ast", node)
                ])
            }
            if node.type == "Ident", let name = node.field("name")?.string,
               Self.stateValues.contains(name), spec.field("choices")?.field(name) == nil {
                return .object([
                    ("fn", .taggedFunction(type == "int" && name == "seed"
                        ? "(state) => state.seed ?? callSeed" : "(state) => state[key]")),
                    ("min", spec.field("min") ?? .undefined),
                    ("max", spec.field("max") ?? .undefined),
                    ("_ast", node)
                ])
            }
            if node.type == "Number", node.field("value")?.isNull == true {
                if type == "int" {
                    report("S016", node, "Integer parameter '\(key)' in \(callName)() must be a finite number with |round(value)| < 16777216")
                    return fallback
                }
                var clamped: Double? = nil
                if let minimum = spec.field("min")?.number, 0 < minimum { clamped = minimum }
                else if let maximum = spec.field("max")?.number, 0 > maximum { clamped = maximum }
                if let clamped {
                    report("S002", node, "Argument out of range for '\(key)' in \(callName)() (got null, clamped to \(jsNumber(clamped)))")
                    return .number(clamped)
                }
                return .null
            }
            var value: Double
            if node.type == "Number", let numeric = node.field("value")?.number {
                value = numeric
            } else if node.type == "Boolean", let boolean = node.field("value")?.bool {
                value = boolean ? 1 : 0
            } else if node.type == "Member", let path = node.field("path")?.elements?.compactMap(\.string),
                      let resolved = resolveEnum(path), let numeric = resolved.number {
                value = numeric
            } else if node.type == "Ident", let name = node.field("name")?.string,
                      let enumPath = spec.field("enum")?.string,
                      let resolved = resolveEnum(enumPath.split(separator: ".").map(String.init) + [name]),
                      let numeric = resolved.number {
                value = numeric
            } else if node.type == "Ident", let name = node.field("name")?.string,
                      let choices = spec.field("choices"), let numeric = choices.field(name)?.number {
                value = numeric
            } else if node.type == "String" {
                let kind = type == "member" ? "member/enum parameter '\(key)'"
                    : "numeric parameter '\(key)' - strings are only valid for type: \"string\" parameters"
                report("S001", node, "String literal not allowed for \(kind)")
                return fallback
            } else if node.type == "Member", type == "member" {
                let path = node.field("path")?.elements?.compactMap(\.string) ?? []
                let prefix = spec.field("enumPath")?.string ?? spec.field("enum")?.string
                if let prefix, !path.starts(with: prefix.split(separator: ".").map(String.init)) {
                    report("S001", node, "Invalid enum value for '\(key)': expected path starting with '\(prefix)'")
                } else {
                    report("S001", node, "Invalid enum value '\(path.joined(separator: "."))' for '\(key)' in \(callName)()")
                }
                return fallback
            } else if node.type == "Member" {
                let path = node.field("path")?.elements?.compactMap(\.string).joined(separator: ".") ?? ""
                report("S001", node, "Cannot resolve enum value for '\(key)': '\(path.isEmpty ? "unknown" : path)'")
                return fallback
            } else if node.type == "Ident", let name = node.field("name")?.string,
                      !Self.stateValues.contains(name) {
                report("S003", node)
                return fallback
            } else {
                throw CompilerIncomplete(stage: "validator", detail: "numeric expression for \(opName).\(key)")
            }
            if type == "int" {
                let coerced = DiscreteInt.coerce(value,
                                                 min: spec.field("min")?.number,
                                                 max: spec.field("max")?.number)
                if !coerced.ok {
                    report("S016", node, "Integer parameter '\(key)' in \(callName)() must be a finite number with |round(value)| < 16777216 (got \(jsNumber(value)))")
                    return fallback
                }
                if coerced.outOfRange {
                    report("S002", node, "Argument out of range for '\(key)' in \(callName)() (got \(jsNumber(coerced.rounded)), clamped to \(jsNumber(coerced.value)))")
                }
                return .number(coerced.value)
            }
            let originalValue = value
            if let minimum = spec.field("min")?.number, value < minimum { value = minimum }
            else if let maximum = spec.field("max")?.number, value > maximum { value = maximum }
            if value != originalValue {
                report("S002", node, "Argument out of range for '\(key)' in \(callName)() (got \(jsNumber(originalValue)), clamped to \(jsNumber(value)))")
            }
            return .number(value)
        }

        private static let defaultDiagnostics: [String: (severity: String, message: String)] = [
            "S001": ("error", "Unknown identifier"),
            "S002": ("warning", "Argument out of range"),
            "S003": ("error", "Variable used before assignment"),
            "S004": ("error", "Cannot assign null or undefined"),
            "S005": ("error", "Illegal chain structure"),
            "S007": ("warning", "Deprecated parameter"),
            "S009": ("error", "Too many positional arguments"),
            "S010": ("warning", "Duplicate element id"),
            "S011": ("error", "Element id in a let value used more than once"),
            "S012": ("error", "Invalid random call"),
            "S013": ("error", "Random call not allowed here"),
            "S014": ("warning", "Key name taken by an _id"),
            "S016": ("error", "Invalid integer parameter")
        ]

        /// Records a diagnostic as upstream pushDiag does: the message gains the
        /// node's identifier unless it already names it or quotes anything.
        private mutating func report(_ code: String, _ node: ParserValue?, _ message: String? = nil) {
            if let node, let key = readKey(node), readsBeforeLet.contains(key) { return }
            let defaults = Self.defaultDiagnostics[code]!
            var text = message ?? defaults.message
            let identifier = node.flatMap(identifierName)
            if let identifier, !text.contains(identifier), !text.contains("'") { text += ": '\(identifier)'" }
            var fields: [(String, ParserValue)] = [
                ("code", .string(code)), ("message", .string(text)),
                ("severity", .string(defaults.severity)), ("nodeId", node?.field("id") ?? .undefined)
            ]
            if let location = node?.field("loc"), let line = location.field("line")?.number,
               let column = (location.field("column") ?? location.field("col"))?.number {
                fields.append(("location", .object([("line", .number(line)), ("column", .number(column))])))
            }
            if let identifier { fields.append(("identifier", .string(identifier))) }
            diagnostics.append(.object(fields))
        }

        private func identifierName(_ node: ParserValue) -> String? {
            switch node.type {
            case "Ident", "Call": return node.field("name")?.string
            case "Member" where node.field("path")?.elements != nil:
                return node.field("path")!.elements!.map { $0.string ?? "" }.joined(separator: ".")
            case "Func" where !(node.field("src")?.string ?? "").isEmpty:
                let source = Array(node.field("src")!.string!.utf16)
                return "{\(String(decoding: source.prefix(30), as: UTF16.self))\(source.count > 30 ? "..." : "")}"
            default: break
            }
            for name in ["name", "value"] {
                guard let value = node.field(name) else { continue }
                if let text = value.string, !text.isEmpty { return text }
                if let number = value.number, number != 0, !number.isNaN { return jsNumber(number) }
                if value.bool == true { return "true" }
            }
            return "[\(node.type ?? "unknown")]"
        }

        private func jsNumber(_ value: Double) -> String {
            if value.isNaN { return "NaN" }
            if value == .infinity { return "Infinity" }
            if value == -.infinity { return "-Infinity" }
            if value == 0 { return "0" }
            if value.rounded() == value, abs(value) < 1e15 { return String(Int(value)) }
            let raw = String(value)
            if abs(value) < 1e21 {
                if let expIdx = raw.firstIndex(of: "e") {
                    let mantissa = raw[..<expIdx]
                    if let exp = Int(raw[raw.index(after: expIdx)...]), exp >= 0 {
                        let negative = mantissa.hasPrefix("-")
                        let unsigned = negative ? mantissa.dropFirst() : mantissa
                        let digits = unsigned.filter { $0 != "." }
                        let dotOffset = unsigned.firstIndex(of: ".").map {
                            unsigned.distance(from: unsigned.startIndex, to: $0)
                        } ?? digits.count
                        let zeros = exp + 1 - digits.count
                        if dotOffset == 1, zeros >= 0 {
                            return (negative ? "-" : "") + digits + String(repeating: "0", count: zeros)
                        }
                    }
                } else if raw.hasSuffix(".0") {
                    return String(raw.dropLast(2))
                }
            }
            return raw
        }

        private func isPresent(_ value: ParserValue?) -> Bool {
            value.map { !$0.isUndefined } ?? false
        }

        private func decodeJsonStringLiteralContent(_ raw: String) -> String {
            if let data = "\"\(raw)\"".data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed),
               let decoded = parsed as? String {
                return decoded
            }
            // A raw double quote means the source used single quotes. Decode the
            // small escape set the lexer accepts there, preserving unknown escapes.
            let escapes: [Character: Character] = [
                "'": "'", "\"": "\"", "\\": "\\",
                "n": "\n", "r": "\r", "t": "\t",
                "b": "\u{08}", "f": "\u{0C}", "v": "\u{0B}", "0": "\u{00}"
            ]
            var result = ""
            let chars = Array(raw)
            var index = 0
            while index < chars.count {
                if chars[index] == "\\", index + 1 < chars.count {
                    index += 1
                    let next = chars[index]
                    if let mapped = escapes[next] {
                        result.append(mapped)
                    } else {
                        result.append("\\")
                        result.append(next)
                    }
                } else {
                    result.append(chars[index])
                }
                index += 1
            }
            return result
        }

        private mutating func resolveAutomationEnum(
            _ node: ParserValue?, enumName: String, fallback: Double?,
            validValues: Set<Int>, descriptorName: String, fieldName: String
        ) -> ParserValue {
            var resolved: ParserValue? = nil
            if let node, !node.isUndefined {
                if node.type == "Number" {
                    resolved = node.field("value")
                } else if node.type == "Member",
                          let path = node.field("path")?.elements?.compactMap(\.string) {
                    resolved = resolveEnum(path)
                } else if node.type == "Ident", let name = node.field("name")?.string {
                    resolved = resolveEnum([enumName, name])
                }
            }
            if resolved?.type == "Number" { resolved = resolved?.field("value") }
            if let number = resolved?.number, let intValue = Int(exactly: number),
               validValues.contains(intValue) {
                return .number(Double(intValue))
            }
            if node?.type == "String" {
                report("S001", node, "String literal not allowed for \(descriptorName)() \(fieldName)")
            } else {
                let message: String
                if descriptorName == "audio" && fieldName == "band" {
                    let got: String
                    if let number = resolved?.number { got = jsNumber(number) }
                    else if let bool = resolved?.bool { got = bool ? "true" : "false" }
                    else if let str = resolved?.string { got = str }
                    else { got = "undefined" }
                    message = "audio() band must resolve to an integer from 0 to 4 (got \(got))"
                } else {
                    message = "\(descriptorName)() \(fieldName) must resolve to a supported enum value"
                }
                report("S002", node, message)
            }
            return fallback.map(ParserValue.number) ?? .undefined
        }

        private mutating func resolveAutomationString(
            _ node: ParserValue?, descriptorName: String, fieldName: String
        ) -> ParserValue {
            guard let node, !node.isUndefined else { return .undefined }
            let allowlistKey = "\(descriptorName).\(fieldName)"
            if !Self.allowedAutomationStringParams.contains(allowlistKey) {
                report("S001", node, "String parameter '\(allowlistKey)' is not allowlisted")
                return .undefined
            }
            if node.type != "String" {
                report("S001", node, "\(descriptorName)() \(fieldName) requires a quoted string")
                return .undefined
            }
            let raw = node.field("value")?.string ?? ""
            if raw.isEmpty {
                report("S001", node, "\(descriptorName)() \(fieldName) must not be empty")
                return .undefined
            }
            return .string(decodeJsonStringLiteralContent(raw))
        }

        private mutating func resolveAutomationNumber(
            _ node: ParserValue?, descriptorName: String, fieldName: String,
            fallback: Double?, allowBoolean: Bool = false, allowAutomation: Bool = false,
            allowMember: Bool = true, clamp01: Bool = false, integer: Bool = false,
            min: Double? = nil, max: Double? = nil, depth: Int,
            onInvalid: (() -> Void)? = nil
        ) -> ParserValue {
            let fallbackValue = fallback.map(ParserValue.number) ?? .undefined
            guard let node, !node.isUndefined else { return fallbackValue }
            func reject(_ code: String, _ message: String) -> ParserValue {
                onInvalid?()
                report(code, node, message)
                return fallbackValue
            }
            var value: Double? = nil
            if node.type == "Number" {
                value = node.field("value")?.number
            } else if allowBoolean && node.type == "Boolean" {
                value = (node.field("value")?.bool == true) ? 1 : 0
            } else if node.type == "Member" && allowMember {
                if let path = node.field("path")?.elements?.compactMap(\.string) {
                    var resolved = resolveEnum(path)
                    if resolved?.type == "Number" { resolved = resolved?.field("value") }
                    value = resolved?.number
                }
            } else if allowAutomation, let type = node.type, Self.automationFields[type] != nil {
                let compiled = compileAutomationDescriptor(node, depth: depth + 1)
                if compiled.field("_invalid")?.bool == true { onInvalid?() }
                return compiled
            } else if node.type == "String" {
                return reject("S001", "String literal not allowed for \(descriptorName)() \(fieldName)")
            } else if node.type == "Ident" {
                let name = node.field("name")?.string ?? ""
                return reject("S003", "Undefined automation source '\(name)' for \(descriptorName)() \(fieldName)")
            } else {
                let suffix = allowAutomation ? " or automation source" : ""
                return reject("S002", "\(descriptorName)() \(fieldName) must be a number\(suffix)")
            }
            guard let numeric = value, numeric.isFinite else {
                return reject("S002", "\(descriptorName)() \(fieldName) must resolve to a finite number")
            }
            if integer && numeric.rounded() != numeric {
                return reject("S002", "\(descriptorName)() \(fieldName) must be an integer")
            }
            if let min, numeric < min {
                return reject("S002", "\(descriptorName)() \(fieldName) must be at least \(jsNumber(min)) (got \(jsNumber(numeric)))")
            }
            if let max, numeric > max {
                return reject("S002", "\(descriptorName)() \(fieldName) must be at most \(jsNumber(max)) (got \(jsNumber(numeric)))")
            }
            if clamp01 { return .number(Swift.max(0, Swift.min(1, numeric))) }
            return .number(numeric)
        }

        private mutating func compileAutomationDescriptor(_ node: ParserValue, depth: Int) -> ParserValue {
            if depth > Self.maxAutomationDepth {
                report("S001", node, "Automation nesting exceeds the maximum depth of \(Self.maxAutomationDepth)")
                return .number(0)
            }

            if node.type == "Oscillator" {
                let oscType = resolveAutomationEnum(
                    node.field("oscType"), enumName: "oscKind", fallback: 0,
                    validValues: Set(0...6), descriptorName: "osc", fieldName: "type")
                let minValue = resolveAutomationNumber(
                    node.field("min"), descriptorName: "osc", fieldName: "min", fallback: 0,
                    allowBoolean: true, allowAutomation: true, clamp01: true, depth: depth)
                let maxValue = resolveAutomationNumber(
                    node.field("max"), descriptorName: "osc", fieldName: "max", fallback: 1,
                    allowBoolean: true, allowAutomation: true, clamp01: true, depth: depth)
                let speed = resolveAutomationNumber(
                    node.field("speed"), descriptorName: "osc", fieldName: "speed", fallback: 1,
                    allowBoolean: true, allowAutomation: true, depth: depth)
                let offset = resolveAutomationNumber(
                    node.field("offset"), descriptorName: "osc", fieldName: "offset", fallback: 0,
                    allowBoolean: true, allowAutomation: true, depth: depth)
                let seed = resolveAutomationNumber(
                    node.field("seed"), descriptorName: "osc", fieldName: "seed", fallback: 1,
                    allowBoolean: true, allowAutomation: true, depth: depth)
                var fields: [(String, ParserValue)] = [
                    ("type", .string("Oscillator")), ("oscType", oscType),
                    ("min", minValue), ("max", maxValue), ("speed", speed),
                    ("offset", offset), ("seed", seed), ("_ast", node)
                ]
                if let variable = node.field("_varRef") { fields.append(("_varRef", variable)) }
                return .object(fields)
            }

            if node.type == "Midi" {
                let mode = resolveAutomationEnum(
                    node.field("mode"), enumName: "midiMode", fallback: 4,
                    validValues: Set(0...10), descriptorName: "midi", fieldName: "mode")
                let zoneNode = node.field("zone")
                let hasZone = isPresent(zoneNode)
                let zone = hasZone
                    ? resolveAutomationEnum(zoneNode, enumName: "midiZone", fallback: nil,
                        validValues: [0, 1], descriptorName: "midi", fieldName: "zone")
                    : .undefined
                var validSelection = !hasZone || !zone.isUndefined
                var members: ParserValue = .undefined
                let membersNode = node.field("members")
                let hasMembers = isPresent(membersNode)
                if hasMembers {
                    members = resolveAutomationNumber(
                        membersNode, descriptorName: "midi", fieldName: "members", fallback: nil,
                        allowMember: false, integer: true, min: 1, max: 15, depth: depth,
                        onInvalid: { validSelection = false })
                    if !hasZone { validSelection = false }
                }
                let channelNode = node.field("channel")
                if hasZone && isPresent(channelNode) { validSelection = false }
                var validChannel = true
                let channel = hasZone ? .undefined : resolveAutomationNumber(
                    channelNode, descriptorName: "midi", fieldName: "channel", fallback: 1,
                    allowMember: false, integer: true, min: 1, max: 16, depth: depth,
                    onInvalid: { validChannel = false })
                var validCc = true
                let ccNode = node.field("cc")
                let cc: ParserValue
                if isPresent(ccNode) || mode.number == 5 || mode.number == 6 {
                    cc = resolveAutomationNumber(
                        ccNode, descriptorName: "midi", fieldName: "cc", fallback: 1,
                        allowMember: false, integer: true, min: 0, max: mode.number == 6 ? 31 : 127,
                        depth: depth, onInvalid: { validCc = false })
                } else {
                    cc = .undefined
                }
                var nrpn: ParserValue = .undefined
                let nrpnNode = node.field("nrpn")
                if isPresent(nrpnNode) || mode.number == 7 {
                    if !isPresent(nrpnNode) {
                        report("S002", node, "midi() nrpn mode requires a parameter number")
                        validSelection = false
                    }
                    nrpn = resolveAutomationNumber(
                        nrpnNode, descriptorName: "midi", fieldName: "nrpn", fallback: nil,
                        allowMember: false, integer: true, min: 0, max: 16382, depth: depth,
                        onInvalid: { validSelection = false })
                }
                let minValue = resolveAutomationNumber(
                    node.field("min"), descriptorName: "midi", fieldName: "min", fallback: 0,
                    allowBoolean: true, allowAutomation: true, clamp01: true, depth: depth)
                let maxValue = resolveAutomationNumber(
                    node.field("max"), descriptorName: "midi", fieldName: "max", fallback: 1,
                    allowBoolean: true, allowAutomation: true, clamp01: true, depth: depth)
                let sensitivity = resolveAutomationNumber(
                    node.field("sensitivity"), descriptorName: "midi", fieldName: "sensitivity", fallback: 1,
                    allowBoolean: true, allowAutomation: true, depth: depth)
                let name = resolveAutomationString(node.field("name"), descriptorName: "midi", fieldName: "name")
                let id = resolveAutomationString(node.field("id"), descriptorName: "midi", fieldName: "id")

                var fields: [(String, ParserValue)] = [
                    ("type", .string("Midi")),
                    ("channel", channel),
                    ("mode", mode)
                ]
                if !cc.isUndefined { fields.append(("cc", cc)) }
                if !nrpn.isUndefined { fields.append(("nrpn", nrpn)) }
                if hasZone { fields.append(("zone", zone)) }
                if hasMembers { fields.append(("members", members)) }
                if !validCc || !validChannel || !validSelection { fields.append(("_invalid", .bool(true))) }
                fields.append(("min", minValue))
                fields.append(("max", maxValue))
                fields.append(("sensitivity", sensitivity))
                fields.append(("name", name))
                fields.append(("id", id))
                fields.append(("_ast", node))
                if let variable = node.field("_varRef") { fields.append(("_varRef", variable)) }
                return .object(fields)
            }

            if node.type == "Audio" {
                let band = resolveAutomationEnum(
                    node.field("band"), enumName: "audioBand", fallback: nil,
                    validValues: Set(0...4), descriptorName: "audio", fieldName: "band")
                var validMin = true
                var validMax = true
                let minValue = resolveAutomationNumber(
                    node.field("min"), descriptorName: "audio", fieldName: "min", fallback: 0,
                    allowAutomation: true, allowMember: false, clamp01: true, depth: depth,
                    onInvalid: { validMin = false })
                let maxValue = resolveAutomationNumber(
                    node.field("max"), descriptorName: "audio", fieldName: "max", fallback: 1,
                    allowAutomation: true, allowMember: false, clamp01: true, depth: depth,
                    onInvalid: { validMax = false })
                var channel: ParserValue = .undefined
                var validChannel = true
                if let chNode = node.field("channel"), !chNode.isUndefined {
                    if chNode.type == "Number", let n = chNode.field("value")?.number,
                       n.isFinite, n.rounded() == n, n >= 1, n <= 32 {
                        channel = .number(n)
                    } else {
                        validChannel = false
                        if chNode.type == "String" {
                            report("S001", chNode, "String literal not allowed for audio() channel")
                        } else {
                            let got: String
                            if let val = chNode.field("value"), !val.isUndefined && !val.isNull {
                                if let n = val.number { got = jsNumber(n) }
                                else if let b = val.bool { got = b ? "true" : "false" }
                                else if let s = val.string { got = s }
                                else { got = chNode.field("name")?.string ?? chNode.type ?? "undefined" }
                            } else {
                                got = chNode.field("name")?.string ?? chNode.type ?? "undefined"
                            }
                            report("S002", chNode, "audio() channel must be a positive integer from 1 to 32 (got \(got))")
                        }
                    }
                }
                let nameNode = node.field("name")
                let idNode = node.field("id")
                let name = resolveAutomationString(nameNode, descriptorName: "audio", fieldName: "name")
                let id = resolveAutomationString(idNode, descriptorName: "audio", fieldName: "id")
                let validName = !isPresent(nameNode) || !name.isUndefined
                let validId = !isPresent(idNode) || !id.isUndefined
                let invalid = band.isUndefined || !validMin || !validMax || !validName || !validId || !validChannel

                var fields: [(String, ParserValue)] = [
                    ("type", .string("Audio")),
                    ("band", band),
                    ("min", minValue),
                    ("max", maxValue),
                    ("channel", channel),
                    ("name", name),
                    ("id", id),
                    ("_invalid", .bool(invalid)),
                    ("_ast", node)
                ]
                if let variable = node.field("_varRef") { fields.append(("_varRef", variable)) }
                return .object(fields)
            }

            return .number(0)
        }

        private func resolveEnum(_ path: [String]) -> ParserValue? {
            guard let first = path.first else { return nil }
            var value = symbols[first] ?? registry.mergedEnums.field(first)
            for part in path.dropFirst() { value = value?.field(part) }
            if value?.type == "Number" || value?.type == "Boolean" { return value?.field("value") }
            return value
        }

        /// Mirrors upstream validator.js `clone(node)` (`withNegativeZeros(node, JSON.parse(JSON.stringify(node)))`):
        /// non-finite numbers become `null`, `-0` keeps its sign, `undefined` object fields are
        /// omitted, and `undefined` array elements become `null`.
        private func jsonClone(_ node: ParserValue) -> ParserValue {
            if let number = node.number {
                if !number.isFinite { return .null }
                return node
            }
            if let elements = node.elements {
                return .array(elements.map { element in
                    let cloned = jsonClone(element)
                    return cloned.isUndefined ? .null : cloned
                })
            }
            if let fields = node.fields {
                let cloned = fields.compactMap { field -> (String, ParserValue)? in
                    if field.value.isUndefined { return nil }
                    return (field.name, jsonClone(field.value))
                }
                return copyLetMarks(from: node, to: .object(cloned, position: node.sourcePosition,
                                                            subchainArgumentDiagnostics: node.subchainArgumentDiagnostics))
            }
            return node
        }

        private mutating func substitute(_ node: ParserValue, resolving: [String] = []) throws -> ParserValue {
            if node.type == "Ident", let name = node.field("name")?.string {
                if let cycleStart = resolving.firstIndex(of: name) {
                    let cycle = Array(resolving[cycleStart...]) + [name]
                    let cycleKey = cycle.joined(separator: " -> ")
                    if !reportedAutomationCycles.contains(cycleKey) {
                        reportedAutomationCycles.insert(cycleKey)
                        report("S001", node, "Automation cycle detected: \(cycleKey)")
                    }
                    return .object([
                        ("type", .string("Number")),
                        ("value", .number(0)),
                        ("_automationInvalid", .bool(true))
                    ])
                }
                if let symbol = symbols[name] {
                    let substituted = try substitute(jsonClone(symbol), resolving: resolving + [name])
                    return substituted.adding("_varRef", .string(name))
                }
                return node
            }
            if node.type == "Chain", let elements = node.field("chain")?.elements, let fields = node.fields {
                let mapped = try elements.map { element -> ParserValue in
                    guard element.type == "Call" else { return try substitute(element, resolving: resolving) }
                    return try substituteCall(element, resolving: resolving)
                }
                let updated = fields.map { $0.name == "chain" ? ("chain", ParserValue.array(mapped)) : ($0.name, $0.value) }
                return copyLetMarks(from: node, to: .object(updated, position: node.sourcePosition,
                                                            subchainArgumentDiagnostics: node.subchainArgumentDiagnostics))
            }
            if node.type == "Call" {
                return try substituteCall(node, resolving: resolving)
            }
            if let type = node.type, let fieldNames = Self.automationFields[type], let fields = node.fields {
                let mapped = try fields.map { field -> (String, ParserValue) in
                    if fieldNames.contains(field.name) && !field.value.isUndefined {
                        return (field.name, try substitute(field.value, resolving: resolving))
                    }
                    return (field.name, field.value)
                }
                return .object(mapped, position: node.sourcePosition,
                               subchainArgumentDiagnostics: node.subchainArgumentDiagnostics)
            }
            return node
        }

        private mutating func substituteCall(_ call: ParserValue, resolving: [String]) throws -> ParserValue {
            guard let fields = call.fields else { return call }
            var mappedFields: [(String, ParserValue)] = []
            for field in fields {
                if field.name == "args", let elements = field.value.elements {
                    mappedFields.append(("args", .array(try elements.map { try substitute($0, resolving: resolving) })))
                } else if field.name == "kwargs", let kwFields = field.value.fields {
                    let mappedKw = try kwFields.map { ($0.name, try substitute($0.value, resolving: resolving)) }
                    mappedFields.append(("kwargs", .object(mappedKw, position: field.value.sourcePosition)))
                } else {
                    mappedFields.append((field.name, field.value))
                }
            }
            var built = copyLetMarks(from: call, to: .object(mappedFields, position: call.sourcePosition,
                                                             subchainArgumentDiagnostics: call.subchainArgumentDiagnostics))
            if !resolving.isEmpty || call.hiddenField("_heldByLet")?.bool == true {
                built = built.addingHidden("_heldByLet", .bool(true))
            }
            return resolveCall(built)
        }

        private func toSurface(_ node: ParserValue?) -> ParserValue? {
            guard let node, let type = node.type,
                  let name = node.field("name")?.string else { return nil }
            let kinds: [String: String] = [
                "OutputRef": "output", "SourceRef": "source", "XyzRef": "xyz",
                "VelRef": "vel", "RgbaRef": "rgba", "MeshRef": "mesh"
            ]
            if let kind = kinds[type] {
                return .object([("kind", .string(kind)), ("name", .string(name))])
            }
            if type == "Ident" && name == "none" {
                return .object([("kind", .string("output")), ("name", .string("none"))])
            }
            if type == "Ident" && ["time", "frame", "mouse", "resolution", "seed", "a"].contains(name) {
                return .object([("kind", .string("state")), ("name", .string(name))])
            }
            return nil
        }

        private mutating func validFunction(_ node: ParserValue, parameter: String?) -> Bool {
            guard !isLegacy1x else { return true }
            let source = node.field("src")?.string ?? ""
            var syntax = FunctionSyntax(source)
            if syntax.valid() { return true }
            let sample = source.isEmpty ? "unknown" : String(decoding: source.utf16.prefix(50), as: UTF16.self)
            let reason = parameter.map { "Invalid function for '\($0)'" } ?? "Invalid function expression"
            report("S001", node, "\(reason): '\(sample)'")
            return false
        }

        private func functionSource(_ node: ParserValue) -> String? {
            guard node.type == "Func", let source = node.field("src")?.string else { return nil }
            return "function anonymous(state\n) {\nwith(state){ return \(source); }\n}"
        }

        private func snapshot(_ namespace: ParserValue?) throws -> ParserValue? {
            guard let namespace, !namespace.isNull else { return nil }
            var call: [(String, ParserValue)] = [
                ("name", namespace.field("name") ?? .null),
                ("resolved", namespace.field("resolved") ?? .null),
                ("explicit", .bool(namespace.field("explicit")?.bool == true)),
                ("source", namespace.field("source") ?? .null)
            ]
            if let order = namespace.field("searchOrder") { call.append(("searchOrder", order)) }
            if namespace.field("fromOverride")?.bool == true { call.append(("fromOverride", .bool(true))) }
            var fields: [(String, ParserValue)] = [("call", .object(call))]
            if let resolved = namespace.field("resolved"), !resolved.isNull { fields.append(("resolved", resolved)) }
            return .object(fields)
        }

        private mutating func makeStep(op: String, args: ParserValue, from: Int?, builtin: Bool,
                                       comments: ParserValue?, namespace: ParserValue? = nil,
                                       names: (String, String)? = nil) -> ParserValue {
            let index = tempIndex
            tempIndex += 1
            var fields: [(String, ParserValue)] = [
                ("op", .string(op)), ("args", args),
                ("from", from.map { .number(Double($0)) } ?? .null),
                ("temp", .number(Double(index)))
            ]
            if builtin { fields.append(("builtin", .bool(true))) }
            if let names {
                fields.append(("occurrence", .string(names.0)))
                fields.append(("keyName", .string(names.1)))
            }
            if let namespace { fields.append(("namespace", namespace)) }
            if let comments { fields.append(("leadingComments", comments)) }
            return .object(fields)
        }
    }
}

// Check the syntax of a frame expression without resolving names or running it.
// The validator preserves the original source for the runtime and unparser.
private struct FunctionSyntax {
    private var rest: Substring
    // Only diagnose errors within this grammar. Other JavaScript forms
    // keep their original source and the validator's prior behavior.
    private var outsideGrammar = false

    init(_ source: String) { rest = source[...] }

    mutating func valid() -> Bool {
        skipSpace()
        // An empty body is a bare return in the reference wrapper.
        return rest.isEmpty || (expression(0) && rest.isEmpty) || outsideGrammar
    }

    private mutating func skipSpace() {
        while true {
            rest = rest.drop(while: \.isWhitespace)
            guard rest.hasPrefix("/*"), let end = rest.dropFirst(2).range(of: "*/") else { return }
            rest = rest[end.upperBound...]
        }
    }

    private mutating func take(_ token: String) -> Bool {
        guard rest.hasPrefix(token) else { return false }
        rest = rest.dropFirst(token.count)
        skipSpace()
        return true
    }

    private mutating func consume(_ pattern: Regex<Substring>) -> Bool {
        guard let match = rest.prefixMatch(of: pattern) else { return false }
        rest = rest[match.range.upperBound...]
        skipSpace()
        return true
    }

    private mutating func expression(_ depth: Int) -> Bool {
        guard depth < 64 else {
            outsideGrammar = true
            return false
        }
        guard let target = operand(depth) else { return false }
        if rest.prefixMatch(of: #/(?:>>>|<<|>>|\*\*|&&|\|\||\?\?|[+\-*\/%&|^])=/#) != nil {
            outsideGrammar = true
            return false
        }
        if rest.hasPrefix("=") && !rest.hasPrefix("==") && !rest.hasPrefix("=>") {
            return target && take("=") && expression(depth + 1)
        }
        while consume(#/===|!==|>>>|<<|>>|\*\*|&&|\|\||\?\?|==|!=|<=|>=|=>|[+\-*\/%<>&|^]|\b(?:in|instanceof)\b/#) {
            guard operand(depth) != nil else { return false }
        }
        if take("?") {
            return expression(depth + 1) && take(":") && expression(depth + 1)
        }
        return true
    }

    // Return whether the operand can receive an assignment or update.
    // A call or parenthesized target needs a full JavaScript parser.
    private mutating func operand(_ depth: Int) -> Bool? {
        var unary = false
        while !rest.hasPrefix("++") && !rest.hasPrefix("--") && consume(#/[!~+-]|(?:typeof|void|delete)\b/#) {
            unary = true
        }
        let update = take("++") || take("--")
        if rest.prefixMatch(of: #/[`{\\]|\/(?![*/])|(?:new|function|class|async|import)\b/#) != nil {
            outsideGrammar = true
            return nil
        }
        var target = false
        var indirect = false
        if take("(") {
            if rest.hasPrefix("...") {
                outsideGrammar = true
                return nil
            }
            if take(")") {
                outsideGrammar = rest.hasPrefix("=>")
                return nil
            }
            guard expression(depth + 1) else { return nil }
            if rest.hasPrefix(",") {
                outsideGrammar = true
                return nil
            }
            guard take(")") else { return nil }
            indirect = true
        } else if take("[") {
            guard arguments("]", depth) else { return nil }
        } else if consume(#/0[xX][\da-fA-F]+|0[bB][01]+|0[oO][0-7]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?/#) {
            if rest.hasPrefix("_") || rest.hasPrefix("n") {
                outsideGrammar = true
                return nil
            }
        } else if !consume(#/"(?:[^"\\\r\n]|\\.)*"|'(?:[^'\\\r\n]|\\.)*'/#)
                    && !consume(#/(?:true|false|null|this)\b/#) {
            guard !consume(#/(?:break|case|catch|const|continue|debugger|default|do|else|enum|export|extends|finally|for|if|in|instanceof|return|super|switch|throw|try|var|while|with)\b/#),
                  consume(#/[\p{L}_$][\p{L}\d_$]*/#) else { return nil }
            target = true
        }
        var optionalChain = false
        while true {
            // Before a decimal digit, '?' starts a conditional with a fractional literal.
            let optional = rest.prefixMatch(of: #/\?\.[0-9]/#) == nil && take("?.")
            optionalChain = optionalChain || optional
            if take("(") {
                guard arguments(")", depth) else { return nil }
                target = false
                indirect = true
            } else if take("[") {
                guard expression(depth + 1) else { return nil }
                if rest.hasPrefix(",") {
                    outsideGrammar = true
                    return nil
                }
                guard take("]") else { return nil }
                target = true
            } else if optional || take(".") {
                guard consume(#/[\p{L}_$][\p{L}\d_$]*/#) else { return nil }
                target = true
            } else {
                let indirectUpdate = indirect && !target && (update || rest.prefixMatch(of: #/\+\+|--|=(?!=|>)/#) != nil)
                if indirectUpdate || rest.hasPrefix("`") {
                    outsideGrammar = true
                    return nil
                }
                let assignable = target && !optionalChain
                if update || take("++") || take("--") { return assignable ? false : nil }
                return assignable && !unary
            }
        }
    }

    private mutating func arguments(_ end: String, _ depth: Int) -> Bool {
        while !take(end) {
            if end == "]" && take(",") { continue }
            _ = take("...")
            guard expression(depth + 1) else { return false }
            if !take(",") { return take(end) }
        }
        return true
    }
}
