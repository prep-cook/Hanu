"""Run only via namespace.sh BOX BINARY python3 -IB /tmp/matrix.py CASE."""
import base64, hashlib, json, os, pathlib, re, shlex, signal, socket, subprocess, sys, time, urllib.parse
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parent))
from fixture import headless_signals, no_terminal, Lab, P, Terminal, answer, complete, dump, exe, locate, outputs, project, setup, tool, users, wait


UNATTENDED = 'This run is unattended: no one will reply until it ends. Do the task now; do not stop to ask for approval.'


def fact(text):print(text,flush=True)
def one(id,*items):return [complete(id,*items)],False
def ctx_cwd(path):return b'\x1b]7;file://'+socket.gethostname().encode()+urllib.parse.quote(str(path),safe='/').encode()+b'\x1b\\'
def events(hist,k):return [n['kind'][k] for n in hist if k in n['kind']]
def prev(b):return b.get('previous_response_id')


def prefix():
    def reply(b,i,conn):return one('resp_'+str(i),answer('answer-'+str(i)))
    with Lab('prefix', reply) as lab, Terminal('prefix') as term:
        term.submit('ONE');sd=locate();m1,ctx1,_=lab.snapshot(sd,'one')
        term.submit('TWO');assert prev(lab.wires[1][1])=='resp_1';term.submit('/rewind '+str(m1['head']),end='idle')
        mr,cr,_=lab.snapshot(sd,'rewound');assert mr['head']==m1['head'] and cr==ctx1 and mr['usage']==m1['usage']
        term.submit('THREE');c,b=lab.wires[-1];roles=[(v.get('role'),v.get('content')) for v in b['input']];old=prev(b)
        fact(f'wire turn 3 conn={c}, previous_response_id={old!r}, input={roles!r}')
        assert all(UNATTENDED not in body['instructions'] for _, body in lab.wires)
        assert old is None, f'post-rewind wire leaked stale previous_response_id: {old}'
        assert len(lab.wires)==3 and c!=lab.wires[1][0] and roles==[('user','ONE'),('assistant','answer-1'),('user','THREE')]


def compact():
    ask='Compact your context now: rewrite $HANU_CONTEXT_FILE as a shorter history that keeps what you still need.'
    def reply(b,i,conn):return one('resp_'+str(i),answer('answer-'+str(i)))
    with Lab('compact',reply,mode='sse') as lab, Terminal('compact') as term:
        term.submit('ONE');term.submit('/compact keep the test plan')
        (_,b1),(_,b2)=lab.wires;n=len(b1['input']);tail=b2['input'][n:]
        fact(f'compact: request 2 adds {[(v.get("role"),v.get("content")) for v in tail]!r} after {n} unchanged items')
        assert len(lab.wires)==2 and {k:v for k,v in b2.items() if k!='input'}=={k:v for k,v in b1.items() if k!='input'}
        assert b2['input'][:n]==b1['input'] and [v.get('role') for v in tail]==['assistant','user']
        assert users(b2)==['ONE',ask+' Keep what matters for: keep the test plan']


