import CryptoKit
import Foundation
import Testing
@testable import Noisemaker

@Suite(.serialized) struct ValidatorTests {
    @Test func stableElementIdsStayOutOfUniforms() throws {
        let compiler = try NoisemakerCompiler()
        let stages = try compiler.compileStages(source: "search synth, filter\nnoise(_id: \"noise_1\", seed: 1).blur(_id: \"blur_2\").write(o0, _id: \"output\")")
        let chain = try #require(stages.validated.field("plans")?.elements?.first?.field("chain")?.elements)
        #expect(chain.map { $0.field("args")?.field("_id")?.string } == ["noise_1", "blur_2", "output"])
        for pass in stages.expanded.field("passes")?.arrayValue ?? [] {
            #expect(pass.field("uniforms")?.field("_id") == nil)
        }
        for value in ["\"9bad\"", "\"ébad\"", "5", "label"] {
            let invalid = try compiler.compileStages(source: "search synth\nlet label = \"valid\"; noise(_id: \(value)).write(o0)")
            #expect(invalid.validated.field("plans")?.elements?.first?.field("chain")?.elements?.first?.field("args")?.field("_id") == nil)
        }
    }

    @Test func storedColorAndCallSiteKeywordsBindByIndex() throws {
        var registry = try EffectRegistry.bundled()
        let definition = #"{"name":"RGB Probe","namespace":"user","func":"rgbProbe","starter":true,"globals":{"r":{"type":"float","default":0},"g":{"type":"float","default":0},"b":{"type":"float","default":0}},"passes":[{"name":"main","program":"main","inputs":{},"outputs":{"fragColor":"outputTex"}}],"shaders":{"main":{}}}"#
        try registry.registerPortable(definitionJSON: Data(definition.utf8), shaderSources: ["main": "@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"])
        let compiler = NoisemakerCompiler(registry: registry)
        let source = "search user\nlet colored = rgbProbe(#804020); colored(r: 0.25).write(o0)"
        let stages = try compiler.compileStages(source: source)
        let chain = try #require(stages.validated.field("plans")?.elements?.first?.field("chain")?.elements)
        let args = try #require(chain.first?.field("args"))
        #expect(args.field("r")?.number == 0.25)
        #expect(args.field("g")?.number == Double(64) / 255)
        #expect(args.field("b")?.number == Double(32) / 255)
    }

