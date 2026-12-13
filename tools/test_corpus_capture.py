#!/usr/bin/env python3
"""Exercise the native timed corpus capture through its Metal executable."""

import copy
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import tempfile

from PIL import Image


def test_failed_golden_admission(root, renderer, temporary, solid):
    """A source refusal authenticates metadata but never controls native execution."""
    case = copy.deepcopy(solid)
    case['id'] = 'regression/golden-solid'
    case['capture']['size'] = [16, 8]
    corpus_path = temporary / 'golden-solid-corpus.json'
    corpus_data = json.dumps({'schemaVersion': 1, 'cases': [case]}).encode()
    corpus_path.write_bytes(corpus_data)
    golden = {
        'id': case['id'], 'sourceSha256': case['sourceSha256'],
        'capture': copy.deepcopy(case['capture']), 'backend': 'WebGPU',
        'capabilityProfile': {'maxTextureDimension2D': 8192},
        'status': 'ok',
    }
    refusal = ('compilation failed: GPUDevice.createTexture rejected '
               'GPUExtent3DDict height: value is not of type unsigned long')

    def candidate(label, golden_case):
        golden_path = temporary / f'{label}-goldens.json'
        golden_path.write_text(json.dumps({
            'schemaVersion': 1, 'corpusSha256': hashlib.sha256(corpus_data).hexdigest(),
            'expected': 1, 'cases': [golden_case],
        }))
        output = temporary / f'{label}-candidates'
        result = subprocess.run([
            str(renderer), '--corpus', str(corpus_path), '--goldens', str(golden_path),
            '--out-dir', str(output),
        ], cwd=root, capture_output=True, text=True)
        if result.returncode:
            raise AssertionError(f'{label} nm-render failed: {result.stdout}\n{result.stderr}')
        ledger = json.loads((output / 'candidates.json').read_text())
        assert ledger['expected'] == 1 and len(ledger['cases']) == 1, ledger
        return ledger['cases'][0], output

    control, control_dir = candidate('golden-ok', golden)
    assert control['status'] == 'ok', control
    assert [image['frame'] for image in control['images']] == [8], control
    assert control['capabilityProfile'] == golden['capabilityProfile'], control
    assert control['hostTextures'] == [] and control['hostVolumes'] == [], control
    control_images = {
        image['frame']: (control_dir / image['path']).read_bytes()
        for image in control['images']
    }
    for image in control['images']:
        assert hashlib.sha256(control_images[image['frame']]).hexdigest() == image['sha256']

    failed_source = copy.deepcopy(golden)
    failed_source.update(status='fail', error=refusal)
    native, native_dir = candidate('golden-source-fail', failed_source)
    assert native['status'] == 'ok', native
    assert native['capabilityProfile'] == control['capabilityProfile'], native
    assert native['hostTextures'] == [] and native['hostVolumes'] == [], native
    assert [image['frame'] for image in native['images']] == list(control_images), native
    for image in native['images']:
        data = (native_dir / image['path']).read_bytes()
        assert data == control_images[image['frame']], image
        assert image['sha256'] == hashlib.sha256(data).hexdigest(), image

    invalid = {
        'source-sha': {'sourceSha256': '0' * 64},
        'capture': {'capture': {**case['capture'], 'size': [17, 8]}},
        'profile': {'capabilityProfile': {'maxTextureDimension2D': 0}},
        'backend': {'backend': 'WebGL2'},
        'error': {'error': 'unrelated shader compilation failed'},
        'host-input': {'hostTextures': [{'id': 'overlayTex'}]},
        'malformed-host-input': {'hostTextures': {'id': 'overlayTex'}},
    }
    for label, changes in invalid.items():
        bad = copy.deepcopy(failed_source)
        bad.update(changes)
        record, output = candidate(f'golden-bad-{label}', bad)
        assert record['status'] == 'fail' and record['stage'] == 'graph', (label, record)
        assert 'golden' in record['error'], (label, record)
        assert not record.get('images') and not list(output.rglob('*.png')), (label, record)
        assert record['hostTextures'] == [] and record['hostVolumes'] == [], (label, record)
    print('failed source golden: native control pixels unchanged; seven invalid ledgers refused')


