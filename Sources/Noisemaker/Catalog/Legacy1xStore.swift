import Foundation

public enum Legacy1xError: Error, Equatable, CustomStringConvertible, LocalizedError, Sendable {
    case unsupportedShadersEdition(String)
    case missingLegacyShader(String)

    public var description: String {
        switch self {
        case .unsupportedShadersEdition(let detail):
            return "ERR_UNSUPPORTED_SHADERS_EDITION: \(detail)"
        case .missingLegacyShader(let detail):
            return "ERR_MISSING_LEGACY_SHADER: \(detail)"
        }
    }

    public var errorDescription: String? { description }
}

/// Isolated read-only store of immutable legacy 1.x release editions
/// (`legacy_1x/{editions.json,catalog.json,shaders.json}`).
///
/// Never reads rolling `catalog.json`. Any missing store, unbundled edition,
/// or missing WGSL shader fails closed with `Legacy1xError`.
public final class Legacy1xStore: @unchecked Sendable {
    private struct EffectRef {
        let key: String
        let namespace: String
        let name: String
        let function: String
        let registrationKeys: [String]
        let starter: Bool
        let defHash: String
        let wgsl: [String: String]
    }

    private struct EditionRecord {
        let version: String
        let tag: String
        let revision: String
        let contentDigest: String
        let starterOps: [String]
        let tables: [String: String]
        let effects: [EffectRef]
    }

    private let lineMap: [String: String]
    private let catalogBlobs: [String: String]
    private let shaderBlobs: [String: String]
    private let editions: [String: EditionRecord]
    private let lock = NSLock()
    private var registryCache: [String: EffectRegistry] = [:]

    private static let bundledResult: Result<Legacy1xStore, Error> = {
        #if SWIFT_PACKAGE
        guard let editionsURL = Bundle.module.url(forResource: "editions", withExtension: "json", subdirectory: "legacy_1x") else {
            return .failure(Legacy1xError.unsupportedShadersEdition("bundled legacy_1x store is missing"))
        }
        return Result { try Legacy1xStore(directory: editionsURL.deletingLastPathComponent()) }
        #else
        return .failure(Legacy1xError.unsupportedShadersEdition("bundled legacy_1x store is unavailable"))
        #endif
    }()

    public static func bundled() throws -> Legacy1xStore {
        try bundledResult.get()
    }

