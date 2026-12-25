import Foundation

public struct CatalogEffect: Sendable {
    public let key: String
    public let namespace: String
    public let name: String
    public let function: String
    public let starter: Bool
    public let registrationKeys: [String]
    public let definition: GraphValue
}

public enum CatalogError: Error, CustomStringConvertible, LocalizedError, Sendable {
    case malformed(String)
    case missingResource

    public var description: String {
        switch self {
        case .malformed(let detail): return "Malformed catalog: \(detail)"
        case .missingResource: return "Bundled catalog resource is missing"
        }
    }

    public var errorDescription: String? { description }
}

/// Source-bound effect and validator tables exported from the locked upstream.
/// The definitions retain their ordered tagged JS fields and original WGSL.
public struct EffectRegistry: Sendable {
    public let authorityCommit: String
    public let sourceManifestSha256: String
    public private(set) var effects: [CatalogEffect]
    public private(set) var validatorOps: ParserValue
    public private(set) var mergedEnums: ParserValue
    public let stdEnums: ParserValue
    let stdEnumsGraph: GraphValue
    /// Deprecated parameter names of the catalog effects, as upstream
    /// CanvasRenderer.loadEffect registers them: op name to `{ old: new }`.
    public let paramAliases: GraphValue
    public let effectAliases: GraphValue
    public let migrationEntries: GraphValue
    public let defaultVertex: GraphValue
    public let blitProgram: GraphValue
    public let paletteTable: [GraphValue]
    public private(set) var starterOps: [String]

    private var effectsByKey: [String: Int]
    private var effectsByRegistrationKey: [String: Int]
    private var starters: Set<String>

    public init(data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["schemaVersion"] as? Int == 1,
              let authority = root["authority"] as? [String: Any],
              let commit = authority["commit"] as? String,
              let manifest = authority["sourceManifestSha256"] as? String,
              let records = root["effects"] as? [[String: Any]],
              let count = root["effectCount"] as? Int,
              count == records.count,
              let rawOps = root["validatorOps"],
              let rawEnums = root["mergedEnums"],
              let rawStdEnums = root["stdEnums"],
              let rawParamAliases = root["paramAliases"],
              let rawEffectAliases = root["effectAliases"],
              let rawVertex = root["defaultVertex"],
              let rawBlit = root["blitProgram"],
              let rawPalette = root["paletteTable"] as? [Any], rawPalette.count == 55,
              let starterOps = root["starterOps"] as? [String] else {
            throw CatalogError.malformed("missing version, authority, effects, or compiler tables")
        }
        authorityCommit = commit
        sourceManifestSha256 = manifest
        validatorOps = try ParserValue.decodeTagged(rawOps)
        mergedEnums = try ParserValue.decodeTagged(rawEnums)
        stdEnums = try ParserValue.decodeTagged(rawStdEnums)
        stdEnumsGraph = try GraphValue.decode(rawStdEnums)
        paramAliases = try GraphValue.decode(rawParamAliases)
        effectAliases = try GraphValue.decode(rawEffectAliases)
        migrationEntries = try root["migrationEntries"].map(GraphValue.decode) ?? .array([])
        defaultVertex = try GraphValue.decode(rawVertex)
        blitProgram = try GraphValue.decode(rawBlit)
        paletteTable = try rawPalette.map(GraphValue.decode)
        self.starterOps = starterOps
        starters = Set(starterOps)

        var effects: [CatalogEffect] = []
        var byKey: [String: Int] = [:]
        var byRegistration: [String: Int] = [:]
        for (index, item) in records.enumerated() {
            guard let key = item["key"] as? String,
                  let namespace = item["namespace"] as? String,
                  let name = item["name"] as? String,
                  let function = item["func"] as? String,
                  let registrationKeys = item["registrationKeys"] as? [String],
                  let starter = item["starter"] as? Bool,
                  let definition = item["value"],
                  byKey[key] == nil else {
                throw CatalogError.malformed("invalid or duplicate effect at index \(index)")
            }
            let value = try GraphValue.decode(definition)
            effects.append(CatalogEffect(key: key, namespace: namespace, name: name,
                                         function: function, starter: starter,
                                         registrationKeys: registrationKeys, definition: value))
            byKey[key] = index
            for registrationKey in registrationKeys { byRegistration[registrationKey] = index }
        }
        self.effects = effects
        effectsByKey = byKey
        effectsByRegistrationKey = byRegistration
        guard validatorOps.fields?.count == effects.count,
              starters.count == starterOps.count else {
            throw CatalogError.malformed("validator op or starter inventory is inconsistent")
        }
    }

