import Foundation
import Metal
import Testing
@testable import Noisemaker

@Suite(.serialized)
struct TrianglesPassGPUTests {
    private let clearBlack: [Float] = [0, 0, 0, 0]
    private let red: [Float] = [1, 0, 0, 1]
    private let green: [Float] = [0, 1, 0, 1]
    private let blue: [Float] = [0, 0, 1, 1]
    private let yellow: [Float] = [1, 1, 0, 1]

    /// Combined vertex + fragment shader emitting two clockwise triangles:
    /// vertices 0..2 cover the left half in red; vertices 3..5 cover the right half in blue.
    private func twoTrianglesWGSL(withMeshInput: Bool = false) -> String {
        let meshDecl = withMeshInput
            ? "@group(0) @binding(0) var meshPositions: texture_2d<f32>;\n"
            : ""
        let meshTouch = withMeshInput
            ? "    let _dims = textureDimensions(meshPositions, 0);\n    let _bias = f32(_dims.x) * 0.0;\n"
            : "    let _bias = 0.0;\n"
        return """
        \(meshDecl)struct VertexOutput {
            @builtin(position) position: vec4<f32>,
            @location(0) color: vec4<f32>,
        };

        @vertex fn vs_main(@builtin(vertex_index) vertexIndex: u32) -> VertexOutput {
            var positions = array<vec2<f32>, 6>(
                vec2<f32>(-1.0,  1.0),
                vec2<f32>( 0.0,  1.0),
                vec2<f32>(-1.0, -1.0),
                vec2<f32>( 0.0,  1.0),
                vec2<f32>( 1.0,  1.0),
                vec2<f32>( 0.0, -1.0)
            );
            let idx = min(vertexIndex, 5u);
            var out: VertexOutput;
        \(meshTouch)    out.position = vec4<f32>(positions[idx], 0.5 + _bias, 1.0);
            out.color = select(vec4<f32>(0.0, 0.0, 1.0, 1.0), vec4<f32>(1.0, 0.0, 0.0, 1.0), vertexIndex < 3u);
            return out;
        }

        @fragment fn main(in: VertexOutput) -> @location(0) vec4<f32> {
            return in.color;
        }
        """
    }

    /// Full-screen clockwise triangle at constant clip depth `z`.
    private func fullScreenDepthWGSL(z: Float, color: [Float]) -> String {
        """
        struct VertexOutput {
            @builtin(position) position: vec4<f32>,
        };

        @vertex fn vs_main(@builtin(vertex_index) vertexIndex: u32) -> VertexOutput {
            var positions = array<vec2<f32>, 3>(
                vec2<f32>(-1.0,  1.0),
                vec2<f32>( 3.0,  1.0),
                vec2<f32>(-1.0, -3.0)
            );
            var out: VertexOutput;
            out.position = vec4<f32>(positions[min(vertexIndex, 2u)], \(z), 1.0);
            return out;
        }

        @fragment fn main() -> @location(0) vec4<f32> {
            return vec4<f32>(\(color[0]), \(color[1]), \(color[2]), \(color[3]));
        }
        """
    }

    /// Left-half clockwise triangle at constant clip depth `z`.
    private func leftHalfDepthWGSL(z: Float, color: [Float]) -> String {
        """
        struct VertexOutput {
            @builtin(position) position: vec4<f32>,
        };

        @vertex fn vs_main(@builtin(vertex_index) vertexIndex: u32) -> VertexOutput {
            var positions = array<vec2<f32>, 3>(
                vec2<f32>(-1.0,  1.0),
                vec2<f32>( 0.0,  1.0),
                vec2<f32>(-1.0, -1.0)
            );
            var out: VertexOutput;
            out.position = vec4<f32>(positions[min(vertexIndex, 2u)], \(z), 1.0);
            return out;
        }

        @fragment fn main() -> @location(0) vec4<f32> {
            return vec4<f32>(\(color[0]), \(color[1]), \(color[2]), \(color[3]));
        }
        """
    }

