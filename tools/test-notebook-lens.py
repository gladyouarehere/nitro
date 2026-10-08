#!/usr/bin/env python3
"""Exercise Nitro's embedded bridge with a real selected Python kernel.

Run with the notebook interpreter, e.g. .venv/bin/python tools/test-notebook-lens.py.
No downloads; optional NumPy/pandas scenarios run only when already installed.
"""
import argparse
import importlib.util
import json
import queue
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--strict', action='store_true', help='fail instead of skipping missing kernel dependencies')
args = parser.parse_args()
missing = [name for name in ('jupyter_client', 'ipykernel') if importlib.util.find_spec(name) is None]
if missing:
    print('SKIP: selected interpreter lacks ' + ', '.join(missing))
    sys.exit(1 if args.strict else 0)
root = Path(__file__).resolve().parent.parent
source = (root / 'src/editor/notebook_lens.py').read_text() + '\n' + (root / 'src/editor/notebook_kernel.py').read_text()
mime = 'application/vnd.nitro.lens+json'
with tempfile.TemporaryDirectory(prefix='nitro-lens-') as work:
    stderr = Path(work) / 'bridge.log'
    with stderr.open('w') as log:
        process = subprocess.Popen([sys.executable, '-u', '-B', '-c', source],
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=log, text=True, cwd=work)
        events = queue.Queue()
        def read_events():
            try:
                for line in process.stdout:
                    events.put(json.loads(line))
            finally:
                events.put(None)
        threading.Thread(target=read_events, daemon=True).start()
        def wait(kind, request=None):
            while True:
                event = events.get(timeout=30)
                if event is None:
                    raise RuntimeError('Bridge exited: ' + stderr.read_text())
                if event['kind'] == 'failure':
                    raise RuntimeError(event['text'])
                if event['kind'] == kind and (request is None or event['id'] == request):
                    return event
        def execute(request, code):
            process.stdin.write(json.dumps(dict(op='execute', id=request, session=1,
                tag=dict(buffer_id=1, version=request, cell_id=request), source=code)) + '\n')
            process.stdin.flush()
            result = wait('complete', request)
            assert result['ok'] and result['execution_count'] == request, result
            return result
        def lens(result):
            return next(output['data'][mime] for output in json.loads(result['outputs_json'])
                        if mime in output.get('data', {}))
        try:
            wait('ready')
            result = execute(1, "score = 0.81\nsamples = [2, 4, None, 8]\nrepr_calls = 0\n"
                "class Custom:\n def __repr__(self):\n  global repr_calls\n  repr_calls += 1\n  raise Exception('custom repr must not run')\n"
                "custom = Custom()\napi_key = 'never-store-me'\nconfig = {'password': 'also-never-store-me'}\ntoken_count = 5\nprint('ready')")
            snapshot = lens(result)
            objects = {item['name']: item for item in snapshot['objects']}
            assert objects['score']['number'] == 0.81
            assert objects['samples']['columns'][0]['missing'] == 1
            assert sum(objects['samples']['columns'][0]['histogram']) == 3
            assert objects['repr_calls']['number'] == 0 and 'custom' not in objects
            assert len(json.dumps(snapshot)) < 65536 and result['duration_ms'] >= 0
            assert objects['api_key']['summary'] == '[redacted]' and objects['token_count']['number'] == 5
            assert 'never-store-me' not in json.dumps(snapshot)
            request = 2
            if importlib.util.find_spec('numpy'):
                result = execute(request, 'import numpy as np\narray = np.arange(1000000).reshape(1000,1000)[:,::2]\n')
                array = next(item for item in lens(result)['objects'] if item['name'] == 'array')
                assert array['rows'] == 500000 and array['sampled'] == 1024
                assert sum(array['columns'][0]['histogram']) == 1024
                request += 1
                result = execute(request, "class CustomScalar(np.float64):\n def item(self):\n  global repr_calls\n  repr_calls += 1\n  return 999\ncustom_values = [CustomScalar(3)]\n")
                snapshot = lens(result)
                assert next(item for item in snapshot['objects'] if item['name'] == 'repr_calls')['number'] == 0
                assert next(item for item in snapshot['objects'] if item['name'] == 'custom_values')['columns'][0]['preview'] == ['<CustomScalar>']
                request += 1
                print('PASS: bounded noncontiguous NumPy sampling')
            else:
                print('SKIP: optional NumPy scenario')
            if importlib.util.find_spec('pandas'):
                result = execute(request, "import pandas as pd\ndf = pd.DataFrame({'price': [10., 12., None, 18.], 'group': ['a', 'b', None, 'a'], 'access_token': ['private-value'] * 4})\n")
                frame = next(item for item in lens(result)['objects'] if item['name'] == 'df')
                assert frame['columns'][0]['missing'] == 1
                assert abs(frame['columns'][0]['mean'] - 40 / 3) < 1e-12
                assert frame['preview'][2] == ['null', 'null', '[redacted]']
                assert frame['columns'][2]['redacted'] and 'private-value' not in json.dumps(lens(result))
                request += 1
                print('PASS: real pandas schema, nulls, numeric profile and preview')
            else:
                print('SKIP: optional pandas scenario')
            result = execute(request, "score = 0.93\nprint(repr_calls)\n")
            assert '0' in result['text']
            assert next(item for item in lens(result)['objects'] if item['name'] == 'score')['number'] == 0.93
            result = execute(request + 1, "tiny = [0.0, 5e-324]\nwide = [-1.7e308, 1.7e308, float('inf')]\n")
            objects = {item['name']: item for item in lens(result)['objects']}
            assert sum(objects['tiny']['columns'][0]['histogram']) == 2
            assert sum(objects['wide']['columns'][0]['histogram']) == 2
            assert objects['wide']['columns'][0]['missing'] == 1
            execute(request + 2, "_nitro_data_lens_v1 = None\nprint('inspection failure leaves execution usable')\n")
            print('PASS: snapshots, histograms, scalar updates, custom repr isolation, credential redaction, unchanged history counts and inspection failure recovery')
        finally:
            try:
                process.stdin.write('{"op":"shutdown"}\n')
                process.stdin.flush()
                process.wait(timeout=8)
            except (OSError, subprocess.TimeoutExpired):
                process.kill()
                process.wait()
