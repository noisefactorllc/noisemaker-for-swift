import Foundation
import Testing
@testable import Noisemaker

@Suite(.serialized) struct CompilerTests {
    @Test func bundledCatalogCopiesIsolatePortableRegistration() throws {
        var first = try EffectRegistry.bundled()
        let second = try EffectRegistry.bundled()
        let count = first.effects.count
        let definition = #"{"namespace":"user","func":"isolationProbe","passes":[{"program":"probe"}]}"#
        try first.registerPortable(definitionJSON: Data(definition.utf8),
                                   shaderSources: ["probe": "@fragment fn main() {}"])
        #expect(first.effects.count == count + 1)
        #expect(first.effect(key: "user.isolationProbe") != nil)
        #expect(second.effects.count == count)
        #expect(second.effect(key: "user.isolationProbe") == nil)
        #expect(try EffectRegistry.bundled().effect(key: "user.isolationProbe") == nil)
    }

    @Test func rejectedPortableRegistrationLeavesRegistryUsable() throws {
        var registry = try EffectRegistry.bundled()
        let count = registry.effects.count
        let starters = registry.starterOps.count
        let invalid = #"{"namespace":"user","func":"rejectedProbe","globals":{"gain":{"type":"float","default":1}},"paramAliases":{"old":"gain"},"passes":[{"program":"probe"}]}"#
        let shader = ["probe": "@fragment fn main() {}"]
        expectThrows(try registry.registerPortable(definitionJSON: Data(invalid.utf8),
                                                   shaderSources: shader)) { error in
            #expect(error is CatalogError)
        }
        #expect(registry.effects.count == count)
        #expect(registry.starterOps.count == starters)
        #expect(registry.effect(key: "user.rejectedProbe") == nil)
        #expect(registry.validatorOp("user.rejectedProbe") == nil)
        let valid = #"{"namespace":"user","func":"rejectedProbe","passes":[{"program":"probe"}]}"#
        try registry.registerPortable(definitionJSON: Data(valid.utf8), shaderSources: shader)
        #expect(registry.effects.count == count + 1)
        #expect(registry.effect(key: "user.rejectedProbe") != nil)
    }

