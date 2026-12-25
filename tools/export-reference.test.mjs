import test, { after } from 'node:test'
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { appendFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { encode, fullTokenView, countDefineVariants, captureProtocols, fetchVerifiedArchive, sourceIdentity, sourceManifest, loadCatalogDefinition, expandWgslIncludes } from './export-reference.mjs'

const lock = JSON.parse(readFileSync('parity/reference.json', 'utf8'))
let sharedArchive
function referenceRoot() {
  if (process.env.NM_REFERENCE_ROOT) return process.env.NM_REFERENCE_ROOT
  sharedArchive ||= fetchVerifiedArchive(lock)
  return sharedArchive.root
}
after(() => sharedArchive?.cleanup())

test('encoding preserves order, maps, undefined, functions, and special numbers', () => {
  const value = { z: undefined, a: new Map([['two', 2], ['one', 1]]), fn: (x) => x + 1, nan: NaN }
  const encoded = encode(value)
  assert.deepEqual(encoded.entries.map(([key]) => key), ['z', 'a', 'fn', 'nan'])
  assert.deepEqual(encoded.entries[0][1], { $type: 'undefined' })
  assert.deepEqual(encoded.entries[1][1].entries, [['two', 2], ['one', 1]])
  assert.match(encoded.entries[2][1].source, /x \+ 1/)
  assert.deepEqual(encoded.entries[3][1], { $type: 'number', value: 'NaN' })
  assert.deepEqual(encode(-0), { $type: 'number', value: '-0' })
  assert.deepEqual(JSON.parse(JSON.stringify(encode(-0))), { $type: 'number', value: '-0' })
})

test('lexical snapshot retains nonenumerable UTF-16 token positions', async () => {
  const { lex } = await import(pathToFileURL(join(referenceRoot(), 'shaders/src/lang/lexer.js')).href)
  const token = fullTokenView(lex('"😀" a')).find(t => t.entries.some(([key, value]) => key === 'lexeme' && value === 'a'))
  const position = token.entries.find(([key]) => key === 'position')[1]
  assert.deepEqual(position.entries, [['line', 1], ['column', 6], ['start', 5], ['end', 6]])
})

test('define counts keep exact values and pass variants separate', () => {
  const counts = countDefineVariants({ globals: {
    mode: { define: 'MODE', default: 0, choices: { a: 0, b: 1, aliasB: 1 } },
    high: { define: 'HIGH', default: false, type: 'boolean' },
    dynamic: { define: 'DYNAMIC', default: 3, min: 1, max: 9 },
  }, passes: [{ defines: { VIEW: 0 } }, { defines: { VIEW: 1 } }] })
  assert.equal(counts.declaredSampleCombinations, 4)
  assert.equal(counts.passVariants, 2)
  assert.deepEqual(counts.openNumericDefines, ['MODE', 'DYNAMIC'])
})

test('integer define ranges count every declared step', () => {
  const counts = countDefineVariants({ globals: {
    radius: { define: 'RADIUS', type: 'int', default: 2, min: 1, max: 3, step: 1 },
    enabled: { define: 'ENABLED', type: 'boolean', default: false }
  } })
  assert.equal(counts.declaredSampleCombinations, 6)
  assert.deepEqual(counts.dimensions[0].values, [1, 2, 3])
  assert.deepEqual(counts.openNumericDefines, ['RADIUS'])
})

test('capture protocol identifies odd marker and timed frames', () => {
  const protocols = captureProtocols()
  assert.deepEqual(protocols.marker.size, [257, 129])
  assert.deepEqual(protocols.cases.computeFilter.size, [257, 129])
  assert.deepEqual(protocols.timed.sampleFrames, [1, 2, 4, 10, 30])
  assert.equal(protocols.goldenBackend, 'webgpu')
})

test('locked export carries exact default vertex and is reproducible', async () => {
  const out = mkdtempSync(join(tmpdir(), 'nm-swift-export-'))
  const run = () => execFileSync(process.execPath, ['tools/export-reference.mjs', out], { env: process.env })
  const hashes = () => [out, join(out, 'cases')].flatMap(dir => readdirSync(dir).filter(name => name.endsWith('.json')).map(name => {
    const bytes = readFileSync(join(dir, name))
    return [name, createHash('sha256').update(bytes).digest('hex')]
  }))
  try {
    run()
    const vertex = JSON.parse(readFileSync(join(out, 'default-vertex.json'), 'utf8'))
    const catalog = JSON.parse(readFileSync(join(out, 'catalog.json'), 'utf8'))
    const lifeOp = Object.fromEntries(catalog.validatorOps.entries)['points.life']
    const lifeArgs = Object.fromEntries(lifeOp.entries).args.map(arg => Object.fromEntries(arg.entries))
    const matrixSeedArg = lifeArgs.find(arg => arg.name === 'matrixSeed')
    assert.equal(matrixSeedArg?.inheritsSeed, true)
    assert.ok(Array.isArray(catalog.migrationEntries) && catalog.migrationEntries.length > 0)
    assert.deepEqual(catalog.effects.filter(effect =>
      Object.values(effect.lifecycle).some(Boolean) || effect.externalTexture || effect.externalMesh)
      .map(effect => `${effect.namespace}.${effect.func}`).sort(),
    ['filter.text', 'render.meshLoader', 'render.meshRender', 'render.pointsBillboardRender',
      'render.pointsRender', 'render.renderLandscape3d', 'render.renderLit3d', 'synth.media'])
    const { expandPalette } = await import(pathToFileURL(join(referenceRoot(), 'shaders/src/runtime/palette-expansion.js')).href)
    assert.equal(catalog.paletteTable.length, 55)
    for (const [position, encoded] of catalog.paletteTable.entries()) {
      const actual = Object.fromEntries(encoded.entries)
      const source = expandPalette(position + 1)
      assert.deepEqual(actual, { amp: source.paletteAmp, freq: source.paletteFreq,
        offset: source.paletteOffset, phase: source.palettePhase, mode: source.paletteMode })
    }
    assert.equal(expandPalette(56), null)
    const inventory = JSON.parse(readFileSync(join(out, 'inventory.json'), 'utf8'))
    const sources = JSON.parse(readFileSync(join(out, 'source-manifest.json'), 'utf8')).files
    assert.ok(sources.some(file => file.path === 'package.json'))
    assert.ok(sources.some(file => file.path === 'demo/shaders/lib/program-state.js'))
    assert.ok(sources.some(file => file.path === 'demo/shaders/index.html'))
    assert.ok(sources.some(file => file.path === 'vendor/shade-mcp/harness/index.js'))
    assert.ok(sources.some(file => file.path === 'share/palettes.json'))
    assert.ok(sources.some(file => file.path === 'share/meshes/sphere.obj'))
    const noise = inventory.entries.find(entry => entry.namespace === 'synth' && entry.name === 'noise')
    assert.ok(noise.defineVariants.openNumericDefines.includes('NOISE_TYPE'))
    const numericCase = JSON.parse(readFileSync(join(out, 'cases/numericDefineOutsideChoices.json'), 'utf8'))
    assert.ok(Object.values(numericCase.programs).some(program =>
      program.defines.entries.some(([name, value]) => name === 'NOISE_TYPE' && value === 12)))
    const resourceHeavy = JSON.parse(readFileSync(join(out, 'cases/resourceHeavy.json'), 'utf8'))
    assert.equal(resourceHeavy.referencedPrograms.length, 21)
    assert.equal(resourceHeavy.templatePrograms.length, 2)
    assert.deepEqual([...new Set(resourceHeavy.passPrograms)].sort(), [...resourceHeavy.referencedPrograms].sort())
    assert.ok(resourceHeavy.passPrograms.every(id => id in resourceHeavy.programs))
    assert.ok(resourceHeavy.templatePrograms.every(id => id in resourceHeavy.programs && !resourceHeavy.referencedPrograms.includes(id)))
    const marker = JSON.parse(readFileSync(join(out, 'cases/marker.json'), 'utf8'))
    assert.equal(marker.stages.source, readFileSync('parity/marker.dsl', 'utf8'))
    assert.ok(Object.values(marker.programs).some(program => program.originalWGSL === readFileSync('parity/marker.marker.wgsl', 'utf8')))
    assert.ok(marker.passPrograms.every(id => id in marker.programs))
    assert.equal(marker.executionGraphId, '-r74o43')
    const object = encoded => Object.fromEntries(encoded.entries)
    const mrt = JSON.parse(readFileSync(join(out, 'cases/mrtProbe.json'), 'utf8'))
    const mrtPasses = object(mrt.stages.graph).passes.map(object)
    assert.equal(mrtPasses.length, 3)
    assert.equal(mrtPasses[0].drawBuffers, 2)
    assert.deepEqual(object(mrtPasses[0].outputs), {
      first: 'node_0_firstTarget', second: 'node_0_secondTarget' })
    assert.deepEqual(object(mrtPasses[1].inputs), {
      firstTex: 'node_0_firstTarget', secondTex: 'node_0_secondTarget' })
    assert.ok(mrt.passPrograms.every(id => id in mrt.programs))
    assert.ok(Object.values(mrt.programs).some(program => program.originalWGSL.includes('@location(1) second')))
    const sampler = JSON.parse(readFileSync(join(out, 'cases/samplerProbe.json'), 'utf8'))
    const samplerPasses = object(sampler.stages.graph).passes.map(object)
    assert.equal(samplerPasses.length, 3)
    assert.equal(object(samplerPasses[1].inputs).inputTex, 'node_0_patternTex')
    assert.ok(Object.values(sampler.programs).some(program =>
      program.originalWGSL.includes('textureSample(inputTex, inputSampler, uv)')))
    assert.equal(sampler.stages.source, readFileSync('parity/sampler.dsl', 'utf8'))
    const blur = JSON.parse(readFileSync(join(out, 'cases/multipassBlur.json'), 'utf8'))
    assert.deepEqual(object(blur.stages.graph).passes.map(pass => object(pass).name).slice(1, 3), ['blurH', 'blurV'])
    const computeFilter = JSON.parse(readFileSync(join(out, 'cases/computeFilter.json'), 'utf8'))
    assert.equal(typeof computeFilter.executionGraphId, 'string')
    assert.ok(Object.values(computeFilter.programs).some(program =>
      program.entryPoints.some(point => point.stage === 'compute') && program.originalWGSL.includes('output_buffer')))
    const feedback = JSON.parse(readFileSync(join(out, 'cases/repeatFeedback.json'), 'utf8'))
    assert.equal(object(object(feedback.stages.graph).passes[0]).repeat, 'iterations')
    const enumProbe = JSON.parse(readFileSync(join(out, 'cases/builtinEnum.json'), 'utf8'))
    assert.match(enumProbe.stages.source, /oscKind\.sine/)
    const original = await import(pathToFileURL(join(referenceRoot(), 'shaders/src/runtime/default-shaders.js')).href)
    assert.equal(vertex.wgsl, original.DEFAULT_VERTEX_SHADER_WGSL)
    assert.equal(vertex.entryPoint, original.DEFAULT_VERTEX_ENTRY_POINT)
    assert.equal(vertex.sourceSha256, createHash('sha256').update(vertex.wgsl).digest('hex'))
    const first = hashes()
    run()
    assert.deepEqual(hashes(), first)
  } finally { rmSync(out, { recursive: true, force: true }) }
})

test('fallback fetches and verifies the pinned commit without a branch or worktree', () => {
  // A candidate must be a usable repository holding the pinned commit; a
  // sandboxed runner may expose an unreadable or partial .git entry.
  const usable = path => {
    if (!path || !existsSync(join(path, '.git'))) return false
    try {
      execFileSync('git', ['-C', path, 'rev-parse', '--git-dir'], { stdio: 'ignore' })
      execFileSync('git', ['-C', path, 'cat-file', '-e', `${lock.commit}^{commit}`], { stdio: 'ignore' })
      return true
    } catch { return false }
  }
  const localGit = [process.env.NM_REFERENCE_ROOT, resolve('../noisemaker')].find(usable)
  const archive = fetchVerifiedArchive(lock, process.env.NM_REFERENCE_GIT_URL || localGit || lock.repository)
  try {
    assert.equal(archive.commit, lock.commit)
    assert.equal(readFileSync(join(archive.root, 'shaders/src/runtime/default-shaders.js'), 'utf8'),
      readFileSync(join(referenceRoot(), 'shaders/src/runtime/default-shaders.js'), 'utf8'))
  } finally { archive.cleanup() }
})

test('an assembled authority binds the Hub pin, wrappers and shared shader bytes', () => {
  const root = mkdtempSync(join(tmpdir(), 'nm-swift-manifest-'))
  try {
    const inputs = ['hub.json', 'package.json', 'share/palettes.json', 'shaders/effects/manifest.json',
      'shaders/effects/nano/abaloneFault/definition.js', 'shaders/shared/hash.wgsl']
    for (const file of inputs) {
      mkdirSync(join(root, file, '..'), { recursive: true })
      writeFileSync(join(root, file), '{}')
    }
    const pin = { ...lock, licenseSha256: null, sourceManifestSha256: sourceManifest(root, lock).contentSha256 }
    assert.throws(() => sourceIdentity(root, { ...pin, sourceManifestSha256: null }, true), /requires a pinned source manifest hash/)
    assert.equal(sourceIdentity(root, pin, true), pin.commit)
    assert.equal(sourceIdentity(root, pin), pin.commit)
    for (const file of inputs) {
      appendFileSync(join(root, file), ' ')
      assert.throws(() => sourceIdentity(root, pin), /source hash mismatch/)
      writeFileSync(join(root, file), '{}')
    }
  } finally { rmSync(root, { recursive: true, force: true }) }
})

test('authority refuses an untracked shader helper or effect', () => {
  const root = mkdtempSync(join(tmpdir(), 'nm-swift-dirty-'))
  try {
    for (const path of ['LICENSE', 'package.json', 'share/palettes.json', 'share/meshes', 'shaders/src', 'shaders/effects', 'shaders/shared', 'demo/shaders', 'vendor/shade-mcp/harness']) {
      cpSync(join(referenceRoot(), path), join(root, path), { recursive: true, dereference: true })
    }
    execFileSync('git', ['init', '-b', 'main', root], { stdio: 'ignore' })
    const source = existsSync(join(referenceRoot(), '.git')) ? referenceRoot() : lock.repository
    execFileSync('git', ['-C', root, 'fetch', '--depth=1', '--no-tags', source, lock.commit], { stdio: 'pipe' })
    execFileSync('git', ['-C', root, 'update-ref', 'HEAD', lock.commit])
    execFileSync('git', ['-C', root, 'read-tree', 'HEAD'])
    assert.equal(sourceIdentity(root, lock), lock.commit)
    rmSync(join(root, 'shaders/shared'), { recursive: true })
    assert.throws(() => sourceIdentity(root, lock), /local modifications/)
    cpSync(join(referenceRoot(), 'shaders/shared'), join(root, 'shaders/shared'), { recursive: true })
    const helper = join(root, 'shaders/src/runtime/untracked-helper.js')
    writeFileSync(helper, 'export default 1\n')
    assert.throws(() => sourceIdentity(root, lock), /untracked files/)
    rmSync(helper)
    const effect = join(root, 'shaders/effects/untracked.js')
    writeFileSync(effect, 'export default 1\n')
    assert.throws(() => sourceIdentity(root, lock), /untracked files/)
    rmSync(effect)
    appendFileSync(join(root, '.git/info/exclude'), '\nshaders/src/runtime/ignored-probe.js\n')
    writeFileSync(join(root, 'shaders/src/runtime/ignored-probe.js'), 'export default 1\n')
    assert.throws(() => sourceIdentity(root, lock), /untracked|ignored/)
  } finally { rmSync(root, { recursive: true, force: true }) }
})

test('define counts accept object-keyed passes from Portable Effect v2 definitions', () => {
  const counts = countDefineVariants({
    globals: { mode: { define: 'MODE', default: 0, choices: { a: 0, b: 1 } } },
    passes: { first: { defines: { VIEW: 0 } }, second: { defines: { VIEW: 1 } } }
  })
  assert.equal(counts.declaredSampleCombinations, 2)
  assert.equal(counts.passVariants, 2)
})

test('loadCatalogDefinition normalizes Portable Effect v2 JSON, preserves paramAliases, and fails closed', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'nm-swift-def-'))
  try {
    const defPath = join(dir, 'definition.json')
    writeFileSync(defPath, JSON.stringify({
      format: 'noisemaker-portable-effect',
      version: 2,
      name: 'probe',
      namespace: 'synth',
      func: 'probe',
      includes: ['shared/hash.glsl', 'shared/hash.wgsl'],
      paramAliases: { oldAmt: 'amount' },
      capabilities: [{ id: 'noisemaker/program-camera', version: 1 }],
      passes: { main: { program: 'main', inputs: {}, outputs: { fragColor: 'outputTex' } } }
    }))
    let attached = null
    class FakeEffect { constructor(fields) { Object.assign(this, fields) } }
    const fakeIdx = {
      Effect: FakeEffect,
      normalizePortableDefinition(raw) {
        if (Object.prototype.hasOwnProperty.call(raw, 'paramAliases')) {
          return { definition: null, diagnostics: [{ message: "unknown field 'paramAliases'" }] }
        }
        if (raw.bad) return { definition: null, diagnostics: [{ message: 'bad field' }] }
        const { format: _f, version: _v, ...rest } = raw
        return {
          definition: { ...rest, passes: Object.entries(rest.passes).map(([name, p]) => ({ name, ...p })) },
          diagnostics: []
        }
      }
    }
    const composeCatalogCapabilities = normalized => ({
      fields: { ...normalized, composedFlag: true },
      hooks: { _configOnInit: true },
      attach(effect) { attached = effect }
    })
    const { def, rawIncludes } = await loadCatalogDefinition(defPath, 'synth', 'probe', fakeIdx, composeCatalogCapabilities)
    assert.ok(def instanceof FakeEffect)
    assert.equal(attached, def)
    assert.equal(def.composedFlag, true)
    assert.equal(def._configOnInit, true)
    assert.deepEqual(def.paramAliases, { oldAmt: 'amount' })
    assert.deepEqual(rawIncludes, ['shared/hash.glsl', 'shared/hash.wgsl'])
    assert.equal(def.passes.length, 1)
    assert.equal(def.passes[0].name, 'main')

    writeFileSync(defPath, JSON.stringify({ format: 'noisemaker-portable-effect', version: 2, bad: true, passes: {} }))
    await assert.rejects(() => loadCatalogDefinition(defPath, 'synth', 'probe', fakeIdx, composeCatalogCapabilities), /bad field/)
  } finally { rmSync(dir, { recursive: true, force: true }) }
})

