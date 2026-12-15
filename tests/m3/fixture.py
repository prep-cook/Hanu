"""Black-box helpers. Refuse to start without a disposable Linux sandbox."""
import base64, errno, fcntl, hashlib, http.server, json, os, pathlib, pty, select, signal
import socket, struct, subprocess, termios, threading, time, traceback, zlib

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


class Gateway(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *args): pass
    def guard(self): assert self.path == '/v1/responses' and self.headers['Authorization'] == 'Bearer fixture-only'
    def http(self, status, obj):
        data = json.dumps(obj).encode(); self.send_response(status); self.send_header('Content-Length', str(len(data))); self.send_header('Connection','close'); self.end_headers(); self.wfile.write(data); self.close_connection = True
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
        assert body['tools'][0]['name']=='bash' and len(body['tools'])==1
        assert body.get('type')=='response.create' if ws else body['stream'] is True
        env.wires.append((conn,body)); env.record({'frame' if ws else 'POST':body,'conn':conn,'at':time.monotonic()})
        events,drop=env.reply(body,len(env.wires),conn)
        if not ws:
            self.send_response(200); self.send_header('Content-Type','text/event-stream'); self.send_header('Transfer-Encoding','chunked'); self.end_headers()
        for e in events:
            raw=json.dumps(e,separators=(',',':')).encode(); env.record({'event':e,'conn':conn})
            if ws: self.wfile.write(self.frame(1,raw[:10],False)+self.frame(0,raw[10:]))
            else:
                event=b'data: '+raw+b'\r\n\r\n'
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
            self.exchange(json.loads(self.rfile.read(int(self.headers['Content-Length']))),False, -env.posts)
        except (ConnectionResetError,BrokenPipeError):pass
        except Exception:env.errors.append(traceback.format_exc())


class Lab:
    def __init__(self,name, reply, *, mode='ws', handshake=lambda n:(101,None), retry=None):
        self.name=name; self.reply=reply; self.handshake=handshake; self.wires=[]; self.gets=0; self.posts=0; self.errors=[]
        self.log=(records/(name+'-wire.jsonl')).open('w',buffering=1); self.lock=threading.Lock()
        self.srv=http.server.ThreadingHTTPServer(('127.0.0.1',0),Gateway); self.srv.env=self
        self.srv.daemon_threads=False  # server_close joins handlers before their wire log closes
        self.thread=threading.Thread(target=self.srv.serve_forever,daemon=True);self.thread.start()
        user=P(os.environ['XDG_CONFIG_HOME'])/'hanu';user.mkdir(parents=True,exist_ok=True)
        (user/'config.json').write_text(json.dumps({'base_url':f'http://127.0.0.1:{self.srv.server_port}/v1'}))
        (project/'.hanu/config.json').write_text(json.dumps({'model':'fixture','transport':mode,'retry':{'initial_delay_ms':0,'jitter':False,'max_attempts':4,**(retry or {})}}))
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
    matches=list(P('/tmp/data/hanu/sessions').glob('*/'+(sid or '*')+'/meta.json'));assert len(matches)==1,matches;return matches[0].parent


class Terminal:
    def __init__(self, name, args=()):
        self.raw = bytearray()
        self.exited = self.closed = False
        self.log = (records / (name + '.pty')).open('wb')
        try:
            self.pid, self.fd = pty.fork()
        except BaseException:
            self.log.close()
            raise
        if self.pid == 0:
            try:
                os.chdir(project)
                fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack('HHHH', 32, 110, 0, 0))
                os.execv(exe, ['hanu', *args])
            finally:
                os._exit(127)
        try:
            self.until(0, [self.osc('idle')])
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
            self.until(at, [b'hanu session log '])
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