def live():
    baseline=project/'baseline';baseline.mkdir();dirty=project/'dirty';dirty.mkdir();pids=dirty/'pids';probe=P('/tmp/project/turn3.result')
    def reply(b,i,c):
        if b['input'][-1].get('role')!='user':return one('complete_'+str(i),answer('boundary '+str(i)))
        text=users(b)[-1]
        if text=='must not cross rewind':return one('leaked-steering',answer('old steering'))
        if text=='AFTER-BRANCH':return one('branch',answer('ok'))
        if text=='BASE': cmd='cd baseline && export BASE_M3=old && printf baseline'
        elif text=='LIVE':cmd='cd ../dirty && export LEAK_M3=stale; printf "dirty side effect" > workfile; sleep 150 & p=$!; trap \'wait "$p"; exit 23\' TERM; printf "%s %s\\n" "$$" "$p" > pids; printf "running in %s" "$PWD"; wait "$p"'
        else:assert text=='PROBE';cmd='printf "%s:%s:%s\\n" "$PWD" "$BASE_M3" "${LEAK_M3-unset}" | tee /tmp/project/turn3.result'
        return one('call_'+str(i),tool(text,cmd))
    with Lab('live',reply) as lab, Terminal('live') as term:
        term.submit('BASE');sd=locate();m1,c1,h1=lab.snapshot(sd,'turn1');assert m1['cwd']==str(baseline)
        assert ctx_cwd(baseline) in term.raw and outputs(lab.wires[1][1])[0]['output'].endswith(' cwd="/tmp/project/baseline"]')
        term.submit('LIVE',end='working');wait(pids.exists,'live Bash pids');ids=[int(x) for x in pids.read_text().split()];group=os.getpgid(ids[0]);assert os.getpgid(ids[1])==group==ids[0];m2,_,_=lab.snapshot(sd,'inflight');assert m2['intents']==['LIVE']
        term.submit('must not cross rewind',end=None);time.sleep(.06)
        at=term.submit('/rewind '+str(m1['head']),end=['idle','done']);mr,cr,hr=lab.snapshot(sd,'after-navigation');restored=ctx_cwd(baseline) in term.raw[at:];title=(b'\x1b]2;'+str(baseline).encode()+b'\x1b\\') in term.raw[at:]
        assert (dirty/'workfile').read_text()=='dirty side effect';assert all(not P('/proc',str(pid)).exists() for pid in ids)
        try:os.killpg(group,0)
        except ProcessLookupError:pass
        else:raise AssertionError('old process group survives')
        term.submit('PROBE');mf,cf,hf=lab.snapshot(sd,'turn3');stale=[v['call_id'] for v in events(hf,'tool_exec') if v['call_id']=='LIVE'];actual=probe.read_text().strip()
        fact(f'after live rewind: PGID {group} gone; status={mr["status"]} head={mr["head"]}/{m1["head"]}; OSC7={restored} OSC2={title} intents={mr["intents"]}; Turn3 Bash={actual!r}; stale tool_exec on active lineage={stale}')
        assert not stale, f'late ExecExit published stale tool_exec on active lineage: {stale}'
        assert actual==str(baseline)+':old:unset' and m1['head']==mr['head'] and m1['usage']==mr['usage'] and cr==c1 and mr['status']=='idle' and mr['intents']==[] and restored and title
        assert all(v['text'] not in ('must not cross rewind','LIVE') for v in events(hf,'user_message')) and [t['call_id'] for t in events(hf,'tool_exec')]==['BASE','PROBE']

        term.submit('/branch clean 0', 'idle')
        assert json.loads((sd/'meta.json').read_text())['cwd'] == str(project)
        at = term.submit('/branch main', 'idle')
        assert ctx_cwd(baseline) in term.raw[at:]
        before = len(lab.wires)
        term.submit('AFTER-BRANCH')
        assert len(lab.wires) == before + 1 and users(lab.wires[-1][1])[-1] == 'AFTER-BRANCH'
        digest = bytes(h1[0]['kind']['session_init']['prompt_hash']['digest'])
        assert all(hashlib.sha256(b['instructions'].encode()).digest() == digest for _, b in lab.wires)


