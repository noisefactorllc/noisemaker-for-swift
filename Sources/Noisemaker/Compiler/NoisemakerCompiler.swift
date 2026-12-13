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
    public let legacy1xStore: Legacy1xStore?

    public init(registry: EffectRegistry,
                legacy1xStore: Legacy1xStore? = try? Legacy1xStore.bundled()) {
        self.registry = registry
        self.legacy1xStore = legacy1xStore
    }
    public init() throws {
        registry = try EffectRegistry.bundled()
        legacy1xStore = try Legacy1xStore.bundled()
    }

    func activeRegistry(for parsed: ParserValue) throws -> (registry: EffectRegistry, shaders: String?, shadersEdition: String?) {
        if let requested = parsed.field("shaders")?.field("value")?.string {
            guard let store = legacy1xStore else {
                throw Legacy1xError.unsupportedShadersEdition(
                    "no bundled 1.x legacy shader catalog is available for 'shaders \(requested)'"
                )
            }
            let canonical = try store.resolveEdition(requested)
            let legacyRegistry = try store.registry(for: canonical).overlayingUserEffects(from: registry)
            return (legacyRegistry, requested, canonical)
        }
        return (registry, nil, nil)
    }

    /// Returns the compiler's graph without the demo host's initial control
    /// values. Hosts that render a program use `compileForHost(source:)`.
    public func compile(source: String) throws -> RenderGraph {
        let stages = try compileStages(source: source)
        let caseData = try makeRenderGraphInput(stages.graph)
        return try RenderGraph(exportedCaseData: caseData)
    }

    public func compileStages(source: String) throws -> NativeCompilationStages {
        let parsed = try NoisemakerParser.parse(source)
        let resolved = try activeRegistry(for: parsed)
        let validated = try NoisemakerValidator.validate(parsed, registry: resolved.registry)
        try CompilationError.check(validated)
        let expanded = try NoisemakerExpander.expand(validated, registry: resolved.registry)
        try ExpansionError.check(expanded)
        guard let passes = expanded.field("passes")?.arrayValue,
              let programs = expanded.field("programs"),
              let textureSpecs = expanded.field("textureSpecs"),
              let surface = expanded.field("renderSurface") else {
            throw CompilerIncomplete(stage: "graph", detail: "malformed expansion result")
        }
        let allocations = try ResourceAllocator.allocate(passes: passes)
        let textures = try extractTextureSpecs(passes: passes, effectSpecs: textureSpecs)
        var graphFields: [GraphField] = [
            GraphField(name: "id", value: .string(NoisemakerLexer.hashSource(source))),
            GraphField(name: "source", value: .string(source)),
        ]
        graphFields.append(contentsOf: [
            GraphField(name: "passes", value: .array(passes)),
            GraphField(name: "programs", value: programs),
            GraphField(name: "allocations", value: allocations),
            GraphField(name: "textures", value: textures),
            GraphField(name: "renderSurface", value: surface),
            GraphField(name: "_isScene", value: .bool(false)),
            GraphField(name: "sceneIR", value: .null),
            GraphField(name: "camera", value: DefaultView.camera),
            GraphField(name: "sceneVolumeAtlasScopes", value: .object([])),
            GraphField(name: "mediaSteps", value: expanded.field("mediaSteps") ?? .array([])),
            GraphField(name: "gamut", value: validated.field("gamut")?.string.map(GraphValue.string) ?? .null),
            GraphField(name: "shaders", value: resolved.shaders.map(GraphValue.string) ?? .null),
            GraphField(name: "compiledAt", value: .object([
                GraphField(name: "$type", value: .string("volatile-timestamp"))
            ]))
        ])
        if let keys = expanded.field("elementKeys"), keys.objectFields?.isEmpty == false {
            graphFields.append(GraphField(name: "elementKeys", value: keys))
        }
        graphFields.append(GraphField(name: "stepStateKeys", value: expanded.field("stepStateKeys") ?? .object([])))
        let graph: GraphValue = .object(graphFields)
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
            spec["usage"] = .array(["render", "sample", "copySrc", "copyDst"].map { .string($0) })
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
        let isLegacy1x = graph.field("shaders")?.stringValue != nil
            || graph.field("shadersEdition")?.stringValue != nil
        let userPrograms = Set((graph.field("passes")?.arrayValue ?? []).compactMap { pass -> String? in
            guard pass.field("effectNamespace")?.stringValue == "user" else { return nil }
            return pass.field("program")?.stringValue
        })
        var records: [String: Any] = [:]
        for program in programs {
            guard let original = program.value.field("wgsl")?.stringValue else {
                throw CompilerIncomplete(stage: "graph", detail: "program \(program.name) lacks WGSL")
            }
            let restrictIncludes = isLegacy1x && !userPrograms.contains(program.name)
            let resolved = try injectDefines(into: original, definitions: program.value.field("defines"),
                                             isLegacy1x: restrictIncludes)
            let entries = entryPoints(in: resolved)
            records[program.name] = ["originalWGSL": original, "resolvedWGSL": resolved,
                                     "entryPoints": entries]
        }
        var hostGraph = OrderedObject(graph)
        if let requested = graph.field("shaders")?.stringValue, hostGraph["shadersEdition"] == nil {
            guard let store = legacy1xStore else {
                throw Legacy1xError.unsupportedShadersEdition(requested)
            }
            hostGraph["shadersEdition"] = .string(try store.resolveEdition(requested))
        }
        let caseFile: [String: Any] = ["stages": ["graph": hostGraph.value.taggedValue()], "programs": records]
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

    private func injectDefines(into source: String, definitions: GraphValue?, isLegacy1x: Bool = false) throws -> String {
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
        let includes = isLegacy1x ? [:] : ShaderPreprocessor.builtInWGSLIncludes
        return prefix + (try ShaderPreprocessor.preprocessWGSL(source, includes: includes))
    }

    private func entryPoints(in source: String) -> [[String: String]] {
        let pattern = #"@(vertex|fragment|compute)\s+(?:@\w+(?:\([^)]*\))?\s+)*fn\s+(\w+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let text = source as NSString
        let matches = regex.matches(in: source, range: NSRange(location: 0, length: text.length))
        return matches.map { match in
            ["stage": text.substring(with: match.range(at: 1)),
             "name": text.substring(with: match.range(at: 2))]
        }
    }
}
