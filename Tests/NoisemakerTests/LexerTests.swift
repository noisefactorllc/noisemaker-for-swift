import Foundation
import Testing
@testable import Noisemaker

@Suite(.serialized)
struct LexerTests {
    private struct Authority: Decodable {
        let commit: String
        let sourceManifestSha256: String
        let lexerSha256: String
        let compilerSha256: String
    }

    private struct Failure: Decodable {
        let message: String
        let diagnostic: LexerDiagnostic
    }

    private struct Case: Decodable {
        let name: String
        let source: String
        let hash: String
        let tokens: [LexerToken]?
        let error: Failure?
    }

    private struct Corpus: Decodable {
        let authority: Authority
        let cases: [Case]
    }

    private struct Lock: Decodable {
        let commit: String
        let sourceManifestSha256: String
    }

    private func corpus() throws -> Corpus {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let lock = try JSONDecoder().decode(Lock.self,
            from: Data(contentsOf: root.appendingPathComponent("parity/reference.json")))
        let reference = ProcessInfo.processInfo.environment["NM_REFERENCE_EXPORT"]
            .map(URL.init(fileURLWithPath:)) ?? root.appendingPathComponent(".build/reference")
        let corpus = try JSONDecoder().decode(Corpus.self,
            from: Data(contentsOf: reference.appendingPathComponent("lexer.json")))
        expectEqual(corpus.authority.commit, lock.commit)
        expectEqual(corpus.authority.sourceManifestSha256, lock.sourceManifestSha256)
        expectEqual(corpus.authority.lexerSha256.count, 64)
        expectEqual(corpus.authority.compilerSha256.count, 64)
        return corpus
    }

    @Test func testTokensAndUTF16PositionsMatchLockedUpstreamLexer() throws {
        let corpus = try corpus()
        var compared = 0
        for item in corpus.cases {
            guard let expected = item.tokens else { continue }
            expectNil(item.error, item.name)
            let actual = try NoisemakerLexer.lex(item.source)
            expectEqual(actual, expected, item.name)
            compared += 1
        }
        expectAtLeast(compared, 12)
    }

    @Test func testFailuresMatchLockedUpstreamDiagnostics() throws {
        let corpus = try corpus()
        var compared = 0
        for item in corpus.cases {
            guard let expected = item.error else { continue }
            expectNil(item.tokens, item.name)
            expectThrows(try NoisemakerLexer.lex(item.source), item.name) { error in
                guard let actual = error as? LexerError else {
                    recordFailure("\(item.name): expected LexerError, got \(error)")
                    return
                }
                expectEqual(actual.diagnostic, expected.diagnostic, item.name)
                expectEqual(actual.diagnostic.message, expected.message, item.name)
            }
            compared += 1
        }
        expectAtLeast(compared, 10)
    }

    @Test func identifierNamesInheritedByTheKeywordTableLexAsIdentifiers() throws {
        for name in ["toString", "valueOf", "constructor", "hasOwnProperty", "__proto__"] {
            expectEqual(try NoisemakerLexer.lex(name).first?.type, "IDENT", name)
        }
    }

    @Test func prototypePropertyNameLexesAsAMemberSegment() throws {
        expectEqual(try NoisemakerLexer.lex("oscKind.toString").map(\.type),
            ["IDENT", "DOT", "IDENT", "EOF"])
    }

    @Test func referencePrefixedIdentifiersLexAndCompileAsSingleNames() throws {
        let names = ["o0_mix", "s1_scale", "s2d", "vol1_thresh", "geo0_scale",
                     "xyz0_pos", "vel0_damp", "rgba0_tint", "mesh0_rot", "o8_val"]
        let compiler = try NoisemakerCompiler()
        for name in names {
            let tokens = try NoisemakerLexer.lex("let \(name) = 1")
            expectEqual(tokens.map(\.type), ["LET", "IDENT", "EQUAL", "NUMBER", "EOF"], name)
            expectEqual(tokens.first(where: { $0.type == "IDENT" })?.lexeme, name, name)
            let stages = try compiler.compileStages(
                source: "search synth\nlet \(name) = 1\nrender(o0)")
            expectTrue((stages.validated.field("diagnostics")?.elements ?? []).isEmpty, name)
        }
    }

    @Test func reservedWordsStillLexAsKeywords() throws {
        let source = "let render write write3d true false if elif else break continue return search subchain"
        expectEqual(try NoisemakerLexer.lex(source).map(\.type),
            ["LET", "RENDER", "WRITE", "WRITE3D", "TRUE", "FALSE", "IF", "ELIF",
             "ELSE", "BREAK", "CONTINUE", "RETURN", "SEARCH", "SUBCHAIN", "EOF"])
    }

    @Test func testSigned32Base36SourceHashesMatchLockedUpstream() throws {
        let corpus = try corpus()
        expectAtLeast(corpus.cases.count, 20)
        for item in corpus.cases {
            expectEqual(NoisemakerLexer.hashSource(item.source), item.hash, item.name)
        }
    }
}

