import Foundation
import Testing
@testable import Noisemaker

@Suite(.serialized)
struct DimensionParameterTests {
    @Test func sourceCapabilityProfileClampsUniformsAndAtlasTogether() throws {
        let compiler = try NoisemakerCompiler()
        let source = "search synth3d, render\nnoise3d(volumeSize: x128).render3d().write(o0)\nrender(o0)\n"
        let original = try compiler.compile(source: source)
        // Locked Pipeline on the same M2: WebGPU advertises 8192 and clamps to
        // 64, while WebGL2 advertises 16384 and retains 128.
        for (limit, expected) in [(4096, 64.0), (8192, 64.0), (16384, 128.0)] {
            let graph = try original.clampingVolumeSizes(maximumTextureDimension2D: limit,
                                                        registry: compiler.registry)
            expectEqual(graph.source, original.source)
            for pass in graph.passes {
                for field in pass.uniforms where field.name == "volumeSize" ||
                    field.name.hasPrefix("volumeSize_chain_") {
                    expectEqual(field.value.numberValue, expected)
                }
            }
            let atlas = try requireValue(graph.textures.first { $0.key.hasSuffix("volumeCache") })
            expectEqual(try atlas.width.resolve(screen: 256, parameters: graph.dimensionParameters), Int(expected))
            expectEqual(try atlas.height.resolve(screen: 256, parameters: graph.dimensionParameters), Int(expected * expected))
        }
        expectEqual(original.dimensionParameters["volumeSize_chain_0"], 128)
    }

    @Test func fractionalSourceDimensionsClampToOnePixel() throws {
        // Pipeline.resolveDimension applies max(1, floor(...)) after percentages
        // and parameter transforms, including normalize's 0.1% reduction target.
        expectEqual(try GraphDimension.percent(0.1).resolve(screen: 256, parameters: [:]), 1)
        expectEqual(try GraphDimension.parameter(name: "size", fallback: 64, power: 1,
            multiply: 1, nonfiniteFallback: 64).resolve(screen: 256, parameters: ["size": 0.25]), 1)
    }

    @Test func percentagesAboveOneHundredResolveBeforeCapabilityValidation() throws {
        for (text, expected) in [("200%", 128), ("150.5%", 96), ("0.1%", 1)] {
            let dimension = try GraphDimension.decode(.string(text), context: "percentage")
            expectEqual(try dimension.resolve(screen: 64, parameters: [:]), expected)
        }
        let oversized = try GraphDimension.decode(.string("100000%"), context: "percentage")
        expectThrows(try oversized.resolve(screen: 64, parameters: [:]))
        for text in ["0%", "-1%", "inf%", "nan%"] {
            expectThrows(try GraphDimension.decode(.string(text), context: "percentage"))
        }
    }

