"""Nitro's private JSON-lines bridge. stdout is reserved for protocol messages."""
import sys
import os
import json
import queue
import threading
import signal
import time
import re
import importlib.util
import ast

MAX_LINE = 2 * 1024 * 1024
MAX_OUTPUT = 4 * 1024 * 1024
MAX_OUTPUTS = 4096
protocol = sys.stdout
sys.stdout = sys.stderr
requests = queue.Queue(16)
stopping = threading.Event()
manager = None
session = 1
restarting = threading.Event()
restart_request = None
emit_lock = threading.Lock()
control_lock = threading.Lock()
display_cells = {}


def emit(kind, request=None, **fields):
    event = dict(kind=kind, session=session, id=0, tag={})
    if request:
        event.update(id=request.get('id', 0), tag=request.get('tag', {}))
    event.update(fields)
    with emit_lock:
        protocol.write(json.dumps(event, ensure_ascii=True, separators=(',', ':')) + '\n')
        protocol.flush()


def reader():
    global restart_request
    while not stopping.is_set():
        line = sys.stdin.buffer.readline(MAX_LINE + 1)
        if not line:
            stopping.set()
            return
        if len(line) > MAX_LINE:
            emit('failure', text='Notebook request exceeds 2 MiB protocol limit', ok=False)
            stopping.set()
            return
        try:
            request = json.loads(line)
            op = request.get('op')
            if op == 'shutdown':
                stopping.set()
                return
            if op == 'interrupt':
                if manager:
                    manager.interrupt_kernel()
                continue
            if op == 'restart':
                with control_lock:
                    restart_request = request
                    restarting.set()
                continue
            requests.put_nowait(request)
        except queue.Full:
            emit('failure', request, text='Notebook execution queue is full (16 requests)', ok=False)
        except Exception as exc:
            emit('failure', text=str(exc), ok=False)


def kill_kernel():
    if manager is None:
        return
    try:
        process = manager.provisioner.process
        if process and process.poll() is None:
            if os.name == 'posix':
                os.killpg(process.pid, signal.SIGKILL)
            else:
                process.kill()
            process.wait(timeout=2)
    except Exception:
        pass
    try:
        manager.cleanup_resources()
    except Exception:
        pass




def shutdown_watchdog():
    stopping.wait()
    kill_kernel()
    os._exit(0)


def start_kernel():
    global manager
    from jupyter_client import KernelManager
    import ipykernel  # Fail with an interpreter-specific installation remedy.
    manager = KernelManager()
    bootstrap = 'import os,sys,signal,runpy; '
    if sys.platform == 'linux':
        bootstrap += ('import ctypes; ctypes.CDLL(None).prctl(1,signal.SIGKILL); '
                      'os.getppid() == ' + str(os.getpid()) + ' or os._exit(1); ')
    bootstrap += 'runpy.run_module(\"ipykernel_launcher\",run_name=\"__main__\")'
    manager.kernel_spec.argv = [sys.executable, '-c', bootstrap, '-f', '{connection_file}']
    if importlib.util.find_spec('matplotlib') is not None:
        manager.kernel_spec.argv.append('--matplotlib=inline')
    manager.start_kernel(cwd=os.getcwd(), stdout=sys.stderr, stderr=sys.stderr)
    client = manager.client()
    client.start_channels()
    client.wait_for_ready(timeout=20)
    # Install the read-only inspector quietly: no user-history entry or count.
    bootstrap_id = client.execute(KERNEL_LENS_SOURCE, silent=True, store_history=False)
    while True:
        reply = client.get_shell_msg(timeout=20)
        if reply.get('parent_header', {}).get('msg_id') == bootstrap_id:
            if reply['content'].get('status') != 'ok':
                raise RuntimeError('Data lens initialization failed')
            break
    return client


def readable(outputs):
    chunks = []
    for output in outputs:
        if output['output_type'] == 'stream':
            chunks.append(output['text'])
        elif output['output_type'] == 'error':
            chunks.append('\n'.join(output['traceback']) or
                          (output['ename'] + ': ' + output['evalue']))
        else:
            chunks.append(output.get('data', {}).get('text/plain', ''))
    return re.sub(r'\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07]*(?:\x07|\x1b\\))', '', '\n'.join(chunks))

