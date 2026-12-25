import Foundation
import Testing
@testable import Noisemaker

@Suite(.serialized)
struct AutomationUniformBindingTests {
    private func scalar(_ data: Data) -> Float {
        let bits = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return Float(bitPattern: UInt32(littleEndian: bits))
    }

    @Test func frameInputsAndParameterRangeReachUniformBytes() throws {
        let midi: GraphValue = .object([
            GraphField(name: "type", value: .string("Midi")),
            GraphField(name: "mode", value: .number(5)),
            GraphField(name: "channel", value: .number(1)),
            GraphField(name: "cc", value: .number(1)),
            GraphField(name: "min", value: .number(0)),
            GraphField(name: "max", value: .number(1)),
            GraphField(name: "sensitivity", value: .number(1))
        ])
        let spec: GraphValue = .object([
            GraphField(name: "min", value: .number(10)),
            GraphField(name: "max", value: .number(20))
        ])
        let pass = GraphPass(id: "automated", program: "test", raw: .object([
            GraphField(name: "uniformSpecs", value: .object([
                GraphField(name: "gain", value: spec)
            ]))
        ]), inputs: [], outputs: [], uniforms: [GraphField(name: "gain", value: midi)],
            entryPoint: "main", repeatCount: 1)
        let plan = UniformPlan.direct(.f32)
        let size = try RenderSize(width: 64, height: 48)
        let empty = try plan.encode(name: "gain", pass: pass,
            frame: FrameState(time: 0.25, delta: 0, frameIndex: 0), size: size)
        #expect(scalar(empty) == 10)
        let input = AutomationInputs(midi: MIDIInputSnapshot(aggregate:
            MIDIStateSnapshot(channels: [1: MIDIChannelSnapshot(cc: [1: 127])])))
        let active = try plan.encode(name: "gain", pass: pass,
            frame: FrameState(time: 0.25, delta: 0, frameIndex: 0, inputs: input), size: size)
        #expect(scalar(active) == 20)
    }

    private func floats(_ data: Data, count: Int) -> [Float] {
        (0..<count).map { index in
            let offset = index * 4
            let bits = data[offset..<(offset + 4)].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            return Float(bitPattern: UInt32(littleEndian: bits))
        }
    }

