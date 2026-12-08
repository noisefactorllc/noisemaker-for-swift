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

    private static let validTilingModes: Set<String> = ["exact", "approximate", "none"]
    private static let validLoopLevels: Set<String> = ["exact", "approximate", "none", "fixed", "non-looping"]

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
        if let tiling = definition.field("tiling") {
            guard let mode = tiling.stringValue, validTilingModes.contains(mode) else {
                return "tiling must be one of exact, approximate, none"
            }
        }
        if let loopLevel = definition.field("loopLevel") {
            guard let level = loopLevel.stringValue, validLoopLevels.contains(level) else {
                return "loopLevel must be a valid loop level"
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
