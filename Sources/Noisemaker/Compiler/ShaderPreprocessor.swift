import CryptoKit
import Foundation

public enum ShaderPreprocessError: Error, Equatable, CustomStringConvertible, LocalizedError, Sendable {
    case invalidInclude(String)
    case missingInclude(String)
    case cyclicInclude(String)
    case duplicateInclude(String)
    case forbiddenDirective(String)

    public var description: String {
        switch self {
        case .invalidInclude(let detail): return "Invalid shader #include: \(detail)"
        case .missingInclude(let detail): return "Missing shader #include: \(detail)"
        case .cyclicInclude(let detail): return "Cyclic shader #include: \(detail)"
        case .duplicateInclude(let detail): return "Duplicate shader #include: \(detail)"
        case .forbiddenDirective(let detail): return "Forbidden directive in included shader: \(detail)"
        }
    }

    public var errorDescription: String? { description }
}

/// Fail-closed WGSL `#include "shared/..."` preprocessor carrying the built-in
/// shared integer hash module.
public enum ShaderPreprocessor {
    public static let sharedHashWGSL = """
    // Bit-exact 32-bit unsigned integer hash, random, and lattice helpers (WGSL).
    // Shared module shared/hash.wgsl. Contains no enable or requires directive.

    fn nm_hash_u32(u: u32) -> u32 {
        let state: u32 = u * 747796405u + 2891336453u;
        let word: u32 = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
        return (word >> 22u) ^ word;
    }

    fn nm_hash_uvec2(v: vec2<u32>) -> u32 {
        return nm_hash_u32(v.x ^ nm_hash_u32(v.y));
    }

    fn nm_hash_uvec3(v: vec3<u32>) -> u32 {
        return nm_hash_u32(v.x ^ nm_hash_u32(v.y ^ nm_hash_u32(v.z)));
    }

    fn nm_hash_uvec4(v: vec4<u32>) -> u32 {
        return nm_hash_u32(v.x ^ nm_hash_u32(v.y ^ nm_hash_u32(v.z ^ nm_hash_u32(v.w))));
    }

    fn nm_pcg3d(v_in: vec3<u32>) -> vec3<u32> {
        var v: vec3<u32> = v_in * 1664525u + 1013904223u;
        v.x = v.x + v.y * v.z;
        v.y = v.y + v.z * v.x;
        v.z = v.z + v.x * v.y;
        v = v ^ (v >> vec3<u32>(16u));
        v.x = v.x + v.y * v.z;
        v.y = v.y + v.z * v.x;
        v.z = v.z + v.x * v.y;
        return v;
    }

    fn nm_hash_to_unorm(h: u32) -> f32 {
        return f32(h >> 8u) * (1.0 / 16777216.0);
    }

    fn nm_seed_u32(seed: i32) -> u32 {
        return bitcast<u32>(seed);
    }

    fn nm_rand_u32(seed: u32, index: u32) -> u32 {
        return nm_hash_uvec2(vec2<u32>(seed, index));
    }

    fn nm_rand_f32(seed: u32, index: u32) -> f32 {
        return nm_hash_to_unorm(nm_rand_u32(seed, index));
    }

    fn nm_lattice_i32(x: f32) -> i32 {
        return i32(floor(x));
    }

    fn nm_lattice_ivec2(p: vec2<f32>) -> vec2<i32> {
        return vec2<i32>(floor(p));
    }

    fn nm_lattice_ivec3(p: vec3<f32>) -> vec3<i32> {
        return vec3<i32>(floor(p));
    }

    fn nm_cell_hash2(cell: vec2<i32>, seed: u32) -> u32 {
        return nm_hash_uvec3(vec3<u32>(bitcast<u32>(cell.x), bitcast<u32>(cell.y), seed));
    }

    fn nm_cell_hash3(cell: vec3<i32>, seed: u32) -> u32 {
        return nm_hash_uvec4(vec4<u32>(bitcast<u32>(cell.x), bitcast<u32>(cell.y), bitcast<u32>(cell.z), seed));
    }
    """

    public static let builtInWGSLIncludes: [String: String] = loadBuiltInWGSLIncludes()

    private static let maxIncludeDepth = 8

