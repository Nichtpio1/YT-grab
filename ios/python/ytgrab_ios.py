"""YT Grab for iOS: the Python side.

Runs yt-dlp inside the app. iOS has no ffmpeg and cannot start other programs, so:
  * YouTube's JavaScript challenges are solved with the system JavaScriptCore (through ctypes),
  * video and audio are downloaded as separate H.264 / AAC files and joined by the Swift side
    with AVFoundation; audio stays AAC (.m4a), which iOS plays natively,
  * title, artist and cover are written with mutagen.

Every entry point takes and returns a JSON string. Progress and log lines go to the app through
the native module `_ytg` (emit / cancelled), which the app registers before starting Python.
"""
import ctypes
import json
import os
import re
import sys
import time
import traceback

try:
    import _ytg  # provided by the app (pybridge.c)
except ImportError:  # running on a computer for tests
    class _ytg:  # noqa: N801
        @staticmethod
        def emit(s):
            print('EMIT', s)

        @staticmethod
        def cancelled():
            return False

import yt_dlp
from yt_dlp.extractor.youtube.jsc._builtin.ejs import EJSBaseJCP
from yt_dlp.extractor.youtube.jsc.provider import register_preference, register_provider
from yt_dlp.postprocessor.common import PostProcessor
from yt_dlp.utils import DownloadCancelled

CFG = {'cache_dir': None}


def _emit(kind, **data):
    data['t'] = kind
    try:
        _ytg.emit(json.dumps(data))
    except Exception:
        pass


def log(msg, level='info'):
    _emit('log', level=level, msg=str(msg))


# ---------------------------------------------------------------- JavaScriptCore

class JSCError(Exception):
    pass


class _JSC:
    """Minimal ctypes binding of the JavaScriptCore C API."""

    def __init__(self):
        lib = None
        for path in ('/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore', None):
            try:
                lib = ctypes.CDLL(path)
                lib.JSGlobalContextCreate  # noqa: B018 - check the symbol exists
                break
            except (OSError, AttributeError):
                lib = None
        if lib is None:
            raise JSCError('JavaScriptCore is not available')
        p, c = ctypes.c_void_p, ctypes
        sig = {
            'JSGlobalContextCreate': (p, [p]),
            'JSGlobalContextRelease': (None, [p]),
            'JSStringCreateWithUTF8CString': (p, [c.c_char_p]),
            'JSStringRelease': (None, [p]),
            'JSEvaluateScript': (p, [p, p, p, p, c.c_int, c.POINTER(p)]),
            'JSValueToStringCopy': (p, [p, p, c.POINTER(p)]),
            'JSStringGetMaximumUTF8CStringSize': (c.c_size_t, [p]),
            'JSStringGetUTF8CString': (c.c_size_t, [p, c.c_char_p, c.c_size_t]),
        }
        for name, (res, args) in sig.items():
            fn = getattr(lib, name)
            fn.restype, fn.argtypes = res, args
        self.lib = lib

    def _to_str(self, ctx, value):
        lib = self.lib
        exc = ctypes.c_void_p()
        js = lib.JSValueToStringCopy(ctx, value, ctypes.byref(exc))
        if not js:
            return '<unprintable>'
        try:
            size = lib.JSStringGetMaximumUTF8CStringSize(js)
            buf = ctypes.create_string_buffer(size)
            lib.JSStringGetUTF8CString(js, buf, size)
            return buf.value.decode('utf-8', 'replace')
        finally:
            lib.JSStringRelease(js)

    def run(self, code):
        """Evaluates code in a fresh context and returns the string value of its last expression."""
        lib = self.lib
        ctx = lib.JSGlobalContextCreate(None)
        try:
            src = lib.JSStringCreateWithUTF8CString(code.encode('utf-8'))
            exc = ctypes.c_void_p()
            try:
                val = lib.JSEvaluateScript(ctx, src, None, None, 1, ctypes.byref(exc))
            finally:
                lib.JSStringRelease(src)
            if exc.value:
                raise JSCError(self._to_str(ctx, exc))
            return self._to_str(ctx, val)
        finally:
            lib.JSGlobalContextRelease(ctx)


_jsc = None

# JavaScriptCore has no console; collect console.log output and return it as the script's value
JS_PRELUDE = '''var __ytg_out = [];
var console = { log: function () { __ytg_out.push(Array.prototype.map.call(arguments, String).join(" ")); },
                error: function () {}, warn: function () {}, info: function () {}, debug: function () {} };
'''
JS_EPILOGUE = '\n;__ytg_out.join("\\n")'


def jsc_eval(script):
    global _jsc
    if _jsc is None:
        _jsc = _JSC()
    return _jsc.run(JS_PRELUDE + script + JS_EPILOGUE)