    @Test func automatedVec3ComponentsResolvePerComponentRangesAcrossPlans() throws {
        let osc: GraphValue = .object([
            GraphField(name: "type", value: .string("Oscillator")),
            GraphField(name: "oscType", value: .number(0)),
            GraphField(name: "min", value: .number(0)),
            GraphField(name: "max", value: .number(1)),
            GraphField(name: "speed", value: .number(1)),
            GraphField(name: "offset", value: .number(0)),
            GraphField(name: "seed", value: .number(1))
        ])
        let midi: GraphValue = .object([
            GraphField(name: "type", value: .string("Midi")),
            GraphField(name: "mode", value: .number(5)),
            GraphField(name: "channel", value: .number(1)),
            GraphField(name: "cc", value: .number(1)),
            GraphField(name: "min", value: .number(0)),
            GraphField(name: "max", value: .number(1)),
            GraphField(name: "sensitivity", value: .number(1))
        ])
        let audio: GraphValue = .object([
            GraphField(name: "type", value: .string("Audio")),
            GraphField(name: "band", value: .number(0)),
            GraphField(name: "min", value: .number(0)),
            GraphField(name: "max", value: .number(1)),
            GraphField(name: "_invalid", value: .bool(false))
        ])
        let spec: GraphValue = .object([
            GraphField(name: "type", value: .string("vec3")),
            GraphField(name: "min", value: .array([.number(-10), .number(0), .number(100)])),
            GraphField(name: "max", value: .array([.number(10), .number(20), .number(200)]))
        ])
        let vecValue: GraphValue = .array([osc, midi, audio])
        let inputs = AutomationInputs(
            audio: AudioInputSnapshot(aggregate: AudioLevels(low: 0.25, mid: 0, high: 0, vol: 0)),
            midi: MIDIInputSnapshot(aggregate: MIDIStateSnapshot(channels: [1: MIDIChannelSnapshot(cc: [1: 127])]))
        )
        let frame = FrameState(time: 0.25, delta: 0, frameIndex: 0, inputs: inputs)
        let size = try RenderSize(width: 64, height: 48)

        // AutomationEvaluator.resolve resolves each bound component against its own min/max.
        // At t=0.25: sine osc = 0.5 -> [-10, 10] => 0; midi cc=127 -> 1.0 -> [0, 20] => 20; audio low=0.25 -> [100, 200] => 125.
        let resolved = AutomationEvaluator.resolve(vecValue, time: 0.25, parameterSpec: spec, inputs: inputs)
        let resolvedElems = try #require(resolved.arrayValue)
        #expect(resolvedElems.count == 3)
        #expect(abs((resolvedElems[0].numberValue ?? .nan) - 0.0) <= 1e-12)
        #expect(abs((resolvedElems[1].numberValue ?? .nan) - 20.0) <= 1e-12)
        #expect(abs((resolvedElems[2].numberValue ?? .nan) - 125.0) <= 1e-12)

        // Scalar min/max bounds apply to every automated component; missing spec keeps raw [0, 1].
        let scalarSpec: GraphValue = .object([
            GraphField(name: "min", value: .number(2)),
            GraphField(name: "max", value: .number(12))
        ])
        let scalarResolved = try #require(AutomationEvaluator.resolve(vecValue, time: 0.25, parameterSpec: scalarSpec, inputs: inputs).arrayValue)
        #expect(abs((scalarResolved[0].numberValue ?? .nan) - 7.0) <= 1e-12)
        #expect(abs((scalarResolved[1].numberValue ?? .nan) - 12.0) <= 1e-12)
        #expect(abs((scalarResolved[2].numberValue ?? .nan) - 4.5) <= 1e-12)

        let rawResolved = try #require(AutomationEvaluator.resolve(vecValue, time: 0.25, parameterSpec: nil, inputs: inputs).arrayValue)
        #expect(abs((rawResolved[0].numberValue ?? .nan) - 0.5) <= 1e-12)
        #expect(abs((rawResolved[1].numberValue ?? .nan) - 1.0) <= 1e-12)
        #expect(abs((rawResolved[2].numberValue ?? .nan) - 0.25) <= 1e-12)

        // UniformPlan.packed, .direct, and .structure all encode the resolved vec3 without throwing.
        let pass = GraphPass(id: "vec3Auto", program: "test", raw: .object([
            GraphField(name: "uniformSpecs", value: .object([
                GraphField(name: "translation", value: spec)
            ]))
        ]), inputs: [], outputs: [], uniforms: [GraphField(name: "translation", value: vecValue)],
            entryPoint: "main", repeatCount: 1)

        let packed = UniformPlan.packed(count: 1, [
            PackedUniformEntry(name: "translation", slot: 0, components: [0, 1, 2])
        ])
        let packedFloats = floats(try packed.encode(name: "uniforms", pass: pass, frame: frame, size: size), count: 4)
        #expect(abs(packedFloats[0] - 0) <= 1e-5)
        #expect(abs(packedFloats[1] - 20) <= 1e-5)
        #expect(abs(packedFloats[2] - 125) <= 1e-5)

        let direct = UniformPlan.direct(.vector(.f32, count: 3))
        let directFloats = floats(try direct.encode(name: "translation", pass: pass, frame: frame, size: size), count: 3)
        #expect(abs(directFloats[0] - 0) <= 1e-5)
        #expect(abs(directFloats[1] - 20) <= 1e-5)
        #expect(abs(directFloats[2] - 125) <= 1e-5)

        let structured = UniformPlan.structure([UniformField(name: "translation", type: .vector(.f32, count: 3))])
        let structFloats = floats(try structured.encode(name: "params", pass: pass, frame: frame, size: size), count: 3)
        #expect(abs(structFloats[0] - 0) <= 1e-5)
        #expect(abs(structFloats[1] - 20) <= 1e-5)
        #expect(abs(structFloats[2] - 125) <= 1e-5)

        // End-to-end compile -> expand -> UniformPlan.encode on renderLandscape3d with vec3(osc(), 0, 0)
        // and vec3(midi(), audio(), 0).
        let graph = try NoisemakerCompiler().compile(
            source: "search synth3d, filter3d, render\nnoise3d().flow3d().renderLandscape3d(rotation: vec3(osc(), 0, 0), translation: vec3(midi(channel: 1, mode: cc, cc: 1), audio(low), 0)).write(o0)\nrender(o0)\n")
        let landscapePass = try #require(graph.passes.first { $0.raw.field("effectFunc")?.stringValue == "renderLandscape3d" })
        let landscapePlan = UniformPlan.packed(count: 2, [
            PackedUniformEntry(name: "rotation", slot: 0, components: [0, 1, 2]),
            PackedUniformEntry(name: "translation", slot: 1, components: [0, 1, 2])
        ])
        let encoded = floats(try landscapePlan.encode(name: "uniforms", pass: landscapePass, frame: frame, size: size), count: 8)
        // rotation: osc() at t=0.25 -> 0.5 in [0, 360] = 180 deg -> pi radians.
        #expect(abs(encoded[0] - Float(Double.pi)) <= 1e-5)
        #expect(encoded[1] == 0)
        #expect(encoded[2] == 0)
        // translation: midi cc=127 -> 1.0 in [-100, 100] = 100; audio low=0.25 -> -50; literal 0.
        #expect(abs(encoded[4] - 100) <= 1e-5)
        #expect(abs(encoded[5] - (-50)) <= 1e-5)
        #expect(encoded[6] == 0)

        // Also exercise UniformPlan.parse against the actual compiled renderLandscape3d WGSL.
        let landscapeProgram = try #require(graph.programs[landscapePass.program])
        let actualPlan = try UniformPlan.parse(type: "Uniforms", wgsl: landscapeProgram.resolvedWGSL,
            layout: landscapeProgram.raw.field("uniformLayout"), program: landscapePass.program)
        let actualBytes = try actualPlan.encode(name: "uniforms", pass: landscapePass, frame: frame, size: size)
        #expect(!actualBytes.isEmpty)
    }