def stable_start_dir_across_cd():
    changed = []
    for mode in ('ws', 'sse'):
        path = project / (mode + ' "quoted"\t\nend')
        path.mkdir()
        cd = 'cd -- ' + shlex.quote(str(path))
        override = tool('override', 'pwd -P; cd /')
        override['arguments'] = json.dumps(dict(command='pwd -P; cd /', cwd=str(project)))
        draft = ''.join(json.dumps(dict(kind=k, text=k))+'\n' for k in ('note','user','note'))
        edit = 'printf %s ' + shlex.quote(draft) + ' > "$HANU_CONTEXT_FILE.tmp" && mv "$HANU_CONTEXT_FILE.tmp" "$HANU_CONTEXT_FILE"'
        batches = [[tool('move', cd+' && false'), tool('timeout', 'cd ..; sleep 3', 1)],
                   [tool('current', 'pwd -P'), override], [tool('out', 'cd ..'), tool('back', cd)],
                   [tool('edit', edit)], [answer('ok')], [tool('resume','pwd -P')], [answer('end')]]

        def reply(body, i, conn):
            packet = complete('r'+str(i), *batches[i-1])
            if i <= 2:
                measured, cached = [(100,90), (80,5)][i-1]
                packet['response']['usage'].update(input_tokens=measured, input_tokens_details=dict(cached_tokens=cached))
            return [packet], False

        with Lab(mode+'-cwd', reply, mode=mode) as lab:
            events_json = lab.cli('-p','move','--json-events')
            sd = locate(events_json[0]['start']['session_id'])
            resumed = lab.cli('--resume',sd.name,'-p','verify','--json-events')
            meta, ctx, hist = lab.snapshot(sd, 'restored')
            root = hist[0]['kind']['session_init']
            digest = bytes(root['prompt_hash']['digest'])
            bodies = [body for _, body in lab.wires]
            assert len(bodies) == 7 and bodies[0]['instructions'].startswith('start_dir: "/tmp/project"\nos: Linux\nshell: bash\n')
            assert prev(bodies[1]) == ('r1' if mode == 'ws' else None) and prev(bodies[4]) is prev(bodies[5]) is None
            assert (lab.gets,lab.posts) == ((3,0) if mode == 'ws' else (0,7))
            for i, body in enumerate(bodies):
                if hashlib.sha256(body['instructions'].encode()).digest() != digest:
                    changed.append((mode, 'continue' if prev(body) else 'full', i+1))
            assert root['initial_shell']['cwd'] == str(project) and meta['cwd'] == str(path)
            receipts = {t['call_id']:t['head_tail_output'] for t in events(hist,'tool_exec')}
            assert [k for k,v in receipts.items() if ' cwd=' in v] == ['timeout','edit'], receipts
            assert receipts['move'].endswith('result=exit:1]')
            tag = ' cwd='+json.dumps(str(path))+']'
            assert receipts['timeout'].endswith('result=timeout'+tag) and receipts['edit'].endswith(tag)
            assert receipts['current'].startswith(str(path)+'\n') and receipts['resume'].startswith(str(path)+'\n')
            assert receipts['override'].startswith(str(project)+'\n') and meta['context_edits']==1
            assert all(receipts[key].endswith('result=exit:0]') for key in ('override','out','back','resume'))
            assert [v['role'] for v in bodies[4]['input'][:3]] == ['assistant','user','assistant']
            assert [v['call_id'] for v in outputs(bodies[4])] == ['edit'] and outputs(bodies[4])[0]['output'].endswith(tag)
            tail = outputs(bodies[2])[-2:]
            assert [v['call_id'] for v in tail] == ['current', 'override'], tail
            for result in tail:
                assert 'last_in=80/? last_cached=5 ' in result['output'] and ' total=180/95/6 ' in result['output'], result
            budgets = [e['budget'] for e in events_json[1:] if 'budget' in e]
            assert [b['last_cached'] for b in budgets[:2]] == [90,5]
            # Response budgets also name the models; a start record has no response to name.
            last = {k: v for k, v in budgets[-1].items() if k not in ('requested_model', 'model')}
            assert resumed[0]['start']['budget'] == last, (resumed[0]['start']['budget'], last)
            fact(f'{mode}: {len(bodies)} frames, root hash {digest.hex()}, cd/exit/timeout/override/round trip/edit/resume passed')
    assert not changed, ('stable_start_dir_across_cd: instructions drift', changed)


def diagnosis_survives_commit():
    draft = '{"kind":"note","text":"ok"}\n' * 8 + '{"kind":"assistant","tool_calls":[{"call_id":"untrusted","args":{"command":"true"}}]}\n{"kind":"note","text":"bad"}\n'
    why = 'UnclosedCalls at line 10; assistant@9 expects tool_output #1'
    def reply(b, i, c):
        if i==1: return one('calls',tool('write','printf %s '+shlex.quote(draft)+' > "$HANU_CONTEXT_FILE"'),tool('tail','printf kept'))
        return one('end',answer('ok'))
    with Lab('diagnostic',reply) as lab:
        log = lab.cli('-p','edit','--json-events')
        sd = locate(log[0]['start']['session_id'])
        assert (sd/'working/context.jsonl.rejected').read_text() == draft
        reported = [v['diagnostic'] for v in log if 'diagnostic' in v]
        first,last = outputs(lab.wires[1][1])
        annotation = '[context edit rejected: '+why+']'
        assert 'rejected' not in first['output'] and last['output'].count('\n[meter ') == 1
        with Terminal('rejected',['--resume',sd.name]) as term:
            at = term.submit('/copy bash',None)
            term.until(at,[b'copied '])
            clip = re.search(rb'\x1b\]52;c;([A-Za-z0-9+/=]+)',term.raw[at:])
            card = base64.b64decode(clip[1]).decode()
        actual = reported, last['output'].splitlines()[-1], card
        assert actual == ([why], annotation, 'kept\n'+annotation), actual
        fact('draft preserved; Report, final wire receipt and recovered Bash card: '+why)