JS_EVAL = jsc_eval  # tests on a computer swap this for another engine


@register_provider
class JavaScriptCoreJCP(EJSBaseJCP):
    PROVIDER_NAME = 'javascriptcore'
    PROVIDER_VERSION = '1.0'
    JS_RUNTIME_NAME = 'JavaScriptCore'
    BUG_REPORT_LOCATION = 'https://github.com/Nichtpio1/YT-grab/issues'

    def is_available(self, /):
        return self._available

    def _run_js_runtime(self, stdin, /):
        started = time.time()
        try:
            out = JS_EVAL(stdin)
        except JSCError as e:
            raise self._error(f'JavaScriptCore error: {e}')
        self.logger.debug(f'JavaScriptCore solved the challenges in {time.time() - started:.1f}s')
        return out

    @staticmethod
    def _error(msg):
        from yt_dlp.extractor.youtube.jsc.provider import JsChallengeProviderError
        return JsChallengeProviderError(msg)


@register_preference(JavaScriptCoreJCP)
def _jsc_preference(provider, requests):
    return 1000


# ---------------------------------------------------------------- helpers

class _Logger:
    def __init__(self):
        self.errors = []

    def debug(self, msg):
        if msg.startswith('[debug] '):
            return
        self.info(msg)

    def info(self, msg):
        if msg.startswith('[download]') and '%' in msg:
            return  # progress lines: shown by the progress bar
        log(msg)

    def warning(self, msg):
        log(msg, 'warn')

    def error(self, msg):
        self.errors.append(msg)
        log(msg, 'err')


def _base_opts(logger):
    tools = os.path.join(CFG['cache_dir'] or '.', 'no-tools')
    os.makedirs(tools, exist_ok=True)
    return {
        'logger': logger,
        'quiet': True,
        'no_warnings': False,
        'noprogress': True,
        'js_runtimes': {},              # nothing to start on iOS; JavaScriptCore is used instead
        'ffmpeg_location': tools,       # an empty folder: yt-dlp knows there is no ffmpeg
        'cachedir': os.path.join(CFG['cache_dir'], 'yt-dlp') if CFG['cache_dir'] else False,
        'socket_timeout': 20,
        'retries': 5,
        'fragment_retries': 5,
        'extractor_retries': 3,
        'extractor_args': {'youtube': {'player_client': ['default', 'android_vr']}},
    }


def _short_error(e):
    msg = str(e)
    msg = re.sub(r'\x1b\[[0-9;]*m', '', msg)
    return msg.replace('ERROR: ', '').strip()


def _wrap(fn):
    def run(arg='{}'):
        try:
            return json.dumps(fn(json.loads(arg or '{}')))
        except DownloadCancelled:
            return json.dumps({'ok': False, 'cancelled': True, 'error': 'Cancelled'})
        except Exception as e:
            log(traceback.format_exc(), 'err')
            return json.dumps({'ok': False, 'error': _short_error(e)})
    run.__name__ = fn.__name__
    return run


# ---------------------------------------------------------------- entry points

@_wrap
def setup(cfg):
    CFG.update(cfg)
    if CFG.get('cache_dir'):
        os.makedirs(CFG['cache_dir'], exist_ok=True)
    try:
        import certifi
        os.environ.setdefault('SSL_CERT_FILE', certifi.where())
    except ImportError:
        pass
    return {'ok': True, 'yt_dlp': yt_dlp.version.__version__,
            'python': sys.version.split()[0], 'platform': sys.platform}


@_wrap
def js_selftest(_):
    """Checks that the JavaScript engine works (used by the app's self test)."""
    out = JS_EVAL('console.log(JSON.stringify({a: [1, 2].map(x => x * 2), b: ({}).c?.d ?? "ok"}))')
    return {'ok': out == '{"a":[2,4],"b":"ok"}', 'out': out}


@_wrap
def info(req):
    url = req['url'].strip()
    opts = _base_opts(_Logger())
    opts.update({'skip_download': True, 'extract_flat': 'in_playlist',
                 'noplaylist': not req.get('playlist', True)})
    with yt_dlp.YoutubeDL(opts) as ydl:
        data = ydl.extract_info(url, download=False, process=True)
    if data.get('_type') in ('playlist', 'multi_video'):
        entries = list(data.get('entries') or [])
        return {'ok': True, 'is_playlist': True, 'title': data.get('title') or 'Playlist',
                'uploader': data.get('uploader') or data.get('channel') or '',
                'count': len(entries), 'thumbnail': _jpg_thumb(data) or ''}
    heights = [f.get('height') or 0 for f in data.get('formats') or []
               if str(f.get('vcodec') or '').startswith('avc1')]
    return {'ok': True, 'is_playlist': False, 'title': data.get('title') or '',
            'uploader': data.get('uploader') or data.get('channel') or '',
            'duration': data.get('duration') or 0, 'thumbnail': _jpg_thumb(data) or '',
            'max_height': max(heights or [0])}