    @Test func compileForHostPreservesAutomatedVec3AcrossTimestamps() throws {
        let registry = try EffectRegistry.bundled()
        let compiler = NoisemakerCompiler(registry: registry)
        let source = "search synth3d, filter3d, render\nnoise3d().flow3d().renderLandscape3d(rotation: vec3(osc(), 0, 0), translation: vec3(midi(channel: 1, mode: cc, cc: 1), audio(low), 0)).write(o0)\nrender(o0)\n"
        let hostGraph = try compiler.compileForHost(source: source)
        let landscapePass = try #require(hostGraph.passes.first { $0.raw.field("effectFunc")?.stringValue == "renderLandscape3d" })
        let landscapePlan = UniformPlan.packed(count: 2, [
            PackedUniformEntry(name: "rotation", slot: 0, components: [0, 1, 2]),
            PackedUniformEntry(name: "translation", slot: 1, components: [0, 1, 2])
        ])
        let inputs = AutomationInputs(
            audio: AudioInputSnapshot(aggregate: AudioLevels(low: 0.25, mid: 0, high: 0, vol: 0)),
            midi: MIDIInputSnapshot(aggregate: MIDIStateSnapshot(channels: [1: MIDIChannelSnapshot(cc: [1: 127])]))
        )
        let size = try RenderSize(width: 64, height: 48)

        let frameA = FrameState(time: 0.25, delta: 0, frameIndex: 0, inputs: inputs)
        let frameB = FrameState(time: 0.5, delta: 0, frameIndex: 1, inputs: inputs)
        let encodedA = floats(try landscapePlan.encode(name: "uniforms", pass: landscapePass, frame: frameA, size: size), count: 8)
        let encodedB = floats(try landscapePlan.encode(name: "uniforms", pass: landscapePass, frame: frameB, size: size), count: 8)

        // At t=0.25, sine osc = 0.5 -> 180 deg -> pi rad; at t=0.5, sine osc = 1.0 -> 360 deg -> 2*pi rad.
        #expect(abs(encodedA[0] - Float(Double.pi)) <= 1e-5)
        #expect(abs(encodedB[0] - Float(2.0 * Double.pi)) <= 1e-5)
        #expect(encodedA[0] != encodedB[0])
        #expect(encodedA[1] == 0 && encodedA[2] == 0)
        #expect(encodedB[1] == 0 && encodedB[2] == 0)
        #expect(abs(encodedA[4] - 100) <= 1e-5)
        #expect(abs(encodedA[5] - (-50)) <= 1e-5)

        // Updating a parameter with an automation-controlled vec3 is a no-op (does not throw or clobber).
        let rotationField = try #require(landscapePass.uniforms.first { $0.name == "rotation" })
        let stepIndex = try #require(landscapePass.raw.field("stepIndex")?.numberValue.flatMap(Int.init(exactly:)))
        let afterUpdate = try hostGraph.updatedParameter(stepIndex: stepIndex, name: "rotation",
            value: rotationField.value, registry: registry)
        let updatedPass = try #require(afterUpdate.passes.first { $0.raw.field("effectFunc")?.stringValue == "renderLandscape3d" })
        let encodedAfter = floats(try landscapePlan.encode(name: "uniforms", pass: updatedPass, frame: frameB, size: size), count: 8)
        #expect(abs(encodedAfter[0] - Float(2.0 * Double.pi)) <= 1e-5)
    }
}