def no_effect_replay():
    for mode in ['ws', 'sse']:
        mark = project / f'ran-{mode}'
        def interrupt(b, i, c):
            if i == 1: return one('first', tool('once', f'printf x >> {mark}'))
            if i == 2: return [{'type': 'response.output_text.delta', 'delta': 'cut short'}], True
            return one('end', answer('full answer'))
        with Lab(f'after-tool-{mode}', interrupt, mode=mode) as lab:
            rows = lab.cli('-p', 'run', '--json-events')
            assert len(lab.wires) == 3 and mark.read_text() == 'x'
            replay = lab.wires[-1][1]
            assert not prev(replay) and [o['call_id'] for o in outputs(replay)] == ['once']
            assert outputs(replay) == outputs(lab.wires[1][1])
            assert [r['retrying']['attempt'] for r in rows if 'retrying' in r] == [2]
            assert [r['answer'] for r in rows if 'answer' in r] == ['full answer']
            result = rows[-1]['result']
            assert result['status'] == result['stop_reason'] == 'done' and result['handoff'] is None
            _, ctx, hist = lab.snapshot(locate(result['session_id']), 'end')
            assert 'cut short' not in ctx and 'full answer' in ctx
            assert [t['status'] for t in events(hist, 'model_turn')] == ['completed', 'completed']
            assert len(events(hist, 'tool_exec')) == 1
            fact(f'{mode}: retried the final answer without repeating the tool')

        mark = project / f'ran-off-{mode}'
        with Lab(f'after-tool-off-{mode}', interrupt, mode=mode, retry={'retry_on_midstream_drop': False}) as lab:
            rows = lab.cli('-p', 'run', '--json-events', code=5)
            assert len(lab.wires) == 2 and mark.read_text() == 'x'
            assert not any('retrying' in row for row in rows)
            result = rows[-1]['result']
            assert result['status'] == 'error' and not result['effects_unknown']
            assert result['stop_reason'] == 'stream_dropped_after_tool', result
            _, ctx, hist = lab.snapshot(locate(result['session_id']), 'end')
            assert events(hist, 'model_turn')[-1]['status'] == 'incomplete' and 'cut short' not in ctx
            paths = result['handoff']
            assert json.loads(P(paths['json']).read_text())['stop_reason'] == result['stop_reason']
            assert 'Stop reason: stream_dropped_after_tool' in P(paths['md']).read_text()
            fact(f'{mode}: stream cut off after one execution, no retry, result and handoffs agree')

    mark = project/'starts'
    def reply(b,i,c):
        if i==1: return one('first',tool('once','printf x >> starts'))
        if i==2: return one('conflict',tool('new','printf y >> starts'),tool('once','printf z >> starts'))
        assert i==3 and users(b)==['crash']
        return one('crash',tool('unknown','printf u >> starts; echo $$ > pid; exec sleep 60'))
    with Lab('preflight',reply) as lab:
        log = lab.cli('-p','preflight','--json-events',code=5)
        assert mark.read_text() == 'x', ('no_effect_replay: preflight',mark.read_text())
        assert len(lab.wires)==2 and 'CallAlreadyExecuted' in str(log)
        with subprocess.Popen([exe,'-p','crash','--json-events'],cwd=project,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE) as child:
            sd = locate(json.loads(child.stdout.readline())['start']['session_id'])
            pid = int(wait(lambda: (project/'pid').exists() and (project/'pid').read_text(), 'running child'))
            assert pid>1 and os.getpgid(pid)==pid and json.loads((sd/'meta.json').read_text())['intents']==['unknown']
            child.kill()
            child.wait(timeout=5)
            os.killpg(pid,signal.SIGKILL)
            os.waitpid(pid,0)
        for _ in range(2):
            view = lab.cli('--resume',sd.name,'--json-events')[0]['start']
            assert not view['auto_rerun'] and view['unknown_effects'][0]['call_id']=='unknown'
        assert len(lab.wires)==3 and mark.read_text()=='xu'
        fact('preflight: first=1, conflicting batch=0; SIGKILL after durable intent, two resumes: unknown=1, reruns=0')


