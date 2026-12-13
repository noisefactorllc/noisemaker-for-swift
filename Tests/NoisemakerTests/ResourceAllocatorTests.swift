import Foundation
import Testing
@testable import Noisemaker

@Suite(.serialized) struct ResourceAllocatorTests {
    @Test func lockedUpstreamCaseAllocations() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let reference = ProcessInfo.processInfo.environment["NM_REFERENCE_EXPORT"]
            .map(URL.init(fileURLWithPath:)) ?? root.appendingPathComponent(".build/reference")
        let directory = reference.appendingPathComponent("cases")
        let files = try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
        #expect(files.count >= 10)
        for file in files {
            let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            let stages = try #require(object["stages"] as? [String: Any])
            let expansion = try GraphValue.decode(#require(stages["expand"]))
            let passes = try #require(expansion.field("passes")?.arrayValue)
            let expected = try GraphValue.decode(#require(stages["allocate"]))
            let actual = try ResourceAllocator.allocate(passes: passes)
            #expect(entries(actual).map { "\($0.0)=\($0.1)" } ==
                    entries(expected).map { "\($0.0)=\($0.1)" }, "\(file.lastPathComponent)")
        }
    }

    @Test func keyedColorAliasKeepsUpstreamAliveAcrossStorageWrite() throws {
        let storage = GraphValue.object([
            GraphField(name: "storageTextures", value: .object([
                GraphField(name: "volume", value: .string("cache"))
            ]))
        ])
        let reader = GraphValue.object([
            GraphField(name: "nodeId", value: .string("node_1")),
            GraphField(name: "stateId", value: .string("id_test@user.reader")),
            GraphField(name: "inputs", value: .object([
                GraphField(name: "color", value: .string("id_test@user.reader_inputColor"))
            ])),
            GraphField(name: "outputs", value: .object([
                GraphField(name: "color", value: .string("node_1_out"))
            ]))
        ])
        let result = try ResourceAllocator.allocate(passes: [
            pass(inputs: [], outputs: [("color", "node_0_out")]), storage, reader,
            pass(inputs: [], outputs: [("color", "final")])
        ])
        #expect(entries(result).map { $0.0 } == ["node_0_out", "cache", "node_1_out", "final"])
        #expect(entries(result).map { $0.1 } == ["phys_0", "phys_1", "phys_1", "phys_0"])
    }

    @Test func duplicateInputsReleaseOnePhysicalSlot() throws {
        let passes: [GraphValue] = [
            pass(inputs: [], outputs: [("color", "a")]),
            pass(inputs: [("one", "a"), ("two", "a")], outputs: [("color", "b")]),
            pass(inputs: [], outputs: [("color", "c")])
        ]
        let result = try ResourceAllocator.allocate(passes: passes)
        #expect(entries(result).map { $0.0 } == ["a", "b", "c"])
        #expect(entries(result).map { $0.1 } == ["phys_0", "phys_1", "phys_0"])
    }

    private func pass(inputs: [(String, String)], outputs: [(String, String)]) -> GraphValue {
        .object([
            GraphField(name: "inputs", value: .object(inputs.map { GraphField(name: $0.0, value: .string($0.1)) })),
            GraphField(name: "outputs", value: .object(outputs.map { GraphField(name: $0.0, value: .string($0.1)) }))
        ])
    }

    private func entries(_ value: GraphValue) -> [(String, String)] {
        value.mapEntries?.compactMap { item in
            guard let key = item.key.stringValue, let physical = item.value.stringValue else { return nil }
            return (key, physical)
        } ?? []
    }
}
