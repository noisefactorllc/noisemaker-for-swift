import Foundation

// A simulation step owns the history read before its next full write, plus
// earlier passes needed to preserve the graph's read and write order.
struct SimulationPlan {
    let steps: Set<Int>
    let held: Set<String>
    let simulationTargets: Set<String>
    let stepSurfaces: Set<String>
    let drawSurfaces: Set<String>

    init(graph: RenderGraph, size: RenderSize) throws {
        let passes = graph.isLegacy1x ? [] : graph.passes
        let textures = Dictionary(uniqueKeysWithValues: graph.textures.map { ($0.key, $0) })
        let external = Set(graph.externalTextureNames)
        func partialViewport(_ pass: GraphPass, outputs: Set<String>) throws -> Bool {
            guard let viewport = pass.raw.field("viewport"), !viewport.isUndefined,
                  pass.raw.field("clear")?.boolValue != true else { return false }
            guard (viewport.field("x")?.numberValue ?? 0) == 0,
                  (viewport.field("y")?.numberValue ?? 0) == 0,
                  let width = viewport.field("width") ?? viewport.field("w"),
                  let height = viewport.field("height") ?? viewport.field("h") else { return true }
            var params = graph.dimensionParameters
            for field in pass.uniforms {
                if let number = field.value.numberValue { params[field.name] = number }
            }
            let w = try GraphDimension.decode(width, context: pass.id).resolve(screen: size.width, parameters: params)
            let h = try GraphDimension.decode(height, context: pass.id).resolve(screen: size.height, parameters: params)
            for id in outputs {
                guard let texture = textures[id],
                      try texture.width.resolve(screen: size.width, parameters: graph.dimensionParameters) == w,
                      try texture.height.resolve(screen: size.height, parameters: graph.dimensionParameters) == h
                else { return true }
            }
            return false
        }

        var reads: [Set<String>] = [], writes: [Set<String>] = []
        var previous: [String: Set<Int>] = [:]
        var written = Set<String>(), definite = Set<String>()
        for (index, pass) in passes.enumerated() {
            var inputs = Set(pass.inputs.compactMap { $0.value.stringValue }).subtracting(external)
            let storage = pass.raw.field("storageTextures")?.objectFields?.compactMap { $0.value.stringValue } ?? []
            let outputs = Set(pass.outputs.compactMap { $0.value.stringValue } + storage)
            let blend = pass.raw.field("blend")
            let partial = try pass.raw.field("drawMode")?.stringValue != nil ||
                (blend?.isUndefined == false && blend?.boolValue != false) ||
                partialViewport(pass, outputs: outputs)
            if partial { inputs.formUnion(outputs) }
            reads.append(inputs)
            writes.append(outputs)
            for name in inputs.subtracting(definite) { previous[name, default: []].insert(index) }
            written.formUnion(outputs)
            if pass.conditions == nil && !partial { definite.formUnion(outputs) }
        }
        let state = written.intersection(previous.keys)
        var selected = Set(state.flatMap { previous[$0] ?? [] })
        // Dependencies always point back, so one reverse walk computes the closure.
        var needed = state, overwritten = Set<String>()
        for index in passes.indices.reversed() {
            if selected.contains(index) || !writes[index].isDisjoint(with: needed) ||
                !reads[index].isDisjoint(with: overwritten) {
                selected.insert(index)
                needed.formUnion(reads[index])
                needed.formUnion(writes[index])
                overwritten.formUnion(writes[index])
                if let name = reads[index].first(where: { textures[$0]?.mipmaps == true }) {
                    throw GraphDiagnostic.unsupported("simulation pass \(passes[index].id) samples mipmapped texture \(name)")
                }
            }
        }
        let held = Set(selected.flatMap { writes[$0] })
        func surfaces(_ names: Set<String>) -> Set<String> {
            Set(names.subtracting(state).compactMap { $0.hasPrefix("global_") ? String($0.dropFirst(7)) : nil })
        }
        self.steps = selected
        self.held = held.filter { !$0.hasPrefix("global_") }
        self.simulationTargets = Set(held.flatMap { name in
            name.hasPrefix("global_") ? ["\(name)_read", "\(name)_write"] : [name]
        })
        self.stepSurfaces = surfaces(held)
        self.drawSurfaces = surfaces(Set(passes.indices.filter { !selected.contains($0) }.flatMap { writes[$0] }))
            .subtracting(stepSurfaces)
    }
}

// Match simulation-clock.js in normalized loop time, including a hold at
// repeated times, a wrap at the loop boundary and a fresh anchor after a jump.
struct SimulationClock {
    private var lastTime: Double?
    private var lastStep = 0
    private var stepCount: UInt64 = 0
    private var resolution = 0
    var editPending = false

    mutating func advance(_ frame: FrameState) -> (steps: [FrameState], draw: FrameState) {
        let n: Int
        if frame.loopDuration.isFinite && frame.loopDuration > 0 {
            n = Int(max(1, min((frame.loopDuration * 60).rounded(), 2_251_799_813_685_247)))
        } else {
            n = 1
        }
        let epsilon = 1e-6
        func grid(_ t: Double) -> Int? {
            let value = floor(t * Double(n) + epsilon)
            return abs(value) < 9_007_199_254_740_991 ? Int(exactly: value) : nil
        }
        func at(_ time: Double, _ delta: Double, _ index: UInt64) -> FrameState {
            FrameState(time: time, delta: delta, frameIndex: index, inputs: frame.inputs,
                hostUniforms: frame.hostUniforms)
        }
        guard let target = grid(frame.time) else { return ([], at(frame.time, 0, frame.frameIndex)) }
        var first = target, count = 1, delta = 0.0
        var anchor = true
        var currentTime = frame.time
        if let lastTime, resolution == n {
            let hold = frame.time <= lastTime && lastTime - frame.time <= epsilon / Double(n)
            let wrap = !hold && frame.time < lastTime
            let due = hold ? 0 : target - lastStep + (wrap ? n : 0)
            let difference = hold ? 0 : (wrap ? 1.0 : 0.0) + (frame.time - lastTime)
            if due >= 0, due <= min(30, (n + 1) / 2), difference >= 0 {
                anchor = false
                if hold { currentTime = lastTime }
                first = lastStep + 1
                count = due == 0 && editPending ? 1 : due
                delta = difference
            }
        }
        if anchor { stepCount = 0 }
        resolution = n
        lastTime = currentTime
        lastStep = grid(currentTime) ?? target
        editPending = false
        let steps = (0..<count).map { offset in
            let tick = ((first + offset) % n + n) % n
            return at(Double(tick) / Double(n), 1 / Double(n), stepCount + UInt64(offset))
        }
        stepCount += UInt64(count)
        return (steps, at(frame.time, delta, frame.frameIndex))
    }
}
