import Foundation

/// Converts the validated logical chain into source-ordered GPU passes.
public enum NoisemakerExpander {
    public static func expand(_ validated: ParserValue, registry: EffectRegistry) throws -> GraphValue {
        let compilation = try GraphValue.decode(validated.taggedValue())
        var expander = Expander(registry: registry)
        return try expander.expand(compilation)
    }

    private struct Expander {
        struct VolumeWriter {
            let param: String
            let value: GraphValue
        }

        struct VolumeRead {
            let surface: String
            let writer: VolumeWriter?
        }

        let registry: EffectRegistry
        var passes: [GraphValue] = []
        var programs = OrderedObject()
        var textureSpecs = OrderedObject()
        var textureMap: [String: String] = [:]
        var writtenVolumes: [String: VolumeWriter] = [:]
        var readVolumes: [String: VolumeRead] = [:]
        var readVolumeOrder: [String] = []
        var exportedTextures: [String: String] = [:]
        var exportedTextureOrder: [String] = []
        var elementKeys = OrderedObject()
        var stepStateKeys = OrderedObject()
        var cooperatingBindings: [GraphValue] = []
        var mediaSteps: [GraphValue] = []
        var mediaStepIds: Set<String> = []
        var lastWrittenSurface: String? = nil
        var errors: [String] = []
        var legacy1x: Bool = false

        mutating func expand(_ compilation: GraphValue) throws -> GraphValue {
            guard let plans = compilation.field("plans")?.arrayValue else {
                throw CompilerIncomplete(stage: "expander", detail: "missing validated plans")
            }
            if let version = compilation.field("shaders")?.stringValue,
               version.range(of: #"^1(?:\.(?:0|[1-9][0-9]*)){0,2}$"#, options: .regularExpression) != nil {
                legacy1x = true
            }
            for (planIndex, plan) in plans.enumerated() {
                try expandPlan(plan, index: planIndex)
            }
            resolveVolumeHandoffs()
            let surface = compilation.field("render")?.stringValue ?? lastWrittenSurface
            guard surface != nil || !errors.isEmpty else {
                throw CompilerIncomplete(stage: "expander", detail: "missing render surface")
            }
            return .object([
                GraphField(name: "passes", value: .array(passes)),
                GraphField(name: "errors", value: .array(errors.map {
                    .object([GraphField(name: "message", value: .string($0))])
                })),
                GraphField(name: "programs", value: programs.value),
                GraphField(name: "textureSpecs", value: textureSpecs.value),
                GraphField(name: "renderSurface", value: surface.map { .string($0) } ?? .null),
                GraphField(name: "mediaSteps", value: .array(mediaSteps)),
                GraphField(name: "elementKeys", value: elementKeys.value),
                GraphField(name: "stepStateKeys", value: stepStateKeys.value),
                GraphField(name: "cooperatingBindings", value: .array(cooperatingBindings))
            ])
        }