    /// Full-screen clockwise MRT triangle at constant clip depth `z`.
    private func fullScreenDepthMRTWGSL(z: Float, first: [Float], second: [Float]) -> String {
        """
        struct VertexOutput {
            @builtin(position) position: vec4<f32>,
        };

        struct FragmentOutput {
            @location(0) color: vec4<f32>,
            @location(1) extra: vec4<f32>,
        };

        @vertex fn vs_main(@builtin(vertex_index) vertexIndex: u32) -> VertexOutput {
            var positions = array<vec2<f32>, 3>(
                vec2<f32>(-1.0,  1.0),
                vec2<f32>( 3.0,  1.0),
                vec2<f32>(-1.0, -3.0)
            );
            var out: VertexOutput;
            out.position = vec4<f32>(positions[min(vertexIndex, 2u)], \(z), 1.0);
            return out;
        }

        @fragment fn main() -> FragmentOutput {
            return FragmentOutput(
                vec4<f32>(\(first[0]), \(first[1]), \(first[2]), \(first[3])),
                vec4<f32>(\(second[0]), \(second[1]), \(second[2]), \(second[3]))
            );
        }
        """
    }

    private func showWGSL() -> String {
        """
        @group(0) @binding(0) var src: texture_2d<f32>;
        @fragment fn main(@builtin(position) p: vec4<f32>) -> @location(0) vec4<f32> {
            return textureLoad(src, vec2<i32>(i32(p.x), i32(p.y)), 0);
        }
        """
    }

    private func solidWGSL() -> String {
        """
        @fragment fn main() -> @location(0) vec4<f32> {
            return vec4<f32>(0.0, 0.0, 0.0, 1.0);
        }
        """
    }

    private func makeRenderer(_ definition: String, shaders: [(String, String)],
                              call: String, size: Int = 64) throws -> NoisemakerRenderer {
        let device = try requireValue(MTLCreateSystemDefaultDevice(), "Native Metal host required")
        var registry = try EffectRegistry.bundled()
        try registry.registerPortable(definitionJSON: Data(definition.utf8),
            orderedShaderSources: shaders)
        let compiler = NoisemakerCompiler(registry: registry)
        let source = "search user\n\(call).write(o0)\nrender(o0)\n"
        let graph = try compiler.compile(source: source)
        return try NoisemakerRenderer(device: device, graph: graph,
            size: RenderSize(width: size, height: size),
            defaultVertexWGSL: try requireValue(registry.defaultVertex.field("wgsl")?.stringValue),
            registry: registry)
    }

    private struct Readback {
        let width: Int
        let height: Int
        let buffer: MTLBuffer

        func pixel(_ x: Int, _ y: Int) -> [Float] {
            let row = ((width * 8 + 255) / 256) * 256
            let words = buffer.contents().assumingMemoryBound(to: UInt16.self)
            let base = (y * row) / 2 + x * 4
            return (0..<4).map { Float(Float16(bitPattern: words[base + $0])) }
        }
    }

    private func readback(_ texture: MTLTexture, device: MTLDevice,
                          command: MTLCommandBuffer) throws -> Readback {
        let row = ((texture.width * 8 + 255) / 256) * 256
        let buffer = try requireValue(device.makeBuffer(length: row * texture.height,
            options: .storageModeShared))
        let blit = try requireValue(command.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
            to: buffer, destinationOffset: 0, destinationBytesPerRow: row,
            destinationBytesPerImage: row * texture.height)
        blit.endEncoding()
        return Readback(width: texture.width, height: texture.height, buffer: buffer)
    }

