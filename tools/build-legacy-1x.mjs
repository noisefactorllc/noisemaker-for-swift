#!/usr/bin/env node
// build-legacy-1x.mjs — Build or verify immutable content-addressed legacy 1.x
// effect catalogs and WGSL shaders for `shaders 1*` in noisemaker-for-swift.
//
// Extracts pinned 1.x release trees from a noisemaker reference git repository
// and writes deduplicated JSON under Sources/Noisemaker/Resources/legacy_1x/.
//
// Usage:
//   node tools/build-legacy-1x.mjs [--ref-repo <path>] [--check]

import { createHash } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, relative, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { encode } from './export-reference.mjs'

const __dirname = dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = resolve(__dirname, '..')
const OUT_DIR = join(REPO_ROOT, 'Sources', 'Noisemaker', 'Resources', 'legacy_1x')

const EDITIONS = [
  { version: '1.5.48', tag: 'v1.5.48', revision: '8fe30fe6729f520fbb06951d0df7c2b86c2583c2' },
  { version: '1.0.359', tag: 'v1.0.359', revision: 'bd38cd7f91caab0914711022da72b24526640a16' },
  { version: '1.0.353', tag: 'v1.0.353', revision: '7c1ec2270057f89981b336aebad505fad351bc63' },
]

const LINE_MAP = {
  '1': '1.5.48',
  '1.5': '1.5.48',
  '1.5.48': '1.5.48',
  '1.0': '1.0.359',
  '1.0.359': '1.0.359',
  '1.0.353': '1.0.353',
}

function sha256Hex (data) {
  return createHash('sha256').update(data).digest('hex')
}

function filesUnder (dir, suffix) {
  if (!existsSync(dir)) return []
  return readdirSync(dir, { withFileTypes: true }).flatMap(entry => {
    const full = join(dir, entry.name)
    if (entry.isDirectory()) return filesUnder(full, suffix)
    if (entry.isFile() && full.endsWith(suffix)) return [full]
    return []
  }).sort()
}

