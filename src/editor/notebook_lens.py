"""Bounded, read-only kernel-side data lens; embedded into the private bridge."""
KERNEL_LENS_SOURCE = r'''
def _nitro_data_lens_v1():
    import sys, json, math, time
    ns = get_ipython().user_ns
    np, pd = sys.modules.get('numpy'), sys.modules.get('pandas')
    deadline = time.monotonic() + 0.075
    skipped = 0
    def credential(name):
        if type(name) is not str:
            return False
        key = name.lower().replace('_', '').replace('-', '')
        return any(word in key for word in ('password', 'passwd', 'secret', 'credential',
                   'apikey', 'privatekey', 'accesskey', 'authorization')) or key.endswith('token')
    def atom(x):
        t = type(x)
        if np is not None and t in (np.bool_, np.int8, np.int16, np.int32, np.int64,
                                   np.uint8, np.uint16, np.uint32, np.uint64,
                                   np.float16, np.float32, np.float64, np.str_, np.bytes_):
            x = x.item()
            t = type(x)
        if x is None or (pd is not None and x is pd.NA):
            return None
        if t is float:
            return x if math.isfinite(x) else None
        if t in (bool, str):
            return x[:80] if t is str else x
        if t is int:
            return x if x.bit_length() < 1024 else '<large integer>'
        return '<' + t.__name__[:40] + '>'
    def label(x):
        v = atom(x)
        return 'null' if v is None else str(v)[:80]
    def column(name, dtype, values):
        if credential(name):
            return dict(name=label(name), dtype='redacted', redacted=True, sampled=0,
                        missing=0, preview=['[redacted]'] * min(5, len(values)))
        safe = [atom(x) for x in values]
        nums = [float(x) for x in safe if type(x) in (int, float) and math.isfinite(float(x))]
        item = dict(name=label(name), dtype=str(dtype)[:40], sampled=len(safe),
                    missing=sum(x is None for x in safe), preview=[label(x) for x in values[:5]])
        if nums:
            lo, hi = min(nums), max(nums)
            mean = math.fsum(x / len(nums) for x in nums)
            bins = [0] * 12
            span = hi - lo
            for x in nums:
                fraction = ((x - lo) / span if math.isfinite(span) and span > 0
                            else (x / 2 - lo / 2) / (hi / 2 - lo / 2)) if hi > lo else 0
                bins[min(11, max(0, int(fraction * 12)))] += 1
            item.update(min=lo, max=hi, mean=mean, histogram=bins)
        return item
    objects = []
    # Capture cheap scalars before sampling datasets so an expensive table or
    # a loaded kernel cannot consume the inspection deadline before metrics.
    names = sorted((n for n in ns if type(n) is str and not n.startswith('_')
                    and n not in ('In', 'Out', 'get_ipython', 'exit', 'quit', 'open')),
                   key=lambda n: (type(ns[n]) not in (int, float, bool, str, type(None)), n))
    for name in names:
        if len(objects) >= 24 or time.monotonic() > deadline:
            skipped += 1
            continue
        v, t = ns[name], type(ns[name])
        item = dict(name=name[:80], type=t.__name__[:40], summary='', columns=[], preview=[])
        try:
            if credential(name):
                item.update(kind='redacted', summary='[redacted]', redacted=True)
            elif t in (int, float, bool, str) or v is None:
                item.update(kind='scalar', summary=label(v), number=atom(v) if t in (int, float) else None)
            elif pd is not None and t in (pd.DataFrame, pd.Series):
                item.update(kind='table', rows=len(v), summary=str(v.shape), sampled=min(1024, len(v)))
                if t is pd.Series:
                    frame = v.to_frame()
                else:
                    frame = v
                for j in range(min(6, len(frame.columns))):
                    series = frame.iloc[:1024, j]
                    item['columns'].append(column(frame.columns[j], series.dtype, list(series)))
                item['preview'] = [[c['preview'][i] if i < len(c['preview']) else ''
                                    for c in item['columns']] for i in range(min(5, len(v)))]
            elif np is not None and t is np.ndarray:
                item.update(kind='array', rows=int(v.size), summary=' × '.join(str(x) for x in v.shape), sampled=min(1024, int(v.size)))
                item['columns'] = [column('values', v.dtype, list(v.flat[:1024]))]
                item['preview'] = [[x] for x in item['columns'][0]['preview']]
            elif t in (list, tuple):
                values = v[:1024]
                item.update(kind='array', rows=len(v), summary=str(len(v)) + ' items', sampled=len(values))
                item['columns'] = [column('values', t.__name__, values)]
                item['preview'] = [[x] for x in item['columns'][0]['preview']]
            elif t is dict:
                import itertools
                entries = list(itertools.islice(v.items(), 5))
                item.update(kind='mapping', rows=len(v), summary=str(len(v)) + ' entries')
                item['columns'] = [dict(name='key', dtype='mixed'), dict(name='value', dtype='mixed')]
                item['preview'] = [[label(k), '[redacted]' if credential(k) else label(val)] for k, val in entries]
            else:
                continue
            objects.append(item)
        except Exception:
            skipped += 1
    # Put structured datasets before scalars; no imports or custom repr calls.
    objects.sort(key=lambda x: (x['kind'] == 'scalar', x['name']))
    result = json.dumps(dict(version=1, objects=objects, omitted=skipped), ensure_ascii=True, allow_nan=False, separators=(',', ':'))
    return result if len(result) <= 65536 else '{"version":1,"objects":[],"omitted":24}'
'''
