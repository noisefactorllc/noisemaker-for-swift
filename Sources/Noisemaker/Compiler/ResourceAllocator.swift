import Foundation

/// Native linear-scan allocation matching the locked `runtime/resources.js`.
/// The returned map preserves virtual texture insertion order.
public enum ResourceAllocator {
    private struct Lifetime {
        var start: Int
        var end: Int
    }

    private struct FreeSlot {
        let id: String
        let availableAfter: Int
    }

    public static func allocate(passes: [GraphValue]) throws -> GraphValue {
        var lifetime: [String: Lifetime] = [:]
        let outputsByPass = try passes.enumerated().map { index, pass in
            try textureNames(pass.field("outputs"), context: "pass \(index) outputs") +
                textureNames(pass.field("storageTextures"), context: "pass \(index) storage textures")
        }
        let written = Set(outputsByPass.joined())
        let inputs = try passes.enumerated().map { index, pass in
            try textureNames(pass.field("inputs"), context: "pass \(index) inputs")
        }
        var aliases: [String: String] = [:]
        for (index, pass) in passes.enumerated() {
            guard let node = pass.field("nodeId")?.stringValue, !node.isEmpty else { continue }
            let own = pass.field("stateId")?.stringValue ?? node
            for input in inputs[index] where !written.contains(input) && aliases[input] == nil &&
                (input == "\(own)_inputTex" || input == "\(own)_inputColor") {
                for prior in outputsByPass[..<index].reversed() {
                    if let output = prior.first(where: {
                        $0 != "\(node)_out" && $0.range(of: #"^node_[0-9]+_out$"#, options: .regularExpression) != nil
                    }) {
                        aliases[input] = output
                        break
                    }
                }
            }
        }
        let touched = inputs.indices.map { index in
            inputs[index].map { aliases[$0] ?? $0 } + outputsByPass[index]
        }

        for (index, pass) in passes.enumerated() {
            guard pass.objectFields != nil else {
                throw GraphDiagnostic.invalid("allocation pass \(index) is not an object")
            }
            for texture in touched[index] where !texture.isEmpty && !texture.hasPrefix("global_") {
                if var live = lifetime[texture] {
                    live.end = index
                    lifetime[texture] = live
                } else {
                    lifetime[texture] = Lifetime(start: index, end: index)
                }
            }
        }

        var allocations: [GraphMapEntry] = []
        var allocated: [String: String] = [:]
        var freeList: [FreeSlot] = []
        var physicalCount = 0
        for index in passes.indices {
            for texture in outputsByPass[index] where !texture.hasPrefix("global_") {
                if allocated[texture] != nil { continue }
                let physical: String
                if let freeIndex = freeList.firstIndex(where: { $0.availableAfter < index }) {
                    physical = freeList.remove(at: freeIndex).id
                } else {
                    physical = "phys_\(physicalCount)"
                    physicalCount += 1
                }
                allocated[texture] = physical
                allocations.append(GraphMapEntry(key: .string(texture), value: .string(physical)))
            }

            // A texture can be both read and written at the end of its lifetime.
            var released: Set<String> = []
            for texture in touched[index] where !texture.hasPrefix("global_") {
                guard released.insert(texture).inserted,
                      lifetime[texture]?.end == index,
                      let physical = allocated[texture] else { continue }
                freeList.append(FreeSlot(id: physical, availableAfter: index))
            }
        }
        return .map(allocations)
    }

    private static func textureNames(_ value: GraphValue?, context: String) throws -> [String] {
        guard let value, !value.isUndefined else { return [] }
        guard let fields = value.objectFields else {
            throw GraphDiagnostic.invalid("\(context) is not an object")
        }
        return try fields.map { field in
            guard let name = field.value.stringValue else {
                throw GraphDiagnostic.invalid("\(context) contains a non-string texture")
            }
            return name
        }
    }
}