async function extractEdition (refRepo, revision) {
  const work = mkdtempSync(join(tmpdir(), 'nm-swift-1x-'))
  try {
    const tarBuf = execFileSync(
      'git',
      ['-C', refRepo, 'archive', '--format=tar', revision, '--', 'shaders/effects', 'shaders/src', 'share/palettes.json', 'demo/shaders'],
      { maxBuffer: 256 * 1024 * 1024 }
    )
    execFileSync('tar', ['-xf', '-', '-C', work], { input: tarBuf })
    writeFileSync(join(work, 'package.json'), '{"type":"module"}\n', 'utf8')

    const effectsDir = join(work, 'shaders', 'effects')
    const digestHash = createHash('sha256')
    for (const full of filesUnder(effectsDir, '')) {
      const rel = relative(effectsDir, full).replace(/\\/g, '/')
      const raw = readFileSync(full)
      digestHash.update(`${rel}\0${raw.length}\0${sha256Hex(raw)}\n`)
    }
    const contentDigest = digestHash.digest('hex')

    const idx = await import(pathToFileURL(join(work, 'shaders/src/index.js')).href)
    const {
      compileGraph, registerEffect, registerOp, registerStarterOps, mergeIntoEnums, sanitizeEnumName
    } = idx
    const { stdEnums } = await import(pathToFileURL(join(work, 'shaders/src/lang/std_enums.js')).href)
    await mergeIntoEnums(stdEnums)
    registerStarterOps()

    const { registerParamAliases } = await import(pathToFileURL(join(work, 'shaders/src/lang/paramAliases.js')).href)
    const { registerEffectAlias } = await import(pathToFileURL(join(work, 'shaders/src/lang/effectAliases.js')).href)
    const paths = filesUnder(effectsDir, 'definition.js')

    const allChoices = {}
    const starterNames = []
    const paramAliasPairs = []
    const effectAliasPairs = []
    const effects = []
    const defBlobs = {}
    const shaderBlobs = {}

    const inputsSet = new Set([
      'inputTex', 'inputTex3d', 'inputGeo', 'inputXyz', 'inputVel', 'inputRgba',
      'src', 'o0', 'o1', 'o2', 'o3', 'o4', 'o5', 'o6', 'o7'
    ])

    for (const path of paths) {
      const relParts = relative(effectsDir, path).replace(/\\/g, '/').split('/')
      const ns = relParts[0]
      const name = relParts[1]
      const exported = (await import(pathToFileURL(path).href)).default
      const def = typeof exported === 'function' ? new exported() : exported
      if (!def) throw new Error(`empty definition: ${ns}/${name}`)
      if (!def.namespace) def.namespace = ns
      const func = def.func || name

      const wgslDir = join(effectsDir, ns, name, 'wgsl')
      const wgslPaths = filesUnder(wgslDir, '.wgsl')
      const wgslRefs = {}
      def.shaders ||= {}
      for (const sp of wgslPaths) {
        const prog = sp.slice(sp.lastIndexOf('/') + 1, -'.wgsl'.length)
        const src = readFileSync(sp, 'utf8')
        const h = sha256Hex(src)
        shaderBlobs[h] = src
        wgslRefs[prog] = h
        ;(def.shaders[prog] ||= {}).wgsl = src
      }

      registerEffect(func, def)
      registerEffect(`${ns}.${func}`, def)
      registerEffect(`${ns}/${name}`, def)
      registerEffect(`${ns}.${name}`, def)

      const args = Object.entries(def.globals || {}).map(([key, spec]) => {
        let enumPath = spec.enum || spec.enumPath
        if (spec.choices && !enumPath) {
          enumPath = `${ns}.${func}.${key}`
          const bucket = ((allChoices[ns] ||= {})[func] ||= {})[key] ||= {}
          for (const [choice, value] of Object.entries(spec.choices)) {
            if (choice.endsWith(':')) continue
            bucket[choice] = { type: 'Number', value }
            const sanitized = sanitizeEnumName(choice)
            if (sanitized && sanitized !== choice) bucket[sanitized] = { type: 'Number', value }
          }
        }
        return {
          name: key,
          type: spec.type === 'vec4' ? 'color' : spec.type,
          default: spec.default,
          enum: enumPath,
          enumPath,
          min: spec.min,
          max: spec.max,
          uniform: spec.uniform,
          choices: spec.choices,
        }
      })
      registerOp(`${ns}.${func}`, { name: func, args })
      if (def.paramAliases) {
        registerParamAliases(`${ns}.${func}`, def.paramAliases)
        paramAliasPairs.push([`${ns}.${func}`, def.paramAliases])
      }
      if (def.hidden && def.deprecatedBy) {
        registerEffectAlias(`${ns}.${func}`, def.deprecatedBy)
        effectAliasPairs.push([`${ns}.${func}`, def.deprecatedBy])
      }
      if (def.enums) {
        await mergeIntoEnums(def.enums)
      }
      const isStarter = !(def.passes || []).some(p => Object.values(p.inputs || {}).some(v => inputsSet.has(v)))
      if (isStarter) starterNames.push(`${ns}.${func}`)

      // Strip inline shader strings from the encoded definition before hashing
      // so definitions deduplicate cleanly across editions while WGSL deduplicates
      // independently in shaders.json.
      const savedShaders = def.shaders
      delete def.shaders
      const encodedDef = JSON.stringify(encode(def))
      def.shaders = savedShaders
      const defHash = sha256Hex(encodedDef)
      defBlobs[defHash] = encodedDef

      effects.push({
        key: `${ns}/${name}`,
        namespace: ns,
        name,
        func,
        registrationKeys: [func, `${ns}.${func}`, `${ns}/${name}`, `${ns}.${name}`],
        starter: isStarter,
        defHash,
        wgsl: wgslRefs,
      })
    }

    if (starterNames.length) registerStarterOps(starterNames)
    if (Object.keys(allChoices).length) await mergeIntoEnums(allChoices)

    const { ops } = await import(pathToFileURL(join(work, 'shaders/src/lang/ops.js')).href)
    const enumModule = await import(pathToFileURL(join(work, 'shaders/src/lang/enums.js')).href)
    const defaultShaders = await import(pathToFileURL(join(work, 'shaders/src/runtime/default-shaders.js')).href)
    const { expandPalette } = await import(pathToFileURL(join(work, 'shaders/src/runtime/palette-expansion.js')).href)

    if (Object.keys(ops).length !== effects.length) {
      throw new Error(`validatorOps count (${Object.keys(ops).length}) !== effects count (${effects.length}) in ${revision}`)
    }

    const paletteTable = []
    for (let index = 1; index <= 10000; index++) {
      const value = expandPalette(index)
      if (value === null) break
      paletteTable.push({
        amp: value.paletteAmp,
        freq: value.paletteFreq,
        offset: value.paletteOffset,
        phase: value.palettePhase,
        mode: value.paletteMode,
      })
    }

    const blitProgram = compileGraph('search synth\nsolid(color: [0.2, 0.6, 0.9]).write(o0)\nrender(o0)\n').programs.blit
    if (!blitProgram?.wgsl) throw new Error(`missing blit WGSL in ${revision}`)

    const sharedTables = {
      stdEnums: JSON.stringify(encode(stdEnums)),
      mergedEnums: JSON.stringify(encode(enumModule.default)),
      validatorOps: JSON.stringify(encode(ops)),
      paramAliases: JSON.stringify(encode(new Map(paramAliasPairs))),
      effectAliases: JSON.stringify(encode(new Map(effectAliasPairs))),
      paletteTable: JSON.stringify(encode(paletteTable)),
      blitProgram: JSON.stringify(encode(blitProgram)),
      defaultVertex: JSON.stringify({
        wgsl: defaultShaders.DEFAULT_VERTEX_SHADER_WGSL,
        entryPoint: defaultShaders.DEFAULT_VERTEX_ENTRY_POINT,
        sourceSha256: sha256Hex(defaultShaders.DEFAULT_VERTEX_SHADER_WGSL),
      }),
    }

    return {
      contentDigest,
      effects,
      starterOps: starterNames,
      sharedTables,
      defBlobs,
      shaderBlobs,
    }
  } finally {
    rmSync(work, { recursive: true, force: true })
  }
}