test('expandWgslIncludes resolves shared WGSL includes, skips GLSL entries, and fails closed', () => {
  const ref = mkdtempSync(join(tmpdir(), 'nm-swift-inc-'))
  try {
    mkdirSync(join(ref, 'shaders/shared'), { recursive: true })
    writeFileSync(join(ref, 'shaders/shared/hash.wgsl'), 'fn helper() -> f32 { return 1.0; }\n')
    const seen = {}
    const resolvePackageIncludes = ({ stageEntries, declaredIncludes, fileMap }) => {
      seen.declaredIncludes = declaredIncludes
      seen.keys = [...fileMap.keys()]
      const shared = Buffer.from(fileMap.get('shared/hash.wgsl')).toString('utf8')
      const map = new Map(stageEntries.map(e => [e.stagePath, e.source.replace('#include "shared/hash.wgsl"', shared.trim())]))
      return { expandedByStagePath: map, diagnostics: [] }
    }
    const expanded = expandWgslIncludes({
      ref, ns: 'synth', name: 'noise',
      stageEntries: [{ stagePath: 'wgsl/noise.wgsl', language: 'wgsl', program: 'noise', key: 'wgsl', source: '#include "shared/hash.wgsl"\nfn main() {}' }],
      rawIncludes: ['shared/hash.glsl', 'shared/hash.wgsl'],
      manifestIncludes: null,
      resolvePackageIncludes
    })
    assert.deepEqual(seen.declaredIncludes, ['shared/hash.wgsl'])
    assert.deepEqual(seen.keys, ['shared/hash.wgsl'])
    assert.equal(expanded.get('wgsl/noise.wgsl'), 'fn helper() -> f32 { return 1.0; }\nfn main() {}')

    assert.throws(() => expandWgslIncludes({
      ref, ns: 'synth', name: 'noise',
      stageEntries: [],
      rawIncludes: ['shared/missing.wgsl'],
      manifestIncludes: null,
      resolvePackageIncludes
    }), /missing shared WGSL include/)

    assert.throws(() => expandWgslIncludes({
      ref, ns: 'synth', name: 'noise',
      stageEntries: [],
      rawIncludes: ['shared/hash.wgsl'],
      manifestIncludes: null,
      resolvePackageIncludes: () => ({ expandedByStagePath: new Map(), diagnostics: [{ message: 'unused include' }] })
    }), /WGSL include resolution failed.*unused include/)
  } finally { rmSync(ref, { recursive: true, force: true }) }
})