    @Test func storedKeywordPreventsCallSiteColorSplat() throws {
        var registry = try EffectRegistry.bundled()
        let definition = #"{"name":"RGBA Probe","namespace":"user","func":"rgbaProbe","starter":false,"globals":{"r":{"type":"float","default":1},"g":{"type":"float","default":1},"b":{"type":"float","default":1},"a":{"type":"float","default":0.9},"x":{"type":"float","default":0}},"passes":[{"name":"main","program":"main","inputs":{},"outputs":{"fragColor":"outputTex"}}],"shaders":{"main":{}}}"#
        try registry.registerPortable(definitionJSON: Data(definition.utf8), shaderSources: ["main": "@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"])
        let compiler = NoisemakerCompiler(registry: registry)
        let source = "search synth, user\nlet colored = rgbaProbe(x: 0.3); noise().colored(#804020).write(o0)"
        let stages = try compiler.compileStages(source: source)
        let chain = try #require(stages.validated.field("plans")?.elements?.first?.field("chain")?.elements)
        let args = try #require(chain.first { $0.field("op")?.string == "user.rgbaProbe" }?.field("args"))
        for name in ["r", "g", "b"] { #expect(args.field(name)?.number == 1) }
        #expect(args.field("a")?.number == 0.9)
        #expect(args.field("x")?.number == 0.3)
        let diagnostics = try #require(stages.validated.field("diagnostics")?.elements)
        #expect(diagnostics == [.object([
            ("code", .string("S002")),
            ("message", .string("Argument out of range for 'r' in rgbaProbe()")),
            ("severity", .string("warning")), ("nodeId", .undefined),
            ("location", .object([("line", .number(2)), ("column", .number(50))])),
            ("identifier", .string("0.5019607843137255,0.25098039215686274,0.12549019607843137,1"))
        ])])
    }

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

        let nestedValidAudio = try validate("search synth\nnoise(seed: audio(audioBand.low, min: midi(2))).write(o0)\nrender(o0)\n")
        let nestedValidAudioArg = try seedArg(nestedValidAudio)
        #expect(diags(nestedValidAudio).isEmpty)
        #expect(nestedValidAudioArg.field("type")?.string == "Audio")
        #expect(nestedValidAudioArg.field("_invalid")?.bool == false)
        #expect(nestedValidAudioArg.field("min")?.field("type")?.string == "Midi")
        #expect(nestedValidAudioArg.field("min")?.field("channel")?.number == 2)
        #expect(nestedValidAudioArg.field("min")?.field("mode")?.number == 4)
        #expect(nestedValidAudioArg.field("min")?.field("_invalid") == nil)

        // audio() channel keeps the strict positive-integer contract: automation there is
        // refused with S002 and the descriptor stays _invalid, matching pinned upstream.
        let channelAutomation = try validate("search synth\nnoise(seed: audio(audioBand.low, channel: midi(2))).write(o0)\nrender(o0)\n")
        let channelAutomationArg = try seedArg(channelAutomation)
        #expect(channelAutomationArg.field("type")?.string == "Audio")
        #expect(channelAutomationArg.field("band")?.number == 0)
        #expect(channelAutomationArg.field("channel")?.number == nil)
        #expect(channelAutomationArg.field("_invalid")?.bool == true)
        #expect(diags(channelAutomation).map { "\($0.code):\($0.severity):\($0.message)" } == [
            "S002:warning:audio() channel must be a positive integer from 1 to 32 (got Midi): '[Midi]'"
        ])

        // audio() band keeps the strict 0-4 integer contract: an out-of-range literal is
        // refused with S002 and the descriptor stays _invalid, matching pinned upstream.
        let bandLiteral = try validate("search synth\nnoise(seed: audio(7)).write(o0)\nrender(o0)\n")
        let bandLiteralArg = try seedArg(bandLiteral)
        #expect(bandLiteralArg.field("type")?.string == "Audio")
        #expect(bandLiteralArg.field("band")?.number == nil)
        #expect(bandLiteralArg.field("_invalid")?.bool == true)
        #expect(diags(bandLiteral).map { "\($0.code):\($0.severity):\($0.message)" } == [
            "S002:warning:audio() band must resolve to an integer from 0 to 4 (got 7)"
        ])

        // A let-bound midi() or audio() value compiles the same descriptor at top level
        // and keeps the variable reference, matching pinned upstream.
        let letMidiTop = try validate("search synth\nlet m = midi(1)\nnoise(seed: m).write(o0)\nrender(o0)\n")
        let letMidiTopArg = try seedArg(letMidiTop)
        #expect(diags(letMidiTop).isEmpty)
        #expect(letMidiTopArg.field("type")?.string == "Midi")
        #expect(letMidiTopArg.field("channel")?.number == 1)
        #expect(letMidiTopArg.field("_varRef")?.string == "m")

        let letAudioTop = try validate("search synth\nlet a = audio(audioBand.low)\nnoise(seed: a).write(o0)\nrender(o0)\n")
        let letAudioTopArg = try seedArg(letAudioTop)
        #expect(diags(letAudioTop).isEmpty)
        #expect(letAudioTopArg.field("type")?.string == "Audio")
        #expect(letAudioTopArg.field("band")?.number == 0)
        #expect(letAudioTopArg.field("_invalid")?.bool == false)
        #expect(letAudioTopArg.field("_varRef")?.string == "a")

        let letBound = try validate("search synth\nlet ch = 3\nlet m = midi(ch)\nnoise(seed: osc(speed: m)).write(o0)\nrender(o0)\n")
        let letBoundArg = try seedArg(letBound)
        #expect(diags(letBound).isEmpty)
        #expect(letBoundArg.field("speed")?.field("channel")?.number == 3)
        #expect(letBoundArg.field("speed")?.field("_varRef")?.string == "m")

        // Automation inside midi() numeric fields keeps upstream's strict number contract:
        // nested nodes are refused with S002, the descriptor stays _invalid, and the
        // field keeps its fallback value instead of the nested descriptor.
        let ccOsc = try validate("search synth\nnoise(seed: midi(zone: midiZone.lower, members: 4, mode: midiMode.cc, cc: osc(speed: 1))).write(o0)\nrender(o0)\n")
        let ccOscArg = try seedArg(ccOsc)
        #expect(ccOscArg.field("type")?.string == "Midi")
        #expect(ccOscArg.field("mode")?.number == 5)
        #expect(ccOscArg.field("cc")?.number == 1)
        #expect(ccOscArg.field("zone")?.number == 0)
        #expect(ccOscArg.field("members")?.number == 4)
        #expect(ccOscArg.field("_invalid")?.bool == true)
        #expect(diags(ccOsc).map { "\($0.code):\($0.severity):\($0.message)" } == [
            "S002:warning:midi() cc must be a number: '[Oscillator]'"
        ])

        let nrpnAudio = try validate("search synth\nnoise(seed: midi(1, mode: midiMode.nrpn, nrpn: audio(audioBand.low))).write(o0)\nrender(o0)\n")
        let nrpnAudioArg = try seedArg(nrpnAudio)
        #expect(nrpnAudioArg.field("channel")?.number == 1)
        #expect(nrpnAudioArg.field("mode")?.number == 7)
        #expect(nrpnAudioArg.field("nrpn")?.number == nil)
        #expect(nrpnAudioArg.field("_invalid")?.bool == true)
        #expect(diags(nrpnAudio).map { "\($0.code):\($0.severity):\($0.message)" } == [
            "S002:warning:midi() nrpn must be a number: '[Audio]'"
        ])

        let ccAudio = try validate("search synth\nnoise(seed: midi(1, mode: midiMode.cc, cc: audio(9))).write(o0)\nrender(o0)\n")
        let ccAudioArg = try seedArg(ccAudio)
        #expect(ccAudioArg.field("channel")?.number == 1)
        #expect(ccAudioArg.field("mode")?.number == 5)
        #expect(ccAudioArg.field("cc")?.number == 1)
        #expect(ccAudioArg.field("_invalid")?.bool == true)
        #expect(diags(ccAudio).map { "\($0.code):\($0.severity):\($0.message)" } == [
            "S002:warning:midi() cc must be a number: '[Audio]'"
        ])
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

    @Test func automationCyclesMatchPinnedReference() throws {
        let registry = try EffectRegistry.bundled()
        let compiler = try NoisemakerCompiler()
        // Pinned reference: a `let` whose initializer reads itself reports an
        // S001 error at the declaration, and the compiler refuses the program.
        // The nested case detects the cycle through the later declaration.
        let cases: [(name: String, source: String, cycle: String)] = [
            ("self", "search synth\nlet a = midi(channel: 1, min: a)\nnoise(seed: a).write(o0)\nrender(o0)\n", "a -> a"),
            ("nested", "search synth\nlet a = midi(channel: 1, min: b)\nlet b = midi(channel: 2, max: a)\nnoise(seed: a).write(o0)\nrender(o0)\n", "b -> a -> b"),
        ]
        for item in cases {
            let expected = [
                CompilerDiagnostic(code: "S001", severity: "error",
                                   message: "Automation cycle detected: \(item.cycle)", location: nil)
            ]
            do {
                let parsed = try NoisemakerParser.parse(item.source)
                let validated = try NoisemakerValidator.validate(parsed, registry: registry)
                let reported = (validated.field("diagnostics")?.elements ?? []).map { entry in
                    CompilerDiagnostic(code: entry.field("code")?.string ?? "",
                                       severity: entry.field("severity")?.string ?? "",
                                       message: entry.field("message")?.string ?? "",
                                       location: entry.field("location").flatMap { location -> Noisemaker.SourceLocation? in
                                           guard let line = location.field("line")?.number,
                                                 let column = location.field("column")?.number else { return nil }
                                           return Noisemaker.SourceLocation(line: Int(line), column: Int(column))
                                       })
                }
                #expect(reported == expected, "\(item.name)")
            } catch {
                Issue.record("\(item.name): expected a validated result, got \(error)")
            }
            do {
                _ = try compiler.compile(source: item.source)
                Issue.record("\(item.name): the cyclic program compiled")
            } catch let error as CompilationError {
                #expect(error.diagnostics == expected, "\(item.name)")
            } catch {
                Issue.record("\(item.name): expected CompilationError, got \(error)")
            }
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
        #expect(filterPasses[3].field("inputs")?.field("mixerTex")?.stringValue == "global_vol0")
        #expect(filterPasses[3].field("inputs")?.field("inputGeoTex")?.stringValue == "global_geo0")
        #expect(filterPasses[10].field("inputs")?.field("volumeCache")?.stringValue == "global_vol1")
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
        let registry = try EffectRegistry.bundled()
        let readValidated = try NoisemakerValidator.validate(try NoisemakerParser.parse(readInline),
                                                             registry: registry)
        let readDiagnostics = readValidated.field("diagnostics")?.elements ?? []
        #expect(readDiagnostics.count == 1)
        #expect(readDiagnostics[0].field("code")?.string == "S001")
        #expect(readDiagnostics[0].field("message")?.string ==
                "Chain for argument 'tex' in blendMode() may contain only effect calls")
    }

    @Test func letBoundSpecialNumbersKeepTheirValue() throws {
        let compiler = try NoisemakerCompiler()
        func stages(_ body: String) throws -> NativeCompilationStages {
            try compiler.compileStages(source: "search synth, filter\n\(body)\nrender(o0)\n")
        }
        func diagnostics(_ stages: NativeCompilationStages) -> [ParserValue] {
            (stages.validated.field("diagnostics")?.elements ?? nil) ?? []
        }
        func uniform(_ stages: NativeCompilationStages, _ name: String) throws -> Double {
            let pass = try #require(stages.expanded.field("passes")?.arrayValue?.first)
            guard case .number(let value)? = pass.field("uniforms")?.field(name) else {
                throw CompilerIncomplete(stage: "test", detail: "uniform \\(name) is not a number")
            }
            return value
        }

        let zero = try stages("let s = -0\nnoise(speed: s).write(o0)")
        #expect(diagnostics(zero).isEmpty)
        let speed = try uniform(zero, "speed")
        #expect(speed == 0 && (1 / speed) < 0)

        let infinite = try stages("let s = 1 / 0\nnoise(loopOffset: s).write(o0)")
        #expect(diagnostics(infinite).count == 1)
        #expect(diagnostics(infinite).first?.field("code")?.string == "S002")
        #expect(diagnostics(infinite).first?.field("message")?.string ==
                "Argument out of range for 'loopOffset' in noise() (got Infinity, requires a finite number)")
        #expect(try uniform(infinite, "loopOffset") == .infinity)

        let nonFinite: [(body: String, message: String, column: Double, speed: Double)] = [
            ("let s = -1 / 0\nnoise(speed: s).write(o0)",
             "Argument out of range for 'speed' in noise() (got -Infinity, clamped to -100)", 10, -100),
            ("let s = 0 / 0\nnoise(speed: s).write(o0)",
             "Argument out of range for 'speed' in noise() (got NaN, requires a finite number)", 9, .nan)
        ]
        for item in nonFinite {
            let reported = diagnostics(try stages(item.body))
            #expect(reported.count == 1)
            let diagnostic = try #require(reported.first)
            #expect(diagnostic.field("code")?.string == "S002")
            #expect(diagnostic.field("severity")?.string == "warning")
            #expect(diagnostic.field("message")?.string == item.message)
            #expect(diagnostic.field("location")?.field("line")?.number == 2)
            #expect(diagnostic.field("location")?.field("column")?.number == item.column)
            let speed = try uniform(try stages(item.body), "speed")
            if item.speed.isNaN {
                #expect(speed.isNaN)
            } else {
                #expect(speed == item.speed)
            }
        }
    }

    @Test func nonFiniteArgumentValuesReportAndPreserve() throws {
        var registry = try EffectRegistry.bundled()
        let definition = #"{"name":"Finite Probe","namespace":"user","func":"finiteProbe","starter":true,"globals":{"f":{"type":"float","default":1},"fb":{"type":"float","default":1,"min":0,"max":10},"i":{"type":"int","default":1,"min":0,"max":10},"v2":{"type":"vec2","default":[0,0]},"v3":{"type":"vec3","default":[0,0,0]},"v4":{"type":"vec4","default":[0,0,0,1]},"col":{"type":"color","default":[1,1,1]}},"passes":[{"name":"main","program":"main","inputs":{},"outputs":{"fragColor":"outputTex"}}],"shaders":{"main":{}}}"#
        try registry.registerPortable(definitionJSON: Data(definition.utf8),
            shaderSources: ["main": "@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"])
        let compiler = NoisemakerCompiler(registry: registry)
        let cases: [(call: String, key: String, scalar: Double?, components: [Double])] = [
            ("finiteProbe(f: 1 / 0)", "f", .infinity, []),
            ("finiteProbe(f: -1 / 0)", "f", -.infinity, []),
            ("finiteProbe(f: 0 / 0)", "f", .nan, []),
            ("finiteProbe(fb: 0 / 0)", "fb", .nan, []),
            ("finiteProbe(fb: 1 / 0)", "fb", 10, []),
            ("finiteProbe(i: 1 / 0)", "i", 10, []),
            ("finiteProbe(i: 0 / 0)", "i", .nan, []),
            ("finiteProbe(v2: vec2(1 / 0, 0 / 0))", "v2", nil, [0, 0]),
            ("finiteProbe(v3: vec3(1 / 0, 0 / 0, 1))", "v3", nil, [0, 0, 0]),
            ("finiteProbe(v4: vec4(1 / 0, 0 / 0, 1, 1))", "v4", nil, [0, 0, 0, 1]),
            ("finiteProbe(col: [1 / 0, 0 / 0, 0])", "col", nil, [1, 1, 1]),
            ("finiteProbe(col: vec3(1 / 0, 0 / 0, 0))", "col", nil, [1, 1, 1]),
            ("finiteProbe(col: vec4(1 / 0, 0 / 0, 0, 1))", "col", nil, [1, 1, 1])
        ]
        for item in cases {
            let stages = try compiler.compileStages(
                source: "search user\n\(item.call).write(o0)\nrender(o0)\n")
            let reported = stages.validated.field("diagnostics")?.elements ?? []
            #expect(!reported.isEmpty)
            #expect(reported.allSatisfy { $0.field("code")?.string == "S002" })
            #expect(reported.allSatisfy {
                guard let text = $0.field("message")?.string else { return false }
                return text.contains("requires a finite number") || text.contains("clamped to")
            })
            #expect(reported.allSatisfy {
                $0.field("message")?.string?.contains("clamped to NaN") != true
            })
            let passes = stages.graph.field("passes")?.arrayValue ?? []
            let uniforms = passes.first?.field("uniforms")
            if let scalar = item.scalar {
                if scalar.isNaN {
                    #expect(uniforms?.field(item.key)?.numberValue?.isNaN == true)
                } else {
                    #expect(uniforms?.field(item.key)?.numberValue == scalar)
                }
            } else {
                #expect(uniforms?.field(item.key)?.arrayValue?.compactMap { $0.numberValue } == item.components)
            }
        }

        let stages = try compiler.compileStages(
            source: "search user\nlet z = 1 / 0\nfiniteProbe(f: z).write(o0)\nrender(o0)\n")
        let passes = stages.graph.field("passes")?.arrayValue ?? []
        #expect(passes.first?.field("uniforms")?.field("f")?.numberValue == .infinity)
    }

    @Test func vec2ParametersValidateConstructorArgumentsAndDefaults() throws {
        var registry = try EffectRegistry.bundled()
        let shader = "@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"
        let withArray = #"{"name":"Vec2 Probe","namespace":"user","func":"vec2Probe","starter":true,"globals":{"v":{"type":"vec2","default":[0.25,0.5]}},"passes":[{"name":"main","program":"main","inputs":{},"outputs":{"fragColor":"outputTex"}}],"shaders":{"main":{}}}"#
        let withScalar = #"{"name":"Vec2 Scalar","namespace":"user","func":"vec2Scalar","starter":true,"globals":{"v":{"type":"vec2","default":1}},"passes":[{"name":"main","program":"main","inputs":{},"outputs":{"fragColor":"outputTex"}}],"shaders":{"main":{}}}"#
        try registry.registerPortable(definitionJSON: Data(withArray.utf8), shaderSources: ["main": shader])
        try registry.registerPortable(definitionJSON: Data(withScalar.utf8), shaderSources: ["main": shader])
        let compiler = NoisemakerCompiler(registry: registry)
        func compile(_ call: String) throws -> ([String], [Double]) {
            let stages = try compiler.compileStages(source: "search user\n\(call).write(o0)\nrender(o0)\n")
            let codes = (stages.validated.field("diagnostics")?.elements ?? [])
                .compactMap { $0.field("code")?.string }
            let passes = stages.graph.field("passes")?.arrayValue ?? []
            let components = passes.first?.field("uniforms")?.field("v")?.arrayValue?
                .compactMap { $0.numberValue } ?? []
            return (codes, components)
        }
        let valid = try compile("vec2Probe(v: vec2(1, 2))")
        expectEqual(valid.0, [])
        expectEqual(valid.1, [1, 2])

        expectThrows(try compile("vec2Probe(v: \"abc\")")) { error in
            expectEqual((error as? CompilationError)?.diagnostics.first?.code, "S001")
        }

        let keywordArguments = try compile("vec2Probe(v: vec2(x: 1, y: 2))")
        expectEqual(keywordArguments.0, ["S002"])
        expectEqual(keywordArguments.1, [0.25, 0.5])

        let shortArity = try compile("vec2Probe(v: vec2(1))")
        expectEqual(shortArity.0, ["S002"])
        expectEqual(shortArity.1, [0.25, 0.5])

        expectThrows(try compile("vec2Probe(v: missing)")) { error in
            expectEqual((error as? CompilationError)?.diagnostics.first?.code, "S003")
        }

        let nonFinite = try compile("vec2Probe(v: vec2(1 / 0, 2))")
        expectEqual(nonFinite.0, ["S002"])
        expectEqual(nonFinite.1, [0.25, 0.5])

        let scalarDefault = try compile("vec2Scalar(v: vec2(1 / 0, 2))")
        expectEqual(scalarDefault.0, ["S002"])
        expectEqual(scalarDefault.1, [0, 0])
    }
}
