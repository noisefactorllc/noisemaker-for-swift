import Foundation
import Testing
@testable import Noisemaker

@Suite(.serialized)
struct SurfaceTests {
    @Test func testSeedRepeatAndNextFrameMatchLockedUpstream() throws {
        let reference = ProcessInfo.processInfo.environment["NM_REFERENCE_EXPORT"].map(URL.init(fileURLWithPath:)) ??
            URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent(".build/reference")
        let oracle = try requireValue(JSONSerialization.jsonObject(with: Data(contentsOf: reference.appendingPathComponent("surfaces.json"))) as? [String: Any])
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let lock = try requireValue(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("parity/reference.json"))) as? [String: String])
        expectEqual(oracle["reference"] as? [String: String], lock)
        let cases = try requireValue(oracle["cases"] as? [[String: Any]])
        expectEqual(cases.count, 16)
        for fixture in cases {
            let surface = try requireValue(fixture["surface"] as? String)
            let count = try requireValue(fixture["repeat"] as? Int)
            let logical = "global_" + surface
            var manager = try SurfaceManager(surfaces: [surface])
            for frame in try requireValue(fixture["frames"] as? [[String: Any]]) {
                manager.beginFrame()
                let steps = try requireValue(frame["steps"] as? [[String: String]])
                for (index, step) in steps.enumerated() {
                    expectEqual(try manager.readTarget(logical), step["read"])
                    expectEqual(try manager.writeTarget(logical), step["write"])
                    try manager.advance(outputs: [logical], repeated: index > 0 && count > 1)
                }
                expectEqual(try manager.readTarget(logical), frame["finalRead"] as? String)
                try manager.finishFrame()
                manager.beginFrame()
                expectEqual(try manager.readTarget(logical), frame["nextRead"] as? String)
                expectEqual(try manager.writeTarget(logical), frame["nextWrite"] as? String)
            }
        }
    }

    @Test func testFeedbackAndPersistentNonStateGlobalSurfacesMatchLockedUpstream() throws {
        let reference = ProcessInfo.processInfo.environment["NM_REFERENCE_EXPORT"].map(URL.init(fileURLWithPath:)) ??
            URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent(".build/reference")
        let oracle = try requireValue(JSONSerialization.jsonObject(with: Data(contentsOf: reference.appendingPathComponent("surfaces.json"))) as? [String: Any])
        let persistentCases = try requireValue(oracle["persistentCases"] as? [[String: Any]])
        expectEqual(persistentCases.count, 12)
        for fixture in persistentCases {
            let surface = try requireValue(fixture["surface"] as? String)
            let logical = "global_" + surface
            var manager = try SurfaceManager(surfaces: [surface], persistentSurfaces: [surface])
            for frame in try requireValue(fixture["frames"] as? [[String: Any]]) {
                manager.beginFrame()
                let steps = try requireValue(frame["steps"] as? [[String: String]])
                for step in steps {
                    expectEqual(try manager.readTarget(logical), step["read"])
                    expectEqual(try manager.writeTarget(logical), step["write"])
                    try manager.advance(outputs: [logical], repeated: false)
                }
                expectEqual(try manager.readTarget(logical), frame["finalRead"] as? String)
                try manager.finishFrame()
                manager.beginFrame()
                expectEqual(try manager.readTarget(logical), frame["nextRead"] as? String)
                expectEqual(try manager.writeTarget(logical), frame["nextWrite"] as? String)
            }
        }
    }

    @Test func testRenderGraphIdentifiesFeedbackAndPersistentGlobalSurfaces() throws {
        let feedbackSource = """
            search synth, mixer
            solid(color: #ff0000).write(o1)
            read(o0).blendMode(tex: read(o1)).write(o0)
            render(o0)
            """
        let feedbackGraph = try NoisemakerCompiler().compile(source: feedbackSource)
        expectTrue(feedbackGraph.feedbackSurfaceNames.contains("o0"))
        expectEqual(feedbackGraph.feedbackSurfaceNames.contains("o1"), false)
        expectTrue(feedbackGraph.persistentSurfaceNames.contains("o0"))
        expectEqual(feedbackGraph.persistentSurfaceNames.contains("o1"), false)

        var manager = try SurfaceManager(
            surfaces: feedbackGraph.globalSurfaceNames,
            persistentSurfaces: feedbackGraph.persistentSurfaceNames)
        // Both passes write again in the frame: feedback surface o0 persists
        // frame[o0].read while scratch o1 swaps.
        manager.beginFrame()
        try manager.advance(outputs: ["global_o0"], repeated: false)
        try manager.advance(outputs: ["global_o0"], repeated: false)
        try manager.advance(outputs: ["global_o1"], repeated: false)
        try manager.advance(outputs: ["global_o1"], repeated: false)
        expectEqual(try manager.readTarget("global_o0"), "global_o0_read")
        expectEqual(try manager.readTarget("global_o1"), "global_o1_read")
        try manager.finishFrame()
        manager.beginFrame()
        expectEqual(try manager.readTarget("global_o0"), "global_o0_read")
        expectEqual(try manager.writeTarget("global_o0"), "global_o0_write")
        expectEqual(try manager.readTarget("global_o1"), "global_o1_write")
        expectEqual(try manager.writeTarget("global_o1"), "global_o1_read")
        // No pass writes the feedback surface: o0 still persists its prior read half.
        try manager.finishFrame()
        manager.beginFrame()
        expectEqual(try manager.readTarget("global_o0"), "global_o0_read")
        expectEqual(try manager.writeTarget("global_o0"), "global_o0_write")

        // Explicit persistent: true global surface spec is also persisted whether
        // its writer pass is skipped or writes twice in a frame.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let solidData = try Data(contentsOf: root.appendingPathComponent(".build/reference/cases/solid.json"))
        var doc = try requireValue(JSONSerialization.jsonObject(with: solidData) as? [String: Any])
        var stages = try requireValue(doc["stages"] as? [String: Any])
        var graphObj = try requireValue(stages["graph"] as? [String: Any])
        var fields = try requireValue(graphObj["entries"] as? [[Any]])
        let texIndex = try requireValue(fields.firstIndex { ($0.first as? String) == "textures" })
        var texMap = try requireValue(fields[texIndex][1] as? [String: Any])
        var texEntries = try requireValue(texMap["entries"] as? [[Any]])
        texEntries.append([
            "global_o0",
            [
                "$type": "object",
                "entries": [
                    ["width", "screen"],
                    ["height", "screen"],
                    ["format", "rgba16f"],
                    ["usage", ["render", "sample", "copySrc", "copyDst"]],
                    ["persistent", true]
                ]
            ]
        ])
        texMap["entries"] = texEntries
        fields[texIndex][1] = texMap
        graphObj["entries"] = fields
        stages["graph"] = graphObj
        doc["stages"] = stages
        let persistentGraph = try RenderGraph(exportedCaseData: try JSONSerialization.data(withJSONObject: doc))
        expectEqual(persistentGraph.feedbackSurfaceNames.contains("o0"), false)
        expectTrue(persistentGraph.persistentGlobalSurfaceNames.contains("o0"))
        expectTrue(persistentGraph.persistentSurfaceNames.contains("o0"))

        var persistentManager = try SurfaceManager(
            surfaces: persistentGraph.globalSurfaceNames,
            persistentSurfaces: persistentGraph.persistentSurfaceNames)
        persistentManager.beginFrame()
        try persistentManager.finishFrame()
        persistentManager.beginFrame()
        expectEqual(try persistentManager.readTarget("global_o0"), "global_o0_read")
        expectEqual(try persistentManager.writeTarget("global_o0"), "global_o0_write")
    }

    @Test func testInvalidSurfaceTransitionDoesNotPartiallyAdvance() throws {
        var manager = try SurfaceManager(surfaces: ["state", "o0"])
        expectThrows(try manager.finishFrame())
        expectThrows(try manager.advance(outputs: ["global_state"], repeated: false))
        manager.beginFrame()
        let initial = try manager.readTarget("global_state")
        expectThrows(try manager.advance(outputs: ["global_state", "global_state"], repeated: false))
        expectThrows(try manager.advance(outputs: ["global_state", "global_missing"], repeated: false))
        expectEqual(try manager.readTarget("global_state"), initial)
        try manager.finishFrame()
        expectThrows(try manager.finishFrame())
    }

    @Test func testSnapshotIsolationAndIndependentSurfaces() throws {
        var original = try SurfaceManager(surfaces: ["state", "o0"])
        original.beginFrame()
        var prepared = original
        try prepared.advance(outputs: ["global_state"], repeated: false)
        expectNotEqual(try prepared.readTarget("global_state"), try original.readTarget("global_state"))
        expectEqual(try prepared.readTarget("global_o0"), try original.readTarget("global_o0"))
        expectEqual(try prepared.readTarget("node_0_out"), "node_0_out")
        expectThrows(try prepared.readTarget("global_missing"))
        expectThrows(try SurfaceManager(surfaces: ["state", "state"]))
    }
}