def test_native_overlays_without_replay(root, renderer, temporary, corpus):
    oracle = json.loads((root / 'parity/overlays/oracle.json').read_text())
    for effect in ['fibers', 'scratches', 'strayHair']:
        source = next(item for item in corpus['cases'] if item['id'] == f'coverage/filter_{effect}')
        case = copy.deepcopy(source)
        case['source'] = case['original'].replace('\n', '\nshaders 1\n', 1)
        case['sourceSha256'] = hashlib.sha256(case['source'].encode()).hexdigest()
        fixture = next(item for item in oracle['cases'] if item['id'] == f'{effect}-coverage-256')
        upload = fixture['hostUpload']
        assert upload['sourceCaseId'] == case['id']
        assert upload['textureId'] == 'node_1_overlayTex'
        assert case['capture']['size'] == [fixture['width'], fixture['height']] == [256, 256]
        corpus_path = temporary / f'{effect}-corpus.json'
        corpus_data = json.dumps({'schemaVersion': 1, 'cases': [case]}).encode()
        corpus_path.write_bytes(corpus_data)
        output = temporary / f'{effect}-native'
        def capture(out, golden=None):
            args = [str(renderer), '--corpus', str(corpus_path), '--out-dir', str(out)]
            if golden is not None:
                args += ['--goldens', str(golden)]
            result = subprocess.run(args, cwd=root, capture_output=True, text=True)
            assert result.returncode == 0, result.stderr
            record = json.loads((out / 'candidates.json').read_text())['cases'][0]
            assert record['status'] == 'ok', record
            assert record['nativeCpuEffects'] == [f'filter.{effect}'], record
            assert record['hostInputMode'] == 'nativeCpuOverlay', record
            assert len(record['hostTextures']) == 1, record
            entry = record['hostTextures'][0]
            assert entry['origin'] == 'nativeCpuOverlay' and entry['id'] == upload['textureId'], entry
            assert entry['sha256'] == upload['sha256'], entry
            return record
        record = capture(output)
        # The input ledger is authenticated, but its pixel path does not exist.
        # A successful second render proves the native path never replays it.
        golden_path = temporary / f'{effect}-goldens.json'
        entry = {**record['hostTextures'][0], 'path': 'intentionally-absent.rgba8'}
        golden = dict(id=case['id'], sourceSha256=case['sourceSha256'], capture=case['capture'],
                      backend='WebGPU', status='ok', capabilityProfile=record['capabilityProfile'], hostTextures=[entry])
        golden_path.write_text(json.dumps(dict(schemaVersion=1, corpusSha256=hashlib.sha256(corpus_data).hexdigest(),
                                              expected=1, cases=[golden])))
        second = capture(temporary / f'{effect}-with-ledger', golden_path)
        assert [item['sha256'] for item in second['images']] == [item['sha256'] for item in record['images']]
    print('native overlays: all three full-size source host uploads match without reading reference pixel files')