def legacy_ref(sd, blob, item):
    # Pre-binding Responses stored the bare item. Rebuild the checksummed batch and projection.
    raw = json.dumps(item, separators=(',', ':')).encode()
    digest = hashlib.sha256(raw)
    (sd / 'blobs' / digest.hexdigest()).write_bytes(raw)
    journal = sd / 'session.jsonl'
    root, batch, turn_end, files = journal.read_bytes().splitlines()
    record = json.loads(batch)
    head = record['nodes'][-1]['id']
    assert json.loads(turn_end)['turn_end']['head'] == head
    assert json.loads(files)['turn_files']['head'] == head
    turn, = events(record['nodes'], 'model_turn')
    turn['opaque_blobs'] = [{'digest': list(digest.digest())}]
    nodes = json.dumps(record['nodes'], separators=(',', ':')).encode()
    record['hash'] = hashlib.sha256(nodes).hexdigest()
    journal.write_bytes(b'\n'.join((root, json.dumps(record).encode(), turn_end, files, b'')))
    path = sd / 'working/context.jsonl'
    ctx = path.read_bytes().replace(blob.name.encode(), digest.hexdigest().encode())
    path.write_bytes(ctx)
    meta = sd / 'meta.json'
    data = json.loads(meta.read_bytes())
    data['context_hash']['digest'] = list(hashlib.sha256(ctx).digest())
    meta.write_text(json.dumps(data))


def private_history():
    secret = 'private-ciphertext-marker'
    item = dict(type='reasoning', id='private-item', summary=[dict(type='summary_text', text='public')],
                encrypted_content=secret)
    remedy = 'PrivateHistoryMismatch: restore original settings, rewind before private history or start fresh'

    def reply(body, i, conn):
        if users(body) == ['seed'] and not outputs(body):
            return one('first', item, tool('step', 'true'))
        if users(body)[-1] == 'switch':
            return one('other', dict(item, id='other-item', encrypted_content='other-ciphertext'), answer('switched'))
        return one('last', answer('ok'))

    for case in sys.argv[2:] or ('legacy', 'resume', 'model', 'endpoint', 'corrupt', 'missing', 'malformed'):
        with Lab(case, reply, mode='sse') as lab:
            rows = lab.cli('-p', 'seed', '--json-events', '--max-turns', '1', '--hard-limits', code=3)
            sd = locate(rows[0]['start']['session_id'])
            blob, = (sd / 'blobs').iterdir()
            assert secret.encode() in blob.read_bytes() and hashlib.sha256(blob.read_bytes()).hexdigest() == blob.name
            meta = json.loads((sd / 'meta.json').read_text())
            ctx = (sd / 'working/context.jsonl').read_text()
            assert blob.name in ctx
            journal = sd / 'session.jsonl'
            reports = [str(rows), ctx, journal.read_text()]
            for args in [('log', sd.name), ('show', sd.name), ('show', sd.name, '-f', 'json'), ('export', sd.name), ('export', sd.name, '-f', 'md')]:
                proc = subprocess.run([exe, 'session', *args], cwd=project, capture_output=True, text=True, timeout=5, check=True)
                if args[0] == 'log':
                    hist = [json.loads(line) for line in proc.stdout.splitlines()]
                    assert events(hist, 'model_turn')[0]['reasoning_summary'] == 'public'
                reports.extend([proc.stdout, proc.stderr])
            for ext in ('json', 'md'):
                reports.append(P(rows[-1]['result']['handoff'][ext]).read_text())
            assert all(secret not in text and 'private-item' not in text for text in reports)
            fact(case + ': no private item in events, projection, journal, log, show, export or handoffs')

            resume = ['--resume', sd.name, '--json-events']
            if case in ('legacy', 'resume'):
                if case == 'legacy':
                    legacy_ref(sd, blob, item)
                lab.cli(*resume, '--base-url', lab.base_url + '/responses/', '-p', 'again')
                assert lab.posts == 2 and item in lab.wires[-1][1]['input']
                fact(case + ': replayed original reasoning item')
                continue
            if case in ('model', 'endpoint'):
                change = ['--model', 'other'] if case == 'model' else ['--base-url', lab.base_url.replace('127.0.0.1', 'localhost')]
                lab.cli(*resume, *change, '-p', 'switch')
                switched = lab.wires[-1][1]
                assert lab.posts == 2 and users(switched) == ['seed', 'switch']
                assert switched['model'] == ('other' if case == 'model' else 'fixture')
                assert [x.get('type') for x in switched['input']] == [None, 'function_call', 'function_call_output', None]
                assert secret not in str(switched)
                lab.cli(*resume, '--model', 'fixture', '-p', 'back')
                back = lab.wires[-1][1]
                assert lab.posts == 3 and users(back) == ['seed', 'switch', 'back']
                assert [x for x in back['input'] if x.get('type') == 'reasoning'] == [item]
                assert dict(role='assistant', content='switched') in back['input']
                fact(case + ': kept tool history across switch, replayed only original reasoning on return')
                continue
            if case == 'corrupt':
                blob.write_bytes(blob.read_bytes().replace(b'private-ciphertext', b'damaged-ciphertext'))
            elif case == 'missing':
                blob.unlink()
            elif case == 'malformed':
                legacy_ref(sd, blob, dict(item, encrypted_content=42))
            saved = journal.read_bytes()
            before = list((sd / 'blobs').iterdir())
            rows = lab.cli(*resume, '-p', 'blocked', code=1)
            assert lab.posts == 1 and lab.gets == 0
            assert rows[-1]['result']['error'] == 'PrivateHistoryMismatch' and remedy in str(rows)
            assert not any('connecting' in row or 'retrying' in row for row in rows)
            assert all(rows[-1]['result'][k] == 0 for k in ('input_tokens', 'cached_tokens', 'output_tokens', 'cost_microusd', 'cost_own'))
            assert journal.read_bytes() == saved and list((sd / 'blobs').iterdir()) == before
            assert lab.snapshot(sd, 'blocked')[0]['head'] == meta['head']
            subprocess.run([exe, *resume], cwd=project, input='{"control":"/rewind 0"}\n{"user":"fresh"}\n',
                           capture_output=True, text=True, timeout=10, check=True)
            assert lab.posts == 2 and users(lab.wires[-1][1]) == ['fresh'] and secret not in str(lab.wires[-1])
            fact(case + ': refused locally, rewind restored replay')


