// Build the WebGPU edition provider from the same immutable revision as the
// native store. The 2.x compiler and renderer stay in control of execution.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'
import { fetchVerifiedArchive } from './export-reference.mjs'

const store = JSON.parse(readFileSync(new URL('../Sources/Noisemaker/Resources/legacy_1x/editions.json', import.meta.url)))
const providers = new Map()
export const legacyPin = store.editions[store.lineMap['1']]

function providerFor(version, Effect) {
  const canonical = store.lineMap[version]
  const pin = store.editions[canonical]
  assert.match(pin?.revision ?? '', /^[a-f0-9]{40}$/, 'unbundled legacy edition')
  if (!providers.has(canonical)) {
    const archive = fetchVerifiedArchive({ commit: pin.revision }, process.env.NM_LEGACY_SOURCE_REPO)
    process.once('exit', archive.cleanup)
    const directory = join(archive.root, 'shaders/effects')
    const manifest = JSON.parse(readFileSync(join(directory, 'manifest.json')))
    const effects = {}
    async function loadEffect(id) {
      assert.ok(Object.hasOwn(manifest, id), 'missing legacy effect ' + id)
      if (!effects[id]) {
        const { default: definition } = await import(pathToFileURL(join(directory, id, 'definition.js')).href)
        const effect = JSON.parse(JSON.stringify(typeof definition === 'function' ? new definition() : definition))
        effect.shaders = {}
        for (const name of Object.keys(manifest[id].wgsl ?? {})) {
          effect.shaders[name] = { wgsl: readFileSync(join(directory, id, 'wgsl', name + '.wgsl'), 'utf8') }
        }
        effects[id] = effect
      }
      return new Effect(structuredClone(effects[id]))
    }
    providers.set(canonical, { manifest, effects, loadEffect })
  }
  return providers.get(canonical)
}

export async function inEdition(ref, api, source, run) {
  const { extractShadersPragma, withLegacyEdition } = await import(
    pathToFileURL(join(ref, 'shaders/src/runtime/shaders-pragma.js')).href)
  const version = extractShadersPragma(source)
  if (!version) return run()
  const provider = providerFor(version, api.Effect)
  const renderer = new api.CanvasRenderer({ legacyShadersProvider: { [version]: provider } })
  const edition = await renderer._ensureLegacyEditionForDsl(version, source)
  return withLegacyEdition(edition, run)
}

export async function supplyEdition(page, ref, source) {
  const { extractShadersPragma } = await import(pathToFileURL(join(ref, 'shaders/src/runtime/shaders-pragma.js')).href)
  const version = extractShadersPragma(source)
  if (!version) return
  const api = await import(pathToFileURL(join(ref, 'shaders/src/index.js')).href)
  const provider = providerFor(version, api.Effect)
  const renderer = new api.CanvasRenderer({ legacyShadersProvider: { [version]: provider } })
  const edition = await renderer._ensureLegacyEditionForDsl(version, source)
  const effects = Object.fromEntries([...edition.loadedEffects.keys()].map(id => [id, provider.effects[id]]))
  await page.evaluate(async ({ version, manifest, effects }) => {
    const { Effect } = await import('/shaders/src/runtime/effect.js')
    const renderer = window.__noisemakerCanvasRenderer
    const providers = renderer._legacyShadersProvider ??= new Map()
    if (!providers.has(version)) {
      const definitions = new Map()
      providers.set(version, {
        manifest, definitions,
        loadEffect(id) {
          if (!definitions.has(id)) throw new Error('Missing legacy effect: ' + id)
          return new Effect(structuredClone(definitions.get(id)))
        }
      })
    }
    for (const [id, effect] of Object.entries(effects)) providers.get(version).definitions.set(id, effect)
  }, { version, manifest: provider.manifest, effects })
}