    private func render(_ renderer: NoisemakerRenderer,
                        queue: MTLCommandQueue? = nil,
                        frame: FrameState = .zero,
                        auxKey: String? = nil) throws -> (output: Readback, aux: Readback?) {
        let device = renderer.device
        let activeQueue = try queue ?? requireValue(device.makeCommandQueue())
        let command = try requireValue(activeQueue.makeCommandBuffer())
        let lease = try renderer.encode(frame: frame, into: command)
        let aux = try auxKey.map {
            try requireValue(lease.graphTexture($0), "auxiliary attachment \($0)")
        }
        let output = try readback(lease.texture, device: device, command: command)
        let auxiliary = try aux.map { try readback($0, device: device, command: command) }
        command.commit()
        command.waitUntilCompleted()
        expectEqual(command.status, .completed, "\(String(describing: command.error))")
        if let error = command.error { throw error }
        return (output, auxiliary)
    }

    private func expectColor(_ readback: Readback, _ x: Int, _ y: Int, _ expected: [Float],
                             _ message: String, sourceLocation: Testing.SourceLocation = #_sourceLocation) {
        let actual = readback.pixel(x, y)
        for component in 0..<4 {
            expectLess(abs(actual[component] - expected[component]), 0.004,
                "\(message) at (\(x), \(y)) component \(component) of \(actual)",
                sourceLocation: sourceLocation)
        }
    }

    private func countProbeDefinition(includeGlobal: Bool, withMeshPositions: Bool = false) -> String {
        let globals = includeGlobal
            ? #""globals":{"vertCount":{"type":"float","default":0,"min":-16,"max":48,"uniform":"vertCount"}},"#
            : ""
        let textures = withMeshPositions
            ? #""textures":{"meshTex":{"width":3,"height":2,"format":"rgba16f"},"sheet":{"width":64,"height":64,"format":"rgba16f"}},"#
            : #""textures":{"sheet":{"width":64,"height":64,"format":"rgba16f"}},"#
        let initPass = withMeshPositions
            ? #"{"program":"fillMesh","clear":true,"outputs":{"fragColor":"meshTex"}},"#
            : ""
        let triInputs = withMeshPositions
            ? #""inputs":{"meshPositions":"meshTex"},"#
            : ""
        let triCount = withMeshPositions ? #""auto""# : "0"
        return """
        {"name":"Triangles Count Probe","namespace":"user","func":"triCountProbe",
         \(globals)
         \(textures)
         "passes":[
          \(initPass)
          {"program":"twoTris","drawMode":"triangles","count":\(triCount),"countUniform":"vertCount",
           "clear":true,\(triInputs)"outputs":{"fragColor":"sheet"}},
          {"program":"show","inputs":{"src":"sheet"},"outputs":{"fragColor":"outputTex"}}
         ]}
        """.replacingOccurrences(of: "\n", with: " ")
    }

    private func countProbeShaders(withMeshPositions: Bool = false) -> [(String, String)] {
        var list: [(String, String)] = []
        if withMeshPositions { list.append(("fillMesh", solidWGSL())) }
        list.append(("twoTris", twoTrianglesWGSL(withMeshInput: withMeshPositions)))
        list.append(("show", showWGSL()))
        return list
    }

    @Test func countUniformLiteralSelectsTriangleCount() throws {
        let def = countProbeDefinition(includeGlobal: true)
        let shaders = countProbeShaders()

        let six = try makeRenderer(def, shaders: shaders, call: "triCountProbe(vertCount: 6)")
        let sixOut = try render(six).output
        expectColor(sixOut, 4, 4, red, "literal countUniform=6 draws first triangle")
        expectColor(sixOut, 36, 4, blue, "literal countUniform=6 draws second triangle")

        let three = try makeRenderer(def, shaders: shaders, call: "triCountProbe(vertCount: 3)")
        let threeOut = try render(three).output
        expectColor(threeOut, 4, 4, red, "literal countUniform=3 draws first triangle")
        expectColor(threeOut, 36, 4, clearBlack, "literal countUniform=3 skips second triangle")
    }