def cell_key(request):
    tag = request.get('tag', {})
    return (tag.get('buffer_id', 0), tag.get('cell_id', 0))


def snapshot(record, kind='output', ok=True):
    emit(kind, record['request'], outputs_json=json.dumps(record['outputs'], ensure_ascii=True, separators=(',', ':')),
         execution_count=record['count'], text=readable(record['outputs']), ok=ok)

def late_output(message):
    """Route background-thread output after idle to its originating cell."""
    if not manager.is_alive():
        return
    parent = message.get('parent_header', {}).get('msg_id')
    record = next((item for item in display_cells.values() if item['msg_id'] == parent), None)
    if record is None:
        return  # stale/re-executed cell, or kernel housekeeping
    kind, content = message['msg_type'], message['content']
    outputs = record['outputs']
    if kind == 'clear_output':
        record['pending_clear'] = content.get('wait', False)
        if not record['pending_clear']:
            outputs.clear()
            record['display_ids'].clear()
        snapshot(record)
        return
    if kind not in ('stream', 'display_data', 'execute_result', 'error', 'update_display_data'):
        return
    if record.get('pending_clear'):
        outputs.clear()
        record['display_ids'].clear()
        record['pending_clear'] = False
    if kind == 'update_display_data':
        display_id = content.get('transient', {}).get('display_id')
        for target in display_cells.values():
            indexes = target['display_ids'].get(display_id, [])
            if not indexes:
                continue
            for index in indexes:
                previous = target['outputs'][index]
                replacement = dict(previous)
                replacement.update(data=content.get('data', {}), metadata=content.get('metadata', {}))
                delta = len(json.dumps(replacement, ensure_ascii=True)) - len(json.dumps(previous, ensure_ascii=True))
                total = sum(len(json.dumps(item['outputs'], ensure_ascii=True)) for item in display_cells.values())
                if delta + len(json.dumps(target['outputs'], ensure_ascii=True)) > MAX_OUTPUT or total + delta > 64 * 1024 * 1024:
                    target['outputs'].append(dict(output_type='error', ename='NitroOutputLimit',
                        evalue='Background display update exceeded output limit; kernel stopped', traceback=[]))
                    snapshot(target, ok=False)
                    kill_kernel()
                    return
                target['outputs'][index] = replacement
            snapshot(target)
        return
    if kind == 'stream':
        output = dict(output_type=kind, name=content['name'], text=content['text'])
    elif kind == 'error':
        output = dict(output_type=kind, ename=content['ename'], evalue=content['evalue'], traceback=content['traceback'])
    else:
        output = dict(output_type=kind, data=content.get('data', {}), metadata=content.get('metadata', {}))
        if kind == 'execute_result':
            output['execution_count'] = content.get('execution_count')
    encoded_size = len(json.dumps(output, ensure_ascii=True))
    total = sum(len(json.dumps(item['outputs'], ensure_ascii=True)) for item in display_cells.values())
    if len(outputs) >= MAX_OUTPUTS or len(json.dumps(outputs, ensure_ascii=True)) + encoded_size > MAX_OUTPUT or total + encoded_size > 64 * 1024 * 1024:
        outputs.append(dict(output_type='error', ename='NitroOutputLimit',
            evalue='Background output exceeded limit; kernel stopped', traceback=[]))
        snapshot(record, ok=False)
        kill_kernel()
        return
    display_id = content.get('transient', {}).get('display_id')
    if display_id:
        record['display_ids'].setdefault(display_id, []).append(len(outputs))
    outputs.append(output)
    snapshot(record)