    @Test func sourceLastPassSizingValueWins() throws {
        let compiler = try NoisemakerCompiler()
        // The current expander propagates stateSize for both editions. Exercise
        // the older conflicting pass uniforms directly at the graph boundary.
        for size in [128, 512] {
            let source = "search synth, points, render\nshaders 1\nsolid().pointsEmit(stateSize: \(size)).life().pointsRender().write(o0)\nrender(o0)\n"
            var raw = try OrderedObject(compiler.compileStages(source: source).graph)
            var passes = try requireValue(raw["passes"]?.arrayValue)
            let last = try requireValue(passes.lastIndex {
                $0.field("uniforms")?.field("stateSize_node_1")?.numberValue != nil
            })
            var pass = OrderedObject(passes[last])
            var uniforms = OrderedObject(pass["uniforms"])
            uniforms["stateSize_node_1"] = .number(256)
            pass["uniforms"] = uniforms.value
            passes[last] = pass.value
            raw["passes"] = .array(passes)
            let graph = try RenderGraph(exportedCaseData: compiler.makeRenderGraphInput(raw.value))
            let values = graph.passes.compactMap {
                $0.uniforms.first(where: { $0.name == "stateSize_node_1" })?.value.numberValue
            }
            expectTrue(Set(values).count > 1)
            expectEqual(graph.dimensionParameters["stateSize_node_1"], 256)
            for texture in graph.textures {
                if case .parameter(let name, _, _, _, _) = texture.width, name == "stateSize_node_1" {
                    expectEqual(try texture.width.resolve(screen: 256, parameters: graph.dimensionParameters),
                                Int(try requireValue(values.last)))
                }
            }
        }
        // Both editions preserve the emitter's written stateSize in compiled programs.
        for (source, expected) in [
            ("search synth, points, render\nsolid().pointsEmit(stateSize: 128).life().pointsRender().write(o0)\nrender(o0)\n", 128.0),
            ("search synth, points, render\nsolid().pointsEmit(stateSize: 512).attractor().pointsBillboardRender(viewMode: perspective).write(o0)\nrender(o0)\n", 512.0),
        ] {
            let legacy = source.replacingOccurrences(of: "\nsolid", with: "\nshaders 1\nsolid")
            for program in [source, legacy] {
                let graph = try compiler.compile(source: program)
                let values = graph.passes.compactMap {
                    $0.uniforms.first(where: { $0.name == "stateSize_node_1" })?.value.numberValue
                }
                expectEqual(Set(values), [expected])
                expectEqual(graph.dimensionParameters["stateSize_node_1"], expected)
                for texture in graph.textures {
                    if case .parameter("stateSize_node_1", _, _, _, _) = texture.width {
                        expectEqual(try texture.width.resolve(screen: 256, parameters: graph.dimensionParameters),
                                    Int(expected))
                    }
                }
            }
        }
    }