    public init(directory: URL) throws {
        func readJSONObject(_ name: String) throws -> [String: Any] {
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw Legacy1xError.unsupportedShadersEdition("missing \(name) in legacy 1.x store")
            }
            let data = try Data(contentsOf: url)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Legacy1xError.unsupportedShadersEdition("invalid JSON object in \(name)")
            }
            return obj
        }

        let editionsDoc = try readJSONObject("editions.json")
        let catalogDoc = try readJSONObject("catalog.json")
        let shadersDoc = try readJSONObject("shaders.json")

        guard let rawLineMap = editionsDoc["lineMap"] as? [String: String],
              let rawEditions = editionsDoc["editions"] as? [String: [String: Any]],
              !rawEditions.isEmpty else {
            throw Legacy1xError.unsupportedShadersEdition("malformed legacy 1.x editions manifest")
        }

        var catMap: [String: String] = [:]
        catMap.reserveCapacity(catalogDoc.count)
        for (k, v) in catalogDoc {
            if let s = v as? String { catMap[k] = s }
        }

        var shMap: [String: String] = [:]
        shMap.reserveCapacity(shadersDoc.count)
        for (k, v) in shadersDoc {
            if let s = v as? String { shMap[k] = s }
        }

        var parsedEditions: [String: EditionRecord] = [:]
        for (version, edObj) in rawEditions {
            guard let tag = edObj["tag"] as? String,
                  let revision = edObj["revision"] as? String,
                  let contentDigest = edObj["contentDigest"] as? String,
                  let starterOps = edObj["starterOps"] as? [String],
                  let tables = edObj["tables"] as? [String: String],
                  let rawEffects = edObj["effects"] as? [[String: Any]] else {
                throw Legacy1xError.unsupportedShadersEdition("malformed edition \(version)")
            }
            var refs: [EffectRef] = []
            refs.reserveCapacity(rawEffects.count)
            for item in rawEffects {
                guard let key = item["key"] as? String,
                      let namespace = item["namespace"] as? String,
                      let name = item["name"] as? String,
                      let function = item["func"] as? String,
                      let registrationKeys = item["registrationKeys"] as? [String],
                      let starter = item["starter"] as? Bool,
                      let defHash = item["defHash"] as? String,
                      let wgsl = item["wgsl"] as? [String: String] else {
                    throw Legacy1xError.unsupportedShadersEdition("malformed effect entry in edition \(version)")
                }
                refs.append(EffectRef(key: key, namespace: namespace, name: name, function: function,
                                      registrationKeys: registrationKeys, starter: starter,
                                      defHash: defHash, wgsl: wgsl))
            }
            parsedEditions[version] = EditionRecord(
                version: version, tag: tag, revision: revision, contentDigest: contentDigest,
                starterOps: starterOps, tables: tables, effects: refs
            )
        }

        self.lineMap = rawLineMap
        self.catalogBlobs = catMap
        self.shaderBlobs = shMap
        self.editions = parsedEditions
    }

    public func hasEdition(_ requested: String) -> Bool {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonical = lineMap[trimmed] ?? trimmed
        return editions[canonical] != nil
    }

    public func resolveEdition(_ requested: String) throws -> String {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonical = lineMap[trimmed] ?? trimmed
        guard editions[canonical] != nil else {
            throw Legacy1xError.unsupportedShadersEdition("shaders \(requested) is not bundled in this build")
        }
        return canonical
    }

    public func editionRevision(for requested: String) throws -> String {
        let canonical = try resolveEdition(requested)
        return editions[canonical]!.revision
    }

    public func editionTag(for requested: String) throws -> String {
        let canonical = try resolveEdition(requested)
        return editions[canonical]!.tag
    }

    public func wgslSource(for requested: String, effectKey: String, program: String) throws -> String {
        let canonical = try resolveEdition(requested)
        let ed = editions[canonical]!
        guard let eff = ed.effects.first(where: { $0.key == effectKey }),
              let hash = eff.wgsl[program],
              let src = shaderBlobs[hash] else {
            throw Legacy1xError.missingLegacyShader("\(effectKey)/\(program).wgsl is not bundled in legacy 1.x edition \(canonical)")
        }
        return src
    }

    public func registry(for requested: String) throws -> EffectRegistry {
        let canonical = try resolveEdition(requested)
        lock.lock()
        if let cached = registryCache[canonical] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let ed = editions[canonical]!
        func decodeJSON(_ raw: String, context: String) throws -> Any {
            try JSONSerialization.jsonObject(with: Data(raw.utf8))
        }
        func requireTable(_ name: String) throws -> Any {
            guard let hash = ed.tables[name], let raw = catalogBlobs[hash] else {
                throw Legacy1xError.unsupportedShadersEdition("missing table \(name) in edition \(canonical)")
            }
            return try decodeJSON(raw, context: name)
        }

        let validatorOps = try ParserValue.decodeTagged(requireTable("validatorOps"))
        let mergedEnums = try ParserValue.decodeTagged(requireTable("mergedEnums"))
        let stdEnumsRaw = try requireTable("stdEnums")
        let stdEnums = try ParserValue.decodeTagged(stdEnumsRaw)
        let stdEnumsGraph = try GraphValue.decode(stdEnumsRaw)
        let paramAliases = try GraphValue.decode(requireTable("paramAliases"))
        let effectAliases = try GraphValue.decode(requireTable("effectAliases"))
        let defaultVertex = try GraphValue.decode(requireTable("defaultVertex"))
        let blitProgram = try GraphValue.decode(requireTable("blitProgram"))
        guard let paletteRaw = try requireTable("paletteTable") as? [Any] else {
            throw Legacy1xError.unsupportedShadersEdition("invalid paletteTable in edition \(canonical)")
        }
        let paletteTable = try paletteRaw.map(GraphValue.decode)

        var catalogEffects: [CatalogEffect] = []
        catalogEffects.reserveCapacity(ed.effects.count)
        for ref in ed.effects {
            guard let defRaw = catalogBlobs[ref.defHash] else {
                throw Legacy1xError.unsupportedShadersEdition("missing definition blob for \(ref.key) in edition \(canonical)")
            }
            let baseDef = try GraphValue.decode(try decodeJSON(defRaw, context: ref.key))
            var defObj = OrderedObject(baseDef)
            var shadersObj = OrderedObject()
            for prog in ref.wgsl.keys.sorted() {
                guard let shHash = ref.wgsl[prog], let src = shaderBlobs[shHash] else {
                    throw Legacy1xError.missingLegacyShader("missing WGSL blob for \(ref.key)/\(prog) in edition \(canonical)")
                }
                var progObj = OrderedObject()
                progObj["wgsl"] = .string(src)
                shadersObj[prog] = progObj.value
            }
            defObj["shaders"] = shadersObj.value
            catalogEffects.append(CatalogEffect(
                key: ref.key,
                namespace: ref.namespace,
                name: ref.name,
                function: ref.function,
                starter: ref.starter,
                registrationKeys: ref.registrationKeys,
                definition: defObj.value
            ))
        }

        let built = try EffectRegistry(
            authorityCommit: ed.revision,
            sourceManifestSha256: ed.contentDigest,
            effects: catalogEffects,
            validatorOps: validatorOps,
            mergedEnums: mergedEnums,
            stdEnums: stdEnums,
            stdEnumsGraph: stdEnumsGraph,
            paramAliases: paramAliases,
            effectAliases: effectAliases,
            defaultVertex: defaultVertex,
            blitProgram: blitProgram,
            paletteTable: paletteTable,
            starterOps: ed.starterOps
        )

        lock.lock()
        registryCache[canonical] = built
        lock.unlock()
        return built
    }
}