        private mutating func expandPlan(_ plan: GraphValue, index: Int) throws {
            // Branch, Break, Continue and Return plans have no chain. The parser
            // and validator accept them, but the runtime does not execute them.
            guard let steps = plan.field("chain")?.arrayValue else {
                let type = plan.field("type")?.stringValue ?? "unknown"
                let keyword = ["Branch": "if", "Break": "break", "Continue": "continue",
                               "Return": "return"][type] ?? type
                errors.append("The runtime does not yet execute control flow ('\(keyword)')")
                return
            }
            let write = plan.field("write")
            let writeName = write?.field("name")?.stringValue
            let writeKind = write?.field("kind")?.stringValue
            let volumeSizeParam = "volumeSize_chain_\(index)"
            var currentVolumeSizeParam = volumeSizeParam
            var currentInput: String? = nil
            var currentInput3d: String? = nil
            var currentInputGeo: String? = nil
            var currentInputXyz: String? = nil
            var currentInputVel: String? = nil
            var currentInputRgba: String? = nil
            var particleID: String? = nil
            var currentParticleHeightTex: String? = nil
            var currentParticleDiffuseTex: String? = nil
            var currentParticleFieldActive: Double = 0
            var currentParticleDiffuseActive: Double = 0
            var lastInlineWrite: String? = nil
            var pipelineUniforms = OrderedObject()
            let chainScope = "chain_\(index)"
            let owners = legacy1x ? [:] : groupOwners(steps)
            var particleOwner: StepState?
            // Private-state scoping of the chain: under legacy 1.x, a global_ texture
            // that only one effect names is private; under 2.x, sharing requires declared
            // cooperatingGroups or a particle pipeline.
            let globalTextureUsers = legacy1x ? collectGlobalTextureUsers(steps: steps) : [:]
            var seenEffects: Set<String> = []
            var seenPrivateGlobals: [String: String] = [:]
            var sizeParamOwners: [String: String] = [:]
            for (stepIndex, step) in steps.enumerated() {
                guard let op = step.field("op")?.stringValue,
                      let number = step.field("temp")?.numberValue,
                      let temp = Int(exactly: number), temp >= 0,
                      let arguments = step.field("args")?.objectFields else {
                    throw CompilerIncomplete(stage: "expander", detail: "malformed logical step")
                }
                let nodeID = "node_\(temp)"
                if step.field("builtin")?.boolValue == true {
                    switch op {
                    case "_read":
                        guard let name = step.field("args")?.field("tex")?.field("name")?.stringValue else {
                            throw CompilerIncomplete(stage: "expander", detail: "invalid read surface")
                        }
                        currentInput = "global_\(name)"
                        textureMap["\(nodeID)_out"] = currentInput
                    case "_read3d":
                        let tex3d = step.field("args")?.field("tex3d")
                        let geo = step.field("args")?.field("geo")
                        if let tex3d, !tex3d.isNull && !tex3d.isUndefined {
                            if tex3d.field("kind")?.stringValue == "vol" || tex3d.field("type")?.stringValue == "VolRef",
                               let name = tex3d.field("name")?.stringValue {
                                currentInput3d = "global_\(name)"
                            } else {
                                currentInput3d = tex3d.field("name")?.stringValue ?? tex3d.stringValue
                            }
                        }
                        if let geo, !geo.isNull && !geo.isUndefined {
                            if geo.field("kind")?.stringValue == "geo" || geo.field("type")?.stringValue == "GeoRef",
                               let name = geo.field("name")?.stringValue {
                                currentInputGeo = "global_\(name)"
                            } else {
                                currentInputGeo = geo.field("name")?.stringValue ?? geo.stringValue
                            }
                        }
                        if let currentInput3d {
                            let volume = writtenVolumes[currentInput3d]
                            currentVolumeSizeParam = volumeSizeParam
                            if readVolumes[volumeSizeParam] == nil {
                                readVolumeOrder.append(volumeSizeParam)
                            }
                            readVolumes[volumeSizeParam] = VolumeRead(surface: currentInput3d, writer: volume)
                            let resolvedSize = volume?.value ?? .number(64)
                            pipelineUniforms["volumeSize"] = resolvedSize
                            pipelineUniforms[volumeSizeParam] = resolvedSize
                            textureMap["\(nodeID)_out3d"] = currentInput3d
                        }
                        if let currentInputGeo {
                            textureMap["\(nodeID)_outGeo"] = currentInputGeo
                        }
                    case "_write":
                        guard let name = step.field("args")?.field("tex")?.field("name")?.stringValue,
                              let source = currentInput else {
                            throw CompilerIncomplete(stage: "expander", detail: "invalid write surface")
                        }
                        if name != "none" {
                            let target = "global_\(name)"
                            if source != target {
                                passes.append(blitPass(id: "\(nodeID)_write_blit", source: source,
                                                       target: target, nodeID: nodeID, stepIndex: temp))
                                programs["blit"] = registry.blitProgram
                                lastWrittenSurface = name
                                lastInlineWrite = name
                            }
                        }
                        textureMap["\(nodeID)_out"] = source
                    case "_write3d":
                        let tex3d = step.field("args")?.field("tex3d")
                        let geo = step.field("args")?.field("geo")
                        if let tex3dName = tex3d?.field("name")?.stringValue, tex3dName != "none",
                           let source3d = currentInput3d {
                            let targetVol = "global_\(tex3dName)"
                            if exportedTextures[targetVol] == nil {
                                exportedTextureOrder.append(targetVol)
                            }
                            exportedTextures[targetVol] = source3d
                            if let spec = textureSpecs[source3d] {
                                textureSpecs[targetVol] = spec
                            }
                            if let volSize = pipelineUniforms["volumeSize"], !volSize.isUndefined {
                                writtenVolumes[targetVol] = VolumeWriter(param: currentVolumeSizeParam, value: volSize)
                            }
                            if source3d != targetVol {
                                passes.append(blitPass(id: "\(nodeID)_write3d_vol_blit", source: source3d,
                                                       target: targetVol, nodeID: nodeID, stepIndex: temp))
                                programs["blit"] = registry.blitProgram
                            }
                        }
                        if let geoName = geo?.field("name")?.stringValue, geoName != "none",
                           let sourceGeo = currentInputGeo {
                            let targetGeo = "global_\(geoName)"
                            if exportedTextures[targetGeo] == nil {
                                exportedTextureOrder.append(targetGeo)
                            }
                            exportedTextures[targetGeo] = sourceGeo
                            if let spec = textureSpecs[sourceGeo] {
                                textureSpecs[targetGeo] = spec
                            }
                            if sourceGeo != targetGeo {
                                passes.append(blitPass(id: "\(nodeID)_write3d_geo_blit", source: sourceGeo,
                                                       target: targetGeo, nodeID: nodeID, stepIndex: temp))
                                programs["blit"] = registry.blitProgram
                            }
                        }
                        if let currentInput { textureMap["\(nodeID)_out"] = currentInput }
                        if let currentInput3d { textureMap["\(nodeID)_out3d"] = currentInput3d }
                        if let currentInputGeo { textureMap["\(nodeID)_outGeo"] = currentInputGeo }
                    case "_subchain_begin", "_subchain_end":
                        if let currentInput { textureMap["\(nodeID)_out"] = currentInput }
                        if let currentInput3d { textureMap["\(nodeID)_out3d"] = currentInput3d }
                        if let currentInputGeo { textureMap["\(nodeID)_outGeo"] = currentInputGeo }
                        if let currentInputXyz { textureMap["\(nodeID)_outXyz"] = currentInputXyz }
                        if let currentInputVel { textureMap["\(nodeID)_outVel"] = currentInputVel }
                        if let currentInputRgba { textureMap["\(nodeID)_outRgba"] = currentInputRgba }
                    default:
                        throw CompilerIncomplete(stage: "expander", detail: "builtin \(op)")
                    }
                    continue
                }
                lastInlineWrite = nil
                if step.field("args")?.field("_skip")?.boolValue == true {
                    textureMap["\(nodeID)_out"] = currentInput
                    continue
                }
                guard let effect = registry.effect(key: op) else {
                    throw CompilerIncomplete(stage: "expander", detail: "missing effect \(op)")
                }
                let definition = effect.definition
                let scope = chainScope
                let stateKey = elementStateKey(step: step, op: op)
                let record = StepState(step: step, key: stateKey)
                let isInlineStarter = !legacy1x && step.field("inlineStarter")?.boolValue == true
                let createsParticleTextures = definition.field("textures")?.field("global_xyz")
                    .map { !$0.isUndefined } ?? false
                if createsParticleTextures {
                    particleOwner = record
                    particleID = stateKey ?? nodeID
                    currentInputXyz = nil
                    currentInputVel = nil
                    currentInputRgba = nil
                }
                // Preserve legacy IDs for the first instance. Repeated private state
                // gets a node suffix; cooperating effects retain the shared group scope.
                let instanceScope = stateKey ?? (seenEffects.contains(effect.key) ? "\(scope)_\(nodeID)" : scope)
                seenEffects.insert(effect.key)
                var ownedTextures = Set((definition.field("textures")?.objectFields ?? []).map(\.name))
                ownedTextures.formUnion((definition.field("textures3d")?.objectFields ?? []).map(\.name))
                for pass in definition.field("passes")?.arrayValue ?? [] {
                    for output in pass.field("outputs")?.objectFields ?? [] {
                        if let value = output.value.stringValue { ownedTextures.insert(value) }
                    }
                }
                var privateGlobalScopes: [String: String] = [:]
                if !legacy1x {
                    for texName in ownedTextures where texName.hasPrefix("global_") {
                        if cooperatingGroupResource(effect: effect, texName: texName) != nil { continue }
                        if let stateKey {
                            privateGlobalScopes[texName] = stateKey
                        } else if let owner = seenPrivateGlobals[texName], owner != nodeID {
                            privateGlobalScopes[texName] = "\(scope)_\(nodeID)"
                        } else {
                            seenPrivateGlobals[texName] = nodeID
                            privateGlobalScopes[texName] = scope
                        }
                    }
                }
                var inlineBoundInputs: [String: String] = [:]
                var inlineBoundVolume = false
                var inlineBoundGeo = false
                if isInlineStarter, let from = step.field("from")?.numberValue,
                   let fromInt = Int(exactly: from), fromInt >= 0 {
                    let prevNodeId = "node_\(fromInt)"
                    let upstream2d = textureMap["\(prevNodeId)_out"] ?? currentInput
                    let upstream3d = textureMap["\(prevNodeId)_out3d"] ?? currentInput3d
                    let upstreamGeo = textureMap["\(prevNodeId)_outGeo"] ?? currentInputGeo
                    let authoredSet = Set((step.field("authoredInputs")?.arrayValue ?? []).compactMap(\.stringValue))
                    var bound2d = false
                    for global in definition.field("globals")?.objectFields ?? [] {
                        if authoredSet.contains(global.name) { continue }
                        let globalType = global.value.field("type")?.stringValue
                        if globalType == "surface", !bound2d, let upstream2d {
                            inlineBoundInputs[global.name] = upstream2d
                            bound2d = true
                        } else if globalType == "volume", !inlineBoundVolume, let upstream3d {
                            inlineBoundInputs[global.name] = upstream3d
                            inlineBoundVolume = true
                        } else if globalType == "geometry", !inlineBoundGeo, let upstreamGeo {
                            inlineBoundInputs[global.name] = upstreamGeo
                            inlineBoundGeo = true
                        }
                    }
                }
                if createsParticleTextures {
                    currentParticleHeightTex = nil
                    currentParticleDiffuseTex = nil
                    currentParticleFieldActive = 0
                    currentParticleDiffuseActive = 0
                    pipelineUniforms["fieldActive"] = nil
                    pipelineUniforms["diffuseActive"] = nil
                    func resolveEmitterSurface(_ paramName: String) -> String? {
                        if let inlineTex = inlineBoundInputs[paramName] { return inlineTex }
                        guard let arg = arguments.first(where: { $0.name == paramName })?.value else { return nil }
                        return resolveSurfaceArgValue(arg, currentInput: currentInput)
                    }
                    if let hTex = resolveEmitterSurface("heightTex") {
                        currentParticleHeightTex = hTex
                        currentParticleFieldActive = 1
                    }
                    if let dTex = resolveEmitterSurface("diffuseTex") {
                        currentParticleDiffuseTex = dTex
                        currentParticleDiffuseActive = 1
                    }
                }
                let declaresVolumeSize = definition.field("globals")?.field("volumeSize") != nil
                let inheritsVolumeSize = currentInput3d != nil && !isInlineStarter && pipelineUniforms["volumeSize"] != nil
                let ownsVolumeSize = declaresVolumeSize && !inheritsVolumeSize
                let inheritsStateSize = particleID != nil && !createsParticleTextures && pipelineUniforms["stateSize"] != nil
                var stepVolumeSizeParam = currentVolumeSizeParam
                if ownsVolumeSize {
                    if let stateKey {
                        stepVolumeSizeParam = "volumeSize_\(stateKey)"
                    } else {
                        stepVolumeSizeParam = claimSizeParam(volumeSizeParam, isPrivate: true,
                                                             nodeID: nodeID, sizeParamOwners: &sizeParamOwners)
                    }
                    currentVolumeSizeParam = stepVolumeSizeParam
                }
                let context = ScopeContext(chainScope: scope, instanceScope: instanceScope,
                                           ownedTextures: ownedTextures,
                                           globalTextureUsers: globalTextureUsers,
                                           particleID: particleID, nodeID: nodeID,
                                           stateKey: stateKey,
                                           legacy1x: legacy1x,
                                           createsParticleTextures: createsParticleTextures,
                                           effect: effect,
                                           record: record, particleOwner: particleOwner,
                                           groupOwners: owners, ownsVolumeSize: ownsVolumeSize,
                                           privateGlobalScopes: privateGlobalScopes,
                                           volumeSizeParam: stepVolumeSizeParam)
                let defines = try compileDefines(definition: definition, arguments: arguments)
                let suffix = try defineSuffix(defines)
                try collectPrograms(definition: definition, nodeID: nodeID, suffix: suffix, defines: defines)
                let scopedParams = try collectTextures(definition: definition,
                                                       context: context,
                                                       sizeParamOwners: &sizeParamOwners)
                if let from = step.field("from")?.numberValue {
                    guard let index = Int(exactly: from), index >= 0 else {
                        throw CompilerIncomplete(stage: "expander", detail: "invalid input step index")
                    }
                    currentInput = textureMap["node_\(index)_out"]
                }
                let stepColorModeUniforms = try updatePipelineUniforms(
                                           definition: definition, step: step, arguments: arguments,
                                           inlineBoundInputs: inlineBoundInputs,
                                           ownsVolumeSize: ownsVolumeSize,
                                           inheritsVolumeSize: inheritsVolumeSize,
                                           createsParticleTextures: createsParticleTextures,
                                           particleID: particleID,
                                           currentParticleFieldActive: currentParticleFieldActive,
                                           currentParticleDiffuseActive: currentParticleDiffuseActive,
                                           inheritsStateSize: inheritsStateSize,
                                           pipelineUniforms: &pipelineUniforms)
                guard let effectPasses = definition.field("passes")?.arrayValue else {
                    throw CompilerIncomplete(stage: "expander", detail: "effect \(op) has no passes")
                }
                for (passIndex, passDefinition) in effectPasses.enumerated() {
                    let pass = try expandPass(passDefinition, effect: effect, step: step, nodeID: nodeID,
                                              temp: temp, passIndex: passIndex,
                                              currentInput: currentInput,
                                              arguments: arguments,
                                              inlineBoundInputs: inlineBoundInputs,
                                              currentInput3d: currentInput3d,
                                              currentInputGeo: currentInputGeo,
                                              currentInputXyz: currentInputXyz,
                                              currentInputVel: currentInputVel,
                                              currentInputRgba: currentInputRgba,
                                              particleID: particleID,
                                              currentParticleHeightTex: currentParticleHeightTex,
                                              currentParticleDiffuseTex: currentParticleDiffuseTex,
                                              stepColorModeUniforms: stepColorModeUniforms,
                                              inheritsVolumeSize: inheritsVolumeSize,
                                              inheritsStateSize: inheritsStateSize,
                                              pipelineUniforms: &pipelineUniforms,
                                              context: context, defineSuffix: suffix,
                                              scopedParams: scopedParams,
                                              isLastStep: stepIndex == steps.count - 1,
                                              isLastPass: passIndex == effectPasses.count - 1,
                                              writeName: writeName, writeKind: writeKind,
                                              effectName: op)
                    passes.append(pass)
                }
                if isInlineStarter {
                    if !inlineBoundVolume && definition.field("outputTex3d") == nil && textureMap["\(nodeID)_out3d"] == nil {
                        currentInput3d = nil
                    }
                    if !inlineBoundGeo && definition.field("outputGeo") == nil {
                        currentInputGeo = nil
                    }
                    if !createsParticleTextures && definition.field("outputXyz") == nil && textureMap["\(nodeID)_outXyz"] == nil &&
                       cooperatingGroupResource(effect: effect, texName: "global_xyz") == nil {
                        currentInputXyz = nil
                        currentInputVel = nil
                        currentInputRgba = nil
                        particleID = nil
                        currentParticleHeightTex = nil
                        currentParticleDiffuseTex = nil
                        currentParticleFieldActive = 0
                        currentParticleDiffuseActive = 0
                    }
                }
                currentInput = textureMap["\(nodeID)_out"]
                if currentInput == nil, let outputName = definition.field("outputTex")?.stringValue {
                    if outputName == "inputTex", let from = step.field("from")?.numberValue {
                        guard let index = Int(exactly: from), index >= 0 else {
                            throw CompilerIncomplete(stage: "expander", detail: "invalid input step index")
                        }
                        currentInput = textureMap["node_\(index)_out"]
                    } else if outputName.hasPrefix("global_") {
                        currentInput = scopeTexture(outputName, context: context)
                    } else {
                        currentInput = "\(context.stateKey ?? nodeID)_\(outputName)"
                    }
                    textureMap["\(nodeID)_out"] = currentInput
                }
                if let output = definition.field("outputTex3d")?.stringValue {
                    if output != "inputTex3d" { currentInput3d = output.hasPrefix("global_")
                        ? scopeTexture(output, context: context) : "\(context.stateKey ?? nodeID)_\(output)" }
                    textureMap["\(nodeID)_out3d"] = currentInput3d
                }
                if let output = definition.field("outputGeo")?.stringValue {
                    if output != "inputGeo" { currentInputGeo = output.hasPrefix("global_")
                        ? scopeTexture(output, context: context) : "\(context.stateKey ?? nodeID)_\(output)" }
                    textureMap["\(nodeID)_outGeo"] = currentInputGeo
                }
                for (property, suffix) in [("outputXyz", "Xyz"), ("outputVel", "Vel"),
                                           ("outputRgba", "Rgba")] {
                    guard let output = definition.field(property)?.stringValue else { continue }
                    let existing: String?
                    switch suffix {
                    case "Xyz": existing = currentInputXyz
                    case "Vel": existing = currentInputVel
                    default: existing = currentInputRgba
                    }
                    let resolved = output == "input\(suffix)" ? existing
                        : scopeTexture(output, context: context)
                    textureMap["\(nodeID)_out\(suffix)"] = resolved
                    switch suffix {
                    case "Xyz": currentInputXyz = resolved
                    case "Vel": currentInputVel = resolved
                    default: currentInputRgba = resolved
                    }
                }
                finishState(record, op: op, temp: temp)
            }
            if let writeName, let source = currentInput {
                lastWrittenSurface = writeName
                if lastInlineWrite != writeName {
                    let target = "global_\(writeName)"
                    if source != target {
                        passes.append(blitPass(id: "final_blit_\(writeName)", source: source,
                                               target: target, nodeID: nil, stepIndex: nil))
                    }
                }
            }
        }

