"""Black-box helpers. Refuse to start without a disposable Linux sandbox."""
import base64, collections, errno, fcntl, hashlib, http.server, json, os, pathlib, pty, select, signal
import re, shutil, socket, struct, subprocess, termios, threading, time, traceback, unicodedata, zlib

P = pathlib.Path
project, records = P('/tmp/project'), P('/tmp/records')
exe = '/tmp/bin/hanu'


def setup():
    # An `assert __debug__` alone would itself be stripped by python -O.
    if not __debug__:
        raise AssertionError('M3 requires Python assertions')
    assert os.getpid() == 1, 'M3 must be PID 1'
    assert P('/root').is_mount(), '/root not masked'
    assert any(line.split()[4] == '/tmp' for line in P('/proc/self/mountinfo').read_text().splitlines())
    assert not any(k.startswith('HC_') for k in os.environ)
    assert 'HOME' in os.environ
    assert all(v.startswith('/tmp/') and P('/tmp') in P(v).resolve().parents
               for k, v in os.environ.items() if k.startswith('XDG_') or k == 'HOME')
    assert not any(p.is_socket() for p in P('/tmp').rglob('*'))
    assert sorted(os.listdir('/sys/class/net')) == ['lo'], 'expected only loopback'
    assert (int(P('/sys/class/net/lo/flags').read_text(), 16) & 1) == 1, 'loopback down'
    user = P(os.environ['XDG_CONFIG_HOME']) / 'hanu'
    user.mkdir(parents=True, exist_ok=True)
    (user / 'config.json').write_text('{}')  # Without one, a plain start opens setup.
    records.mkdir(); (project / '.hanu').mkdir(); os.environ['HANU_API_KEY'] = 'fixture-only'
    print('PID 1; /root masked; /tmp mounted, sockets initially empty; only lo UP', flush=True)


def write_png(path):
    # A 2x2 red/blue pixel pair for both the hc and Kitty paths.
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))
    path.write_bytes(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 2, 2, 8, 2, 0, 0, 0))
                     + chunk(b'IDAT', zlib.compress(b'\0' + b'\xff\0\0' * 2 + b'\0' + b'\0\0\xff' * 2)) + chunk(b'IEND', b''))


def dump(name, obj):
    (records / name).write_text(json.dumps(obj, ensure_ascii=False, indent=2) + '\n')


def wait(fn, description, timeout=10):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if result := fn(): return result
        time.sleep(.015)
    raise AssertionError('timeout: ' + description)


def answer(text): return {'type':'message','content':[{'type':'output_text','text':text}]}
def tool(id, command, timeout=60): return {'type':'function_call','name':'bash','id':'i_'+id,'call_id':id,'arguments':json.dumps({'command':command,'timeout_s':timeout})}
def complete(id, *items): return {'type':'response.completed','response':{'id':id,'status':'completed','usage':{'input_tokens':10,'input_tokens_details':{'cached_tokens':4},'output_tokens':3},'output':items}}
def users(b): return [x['content'] for x in b['input'] if x.get('role')=='user']
def outputs(b): return [x for x in b['input'] if x.get('type')=='function_call_output']


Reject = collections.namedtuple('Reject', 'status body retry_after location', defaults=[None, None])