def _jpg_thumbs(data):
    thumbs = [t for t in data.get('thumbnails') or [] if t.get('url')]
    jpg = [t['url'] for t in thumbs if re.search(r'\.jpe?g(\?|$)', t['url'])]
    jpg.reverse()  # best first
    if data.get('thumbnail') and data['thumbnail'] not in jpg:
        jpg.append(data['thumbnail'])
    return jpg


def _jpg_thumb(data):
    urls = _jpg_thumbs(data)
    return urls[0] if urls else ''


def _direct(f):
    # plain file downloads only: HLS / DASH segments would need ffmpeg to become a normal file
    return f.get('protocol') in ('https', 'http')


def _is_audio_only(f):
    return _direct(f) and f.get('acodec') not in (None, 'none') and f.get('vcodec') in (None, 'none')


def _pick_audio(formats, small):
    aac = [f for f in formats if _is_audio_only(f)
           and (f.get('ext') == 'm4a' or str(f.get('acodec') or '').startswith('mp4a'))]
    aac = [f for f in aac if '-drc' not in str(f.get('format_id'))] or aac
    if aac:
        aac.sort(key=lambda f: f.get('abr') or f.get('tbr') or 0)
        return aac[0] if small else aac[-1]
    other = [f for f in formats if _is_audio_only(f)]
    return other[-1] if other else None


def _pick_video(formats, max_h):
    ok_h = lambda f: not max_h or (f.get('height') or 0) <= max_h  # noqa: E731
    formats = [f for f in formats if _direct(f)]
    vids = [f for f in formats if f.get('acodec') in (None, 'none') and f.get('vcodec') not in (None, 'none')
            and str(f.get('vcodec')).startswith('avc1') and f.get('ext') == 'mp4']
    if vids:
        fitting = [f for f in vids if ok_h(f)] or [min(vids, key=lambda f: f.get('height') or 0)]
        fitting.sort(key=lambda f: ((f.get('height') or 0), (f.get('fps') or 0), (f.get('tbr') or 0)))
        return fitting[-1], True
    muxed = [f for f in formats if f.get('acodec') not in (None, 'none')
             and f.get('vcodec') not in (None, 'none') and f.get('ext') == 'mp4']
    if muxed:
        fitting = [f for f in muxed if ok_h(f)] or muxed
        fitting.sort(key=lambda f: (f.get('height') or 0))
        return fitting[-1], False
    return None, False


def _format_selector(mode, max_h, small_audio):
    def select(ctx):
        formats = ctx.get('formats') or []
        if mode == 'audio':
            a = _pick_audio(formats, small_audio)
            if not a:
                raise yt_dlp.utils.ExtractorError('No audio format found', expected=True)
            yield a
            return
        v, needs_audio = _pick_video(formats, max_h)
        if not v:
            raise yt_dlp.utils.ExtractorError('No MP4 video format found', expected=True)
        yield v
        if needs_audio:
            a = _pick_audio(formats, False)
            if a:
                yield a
    return select


class _CollectPP(PostProcessor):
    def __init__(self, ydl, store):
        super().__init__(ydl)
        self.store = store

    def run(self, info):
        path = info.get('filepath') or info.get('_filename')
        vid = info.get('id')
        item = self.store['items'].setdefault(vid, {
            'id': vid,
            'title': info.get('title') or vid,
            'uploader': info.get('uploader') or info.get('channel') or info.get('artist') or '',
            'index': info.get('playlist_index') or 0,
            'duration': info.get('duration') or 0,
            'thumb_urls': _jpg_thumbs(info)[:6],
        })
        if info.get('playlist_title') and not self.store.get('playlist_title'):
            self.store['playlist_title'] = info['playlist_title']
        kind = 'audio' if info.get('vcodec') in (None, 'none') else 'video'
        item[kind] = path
        return [], info


