"""Fixup-A black boxes. namespace.sh copies this beside fixture.py, never use a host socket."""
import fcntl, hashlib, json, os, pathlib, shlex, signal, socket, struct, subprocess, sys, termios, time
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parent))
from fixture import Gateway, Lab, P, Terminal, answer, complete, dump, exe, locate, outputs, project, setup, tool, users, wait


def ok(b,i,c): return [complete('r'+str(i),answer('answer-'+str(i)))],False

def observer(mode):
    def reply(b,i,c):
        if mode=='batch' and i==1:
            return [complete('batch',tool('first','printf 1 >> ran'),tool('second','printf 2 >> ran'))],False
        return ok(b,i,c)
    with Lab(mode,reply) as lab:
        url=f'http://127.0.0.1:{lab.srv.server_port}/v1/responses'
        run=subprocess.run([exe,mode,url],cwd=project,timeout=15,capture_output=True,text=True)
        if mode=='rewind':
            c,b=lab.wires[-1]; line=[it.get('content') for it in b['input']]; prev=b.get('previous_response_id')
            print(f'after failed cwd observer: socket={c} previous={prev!r} replay={line!r}',flush=True)
            assert len(lab.wires)==3 and lab.wires[1][1]['previous_response_id']=='r1'
            assert prev is None and c!=lab.wires[1][0] and line==['ONE','answer-1','THREE']
        else:
            meta=json.loads((project/'meta.json').read_text()); assert (project/'ran').read_text()=='1' and meta['intents']==[] and len(lab.wires)==2 and users(lab.wires[-1][1])==['NEXT']
            print('observer declined second call; first joined, second never spawned; reopen NEXT succeeded')
        assert run.returncode==0,run.stderr


def wire():
    for mode in ('auto','sse'):
        with Lab('prehead-'+mode,ok,mode=mode) as lab:
            class Broken(Gateway):
                def early(self,n):
                    raw=b'HTTP/1.1 20' if n%2==0 else b''
                    self.wfile.write(raw); self.close_connection=True; self.connection.shutdown(socket.SHUT_RDWR)
                    lab.record({'prehead':n,'bytes':raw.decode()})
                def do_GET(self):
                    self.guard(); lab.gets+=1; self.early(lab.gets)
                def do_POST(self):
                    if mode=='sse' and lab.posts<2:
                        self.guard(); self.rfile.read(int(self.headers['Content-Length'])); lab.posts+=1; return self.early(lab.posts)
                    return super().do_POST()
            lab.srv.RequestHandlerClass=Broken
            log=lab.cli('-p','probe','--json-events'); attempts=[e['connecting'] for e in log if 'connecting' in e]
            assert attempts==(['ws']*3+['sse'] if mode=='auto' else ['sse']*3)
            reason='drop' if mode=='auto' else 'drop; attempt may have been billed; cost unknown'
            assert [e['retrying']['reason'] for e in log if 'retrying' in e]==[reason]*(len(attempts)-1)
            print('pre-head EOF / truncated status:',mode,attempts,flush=True)
    for status in (401,403,404,422):
        with Lab('denied-'+str(status),ok,mode='ws',handshake=lambda n:(status,'denied')) as lab:
            log=lab.cli('-p','denied','--json-events',code=1); assert lab.gets==1 and not any('retrying' in e for e in log)
    with Lab('invalid-head',ok,mode='auto') as lab:
        class Invalid(Gateway):
            def do_GET(self):
                self.guard();lab.gets+=1;self.wfile.write(b'NOT-HTTP 200 OK\r\nBad: head\r\n\r\n');self.close_connection=True
        lab.srv.RequestHandlerClass=Invalid
        log=lab.cli('-p','invalid','--json-events',code=1);assert lab.gets==1 and not any('retrying' in e for e in log)
    with Lab('close-echo',ok,mode='ws') as lab:
        echo=[]; payload=b'\x03\xe8normal close'
        class Closing(Gateway):
            def exchange(self,body,ws,conn):
                self.wfile.write(self.frame(8,payload));self.connection.settimeout(4)
                op,raw=self.readframe();echo.append([op,raw.hex()]);lab.record({'echo':echo[-1]});return False
        lab.srv.RequestHandlerClass=Closing
        lab.cli('-p','close','--json-events',code=1);wait(lambda:echo,'masked close reply')
        assert echo==[[8,payload.hex()]] and lab.gets==1;print('peer decoded close echo:',echo,flush=True)