    internal init(authorityCommit: String,
                  sourceManifestSha256: String,
                  effects: [CatalogEffect],
                  validatorOps: ParserValue,
                  mergedEnums: ParserValue,
                  stdEnums: ParserValue,
                  stdEnumsGraph: GraphValue,
                  paramAliases: GraphValue,
                  effectAliases: GraphValue,
                  migrationEntries: GraphValue = .array([]),
                  defaultVertex: GraphValue,
                  blitProgram: GraphValue,
                  paletteTable: [GraphValue],
                  starterOps: [String]) throws {
        self.authorityCommit = authorityCommit
        self.sourceManifestSha256 = sourceManifestSha256
        self.effects = effects
        self.validatorOps = validatorOps
        self.mergedEnums = mergedEnums
        self.stdEnums = stdEnums
        self.stdEnumsGraph = stdEnumsGraph
        self.paramAliases = paramAliases
        self.effectAliases = effectAliases
        self.migrationEntries = migrationEntries
        self.defaultVertex = defaultVertex
        self.blitProgram = blitProgram
        self.paletteTable = paletteTable
        self.starterOps = starterOps
        self.starters = Set(starterOps)
        var byKey: [String: Int] = [:]
        var byRegistration: [String: Int] = [:]
        for (index, eff) in effects.enumerated() {
            byKey[eff.key] = index
            for regKey in eff.registrationKeys { byRegistration[regKey] = index }
        }
        self.effectsByKey = byKey
        self.effectsByRegistrationKey = byRegistration
        guard validatorOps.fields?.count == effects.count,
              starters.count == starterOps.count else {
            throw CatalogError.malformed("validator op or starter inventory is inconsistent")
        }
    }

    private static let bundledBaseline: Result<EffectRegistry, CatalogError> = {
        #if SWIFT_PACKAGE
        guard let url = Bundle.module.url(forResource: "catalog", withExtension: "json") else {
            return .failure(.missingResource)
        }
        do {
            return .success(try EffectRegistry(data: Data(contentsOf: url)))
        } catch {
            return .failure(.malformed("bundled resource: \(error)"))
        }
        #else
        return .failure(.missingResource)
        #endif
    }()

    public static func bundled() throws -> EffectRegistry {
        try bundledBaseline.get()
    }

    public func effect(key: String) -> CatalogEffect? {
        guard let index = effectsByKey[key] ?? effectsByRegistrationKey[key] else { return nil }
        return effects[index]
    }

    public func validatorOp(_ key: String) -> ParserValue? { validatorOps.field(key) }
    public func isStarter(_ key: String) -> Bool { starters.contains(key) }

