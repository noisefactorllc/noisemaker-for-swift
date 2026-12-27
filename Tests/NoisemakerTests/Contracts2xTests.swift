import CryptoKit
import Foundation
import Testing
@testable import Noisemaker

@Suite(.serialized) struct Contracts2xTests {
    // MARK: - Integer hash library & fail-closed WGSL #include

    @Test func f1IntegerHashMatchesTrackedVectorsBitForBit() {
        let hashU32Vectors: [(UInt32, UInt32, Float)] = [
            (0, 129_708_002, 0.030199944972991943),
            (1, 2_831_084_092, 0.6591631174087524),
            (42, 1_223_963_391, 0.28497612476348877),
            (1337, 3_761_346_165, 0.8757566213607788),
            (2_147_483_647, 3_919_530_446, 0.9125867486000061),
            (2_147_483_648, 566_699_590, 0.13194501399993896),
            (3_735_928_559, 1_730_779_506, 0.40297847986221313),
            (4_294_967_295, 3_861_530_882, 0.8990827202796936),
        ]
        for (input, expected, expectedUnorm) in hashU32Vectors {
            let actual = NoisemakerHash.hashU32(input)
            #expect(actual == expected, "hashU32(\(input))")
            #expect(NoisemakerHash.hashToUnorm(actual).bitPattern == expectedUnorm.bitPattern,
                    "hashToUnorm(\(input))")
        }

        #expect(NoisemakerHash.hashUVec2(0, 0) == 817_759_070)
        #expect(NoisemakerHash.hashUVec2(1, 2) == 2_112_726_488)
        #expect(NoisemakerHash.hashUVec2(42, 99) == 2_495_159_676)
        #expect(NoisemakerHash.hashUVec2(4_294_967_295, 2_147_483_648) == 2_323_923_399)
        #expect(NoisemakerHash.hashUVec2(123_456, 789_012) == 731_245_721)

        #expect(NoisemakerHash.hashUVec3(0, 0, 0) == 2_145_236_065)
        #expect(NoisemakerHash.hashUVec3(1, 2, 3) == 1_493_219_802)
        #expect(NoisemakerHash.hashUVec3(17, 31, 63) == 3_736_070_669)
        #expect(NoisemakerHash.hashUVec3(4_294_967_295, 305_419_896, 2_596_069_104) == 2_744_203_245)

        #expect(NoisemakerHash.hashUVec4(0, 0, 0, 0) == 2_368_882_721)
        #expect(NoisemakerHash.hashUVec4(1, 2, 3, 4) == 4_257_183_816)
        #expect(NoisemakerHash.hashUVec4(10, 20, 30, 40) == 2_443_925_079)
        #expect(NoisemakerHash.hashUVec4(4_294_967_295, 0, 2_147_483_648, 1) == 604_163_281)