def dsl_matches_corpus(root, renderer, temporary, corpus, ids, label):
    """Renders each case with --dsl and with --corpus, and requires equal PNG bytes."""
    assert ids, label
    cases = {item['id']: item for item in corpus['cases']}
    subset = [cases[case_id] for case_id in ids]
    corpus_path = temporary / f'{label}-corpus.json'
    corpus_path.write_text(json.dumps({'schemaVersion': 1, 'cases': subset}))
    output = temporary / f'{label}-corpus'
    result = subprocess.run([str(renderer), '--corpus', str(corpus_path), '--out-dir', str(output)],
                            cwd=root, capture_output=True, text=True)
    if result.returncode:
        raise AssertionError(f'{label} corpus render failed: {result.stdout}\n{result.stderr}')
    records = {record['id']: record for record in
               json.loads((output / 'candidates.json').read_text())['cases']}
    for case in subset:
        capture = case['capture']
        assert capture['deltaTime'] == 0 and 'runSeconds' not in capture, case['id']
        record = records[case['id']]
        assert record['status'] == 'ok', record
        image = next(item for item in record['images'] if item['frame'] == capture['frames'])
        program = temporary / f'{label}.dsl'
        program.write_text(case['source'])
        png = temporary / f'{label}-dsl.png'
        width, height = capture['size']
        result = subprocess.run([str(renderer), '--dsl', str(program), '--out', str(png),
                                 '--width', str(width), '--height', str(height),
                                 '--time', repr(capture['normalizedTime']),
                                 '--frames', str(capture['frames'])],
                                cwd=root, capture_output=True, text=True)
        if result.returncode:
            raise AssertionError(f"{case['id']} --dsl failed: {result.stdout}\n{result.stderr}")
        with Image.open(png) as dsl, Image.open(output / image['path']) as reference:
            assert dsl.convert('RGBA').tobytes() == reference.convert('RGBA').tobytes(), case['id']
    print(f'{label}: --dsl matches the corpus path for {len(subset)} cases')


def test_dsl_matches_corpus_for_initial_state(root, renderer, temporary, corpus):
    """nm-render --dsl applies the demo host's initial controls, as the corpus path does."""
    oracle = json.loads((root / 'parity/initial-program-state.json').read_text())
    dsl_matches_corpus(root, renderer, temporary, corpus,
                       [item['id'] for item in oracle['cases']], 'initial-program-state')


def test_dsl_prepares_native_inputs(root, renderer, temporary, corpus):
    """nm-render --dsl prepares the native overlays and the default mesh, as the corpus path does."""
    dsl_matches_corpus(root, renderer, temporary, corpus,
                       ['coverage/filter_fibers', 'coverage/filter_scratches',
                        'coverage/filter_strayHair', 'programs/meshLoaderDefault__defaultView'], 'native-inputs')


def test_cli_errors_are_readable(root, renderer, temporary):
    """nm-render prints diagnostics as text, with codes and locations where upstream has them."""
    expected = {
        'search synth\nnoise(seed: 1.write(o0)\nrender(o0)\n':
            "nm-render: P002 error: Expect ')' at line 2 col 14\n",
        'search synth, filter\nnoiz(seed: 1).write(o0)\nrender(o0)\n':
            "nm-render: S001 error at line 2 col 1: Unknown effect: 'noiz'; S005 error at line 2 col 15: "
            "write() requires an input - cannot be first in chain: '[Write]'\n",
    }
    program = temporary / 'invalid.dsl'
    for source, message in expected.items():
        program.write_text(source)
        result = subprocess.run([str(renderer), '--dsl', str(program), '--out', str(temporary / 'invalid.png'),
                                 '--width', '64', '--height', '64'], cwd=root, capture_output=True, text=True)
        assert (result.returncode, result.stdout, result.stderr) == (1, '', message), result
    result = subprocess.run([str(renderer), '--help'], cwd=root, capture_output=True, text=True)
    assert result.returncode == 1 and result.stderr.startswith('nm-render: usage: nm-render '), result
    program.write_text('search synth\nnoise().write(o0)\nrender(o0)\n')
    result = subprocess.run([str(renderer), '--dsl', str(program), '--out', str(temporary / 'invalid.png'),
                             '--width', '0', '--height', '64'], cwd=root, capture_output=True, text=True)
    assert (result.returncode, result.stderr) == (
        1, 'nm-render: render size must be 1...16384 in each dimension\n'), result
    print('nm-render: parse, validator, usage and size errors print as readable text')