        private mutating func resolveVolumeHandoffs() {
            func resolveVolume(_ param: String, visited: Set<String> = []) -> VolumeWriter? {
                if visited.contains(param) { return nil }
                var nextVisited = visited
                nextVisited.insert(param)
                let read = readVolumes[param]
                let writer = read?.writer ?? read.flatMap { writtenVolumes[$0.surface] }
                guard let writer, writer.param != param else { return nil }
                return resolveVolume(writer.param, visited: nextVisited) ?? writer
            }

            var resolvedVolumes: [String: VolumeWriter] = [:]
            var resolvedOrder: [String] = []
            for param in readVolumeOrder {
                if let source = resolveVolume(param) {
                    resolvedVolumes[param] = source
                    resolvedOrder.append(param)
                }
            }

            @discardableResult
            func resolveExport(_ id: String, visited: Set<String> = []) -> GraphValue? {
                if visited.contains(id) { return textureSpecs[id] }
                var nextVisited = visited
                nextVisited.insert(id)
                guard let source = exportedTextures[id], source != id else { return textureSpecs[id] }
                if let spec = resolveExport(source, visited: nextVisited) {
                    textureSpecs[id] = spec
                }
                return textureSpecs[id]
            }

            for id in exportedTextureOrder {
                resolveExport(id)
            }

            if !resolvedVolumes.isEmpty {
                for field in textureSpecs.fields {
                    var spec = OrderedObject(field.value)
                    var changed = false
                    for axis in ["width", "height", "depth"] {
                        if let dimension = spec[axis],
                           let param = dimension.field("param")?.stringValue,
                           let source = resolvedVolumes[param] {
                            var updated = OrderedObject(dimension)
                            updated["param"] = .string(source.param)
                            spec[axis] = updated.value
                            changed = true
                        }
                    }
                    if changed {
                        textureSpecs[field.name] = spec.value
                    }
                }
                for passIndex in passes.indices {
                    var passObj = OrderedObject(passes[passIndex])
                    guard let uniformsValue = passObj["uniforms"] else { continue }
                    var uniformsObj = OrderedObject(uniformsValue)
                    var changed = false
                    var scopedObj = passObj["scopedParams"].map { OrderedObject($0) }
                    for param in resolvedOrder {
                        guard let source = resolvedVolumes[param], uniformsObj[param] != nil else { continue }
                        uniformsObj[param] = nil
                        uniformsObj[source.param] = source.value
                        uniformsObj["volumeSize"] = source.value
                        if scopedObj?["volumeSize"]?.stringValue == param {
                            scopedObj?["volumeSize"] = .string(source.param)
                        }
                        changed = true
                    }
                    if changed {
                        passObj["uniforms"] = uniformsObj.value
                        if let scopedObj { passObj["scopedParams"] = scopedObj.value }
                        passes[passIndex] = passObj.value
                    }
                }
            }
        }

