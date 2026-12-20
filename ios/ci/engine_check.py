"""macOS check of the iOS engine with the real JavaScriptCore (via ctypes), like on the iPhone.
Usage: python3 engine_check.py <ios/python dir> <work dir>"""
import json
import os
import sys
import time

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]
os.makedirs(work, exist_ok=True)
import ytgrab_ios as y  # noqa: E402

events = []
y._ytg.emit = staticmethod(lambda s: events.append(json.loads(s)))
failures = 0


def call(fn, **kw):
    t = time.time()
    r = json.loads(fn(json.dumps(kw)))
    print(f'{fn.__name__} ({time.time() - t:.1f}s): {json.dumps(r)[:300]}', flush=True)
    return r


def expect(name, cond, soft=False):
    global failures
    print(('PASS ' if cond else ('WARN ' if soft else 'FAIL ')) + name, flush=True)
    if not cond and not soft:
        failures += 1


expect('setup', call(y.setup, cache_dir=os.path.join(work, 'cache'))['ok'])
st = call(y.js_selftest)
expect('JavaScriptCore runs modern JS', st.get('ok'))
r = call(y.download, url='https://www.youtube.com/watch?v=jNQXAC9IVRw', mode='audio', workdir=os.path.join(work, 'dl'))
solved = any('Solving JS challenges using JavaScriptCore' in e.get('msg', '') for e in events)
blocked = 'bot' in (r.get('error') or '').lower()
expect('YouTube challenge solved with JavaScriptCore', solved, soft=blocked)
expect('audio download (soft: runner IPs are often blocked by YouTube)', r.get('ok'), soft=True)
for e in events:
    if e.get('t') == 'log' and e.get('level') != 'info':
        print('   log:', e['msg'][:300])
print('ALL PASSED' if failures == 0 else f'{failures} FAILED')
sys.exit(1 if failures else 0)
