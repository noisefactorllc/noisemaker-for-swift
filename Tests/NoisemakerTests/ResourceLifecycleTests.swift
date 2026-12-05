import Foundation
import Metal
import MetalKit
import Testing
@testable import Noisemaker
@testable import NoisemakerMetalKit

/// Resource lifecycle across graph swaps, mirroring the upstream
/// swapGraph reclamation tests: a successful swap reclaims the swapped-out
/// graph's resources, a refused swap leaves the accepted graph's resources
/// intact, and reclaimed storage cannot come back through a stale lease.
@Suite(.serialized)
struct ResourceLifecycleTests {
    @Test func purgeDropsIdleStorageAndBlocksStaleRecycle() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let pool = TexturePool(device: device)
        var stale: TextureLease? = try pool.checkout(pixelFormat: .rgba8Unorm,
            width: 17, height: 9, usage: [.shaderRead, .renderTarget], storageMode: .private)
        var idle: TextureLease? = try pool.checkout(pixelFormat: .rgba8Unorm,
            width: 17, height: 9, usage: [.shaderRead, .renderTarget], storageMode: .private)
        #expect(pool.cachedCount == 0)
        idle = nil // recycle into the idle cache
        #expect(pool.cachedCount == 1)
        #expect(pool.cachedBytes > 0)
        pool.purge()
        #expect(pool.cachedCount == 0)
        #expect(pool.cachedBytes == 0)
        stale = nil // a lease from before the purge must not repopulate storage
        #expect(pool.cachedCount == 0)
        #expect(pool.cachedBytes == 0)
        _ = try pool.checkout(pixelFormat: .rgba8Unorm,
            width: 17, height: 9, usage: [.shaderRead, .renderTarget], storageMode: .private)
    }

    @MainActor private func makeHost(_ source: String) throws -> NoisemakerViewRenderer {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let size = try RenderSize(width: 65, height: 33)
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: size.width, height: size.height), device: device)
        view.isPaused = true
        view.drawableSize = CGSize(width: size.width, height: size.height)
        let registry = try EffectRegistry.bundled()
        let graph = try NoisemakerCompiler(registry: registry).compile(source: source)
        return try NoisemakerViewRenderer(view: view, graph: graph, registry: registry)
    }

    @MainActor private func encodeOneFrame(_ renderer: NoisemakerRenderer,
                                           on queue: MTLCommandQueue) throws {
        let command = try #require(queue.makeCommandBuffer())
        let lease = try renderer.encode(frame: FrameState(time: 0.25, delta: 0, frameIndex: 0),
            into: command)
        command.commit()
        command.waitUntilCompleted()
        #expect(command.status == .completed)
        if let error = command.error { throw error }
        withExtendedLifetime(lease) {}
    }

    @MainActor @Test func successfulSwapReclaimsSwappedOutGraphResources() throws {
        let host = try makeHost("search synth\nsolid(color: #ff0000).write(o0)\nrender(o0)\n")
        let queue = try #require(host.renderer.device.makeCommandQueue())
        let previous = host.renderer
        try encodeOneFrame(previous, on: queue)
        #expect(previous.pooledIdleBytes > 0)
        try host.replaceGraph(previous.graph)
        #expect(host.renderer !== previous)
        #expect(previous.pooledIdleBytes == 0)
    }

    @MainActor @Test func refusedSwapReclaimsNothingAndKeepsActiveGraphRenderable() throws {
        let host = try makeHost("search synth\nsolid(color: #ff0000).write(o0)\nrender(o0)\n")
        let queue = try #require(host.renderer.device.makeCommandQueue())
        try encodeOneFrame(host.renderer, on: queue)
        let active = host.renderer
        let idleBefore = active.pooledIdleBytes
        #expect(idleBefore > 0)
        var refuseOnNextCall = false
        try host.setExternalTexturesPreparation { _, _ in
            if refuseOnNextCall {
                refuseOnNextCall = false
                throw GraphDiagnostic.invalid("external preparation refused")
            }
            return { _ in [:] }
        }
        refuseOnNextCall = true
        #expect(throws: (any Error).self) {
            try host.replaceGraph(try NoisemakerCompiler(registry: EffectRegistry.bundled())
                .compile(source: "search synth\nnoise(seed: 1).write(o0)\nrender(o0)\n"))
        }
        #expect(host.renderer === active)
        #expect(active.pooledIdleBytes == idleBefore)
        try encodeOneFrame(active, on: queue)
        #expect(active.pooledIdleBytes >= idleBefore)
    }
}