        private func blitPass(id: String, source: String, target: String,
                              nodeID: String?, stepIndex: Int?) -> GraphValue {
            var fields: [GraphField] = [
                GraphField(name: "id", value: .string(id)),
                GraphField(name: "program", value: .string("blit")),
                GraphField(name: "type", value: .string("render")),
                GraphField(name: "inputs", value: .object([GraphField(name: "src", value: .string(source))])),
                GraphField(name: "outputs", value: .object([GraphField(name: "color", value: .string(target))])),
                GraphField(name: "uniforms", value: .object([]))
            ]
            if let nodeID { fields.append(GraphField(name: "nodeId", value: .string(nodeID))) }
            if let stepIndex { fields.append(GraphField(name: "stepIndex", value: .number(Double(stepIndex)))) }
            return .object(fields)
        }

        private func compileDefines(definition: GraphValue, arguments: [GraphField]) throws -> OrderedObject {
            var defines = OrderedObject()
            let globals = definition.field("globals")?.objectFields ?? []
            for global in globals.sorted(by: { $0.name < $1.name }) {
                guard let define = global.value.field("define")?.stringValue else { continue }
                var value = arguments.first(where: { $0.name == global.name })?.value
                    ?? global.value.field("default") ?? .undefined
                if let inner = value.field("value") { value = inner }
                guard !value.isUndefined && !value.isNull else { continue }
                if global.value.field("type")?.stringValue == "member", let path = value.stringValue {
                    guard let resolved = resolveEnum(path) else {
                        throw CompilerIncomplete(stage: "expander", detail: "unresolved define enum \(path)")
                    }
                    value = resolved
                }
                defines[define] = value
            }
            return defines
        }

        private func defineSuffix(_ defines: OrderedObject) throws -> String {
            var suffix = ""
            for field in defines.fields {
                suffix += "__\(field.name)_\(try jsString(field.value))"
            }
            return suffix
        }

        private func jsString(_ value: GraphValue) throws -> String {
            if let string = value.stringValue { return string }
            if let boolean = value.boolValue { return boolean ? "true" : "false" }
            if let number = value.numberValue {
                return NoisemakerCompiler.formatJSNumber(number)
            }
            throw CompilerIncomplete(stage: "expander", detail: "non-scalar compile-time define")
        }

        private mutating func collectPrograms(definition: GraphValue, nodeID: String,
                                              suffix: String, defines: OrderedObject) throws {
            for shader in definition.field("shaders")?.objectFields ?? [] {
                let key = "\(nodeID)_\(shader.name)\(suffix)"
                if programs[key] != nil { continue }
                guard let fields = shader.value.objectFields else {
                    throw CompilerIncomplete(stage: "expander", detail: "shader \(key) lacks fields")
                }
                var program = OrderedObject(fields)
                let layout = definition.field("uniformLayouts")?.field(shader.name)
                    ?? definition.field("uniformLayout") ?? .undefined
                program["uniformLayout"] = layout
                program["defines"] = defines.value
                programs[key] = program.value
            }
        }

        // Capture the scope decisions as the expander resolves each binding.
        // The first use fixes the order in the compiler's exported state map.
        private final class StepState {
            let step: GraphValue
            let key: String?
            let identity: GraphValue
            var state = OrderedObject()
            var keyedState = OrderedObject()
            var shared = OrderedObject()

            init(step: GraphValue, key: String?) {
                self.step = step
                self.key = key
                identity = key == nil ? .null : step.field("args")?.field("_id") ?? .null
            }

            func record(_ name: String, _ scoped: String, owned: Bool = true) {
                if owned { state[name] = .string(scoped) }
                if let key, scoped.contains(key) { keyedState[name] = .string(scoped) }
            }

            func bind(_ name: String, _ scoped: String, group: String, role: String,
                      resourceRole: GraphValue, owner: StepState?) {
                guard shared[name] == nil else { return }
                shared[name] = .object([
                    GraphField(name: "step", value: step.field("temp") ?? .null),
                    GraphField(name: "op", value: step.field("op") ?? .null),
                    GraphField(name: "identity", value: identity),
                    GraphField(name: "group", value: .string(group)),
                    GraphField(name: "role", value: .string(role)),
                    GraphField(name: "resource", value: .string(name)),
                    GraphField(name: "resourceRole", value: resourceRole),
                    GraphField(name: "ownerStep", value: owner?.step.field("temp") ?? .null),
                    GraphField(name: "ownerOp", value: owner?.step.field("op") ?? .null),
                    GraphField(name: "ownerIdentity", value: owner?.identity ?? .null),
                    GraphField(name: "ownerKey", value: owner?.key.map(GraphValue.string) ?? .null),
                    GraphField(name: "key", value: .string(scoped))
                ])
            }
        }

        private mutating func finishState(_ record: StepState, op: String, temp: Int) {
            var entry = OrderedObject()
            entry["op"] = .string(op)
            if let key = record.key, let identity = record.identity.stringValue {
                elementKeys[identity] = .object([
                    GraphField(name: "op", value: .string(op)),
                    GraphField(name: "key", value: .string(key)),
                    GraphField(name: "state", value: record.keyedState.value)
                ])
            }
            entry["state"] = record.state.value
            if !record.shared.isEmpty {
                entry["shared"] = record.shared.value
                cooperatingBindings.append(contentsOf: record.shared.fields.map(\.value))
            }
            stepStateKeys[String(temp)] = entry.value
        }

        /// Scoping of one chain step: shared chain state, this step's private
        /// state, and the textures it owns.
        private struct ScopeContext {
            let chainScope: String
            let instanceScope: String
            let ownedTextures: Set<String>
            let globalTextureUsers: [String: Int]
            let particleID: String?
            let nodeID: String
            let stateKey: String?
            let legacy1x: Bool
            let createsParticleTextures: Bool
            let effect: CatalogEffect
            let record: StepState
            let particleOwner: StepState?
            let groupOwners: [String: StepState]
            let ownsVolumeSize: Bool
            let privateGlobalScopes: [String: String]
            let volumeSizeParam: String

            func isPrivateGlobal(_ texName: String) -> Bool {
                if legacy1x {
                    return ownedTextures.contains(texName) && globalTextureUsers[texName] == 1
                }
                return privateGlobalScopes[texName] != nil
            }
        }

        private func elementStateKey(step: GraphValue, op: String) -> String? {
            guard let id = step.field("args")?.field("_id")?.stringValue,
                  !id.isEmpty,
                  step.field("idDuplicate")?.boolValue != true else { return nil }
            return "id_\(id)@\(op)"
        }

        private struct CooperatingGroupEntry {
            let group: String
            let role: String
            let resources: Set<String>
        }

