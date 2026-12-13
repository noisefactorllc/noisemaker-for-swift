import Foundation
import Metal
import Noisemaker

/// A corpus-only proof that the unconverted Metal textures equal those captured by WebGPU.
/// The normal renderer and captures without golden evidence retain strict finite conversion.
final class ColorBurnCapture {
    private struct Policy: Decodable {
        let authorityCommit: String
        let cases: [String: Rule]
    }

    private struct Rule: Decodable {
        let sourceSha256: String
        let inputs: [String]
        let effect: String
        let surface: String
        let positiveInfinityWords: Set<Int>
    }

    private let rule: Rule
    private let directory: URL
    private let caseID: String
    private let reference: [String: Data]
    private var copies: [String: MTLBuffer] = [:]
    private(set) var records: [[String: Any]] = []
    private static let byteCount = 256 * 256 * 8

    init?(caseID: String, sourceSHA: String, authority: String, corpusURL: URL,
          goldenPin: String?, golden: [String: Any]?, goldenDirectory: URL?, output: URL) throws {
        guard let golden, let goldenDirectory, let pin = golden["colorBurnAuthority"] as? String else {
            return nil
        }
        let bytes = try Data(contentsOf: corpusURL.deletingLastPathComponent()
            .appendingPathComponent("color-burn.json"))
        // Bind the exception table to the executable, never to a caller-supplied corpus alone.
        guard digest(bytes) == "1d4fbdbc77e6eebf2dca21a50645d4742dd331ebed70c6dc2cef72e62a3c527c" else {
            throw GraphDiagnostic.invalid("unrecognized colorBurn policy")
        }
        let policy = try JSONDecoder().decode(Policy.self, from: bytes)
        guard pin == policy.authorityCommit, pin == authority, pin == goldenPin else {
            throw GraphDiagnostic.invalid("expired colorBurn authority")
        }
        guard let rule = policy.cases[caseID], rule.sourceSha256 == sourceSHA,
              golden["presentedTexture"] as? String == rule.surface,
              let rows = golden["intermediates"] as? [[String: Any]] else {
            throw GraphDiagnostic.invalid("missing colorBurn evidence or mismatched case")
        }
        var reference: [String: Data] = [:]
        for name in rule.inputs + [rule.effect, rule.surface] {
            let matches = rows.filter { $0["id"] as? String == name }
            let relative = "\(caseID).\(name).frame8.raw"
            guard matches.count == 1, let row = matches.first,
                  row["format"] as? String == "rgba16float",
                  row["width"] as? Int == 256, row["height"] as? Int == 256,
                  row["bytesPerRow"] as? Int == 2048,
                  let data = try? Data(contentsOf: goldenDirectory.appendingPathComponent(relative)),
                  data.count == Self.byteCount, digest(data) == row["sha256"] as? String else {
                throw GraphDiagnostic.invalid("missing or invalid colorBurn raw evidence for \(name)")
            }
            reference[name] = data
        }
        self.rule = rule
        self.caseID = caseID
        self.directory = output
        self.reference = reference
    }

    func encode(_ lease: OutputLease, into blit: MTLBlitCommandEncoder) throws {
        guard lease.texture.width == 256, lease.texture.height == 256,
              lease.texture.pixelFormat == .rgba16Float, copies.isEmpty else {
            throw GraphDiagnostic.invalid("unexpected colorBurn capture size, format or frame")
        }
        for name in rule.inputs + [rule.effect] {
            let key = name.hasSuffix("_read") ? String(name.dropLast(5)) : name
            guard let texture = lease.graphTexture(key), texture.pixelFormat == .rgba16Float,
                  texture.width == 256, texture.height == 256,
                  let buffer = texture.device.makeBuffer(length: Self.byteCount, options: .storageModeShared) else {
                throw GraphDiagnostic.missing("colorBurn texture or readback for \(name)")
            }
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: 256, height: 256, depth: 1),
                to: buffer, destinationOffset: 0, destinationBytesPerRow: 2048,
                destinationBytesPerImage: Self.byteCount)
            copies[name] = buffer
        }
    }

    func verify(surface: MTLBuffer) throws -> Set<Int> {
        copies[rule.surface] = surface
        for name in rule.inputs + [rule.effect, rule.surface] {
            guard let buffer = copies[name], buffer.length >= Self.byteCount else {
                throw GraphDiagnostic.missing("colorBurn raw readback for \(name)")
            }
            let data = Data(bytes: buffer.contents(), count: Self.byteCount)
            let words = buffer.contents().assumingMemoryBound(to: UInt16.self)
            let expected: Set<Int> = rule.inputs.contains(name) ? [] : rule.positiveInfinityWords
            var found = Set<Int>()
            for index in 0..<(Self.byteCount / 2) {
                let value = Float16(bitPattern: words[index])
                if value.isFinite { continue }
                guard value == .infinity && expected.contains(index) else {
                    throw GraphDiagnostic.invalid("unexpected nonfinite colorBurn \(name) word \(index): \(value)")
                }
                found.insert(index)
            }
            guard found == expected else {
                throw GraphDiagnostic.invalid("missing colorBurn infinity in \(name)")
            }
            guard data == reference[name] else {
                throw GraphDiagnostic.invalid("colorBurn raw bytes differ for \(name)")
            }
            let relative = "\(caseID).\(name).frame8.raw"
            let file = directory.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            records.append(["id": name, "format": "rgba16float", "width": 256, "height": 256,
                            "bytesPerRow": 2048, "path": relative, "sha256": digest(data)])
        }
        return rule.positiveInfinityWords
    }
}