    @Test func nonfiniteParametersTakeTheSpecDefaultAsResolveDimensionDoes() throws {
        // Pipeline.resolveDimension: a nonnumeric value takes the spec's own
        // default, else paramDefault (64 when absent) with multiply and power.
        func dimension(_ json: String) throws -> GraphDimension {
            try GraphDimension.decode(OrderedJSON.decode(Data(json.utf8)), context: "test")
        }
        let withDefault = try dimension(#"{"param":"stateSize","inherit":true,"default":256}"#)
        let withoutDefault = try dimension(#"{"param":"stateSize","inherit":true}"#)
        let transformed = try dimension(#"{"param":"volumeSize","paramDefault":16,"power":2}"#)
        for value in [Double.nan, .infinity] {
            expectEqual(try withDefault.resolve(screen: 512, parameters: ["stateSize": value]), 256)
            expectEqual(try withoutDefault.resolve(screen: 512, parameters: ["stateSize": value]), 64)
            expectEqual(try transformed.resolve(screen: 512, parameters: ["volumeSize": value]), 256)
        }
        expectEqual(try withDefault.resolve(screen: 512, parameters: ["stateSize": 128]), 128)
        // A missing parameter without a transform takes paramDefault, not default.
        expectEqual(try withDefault.resolve(screen: 512, parameters: [:]), 64)
    }

    @Test func functionValuedStateSizeSizesParticleMemoryFromTextureDefaults() throws {
        // qtPrograms/funcNodeScoped. The source pipeline sizes its textures from
        // the compiled graph, where stateSize is a function: pointsEmit's state
        // and physarum's base color both take their spec default, 256.
        let source = "search points, synth, render\n\nsolid().pointsEmit(stateSize: () => 128).physarum().pointsRender().write(o0)\n\nrender(o0)\n"
        let compiler = try NoisemakerCompiler()
        for graph in [try compiler.compile(source: source), try compiler.compileForHost(source: source)] {
            for name in ["global_xyz_node_1", "global_vel_node_1", "global_rgba_node_1",
                         "global_physarum_base_color_chain_0"] {
                let texture = try requireValue(graph.textures.first { $0.key == name })
                expectEqual(try texture.width.resolve(screen: 256, parameters: graph.dimensionParameters), 256, name)
                expectEqual(try texture.height.resolve(screen: 256, parameters: graph.dimensionParameters), 256, name)
            }
        }
        let legacySource = "search points, synth, render\nshaders 1\nsolid().pointsEmit(stateSize: () => 128).physarum().pointsRender().write(o0)\n\nrender(o0)\n"
        for graph in [try compiler.compile(source: legacySource), try compiler.compileForHost(source: legacySource)] {
            for name in ["global_xyz_node_1", "global_vel_node_1", "global_rgba_node_1",
                         "global_physarum_base_color_node_1"] {
                let texture = try requireValue(graph.textures.first { $0.key == name })
                expectEqual(try texture.width.resolve(screen: 256, parameters: graph.dimensionParameters), 256, name)
                expectEqual(try texture.height.resolve(screen: 256, parameters: graph.dimensionParameters), 256, name)
            }
        }
    }

    @Test func functionValuedAndAutomatedScreenDivideFallBackToSpecDefault() throws {
        let sources = [
            "search synth\ncellularAutomata(zoom: () => 2).write(o0)\nrender(o0)\n",
            "search synth\ncellularAutomata(zoom: osc(min: 0.5, max: 1)).write(o0)\nrender(o0)\n"
        ]
        let compiler = try NoisemakerCompiler()
        for source in sources {
            for graph in [try compiler.compile(source: source), try compiler.compileForHost(source: source)] {
                let stateTextures = graph.textures.filter {
                    if case .screenDivide = $0.width { return true }
                    return false
                }
                expectTrue(!stateTextures.isEmpty)
                for texture in stateTextures {
                    expectEqual(try texture.width.resolve(screen: 256, parameters: graph.dimensionParameters), 8, texture.key)
                    expectEqual(try texture.height.resolve(screen: 256, parameters: graph.dimensionParameters), 8, texture.key)
                }
            }
        }
    }

    @Test func threeDimensionalDepthCollectsDimensionParametersAndResolvesAgainstWidth() throws {
        let definition = #"{"name":"Volume Depth Probe","namespace":"user","func":"volumeDepthProbe","starter":true,"globals":{"slices":{"type":"int","default":8,"uniform":"slices"}},"textures3d":{"volParam":{"width":16,"height":16,"depth":{"param":"slices","default":32},"format":"rgba8unorm"},"volPct":{"width":16,"height":16,"depth":"50%","format":"rgba8unorm"}},"passes":[{"name":"show","program":"show","inputs":{"paramTex":"volParam","pctTex":"volPct"},"outputs":{"fragColor":"outputTex"}}]}"#
        let show = """
            @group(0) @binding(0) var paramTex: texture_3d<f32>;
            @group(0) @binding(1) var pctTex: texture_3d<f32>;
            @group(0) @binding(2) var<uniform> slices: i32;
            @fragment
            fn main(@builtin(position) pixel: vec4<f32>) -> @location(0) vec4<f32> {
              let a = textureLoad(paramTex, vec3<i32>(0, 0, slices % 1), 0);
              let b = textureLoad(pctTex, vec3<i32>(0, 0, 0), 0);
              return a + b;
            }
            """
        var registry = try EffectRegistry.bundled()
        try registry.registerPortable(definitionJSON: Data(definition.utf8),
            orderedShaderSources: [("show", show)])
        let source = "search user\nvolumeDepthProbe().write(o0)\nrender(o0)\n"
        let graph = try NoisemakerCompiler(registry: registry).compile(source: source)
        expectEqual(graph.dimensionParameters["slices"], 8)
        let volParam = try requireValue(graph.textures.first { $0.key == "node_0_volParam" })
        let volPct = try requireValue(graph.textures.first { $0.key == "node_0_volPct" })
        let paramWidth = try volParam.width.resolve(screen: 256, parameters: graph.dimensionParameters)
        let pctWidth = try volPct.width.resolve(screen: 256, parameters: graph.dimensionParameters)
        expectEqual(paramWidth, 16)
        expectEqual(pctWidth, 16)
        expectEqual(try requireValue(volParam.depth).resolve(screen: paramWidth, parameters: graph.dimensionParameters), 8)
        expectEqual(try requireValue(volPct.depth).resolve(screen: pctWidth, parameters: graph.dimensionParameters), 8)
    }
}