    @Test func portableRegistrationMatchesSourceEntryPoint() throws {
        let base = #"{"name":"Portable Probe","namespace":"user","func":"portableProbe","globals":{"gain":{"type":"float","default":1}},"passes":[{"program":"probe","inputs":{},"outputs":{"color":"outputTex"}}]}"#
        let shader = ["probe": "@fragment fn main() {}"]
        let rejected: [(String, [String: String])] = [
            (base.replacingOccurrences(of: #""name":"Portable Probe","#, with: "")
                 .replacingOccurrences(of: #""func":"portableProbe","#, with: ""), shader),
            (base.replacingOccurrences(of: #""namespace":"user""#, with: #""namespace":"other""#), shader),
            (base.replacingOccurrences(of: #""namespace":"user""#, with: #""namespace":null"#), shader),
            (base.replacingOccurrences(of: #""namespace":"user""#, with: #""namespace":42"#), shader),
            (base.replacingOccurrences(of: #""func":"portableProbe""#, with: #""func":42"#), shader),
            (base.replacingOccurrences(of: #""namespace":"user","#, with: #""namespace":"user","starter":"yes","#), shader),
            (base.replacingOccurrences(of: #""program":"probe""#, with: #""program":"""#), shader),
            (base.replacingOccurrences(of: #""inputs":{}"#, with: #""inputs":{"src":""}"#), shader),
            (base.replacingOccurrences(of: #""outputs":{"color":"outputTex"}"#, with: #""outputs":["outputTex"]"#), shader),
            (base.replacingOccurrences(of: #""gain":{"type":"float","default":1}"#, with: #""gain":1"#), shader),
            (base.replacingOccurrences(of: #""default":1"#, with: #""default":1,"choices":{"bad":"word"}"#), shader),
            (base.replacingOccurrences(of: #""passes":"#, with: #""paramAliases":{"old":"gain"},"passes":"#), shader),
            (base.replacingOccurrences(of: #""namespace":"user","#, with: #""namespace":"user","toString":1,"#), shader),
            (base.replacingOccurrences(of: #""namespace":"user","#, with: #""namespace":"user","shaders":[],"#), shader),
            (base.replacingOccurrences(of: #""passes":[{"program":"probe","inputs":{},"outputs":{"color":"outputTex"}}]"#,
                with: #""passes":[{"program":"probe"},{"program":"other"}],"shaders":{"probe":{"glsl":"void main() {}"},"other":{}}"#),
             ["probe": "@fragment fn main() {}", "other": "@fragment fn main() {}"]),
            (base, ["probe": "  "])
        ]
        var registry = try EffectRegistry.bundled()
        let count = registry.effects.count
        let starters = registry.starterOps
        let ops = registry.validatorOps
        for (index, item) in rejected.enumerated() {
            expectThrows(try registry.registerPortable(definitionJSON: Data(item.0.utf8),
                                                       shaderSources: item.1)) { error in
                #expect(error is CatalogError, "rejected case \(index)")
            }
            #expect(registry.effects.count == count, "rejected case \(index)")
            #expect(registry.starterOps == starters, "rejected case \(index)")
            #expect(registry.validatorOps == ops, "rejected case \(index)")
            #expect(registry.effect(key: "user.portableProbe") == nil, "rejected case \(index)")
        }
        try registry.registerPortable(definitionJSON: Data(base.utf8), shaderSources: shader)
        #expect(registry.effect(key: "user.portableProbe") != nil)
        expectThrows(try registry.registerPortable(definitionJSON: Data(base.utf8),
                                                   shaderSources: shader)) { error in
            #expect(error is CatalogError)
        }
        #expect(registry.effects.count == count + 1)

        let accepted: [(String, Bool)] = [
            (base, true),
            (base.replacingOccurrences(of: #""name":"Portable Probe","#, with: ""), true),
            (base.replacingOccurrences(of: #""name":"Portable Probe""#, with: #""name":"portableProbe""#)
                .replacingOccurrences(of: #""func":"portableProbe","#, with: ""), true),
            (base.replacingOccurrences(of: #""name":"Portable Probe""#, with: #""name":"portableProbe""#)
                .replacingOccurrences(of: #""func":"portableProbe""#, with: #""func":null"#), true),
            (base.replacingOccurrences(of: #""namespace":"user","#, with: ""), true),
            (base.replacingOccurrences(of: #""namespace":"user","#, with: #""namespace":"user","starter":true,"#), true),
            (base.replacingOccurrences(of: #""namespace":"user","#, with: #""namespace":"user","starter":false,"#), false),
            (base.replacingOccurrences(of: #""type":"float""#, with: #""type":"nonsense""#), true),
            (base.replacingOccurrences(of: #""program":"probe""#, with: #""program":"probe","repeat":-1"#), true),
            (base.replacingOccurrences(of: #""inputs":{}"#, with: #""inputs":{"src":"unknownTex"}"#), true)
        ]
        for (index, item) in accepted.enumerated() {
            var fresh = try EffectRegistry.bundled()
            try fresh.registerPortable(definitionJSON: Data(item.0.utf8), shaderSources: shader)
            #expect(fresh.effect(key: "user.portableProbe") != nil, "accepted case \(index)")
            #expect(fresh.isStarter("user.portableProbe") == item.1, "accepted case \(index)")
        }
    }

    @Test func oversizedLogicalStepIndexThrowsWithoutTrapping() throws {
        let step = ParserValue.object([
            ("op", .string("_read")), ("args", .object([])),
            ("temp", .number(Double.greatestFiniteMagnitude)), ("builtin", .bool(true))
        ])
        let plan = ParserValue.object([("chain", .array([step]))])
        let validated = ParserValue.object([
            ("plans", .array([plan])), ("render", .string("o0"))
        ])
        expectThrows(try NoisemakerExpander.expand(validated, registry: EffectRegistry.bundled())) { error in
            #expect(error is CompilerIncomplete)
        }
    }

    @Test func nativeStagesMatchLockedCatalogGraphs() throws {
        var registry = try EffectRegistry.bundled()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let corpus = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:
            root.appendingPathComponent("parity/corpus.json"))) as? [String: Any])
        let corpusCases = try #require(corpus["cases"] as? [[String: Any]])
        for id in ["micro/marker", "micro/mrtProbe", "micro/samplerProbe"] {
            let record = try #require(corpusCases.first { $0["id"] as? String == id })
            let assets = try #require(record["assets"] as? [[String: Any]])
            let definition = try #require(assets.first {
                ($0["path"] as? String)?.hasSuffix(".portable.json") == true
            })
            let definitionText = try #require(definition["text"] as? String)
            var shaders: [(String, String)] = []
            for asset in assets where (asset["path"] as? String)?.hasSuffix(".wgsl") == true {
                let path = try #require(asset["path"] as? String)
                let source = try #require(asset["text"] as? String)
                let components = path.split(separator: "/").last!.split(separator: ".")
                shaders.append((String(components[components.count - 2]), source))
            }
            try registry.registerPortable(definitionJSON: Data(definitionText.utf8),
                                          orderedShaderSources: shaders)
        }
        let compiler = NoisemakerCompiler(registry: registry)
        let reference = ProcessInfo.processInfo.environment["NM_REFERENCE_EXPORT"]
            .map(URL.init(fileURLWithPath:)) ?? root.appendingPathComponent(".build/reference")
        let directory = reference.appendingPathComponent("cases")
        let supported: Set<String> = ["solid", "compute", "computeFilter", "multipassBlur",
                                       "numericDefineOutsideChoices", "builtinEnum", "repeatFeedback",
                                       "mrtNoise3d", "resourceHeavy", "marker", "mrtProbe",
                                       "samplerProbe"]
        var compared = 0
        for name in supported.sorted() {
            let file = directory.appendingPathComponent("\(name).json")
            let caseFile = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            let stages = try #require(caseFile["stages"] as? [String: Any])
            let source = try #require(stages["source"] as? String)
            let native = try compiler.compileStages(source: source)
            let expectedValidate = try ParserValue.decodeTagged(#require(stages["validate"]))
            let expectedExpand = try GraphValue.decode(#require(stages["expand"]))
            let expectedAllocate = try GraphValue.decode(#require(stages["allocate"]))
            let expectedGraph = try GraphValue.decode(#require(stages["graph"]))
            func stripLegacyPinSpecs(_ value: GraphValue) -> GraphValue {
                guard let fields = value.objectFields else { return value }
                return .object(fields.compactMap { field -> GraphField? in
                    if field.name == "shaders" || field.name == "shadersEdition" { return nil }
                    guard field.name == "passes", let passes = field.value.arrayValue else { return field }
                    return GraphField(name: "passes", value: .array(passes.map { pass in
                        guard let pFields = pass.objectFields else { return pass }
                        let effectGlobals = pass.field("effectKey")?.stringValue
                            .flatMap { registry.effect(key: $0)?.definition.field("globals") }
                        return .object(pFields.map { pf in
                            guard pf.name == "uniformSpecs", let specs = pf.value.objectFields else { return pf }
                            let mapped: [GraphField] = specs.compactMap { sf in
                                guard let sfFields = sf.value.objectFields else { return sf }
                                let hasMin = sfFields.contains { $0.name == "min" }
                                let isLegacyRound = sfFields.contains { $0.name == "legacyRound" && $0.value.boolValue == true }
                                let isChoiceGlobal = effectGlobals?.objectFields?.contains { g in
                                    let uniform = g.value.field("uniform")?.stringValue ?? g.name
                                    return uniform == sf.name && g.value.field("choices")?.isUndefined == false
                                } ?? false
                                if isChoiceGlobal && !isLegacyRound { return nil }
                                if !hasMin && !isLegacyRound { return nil }
                                if isLegacyRound {
                                    return GraphField(name: sf.name, value: .object(sfFields.filter { $0.name != "legacyRound" }))
                                }
                                return GraphField(name: sf.name, value: .object(sfFields.filter { $0.name != "type" }))
                            }
                            return GraphField(name: "uniformSpecs", value: .object(mapped))
                        })
                    }))
                })
            }
            if registry.authorityCommit == "478f94eae7ebe34116dfc661ac52b373b884008b" && name == "resourceHeavy" {
                #expect(native.validated == expectedValidate, "\(name) validation")
                let legacySourceParts = source.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                let legacySource = "\(legacySourceParts[0])\nshaders 1\n\(legacySourceParts.count > 1 ? legacySourceParts[1] : "")"
                // Verify the expander's legacy 1.x behavior directly against the pinned 1.0.357 catalog oracle.
                let legacyParsed = try NoisemakerParser.parse(legacySource)
                let legacyValidated = try NoisemakerValidator.validate(legacyParsed, registry: registry)
                let legacyExpanded = try NoisemakerExpander.expand(legacyValidated, registry: registry)
                let legacyAlloc = try ResourceAllocator.allocate(passes: try #require(legacyExpanded.field("passes")?.arrayValue))
                #expect(stripLegacyPinSpecs(legacyExpanded).sameOrderedValue(as: expectedExpand), "\(name) legacy 1.x expansion")
                #expect(legacyAlloc.sameOrderedValue(as: expectedAllocate), "\(name) legacy 1.x allocation")
                // And verify compiler.compileStages routes `shaders 1` to the bundled 1.5.48 legacy store.
                let routed = try compiler.compileStages(source: legacySource)
                #expect(routed.graph.field("shaders")?.stringValue == "1")
                #expect(routed.graph.field("shadersEdition")?.stringValue == "1.5.48")
                #expect(routed.allocations.sameOrderedValue(as: expectedAllocate), "\(name) routed legacy 1.5.48 allocation")
            } else if registry.authorityCommit == "478f94eae7ebe34116dfc661ac52b373b884008b" {
                #expect(native.validated == expectedValidate, "\(name) validation")
                #expect(stripLegacyPinSpecs(native.expanded).sameOrderedValue(as: expectedExpand), "\(name) expansion")
                #expect(native.allocations.sameOrderedValue(as: expectedAllocate), "\(name) allocation")
                #expect(stripLegacyPinSpecs(native.graph).sameOrderedValue(as: expectedGraph), "\(name) graph")
            } else {
                #expect(native.validated == expectedValidate, "\(name) validation")
                #expect(native.expanded.sameOrderedValue(as: expectedExpand), "\(name) expansion")
                #expect(native.allocations.sameOrderedValue(as: expectedAllocate), "\(name) allocation")
                #expect(native.graph.sameOrderedValue(as: expectedGraph), "\(name) graph")
            }
            compared += 1
        }
        #expect(compared == 12)
    }

    @Test func retiredParameterAliasesAreUnknownArguments() throws {
        let compiler = try NoisemakerCompiler()
        _ = try compiler.compile(source: "search synth\nnoise(scaleX: 4).write(o0)\nrender(o0)\n")
        expectThrows(try compiler.compile(source: "search synth\nnoise(xScale: 4).write(o0)\nrender(o0)\n")) { error in
            #expect((error as? CompilationError)?.diagnostics == [CompilerDiagnostic(code: "S001",
                severity: "error", message: "Unknown argument 'xScale' for noise()", location: nil)])
        }
    }

    @Test func parameterAliasCompilesAsItsCanonicalName() throws {
        let compiler = try NoisemakerCompiler()
        func passes(_ argument: String) throws -> GraphValue {
            let source = "search synth, points, render\nsolid().pointsEmit().flow(\(argument): o1).pointsRender().write(o0)\nrender(o0)\n"
            return try #require(compiler.compileStages(source: source).graph.field("passes"))
        }
        #expect(try passes("fieldTex").sameOrderedValue(as: passes("heightTex")))
    }

    @Test func vectorCallsSetVectorComponents() throws {
        let compiler = try NoisemakerCompiler()
        func firstArgument(_ source: String, _ name: String) throws -> ParserValue? {
            let validated = try compiler.compileStages(source: source).validated
            return validated.field("plans")?.elements?.first?.field("chain")?.elements?.first?
                .field("args")?.field(name)
        }
        #expect(try firstArgument("search synth\nmedia(imageSize: vec2(256, 128)).write(o0)\nrender(o0)\n",
                                  "imageSize") == .array([.number(256), .number(128)]))
        #expect(try firstArgument("search synth\nremap(zone0_bounds: vec4(0.1, 0.2, 0.7, 0.9)).write(o0)\nrender(o0)\n",
                                  "zone0_bounds") == .array([.number(0.1), .number(0.2), .number(0.7), .number(0.9)]))
    }

    @Test func portableFuncMustBeCallableFromSearchUser() throws {
        var registry = try EffectRegistry.bundled()
        let shader = ["probe": "@fragment fn main() {}"]
        for name in ["osc", "o1", "read", "let"] {
            let definition = #"{"namespace":"user","func":"\#(name)","passes":[{"program":"probe"}]}"#
            expectThrows(try registry.registerPortable(definitionJSON: Data(definition.utf8),
                                                       shaderSources: shader), name) { error in
                #expect(error is CatalogError, "\(name)")
            }
            #expect(registry.effect(key: "user.\(name)") == nil)
        }
    }

    @Test func nativeCompilerBuildsRenderableSolidGraph() throws {
        let compiler = try NoisemakerCompiler()
        let source = "search synth\nsolid(color: [0.2, 0.6, 0.9]).write(o0)\nrender(o0)\n"
        let graph = try compiler.compile(source: source)
        #expect(graph.passes.count == 2)
        #expect(graph.passes.map(\.id) == ["node_0_pass_0", "node_1_write_blit"])
        #expect(graph.renderSurface == "o0")
    }

    @Test func sourceCorpusSurfaceSubchainAndMediaStages() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let corpus = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:
            root.appendingPathComponent("parity/corpus.json"))) as? [String: Any])
        let records = try #require(corpus["cases"] as? [[String: Any]])
        let sources = Dictionary(uniqueKeysWithValues: records.compactMap { record -> (String, String)? in
            guard let id = record["id"] as? String, let source = record["source"] as? String else { return nil }
            return (id, source)
        })
        let compiler = try NoisemakerCompiler()

        let read = try compiler.compileStages(source: #require(sources["coverage/synth_reactionDiffusion"]))
        let readSteps = try #require(read.validated.field("plans")?.elements?[1].field("chain")?.elements)
        #expect(readSteps[0].field("args")?.field("tex")?.field("kind")?.string == "output")
        #expect(readSteps[0].field("args")?.field("tex")?.field("name")?.string == "o1")
        #expect(read.expanded.field("passes")?.arrayValue?[2].field("inputs")?
            .field("inputTex")?.stringValue == "global_o1")

        let subchain = try compiler.compileStages(source: #require(sources["curated/babylonjs_target_particles"]))
        let nested = try #require(subchain.validated.field("plans")?.elements?[0].field("chain")?.elements)
        #expect(nested.map { $0.field("op")?.string } == [
            "synth.perlin", "_subchain_begin", "render.pointsEmit", "points.flow",
            "render.pointsRender", "render.pointsBillboardRender", "_subchain_end",
            "filter.blur", "_write"
        ])
        #expect(nested[1].field("from")?.number == 0)
        #expect(nested[6].field("from")?.number == 5)

        let feedback = try compiler.compileStages(source: #require(sources["coverage/filter_convolutionFeedback"]))
        #expect(feedback.expanded.field("passes")?.arrayValue?[1].field("inputs")?
            .field("inputTex")?.stringValue == "global_o0")

        let media = try compiler.compileStages(source: #require(sources["coverage/synth_media"]))
        let mediaSteps = try #require(media.expanded.field("mediaSteps")?.arrayValue)
        #expect(mediaSteps.count == 1)
        #expect(mediaSteps[0].field("textureId")?.stringValue == "imageTex_step_0")
        #expect(mediaSteps[0].field("effect")?.stringValue == "synth.media")
        #expect(media.expanded.field("passes")?.arrayValue?[0].field("inputs")?
            .field("imageTex")?.stringValue == "imageTex_step_0")
    }

    /// Source test_stateful_instances.js: each stateful effect instance in a
    /// chain owns its state texture and its zoom sizing parameter. The first
    /// instance keeps the legacy chain-scoped identifiers.
    @Test func statefulChainInstancesOwnTheirStateAndSizing() throws {
        let compiler = try NoisemakerCompiler()
        let source = "search synth, mixer\n" +
            "reactionDiffusion(zoom: x4).blendMode(tex: reactionDiffusion(zoom: x16)).write(o0)\n" +
            "render(o0)\n"
        let graph = try compiler.compile(source: source)
        let states = graph.textures.map(\.key)
            .filter { $0.hasPrefix("global_rd_state_chain_0") }.sorted()
        expectEqual(states.count, 2)
        expectTrue(states.contains("global_rd_state_chain_0"))
        expectTrue(states.contains { $0.hasPrefix("global_rd_state_chain_0_node_") })
        let sizes = states.compactMap { key -> (String, GraphDimension)? in
            let texture = graph.textures.first { $0.key == key }
            return texture.map { (key, $0.width) }
        }
        for (key, width) in sizes {
            guard case .screenDivide(let name, _) = width else {
                continue
            }
            let expectedZoom: Double
            if key == "global_rd_state_chain_0" {
                expectEqual(name, "zoom_chain_0")
                expectedZoom = 4
                expectEqual(try width.resolve(screen: 1024, parameters: graph.dimensionParameters), 256)
            } else {
                expectTrue(name.hasPrefix("zoom_chain_0_node_"))
                expectedZoom = 16
                expectEqual(try width.resolve(screen: 1024, parameters: graph.dimensionParameters), 64)
            }
            // Every pass of the owning instance scopes zoom to this parameter.
            for pass in graph.passes where pass.raw.field("effectFunc")?.stringValue == "reactionDiffusion" {
                guard let scoped = pass.raw.field("scopedParams")?.field("zoom")?.stringValue else {
                    continue
                }
                if scoped == name {
                    expectEqual(pass.uniforms.first { $0.name == scoped }?.value.numberValue, expectedZoom)
                }
            }
        }
        expectEqual(graph.dimensionParameters["zoom_chain_0"], 4)
        expectEqual(graph.dimensionParameters.first { $0.key.hasPrefix("zoom_chain_0_node_") }?.value, 16)
    }

    @Test func singleStatefulInstanceKeepsLegacyIdentifiers() throws {
        let compiler = try NoisemakerCompiler()
        let source = "search synth\nreactionDiffusion(zoom: x8).write(o0)\nrender(o0)\n"
        let graph = try compiler.compile(source: source)
        expectTrue(graph.textures.map(\.key).contains("global_rd_state_chain_0"))
        expectEqual(graph.dimensionParameters["zoom_chain_0"], 8)
    }

    @Test func compileTimeDefinesMatchReferenceFormattingAndTypes() throws {
        var registry = try EffectRegistry.bundled()
        let floatDefineShader = "@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"
        let floatDefineDef = #"{"namespace":"user","func":"floatDefineProbe","globals":{"scale":{"type":"float","default":1,"define":"SCALE"}},"passes":[{"program":"probe","inputs":{},"outputs":{"color":"outputTex"}}]}"#
        try registry.registerPortable(definitionJSON: Data(floatDefineDef.utf8),
                                      shaderSources: ["probe": floatDefineShader])
        let compiler = NoisemakerCompiler(registry: registry)

        // Integer defines refuse non-finite and |round(x)| >= 2^24 with S016 under 2.x F11.
        for badIntSource in [
            "search synth\nnoise(loopOffset: 1 / 0).write(o0)\nrender(o0)\n",
            "search synth\nnoise(loopOffset: -1 / 0).write(o0)\nrender(o0)\n",
            "search synth\nnoise(loopOffset: 0 / 0).write(o0)\nrender(o0)\n",
            "search synth\nnoise(type: 1 / 0).write(o0)\nrender(o0)\n",
            "search synth\nnoise(type: -1 / 0).write(o0)\nrender(o0)\n",
            "search synth\nnoise(type: 0 / 0).write(o0)\nrender(o0)\n",
            "search synth\nnoise(loopOffset: 100000000000000000000).write(o0)\nrender(o0)\n",
            "search synth\nnoise(loopOffset: -100000000000000000000).write(o0)\nrender(o0)\n",
            "search synth\nnoise(loopOffset: 1000000000000000000000).write(o0)\nrender(o0)\n",
        ] {
            expectThrows(try compiler.compile(source: badIntSource)) { error in
                let compileError = error as? CompilationError
                #expect(compileError?.diagnostics.contains { $0.code == "S016" } == true)
            }
        }

        let cases: [(name: String, source: String, program: String, prefix: String)] = [
            (
                "float_inf",
                "search user\nfloatDefineProbe(scale: 1 / 0).write(o0)\nrender(o0)\n",
                "node_0_probe__SCALE_Infinity",
                "const SCALE: f32 = Infinity;\n"
            ),
            (
                "float_ninf",
                "search user\nfloatDefineProbe(scale: -1 / 0).write(o0)\nrender(o0)\n",
                "node_0_probe__SCALE_-Infinity",
                "const SCALE: f32 = -Infinity;\n"
            ),
            (
                "float_nan",
                "search user\nfloatDefineProbe(scale: 0 / 0).write(o0)\nrender(o0)\n",
                "node_0_probe__SCALE_NaN",
                "const SCALE: f32 = NaN;\n"
            ),
            (
                "float_1e20",
                "search user\nfloatDefineProbe(scale: 100000000000000000000).write(o0)\nrender(o0)\n",
                "node_0_probe__SCALE_100000000000000000000",
                "const SCALE: i32 = 100000000000000000000;\n"
            ),
            (
                "float_n1e20",
                "search user\nfloatDefineProbe(scale: -100000000000000000000).write(o0)\nrender(o0)\n",
                "node_0_probe__SCALE_-100000000000000000000",
                "const SCALE: i32 = -100000000000000000000;\n"
            ),
            (
                "float_1e21",
                "search user\nfloatDefineProbe(scale: 1000000000000000000000).write(o0)\nrender(o0)\n",
                "node_0_probe__SCALE_1e+21",
                "const SCALE: i32 = 1e+21;\n"
            ),
            (
                "float_1e_6",
                "search user\nfloatDefineProbe(scale: 0.000001).write(o0)\nrender(o0)\n",
                "node_0_probe__SCALE_0.000001",
                "const SCALE: f32 = 0.000001;\n"
            ),
            (
                "float_1e_7",
                "search user\nfloatDefineProbe(scale: 0.0000001).write(o0)\nrender(o0)\n",
                "node_0_probe__SCALE_1e-7",
                "const SCALE: f32 = 1e-7;\n"
            ),
            (
                "loopOffset_neg0",
                "search synth\nnoise(loopOffset: -0).write(o0)\nrender(o0)\n",
                "node_0_noise__LOOP_OFFSET_0__NOISE_TYPE_10",
                "const LOOP_OFFSET: i32 = 0;\nconst NOISE_TYPE: i32 = 10;\n"
            ),
            (
                "loopOffset_frac_rounds",
                "search synth\nnoise(loopOffset: 1.5).write(o0)\nrender(o0)\n",
                "node_0_noise__LOOP_OFFSET_2__NOISE_TYPE_10",
                "const LOOP_OFFSET: i32 = 2;\nconst NOISE_TYPE: i32 = 10;\n"
            ),
            (
                "loopOffset_nfrac_rounds",
                "search synth\nnoise(loopOffset: -1.5).write(o0)\nrender(o0)\n",
                "node_0_noise__LOOP_OFFSET_-1__NOISE_TYPE_10",
                "const LOOP_OFFSET: i32 = -1;\nconst NOISE_TYPE: i32 = 10;\n"
            ),
            (
                "loopOffset_int",
                "search synth\nnoise(loopOffset: 42).write(o0)\nrender(o0)\n",
                "node_0_noise__LOOP_OFFSET_42__NOISE_TYPE_10",
                "const LOOP_OFFSET: i32 = 42;\nconst NOISE_TYPE: i32 = 10;\n"
            ),
            (
                "type_int",
                "search synth\nnoise(type: 12).write(o0)\nrender(o0)\n",
                "node_0_noise__LOOP_OFFSET_300__NOISE_TYPE_12",
                "const LOOP_OFFSET: i32 = 300;\nconst NOISE_TYPE: i32 = 12;\n"
            ),
            (
                "type_frac_rounds",
                "search synth\nnoise(type: 1.5).write(o0)\nrender(o0)\n",
                "node_0_noise__LOOP_OFFSET_300__NOISE_TYPE_2",
                "const LOOP_OFFSET: i32 = 300;\nconst NOISE_TYPE: i32 = 2;\n"
            ),
            (
                "curl_ridges_true",
                "search synth\ncurl(ridges: true).write(o0)\nrender(o0)\n",
                "node_0_curl__OCTAVES_1__OUTPUT_MODE_3__RIDGES_true",
                "const OCTAVES: i32 = 1;\nconst OUTPUT_MODE: i32 = 3;\nconst RIDGES: bool = true;\n"
            ),
            (
                "curl_ridges_false",
                "search synth\ncurl(ridges: false).write(o0)\nrender(o0)\n",
                "node_0_curl__OCTAVES_1__OUTPUT_MODE_3__RIDGES_false",
                "const OCTAVES: i32 = 1;\nconst OUTPUT_MODE: i32 = 3;\nconst RIDGES: bool = false;\n"
            )
        ]

        for item in cases {
            let stages = try compiler.compileStages(source: item.source)
            let programNames = (stages.graph.field("programs")?.objectFields ?? [])
                .map(\.name)
                .filter { $0.hasPrefix("node_0_") }
            expectEqual(programNames, [item.program], "\(item.name) program key")

            let graph = try compiler.compile(source: item.source)
            let program = try #require(graph.programs[item.program], "\(item.name) compiled program")
            let original = try #require(
                stages.graph.field("programs")?.field(item.program)?.field("wgsl")?.stringValue,
                "\(item.name) original WGSL"
            )
            expectEqual(program.resolvedWGSL, item.prefix + original, "\(item.name) resolved WGSL")
        }
    }

    @Test func passDefinesMatchReferenceFormattingAndTypes() throws {
        var registry = try EffectRegistry.bundled()
        let shader = "@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"
        let definition = #"{"namespace":"user","func":"passDefineProbe","passes":[{"program":"probe","defines":{"BIG":100000000000000000000,"SMALL":0.000001,"TINY":0.0000001,"FLAG":true},"inputs":{},"outputs":{"color":"outputTex"}}]}"#
        try registry.registerPortable(definitionJSON: Data(definition.utf8),
                                      shaderSources: ["probe": shader])
        let compiler = NoisemakerCompiler(registry: registry)
        let source = "search user\npassDefineProbe().write(o0)\nrender(o0)\n"
        let expectedProgram = "node_0_probe__BIG_100000000000000000000__FLAG_true__SMALL_0.000001__TINY_1e-7"
        let stages = try compiler.compileStages(source: source)
        let passProgram = stages.graph.field("passes")?.arrayValue?.first?.field("program")?.stringValue
        expectEqual(passProgram, expectedProgram)
        let graph = try compiler.compile(source: source)
        let program = try #require(graph.programs[expectedProgram])
        let expectedPrefix = "const BIG: i32 = 100000000000000000000;\nconst SMALL: f32 = 0.000001;\nconst TINY: f32 = 1e-7;\nconst FLAG: bool = true;\n"
        expectEqual(program.resolvedWGSL, expectedPrefix + shader)
    }

    @Test func automatedStringRepeatUniformCompilesAndResolvesPerFrame() throws {
        let compiler = try NoisemakerCompiler()
        let source = "search synth\nreactionDiffusion(iterations: osc(min: 0.5, max: 1)).write(o0)\nrender(o0)\n"
        let graph = try compiler.compile(source: source)
        expectEqual(graph.passes.count, 3)
        let simPass = try requireValue(graph.passes.first)
        expectEqual(simPass.raw.field("repeat")?.stringValue, "iterations")
        expectTrue(simPass.isDynamicRepeat)
        // On 2.x, iterations has type:"int" in uniformSpecs: 1 + 0.5 * (32 - 1) = 16.5 -> Math.round = 17.
        // At t=0.5 it reaches 1.0 -> 32.
        expectEqual(try simPass.resolvedRepeatCount(frame: FrameState(time: 0, delta: 0, frameIndex: 0)), 17)
        expectEqual(try simPass.resolvedRepeatCount(frame: FrameState(time: 0.5, delta: 0, frameIndex: 1)), 32)
        // Under shaders 1, legacy 1.x keeps unrounded 16.5 -> floor = 16.
        let legacyGraph = try compiler.compile(source: "search synth\nshaders 1\nreactionDiffusion(iterations: osc(min: 0.5, max: 1)).write(o0)\nrender(o0)\n")
        let legacySim = try requireValue(legacyGraph.passes.first)
        expectEqual(try legacySim.resolvedRepeatCount(frame: FrameState(time: 0, delta: 0, frameIndex: 0)), 16)
    }

    @Test func volumeWrite3dAndRead3dCompileThroughExpanderAndRenderGraph() throws {
        let compiler = try NoisemakerCompiler()
        let source = """
            search synth3d, filter3d, render
            noise3d(volumeSize: x16).write3d(vol0, geo0)
            read3d(vol0, geo0).flow3d().write3d(vol1, geo1)
            read3d(vol1, geo1).render3d().write(o0)
            render(o0)
            """
        let stages = try compiler.compileStages(source: source)
        let diagnostics = stages.validated.field("diagnostics")?.elements ?? []
        #expect(diagnostics.isEmpty)
        let plans = try #require(stages.validated.field("plans")?.elements)
        #expect(plans.count == 3)
        #expect(plans[0].field("chain")?.elements?.map { $0.field("op")?.string } == ["synth3d.noise3d", "_write3d"])
        #expect(plans[1].field("chain")?.elements?.map { $0.field("op")?.string } == ["_read3d", "filter3d.flow3d", "_write3d"])
        #expect(plans[2].field("chain")?.elements?.map { $0.field("op")?.string } == ["_read3d", "render.render3d", "_write"])

        let passes = try #require(stages.expanded.field("passes")?.arrayValue)
        #expect(passes.count == 12)
        #expect(passes[1].field("id")?.stringValue == "node_1_write3d_vol_blit")
        #expect(passes[1].field("inputs")?.field("src")?.stringValue == "node_0_volumeCache")
        #expect(passes[1].field("outputs")?.field("color")?.stringValue == "global_vol0")
        #expect(passes[2].field("id")?.stringValue == "node_1_write3d_geo_blit")
        #expect(passes[2].field("inputs")?.field("src")?.stringValue == "node_0_geoBuffer")
        #expect(passes[2].field("outputs")?.field("color")?.stringValue == "global_geo0")
        #expect(passes[3].field("inputs")?.field("mixerTex")?.stringValue == "global_vol0")
        #expect(passes[3].field("inputs")?.field("inputGeoTex")?.stringValue == "global_geo0")
        #expect(passes[8].field("id")?.stringValue == "node_4_write3d_vol_blit")
        #expect(passes[8].field("outputs")?.field("color")?.stringValue == "global_vol1")
        #expect(passes[9].field("id")?.stringValue == "node_4_write3d_geo_blit")
        #expect(passes[9].field("outputs")?.field("color")?.stringValue == "global_geo1")
        #expect(passes[10].field("inputs")?.field("volumeCache")?.stringValue == "global_vol1")
        #expect(passes[10].field("inputs")?.field("analyticalGeo")?.stringValue == "global_geo1")
        #expect(passes[10].field("uniforms")?.field("volumeSize")?.numberValue == 16)
        #expect(passes[10].field("uniforms")?.field("volumeSize_chain_0")?.numberValue == 16)

        let graph = try compiler.compile(source: source)
        #expect(graph.passes.count == 12)
        #expect(graph.dimensionParameters["volumeSize_chain_0"] == 16)
        #expect(graph.textures.map(\.key).contains("global_vol0"))
        #expect(graph.textures.map(\.key).contains("global_geo0"))
        #expect(graph.textures.map(\.key).contains("global_vol1"))
        #expect(graph.textures.map(\.key).contains("global_geo1"))
    }

    @Test func inlineChainSurfaceArgumentsForFilterAndMixerBindTempSurfaces() throws {
        let compiler = try NoisemakerCompiler()

        let filterSource = """
            search synth, filter
            noise().lighting(heightMap: noise().invert()).write(o0)
            render(o0)
            """
        let filterStages = try compiler.compileStages(source: filterSource)
        #expect((filterStages.validated.field("diagnostics")?.elements ?? []).isEmpty)
        let filterChain = try #require(filterStages.validated.field("plans")?.elements?[0].field("chain")?.elements)
        #expect(filterChain.map { $0.field("op")?.string } == [
            "synth.noise", "synth.noise", "filter.invert", "filter.lighting", "_write"
        ])
        #expect(filterChain.map { $0.field("from")?.number } == [nil, nil, 1, 0, 3])
        #expect(filterChain.map { $0.field("temp")?.number } == [0, 1, 2, 3, 4])
        let heightMapRef = try #require(filterChain[3].field("args")?.field("heightMap"))
        #expect(heightMapRef.field("kind")?.string == "temp")
        #expect(heightMapRef.field("index")?.number == 2)

        let filterPasses = try #require(filterStages.expanded.field("passes")?.arrayValue)
        #expect(filterPasses.count == 5)
        #expect(filterPasses[2].field("inputs")?.field("inputTex")?.stringValue == "node_1_out")
        #expect(filterPasses[3].field("inputs")?.field("inputTex")?.stringValue == "node_0_out")
        #expect(filterPasses[3].field("inputs")?.field("heightMap")?.stringValue == "node_2_out")
        #expect(filterPasses[4].field("inputs")?.field("src")?.stringValue == "node_3_out")
        #expect(filterPasses[4].field("outputs")?.field("color")?.stringValue == "global_o0")

        let mixerSource = """
            search synth, filter, mixer
            solid().blendMode(tex: noise().invert()).write(o0)
            render(o0)
            """
        let mixerStages = try compiler.compileStages(source: mixerSource)
        #expect((mixerStages.validated.field("diagnostics")?.elements ?? []).isEmpty)
        let mixerChain = try #require(mixerStages.validated.field("plans")?.elements?[0].field("chain")?.elements)
        #expect(mixerChain.map { $0.field("op")?.string } == [
            "synth.solid", "synth.noise", "filter.invert", "mixer.blendMode", "_write"
        ])
        #expect(mixerChain.map { $0.field("from")?.number } == [nil, nil, 1, 0, 3])
        #expect(mixerChain.map { $0.field("temp")?.number } == [0, 1, 2, 3, 4])
        let texRef = try #require(mixerChain[3].field("args")?.field("tex"))
        #expect(texRef.field("kind")?.string == "temp")
        #expect(texRef.field("index")?.number == 2)

        let mixerPasses = try #require(mixerStages.expanded.field("passes")?.arrayValue)
        #expect(mixerPasses.count == 5)
        #expect(mixerPasses[2].field("inputs")?.field("inputTex")?.stringValue == "node_1_out")
        #expect(mixerPasses[3].field("inputs")?.field("inputTex")?.stringValue == "node_0_out")
        #expect(mixerPasses[3].field("inputs")?.field("tex")?.stringValue == "node_2_out")
        #expect(mixerPasses[4].field("inputs")?.field("src")?.stringValue == "node_3_out")
        #expect(mixerPasses[4].field("outputs")?.field("color")?.stringValue == "global_o0")
    }

    @Test func midiAndAudioAutomationCompileThroughGraphAndPasses() throws {
        let compiler = try NoisemakerCompiler()
        for source in [
            "search synth\nnoise(seed: midi(1)).write(o0)\nrender(o0)\n",
            "search synth\nnoise(seed: audio(audioBand.low)).write(o0)\nrender(o0)\n",
            "search synth\nnoise(seed: osc(speed: midi(1, min: audio(audioBand.mid)))).write(o0)\nrender(o0)\n"
        ] {
            let stages = try compiler.compileStages(source: source)
            let diags = stages.validated.field("diagnostics")?.elements ?? []
            #expect(diags.isEmpty)
            let graph = try compiler.compile(source: source)
            #expect(graph.passes.count == 2)
        }
    }
}
