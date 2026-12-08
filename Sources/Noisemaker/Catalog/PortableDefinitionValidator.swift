import Foundation

/// Mirrors the declaration checks in CanvasRenderer.registerPortableEffect.
/// Effect-schema validation is a separate source API and is not called by
/// Portable registration.
enum PortableDefinitionValidator {
    static func normalizedPasses(_ definition: GraphValue) -> [GraphValue]? {
        guard let rawPasses = definition.field("passes") else { return nil }
        if let array = rawPasses.arrayValue {
            return array.isEmpty ? nil : array
        }
        if let entries = rawPasses.objectFields, !entries.isEmpty {
            var list: [GraphValue] = []
            for entry in entries {
                guard entry.value.objectFields != nil else { return nil }
                var pass = OrderedObject(entry.value)
                if pass["name"] == nil {
                    pass["name"] = .string(entry.name)
                }
                list.append(pass.value)
            }
            return list
        }
        return nil
    }

    private static let validTilingModes: Set<String> = ["exact", "overlap", "none"]
    private static let validLoopLevels: Set<String> = ["noise", "exact"]
    private static let radiusPxKeys: Set<String> = ["px", "renderScale"]
    private static let radiusParamKeys: Set<String> = ["param", "scale", "add", "min", "max", "abs", "renderScale"]
    private static let radiusCombineKeys: Set<String> = ["max", "sum", "prod"]

    private static func validateSamplingRadius(
        _ spec: GraphValue,
        globals: GraphValue?,
        basePath: String = "samplingRadius",
        depth: Int = 0
    ) -> String? {
        if depth > 8 {
            return "\(basePath) exceeds maximum nesting depth"
        }
        if case .number(let n) = spec {
            if !n.isFinite || n < 0 {
                return "\(basePath) must be a non-negative finite number"
            }
            return nil
        }
        guard let fields = spec.objectFields else {
            return "\(basePath) must be a non-negative number or a radius expression object"
        }
        if fields.isEmpty {
            return "\(basePath) must not be empty"
        }
        let hasPx = spec.field("px") != nil
        let hasParam = spec.field("param") != nil
        let combineKey: String? = (!hasPx && !hasParam)
            ? fields.first(where: { radiusCombineKeys.contains($0.name) })?.name
            : nil
        let formCount = (hasPx ? 1 : 0) + (hasParam ? 1 : 0) + (combineKey != nil ? 1 : 0)
        if formCount != 1 {
            return "\(basePath) must specify exactly one of px, param, max, sum, or prod"
        }
        if hasPx {
            for f in fields {
                if !radiusPxKeys.contains(f.name) {
                    return "\(basePath).\(f.name) is not a recognized pixel-radius field"
                }
            }
            guard let px = spec.field("px"), case .number(let n) = px, n.isFinite, n >= 0 else {
                return "\(basePath).px must be a non-negative finite number"
            }
            if let rs = spec.field("renderScale"), bool(rs) == nil {
                return "\(basePath).renderScale must be a boolean"
            }
            return nil
        }
        if hasParam {
            for f in fields {
                if !radiusParamKeys.contains(f.name) {
                    return "\(basePath).\(f.name) is not a recognized parameter-radius field"
                }
            }
            guard let paramName = spec.field("param")?.stringValue, !paramName.isEmpty else {
                return "\(basePath).param must be a non-empty parameter name"
            }
            if let globalsObj = globals, globalsObj.objectFields != nil, globalsObj.field(paramName) == nil {
                return "\(basePath).param names '\(paramName)', which is not declared in globals"
            }
            for numKey in ["scale", "add", "min", "max"] {
                if let v = spec.field(numKey), !finiteNumber(v) {
                    return "\(basePath).\(numKey) must be a finite number"
                }
            }
            var minVal: Double?
            var maxVal: Double?
            if let v = spec.field("min"), case .number(let n) = v, n.isFinite {
                if n < 0 { return "\(basePath).min must be non-negative" }
                minVal = n
            }
            if let v = spec.field("max"), case .number(let n) = v, n.isFinite {
                if n < 0 { return "\(basePath).max must be non-negative" }
                maxVal = n
            }
            if let mn = minVal, let mx = maxVal, mn > mx {
                return "\(basePath).min (\(mn)) must not exceed max (\(mx))"
            }
            for boolKey in ["abs", "renderScale"] {
                if let v = spec.field(boolKey), bool(v) == nil {
                    return "\(basePath).\(boolKey) must be a boolean"
                }
            }
            return nil
        }
        let ck = combineKey!
        for f in fields {
            if f.name != ck {
                return "\(basePath).\(f.name) is not allowed alongside '\(ck)'"
            }
        }
        guard let items = spec.field(ck)?.arrayValue, !items.isEmpty else {
            return "\(basePath).\(ck) must be a non-empty array of radius expressions"
        }
        for (i, item) in items.enumerated() {
            if let err = validateSamplingRadius(item, globals: globals, basePath: "\(basePath).\(ck).\(i)", depth: depth + 1) {
                return err
            }
        }
        return nil
    }

