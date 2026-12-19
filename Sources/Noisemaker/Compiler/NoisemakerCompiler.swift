import Foundation

/// A valid program that the expander cannot turn into passes, such as one with
/// control flow. Upstream compileGraph reports it as ERR_EXPANSION_FAILED.
public struct ExpansionError: Error, LocalizedError, CustomStringConvertible, Sendable {
    public let messages: [String]

    public init(messages: [String]) { self.messages = messages }

    public var description: String { messages.joined(separator: "; ") }
    public var errorDescription: String? { description }

    static func check(_ expanded: GraphValue) throws {
        let messages = (expanded.field("errors")?.arrayValue ?? []).map {
            $0.field("message")?.stringValue ?? ""
        }
        if !messages.isEmpty { throw ExpansionError(messages: messages) }
    }
}

public struct NativeCompilationStages {
    public let parsed: ParserValue
    public let validated: ParserValue
    public let expanded: GraphValue
    public let allocations: GraphValue
    public let graph: GraphValue
}

/// Native DSL compilation. Catalog and Portable definitions are packaged data;
/// this path does not invoke Node.js or the upstream JavaScript compiler.
public struct NoisemakerCompiler {
    public let registry: EffectRegistry

    public init(registry: EffectRegistry) { self.registry = registry }
    public init() throws { registry = try EffectRegistry.bundled() }

    /// Returns the compiler's graph without the demo host's initial control
    /// values. Hosts that render a program use `compileForHost(source:)`.
    public func compile(source: String) throws -> RenderGraph {
        let stages = try compileStages(source: source)
        let caseData = try makeRenderGraphInput(stages.graph)
        return try RenderGraph(exportedCaseData: caseData)
    }

    public func compileStages(source: String) throws -> NativeCompilationStages {
        let parsed = try NoisemakerParser.parse(source)
        let validated = try NoisemakerValidator.validate(parsed, registry: registry)
        try CompilationError.check(validated)
        let expanded = try NoisemakerExpander.expand(validated, registry: registry)
        try ExpansionError.check(expanded)
        guard let passes = expanded.field("passes")?.arrayValue,
              let programs = expanded.field("programs"),
              let textureSpecs = expanded.field("textureSpecs"),
              let surface = expanded.field("renderSurface") else {
            throw CompilerIncomplete(stage: "graph", detail: "malformed expansion result")
        }
        let allocations = try ResourceAllocator.allocate(passes: passes)
        let textures = try extractTextureSpecs(passes: passes, effectSpecs: textureSpecs)
        let graph: GraphValue = .object([
            GraphField(name: "id", value: .string(NoisemakerLexer.hashSource(source))),
            GraphField(name: "source", value: .string(source)),
            GraphField(name: "passes", value: .array(passes)),
            GraphField(name: "programs", value: programs),
            GraphField(name: "allocations", value: allocations),
            GraphField(name: "textures", value: textures),
            GraphField(name: "renderSurface", value: surface),
            GraphField(name: "mediaSteps", value: expanded.field("mediaSteps") ?? .array([])),
            GraphField(name: "compiledAt", value: .object([
                GraphField(name: "$type", value: .string("volatile-timestamp"))
            ]))
        ])
        return NativeCompilationStages(parsed: parsed, validated: validated,
                                       expanded: expanded, allocations: allocations, graph: graph)
    }

