"""Headless restarts and commands during three kinds of real in-flight work."""
import json, os, pathlib, subprocess, sys, threading, time
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, P, answer, complete, dump, exe, locate, project, setup, tool, users, wait


def walk(v):
    if isinstance(v,dict):yield v
    for x in v.values() if isinstance(v,dict) else v if isinstance(v,list) else ():yield from walk(x)


def main():
    setup();(project/'state').mkdir();check=project/'checked';active=project/'started';pending=threading.Event();release=threading.Event();state=['normal']
    verify = f'printf "%s:%s:%s:%s:%s" "$PWD" "$KEPT" "$TERM" "$DISPLAY" "$SSH_AUTH_SOCK" > {check}'
    expected_env = str(project/'state') + ':baseline:dumb::99:/tmp/agent.sock'
    def reply(b,i,c):
        if i==2:out=[tool('next',verify)]
        elif b['input'][-1].get('role')!='user':out=[answer('closed')]
        else:
            q=users(b)[-1]
            if q=='BASE':out=[tool('persist','cd state && export KEPT=baseline TERM=dumb DISPLAY=:99 SSH_AUTH_SOCK=/tmp/agent.sock')]
            elif q=='ALT':out=[tool('alternate', 'export KEPT=alternate')]
            elif q=='CHECK':out=[tool(f'verify-{i}', verify + f'; printf ":%s" "$FRESH" >> {check}')]
            # DESIGN §6: live rollback retires the call ID for the entire session.
            elif state[0]=='bash':out=[tool(f'unjoined-{i}',f'echo "$$" > {active}; sleep 40')]
            elif state[0]=='stream':
                def stream():
                    yield {'type':'response.output_text.delta','delta':'partial'};pending.set();release.wait(8);yield complete('discarded',answer('late answer'))
                return stream(),False
            else:raise AssertionError((q,state))
        return [complete('r'+str(i),*out)],False
    hand=lambda n:(503,'server_error') if state[0]=='retry' else (101,None)
    with Lab('headless',reply,handshake=hand,retry={'initial_delay_ms':15000,'max_delay_ms':15000}) as lab:
        sid=lab.cli('-p','BASE','--json-events')[0]['start']['session_id'];sd=locate(sid);meta1,ctx1,_=lab.snapshot(sd,'base');rn=lambda *args:lab.cli('--resume',sid,'--json-events',*args)
        assert check.read_text() == expected_env, check.read_text()
        check.unlink()
        os.environ.update(TERM='screen', DISPLAY=':1', SSH_AUTH_SOCK='/tmp/other.sock')
        rn('-p','/branch feature');rn('-p','ALT');meta2,_,_=lab.snapshot(sd,'alt')
        os.environ.update(KEPT='new base', FRESH='changed')
        rn('-p','/branch parked');rn('-p',f'/rewind {meta1["head"]}')
        restored=rn()[0]['start'];expected={'main':meta1['head'],'feature':meta2['head'],'parked':meta1['head']};assert restored['branch']=='parked' and {x['name']:x['head'] for x in restored['branches']}==expected and restored['meter']==meta1['usage']
        for branch in ('parked', 'feature', 'main'):
            if branch != 'parked':
                rn('-p', '/branch ' + branch)
            assert rn()[0]['start']['head'] == expected[branch]
            rn('-p', 'CHECK')
            value = expected_env.replace('baseline', 'alternate') if branch == 'feature' else expected_env
            assert check.read_text() == value + ':changed', check.read_text()
            check.unlink()
            assert 'previous_response_id' not in lab.wires[-2][1]
            assert users(lab.wires[-2][1]) == (['BASE', 'ALT', 'CHECK'] if branch == 'feature' else ['BASE', 'CHECK'])
        print('headless restart: rewind and branch restore older deltas over the new environment', flush=True)
        for work in ('stream','bash','retry'):
            for cmd in (f'/rewind {meta1["head"]}','/branch saved root','/segment','/clear'):
                state[0]='normal';rn('-p',f'/branch main {meta1["head"]}');state[0]=work;release.clear();pending.clear();active.unlink(missing_ok=True)
                p=subprocess.Popen([exe,'--resume',sid,'-p','ACTIVE','--json-events'],cwd=project,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
                seen=[];ready=threading.Event()
                def collect():
                    for ln in p.stdout:
                        ev=json.loads(ln);seen.append(ev)
                        if 'retrying' in ev:ready.set()
                th=threading.Thread(target=collect);th.start()
                try:
                    if work=='stream':assert pending.wait(5)
                    elif work=='bash':wait(active.exists,'real Bash alive')
                    else:assert ready.wait(5)
                    before=lab.gets;at=time.monotonic();p.stdin.write(json.dumps({'control':cmd})+'\n{"cancel":true}\n');p.stdin.close();rc=p.wait(6);elapsed=time.monotonic()-at;assert rc==130 and elapsed<5,(work,cmd,rc,p.stderr.read())
                    th.join(2);assert not th.is_alive()
                    statuses=[e['status'] for e in seen if 'status' in e]
                    result, = [i for i, e in enumerate(seen) if 'result' in e]
                    nav, = [i for i, e in enumerate(seen) if e.get('reconciled', {}).get('action') == cmd.split()[0][1:]]
                    assert result < nav and seen[result]['result']['stop_reason'] == 'cancelled', seen
                    lab.record({'work':work,'control':cmd,'statuses':statuses,'exit':rc})
                    assert any('working' in s for s in statuses) and statuses[-1]=={'idle':{}},(work,cmd,statuses)
                    m,ctx,h=lab.snapshot(sd,work+'-'+cmd.split()[0][1:]);assert m['status']=='idle' and m['intents']==[]
                    kept=cmd=='/segment' # it starts at the head the cancel published; the others leave it
                    assert any(n['kind'].get('user_message',{}).get('text')=='ACTIVE' for n in h)==kept
                    if kept:assert m['head']==h[-1]['id']!=meta1['head'] and ctx!=ctx1
                    else:assert m['head']==('root' if cmd.startswith(('/branch','/clear')) else meta1['head']);assert not ctx if m['head']=='root' else ctx==ctx1
                    if work=='bash':
                        started, = [e['tool_started'] for e in seen if 'tool_started' in e]
                        # The cancelled result is durable even where the control then left it.
                        records=[json.loads(ln) for ln in (sd/'session.jsonl').read_text().splitlines()]
                        done=[v for v in walk(records) if v.get('call_id')==started and 'head_tail_output' in v]
                        assert len(done)==1 and done[0]['cancelled'], done
                    if work=='retry':assert lab.gets==before
                    print(work,cmd,'->',m['branch'],m['head'],f'{elapsed:.3f}s',flush=True)
                finally:
                    release.set();p.stdin.close()
                    if p.poll() is None:p.kill();p.wait()
                    th.join(1)

if __name__=='__main__':main()