function checkExisting () {
  const editionsPath = join(OUT_DIR, 'editions.json')
  const catalogPath = join(OUT_DIR, 'catalog.json')
  const shadersPath = join(OUT_DIR, 'shaders.json')
  for (const p of [editionsPath, catalogPath, shadersPath]) {
    if (!existsSync(p)) {
      console.error(`Missing legacy 1.x artifact: ${p}`)
      process.exit(1)
    }
  }
  const editionsDoc = JSON.parse(readFileSync(editionsPath, 'utf8'))
  const catalog = JSON.parse(readFileSync(catalogPath, 'utf8'))
  const shaders = JSON.parse(readFileSync(shadersPath, 'utf8'))

  const editions = editionsDoc.editions || {}
  const lineMap = editionsDoc.lineMap || {}
  for (const [alias, target] of Object.entries(lineMap)) {
    if (!editions[target]) {
      console.error(`lineMap[${alias}] -> '${target}' missing from editions`)
      process.exit(1)
    }
  }
  for (const expected of EDITIONS) {
    const ed = editions[expected.version]
    if (!ed) {
      console.error(`Missing expected legacy edition ${expected.version}`)
      process.exit(1)
    }
    if (ed.revision !== expected.revision) {
      console.error(`Revision mismatch for ${expected.version}: got ${ed.revision}, want ${expected.revision}`)
      process.exit(1)
    }
    if (!Array.isArray(ed.effects) || ed.effects.length < 200) {
      console.error(`Edition ${expected.version} has too few effects`)
      process.exit(1)
    }
    for (const [tName, tHash] of Object.entries(ed.tables || {})) {
      const raw = catalog[tHash]
      if (typeof raw !== 'string' || sha256Hex(raw) !== tHash) {
        console.error(`Missing or corrupt table blob ${tName}:${tHash} in ${expected.version}`)
        process.exit(1)
      }
    }
    for (const eff of ed.effects) {
      const defRaw = catalog[eff.defHash]
      if (typeof defRaw !== 'string' || sha256Hex(defRaw) !== eff.defHash) {
        console.error(`Missing or corrupt def blob ${eff.key}:${eff.defHash} in ${expected.version}`)
        process.exit(1)
      }
      for (const [prog, shHash] of Object.entries(eff.wgsl || {})) {
        const src = shaders[shHash]
        if (typeof src !== 'string' || sha256Hex(src) !== shHash) {
          console.error(`Missing or corrupt WGSL blob ${eff.key}/${prog}:${shHash} in ${expected.version}`)
          process.exit(1)
        }
      }
    }
  }
  console.log(
    `Verified ${Object.keys(editions).length} immutable legacy 1.x editions `
    + `(${Object.keys(catalog).length} unique catalog blobs, ${Object.keys(shaders).length} unique WGSL shaders)`
  )
}