def segmentation():
    cipher={'type':'reasoning','id':'private-id','encrypted_content':'fixture-ciphertext','summary':[]}
    for code in ['websocket_connection_limit_reached','previous_response_not_found']:
        mark=project/code
        def reply(b,i,c):
            if i==1:return one('call1',cipher,tool('once','printf x >> '+str(mark)))
            if i==2:
                assert prev(b)=='call1' and len(b['input'])==1;return [{'type':'error','status':400,'error':{'code':code}}],False
            return one('end',answer('ok'))
        with Lab(code,reply,mode='auto') as lab:
            log=lab.cli('-p','question','--json-events');sd=locate(log[0]['start']['session_id']);meta,ctx,hist=lab.snapshot(sd,'end');c,b=lab.wires[-1]
            assert lab.gets==2 and lab.posts==0 and len(lab.wires)==3 and prev(b) is None and users(b)==['question'] and outputs(b)[0]['call_id']=='once'
            assert any(x.get('encrypted_content')=='fixture-ciphertext' for x in b['input']) and len(events(hist,'tool_exec'))==1 and mark.read_text()=='x' and b['prompt_cache_key']==sd.name
            fact(f'{code}: WS {lab.wires[0][0]} -> WS {c}; full replay included user, opaque reasoning, call + output; Bash starts=1')
    # A named HTTP upgrade error is not evidence that the carrier is unsupported.
    with Lab('http400',lambda b,i,c:one(str(i),answer('ok')),mode='auto',handshake=lambda n:(400,'websocket_connection_limit_reached') if n==2 else (101,None)) as lab, Terminal('named400') as term:
        term.submit('committed');term.submit('/segment',end='idle');term.submit('again');b=lab.wires[-1][1];assert lab.gets==3 and lab.posts==0 and prev(b) is None and users(b)==['committed','again'];fact('HTTP 400 named limit: WS upgraded again, full committed replay, zero SSE requests')
    for cap in [3,4]:
        with Lab('fallback-'+str(cap),lambda b,i,c:one('sse',answer('fallback-ok')),mode='auto',handshake=lambda n:(503,'server_error'),retry={'max_attempts':cap}) as lab:
            log=lab.cli('-p','question','--json-events',code=int(cap==3));assert lab.gets==3 and lab.posts==int(cap==4);assert len([x for x in log if 'connecting' in x])==cap;fact(f'budget {cap}: GET 503 x3, SSE POST x{lab.posts}')
    for kind,args in [('soft',['--ws-soft-ttl-s','1','--ws-idle-ttl-s','90']),('idle',['--ws-soft-ttl-s','90','--ws-idle-ttl-s','1'])]:
        with Lab(kind,lambda b,i,c:one('ttl'+str(i),answer('ok'))) as lab, Terminal(kind,args) as term:
            term.submit('before');time.sleep(1.1);term.submit('after');b=lab.wires[-1][1];assert lab.gets==2 and prev(b) is None and users(b)==['before','after'];fact(f'{kind}=1s user boundary: new socket, full replay')


