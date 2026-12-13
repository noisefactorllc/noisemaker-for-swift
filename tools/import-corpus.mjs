#!/usr/bin/env node
// Import the shared port fixtures with exact source and sidecar provenance.
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, join, relative, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { tmpdir } from 'node:os'
import { CASES, captureProtocols, encode, exportAuthority, fetchVerifiedArchive, sourceIdentity } from './export-reference.mjs'

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const OUT = join(ROOT, 'parity/corpus.json')
const RUST_COMMIT = '52be689b86f52a50adc32854cd97d2a0434bd78b'
const QT_COMMIT = 'a572b7c4902918d4f68def112146f312cc689ff9'
const FAMILIES = ['programs', 'coverage', 'timed', 'curated', 'portable', 'qtPrograms', 'upstream', 'micro']
const RUST_URL = 'https://github.com/noisefactorllc/noisemaker-for-rust-gpu.git'
const QT_URL = 'https://github.com/noisefactorllc/noisemaker-for-qt.git'
const MICRO_ASSETS = {
  marker: ['marker.portable.json', 'marker.marker.wgsl'],
  mrtProbe: ['mrt.portable.json', 'mrt.split.wgsl', 'mrt.combine.wgsl'],
  samplerProbe: ['sampler.portable.json', 'sampler.pattern.wgsl', 'sampler.sample.wgsl'],
  sampled3dProbe: ['sampled3d.portable.json', 'sampled3d.show.wgsl'],
  sampled3dLinearProbe: ['sampled3d-linear.portable.json', 'sampled3d-linear.show.wgsl'],
  storage3dProbe: ['storage3d.portable.json', 'storage3d.fill.wgsl', 'storage3d.show.wgsl']
}
const hash = bytes => createHash('sha256').update(bytes).digest('hex')
const readJson = path => JSON.parse(readFileSync(path, 'utf8'))