def test_color_burn_admission(root, renderer, temporary, corpus):
    """The native runner must not grant a raw comparison from a case ID alone."""
    policy = json.loads((root / 'parity/color-burn.json').read_text())
    pin = policy['authorityCommit']
    path = root / 'parity/corpus.json'
    name, rule = next(iter(policy['cases'].items()))
    case = next(item for item in corpus['cases'] if item['id'] == name)
    golden = {'id': name, 'sourceSha256': case['sourceSha256'], 'capture': case['capture'],
              'backend': 'WebGPU', 'status': 'ok', 'capabilityProfile': {'maxTextureDimension2D': 8192},
              'colorBurnAuthority': pin, 'presentedTexture': rule['surface'], 'intermediates': []}
    for authority, message in [('0' * 40, 'expired colorBurn authority'),
                               (pin, 'missing or invalid colorBurn raw evidence')]:
        if json.loads((root / 'parity/reference.json').read_text())['commit'] != pin:
            message = 'expired colorBurn authority'
        ledger = temporary / 'burn-goldens.json'
        ledger.write_text(json.dumps({'schemaVersion': 1, 'authority': {'commit': authority},
            'corpusSha256': hashlib.sha256(path.read_bytes()).hexdigest(), 'expected': 1, 'cases': [golden]}))
        output = temporary / ('burn-' + authority)
        subprocess.run([str(renderer), '--corpus', str(path), '--goldens', str(ledger),
                        '--out-dir', str(output), name], cwd=root, check=True)
        row, = json.loads((output / 'candidates.json').read_text())['cases']
        assert row['status'] == 'fail' and message in row['error'], row
        assert not row.get('images'), row


def test_midi_timeline(root, renderer, temporary, corpus):
    roll = next(item for item in corpus['cases'] if item['id'] == 'upstream/synth/roll')
    authority = roll['upstreamCase']
    plan = {**authority['timeline'], 'midiMessages': authority['midiMessages']}
    assert roll['capture']['timeline'] == plan
    assert roll['capture']['frames'] == len(plan['frames']) + 1
    quiet = copy.deepcopy(roll)
    quiet['id'] = 'regression/roll-without-notes'
    del quiet['capture']['timeline']['midiMessages']
    path = temporary / 'midi-corpus.json'
    output = temporary / 'midi-candidates'
    path.write_text(json.dumps({'schemaVersion': 1, 'cases': [roll, quiet]}))
    subprocess.run([str(renderer), '--corpus', str(path), '--out-dir', str(output)], cwd=root, check=True)
    records = json.loads((output / 'candidates.json').read_text())['cases']
    assert [entry['status'] for entry in records] == ['ok', 'ok'], records
    pixels = []
    for entry in records:
        sample, = entry['images']
        assert sample['frame'] == roll['capture']['frames']
        with Image.open(output / sample['path']) as image:
            pixels.append(image.convert('RGBA').tobytes())
    assert pixels[0] != pixels[1], 'authored MIDI events did not reach the note grid'