    private func extractTextureSpecs(passes: [GraphValue], effectSpecs: GraphValue) throws -> GraphValue {
        guard let effectFields = effectSpecs.objectFields else {
            throw CompilerIncomplete(stage: "graph", detail: "texture specs are not ordered fields")
        }
        var textures: [GraphMapEntry] = []
        var existing: Set<String> = []
        for item in effectFields {
            let raw = item.value
            var spec = OrderedObject()
            spec["width"] = truthy(raw.field("width")) ? raw.field("width") : .string("screen")
            spec["height"] = truthy(raw.field("height")) ? raw.field("height") : .string("screen")
            spec["format"] = truthy(raw.field("format")) ? raw.field("format") : .string("rgba16f")
            spec["usage"] = truthy(raw.field("usage")) ? raw.field("usage")
                : .array(["render", "sample", "copySrc", "copyDst"].map { .string($0) })
            if raw.field("is3D")?.boolValue == true {
                spec["depth"] = truthy(raw.field("depth")) ? raw.field("depth")
                    : (truthy(raw.field("width")) ? raw.field("width") : .number(64))
                spec["is3D"] = .bool(true)
                spec["usage"] = .array(["storage", "sample", "copySrc", "copyDst"].map { .string($0) })
                if truthy(raw.field("filter")) { spec["filter"] = raw.field("filter") }
            } else {
                if let mipmaps = raw.field("mipmaps"), !mipmaps.isUndefined { spec["mipmaps"] = mipmaps }
                if let persistent = raw.field("persistent"), !persistent.isUndefined { spec["persistent"] = persistent }
            }
            textures.append(GraphMapEntry(key: .string(item.name), value: spec.value))
            existing.insert(item.name)
        }
        for pass in passes {
            for output in pass.field("outputs")?.objectFields ?? [] {
                guard let name = output.value.stringValue else {
                    throw CompilerIncomplete(stage: "graph", detail: "non-string output texture")
                }
                if name.hasPrefix("global_") || !existing.insert(name).inserted { continue }
                var spec = OrderedObject()
                spec["width"] = .string("screen")
                spec["height"] = .string("screen")
                spec["format"] = .string("rgba16f")
                spec["usage"] = .array(["render", "sample", "copySrc", "copyDst"].map { .string($0) })
                textures.append(GraphMapEntry(key: .string(name), value: spec.value))
            }
        }
        for pass in passes {
            for binding in pass.field("storageTextures")?.objectFields ?? [] {
                guard let name = binding.value.stringValue, !name.hasPrefix("global_") else { continue }
                if let index = textures.firstIndex(where: { $0.key.stringValue == name }) {
                    var spec = OrderedObject(textures[index].value)
                    var usage: [GraphValue]
                    if let array = spec["usage"]?.arrayValue {
                        if array.contains(where: { $0.stringValue == "storage" }) { continue }
                        usage = array
                    } else if let string = spec["usage"]?.stringValue {
                        if string.contains("storage") { continue }
                        usage = string.unicodeScalars.map { .string(String($0)) }
                    } else {
                        throw CompilerIncomplete(stage: "graph", detail: "storage texture usage is not iterable")
                    }
                    usage.append(.string("storage"))
                    spec["usage"] = .array(usage)
                    textures[index] = GraphMapEntry(key: .string(name), value: spec.value)
                    continue
                }
                var spec = OrderedObject()
                spec["width"] = .string("screen")
                spec["height"] = .string("screen")
                spec["format"] = .string("rgba16f")
                spec["usage"] = .array(["render", "sample", "storage", "copySrc", "copyDst"].map(GraphValue.string))
                textures.append(GraphMapEntry(key: .string(name), value: spec.value))
            }
        }
        return .map(textures)
    }

    private func truthy(_ value: GraphValue?) -> Bool {
        guard let value else { return false }
        switch value {
        case .undefined, .null: return false
        case .bool(let bool): return bool
        case .number(let number): return number != 0 && !number.isNaN
        case .string(let string): return !string.isEmpty
        default: return true
        }
    }

    func makeRenderGraphInput(_ graph: GraphValue) throws -> Data {
        guard let programs = graph.field("programs")?.objectFields else {
            throw CompilerIncomplete(stage: "graph", detail: "missing programs")
        }
        var records: [String: Any] = [:]
        for program in programs {
            guard let original = program.value.field("wgsl")?.stringValue else {
                throw CompilerIncomplete(stage: "graph", detail: "program \(program.name) lacks WGSL")
            }
            let resolved = try injectDefines(into: original, definitions: program.value.field("defines"))
            let entries = entryPoints(in: resolved)
            records[program.name] = ["originalWGSL": original, "resolvedWGSL": resolved,
                                     "entryPoints": entries]
        }
        let caseFile: [String: Any] = ["stages": ["graph": graph.taggedValue()], "programs": records]
        return try StableTaggedJSON.encode(caseFile)
    }