        private func effectiveCooperatingGroups(for effect: CatalogEffect) -> [CooperatingGroupEntry] {
            if let groups = effect.definition.field("cooperatingGroups")?.arrayValue {
                return groups.compactMap { entry -> CooperatingGroupEntry? in
                    guard let group = entry.field("group")?.stringValue,
                          let role = entry.field("role")?.stringValue else { return nil }
                    let names = Set((entry.field("resources")?.objectFields ?? []).map(\.name))
                    return CooperatingGroupEntry(group: group, role: role, resources: names)
                }
            }
            // Legacy 1.x fallback only for definitions predating v2 metadata in points/render.
            let def = effect.definition
            guard def.field("tiling") == nil,
                  def.field("loopLevel") == nil,
                  def.field("format") == nil,
                  effect.namespace == "points" || effect.namespace == "render" else {
                return []
            }
            var refs: Set<String> = []
            var written: Set<String> = []
            for tex in def.field("textures")?.objectFields ?? [] where tex.name.hasPrefix("global_") {
                refs.insert(tex.name)
                written.insert(tex.name)
            }
            for tex in def.field("textures3d")?.objectFields ?? [] where tex.name.hasPrefix("global_") {
                refs.insert(tex.name)
                written.insert(tex.name)
            }
            for key in ["outputTex", "outputTex3d", "outputGeo", "outputXyz", "outputVel", "outputRgba"] {
                if let name = def.field(key)?.stringValue, name.hasPrefix("global_") {
                    refs.insert(name)
                }
            }
            for pass in def.field("passes")?.arrayValue ?? [] {
                for mapping in pass.field("inputs")?.objectFields ?? [] {
                    if let name = mapping.value.stringValue, name.hasPrefix("global_") {
                        refs.insert(name)
                    }
                }
                for mapping in pass.field("outputs")?.objectFields ?? [] {
                    if let name = mapping.value.stringValue, name.hasPrefix("global_") {
                        refs.insert(name)
                        written.insert(name)
                    }
                }
            }
            var entries: [CooperatingGroupEntry] = []
            let particleNames: Set<String> = ["global_xyz", "global_vel", "global_rgba"]
            let matchedParticles = refs.intersection(particleNames)
            if !matchedParticles.isEmpty {
                let ownsXyz = def.field("textures")?.field("global_xyz").map { !$0.isUndefined } ?? false
                let role: String
                if ownsXyz { role = "owner" }
                else if !written.isDisjoint(with: particleNames) { role = "writer" }
                else { role = "reader" }
                entries.append(CooperatingGroupEntry(group: "particles", role: role, resources: matchedParticles))
            }
            if refs.contains("global_accum") {
                let role = written.contains("global_accum") ? "owner" : "reader"
                entries.append(CooperatingGroupEntry(group: "loop", role: role, resources: ["global_accum"]))
            }
            var meshResources: Set<String> = []
            for name in refs {
                guard let match = name.range(of: #"^global_mesh([0-7])_(positions|normals)$"#, options: .regularExpression),
                      match == name.startIndex..<name.endIndex else { continue }
                meshResources.insert(name)
            }
            if !meshResources.isEmpty {
                let isHostFilled = truthyInherit(def.field("externalMesh"))
                entries.append(CooperatingGroupEntry(
                    group: "mesh",
                    role: isHostFilled ? "host-filled" : "reader",
                    resources: meshResources
                ))
            }
            return entries
        }

        private func cooperatingGroupResource(effect: CatalogEffect, texName: String) -> (group: String, role: String)? {
            for entry in effectiveCooperatingGroups(for: effect) {
                if entry.resources.contains(texName) {
                    return (entry.group, entry.role)
                }
            }
            return nil
        }

        private static let ownerRoles: Set<String> = ["owner", "writer", "host-filled"]

        private func groupOwners(_ steps: [GraphValue]) -> [String: StepState] {
            var owners: [String: StepState] = [:]
            for step in steps {
                guard step.field("builtin")?.boolValue != true,
                      step.field("args")?.field("_skip")?.boolValue != true,
                      let op = step.field("op")?.stringValue,
                      let effect = registry.effect(key: op) else { continue }
                for entry in effectiveCooperatingGroups(for: effect)
                    where entry.group != "particles" && owners[entry.group] == nil && Self.ownerRoles.contains(entry.role) {
                    owners[entry.group] = StepState(step: step, key: elementStateKey(step: step, op: op))
                }
            }
            return owners
        }

        /// Count the distinct chain effects that reference each global_ texture.
        private func collectGlobalTextureUsers(steps: [GraphValue]) -> [String: Int] {
            var seen: Set<String> = []
            var users: [String: Int] = [:]
            for step in steps {
                guard step.field("builtin")?.boolValue != true,
                      step.field("args")?.field("_skip")?.boolValue != true,
                      let op = step.field("op")?.stringValue,
                      let effect = registry.effect(key: op),
                      seen.insert(effect.key).inserted else { continue }
                let definition = effect.definition
                var refs: [String?] = (definition.field("textures")?.objectFields ?? [])
                    .map { Optional($0.name) }
                refs += (definition.field("textures3d")?.objectFields ?? []).map { Optional($0.name) }
                for global in definition.field("globals")?.objectFields ?? [] {
                    refs.append(global.value.field("default")?.stringValue)
                }
                for key in ["outputTex", "outputTex3d", "outputGeo", "outputXyz", "outputVel", "outputRgba"] {
                    refs.append(definition.field(key)?.stringValue)
                }
                for pass in definition.field("passes")?.arrayValue ?? [] {
                    for mapping in pass.field("inputs")?.objectFields ?? [] {
                        refs.append(mapping.value.stringValue)
                    }
                    for mapping in pass.field("outputs")?.objectFields ?? [] {
                        refs.append(mapping.value.stringValue)
                    }
                }
                for ref in Set(refs.compactMap({ $0 })).filter({ $0.hasPrefix("global_") }) {
                    users[ref, default: 0] += 1
                }
            }
            return users
        }

        /// The first node to size private state from a param keeps the legacy
        /// chain-scoped name; any other node, of the same or another effect, gets its own.
        private func claimSizeParam(_ scopedParam: String, isPrivate: Bool, nodeID: String,
                                    sizeParamOwners: inout [String: String]) -> String {
            let owner = sizeParamOwners[scopedParam]
            if owner == nil { sizeParamOwners[scopedParam] = nodeID }
            return isPrivate && owner != nil && owner != nodeID
                ? "\(scopedParam)_\(nodeID)" : scopedParam
        }

        private mutating func collectTextures(definition: GraphValue, context: ScopeContext,
                                              sizeParamOwners: inout [String: String]) throws -> OrderedObject {
            var scopedParams = OrderedObject()
            let nodeID = context.nodeID
            let chainScope = context.chainScope
            let particleID = context.particleID
            for texture in definition.field("textures")?.objectFields ?? [] {
                let key = scopeTexture(texture.name, context: context)
                guard texture.value.objectFields != nil else {
                    throw CompilerIncomplete(stage: "expander", detail: "texture \(key) has no spec")
                }
                var spec = OrderedObject(texture.value)
                for axis in ["width", "height"] {
                    if let dimension = spec[axis], let param = dimension.field("param")?.stringValue {
                        var scoped = OrderedObject(dimension)
                        let inheritsEmitterStateSize = param == "stateSize" && particleID != nil
                            && !context.createsParticleTextures
                        let particleTexture = texture.name.hasPrefix("global_")
                            && isSharedParticleTexture(texture.name, effect: context.effect, legacy1x: context.legacy1x)
                            && particleID != nil
                        let suffix = particleTexture ? particleID! : chainScope
                        let isPrivateTex = !texture.name.hasPrefix("global_")
                            || context.isPrivateGlobal(texture.name)
                        let scopedName: String
                        if param == "volumeSize" {
                            scopedName = context.volumeSizeParam
                        } else if inheritsEmitterStateSize {
                            scopedName = "\(param)_\(particleID!)"
                        } else if particleTexture || truthyInherit(dimension.field("inherit")) {
                            scopedName = "\(param)_\(suffix)"
                        } else if isPrivateTex, let stateKey = context.stateKey {
                            scopedName = "\(param)_\(stateKey)"
                        } else {
                            scopedName = claimSizeParam("\(param)_\(suffix)", isPrivate: isPrivateTex,
                                                        nodeID: nodeID, sizeParamOwners: &sizeParamOwners)
                        }
                        let owns = param == "volumeSize" ? context.ownsVolumeSize
                            : ((particleTexture || inheritsEmitterStateSize) ? context.createsParticleTextures : isPrivateTex)
                        context.record.record(param, scopedName, owned: owns)
                        scoped["param"] = .string(scopedName)
                        spec[axis] = scoped.value
                        // An inherited dimension reads the scope's value and never
                        // writes this effect's own value over it.
                        if !inheritsEmitterStateSize {
                            scopedParams[param] = .string(scopedName)
                        }
                    }
                    if let dimension = spec[axis], let param = dimension.field("screenDivide")?.stringValue {
                        var scoped = OrderedObject(dimension)
                        let scopedName: String
                        if isSharedParticleTexture(texture.name, effect: context.effect, legacy1x: context.legacy1x), let particleID {
                            scopedName = "\(param)_\(particleID)"
                        } else {
                            let isPrivateTex = !texture.name.hasPrefix("global_")
                                || context.isPrivateGlobal(texture.name)
                            if isPrivateTex, let stateKey = context.stateKey {
                                scopedName = "\(param)_\(stateKey)"
                            } else {
                                scopedName = claimSizeParam("\(param)_\(chainScope)", isPrivate: isPrivateTex,
                                                            nodeID: nodeID, sizeParamOwners: &sizeParamOwners)
                            }
                        }
                        let particle = isSharedParticleTexture(texture.name, effect: context.effect,
                                                               legacy1x: context.legacy1x) && particleID != nil
                        context.record.record(param, scopedName, owned: particle ? context.createsParticleTextures
                            : (!texture.name.hasPrefix("global_") || context.isPrivateGlobal(texture.name)))
                        scoped["screenDivide"] = .string(scopedName)
                        spec[axis] = scoped.value
                        scopedParams[param] = .string(scopedName)
                    }
                }
                textureSpecs[key] = spec.value
            }
            // Source expander appends authored 3D specs after 2D textures and
            // marks each with is3D. Keep this order for graph-stage parity.
            for texture in definition.field("textures3d")?.objectFields ?? [] {
                let key = scopeTexture(texture.name, context: context)
                guard texture.value.objectFields != nil else {
                    throw CompilerIncomplete(stage: "expander", detail: "texture \(key) has no spec")
                }
                var spec = OrderedObject(texture.value)
                spec["is3D"] = .bool(true)
                textureSpecs[key] = spec.value
            }
            return scopedParams
        }

        /// Legacy 1.x particle textures, including each behavior's global_<behavior>_base_color.
        private func isLegacyParticleTexture(_ name: String) -> Bool {
            name.range(of: #"^global_(xyz|vel|rgba|points_trail|life_data|[a-z]+_base_color)$"#,
                       options: .regularExpression) != nil
        }

        /// Under 2.x, only resources belonging to the effect's `particles` cooperating group
        /// share the emitter's particleID scope; private globals such as `global_flow_base_color`
        /// and `global_points_trail` stay isolated per instance.
        private func isSharedParticleTexture(_ name: String, effect: CatalogEffect, legacy1x: Bool) -> Bool {
            if legacy1x { return isLegacyParticleTexture(name) }
            return cooperatingGroupResource(effect: effect, texName: name)?.group == "particles"
        }

        private func truthyInherit(_ value: GraphValue?) -> Bool {
            switch value {
            case .none, .some(.undefined), .some(.null): return false
            case .some(.bool(let flag)): return flag
            case .some(.number(let number)): return number != 0 && !number.isNaN
            case .some(.string(let text)): return !text.isEmpty
            default: return true
            }
        }

        private func scopeTexture(_ name: String, context: ScopeContext) -> String {
            let record = context.record
            if !name.hasPrefix("global_") {
                let local = "\(context.stateKey ?? context.nodeID)_\(name)"
                record.record(name, local)
                return local
            }
            if context.legacy1x {
                let particle = isLegacyParticleTexture(name) && context.particleID != nil
                let scope = particle ? context.particleID! :
                    (context.isPrivateGlobal(name) ? context.instanceScope : context.chainScope)
                let resolved = "\(name)_\(scope)"
                record.record(name, resolved, owned: particle ? context.createsParticleTextures : context.isPrivateGlobal(name))
                return resolved
            }
            if let group = cooperatingGroupResource(effect: context.effect, texName: name) {
                let particles = group.group == "particles"
                let owner = particles ? context.particleOwner : context.groupOwners[group.group]
                let owns = particles ? group.role == "owner" || context.createsParticleTextures || owner == nil
                    : Self.ownerRoles.contains(group.role)
                let scope = (particles ? context.particleID : owner?.key) ?? context.chainScope
                let resolved = "\(name)_\(scope)"
                record.record(name, resolved, owned: owns)
                if !owns {
                    let declaration = context.effect.definition.field("cooperatingGroups")?.arrayValue?.first {
                        $0.field("group")?.stringValue == group.group && $0.field("resources")?.field(name) != nil
                    }
                    record.bind(name, resolved, group: group.group, role: group.role,
                                resourceRole: declaration?.field("resources")?.field(name) ?? .undefined, owner: owner)
                }
                return resolved
            }
            let scope = context.privateGlobalScopes[name] ?? context.stateKey ?? context.chainScope
            let resolved = "\(name)_\(scope)"
            record.record(name, resolved)
            return resolved
        }

        private func isParticleForwardedFlag(particleID: String?, globalName: String, uniformName: String) -> Bool {
            particleID != nil &&
                ((globalName == "heightTex" && uniformName == "fieldActive") ||
                 (globalName == "diffuseTex" && uniformName == "diffuseActive"))
        }

        private func isExplicitSurfaceArg(paramName: String, definition: GraphValue, step: GraphValue,
                                          arguments: [GraphField], inlineBoundInputs: [String: String]) -> Bool {
            if inlineBoundInputs[paramName] != nil { return true }
            guard let arg = arguments.first(where: { $0.name == paramName })?.value else { return false }
            let rawKw = step.field("rawKwargs")
            if rawKw?.field(paramName) != nil { return true }
            for alias in definition.field("paramAliases")?.objectFields ?? [] {
                if alias.value.stringValue == paramName, rawKw?.field(alias.name) != nil { return true }
            }
            let defVal = definition.field("globals")?.field(paramName)?.field("default")?.stringValue
            let argName = arg.stringValue ?? arg.field("name")?.stringValue
            if defVal == "none" { return argName != "none" }
            if defVal == "inputTex" || defVal == "inputColor" {
                let isPipelineDefault = (arg.stringValue == defVal) ||
                    (arg.field("kind")?.stringValue == "pipeline" && arg.field("name")?.stringValue == defVal)
                return !isPipelineDefault
            }
            return true
        }

        private func shouldInheritParticleSurface(paramName: String, particleID: String?,
                                                  createsParticleTextures: Bool, definition: GraphValue,
                                                  step: GraphValue, arguments: [GraphField],
                                                  inlineBoundInputs: [String: String]) -> Bool {
            guard particleID != nil, !createsParticleTextures else { return false }
            guard paramName == "heightTex" || paramName == "diffuseTex" else { return false }
            guard definition.field("globals")?.field(paramName)?.field("type")?.stringValue == "surface" else {
                return false
            }
            return !isExplicitSurfaceArg(paramName: paramName, definition: definition, step: step,
                                         arguments: arguments, inlineBoundInputs: inlineBoundInputs)
        }

        private func resolveSurfaceArgValue(_ arg: GraphValue, currentInput: String?) -> String? {
            if arg.isNull || arg.isUndefined { return nil }
            if let kind = arg.field("kind")?.stringValue {
                if kind == "temp",
                   let index = arg.field("index")?.numberValue,
                   let integer = Int(exactly: index), integer >= 0 {
                    return textureMap["node_\(integer)_out"]
                }
                if let name = arg.field("name")?.stringValue {
                    if kind == "pipeline" && (name == "inputTex" || name == "inputColor") {
                        return currentInput ?? name
                    }
                    if ["output", "source", "vol", "geo", "xyz", "vel", "rgba"].contains(kind) {
                        return name == "none" ? nil : "global_\(name)"
                    }
                }
                return nil
            }
            if let name = arg.stringValue {
                if name == "none" { return nil }
                return name.hasPrefix("global_") ? name : "global_\(name)"
            }
            return nil
        }

        private mutating func updatePipelineUniforms(definition: GraphValue, step: GraphValue,
                                                      arguments: [GraphField],
                                                      inlineBoundInputs: [String: String],
                                                      ownsVolumeSize: Bool,
                                                      inheritsVolumeSize: Bool,
                                                      createsParticleTextures: Bool,
                                                      particleID: String?,
                                                      currentParticleFieldActive: Double,
                                                      currentParticleDiffuseActive: Double,
                                                      inheritsStateSize: Bool,
                                                      pipelineUniforms: inout OrderedObject) throws -> OrderedObject {
            let globals = definition.field("globals")?.objectFields ?? []
            var stepColorModeUniforms = OrderedObject()
            for global in globals {
                let spec = global.value
                if let uniform = spec.field("uniform")?.stringValue,
                   let fallback = spec.field("default"), !fallback.isUndefined {
                    let resetOwnVolume = uniform == "volumeSize" && ownsVolumeSize
                    let resetOwnState = uniform == "stateSize" && createsParticleTextures
                    if resetOwnVolume || resetOwnState || pipelineUniforms[uniform] == nil {
                        pipelineUniforms[uniform] = try resolveDefault(fallback, spec: spec)
                    }
                }
                if spec.field("type")?.stringValue == "surface",
                   let mode = spec.field("colorModeUniform")?.stringValue {
                    if inlineBoundInputs[global.name] != nil {
                        stepColorModeUniforms[mode] = .number(1)
                        if !isParticleForwardedFlag(particleID: particleID, globalName: global.name, uniformName: mode) {
                            pipelineUniforms[mode] = .number(1)
                        }
                    } else if shouldInheritParticleSurface(paramName: global.name, particleID: particleID,
                                                           createsParticleTextures: createsParticleTextures,
                                                           definition: definition, step: step, arguments: arguments,
                                                           inlineBoundInputs: inlineBoundInputs) {
                        if global.name == "heightTex" && mode == "fieldActive" {
                            stepColorModeUniforms["fieldActive"] = .number(currentParticleFieldActive)
                        } else if global.name == "diffuseTex" && mode == "diffuseActive" {
                            stepColorModeUniforms["diffuseActive"] = .number(currentParticleDiffuseActive)
                        }
                    } else if !arguments.contains(where: { $0.name == global.name }) {
                        let activeVal: GraphValue = .number(spec.field("default")?.stringValue == "none" ? 0 : 1)
                        stepColorModeUniforms[mode] = activeVal
                        if !isParticleForwardedFlag(particleID: particleID, globalName: global.name, uniformName: mode) {
                            pipelineUniforms[mode] = activeVal
                        }
                    }
                }
            }
            var controlled: Set<String> = []
            for (inputName, _) in inlineBoundInputs {
                guard let spec = globals.first(where: { $0.name == inputName })?.value,
                      let mode = spec.field("colorModeUniform")?.stringValue else { continue }
                controlled.insert(mode)
            }
            for argument in arguments {
                if inlineBoundInputs[argument.name] != nil { continue }
                if shouldInheritParticleSurface(paramName: argument.name, particleID: particleID,
                                                createsParticleTextures: createsParticleTextures,
                                                definition: definition, step: step, arguments: arguments,
                                                inlineBoundInputs: inlineBoundInputs) {
                    if let spec = globals.first(where: { $0.name == argument.name })?.value,
                       let mode = spec.field("colorModeUniform")?.stringValue {
                        controlled.insert(mode)
                    }
                    continue
                }
                guard argument.value.field("kind")?.stringValue != nil,
                      let spec = globals.first(where: { $0.name == argument.name })?.value,
                      let mode = spec.field("colorModeUniform")?.stringValue else { continue }
                let activeVal: GraphValue = .number(argument.value.field("name")?.stringValue != "none" ? 1 : 0)
                stepColorModeUniforms[mode] = activeVal
                if !isParticleForwardedFlag(particleID: particleID, globalName: argument.name, uniformName: mode) {
                    pipelineUniforms[mode] = activeVal
                }
                controlled.insert(mode)
            }
            for argument in arguments {
                if argument.value.field("kind")?.stringValue != nil { continue }
                if argument.name == "_id" || argument.name == "_seed" { continue }
                let spec = globals.first(where: { $0.name == argument.name })?.value
                let uniform = spec?.field("uniform")?.stringValue ?? argument.name
                if controlled.contains(uniform) { continue }
                if uniform == "volumeSize" && inheritsVolumeSize { continue }
                if uniform == "stateSize" && inheritsStateSize { continue }
                let value = argument.value.field("value") ?? argument.value
                pipelineUniforms[uniform] = value
            }
            return stepColorModeUniforms
        }

        private func resolveDefault(_ value: GraphValue, spec: GraphValue) throws -> GraphValue {
            if spec.field("type")?.stringValue == "member", let path = value.stringValue {
                return resolveEnum(path) ?? value
            }
            return value
        }

        private func resolveEnum(_ path: String) -> GraphValue? {
            var value: GraphValue? = registry.stdEnumsGraph
            for part in path.split(separator: ".") { value = value?.field(String(part)) }
            return value?.field("value")
        }

        private mutating func expandPass(_ passDefinition: GraphValue, effect: CatalogEffect,
                                         step: GraphValue,
                                         nodeID: String, temp: Int, passIndex: Int,
                                         currentInput: String?, arguments: [GraphField],
                                         inlineBoundInputs: [String: String],
                                         currentInput3d: String?, currentInputGeo: String?,
                                         currentInputXyz: String?, currentInputVel: String?,
                                         currentInputRgba: String?, particleID: String?,
                                         currentParticleHeightTex: String?,
                                         currentParticleDiffuseTex: String?,
                                         stepColorModeUniforms: OrderedObject,
                                         inheritsVolumeSize: Bool,
                                         inheritsStateSize: Bool,
                                         pipelineUniforms: inout OrderedObject,
                                         context: ScopeContext, defineSuffix: String,
                                         scopedParams: OrderedObject,
                                         isLastStep: Bool, isLastPass: Bool,
                                         writeName: String?, writeKind: String?,
                                         effectName: String) throws -> GraphValue {
            guard let baseProgram = passDefinition.field("program")?.stringValue else {
                throw CompilerIncomplete(stage: "expander", detail: "pass \(nodeID)_\(passIndex) lacks program")
            }
            var program = "\(nodeID)_\(baseProgram)\(defineSuffix)"
            if let passDefines = passDefinition.field("defines"), !passDefines.isUndefined {
                guard let fields = passDefines.objectFields else {
                    throw CompilerIncomplete(stage: "expander", detail: "malformed pass-specific defines")
                }
                var passSuffix = ""
                for field in fields.sorted(by: { $0.name < $1.name }) {
                    passSuffix += "__\(field.name)_\(try jsString(field.value))"
                }
                let variant = program + passSuffix
                if let base = programs[program], programs[variant] == nil {
                    var copy = OrderedObject(base)
                    var merged = OrderedObject(base.field("defines"))
                    for field in fields { merged[field.name] = field.value }
                    copy["defines"] = merged.value
                    programs[variant] = copy.value
                }
                program = variant
            }
            let controlKeys = ["entryPoint", "drawMode", "drawBuffers", "count", "countUniform",
                               "repeat", "blend", "conditions", "workgroups", "storageBuffers",
                               "storageTextures", "name", "type", "clear", "viewport", "samplerTypes"]
            var fields: [GraphField] = [
                GraphField(name: "id", value: .string("\(nodeID)_pass_\(passIndex)")),
                GraphField(name: "program", value: .string(program))
            ]
            let storage = passDefinition.field("storageTextures")
            for key in controlKeys {
                var value = passDefinition.field(key) ?? .undefined
                if key == "storageTextures", let storage, !storage.isUndefined {
                    value = try mapOutputs(storage, nodeID: nodeID, context: context,
                                           lastStep: isLastStep, lastPass: isLastPass, writeName: writeName)
                    for target in value.objectFields ?? [] {
                        guard let name = target.value.stringValue, !name.hasPrefix("global_"),
                              let texture = textureSpecs[name] else { continue }
                        var spec = OrderedObject(texture)
                        var usage = spec["usage"]?.arrayValue ?? ["render", "sample", "copySrc", "copyDst"].map(GraphValue.string)
                        if !usage.contains(where: { $0.stringValue == "storage" }) { usage.append(.string("storage")) }
                        spec["usage"] = .array(usage)
                        textureSpecs[name] = spec.value
                    }
                }
                fields.append(GraphField(name: key, value: value))
            }
            var uniforms = pipelineUniforms
            for field in stepColorModeUniforms.fields {
                uniforms[field.name] = field.value
            }
            let globals = effect.definition.field("globals")?.objectFields ?? []
            var specs = OrderedObject()
            var aliases = OrderedObject()
            let conditionalUniforms = Set((effect.definition.field("passes")?.arrayValue ?? [])
                .flatMap { pass in
                    ["runIf", "skipIf"].flatMap { key in
                        (pass.field("conditions")?.field(key)?.arrayValue ?? [])
                            .compactMap { $0.field("uniform")?.stringValue }
                    }
                })
            for global in globals {
                let spec = global.value
                let uniform = spec.field("uniform")?.stringValue ?? global.name
                let type = spec.field("type")?.stringValue
                if let type, (type == "float" || type == "int") && spec.field("choices")?.isUndefined != false {
                    var range = OrderedObject()
                    range["type"] = .string(type)
                    range["min"] = spec.field("min")?.numberValue.map { .number($0) } ?? .number(0)
                    range["max"] = spec.field("max")?.numberValue.map { .number($0) } ?? .number(100)
                    specs[uniform] = range.value
                } else if type == "vec3" {
                    func bounds(_ value: GraphValue?) -> GraphValue? {
                        if let scalar = value?.numberValue, scalar.isFinite {
                            return .array(Array(repeating: .number(scalar), count: 3))
                        }
                        guard let vector = value?.arrayValue, vector.count == 3,
                              vector.allSatisfy({ $0.numberValue?.isFinite == true }) else { return nil }
                        return .array(vector)
                    }
                    if let low = bounds(spec.field("min")), let high = bounds(spec.field("max")) {
                        specs[uniform] = .object([
                            GraphField(name: "type", value: .string("vec3")),
                            GraphField(name: "min", value: low),
                            GraphField(name: "max", value: high)
                        ])
                    }
                } else if type == "int", let choices = spec.field("choices"), !choices.isUndefined,
                          !context.legacy1x || conditionalUniforms.contains(uniform) {
                    var selector = OrderedObject()
                    selector["type"] = .string("int")
                    if conditionalUniforms.contains(uniform) {
                        selector["legacyRound"] = .bool(true)
                    }
                    if let minimum = spec.field("min")?.numberValue,
                       let maximum = spec.field("max")?.numberValue,
                       minimum.isFinite, maximum.isFinite {
                        selector["min"] = .number(minimum)
                        selector["max"] = .number(maximum)
                    }
                    specs[uniform] = selector.value
                }
            }
            for mapping in passDefinition.field("uniforms")?.objectFields ?? [] {
                if let constant = mapping.value.numberValue { uniforms[mapping.name] = .number(constant) }
                else if let name = mapping.value.stringValue {
                    if name != mapping.name {
                        aliases[mapping.name] = .string(name)
                        if let gSpec = globals.first(where: { $0.name == name })?.value,
                           gSpec.field("type")?.stringValue == "int",
                           specs[mapping.name] == nil,
                           let existing = specs[gSpec.field("uniform")?.stringValue ?? name] {
                            specs[mapping.name] = existing
                        }
                    }
                    if let value = pipelineUniforms[mapping.name] ?? pipelineUniforms[name] {
                        uniforms[mapping.name] = value
                    } else if let defaultValue = globals.first(where: { $0.name == name })?.value.field("default") {
                        uniforms[mapping.name] = defaultValue
                    }
                } else {
                    throw CompilerIncomplete(stage: "expander", detail: "non-scalar pass uniform mapping")
                }
            }
            for global in globals where global.value.field("type")?.stringValue == "palette" {
                let uniformName = global.value.field("uniform")?.stringValue ?? global.name
                guard let index = uniforms[uniformName]?.numberValue, index.isFinite,
                      index.rounded() == index, index >= 1,
                      index <= Double(registry.paletteTable.count) else { continue }
                let palette = registry.paletteTable[Int(index) - 1]
                for (target, source) in [("paletteOffset", "offset"), ("paletteAmp", "amp"),
                                         ("paletteFreq", "freq"), ("palettePhase", "phase"),
                                         ("paletteMode", "mode")] {
                    if uniforms[target] != nil, let value = palette.field(source) {
                        uniforms[target] = value
                        pipelineUniforms[target] = value
                    }
                }
            }
            let inputs = try mapInputs(passDefinition.field("inputs"), currentInput: currentInput,
                                       currentInput3d: currentInput3d,
                                       currentInputGeo: currentInputGeo,
                                       currentInputXyz: currentInputXyz,
                                       currentInputVel: currentInputVel,
                                       currentInputRgba: currentInputRgba,
                                       currentParticleHeightTex: currentParticleHeightTex,
                                       currentParticleDiffuseTex: currentParticleDiffuseTex,
                                       step: step, arguments: arguments, inlineBoundInputs: inlineBoundInputs,
                                       effect: effect, nodeID: nodeID,
                                       context: context, writeName: writeName,
                                       writeKind: writeKind, stepIndex: temp,
                                       effectName: effectName)
            let outputs = try mapOutputs(passDefinition.field("outputs"), nodeID: nodeID,
                                         context: context,
                                         lastStep: isLastStep,
                                         lastPass: isLastPass, writeName: writeName)
            for scoped in scopedParams.fields {
                guard let destination = scoped.value.stringValue else { continue }
                if let value = uniforms[scoped.name] {
                    uniforms[destination] = value
                    pipelineUniforms[destination] = value
                }
            }
            fields.append(GraphField(name: "inputs", value: inputs))
            if storage?.isUndefined != false || passDefinition.field("outputs") != nil {
                fields.append(GraphField(name: "outputs", value: outputs))
            }
            fields += [GraphField(name: "uniforms", value: uniforms.value),
                       GraphField(name: "effectKey", value: .string("\(effect.namespace).\(effect.function)")),
                       GraphField(name: "effectFunc", value: .string(effect.function)),
                       GraphField(name: "effectNamespace", value: .string(effect.namespace)),
                       GraphField(name: "nodeId", value: .string(nodeID))]
            if let key = context.stateKey {
                fields.append(GraphField(name: "stateId", value: .string(key)))
            }
            fields.append(GraphField(name: "stepIndex", value: .number(Double(temp))))
            if inheritsVolumeSize {
                fields.append(GraphField(name: "inheritsVolumeSize", value: .bool(true)))
            }
            if inheritsStateSize {
                fields.append(GraphField(name: "inheritsStateSize", value: .bool(true)))
            }
            if effect.definition.field("globals")?.objectFields != nil {
                fields.append(GraphField(name: "uniformSpecs", value: specs.value))
            }
            if !aliases.isEmpty {
                fields.append(GraphField(name: "uniformAliases", value: aliases.value))
            }
            if !scopedParams.isEmpty {
                fields.append(GraphField(name: "scopedParams", value: scopedParams.value))
            }
            return .object(fields)
        }

        private mutating func mapInputs(_ inputSpec: GraphValue?, currentInput: String?,
                               currentInput3d: String?, currentInputGeo: String?,
                               currentInputXyz: String?, currentInputVel: String?,
                               currentInputRgba: String?,
                               currentParticleHeightTex: String?,
                               currentParticleDiffuseTex: String?,
                               step: GraphValue,
                               arguments: [GraphField], inlineBoundInputs: [String: String],
                               effect: CatalogEffect, nodeID: String,
                               context: ScopeContext, writeName: String?, writeKind: String?,
                               stepIndex: Int, effectName: String) throws -> GraphValue {
            var inputs = OrderedObject()
            for input in inputSpec?.objectFields ?? [] {
                guard let reference = input.value.stringValue else {
                    throw CompilerIncomplete(stage: "expander", detail: "non-string input reference")
                }
                let value: String
                if let inlineBound = inlineBoundInputs[reference] {
                    value = inlineBound
                } else if reference == "inputTex" || (reference.hasPrefix("o") && Int(reference.dropFirst()) != nil) {
                    value = currentInput ?? reference
                } else if reference == "inputTex3d" { value = currentInput3d ?? reference }
                else if reference == "inputGeo" { value = currentInputGeo ?? reference }
                else if reference == "inputXyz" { value = currentInputXyz ?? reference }
                else if reference == "inputVel" { value = currentInputVel ?? reference }
                else if reference == "inputRgba" { value = currentInputRgba ?? reference }
                else if reference == "noise" { value = "global_noise" }
                else if reference == "midiNoteGrid" { value = "midiNoteGrid" }
                else if reference == "feedback" || reference == "selfTex" {
                    if let writeName {
                        value = "\(writeKind == "feedback" ? "feedback" : "global")_\(writeName)"
                    } else {
                        value = currentInput ?? "global_inputTex"
                    }
                } else if effect.definition.field("externalTexture")?.stringValue == reference {
                    value = context.stateKey.map { "\($0)_\(reference)" } ?? "\(reference)_step_\(stepIndex)"
                    context.record.record(reference, value)
                    if mediaStepIds.insert(value).inserted {
                        mediaSteps.append(.object([
                            GraphField(name: "textureId", value: .string(value)),
                            GraphField(name: "uniform", value: .string(input.name)),
                            GraphField(name: "stepIndex", value: .number(Double(stepIndex))),
                            GraphField(name: "effect", value: .string(effectName))
                        ]))
                    }
                } else if shouldInheritParticleSurface(paramName: reference, particleID: context.particleID,
                                                       createsParticleTextures: context.createsParticleTextures,
                                                       definition: effect.definition, step: step,
                                                       arguments: arguments, inlineBoundInputs: inlineBoundInputs),
                          let inherited = (reference == "heightTex" ? currentParticleHeightTex : currentParticleDiffuseTex) {
                    value = inherited
                } else if let argument = arguments.first(where: { $0.name == reference })?.value {
                    if argument.isNull || argument.isUndefined { continue }
                    if argument.field("kind")?.stringValue == "temp",
                       let index = argument.field("index")?.numberValue,
                       let integer = Int(exactly: index), integer >= 0,
                       let source = textureMap["node_\(integer)_out"] {
                        value = source
                    } else if let kind = argument.field("kind")?.stringValue,
                       let name = argument.field("name")?.stringValue {
                        if kind == "pipeline" && (name == "inputTex" || name == "inputColor") {
                            value = currentInput ?? name
                        } else if ["output", "source", "vol", "geo", "xyz", "vel", "rgba"].contains(kind) {
                            value = name == "none" ? "none" : "global_\(name)"
                        } else {
                            throw CompilerIncomplete(stage: "expander", detail: "texture argument kind \(kind)")
                        }
                    } else if let name = argument.stringValue { value = name }
                    else { throw CompilerIncomplete(stage: "expander", detail: "texture argument \(reference)") }
                } else if reference.hasPrefix("global_") {
                    value = scopeTexture(reference, context: context)
                }
                else if reference == "outputTex" { value = "\(nodeID)_out" }
                else { value = "\(context.stateKey ?? nodeID)_\(reference)" }
                inputs[input.name] = .string(value)
            }
            return inputs.value
        }

        private mutating func mapOutputs(_ outputSpec: GraphValue?, nodeID: String,
                                         context: ScopeContext,
                                         lastStep: Bool,
                                         lastPass: Bool, writeName: String?) throws -> GraphValue {
            var outputs = OrderedObject()
            for output in outputSpec?.objectFields ?? [] {
                guard let reference = output.value.stringValue else {
                    throw CompilerIncomplete(stage: "expander", detail: "non-string output reference")
                }
                let virtual: String
                if reference == "outputTex" {
                    if lastStep && lastPass, let writeName {
                        virtual = "global_\(writeName)"
                        lastWrittenSurface = writeName
                    } else { virtual = "\(nodeID)_out" }
                    textureMap["\(nodeID)_out"] = virtual
                    textureMap[virtual] = virtual
                } else if reference.hasPrefix("global_") {
                    virtual = scopeTexture(reference, context: context)
                }
                else { virtual = "\(context.stateKey ?? nodeID)_\(reference)" }
                outputs[output.name] = .string(virtual)
            }
            return outputs.value
        }
    }
}
