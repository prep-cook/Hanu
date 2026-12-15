"""Byte oracle: Tab completion, wheel input, bounded archive and resumed OSC cwd."""
import base64, json, os, pathlib, re, socket, subprocess, sys, termios, threading, time
from unittest.mock import patch
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, exe, locate, outputs, project, setup, tool, users, wait, write_png


def main():
    setup();(project/'bounded').mkdir()
    cmd="""cd bounded && python3 -c 'import sys; w=sys.stdout.buffer.write; w(b"\\x1b]2;UNTRUSTED-CAPTION\\x07"); [w(("line-%05d " % i + ("\\x1b[1mFail\\x1b[0med" if i in (10200,18500) else "b"*48) + "\\n").encode()) for i in range(20000)]; w(b"UNIQUE-REAL-EOF\\n")'"""
    def reply(b,i,c):return [complete(str(i),tool('big',cmd) if i==1 else answer('finished'))],False
    with Lab('bound',reply) as lab:
        with Terminal('bounded') as term:
            idle=term.raw.index(term.osc('idle'))
            assert b'\x1b_Gi=31,' in term.raw[:idle] and b'Ask a question' in term.raw[:idle] and b'\x1b[?2026l' in term.raw[:idle]
            term.submit('BIG');sd=locate();log=next((sd/'artifacts').glob('*.log'));size=log.stat().st_size;cap=512*1024;assert size>2*cap
            def key(data,marker):
                at=len(term.raw);os.write(term.fd,data);term.until(at,[marker]);return bytes(term.raw[at:])
            page=len(term.raw);key(b'/pag\t\r',b'512 KiB');assert b'bytes 0..524288' in term.raw[page:];assert b'UNTRUSTED-CAPTION' not in term.raw[page:] and b'\x1b]2;UNTRUSTED-CAPTION' not in term.raw
            tick=b'\x1b[?2026l'
            term.until(term.raw.index(b'512 KiB',page),[tick])
            def first_line(tail=False,offset=0):
                # A one-column resize requests a full paint instead of a vaxis cell diff.
                # Both widths fit every numbered body row, so neither wraps nor shifts the top.
                rows,cols=termios.tcgetwinsize(term.fd);at=len(term.raw)
                termios.tcsetwinsize(term.fd,(rows,111 if cols==110 else 110))
                term.until(at,[b'Bash log pager']);term.until(at,[b'line-'])
                start=term.raw.index(b'line-',at)+len(b'line-');term.until(start,[tick])
                frame=term.raw[at:];offset=size-cap if tail else offset
                assert f'bytes {offset}..{offset+cap} of {size}'.encode() in frame
                assert b'512 KiB window' in frame and (b'UNIQUE-REAL-EOF' in frame)==tail
                return int(term.raw[start:start+5])
            top=first_line();key(b'\x1b[<65;3;4M',tick);down=first_line()
            key(b'\x1b[<64;3;4M',tick);up=first_line()
            print('SGR 1006 pager first lines (start, down, up):',top,down,up,flush=True)
            assert (top,down,up)==(0,3,0),(top,down,up)
            # Reach the first seam via page keys. The partial last line counts once.
            page_rows=32-5  # wrapped archive label occupies two rows
            last=(cap-len(b'\x1b]2;UNTRUSTED-CAPTION\x07')+59)//60-page_rows
            key(b'\x1b[6~'*((last+page_rows-1)//page_rows),tick)
            assert first_line()==last
            key(b'\x1b[<65;3;4M',tick);assert first_line(offset=cap//2)==last+3
            key(b'\x1b[H',tick);assert first_line()==0
            key(b'/\x1b[200~failed\x1b[201~\r',b'match')
            def matched(line):
                at=len(term.raw);rows,cols=termios.tcgetwinsize(term.fd)
                termios.tcsetwinsize(term.fd,(rows,111 if cols==110 else 110))
                term.until(at,[b'Bash log pager']);term.until(at,[tick])
                frame=term.raw[at:];assert ('line-%05d'%line).encode() in frame and b'Failed' in frame,frame[-600:]
            matched(10200);key(b'n',tick);matched(18500);key(b'N',tick);matched(10200)
            print('middle window via PgDn + wheel; pasted /failed, n, N: 10200 18500 10200',flush=True)
            key(b'\x1b[F',tick);assert first_line(tail=True)>19900
            key(b'\x1b[H',tick);assert first_line()==0;key(b'q',b'Hanu')
            assert b'\x1b]52;' not in key(b'/copy bash\r', b'OSC 52 limit is 1 MiB')
            key(b'\x0f',b'UNIQUE-REAL-EOF');key(b'\x1b[H','L · End ↓'.encode())
            key(b'/help\r', b'/rewind [ID]')
            help_at=len(term.raw);termios.tcsetwinsize(term.fd,(33,112));term.until(help_at,[b'n/N next/previous'])
            assert b'/theme [main|moon|dawn|mist]' in term.raw[help_at:]
            key(b'q',b'Hanu');key(b'/rew\t\r',b'committed boundary tree');key(b'\x1b',b'Hanu');key(b'/con\t\r',b'(read only)');key(b'q',b'Hanu');assert len(lab.wires)==2
        # A project may select a theme but cannot supply (or poison) the palette.
        shadow=project/'.hanu/themes';shadow.mkdir();(shadow/'moon.json').write_text('{')
        with Terminal('raw-resumed',['--resume',sd.name,'--theme','moon']) as term:
            cwd=str(project/'bounded').encode();assert b'\x1b]7;file://'+socket.gethostname().encode()+cwd+b'\x1b\\' in term.raw and b'\x1b]2;'+cwd+b'\x1b\\' in term.raw
            colors={
                b'main':(b'31;29;46',b'224;222;244'),
                b'moon':(b'42;39;63',b'224;222;244'),
                b'dawn':(b'255;250;243',b'87;82;121'),
                b'mist':(b'229;239;246',b'51;65;85'),
            }
            def truecolor(frame,name):
                tool_bg,text=colors[name]
                assert b'\x1b[48;2;'+tool_bg+b'm' not in frame and b'\x1b[38;2;'+text+b'm' in frame
                if name==b'mist':
                    user=frame[:frame.index(b'BIG')]
                    assert b'\x1b[48;2;212;228;244m' in user and b'\x1b[38;2;30;75;107m' in user
                assert b'\x1b[48:2:' not in frame and b'\x1b[38:2:' not in frame
            truecolor(term.raw,b'moon')
            def switch(keys,name):
                # Paint the draft first: otherwise vaxis can reuse the unchanged
                # "theme: " prefix (and even part of the next name) across frames.
                at=len(term.raw);os.write(term.fd,keys)
                draft=b'/theme '+name if keys.endswith(b'\t') else b'/theme'
                term.until(at,[draft]);term.until(term.raw.index(draft,at),[tick])
                at=len(term.raw);os.write(term.fd,b'\r');hint=b'theme: '+name
                term.until(at,[hint]);term.until(term.raw.index(hint,at),[tick])
                truecolor(term.raw[at:],name)
            for name in (b'dawn',b'mist',b'main',b'moon'):switch(b'/theme',name)
            switch(b'/theme da\t',b'dawn');switch(b'/theme mi\t',b'mist')
            themes=pathlib.Path(os.environ['XDG_CONFIG_HOME'])/'hanu/themes';themes.mkdir(parents=True)
            (themes/'sky.json').write_text('{"base":"mist","colors":{"tool_bg":"#123456","text":"#456789"}}')
            colors[b'sky']=(b'18;52;86',b'69;103;137')
            switch(b'/theme sk\t',b'sky')
            assert len(lab.wires)==2
            write_png(project/'bounded'/'pair.png')
            at=term.submit('/image pair.png',None);term.until(at,['▀'.encode()]);term.until(at,[tick])
            upload=b'\x1b_Gf=24,s=2,v=2,i=1;';placement=b'\x1b_Ga=p,i=1'
            assert upload not in term.raw
            at=len(term.raw);os.write(term.fd,b'\x1b_Gi=31;OK\x1b\\');term.until(at,[placement]);term.until(at,[tick])
            assert term.raw.count(upload)==1 and term.raw.count(placement)==1
            os.write(term.fd,b'\x1b_Gi=1;OK\x1b\\');term.pump(.2)
            assert term.raw.count(placement)==1  # no placement ACK -> repaint loop
            at=term.submit('/clear','idle');term.until(at,[b'\x1b_Ga=d,d=I,i=1;']);assert len(lab.wires)==2
        # Invalid selections must fail before entering the alternate screen.
        (themes/'moon.json').write_text('{')
        master,slave=os.openpty()
        try:
            prior=set(sd.parent.iterdir())
            for resume in ([],['--resume',sd.name]):
                for args in ([],['absent'],['moon']):
                    proc=subprocess.run([exe,*resume,'--theme',*args],cwd=project,stdin=slave,stdout=slave,stderr=subprocess.PIPE,timeout=5)
                    want=b"error: option '--theme' needs a value" if not args else b'error: InvalidTheme'
                    assert proc.returncode==(2 if not args else 1) and want in proc.stderr,proc.stderr[-800:]
                    assert sd.is_dir() and set(sd.parent.iterdir())==prior
        finally:
            os.close(slave);os.close(master)
        print('real PTY: Tab opened three modals; bounded 512 KiB, both wheel directions, Home/End, Esc/q resumed OSC 7/2, first frame before idle, semicolon RGB on moon/dawn/mist/main/moon, distinct mist user colors, dawn/mist/user JSON Tab, invalid startup rejected, Kitty opt-in and cleanup; no extra creates',flush=True)
    check_links()
    check_selection()
    check_hierarchy()

def check_links():
    # All PATH entries, environment changes, processes and files are private to namespace.sh.
    url = b'https://example.test/a?x=$HOME&y=2;z=3'
    answer_text = '[open](' + url.decode() + ') [local](./a b#L7) [unsafe](javascript:alert(1))'
    tick = b'\x1b[?2026l'
    clip = b'\x1b]52;c;' + base64.b64encode(url) + b'\x1b\\'
    click = b'\x1b[<16;1;5M'
    opener = project/'xdg-open'
    receipt, release = project/'opened', project/'release'
    script = f'''#!{sys.executable}
import json, os, pathlib, sys, time
assert 'HANU_API_KEY' not in os.environ
with open('{receipt}','a') as f: print(json.dumps([os.getpid(), sys.argv[1:]]),file=f)
for i in range(800):
    if pathlib.Path('{release}').exists(): break
    time.sleep(.01)
sys.exit(int(pathlib.Path('{release}').read_text() or 0))
'''
    def reply(b,i,c): return [complete(str(i),answer(answer_text))],False
    with Lab('links',reply):
        for case in ('headless','ssh','missing','broken','local','failed','superseded','limit','shutdown'):
            receipt.unlink(missing_ok=True);release.unlink(missing_ok=True);opener.unlink(missing_ok=True)
            if case != 'missing':
                opener.write_text('#!/no/such/interpreter\n' if case == 'broken' else script)
                opener.chmod(0o700)
            env = dict(PATH=str(project), DISPLAY='' if case == 'headless' else ':42',
                       SSH_TTY='private' if case == 'ssh' else '', WAYLAND_DISPLAY='', SSH_CONNECTION='')
            with patch.dict(os.environ,env), Terminal('links-'+case) as term:
                at = term.submit('see ' + url.decode() + ').')
                term.until(at,[b'unsafe']);term.until(term.raw.index(b'unsafe',at),[tick])
                termios.tcsetwinsize(term.fd,(32,111))
                at = len(term.raw);term.until(at,[b'unsafe']);term.until(term.raw.index(b'unsafe',at),[tick])
                links = re.findall(rb'\x1b\]8;id=hanu-(\d+);([^\x1b]+)\x1b\\',term.raw[at:])
                assert len(links)==3 and links[0]==links[1] and links[0][1]==url,links
                assert links[2][1].startswith(b'file://') and links[2][1].endswith(b'/tmp/project/a%20b#L7'),links
                def send(data,marker):
                    start=len(term.raw);os.write(term.fd,data);term.until(start,[marker]);return start
                send(b'\x1b[<35;1;5M',b'\x1b]22;pointer\x1b\\')
                if case=='local':
                    # Both vaxis screens are replaced, but OSC 22 is terminal state.
                    for rows,shape in ((5,b'default'),(32,b'pointer')):
                        at=len(term.raw);termios.tcsetwinsize(term.fd,(rows,111))
                        term.until(at,[b'\x1b]22;'+shape+b'\x1b\\'])
                if case in ('local','failed','superseded','limit','shutdown'):
                    at=send(click,b'opening '+url)
                    wait(lambda:receipt.exists() and receipt.stat().st_size,'opener argv')
                    pid,argv=json.loads(receipt.read_text());proc=pathlib.Path('/proc')/str(pid)
                    assert argv==[url.decode()] and proc.exists() and b'opened ' not in term.raw[at:]
                    # Even a blocking desktop opener cannot block input or terminal updates.
                    send(b'\x1b[<35;1;1M',b'\x1b]22;default\x1b\\')
                    if case=='limit':
                        send(click*4,b'Link opener busy')
                        wait(lambda:receipt.read_text().count('\n')==4,'four openers')
                    if case=='superseded': send(b'/copy\r',b'copied ')
                    at=len(term.raw)
                    if case=='shutdown': term.exit()
                    else:
                        ready=release.with_suffix('.tmp')
                        ready.write_text('1' if case in ('failed','superseded') else '0');ready.rename(release)
                    wait(lambda:not proc.exists(),'opener reaped',3)
                    if case=='limit':
                        children=[pathlib.Path('/proc')/str(json.loads(line)[0]) for line in receipt.read_text().splitlines()]
                        assert len(children)==4
                        wait(lambda:not any(p.exists() for p in children),'all four reaped')
                        release.unlink();send(click,b'opening ')
                        wait(lambda:receipt.read_text().count('\n')==5,'slot reused')
                        release.touch()
                    if case in ('local','failed','superseded'):
                        # Diff may only include the changed suffix of "opening".
                        if case!='superseded': term.until(at,[tick])
                        at=len(term.raw);termios.tcsetwinsize(term.fd,(32,110))
                        expected={'local':b'opened '+url,'failed':b'open failed '+url,'superseded':b'copied '}[case]
                        term.until(at,[expected]);term.until(term.raw.index(expected,at),[tick])
                        if case!='failed': assert b'open failed' not in term.raw[at:]
                    assert clip not in term.raw
                    if case=='failed': assert b'\x1b]52;' not in term.raw
                else:
                    start=send(click,clip)
                    reason=b'opener unavailable' if case in ('missing','broken') else b'remote/no display'
                    term.until(start,[b'copied link ('+reason+b')'])
                    assert not receipt.exists() and term.raw.count(clip)==1
                    if case=='broken':
                        # Every failed spawn must release its slot.
                        for _ in range(4): send(click,clip)
                        assert term.raw.count(clip)==5
                    assert not any(p.read_text().strip() for p in pathlib.Path(f'/proc/{term.pid}/task').glob('*/children'))
            for frame in term.raw.split(tick):
                last=frame.rfind(b'\x1b]8;')
                assert last<0 or frame[last:].startswith(b'\x1b]8;;\x1b\\'),frame[last:last+120]
            print('PTY OSC 8 closed, Ctrl-click:',case,flush=True)

def check_selection():
    tick, thumb = b'\x1b[?2026l', '▕'.encode()
    osc = re.compile(rb'\x1b\]52;c;([A-Za-z0-9+/=]*)\x1b\\')
    prompt = 'select_word more words'
    output = 'BEGIN ' + '0'*120 + ' END\nLAST\tTAB    spaces\n'
    command = r"printf 'BEGIN %0120d END\nLAST\tTAB    spaces\n' 0"
    code = '\tfinal();    literal();\n'
    text = 'Answer\n```txt\nfirst\n```\n```zig\n' + code + '```\nTAIL-ANSWER'
    release = [threading.Event(), threading.Event()]
    def reply(b,i,c):
        if i <= 2: return [complete(str(i),tool('wrap',command) if i==1 else answer(text))],False
        def stream():
            yield {'type':'response.output_text.delta','delta':'WAITING'}
            release[i-3].wait(12)
            yield complete('discarded',answer('UNWANTED'))
        return stream(),False
    def sessions():return set(pathlib.Path('/tmp/data/hanu/sessions').glob('*/*/session.jsonl'))
    prior=sessions()
    with Lab('selection',reply) as lab, Terminal('selection') as term:
        def send(keys, marker=tick):
            at=len(term.raw);os.write(term.fd,keys);term.until(at,[marker]);return bytes(term.raw[at:])
        def clips(frame): return [base64.b64decode(b,validate=True).decode() for b in osc.findall(frame)]
        def copied(keys,expected):
            frame=send(keys,b'\x1b]52;c;'+base64.b64encode(expected.encode())+b'\x1b\\')
            assert clips(frame)==[expected],clips(frame)
        def resize(rows,cols=110):
            at=len(term.raw);termios.tcsetwinsize(term.fd,(rows,cols));term.until(at,[tick]);return bytes(term.raw[at:])
        at=term.submit(prompt);term.until(at,[b'TAIL-ANSWER']);term.until(term.raw.index(b'TAIL-ANSWER',at),[tick])
        assert thumb not in term.raw[at:]
        journal,=sessions()-prior
        sd=journal.parent;before=journal.read_bytes()
        # User rail to Bash group gap: one command, two hard output lines,
        # no group title, badges, box drawing, padding or soft-wrap newline.
        assert not clips(send(b'\x1b[<0;1;2M\x1b[<32;110;8M'))
        expected=prompt+'\n'+command+'\n'+output.replace('\t','    ').rstrip('\n')
        frame=send(b'\x1b[<0;110;8m',f'copied {len(expected)} chars'.encode())
        assert clips(frame)==[expected],clips(frame)
        click=b'\x1b[<0;5;2M\x1b[<0;5;2m'
        assert not clips(send(click))
        copied(click,'select_word');copied(click,prompt)
        assert not clips(send(b'\x1b[<0;9;2M\x1b[<0;9;2m'))
        copied(b'/cop\t\r',text);copied(b'/copy c\t\r',code);copied(b'/copy b\t\r',output)
        send(b'/pager\r',b'Bash log pager');copied(b'y',output)
        copied(b'\x1b[<0;1;4M\x1b[<32;5;4M\x1b[<0;5;4m','BEGIN');copied(b'y','BEGIN')
        assert not clips(send(b'/y',b'/y'))
        send(b'\x1b');send(b'q',b'TAIL-ANSWER')
        send(b'/context\r',b'(read only)');copied(b'y',(sd/'working/context.jsonl').read_text());send(b'q',b'TAIL-ANSWER')
        send(b'/help\r',b'Help');copied(b'\x1b[<0;1;3M\x1b[<32;6;3M\x1b[<0;6;3m','/retry');copied(b'y','/retry')
        assert thumb in resize(9)
        count=len(clips(term.raw))
        # Force a full paint for assertions: diffs can omit common letters.
        send(b'\x1b[<0;110;8M\x1b[<0;110;8m')
        assert b'y copy selection or loaded text' in resize(9,111)
        send(b'\x1b[<0;111;8M\x1b[<32;111;3M\x1b[<0;111;3m')
        assert b'/retry [on|off|status]' in resize(9)
        send(b'q',b'TAIL-ANSWER')
        assert thumb in resize(13)
        # Six transcript rows. The live thumb starts at the bottom. Drag up,
        # jump down via the bare track. Neither gesture is a copy event.
        send(b'\x1b[<0;110;7M\x1b[<32;110;2M\x1b[<0;110;2m')
        assert prompt.encode() in resize(13,111)
        send(b'\x1b[<0;111;7M\x1b[<0;111;7m')
        assert b'TAIL-ANSWER' in resize(13)
        assert thumb not in resize(32) and len(clips(term.raw))==count
        assert len(lab.wires)==2 and journal.read_bytes()==before
        send(b'draft',b'draft');send(b'\x1b[<0;3;\x03',b'Ask a question')
        try:
            for i,cancel in enumerate((b'\x1b',b'\x1b[<32;'+b'1'*600+b'\x03')):
                at=term.submit('HOLD','working');term.until(at,[b'WAITING'])
                copied(b'\x1b[<0;3;2M\x1b[<32;8;2M\x1b[<0;8;2m','select')
                send(cancel,term.osc('idle'));release[i].set()
        finally:
            for event in release:event.set()
        assert b'UNWANTED' not in term.raw and len(lab.wires)==4
        print('PTY selection: exact decoded OSC 52 on release, double/triple, clear, /copy completion, literal TAB vs spaces, pager/context/help y, track and thumb, unchanged journal, partial SGR + Ctrl-C idle/busy and busy Esc passed',flush=True)


def check_hierarchy():
    """Real dispatch + spill + streaming. Only read full sync frames, never screen diffs."""
    prompt = '<hc from="t86">Verify the workspace gate and report.</hc>'
    prose = 'Checking the workspace before the final gate.'
    answer_text = 'GATE COMPLETE. One optional file was absent.'
    prefix = 'g(){ git --no-optional-locks -C /tmp/project/very/long/repeated/workspace/location "$@"; }; '
    half = ('archive payload ' * 6 + '\n') * 2850
    archive = 'FIRST-62\n' + half + 'ARCHIVE-MIDDLE-62\n' + half + 'LAST-62\n'
    last = 'BEGIN-70\n' + 'TAB\tand    literal spaces\n' * 2400 + 'LAST-70\n'
    source = project / 'src'
    source.mkdir()
    (source / 'archive62.zig').write_text(archive)
    (source / 'final70.zig').write_text(last)
    commands = {}
    for n in range(1, 71):
        target = f'src/probe{n}.zig'
        if n == 41:
            cmd = 'test -e src/missing41.zig'
        elif n == 62:
            cmd = 'cat src/archive62.zig\n# raw multiline command, not the preview'
        elif n in (64, 70):
            (project / target).write_text(f'omitted\n2\n3\n4\n5\nLIVE-{n}\n')
            cmd = f'cat {target}; touch reached{n}; '
            if n == 64:
                cmd += 'while [[ ! -e pulse ]]; do sleep .05; done; echo EXTRA-64; '
            cmd += f'while [[ ! -e release{n} ]]; do sleep .05; done'
            if n == 70:
                cmd += '; cat src/final70.zig'
        else:
            (project / target).write_text(f'content {n}\n')
            cmd = 'cat ' + target
        commands[n] = prefix + cmd

    def reply(body, i, conn):
        assert i <= 6
        if i == 5:
            assert users(body)[-1] == 'READY BURST'
            # A known missing cwd yields a real receipt without an exit code.
            bad = tool('missing-cwd', 'pwd')
            bad['arguments'] = json.dumps(dict(command='pwd', cwd='absent-queue-directory'))
            busy = tool('busy', 'echo LIVE-QUEUE; while [[ ! -e finish-queue ]]; do sleep .05; done')
            batch = [bad, busy] + [tool(f'queued{n}', f'true queue-{n}') for n in range(100)]
            ready = [dict(type='response.output_item.done', output_index=n, item=item)
                     for n, item in enumerate(batch)]
            return [*ready, complete('r5', *batch)], False
        if i == 6:
            assert outputs(body)[-1]['call_id'] == 'queued99'
            return [complete('r6', answer('QUEUE DONE'))], False
        if i == 1:
            assert users(body) == [prompt]
        else:
            assert outputs(body)[-1]['call_id'] == f'k{(1,64,70)[i-2]}'
        calls = [tool(f'k{n}', commands[n], 120) for n in (range(1, 2), range(2, 65), range(65, 71), ())[i-1]]
        pkt = complete(f'r{i}', *calls) if calls else complete('r4', answer(answer_text))
        pkt['response']['usage']['input_tokens'] = 209000
        events = [{'type':'response.output_text.delta', 'delta':prose}] if i == 1 else []
        return [*events, pkt], False

    sessions = lambda: set(pathlib.Path('/tmp/data/hanu/sessions').glob('*/*/session.jsonl'))
    before = sessions()
    with Lab('hierarchy', reply) as lab, Terminal('hierarchy', ['--theme','mist','--context-window','922000']) as t:
        journal, = sessions() - before
        start, end = b'\x1b[?2026h', b'\x1b[?2026l'

        def send(keys, marker=end):
            at = len(t.raw)
            os.write(t.fd, keys)
            t.until(at, [marker])
            return bytes(t.raw[at:])

        def full(height=26, width=108):
            # Perturb height only: the returned frame is exactly 108 columns.
            if termios.tcgetwinsize(t.fd) == (height, width):
                full(height+1, width)
            at = len(t.raw)
            termios.tcsetwinsize(t.fd, (height, width))
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                t.until(at, [start], deadline-time.monotonic())
                pos = t.raw.index(start, at) + len(start)
                t.until(pos, [end], deadline-time.monotonic())
                at = t.raw.index(end, pos)
                raw = bytes(t.raw[pos:at]).decode()
                rows = re.split(r'\x1b\[\d+;1H', raw)[1:]
                if len(rows) != height:
                    continue
                return [re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', row).rstrip() for row in rows], rows
            raise AssertionError(('no full frame', height, width))

        def copied(keys, expected):
            marker, st = b'\x1b]52;c;', b'\x1b\\'
            at = len(t.raw)
            send(keys, marker)
            pos = t.raw.index(marker, at) + len(marker)
            t.until(pos, [st], 3)
            clip = base64.b64decode(t.raw[pos:t.raw.index(st, pos)], validate=True).decode()
            t.until(t.raw.index(st, pos), [end])  # do not mistake copy feedback for the next Esc repaint
            assert clip == expected, ('OSC 52 mismatch', clip[:100], expected[:100], len(clip), len(expected))

        full()
        began = time.monotonic()
        at = t.submit(prompt, 'working')
        t.until(at, [b'LIVE-64'], 5)
        live, raw = full()
        elapsed = time.monotonic()-began
        print(f'108x26 live after {elapsed:.3f}s\n'+'\n'.join(live), flush=True)
        assert elapsed < 5
        screen = '\n'.join(live)
        assert all(label in screen for label in ['┃ hc:t86  Verify the workspace gate and report.', prose,
            '│ ▾ Bash · 64 calls · 1 exit≠0 · 1 running', '^O all · ^P logs',
            '… 60 earlier calls (59 ok · 1 exit≠0)', 'exit=1', '#41 · log', 'LIVE-64', 's/120s']), screen
        assert all('… cat src/'+name in screen for name in ['probe61.zig', 'archive62.zig', 'probe63.zig', 'probe64.zig']), 'prefix hides target filenames'
        assert not any(x in screen for x in ('╭─ Bash', '╰─', 'failed', '✗', '✓', 'g(){', '<hc ', 'omitted', 'ms ·'))
        assert 'working ' in live[21] and live[21].endswith('^O all · ^P logs · /context'), 'status above composer'
        assert live[22] == live[24] == '─'*108 and live[23].startswith('↳ ')
        assert live[25].startswith('◆ Hanu  /tmp/project (main)') and '━━────── ~22%  209k/922k' in live[25] and 'fixture · ' in live[25]
        assert live[0] == live[20] == '' and live[1].startswith('┃ hc:t86')
        assert '48;2;' not in raw[0] and '48;2;212;228;244m' in raw[1]
        assert [int(m[1]) for row in live if (m := re.match(r'│ #(\d+) ', row))] == [61, 62, 63]
        title = next(row for row in live if '64 calls' in row)
        assert title.endswith('──') and '^O' not in title and '^P' not in title
        assert screen.count('^O all') == screen.count('^P logs') == 1
        running = next(i for i,row in enumerate(live) if 'probe64.zig' in row)
        assert re.search(r'out \d+s ago · \d+s/120s', live[running]), live[running]
        bg = '48;2;229;239;246m'
        assert [i for i,row in enumerate(raw) if bg in row] == [running]
        amber = next(row for row in raw if 'exit=1' in row)
        assert '38;2;154;96;22m' in amber and '38;2;166;61;87m' not in amber
        y, row = next((y,row) for y,row in enumerate(live, 1) if 'probe63.zig' in row)
        selected = '… cat src/probe63.zig'
        x = row.index(selected)+1
        right = x+len(selected)-1
        copied(f'\x1b[<0;{x};{y}M\x1b[<32;{right};{y}M\x1b[<0;{right};{y}m'.encode(), selected)
        print('exact visible drag:',selected,flush=True)

        send(b'\x0f')
        expanded, _ = full(82)
        numbers = [int(m[1]) for row in expanded if (m:=re.match(r'│ #(\d+) ', row))]
        assert numbers == list(range(1,65)), numbers
        assert all('ms · ' in row and 'L' in row for row in expanded if row.startswith('│ #') and not row.startswith('│ #64 '))
        assert '^O fold' in '\n'.join(expanded)
        print('expanded:', next(row for row in expanded if '#62 ' in row), flush=True)
        full()
        send(b'\x1b[5~')  # PgUp within the expanded group in the original 108x26 pane
        original = full()[0]
        assert original[0] == original[20] == '' and any('▕' in r for r in original[1:20])
        assert re.match(r'│ #\d+ ', original[1]) and '↑ ' in original[21]
        at = len(t.raw)
        (project / 'pulse').touch()
        t.until(at, [b'new output'], 4)
        pulsed = full()[0]
        assert pulsed[1] == original[1] and '↓ new output' in pulsed[21], (original[1], pulsed)
        print('108x26 stable history during live delta:',pulsed[1],pulsed[21],flush=True)
        send(b'\x1b[F', b'EXTRA-64')
        send(b'\x0f')
        assert 'earlier calls' in '\n'.join(full()[0])
        send(b'\x10', b'Bash calls')
        send(b'\x1b[A\x1b[A')
        logs, _ = full()
        assert '62/64' in logs[0] and any('#62 OK $g(){ git --no-optional-locks' in row for row in logs)
        send(b'f')
        issues = full()[0]
        assert '1/1' in issues[0] and '#41 exit=1' in issues[2] and 'retained' in issues[-1]
        send(b'/missing41')
        assert '1/1' in full()[0][0]
        send(b'\rc')
        copied(b'y', commands[41])
        send(b'\x1b', '▸'.encode())  # wait for the picker, not a pending diff or the Esc deadline
        restored = full()[0]
        assert '1/1' in restored[0] and '#41 exit=1' in restored[2] and 'f issues' in restored[-1] and '/missing41' in restored[-1]
        send(b'f/\x1b[200~cbfqynN/\x1b[201~')
        empty = full()[0]
        assert '0/0' in empty[0] and 'cbfqynN/' in empty[-1] and not any(' $' in row for row in empty)
        send(b'\x1b', '▸'.encode())
        assert '/missing41' in full()[0][-1]
        send(b'/ARCHIVE-MIDDLE-62')
        assert '0/0' in full()[0][0], 'the list must not walk unretained spill data'
        send(b'\r/FIRST-62')
        matched = full()[0]
        assert '1/1' in matched[0] and '#62 OK' in matched[2] and 'retained' in matched[-1]
        send(b'\r/#62\rc')
        command_page = full()[0]
        assert 'Bash command' in command_page[0] and 'c command' not in command_page[-1]
        copied(b'y', commands[62])
        send(b'b')
        restored = full()[0]
        assert '1/1' in restored[0] and '#62 OK' in restored[2] and '/#62' in restored[-1]
        send(b'\r', b'512 KiB')
        header = '\n'.join(full()[0])
        assert 'FIRST-62' in header and 'bytes 0..524288' in header
        send(b'\x1b[F', b'LAST-62')
        send(b'\x1b', '▸'.encode())  # wait for the picker, not a pending diff or the Esc deadline
        restored = full()[0]
        assert '1/1' in restored[0] and '#62 OK' in restored[2] and '/#62' in restored[-1]
        send(b'q')
        print('live f and /: issues #41, retained output and ordinal #62, empty paste, c/b and pager/Esc restored', flush=True)
        print('picker #62: exact multiline command via c/y; archive first 512 KiB + real EOF',flush=True)

        # Six transcript lines, so scrolling three rows targets the oldest
        # live-tail success. It is not an anomaly, nor explicitly expanded.
        full(13)
        send(b'\x1b[<64;2;2M')
        pin = full(13)[0][1]
        assert pin.startswith('│ #61 · … cat src/probe61.zig'), pin
        (project / 'release64').touch()
        wait(lambda: (project / 'reached70').exists(), 'seventieth command')
        anchored = full(13)[0]
        assert anchored[1] == pin, ('call anchor drift', pin, anchored)
        assert '↓ new output' in anchored[8], anchored
        print('pin #61 across 64→70:',pin,anchored[8],flush=True)
        send(b'\x1b[F')
        current = '\n'.join(full()[0])
        assert 'probe61.zig' not in current and 'probe70.zig' in current and 'new output' not in current
        at = len(t.raw)
        (project / 'release70').touch()
        t.until(at, [t.osc('done')])
        finished, quiet_raw = full()
        assert all(bg not in row for row in quiet_raw) and finished[0] == finished[20] == ''
        assert finished[21].endswith('^O expand · ^P logs · /context')
        print('108x26 done:\n'+'\n'.join(row for row in finished if row),flush=True)
        assert sum(row.startswith('│') for row in finished)==2 and answer_text in finished
        assert '▸ Bash · 70 calls · 1 exit≠0' in '\n'.join(finished) and '^O expand · ^P logs' in '\n'.join(finished)
        assert '● done · 1 exit≠0' in finished[21] and 'failed' not in '\n'.join(finished)
        context = journal.parent / 'working/context.jsonl'
        snapshots = {p:p.read_bytes() for p in [journal, context, *(journal.parent/'artifacts').glob('*.log')]}
        rows = [json.loads(line) for line in context.read_text().splitlines()]
        assert rows[0]['text'] == prompt
        assert [c['args']['command'] for r in rows for c in r.get('tool_calls', [])] == list(commands.values())
        final_output = 'omitted\n2\n3\n4\n5\nLIVE-70\n'+last
        copied(b'/copy bash\r', final_output)
        copied(b'/copy\r', answer_text)
        send(b'\x0f'); assert '#70 ' in '\n'.join(full()[0])
        send(b'\x0f'); assert '#70 ' not in '\n'.join(full()[0])
        assert len(lab.wires)==4 and all(p.read_bytes()==data for p,data in snapshots.items())
        print(f'70 calls /copy bash {len(final_output)} bytes including spill middle, /copy answer, unchanged journal/context/logs',flush=True)

        at = t.submit('READY BURST', 'working')
        try:
            t.until(at, [b'LIVE-QUEUE'], 5)
            # The command itself mentions the marker, so wait for a preview too.
            t.until(at, [b' ago'], 5)
            queue, queue_raw = full()
            print('108x26 102 real ready notices:\n'+'\n'.join(queue),flush=True)
            summary = next(r for r in queue if '102 calls' in r)
            assert all(part in summary for part in ('1 no exit','1 running','100 queued')), summary
            assert sum('QUEUED' in r for r in queue) == 2 and queue[0] == queue[20] == ''
            hard = next(i for i,r in enumerate(queue) if 'NO_EXIT' in r)
            live_index = next(i for i,r in enumerate(queue) if 'echo LIVE-QUEUE' in r)
            assert queue[19].endswith('▕') and 'READY BURST' in '\n'.join(queue[1:20])
            assert queue[live_index+1].removesuffix('▕').rstrip() == '│ │ LIVE-QUEUE' and ' ago' in queue[live_index]
            assert [i for i,r in enumerate(queue_raw) if bg in r] == [hard,live_index]
            send(b'/theme sky\r')
            custom, custom_raw = full()
            assert 'theme: sky' in custom[21]
            assert [i for i,r in enumerate(custom_raw) if '48;2;18;52;86m' in r] == [hard,live_index]
            send(b'\x10f')
            errors = full()[0]
            assert '/2' in errors[0] and '#41 exit=1' in errors[2] and '#71 NO_EXIT' in errors[3]
            send(b'q')
        finally:
            (project/'finish-queue').touch()
        t.until(at,[t.osc('done')])
        after = full()[0]
        assert 'QUEUE DONE' in after and 'done · 1 no exit' in after[21]
        assert len(lab.wires) == 6
        print('102 ready: red hard and running heads only (mist and sky); two queued rows; f excludes all queued', flush=True)

if __name__=='__main__':main()