    static func formatJSNumber(_ number: Double) -> String {
        if number.isNaN { return "NaN" }
        if number == 0 { return "0" }
        if number.isInfinite { return number < 0 ? "-Infinity" : "Infinity" }
        let negative = number < 0
        let text = String(abs(number))
        let parts = text.split(separator: "e", maxSplits: 1, omittingEmptySubsequences: false)
        let mantissa = parts[0]
        let exponent = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        var digits = ""
        var seenDot = false
        var fracCount = 0
        for ch in mantissa {
            if ch == "." {
                seenDot = true
            } else {
                digits.append(ch)
                if seenDot { fracCount += 1 }
            }
        }
        let chars = Array(digits)
        var firstNonZero = 0
        while firstNonZero < chars.count && chars[firstNonZero] == "0" {
            firstNonZero += 1
        }
        var lastNonZero = chars.count - 1
        while lastNonZero > firstNonZero && chars[lastNonZero] == "0" {
            lastNonZero -= 1
        }
        let trimmedTrailing = (chars.count - 1) - lastNonZero
        let sig = String(chars[firstNonZero...lastNonZero])
        let k = sig.count
        let n = exponent - fracCount + trimmedTrailing + k
        let body: String
        if k <= n && n <= 21 {
            body = sig + String(repeating: "0", count: n - k)
        } else if 0 < n && n <= 21 {
            let idx = sig.index(sig.startIndex, offsetBy: n)
            body = "\(sig[..<idx]).\(sig[idx...])"
        } else if -6 < n && n <= 0 {
            body = "0." + String(repeating: "0", count: -n) + sig
        } else {
            let e = n - 1
            let expStr = e >= 0 ? "e+\(e)" : "e\(e)"
            if k == 1 {
                body = sig + expStr
            } else {
                let second = sig.index(after: sig.startIndex)
                body = "\(sig[sig.startIndex]).\(sig[second...])\(expStr)"
            }
        }
        return negative ? "-\(body)" : body
    }

    private func injectDefines(into source: String, definitions: GraphValue?) throws -> String {
        var prefix = ""
        for field in definitions?.objectFields ?? [] {
            let value = field.value
            if let bool = value.boolValue {
                prefix += "const \(field.name): bool = \(bool ? "true" : "false");\n"
            } else if let number = value.numberValue {
                let numeric = Self.formatJSNumber(number)
                let type = number.isFinite && number.rounded() == number ? "i32" : "f32"
                prefix += "const \(field.name): \(type) = \(numeric);\n"
            } else if let string = value.stringValue {
                prefix += "const \(field.name) = \(string);\n"
            } else {
                throw CompilerIncomplete(stage: "graph", detail: "non-scalar program define \(field.name)")
            }
        }
        return prefix + source
    }

    private func entryPoints(in source: String) -> [[String: String]] {
        let characters = Array(ShaderCompiler.stripComments(source))
        var entries: [[String: String]] = []
        var index = 0
        while index < characters.count {
            guard characters[index] == "@" else { index += 1; continue }
            var cursor = index + 1
            var stage = ""
            while cursor < characters.count, isWordCharacter(characters[cursor]) {
                stage.append(characters[cursor]); cursor += 1
            }
            guard stage == "vertex" || stage == "fragment" || stage == "compute" else {
                index = max(cursor, index + 1); continue
            }
            var position = cursor
            var valid = true
            attributes: while position < characters.count {
                while position < characters.count, characters[position].isWhitespace { position += 1 }
                guard position < characters.count, characters[position] == "@" else { break }
                position += 1
                let attributeStart = position
                while position < characters.count, isWordCharacter(characters[position]) { position += 1 }
                guard position > attributeStart else { valid = false; break attributes }
                while position < characters.count, characters[position].isWhitespace { position += 1 }
                if position < characters.count, characters[position] == "(" {
                    guard let end = Self.skipBalancedParens(characters, from: position) else {
                        valid = false; break attributes
                    }
                    position = end
                }
            }
            guard valid else { index = index + 1; continue }
            while position < characters.count, characters[position].isWhitespace { position += 1 }
            let remainder = String(characters[position...])
            if let regex = try? NSRegularExpression(pattern: #"^fn\s+(\w+)\b"#),
               let match = regex.firstMatch(in: remainder, range: NSRange(location: 0, length: (remainder as NSString).length)) {
                entries.append(["stage": stage,
                                "name": (remainder as NSString).substring(with: match.range(at: 1))])
                index = position + match.range.length
            } else {
                index = index + 1
            }
        }
        return entries
    }

    private func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    private static func skipBalancedParens(_ characters: [Character], from open: Int) -> Int? {
        guard open < characters.count, characters[open] == "(" else { return nil }
        var depth = 1
        var index = open + 1
        while index < characters.count {
            if characters[index] == "(" { depth += 1 }
            else if characters[index] == ")" {
                depth -= 1
                if depth == 0 { return index + 1 }
            }
            index += 1
        }
        return nil
    }
}