    @Test func countUniformResolvesOscAutomation() throws {
        let def = countProbeDefinition(includeGlobal: true)
        let shaders = countProbeShaders()

        // Range is [-16, 48] (span 64): 19/64 -> exact 3.0 at t=0, 22/64 -> exact 6.0 at t=0.5.
        let renderer = try makeRenderer(def, shaders: shaders,
            call: "triCountProbe(vertCount: osc(min: 0.296875, max: 0.34375))")
        let queue = try requireValue(renderer.device.makeCommandQueue())

        let atZero = try render(renderer, queue: queue,
            frame: FrameState(time: 0, delta: 0, frameIndex: 0)).output
        expectColor(atZero, 4, 4, red, "osc countUniform=3 at t=0 draws first triangle")
        expectColor(atZero, 36, 4, clearBlack, "osc countUniform=3 at t=0 skips second triangle")

        let atHalf = try render(renderer, queue: queue,
            frame: FrameState(time: 0.5, delta: 0.5, frameIndex: 1)).output
        expectColor(atHalf, 4, 4, red, "osc countUniform=6 at t=0.5 draws first triangle")
        expectColor(atHalf, 36, 4, blue, "osc countUniform=6 at t=0.5 draws second triangle")
    }

    @Test func countUniformResolvesHostUniforms() throws {
        let def = countProbeDefinition(includeGlobal: false)
        let shaders = countProbeShaders()
        let renderer = try makeRenderer(def, shaders: shaders, call: "triCountProbe()")
        let nodeId = try requireValue(
            renderer.graph.passes.first { $0.raw.field("countUniform")?.stringValue == "vertCount" }?
                .raw.field("nodeId")?.stringValue,
            "triangles pass nodeId")
        let queue = try requireValue(renderer.device.makeCommandQueue())

        let six = try render(renderer, queue: queue, frame: FrameState(
            time: 0, delta: 0, frameIndex: 0,
            hostUniforms: [nodeId: ["vertCount": .number(6)]]
        )).output
        expectColor(six, 4, 4, red, "hostUniforms vertCount=6 draws first triangle")
        expectColor(six, 36, 4, blue, "hostUniforms vertCount=6 draws second triangle")

        let three = try render(renderer, queue: queue, frame: FrameState(
            time: 1.0 / 600.0, delta: 1.0 / 600.0, frameIndex: 1,
            hostUniforms: [nodeId: ["vertCount": .number(3)]]
        )).output
        expectColor(three, 4, 4, red, "hostUniforms vertCount=3 draws first triangle")
        expectColor(three, 36, 4, clearBlack, "hostUniforms vertCount=3 skips second triangle")

        let overflowCommand = try requireValue(queue.makeCommandBuffer())
        #expect(throws: GraphDiagnostic.self) {
            _ = try renderer.encode(frame: FrameState(
                time: 2.0 / 600.0, delta: 1.0 / 600.0, frameIndex: 2,
                hostUniforms: [nodeId: ["vertCount": .number(16_000_001)]]
            ), into: overflowCommand)
        }
    }

    @Test func countUniformNonPositiveFallsBackToAutomaticCount() throws {
        // Case A: without meshPositions (count: 0), automatic fallback is 3 vertices.
        let noMeshDef = countProbeDefinition(includeGlobal: true, withMeshPositions: false)
        let noMeshShaders = countProbeShaders(withMeshPositions: false)
        for call in ["triCountProbe(vertCount: 0)", "triCountProbe(vertCount: -3)"] {
            let renderer = try makeRenderer(noMeshDef, shaders: noMeshShaders, call: call)
            let out = try render(renderer).output
            expectColor(out, 4, 4, red, "\(call) falls back to 3 vertices (left red)")
            expectColor(out, 36, 4, clearBlack, "\(call) falls back to 3 vertices (right empty)")
        }

        // Case B: with meshPositions (3x2 = 6 vertices, count: "auto"),
        // positive countUniform=3 overrides to 3, while <=0 (literal, osc, hostUniforms) falls back to 6.
        let meshDef = countProbeDefinition(includeGlobal: true, withMeshPositions: true)
        let meshShaders = countProbeShaders(withMeshPositions: true)

        let overrideThree = try makeRenderer(meshDef, shaders: meshShaders,
            call: "triCountProbe(vertCount: 3)")
        let overrideOut = try render(overrideThree).output
        expectColor(overrideOut, 4, 4, red, "positive countUniform=3 overrides meshPositions count")
        expectColor(overrideOut, 36, 4, clearBlack, "positive countUniform=3 skips second triangle")

        for call in [
            "triCountProbe(vertCount: 0)",
            "triCountProbe(vertCount: -3)",
            "triCountProbe(vertCount: osc(min: 0.25, max: 0.25))",
            "triCountProbe(vertCount: osc(min: 0, max: 0))"
        ] {
            let renderer = try makeRenderer(meshDef, shaders: meshShaders, call: call)
            let out = try render(renderer).output
            expectColor(out, 4, 4, red, "\(call) falls back to meshPositions 6 vertices (left red)")
            expectColor(out, 36, 4, blue, "\(call) falls back to meshPositions 6 vertices (right blue)")
        }

        let hostMeshDef = countProbeDefinition(includeGlobal: false, withMeshPositions: true)
        let hostRenderer = try makeRenderer(hostMeshDef, shaders: meshShaders, call: "triCountProbe()")
        let nodeId = try requireValue(
            hostRenderer.graph.passes.first { $0.raw.field("countUniform")?.stringValue == "vertCount" }?
                .raw.field("nodeId")?.stringValue,
            "mesh triangles pass nodeId")
        let queue = try requireValue(hostRenderer.device.makeCommandQueue())
        let hostCases: [(Double, [Float], String)] = [
            (3.0, clearBlack, "hostUniforms vertCount=3 overrides meshPositions"),
            (0.0, blue, "hostUniforms vertCount=0 falls back to meshPositions 6"),
            (3.0, clearBlack, "hostUniforms vertCount=3 overrides again before negative check"),
            (-3.0, blue, "hostUniforms vertCount=-3 falls back to meshPositions 6")
        ]
        for (idx, entry) in hostCases.enumerated() {
            let (value, expectedRight, label) = entry
            let out = try render(hostRenderer, queue: queue, frame: FrameState(
                time: Double(idx) / 600.0,
                delta: idx == 0 ? 0 : 1.0 / 600.0,
                frameIndex: UInt64(idx),
                hostUniforms: [nodeId: ["vertCount": .number(value)]]
            )).output
            expectColor(out, 4, 4, red, "\(label) (left red)")
            expectColor(out, 36, 4, expectedRight, "\(label) (right)")
        }
    }

    @Test func clearFalsePreservesDepthOnSingleTargetTrianglesPasses() throws {
        let def = """
        {"name":"Triangles Depth Probe","namespace":"user","func":"triDepthProbe",
         "textures":{"sheet":{"width":64,"height":64,"format":"rgba16f"}},
         "passes":[
          {"program":"nearRed","drawMode":"triangles","count":3,"clear":true,
           "outputs":{"fragColor":"sheet"}},
          {"program":"farBlue","drawMode":"triangles","count":3,"clear":false,
           "outputs":{"fragColor":"sheet"}},
          {"program":"closerGreen","drawMode":"triangles","count":3,"clear":false,
           "outputs":{"fragColor":"sheet"}},
          {"program":"show","inputs":{"src":"sheet"},"outputs":{"fragColor":"outputTex"}}
         ]}
        """.replacingOccurrences(of: "\n", with: " ")
        let renderer = try makeRenderer(def, shaders: [
            ("nearRed", fullScreenDepthWGSL(z: 0.2, color: red)),
            ("farBlue", fullScreenDepthWGSL(z: 0.8, color: blue)),
            ("closerGreen", leftHalfDepthWGSL(z: 0.1, color: green)),
            ("show", showWGSL())
        ], call: "triDepthProbe()")
        let out = try render(renderer).output
        expectColor(out, 48, 32, red, "clear:false rejects farther blue behind near red")
        expectColor(out, 4, 4, green, "clear:false still accepts closer green in front of near red")
    }

    @Test func clearFalsePreservesDepthOnMRTTrianglesPasses() throws {
        let def = """
        {"name":"Triangles MRT Depth Probe","namespace":"user","func":"triMRTDepthProbe",
         "textures":{"main":{"width":64,"height":64,"format":"rgba16f"},
                     "aux":{"width":64,"height":64,"format":"rgba16f"}},
         "passes":[
          {"program":"nearMRT","drawMode":"triangles","drawBuffers":2,"count":3,"clear":true,
           "outputs":{"color":"main","extra":"aux"}},
          {"program":"farMRT","drawMode":"triangles","drawBuffers":2,"count":3,"clear":false,
           "outputs":{"color":"main","extra":"aux"}},
          {"program":"show","inputs":{"src":"main"},"outputs":{"fragColor":"outputTex"}}
         ]}
        """.replacingOccurrences(of: "\n", with: " ")
        let renderer = try makeRenderer(def, shaders: [
            ("nearMRT", fullScreenDepthMRTWGSL(z: 0.2, first: red, second: yellow)),
            ("farMRT", fullScreenDepthMRTWGSL(z: 0.8, first: blue, second: green)),
            ("show", showWGSL())
        ], call: "triMRTDepthProbe()")
        let auxKey = try requireValue(
            renderer.graph.textures.first { $0.key.hasSuffix("_aux") }?.key,
            "MRT auxiliary attachment")
        let rendered = try render(renderer, auxKey: auxKey)
        expectColor(rendered.output, 32, 32, red, "MRT clear:false rejects farther geometry on attachment 0")
        let aux = try requireValue(rendered.aux, "MRT aux readback")
        expectColor(aux, 32, 32, yellow, "MRT clear:false rejects farther geometry on attachment 1")
    }

    @Test func omittedClearResetsDepthOnTrianglesPass() throws {
        let def = """
        {"name":"Triangles Omitted Clear Probe","namespace":"user","func":"triOmittedClearProbe",
         "textures":{"sheet":{"width":64,"height":64,"format":"rgba16f"}},
         "passes":[
          {"program":"nearRed","drawMode":"triangles","count":3,"clear":true,
           "outputs":{"fragColor":"sheet"}},
          {"program":"farBlue","drawMode":"triangles","count":3,
           "outputs":{"fragColor":"sheet"}},
          {"program":"show","inputs":{"src":"sheet"},"outputs":{"fragColor":"outputTex"}}
         ]}
        """.replacingOccurrences(of: "\n", with: " ")
        let renderer = try makeRenderer(def, shaders: [
            ("nearRed", fullScreenDepthWGSL(z: 0.2, color: red)),
            ("farBlue", fullScreenDepthWGSL(z: 0.8, color: blue)),
            ("show", showWGSL())
        ], call: "triOmittedClearProbe()")
        let out = try render(renderer).output
        expectColor(out, 32, 32, blue, "omitted clear resets depth to 1.0 so z=0.8 draws over z=0.2")
    }

    @Test func clearFalsePreservesDepthAcrossFramesOnSameRenderer() throws {
        let def = """
        {"name":"Triangles Cross Frame Depth Probe","namespace":"user","func":"triCrossFrameDepthProbe",
         "textures":{"sheet":{"width":64,"height":64,"format":"rgba16f"}},
         "passes":[
          {"program":"nearRed","drawMode":"triangles","count":3,"clear":true,
           "conditions":{"runIf":[{"uniform":"frame","equals":0}]},
           "outputs":{"fragColor":"sheet"}},
          {"program":"farBlue","drawMode":"triangles","count":3,"clear":false,
           "outputs":{"fragColor":"sheet"}},
          {"program":"closerGreen","drawMode":"triangles","count":3,"clear":false,
           "conditions":{"runIf":[{"uniform":"frame","equals":1}]},
           "outputs":{"fragColor":"sheet"}},
          {"program":"show","inputs":{"src":"sheet"},"outputs":{"fragColor":"outputTex"}}
         ]}
        """.replacingOccurrences(of: "\n", with: " ")
        let renderer = try makeRenderer(def, shaders: [
            ("nearRed", fullScreenDepthWGSL(z: 0.2, color: red)),
            ("farBlue", fullScreenDepthWGSL(z: 0.8, color: blue)),
            ("closerGreen", leftHalfDepthWGSL(z: 0.1, color: green)),
            ("show", showWGSL())
        ], call: "triCrossFrameDepthProbe()")
        let queue = try requireValue(renderer.device.makeCommandQueue())

        let frame0 = try render(renderer, queue: queue,
            frame: FrameState(time: 0, delta: 0, frameIndex: 0)).output
        expectColor(frame0, 48, 32, red, "frame 0 writes near red and rejects far blue")
        expectColor(frame0, 4, 4, red, "frame 0 leaves left red while closerGreen is skipped")

        // Advance by one 60 Hz simulation step (1/600 of the 10 s loop) so frame 1
        // runs step index 1: nearRed (frame == 0) is skipped, farBlue (z=0.8, clear:false)
        // must still be rejected by frame 0's persisted depth z=0.2 (keeping red on the right),
        // while closerGreen (z=0.1, clear:false, frame == 1) must pass (proving preserved depth
        // is strictly 0.2, neither 0.0 nor 1.0).
        let frame1 = try render(renderer, queue: queue,
            frame: FrameState(time: 1.0 / 600.0, delta: 1.0 / 600.0, frameIndex: 1)).output
        expectColor(frame1, 48, 32, red, "frame 1 rejects far blue against frame 0 depth z=0.2")
        expectColor(frame1, 4, 4, green, "frame 1 accepts closer green against frame 0 depth z=0.2")
    }

    @Test func depthTexturesAreKeyedByAttachmentSize() throws {
        // Interleave a 64x64 clearing triangles pass between two 32x32 triangles passes;
        // clearing the 64x64 depth texture must not clobber the 32x32 depth texture.
        let def = """
        {"name":"Triangles Multi Size Depth Probe","namespace":"user","func":"triMultiSizeDepthProbe",
         "textures":{"small":{"width":32,"height":32,"format":"rgba16f"},
                     "big":{"width":64,"height":64,"format":"rgba16f"}},
         "passes":[
          {"program":"nearRed","drawMode":"triangles","count":3,"clear":true,
           "outputs":{"fragColor":"small"}},
          {"program":"bigClear","drawMode":"triangles","count":3,"clear":true,
           "outputs":{"fragColor":"big"}},
          {"program":"farBlue","drawMode":"triangles","count":3,"clear":false,
           "outputs":{"fragColor":"small"}},
          {"program":"show","inputs":{"src":"small"},"outputs":{"fragColor":"outputTex"}}
         ]}
        """.replacingOccurrences(of: "\n", with: " ")
        let showScaled = """
        @group(0) @binding(0) var src: texture_2d<f32>;
        @fragment fn main(@builtin(position) p: vec4<f32>) -> @location(0) vec4<f32> {
            let dims = textureDimensions(src, 0);
            let coord = clamp(vec2<i32>(i32(p.x) / 2, i32(p.y) / 2), vec2<i32>(0), vec2<i32>(dims) - vec2<i32>(1));
            return textureLoad(src, coord, 0);
        }
        """
        let renderer = try makeRenderer(def, shaders: [
            ("nearRed", fullScreenDepthWGSL(z: 0.2, color: red)),
            ("bigClear", fullScreenDepthWGSL(z: 0.9, color: green)),
            ("farBlue", fullScreenDepthWGSL(z: 0.8, color: blue)),
            ("show", showScaled)
        ], call: "triMultiSizeDepthProbe()")
        let out = try render(renderer).output
        expectColor(out, 32, 32, red, "64x64 depth clear does not overwrite 32x32 depth texture")
    }
}