@_wrap
def download(req):
    """Downloads into req['workdir']. Joining, tagging and moving is done by the app afterwards."""
    url = req['url'].strip()
    mode = req.get('mode', 'video')
    workdir = req['workdir']
    os.makedirs(workdir, exist_ok=True)
    logger = _Logger()
    store = {'items': {}, 'playlist_title': None}
    state = {'pos': '', 'last': 0.0}

    def hook(d):
        if _ytg.cancelled():
            raise DownloadCancelled('Cancelled')
        now = time.time()
        if d['status'] == 'downloading' and now - state['last'] < 0.25:
            return
        state['last'] = now
        info_dict = d.get('info_dict') or {}
        title = info_dict.get('title') or ''
        idx, n = info_dict.get('playlist_index'), info_dict.get('n_entries') or info_dict.get('playlist_count')
        pos = f'{idx} of {n}' if idx and n else ''
        part = 'audio' if info_dict.get('vcodec') in (None, 'none') else 'video'
        if mode == 'video' and info_dict.get('acodec') in (None, 'none'):
            part = 'video'
        if d['status'] == 'downloading':
            total = d.get('total_bytes') or d.get('total_bytes_estimate') or 0
            done = d.get('downloaded_bytes') or 0
            pct = done / total * 100 if total else -1
            bits = [f'{_fmt_bytes(done)} of {_fmt_bytes(total)}' if total else _fmt_bytes(done)]
            if d.get('speed'):
                bits.append(f'{_fmt_bytes(d["speed"])}/s')
            if d.get('eta') is not None:
                bits.append(f'{int(d["eta"]) // 60}:{int(d["eta"]) % 60:02d} left')
            if mode == 'video':
                bits.insert(0, 'Audio' if part == 'audio' else 'Video')
            _emit('progress', pct=pct, text=' · '.join(bits), title=title, pos=pos)
        elif d['status'] == 'finished':
            _emit('progress', pct=100, text='Downloaded', title=title, pos=pos)

    opts = _base_opts(logger)
    opts.update({
        'format': _format_selector(mode, req.get('max_height') or 0, bool(req.get('small_audio'))),
        'outtmpl': {'default': '%(title).120B [%(id)s].f%(format_id)s.%(ext)s'},
        'paths': {'home': workdir, 'temp': workdir},
        'noplaylist': not req.get('playlist', False),
        'ignoreerrors': 'only_download' if req.get('playlist') else False,
        'progress_hooks': [hook],
        'overwrites': True,
        'continuedl': True,
    })
    if req.get('playlist_items'):
        opts['playlist_items'] = req['playlist_items']
    with yt_dlp.YoutubeDL(opts) as ydl:
        ydl.add_post_processor(_CollectPP(ydl, store), when='after_move')
        _emit('progress', pct=-1, text='Looking up the link…', title='', pos='')
        data = ydl.extract_info(url, download=True)
        if data and data.get('_type') == 'playlist' and not store['playlist_title']:
            store['playlist_title'] = data.get('title')
        items = sorted(store['items'].values(), key=lambda i: i['index'])
        if req.get('embed_meta', True):
            for item in items:
                if _ytg.cancelled():
                    raise DownloadCancelled('Cancelled')
                item['thumb'] = _fetch_thumb(ydl, item, workdir)
    good = [i for i in items if i.get('video') or i.get('audio')]
    if not good:
        err = logger.errors[-1] if logger.errors else 'Nothing was downloaded'
        return {'ok': False, 'error': _short_error(err)}
    return {'ok': True, 'items': good, 'playlist_title': store['playlist_title'] or '',
            'failed': len(logger.errors)}


def _fetch_thumb(ydl, item, workdir):
    path = os.path.join(workdir, f'{item["id"]}.cover.jpg')
    for url in item.pop('thumb_urls', None) or []:
        try:
            with ydl.urlopen(url) as r:
                data = r.read()
        except Exception:
            continue
        if data[:3] == b'\xff\xd8\xff' or data[:8] == b'\x89PNG\r\n\x1a\n':
            with open(path, 'wb') as f:
                f.write(data)
            return path
    log('No cover image found', 'warn')
    return ''


@_wrap
def tag(req):
    """Writes title / artist / album / cover into an .m4a or .mp4 file."""
    from mutagen.mp4 import MP4, MP4Cover
    f = MP4(req['path'])
    if f.tags is None:
        f.add_tags()
    t = f.tags
    if req.get('title'):
        t['\xa9nam'] = [req['title']]
    if req.get('artist'):
        t['\xa9ART'] = [req['artist']]
    if req.get('album'):
        t['\xa9alb'] = [req['album']]
    if req.get('track'):
        t['trkn'] = [(int(req['track']), int(req.get('tracks') or 0))]
    thumb = req.get('thumb')
    if thumb and os.path.exists(thumb):
        with open(thumb, 'rb') as fh:
            data = fh.read()
        kind = MP4Cover.FORMAT_PNG if data[:4] == b'\x89PNG' else MP4Cover.FORMAT_JPEG
        t['covr'] = [MP4Cover(data, imageformat=kind)]
    f.save()
    return {'ok': True}


def _fmt_bytes(n):
    n = float(n or 0)
    for unit in ('B', 'KB', 'MB', 'GB'):
        if n < 1024 or unit == 'GB':
            return f'{n:.0f} {unit}' if unit in ('B', 'KB') else f'{n:.1f} {unit}'
        n /= 1024
