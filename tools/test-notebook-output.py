#!/usr/bin/env python3
"""Exercise Nitro's embedded bridge with a real selected Python kernel.

Run with the notebook interpreter, e.g. python3 tools/test-notebook-output.py.
No downloads; optional NumPy scenarios run only when already installed.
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
source = (root / 'src/editor/notebook_kernel.py').read_text()
mime = 'application/vnd.nitro.lens+json'
with tempfile.TemporaryDirectory(prefix='nitro-output-') as work:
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
        def outputs(result):
            values = json.loads(result['outputs_json'])
            assert all(mime not in value.get('data', {}) for value in values), values
            return values
        try:
            wait('ready')
            result = execute(1, "learning_rate = 1e-2\nlearning_rate")
            values = outputs(result)
            assert len(values) == 1 and values[0]['output_type'] == 'execute_result'
            assert values[0]['data']['text/plain'] == '0.01' and result['text'] == '0.01'
            print('PASS: last-line variable produces only its value')
            result = execute(2, "hidden = [1, 2, 3]\nother = 42")
            assert outputs(result) == [] and result['text'] == ''
            print('PASS: assignments do not produce namespace snapshots or extra outputs')
            result = execute(3, "print('hello')\nprint('world')")
            assert 'hello' in result['text'] and 'world' in result['text']
            assert all(value['output_type'] == 'stream' for value in outputs(result))
            result = execute(4, "from IPython.display import display, clear_output\ndisplay('old')\nclear_output(wait=True)\ndisplay('new')")
            values = outputs(result)
            assert len(values) == 1 and values[0]['data']['text/plain'] == "'new'"
            result = execute(5, "print('_nitro_data_lens_v1' in globals())")
            assert result['text'].strip() == 'False'
            outputs(result)
            print('PASS: stream output, clear-output updates, no injected namespace inspector, and correct execution counts')
            if importlib.util.find_spec('numpy'):
                result = execute(6, 'import numpy as np\nnp.array([[1, 2], [3, 4]])')
                values = outputs(result)
                assert len(values) == 1 and 'array([[1, 2],' in values[0]['data']['text/plain']
                print('PASS: NumPy results retain their ordinary readable representation')
            else:
                print('SKIP: optional NumPy scenario')
        finally:
            try:
                process.stdin.write('{"op":"shutdown"}\n')
                process.stdin.flush()
                process.wait(timeout=8)
            except (OSError, subprocess.TimeoutExpired):
                process.kill()
                process.wait()