def main():
    root = Path(__file__).resolve().parent.parent
    renderer = Path(os.environ['NM_RENDER_BIN']).resolve()
    seconds = int(os.environ.get('NM_CAPTURE_SECONDS', '1'))
    if seconds not in (1, 5) or not renderer.is_file():
        raise ValueError('NM_RENDER_BIN must exist and NM_CAPTURE_SECONDS must be 1 or 5')

    corpus = json.loads((root / 'parity/corpus.json').read_text())
    solid = next(item for item in corpus['cases'] if item['id'] == 'micro/solid')
    case = copy.deepcopy(solid)
    case['id'] = 'regression/timed-solid'
    case['capture'] = {
        'size': [16, 8],
        'sample': 'WebGPU presented surface',
        'orientation': 'top-down RGBA8 PNG',
        'resetState': True,
        'frameTime': '((frame + 1) / 600) % 1',
        'runSeconds': seconds,
        'sampleEverySeconds': 1,
        'sampleFrames': [1, 2, 4, 10, 30],
    }
    expected = sorted({1, 2, 4, 10, 30} | {600 * second for second in range(1, seconds + 1)})

    with tempfile.TemporaryDirectory(prefix='nm-timed-capture-') as directory:
        temporary = Path(directory)
        test_failed_golden_admission(root, renderer, temporary, solid)
        test_native_overlays_without_replay(root, renderer, temporary, corpus)
        test_dsl_matches_corpus_for_initial_state(root, renderer, temporary, corpus)
        test_dsl_prepares_native_inputs(root, renderer, temporary, corpus)
        test_cli_errors_are_readable(root, renderer, temporary)
        test_midi_timeline(root, renderer, temporary, corpus)
        test_color_burn_admission(root, renderer, temporary, corpus)
        corpus_path = temporary / 'corpus.json'
        output = temporary / 'candidates'
        corpus_path.write_text(json.dumps({'schemaVersion': 1, 'cases': [case]}))
        result = subprocess.run([str(renderer), '--corpus', str(corpus_path), '--out-dir', str(output)],
                                cwd=root, capture_output=True, text=True)
        if result.returncode:
            raise AssertionError(f'nm-render failed ({result.returncode}): {result.stdout}\n{result.stderr}')
        ledger = json.loads((output / 'candidates.json').read_text())
        records = ledger['cases']
        assert len(records) == 1, records
        record = records[0]
        assert record['status'] == 'ok', record
        observed = sorted(image['frame'] for image in record['images'])
        assert observed == expected, f'expected frames {expected}, got {observed}'
        for image in record['images']:
            data = (output / image['path']).read_bytes()
            assert hashlib.sha256(data).hexdigest() == image['sha256']
            assert data[:8] == b'\x89PNG\r\n\x1a\n'
            assert (int.from_bytes(data[16:20], 'big'), int.from_bytes(data[20:24], 'big')) == (16, 8)
        print(f'timed corpus CLI: {seconds * 600} rendered frames; PNG samples {observed}')

        # At frame 800 the source evaluates (800 / 600) % 1 before applying
        # saw(speed: 3). Taking the remainder first rounds to an exact cycle
        # boundary and turns the source's white pixel black.
        source_time = (800 / 600) % 1
        source_saw = 3 * source_time - math.floor(3 * source_time)
        assert source_saw > 0.99
        definition = json.dumps({
            'name': 'Saw Boundary', 'namespace': 'user', 'func': 'sawBoundary',
            'starter': True,
            'globals': {'value': {'type': 'float', 'default': 0, 'min': 0,
                                  'max': 1, 'uniform': 'value'}},
            'passes': [{'name': 'show', 'program': 'show', 'inputs': {},
                        'outputs': {'fragColor': 'outputTex'}}],
            'shaders': {'show': {}},
        }, separators=(',', ':'))
        wgsl = ('@group(0) @binding(0) var<uniform> value: f32;\n'
                '@fragment fn main() -> @location(0) vec4<f32> { '
                'return vec4<f32>(value, value, value, 1.0); }\n')
        source = ('search user\n'
                  'sawBoundary(value: osc(type: oscKind.saw, min: 0, max: 1, speed: 3))'
                  '.write(o0)\nrender(o0)\n')
        assets = [
            {'path': path, 'text': text, 'sha256': hashlib.sha256(text.encode()).hexdigest()}
            for path, text in [('regression/sawBoundary.portable.json', definition),
                               ('regression/sawBoundary.show.wgsl', wgsl)]
        ]
        saw_case = {
            'id': 'regression/timed-saw-boundary', 'source': source,
            'sourceSha256': hashlib.sha256(source.encode()).hexdigest(),
            'assets': assets,
            'capture': {
                'size': [16, 8], 'sample': 'WebGPU presented surface',
                'orientation': 'top-down RGBA8 PNG', 'resetState': True,
                'frameTime': '((frame + 1) / 600) % 1', 'runSeconds': 2,
                'sampleEverySeconds': 1, 'sampleFrames': [1, 800],
            },
        }
        saw_corpus = temporary / 'saw-corpus.json'
        saw_output = temporary / 'saw-candidates'
        saw_corpus.write_text(json.dumps({'schemaVersion': 1, 'cases': [saw_case]}))
        result = subprocess.run([str(renderer), '--corpus', str(saw_corpus),
                                 '--out-dir', str(saw_output)], cwd=root,
                                capture_output=True, text=True)
        if result.returncode:
            raise AssertionError(f'saw boundary render failed: {result.stdout}\n{result.stderr}')
        saw_records = json.loads((saw_output / 'candidates.json').read_text())['cases']
        assert len(saw_records) == 1 and saw_records[0]['status'] == 'ok', saw_records
        samples = {image['frame']: image for image in saw_records[0]['images']}
        assert set(samples) == {1, 600, 800, 1200}, samples
        with Image.open(saw_output / samples[800]['path']) as image:
            assert image.convert('RGBA').getpixel((8, 4)) == (255, 255, 255, 255), samples[800]
        print('timed saw boundary: source-order frame 800 is white')

        # Execute the pinned Pipeline.render deltaTime behavior across two
        # normalized-time wraps. lastTime == 0 forces a zero delta on the
        # frame immediately following each wrap (completed frames 601/1201).
        delta_definition = json.dumps({
            'name': 'Delta Echo', 'namespace': 'user', 'func': 'deltaEcho',
            'starter': True, 'globals': {},
            'passes': [{'name': 'show', 'program': 'show', 'inputs': {},
                        'outputs': {'fragColor': 'outputTex'}}],
            'shaders': {'show': {}},
        }, separators=(',', ':'))
        delta_wgsl = ('@group(0) @binding(0) var<uniform> deltaTime: f32;\n'
                      '@fragment fn main() -> @location(0) vec4<f32> { '
                      'let lit = select(0.0, 1.0, deltaTime > 0.0008); '
                      'return vec4<f32>(lit, lit, lit, 1.0); }\n')
        delta_source = 'search user\ndeltaEcho().write(o0)\nrender(o0)\n'
        delta_assets = [
            {'path': path, 'text': text, 'sha256': hashlib.sha256(text.encode()).hexdigest()}
            for path, text in [('regression/deltaEcho.portable.json', delta_definition),
                               ('regression/deltaEcho.show.wgsl', delta_wgsl)]
        ]
        delta_case = {
            'id': 'regression/timed-delta-echo', 'source': delta_source,
            'sourceSha256': hashlib.sha256(delta_source.encode()).hexdigest(),
            'assets': delta_assets,
            'capture': {
                'size': [16, 8], 'sample': 'WebGPU presented surface',
                'orientation': 'top-down RGBA8 PNG', 'resetState': True,
                'frameTime': '((frame + 1) / 600) % 1', 'runSeconds': 3,
                'sampleEverySeconds': 1,
                'sampleFrames': [600, 601, 602, 1200, 1201, 1202],
            },
        }
        delta_corpus = temporary / 'delta-corpus.json'
        delta_output = temporary / 'delta-candidates'
        delta_corpus.write_text(json.dumps({'schemaVersion': 1, 'cases': [delta_case]}))
        result = subprocess.run([str(renderer), '--corpus', str(delta_corpus),
                                 '--out-dir', str(delta_output)], cwd=root,
                                capture_output=True, text=True)
        if result.returncode:
            raise AssertionError(f'delta echo render failed: {result.stdout}\n{result.stderr}')
        delta_records = json.loads((delta_output / 'candidates.json').read_text())['cases']
        assert len(delta_records) == 1 and delta_records[0]['status'] == 'ok', delta_records
        delta_samples = {image['frame']: image for image in delta_records[0]['images']}
        expected_pixels = {600: 255, 601: 0, 602: 255, 1200: 255,
                           1201: 0, 1202: 255, 1800: 255}
        assert set(delta_samples) == set(expected_pixels), delta_samples
        actual_pixels = {}
        for frame, sample in delta_samples.items():
            with Image.open(delta_output / sample['path']) as image:
                actual_pixels[frame] = image.convert('RGBA').getpixel((8, 4))
        for frame, intensity in expected_pixels.items():
            assert actual_pixels[frame] == (intensity, intensity, intensity, 255), actual_pixels
        print('timed delta echo: source Pipeline.render wraps at frames 600 and 1200')


if __name__ == '__main__':
    main()