    private static func loadBuiltInWGSLIncludes() -> [String: String] {
        var result: [String: String] = [
            "shared/hash.wgsl": sharedHashWGSL
        ]
        if let sharedDir = Bundle.module.url(forResource: "shared", withExtension: nil),
           let items = try? FileManager.default.contentsOfDirectory(
               at: sharedDir, includingPropertiesForKeys: nil
           ) {
            for url in items where url.pathExtension == "wgsl" {
                if let text = try? String(contentsOf: url, encoding: .utf8) {
                    result["shared/\(url.lastPathComponent)"] = text
                }
            }
        }
        return result
    }

    private static let includeLineRegex = try! NSRegularExpression(
        pattern: #"^[ \t]*#include[ \t]+"(shared/[^"]+)"[ \t]*$"#
    )
    private static let anyIncludeStartRegex = try! NSRegularExpression(
        pattern: #"^[ \t]*#include(?:\b|[^A-Za-z0-9_]|$)"#
    )
    private static let wgslLeadingDirectiveRegex = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:enable|requires)\b"#
    )
    private static let deviceNameRegex = try! NSRegularExpression(
        pattern: #"^(con|prn|aux|nul|conin\$|conout\$|com[0-9]|lpt[0-9]) *(\.|$)"#,
        options: .caseInsensitive
    )

    public static func preprocessWGSL(
        _ source: String,
        includes: [String: String] = builtInWGSLIncludes,
        stagePath: String = "<wgsl>"
    ) throws -> String {
        guard source.contains("#include") else { return source }
        var included = Set<String>()
        var deps: [String: String] = [:]
        return try expand(
            currentPath: stagePath,
            source: source,
            includes: includes,
            stack: [stagePath],
            included: &included,
            deps: &deps,
            isIncluded: false
        )
    }

    /// Computes the canonical `nm-include-v1` SHA-256 digest over `stagePath`,
    /// raw `source`, and all transitively included `shared/*` sources sorted by
    /// raw UTF-8 byte order.
    public static func digestWGSLIncludes(
        stagePath: String,
        source: String,
        includes: [String: String] = builtInWGSLIncludes
    ) throws -> String {
        var included = Set<String>()
        var deps: [String: String] = [:]
        if source.contains("#include") {
            _ = try expand(
                currentPath: stagePath,
                source: source,
                includes: includes,
                stack: [stagePath],
                included: &included,
                deps: &deps,
                isIncluded: false
            )
        }
        var hasher = SHA256()
        hasher.update(data: Data("nm-include-v1\0".utf8))
        func feedFrame(_ text: String) {
            let bytes = Data(text.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
            hasher.update(data: bytes)
        }
        feedFrame(stagePath)
        feedFrame(source)
        let sortedPaths = deps.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        for path in sortedPaths {
            feedFrame(path)
            feedFrame(deps[path] ?? "")
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private struct PhysicalLine {
        let number: Int
        let body: String
        let eol: String
        let active: String
    }

    private static func scanPhysicalLines(_ source: String) -> [PhysicalLine] {
        var lines: [PhysicalLine] = []
        let units = Array(source.utf16)
        var offset = 0
        var lineNumber = 0
        var blockDepth = 0

        while offset < units.count {
            lineNumber += 1
            let start = offset
            while offset < units.count && units[offset] != 10 && units[offset] != 13 {
                offset += 1
            }
            let bodyEnd = offset
            var eolEnd = offset
            if offset < units.count {
                if units[offset] == 13 && offset + 1 < units.count && units[offset + 1] == 10 {
                    eolEnd = offset + 2
                } else {
                    eolEnd = offset + 1
                }
            }
            offset = eolEnd
            let body = String(decoding: units[start..<bodyEnd], as: UTF16.self)
            let eol = String(decoding: units[bodyEnd..<eolEnd], as: UTF16.self)

            var activeUnits: [UInt16] = []
            activeUnits.reserveCapacity(bodyEnd - start)
            var inString = false
            var i = start
            while i < bodyEnd {
                let c = units[i]
                let next = i + 1 < bodyEnd ? units[i + 1] : 0
                if blockDepth > 0 {
                    if c == 47 && next == 42 {
                        blockDepth += 1; i += 2
                    } else if c == 42 && next == 47 {
                        blockDepth -= 1; i += 2
                    } else {
                        i += 1
                    }
                    continue
                }
                if !inString && c == 47 && next == 42 {
                    blockDepth = 1; i += 2
                    continue
                }
                if !inString && c == 47 && next == 47 {
                    break
                }
                if c == 34 { inString.toggle() }
                activeUnits.append(c)
                i += 1
            }
            let active = String(decoding: activeUnits, as: UTF16.self)
            lines.append(PhysicalLine(number: lineNumber, body: body, eol: eol, active: active))
        }
        return lines
    }

    private static func normalizeSharedPath(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        for scalar in raw.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7f {
            return nil
        }
        let unified = raw.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "\\", with: "/")
        if unified.hasPrefix("/") { return nil }
        if unified.count >= 2 {
            let idx = unified.index(after: unified.startIndex)
            if unified[idx] == ":" { return nil }
        }
        var segments: [String] = []
        for part in unified.split(separator: "/", omittingEmptySubsequences: false) {
            let segment = String(part)
            if segment == "." { continue }
            if segment.isEmpty || segment == ".." { return nil }
            if segment.hasSuffix(".") || segment.hasSuffix(" ") { return nil }
            if segment.rangeOfCharacter(from: CharacterSet(charactersIn: "<>:\"|?*")) != nil { return nil }
            let ns = segment as NSString
            if deviceNameRegex.firstMatch(in: segment, range: NSRange(location: 0, length: ns.length)) != nil {
                return nil
            }
            segments.append(segment)
        }
        guard !segments.isEmpty else { return nil }
        let joined = segments.joined(separator: "/")
        guard joined == raw, joined.hasPrefix("shared/") else { return nil }
        return joined
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> NSTextCheckingResult? {
        let ns = text as NSString
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length))
    }

    private static func expand(
        currentPath: String,
        source: String,
        includes: [String: String],
        stack: [String],
        included: inout Set<String>,
        deps: inout [String: String],
        isIncluded: Bool
    ) throws -> String {
        let lines = scanPhysicalLines(source)
        var output = ""
        for line in lines {
            let trimmed = line.active.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                output += line.body + line.eol
                continue
            }
            if isIncluded && matches(wgslLeadingDirectiveRegex, line.active) != nil {
                throw ShaderPreprocessError.forbiddenDirective(
                    "\(currentPath):\(line.number): included WGSL files may not contain enable/requires"
                )
            }
            if matches(anyIncludeStartRegex, line.active) == nil {
                output += line.body + line.eol
                continue
            }
            guard let match = matches(includeLineRegex, line.body) else {
                throw ShaderPreprocessError.invalidInclude(
                    "\(currentPath):\(line.number): expected whole-line #include \"shared/<name>.wgsl\""
                )
            }
            let target = (line.body as NSString).substring(with: match.range(at: 1))
            guard let normalized = normalizeSharedPath(target),
                  normalized.hasSuffix(".wgsl"),
                  normalized.count > "shared/.wgsl".count else {
                throw ShaderPreprocessError.invalidInclude(
                    "\(currentPath):\(line.number): invalid WGSL include path \(target)"
                )
            }
            if stack.contains(normalized) {
                throw ShaderPreprocessError.cyclicInclude(
                    "\(currentPath):\(line.number): \((stack + [normalized]).joined(separator: " -> "))"
                )
            }
            if included.contains(normalized) {
                throw ShaderPreprocessError.duplicateInclude(
                    "\(currentPath):\(line.number): duplicate include \(normalized)"
                )
            }
            if stack.count > maxIncludeDepth {
                throw ShaderPreprocessError.invalidInclude(
                    "\(currentPath):\(line.number): include depth exceeds \(maxIncludeDepth)"
                )
            }
            guard let content = includes[normalized] else {
                throw ShaderPreprocessError.missingInclude(
                    "\(currentPath):\(line.number): unknown include \(normalized)"
                )
            }
            included.insert(normalized)
            deps[normalized] = content
            let expanded = try expand(
                currentPath: normalized,
                source: content,
                includes: includes,
                stack: stack + [normalized],
                included: &included,
                deps: &deps,
                isIncluded: true
            )
            output += expanded
            if !expanded.isEmpty && !expanded.hasSuffix("\n") {
                output += line.eol.isEmpty ? "\n" : line.eol
            }
        }
        return output
    }
}
