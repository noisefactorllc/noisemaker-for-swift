import Foundation
import Testing
@testable import Noisemaker

@Suite(.serialized)
struct UniformBindingTests {
    @Test func testSourceReciprocalGlobalsReachDirectUniformBuffers() throws {
        let pass = GraphPass(id: "classic", program: "classic", raw: .object([]),
            inputs: [], outputs: [], uniforms: [], entryPoint: "main", repeatCount: 1)
        let size = try RenderSize(width: 160, height: 144)
        let aspect = try UniformPlan.direct(.f32).encode(name: "aspectInv", pass: pass,
            frame: .zero, size: size)
        let resolution = try UniformPlan.direct(.vector(.f32, count: 2)).encode(
            name: "invFullResolution", pass: pass, frame: .zero, size: size)
        let expectedAspect = withUnsafeBytes(of: Float(0.9).bitPattern.littleEndian) { Array($0) }
        let expectedX = withUnsafeBytes(of: Float(0.00625).bitPattern.littleEndian) { Array($0) }
        let expectedY = withUnsafeBytes(of: Float(1.0 / 144.0).bitPattern.littleEndian) { Array($0) }
        expectEqual(Array(aspect.prefix(4)), expectedAspect)
        expectEqual(Array(resolution.prefix(8)), expectedX + expectedY)
    }