def hard():
    mark=project/'hard-marker';started=time.monotonic()
    def reply(b,i,c):
        if i==1:return one('prior',tool('hard',f'printf x >> {mark}; sleep 482; printf hard-complete',510))
        return one('after',answer('done'))
    with Lab('hard',reply) as lab:
        fact('Real monotonic wait: soft=1s -> tool guard min(1+480,3300)=481s. No mock clock.')
        log=lab.cli('-p','wait once','--ws-soft-ttl-s','1','--ws-idle-ttl-s','1000','--json-events',timeout=515)
        elapsed=time.monotonic()-started;meta,ctx,hist=lab.snapshot(locate(log[0]['start']['session_id']),'complete');c,b=lab.wires[-1];assert elapsed>=481 and len(lab.wires)==2 and c==2 and prev(b) is None and users(b)==['wait once'] and 'hard-complete' in outputs(b)[0]['output'] and mark.read_text()=='x' and len(events(hist,'tool_exec'))==1
        fact(f'Tool boundary after {elapsed:.3f}s: closed WS #1; WS #2 full user + call + output; no duplicate Bash')


def drops():
    for mode in ['ws','sse']:
        def text(b, i, c):
            if i == 1: return [{'type': 'response.output_text.delta', 'delta': 'draft'}], True
            return one('end', answer('full answer'))
        with Lab(f'answer-{mode}', text, mode=mode) as lab:
            rows = lab.cli('-p', 'answer', '--json-events')
            assert len(lab.wires) == 2 and users(lab.wires[1][1]) == ['answer']
            assert [r['retrying']['attempt'] for r in rows if 'retrying' in r] == [2]
            assert [r['answer'] for r in rows if 'answer' in r] == ['full answer']
            assert rows[-1]['result']['status'] == rows[-1]['result']['stop_reason'] == 'done'
            _, ctx, hist = lab.snapshot(locate(rows[0]['start']['session_id']), 'end')
            assert 'draft' not in ctx and 'full answer' in ctx
            assert [t['status'] for t in events(hist, 'model_turn')] == ['completed']
            fact(f'{mode}: retried partial answer once, only full answer committed')

        with Lab(f'answer-off-{mode}', text, mode=mode, retry={'retry_on_midstream_drop': False}) as lab:
            rows = lab.cli('-p', 'answer', '--json-events', code=1)
            assert len(lab.wires) == 1 and rows[-1]['result']['stop_reason'] == 'error'
            assert [r['turn_incomplete']['text'] for r in rows if 'turn_incomplete' in r] == ['draft']

        for opt in [False,True]:
            name=f'drop-{mode}-{opt}';mark=project/name;call=tool('maybe','printf x >> '+str(mark));before=[]
            def reply(b,i,c):
                if i==1:return [{'type':'response.output_item.done','output_index':0,'item':call}],True
                if i==2:before.append(mark.exists());return one('r2',call)
                return one('ok',answer('complete'))
            with Lab(name,reply,mode=mode,retry=({} if opt else {'retry_on_midstream_drop':False})) as lab:
                log=lab.cli('-p','run','--json-events',code=int(not opt));m,ctx,h=lab.snapshot(locate(log[0]['start']['session_id']),'end');turns=events(h,'model_turn');ts=events(h,'tool_exec');assert any('tool_ready' in x for x in log)
                assert all(x['model'] == 'fixture' for x in turns), turns
                if opt: assert before==[False] and mark.read_text()=='x' and len(ts)==1 and len(lab.wires)==3 and all(x['status']=='completed' for x in turns)
                else: assert not mark.exists() and len(ts)==0 and len(lab.wires)==1 and turns[-1]['status']=='incomplete' and ctx==''
                fact(f'{name}: requests={len(lab.wires)} premature=0, executions={len(ts)}, model_status={[x["status"] for x in turns]}')