def binary():
    raw=bytearray(b'X'*64000);raw[1]=raw[-1]=255
    for i in (4095,len(raw)-12289,len(raw)-4097): raw[i:i+3]='界'.encode()
    (project/'bin.out').write_bytes(raw)
    def reply(b,i,c):return ([complete('call',tool('binary','cat bin.out; sleep .25'))],False) if i==1 else ok(b,i,c)
    for mode in ('ws','sse'):
        with Lab('binary-'+mode,reply,mode=mode) as lab:
            log=lab.cli('-p','binary','--json-events');sd=locate(log[0]['start']['session_id']);previews=[e['tool_preview']['text'] for e in log if e.get('tool_preview',{}).get('total')==len(raw)]
            assert previews and all(isinstance(s,str) and '\ufffd' in s and len(s.encode())<=4096 for s in previews)
            text=outputs(lab.wires[1][1])[0]['output'];expected=raw[:4096].decode(errors='replace')+'\n[... 47616 bytes omitted ...]\n'+raw[-12288:].decode(errors='replace');assert isinstance(text,str) and text.startswith(expected+'\n[meter ')
            archived=list((sd/'artifacts').glob('*.log'));assert len(archived)==1 and hashlib.sha256(archived[0].read_bytes()).digest()==hashlib.sha256(raw).digest()
            print(mode,'output type=string; exact split replacements, preview bytes',len(previews[-1].encode()),'raw SHA256',hashlib.sha256(raw).hexdigest(),flush=True)