    /// Returns a copy of this registry overlaid with caller-registered `user.*`
    /// effects (definitions, validator ops, starters, and user enums) without
    /// mutating either `self` or `caller`.
    internal func overlayingUserEffects(from caller: EffectRegistry) -> EffectRegistry {
        let userEffects = caller.effects.filter { $0.namespace == "user" }
        guard !userEffects.isEmpty else { return self }
        var copy = self
        var ops = copy.validatorOps.fields?.map { ($0.name, $0.value) } ?? []
        var opIndex: [String: Int] = [:]
        for (idx, pair) in ops.enumerated() { opIndex[pair.0] = idx }

        for effect in userEffects {
            if let existing = copy.effectsByKey[effect.key] {
                copy.effects[existing] = effect
                for alias in effect.registrationKeys {
                    copy.effectsByRegistrationKey[alias] = existing
                }
            } else {
                let index = copy.effects.count
                copy.effects.append(effect)
                copy.effectsByKey[effect.key] = index
                for alias in effect.registrationKeys {
                    copy.effectsByRegistrationKey[alias] = index
                }
            }
            let opKey = "user.\(effect.function)"
            if let opSpec = caller.validatorOps.field(opKey) {
                if let idx = opIndex[opKey] {
                    ops[idx] = (opKey, opSpec)
                } else {
                    opIndex[opKey] = ops.count
                    ops.append((opKey, opSpec))
                }
            }
            if effect.starter {
                if copy.starters.insert(opKey).inserted {
                    copy.starterOps.append(opKey)
                }
            } else if copy.starters.remove(opKey) != nil {
                copy.starterOps.removeAll { $0 == opKey }
            }
        }
        copy.validatorOps = .object(ops)
        if let userEnums = caller.mergedEnums.field("user") {
            var enumFields = copy.mergedEnums.fields?.map { ($0.name, $0.value) } ?? []
            if let idx = enumFields.firstIndex(where: { $0.0 == "user" }) {
                enumFields[idx] = ("user", userEnums)
            } else {
                enumFields.append(("user", userEnums))
            }
            copy.mergedEnums = .object(enumFields)
        }
        return copy
    }

    /// Registers sources supplied without an order. Use `orderedShaderSources`
    /// when importing sidecars whose order must match the source registry.
    public mutating func registerPortable(definitionJSON: Data,
                                           shaderSources: [String: String]) throws {
        let ordered = shaderSources.keys.sorted().compactMap { program -> (String, String)? in
            shaderSources[program].map { (program, $0) }
        }
        try registerPortable(definitionJSON: definitionJSON, orderedShaderSources: ordered)
    }

    /// True when a `search user` program can call `name()` as an effect, as in
    /// upstream registerPortableEffect. Keywords, surface references and the
    /// calls that the parser turns into other nodes (osc, read, from, ...) fail.
    static func parsesAsUserEffectCall(_ name: String) -> Bool {
        guard let program = try? NoisemakerParser.parse("search user\n\(name)()"),
              let chain = program.field("plans")?.elements?.first?.field("chain")?.elements else {
            return false
        }
        return chain.count == 1 && chain[0].type == "Call" && chain[0].field("name")?.string == name
    }