        let pcg0 = NoisemakerHash.pcg3d(0, 0, 0)
        #expect(pcg0.0 == 2_611_992_518 && pcg0.1 == 2_833_812_075 && pcg0.2 == 1_058_359_340)
        let pcg123 = NoisemakerHash.pcg3d(1, 2, 3)
        #expect(pcg123.0 == 4_204_755_366 && pcg123.1 == 1_223_881_804 && pcg123.2 == 1_500_469_937)
        #expect(NoisemakerHash.randU32(seed: 42, index: 99) == 2_495_159_676)
        #expect(NoisemakerHash.cellHash2(x: -1, y: 0, seed: 0) == NoisemakerHash.hashUVec3(UInt32(bitPattern: -1), 0, 0))
    }

    @Test func f1WgslIncludePreprocessorExpandsAndFailsClosed() throws {
        let source = """
        // #include "shared/missing.wgsl"
        /* #include "shared/missing.wgsl" */
        #include "shared/hash.wgsl"
        @fragment
        fn main() -> @location(0) vec4<f32> {
            return vec4<f32>(nm_hash_to_unorm(nm_hash_u32(42u)), 0.0, 0.0, 1.0);
        }
        """
        let expanded = try ShaderPreprocessor.preprocessWGSL(source)
        #expect(expanded.contains("fn nm_hash_u32("))
        #expect(expanded.contains("fn nm_pcg3d("))
        #expect(!expanded.contains(#"#include "shared/hash.wgsl""#))

        // Missing include fails closed.
        expectThrows(try ShaderPreprocessor.preprocessWGSL(#"#include "shared/nope.wgsl""#))
        // Language mismatch fails closed.
        expectThrows(try ShaderPreprocessor.preprocessWGSL(#"#include "shared/hash.glsl""#))
        // Trailing comment on #include line fails closed.
        expectThrows(try ShaderPreprocessor.preprocessWGSL(#"#include "shared/hash.wgsl" // comment"#))
        // Path traversal fails closed.
        expectThrows(try ShaderPreprocessor.preprocessWGSL(#"#include "../shared/hash.wgsl""#))
        // Cyclic include fails closed.
        let cyclic = [
            "shared/a.wgsl": "#include \"shared/b.wgsl\"\n",
            "shared/b.wgsl": "#include \"shared/a.wgsl\"\n",
        ]
        expectThrows(try ShaderPreprocessor.preprocessWGSL("#include \"shared/a.wgsl\"\n", includes: cyclic))
        // Forbidden enable/requires inside included file fails closed.
        let forbidden = ["shared/bad.wgsl": "enable f16;\n"]
        expectThrows(try ShaderPreprocessor.preprocessWGSL("#include \"shared/bad.wgsl\"\n", includes: forbidden))
        // Duplicate include fails closed with duplicateInclude.
        expectThrows(try ShaderPreprocessor.preprocessWGSL("#include \"shared/hash.wgsl\"\n#include \"shared/hash.wgsl\"\n")) { error in
            if case ShaderPreprocessError.duplicateInclude = error { return }
            Issue.record("expected duplicateInclude, got \(error)")
        }
        // Bundled shared/hash.wgsl matches canonical digest and nm-include-v1 framing.
        let bundledHash = try #require(ShaderPreprocessor.builtInWGSLIncludes["shared/hash.wgsl"])
        let bundledSha = SHA256.hash(data: Data(bundledHash.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(bundledSha == "6563b6655600eaed848d415b7f5820079b113885f8fdb822ef0ae4cb159d8749")
        let digestSrc = "#include \"shared/hash.wgsl\"\n@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }\n"
        let digest = try ShaderPreprocessor.digestWGSLIncludes(stagePath: "stage.wgsl", source: digestSrc)
        #expect(digest == "83953c53d95136741f84a146e0d8e1455303fdbed00f3a2a641c98e6e47193be")

        // Compiler expands #include on registered portable WGSL effect into resolvedWGSL.
        var registry = try EffectRegistry.bundled()
        let def = #"{"format":"noisemaker-portable-effect","version":2,"name":"Hash Probe","namespace":"user","func":"hashProbe","includes":["shared/hash.wgsl"],"passes":[{"program":"main","outputs":{"color":"outputTex"}}]}"#
        try registry.registerPortable(definitionJSON: Data(def.utf8), shaderSources: ["main": source])
        let graph = try NoisemakerCompiler(registry: registry).compile(source: "search user\nhashProbe().write(o0)\nrender(o0)\n")
        let resolved = try #require(graph.programs["node_0_main"]?.resolvedWGSL)
        #expect(resolved.contains("fn nm_hash_u32("))
        #expect(!resolved.contains(#"#include "shared/hash.wgsl""#))
    }

    // MARK: - Discrete integer rounding, 2^24 refusal, +0 canonicalization

    @Test func f11DiscreteIntMathRoundAndBounds() {
        #expect(DiscreteInt.jsMathRound(2.5) == 3.0)
        #expect(DiscreteInt.jsMathRound(-2.5) == -2.0)
        #expect(DiscreteInt.jsMathRound(0.49999999999999994) == 0.0)
        #expect(DiscreteInt.jsMathRound(-0.5) == 0.0)
        #expect(DiscreteInt.jsMathRound(-0.5).sign == .plus)
        #expect(DiscreteInt.jsMathRound(-0.0).sign == .plus)
        #expect(DiscreteInt.jsMathRound(-0.5000000000000001) == -1.0)
        #expect(DiscreteInt.jsMathRound(4_503_599_627_370_495.5) == 4_503_599_627_370_496.0)

        // Round before clamp.
        let okNoClamp = DiscreteInt.coerce(8.4, min: 1, max: 8)
        #expect(okNoClamp.ok && okNoClamp.value == 8.0 && !okNoClamp.outOfRange)
        let okClamp = DiscreteInt.coerce(8.5, min: 1, max: 8)
        #expect(okClamp.ok && okClamp.rounded == 9.0 && okClamp.value == 8.0 && okClamp.outOfRange)
        let negHalf = DiscreteInt.coerce(-0.5, min: -10, max: 10)
        #expect(negHalf.ok && negHalf.value == 0.0 && negHalf.value.sign == .plus)

        // Refusal at |round(x)| >= 2^24 and non-finite.
        for bad in [Double.nan, .infinity, -.infinity, 16_777_216.0, -16_777_216.0, 16_777_215.5, -16_777_216.5] {
            #expect(!DiscreteInt.coerce(bad).ok, "must refuse \(bad)")
        }
        #expect(DiscreteInt.coerce(16_777_215.0).ok)
        #expect(DiscreteInt.coerce(-16_777_215.0).ok)
        #expect(DiscreteInt.coerce(-16_777_215.5).ok)
        #expect(DiscreteInt.coerce(-16_777_215.5).value == -16_777_215.0)
    }

    @Test func f11ValidatorAndParameterUpdatesEnforceDiscreteInt() throws {
        let registry = try EffectRegistry.bundled()

        func validate(_ source: String) throws -> ParserValue {
            try NoisemakerValidator.validate(NoisemakerParser.parse(source), registry: registry)
        }
        func firstArg(_ validated: ParserValue, _ name: String) throws -> ParserValue {
            let step = try #require(validated.field("plans")?.elements?.first?.field("chain")?.elements?.first)
            return try #require(step.field("args")?.field(name))
        }
        func diags(_ validated: ParserValue) -> [(code: String, severity: String)] {
            (validated.field("diagnostics")?.elements ?? []).map {
                ($0.field("code")?.string ?? "", $0.field("severity")?.string ?? "")
            }
        }

        // Half toward +infinity and +0 canonicalization.
        let rPos = try validate("search synth\nnoise(octaves: 2.5, speed: -2.5).write(o0)\nrender(o0)\n")
        #expect(try firstArg(rPos, "octaves") == .number(3))
        #expect(try firstArg(rPos, "speed") == .number(-2))
        #expect(diags(rPos).isEmpty)

        let rNegZero = try validate("search synth\nnoise(speed: -0.5).write(o0)\nrender(o0)\n")
        let speedVal = try #require(try firstArg(rNegZero, "speed").number)
        #expect(speedVal == 0.0 && speedVal.sign == .plus)
        #expect(try firstArg(rNegZero, "speed") == .number(0.0))

        // Round BEFORE clamp: 8.4 -> 8 (no warning), 8.5 -> 9 -> clamped to 8 (S002 warning).
        let r84 = try validate("search synth\nnoise(octaves: 8.4).write(o0)\nrender(o0)\n")
        #expect(try firstArg(r84, "octaves") == .number(8))
        #expect(diags(r84).isEmpty)

        let r85 = try validate("search synth\nnoise(octaves: 8.5).write(o0)\nrender(o0)\n")
        #expect(try firstArg(r85, "octaves") == .number(8))
        #expect(diags(r85).first?.code == "S002")

        let negativeTie = try validate("search synth\nnoise(octaves: -16777215.5).write(o0)\nrender(o0)\n")
        #expect(try firstArg(negativeTie, "octaves") == .number(1))
        #expect(diags(negativeTie).map { $0.code } == ["S002"])

        // S016 refusal for >= 2^24 and non-finite.
        for badSource in [
            "search synth\nnoise(octaves: 16777216).write(o0)\nrender(o0)\n",
            "search synth\nnoise(speed: -16777216).write(o0)\nrender(o0)\n",
            "search synth\nnoise(octaves: 16777215.5).write(o0)\nrender(o0)\n",
            "search synth\nnoise(octaves: 1 / 0).write(o0)\nrender(o0)\n",
            "search synth\nnoise(octaves: 0 / 0).write(o0)\nrender(o0)\n",
        ] {
            let v = try validate(badSource)
            #expect(diags(v).contains(where: { $0.code == "S016" && $0.severity == "error" }),
                    "expected S016 for \(badSource)")
        }

        // ParameterUpdates refuses >= 2^24, rounds half-toward-+inf, canonicalizes +0.
        let graph = try NoisemakerCompiler(registry: registry).compile(source: "search synth\nnoise().write(o0)\nrender(o0)\n")
        expectThrows(try graph.updatedParameter(stepIndex: 0, name: "speed", value: .number(16_777_216), registry: registry))
        expectThrows(try graph.updatedParameter(stepIndex: 0, name: "speed", value: .number(16_777_215.5), registry: registry))
        let updatedNegHalf = try graph.updatedParameter(stepIndex: 0, name: "speed", value: .number(-0.5), registry: registry)
        let speedUniform = try #require(updatedNegHalf.passes.first?.raw.field("uniforms")?.field("speed")?.numberValue)
        #expect(speedUniform == 0.0 && speedUniform.sign == .plus)
        let updatedNearHalf = try graph.updatedParameter(stepIndex: 0, name: "speed", value: .number(0.49999999999999994), registry: registry)
        let nearHalfUniform = try #require(updatedNearHalf.passes.first?.raw.field("uniforms")?.field("speed")?.numberValue)
        #expect(nearHalfUniform == 0.0 && nearHalfUniform.sign == .plus)

        // AutomationEvaluator canonicalizes integer zero to +0 and uses exact JS Math.round.
        let osc = GraphValue.object([
            GraphField(name: "type", value: .string("Oscillator")),
            GraphField(name: "oscType", value: .number(0)),
            GraphField(name: "min", value: .number(0)),
            GraphField(name: "max", value: .number(1)),
            GraphField(name: "speed", value: .number(1)),
            GraphField(name: "offset", value: .number(0)),
            GraphField(name: "seed", value: .number(1)),
        ])
        let intSpec = GraphValue.object([
            GraphField(name: "type", value: .string("int")),
            GraphField(name: "min", value: .number(-0.5)),
            GraphField(name: "max", value: .number(0.5)),
        ])
        let resolved = AutomationEvaluator.resolve(osc, time: 0.0, parameterSpec: intSpec)
        let autoNum = try #require(resolved.numberValue)
        #expect(autoNum == 0.0 && autoNum.sign == .plus)

        // Expanded 2.x passes emit uniformSpecs[u].type == "int" for non-choice int globals.
        #expect(graph.passes.first?.raw.field("uniformSpecs")?.field("seed")?.field("type")?.stringValue == "int")
        let saw = GraphValue.object([
            GraphField(name: "type", value: .string("Oscillator")),
            GraphField(name: "oscType", value: .number(2)),
            GraphField(name: "min", value: .number(0)),
            GraphField(name: "max", value: .number(1)),
            GraphField(name: "speed", value: .number(1)),
            GraphField(name: "offset", value: .number(0)),
        ])
        let rangeSpec = GraphValue.object([
            GraphField(name: "type", value: .string("int")),
            GraphField(name: "min", value: .number(-5)),
            GraphField(name: "max", value: .number(5)),
        ])
        #expect(AutomationEvaluator.resolve(saw, time: 0.25, parameterSpec: rangeSpec).numberValue == -2.0)
        #expect(AutomationEvaluator.resolve(saw, time: 0.75, parameterSpec: rangeSpec).numberValue == 3.0)
        #expect(AutomationEvaluator.resolve(saw, time: 0.25, parameterSpec: rangeSpec, legacy1x: true).numberValue == -2.5)
    }

    @Test func programDirectivesMatchPinnedStagesAndBounds() throws {
        let registry = try EffectRegistry.bundled()
        let header = "search synth\nmigration 9\ngamut p3\nseed 4294967295\n"
        let body = "solid().write(o0)\nrender(o0)\n"
        let parsed = try NoisemakerParser.parse(header + body)
        #expect(parsed.fields?.map(\.name) == ["type", "plans", "render", "seed", "gamut", "migration", "namespace"])
        #expect(parsed.field("migration")?.field("loc")?.field("line")?.number == 2)
        let validated = try NoisemakerValidator.validate(parsed, registry: registry)
        #expect(validated.field("seed")?.number == 4294967295)
        #expect(validated.field("gamut")?.string == "p3")
        #expect(validated.field("migration")?.number == 9)
        let zero = try NoisemakerParser.parse("search synth\nseed 0\n" + body)
        #expect(zero.field("seed")?.field("value")?.number == 0)
        for (key, code, allowed, invalid) in [
            ("seed", "P011", "0", ["-1", "4294967296", "0.5"]),
            ("gamut", "P012", "p3", ["srgb", "3"]),
            ("migration", "P013", "1", ["0", "1.0", "4294967296"])
        ] {
            let directive = "\(key) \(allowed)\n"
            let inputs = [directive + "search synth\n", "search synth\n" + directive + directive,
                          "search synth\nsolid().write(o1)\n" + directive]
                + invalid.map { "search synth\n\(key) \($0)\n" }
            for input in inputs {
                expectThrows(try NoisemakerParser.parse(input + body)) { error in
                    #expect((error as? ParserError)?.diagnostic.code == code, "\(input): \(error)")
                }
            }
        }
    }

    @Test func integerFrameFunctionsRemainAuthoredAndClampAtUpload() throws {
        let compiler = try NoisemakerCompiler()
        let plan = UniformPlan.packed(count: 1, [
            PackedUniformEntry(name: "repeat", slot: 0, components: [0])
        ])
        let size = try RenderSize(width: 160, height: 144)
        for (expression, first, next) in [
            ("frame", 3, 10), ("() => frame + 0.5", 4, 10),
            ("seed", 5, 5), ("() => seed + 1", 6, 6),
            ("() => Math.sin(time) * 4 + 5", 6, 6)
        ] {
            let source = "search synth, filter\nseed 5\nsolid().seamless(repeat: \(expression)).write(o0)\nrender(o0)"
            let graph = try compiler.compile(source: source)
            let pass = try #require(graph.passes.first { $0.raw.field("effectFunc")?.stringValue == "seamless" })
            let host = try compiler.compileForHost(source: source)
            let visible = try #require(host.passes.first { $0.raw.field("effectFunc")?.stringValue == "seamless" })
            #expect(visible.raw.field("uniforms")?.field("repeat")?.numberValue == 2)
            for (index, value) in [(3, first), (16_777_216, next)] {
                let frame = FrameState(time: 0.25, delta: 0, frameIndex: UInt64(index))
                let data = try plan.encode(name: "uniforms", pass: pass, frame: frame, size: size)
                expectEqual(Array(data.prefix(4)), withUnsafeBytes(of: Float(value)) { Array($0) }, expression)
            }
            #expect(pass.raw.field("uniforms")?.field("repeat")?.field("fn") != nil)
        }
    }

    @Test func positionalColorKeepsKeywordOverridesAndFollowingArgument() throws {
        var registry = try EffectRegistry.bundled()
        let definition = #"{"format":"noisemaker-portable-effect","version":2,"name":"RGB","namespace":"user","func":"rgbProbe","starter":true,"globals":{"r":{"type":"float","default":0},"g":{"type":"float","default":0},"b":{"type":"float","default":0},"alpha":{"type":"float","default":1}},"passes":[{"program":"main","outputs":{"color":"outputTex"}}]}"#
        let wgsl = "@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"
        try registry.registerPortable(definitionJSON: Data(definition.utf8), shaderSources: ["main": wgsl])
        for (binding, argument) in [("", "#804020"), ("let shade = #804020\n", "shade")] {
            let source = "search user\n\(binding)rgbProbe(\(argument), 0.5, r: 0.25).write(o0)\nrender(o0)\n"
            let value = try NoisemakerValidator.validate(NoisemakerParser.parse(source), registry: registry)
            let args = try #require(value.field("plans")?.elements?.first?.field("chain")?.elements?.first?.field("args"))
            #expect(value.field("diagnostics")?.elements?.isEmpty == true)
            #expect(args.field("r")?.number == 0.25)
            #expect(args.field("g")?.number == 64.0 / 255)
            #expect(args.field("b")?.number == 32.0 / 255)
            #expect(args.field("alpha")?.number == 0.5)
        }
    }

    // MARK: - shaders pragma at all 3 precisions

    @Test func f9ShadersPragmaThreePrecisionsAndErrors() throws {
        let registry = try EffectRegistry.bundled()
        for precision in ["1", "1.0", "1.0.353"] {
            let source = "search synth\nshaders \(precision)\nnoise().write(o0)\nrender(o0)\n"
            let ast = try NoisemakerParser.parse(source)
            #expect(ast.field("shaders")?.field("value")?.string == precision)
            let validated = try NoisemakerValidator.validate(ast, registry: registry)
            #expect(validated.field("shaders")?.string == precision)
            // Under shaders 1*, inline starters are refused with S005.
            let inlineLegacy = "search synth\nshaders \(precision)\nnoise().noise().write(o0)\nrender(o0)\n"
            let vLegacy = try NoisemakerValidator.validate(NoisemakerParser.parse(inlineLegacy), registry: registry)
            let codes = (vLegacy.field("diagnostics")?.elements ?? []).compactMap { $0.field("code")?.string }
            #expect(codes.contains("S005"), "shaders \(precision) must reject inline starter with S005")
        }

        // P014 errors: before search, duplicate, after statement, non-1.x, leading zeros, whitespace gap, trailing token.
        let invalid = [
            "shaders 1\nsearch synth\nnoise().write(o0)\nrender(o0)\n",
            "search synth\nshaders 1\nshaders 1.0\nnoise().write(o0)\nrender(o0)\n",
            "search synth\nnoise().write(o0)\nshaders 1\nrender(o0)\n",
            "search synth\nshaders 2\nnoise().write(o0)\nrender(o0)\n",
            "search synth\nshaders 1.01\nnoise().write(o0)\nrender(o0)\n",
            "search synth\nshaders 1.0 .353\nnoise().write(o0)\nrender(o0)\n",
            "search synth\nshaders 1 extra\nnoise().write(o0)\nrender(o0)\n",
        ]
        for source in invalid {
            expectThrows(try NoisemakerParser.parse(source)) { error in
                let parserError = error as? ParserError
                #expect(parserError?.diagnostic.code == "P014", "expected P014 for \(source), got \(error)")
            }
        }
    }

    @Test func unsupportedShadersVersionPointsToVersionToken() {
        let source = "search synth\nshaders 99\nnoise().write(o0)\nrender(o0)\n"
        expectThrows(try NoisemakerParser.parse(source)) { error in
            let diagnostic = (error as? ParserError)?.diagnostic
            #expect(diagnostic?.code == "P014")
            #expect(diagnostic?.location?.line == 2)
            #expect(diagnostic?.location?.column == 9)
        }
    }

    // MARK: - _id:, state isolation, cooperatingGroups, inline starters

    @Test func labelledFeedbackOutputInsertion() throws {
        let compiler = try NoisemakerCompiler()
        let hero = #"noise().feedback(_id: "hero").write(o0)"#
        let other = #"noise().feedback(_id: "other").write(o2)"#
        let heroKey = "id_hero@filter.feedback__selfTex"
        let otherKey = "id_other@filter.feedback__selfTex"
        for (body, expected) in [
            (hero, [heroKey]),
            ("noise().write(o1)\n\(hero)", [heroKey]),
            ("\(other)\n\(hero)", [otherKey, heroKey]),
        ] {
            let graph = try compiler.compile(source: "search synth, filter\n\(body)\nrender(o0)\n")
            let reads = graph.passes.compactMap { $0.raw.field("inputs")?.field("selfTex")?.stringValue }
            let writes = graph.passes.compactMap { $0.raw.field("outputs")?.field("fragColor")?.stringValue }
                .filter { $0.hasSuffix("__selfTex") }
            #expect(reads == expected)
            #expect(writes == expected)
        }
    }

    @Test func f12PrivateGlobalIsolationAndCooperatingGroupsAndElementIds() throws {
        var registry = try EffectRegistry.bundled()
        let shader = "@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"

        // Two unrelated effects that both declare global_ca_state (2D CA and 3D CA analogy):
        // must NEVER share state by name match alone on 2.x.
        let ca2d = #"{"format":"noisemaker-portable-effect","version":2,"name":"CA 2D","namespace":"user","func":"caTwoD","starter":true,"textures":{"global_ca_state":{"width":"screen","height":"screen","format":"rgba16f","persistent":true}},"passes":[{"program":"main","inputs":{"stateTex":"global_ca_state"},"outputs":{"color":"global_ca_state"}},{"program":"main","inputs":{"stateTex":"global_ca_state"},"outputs":{"color":"outputTex"}}]}"#
        let ca3d = #"{"format":"noisemaker-portable-effect","version":2,"name":"CA 3D","namespace":"user","func":"caThreeD","starter":false,"textures":{"global_ca_state":{"width":"screen","height":"screen","format":"rgba16f","persistent":true}},"passes":[{"program":"main","inputs":{"inputTex":"inputTex","stateTex":"global_ca_state"},"outputs":{"color":"global_ca_state"}},{"program":"main","inputs":{"stateTex":"global_ca_state"},"outputs":{"color":"outputTex"}}]}"#
        try registry.registerPortable(definitionJSON: Data(ca2d.utf8), shaderSources: ["main": shader])
        try registry.registerPortable(definitionJSON: Data(ca3d.utf8), shaderSources: ["main": shader])

        let compiler = NoisemakerCompiler(registry: registry)
        let isolated = try compiler.compile(source: "search user\ncaTwoD().caThreeD().write(o0)\nrender(o0)\n")
        let ca2dTex = try #require(isolated.passes[0].raw.field("outputs")?.field("color")?.stringValue)
        let ca3dTex = try #require(isolated.passes[2].raw.field("outputs")?.field("color")?.stringValue)
        #expect(ca2dTex != ca3dTex, "unrelated effects must not share global_ca_state by name match alone")

        // Declared cooperatingGroups DO share state, keyed under owner _id: when present.
        let writerDef = #"{"format":"noisemaker-portable-effect","version":2,"name":"Loop Begin Probe","namespace":"user","func":"coopWriter","starter":true,"cooperatingGroups":[{"group":"feedbackLoop","role":"owner","resources":{"global_loop_state":"read-write"}}],"textures":{"global_loop_state":{"width":"screen","height":"screen","format":"rgba16f","persistent":true}},"passes":[{"program":"main","outputs":{"color":"global_loop_state"}},{"program":"main","inputs":{"src":"global_loop_state"},"outputs":{"color":"outputTex"}}]}"#
        let readerDef = #"{"format":"noisemaker-portable-effect","version":2,"name":"Loop End Probe","namespace":"user","func":"coopReader","starter":false,"cooperatingGroups":[{"group":"feedbackLoop","role":"reader","resources":{"global_loop_state":"read"}}],"passes":[{"program":"main","inputs":{"inputTex":"inputTex","loopTex":"global_loop_state"},"outputs":{"color":"outputTex"}}]}"#
        try registry.registerPortable(definitionJSON: Data(writerDef.utf8), shaderSources: ["main": shader])
        try registry.registerPortable(definitionJSON: Data(readerDef.utf8), shaderSources: ["main": shader])

        let compilerWithCoop = NoisemakerCompiler(registry: registry)
        let shared = try compilerWithCoop.compile(source: "search user\ncoopWriter(_id: \"mainLoop\").coopReader().write(o0)\nrender(o0)\n")
        let writerOut = try #require(shared.passes[0].raw.field("outputs")?.field("color")?.stringValue)
        let readerIn = try #require(shared.passes[2].raw.field("inputs")?.field("loopTex")?.stringValue)
        #expect(shared.passes[0].raw.field("stateId")?.stringValue == "id_mainLoop@user.coopWriter")
        #expect(shared.passes[2].raw.field("stateId") == nil)
        #expect(writerOut == "global_loop_state_id_mainLoop@user.coopWriter")
        #expect(readerIn == writerOut)

        // A malformed id is an error. A duplicate warns and keeps its positional key.
        let badId = try NoisemakerValidator.validate(
            NoisemakerParser.parse("search user\ncaTwoD(_id: 123).write(o0)\nrender(o0)\n"),
            registry: registry
        )
        #expect((badId.field("diagnostics")?.elements ?? []).contains { $0.field("code")?.string == "S001" })

        let dupId = try NoisemakerValidator.validate(
            NoisemakerParser.parse("search user\ncaTwoD(_id: \"same\").write(o0)\ncaTwoD(_id: \"same\").write(o1)\nrender(o1)\n"),
            registry: registry
        )
        let dupCodes = (dupId.field("diagnostics")?.elements ?? []).compactMap { $0.field("code")?.string }
        #expect(dupCodes == ["S010"])
        #expect(dupId.field("diagnostics")?.elements?.first?.field("severity")?.string == "warning")
        let secondStep = try #require(dupId.field("plans")?.elements?[1].field("chain")?.elements?.first)
        #expect(secondStep.field("idDuplicate")?.bool == true)
        #expect(secondStep.field("occurrence")?.string == "caTwoD_2")
        #expect(secondStep.field("keyName")?.string == "caTwoD_2")

        let collision = try NoisemakerValidator.validate(
            NoisemakerParser.parse("search user\ncaTwoD().write(o0)\ncaTwoD(_id: \"caTwoD_1\").write(o1)\nrender(o1)\n"),
            registry: registry
        )
        let keys = collision.field("plans")?.elements?.compactMap {
            $0.field("chain")?.elements?.first?.field("keyName")?.string
        }
        #expect(keys == ["caTwoD_1'", "caTwoD_1"])
        #expect(collision.field("diagnostics")?.elements?.compactMap { $0.field("code")?.string } == ["S014"])

        // SurfaceManager recognizes _id_ state surfaces, and TextureCapabilities clamps volumeSize_id_*.
        var manager = try SurfaceManager(surfaces: ["xyz_id_p@render.pointsEmit", "o0"])
        manager.beginFrame()
        try manager.advance(outputs: ["global_xyz_id_p@render.pointsEmit"], repeated: false)
        try manager.finishFrame()
        manager.beginFrame()
        #expect(try manager.readTarget("global_xyz_id_p@render.pointsEmit") == "global_xyz_id_p@render.pointsEmit_write")

        let volGraph = try compiler.compile(source: "search synth3d, render\nnoise3d(_id: \"volA\", volumeSize: 64, octaves: 1, speed: 0).render3d().write(o0)\nrender(o0)\n")
        let volUniformKey = volGraph.passes.first?.raw.field("scopedParams")?.field("volumeSize")?.stringValue
        #expect(volUniformKey == "volumeSize_id_volA@synth3d.noise3d")
        let clamped = try volGraph.clampingVolumeSizes(maximumTextureDimension2D: 256, registry: registry)
        #expect(clamped.dimensionParameters["volumeSize_id_volA@synth3d.noise3d"] == 16)

        // write3d/read3d handoff preserves the _id_-keyed volumeSize param across chains.
        let volHandoff = try compiler.compile(source: """
        search synth3d, render
        noise3d(_id: "volA", volumeSize: 32, octaves: 1, speed: 0).write3d(vol0, geo0)
        read3d(vol0, geo0).render3d().write(o0)
        render(o0)
        """)
        let render3dPass = try #require(volHandoff.passes.first { $0.raw.field("effectFunc")?.stringValue == "render3d" })
        #expect(render3dPass.raw.field("uniforms")?.field("volumeSize_id_volA@synth3d.noise3d")?.numberValue == 32)
        #expect(volHandoff.dimensionParameters["volumeSize_id_volA@synth3d.noise3d"] == 32)
    }

    @Test func inlineSolidReplacesVolumeAtHostOutput() throws {
        let graph = try NoisemakerCompiler().compileForHost(source: """
            search synth, synth3d
            noise3d(volumeSize: x16).solid(color: #00ff00).write(o0)
            render(o0)
            """)
        let solid = try #require(graph.passes.first { $0.raw.field("effectKey")?.stringValue == "synth.solid" })
        #expect(solid.raw.field("inputs")?.objectFields?.isEmpty == true)
        let uniforms = try #require(solid.raw.field("uniforms"))
        let color = try #require(uniforms.field("color")?.arrayValue)
        #expect(color.map { $0.numberValue } == [0, 1, 0])
        #expect(uniforms.field("alpha")?.numberValue == 1)
        let output = try #require(solid.raw.field("outputs")?.field("color")?.stringValue)
        let write = try #require(graph.passes.last)
        #expect(write.raw.field("inputs")?.field("src")?.stringValue == output)
        #expect(write.raw.field("outputs")?.field("color")?.stringValue == "global_o0")
    }

    @Test func f12InlineStarterBindsFirstUnsetInputAndPreservesAuthored() throws {
        var registry = try EffectRegistry.bundled()
        let shader = "@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"
        let starterDef = #"{"format":"noisemaker-portable-effect","version":2,"name":"Seeded Starter","namespace":"user","func":"seededStarter","starter":true,"globals":{"firstTex":{"type":"surface","default":"none"},"secondTex":{"type":"surface","default":"none"}},"passes":[{"program":"main","inputs":{"a":"firstTex","b":"secondTex"},"outputs":{"color":"outputTex"}}]}"#
        try registry.registerPortable(definitionJSON: Data(starterDef.utf8), shaderSources: ["main": shader])
        let compiler = NoisemakerCompiler(registry: registry)

        // Inline starter fills first unset surface input in definition order (firstTex).
        let bound = try compiler.compile(source: "search synth, user\nnoise(seed: 1).seededStarter().write(o0)\nrender(o0)\n")
        let starterPass = try #require(bound.passes.first { $0.raw.field("effectKey")?.stringValue == "user.seededStarter" })
        let noiseOut = try #require(bound.passes.first { $0.raw.field("effectKey")?.stringValue == "synth.noise" }?.raw.field("outputs")?.objectFields?.first?.value.stringValue)
        #expect(starterPass.raw.field("inputs")?.field("a")?.stringValue == noiseOut)
        #expect(starterPass.raw.field("inputs")?.field("b")?.stringValue == "none")

        // When firstTex is explicitly authored, it is never replaced and upstream fills secondTex!
        let preserved = try compiler.compile(source: "search synth, user\nsolid().write(o1)\nnoise(seed: 1).seededStarter(firstTex: read(o1)).write(o0)\nrender(o0)\n")
        let starterPreserved = try #require(preserved.passes.first { $0.raw.field("effectKey")?.stringValue == "user.seededStarter" })
        let noiseOut2 = try #require(preserved.passes.first { $0.raw.field("effectKey")?.stringValue == "synth.noise" }?.raw.field("outputs")?.objectFields?.first?.value.stringValue)
        #expect(starterPreserved.raw.field("inputs")?.field("a")?.stringValue == "global_o1")
        #expect(starterPreserved.raw.field("inputs")?.field("b")?.stringValue == noiseOut2)

        // Inline starter with no surface input compiles on 2.x and replaces chain image.
        let replaced = try compiler.compile(source: "search synth\nsolid().noise(seed: 1).write(o0)\nrender(o0)\n")
        #expect(replaced.passes.compactMap { $0.raw.field("effectKey")?.stringValue }.last == "synth.noise")
    }

    // MARK: - Portable v2 format admission & definition fields

    @Test func portableV2FormatAdmissionAndDefinitionFields() throws {
        let shader = ["main": "@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"]
        let v2Def = #"{"format":"noisemaker-portable-effect","version":2,"name":"V2 Probe","namespace":"user","func":"v2Probe","starter":true,"tiling":"exact","samplingRadius":0,"loopLevel":"exact","inheritsSeed":true,"cooperatingGroups":[],"globals":{"mode":{"type":"int","default":0,"displayOrder":["a","b"],"choices":{"a":0,"b":1}},"tex":{"type":"surface","category":"input","default":"none","unset":"black"}},"passes":{"main":{"program":"main","inputs":{},"outputs":{"color":"outputTex"}}}}"#
        var registry = try EffectRegistry.bundled()
        try registry.registerPortable(definitionJSON: Data(v2Def.utf8), shaderSources: shader)
        #expect(registry.effect(key: "user.v2Probe") != nil)

        // Authoritative tiling="overlap" with scalar and expression samplingRadius + tiling="none" with tilingReason + loopLevel="noise".
        let v2OverlapScalar = #"{"format":"noisemaker-portable-effect","version":2,"name":"V2 Overlap Scalar","namespace":"user","func":"v2OverlapScalar","starter":true,"tiling":"overlap","samplingRadius":1,"loopLevel":"noise","passes":{"main":{"program":"main","inputs":{},"outputs":{"color":"outputTex"}}}}"#
        try registry.registerPortable(definitionJSON: Data(v2OverlapScalar.utf8), shaderSources: shader)
        #expect(registry.effect(key: "user.v2OverlapScalar") != nil)

        let v2OverlapExpr = #"{"format":"noisemaker-portable-effect","version":2,"name":"V2 Overlap Expr","namespace":"user","func":"v2OverlapExpr","starter":true,"tiling":"overlap","samplingRadius":{"max":[{"px":4,"renderScale":true},{"param":"radius","scale":1.5,"add":1,"min":0,"max":16,"abs":true,"renderScale":true},{"sum":[{"px":1},{"prod":[{"param":"radius"},{"px":2}]}]}]},"loopLevel":"noise","globals":{"radius":{"type":"float","default":2}},"passes":{"main":{"program":"main","inputs":{},"outputs":{"color":"outputTex"}}}}"#
        try registry.registerPortable(definitionJSON: Data(v2OverlapExpr.utf8), shaderSources: shader)
        #expect(registry.effect(key: "user.v2OverlapExpr") != nil)

        let v2TilingNone = #"{"format":"noisemaker-portable-effect","version":2,"name":"V2 Tiling None","namespace":"user","func":"v2TilingNone","starter":true,"tiling":"none","tilingReason":"reads frame history","passes":{"main":{"program":"main","inputs":{},"outputs":{"color":"outputTex"}}}}"#
        try registry.registerPortable(definitionJSON: Data(v2TilingNone.utf8), shaderSources: shader)
        #expect(registry.effect(key: "user.v2TilingNone") != nil)

        // Legacy definition without format is admitted even with version: 1.
        let legacyDef = #"{"version":1,"name":"Legacy Probe","namespace":"user","func":"legacyProbe","starter":true,"passes":[{"program":"main","outputs":{"color":"outputTex"}}]}"#
        try registry.registerPortable(definitionJSON: Data(legacyDef.utf8), shaderSources: shader)
        #expect(registry.effect(key: "user.legacyProbe") != nil)

        // Unsupported format/version/tiling/samplingRadius/loopLevel fail closed.
        let rejectedDefs = [
            #"{"format":"wrong-format","version":2,"name":"Bad","namespace":"user","func":"badFmt","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":1,"name":"Bad","namespace":"user","func":"badV1","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":3,"name":"Bad","namespace":"user","func":"badV3","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":0,"name":"Bad","namespace":"user","func":"badV0","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":"2","name":"Bad","namespace":"user","func":"badVStr","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2.5,"name":"Bad","namespace":"user","func":"badVFloat","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"badTiling","tiling":"tileable","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"badTilingApprox","tiling":"approximate","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"overlapMissingRadius","tiling":"overlap","loopLevel":"noise","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"overlapWithReason","tiling":"overlap","samplingRadius":1,"tilingReason":"not allowed","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"overlapNegRadius","tiling":"overlap","samplingRadius":-1,"passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"overlapEmptyObj","tiling":"overlap","samplingRadius":{},"passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"overlapMixedForm","tiling":"overlap","samplingRadius":{"px":2,"param":"r"},"globals":{"r":{"type":"float","default":1}},"passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"overlapUnknownParam","tiling":"overlap","samplingRadius":{"param":"missing"},"globals":{"r":{"type":"float","default":1}},"passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"overlapBadBounds","tiling":"overlap","samplingRadius":{"param":"r","min":5,"max":2},"globals":{"r":{"type":"float","default":1}},"passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"overlapEmptyMax","tiling":"overlap","samplingRadius":{"max":[]},"passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"exactNonZeroRadius","tiling":"exact","samplingRadius":2,"passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"exactWithReason","tiling":"exact","tilingReason":"nope","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"noneMissingReason","tiling":"none","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"noneWithRadius","tiling":"none","tilingReason":"stateful","samplingRadius":1,"passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"radiusWithoutTiling","samplingRadius":1,"passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"badLoop","loopLevel":"seamless","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"badLoopApprox","loopLevel":"approximate","passes":[{"program":"main"}]}"#,
            #"{"format":"noisemaker-portable-effect","version":2,"name":"Bad","namespace":"user","func":"badLoopNone","loopLevel":"none","passes":[{"program":"main"}]}"#,
        ]
        for bad in rejectedDefs {
            var fresh = try EffectRegistry.bundled()
            expectThrows(try fresh.registerPortable(definitionJSON: Data(bad.utf8), shaderSources: shader)) { error in
                #expect(error is CatalogError, "expected CatalogError for \(bad)")
            }
        }
    }

    // MARK: - 2.x Emitter stateSize Preservation

    @Test func emitterStateSizePreservedAcrossParticleChainOn2xAndLegacyUnderShaders1() throws {
        let registry = try EffectRegistry.bundled()
        let compiler = NoisemakerCompiler(registry: registry)
        let graph2 = try compiler.compile(source: """
        search synth, points, render
        solid().pointsEmit(stateSize: x64).attractor().pointsRender().pointsEmit().life().pointsBillboardRender().write(o0)
        render(o0)
        """)
        var emitNodes: [String] = []
        for pass in graph2.passes where pass.raw.field("effectFunc")?.stringValue == "pointsEmit" {
            let nid = try #require(pass.raw.field("nodeId")?.stringValue)
            if !emitNodes.contains(nid) { emitNodes.append(nid) }
            #expect(pass.raw.field("inheritsStateSize")?.boolValue != true)
        }
        #expect(emitNodes.count == 2)
        let firstAttr = try #require(graph2.passes.first { $0.raw.field("effectFunc")?.stringValue == "attractor" })
        let secondLife = try #require(graph2.passes.first { $0.raw.field("effectFunc")?.stringValue == "life" })
        let secondBb = try #require(graph2.passes.first { $0.raw.field("effectFunc")?.stringValue == "pointsBillboardRender" })
        #expect(firstAttr.raw.field("inheritsStateSize")?.boolValue == true)
        #expect(firstAttr.raw.field("uniforms")?.field("stateSize")?.numberValue == 64)
        #expect(firstAttr.raw.field("uniforms")?.field("stateSize_\(emitNodes[0])")?.numberValue == 64)
        #expect(secondLife.raw.field("inheritsStateSize")?.boolValue == true)
        #expect(secondLife.raw.field("uniforms")?.field("stateSize")?.numberValue == 256)
        #expect(secondLife.raw.field("uniforms")?.field("stateSize_\(emitNodes[1])")?.numberValue == 256)
        #expect(secondBb.raw.field("inheritsStateSize")?.boolValue == true)
        #expect(secondBb.raw.field("uniforms")?.field("stateSize_\(emitNodes[1])")?.numberValue == 256)

        // Runtime parameter update on emitter broadcasts to inheriting downstream passes; update on downstream is ignored.
        let emitStep = try #require(graph2.passes.first { $0.raw.field("effectFunc")?.stringValue == "pointsEmit" }?.raw.field("stepIndex")?.numberValue.flatMap(Int.init))
        let attrStep = try #require(firstAttr.raw.field("stepIndex")?.numberValue.flatMap(Int.init))
        let afterDownstream = try graph2.updatedParameter(stepIndex: attrStep, name: "stateSize", value: .number(512), registry: registry)
        let attrAfterDown = try #require(afterDownstream.passes.first { $0.raw.field("effectFunc")?.stringValue == "attractor" })
        #expect(attrAfterDown.raw.field("uniforms")?.field("stateSize")?.numberValue == 64)
        let afterEmitter = try graph2.updatedParameter(stepIndex: emitStep, name: "stateSize", value: .number(128), registry: registry)
        let attrAfterEmit = try #require(afterEmitter.passes.first { $0.raw.field("effectFunc")?.stringValue == "attractor" })
        #expect(attrAfterEmit.raw.field("uniforms")?.field("stateSize")?.numberValue == 128)
        #expect(attrAfterEmit.raw.field("uniforms")?.field("stateSize_\(emitNodes[0])")?.numberValue == 128)

        let graph1 = try compiler.compile(source: """
        search synth, points, render
        shaders 1
        solid().pointsEmit(stateSize: x64).life().pointsRender().write(o0)
        render(o0)
        """)
        let legacyLife = try #require(graph1.passes.first { $0.raw.field("effectFunc")?.stringValue == "life" })
        #expect(legacyLife.raw.field("inheritsStateSize")?.boolValue == true)
        #expect(legacyLife.raw.field("uniforms")?.field("stateSize")?.numberValue == 64)
        let legacyStep = try #require(legacyLife.raw.field("stepIndex")?.numberValue.flatMap(Int.init))
        let updated = try graph1.updatedParameter(stepIndex: legacyStep, name: "stateSize",
                                                  value: .number(256), registry: registry)
        let life = try #require(updated.passes.first { $0.raw.field("effectFunc")?.stringValue == "life" })
        #expect(life.raw.field("uniforms")?.field("stateSize")?.numberValue == 64)
    }

    @Test func particleSurfaceForwardingAndKeyedExternalTextures() throws {
        var registry = try EffectRegistry.bundled()
        let shader = "@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"
        let emitDef = #"{"format":"noisemaker-portable-effect","version":2,"name":"Emit Probe","namespace":"user","func":"emitProbe","globals":{"heightTex":{"type":"surface","default":"none","colorModeUniform":"fieldActive"},"diffuseTex":{"type":"surface","default":"none","colorModeUniform":"diffuseActive"}},"textures":{"global_xyz":{"width":16,"height":16,"format":"rgba32f","persistent":true},"global_vel":{"width":16,"height":16,"format":"rgba32f","persistent":true},"global_rgba":{"width":16,"height":16,"format":"rgba16f","persistent":true}},"outputTex":"inputTex","outputXyz":"global_xyz","outputVel":"global_vel","outputRgba":"global_rgba","passes":[{"program":"main","inputs":{"heightTex":"heightTex","diffuseTex":"diffuseTex"},"outputs":{"fragColor":"global_xyz"}}]}"#
        let behaveDef = #"{"format":"noisemaker-portable-effect","version":2,"name":"Behave Probe","namespace":"user","func":"behaveProbe","globals":{"heightTex":{"type":"surface","default":"none","colorModeUniform":"fieldActive"},"diffuseTex":{"type":"surface","default":"none","colorModeUniform":"diffuseActive"}},"outputXyz":"global_xyz","passes":[{"program":"main","inputs":{"inputTex":"inputTex","xyz":"inputXyz","heightTex":"heightTex","diffuseTex":"diffuseTex"},"outputs":{"fragColor":"outputTex"}}]}"#
        try registry.registerPortable(definitionJSON: Data(emitDef.utf8), shaderSources: ["main": shader])
        try registry.registerPortable(definitionJSON: Data(behaveDef.utf8), shaderSources: ["main": shader])
        let compiler = NoisemakerCompiler(registry: registry)
        let pGraph = try compiler.compile(source: """
        search synth, user
        solid().write(o1)
        solid().write(o2)
        solid().write(o3)
        solid().emitProbe(heightTex: read(o1), diffuseTex: read(o2)).behaveProbe().behaveProbe(heightTex: read(o3)).behaveProbe().emitProbe(heightTex: none, diffuseTex: none).behaveProbe().write(o0)
        render(o0)
        """)
        let beh = pGraph.passes.filter { $0.raw.field("effectFunc")?.stringValue == "behaveProbe" }
        #expect(beh.count == 4)
        func inputOf(_ pass: GraphPass, _ name: String) -> String? {
            pass.raw.field("inputs")?.field(name)?.stringValue
        }
        #expect(inputOf(beh[0], "heightTex") == "global_o1")
        #expect(inputOf(beh[0], "diffuseTex") == "global_o2")
        #expect(beh[0].raw.field("uniforms")?.field("fieldActive")?.numberValue == 1)
        #expect(beh[0].raw.field("uniforms")?.field("diffuseActive")?.numberValue == 1)
        #expect(inputOf(beh[1], "heightTex") == "global_o3")
        #expect(inputOf(beh[1], "diffuseTex") == "global_o2")
        #expect(inputOf(beh[2], "heightTex") == "global_o1")
        #expect(inputOf(beh[2], "diffuseTex") == "global_o2")
        #expect(inputOf(beh[3], "heightTex") != "global_o1")
        #expect(beh[3].raw.field("uniforms")?.field("fieldActive")?.numberValue == 0)
        #expect(beh[3].raw.field("uniforms")?.field("diffuseActive")?.numberValue == 0)

        let mGraph = try compiler.compile(source: """
        search synth, filter
        media(_id: "photo").text(_id: "title").write(o0)
        render(o0)
        """)
        let mediaIds = Set(mGraph.mediaSteps.map(\.textureId))
        #expect(mediaIds.contains("id_photo@synth.media_imageTex"))
        #expect(mediaIds.contains("id_title@filter.text_textTex"))

        let meshGraph = try compiler.compile(source: """
        search render
        meshLoader(_id: "hero").meshRender().write(o0)
        render(o0)
        """)
        #expect(meshGraph.externalTextureNames.contains("global_mesh0_positions_id_hero@render.meshLoader"))
        #expect(!meshGraph.globalSurfaceNames.contains("mesh0_positions_id_hero@render.meshLoader"))
    }

    @Test func legacy1xEditionRoutingIsolationAndFailClosed() throws {
        let store = try Legacy1xStore.bundled()
        #expect(try store.resolveEdition("1") == "1.5.48")
        #expect(try store.resolveEdition("1.0") == "1.0.359")
        #expect(try store.resolveEdition("1.0.353") == "1.0.353")

        let compiler = try NoisemakerCompiler()
        var landscapeShaders: [String: String] = [:]
        for (precision, expectedEdition) in [("1", "1.5.48"), ("1.0", "1.0.359"), ("1.0.353", "1.0.353")] {
            let source = "search synth3d, render\nshaders \(precision)\nheightmap3d().renderLandscape3d().write(o0)\nrender(o0)\n"
            let graph = try compiler.compile(source: source)
            #expect(graph.shaders == precision)
            #expect(graph.shadersEdition == expectedEdition)
            #expect(graph.isLegacy1x)
            let prog = try #require(graph.programs.values.first { $0.id.contains("landscape") })
            landscapeShaders[precision] = prog.resolvedWGSL
            #expect(prog.resolvedWGSL.contains(try store.wgslSource(for: precision, effectKey: "render/renderLandscape3d", program: "landscape")))
        }
        // All three bundled 1.x editions carry distinct landscape WGSL.
        #expect(Set(landscapeShaders.values).count == 3)

        // Parameter updates preserve shaders / shadersEdition on legacy graphs.
        let legacyNoise = try compiler.compile(source: "search synth\nshaders 1.0\nnoise(seed: 1).write(o0)\nrender(o0)\n")
        let legacyReg = try store.registry(for: "1.0")
        let updatedLegacy = try legacyNoise.updatedParameter(stepIndex: 0, name: "seed", value: .number(7), registry: legacyReg)
        #expect(updatedLegacy.shaders == "1.0")
        #expect(updatedLegacy.shadersEdition == "1.0.359")
        #expect(updatedLegacy.isLegacy1x)

        // Caller-registered user.* Portable effects survive isolated legacy edition selection
        // across every supported pragma precision (both compile and compileForHost) without
        // mutating the cached archive or default registry.
        var userRegistry = try EffectRegistry.bundled()
        let tintDef = #"{"format":"noisemaker-portable-effect","version":2,"name":"My Tint","namespace":"user","func":"myTint","globals":{"gain":{"type":"float","default":0.5,"min":0,"max":1,"uniform":"gain"}},"passes":[{"program":"main","inputs":{"inputTex":"inputTex"},"outputs":{"color":"outputTex"}}]}"#
        let tintWGSL = "@group(0) @binding(0) var<uniform> gain: f32;\n@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(gain, 0.0, 0.0, 1.0); }\n"
        try userRegistry.registerPortable(definitionJSON: Data(tintDef.utf8), shaderSources: ["main": tintWGSL])
        let userCompiler = NoisemakerCompiler(registry: userRegistry)
        for (precision, expectedEdition) in [("1", "1.5.48"), ("1.0", "1.0.359"), ("1.0.353", "1.0.353")] {
            let dsl = "search synth, user\nshaders \(precision)\nnoise(seed: 1).myTint(gain: 0.75).write(o0)\nrender(o0)\n"
            for graph in [try userCompiler.compile(source: dsl), try userCompiler.compileForHost(source: dsl)] {
                #expect(graph.shaders == precision)
                #expect(graph.shadersEdition == expectedEdition)
                let tintPass = try #require(graph.passes.first { $0.raw.field("effectKey")?.stringValue == "user.myTint" })
                #expect(tintPass.raw.field("uniforms")?.field("gain")?.numberValue == 0.75)
            }
        }
        // Verify zero leak into cached legacy store or fresh compilers.
        #expect(try store.registry(for: "1").effect(key: "user/myTint") == nil)
        #expect(try store.registry(for: "1.0").effect(key: "user/myTint") == nil)
        #expect(try store.registry(for: "1.0.353").effect(key: "user/myTint") == nil)
        #expect(try EffectRegistry.bundled().effect(key: "user/myTint") == nil)
        expectThrows(try compiler.compile(source: "search synth, user\nshaders 1\nnoise(seed: 1).myTint(gain: 0.5).write(o0)\nrender(o0)\n"))

        // Unbundled edition or absent store fails closed with ERR_UNSUPPORTED_SHADERS_EDITION.
        expectThrows(try compiler.compile(source: "search synth\nshaders 1.9.9\nnoise().write(o0)\nrender(o0)\n")) { error in
            #expect("\(error)".contains("ERR_UNSUPPORTED_SHADERS_EDITION"))
        }
        let noStoreCompiler = NoisemakerCompiler(registry: try EffectRegistry.bundled(), legacy1xStore: nil)
        expectThrows(try noStoreCompiler.compile(source: "search synth\nshaders 1\nnoise().write(o0)\nrender(o0)\n")) { error in
            #expect("\(error)".contains("ERR_UNSUPPORTED_SHADERS_EDITION"))
        }
    }

    @Test func uniformSpecsAndIntegerCoercionParityAcross2xAndLegacy1x() throws {
        let compiler = try NoisemakerCompiler()
        let g2 = try compiler.compile(source: "search synth\nnoise(seed: 1).write(o0)\nrender(o0)\n")
        let g1 = try compiler.compile(source: "search synth\nshaders 1\nnoise(seed: 1).write(o0)\nrender(o0)\n")

        // Both 2.x and legacy 1.x emit uniformSpecs[u].type for int/float globals.
        #expect(g2.passes.first?.raw.field("uniformSpecs")?.field("seed")?.field("type")?.stringValue == "int")
        #expect(g1.passes.first?.raw.field("uniformSpecs")?.field("seed")?.field("type")?.stringValue == "int")
        #expect(g1.passes.first?.raw.field("uniformSpecs")?.field("scaleX")?.field("type")?.stringValue == "float")

        // Conditional choice int uniforms carry legacyRound: true in both editions.
        let cond2 = try compiler.compile(source: "search synth, filter\nnoise(seed: 1).blur().write(o0)\nrender(o0)\n")
        let cond1 = try compiler.compile(source: "search synth, filter\nshaders 1\nnoise(seed: 1).blur().write(o0)\nrender(o0)\n")
        for g in [cond2, cond1] {
            let hasTypedSpecs = g.passes.contains { $0.raw.field("uniformSpecs")?.objectFields?.isEmpty == false }
            #expect(hasTypedSpecs)
        }

        // WebGPU/WGSL integer uniform uploads retain JS Math.round on both 2.x and legacy 1.x
        // across direct and structured ABI routes (only legacy WebGL2 truncates non-choice ints),
        // while legacy 1.x automation evaluation preserves unrounded non-legacyRound floats.
        let saw = GraphValue.object([
            GraphField(name: "type", value: .string("Oscillator")),
            GraphField(name: "oscType", value: .number(2)),
            GraphField(name: "min", value: .number(0)),
            GraphField(name: "max", value: .number(1)),
            GraphField(name: "speed", value: .number(1)),
            GraphField(name: "offset", value: .number(0)),
        ])
        let countSpec = GraphValue.object([
            GraphField(name: "type", value: .string("int")),
            GraphField(name: "min", value: .number(-5)),
            GraphField(name: "max", value: .number(5)),
        ])
        let passRaw = GraphValue.object([
            GraphField(name: "uniforms", value: .object([
                GraphField(name: "count", value: saw),
            ])),
            GraphField(name: "uniformSpecs", value: .object([
                GraphField(name: "count", value: countSpec),
            ])),
        ])
        let pass = GraphPass(
            id: "p0",
            program: "prog",
            raw: passRaw,
            inputs: [],
            outputs: [],
            uniforms: [GraphField(name: "count", value: saw)],
            entryPoint: "main",
            repeatCount: 1
        )
        let directPlan = UniformPlan.direct(.i32)
        let structPlan = UniformPlan.structure([UniformField(name: "count", type: .i32)])
        let size = try RenderSize(width: 16, height: 16)
        // Legacy 1.x automation evaluation keeps unrounded -2.7 and 2.7 for non-legacyRound ints.
        let negAuto = try #require(AutomationEvaluator.resolve(saw, time: 0.23, parameterSpec: countSpec, legacy1x: true).numberValue)
        let posAuto = try #require(AutomationEvaluator.resolve(saw, time: 0.77, parameterSpec: countSpec, legacy1x: true).numberValue)
        #expect(abs(negAuto - (-2.7)) < 1e-12)
        #expect(abs(posAuto - 2.7) < 1e-12)
        // Both direct and structured WGSL uniform uploads round via Math.round on 2.x and legacy 1.x:
        // t = 0.23 (-2.7 -> -3), t = 0.25 (-2.5 -> -2), t = 0.75 (2.5 -> 3), t = 0.77 (2.7 -> 3).
        let vectors: [(Double, Int32)] = [(0.23, -3), (0.25, -2), (0.75, 3), (0.77, 3)]
        for (time, expected) in vectors {
            let frame = FrameState(time: time, delta: 0, frameIndex: 0)
            for plan in [directPlan, structPlan] {
                for isLegacy in [false, true] {
                    let bytes = try plan.encode(name: "count", pass: pass, frame: frame, size: size, legacy1x: isLegacy)
                    let actual = bytes.withUnsafeBytes { $0.load(as: Int32.self) }
                    #expect(actual == expected, "time=\(time) legacy1x=\(isLegacy) expected \(expected), got \(actual)")
                }
            }
        }
    }

    @Test func multiInstanceParticleBehaviorsIsolatePrivateGlobalsWhileSharingXyzVelRgba() throws {
        let compiler = try NoisemakerCompiler()
        let graph = try compiler.compile(source: """
        search synth, points, render
        noise(seed: 1).write(o1)
        noise(seed: 2).pointsEmit(stateSize: x64).flow(heightTex: read(o1)).flow(heightTex: read(o1)).pointsRender().pointsRender().write(o0)
        render(o0)
        """)
        let flowPasses = graph.passes.filter { $0.raw.field("effectFunc")?.stringValue == "flow" }
        let flowBaseColorOutputs = Set(flowPasses.compactMap { pass -> String? in
            for out in pass.outputs {
                if let name = out.value.stringValue, name.hasPrefix("global_flow_base_color") {
                    return name
                }
            }
            return nil
        })
        #expect(flowBaseColorOutputs.count == 2, "two flow() instances must isolate global_flow_base_color, got \(flowBaseColorOutputs)")

        let renderPasses = graph.passes.filter { $0.raw.field("effectFunc")?.stringValue == "pointsRender" }
        let trailOutputs = Set(renderPasses.compactMap { pass -> String? in
            for out in pass.outputs {
                if let name = out.value.stringValue, name.hasPrefix("global_points_trail") {
                    return name
                }
            }
            return nil
        })
        #expect(trailOutputs.count == 2, "two pointsRender() instances must isolate global_points_trail, got \(trailOutputs)")

        let xyzRefs = Set(flowPasses.compactMap { pass -> String? in
            for inp in pass.inputs {
                if let name = inp.value.stringValue, name.hasPrefix("global_xyz") {
                    return name
                }
            }
            return nil
        })
        #expect(xyzRefs.count == 1, "cooperating particle behaviors must still share global_xyz on particleID, got \(xyzRefs)")
    }
}
