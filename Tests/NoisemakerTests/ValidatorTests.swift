import CryptoKit
import Foundation
import Testing
@testable import Noisemaker

@Suite(.serialized) struct ValidatorTests {
    @Test func lockedCatalogValidationStages() throws {
        let registry = try EffectRegistry.bundled()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let reference = ProcessInfo.processInfo.environment["NM_REFERENCE_EXPORT"]
            .map(URL.init(fileURLWithPath:)) ?? root.appendingPathComponent(".build/reference")
        let directory = reference.appendingPathComponent("cases")
        // Only the source export's declared inventory is authoritative. Other
        // diagnostic probes may coexist in the generated output directory.
        let summary = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:
            reference.appendingPathComponent("summary.json"))) as? [String: Any])
        let inventory = try #require(summary["cases"] as? [String: [String: Any]])
        let files = inventory.keys.sorted().map { directory.appendingPathComponent($0 + ".json") }
        let portableCases: Set<String> = ["marker", "mrtProbe", "samplerProbe", "sampled3dProbe",
                                          "sampled3dLinearProbe", "storage3dProbe"]
        var compared = 0
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            let caseFile = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            let stages = try #require(caseFile["stages"] as? [String: Any])
            let source = try #require(stages["source"] as? String)
            let sourceSHA = SHA256.hash(data: Data(source.utf8))
                .map { String(format: "%02x", $0) }.joined()
            #expect(sourceSHA == inventory[name]?["sourceSha256"] as? String)
            let parsed = try NoisemakerParser.parse(source)
            if portableCases.contains(name) {
                // The bundled registry lacks these Portable effects, so upstream
                // reports each one as an unknown effect.
                let validated = try NoisemakerValidator.validate(parsed, registry: registry)
                #expect(throws: CompilationError.self) { try CompilationError.check(validated) }
                continue
            }
            let actual = try NoisemakerValidator.validate(parsed, registry: registry)
            let expected = try ParserValue.decodeTagged(#require(stages["validate"]))
            #expect(actual == expected, "\(name) validator stage")
            compared += 1
        }
        #expect(compared == files.count - portableCases.count)
        #expect(compared >= 9)
    }

    @Test func invalidProgramsReportLockedDiagnostics() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let oracle = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:
            root.appendingPathComponent("parity/invalid-programs.json"))) as? [String: Any])
        let cases = try #require(oracle["cases"] as? [[String: Any]])
        #expect(cases.count >= 23)
        let compiler = try NoisemakerCompiler()
        for item in cases {
            let id = try #require(item["id"] as? String)
            let source = try #require(item["source"] as? String)
            let expected = try #require(item["diagnostics"] as? [[String: Any]]).map { entry in
                let location = (entry["location"] as? [String: Any]).flatMap { location -> Noisemaker.SourceLocation? in
                    guard let line = location["line"] as? Int, let column = location["column"] as? Int else { return nil }
                    return Noisemaker.SourceLocation(line: line, column: column)
                }
                return CompilerDiagnostic(code: entry["code"] as? String ?? "",
                                          severity: entry["severity"] as? String ?? "",
                                          message: entry["message"] as? String ?? "", location: location)
            }
            do {
                _ = try compiler.compile(source: source)
                Issue.record("\(id) compiled")
            } catch let error as CompilationError {
                #expect(error.diagnostics == expected, "\(id)")
            } catch {
                Issue.record("\(id): expected CompilationError, got \(error)")
            }
        }
        let accepted = try #require(oracle["accepted"] as? [[String: Any]])
        #expect(accepted.count >= 4)
        for item in accepted {
            let id = try #require(item["id"] as? String)
            do {
                _ = try compiler.compile(source: try #require(item["source"] as? String))
            } catch let error as CompilationError {
                Issue.record("\(id): the locked compiler accepts this program, but Swift reported \(error)")
            } catch {
                #expect(error is CompilerIncomplete, "\(id): \(error)")
            }
        }
    }

    @Test func controlFlowProgramsFailExpansionAsLockedUpstream() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let oracle = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:
            root.appendingPathComponent("parity/invalid-programs.json"))) as? [String: Any])
        let cases = try #require(oracle["expansionFailures"] as? [[String: Any]])
        #expect(cases.count >= 2)
        let compiler = try NoisemakerCompiler()
        for item in cases {
            let id = try #require(item["id"] as? String)
            let source = try #require(item["source"] as? String)
            let errors = try #require(item["errors"] as? [String])
            do {
                _ = try compiler.compile(source: source)
                Issue.record("\(id) compiled")
            } catch let error as ExpansionError {
                #expect(error.messages == errors, "\(id)")
            } catch {
                Issue.record("\(id): expected ExpansionError, got \(error)")
            }
        }
    }

    @Test func acceptedProgramsReportLockedWarnings() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let oracle = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:
            root.appendingPathComponent("parity/invalid-programs.json"))) as? [String: Any])
        let cases = try #require(oracle["warnings"] as? [[String: Any]])
        #expect(cases.count >= 1)
        let compiler = try NoisemakerCompiler()
        for item in cases {
            let id = try #require(item["id"] as? String)
            let source = try #require(item["source"] as? String)
            let expected = try #require(item["diagnostics"] as? [[String: Any]]).map { entry in
                let location = (entry["location"] as? [String: Any]).flatMap { location -> Noisemaker.SourceLocation? in
                    guard let line = location["line"] as? Int, let column = location["column"] as? Int else { return nil }
                    return Noisemaker.SourceLocation(line: line, column: column)
                }
                return CompilerDiagnostic(code: entry["code"] as? String ?? "",
                                          severity: entry["severity"] as? String ?? "",
                                          message: entry["message"] as? String ?? "", location: location)
            }
            let stages = try compiler.compileStages(source: source)
            let actual = (stages.validated.field("diagnostics")?.elements ?? []).map { entry in
                let location = entry.field("location").flatMap { location -> Noisemaker.SourceLocation? in
                    guard let line = location.field("line")?.number,
                          let column = location.field("column")?.number else { return nil }
                    return Noisemaker.SourceLocation(line: Int(line), column: Int(column))
                }
                return CompilerDiagnostic(code: entry.field("code")?.string ?? "",
                                          severity: entry.field("severity")?.string ?? "",
                                          message: entry.field("message")?.string ?? "", location: location)
            }
            #expect(actual == expected, "\(id)")
        }
    }

    @Test func volumeWrite3dAndRead3dChainsValidateAndExpand() throws {
        let compiler = try NoisemakerCompiler()
        let registry = try EffectRegistry.bundled()
        let multiChain = """
            search synth3d, render
            noise3d(volumeSize: x16).write3d(vol0, geo0)
            read3d(vol0, geo0).render3d().write(o0)
            render(o0)
            """
        let stages = try compiler.compileStages(source: multiChain)
        let diagnostics = stages.validated.field("diagnostics")?.elements ?? []
        #expect(diagnostics.isEmpty)
        let plans = try #require(stages.validated.field("plans")?.elements)
        #expect(plans.count == 2)
        #expect(plans[0].field("write")?.isNull == true)
        #expect(plans[0].field("write3d")?.field("tex3d")?.field("kind")?.string == "vol")
        #expect(plans[0].field("write3d")?.field("tex3d")?.field("name")?.string == "vol0")
        #expect(plans[0].field("write3d")?.field("geo")?.field("kind")?.string == "geo")
        #expect(plans[0].field("write3d")?.field("geo")?.field("name")?.string == "geo0")
        #expect(plans[0].field("chain")?.elements?.map { $0.field("op")?.string } == ["synth3d.noise3d", "_write3d"])
        #expect(plans[1].field("chain")?.elements?.map { $0.field("op")?.string } == ["_read3d", "render.render3d", "_write"])
        let graph = try compiler.compile(source: multiChain)
        #expect(graph.passes.count == 5)
        let expandedPasses = try #require(stages.expanded.field("passes")?.arrayValue)
        #expect(expandedPasses[1].field("id")?.stringValue == "node_1_write3d_vol_blit")
        #expect(expandedPasses[1].field("outputs")?.field("color")?.stringValue == "global_vol0")
        #expect(expandedPasses[2].field("id")?.stringValue == "node_1_write3d_geo_blit")
        #expect(expandedPasses[2].field("outputs")?.field("color")?.stringValue == "global_geo0")
        #expect(expandedPasses[3].field("inputs")?.field("volumeCache")?.stringValue == "global_vol0")
        #expect(expandedPasses[3].field("inputs")?.field("analyticalGeo")?.stringValue == "global_geo0")
        #expect(expandedPasses[3].field("uniforms")?.field("volumeSize")?.numberValue == 16)
        #expect(expandedPasses[3].field("uniforms")?.field("volumeSize_chain_0")?.numberValue == 16)

        let filter3dChain = """
            search synth3d, filter3d, render
            noise3d(volumeSize: x16).write3d(vol0, geo0)
            read3d(vol0, geo0).flow3d().write3d(vol1, geo1)
            read3d(vol1, geo1).render3d().write(o0)
            render(o0)
            """
        let filterStages = try compiler.compileStages(source: filter3dChain)
        let filterDiagnostics = filterStages.validated.field("diagnostics")?.elements ?? []
        #expect(filterDiagnostics.isEmpty)
        let filterGraph = try compiler.compile(source: filter3dChain)
        #expect(filterGraph.passes.count == 12)
        let filterPasses = try #require(filterStages.expanded.field("passes")?.arrayValue)
        #expect(filterPasses[10].field("inputs")?.field("volumeCache")?.stringValue == "global_vol1")
        #expect(filterPasses[10].field("inputs")?.field("analyticalGeo")?.stringValue == "global_geo1")
        #expect(filterPasses[10].field("uniforms")?.field("volumeSize")?.numberValue == 16)
        #expect(filterPasses[10].field("uniforms")?.field("volumeSize_chain_0")?.numberValue == 16)

        let inlineWrite3d = """
            search synth3d, render
            noise3d(volumeSize: x32).write3d(vol0, geo0).render3d().write(o0)
            render(o0)
            """
        let inlineGraph = try compiler.compile(source: inlineWrite3d)
        #expect(inlineGraph.passes.count == 5)

        let invalidInlineRead3d = """
            search synth3d, render
            noise3d().read3d(vol0, geo0).render3d().write(o0)
            render(o0)
            """
        let invalidValidated = try NoisemakerValidator.validate(try NoisemakerParser.parse(invalidInlineRead3d),
                                                                registry: registry)
        let invalidCodes = (invalidValidated.field("diagnostics")?.elements ?? [])
            .compactMap { $0.field("code")?.string }
        #expect(invalidCodes.contains("S001"))

        let invalidStarterWrite3d = """
            search synth3d, render
            unknownEffect().write3d(vol0, geo0)
            read3d(vol0, geo0).render3d().write(o0)
            render(o0)
            """
        let writeFirstValidated = try NoisemakerValidator.validate(try NoisemakerParser.parse(invalidStarterWrite3d),
                                                                   registry: registry)
        let writeFirstCodes = (writeFirstValidated.field("diagnostics")?.elements ?? [])
            .compactMap { $0.field("code")?.string }
        #expect(writeFirstCodes.contains("S005"))
    }

    @Test func inlineChainSurfaceArgumentsProduceTemporarySteps() throws {
        let compiler = try NoisemakerCompiler()
        let starterInline = """
            search synth, filter, mixer
            noise().blendMode(tex: noise().invert()).write(o0)
            render(o0)
            """
        let starterStages = try compiler.compileStages(source: starterInline)
        let starterDiagnostics = starterStages.validated.field("diagnostics")?.elements ?? []
        #expect(starterDiagnostics.isEmpty)
        let starterChain = try #require(starterStages.validated.field("plans")?.elements?[0].field("chain")?.elements)
        #expect(starterChain.map { $0.field("op")?.string } == [
            "synth.noise", "synth.noise", "filter.invert", "mixer.blendMode", "_write"
        ])
        #expect(starterChain.map { $0.field("from")?.number } == [nil, nil, 1, 0, 3])
        #expect(starterChain.map { $0.field("temp")?.number } == [0, 1, 2, 3, 4])
        let starterTex = try #require(starterChain[3].field("args")?.field("tex"))
        #expect(starterTex.field("kind")?.string == "temp")
        #expect(starterTex.field("index")?.number == 2)
        let starterGraph = try compiler.compile(source: starterInline)
        #expect(starterGraph.passes.count == 5)

        let readInline = """
            search synth, filter, mixer
            solid(color: #ff0000).write(o1)
            noise().blendMode(tex: read(o1).invert()).write(o0)
            render(o0)
            """
        let readStages = try compiler.compileStages(source: readInline)
        let readDiagnostics = readStages.validated.field("diagnostics")?.elements ?? []
        #expect(readDiagnostics.isEmpty)
        let readChain = try #require(readStages.validated.field("plans")?.elements?[1].field("chain")?.elements)
        #expect(readChain.map { $0.field("op")?.string } == [
            "synth.noise", "_read", "filter.invert", "mixer.blendMode", "_write"
        ])
        #expect(readChain.map { $0.field("from")?.number } == [nil, nil, 3, 2, 5])
        #expect(readChain.map { $0.field("temp")?.number } == [2, 3, 4, 5, 6])
        let readTex = try #require(readChain[3].field("args")?.field("tex"))
        #expect(readTex.field("kind")?.string == "temp")
        #expect(readTex.field("index")?.number == 4)
        let readGraph = try compiler.compile(source: readInline)
        #expect(readGraph.passes.count >= 5)
    }
}