def jsonl_multi_turn():
    import threading

    with Lab('jsonl-multi-turn', lambda b, i, c: one(f'r{i}', answer(f'answer {i}'))) as lab:
        with subprocess.Popen([exe, '--json-events'], cwd=project, text=True, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            rows = []

            def collect():
                for line in child.stdout:
                    row = json.loads(line)
                    rows.append(row)
                    if row.get('result', {}).get('turn') == 1:
                        child.stdin.write('{"cancel":true}\n{"user":"TWO"}\n')
                        child.stdin.close()

            reader = threading.Thread(target=collect)
            child.stdin.write('{"user":"ONE"}\n')
            child.stdin.flush()
            reader.start()
            try:
                assert child.wait(timeout=12) == 0, child.stderr.read()
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=3)
                reader.join(timeout=3)
            assert not reader.is_alive()
        assert 'start' in rows[0] and sum('start' in row for row in rows) == 1
        results = [row['result'] for row in rows if 'result' in row]
        assert [(r['turn'], r['stop_reason'], r['input_tokens'], r['cached_tokens']) for r in results] == [(1, 'done', 10, 4), (2, 'done', 10, 4)]
        assert [row['diagnostic'] for row in rows if 'diagnostic' in row] == ['NoActiveTurn']
        (conn1, first), (conn2, second) = lab.wires
        assert UNATTENDED not in first['instructions'] and first['instructions'] == second['instructions']
        assert lab.gets == 1 and lab.posts == 0 and conn1 == conn2
        assert prev(first) is None and prev(second) == 'r1' and users(first) == ['ONE'] and users(second) == ['TWO']
        fact('JSONL: two turns, one WS connection; second request continues r1')
        with subprocess.Popen([exe, '--json-events'], cwd=project, text=True, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as idle:
            try:
                first = json.loads(idle.stdout.readline())
                assert first['start']['schema'] == 2
                idle.send_signal(signal.SIGINT)
                idle.wait(timeout=5)
                assert idle.returncode == 130 and all('result' not in json.loads(line) for line in idle.stdout)
            finally:
                if idle.poll() is None:
                    idle.kill()
                    idle.wait(timeout=3)
        assert lab.gets == 1 and lab.posts == 0


def jsonl_stdin_modes():
    import pty

    with Lab('jsonl-stdin-modes', lambda b, i, c: one(f'r{i}', answer('ok'))) as lab:
        master, tty = pty.openpty()
        try:
            terminal = subprocess.run([exe, '-p', 'terminal', '--json-events'], cwd=project, stdin=tty,
                                      capture_output=True, text=True, timeout=8, check=True)
        finally:
            os.close(tty)
            os.close(master)
        rows = list(map(json.loads, terminal.stdout.splitlines()))
        assert [row['result']['stop_reason'] for row in rows if 'result' in row] == ['done']

        pipe = subprocess.run([exe, '-p', 'piped', '--json-events'], cwd=project,
                              input='{"control":"/retry off"}\n', capture_output=True, text=True, timeout=8, check=True)
        rows = list(map(json.loads, pipe.stdout.splitlines()))
        assert [row['retry_enabled'] for row in rows if 'retry_enabled' in row] == [False]
        assert sum('result' in row for row in rows) == 1

        read_fd, write_fd = os.pipe()
        try:
            try:
                os.write(write_fd, b'/cancel\n')
                plain = subprocess.run([exe, '-p', 'plain'], cwd=project, stdin=read_fd,
                                       capture_output=True, text=True, timeout=8, check=True)
            finally:
                os.close(write_fd)
            assert plain.stdout == 'ok\n' and os.read(read_fd, 64) == b'/cancel\n'
        finally:
            os.close(read_fd)
        lab.cli('-p', 'devnull', '--json-events')
        assert [users(body)[-1] for _, body in lab.wires] == ['terminal', 'piped', 'plain', 'devnull']
        assert [body['instructions'].splitlines().count(UNATTENDED) for _, body in lab.wires] == [1, 0, 1, 1]
        fact('stdin modes: JSON skips TTY, reads pipe; plain -p leaves pipe unread')


if __name__=='__main__':
    setup()
    cases = {'signals':headless_signals, 'no_terminal':no_terminal, 'private':private_history, 'live':live, 'prefix':prefix, 'compact':compact, 'segment':segmentation, 'hard':hard, 'drops':drops,
             'cwd':stable_start_dir_across_cd, 'diagnosis':diagnosis_survives_commit, 'effects':no_effect_replay,
             'jsonl_multi_turn':jsonl_multi_turn, 'jsonl_stdin_modes':jsonl_stdin_modes}
    cases[sys.argv[1]]()
