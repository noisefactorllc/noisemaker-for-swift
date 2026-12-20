import Foundation
import Metal
import Testing
@testable import Noisemaker

@Suite(.serialized)
struct DepthAttachmentTests {
    @Test func depthLoadFollowsExplicitClearFalse() {
        expectEqual(NoisemakerRenderer.depthLoadAction(clear: nil), .clear)
        expectEqual(NoisemakerRenderer.depthLoadAction(clear: .null), .clear)
        expectEqual(NoisemakerRenderer.depthLoadAction(clear: .bool(true)), .clear)
        expectEqual(NoisemakerRenderer.depthLoadAction(clear: .bool(false)), .load)
        expectEqual(NoisemakerRenderer.depthLoadAction(clear: .number(0)), .clear)
        expectEqual(NoisemakerRenderer.depthLoadAction(clear: .string("false")), .clear)
    }

    private func definition(secondPassClear: Bool?) -> String {
        let second: String
        switch secondPassClear {
        case .none:
            second = ""
        case .some(true):
            second = #",{"program":"far","drawMode":"triangles","count":"screen","clear":true,"inputs":{"meshPositions":"meshPositions"},"outputs":{"fragColor":"outputTex"}}"#
        case .some(false):
            second = #",{"program":"far","drawMode":"triangles","count":"screen","clear":false,"inputs":{"meshPositions":"meshPositions"},"outputs":{"fragColor":"outputTex"}}"#
        }
        return #"""
        {"name":"Depth Probe","namespace":"user","func":"depthProbe",
         "externalTexture":"meshPositions",
         "textures":{"outputTex":{"width":"100%","height":"100%"}},
         "passes":[
           {"program":"near","drawMode":"triangles","count":"screen","inputs":{"meshPositions":"meshPositions"},"outputs":{"fragColor":"outputTex"}}\#(second)]}
        """#
    }

    private func shader(z: String, color: String) -> String {
        """
        struct VertexOut {
            @builtin(position) position: vec4<f32>,
            @location(0) color: vec4<f32>,
        }
        @vertex fn vertexMain(@builtin(vertex_index) index: u32) -> VertexOut {
            let vertices = array<vec2<f32>, 3>(vec2<f32>(-1.0, -1.0),
                vec2<f32>(-1.0, 3.0), vec2<f32>(3.0, -1.0));
            var output: VertexOut;
            output.position = vec4<f32>(vertices[index % 3u], \(z), 1.0);
            output.color = vec4<f32>(\(color));
            return output;
        }
        @fragment fn main(input: VertexOut) -> @location(0) vec4<f32> { return input.color; }
        """
    }

    private func firstPixel(secondPassClear: Bool?) throws -> [Float] {
        let device = try requireValue(MTLCreateSystemDefaultDevice(), "Native Metal host required")
        var registry = try EffectRegistry.bundled()
        try registry.registerPortable(definitionJSON: Data(definition(secondPassClear: secondPassClear).utf8),
            orderedShaderSources: [
                ("near", shader(z: "0.25", color: "0.0, 1.0, 0.0, 1.0")),
                ("far", shader(z: "0.75", color: "1.0, 0.0, 0.0, 1.0")),
            ])
        let graph = try NoisemakerCompiler(registry: registry).compile(source:
            "search user\ndepthProbe().write(o0)\nrender(o0)\n")
        let renderer = try NoisemakerRenderer(device: device, graph: graph,
            size: RenderSize(width: 16, height: 16),
            defaultVertexWGSL: try requireValue(registry.defaultVertex.field("wgsl")?.stringValue),
            registry: registry)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
            width: 6, height: 1, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let mesh = try requireValue(device.makeTexture(descriptor: descriptor))
        let bytes = [UInt8](repeating: 0, count: 24)
        bytes.withUnsafeBytes {
            mesh.replace(region: MTLRegionMake2D(0, 0, 6, 1), mipmapLevel: 0,
                withBytes: $0.baseAddress!, bytesPerRow: 24)
        }
        let inputs = Dictionary(uniqueKeysWithValues: graph.externalTextureNames.map { ($0, mesh) })
        let queue = try requireValue(device.makeCommandQueue())
        let command = try requireValue(queue.makeCommandBuffer())
        let output = try renderer.encode(into: command, externalTextures: inputs)
        let row = ((output.texture.width * 8 + 255) / 256) * 256
        let staging = try requireValue(device.makeBuffer(length: row * output.texture.height,
            options: .storageModeShared))
        let blit = try requireValue(command.makeBlitCommandEncoder())
        blit.copy(from: output.texture, sourceSlice: 0, sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: output.texture.width, height: output.texture.height, depth: 1),
            to: staging, destinationOffset: 0, destinationBytesPerRow: row,
            destinationBytesPerImage: row * output.texture.height)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        expectEqual(command.status, .completed, "\(String(describing: command.error))")
        let words = staging.contents().assumingMemoryBound(to: UInt16.self)
        let base = 8 * row / 2 + 8 * 4
        return (0..<4).map { Float(Float16(bitPattern: words[base + $0])) }
    }

    @Test func singleTrianglePassWritesTheOutput() throws {
        expectEqual(try firstPixel(secondPassClear: nil), [0, 1, 0, 1])
    }

    @Test func loadedDepthKeepsTheEarlierTrianglePass() throws {
        expectEqual(try firstPixel(secondPassClear: false), [0, 1, 0, 1])
    }

    @Test func clearedDepthLetsTheLaterTrianglePassWin() throws {
        expectEqual(try firstPixel(secondPassClear: true), [1, 0, 0, 1])
    }
}
