import Foundation
import Metal
import Testing
@testable import Noisemaker

@Suite(.serialized)
struct ViewportGPUTests {
    private let red: [Float] = [1, 0, 0, 1]
    private let green: [Float] = [0, 1, 0, 1]
    private let blue: [Float] = [0, 0, 1, 1]
    private let yellow: [Float] = [1, 1, 0, 1]

    /// Two clearing and overlay passes over one shared sheet, then a copy pass
    /// that presents the sheet so the frame output shows the result.
    private func probe(viewport: String) -> String {
        """
        {"name":"Viewport Probe","namespace":"user","func":"viewportProbe",
         "textures":{"sheet":{"width":64,"height":64,"format":"rgba16f"}},
         "passes":[
          {"program":"base","clear":true,"outputs":{"fragColor":"sheet"}},
          {"program":"overlay","clear":false,"viewport":VIEWPORT,
           "outputs":{"fragColor":"sheet"}},
          {"program":"show","inputs":{"src":"sheet"},"outputs":{"fragColor":"outputTex"}}
         ]}
        """.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "VIEWPORT", with: viewport)
    }

    /// The same probe with each pass writing two attachments.
    private func mrtProbe(viewport: String) -> String {
        """
        {"name":"Viewport MRT Probe","namespace":"user","func":"viewportMRTProbe",
         "textures":{"main":{"width":64,"height":64,"format":"rgba16f"},
                     "aux":{"width":64,"height":64,"format":"rgba16f"}},
         "passes":[
          {"program":"base","drawBuffers":2,"clear":true,
           "outputs":{"color":"main","extra":"aux"}},
          {"program":"overlay","drawBuffers":2,"clear":false,"viewport":VIEWPORT,
           "outputs":{"color":"main","extra":"aux"}},
          {"program":"show","inputs":{"src":"main"},"outputs":{"fragColor":"outputTex"}}
         ]}
        """.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "VIEWPORT", with: viewport)
    }

    private func show() -> String {
        """
        @group(0) @binding(0) var src: texture_2d<f32>;
        @fragment fn main(@builtin(position) p: vec4<f32>) -> @location(0) vec4<f32> {
            return textureLoad(src, vec2<i32>(i32(p.x), i32(p.y)), 0);
        }
        """
    }

    private func solid(_ color: [Float]) -> String {
        """
        @fragment fn main() -> @location(0) vec4<f32> {
            return vec4<f32>(\(color[0]), \(color[1]), \(color[2]), \(color[3]));
        }
        """
    }

    private func solidMRT(_ first: [Float], _ second: [Float]) -> String {
        """
        struct FragmentOutput {
            @location(0) color: vec4<f32>,
            @location(1) extra: vec4<f32>,
        }
        @fragment fn main() -> FragmentOutput {
            return FragmentOutput(
                vec4<f32>(\(first[0]), \(first[1]), \(first[2]), \(first[3])),
                vec4<f32>(\(second[0]), \(second[1]), \(second[2]), \(second[3])));
        }
        """
    }

    private func makeRenderer(_ definition: String, shaders: [(String, String)],
                              size: Int = 64, function: String,
                              regionSize: Double? = nil) throws -> NoisemakerRenderer {
        let device = try requireValue(MTLCreateSystemDefaultDevice(), "Native Metal host required")
        var registry = try EffectRegistry.bundled()
        try registry.registerPortable(definitionJSON: Data(definition.utf8),
            orderedShaderSources: shaders)
        let compiler = NoisemakerCompiler(registry: registry)
        let source = "search user\n\(function)().write(o0)\nrender(o0)\n"
        let graph: RenderGraph
        if let regionSize {
            // The authored viewport reads a parameter the pass carries as a
            // uniform, which Pipeline.resolvePassViewport resolves per frame.
            var raw = try OrderedObject(compiler.compileStages(source: source).graph)
            var passes = try requireValue(raw["passes"]?.arrayValue)
            let index = try requireValue(passes.firstIndex {
                $0.field("viewport")?.isUndefined == false
            }, "probe pass with a viewport")
            var pass = OrderedObject(passes[index])
            var uniforms = OrderedObject(pass["uniforms"])
            uniforms["regionSize"] = .number(regionSize)
            pass["uniforms"] = uniforms.value
            passes[index] = pass.value
            raw["passes"] = .array(passes)
            graph = try RenderGraph(exportedCaseData: compiler.makeRenderGraphInput(raw.value))
        } else {
            graph = try compiler.compile(source: source)
        }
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

    /// Renders one frame and returns the presented output plus, when the graph
    /// has one, the auxiliary attachment of the same pass.
    private func frame(_ renderer: NoisemakerRenderer,
                       auxKey: String? = nil) throws -> (output: Readback, aux: Readback?) {
        let device = renderer.device
        let queue = try requireValue(device.makeCommandQueue())
        let command = try requireValue(queue.makeCommandBuffer())
        let lease = try renderer.encode(into: command)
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

    @Test func numericViewportRestrictsClearFalsePassToItsRectangle() throws {
        let renderer = try makeRenderer(probe(viewport: #"{"x":0,"y":0,"w":32,"h":32}"#),
            shaders: [("base", solid(red)), ("overlay", solid(green)),
                      ("show", show())], function: "viewportProbe")
        let rendered = try frame(renderer)
        expectColor(rendered.output, 0, 0, green, "inside numeric viewport")
        expectColor(rendered.output, 31, 31, green, "inside numeric viewport edge")
        expectColor(rendered.output, 32, 32, red, "outside numeric viewport edge")
        expectColor(rendered.output, 48, 48, red, "outside numeric viewport")
    }

    @Test func dimensionGrammarViewportRestrictsClearFalsePassToItsRectangle() throws {
        let percentage = try makeRenderer(
            probe(viewport: #"{"x":0,"y":0,"width":"50%","height":"50%"}"#),
            shaders: [("base", solid(red)), ("overlay", solid(green)),
                      ("show", show())], function: "viewportProbe")
        let percentFrame = try frame(percentage)
        expectColor(percentFrame.output, 8, 8, green, "inside percentage viewport")
        expectColor(percentFrame.output, 31, 31, green, "inside percentage viewport edge")
        expectColor(percentFrame.output, 32, 32, red, "outside percentage viewport edge")
        expectColor(percentFrame.output, 48, 48, red, "outside percentage viewport")

        let parameter = try makeRenderer(
            probe(viewport: #"{"x":0,"y":0,"width":{"param":"regionSize"},"height":{"param":"regionSize"}}"#),
            shaders: [("base", solid(red)), ("overlay", solid(green)),
                      ("show", show())],
            function: "viewportProbe", regionSize: 24)
        let parameterFrame = try frame(parameter)
        expectColor(parameterFrame.output, 8, 8, green, "inside parameter viewport")
        expectColor(parameterFrame.output, 23, 23, green, "inside parameter viewport edge")
        expectColor(parameterFrame.output, 24, 24, red, "outside parameter viewport edge")
        expectColor(parameterFrame.output, 48, 48, red, "outside parameter viewport")
    }

    @Test func viewportAppliesToEveryMRTAttachment() throws {
        let renderer = try makeRenderer(mrtProbe(viewport: #"{"x":0,"y":0,"w":32,"h":32}"#),
            shaders: [("base", solidMRT(red, blue)), ("overlay", solidMRT(green, yellow)),
                      ("show", show())], function: "viewportMRTProbe")
        let key = try requireValue(renderer.graph.textures.first { $0.key.hasSuffix("_aux") }?.key,
            "probe auxiliary texture")
        let rendered = try frame(renderer, auxKey: key)
        expectColor(rendered.output, 8, 8, green, "inside MRT attachment 0")
        expectColor(rendered.output, 48, 48, red, "outside MRT attachment 0")
        let aux = try requireValue(rendered.aux, "auxiliary attachment readback")
        expectColor(aux, 8, 8, yellow, "inside MRT attachment 1")
        expectColor(aux, 48, 48, blue, "outside MRT attachment 1")
    }
}
