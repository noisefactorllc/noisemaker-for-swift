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

    @Test func repeatedLetIdsRejectMultipleUsesOfTheSameLiteral() throws {
        let registry = try EffectRegistry.bundled()
        func validate(_ body: String) throws -> ParserValue {
            try NoisemakerValidator.validate(NoisemakerParser.parse("search synth\n\(body)\nrender(o0)"), registry: registry)
        }
        for body in [
            "let n = noise(_id: \"a\")\nn().write(o0)\nn().write(o1)",
            "let n = noise(_id: \"a\")\nlet m = n()\nm().write(o0)\nn().write(o1)",
            "if (true) { let n = noise(_id: \"a\"); n().write(o0); n().write(o1) }"
        ] {
            let program = try validate(body)
            let issues = try #require(program.field("diagnostics")?.elements)
            #expect(issues.compactMap { $0.field("code")?.string } == ["S011"])
            #expect(issues.first?.field("severity")?.string == "error")
            #expect(issues.first?.field("message")?.string == "_id: \"a\" is in a 'let' value used more than once, so its uses would share one id")
            #expect(throws: CompilationError.self) { try CompilationError.check(program) }
        }
        for body in [
            "noise(_id: \"a\").write(o0)\nnoise(_id: \"a\").write(o1)",
            "let n = noise()\nn(_id: \"a\").write(o0)\nn(_id: \"a\").write(o1)",
            "let n = noise(_id: \"a\")\nlet m = noise(_id: \"a\")\nn().write(o0)\nm().write(o1)"
        ] {
            let program = try validate(body)
            let issues = try #require(program.field("diagnostics")?.elements)
            #expect(issues.compactMap { $0.field("code")?.string } == ["S010"])
            #expect(issues.first?.field("severity")?.string == "warning")
            try CompilationError.check(program)
        }
        let mixed = try validate("let n = noise(_id: \"a\")\nn().write(o0)\nnoise(_id: \"a\").write(o1)\nn().write(o2)")
        let mixedIssues = try #require(mixed.field("diagnostics")?.elements)
        #expect(mixedIssues.compactMap { $0.field("code")?.string } == ["S011", "S010"])
        let override = try validate("let n = noise(_id: \"a\")\nn().write(o0)\nn(_id: \"b\").write(o1)")
        #expect(override.field("diagnostics")?.elements?.isEmpty == true)
    }

    @Test func functionSyntaxIsCheckedWithoutEvaluatingTheBody() throws {
        let registry = try EffectRegistry.bundled()
        func validate(_ body: String) throws -> ParserValue {
            try NoisemakerValidator.validate(NoisemakerParser.parse("search synth\n\(body)\nrender(o0)"), registry: registry)
        }
        for (body, message) in [
            ("noise(scaleX: () => time +).write(o0)", "Invalid function for 'scaleX': 'time +'"),
            ("noise(scaleX: () => time ? 1).write(o0)", "Invalid function for 'scaleX': 'time ? 1'"),
            ("noise(scaleX: () => Math.max(1,,time)).write(o0)", "Invalid function for 'scaleX': 'Math.max(1,,time)'"),
            ("noise(scaleX: () => time?.5).write(o0)", "Invalid function for 'scaleX': 'time?.5'"),
            ("noise(scaleX: () => mouse[]).write(o0)", "Invalid function for 'scaleX': 'mouse[]'"),
            ("noise(scaleX: () => return).write(o0)", "Invalid function for 'scaleX': 'return'"),
            ("noise(wrap: () => time +).write(o0)", "Invalid function for 'wrap': 'time +'"),
            ("noise(loopOffset: () => time *).write(o0)", "Invalid function for 'loopOffset': 'time *'"),
            ("if (() => time +) { noise().write(o0) }", "Invalid function expression: 'time +'")
        ] {
            let program = try validate(body)
            let issues = try #require(program.field("diagnostics")?.elements)
            #expect(issues.compactMap { $0.field("code")?.string } == ["S001"])
            #expect(issues.first?.field("message")?.string == message)
            #expect(throws: CompilationError.self) { try CompilationError.check(program) }
        }
        for body in [
            "noise(scaleX: () => Math.sin(time) + 2).write(o0)",
            "noise(scaleX: () => frame % 2 === 0 ? mouse.x : 0).write(o0)",
            "noise(wrap: () => time > 0.5).write(o0)",
            "if (() => time > 0.1) { noise().write(o0) }"
        ] {
            let program = try validate(body)
            #expect(program.field("diagnostics")?.elements?.isEmpty == true)
        }
    }

    @Test func unfamiliarFrameSyntaxPreservesValidPrograms() throws {
        let registry = try EffectRegistry.bundled()
        let nested = String(repeating: "(", count: 70) + "time" + String(repeating: ")", count: 70)
        for expression in [
            "time > 0.5 ?.5 : 1", "new Date().getSeconds()/60", "`${time}`.length",
            "[1,2,3].reduce((a,b) => a+b)", "(() => time)()", "({a: time}).a", "(a, b)",
            "time += 1", "f()++", "1_000", "/1/.test(frame)", "[1,,2][0]", "(time) = 1",
            "(frame)++", "async x => x", "function() { return time }", "class {}", "1n", "(x) => x",
            "((a = 1, b) => a+b)(time,1)", "(...a) => a", "time?.[1]", nested
        ] {
            let source = "search synth\nnoise(scaleX: () => (\(expression))).write(o0)\nrender(o0)"
            let program = try NoisemakerValidator.validate(NoisemakerParser.parse(source), registry: registry)
            #expect(program.field("diagnostics")?.elements?.isEmpty == true, "\(expression)")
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
        #expect(expandedPasses[3].field("inputs")?.field("analyticalGeo") == nil)
        let landscape = try compiler.compileStages(source: multiChain.replacingOccurrences(
            of: ".render3d()", with: ".renderLandscape3d()"))
        let landscapePasses = try #require(landscape.expanded.field("passes")?.arrayValue)
        #expect(landscapePasses[3].field("inputs")?.field("analyticalGeo")?.stringValue == "global_geo0")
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
        #expect(filterPasses[10].field("inputs")?.field("analyticalGeo") == nil)
        let filteredLandscape = try compiler.compileStages(source: filter3dChain.replacingOccurrences(
            of: ".render3d()", with: ".renderLandscape3d()"))
        let filteredLandscapePasses = try #require(filteredLandscape.expanded.field("passes")?.arrayValue)
        #expect(filteredLandscapePasses[10].field("inputs")?.field("analyticalGeo")?.stringValue == "global_geo1")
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
            noise().blendMode(blendTex: noise().invert()).write(o0)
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
        let starterTex = try #require(starterChain[3].field("args")?.field("blendTex"))
        #expect(starterTex.field("kind")?.string == "temp")
        #expect(starterTex.field("index")?.number == 2)
        let starterGraph = try compiler.compile(source: starterInline)
        #expect(starterGraph.passes.count == 5)

        let readInline = """
            search synth, filter, mixer
            solid(color: #ff0000).write(o1)
            noise().blendMode(blendTex: read(o1).invert()).write(o0)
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
        let readTex = try #require(readChain[3].field("args")?.field("blendTex"))
        #expect(readTex.field("kind")?.string == "temp")
        #expect(readTex.field("index")?.number == 4)
        let readGraph = try compiler.compile(source: readInline)
        #expect(readGraph.passes.count >= 5)
    }

    @Test func nonFiniteScalarsMatchAuthorityFormattingAndLetJsonCloning() throws {
        let compiler = try NoisemakerCompiler()

        func validate(_ source: String) throws -> ParserValue {
            let parsed = try NoisemakerParser.parse(source)
            return try NoisemakerValidator.validate(parsed, registry: compiler.activeRegistry(for: parsed).registry)
        }

        func arg(_ validated: ParserValue, op: String, name: String) throws -> ParserValue {
            let plans = try #require(validated.field("plans")?.elements)
            for plan in plans {
                for step in plan.field("chain")?.elements ?? [] {
                    if step.field("op")?.string == op, let value = step.field("args")?.field(name) {
                        return value
                    }
                }
            }
            Issue.record("Missing \(op).\(name)")
            return .undefined
        }

        func diagSummaries(_ validated: ParserValue) -> [(code: String, severity: String, message: String, identifier: String?)] {
            (validated.field("diagnostics")?.elements ?? []).map { entry in
                (
                    code: entry.field("code")?.string ?? "",
                    severity: entry.field("severity")?.string ?? "",
                    message: entry.field("message")?.string ?? "",
                    identifier: entry.field("identifier")?.string
                )
            }
        }

        // Inline non-finite values on positive-min float (scaleX: [1, 100]) and int (octaves: [1, 8])
        for (expr, expectedVal, expectedGot, expectedClamped, expectedIdent) in [
            ("1 / 0", ParserValue.number(100), "Infinity", "100", "Infinity"),
            ("-1 / 0", ParserValue.number(1), "-Infinity", "1", "-Infinity"),
            ("0 / 0", ParserValue.number(.nan), "NaN", "NaN", "[Number]"),
            ("-0", ParserValue.number(1), "0", "1", "[Number]")
        ] {
            let validated = try validate("search synth\nnoise(scaleX: \(expr)).write(o0)\nrender(o0)\n")
            #expect(try arg(validated, op: "synth.noise", name: "scaleX") == expectedVal, "inline scaleX \(expr)")
            let diags = diagSummaries(validated)
            #expect(diags.count == 1, "inline scaleX \(expr) diag count")
            #expect(diags.first?.code == "S002")
            #expect(diags.first?.severity == "warning")
            #expect(diags.first?.message == "Argument out of range for 'scaleX' in noise() (got \(expectedGot), clamped to \(expectedClamped))")
            #expect(diags.first?.identifier == expectedIdent)
        }

        // Inline non-finite on int parameters is refused with S016 under 2.x F11.
        let inlineOctavesInf = try validate("search synth\nnoise(octaves: 1 / 0).write(o0)\nrender(o0)\n")
        #expect(diagSummaries(inlineOctavesInf).first?.code == "S016")
        #expect(diagSummaries(inlineOctavesInf).first?.severity == "error")

        // Inline non-finite on zero-min float (adjust.brightness: [0, 10]) and negative-min float (adjust.rotation: [-180, 180])
        let inlineBrightnessNan = try validate("search synth, filter\nnoise().adjust(brightness: 0 / 0).write(o0)\nrender(o0)\n")
        #expect(try arg(inlineBrightnessNan, op: "filter.adjust", name: "brightness") == .number(.nan))
        #expect(diagSummaries(inlineBrightnessNan).first?.message == "Argument out of range for 'brightness' in adjust() (got NaN, clamped to NaN)")
        #expect(diagSummaries(inlineBrightnessNan).first?.identifier == "[Number]")

        let inlineBrightnessNegInf = try validate("search synth, filter\nnoise().adjust(brightness: -1 / 0).write(o0)\nrender(o0)\n")
        #expect(try arg(inlineBrightnessNegInf, op: "filter.adjust", name: "brightness") == .number(0))
        #expect(diagSummaries(inlineBrightnessNegInf).first?.message == "Argument out of range for 'brightness' in adjust() (got -Infinity, clamped to 0)")
        #expect(diagSummaries(inlineBrightnessNegInf).first?.identifier == "-Infinity")

        let inlineSpeedNegInf = try validate("search synth\nnoise(speed: -1 / 0).write(o0)\nrender(o0)\n")
        #expect(diagSummaries(inlineSpeedNegInf).first?.code == "S016")
        #expect(diagSummaries(inlineSpeedNegInf).first?.severity == "error")

        // Inline -0 on int canonicalizes to +0; non-finite on int define loopOffset is refused with S016.
        let inlineNegZeroSpeed = try validate("search synth\nnoise(speed: -0).write(o0)\nrender(o0)\n")
        #expect(try arg(inlineNegZeroSpeed, op: "synth.noise", name: "speed") == .number(0.0))
        #expect(diagSummaries(inlineNegZeroSpeed).isEmpty)

        let inlineUnboundedInf = try validate("search synth\nnoise(loopOffset: 1 / 0).write(o0)\nrender(o0)\n")
        #expect(diagSummaries(inlineUnboundedInf).first?.code == "S016")

        let inlineUnboundedNan = try validate("search synth\nnoise(loopOffset: 0 / 0).write(o0)\nrender(o0)\n")
        #expect(diagSummaries(inlineUnboundedNan).first?.code == "S016")

        // let-bound non-finite values JSON-clone to null before clamping:
        // positive-min clamps null (< min, since 0 < min in JS) to min with S002 "(got null, clamped to <min>)"
        for expr in ["1 / 0", "-1 / 0", "0 / 0"] {
            let scaleX = try validate("search synth\nlet s = \(expr)\nnoise(scaleX: s).write(o0)\nrender(o0)\n")
            #expect(try arg(scaleX, op: "synth.noise", name: "scaleX") == .number(1), "let scaleX \(expr)")
            let diags = diagSummaries(scaleX)
            #expect(diags.count == 1)
            #expect(diags.first?.code == "S002")
            #expect(diags.first?.severity == "warning")
            #expect(diags.first?.message == "Argument out of range for 'scaleX' in noise() (got null, clamped to 1)")
            #expect(diags.first?.identifier == "[Number]")

            // int parameters refuse JSON-cloned non-finite null with S016 under 2.x F11.
            let speed = try validate("search synth\nlet s = \(expr)\nnoise(speed: s).write(o0)\nrender(o0)\n")
            #expect(diagSummaries(speed).first?.code == "S016", "let speed \(expr)")

            // zero-min (adjust.brightness: [0, 10]) keeps null with zero diagnostics
            let brightness = try validate("search synth, filter\nlet s = \(expr)\nnoise().adjust(brightness: s).write(o0)\nrender(o0)\n")
            #expect(try arg(brightness, op: "filter.adjust", name: "brightness") == .null, "let brightness \(expr)")
            #expect(diagSummaries(brightness).isEmpty, "let brightness \(expr) has no warnings")

            // negative-min float (adjust.rotation: [-180, 180]) keeps null with zero diagnostics
            let rotation = try validate("search synth, filter\nlet s = \(expr)\nnoise().adjust(rotation: s).write(o0)\nrender(o0)\n")
            #expect(try arg(rotation, op: "filter.adjust", name: "rotation") == .null, "let rotation \(expr)")
            #expect(diagSummaries(rotation).isEmpty, "let rotation \(expr) has no warnings")

            // int define (noise.loopOffset) refuses JSON-cloned non-finite null with S016 under 2.x F11.
            let loopOffset = try validate("search synth\nlet s = \(expr)\nnoise(loopOffset: s).write(o0)\nrender(o0)\n")
            #expect(diagSummaries(loopOffset).first?.code == "S016", "let loopOffset \(expr)")
        }

        // Chained let preserves JSON-cloned null
        let chained = try validate("search synth\nlet a = 1 / 0\nlet b = a\nnoise(scaleX: b).write(o0)\nrender(o0)\n")
        #expect(try arg(chained, op: "synth.noise", name: "scaleX") == .number(1))
        #expect(diagSummaries(chained).first?.message == "Argument out of range for 'scaleX' in noise() (got null, clamped to 1)")

        // let-bound -0 on an int parameter canonicalizes to +0, while on a float parameter it keeps -0
        let letNegZeroSpeed = try validate("search synth\nlet z = -0\nnoise(speed: z).write(o0)\nrender(o0)\n")
        #expect(try arg(letNegZeroSpeed, op: "synth.noise", name: "speed") == .number(0.0))
        #expect(try arg(letNegZeroSpeed, op: "synth.noise", name: "speed") != .number(-0.0))
        #expect(diagSummaries(letNegZeroSpeed).isEmpty)

        let letNegZeroFloat = try validate("search synth, filter\nlet z = -0\nnoise().adjust(rotation: z).write(o0)\nrender(o0)\n")
        let letNegZeroFloatVal = try arg(letNegZeroFloat, op: "filter.adjust", name: "rotation")
        #expect(letNegZeroFloatVal == .number(-0.0))
        #expect(letNegZeroFloatVal.number?.sign == .minus)
        #expect(diagSummaries(letNegZeroFloat).isEmpty)

        // Controls: let-bound non-finite on boolean (null !== 0 -> true) and color (fallback + S002)
        let letBool = try validate("search synth\nlet s = 1 / 0\nnoise(ridges: s).write(o0)\nrender(o0)\n")
        #expect(try arg(letBool, op: "synth.noise", name: "ridges") == .bool(true))
        #expect(diagSummaries(letBool).isEmpty)

        let letColor = try validate("search synth\nlet s = 1 / 0\nsolid(color: s).write(o0)\nrender(o0)\n")
        #expect(diagSummaries(letColor).first?.code == "S002")
        #expect(diagSummaries(letColor).first?.identifier == "[Number]")

        // let-bound vec2/vec3 with non-finite and -0 preserve JSON-cloned null and -0
        let letVec2 = try validate("search synth\nlet v = vec2(1 / 0, -0)\nmedia(imageSize: v).write(o0)\nrender(o0)\n")
        #expect(try arg(letVec2, op: "synth.media", name: "imageSize") == .array([.null, .number(-0.0)]))
        #expect(diagSummaries(letVec2).isEmpty)

        let letVec3 = try validate("search classicNoisedeck\nshaders 1\nlet v = vec3(1 / 0, -0, 3)\ncellNoise(paletteOffset: v).write(o0)\nrender(o0)\n")
        #expect(try arg(letVec3, op: "classicNoisedeck.cellNoise", name: "paletteOffset") == .array([.null, .number(-0.0), .number(3.0)]))
        #expect(diagSummaries(letVec3).isEmpty)

        // Direct and let-bound numeric array literals with non-finite values and -0.
        let directTex = try validate("search synth, mixer\nnoise().blendMode(blendTex: [1 / 0, -0]).write(o0)\nrender(o0)\n")
        let directTexVal = try arg(directTex, op: "mixer.blendMode", name: "blendTex")
        #expect(directTexVal.elements?.count == 2)
        #expect(directTexVal.elements?[0].number == .infinity)
        #expect(directTexVal.elements?[1].number == 0.0 && directTexVal.elements?[1].number?.sign == .minus)
        #expect(diagSummaries(directTex).isEmpty)

        let letTex = try validate("search synth, mixer\nlet a = [1 / 0, -0]\nnoise().blendMode(blendTex: a).write(o0)\nrender(o0)\n")
        let letTexVal = try arg(letTex, op: "mixer.blendMode", name: "blendTex")
        #expect(letTexVal == .array([.null, .number(-0.0)]))
        #expect(letTexVal.elements?[1].number?.sign == .minus)
        #expect(diagSummaries(letTex).isEmpty)

        let letColorArray = try validate("search synth\nlet a = [1 / 0, 0 / 0, -1 / 0, -0]\nsolid(color: a).write(o0)\nrender(o0)\n")
        let letColorArrayVal = try arg(letColorArray, op: "synth.solid", name: "color")
        #expect(letColorArrayVal == .array([.null, .null, .null, .number(-0.0)]))
        #expect(letColorArrayVal.elements?[3].number?.sign == .minus)
        #expect(diagSummaries(letColorArray).isEmpty)

        let letImageSize = try validate("search synth\nlet a = [1 / 0, -0]\nmedia(imageSize: a).write(o0)\nrender(o0)\n")
        let letImageSizeVal = try arg(letImageSize, op: "synth.media", name: "imageSize")
        #expect(letImageSizeVal == .array([.null, .number(-0.0)]))
        #expect(letImageSizeVal.elements?[1].number?.sign == .minus)
        #expect(diagSummaries(letImageSize).isEmpty)

        // Non-Number array elements coerce to 0 with S002 while let-cloned numeric nulls keep null.
        let mixedDirect = try validate("search synth\nsolid(color: [true, 1]).write(o0)\nrender(o0)\n")
        #expect(try arg(mixedDirect, op: "synth.solid", name: "color") == .array([.number(0), .number(1)]))
        #expect(diagSummaries(mixedDirect).map { "\($0.code):\($0.message)" } == [
            "S002:Array element must be a number for 'color' in solid()"
        ])

        let mixedLet = try validate("search synth\nlet t = [1 / 0, false, \"raw\"]\nsolid(color: t).write(o0)\nrender(o0)\n")
        #expect(try arg(mixedLet, op: "synth.solid", name: "color") == .array([.null, .number(0), .number(0)]))
        #expect(diagSummaries(mixedLet).map { "\($0.code):\($0.message)" } == [
            "S002:Array element must be a number for 'color' in solid()",
            "S002:Array element must be a number for 'color' in solid()"
        ])
    }
}

extension ValidatorTests {
    @Test func arrayLiteralWarningsPreserveNumbersAndReplaceEachNonnumericElement() throws {
        let compiler = try NoisemakerCompiler()
        let fixtures: [(source: String, op: String, parameter: String, numbers: [Double], identifiers: [String])] = [
            ("search synth, mixer\nnoise().blendMode(blendTex: [true, 2, false]).write(o0)",
             "mixer.blendMode", "blendTex", [0, 2, 0], ["true", "[Boolean]"]),
            ("search synth, mixer\nlet x = 7\nnoise().blendMode(blendTex: [x, 2]).write(o0)",
             "mixer.blendMode", "blendTex", [0, 2], ["x"]),
            ("search synth, mixer\nnoise().blendMode(blendTex: [1, 2]).write(o0)",
             "mixer.blendMode", "blendTex", [1, 2], []),
            ("search synth\nsolid(color: [1, false, \"raw\", 1]).write(o0)",
             "synth.solid", "color", [1, 0, 0, 1], ["[Boolean]", "raw"]),
            ("search synth\nsolid(color: [false, true, false]).write(o0)",
             "synth.solid", "color", [0, 0, 0], ["[Boolean]", "true", "[Boolean]"]),
            ("search synth\nmedia(imageSize: [42, true]).write(o0)",
             "synth.media", "imageSize", [42, 0], ["true"]),
            ("search classicNoisedeck\nshaders 1\ncellNoise(paletteOffset: [2, true, -3]).write(o0)",
             "classicNoisedeck.cellNoise", "paletteOffset", [2, 0, -3], ["true"]),
            ("search synth\nremap(zone0_bounds: [0, true, 1, false]).write(o0)",
             "synth.remap", "zone0_bounds", [0, 0, 1, 0], ["true", "[Boolean]"]),
            ("search synth\nlet rgb = [1, false, \"raw\"]\nsolid(color: rgb).write(o0)",
             "synth.solid", "color", [1, 0, 0], ["[Boolean]", "raw"])
        ]
        for fixture in fixtures {
            do {
                let ast = try NoisemakerParser.parse(fixture.source + "\nrender(o0)")
                let validated = try NoisemakerValidator.validate(ast, registry: compiler.activeRegistry(for: ast).registry)
                let steps = try #require(validated.field("plans")?.elements?.first?.field("chain")?.elements)
                let step = try #require(steps.first { $0.field("op")?.string == fixture.op })
                #expect(step.field("args")?.field(fixture.parameter) == .array(fixture.numbers.map(ParserValue.number)),
                        "\(fixture.source)")
                #expect(step.field("argSources")?.field(fixture.parameter)?.string == "array",
                        "\(fixture.source)")
                let diagnostics = try #require(validated.field("diagnostics")?.elements)
                let call = fixture.op.split(separator: ".").last!
                let message = "Array element must be a number for '\(fixture.parameter)' in \(call)()"
                #expect(diagnostics.map { $0.field("code")?.string } == fixture.identifiers.map { _ in "S002" },
                        "\(fixture.source)")
                #expect(diagnostics.map { $0.field("severity")?.string } == fixture.identifiers.map { _ in "warning" },
                        "\(fixture.source)")
                #expect(diagnostics.map { $0.field("message")?.string } == fixture.identifiers.map { _ in message },
                        "\(fixture.source)")
                #expect(diagnostics.map { $0.field("identifier")?.string } == fixture.identifiers.map(Optional.some),
                        "\(fixture.source)")
            } catch {
                Issue.record("\(fixture.source) failed validation: \(error)")
            }
        }
    }

    @Test func midiAndAudioAutomationDescriptorsMatchPinnedReference() throws {
        let registry = try EffectRegistry.bundled()
        func validate(_ source: String) throws -> ParserValue {
            let ast = try NoisemakerParser.parse(source)
            return try NoisemakerValidator.validate(ast, registry: registry)
        }
        func seedArg(_ validated: ParserValue) throws -> ParserValue {
            try #require(validated.field("plans")?.elements?[0].field("chain")?.elements?[0].field("args")?.field("seed"))
        }
        func diags(_ validated: ParserValue) -> [(code: String, severity: String, message: String)] {
            (validated.field("diagnostics")?.elements ?? []).map {
                ($0.field("code")?.string ?? "", $0.field("severity")?.string ?? "", $0.field("message")?.string ?? "")
            }
        }

        // Valid basic midi(), single-quoted name with "," (must not truncate), JSON-escaped name, zone/members
        let basicMidi = try validate("search synth\nnoise(seed: midi(1)).write(o0)\nrender(o0)\n")
        let basicMidiArg = try seedArg(basicMidi)
        #expect(diags(basicMidi).isEmpty)
        #expect(basicMidiArg.field("type")?.string == "Midi")
        #expect(basicMidiArg.field("channel")?.number == 1)
        #expect(basicMidiArg.field("mode")?.number == 4)
        #expect(basicMidiArg.field("min")?.number == 0)
        #expect(basicMidiArg.field("max")?.number == 1)
        #expect(basicMidiArg.field("sensitivity")?.number == 1)
        #expect(basicMidiArg.field("_invalid") == nil)

        let commaMidi = try validate("search synth\nnoise(seed: midi(1, name: 'a\",\"b', id: 'dev\\'1')).write(o0)\nrender(o0)\n")
        let commaMidiArg = try seedArg(commaMidi)
        #expect(diags(commaMidi).isEmpty)
        #expect(commaMidiArg.field("name")?.string == "a\",\"b")
        #expect(commaMidiArg.field("id")?.string == "dev'1")

        let jsonMidi = try validate("search synth\nnoise(seed: midi(1, name: \"Synth \\\"1\\\"\\tA\")).write(o0)\nrender(o0)\n")
        #expect(diags(jsonMidi).isEmpty)
        #expect(try seedArg(jsonMidi).field("name")?.string == "Synth \"1\"\tA")

        let zoneMidi = try validate("search synth\nnoise(seed: midi(zone: midiZone.lower, members: 4, mode: midiMode.cc, cc: 74)).write(o0)\nrender(o0)\n")
        let zoneMidiArg = try seedArg(zoneMidi)
        #expect(diags(zoneMidi).isEmpty)
        #expect(zoneMidiArg.field("channel")?.isUndefined == true)
        #expect(zoneMidiArg.field("zone")?.number == 0)
        #expect(zoneMidiArg.field("members")?.number == 4)
        #expect(zoneMidiArg.field("mode")?.number == 5)
        #expect(zoneMidiArg.field("cc")?.number == 74)

        // Invalid MIDI cc14, missing nrpn, out-of-range channel
        let badCc14 = try validate("search synth\nnoise(seed: midi(1, mode: midiMode.cc14, cc: 32)).write(o0)\nrender(o0)\n")
        let badCc14Arg = try seedArg(badCc14)
        #expect(badCc14Arg.field("_invalid")?.bool == true)
        #expect(badCc14Arg.field("cc")?.number == 1)
        #expect(diags(badCc14).map { "\($0.code):\($0.message)" } == ["S002:midi() cc must be at most 31 (got 32)"])

        let missingNrpn = try validate("search synth\nnoise(seed: midi(1, mode: midiMode.nrpn)).write(o0)\nrender(o0)\n")
        #expect(try seedArg(missingNrpn).field("_invalid")?.bool == true)
        #expect(diags(missingNrpn).map { "\($0.code):\($0.message)" } == ["S002:midi() nrpn mode requires a parameter number: '[Midi]'"])

        // Valid and invalid audio() descriptors, including boolean channel formatting and string channel error
        let basicAudio = try validate("search synth\nnoise(seed: audio(audioBand.low)).write(o0)\nrender(o0)\n")
        let basicAudioArg = try seedArg(basicAudio)
        #expect(diags(basicAudio).isEmpty)
        #expect(basicAudioArg.field("type")?.string == "Audio")
        #expect(basicAudioArg.field("band")?.number == 0)
        #expect(basicAudioArg.field("_invalid")?.bool == false)

        let devAudio = try validate("search synth\nnoise(seed: audio(low, 0.2, 0.8, channel: 2, name: 'Mic \"A\",\"B\"', id: \"dev-1\")).write(o0)\nrender(o0)\n")
        let devAudioArg = try seedArg(devAudio)
        #expect(diags(devAudio).isEmpty)
        #expect(devAudioArg.field("channel")?.number == 2)
        #expect(devAudioArg.field("name")?.string == "Mic \"A\",\"B\"")
        #expect(devAudioArg.field("id")?.string == "dev-1")
        #expect(devAudioArg.field("_invalid")?.bool == false)

        let badBoolCh = try validate("search synth\nnoise(seed: audio(audioBand.low, channel: true)).write(o0)\nrender(o0)\n")
        #expect(try seedArg(badBoolCh).field("_invalid")?.bool == true)
        #expect(diags(badBoolCh).map { "\($0.code):\($0.message)" } == ["S002:audio() channel must be a positive integer from 1 to 32 (got true)"])

        let badStrCh = try validate("search synth\nnoise(seed: audio(audioBand.low, channel: \"1\")).write(o0)\nrender(o0)\n")
        #expect(try seedArg(badStrCh).field("_invalid")?.bool == true)
        #expect(diags(badStrCh).map { "\($0.code):\($0.message)" } == ["S001:String literal not allowed for audio() channel: '1'"])

        let badBandNum = try validate("search synth\nnoise(seed: audio(9)).write(o0)\nrender(o0)\n")
        #expect(try seedArg(badBandNum).field("_invalid")?.bool == true)
        #expect(diags(badBandNum).map { "\($0.code):\($0.message)" } == ["S002:audio() band must resolve to an integer from 0 to 4 (got 9)"])

        let badBandIdent = try validate("search synth\nnoise(seed: audio(bogus)).write(o0)\nrender(o0)\n")
        #expect(try seedArg(badBandIdent).field("_invalid")?.bool == true)
        #expect(diags(badBandIdent).map { "\($0.code):\($0.message)" } == ["S002:audio() band must resolve to an integer from 0 to 4 (got undefined): 'bogus'"])

        // Nested osc(midi(audio())) + invalid propagation + let-bound substitution
        let nested = try validate("search synth\nnoise(seed: osc(speed: midi(1, min: audio(audioBand.mid)))).write(o0)\nrender(o0)\n")
        let nestedArg = try seedArg(nested)
        #expect(diags(nested).isEmpty)
        #expect(nestedArg.field("type")?.string == "Oscillator")
        #expect(nestedArg.field("speed")?.field("type")?.string == "Midi")
        #expect(nestedArg.field("speed")?.field("min")?.field("type")?.string == "Audio")
        #expect(nestedArg.field("speed")?.field("min")?.field("band")?.number == 1)

        let nestedInvalid = try validate("search synth\nnoise(seed: audio(audioBand.low, min: midi(17))).write(o0)\nrender(o0)\n")
        let nestedInvalidArg = try seedArg(nestedInvalid)
        #expect(nestedInvalidArg.field("_invalid")?.bool == true)
        #expect(nestedInvalidArg.field("min")?.field("_invalid")?.bool == true)
        #expect(diags(nestedInvalid).map { "\($0.code):\($0.message)" } == ["S002:midi() channel must be at most 16 (got 17)"])

        let letBound = try validate("search synth\nlet ch = 3\nlet m = midi(ch)\nnoise(seed: osc(speed: m)).write(o0)\nrender(o0)\n")
        let letBoundArg = try seedArg(letBound)
        #expect(diags(letBound).isEmpty)
        #expect(letBoundArg.field("speed")?.field("channel")?.number == 3)
        #expect(letBoundArg.field("speed")?.field("_varRef")?.string == "m")
    }

    @Test func oversizedAutomationEnumsEmitS002WithoutTrapping() throws {
        let registry = try EffectRegistry.bundled()

        func validate(_ source: String) throws -> ParserValue {
            let parsed = try NoisemakerParser.parse(source)
            return try NoisemakerValidator.validate(parsed, registry: registry)
        }

        func seedArg(_ validated: ParserValue) throws -> ParserValue {
            let plans = try #require(validated.field("plans")?.elements)
            for plan in plans {
                for step in plan.field("chain")?.elements ?? [] {
                    if step.field("op")?.string == "synth.noise",
                       let value = step.field("args")?.field("seed") {
                        return value
                    }
                }
            }
            Issue.record("Missing synth.noise.seed")
            return .undefined
        }

        func diags(_ validated: ParserValue) -> [(code: String, severity: String, message: String, identifier: String?)] {
            (validated.field("diagnostics")?.elements ?? []).map { entry in
                (
                    code: entry.field("code")?.string ?? "",
                    severity: entry.field("severity")?.string ?? "",
                    message: entry.field("message")?.string ?? "",
                    identifier: entry.field("identifier")?.string
                )
            }
        }

        let bigAudio = try validate("search synth\nnoise(seed: audio(100000000000000000000)).write(o0)\nrender(o0)\n")
        #expect(try seedArg(bigAudio).field("_invalid")?.bool == true)
        #expect(diags(bigAudio).map { "\($0.code):\($0.severity):\($0.message)" } == [
            "S002:warning:audio() band must resolve to an integer from 0 to 4 (got 100000000000000000000)"
        ])
        #expect(diags(bigAudio).first?.identifier == "100000000000000000000")

        let negBigAudio = try validate("search synth\nnoise(seed: audio(-100000000000000000000)).write(o0)\nrender(o0)\n")
        #expect(try seedArg(negBigAudio).field("_invalid")?.bool == true)
        #expect(diags(negBigAudio).map { "\($0.code):\($0.message)" } == [
            "S002:audio() band must resolve to an integer from 0 to 4 (got -100000000000000000000)"
        ])

        let expAudio = try validate("search synth\nnoise(seed: audio(1000000000000000000000)).write(o0)\nrender(o0)\n")
        #expect(try seedArg(expAudio).field("_invalid")?.bool == true)
        #expect(diags(expAudio).map { "\($0.code):\($0.message)" } == [
            "S002:audio() band must resolve to an integer from 0 to 4 (got 1e+21)"
        ])

        let negZeroAudio = try validate("search synth\nnoise(seed: audio(-0)).write(o0)\nrender(o0)\n")
        #expect(diags(negZeroAudio).isEmpty)
        #expect(try seedArg(negZeroAudio).field("band")?.number == 0)
        #expect(try seedArg(negZeroAudio).field("_invalid")?.bool == false)

        let bigMidiMode = try validate("search synth\nnoise(seed: midi(channel: 1, mode: 100000000000000000000)).write(o0)\nrender(o0)\n")
        #expect(try seedArg(bigMidiMode).field("mode")?.number == 4)
        #expect(diags(bigMidiMode).map { "\($0.code):\($0.message)" } == [
            "S002:midi() mode must resolve to a supported enum value: '100000000000000000000'"
        ])

        let bigMidiZone = try validate("search synth\nnoise(seed: midi(zone: 100000000000000000000)).write(o0)\nrender(o0)\n")
        #expect(try seedArg(bigMidiZone).field("_invalid")?.bool == true)
        #expect(diags(bigMidiZone).map { "\($0.code):\($0.message)" } == [
            "S002:midi() zone must resolve to a supported enum value: '100000000000000000000'"
        ])

        let bigOscType = try validate("search synth\nnoise(seed: osc(type: 100000000000000000000)).write(o0)\nrender(o0)\n")
        #expect(try seedArg(bigOscType).field("oscType")?.number == 0)
        #expect(diags(bigOscType).map { "\($0.code):\($0.message)" } == [
            "S002:osc() type must resolve to a supported enum value: '100000000000000000000'"
        ])

        let bigMidiChannel = try validate("search synth\nnoise(seed: midi(channel: 100000000000000000000)).write(o0)\nrender(o0)\n")
        #expect(try seedArg(bigMidiChannel).field("_invalid")?.bool == true)
        #expect(diags(bigMidiChannel).map { "\($0.code):\($0.message)" } == [
            "S002:midi() channel must be at most 16 (got 100000000000000000000)"
        ])
    }

    @Test func vec3EffectArgumentsCompileAutomationComponents() throws {
        func arg(_ validated: ParserValue, op: String, name: String) throws -> ParserValue {
            for plan in validated.field("plans")?.elements ?? [] {
                for step in plan.field("chain")?.elements ?? [] {
                    if step.field("op")?.string == op, let value = step.field("args")?.field(name) {
                        return value
                    }
                }
            }
            Issue.record("Missing \(op).\(name)")
            return .undefined
        }

        let oscStages = try NoisemakerCompiler().compileStages(
            source: "search synth, render\nnoise().renderLandscape3d(rotation: vec3(osc(), 0, 0)).write(o0)\nrender(o0)\n")
        let oscDiags = oscStages.validated.field("diagnostics")?.elements ?? []
        #expect(oscDiags.isEmpty)
        let rotation = try arg(oscStages.validated, op: "render.renderLandscape3d", name: "rotation")
        let rotationElems = try #require(rotation.elements)
        #expect(rotationElems.count == 3)
        #expect(rotationElems[0].field("type")?.string == "Oscillator")
        #expect(rotationElems[0].field("oscType")?.number == 0)
        #expect(rotationElems[0].field("min")?.number == 0)
        #expect(rotationElems[0].field("max")?.number == 1)
        #expect(rotationElems[0].field("speed")?.number == 1)
        #expect(rotationElems[0].field("offset")?.number == 0)
        #expect(rotationElems[0].field("seed")?.number == 1)
        #expect(rotationElems[0].field("_ast")?.field("type")?.string == "Oscillator")
        #expect(rotationElems[1] == .number(0))
        #expect(rotationElems[2] == .number(0))

        let mixedStages = try NoisemakerCompiler().compileStages(
            source: "search synth, render\nlet a = osc(min: 0.2, max: 0.8)\nnoise().renderLandscape3d(translation: vec3(a, midi(channel: 1, mode: cc, cc: 7), audio(low))).write(o0)\nrender(o0)\n")
        let mixedDiags = mixedStages.validated.field("diagnostics")?.elements ?? []
        #expect(mixedDiags.isEmpty)
        let translation = try arg(mixedStages.validated, op: "render.renderLandscape3d", name: "translation")
        let transElems = try #require(translation.elements)
        #expect(transElems.count == 3)
        #expect(transElems[0].field("type")?.string == "Oscillator")
        #expect(transElems[0].field("_varRef")?.string == "a")
        #expect(transElems[0].field("min")?.number == 0.2)
        #expect(transElems[0].field("max")?.number == 0.8)
        #expect(transElems[1].field("type")?.string == "Midi")
        #expect(transElems[1].field("channel")?.number == 1)
        #expect(transElems[1].field("mode")?.number == 5)
        #expect(transElems[1].field("cc")?.number == 7)
        #expect(transElems[2].field("type")?.string == "Audio")
        #expect(transElems[2].field("band")?.number == 0)
        #expect(transElems[2].field("_invalid")?.bool == false)

        let invalidStages = try NoisemakerCompiler().compileStages(
            source: "search synth, render\nnoise().renderLandscape3d(rotation: vec3(\"bad\", 1, 2)).write(o0)\nrender(o0)\n")
        let invalidDiags = invalidStages.validated.field("diagnostics")?.elements ?? []
        #expect(invalidDiags.count == 1)
        #expect(invalidDiags[0].field("code")?.string == "S002")
        #expect(invalidDiags[0].field("message")?.string == "Argument out of range for 'rotation' in renderLandscape3d()")
        #expect(try arg(invalidStages.validated, op: "render.renderLandscape3d", name: "rotation") == .array([.number(0), .number(1), .number(2)]))

        let nonFiniteStages = try NoisemakerCompiler().compileStages(
            source: "search synth, render\nnoise().renderLandscape3d(rotation: vec3(1 / 0, osc(), 0)).write(o0)\nrender(o0)\n")
        let nonFiniteDiags = nonFiniteStages.validated.field("diagnostics")?.elements ?? []
        #expect(nonFiniteDiags.count == 1)
        #expect(nonFiniteDiags[0].field("code")?.string == "S002")
        #expect(nonFiniteDiags[0].field("message")?.string == "Argument out of range for 'rotation' in renderLandscape3d() (got Infinity, requires a finite number)")
        #expect(try arg(nonFiniteStages.validated, op: "render.renderLandscape3d", name: "rotation") == .array([.number(45), .number(324.73561), .number(330)]))
    }

    @Test func programSeedInheritanceMatchesReferenceCompiler() throws {
        func collectSteps(_ plans: [ParserValue]) -> [ParserValue] {
            var steps: [ParserValue] = []
            func visit(_ plan: ParserValue) {
                if plan.type == "Branch" {
                    for item in plan.field("then")?.elements ?? [] { visit(item) }
                    for item in plan.field("elif")?.elements ?? [] {
                        for branch in item.field("then")?.elements ?? [] { visit(branch) }
                    }
                    for item in plan.field("else")?.elements ?? [] { visit(item) }
                    return
                }
                for step in plan.field("chain")?.elements ?? [] {
                    if step.field("builtin")?.bool != true { steps.append(step) }
                }
            }
            for plan in plans { visit(plan) }
            return steps
        }

        let compiler = try NoisemakerCompiler()

        // 1. Issue #55 regression: seed 1234 with both `seed` (noise, pointsEmit) and `inheritsSeed: true` (life.matrixSeed).
        let seeded = try compiler.compileStages(
            source: "search synth, points, render\nseed 1234\nnoise().pointsEmit().life().pointsRender().write(o0)\nrender(o0)\n")
        #expect(seeded.validated.field("diagnostics")?.elements?.isEmpty == true)
        #expect(seeded.validated.field("seed")?.number == 1234)
        let seededSteps = collectSteps(seeded.validated.field("plans")?.elements ?? [])
        #expect(seededSteps.count == 4)
        #expect(seededSteps[0].field("op")?.string == "synth.noise")
        #expect(seededSteps[0].field("args")?.field("seed")?.number == 84)
        #expect(seededSteps[0].field("inheritedSeeds")?.field("seed")?.bool == true)
        #expect(seededSteps[0].field("authoredSeeds") == nil)
        #expect(seededSteps[1].field("op")?.string == "render.pointsEmit")
        #expect(seededSteps[1].field("args")?.field("seed")?.number == 81)
        #expect(seededSteps[1].field("inheritedSeeds")?.field("seed")?.bool == true)
        #expect(seededSteps[1].field("authoredSeeds") == nil)
        #expect(seededSteps[2].field("op")?.string == "points.life")
        #expect(seededSteps[2].field("args")?.field("matrixSeed")?.number == 935)
        #expect(seededSteps[2].field("inheritedSeeds")?.field("matrixSeed")?.bool == true)
        #expect(seededSteps[2].field("authoredSeeds") == nil)
        #expect(seededSteps[3].field("inheritedSeeds") == nil)

        // Derived seeds reach the compiled graph passes' uniforms as well.
        let passes = try #require(seeded.graph.field("passes")?.arrayValue)
        let noisePass = try #require(passes.first { $0.field("effectKey")?.stringValue == "synth.noise" })
        let emitPass = try #require(passes.first { $0.field("effectKey")?.stringValue == "render.pointsEmit" })
        let lifePass = try #require(passes.first { $0.field("effectKey")?.stringValue == "points.life" })
        #expect(noisePass.field("uniforms")?.field("seed")?.numberValue == 84)
        #expect(emitPass.field("uniforms")?.field("seed")?.numberValue == 81)
        #expect(lifePass.field("uniforms")?.field("matrixSeed")?.numberValue == 935)

        // 2. Without a seed directive, defaults remain unchanged and no inheritance sidecars appear.
        let unseeded = try compiler.compileStages(
            source: "search synth, points, render\nnoise().pointsEmit().life().pointsRender().write(o0)\nrender(o0)\n")
        let unseededSteps = collectSteps(unseeded.validated.field("plans")?.elements ?? [])
        #expect(unseededSteps[0].field("args")?.field("seed")?.number == 1)
        #expect(unseededSteps[0].field("inheritedSeeds") == nil)
        #expect(unseededSteps[0].field("authoredSeeds") == nil)
        #expect(unseededSteps[1].field("args")?.field("seed")?.number == 0)
        #expect(unseededSteps[2].field("args")?.field("matrixSeed")?.number == 42)
        #expect(unseededSteps[2].field("inheritedSeeds") == nil)

        // 3. Boundary uint32 seeds: 0 and 4294967295.
        let seedZero = try compiler.compileStages(
            source: "search synth, points, render\nseed 0\nnoise().pointsEmit().life().pointsRender().write(o0)\nrender(o0)\n")
        let zeroSteps = collectSteps(seedZero.validated.field("plans")?.elements ?? [])
        #expect(zeroSteps[0].field("args")?.field("seed")?.number == 88)
        #expect(zeroSteps[1].field("args")?.field("seed")?.number == 19)
        #expect(zeroSteps[2].field("args")?.field("matrixSeed")?.number == 950)

        let seedMax = try compiler.compileStages(
            source: "search synth, points, render\nseed 4294967295\nnoise().pointsEmit().life().pointsRender().write(o0)\nrender(o0)\n")
        let maxSteps = collectSteps(seedMax.validated.field("plans")?.elements ?? [])
        #expect(maxSteps[0].field("args")?.field("seed")?.number == 67)
        #expect(maxSteps[1].field("args")?.field("seed")?.number == 100)
        #expect(maxSteps[2].field("args")?.field("matrixSeed")?.number == 946)

        // 4. Explicit seed / inheritsSeed overrides (literal, let, and state identifier) are authored, not overwritten.
        let explicit = try compiler.compileStages(
            source: "search synth, points, render\nseed 1234\nnoise(seed: 7).pointsEmit().life(matrixSeed: 99).pointsRender().write(o0)\nrender(o0)\n")
        let explicitSteps = collectSteps(explicit.validated.field("plans")?.elements ?? [])
        #expect(explicitSteps[0].field("args")?.field("seed")?.number == 7)
        #expect(explicitSteps[0].field("authoredSeeds")?.elements?.compactMap(\.string) == ["seed"])
        #expect(explicitSteps[0].field("inheritedSeeds") == nil)
        #expect(explicitSteps[1].field("args")?.field("seed")?.number == 81)
        #expect(explicitSteps[1].field("inheritedSeeds")?.field("seed")?.bool == true)
        #expect(explicitSteps[2].field("args")?.field("matrixSeed")?.number == 99)
        #expect(explicitSteps[2].field("authoredSeeds")?.elements?.compactMap(\.string) == ["matrixSeed"])
        #expect(explicitSteps[2].field("inheritedSeeds") == nil)

        let letSeed = try compiler.compileStages(
            source: "search synth\nseed 1234\nlet s = 55\nnoise(seed: s).write(o0)\nrender(o0)\n")
        let letSteps = collectSteps(letSeed.validated.field("plans")?.elements ?? [])
        #expect(letSteps[0].field("args")?.field("seed")?.number == 55)
        #expect(letSteps[0].field("authoredSeeds")?.elements?.compactMap(\.string) == ["seed"])
        #expect(letSteps[0].field("inheritedSeeds") == nil)

        let stateSeed = try compiler.compileStages(
            source: "search synth\nseed 1234\nnoise(seed: seed).write(o0)\nrender(o0)\n")
        let stateSteps = collectSteps(stateSeed.validated.field("plans")?.elements ?? [])
        #expect(stateSteps[0].field("args")?.field("seed")?.field("fn") != nil)
        #expect(stateSteps[0].field("authoredSeeds")?.elements?.compactMap(\.string) == ["seed"])
        #expect(stateSteps[0].field("inheritedSeeds") == nil)

        // 5. Migrated/renamed ops draw under their first migration name (classicNoisedeck.kaleido / cellRefract).
        let migrated = try compiler.compileStages(
            source: "search synth, filter\nseed 1234\nnoise().kaleido().cellRefract().write(o0)\nrender(o0)\n")
        let migratedSteps = collectSteps(migrated.validated.field("plans")?.elements ?? [])
        #expect(migratedSteps[0].field("args")?.field("seed")?.number == 84)
        #expect(migratedSteps[1].field("args")?.field("seed")?.number == 51)
        #expect(migratedSteps[2].field("args")?.field("seed")?.number == 19)

        // 6. Multiple instances, _id:, S014 priming, and duplicate _id: (S010).
        let primed = try compiler.compileStages(
            source: "search synth\nseed 1234\nnoise().write(o0)\nnoise(_id: \"noise_1\").write(o1)\nnoise().write(o2)\nrender(o0)\n")
        let primedSteps = collectSteps(primed.validated.field("plans")?.elements ?? [])
        #expect(primedSteps.map { $0.field("args")?.field("seed")?.number } == [23, 84, 74])

        let dupId = try compiler.compileStages(
            source: "search synth\nseed 1234\nnoise(_id: \"a\").write(o0)\nnoise(_id: \"a\").write(o1)\nrender(o0)\n")
        let dupSteps = collectSteps(dupId.validated.field("plans")?.elements ?? [])
        #expect(dupSteps.map { $0.field("args")?.field("seed")?.number } == [63, 30])

        // 7. If / elif / else and nested if branches scope draw keys by if_<n>/b<k>.
        let registry = try EffectRegistry.bundled()
        let branches = try NoisemakerValidator.validate(
            try NoisemakerParser.parse("search synth\nseed 1234\nif (false) { noise().write(o0) } elif (true) { noise().write(o0) } else { noise().write(o0) }\nrender(o0)\n"),
            registry: registry)
        let branchSteps = collectSteps(branches.field("plans")?.elements ?? [])
        #expect(branchSteps.map { $0.field("args")?.field("seed")?.number } == [20, 53, 21])

        let nestedIf = try NoisemakerValidator.validate(
            try NoisemakerParser.parse("search synth\nseed 1234\nif (true) { if (true) { noise().write(o0) } }\nrender(o0)\n"),
            registry: registry)
        let nestedSteps = collectSteps(nestedIf.field("plans")?.elements ?? [])
        #expect(nestedSteps.map { $0.field("args")?.field("seed")?.number } == [8])

        // 8. Inline surface chains key under the outer element + migrated parameter name (blendTex -> tex).
        let inlineChain = try compiler.compileStages(
            source: "search synth, filter, mixer\nseed 1234\nnoise().blendMode(blendTex: noise().kaleido()).write(o0)\nrender(o0)\n")
        let inlineSteps = collectSteps(inlineChain.validated.field("plans")?.elements ?? [])
        #expect(inlineSteps[0].field("op")?.string == "synth.noise")
        #expect(inlineSteps[0].field("args")?.field("seed")?.number == 84)
        #expect(inlineSteps[1].field("op")?.string == "synth.noise")
        #expect(inlineSteps[1].field("args")?.field("seed")?.number == 24)
        #expect(inlineSteps[2].field("op")?.string == "filter.kaleido")
        #expect(inlineSteps[2].field("args")?.field("seed")?.number == 69)

        // 9. Portable effects declaring inheritsSeed: true on a custom global also inherit program seed.
        var portableRegistry = try EffectRegistry.bundled()
        let portableDef = #"{"format":"noisemaker-portable-effect","version":2,"name":"Seed Probe","namespace":"user","func":"seedProbe","starter":true,"tiling":"exact","samplingRadius":0,"loopLevel":"exact","globals":{"customSeed":{"type":"int","default":7,"min":0,"max":500,"uniform":"customSeed","inheritsSeed":true}},"passes":{"main":{"program":"main","inputs":{},"outputs":{"fragColor":"outputTex"}}}}"#
        let portableWGSL = "@fragment fn main(@location(0) uv: vec2<f32>) -> @location(0) vec4<f32> { return vec4<f32>(1.0); }\n"
        try portableRegistry.registerPortable(definitionJSON: Data(portableDef.utf8), shaderSources: ["main": portableWGSL])
        let portableStages = try NoisemakerCompiler(registry: portableRegistry).compileStages(
            source: "search user\nseed 1234\nseedProbe().write(o0)\nrender(o0)\n")
        let portableSteps = collectSteps(portableStages.validated.field("plans")?.elements ?? [])
        #expect(portableSteps[0].field("args")?.field("customSeed")?.number == 457)
        #expect(portableSteps[0].field("inheritedSeeds")?.field("customSeed")?.bool == true)

        // 10. Effects held in `let`: counted once at declaration under scope + `let:<name>` (`#2` on redeclaration),
        //     not re-counted or re-scoped at uses (validator.js 50d8877f:1639-1755,2512-2591).
        // 10a. Simple let: `let n = noise()` -> 31 (both direct call and inline surface use).
        let letSimple = try compiler.compileStages(
            source: "search synth\nseed 1234\nlet n = noise()\nn().write(o0)\nrender(o0)\n")
        let letSimpleSteps = collectSteps(letSimple.validated.field("plans")?.elements ?? [])
        #expect(letSimpleSteps.map { $0.field("args")?.field("seed")?.number } == [31])
        #expect(letSimpleSteps[0].field("occurrence") == nil && letSimpleSteps[0].field("keyName") == nil)

        // 10b. Used twice -> 31, 31.
        let letTwice = try compiler.compileStages(
            source: "search synth\nseed 1234\nlet n = noise()\nn().write(o0)\nn().write(o1)\nrender(o0)\n")
        let letTwiceSteps = collectSteps(letTwice.validated.field("plans")?.elements ?? [])
        #expect(letTwiceSteps.map { $0.field("args")?.field("seed")?.number } == [31, 31])

        // 10c. Chain let: `let n = noise().kaleido()` -> 31, 93.
        let letChain = try compiler.compileStages(
            source: "search synth, filter, mixer\nseed 1234\nlet n = noise().kaleido()\nsolid().blendMode(blendTex: n).write(o0)\nrender(o0)\n")
        let letChainSteps = collectSteps(letChain.validated.field("plans")?.elements ?? [])
        #expect(letChainSteps.first { $0.field("op")?.string == "synth.noise" }?.field("args")?.field("seed")?.number == 31)
        #expect(letChainSteps.first { $0.field("op")?.string == "filter.kaleido" }?.field("args")?.field("seed")?.number == 93)

        // 10d. Unused let still consumes occurrence count: outer `noise()` -> 30 (noise_2).
        let letUnused = try compiler.compileStages(
            source: "search synth\nseed 1234\nlet n = noise()\nnoise().write(o0)\nrender(o0)\n")
        let letUnusedSteps = collectSteps(letUnused.validated.field("plans")?.elements ?? [])
        #expect(letUnusedSteps.map { $0.field("args")?.field("seed")?.number } == [30])
        #expect(letUnusedSteps[0].field("occurrence")?.string == "noise_2")

        // 10e. `noise()` before let -> outer 84, let 20.
        let letAfterNoise = try compiler.compileStages(
            source: "search synth\nseed 1234\nnoise().write(o0)\nlet n = noise()\nn().write(o1)\nrender(o0)\n")
        let letAfterSteps = collectSteps(letAfterNoise.validated.field("plans")?.elements ?? [])
        #expect(letAfterSteps.map { $0.field("args")?.field("seed")?.number } == [84, 20])

        // 10f. `let n = noise(_id: "a")` -> 78.
        let letWithId = try compiler.compileStages(
            source: "search synth\nseed 1234\nlet n = noise(_id: \"a\")\nn().write(o0)\nrender(o0)\n")
        let letWithIdSteps = collectSteps(letWithId.validated.field("plans")?.elements ?? [])
        #expect(letWithIdSteps.map { $0.field("args")?.field("seed")?.number } == [78])

        // 10g. `if (true) { let n = noise(); n().write(o0) }` -> 72 (and outer let used in if stays 31).
        let letInIf = try NoisemakerValidator.validate(
            try NoisemakerParser.parse("search synth\nseed 1234\nif (true) { let n = noise(); n().write(o0) }\nrender(o0)\n"),
            registry: registry)
        let letInIfSteps = collectSteps(letInIf.field("plans")?.elements ?? [])
        #expect(letInIfSteps.map { $0.field("args")?.field("seed")?.number } == [72])

        let outerLetInIf = try NoisemakerValidator.validate(
            try NoisemakerParser.parse("search synth\nseed 1234\nlet n = noise()\nif (true) { n().write(o0) }\nrender(o0)\n"),
            registry: registry)
        let outerLetInIfSteps = collectSteps(outerLetInIf.field("plans")?.elements ?? [])
        #expect(outerLetInIfSteps.map { $0.field("args")?.field("seed")?.number } == [31])

        // 10h. `let m = n` alias keeps n's key -> 31.
        let letAlias = try compiler.compileStages(
            source: "search synth\nseed 1234\nlet n = noise()\nlet m = n\nm().write(o0)\nrender(o0)\n")
        let letAliasSteps = collectSteps(letAlias.validated.field("plans")?.elements ?? [])
        #expect(letAliasSteps.map { $0.field("args")?.field("seed")?.number } == [31])

        // 10i. Nested value inside let: `let n = cell().blendMode(tex: noise())` + outer `cell()` -> outer 27, inner cell 94, inner noise 94.
        let letNested = try compiler.compileStages(
            source: "search synth, mixer\nseed 1234\nlet n = cell().blendMode(blendTex: noise())\ncell().blendMode(blendTex: n).write(o0)\nrender(o0)\n")
        let letNestedSteps = collectSteps(letNested.validated.field("plans")?.elements ?? [])
        let cellSeeds = letNestedSteps.filter { $0.field("op")?.string == "synth.cell" }.map { $0.field("args")?.field("seed")?.number }
        let innerNoiseSeed = letNestedSteps.first { $0.field("op")?.string == "synth.noise" }?.field("args")?.field("seed")?.number
        #expect(cellSeeds == [27, 94])
        #expect(innerNoiseSeed == 94)

        // 10j. Second declaration of same let name in one scope uses `#2` -> 88; call-site `_id:` overrides -> 83.
        let letRedecl = try compiler.compileStages(
            source: "search synth\nseed 1234\nlet n = noise()\nlet n = noise()\nn().write(o0)\nrender(o0)\n")
        let letRedeclSteps = collectSteps(letRedecl.validated.field("plans")?.elements ?? [])
        #expect(letRedeclSteps.map { $0.field("args")?.field("seed")?.number } == [88])

        let letCallId = try compiler.compileStages(
            source: "search synth\nseed 1234\nlet n = noise()\nn(_id: \"b\").write(o0)\nrender(o0)\n")
        let letCallIdSteps = collectSteps(letCallId.validated.field("plans")?.elements ?? [])
        #expect(letCallIdSteps.map { $0.field("args")?.field("seed")?.number } == [83])

        // 10k. Calling a let inside another let, filter let, primed let _id:, call-site _id: clash, and call-site inline arg.
        let letCallLet = try compiler.compileStages(
            source: "search synth\nseed 1234\nlet n = noise()\nlet m = n()\nm().write(o0)\nrender(o0)\n")
        #expect(collectSteps(letCallLet.validated.field("plans")?.elements ?? []).map { $0.field("args")?.field("seed")?.number } == [68])

        let letFilter = try compiler.compileStages(
            source: "search synth, filter\nseed 1234\nlet k = kaleido()\nnoise().k().write(o0)\nrender(o0)\n")
        #expect(collectSteps(letFilter.validated.field("plans")?.elements ?? []).map { $0.field("args")?.field("seed")?.number } == [84, 32])

        let letPrimed = try compiler.compileStages(
            source: "search synth, filter, mixer\nseed 1234\nlet n = noise().kaleido(_id: \"noise_1\")\nsolid().blendMode(blendTex: n).write(o0)\nrender(o0)\n")
        let letPrimedSteps = collectSteps(letPrimed.validated.field("plans")?.elements ?? [])
        #expect(letPrimedSteps.first { $0.field("op")?.string == "synth.noise" }?.field("args")?.field("seed")?.number == 45)
        #expect(letPrimedSteps.first { $0.field("op")?.string == "filter.kaleido" }?.field("args")?.field("seed")?.number == 91)
        #expect((letPrimed.validated.field("diagnostics")?.elements ?? []).contains { $0.field("code")?.string == "S014" })

        let letCallClash = try compiler.compileStages(
            source: "search synth\nseed 1234\nlet n = noise()\nn(_id: \"noise_1\").write(o0)\nrender(o0)\n")
        #expect(collectSteps(letCallClash.validated.field("plans")?.elements ?? []).map { $0.field("args")?.field("seed")?.number } == [45])
        #expect((letCallClash.validated.field("diagnostics")?.elements ?? []).contains { $0.field("code")?.string == "S014" })

        let letCallArg = try compiler.compileStages(
            source: "search synth, mixer\nseed 1234\nlet b = blendMode()\ncell().b(blendTex: noise()).write(o0)\nrender(o0)\n")
        let letCallArgSteps = collectSteps(letCallArg.validated.field("plans")?.elements ?? [])
        #expect(letCallArgSteps.first { $0.field("op")?.string == "synth.cell" }?.field("args")?.field("seed")?.number == 47)
        #expect(letCallArgSteps.first { $0.field("op")?.string == "synth.noise" }?.field("args")?.field("seed")?.number == 78)

        // 10l. Non-literal `_id:` referencing another `let` inside a `let` is refused with S001 (not accepted as literal).
        for useSite in [
            "solid().blendMode(blendTex: n).write(o0)",
            "n().write(o0)"
        ] {
            let varIdInLet = try NoisemakerValidator.validate(
                try NoisemakerParser.parse("search synth, mixer\nseed 1234\nlet i = \"a\"\nlet n = noise(_id: i)\n\(useSite)\nrender(o0)\n"),
                registry: registry)
            let varIdDiags = varIdInLet.field("diagnostics")?.elements ?? []
            #expect(varIdDiags.contains {
                $0.field("code")?.string == "S001" && $0.field("severity")?.string == "error"
            }, "var-ref _id inside let must emit S001 for \(useSite)")
            let varIdNoise = collectSteps(varIdInLet.field("plans")?.elements ?? []).first {
                $0.field("op")?.string == "synth.noise"
            }
            #expect(varIdNoise?.field("args")?.field("_id") == nil, "var-ref _id must not be accepted as literal for \(useSite)")
        }

        // 10m. Additional seed-inheritance break tests (seed 1234):
        // (a) Nested noise inside let consumes noise_1 so a following outer noise() draws 30.
        let nestedCounted = try compiler.compileStages(
            source: "search synth, mixer\nseed 1234\nlet n = cell().blendMode(blendTex: noise())\nnoise().write(o0)\nrender(o0)\n")
        let nestedCountedSteps = collectSteps(nestedCounted.validated.field("plans")?.elements ?? [])
        #expect(nestedCountedSteps.map { $0.field("args")?.field("seed")?.number } == [30])

        // (b) Same let used as value inside `if (true)` keeps declaration scope: held cell 94, held noise 94.
        let nestedInIf = try NoisemakerValidator.validate(
            try NoisemakerParser.parse("search synth, mixer\nseed 1234\nlet n = cell().blendMode(blendTex: noise())\nif (true) { cell().blendMode(blendTex: n).write(o0) }\nrender(o0)\n"),
            registry: registry)
        let nestedInIfSteps = collectSteps(nestedInIf.field("plans")?.elements ?? [])
        let nestedInIfCells = nestedInIfSteps.filter { $0.field("op")?.string == "synth.cell" }
            .map { $0.field("args")?.field("seed")?.number }
        let nestedInIfNoise = nestedInIfSteps.first { $0.field("op")?.string == "synth.noise" }?
            .field("args")?.field("seed")?.number
        #expect(nestedInIfCells.last == 94)
        #expect(nestedInIfNoise == 94)

        // (c) Call-site inline arg passed to a filter/mixer let inside `if (true)` uses call scope: cell 47, noise 36.
        let callArgInIf = try NoisemakerValidator.validate(
            try NoisemakerParser.parse("search synth, mixer\nseed 1234\nlet b = blendMode()\nif (true) { cell().b(blendTex: noise()).write(o0) }\nrender(o0)\n"),
            registry: registry)
        let callArgInIfSteps = collectSteps(callArgInIf.field("plans")?.elements ?? [])
        #expect(callArgInIfSteps.first { $0.field("op")?.string == "synth.cell" }?.field("args")?.field("seed")?.number == 47)
        #expect(callArgInIfSteps.first { $0.field("op")?.string == "synth.noise" }?.field("args")?.field("seed")?.number == 36)

        // (d) Reusing the same call-site `_id:` twice on a let claims it once (83) and falls back with S010 (31).
        let repeatCallId = try compiler.compileStages(
            source: "search synth\nseed 1234\nlet n = noise()\nn(_id: \"b\").write(o0)\nn(_id: \"b\").write(o1)\nrender(o0)\n")
        let repeatCallIdSteps = collectSteps(repeatCallId.validated.field("plans")?.elements ?? [])
        #expect(repeatCallIdSteps.map { $0.field("args")?.field("seed")?.number } == [83, 31])
        #expect((repeatCallId.validated.field("diagnostics")?.elements ?? []).contains { $0.field("code")?.string == "S010" })

        // (e) Call-site keyword argument overrides the argument written in the `let` declaration.
        let callOverride = try compiler.compileStages(
            source: "search synth\nseed 1234\nlet n = noise(scaleX: 20)\nn(scaleX: 7).write(o0)\nrender(o0)\n")
        let callOverrideSteps = collectSteps(callOverride.validated.field("plans")?.elements ?? [])
        #expect(callOverrideSteps.first?.field("args")?.field("scaleX")?.number == 7)
    }

    @Test func elementSeedScopesAndValidationMatchPinnedAuthority() throws {
        let compiler = try NoisemakerCompiler()
        let registry = try EffectRegistry.bundled()

        func collectSteps(_ plans: [ParserValue]) -> [ParserValue] {
            var out: [ParserValue] = []
            for plan in plans {
                if let chain = plan.field("chain")?.elements {
                    out.append(contentsOf: chain.filter { $0.field("builtin")?.bool != true })
                }
                for key in ["then", "else"] {
                    if let body = plan.field(key)?.elements {
                        out.append(contentsOf: collectSteps(body))
                    }
                }
                for item in plan.field("elif")?.elements ?? [] {
                    if let body = item.field("then")?.elements {
                        out.append(contentsOf: collectSteps(body))
                    }
                }
            }
            return out
        }

        func validateOnly(_ source: String) throws -> ParserValue {
            try NoisemakerValidator.validate(try NoisemakerParser.parse(source), registry: registry)
        }

        // 1. Unseeded `_seed: 5` inherits under restarted key `synth.noise/seed/inherit` -> 61,
        //    marks `draws: true`, keeps `_seed: 5` on step args, and keeps `_seed` out of graph uniforms.
        let basic = try compiler.compileStages(source: "search synth\nnoise(_seed: 5).write(o0)\nrender(o0)\n")
        #expect(basic.validated.field("diagnostics")?.elements?.isEmpty == true)
        #expect(basic.validated.field("draws")?.bool == true)
        let basicSteps = collectSteps(basic.validated.field("plans")?.elements ?? [])
        #expect(basicSteps.count == 1)
        #expect(basicSteps[0].field("args")?.field("seed")?.number == 61)
        #expect(basicSteps[0].field("args")?.field("_seed")?.number == 5)
        #expect(basicSteps[0].field("inheritedSeeds")?.field("seed")?.bool == true)
        let basicGraph = try compiler.compile(source: "search synth\nnoise(_seed: 5).write(o0)\nrender(o0)\n")
        #expect(!basicGraph.passes.isEmpty)
        for pass in basicGraph.passes {
            #expect(!pass.uniforms.contains { $0.name == "_seed" })
        }

        // 2. Siblings under a program seed restore the outer scope; unseeded sibling restores default.
        let seededSiblings = try compiler.compileStages(
            source: "search synth\nseed 99\nnoise().write(o0)\nnoise(_seed: 5).write(o1)\nnoise().write(o2)\nrender(o0)\n")
        let seededSiblingSteps = collectSteps(seededSiblings.validated.field("plans")?.elements ?? [])
        #expect(seededSiblingSteps.map { $0.field("args")?.field("seed")?.number } == [68, 61, 89])
        #expect(seededSiblingSteps[1].field("args")?.field("_seed")?.number == 5)
        #expect(seededSiblingSteps[0].field("args")?.field("_seed") == nil)
        #expect(seededSiblingSteps[2].field("args")?.field("_seed") == nil)

        let unseededSibling = try compiler.compileStages(
            source: "search synth\nnoise(_seed: 5).write(o0)\nnoise().write(o1)\nrender(o0)\n")
        let unseededSiblingSteps = collectSteps(unseededSibling.validated.field("plans")?.elements ?? [])
        #expect(unseededSiblingSteps.map { $0.field("args")?.field("seed")?.number } == [61, 1])
        #expect(unseededSiblingSteps[0].field("inheritedSeeds")?.field("seed")?.bool == true)
        #expect(unseededSiblingSteps[1].field("inheritedSeeds") == nil)

        // 3. `_seed:` restarts keys regardless of enclosing control-flow scope or program seed.
        let inIf = try validateOnly("search synth\nseed 99\nif (true) { noise(_seed: 5).write(o0) }\nrender(o0)\n")
        let inIfSteps = collectSteps(inIf.field("plans")?.elements ?? [])
        #expect(inIfSteps.map { $0.field("args")?.field("seed")?.number } == [61])
        #expect(inIfSteps[0].field("args")?.field("_seed")?.number == 5)

        // 4. Explicit `seed:` always wins over `_seed:` and is recorded as authored, not inherited.
        let explicitWins = try compiler.compileStages(
            source: "search synth\nnoise(_seed: 5, seed: 42).write(o0)\nrender(o0)\n")
        let explicitSteps = collectSteps(explicitWins.validated.field("plans")?.elements ?? [])
        #expect(explicitSteps[0].field("args")?.field("seed")?.number == 42)
        #expect(explicitSteps[0].field("args")?.field("_seed")?.number == 5)
        #expect(explicitSteps[0].field("authoredSeeds")?.elements?.compactMap(\.string) == ["seed"])
        #expect(explicitSteps[0].field("inheritedSeeds") == nil)
        #expect(explicitWins.validated.field("draws") == nil)

        // 5. Boundary uint32 `_seed:` values 0 and 4294967295.
        let bounds = try compiler.compileStages(
            source: "search synth\nnoise(_seed: 0).write(o0)\nnoise(_seed: 4294967295).write(o1)\nrender(o0)\n")
        let boundSteps = collectSteps(bounds.validated.field("plans")?.elements ?? [])
        #expect(boundSteps.map { $0.field("args")?.field("seed")?.number } == [86, 17])
        #expect(boundSteps.map { $0.field("args")?.field("_seed")?.number } == [0, 4294967295])

        // 6. Inline surface arguments inside `_seed:` inherit under restarted keys; outer scope restores.
        let surfUnseeded = try compiler.compileStages(
            source: "search synth, mixer\nnoise().blendMode(_seed: 3, blendTex: noise()).write(o0)\nrender(o0)\n")
        let surfUnseededSteps = collectSteps(surfUnseeded.validated.field("plans")?.elements ?? [])
        #expect(surfUnseededSteps[0].field("args")?.field("seed")?.number == 1)
        #expect(surfUnseededSteps[0].field("inheritedSeeds") == nil)
        #expect(surfUnseededSteps[1].field("args")?.field("seed")?.number == 9)
        #expect(surfUnseededSteps[1].field("inheritedSeeds")?.field("seed")?.bool == true)
        #expect(surfUnseededSteps[2].field("args")?.field("_seed")?.number == 3)
        let surfGraph = try compiler.compile(
            source: "search synth, mixer\nnoise().blendMode(_seed: 3, blendTex: noise()).write(o0)\nrender(o0)\n")
        for pass in surfGraph.passes {
            #expect(!pass.uniforms.contains { $0.name == "_seed" })
        }

        let surfSeeded = try compiler.compileStages(
            source: "search synth, mixer\nseed 99\nnoise().blendMode(_seed: 3, blendTex: noise()).write(o0)\nnoise().write(o1)\nrender(o0)\n")
        let surfSeededNoise = collectSteps(surfSeeded.validated.field("plans")?.elements ?? [])
            .filter { $0.field("op")?.string == "synth.noise" }
            .map { $0.field("args")?.field("seed")?.number }
        #expect(surfSeededNoise == [68, 9, 89])

        let surfChain = try compiler.compileStages(
            source: "search synth, filter, mixer\nnoise().blendMode(_seed: 3, blendTex: noise().kaleido()).write(o0)\nrender(o0)\n")
        let surfChainSteps = collectSteps(surfChain.validated.field("plans")?.elements ?? [])
        #expect(surfChainSteps[1].field("args")?.field("seed")?.number == 9)
        #expect(surfChainSteps[2].field("args")?.field("seed")?.number == 36)

        let surfInIf = try validateOnly(
            "search synth, mixer\nseed 99\nif (true) { noise().blendMode(_seed: 3, blendTex: noise()).write(o0) }\nrender(o0)\n")
        let surfInIfNoise = collectSteps(surfInIf.field("plans")?.elements ?? [])
            .filter { $0.field("op")?.string == "synth.noise" }
            .map { $0.field("args")?.field("seed")?.number }
        #expect(surfInIfNoise == [28, 9])

        let surfThreeLevel = try compiler.compileStages(
            source: "search synth, mixer\nnoise().blendMode(_seed: 3, blendTex: noise().blendMode(blendTex: noise())).write(o0)\nrender(o0)\n")
        let surfThreeNoise = collectSteps(surfThreeLevel.validated.field("plans")?.elements ?? [])
            .filter { $0.field("op")?.string == "synth.noise" }
            .map { $0.field("args")?.field("seed")?.number }
        #expect(surfThreeNoise == [1, 9, 54])

        let innerOverride = try compiler.compileStages(
            source: "search synth, mixer\nnoise().blendMode(_seed: 3, blendTex: noise(_seed: 7)).write(o0)\nrender(o0)\n")
        let innerOverrideNoise = collectSteps(innerOverride.validated.field("plans")?.elements ?? [])
            .filter { $0.field("op")?.string == "synth.noise" }
        #expect(innerOverrideNoise.map { $0.field("args")?.field("seed")?.number } == [1, 61])
        #expect(innerOverrideNoise[1].field("args")?.field("_seed")?.number == 7)

        // 7. Interactions with `let` bindings.
        let outerLetInSeed = try compiler.compileStages(
            source: "search synth, mixer\nlet n = noise()\nnoise().blendMode(_seed: 3, blendTex: n).write(o0)\nrender(o0)\n")
        let outerLetNoise = collectSteps(outerLetInSeed.validated.field("plans")?.elements ?? [])
            .filter { $0.field("op")?.string == "synth.noise" }
        #expect(outerLetNoise.map { $0.field("args")?.field("seed")?.number } == [1, 27])
        #expect(outerLetNoise[1].field("inheritedSeeds")?.field("seed")?.bool == true)

        let letOwnSeed = try compiler.compileStages(
            source: "search synth\nlet n = noise(_seed: 5)\nn().write(o0)\nrender(o0)\n")
        let letOwnSeedSteps = collectSteps(letOwnSeed.validated.field("plans")?.elements ?? [])
        #expect(letOwnSeedSteps.map { $0.field("args")?.field("seed")?.number } == [61])
        #expect(letOwnSeedSteps[0].field("args")?.field("_seed")?.number == 5)

        let letCallOverride = try compiler.compileStages(
            source: "search synth\nseed 99\nlet n = noise()\nn(_seed: 5).write(o0)\nn().write(o1)\nrender(o0)\n")
        let letCallOverrideSteps = collectSteps(letCallOverride.validated.field("plans")?.elements ?? [])
        #expect(letCallOverrideSteps.map { $0.field("args")?.field("seed")?.number } == [61, 7])
        #expect(letCallOverrideSteps[0].field("args")?.field("_seed")?.number == 5)
        #expect(letCallOverrideSteps[1].field("args")?.field("_seed") == nil)

        let letBlendSeed = try compiler.compileStages(
            source: "search synth, mixer\nlet b = blendMode(_seed: 3)\ncell().b(blendTex: noise()).write(o0)\nrender(o0)\n")
        let letBlendSteps = collectSteps(letBlendSeed.validated.field("plans")?.elements ?? [])
        #expect(letBlendSteps.first { $0.field("op")?.string == "synth.cell" }?.field("args")?.field("seed")?.number == 1)
        #expect(letBlendSteps.first { $0.field("op")?.string == "synth.noise" }?.field("args")?.field("seed")?.number == 63)

        // 8. Custom `inheritsSeed: true` parameter (`life.matrixSeed`) inherits under `_seed: 5` -> 615.
        let lifeSeed = try compiler.compileStages(
            source: "search synth, points, render\nnoise().pointsEmit().life(_seed: 5).pointsRender().write(o0)\nrender(o0)\n")
        let lifeStep = try #require(collectSteps(lifeSeed.validated.field("plans")?.elements ?? [])
            .first { $0.field("op")?.string == "points.life" })
        #expect(lifeStep.field("args")?.field("matrixSeed")?.number == 615)
        #expect(lifeStep.field("args")?.field("_seed")?.number == 5)
        #expect(lifeStep.field("inheritedSeeds")?.field("matrixSeed")?.bool == true)

        // 9. Validation diagnostics: S012 for invalid literal/non-literal `_seed:`, S013 for random call.
        for (source, expectedCode, expectedMessage, expectedLine, expectedColumn) in [
            ("search synth\nnoise(_seed: 1.5).write(o0)\nrender(o0)\n", "S012", "_seed must be a whole number from 0 to 4294967295: '1.5'", 2, 14),
            ("search synth\nnoise(_seed: -1).write(o0)\nrender(o0)\n", "S012", "_seed must be a whole number from 0 to 4294967295: '-1'", 2, 15),
            ("search synth\nnoise(_seed: 4294967296).write(o0)\nrender(o0)\n", "S012", "_seed must be a whole number from 0 to 4294967295: '4294967296'", 2, 14),
            ("search synth\nnoise(_seed: 1 / 0).write(o0)\nrender(o0)\n", "S012", "_seed must be a whole number from 0 to 4294967295: 'Infinity'", 2, 14),
            ("search synth\nnoise(_seed: \"5\").write(o0)\nrender(o0)\n", "S012", "_seed must be a whole number from 0 to 4294967295", 2, 14),
            ("search synth\nnoise(_seed: true).write(o0)\nrender(o0)\n", "S012", "_seed must be a whole number from 0 to 4294967295: 'true'", 2, 14),
            ("search synth\nlet s = 5\nnoise(_seed: s).write(o0)\nrender(o0)\n", "S012", "_seed must be a whole number from 0 to 4294967295: 'noise'", 3, 1),
            ("search synth\nnoise(_seed: randInt(1, 5)).write(o0)\nrender(o0)\n", "S013", "A random call cannot set _seed: it must be a literal: 'noise'", 2, 1)
        ] {
            let validated = try validateOnly(source)
            let diags = try #require(validated.field("diagnostics")?.elements)
            #expect(diags.count == 1, "expected 1 diagnostic for \(source), got \(diags)")
            #expect(diags[0].field("code")?.string == expectedCode, "\(source)")
            #expect(diags[0].field("severity")?.string == "error", "\(source)")
            #expect(diags[0].field("message")?.string == expectedMessage, "\(source)")
            #expect(diags[0].field("location")?.field("line")?.number == Double(expectedLine), "\(source)")
            #expect(diags[0].field("location")?.field("column")?.number == Double(expectedColumn), "\(source)")
            let steps = collectSteps(validated.field("plans")?.elements ?? [])
            #expect(steps.first?.field("args")?.field("_seed") == nil, "\(source)")
            #expect(throws: CompilationError.self) { try CompilationError.check(validated) }
        }

        // Invalid `_seed:` on a seeded program still falls back cleanly to the program seed without S001.
        let invalidSeeded = try validateOnly("search synth\nseed 1234\nnoise(_seed: -1).write(o0)\nrender(o0)\n")
        let invalidSeededDiags = try #require(invalidSeeded.field("diagnostics")?.elements)
        #expect(invalidSeededDiags.compactMap { $0.field("code")?.string } == ["S012"])
        let invalidSeededSteps = collectSteps(invalidSeeded.field("plans")?.elements ?? [])
        #expect(invalidSeededSteps.first?.field("args")?.field("seed")?.number == 84)
        #expect(invalidSeededSteps.first?.field("args")?.field("_seed") == nil)

        // Direct Random AST node in `_seed:` also reports S013.
        let randomAst = ParserValue.object([
            ("type", .string("Program")),
            ("plans", .array([
                .object([
                    ("chain", .array([
                        .object([
                            ("type", .string("Call")),
                            ("name", .string("noise")),
                            ("args", .array([])),
                            ("kwargs", .object([
                                ("_seed", .object([("type", .string("Random")), ("fn", .string("randInt")), ("args", .array([]))]))
                            ])),
                            ("loc", .object([("line", .number(2)), ("col", .number(1))]))
                        ]),
                        .object([
                            ("type", .string("Write")),
                            ("surface", .object([("type", .string("OutputRef")), ("name", .string("o0"))]))
                        ])
                    ])),
                    ("write", .object([("type", .string("OutputRef")), ("name", .string("o0"))])),
                    ("write3d", .null)
                ])
            ])),
            ("render", .object([("type", .string("OutputRef")), ("name", .string("o0"))])),
            ("namespace", .object([("searchOrder", .array([.string("synth")]))]))
        ])
        let randomAstValidated = try NoisemakerValidator.validate(randomAst, registry: registry)
        let randomAstDiags = try #require(randomAstValidated.field("diagnostics")?.elements)
        #expect(randomAstDiags.compactMap { $0.field("code")?.string } == ["S013"])
        #expect(randomAstDiags[0].field("message")?.string == "A random call cannot set _seed: it must be a literal: 'noise'")
    }
}