class Gateway(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *args): pass
    def guard(self):
        if self.path == '/v1/messages' or self.path.startswith('/v1/models'):
            assert 'Authorization' not in self.headers and 'Upgrade' not in self.headers
            assert self.headers.get_all('x-api-key') == ['fixture-only']
            assert self.headers.get_all('anthropic-version') == ['2023-06-01']
            assert self.headers['User-Agent'].startswith('hanu/') and self.headers['X-Test'] == 'fixture-extra'
            assert self.headers['Content-Type'] == 'application/json'
            if self.path.startswith('/v1/models'):
                assert self.command == 'GET' and self.headers['Accept'] == 'application/json'
            else:
                assert self.command == 'POST' and self.headers['Accept'] == 'text/event-stream'
            return
        assert 'x-api-key' not in self.headers and 'anthropic-version' not in self.headers
        assert self.headers.get_all('Authorization') == ['Bearer fixture-only']
        if self.path == '/v1/chat/completions':
            assert self.command == 'POST' and 'Upgrade' not in self.headers
            assert self.headers['Content-Type'] == 'application/json' and self.headers['Accept'] == 'text/event-stream'
        else:
            assert self.path == '/v1/responses', (self.command, self.headers['Host'], self.path)
    def http(self, status, obj, retry_after=None, location=None):
        data = json.dumps(obj).encode()
        # A definitive rejection only includes its excerpt if the complete
        # body is buffered with the headers. Emit both in one write.
        headers = [f'HTTP/1.1 {status} {self.responses.get(status, ("Error",))[0]}',
                   'Content-Type: application/json', f'Content-Length: {len(data)}', 'Connection: close']
        if location is not None:
            headers.append(f'Location: {location}')
        if retry_after is not None:
            headers.append(f'Retry-After: {retry_after}')
        self.wfile.write(('\r\n'.join(headers) + '\r\n\r\n').encode() + data)
        self.close_connection = True
    @staticmethod
    def frame(op, data, fin=True):
        n = len(data); ln = bytes([n]) if n < 126 else b'\x7e'+struct.pack('!H',n) if n<65536 else b'\x7f'+struct.pack('!Q',n)
        return bytes([op | (128 if fin else 0)]) + ln + data
    def readframe(self):
        lead = self.rfile.read(2)
        if not lead: return 8,b''
        op,n=lead; assert op & 128 and n & 128; n &= 127
        if n==126: n=struct.unpack('!H',self.rfile.read(2))[0]
        if n==127: n=struct.unpack('!Q',self.rfile.read(8))[0]
        assert n<=16*1024*1024
        mask=self.rfile.read(4); data=self.rfile.read(n); assert len(data)==n
        return op&15,bytes(v^mask[i%4] for i,v in enumerate(data))
    def exchange(self, body, ws, conn):
        env=self.server.env
        chat = self.path == '/v1/chat/completions'
        if self.path == '/v1/messages' and 'tools' not in body:
            assert body['max_tokens'] == 1
        elif chat:
            tool, = body['tools']
            assert tool['type'] == 'function' and tool['function']['name'] == 'bash'
        else:
            tool, = body['tools']
            assert tool['name'] == 'bash'
        assert body.get('type')=='response.create' if ws else body['stream'] is True
        env.wires.append((conn,body)); env.record({'frame' if ws else 'POST':body,'conn':conn,'at':time.monotonic()})
        reply = env.reply(body, len(env.wires), conn)
        if isinstance(reply, Reject):
            assert not ws
            return self.http(*reply)
        events, drop = reply
        if not ws:
            self.send_response(200); self.send_header('Content-Type','text/event-stream'); self.send_header('Transfer-Encoding','chunked'); self.end_headers()
        for e in events:
            raw = e.encode() if isinstance(e, str) else json.dumps(e, separators=(',', ':')).encode()
            env.record({'event':e,'conn':conn})
            if ws: self.wfile.write(self.frame(1,raw[:10],False)+self.frame(0,raw[10:]))
            else:
                name = e['type'] if self.path == '/v1/messages' else 'message' if chat else None
                event = (f'event: {name}\r\n'.encode() if name else b'') + b'data: ' + raw + b'\r\n\r\n'
                for i in range(0,len(event),73):
                    chunk=event[i:i+73];self.wfile.write(f'{len(chunk):x}\r\n'.encode()+chunk+b'\r\n')
        if drop:
            self.close_connection=True; self.connection.shutdown(socket.SHUT_RDWR)
        elif not ws: self.wfile.write(b'0\r\n\r\n')
        return not drop
    def do_GET(self):
        env=self.server.env
        conn=None
        try:
            self.guard();env.gets+=1;conn=env.gets
            if self.path.split('?')[0] == '/v1/models': return self.http(200, env.catalog)
            if self.path.startswith('/v1/models/'):
                model, = [m for m in env.catalog['data'] if self.path == '/v1/models/' + m['id']]
                return self.http(200, model)
            status,err=env.handshake(conn)
            env.record({'upgrade':conn,'status':status,'code':err,'at':time.monotonic()})
            if status!=101: return self.http(status,{'error':{'code':err}})
            key=self.headers['Sec-WebSocket-Key']; self.send_response(101); self.send_header('Upgrade','websocket'); self.send_header('Connection','Upgrade'); self.send_header('Sec-WebSocket-Accept',base64.b64encode(hashlib.sha1((key+'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()); self.end_headers(); self.close_connection=True
            while True:
                op,b=self.readframe()
                if op==8: return
                if op==9: self.wfile.write(self.frame(10,b));continue
                assert op==1
                if not self.exchange(json.loads(b),True,conn):return
        except (ConnectionResetError,BrokenPipeError):pass
        except Exception:env.errors.append(traceback.format_exc())
        finally:
            if conn is not None:env.record({'closed':conn,'at':time.monotonic()})
    def do_POST(self):
        env=self.server.env
        try:
            self.guard(); env.posts+=1
            raw = self.rfile.read(int(self.headers['Content-Length']))
            if hasattr(env, 'raw_posts'):
                env.raw_posts.append(raw)
            self.exchange(json.loads(raw), False, -env.posts)
        except (ConnectionResetError,BrokenPipeError):pass
        except Exception:env.errors.append(traceback.format_exc())


class Lab:
    def __init__(self,name, reply, *, mode='ws', handshake=lambda n:(101,None), retry=None, background=None):
        self.name=name; self.reply=reply; self.handshake=handshake; self.wires=[]; self.gets=0; self.posts=0; self.errors=[]
        self.log=(records/(name+'-wire.jsonl')).open('w',buffering=1); self.lock=threading.Lock()
        self.srv=http.server.ThreadingHTTPServer(('127.0.0.1',0),Gateway); self.srv.env=self
        self.srv.daemon_threads=False  # server_close joins handlers before their wire log closes
        self.thread=threading.Thread(target=self.srv.serve_forever,daemon=True);self.thread.start()
        user=P(os.environ['XDG_CONFIG_HOME'])/'hanu';user.mkdir(parents=True,exist_ok=True)
        self.base_url = f'http://127.0.0.1:{self.srv.server_port}/v1'
        (user/'config.json').write_text(json.dumps({'base_url':self.base_url}))
        policy = {'max_attempts': 4, 'initial_delay_ms': 0, 'max_delay_ms': 2000, 'jitter': False, **(retry or {})}
        cfg = {'model':'fixture','transport':mode,'retry':policy}
        if background is not None: cfg['background'] = background
        (project/'.hanu/config.json').write_text(json.dumps(cfg))
    def record(self, obj):
        with self.lock: self.log.write(json.dumps(obj,ensure_ascii=False)+'\n')
    def __enter__(self):return self
    def __exit__(self,*exc):
        try:
            self.srv.shutdown();self.srv.server_close();self.thread.join()
        finally:
            self.log.close()
        assert not self.errors,self.errors
    def cli(self,*args,code=0,timeout=15):
        res=subprocess.run([exe,*args],cwd=project,stdin=subprocess.DEVNULL,capture_output=True,text=True,timeout=timeout)
        self.record({'argv':args,'rc':res.returncode,'stdout':res.stdout,'stderr':res.stderr}); assert res.returncode==code,(res.returncode,res.stderr[-1500:]);return [json.loads(l) for l in res.stdout.splitlines()]
    def snapshot(self,sd,name):
        meta=json.loads((sd/'meta.json').read_text());ctx=(sd/'working/context.jsonl').read_text();hist=self.cli('session', 'log',sd.name)
        dump(self.name+'-'+name+'.json',{'meta':meta,'context':ctx,'lineage':hist});return meta,ctx,hist


def locate(sid=None):
    matches=list((P(os.environ.get('XDG_DATA_HOME','/tmp/data'))/'hanu/sessions').glob('*/'+(sid or '*')+'/meta.json'));assert len(matches)==1,matches;return matches[0].parent


def click(rows, y, label):
    """One-based SGR press and release on the first cell of a painted label."""
    x = sum(map(_width, rows[y][:rows[y].index(label)]))
    report = f'\x1b[<0;{x + 1};{y + 1}'.encode()
    return report + b'M' + report + b'm'


def _width(ch):
    if unicodedata.combining(ch) or unicodedata.category(ch) in ('Mn', 'Me', 'Cf'):
        return 0
    return 2 if unicodedata.east_asian_width(ch) in ('W', 'F') else 1


QUERY = b'\x1b]11;?\x1b\\'  # what colour is the background?


class Screen:
    """A small VT model (no reflow, no scroll regions) fed with raw PTY bytes.

    history() is the commit-once oracle: count committed rows there, never repeated bytes in the raw stream.
    """
    def __init__(self, rows, cols):
        self.rows, self.cols = rows, cols
        self.grid = self._blank(rows)
        self.y = self.x = 0
        self.wrap = False  # DECAWM: the last column was written; the next glyph wraps first
        self.saved = (0, 0)
        self.primary = None  # (grid, y, x, wrap, saved) while the alternate grid is active
        self.scrollback, self.replies = [], []
        self.ops = collections.Counter()
        self.syncs, self.syncing = 0, False
        self.cursor_visible = True
        self.mouse_modes = set()
        self.focus_reports = False
        self.erased = 0  # syncs completed before the latest ED (ops['ED'] counts every ED)
        self.tail = b''
        self.background = None  # the reply to OSC 11; None stays silent

    def _blank(self, n):
        return [[' '] * self.cols for _ in range(n)]

    def lines(self):
        return [''.join(row).rstrip() for row in self.grid]

    def history(self):
        return self.scrollback + self.lines()

    def feed(self, data):
        buf, i = self.tail + data, 0
        while i < len(buf):
            c = buf[i]
            if c == 0x1b:
                j = self._escape(buf, i)
                if j is None:
                    break
                i = j
            elif c < 0x20 or c == 0x7f:
                self._control(c)
                i += 1
            else:
                size = 1 if c < 0xc0 else 2 if c < 0xe0 else 3 if c < 0xf0 else 4
                if i + size > len(buf):
                    break
                for ch in buf[i:i + size].decode('utf-8', 'replace'):
                    self._put(ch)
                i += size
        self.tail = buf[i:]

    def _escape(self, buf, i):
        if i + 1 >= len(buf):
            return None
        k = buf[i + 1]
        if k == 0x5b:  # CSI
            j = i + 2
            while j < len(buf) and not 0x40 <= buf[j] <= 0x7e:
                j += 1
            if j >= len(buf):
                return None
            self._csi(buf[i + 2:j].decode('latin-1'), chr(buf[j]))
            return j + 1
        if k in b']_P^X':  # OSC, APC, DCS, PM, SOS: skip to BEL or ST
            for j in range(i + 2, len(buf)):
                if buf[j] == 7:
                    return j + 1
                if buf[j] == 0x1b:
                    if j + 1 >= len(buf):
                        return None
                    if self.background and buf[i:j + 2] == QUERY:
                        self.replies.append(self.background)
                    return j + 2 if buf[j + 1] == 0x5c else j
            return None
        if k in b'()*+#%':
            return i + 3 if i + 2 < len(buf) else None
        if k == 0x37:
            self.saved = (self.y, self.x)
        elif k == 0x38:
            self.y, self.x = self.saved
            self.wrap = False
        elif k == 0x4d:
            self._reverse_index()
        elif k == 0x44:
            self._index()
        elif k == 0x45:
            self.x = 0
            self._index()
        else:
            self.ops['ESC ' + chr(k)] += 1
        return i + 2

    def _control(self, c):
        if c == 0x0d:
            self.x, self.wrap = 0, False
        elif c in (0x0a, 0x0b, 0x0c):
            self._index()
        elif c == 0x08:
            self.x, self.wrap = max(0, self.x - 1), False
        elif c == 0x09:
            self.x, self.wrap = min(self.cols - 1, (self.x // 8 + 1) * 8), False

    def _index(self):
        self.wrap = False
        if self.y < self.rows - 1:
            self.y += 1
            return
        top = self.grid.pop(0)
        if self.primary is None:
            self.scrollback.append(''.join(top).rstrip())
        self.grid.append([' '] * self.cols)

    def _reverse_index(self):
        self.ops['RI'] += 1
        self.wrap = False
        if self.y > 0:
            self.y -= 1
        else:
            self.grid.pop()
            self.grid.insert(0, [' '] * self.cols)

    def _clear(self, y, a, b):
        row = self.grid[y]
        if 0 < a < self.cols and row[a] == '':
            row[a - 1] = ' '
        if b < self.cols and row[b] == '':
            row[b] = ' '
        row[a:b] = [' '] * (b - a)

    def _put(self, ch):
        w = _width(ch)
        row = self.grid[self.y]
        if w == 0:
            x = self.x if self.wrap else self.x - 1
            if x > 0 and row[x] == '':
                x -= 1
            if x >= 0:
                row[x] += ch
            return
        if self.wrap or (w == 2 and self.x == self.cols - 1):
            self.x = 0
            self._index()
            row = self.grid[self.y]
        self._clear(self.y, self.x, min(self.cols, self.x + w))
        row[self.x] = ch
        if w == 2:
            row[self.x + 1] = ''
        self.x += w
        if self.x >= self.cols:
            self.x, self.wrap = self.cols - 1, True

    def _csi(self, body, final):
        prefix = body[:1] if body[:1] in ('<', '=', '>', '?') else ''
        params = body[len(prefix):]
        if params.rstrip(' !"#$%&\'()*+,-./') != params:
            return  # intermediates: DECRQM, DECSCUSR and friends
        args = [int(p) if p.isdigit() else 0 for p in params.split(';')] if params else []
        def arg(n, default=1):
            return args[n] if len(args) > n and args[n] else default
        if prefix == '?' and final in 'hl':
            for mode in args:
                self._mode(mode, final == 'h')
            return
        if prefix:
            return  # kitty keyboard, XTVERSION, DECXCPR and other queries
        if final not in 'mn':
            self.wrap = False  # SGR and reports keep a pending wrap
        if final == 'A':
            self.ops['CUU'] += 1
            self.y = max(0, self.y - arg(0))
        elif final == 'B':
            self.y = min(self.rows - 1, self.y + arg(0))
        elif final == 'C':
            self.x = min(self.cols - 1, self.x + arg(0))
        elif final == 'D':
            self.x = max(0, self.x - arg(0))
        elif final in 'Hf':
            self.y, self.x = min(self.rows, arg(0)) - 1, min(self.cols, arg(1)) - 1
        elif final == 'G':
            self.x = min(self.cols, arg(0)) - 1
        elif final == 'd':
            self.y = min(self.rows, arg(0)) - 1
        elif final == 'J':
            n = arg(0, 0)
            self.ops[f'ED{n}'] += 1
            self.ops['ED'] += 1
            self.erased = self.syncs
            if n == 3:
                self.scrollback = []
                return
            first, last = (self.y + 1, self.rows) if n == 0 else (0, self.y) if n == 1 else (0, self.rows)
            for y in range(first, last):
                self._clear(y, 0, self.cols)
            if n == 0:
                self._clear(self.y, self.x, self.cols)
            elif n == 1:
                self._clear(self.y, 0, self.x + 1)
        elif final == 'K':
            n = arg(0, 0)
            self._clear(self.y, *((self.x, self.cols), (0, self.x + 1), (0, self.cols))[min(n, 2)])
        elif final == 'X':
            self._clear(self.y, self.x, min(self.cols, self.x + arg(0)))
        elif final == 'n':
            if arg(0, 0) == 6:
                self.replies.append(f'\x1b[{self.y + 1};{self.x + 1}R'.encode())
        elif final == 's':
            self.saved = (self.y, self.x)
        elif final == 'u':
            self.y, self.x = self.saved
        elif final != 'm':
            self.ops['CSI ' + final] += 1  # unmodelled, e.g. DECSTBM 'r'

    def _mode(self, mode, on):
        if mode == 25:
            self.cursor_visible = on
        elif mode == 1004:
            self.focus_reports = on
        elif mode in (1000, 1002, 1003, 1006, 1016):
            (self.mouse_modes.add if on else self.mouse_modes.discard)(mode)
        elif mode == 2026:
            self.syncs += self.syncing and not on
            self.syncing = on
        elif mode == 1049 and on and self.primary is None:
            self.primary = (self.grid, self.y, self.x, self.wrap, self.saved)
            self.grid = self._blank(self.rows)
        elif mode == 1049 and not on and self.primary is not None:
            self.grid, self.y, self.x, self.wrap, self.saved = self.primary
            self.primary = None
        elif mode == 1049 and not on:
            self.y, self.x = self.saved  # as xterm and tmux do

    def resize(self, rows, cols):
        def fit(grid, y, keep):
            if y >= rows:
                if keep:
                    self.scrollback += [''.join(row).rstrip() for row in grid[:y - rows + 1]]
                del grid[:y - rows + 1]
                y = rows - 1
            del grid[rows:]
            grid += [[' '] * cols for _ in range(rows - len(grid))]
            for row in grid:
                if len(row) > cols:
                    cut = row[cols] == ''
                    del row[cols:]
                    if cut:
                        row[-1] = ' '
                row += [' '] * (cols - len(row))
            return y
        clamp = lambda yx: (min(yx[0], rows - 1), min(yx[1], cols - 1))
        self.y = fit(self.grid, self.y, self.primary is None)
        if self.primary is not None:
            grid, y, x, wrap, saved = self.primary
            self.primary = (grid, *clamp((fit(grid, y, True), x)), False, clamp(saved))
        self.rows, self.cols = rows, cols
        self.y, self.x = clamp((self.y, self.x))
        self.saved, self.wrap = clamp(self.saved), False


# The exit line of an unsaved session in each language.
unsaved = [s.encode() for s in ('Hanu session not saved:', '未儲存工作階段：', '未保存会话：')]


def exit_line(raw):
    """The command that resumes the session, or the note that it has no messages."""
    return re.search(b'hanu --resume |Hanu session not saved:', raw)


class Terminal:
    """Hanu on a PTY. With shell=True an interactive bash starts it as a job in its own
    process group, and pid is the shell's."""
    prompt = b'M3-SHELL$ '

    def __init__(self, name, args=(), shell=False, *, nofile=None, sentinel=None, ready=None, background=None, silent=False):
        self.raw = bytearray()
        self.miss_caret = False
        self.silent = silent  # answers nothing: the test writes the replies
        self.screen = Screen(32, 110)
        self.screen.background = background
        self.exited = self.closed = False
        self.shell = shell
        self.log = (records / (name + '.pty')).open('wb')
        try:
            self.pid, self.fd = pty.fork()
        except BaseException:
            self.log.close()
            raise
        if self.pid == 0:
            try:
                if nofile:
                    import resource
                    resource.setrlimit(resource.RLIMIT_NOFILE, nofile)
                os.chdir(project)
                fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack('HHHH', 32, 110, 0, 0))
                if sentinel:
                    os.write(1, sentinel + b'\n')
                if shell:
                    os.environ['PS1'] = self.prompt.decode()
                    os.execv(shutil.which('bash'), ['bash', '--norc', '--noprofile', *(['--noediting'] if sentinel else []), '-i'])
                os.execv(exe, ['hanu', *args])
            finally:
                os._exit(127)
        try:
            if shell:
                self.until(0, [self.prompt])
                os.write(self.fd, ' '.join([exe, *args]).encode() + b'\r')
            self.until(0, [ready or self.osc('idle')])
            self.pump(.08)
        except BaseException:
            self._close()
            raise

    @staticmethod
    def osc(state):return b'\x1b]7501;state='+state.encode()+b':app=hanu'

    def pump(self, t):
        if self.closed or not select.select([self.fd], [], [], t)[0]:
            return
        try:
            block = os.read(self.fd, 65536)
        except OSError as err:
            if err.errno != errno.EIO:
                raise
            block = b''  # A closed slave can report EIO instead of EOF.
        if not block:
            self.closed = True
            return
        self.raw.extend(block)
        self.log.write(block)
        self.log.flush()
        # Follow resizes made by any caller, including direct TIOCSWINSZ.
        rows, cols = struct.unpack('HHHH', fcntl.ioctl(self.fd, termios.TIOCGWINSZ, b'\0' * 8))[:2]
        if (rows, cols) != (self.screen.rows, self.screen.cols):
            self.screen.resize(rows, cols)
        self.screen.feed(block)
        while self.screen.replies:
            reply = self.screen.replies.pop(0)
            if self.silent:
                pass
            elif self.miss_caret:
                self.miss_caret = False
            else:
                os.write(self.fd, reply)

    def resize(self, rows, cols):
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack('HHHH', rows, cols, 0, 0))
        self.screen.resize(rows, cols)

    def repaint(self, rows, cols, accept, seconds=10):
        """Resize, then return (raw text since the resize, screen lines) once accept(lines) holds.

        On the alternate screen vaxis answers a resize with an erase and a full repaint. On the
        primary screen a width change or a shorter screen erases the screen and the scrollback
        and prints the transcript again; a taller screen first asks for the caret (CSI 6n), then
        repaints every cell without erasing. Read the screen only at a frame boundary after
        either, so a diff queued before SIGWINCH cannot pass as the repaint.
        """
        at, erases = len(self.raw), self.screen.ops['ED']
        self.resize(rows, cols)
        end = time.monotonic() + seconds
        def settled(s):
            if s.ops['ED'] > erases and s.syncs > s.erased: return True
            asked = self.raw.find(b'\x1b[6n', at)
            return asked >= 0 and self.raw.find(b'\x1b[?2026l', asked) >= 0
        while True:
            s = self.screen
            if settled(s) and not s.syncing and accept(lines := s.lines()):
                stop = self.raw.rindex(b'\x1b[?2026l', max(0, at - 7)) + 8
                return bytes(self.raw[at:stop]).decode(errors='replace'), lines
            if self.closed or time.monotonic() >= end:
                raise AssertionError(('missing repaint', rows, cols, s.lines()))
            self.pump(.05)

    def panel_sizes(self, marker):
        for rows, cols in ((36, 120), (36, 60), (12, 60), (32, 60)):
            raw, lines = self.repaint(rows, cols, lambda lines: marker in '\n'.join(lines))
            assert self.screen.primary is not None and '\x1b[3J' not in raw, lines

    def chat_return(self, marker, draft=''):
        def restored():
            self.pump(.04)
            s = self.screen
            return (s.primary is None and not s.syncing and marker in '\n'.join(s.history())
                    and s.lines()[s.y].startswith('❯ ' + (draft or 'Message Hanu')))
        wait(restored, 'return to primary composer')
        s = self.screen
        assert s.x == 2 + len(draft), (s.y, s.x, s.lines())
        assert '\n'.join(s.history()).count(marker) == 1, s.history()
        assert self.raw.count(b'\x1b[?1002;1003;1004;1006h') == self.raw.count(b'\x1b[?1002;1003;1004;1006;1016l') > 0
        assert not s.mouse_modes, s.mouse_modes  # /resume captures on the primary screen until it closes

    def until(self, start, needles, seconds=12):
        end = time.monotonic() + seconds
        while not any(self.raw.find(n, start) >= 0 for n in needles):
            if self.closed or time.monotonic() >= end:
                raise AssertionError(('PTY closed' if self.closed else 'PTY timeout', needles, bytes(self.raw[-850:])))
            self.pump(.05)

    def submit(self,text,end='done',timeout=12):
        at=len(self.raw);os.write(self.fd,b'\x1b[200~'+text.encode()+b'\x1b[201~\r');
        if end:self.until(at,[self.osc(s) for s in ([end] if isinstance(end,str) else end)],timeout)
        return at

    def _close(self):
        if self.log.closed:
            return
        try:
            if not self.exited:
                try:
                    os.kill(self.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                os.waitpid(self.pid, 0)
                self.exited = True
        finally:
            try:
                os.close(self.fd)
            finally:
                self.log.close()

    def exit(self):
        if self.exited:
            return
        try:
            at = len(self.raw)
            os.write(self.fd, b'\x03\x03')
            self.until(at, [b'hanu --resume ', *unsaved])
            if self.shell:
                # The shell exits with Hanu's status.
                self.until(at, [self.prompt])
                os.write(self.fd, b'exit\r')
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                pid, status = os.waitpid(self.pid, os.WNOHANG)
                if pid:
                    self.exited = True
                    assert os.waitstatus_to_exitcode(status) == 0, status
                    return
                time.sleep(.015)
            raise AssertionError('PTY exit timeout')
        finally:
            self._close()

    def __enter__(self):return self
    def __exit__(self, typ, *exc):
        if typ is None:
            self.exit()
        else:
            self._close()


def selftest():
    """Scripted bytes against exact grids; pure Python, no PTY or sandbox."""
    def check(got, want, what):
        assert got == want, (what, got, want)

    s = Screen(3, 5)
    s.feed(b'hell\x1b[1mo\x1b[0m')
    check((s.lines(), s.y, s.x), (['hello', '', ''], 0, 4), 'last column holds a pending wrap across SGR')
    s.feed(b'!\tx\x08y')
    check(s.lines(), ['hello', '!  yx', ''], 'wrap, tab clamps to the margin, backspace')
    s = Screen(2, 5)
    s.feed('abcd中'.encode())
    check((s.lines(), s.y, s.x), (['abcd', '中'], 1, 2), 'a wide glyph with one column left wraps first')
    s = Screen(1, 6)
    s.feed('e\u0301中x'.encode())
    check(s.lines(), ['e\u0301中x'], 'combining mark joins the previous cell')
    s.feed('\x1b[1;3Hz'.encode())
    check(s.lines(), ['e\u0301 zx'], 'overwriting half of a wide glyph blanks the other half')
    s = Screen(2, 8)
    for byte in 'ab中\x1b[2;3Hz'.encode():
        s.feed(bytes([byte]))
    check(s.lines(), ['ab中', '  z'], 'UTF-8 and CSI split into single bytes')

    s = Screen(2, 4)
    s.feed(b'one\r\ntwo\r\nsix')
    check((s.lines(), s.scrollback, s.history()), (['two', 'six'], ['one'], ['one', 'two', 'six']), 'LF scrolls into scrollback')
    s.feed(b'\x1b[H\x1bM')
    check((s.lines(), s.scrollback, s.ops['RI']), (['', 'two'], ['one'], 1), 'RI at the top inserts a blank row')
    s.feed(b'\x1b[2;1H\x1bMup')
    check((s.lines(), s.ops['RI']), (['up', 'two'], 2), 'RI below the top moves up')

    s = Screen(3, 6)
    s.feed(b'aaaaaa\r\nbbbbbb\r\ncccccc\x1b[2;3H\x1b[K')
    check(s.lines(), ['aaaaaa', 'bb', 'cccccc'], 'EL 0')
    s.feed(b'\x1b[1;5H\x1b[1K')
    check(s.lines(), ['     a', 'bb', 'cccccc'], 'EL 1 includes the cursor')
    s.feed(b'\x1b[3;2H\x1b[2X\x1b[2;4Hx\x1b[J')
    check(s.lines(), ['     a', 'bb x', ''], 'ECH, then ED 0')
    s.feed(b'\x1b[2;4H\x1b[1J')
    check(s.lines(), ['', '', ''], 'ED 1 includes the cursor')
    s.feed(b'z\x1b[2K')
    check(s.lines(), ['', '', ''], 'EL 2')
    s = Screen(1, 3)
    s.feed(b'a\nb\nc\x1b[2J')
    check((s.lines(), s.scrollback), ([''], ['a', ' b']), 'ED 2 keeps scrollback')
    s.feed(b'\x1b[3J')
    check((s.scrollback, s.ops['ED2'], s.ops['ED3']), ([], 1, 1), 'ED 3 clears scrollback')

    s = Screen(4, 6)
    moves = [(b'\x1b[3;3H\x1b[2A', (0, 2)), (b'\x1b[9B', (3, 2)), (b'\x1b[C', (3, 3)), (b'\x1b[5D', (3, 0)),
             (b'\x1b[4G', (3, 3)), (b'\x1b[2d', (1, 3)), (b'\x1b7\x1b[H\x1b8', (1, 3)), (b'\x1b[9;9f', (3, 5)),
             (b'\x1b[?u\x1b[>1u\x1b[<u\x1b[?2026$p\x1b[2 q', (3, 5))]
    for data, want in moves:
        s.feed(data)
        check((s.y, s.x), want, data)
    check((s.ops['CUU'], s.lines()), (1, ['', '', '', '']), 'cursor moves count CUU and draw nothing')

    s = Screen(1, 10)
    s.feed(b'\x1b]7501;state=idle\x07a\x1b[1;38;2;1;2;3mb\x1b_Gi=31,q=2;AAAA\x1b')
    s.feed(b'\\c\x1bP+q544e\x1b\\\x1b]0;t\x1b')
    s.feed(b'\\d')
    check(s.lines(), ['abcd'], 'SGR ignored; OSC, APC and DCS skipped, BEL or ST, split')

    s = Screen(2, 4)
    s.feed(b'pri\x1b[?1049h')
    check((s.lines(), s.y, s.x), (['', ''], 0, 3), '1049h switches to a clear alternate grid')
    s.feed(b'\x1b[Halt\r\nx\r\ny')
    check((s.lines(), s.scrollback), (['x', 'y'], []), 'alternate scroll discards the top row')
    s.feed(b'\x1b[?1049l')
    check((s.lines(), s.y, s.x), (['pri', ''], 0, 3), '1049l restores the primary grid and cursor')
    s.feed(b'\x1b[?1049l')
    check((s.lines(), s.y, s.x), (['pri', ''], 0, 0), '1049l on the primary screen moves the cursor to the saved place')
    s.feed(b'\x1b[?2026h')
    check((s.syncing, s.syncs), (True, 0), '2026h opens a frame')
    s.feed(b'\x1b[?2026l\x1b[?25l\x1b[?2004h')
    check((s.syncing, s.syncs), (False, 1), '2026l completes a frame')

    s = Screen(5, 9)
    s.feed(b'\x1b[3;7H\x1b[6n\x1b[?6n')
    check(s.replies, [b'\x1b[3;7R'], 'CPR reply, 1-based')

    s = Screen(4, 5)
    s.feed(b'r1\r\nr2\r\nr3\r\nr4')
    s.resize(2, 3)
    check((s.lines(), s.scrollback, s.y, s.x), (['r3', 'r4'], ['r1', 'r2'], 1, 2), 'shrink keeps the cursor row')
    s.resize(3, 6)
    check((s.lines(), s.history(), s.y, s.x), (['r3', 'r4', ''], ['r1', 'r2', 'r3', 'r4', ''], 1, 2), 'grow pads')
    s = Screen(3, 4)
    s.feed(b'a\r\nb\r\nc\x1b[H')
    s.resize(2, 4)
    check((s.lines(), s.scrollback), (['a', 'b'], []), 'shrink drops bottom rows when the cursor fits')
    s = Screen(1, 4)
    s.feed('ab中'.encode())
    s.resize(1, 3)
    s.feed(b'\x1b[1;3Hz')
    check(s.lines(), ['abz'], 'truncation cuts a wide glyph cleanly')
    s = Screen(3, 3)
    s.feed(b'p\x1b[?1049h\x1b[3;1Halt')
    s.resize(2, 3)
    check((s.lines(), s.scrollback), (['', 'alt'], []), 'alternate shrink never fills scrollback')
    s.feed(b'\x1b[?1049l')
    check((s.lines(), s.y, s.x), (['p', ''], 0, 1), 'primary grid resized while hidden')
    # The Zig frame test compares every byte. Replay those same bytes through
    # both screens here, including the cursor saved across each panel.
    for rows, cols, expected in ((40, 120, 'c2eb76a6240d4a742925ebb4b4c8bd813452db303acd4f4e7bc7e001401b29e8'), (20, 60, 'b5ab48188a2ff1d126cfa0d9f20ef39e02d4f61dca7ec7606652d176c58b1e42')):
        data = (P(__file__).resolve().parents[2] / f'src/tui/fixtures/inline-{cols}x{rows}.vt').read_bytes()
        screen = Screen(rows, cols)
        screen.y = 2
        digest = hashlib.sha256()
        for marker, size in [(b'\x1b[?1049l', None)] * 3 + [
                (b'\x1b[2J', (12, 48)), (b'\x1b[6n', (16, 48)), (b'\x1b[2J', (40, 80)), (None, None)]:
            stop = data.index(marker, 1) if marker else len(data)
            screen.feed(data[:stop])
            data = data[stop:]
            state = (screen.history(), screen.y, screen.x, screen.primary)
            digest.update(json.dumps(state).encode())
            if size:
                screen.resize(*size)
        check(digest.hexdigest(), expected, f'inline {cols}x{rows}')
    print('PASS: Screen selftest', flush=True)


if __name__ == '__main__':
    import sys
    if sys.argv[1:] != ['selftest']:
        raise SystemExit('usage: fixture.py selftest')
    selftest()


def no_terminal():
    """Bash has no /dev/tty: it fails at once and the call ends by itself."""
    cmd = "printf 'PAIN%s' TED >/dev/tty; echo write=$?; read -r line </dev/tty; echo read=$?"
    def reply(body, i, conn):
        return [complete(f'r{i}', tool('tty', cmd) if i == 1 else answer('finished'))], False

    with Lab('no-terminal', reply) as lab, Terminal('no-terminal') as t:
        t.submit('GO')  # The call may take 60 seconds, this wait 12.
        out = outputs(lab.wires[1][1])[0]['output']
        assert 'write=1\n' in out and 'read=1\n' in out, out
        assert b'PAINTED' not in t.raw
    print('PASS: Bash has no terminal', flush=True)


def headless_signals():
    # Resist TERM so a second signal arrives during the escalation window.
    cmd = "trap 'echo TERM > stopping' TERM; echo $$ > ready; while :; do :; done"
    def reply(body, i, conn):
        return [complete('busy', tool('live', cmd))], False

    with Lab('headless-signals', reply) as lab:
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT):
            ready, stopping = project / 'ready', project / 'stopping'
            ready.unlink(missing_ok=True)
            stopping.unlink(missing_ok=True)
            pgid = None
            p = subprocess.Popen([exe, '-p', 'WAIT', '--json-events'], cwd=project,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                leader = int(wait(lambda: ready.exists() and ready.read_text(), 'Bash PID'))
                assert leader > 1 and os.getpgid(leader) == leader
                pgid = leader
                p.send_signal(sig)
                wait(lambda: stopping.exists() or p.poll() is not None, 'TERM trap')
                assert stopping.exists(), (sig, p.returncode)
                p.send_signal(signal.SIGQUIT)
                out, err = p.communicate(timeout=8)
                assert p.returncode == 128 + sig, (sig, p.returncode, out, err)
                rows = [json.loads(line) for line in out.splitlines()]
                result, = [e['result'] for e in rows if 'result' in e]
                assert result['stop_reason'] == 'cancelled' and not result['effects_unknown'], result
                meta, _, hist = lab.snapshot(locate(rows[0]['start']['session_id']), sig.name)
                kinds = [node['kind'] for node in hist]
                assert [k['user_message']['text'] for k in kinds if 'user_message' in k] == ['WAIT'] and not meta['intents']
                done, = [k['tool_exec'] for k in kinds if 'tool_exec' in k]
                assert done['cancelled'] and '[cancelled; it may have had side effects]' in done['head_tail_output'], done
                try:
                    os.killpg(pgid, 0)
                except ProcessLookupError:
                    pgid = None
                else:
                    raise AssertionError('Bash group survived cancellation')
            finally:
                if p.poll() is None:
                    p.kill()
                    p.wait()
                if pgid is not None:
                    try:
                        os.killpg(pgid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass

    # Keep the read end open but never drain the final answer.
    def large(body, i, conn):
        return [complete('large', answer('x' * (256 << 10)))], False

    with Lab('stalled-output', large):
        for second in (None, signal.SIGHUP):
            p = subprocess.Popen([exe, '-p', 'LARGE'], cwd=project, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                assert select.select([p.stdout], [], [], 8)[0] and p.poll() is None
                p.send_signal(signal.SIGTERM)
                if second:
                    time.sleep(.05)
                    p.send_signal(second)
                assert p.wait(timeout=3) == 128 + (second or signal.SIGTERM), p.returncode
            finally:
                if p.poll() is None:
                    p.kill()
                    p.wait()

    final_output_after_signal()


def final_output_after_signal():
    from concurrent.futures import ThreadPoolExecutor

    git = records / 'git'
    git.write_text('''#!/bin/sh
case " $* " in
  *" status "*|*" --verify "*) exec sleep "$DELAY" ;;
esac
''')
    git.chmod(0o700)
    requested = {name: threading.Event() for name in ('handoff', 'timeout')}
    text = 'x' * 900000

    def reply(body, i, conn):
        prompt = users(body)[-1]
        if prompt == 'large':
            return [complete(prompt, answer(text))], False
        requested[prompt].set()
        time.sleep(.3)  # Cancel during the model request, before the baseline Git probe finishes.
        return [complete(prompt, answer('late'))], False

    def handoff(prompt, delay, sig, tries=1):
        requested[prompt].clear()
        env = dict(os.environ, PATH=f"{records}:{os.environ['PATH']}", DELAY=delay)
        with subprocess.Popen([exe, '-p', prompt, '--json-events'], cwd=project, env=env,
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
            try:
                assert requested[prompt].wait(3)
                p.send_signal(sig)
                start = time.monotonic()
                out, err = p.communicate(timeout=8)
                elapsed = time.monotonic() - start
            finally:
                if p.poll() is None:
                    p.kill()
        assert p.returncode == 128 + sig and elapsed >= (4.9 if prompt == 'timeout' else .5), (p.returncode, elapsed, err)
        assert out.endswith(b"\n"), err
        results = [e['result'] for e in map(json.loads, out.splitlines()) if 'result' in e]
        if not results and tries > 1:  # A busy host can miss the 500 ms left to print the result.
            return handoff(prompt, delay, sig, tries - 1)
        assert len(results) == 1 and results[0]['stop_reason'] == 'cancelled', (prompt, results, err)
        result, = results
        if prompt == 'timeout':
            assert result['handoff'] is None and result['handoff_error'] == 'Timeout', result
        else:
            assert result['handoff'] and not result['handoff_error'], result
            assert P(result['handoff']['json']).is_file() and P(result['handoff']['md']).is_file()

    def slow_reader():
        with subprocess.Popen([exe, '-p', 'large'], cwd=project, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
            try:
                assert select.select([p.stdout], [], [], 4)[0] and p.poll() is None
                p.send_signal(signal.SIGTERM)
                data = bytearray()
                deadline = time.monotonic() + 20  # Sleeps overshoot on busy CI hosts.
                while (remaining := deadline - time.monotonic()) > 0 and select.select([p.stdout], [], [], remaining)[0]:
                    part = os.read(p.stdout.fileno(), 8192)
                    if not part:
                        break
                    data.extend(part)
                    time.sleep(len(part) / 1000000)
                assert p.wait(timeout=1) == 143
                assert data == (text + '\n').encode(), len(data)
            finally:
                if p.poll() is None:
                    p.kill()

    with Lab('signal-result', reply), ThreadPoolExecutor(max_workers=3) as pool:
        jobs = [pool.submit(handoff, 'handoff', '0.3', signal.SIGINT),
                pool.submit(handoff, 'timeout', '1.6', signal.SIGTERM, 3), pool.submit(slow_reader)]
        failures = [err for job in jobs if (err := job.exception())]
        assert not failures, failures
