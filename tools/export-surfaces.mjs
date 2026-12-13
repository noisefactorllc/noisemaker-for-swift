#!/usr/bin/env node
// Run the authority's surface binding methods without a GPU backend.
import { readFileSync, mkdirSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { fetchVerifiedArchive, sourceIdentity } from './export-reference.mjs'
const root = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const lock = JSON.parse(readFileSync(join(root, 'parity/reference.json'), 'utf8'))
const archive = process.env.NM_REFERENCE_ROOT ? null : fetchVerifiedArchive(lock)
try {
  const ref = resolve(process.env.NM_REFERENCE_ROOT || archive.root)
  sourceIdentity(ref, lock)
  const { Pipeline } = await import(pathToFileURL(join(ref, 'shaders/src/runtime/pipeline.js')).href)
  const { SimulationClock } = await import(pathToFileURL(join(ref, 'shaders/src/runtime/simulation-clock.js')).href)
  const clocks = [10, 1.25, 0.05].map(duration => {
    const clock = new SimulationClock(duration)
    const dt = clock.stepSize
    const times = [0, 0, 0.5 * dt, dt, 4 * dt, 4 * dt - 1e-8 * dt, 0.97, 0.99, 0, dt, dt, dt, 2 * dt]
    const frames = times.map((time, index) => {
      const edit = index === times.length - 3
      if (edit) clock.markEdit()
      const { steps, deltaTime } = clock.advance(time)
      const first = clock.stepsSinceStart - steps.length
      // Preserve the exact binary64 round trip through Foundation's JSON reader.
      return { time: String(time), edit, deltaTime: String(deltaTime), steps: steps.map((s, i) => ({
        time: String(clock.stepTime(s)), delta: String(dt), frame: first + i
      })) }
    })
    return { duration, frames }
  })
  const cases = []
  for (const surface of ['state', 'o0', 'points_trail_node_2', 'custom']) {
    for (const repeat of [1, 2, 3, 4]) {
      const p = Object.create(Pipeline.prototype)
      p.surfaces = new Map([[surface, {read: `global_${surface}_read`, write: `global_${surface}_write`} ]])
      p.frameIndex = 0
      const frames = []
      for (let frame = 0; frame < 2; frame++) {
        p.frameReadTextures = new Map([...p.surfaces].map(([name,s]) => [name,s.read]))
        p.frameWriteTextures = new Map([...p.surfaces].map(([name,s]) => [name,s.write]))
        const steps = []
        const pass = { outputs: {color: `global_${surface}`} }
        for (let step = 0; step <= repeat; step++) {
          steps.push({read:p.frameReadTextures.get(surface),write:p.frameWriteTextures.get(surface)})
          const state = {writeSurfaces:Object.fromEntries(p.frameWriteTextures)}
          p.updateFrameSurfaceBindings(pass, state)
          if (step > 0 && repeat > 1) p.adoptIterationBindings(pass)
        }
        const finalRead = p.frameReadTextures.get(surface)
        p.swapBuffers()
        frames.push({steps,finalRead,nextRead:p.surfaces.get(surface).read,nextWrite:p.surfaces.get(surface).write})
        p.frameIndex++
      }
      cases.push({surface,repeat,frames})
    }
  }
  const persistentCases = []
  for (const mode of ['feedback', 'persistent']) {
    for (const surface of ['o0', 'custom']) {
      for (const writes of [0, 1, 2]) {
        const p = Object.create(Pipeline.prototype)
        p.surfaces = new Map([[surface, {read: `global_${surface}_read`, write: `global_${surface}_write`} ]])
        if (mode === 'feedback') {
          p._feedbackSurfaces = new Set([surface])
        } else {
          p.graph = { textures: new Map([[`global_${surface}`, { persistent: true }]]) }
        }
        p.frameIndex = 0
        const frames = []
        for (let frame = 0; frame < 2; frame++) {
          p.frameReadTextures = new Map([...p.surfaces].map(([name,s]) => [name,s.read]))
          p.frameWriteTextures = new Map([...p.surfaces].map(([name,s]) => [name,s.write]))
          const steps = []
          const pass = { outputs: {color: `global_${surface}`} }
          for (let step = 0; step < writes; step++) {
            steps.push({read:p.frameReadTextures.get(surface),write:p.frameWriteTextures.get(surface)})
            const state = {writeSurfaces:Object.fromEntries(p.frameWriteTextures)}
            p.updateFrameSurfaceBindings(pass, state)
          }
          const finalRead = p.frameReadTextures.get(surface)
          p.swapBuffers()
          frames.push({steps,finalRead,nextRead:p.surfaces.get(surface).read,nextWrite:p.surfaces.get(surface).write})
          p.frameIndex++
        }
        persistentCases.push({mode,surface,writes,frames})
      }
    }
  }
  const output = resolve(process.argv[2] || join(root, '.build/reference/surfaces.json'))
  mkdirSync(dirname(output), {recursive:true})
  writeFileSync(output, JSON.stringify({reference:lock,cases,persistentCases,clocks},null,2)+'\n')
  console.log(`Surface oracle: ${cases.length} cases, ${persistentCases.length} persistent cases, two frames each`)
} finally { archive?.cleanup() }