def execute(client, request):
    if not manager.is_alive():
        emit('failure', request, text='Jupyter kernel is stopped; restart it before executing', ok=False)
        return True
    started = time.monotonic()
    msg_id = client.execute(request.get('source', ''), allow_stdin=False, stop_on_error=True,
                            user_expressions={'nitro_lens': '_nitro_data_lens_v1()'})
    outputs, display_ids = [], {}
    record = dict(request=request, outputs=outputs, display_ids=display_ids, count=None, msg_id=msg_id)
    display_cells.pop(cell_key(request), None)
    count, reply, idle, pending_clear, limited = None, None, False, False, False
    limit_deadline = None
    emit('status', request, text='busy')
    while not stopping.is_set() and not (idle and reply is not None):
        if restarting.is_set():
            return False
        if limited and limit_deadline is not None and time.monotonic() > limit_deadline:
            kill_kernel()
            record['count'] = count
            snapshot(record, kind='complete', ok=False)
            emit('failure', request, text='Kernel stopped after output limit; restart before executing', ok=False)
            return True
        try:
            message = client.get_shell_msg(timeout=0.001)
            if message.get('parent_header', {}).get('msg_id') == msg_id:
                reply = message['content']
                count = reply.get('execution_count', count)
        except queue.Empty:
            pass
        try:
            message = client.get_iopub_msg(timeout=0.05)
        except queue.Empty:
            if not manager.is_alive():
                emit('failure', request, text='Jupyter kernel exited during execution', ok=False)
                return True
            continue
        if message.get('parent_header', {}).get('msg_id') != msg_id:
            late_output(message)
            continue
        content, kind = message['content'], message['msg_type']
        if kind == 'status':
            idle = content.get('execution_state') == 'idle'
            continue
        if kind == 'execute_input':
            count = content.get('execution_count')
            record['count'] = count
            continue
        if kind == 'clear_output':
            if limited:
                continue
            pending_clear = content.get('wait', False)
            if not pending_clear:
                outputs.clear()
                display_ids.clear()
        elif kind in ('stream', 'display_data', 'execute_result', 'error', 'update_display_data'):
            if limited:
                continue
            if pending_clear:
                outputs.clear()
                display_ids.clear()
                pending_clear = False
            if kind == 'stream':
                output = dict(output_type=kind, name=content['name'], text=content['text'])
            elif kind == 'error':
                output = dict(output_type=kind, ename=content['ename'], evalue=content['evalue'], traceback=content['traceback'])
            else:
                output = dict(output_type='display_data' if kind == 'update_display_data' else kind,
                              data=content.get('data', {}), metadata=content.get('metadata', {}))
                if kind == 'execute_result':
                    output['execution_count'] = content.get('execution_count')
                display_id = content.get('transient', {}).get('display_id')
                if kind == 'update_display_data':
                    for target in list(display_cells.values()) + [record]:
                        indexes = target['display_ids'].get(display_id, [])
                        if not indexes:
                            continue
                        previous = [(index, target['outputs'][index]) for index in indexes]
                        for index in indexes:
                            replacement = dict(target['outputs'][index])
                            replacement['data'] = output['data']
                            replacement['metadata'] = output['metadata']
                            target['outputs'][index] = replacement
                        retained_bytes = sum(len(json.dumps(item['outputs'], ensure_ascii=True))
                                             for item in display_cells.values())
                        if len(json.dumps(target['outputs'], ensure_ascii=True)) > MAX_OUTPUT or retained_bytes > 64 * 1024 * 1024:
                            for index, old in previous:
                                target['outputs'][index] = old
                            target['outputs'].append(dict(output_type='error', ename='NitroOutputLimit',
                                evalue='Display update exceeds 4 MiB output limit; execution interrupted', traceback=[]))
                            limited = True
                            limit_deadline = time.monotonic() + 2
                            manager.interrupt_kernel()
                        if target is not record:
                            snapshot(target, ok=not limited)
                    output = None
                elif display_id:
                    display_ids.setdefault(display_id, []).append(len(outputs))
            if output is not None:
                outputs.append(output)
            if len(outputs) > MAX_OUTPUTS or len(json.dumps(outputs, ensure_ascii=True)) > MAX_OUTPUT:
                if output is not None:
                    outputs.pop()
                    for key in list(display_ids):
                        display_ids[key] = [index for index in display_ids[key] if index < len(outputs)]
                outputs.append(dict(output_type='error', ename='NitroOutputLimit',
                                    evalue='Execution interrupted: notebook output exceeds 4 MiB or 4096 items', traceback=[]))
                limited = True
                limit_deadline = time.monotonic() + 2
                manager.interrupt_kernel()
        else:
            continue
        emit('output', request, outputs_json=json.dumps(outputs, ensure_ascii=True, separators=(',', ':')),
             execution_count=count, text=readable(outputs), ok=not limited)
    if stopping.is_set():
        return True
    if not outputs and reply.get('status') == 'error':
        outputs.append(dict(output_type='error', ename=reply.get('ename', 'ExecutionError'),
                            evalue=reply.get('evalue', ''), traceback=reply.get('traceback', [])))
    record['count'] = count
    record['pending_clear'] = pending_clear
    if len(display_cells) >= 256 or sum(len(json.dumps(item['outputs'], ensure_ascii=True))
            for item in display_cells.values()) + len(json.dumps(outputs, ensure_ascii=True)) > 64 * 1024 * 1024:
        outputs.append(dict(output_type='error', ename='NitroDisplayLimit',
            evalue='Output history exceeds 64 MiB or 256 cells; restart the kernel to continue', traceback=[]))
        snapshot(record, kind='complete', ok=False)
        raise RuntimeError('Output history limit reached; restart the kernel')
    lens_reply = reply.get('user_expressions', {}).get('nitro_lens', {})
    if lens_reply.get('status') == 'ok':
        try:
            encoded = lens_reply.get('data', {}).get('text/plain', '')
            if len(encoded) > 256 * 1024:
                raise ValueError('Data lens response too large')
            lens = json.loads(ast.literal_eval(encoded))
            extra = dict(output_type='display_data', metadata={},
                         data={'application/vnd.nitro.lens+json': lens})
            next_size = len(json.dumps(outputs + [extra], ensure_ascii=True))
            retained_size = sum(len(json.dumps(item['outputs'], ensure_ascii=True))
                                for item in display_cells.values())
            if len(outputs) < MAX_OUTPUTS and next_size <= MAX_OUTPUT and retained_size + next_size <= 64 * 1024 * 1024:
                outputs.append(extra)
        except (ValueError, TypeError, SyntaxError, MemoryError):
            pass  # Inspection failure never changes the execution result.
    display_cells[cell_key(request)] = record
    emit('complete', request, outputs_json=json.dumps(outputs, ensure_ascii=True, separators=(',', ':')),
         execution_count=count, duration_ms=round((time.monotonic() - started) * 1000),
         text=readable(outputs), ok=reply.get('status') == 'ok' and not limited)
    return True