    /// Registers Portable WGSL sidecars in their source-defined order.
    public mutating func registerPortable(definitionJSON: Data,
                                           orderedShaderSources: [(String, String)]) throws {
        let source = try OrderedJSON.decode(definitionJSON)
        if let problem = PortableDefinitionValidator.validateMetadata(source) {
            throw CatalogError.malformed("Portable effect: \(problem)")
        }
        let functionValue: GraphValue?
        if let authored = source.field("func") {
            if case .null = authored { functionValue = source.field("name") }
            else { functionValue = authored }
        } else {
            functionValue = source.field("name")
        }
        guard let fields = source.objectFields,
              let function = functionValue?.stringValue,
              function.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: String.CompareOptions.regularExpression) != nil,
              source.field("namespace") == nil || source.field("namespace")?.stringValue == "user",
              let passes = PortableDefinitionValidator.normalizedPasses(source), !passes.isEmpty else {
            throw CatalogError.malformed("invalid Portable identity or passes")
        }
        guard Self.parsesAsUserEffectCall(function) else {
            throw CatalogError.malformed("reserved Portable func \(function)")
        }
        let reserved: Set<String> = ["constructor", "__proto__", "prototype", "toString", "toLocaleString",
                                     "valueOf", "hasOwnProperty", "isPrototypeOf", "propertyIsEnumerable",
                                     "__defineGetter__", "__defineSetter__", "__lookupGetter__", "__lookupSetter__"]
        guard !reserved.contains(function), !containsReservedKey(source, reserved: reserved) else {
            throw CatalogError.malformed("reserved Portable metadata key")
        }
        let key = "user/\(function)"
        guard effectsByKey[key] == nil else { throw CatalogError.malformed("duplicate Portable \(function)") }
        var shaders = OrderedObject(source.field("shaders"))
        for (program, text) in orderedShaderSources {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CatalogError.malformed("empty shader source for \(program)")
            }
            var shader = OrderedObject(shaders[program])
            shader["wgsl"] = GraphValue.string(text)
            shaders[program] = shader.value
        }
        if source.field("shaders") != nil && source.field("shaders")?.objectFields == nil {
            throw CatalogError.malformed("Portable effect: loaded shaders are required")
        }
        if let problem = PortableDefinitionValidator.validateShaders(passes: passes, shaders: shaders.value) {
            throw CatalogError.malformed("Portable effect: \(problem)")
        }
        for pass in passes {
            guard let program = pass.field("program")?.stringValue, !program.isEmpty,
                  let wgsl = shaders[program]?.field("wgsl")?.stringValue, !wgsl.isEmpty else {
                throw CatalogError.malformed("Portable pass lacks WGSL program")
            }
        }
        var definition = OrderedObject()
        for field in fields where field.name != "shaders" && field.name != "passes" {
            definition[field.name] = field.value
        }
        definition["passes"] = .array(passes)
        definition["func"] = .string(function)
        definition["namespace"] = .string("user")
        definition["shaders"] = shaders.value
        let consumedInputs = passes.contains { (pass: GraphValue) in
            let inputs: [GraphField] = pass.field("inputs")?.objectFields ?? []
            return inputs.contains { (input: GraphField) in
                ["inputTex", "inputTex3d", "inputGeo", "inputXyz", "inputVel", "inputRgba",
                 "src", "o0", "o1", "o2", "o3", "o4", "o5", "o6", "o7"].contains(input.value.stringValue ?? "")
            }
        }
        let starter = source.field("starter")?.boolValue ?? !consumedInputs
        let aliases = ["user.\(function)", key]
        let effect = CatalogEffect(key: key, namespace: "user", name: function,
                                   function: function, starter: starter,
                                   registrationKeys: aliases, definition: definition.value)
        let globals = source.field("globals")?.objectFields ?? []
        let args: [ParserValue] = try globals.map { global in
            let spec = global.value
            var opArg: [(String, ParserValue)] = [("name", .string(global.name))]
            for fieldName in ["type", "default", "enum", "enumPath", "min", "max", "uniform", "choices"] {
                let raw = fieldName == "type" && spec.field("type")?.stringValue == "vec4"
                    ? GraphValue.string("color") : (spec.field(fieldName) ?? .undefined)
                opArg.append((fieldName, try ParserValue.decodeTagged(raw.taggedValue())))
            }
            if spec.field("inheritsSeed")?.boolValue == true {
                opArg.append(("inheritsSeed", .bool(true)))
            }
            return ParserValue.object(opArg)
        }
        let opSpec = ParserValue.object([("name", .string(function)), ("args", .array(args))])
        var ops = validatorOps.fields?.map { ($0.name, $0.value) } ?? []
        ops.append(("user.\(function)", opSpec))

        // Publish the completed registration only after every validation and
        // conversion above succeeds. A rejected definition must not leave a
        // partially visible effect or alias in this value-type registry.
        let index = effects.count
        effects.append(effect)
        effectsByKey[key] = index
        for alias in aliases { effectsByRegistrationKey[alias] = index }
        validatorOps = .object(ops)
        if starter {
            starterOps.append("user.\(function)")
            starters.insert("user.\(function)")
        }
    }

    private func containsReservedKey(_ value: GraphValue, reserved: Set<String>) -> Bool {
        if let fields = value.objectFields {
            return fields.contains { reserved.contains($0.name) || containsReservedKey($0.value, reserved: reserved) }
        }
        if let elements = value.arrayValue {
            return elements.contains { containsReservedKey($0, reserved: reserved) }
        }
        return false
    }
}