    @Test func testPackedBytesMatchUpstreamWriter() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let reference = ProcessInfo.processInfo.environment["NM_REFERENCE_EXPORT"].map(URL.init(fileURLWithPath:)) ?? root.appendingPathComponent(".build/reference")
        let corpus = try requireValue(JSONSerialization.jsonObject(with: Data(contentsOf: reference.appendingPathComponent("uniforms.json"))) as? [String: Any])
        let lock = try requireValue(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("parity/reference.json"))) as? [String: String])
        expectEqual(corpus["reference"] as? [String: String], lock)
        let cases = try requireValue(corpus["cases"] as? [[String: Any]])
        expectEqual(cases.count, 4)
        for item in cases {
            let name = try requireValue(item["name"] as? String)
            let slots = try requireValue(item["slots"] as? Int)
            let layout = try GraphValue.decode(requireValue(item["layout"]))
            let fields = try requireValue(GraphValue.decode(requireValue(item["values"])).objectFields)
            let wgsl = "struct Uniforms { data: array<vec4<f32>, \(slots)>, }"
            let plan = try UniformPlan.parse(type: "Uniforms", wgsl: wgsl, layout: layout, program: name)
            let pass = GraphPass(id: name, program: name, raw: .object([]), inputs: [], outputs: [], uniforms: fields, entryPoint: "main", repeatCount: 1)
            let actual = try plan.encode(name: "uniforms", pass: pass,
                frame: FrameState(time: 0.25, delta: 0, frameIndex: 7), size: RenderSize(width: 257, height: 129))
            let expected = try requireValue(item["bytes"] as? [UInt8])
            expectEqual(Array(actual), expected, name)
        }
    }

    @Test func testRejectsOversizedAndNoncontiguousPackedLayoutsBeforeEncoding() throws {
        let layout = GraphValue.object([GraphField(name: "value", value: .object([
            GraphField(name: "slot", value: .number(0)), GraphField(name: "components", value: .string("xz"))]))])
        expectThrows(try UniformPlan.parse(type: "Uniforms",
            wgsl: "struct Uniforms { data: array<vec4<f32>, 1>, }", layout: layout, program: "bad-swizzle"))
        let safe = GraphValue.object([GraphField(name: "value", value: .object([
            GraphField(name: "slot", value: .number(0)), GraphField(name: "components", value: .string("x"))]))])
        expectThrows(try UniformPlan.parse(type: "Uniforms",
            wgsl: "struct Uniforms { data: array<vec4<f32>, 1000000>, }", layout: safe, program: "oversized"))
    }

    @Test func testAuthoredLayoutCanExtendFeedbackShaderMinimum() throws {
        // MNCA shares a seven-slot authored layout across its feedback and
        // display passes, while the feedback WGSL declares only six slots.
        let layout = GraphValue.object([
            GraphField(name: "tileOffset", value: .object([
                GraphField(name: "slot", value: .number(6)),
                GraphField(name: "components", value: .string("xy"))])),
            GraphField(name: "fullResolution", value: .object([
                GraphField(name: "slot", value: .number(6)),
                GraphField(name: "components", value: .string("zw"))]))
        ])
        let wgsl = "struct Uniforms { data: array<vec4<f32>, 6>, }"
        let plan = try UniformPlan.parse(type: "Uniforms", wgsl: wgsl,
            layout: layout, program: "mncaFb")
        guard case .packed(let count, _) = plan else {
            Issue.record("explicit MNCA layout was not packed")
            return
        }
        expectEqual(count, 7)
        let pass = GraphPass(id: "mncaFb", program: "mncaFb", raw: .object([]),
            inputs: [], outputs: [], uniforms: [], entryPoint: "main", repeatCount: 1)
        let bytes = try plan.encode(name: "uniforms", pass: pass, frame: .zero,
            size: RenderSize(width: 257, height: 129))
        expectEqual(bytes.count, 112)
        expectEqual(Array(bytes[96..<104]), [UInt8](repeating: 0, count: 8))
        let widthBytes = withUnsafeBytes(of: Float(257).bitPattern.littleEndian) { Array($0) }
        let heightBytes = withUnsafeBytes(of: Float(129).bitPattern.littleEndian) { Array($0) }
        expectEqual(Array(bytes[104..<108]), widthBytes)
        expectEqual(Array(bytes[108..<112]), heightBytes)

        let largerMinimum = try UniformPlan.parse(type: "Uniforms",
            wgsl: "struct Uniforms { data: array<vec4<f32>, 8>, }",
            layout: layout, program: "mncaFb")
        guard case .packed(let largerCount, _) = largerMinimum else {
            Issue.record("explicit layout with a larger shader minimum was not packed")
            return
        }
        expectEqual(largerCount, 8)
        expectEqual(try largerMinimum.encode(name: "uniforms", pass: pass, frame: .zero,
            size: RenderSize(width: 257, height: 129)).count, 128)
    }

    @Test func testAuthoredLayoutRejectsSlotBeyondUniformBufferLimit() throws {
        let layout = GraphValue.object([GraphField(name: "value", value: .object([
            GraphField(name: "slot", value: .number(4_096)),
            GraphField(name: "components", value: .string("x"))]))])
        expectThrows(try UniformPlan.parse(type: "Uniforms",
            wgsl: "struct Uniforms { data: array<vec4<f32>, 1>, }",
            layout: layout, program: "oversized-slot"))
    }

    @Test func testClonedNullArrayAndScalarUniformsEncodeAsZero() throws {
        let compiler = try NoisemakerCompiler()
        let letGraph = try compiler.compile(source: "search synth\nlet t = [1 / 0, -0, 3, 4]\nremap(zoneCount: 1, zone0_bounds: t).write(o0)\nrender(o0)\n")
        let letPass = try #require(letGraph.passes.first { $0.program.contains("remap") })
        let letProgram = try #require(letGraph.programs[letPass.program])
        let letLayout = letProgram.raw.field("uniformLayout")
        let letPlan = try UniformPlan.parse(type: "Uniforms", wgsl: letProgram.resolvedWGSL,
            layout: letLayout, program: letPass.program)
        let letBytes = try letPlan.encode(name: "uniforms", pass: letPass, frame: .zero,
            size: try RenderSize(width: 64, height: 64))
        expectEqual(letBytes.count, 4_400)
        let boundsSlot = try #require(letLayout?.field("zone0_bounds")?.field("slot")?.numberValue)
        let boundsOffset = Int(boundsSlot) * 16
        let expectedBounds: [UInt8] = [Float(0), Float(0), Float(3), Float(4)].flatMap { value in
            withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) }
        }
        expectEqual(Array(letBytes[boundsOffset..<(boundsOffset + 16)]), expectedBounds)

        // Direct non-finite array control still encodes 4400 bytes with +Infinity in slot 0.
        let directGraph = try compiler.compile(source: "search synth\nremap(zoneCount: 1, zone0_bounds: [1 / 0, -0, 3, 4]).write(o0)\nrender(o0)\n")
        let directPass = try #require(directGraph.passes.first { $0.program.contains("remap") })
        let directProgram = try #require(directGraph.programs[directPass.program])
        let directPlan = try UniformPlan.parse(type: "Uniforms", wgsl: directProgram.resolvedWGSL,
            layout: directProgram.raw.field("uniformLayout"), program: directPass.program)
        let directBytes = try directPlan.encode(name: "uniforms", pass: directPass, frame: .zero,
            size: try RenderSize(width: 64, height: 64))
        expectEqual(directBytes.count, 4_400)

        // Compiled let-bound solid.color (direct vec3, 16 bytes) and media.imageSize (packed, 96 bytes).
        let solidGraph = try compiler.compile(source: "search synth\nlet c = [1 / 0, -0, 0.5]\nsolid(color: c).write(o0)\nrender(o0)\n")
        let solidPass = try #require(solidGraph.passes.first { $0.program.contains("solid") })
        let solidBytes = try UniformPlan.direct(.vector(.f32, count: 3)).encode(name: "color",
            pass: solidPass, frame: .zero, size: try RenderSize(width: 64, height: 64),
            colorUniforms: ["color"])
        expectEqual(solidBytes.count, 16)
        let expectedSolid: [UInt8] = [Float(0), Float(0), Float(0.5)].flatMap { value in
            withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) }
        }
        expectEqual(Array(solidBytes.prefix(12)), expectedSolid)

        let mediaGraph = try compiler.compile(source: "search synth\nlet s = [0 / 0, 3]\nmedia(imageSize: s).write(o0)\nrender(o0)\n")
        let mediaPass = try #require(mediaGraph.passes.first { $0.program.contains("media") })
        let mediaProgram = try #require(mediaGraph.programs[mediaPass.program])
        let mediaLayout = mediaProgram.raw.field("uniformLayout")
        let mediaPlan = try UniformPlan.parse(type: "Uniforms", wgsl: mediaProgram.resolvedWGSL,
            layout: mediaLayout, program: mediaPass.program)
        let mediaBytes = try mediaPlan.encode(name: "uniforms", pass: mediaPass, frame: .zero,
            size: try RenderSize(width: 64, height: 64))
        expectEqual(mediaBytes.count, 96)
        let imgSlot = try #require(mediaLayout?.field("imageSize")?.field("slot")?.numberValue)
        let imgComps = try #require(mediaLayout?.field("imageSize")?.field("components")?.stringValue)
        let imgCompIndex = ["x": 0, "y": 1, "z": 2, "w": 3][String(imgComps.prefix(1))] ?? 0
        let imgOffset = Int(imgSlot) * 16 + imgCompIndex * 4
        let expectedMedia: [UInt8] = [Float(0), Float(3)].flatMap { value in
            withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) }
        }
        expectEqual(Array(mediaBytes[imgOffset..<(imgOffset + 8)]), expectedMedia)

        // Direct scalar and struct vector uniforms with cloned null encode as zero.
        let size = try RenderSize(width: 16, height: 16)
        let nullPass = GraphPass(id: "nullUniforms", program: "test", raw: .object([]),
            inputs: [], outputs: [],
            uniforms: [
                GraphField(name: "speed", value: .null),
                GraphField(name: "color", value: .array([.null, .number(0), .number(3), .number(4)]))
            ],
            entryPoint: "main", repeatCount: 1)
        let directNull = try UniformPlan.direct(.f32).encode(name: "speed", pass: nullPass,
            frame: .zero, size: size)
        expectEqual(Array(directNull), [UInt8](repeating: 0, count: 4))

        let structNull = try UniformPlan.structure([
            UniformField(name: "color", type: .vector(.f32, count: 4))
        ]).encode(name: "u", pass: nullPass, frame: .zero, size: size)
        expectEqual(Array(structNull), expectedBounds)

        // Genuinely nonnumeric array members in packed uniforms still fail.
        let badPass = GraphPass(id: "badPacked", program: "test", raw: .object([]),
            inputs: [], outputs: [],
            uniforms: [GraphField(name: "bounds", value: .array([.string("bad"), .number(1)]))],
            entryPoint: "main", repeatCount: 1)
        let badPlan = UniformPlan.packed(count: 1, [
            PackedUniformEntry(name: "bounds", slot: 0, components: [0, 1])
        ])
        expectThrows(try badPlan.encode(name: "u", pass: badPass, frame: .zero, size: size))
    }
}