    private static func validateTilingDeclaration(_ definition: GraphValue) -> String? {
        let tiling = definition.field("tiling")
        let reason = definition.field("tilingReason")
        let radius = definition.field("samplingRadius")
        guard let tilingVal = tiling else {
            if reason != nil { return "tilingReason requires tiling: \"none\"" }
            if radius != nil { return "samplingRadius requires a tiling declaration" }
            return nil
        }
        guard let mode = tilingVal.stringValue, validTilingModes.contains(mode) else {
            return "tiling must be one of exact, overlap, none"
        }
        switch mode {
        case "exact":
            if reason != nil {
                return "tilingReason is only allowed when tiling is \"none\""
            }
            if let r = radius {
                guard case .number(let n) = r, n.isFinite, n == 0 else {
                    return "samplingRadius must be 0 or omitted when tiling is \"exact\""
                }
            }
        case "overlap":
            if reason != nil {
                return "tilingReason is only allowed when tiling is \"none\""
            }
            guard let r = radius else {
                return "samplingRadius is required when tiling is \"overlap\""
            }
            if let err = validateSamplingRadius(r, globals: definition.field("globals")) {
                return err
            }
        case "none":
            if !nonempty(reason) {
                return "tilingReason must be a non-empty string when tiling is \"none\""
            }
            if radius != nil {
                return "samplingRadius must be omitted when tiling is \"none\""
            }
        default:
            break
        }
        return nil
    }

    static func validateMetadata(_ definition: GraphValue) -> String? {
        guard definition.objectFields != nil else { return "expected a definition object" }
        // Only definitions declaring `format` enter Portable Effect v2 envelope admission;
        // legacy definitions without `format` pass regardless of any `version` field.
        if let format = definition.field("format") {
            guard format.stringValue == "noisemaker-portable-effect" else {
                return "unsupported Portable format"
            }
            guard let version = definition.field("version"),
                  case .number(let num) = version,
                  num.isFinite, num.rounded() == num, num == 2 else {
                return "unsupported Portable version (supported: 2)"
            }
        }
        if let tilingError = validateTilingDeclaration(definition) {
            return tilingError
        }
        if let loopLevel = definition.field("loopLevel") {
            guard let level = loopLevel.stringValue, validLoopLevels.contains(level) else {
                return "loopLevel must be one of noise, exact"
            }
        }
        if let starter = definition.field("starter"), bool(starter) == nil {
            return "starter must be boolean"
        }
        guard let passes = normalizedPasses(definition), !passes.isEmpty else {
            return "passes must be a nonempty array or pass map"
        }
        for pass in passes {
            guard pass.objectFields != nil, let program = pass.field("program")?.stringValue,
                  !program.isEmpty else {
                return "each pass must name a program"
            }
            for key in ["inputs", "outputs"] {
                guard let value = pass.field(key) else { continue }
                guard let entries = value.objectFields,
                      entries.allSatisfy({ nonempty($0.value) }) else {
                    return "pass \(key) must map names to nonempty texture references"
                }
            }
        }
        if let globals = definition.field("globals") {
            guard let entries = globals.objectFields,
                  entries.allSatisfy({ $0.value.objectFields != nil }) else {
                return "globals must contain parameter objects"
            }
            for entry in entries {
                let spec = entry.value
                guard let choices = spec.field("choices") else { continue }
                guard let values = choices.objectFields else {
                    return "choices for \(entry.name) must be an object"
                }
                let stringType = spec.field("type")?.stringValue == "string"
                for choice in values {
                    if case .null = choice.value { continue }
                    if stringType {
                        if choice.value.stringValue == nil {
                            return "choices for \(entry.name) must map names to strings or null"
                        }
                    } else if !finiteNumber(choice.value) {
                        return "choices for \(entry.name) must map names to numbers or null"
                    }
                }
            }
        }
        if definition.field("paramAliases") != nil {
            return "paramAliases is no longer supported"
        }
        return nil
    }

    static func validateShaders(passes: [GraphValue], shaders: GraphValue) -> String? {
        guard shaders.objectFields != nil else { return "loaded shaders are required" }
        var hasGLSL = false
        var hasWGSL = false
        for pass in passes {
            guard let program = pass.field("program")?.stringValue,
                  let shader = shaders.field(program), shader.objectFields != nil else {
                return "missing shader source for Portable pass"
            }
            let glsl = nonempty(shader.field("glsl"))
            let wgsl = nonempty(shader.field("wgsl"))
            if !glsl && !wgsl { return "missing shader source for \(program)" }
            hasGLSL = hasGLSL || glsl
            hasWGSL = hasWGSL || wgsl
        }
        for pass in passes {
            guard let program = pass.field("program")?.stringValue,
                  let shader = shaders.field(program) else { continue }
            if hasGLSL && !nonempty(shader.field("glsl")) {
                return "missing glsl shader source for \(program)"
            }
            if hasWGSL && !nonempty(shader.field("wgsl")) {
                return "missing wgsl shader source for \(program)"
            }
        }
        return nil
    }

    private static func bool(_ value: GraphValue) -> Bool? {
        guard case .bool(let result) = value else { return nil }
        return result
    }

    private static func finiteNumber(_ value: GraphValue) -> Bool {
        guard case .number(let result) = value else { return false }
        return result.isFinite
    }

    private static func nonempty(_ value: GraphValue?) -> Bool {
        guard let text = value?.stringValue else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