def main():
    global session
    threading.Thread(target=shutdown_watchdog, daemon=True).start()
    threading.Thread(target=reader, daemon=True).start()
    client = None
    try:
        client = start_kernel()
        emit('ready', text='Jupyter kernel ready', ok=True)
        while not stopping.is_set():
            if restarting.is_set():
                with control_lock:
                    request = restart_request
                    restarting.clear()
                client.stop_channels()
                kill_kernel()
                display_cells.clear()
                session = request['session']
                client = start_kernel()
                emit('ready', text='Jupyter kernel restarted', ok=True)
                continue
            try:
                request = requests.get(timeout=0.05)
            except queue.Empty:
                for _ in range(32):
                    try:
                        late_output(client.get_iopub_msg(timeout=0.001))
                    except queue.Empty:
                        break
                continue
            if request.get('op') == 'execute' and request.get('session') == session:
                execute(client, request)
    except ImportError as exc:
        emit('failure', text='Selected Python lacks Jupyter dependencies: ' + str(exc) +
             '\nInstall explicitly with: ' + sys.executable + ' -m pip install ipykernel jupyter_client', ok=False)
    except Exception as exc:
        emit('failure', text='Jupyter bridge failed: ' + str(exc), ok=False)
    finally:
        stopping.set()
        if client:
            client.stop_channels()
        kill_kernel()


if __name__ == '__main__':
    main()
