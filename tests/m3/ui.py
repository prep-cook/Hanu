"""A single disposable hc server exercises the real vaxis alternate-screen frontend."""
import json, os, pathlib, subprocess, sys, threading, time
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, P, answer, complete, dump, locate, outputs, project, records, setup, tool, users, wait, write_png


def main():
    setup();trace=(records/'hc.jsonl').open('w',buffering=1);ui='m3-ui';pid=None;started=threading.Event();release=threading.Event()
    def hc(*args):
        cp=subprocess.run(['/tmp/bin/hc',*args],stdin=subprocess.DEVNULL,capture_output=True,text=True,timeout=30)
        trace.write(json.dumps({'args':args,'stdout':cp.stdout,'stderr':cp.stderr,'rc':cp.returncode},ensure_ascii=False)+'\n');assert cp.returncode==0,(args,cp.stdout[-900:],cp.stderr);return json.loads(cp.stdout) if cp.stdout.lstrip().startswith(('{','[')) else cp.stdout
    def screen():return hc('read','--json','--lines','0',ui)['text']
    # A frame may be read while it is still being drawn, so wait for all of its parts at once.
    def find(s,*also,gone=()):return wait(lambda:(lambda text:text if all(x in text for x in (s,*also)) and not any(x in text for x in gone) else None)(screen()),(s,*also))
    def status(s):return wait(lambda:(lambda o:o if (o.get('status') or {}).get('state')==s else None)(hc('get','--json',ui)),s)
    def send(s):hc('send',ui,s)
    def keys(*k):hc('keys',ui,*k)
    def launch(*args):
        o=hc('run','--bg','--no-parent','--no-notify','--name',ui,'--cwd',str(project),'hanu',*args);assert o['state']=='live';status('idle')
    def check_idle():
        proc=P('/proc')/str(status('idle')['pid'])
        def ticks():return tuple(map(int,(proc/'stat').read_text().split()[13:15]))
        time.sleep(.3);before=ticks();time.sleep(1.2)
        delta=tuple(end-start for start,end in zip(before,ticks()))
        print('idle 1.2s delta (utime, stime):',delta,flush=True)
        assert delta==(0,0)
    def exit_ui():
        keys('ctrl+c','ctrl+c');o=wait(lambda:(lambda o:o if o['state']=='finished' else None)(hc('get','--json',ui)),'finished');assert o['exit_code']==0
    card=r'''cd known && export BASE_M3=old
printf '%s\n' '{"kind":"note","text":"summary before card"}' > "$HANU_CONTEXT_FILE"
printf '\033[31mPAGER-BEGIN\033[0m\n'
for ((i=0;i<1600;i++)); do printf 'row-%04d public archive, not just the folded head or tail 1234567890\n' "$i"; done
printf '\033]2;FAKE_TITLE\007PAGER-END\n' '''
    (project/'known').mkdir(); cipher={'type':'reasoning','id':'rs','encrypted_content':'synthetic-opaque','summary':[]}
    write_png(project/'known'/'pair.png')
    rich='FORK-ANSWER\n## Summary\n| Name | Count |\n|:---|---:|\n| **界** | `7` |\n![pair](pair.png)'
    def reply(b,i,c):
        if b['input'][-1].get('role')!='user':items=[answer('BASE-ANSWER' if outputs(b)[-1]['call_id']=='card' else 'CHECKED')]
        else:
            u=users(b)[-1]
            if u=='BASECARD':items=[cipher,tool('card',card)]
            elif u=='OTHER':items=[answer(rich)]
            elif u=='CHECK':items=[tool('check',r'''printf '%s:%s\n' "$PWD" "$BASE_M3" > /tmp/project/checked''')]
            elif u=='HOLD':
                def stream():
                    yield {'type':'response.output_text.delta','delta':'stream in flight'};started.set();release.wait(15);yield complete('discarded',answer('LATE-UNWANTED'))
                return stream(),False
            else:raise AssertionError(u)
        return [complete('r'+str(i),*items)],False
    multiline = 'first line\nsecond line'
    def fullscreen_reply(b, i, c):
        if i == 1:
            cmd = 'cd known && printf "%s:%s" "$HC_TEST" "$REX_TEST" > inherited'
            return [complete('full1', tool('cd', cmd))], False
        if i == 2:
            return [complete('full2', answer('EARLY-HC'))], False
        def events():
            yield {'type':'response.output_text.delta', 'delta':'in flight HC'}
            started.set()
            release.wait(20)
            text = '\n'.join(f'visible-{n}' for n in range(150))
            yield complete('full3', answer(text + '\nPUBLISHED-HC'))
        return events(), False

    def fullscreen():
        def visible(marker):
            find(marker)
            for n in ('0', '60'):
                text = hc('read', '--json', '--lines', n, ui)['text']
                assert text.count(marker) == 1 and '\x1b' not in text, (n, marker, text)
        hc('run', '--bg', '--no-parent', '--no-notify', '--name', ui, '--cwd', str(project),
           'env', 'HC_TEST=h', 'REX_TEST=r', 'HANU_TUI=fullscreen', 'hanu')
        status('idle')
        visible('Message Hanu…')
        check_idle()
        hc('send', '--if', 'idle', '--wait', '--timeout', '10', ui, multiline)
        status('done')
        visible('EARLY-HC')
        assert users(lab.wires[0][1]) == [multiline] and len(lab.wires) == 2
        assert (project/'known'/'inherited').read_text() == 'h:r'
        wait(lambda: status('done').get('foreground', {}).get('cwd') == str(project/'known'), 'committed cwd')
        send('stream')
        assert started.wait(5)
        status('working')
        visible('in flight HC')
        release.set()
        hc('wait', '--timeout', '10', ui)
        status('done')
        visible('PUBLISHED-HC')
        keys('home')
        visible('EARLY-HC')
        keys('ctrl+t')
        visible('Progress')
        keys('q')
        visible('EARLY-HC')
        keys('end')
        visible('PUBLISHED-HC')
        exit_ui()
        print('PASS fullscreen hc: active alternate grid at 0 and 60 lines', flush=True)

    full = sys.argv[1:] == ['fullscreen']
    with Lab('ui', fullscreen_reply if full else reply) as lab:
        try:
            start=hc('server','start');pid=start['pid'];assert pid>1 and start['live']==0 and start['finished']==0 and os.path.samefile(f'/proc/{pid}/exe','/tmp/bin/herdr-core')
            assert P('/tmp/run/herdr-core/default.sock').is_socket() and not hc('ls','--all')['terminals'];print('exclusive disposable hc',start,flush=True)
            if full: return fullscreen()
            launch();sd=locate();meta=lambda:json.loads((sd/'meta.json').read_text())
            find('Message Hanu…','◆ Hanu');check_idle()
            keys('ctrl+o');find('Transcript');keys('ctrl+o')
            assert 'Transcript' not in find('Message Hanu…');status('idle')
            journal=sd/'session.jsonl';before=journal.read_bytes()
            send('/image absent.png');find('absent.png (unavailable)')
            send('/image https://invalid.test/a');find('https://invalid.test/a (unavailable)')
            assert not lab.wires and journal.read_bytes()==before
            send('/help');helptext=find('Large paste');assert 'Send & queue' in helptext and 'Ctrl+O' in helptext and '/logs' in helptext and 'do not revert workspace files' in helptext
            assert all(key in helptext for key in ['Ctrl+R','search history','Ctrl+A / Ctrl+E','Ctrl+U / Ctrl+K','Ctrl+W','Alt+B / Alt+F'])
            keys('q');find('Message Hanu…')
            keys('/');txt=find('Session','❯ /clear');assert txt.index('Session')<txt.rindex('❯ /')
            keys('up');find('❯ /export','Help');keys('esc');keys('ctrl+u');find('Message Hanu…')
            send('BASECARD');status('done');m1,c1,h1=lab.snapshot(sd,'base');assert m1['cwd']==str(project/'known') and m1['context_edits']==1 and m1['usage']['turn']==2
            log=next((sd/'artifacts').glob('*.log'));assert log.stat().st_size>49152
            keys('ctrl+p');find('PAGER-BEGIN','artifacts/');keys('end');find('PAGER-END');keys('home');find('PAGER-BEGIN')
            keys(*(['pagedown']*12));mid=screen();assert 'PAGER-BEGIN' not in mid and 'PAGER-END' not in mid and 'row-' in mid;keys('pageup');keys('q');txt=find('Message Hanu…')
            assert 'Bash log pager' not in txt and not any(hint in txt for hint in ('^O', '^P', '● idle', '● done'))
            assert '● Bash(cd known' in txt and 'lines' in txt and '(Ctrl+O to expand)' in txt and '╭─ Bash' not in txt and 'PAGER-END' not in txt
            # Idle: no status row, a breathing row, the composer between rules, the footer.
            rows=txt.splitlines();c=max(i for i,line in enumerate(rows) if line.startswith('❯'))
            assert not rows[c-2].strip(), 'missing transcript breathing row'
            assert set(rows[c-1])==set(rows[c+1])=={'─'} and rows[c].startswith('❯ Message Hanu')
            assert rows[c+2].startswith('◆ Hanu') and 'ctx 10/?' in rows[c+2] and 'turn ' not in rows[c+2]
            # Ctrl+O: the transcript viewer, every cell expanded; Ctrl+O again closes it.
            keys('ctrl+o');find('PAGER-END','Transcript');keys('ctrl+o');assert 'PAGER-END' not in find('Message Hanu…')
            send('/context');find('r file order','Context','turn 2','edits 1','1 blob','summary before card','file ')
            keys('i');find('Context · working/context.jsonl (read only)','8 MiB','1 blob','edits 1','env ','turn 2','summary before card');keys('end');keys('home');keys('esc');find('r file order');keys('esc');find('BASE-ANSWER')
            size=journal.stat().st_size;send('/image pair.png');find('pair.png · 2×2','▀▀')
            assert len(lab.wires)==2 and journal.stat().st_size==size
            send('/branch feature');find('(feature)');assert journal.stat().st_size==size;send('OTHER');status('done');m2,_,_=lab.snapshot(sd,'feature');assert m1['head']!=m2['head']
            find('pair · 2×2');txt=hc('read','--json','--lines','60',ui)['text']
            # 60 lines of native scrollback: the committed answer is printed there once.
            assert all(part in txt for part in ['FORK-ANSWER','Summary','│ Name','├','┼','│ 界','7 │','pair · 2×2','▀▀']),txt
            assert txt.count('FORK-ANSWER')==1,txt
            assert all(part not in txt for part in ['## Summary','**界**','`7`','![pair]','\x1b']),txt
            send('/context');find('r file order');keys('i');find('**界**','![pair](pair.png)');keys('esc');find('r file order');keys('esc');find('Message Hanu…')
            send('/branch stash');find('(stash)');size=journal.stat().st_size
            send('/rewind');txt=find('committed boundary tree');compact=' '.join(txt.split());assert all(s in compact for s in ['Rewinds the conversation only','Workspace files and Git are not reverted','[feature]','[*stash]']),compact
            keys('pageup','pagedown','up','enter');find('(stash)','10/?','BASE-ANSWER',gone=('FORK-ANSWER','turn 2'));mr,cr,_=lab.snapshot(sd,'selected');assert mr['head']==m1['head'] and cr==c1 and mr['usage']==m1['usage'] and journal.stat().st_size==size
            expected={'main':m1['head'],'feature':m2['head'],'stash':m1['head']};assert {x['name']:x['head'] for x in mr['branches']}==expected
            wait(lambda:hc('get','--json',ui).get('foreground',{}).get('cwd')==m1['cwd'],'foreground cwd sample');print('picker selected committed ancestor; restored viewport + telemetry; branch table:',expected,flush=True)
            # The dropped message is in the composer, unsent.
            find('❯ OTHER');keys('ctrl+u');find('Message Hanu…')
            # Esc in a modal during a real partial stream must NOT cancel that stream.
            send('HOLD');assert started.wait(4);status('working');send('/context');find('r file order');keys('i');find('8 MiB');keys('esc');find('r file order');keys('esc');find('stream in flight');status('working');send('/rewind');find('committed boundary tree');keys('q');status('working');send('/segment');status('idle');release.set();assert meta()['head']==m1['head'] and 'LATE-UNWANTED' not in screen()
            exit_ui();ui='m3-restored';launch('--resume',sd.name);find('(stash)','10/?','BASE-ANSWER',gone=('FORK-ANSWER','turn 2'))
            keys('up');find('❯ BASECARD');keys('down');find('❯ Message Hanu')
            wait(lambda:hc('get','--json',ui).get('foreground',{}).get('cwd')==m1['cwd'],'foreground cwd sample');send('/pager');find('PAGER-BEGIN');keys('esc');send('/branch feature');find('FORK-ANSWER')
            keys('up');find('❯ /branch feature');keys('up');find('❯ /pager');keys('up');find('❯ BASECARD');keys('down','down','down');find('❯ Message Hanu')
            before=meta()['epoch'];send('/segment');wait(lambda:meta()['epoch']!=before,'segment reset');status('idle');send('CHECK');status('done');assert (project/'checked').read_text().strip()==m1['cwd']+':old'
            replay=lab.wires[-2][1];assert users(replay)==['BASECARD','OTHER','CHECK'] and 'previous_response_id' not in replay
            assert replay['input'][0]=={'role':'assistant','content':'[context note]\nsummary before card'}
            # An earlier, restored exit=0 call must still open its full archive, not its preview or the latest inline result.
            keys('ctrl+p');find('Bash calls · logs','2/2','#1 OK $ cd known','#2 OK $ printf','[log]')
            # hc can sample a partial repaint. Wait for the new footer, then check the archive in the same frame.
            keys('up','enter');find('b calls','artifacts/','PAGER-BEGIN')
            keys(*(['pagedown']*12));mid=screen();assert 'row-' in mid and 'PAGER-BEGIN' not in mid and 'bytes omitted' not in mid
            keys('b');find('Bash calls · logs','1/2');keys('esc');find('CHECKED')
            send('/logs');find('Bash calls · logs','2/2');keys('enter');find('inline output');keys('q');find('CHECKED')
            send('/clear');status('idle');find('Message Hanu…');mc,cc,hcrows=lab.snapshot(sd,'cleared');assert mc['head']=='root' and cc=='' and len(hcrows)==1 and mc['cwd']==str(project) and mc['usage']['turn']==0;exit_ui()
            print(f'hc: zero idle ticks, local previews, Markdown, tables, raw context, 60-line read, help, spill {log.stat().st_size} bytes, page/home/end, multi-call log picker, context, modal Esc/q while working, branch/segment/clear and TUI restart passed',flush=True)
        finally:
            release.set()
            if pid is not None:
                assert hc('server','status')['pid']==pid and os.path.samefile(f'/proc/{pid}/exe','/tmp/bin/herdr-core')
                for t in hc('ls','--all')['terminals']:
                    assert t['name'] in ('m3-ui','m3-restored')
                    if t['state']=='live':hc('kill',t['address'])
                assert hc('server','stop')['stopped'];print('ONLY disposable server stopped',pid,flush=True)

if __name__=='__main__':main()
