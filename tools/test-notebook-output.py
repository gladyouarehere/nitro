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
    # Keep stdin open so the bridge does not treat the probe as a shutdown.
    with subprocess.Popen([sys.executable, '-I', '-S', '-u', '-B', '-c', source],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, cwd=work) as probe:
        try:
            assert probe.wait(timeout=8) == 0, probe.stderr.read()
        finally:
            if probe.poll() is None:
                probe.kill()
        events = [json.loads(line) for line in probe.stdout]
        assert len(events) == 1 and events[0]['kind'] == 'exited', events
        assert 'Install ipykernel and jupyter_client' in events[0]['text'] and sys.executable in events[0]['text'], events
        print('PASS: missing Jupyter dependencies produce one actionable terminal event')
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
                if event['kind'] == kind and (request is None or event['id'] == request):
                    return event
                if event['kind'] in ('failure', 'exited'):
                    raise RuntimeError(event['text'])
        def send(*requests):
            process.stdin.write(''.join(json.dumps(request) + '\n' for request in requests))
            process.stdin.flush()
        def execution(request, code, session=1):
            return dict(op='execute', id=request, session=session,
                        tag=dict(buffer_id=1, version=request, cell_id=request), source=code)
        def execute(request, code):
            send(execution(request, code))
            result = wait('complete', request)
            assert result['ok'] and result['execution_count'] == request, result
            return result
        def outputs(result):
            values = json.loads(result['outputs_json'])
            assert all(mime not in value.get('data', {}) for value in values), values
            return values
        try:
            send(execution(100, 'cancelled_cell_ran = True'), dict(op='interrupt', id=100, session=1))
            cancelled = wait('failure', 100)
            assert 'cancelled before execution' in cancelled['text'], cancelled
            print('PASS: Stop cancels a cell queued during cold startup')
            result = execute(1, "assert 'cancelled_cell_ran' not in globals()\nlearning_rate = 1e-2\nlearning_rate")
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
            count = 7 if importlib.util.find_spec('numpy') else 6
            result = execute(count, "display({'text/plain': ['one\\n', 'two']}, raw=True)")
            assert result['text'] == 'one\ntwo' and outputs(result)[0]['data']['text/plain'] == ['one\n', 'two']
            print('PASS: multiline raw MIME renders as text without changing its saved payload')

            send(execution(101, "import time\nprint('running', flush=True)\ntime.sleep(30)"))
            assert wait('output', 101)['text'].strip() == 'running'
            send(dict(op='interrupt', id=101, session=1))
            interrupted = wait('complete', 101)
            assert not interrupted['ok'] and outputs(interrupted)[-1]['ename'] == 'KeyboardInterrupt', interrupted
            print('PASS: Stop interrupts active execution')

            send(dict(op='restart', session=2), execution(102, "'learning_rate' in globals()", session=2))
            restarted = wait('complete', 102)
            assert restarted['session'] == 2 and restarted['ok'] and restarted['execution_count'] == 1, restarted
            assert restarted['text'] == 'False', restarted
            print('PASS: Run immediately after Restart executes in the fresh namespace')
        finally:
            try:
                process.stdin.write('{"op":"shutdown"}\n')
                process.stdin.flush()
                process.wait(timeout=8)
            except (OSError, subprocess.TimeoutExpired):
                process.kill()
                process.wait()
