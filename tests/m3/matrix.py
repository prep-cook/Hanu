"""Run only via namespace.sh BOX BINARY python3 -IB /tmp/matrix.py CASE."""
import os, pathlib, signal, socket, sys, time, urllib.parse
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, P, Terminal, answer, complete, dump, locate, outputs, project, setup, tool, users, wait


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
        assert old is None, f'post-rewind wire leaked stale previous_response_id: {old}'
        assert len(lab.wires)==3 and c!=lab.wires[1][0] and roles==[('user','ONE'),('assistant','answer-1'),('user','THREE')]


def live():
    baseline=project/'baseline';baseline.mkdir();dirty=project/'dirty';dirty.mkdir();pids=dirty/'pids';probe=P('/tmp/project/turn3.result')
    def reply(b,i,c):
        if b['input'][-1].get('role')!='user':return one('complete_'+str(i),answer('boundary '+str(i)))
        text=users(b)[-1]
        if text=='must not cross rewind':return one('leaked-steering',answer('old steering'))
        if text=='BASE': cmd='cd baseline && export BASE_M3=old && printf baseline'
        elif text=='LIVE':cmd='cd ../dirty && export LEAK_M3=stale; printf "dirty side effect" > workfile; sleep 150 & p=$!; trap \'wait "$p"; exit 23\' TERM; printf "%s %s\\n" "$$" "$p" > pids; printf "running in %s" "$PWD"; wait "$p"'
        else:assert text=='PROBE';cmd='printf "%s:%s:%s\\n" "$PWD" "$BASE_M3" "${LEAK_M3-unset}" | tee /tmp/project/turn3.result'
        return one('call_'+str(i),tool(text,cmd))
    with Lab('live',reply) as lab, Terminal('live') as term:
        term.submit('BASE');sd=locate();m1,c1,_=lab.snapshot(sd,'turn1');assert m1['cwd']==str(baseline)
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
            log=lab.cli('-p','question','--json-events');sd=locate(log[0]['session']);meta,ctx,hist=lab.snapshot(sd,'end');c,b=lab.wires[-1]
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
        elapsed=time.monotonic()-started;meta,ctx,hist=lab.snapshot(locate(log[0]['session']),'complete');c,b=lab.wires[-1];assert elapsed>=481 and len(lab.wires)==2 and c==2 and prev(b) is None and users(b)==['wait once'] and 'hard-complete' in outputs(b)[0]['output'] and mark.read_text()=='x' and len(events(hist,'tool_exec'))==1
        fact(f'Tool boundary after {elapsed:.3f}s: closed WS #1; WS #2 full user + call + output; no duplicate Bash')


def drops():
    for mode in ['ws','sse']:
        for opt in [False,True]:
            name=f'drop-{mode}-{opt}';mark=project/name;call=tool('maybe','printf x >> '+str(mark));before=[]
            def reply(b,i,c):
                if i==1:return [{'type':'response.output_item.done','output_index':0,'item':call}],True
                if i==2:before.append(mark.exists());return one('r2',call)
                return one('ok',answer('complete'))
            with Lab(name,reply,mode=mode,retry=({'retry_on_midstream_drop':True} if opt else {})) as lab:
                log=lab.cli('-p','run','--json-events',code=int(not opt));m,ctx,h=lab.snapshot(locate(log[0]['session']),'end');turns=events(h,'model_turn');ts=events(h,'tool_exec');assert any('tool_ready' in x for x in log)
                if opt: assert before==[False] and mark.read_text()=='x' and len(ts)==1 and len(lab.wires)==3 and all(x['status']=='completed' for x in turns)
                else: assert not mark.exists() and len(ts)==0 and len(lab.wires)==1 and turns[-1]['status']=='incomplete' and ctx==''
                fact(f'{name}: requests={len(lab.wires)} premature=0, executions={len(ts)}, model_status={[x["status"] for x in turns]}')


if __name__=='__main__':
    setup();{'live':live,'prefix':prefix,'segment':segmentation,'hard':hard,'drops':drops}[sys.argv[1]]()