async function main () {
  const argv = process.argv.slice(2)
  if (argv.includes('--check')) {
    checkExisting()
    return
  }
  const idx = argv.indexOf('--ref-repo')
  const refRepo = idx >= 0 && argv[idx + 1]
    ? resolve(argv[idx + 1])
    : resolve(process.env.NM_LEGACY_1X_REPO || process.env.NM_REFERENCE_ROOT || '')
  if (!refRepo || !existsSync(join(refRepo, '.git'))) {
    console.error('Pass --ref-repo <noisemaker-git-checkout> or set NM_REFERENCE_ROOT / NM_LEGACY_1X_REPO')
    process.exit(2)
  }

  const catalog = {}
  const shaders = {}
  const editions = {}

  for (const spec of EDITIONS) {
    process.stderr.write(`[legacy-1x] extracting ${spec.tag} (${spec.revision.slice(0, 8)})...\n`)
    const extracted = await extractEdition(refRepo, spec.revision)
    Object.assign(catalog, extracted.defBlobs)
    Object.assign(shaders, extracted.shaderBlobs)
    const tableRefs = {}
    for (const [k, raw] of Object.entries(extracted.sharedTables)) {
      const h = sha256Hex(raw)
      catalog[h] = raw
      tableRefs[k] = h
    }
    editions[spec.version] = {
      tag: spec.tag,
      revision: spec.revision,
      contentDigest: extracted.contentDigest,
      starterOps: extracted.starterOps,
      tables: tableRefs,
      effects: extracted.effects,
    }
    const wgslCount = extracted.effects.reduce((acc, e) => acc + Object.keys(e.wgsl || {}).length, 0)
    process.stderr.write(`[legacy-1x] ${spec.version}: ${extracted.effects.length} effects, ${wgslCount} WGSL shaders\n`)
  }

  const sortedObj = (obj) => {
    const out = {}
    for (const k of Object.keys(obj).sort()) out[k] = obj[k]
    return out
  }

  mkdirSync(OUT_DIR, { recursive: true })
  writeFileSync(
    join(OUT_DIR, 'editions.json'),
    JSON.stringify({ format: 'noisemaker-legacy-1x-store', version: 1, lineMap: LINE_MAP, editions }, null, 2) + '\n',
    'utf8'
  )
  writeFileSync(join(OUT_DIR, 'catalog.json'), JSON.stringify(sortedObj(catalog)) + '\n', 'utf8')
  writeFileSync(join(OUT_DIR, 'shaders.json'), JSON.stringify(sortedObj(shaders)) + '\n', 'utf8')
  checkExisting()
}

main().catch(err => {
  console.error(err?.stack || err?.message || err)
  process.exit(1)
})