function gitSource(root, commit, paths) {
  if (execFileSync('git', ['-C', root, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).trim() !== commit) {
    throw new Error(`sibling fixture commit mismatch: ${root}`)
  }
  const dirty = execFileSync('git', ['-C', root, 'status', '--porcelain', '--untracked-files=all', '--', ...paths], { encoding: 'utf8' }).trim()
  if (dirty) throw new Error(`sibling fixture source has local changes: ${root}`)
  const tracked = new Set(execFileSync('git', ['-C', root, 'ls-files', '-z', '--', ...paths]).toString('utf8').split('\0').filter(Boolean))
  for (const path of paths) {
    for (const name of readdirSync(join(root, path))) {
      const sourcePath = `${path}/${name}`
      if (!tracked.has(sourcePath)) throw new Error(`untracked sibling fixture: ${sourcePath}`)
    }
  }
}

function siblingArchive(commit, url, paths) {
  const temporary = mkdtempSync(join(tmpdir(), 'nm-swift-corpus-'))
  const bare = join(temporary, 'objects.git')
  const root = join(temporary, 'source')
  try {
    execFileSync('git', ['init', '--bare', bare], { stdio: 'ignore' })
    execFileSync('git', ['--git-dir', bare, 'fetch', '--depth=1', url, commit], { stdio: 'pipe', maxBuffer: 1 << 20 })
    const fetched = execFileSync('git', ['--git-dir', bare, 'rev-parse', 'FETCH_HEAD'], { encoding: 'utf8' }).trim()
    if (fetched !== commit) throw new Error(`sibling fixture fetch returned ${fetched}, expected ${commit}`)
    const tree = execFileSync('git', ['--git-dir', bare, 'ls-tree', '-r', '-z', commit, '--', ...paths], { maxBuffer: 1 << 24 })
    if (tree.toString('utf8').split('\0').some(line => line.startsWith('120000 '))) throw new Error('sibling fixture archive contains a symlink')
    const archive = execFileSync('git', ['--git-dir', bare, 'archive', '--format=tar', commit, ...paths], { maxBuffer: 1 << 27 })
    mkdirSync(root)
    execFileSync('tar', ['-xf', '-', '-C', root], { input: archive, maxBuffer: 1 << 20 })
    return { root, cleanup: () => rmSync(temporary, { recursive: true, force: true }) }
  } catch (error) {
    rmSync(temporary, { recursive: true, force: true })
    throw error
  }
}

function asset(root, path) {
  const bytes = readFileSync(join(root, path))
  return { path, sha256: hash(bytes), text: bytes.toString('utf8') }
}

function parityFiles(directory) {
  return readdirSync(directory, { withFileTypes: true }).flatMap(item => {
    const path = join(directory, item.name)
    return item.isDirectory() ? parityFiles(path) : item.name === 'parity-case.json' ? [path] : []
  }).sort()
}

function definitionFiles(directory) {
  return readdirSync(directory, { withFileTypes: true }).flatMap(item => {
    const path = join(directory, item.name)
    return item.isDirectory() ? definitionFiles(path) : item.name === 'definition.json' ? [path] : []
  }).sort()
}

const fileToken = text => String(text).replace(/[^A-Za-z0-9]+/g, '_').replace(/^_+|_+$/g, '') || 'x'
const choiceToken = (name, value) => {
  if (/^[A-Za-z_][A-Za-z0-9_]*$/.test(name)) return name
  const safe = name.replace(/\s+(.)/g, (_, next) => next.toUpperCase()).replace(/\s+/g, '').replace(/[^A-Za-z0-9_]/g, '')
  return /^[A-Za-z_][A-Za-z0-9_]*$/.test(safe) ? safe : String(value)
}

function withCallArg(source, func, parameter, token) {
  const match = new RegExp(`(^|[^A-Za-z0-9_])${func}\\s*\\(`, 'g').exec(source)
  if (!match) throw new Error(`coverage base has no ${func} call`)
  const open = match.index + match[0].length - 1
  let depth = 0
  let close = -1
  for (let index = open; index < source.length; index++) {
    if (source[index] === '(') depth++
    if (source[index] === ')' && --depth === 0) { close = index; break }
  }
  if (close < 0) throw new Error(`coverage base has unterminated ${func} call`)
  const before = source.slice(open + 1, close).trim()
  if (new RegExp(`(?:^|,)\\s*${parameter}\\s*:`).test(before)) {
    return source.replace(new RegExp(`(${parameter}\\s*:\\s*)[^,)]+`), `$1${token}`)
  }
  return source.slice(0, close) + (before ? `, ${parameter}: ${token}` : `${parameter}: ${token}`) + source.slice(close)
}

function protocol(family, upstreamCase = {}) {
  if (family === 'timed') return {
    size: [256, 256], resetState: true, frameTime: '((frame + 1) / 600) % 1',
    sampleFrames: [1, 2, 4, 10, 30], runSeconds: 5, sampleEverySeconds: 1,
    sample: 'WebGPU presented surface', orientation: 'top-down RGBA8 PNG'
  }
  if (upstreamCase.timeline) {
    const { frames, loopSeconds = 10 } = upstreamCase.timeline
    assert.ok(frames.length > 0 && frames.every((frame, index) => frame === index))
    assert.ok(loopSeconds > 0 && loopSeconds <= 600)
    // The recorder steps from frame zero, then presents the final time again.
    const timeline = { frames, loopSeconds }
    if (upstreamCase.midiMessages) {
      assert.ok(upstreamCase.midiMessages.every(message => message.afterFrame === 0))
      timeline.midiMessages = upstreamCase.midiMessages
    }
    return { size: upstreamCase.resolution, frames: frames.length + 1, timeline,
      resetState: true, sample: 'WebGPU presented surface', orientation: 'top-down RGBA8 PNG' }
  }
  return { size: upstreamCase.resolution || [256, 256], normalizedTime: 0.25,
    deltaTime: 0, frames: 8, resetState: true, sample: 'WebGPU presented surface',
    orientation: 'top-down RGBA8 PNG' }
}

function entry(id, source, origin, family, assets = [], extra = {}) {
  const bytes = Buffer.from(source)
  return { id, family, source, sourceSha256: hash(bytes), origin,
    assets, capture: protocol(family, extra.upstreamCase), ...extra }
}

function verifyCorpus(corpus) {
  if (corpus.schemaVersion !== 1) throw new Error('unsupported parity corpus version')
  const expected = Object.values(corpus.expected).reduce((a, b) => a + b, 0)
  if (corpus.cases.length !== expected) throw new Error(`corpus denominator changed: ${corpus.cases.length} != ${expected}`)
  if (FAMILIES.some(family => !Number.isSafeInteger(corpus.expected[family]) || corpus.expected[family] < 1) ||
      Object.keys(corpus.expected).length !== FAMILIES.length) throw new Error('invalid corpus family counts')
  const counts = Object.fromEntries(FAMILIES.map(key => [key, 0]))
  const ids = new Set()
  for (const item of corpus.cases) {
    if (!(item.family in counts) || ids.has(item.id)) throw new Error(`invalid or duplicate case ${item.id}`)
    ids.add(item.id)
    counts[item.family]++
    if (hash(item.source) !== item.sourceSha256) throw new Error(`corpus source differs: ${item.id}`)
    for (const sidecar of item.assets) if (hash(sidecar.text) !== sidecar.sha256) throw new Error(`corpus asset differs: ${item.id}/${sidecar.path}`)
  }
  if (JSON.stringify(counts) !== JSON.stringify(corpus.expected)) throw new Error(`corpus family denominator changed: ${JSON.stringify(counts)}`)
  if (corpus.sourceManifestSha256 !== readJson(join(ROOT, 'parity/reference.json')).sourceManifestSha256) {
    throw new Error('corpus upstream source manifest lock differs')
  }
  const excluded = corpus.witnesses.filter(w => w.kind === 'excluded-experimental')
  assert.equal(excluded.filter(w => w.migration).length, 199)
  assert.equal(excluded.filter(w => !w.migration).length, 6)
  for (const witness of excluded) {
    assert.ok(!corpus.cases.some(c => c.id === witness.id && c.source === witness.original), witness.id)
    const derivative = corpus.cases.find(c => c.derivedFrom === witness.id &&
      c.originalSha256 === witness.originalSha256 && c.view === 'default')
    assert.ok(derivative && derivative.id !== witness.id, witness.id)
    assert.equal(derivative.source, (witness.migration?.source ?? witness.original).replace(witness.reason + '\n', ''))
  }
  for (const id of ['programs/funcHiddenParam', 'programs/funcNumeric', 'programs/funcStateValues',
    'timed/timed_funcHiddenParam']) assert.ok(ids.has(id), id)
  assert.equal(corpus.cases.filter(item => /^shaders 1$/m.test(item.migration?.source ?? '')).length, 57)
  assert.equal(corpus.witnesses.filter(w => w.kind === 'migration-refusal').length, 7)
  return counts
}

// Retain the source identity and the upstream migration report independently
// of the program used for stable, default-view comparisons.
function routeInput(item, migrationAPI, api, witnesses, previous = false) {
  const { migrate, MIGRATED_CAMERA, MESH_MIGRATED_CAMERA } = migrationAPI
  const original = item.source
  const imported = previous || item.origin.repository === 'noisemaker-for-rust-gpu' || item.origin.repository === 'noisemaker-for-qt'
  const migration = imported ? migrate(original) : null
  const provenance = { id: item.id, original, originalSha256: hash(original), origin: item.origin, migration }
  let source = migration?.source ?? original
  const failed = migration?.report.filter(entry => entry.kind === 'failed') ?? []
  if (failed.length) {
    assert.match(item.id, /^coverage\/classicNoisedeck_cellNoise__texInfluence_(add|divide|max|min|mod|multiply|subtract)$/)
    assert.deepEqual(failed, [{
      kind: 'failed', effect: 'classicNoisedeck/cellNoise', line: 2, input: 'texInfluence',
      value: item.id.split('_').at(-1), conversion: 'classicNoisedeck/cellNoise texInfluence -> synth/cell',
      note: "classicNoisedeck/cellNoise input 'texInfluence' has no synth/cell equivalent; the original program is preserved."
    }])
    assert.equal(migration.changed, false)
    assert.equal(source, original)
    assert.deepEqual(migration.revision, { from: 0, to: 0 })
    assert.match(original, /^search classicNoisedeck\n/)
    witnesses.push({ ...provenance, kind: 'migration-refusal' })
    item = { ...item, derivedFrom: item.id, id: item.id + '__legacy' }
    source = original.replace('\n', '\nshaders 1\n')
  }
  if (item.id === 'programs/solid') {
    assert.equal(provenance.originalSha256, 'c0c53ed6fdd9783489c9fd4817f2c526d74d6d06fa4496d6e3224624da544fef')
    assert.deepEqual(migration.revision, { from: 0, to: 9 })
    witnesses.push({ ...provenance, kind: 'matched-refusal' })
    return null
  }
  const camera = source.match(/^camera\(.*\)$/gm)
  if (camera) {
    assert.equal(camera.length, 1, item.id)
    const vector = values => '[' + values.join(', ') + ']'
    const statement = c => 'camera(pos: ' + vector(c.pos) + ', target: ' + vector(c.target) +
      ', up: ' + vector(c.up) + ', fov: ' + (c.fov ?? 60) + ', height: ' + c.height + ')'
    if (['programs/heightGrid_pointsRender_perspective', 'timed/timed_heightGrid_pointsRender_perspective'].includes(item.id)) {
      assert.equal(camera[0], statement({ ...MIGRATED_CAMERA, fov: 70 }))
    } else if (item.id === 'programs/meshRenderCustom' || item.id === 'programs/meshRenderParams') {
      const height = item.id === 'programs/meshRenderCustom' ? 1.25 : 1.538462
      assert.equal(camera[0], statement({ ...MESH_MIGRATED_CAMERA, height }))
    } else if (item.id === 'upstream/render/pointsRender') {
      assert.equal(camera[0], statement({ ...MIGRATED_CAMERA, fov: 75 }))
    } else {
      assert.ok([MIGRATED_CAMERA, MESH_MIGRATED_CAMERA].some(c => statement(c) === camera[0]), item.id)
    }
    const graph = api.compileGraph(source)
    witnesses.push({ ...provenance, kind: 'excluded-experimental', reason: camera[0],
      graphId: graph.id, camera: graph.camera,
      graphSha256: hash(JSON.stringify(encode({ ...graph, compiledAt: { $type: 'volatile-timestamp' } }))) })
    source = source.replace(/^camera\(.*\)\n/m, '')
    assert.doesNotMatch(source, /^camera\(/m)
  }
  if (source === original) return item
  return { ...item, original, originalSha256: provenance.originalSha256,
    migration, source, sourceSha256: hash(source),
    ...(camera ? { view: 'default', derivedFrom: item.id } : {}) }
}

async function makeCorpus() {
  const rustLocal = process.env.NM_RUST_CORPUS_ROOT || null
  const qtLocal = process.env.NM_QT_CORPUS_ROOT || null
  const upstreamLocal = process.env.NM_REFERENCE_ROOT || null
  const rustArchive = rustLocal ? null : siblingArchive(RUST_COMMIT, RUST_URL,
    ['parity/programs', 'parity/coverage', 'parity/timed', 'parity/curated', 'parity/portable'])
  const qtArchive = qtLocal ? null : siblingArchive(QT_COMMIT, QT_URL, ['parity/programs'])
  const lock = readJson(join(ROOT, 'parity/reference.json'))
  const upstreamArchive = upstreamLocal ? null : fetchVerifiedArchive(lock)
  const rust = resolve(rustArchive?.root || rustLocal)
  const qt = resolve(qtArchive?.root || qtLocal)
  const upstream = resolve(upstreamArchive?.root || upstreamLocal)
  const output = mkdtempSync(join(tmpdir(), 'nm-swift-migration-'))
  try {
  sourceIdentity(upstream, lock, !!upstreamArchive)
  await exportAuthority(upstream, output, lock, !!upstreamArchive)
  const api = await import(pathToFileURL(join(upstream, 'shaders/src/index.js')).href)
  const migrationAPI = await import(pathToFileURL(join(upstream, 'shaders/src/lang/migration.js')).href)
  const families = ['programs', 'coverage', 'timed', 'curated', 'portable']
  if (!rustArchive) gitSource(rust, RUST_COMMIT, families.map(name => `parity/${name}`))
  if (!qtArchive) gitSource(qt, QT_COMMIT, ['parity/programs'])
  const cases = []
  const timedManifest = readJson(join(rust, 'parity/timed/manifest.json'))
  for (const family of families) {
    const directory = join(rust, 'parity', family)
    for (const name of readdirSync(directory).filter(name => name.endsWith('.dsl')).sort()) {
      const stem = name.slice(0, -4)
      const path = `parity/${family}/${name}`
      // Portable effects register from WGSL here; GLSL sidecars serve the WebGL2 ports.
      const assets = readdirSync(directory).filter(other => other.startsWith(`${stem}.`) && other !== name &&
        !(family === 'portable' && other.endsWith('.glsl'))).sort()
        .map(other => asset(rust, `parity/${family}/${other}`))
      if (family === 'portable') {
        const def = assets.find(a => a.path.endsWith('.portable.json'))
        if (!def) throw new Error(`portable fixture lacks definition: ${path}`)
        const definition = JSON.parse(def.text)
        for (const program of Object.keys(definition.shaders || {})) {
          const shader = `parity/portable/${stem}.${program}.wgsl`
          if (existsSync(join(rust, shader))) assets.push(asset(rust, shader))
          else if (!definition.shaders[program].wgsl) throw new Error(`portable fixture lacks WGSL: ${shader}`)
        }
      }
      cases.push(entry(`${family}/${stem}`, readFileSync(join(rust, path), 'utf8'),
        { repository: 'noisemaker-for-rust-gpu', commit: RUST_COMMIT, path }, family, assets,
        family === 'timed' ? { timed: timedManifest.cases[stem] || null } : {}))
    }
  }
  const rustNames = new Set(cases.filter(c => c.family === 'programs').map(c => `${c.id.slice('programs/'.length)}.dsl`))
  for (const name of readdirSync(join(qt, 'parity/programs')).filter(name => name.endsWith('.dsl') && !rustNames.has(name)).sort()) {
    const path = `parity/programs/${name}`
    const stem = name.slice(0, -4)
    cases.push(entry(`qtPrograms/${stem}`, readFileSync(join(qt, path), 'utf8'),
      { repository: 'noisemaker-for-qt', commit: QT_COMMIT, path }, 'qtPrograms'))
  }
  const witnesses = []
  const routed = []
  for (const item of cases) {
    const current = routeInput(item, migrationAPI, api, witnesses)
    if (!current) continue
    if (current.family === 'coverage') {
      for (const entry of migrationAPI.MIGRATION_ENTRIES.filter(e => e.kind === 'renameEffect')) {
        const oldBase = 'coverage/' + entry.from.replace('.', '_')
        if (current.id === oldBase || current.id.startsWith(oldBase + '__')) {
          current.importedId = current.id
          current.id = 'coverage/' + entry.to.replace('.', '_') + current.id.slice(oldBase.length)
        }
      }
    }
    routed.push(current)
  }
  cases.splice(0, cases.length, ...routed)
  const covered = new Set(cases.filter(item => item.family === 'coverage').map(item => item.id))
  for (const definitionPath of definitionFiles(join(upstream, 'shaders/effects'))) {
    const path = relative(upstream, definitionPath).replaceAll('\\', '/')
    const [, , namespace, name] = path.split('/')
    const definition = readJson(definitionPath)
    const func = definition.func || name
    const baseId = `coverage/${namespace}_${func}`
    const base = cases.find(item => item.id === baseId)
    if (!base) throw new Error(`locked effect lacks default coverage: ${namespace}/${name}`)
    for (const [parameter, spec] of Object.entries(definition.globals || {})) {
      const variants = []
      if (spec.choices && typeof spec.choices === 'object') {
        for (const [choiceName, value] of Object.entries(spec.choices)) {
          if (choiceName.endsWith(':') || value === spec.default ||
              (typeof value === 'number' && Number(spec.default) === value && spec.type !== 'member')) continue
          variants.push([choiceName, choiceToken(choiceName, value)])
        }
      } else if (spec.type === 'boolean') {
        const flipped = !(spec.default === true)
        variants.push([String(flipped), String(flipped)])
      }
      for (const [label, token] of variants) {
        const id = `${baseId}__${fileToken(parameter)}_${fileToken(label)}`
        if (covered.has(id)) continue
        const source = withCallArg(base.source, func, parameter, token)
        cases.push(entry(id, source, { repository: lock.repository, commit: lock.commit,
          path, sha256: hash(readFileSync(definitionPath)), generator: 'locked choice/boolean coverage' }, 'coverage',
        base.assets, { claimedEffects: [`${namespace}/${name}`] }))
        covered.add(id)
      }
    }
  }
  for (const sourcePath of parityFiles(join(upstream, 'shaders/effects'))) {
    const original = readFileSync(sourcePath)
    const definition = JSON.parse(original)
    const path = relative(upstream, sourcePath).replaceAll('\\', '/')
    const [, , namespace, name] = path.split('/')
    cases.push(routeInput(entry(`upstream/${namespace}/${name}`, definition.dsl,
      { repository: lock.repository, commit: lock.commit, path, sha256: hash(original) },
      'upstream', [], { upstreamCase: definition, claimedEffects: definition.effects || [] }), migrationAPI, api, witnesses))
  }
  for (const [name, source] of Object.entries(CASES)) {
    const assets = (MICRO_ASSETS[name] || []).map(file => asset(ROOT, `parity/${file}`))
    const capture = structuredClone(captureProtocols().cases[name])
    if (name === 'sampled3dProbe' || name === 'sampled3dLinearProbe') {
      const path = 'parity/inputs/sampled3d-v1.rgba8'
      const bytes = readFileSync(join(ROOT, path))
      if (bytes.length !== 8 * 8 * 8 * 4) throw new Error('sampled 3D input byte count differs')
      for (let z = 0; z < 8; z++) for (let y = 0; y < 8; y++) for (let x = 0; x < 8; x++) {
        const offset = ((z * 8 + y) * 8 + x) * 4
        if (bytes[offset] !== x * 31 || bytes[offset + 1] !== y * 31 ||
            bytes[offset + 2] !== z * 31 || bytes[offset + 3] !== 255) {
          throw new Error('sampled 3D input differs from source-proven patterned volume')
        }
      }
      capture.volumeInput = { id: 'node_0_volume', assetPath: path,
        assetSha256: hash(bytes), width: 8, height: 8, depth: 8,
        format: 'rgba8unorm', orientation: 'x-fastest-y-next-z-outermost',
        bytesPerRow: 32, bytesPerImage: 256, frame: 0,
        updatePolicy: 'static-before-frame-1' }
    }
    cases.push(entry(`micro/${name}`, source,
      { repository: 'noisemaker-for-swift', path: `tools/export-reference.mjs:CASES.${name}` }, 'micro', assets,
      { capture }))
  }
  const audioAsset = asset(ROOT, 'parity/inputs/audio-v1.json')
  for (const id of ['coverage/synth_scope', 'coverage/synth_spectrum']) {
    const item = cases.find(entry => entry.id === id)
    if (!item) throw new Error(`locked audio effect lacks default coverage: ${id}`)
    item.assets.push(audioAsset)
    item.capture.audioInput = { assetPath: audioAsset.path, assetSha256: audioAsset.sha256,
      frame: 0, updatePolicy: 'static-before-frame-1' }
    const name = id === 'coverage/synth_scope' ? 'audioScopeArray' : 'audioSpectrumArray'
    const capture = structuredClone(item.capture)
    capture.audioInput.representation = 'plain-array'
    cases.push(entry(`micro/${name}`, item.source,
      { ...item.origin, generator: 'locked AudioState samples copied into the supported Pipeline.setAudioState plain-array host interface' },
      'micro', item.assets, { capture }))
  }
  // The upstream synth parity cases also read audioWaveform/audioSpectrum.
  // Give them the same source-derived host samples as the coverage fixtures.
  for (const [id, expectedEffect] of [
    ['upstream/synth/scope', 'synth/scope'],
    ['upstream/synth/spectrum', 'synth/spectrum']
  ]) {
    const item = cases.find(entry => entry.id === id)
    if (!item || !item.claimedEffects.includes(expectedEffect)) {
      throw new Error(`locked upstream audio effect lacks coverage: ${id}`)
    }
    item.assets.push(audioAsset)
    item.capture.audioInput = { assetPath: audioAsset.path, assetSha256: audioAsset.sha256,
      frame: 0, updatePolicy: 'static-before-frame-1' }
  }
  const roll = cases.find(item => item.id === 'coverage/synth_roll')
  if (!roll || !roll.assets.some(sidecar => sidecar.path.endsWith('.midi.json'))) {
    throw new Error('locked MIDI roll coverage lacks source and message sidecar')
  }
  cases.push(entry('timed/rollQualification', withCallArg(roll.source, 'roll', 'speed', '5'),
    { ...roll.origin, generator: 'locked MIDI roll source with speed 5 and timed capture' },
    'timed', roll.assets, { capture: { ...protocol('timed'), runSeconds: 1, sampleFrames: [600] } }))
  // Keep the previous authority's affected inputs, including replaced upstream
  // files. Current programs and default-view derivatives have separate IDs.
  const transition = join(ROOT, 'parity/inputs/edition-transition.json')
  assert.equal(hash(readFileSync(transition)), '2cf6f56fdc4b0564024da92c275a6a980d6721ac8de8cc6fddab6b5912134a3e')
  for (const prior of readJson(transition)) {
    assert.equal(hash(prior.source), prior.sourceSha256)
    // Some current files retain the old DSL verbatim. Compiling those bytes
    // directly as current source and migrating the old edition are distinct.
    const current = cases.find(c => c.id === prior.id && c.sourceSha256 === prior.sourceSha256)
    if (current) current.id += '__current'
    const item = routeInput(prior, migrationAPI, api, witnesses, true)
    assert.ok(item.derivedFrom || /^shaders 1$/m.test(item.source), prior.id)
    item.id += '__previous'
    if (item.capture.dslSha256) item.capture.dslSha256 = item.sourceSha256
    cases.push(item)
    if (prior.id.startsWith('micro/heightGrid')) {
      const source = prior.source.replace('\n', '\nshaders 1\n')
      cases.push(entry(prior.id + '__legacy', source, prior.origin, prior.family, prior.assets, {
        derivedFrom: prior.id, capture: { ...prior.capture, dslSha256: hash(source) }
      }))
    }
  }
  for (const item of cases) {
    if (item.view === 'default') item.id += '__defaultView'
  }
  const counts = Object.fromEntries(FAMILIES.map(family => [family, cases.filter(item => item.family === family).length]))
  const corpus = { schemaVersion: 1, sourceManifestSha256: lock.sourceManifestSha256,
    imports: { rustCommit: RUST_COMMIT, qtCommit: QT_COMMIT, upstreamCommit: lock.commit },
    witnesses, expected: counts, cases: cases.sort((a, b) => a.id < b.id ? -1 : a.id > b.id ? 1 : 0) }
  verifyCorpus(corpus)
  return corpus
  } finally {
    rmSync(output, { recursive: true, force: true })
    rustArchive?.cleanup()
    qtArchive?.cleanup()
    upstreamArchive?.cleanup()
  }
}

async function main() {
  const mode = process.argv[2] || '--check'
  if (!['--check', '--write'].includes(mode) || process.argv.length > 3) throw new Error('usage: node tools/import-corpus.mjs [--check|--write]')
  const corpus = await makeCorpus()
  const counts = verifyCorpus(corpus)
  if (mode === '--write') {
    writeFileSync(OUT, JSON.stringify(corpus, null, 2) + '\n')
    const refusals = join(ROOT, 'parity/source-refusals.json')
    const record = readJson(refusals)
    assert.deepEqual(record.cases, [], 'render refusals need fresh evidence before moving the pin')
    record.authorityCommit = corpus.imports.upstreamCommit
    record.sourceManifestSha256 = corpus.sourceManifestSha256
    record.corpusSha256 = hash(readFileSync(OUT))
    writeFileSync(refusals, JSON.stringify(record, null, 2) + '\n')
  }
  else if (!existsSync(OUT) || !readFileSync(OUT).equals(Buffer.from(JSON.stringify(corpus, null, 2) + '\n'))) {
    throw new Error('bundled corpus differs from pinned source repositories')
  }
  process.stdout.write(JSON.stringify({ mode, expected: corpus.cases.length, counts,
    sha256: hash(readFileSync(OUT)) }) + '\n')
}

main().catch(error => { process.stderr.write(`${error?.stack || String(error)}\n`); process.exitCode = 1 })