def signals():
    marker=project/'ready';term=project/'term';maskfile=project/'bash-mask'
    task='import os,signal,pathlib; signal.signal(signal.SIGTERM,lambda *a:pathlib.Path("term").write_text("TERM")); pathlib.Path("ready").write_text(str(os.getpid())); signal.pause(); signal.pause()'
    cmd="grep '^SigBlk:' /proc/$$/status > bash-mask; exec python3 -c "+shlex.quote(task)
    with Lab('signals',lambda b,i,c:([complete('busy',tool('resistant',cmd))],False)) as lab:
        p=subprocess.Popen([exe,'-p','busy','--json-events'],cwd=project,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        try:
            pid=int(wait(lambda:marker.exists() and marker.read_text(),'real exec pid'));mask=int(maskfile.read_text().split()[1],16);assert not mask&2 and os.getpgid(pid)==pid
            sd=locate();assert json.loads((sd/'meta.json').read_text())['intents']==['resistant']
            at=time.monotonic();p.send_signal(signal.SIGINT);out,err=p.communicate(timeout=8);elapsed=time.monotonic()-at;lab.record({'cancel_rc':p.returncode,'events':out,'stderr':err,'mask':mask,'pgid':pid,'elapsed':elapsed})
            assert p.returncode==130 and term.read_text()=='TERM' and 1.8<elapsed<7 and not P('/proc',str(pid)).exists();assert json.loads((sd/'meta.json').read_text())['intents']==[]
            try:os.killpg(pid,0)
            except ProcessLookupError:pass
            else:raise AssertionError('old group survives')
            print(f'Bash SigBlk={mask:#x}; parent INT -> cancel {p.returncode}; TERM recorded, KILL after {elapsed:.3f}s; PGID gone')
        finally:
            if p.poll() is None:p.kill();p.wait()


def visible(t,cmd,token):
    at=t.submit(cmd,end=None);t.until(at,[b'\x1b[?2026l'])
    # vaxis may reuse individual letters from the old footer; read the screen after the
    # repaint a resize forces. A grow keeps the inline region in place; rows committed
    # and scrolled away since are still in the scrollback.
    rows,cols=struct.unpack('HHHH',fcntl.ioctl(t.fd,termios.TIOCGWINSZ,b'\0'*8))[:2]
    t.repaint(rows+1,cols+1,lambda lines:token.decode() in '\n'.join(t.screen.history()))


def controls():
    def reply(b,i,c):
        if users(b)[-1]=='CRASH':return [complete('live',tool('unjoined','echo $$ > crash-pgid; exec sleep 60'))],False
        return ok(b,i,c)
    with Lab('controls',reply) as lab:
        sid=lab.cli('-p','BASE','--json-events')[0]['start']['session_id'];sd=locate(sid);before=json.loads((sd/'meta.json').read_text());hist=lab.cli('session', 'log',sid)
        def cli(*args):return subprocess.run([exe,*args],cwd=project,stdin=subprocess.DEVNULL,capture_output=True,text=True,timeout=8)
        for json_mode in (False,True):
            res=cli('--resume',sid,'-p','/rewind 999',*(['--json-events'] if json_mode else []));assert res.returncode!=0 and 'NotCommittedBoundary' in res.stderr
        with Terminal('invalid-control',['--resume',sid]) as t:
            visible(t,'/rewind 999',b'NotCommittedBoundary');assert json.loads((sd/'meta.json').read_text())['head']==before['head']
            t.submit('/branch still-alive',end='idle');assert json.loads((sd/'meta.json').read_text())['branch']=='still-alive'
        proc=subprocess.Popen([exe,'--resume',sid,'-p','CRASH','--json-events'],cwd=project,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        try:
            pgid=int(wait(lambda:(project/'crash-pgid').exists() and (project/'crash-pgid').read_text(),'live tool before real crash'));assert os.getpgid(pgid)==pgid
            assert json.loads((sd/'meta.json').read_text())['intents']==['unjoined'];proc.kill();proc.communicate(timeout=5);assert proc.returncode==-signal.SIGKILL
            os.killpg(pgid,signal.SIGKILL);os.waitpid(pgid,0) # private PID 1 adopted the orphan
        finally:
            if proc.poll() is None:proc.kill();proc.wait()
        res=cli('--resume',sid,'-p','/branch denied');assert res.returncode!=0 and 'EffectsUnknown' in res.stderr
        with Terminal('unknown-control',['--resume',sid]) as t:
            visible(t,'/branch denied',b'EffectsUnknown');visible(t,'/help',b'Send & queue');now=json.loads((sd/'meta.json').read_text());assert now['head']==before['head'] and now['branch']=='still-alive' and now['intents']==['unjoined']
            # Close the help overlay before Terminal.exit sends the editor's double Ctrl+C.
            at=len(t.raw);os.write(t.fd,b'q');t.until(at,[b'Hanu'])
        def fingerprint():return {str(p.relative_to(sd)):hashlib.sha256(p.read_bytes()).hexdigest() for p in sd.rglob('*') if p.is_file()}
        old=fingerprint();(project/'.hanu/config.json').write_text('{broken');os.environ['HANU_RETRY_MAX']='not-a-number';os.environ['HANU_MODEL']='';os.environ.pop('HANU_API_KEY');assert lab.cli('session', 'log',sid)==hist and fingerprint()==old and len(lab.wires)==2
        print('headless rejects in plain/JSON; live TUI survives non-boundary and unknown intent; log under malformed config and no key leaves session byte-identical')


def opaque():
    cipher={'type':'reasoning','id':'cipher','summary':[],'encrypted_content':'verified-ciphertext'}
    def reply(b,i,c):return ([complete('r1',cipher,answer('baseline'))],False) if i==1 else ok(b,i,c)
    with Lab('opaque',reply) as lab, Terminal('opaque') as t:
        t.submit('ONE');sd=locate();blob,=(sd/'blobs').iterdir();saved=blob.read_bytes();blob.write_bytes(b'damaged')
        t.submit('DELTA');assert users(lab.wires[1][1])==['DELTA'] and lab.wires[1][1]['previous_response_id']=='r1'
        t.submit('/segment',end='idle');t.submit('FAIL',end='error');assert len(lab.wires)==2
        blob.write_bytes(saved);t.submit('REPLAY');c,b=lab.wires[-1];assert c!=lab.wires[1][0] and 'previous_response_id' not in b and users(b)==['ONE','DELTA','REPLAY'] and any(x.get('encrypted_content')=='verified-ciphertext' for x in b['input'])
        print('delta succeeded with old blob damaged; full replay refused before a frame; verified restored ciphertext on new connection')


def projection():
    # The edit alone is valid, but user+tool output push it over the ceiling. Use the real Bash draft path.
    script='import os,pathlib; pathlib.Path(os.environ["HANU_CONTEXT_FILE"]).write_bytes(b\'{"kind":"note","text":"\'+b"X"*(8*1024*1024-80)+b\'"}\\n\'); print("joined")'
    def reply(b,i,c):return ([complete('call',tool('edit','python3 -c '+shlex.quote(script)))],False) if i==1 else ok(b,i,c)
    with Lab('projection',reply) as lab:
        log=lab.cli('-p','FIT','--json-events',timeout=45);sd=locate(log[0]['start']['session_id']);meta=json.loads((sd/'meta.json').read_text());rejected=(sd/'working/context.jsonl.rejected').read_bytes()
        assert len(json.loads(rejected)['text'])==8*1024*1024-80 and meta['intents']==[] and meta['context_edits']==0 and len(lab.wires)==2
        assert any(e.get('diagnostic')=='ContextTooLarge' for e in log) and 'context edit rejected: ContextTooLarge' in outputs(lab.wires[1][1])[0]['output'];assert len(lab.cli('session', 'log',sd.name))==5
        print(f'real Bash joined once; {len(rejected)}-byte valid edit rejected; baseline + closed result committed, next wire carried diagnostic')


if __name__=='__main__':
    setup();case=sys.argv[1]
    if case in ('rewind','batch'):observer(case)
    else:{'wire':wire,'binary':binary,'signals':signals,'controls':controls,'opaque':opaque,'projection':projection}[case]()
