"""Byte oracle: Tab completion, wheel input, bounded archive, resumed OSC cwd, and the terminal
handed back on signals, Ctrl+Z and a failed relaunch."""
import base64, fcntl, json, os, pathlib, pty, re, select, shutil, signal, socket, struct, subprocess, sys, termios, threading, time
from unittest.mock import patch
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, exe, exit_line, locate, outputs, project, setup, tool, users, wait, write_png


def main():
    setup()
    cases={'bounded':check_bounded,'links':check_links,'selection':check_selection,'hierarchy':check_hierarchy,'reflow':check_reflow,'diff':check_diff,
           'signals':check_signals,'suspend':check_suspend,'hangup':check_hangup,'exec':check_exec}
    if sys.argv[1:] == ['tmux']:
        return check_tmux()
    if sys.argv[1:] == ['panic']:
        return check_panic()
    for name in sys.argv[1:] or cases:
        cases[name]()


def check_bounded():
    (project/'bounded').mkdir()
    cmd="""cd bounded && python3 -c 'import sys; w=sys.stdout.buffer.write; w(b"\\x1b]2;UNTRUSTED-CAPTION\\x07"); [w(("line-%05d " % i + ("\\x1b[1mFail\\x1b[0med" if i in (10200,18500) else "b"*48) + "\\n").encode()) for i in range(20000)]; w(b"UNIQUE-REAL-EOF\\n")'"""
    def reply(b,i,c):return [complete(str(i),tool('big',cmd) if i==1 else answer('finished'))],False
    with Lab('bound',reply) as lab:
        with Terminal('bounded') as term:
            idle=term.raw.index(term.osc('idle'))
            assert b'Message Hanu' in term.raw[:idle] and b'\x1b[?2026l' in term.raw[:idle]
            assert b'\x1b[?1049h' not in term.raw[:idle]  # inline on the primary screen
            # A lone call commits with the text after it: wait for that frame, so the
            # title, which quotes the caption, is in scrollback before the pager opens.
            at=term.submit('BIG');term.until(at,[b'finished']);term.until(term.raw.index(b'finished',at),[b'\x1b[?2026l'])
            sd=locate();log=next((sd/'artifacts').glob('*.log'));size=log.stat().st_size;cap=512*1024;assert size>2*cap
            def key(data,marker):
                at=len(term.raw);os.write(term.fd,data);term.until(at,[marker]);return bytes(term.raw[at:])
            page=len(term.raw);key(b'/pag\t\r',b'512 KiB');assert b'bytes 0..524288' in term.raw[page:] and b'\x1b[?1049h' in term.raw[page:];assert b'UNTRUSTED-CAPTION' not in term.raw[page:] and b'\x1b]2;UNTRUSTED-CAPTION' not in term.raw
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
            key(b'\x1b[H',tick);assert first_line()==0;assert b'\x1b[?1049l' in key(b'q',b'Hanu')
            assert b'\x1b]52;' not in key(b'/copy bash\r', b'OSC 52 limit is 1 MiB')
            # Ctrl+O: the transcript viewer, every cell expanded, on the alternate screen.
            viewer=key(b'\x0f',b'UNIQUE-REAL-EOF');assert b'\x1b[?1049h' in viewer and b'1006h' in viewer and b'mTranscript' in viewer
            key(b'\x1b[H',tick)
            assert 'L · End ↓' in term.screen.lines()[-1], term.screen.lines()[-1]
            closed=key(b'q',b'\x1b[?1049l');term.until(len(term.raw)-len(closed),[b'Message Hanu'])
            # The warning fits only after the resize. Finish the old frame before
            # looking for Large paste, which appears in both frames.
            help_at=len(term.raw);key(b'/help\r', b'Send & queue')
            term.until(term.raw.index(b'Send & queue',help_at),[tick])
            help_at=len(term.raw);termios.tcsetwinsize(term.fd,(50,112));term.until(help_at,[b'Large paste'])
            term.until(term.raw.index(b'Large paste',help_at),[tick])
            assert b'do not revert workspace files or Git' in term.raw[help_at:]
            key(b'q',b'Hanu');key(b'/rew\t\r',b'committed boundary tree');key(b'\x1b',b'Hanu');key(b'/con\t\r',b'i raw');key(b'q',b'Hanu');assert len(lab.wires)==2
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
                if name==b'mist':
                    # Committed rows keep their colors; the viewer repaints the user cell.
                    at=len(term.raw);os.write(term.fd,b'\x0f');term.until(at,[b'mTranscript']);term.until(term.raw.index(b'mTranscript',at),[tick])
                    at=len(term.raw);os.write(term.fd,b'\x1b[H');term.until(at,[b'BIG']);term.until(term.raw.index(b'BIG',at),[tick])
                    user=term.raw[at:term.raw.index(b'BIG',at)]
                    assert b'\x1b[48;2;212;228;244m' in user and b'\x1b[38;2;30;75;107m' in user
                    at=len(term.raw);os.write(term.fd,b'q');term.until(at,[b'\x1b[?1049l']);term.until(term.raw.index(b'\x1b[?1049l',at),[tick])
            colors[b'auto']=colors[b'main']  # this terminal does not report its background
            for name in (b'dawn',b'mist',b'auto',b'main',b'moon'):switch(b'/theme',name)
            switch(b'/theme da\t',b'dawn');switch(b'/theme mi\t',b'mist')
            themes=pathlib.Path(os.environ['XDG_CONFIG_HOME'])/'hanu/themes';themes.mkdir(parents=True)
            (themes/'sky.json').write_text('{"base":"mist","colors":{"tool_bg":"#123456","text":"#456789"}}')
            colors[b'sky']=(b'18;52;86',b'69;103;137')
            switch(b'/theme sk\t',b'sky')
            assert len(lab.wires)==2
            write_png(project/'bounded'/'pair.png')
            at=term.submit('/image pair.png',None);term.until(at,['▀'.encode()]);term.until(at,[tick])
            # The main view prints a half-block raster: even after the terminal answers the
            # Kitty query, nothing is uploaded or placed there.
            os.write(term.fd,b'\x1b_Gi=31;OK\x1b\\');term.pump(.3)
            at=term.submit('/clear','idle');term.until(at,[tick])
            assert b'\x1b_Gf=' not in term.raw and b'\x1b_Ga=p' not in term.raw and b'\x1b_Ga=T' not in term.raw
            assert len(lab.wires)==2
        # Invalid selections must fail before entering the alternate screen.
        (themes/'moon.json').write_text('{')
        master,slave=os.openpty()
        try:
            prior=set(sd.parent.iterdir())
            for resume in ([],['--resume',sd.name]):
                for args in ([],['absent'],['moon']):
                    proc=subprocess.run([exe,*resume,'--theme',*args],cwd=project,stdin=slave,stdout=slave,stderr=subprocess.PIPE,timeout=5)
                    want=b"error: option '--theme' needs a value" if not args else b"error: InvalidTheme: cannot load theme '"+args[0].encode()+b"'"
                    assert proc.returncode==(2 if not args else 1) and want in proc.stderr,proc.stderr[-800:]
                    assert sd.is_dir() and set(sd.parent.iterdir())==prior
        finally:
            os.close(slave);os.close(master)
        print('real PTY: Tab opened three modals; bounded 512 KiB, both wheel directions, Home/End, Esc/q resumed OSC 7/2, first frame before idle, semicolon RGB on moon/dawn/mist/main/moon, distinct mist user colors, dawn/mist/user JSON Tab, invalid startup rejected, half-block /image without Kitty upload; no extra creates',flush=True)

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
                # Mouse reporting is off in the main view: hover and Ctrl-click in the viewer.
                at=send(b'\x0f',b'mTranscript');term.until(term.raw.index(b'mTranscript',at),[tick])
                y,row=next((y,r) for y,r in enumerate(term.screen.lines(),1) if '◆ open' in r)
                x=row.index('open')+1;click=f'\x1b[<16;{x};{y}M'.encode();viewer=[True]
                def close():
                    if viewer.pop() if viewer else False:send(b'q',b'\x1b[?1049l')
                send(f'\x1b[<35;{x};{y}M'.encode(),b'\x1b]22;pointer\x1b\\')
                if case=='local':
                    # Both vaxis screens are replaced, but OSC 22 is terminal state.
                    for rows,shape in ((5,b'default'),(32,b'pointer')):
                        at=len(term.raw);termios.tcsetwinsize(term.fd,(rows,111))
                        term.until(at,[b'\x1b]22;'+shape+b'\x1b\\'])
                if case in ('local','failed','superseded','limit','shutdown'):
                    # A cell diff can skip any letters shared with the footer.
                    at=send(click,tick)
                    assert 'opening '+url.decode() in term.screen.lines()[-1], term.screen.lines()[-1]
                    wait(lambda:receipt.exists() and receipt.stat().st_size,'opener argv')
                    pid,argv=json.loads(receipt.read_text());proc=pathlib.Path('/proc')/str(pid)
                    assert argv==[url.decode()] and proc.exists() and b'opened ' not in term.raw[at:]
                    # Even a blocking desktop opener cannot block input or terminal updates.
                    send(b'\x1b[<35;1;1M',b'\x1b]22;default\x1b\\')
                    if case=='limit':
                        send(click*4,tick)
                        assert 'Link opener busy' in term.screen.lines()[-1]
                        wait(lambda:receipt.read_text().count('\n')==4,'four openers')
                    if case=='superseded': close();send(b'/copy\r',b'copied ')
                    at=len(term.raw)
                    if case=='shutdown': close();term.exit()
                    else:
                        ready=release.with_suffix('.tmp')
                        ready.write_text('1' if case in ('failed','superseded') else '0');ready.rename(release)
                    wait(lambda:not proc.exists(),'opener reaped',3)
                    if case=='limit':
                        children=[pathlib.Path('/proc')/str(json.loads(line)[0]) for line in receipt.read_text().splitlines()]
                        assert len(children)==4
                        wait(lambda:not any(p.exists() for p in children),'all four reaped')
                        release.unlink();send(click,b'opening')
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
                    term.until(term.raw.index(clip,start),[tick])
                    assert f'copied link ({reason.decode()})' in term.screen.lines()[-1], term.screen.lines()[-1]
                    assert not receipt.exists() and term.raw.count(clip)==1
                    if case=='broken':
                        # Every failed spawn must release its slot.
                        for _ in range(4): send(click,clip)
                        assert term.raw.count(clip)==5
                    assert not any(p.read_text().strip() for p in pathlib.Path(f'/proc/{term.pid}/task').glob('*/children'))
                if not term.exited: close()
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
        closed=b'\x1b[?1049l'
        def viewer():
            # Mouse reporting is off in the main view: select and copy in the viewer.
            at=len(term.raw);os.write(term.fd,b'\x0f');term.until(at,[b'mTranscript']);term.until(term.raw.index(b'mTranscript',at),[tick])
            return term.screen.lines()
        def row(lines,needle):return next(y for y,line in enumerate(lines,1) if needle in line)
        at=term.submit(prompt);term.until(at,[b'TAIL-ANSWER']);term.until(term.raw.index(b'TAIL-ANSWER',at),[tick])
        assert thumb not in term.raw[at:] and b'\x1b[?1006h' not in term.raw
        journal,=sessions()-prior
        # The turn's files record follows the turn; nothing may write after it.
        wait(lambda:b'"turn_files"' in journal.read_bytes().splitlines()[-1],'turn files record')
        sd=journal.parent;before=journal.read_bytes()
        lines=viewer();user,last=row(lines,'❯ '+prompt),row(lines,'LAST    TAB')
        # User prompt to the last output row: the prompt, one command, two hard output
        # lines; no glyphs, badges, padding or soft-wrap newline.
        assert not clips(send(f'\x1b[<0;1;{user}M\x1b[<32;110;{last}M'.encode()))
        expected=prompt+'\n'+command+'\n'+output.replace('\t','    ').rstrip('\n')
        frame=send(f'\x1b[<0;110;{last}m'.encode())
        assert f'copied {len(expected)} chars' in term.screen.lines()[-1], term.screen.lines()[-1]
        assert clips(frame)==[expected],clips(frame)
        click=f'\x1b[<0;5;{user}M\x1b[<0;5;{user}m'.encode()
        assert not clips(send(click))
        copied(click,'select_word');copied(click,prompt)
        assert not clips(send(f'\x1b[<0;9;{user}M\x1b[<0;9;{user}m'.encode()))
        send(b'q',closed)
        copied(b'/cop\t\r',text);copied(b'/copy c\t\r',code);copied(b'/copy b\t\r',output)
        send(b'/pager\r',b'Bash log pager');copied(b'y',output)
        # The text starts two columns in; a press in the margin starts at its first column.
        copied(b'\x1b[<0;1;4M\x1b[<32;7;4M\x1b[<0;7;4m','BEGIN');copied(b'y','BEGIN')
        assert not clips(send(b'/y',b'/y'))
        send(b'\x1b');send(b'q',closed)
        send(b'/context\r',b'i raw');copied(b'y',(sd/'working/context.jsonl').read_text());send(b'q',closed)
        send(b'/help\r',b'Help');copied(b'\x1b[<0;1;4M\x1b[<32;8;4M\x1b[<0;8;4m','Type /');copied(b'y','Type /')
        assert thumb in resize(9)
        count=len(clips(term.raw))
        # Force a full paint for assertions: diffs can omit common letters.
        send(b'\x1b[<0;110;8M\x1b[<0;110;8m')
        assert b'do not revert workspace files or Git' in resize(9,111)
        send(b'\x1b[<0;111;8M\x1b[<32;111;3M\x1b[<0;111;3m')
        assert b'for commands' in resize(9)
        send(b'q',closed)
        resize(13)
        # The viewer's live thumb starts at the bottom. Drag it up, jump down via the
        # bare track. Neither gesture is a copy event.
        lines=viewer();track=[y for y,line in enumerate(lines,1) if line.endswith(thumb.decode())]
        assert track and track[-1]==12,lines
        send(f'\x1b[<0;110;{track[0]}M\x1b[<32;110;3M\x1b[<0;110;3m'.encode())
        assert prompt.encode() in resize(13,111)
        send(b'\x1b[<0;111;12M\x1b[<0;111;12m')
        assert b'TAIL-ANSWER' in resize(13)
        assert thumb not in resize(32) and len(clips(term.raw))==count
        # Closing after a resize keeps every committed row: on screen or in scrollback.
        send(b'q',closed);term.until(len(term.raw),[b'Message Hanu'],2) if b'Message Hanu' not in term.raw[-4000:] else None
        history='\n'.join(term.screen.history())
        assert history.count('TAIL-ANSWER')==1 and history.count('❯ '+prompt)==1,history
        assert len(lab.wires)==2 and journal.read_bytes()==before
        send(b'draft',b'draft');send(b'\x1b[<0;3;\x03',b'Message Hanu')
        try:
            for i,cancel in enumerate((b'\x1b',b'\x1b[<32;'+b'1'*600+b'\x03')):
                at=term.submit('HOLD','working');term.until(at,[b'WAITING'])
                # The last turn's final paint can hold WAITING too.
                wait(lambda:len(lab.wires)==3+i,'request')
                lines=viewer();y=row(lines,'❯ '+prompt)
                copied(f'\x1b[<0;3;{y}M\x1b[<32;8;{y}M\x1b[<0;8;{y}m'.encode(),'select')
                send(b'q',closed);send(cancel,term.osc('idle'));release[i].set()
        finally:
            for event in release:event.set()
        assert b'UNWANTED' not in term.raw and len(lab.wires)==4
        print('PTY selection: viewer OSC 52 on release, double/triple, clear, /copy completion, literal TAB vs spaces, pager/context/help y, viewer track and thumb, rows kept across a resized viewer, unchanged journal, partial SGR + Ctrl-C idle/busy and busy Esc passed',flush=True)


def check_hierarchy():
    """Real dispatch + spill + streaming. Only read full sync frames, never screen diffs."""
    prompt = '<hc from="t86">Verify the workspace gate and report.</hc>'
    prose = 'Checking the workspace before the final gate.'
    answer_text = 'GATE COMPLETE. One optional file was absent.'
    prefix = 'g(){ git --no-optional-locks -C /tmp/project/very/long/repeated/workspace/location "$@"; }; '
    half = ('archive payload ' * 6 + '\n') * 2850
    archive = 'FIRST-62\n' + half + 'ARCHIVE-MIDDLE-62\n' + half + 'LAST-62\n'
    last = 'BEGIN-70\n' + 'TAB\tand    literal spaces\n' * 2400 + 'LAST-70\n'
    themes = pathlib.Path(os.environ['XDG_CONFIG_HOME'])/'hanu/themes'  # also written by check_bounded
    themes.mkdir(parents=True, exist_ok=True)
    (themes/'sky.json').write_text('{"base":"mist","colors":{"tool_bg":"#123456","text":"#456789"}}')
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
            target = f'p{n}'  # Keep the call number visible in the clipped hint.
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

        def full():
            # An alternate-screen view after the repaint a resize forces. Grow one row and
            # keep the width: the main view's region survives such a resize unchanged.
            height, width = termios.tcgetwinsize(t.fd)
            height += 1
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

        def inline():
            # The main view after the reprint a width change forces: screen and scrollback
            # are cleared first, so no stale cells pass. Returns the screen rows.
            rows, cols = termios.tcgetwinsize(t.fd)
            def ready(lines):
                c = [i for i, row in enumerate(lines) if row.startswith('❯ ')]
                return c and lines[c[-1]-1] == lines[c[-1]+1] == '─'*(cols+1) and lines[-1].startswith('◆ Hanu')
            return t.repaint(rows, cols+1, ready)

        def history():
            return t.screen.history()

        def copied(keys, expected):
            marker, st = b'\x1b]52;c;', b'\x1b\\'
            at = len(t.raw)
            send(keys, marker)
            pos = t.raw.index(marker, at) + len(marker)
            t.until(pos, [st], 3)
            clip = base64.b64decode(t.raw[pos:t.raw.index(st, pos)], validate=True).decode()
            t.until(t.raw.index(st, pos), [end])  # do not mistake copy feedback for the next Esc repaint
            assert clip == expected, ('OSC 52 mismatch', clip[:100], expected[:100], len(clip), len(expected))

        def composer(lines):
            return max(i for i, row in enumerate(lines) if row.startswith('❯ '))

        def once(text, rows):
            return sum(text in row for row in rows) == 1

        def viewer():
            at = len(t.raw)
            os.write(t.fd, b'\x0f')
            t.until(at, [b'mTranscript'])
            t.until(t.raw.index(b'mTranscript', at), [end])
            assert b'\x1b[?1049h' in t.raw[at:]
            return t.screen.lines()

        def close():
            send(b'q', b'\x1b[?1049l')

        def settle(needle, seconds=5):
            # Keep reading the PTY: a full terminal buffer would stall Hanu's writes.
            def pumped():
                t.pump(.05)
                return needle()
            wait(pumped, 'PTY condition', seconds)

        def transcript():
            # Every body row of the Ctrl+O viewer from Home to the end. PgDn moves one
            # row less than the body; the footer counts the rows still below.
            viewer()
            send(b'\x1b[H')
            body = lambda: [row.removesuffix('▕').rstrip() for row in t.screen.lines()[2:-1]]
            rows = body()
            while (below := re.search(r'↑ (\d+)L', t.screen.lines()[-1])):
                send(b'\x1b[6~')
                page = body()
                rows += page[-min(int(below.group(1)), len(page) - 1):]
            return rows

        began = time.monotonic()
        at = t.submit(prompt, 'working')
        settle(lambda: (project / 'reached64').exists(), 5)
        # DESIGN §5.2: the hint stays above its call for at least 700 ms.
        # Wait for it to reach #64, not an earlier call above the failure.
        latest = '  ⎿  $ ' + prefix + 'cat p64'
        settle(lambda: any(row.startswith(latest) for row in t.screen.lines()))
        raw, live = inline()
        elapsed = time.monotonic()-began
        print(f'live after {elapsed:.3f}s\n'+'\n'.join(live), flush=True)
        assert elapsed < 5
        c = composer(live)
        assert live[c].startswith('❯ Queue another message…') and live[c-1] == live[c+1] == '─'*len(live[c-1])
        assert re.fullmatch(r'[∼≈≋] \w+… \(↓ 6 tokens\) · Esc to interrupt', live[c-2]), live[c-2]
        assert re.fullmatch(r'◆ Hanu  fixture · medium · /tmp/project \(main\) · ctx ~22% · 209k/922k +Ctrl\+T progress · /context', live[-1]), live[-1]
        # The dim command stays above the failure. Live output is in Ctrl+O.
        assert [row for row in live[:composer(live)-2] if row.startswith('● ')] == ['● Running 64 shell commands… · 1 failed (Ctrl+O to expand)'], live
        assert sum(bool(re.fullmatch(r'  ⎿  \$ g\(\)\{ git .* · exit 1', row)) for row in live) == 1, live
        head = live.index('● Running 64 shell commands… · 1 failed (Ctrl+O to expand)')
        hint = live[head+1]
        assert hint.startswith(latest) and ' · ' not in hint, live
        colors = re.findall(r'\x1b\[38;2;(\d+;\d+;\d+)m', raw[:raw.rindex(hint.removeprefix('  ⎿  '))])
        assert colors[-1] == '97;114;132', ('the hint is not muted', colors[-1])
        assert 'LIVE-64' not in '\n'.join(live) and not live[c-3] and not any(x in row for row in live for x in ('│ ▾', '┃', '^O', '^P', '╭─ Bash', '● idle'))
        print('live: one open group, the dim hint, its failure, status, footer', flush=True)

        # The viewer expands every cell, including the running call, and keeps its
        # place while output arrives.
        lines = viewer()
        assert all(any(row.removesuffix('▕').strip() == x for row in lines) for x in ('omitted', '2', '3', '4', '5', 'LIVE-64')), lines
        send(b'\x1b[H')
        top = t.screen.lines()
        assert 'L · End ↓' in top[-1] and once('❯ hc:t86  Verify the workspace gate and report.', top), top
        at = len(t.raw)
        (project / 'pulse').touch()
        settle(lambda: b'EXTRA-64' in (project / 'pulse').read_bytes() or t.screen.lines()[-1] != top[-1])
        assert t.screen.lines()[2:-1] == top[2:-1], ('viewer drifted', top, t.screen.lines())
        send(b'\x1b[F', b'EXTRA-64')
        send(b'q', b'\x1b[?1049l')
        print('viewer: expanded running call, stable top during live output', flush=True)

        send(b'\x10', b'Bash calls')
        send(b'\x1b[A\x1b[A')
        logs, _ = full()
        assert '62/64' in logs[0] and any('#62 OK $ g(){ git --no-optional-locks' in row for row in logs)
        send(b'f')
        issues = full()[0]
        assert '1/1' in issues[0] and '#41 exit 1' in issues[2] and 'retained' in issues[-1]
        send(b'/missing41')
        assert '1/1' in full()[0][0]
        send(b'\rc')
        copied(b'y', commands[41])
        send(b'\x1b', '❯'.encode())  # wait for the picker, not a pending diff or the Esc deadline
        restored = full()[0]
        assert '1/1' in restored[0] and '#41 exit 1' in restored[2] and 'f all' in restored[-1] and '/missing41' in restored[-1]
        send(b'f/\x1b[200~cbfqynN/\x1b[201~')
        empty = full()[0]
        assert '0/0' in empty[0] and 'cbfqynN/' in empty[-1] and not any(' $' in row for row in empty)
        send(b'\x1b', '❯'.encode())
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
        send(b'\x1b', '❯'.encode())  # wait for the picker, not a pending diff or the Esc deadline
        restored = full()[0]
        assert '1/1' in restored[0] and '#62 OK' in restored[2] and '/#62' in restored[-1]
        close()
        print('live f and /: issues #41, retained output and ordinal #62, empty paste, c/b and pager/Esc restored', flush=True)
        print('picker #62: exact multiline command via c/y; archive first 512 KiB + real EOF',flush=True)

        (project / 'release64').touch()
        settle(lambda: (project / 'reached70').exists(), 10)
        _, live = inline()
        # No text between the batches: all 70 calls stay in the one open group.
        assert [row for row in live[:composer(live)-2] if row.startswith('● ')] == ['● Running 70 shell commands… · 1 failed (Ctrl+O to expand)'], live
        assert 'LIVE-70' not in '\n'.join(live)
        at = len(t.raw)
        (project / 'release70').touch()
        t.until(at, [t.osc('done')])
        _, finished = inline()
        print('done:\n'+'\n'.join(finished), flush=True)
        c = composer(finished)
        # Idle: no status row, only blank rows above the rule. One group line leaves the
        # transcript short of the screen, so the region sits below blank rows.
        a = finished.index('◆ ' + answer_text)
        assert finished[c].startswith('❯ Message Hanu…') and not finished[a+1] and not any(finished[a+3:c-1])
        assert re.fullmatch(r'◒ \w+ for [\d.]+s · done \d{1,2}:\d\d(?: [AP]M)? · 12 tokens · 70 calls · 1 exit≠0', finished[a+2]), finished[a+2]
        # Commit once: the 70 calls are one line and the failure's tail, exactly once.
        h = history()
        assert h.count('● Ran 70 shell commands · 1 failed (Ctrl+O to expand)') == 1, '\n'.join(h)
        assert not any(row.startswith(('● Bash(', '● Running')) or ' · exit 0 · ' in row or 'content ' in row for row in h), '\n'.join(h)
        assert sum(bool(re.fullmatch(r'  ⎿  \$ g\(\)\{ git .* · exit 1', row)) for row in h) == 1, '\n'.join(h)
        assert all(once(x, h) for x in ('❯ hc:t86  Verify the workspace gate and report.', '◆ ' + prose,
                                        '◆ ' + answer_text)), h
        assert not any('<hc ' in row for row in h)
        context = journal.parent / 'working/context.jsonl'
        snapshots = {p:p.read_bytes() for p in [journal, context, *(journal.parent/'artifacts').glob('*.log')]}
        rows = [json.loads(line) for line in context.read_text().splitlines()]
        assert rows[0]['text'] == prompt
        assert [c['args']['command'] for r in rows for c in r.get('tool_calls', [])] == list(commands.values())
        final_output = 'omitted\n2\n3\n4\n5\nLIVE-70\n'+last
        copied(b'/copy bash\r', final_output)
        copied(b'/copy\r', answer_text)
        # Ctrl+O keeps every call: its own cell, command, output and log.
        rows = transcript()
        assert sum(row.startswith('● Bash(') for row in rows) == 70, '\n'.join(rows)
        assert all(sum(row.strip() == f'content {n}' for row in rows) == 1 for n in range(1, 71) if n not in (41, 62, 64, 70))
        assert sum(row.strip() == 'exit 1' for row in rows) == 1 and once('FIRST-62', rows) and once('LAST-70', rows)
        assert sum(row.strip().startswith('… full log · ') for row in rows) == 2, '\n'.join(rows)
        send(b'q', b'\x1b[?1049l')
        assert len(lab.wires)==4 and all(p.read_bytes()==data for p,data in snapshots.items())
        print(f'70 calls committed once; /copy bash {len(final_output)} bytes including spill middle, /copy answer, unchanged journal/context/logs',flush=True)

        at = t.submit('READY BURST', 'working')
        try:
            t.until(at, [b'LIVE-QUEUE'], 5)
            settle(lambda: '  +98 queued (Ctrl+O to expand)' in t.screen.lines())  # a cell diff may reuse the digits
            settle(lambda: any(row.startswith('  ⎿  $ echo LIVE-QUEUE') for row in t.screen.lines()))
            _, queue = inline()
            print('102 real ready notices:\n'+'\n'.join(queue),flush=True)
            assert queue.count('● Running 2 shell commands… · 1 failed (Ctrl+O to expand)') == 1 and not any(row.startswith('● Bash(') for row in queue), queue
            assert '  ⎿  $ pwd · no exit code (Ctrl+P logs)' in queue
            assert '     LIVE-QUEUE' not in queue, queue
            assert queue[queue.index('● Running 2 shell commands… · 1 failed (Ctrl+O to expand)')+1].startswith('  ⎿  $ echo LIVE-QUEUE'), queue
            assert [row for row in queue if row.startswith('○ Bash(')] == ['○ Bash(true queue-0)', '○ Bash(true queue-1)']
            assert '  +98 queued (Ctrl+O to expand)' in queue
            send(b'/theme sky\r')
            _, custom = inline()
            assert 'theme: sky' in custom[composer(custom)-2], custom
            send(b'\x10f')
            errors = full()[0]
            assert '/2' in errors[0] and '#41 exit 1' in errors[2] and '#71 NO EXIT' in errors[3]
            close()
        finally:
            (project/'finish-queue').touch()
        t.until(at,[t.osc('done')])
        _, after = inline()
        c = composer(after)
        a = after.index('◆ QUEUE DONE')
        assert re.fullmatch(r'◒ \w+ for [\d.]+s · done \d{1,2}:\d\d(?: [AP]M)? · 6 tokens · 102 calls · 1 no exit', after[a+2]) and not any(after[a+3:c-1]), after
        assert len(lab.wires) == 6
        print('102 ready: hard and running compact rows, two queued rows and a count; f lists only #41 and #71', flush=True)


def check_reflow():
    """A width change or a shorter screen clears the screen and the scrollback and prints the
    transcript again at the new size, while a turn streams: every committed row once, one live
    area, rules across the whole width. A taller screen only moves the live area down."""
    words = lambda tag: ' '.join(f'{tag}{n:02d}' for n in range(48))
    release = threading.Event()
    def reply(b,i,c):
        if i == 1: return [complete('1', tool('out', "printf 'OUT-%s\\n' 1 2 3"))],False
        if i == 2: return [complete('2', answer('FIRST ' + words('a')))],False
        def stream():
            yield {'type':'response.output_text.delta','delta':'STREAMING ' + words('s')}
            release.wait(20)
            yield complete('3', answer('SECOND ' + words('b')))
        return stream(),False
    with Lab('reflow',reply), Terminal('reflow') as t:
        def check(rows, cols, working, first=True):
            def ready(lines):
                c = [i for i, row in enumerate(lines) if row.startswith('❯ ')]
                return c and lines[-1].startswith('◆ Hanu') and lines[c[-1]+1] == '─'*cols
            _, lines = t.repaint(rows, cols, ready)
            h = [row for row in t.screen.history() if row.strip()]
            text = '\n'.join(h)
            # Every committed row once, scrollback plus screen.
            # At 40 columns both summaries can wrap just the word 'tokens'.
            joined = re.sub(r'(?m)^(◒ \w+ for .* · done .* · \d+)\ntokens$', r'\1 tokens', text)
            rows_ = [row for row in joined.splitlines() if row.strip(' ─')]
            assert len(rows_) == len(set(rows_)), ('repeated rows', rows, cols, text)
            tokens = [f'a{n:02d}' for n in range(48)] + ['OUT-1', 'OUT-2', 'OUT-3', '❯ first', 'FIRST']
            for token in tokens if first else ():
                assert len(re.findall(rf'(?<![\w-]){token}(?!\w)', text)) == 1, (token, rows, cols, text)
            # One live area: one composer, one footer, one status row, rules across the width.
            composer = [i for i, row in enumerate(lines) if row.startswith('❯ Queue another') or row.startswith('❯ Message Hanu')]
            assert len(composer) == 1 and sum(' · ctx ' in row for row in h) == 1, (rows, cols, text)
            c = composer[0]
            assert lines[c-1] == lines[c+1] == '─'*cols, (rows, cols, lines)
            assert sum(' · Esc to interrupt' in row for row in h) == (1 if working else 0), (rows, cols, text)
            assert all(len(row) <= cols for row in lines)
            return text
        check(36, 120, False, False)
        # A taller screen asks for the caret. The terminal narrows before the reply
        # arrives: that second resize must still reach the screen.
        at = len(t.raw)
        termios.tcsetwinsize(t.fd, (40, 120))
        held, end = [], time.monotonic() + 5
        while b'\x1b[6n' not in t.raw[at:]:
            assert time.monotonic() < end, 'no caret query'
            if not select.select([t.fd], [], [], .05)[0]: continue
            block = os.read(t.fd, 65536)
            t.raw.extend(block)
            if (t.screen.rows, t.screen.cols) != (40, 120): t.screen.resize(40, 120)
            t.screen.feed(block)
            held += t.screen.replies
            t.screen.replies.clear()
        termios.tcsetwinsize(t.fd, (40, 60))
        time.sleep(.05)
        erases = t.screen.ops['ED']
        for reply in held: os.write(t.fd, reply)
        end = time.monotonic() + 3
        # The narrower width reprints: an erase, then a full-width rule (the model cuts old rows).
        while not (t.screen.ops['ED'] > erases and not t.screen.syncing and any(row == '─'*60 for row in t.screen.lines())):
            assert time.monotonic() < end, ('a resize during the caret wait was lost', t.screen.lines())
            t.pump(.05)
        print('reflow: a resize during the caret wait still repaints', flush=True)
        at = t.submit('first')
        t.until(at, [b'a47'])
        # Missing CPR on a taller screen forces a full reprint, not a guess.
        t.miss_caret = True
        before = len(t.raw)
        check(44, 60, False)
        assert not t.miss_caret and t.raw.count(b'\x1b[3J', before) == 1
        # A window drag: twenty widths 2 ms apart, read as a terminal would.
        at = len(t.raw)
        for k in range(20):
            termios.tcsetwinsize(t.fd, (36, 60 + 3*k))
            end = time.monotonic() + .002
            while time.monotonic() < end: t.pump(0)
        check(36, 120, False)
        reprints = t.raw.count(b'\x1b[3J', at)
        print(f'reflow: a drag over 20 widths reprinted {reprints} times', flush=True)
        at = t.submit('second', 'working')
        t.until(at, [b's47'])
        try:
            for rows, cols in ((36, 40), (36, 120), (20, 120), (36, 120), (60, 40), (36, 120)):
                check(rows, cols, True)
                print(f'reflow {rows}x{cols}: rows once, one live area, full-width rules', flush=True)
        finally:
            release.set()
        t.until(at, [t.osc('done')])
        text = check(36, 40, False)
        assert all(len(re.findall(rf'(?<!\w)b{n:02d}(?!\w)', text)) == 1 for n in range(48)), text
        text = check(36, 120, False)
        assert all(len(re.findall(rf'(?<!\w)b{n:02d}(?!\w)', text)) == 1 for n in range(48)), text
    print('PTY reflow: width changes and a shorter screen reprint the transcript once while a turn streams; a taller screen keeps it', flush=True)



def check_diff():
    """A turn's files follow its last cell and never hold it back. The image has no Git, so a
    stand-in answers each turn's baseline as an unborn, clean repository and hangs its end scan
    until Hanu kills it at the 2 s deadline. The summary is on screen while that scan is still
    running; a turn that drops mid-answer shows its files after the incomplete answer. Both
    rows come back from the journal on resume."""
    git, tmp = pathlib.Path(exe).with_name('git'), pathlib.Path('/tmp')
    git.write_text(r'''#!/bin/bash
while [[ $1 == -* ]]; do case $1 in -C) cd "$2"; shift 2;; -c) shift 2;; *) shift;; esac; done
case "$*" in
*--git-path*)
    n=$(( $(cat /tmp/git-scans 2>/dev/null || echo 0) + 1 )); echo $n > /tmp/git-scans
    if (( n % 2 == 0 )); then echo $$ >> /tmp/git-ends; exec sleep 60; fi
    printf '%s\n' /tmp/project /tmp/project/.git/objects /tmp/project/.git/index /tmp/project/.git/info/exclude sha1;;
"symbolic-ref -q HEAD") echo >> /tmp/git-heads; echo refs/heads/main;;
"init "*) mkdir -p repo/objects/info;;
"status "*|"read-tree "*) ;;
write-tree) echo 4b825dc642cb6eb9a060e54bf8d69288fbee4904;;
*) exit 1;;
esac
''')
    git.chmod(0o755)
    def lines(name): return (tmp / name).read_text().splitlines() if (tmp / name).exists() else []
    def alive(pid):
        try: os.kill(int(pid), 0)
        except ProcessLookupError: return False
        return True
    def baseline(turn):
        # Each baseline asks symbolic-ref twice: at discovery and at its recheck. The scan
        # is ready right after; the first call or the turn's close must not race it.
        wait(lambda: len(lines('git-heads')) >= 2 * turn, f'baseline {turn}', timeout=20)
        time.sleep(.3)
    def reply(b, i, c):
        if i == 1:
            baseline(1)
            return [complete('1', tool('one', 'echo ONE'), tool('two', 'echo TWO'))], False
        if i == 2: return [complete('2', answer('DIFF-DONE'))], False
        if i == 3:
            baseline(2)
            return [complete('3', tool('three', 'echo THREE'))], False
        return [{'type': 'response.output_text.delta', 'delta': 'HALF-ANSWER'}], True
    def sessions(): return set(pathlib.Path('/tmp/data/hanu/sessions').glob('*/*/meta.json'))
    prior, row = sessions(), 'Diff unavailable (timeout)'
    tick = b'\x1b[?2026l'
    (project / '.git').mkdir()
    try:
        with Lab('diff', reply, retry={'retry_on_midstream_drop': False}):
            with Terminal('diff') as term:
                at = term.submit('edit', timeout=30)
                # The end scan is running: the summary is already on screen, its files are not.
                wait(lambda: lines('git-ends'), 'end scan')
                end, = lines('git-ends')
                term.pump(.2)
                h = term.screen.history()
                assert alive(end) and any(' · done ' in r for r in h) and row.encode() not in term.raw, h
                term.until(at, [row.encode()])
                term.until(term.raw.index(row.encode(), at), [tick])
                assert not alive(end)
                h = term.screen.history()
                summary = [i for i, r in enumerate(h) if ' · done ' in r]
                diff = [i for i, r in enumerate(h) if r.strip() == row]
                assert len(summary) == 1 and len(diff) == 1 and summary[0] < diff[0], h
                assert h[diff[0]].startswith('  Diff') and not h[diff[0] - 1].strip(), h
                # A turn that drops mid-answer has no summary: its files follow the incomplete answer.
                at = term.submit('again', ['error', 'idle'], timeout=30)
                term.until(at, [row.encode()])
                term.until(term.raw.index(row.encode(), at), [tick])
                h = term.screen.history()
                half = [i for i, r in enumerate(h) if 'HALF-ANSWER' in r]
                marker = [i for i, r in enumerate(h) if 'incomplete' in r and 'stream cut off after tool work ran' in r]
                diff = [i for i, r in enumerate(h) if r.strip() == row]
                assert len(half) == 1 and len(marker) == 1 and len(diff) == 2, h
                assert half[0] < marker[0] < diff[1] and sum(' · done ' in r for r in h) == 1, h
            meta, = sessions() - prior
            journal = [json.loads(l) for l in (meta.parent / 'session.jsonl').read_bytes().splitlines()]
            records = [r['turn_files'] for r in journal if 'turn_files' in r]
            assert [(r['state'], r['reason']) for r in records] == [('unavailable', 'timeout')] * 2, records
            with Terminal('diff-resume', ['--resume', meta.parent.name]) as term:
                term.until(0, [b'HALF-ANSWER'])
                term.until(term.raw.rindex(row.encode()), [tick])
                h = term.screen.history()
                done = [i for i, r in enumerate(h) if 'DIFF-DONE' in r]
                half = [i for i, r in enumerate(h) if 'HALF-ANSWER' in r]
                diff = [i for i, r in enumerate(h) if r.strip() == row]
                assert len(diff) == 2 and done[0] < diff[0] < half[0] < diff[1], h
    finally:
        (project / '.git').rmdir()
        git.unlink()
        for name in ('git-scans', 'git-ends', 'git-heads'): (tmp / name).unlink(missing_ok=True)
    print('PTY diff: the summary shows while the end scan runs; files follow the summary or the incomplete answer, live and on resume', flush=True)


CLEAR = b'\x1b]7501;state=clear:app=hanu'
BP_RESET = b'\x1b[?2004l'


def cooked(fd):
    """The line discipline Hanu found: canonical input, echo and signal keys."""
    lflag = termios.tcgetattr(fd)[3]
    return all(lflag & flag for flag in (termios.ICANON, termios.ECHO, termios.ISIG))


def reaped(pid, seconds=8):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        got, status = os.waitpid(pid, os.WNOHANG)
        if got: return os.waitstatus_to_exitcode(status)
        time.sleep(.02)
    raise AssertionError('no exit')


def check_tmux(fullscreen=False):
    """Optional Linux check in a normal pane, using its native copy-mode search."""
    def mux(*args):
        return subprocess.check_output(['tmux', '-L', 'panel', *args], cwd=project, text=True, timeout=8)
    def screen():
        return mux('capture-pane', '-p')
    def see(text):
        wait(lambda: text in screen(), text)
    def keys(*args):
        mux('send-keys', *args)
    marker = 'EARLY-UNIQUE-ANSWER'
    answer_text = marker + '\n' + '\n'.join(f'line-{i}' for i in range(1500)) + '\nREPLAY-END'
    with Lab('pane', lambda b, i, c: ([complete('1', answer(answer_text))], False)) as lab:
        sid = lab.cli('-p', 'old', '--json-events')[0]['start']['session_id']
        mux('new-session', '-d', '-x', '110', '-y', '32', 'bash --norc --noprofile -i')
        try:
            if fullscreen:
                keys('echo PRIMARY-SENTINEL', 'Enter')
            keys(f'{exe} --resume {sid}', 'Enter')
            see('REPLAY-END')
            see('Message Hanu')
            start = time.monotonic()
            for _ in range(5):
                if fullscreen: keys('C-f', marker.lower(), 'Enter')
                else: keys('C-o', 'Home')
                see('Transcript'); see(marker); keys('q')
                keys('C-t', 'o'); see('read-only'); see('REPLAY-END')
                keys('q'); see('Message Hanu')
            print(f'tmux: five viewer/follow round trips on 1500 rows: {time.monotonic()-start:.3f}s', flush=True)
            if fullscreen:
                for mouse, width in (('off', '70'), ('on', '100')):
                    mux('set-option', '-g', 'mouse', mouse)
                    mux('resize-window', '-x', width, '-y', '24')
                    keys('Home'); see(marker)
                    keys('End'); see('REPLAY-END')
                    assert marker not in screen()
                keys('Home'); see(marker)
            else:
                assert marker not in screen() and mux('capture-pane', '-p', '-S', '-').count(marker) == 1
                mux('copy-mode'); keys('-X', 'search-backward', marker)
                assert marker in mux('display-message', '-p', '#{copy_cursor_line}')
                keys('-X', 'cancel')
            for panel in (False, True):
                if panel:
                    keys('C-t'); see('Progress')
                keys('C-z'); see('Stopped')
                tag = 'SHELL-OUTPUT-' + str(int(panel))
                keys('bg', 'Enter', f'echo {tag}', 'Enter'); see(tag)
                time.sleep(.2)
                before = screen()
                time.sleep(.4)
                assert before == screen() and 'Progress' not in before
                keys('fg', 'Enter')
                if panel:
                    see('Progress'); keys('q')
                see('Message Hanu')
                if fullscreen: see(marker)
                else: assert tag in mux('capture-pane', '-p', '-S', '-')
            keys('C-c', 'C-c')
            # The shell line above it ends in the same words.
            wait(lambda: 'hanu --resume ' + sid in screen().splitlines(), 'exit line')
            if fullscreen:
                history = mux('capture-pane', '-p', '-S', '-')
                assert marker not in history and 'REPLAY-END' not in history and tag in history
                assert history.splitlines().count('hanu --resume ' + sid) == 1
                mux('copy-mode'); keys('-X', 'search-backward', 'PRIMARY-SENTINEL')
                assert 'PRIMARY-SENTINEL' in mux('display-message', '-p', '#{copy_cursor_line}')
        finally:
            mux('kill-server')
    print('PASS tmux: copy-mode search and chat/panel suspend, bg, fg', flush=True)


def check_panic():
    """The nightly-only executable panics immediately after rendering a panel."""
    with Lab('panic', lambda b, i, c: ([complete('1', answer('PRIMARY-SENTINEL'))], False)):
        term = Terminal('panel-panic')
        try:
            at = term.submit('test recovery')
            term.until(at, [b'PRIMARY-SENTINEL'])
            at = len(term.raw)
            os.write(term.fd, b'\x0f')
            term.until(at, [b'test panel panic'])
            before = bytes(term.raw[at:]).split(b'test panel panic')[0]
            assert before.index(b'Transcript') < before.index(b'\x1b[?1002;1003;1004;1006;1016l') < before.index(b'\x1b[?1049l')
            assert BP_RESET + b'\x1b]22;default\x1b\\\x1b[?1049l\x1b[?25h' in before
            assert cooked(term.fd)
            assert term.screen.primary is None and 'PRIMARY-SENTINEL' in '\n'.join(term.screen.history())
            wait(lambda: term.pump(.05) or term.closed, 'panic diagnostics and exit')
            code = reaped(term.pid)
            term.exited = True
            assert code != 0
        finally:
            term._close()
    print('PASS panel panic: restored primary sentinel, mouse off and cooked input', flush=True)


def check_signals():
    """SIGTERM and SIGHUP take the normal exit path: idle, in the viewer, during the startup
    caret wait, and while a Bash call that ignores SIGTERM holds the worker. The terminal is
    back in cooked mode with every mode off before that join ends."""
    hold = "trap '' TERM; touch signals-running; while :; do sleep .05; done"
    def reply(b,i,c):
        if users(b)[-1] == 'HOLD': return [complete(str(i), tool('hold', hold, 120))],False
        return [complete(str(i), answer('quiet'))],False
    with Lab('signals', reply):
        for sig in (signal.SIGTERM, signal.SIGHUP):
            name = signal.Signals(sig).name
            for state in ('idle', 'viewer', 'busy'):
                term = Terminal(f'signals-{name}-{state}')
                try:
                    if state == 'viewer':
                        at = len(term.raw); os.write(term.fd, b'\x0f'); term.until(at, [b'mTranscript'])
                        assert term.screen.primary is not None
                    if state == 'busy':
                        (project/'signals-running').unlink(missing_ok=True)
                        term.submit('HOLD', 'working')
                        wait(lambda: (project/'signals-running').exists(), 'Bash call running')
                    at = len(term.raw)
                    os.kill(term.pid, sig)
                    term.until(at, [CLEAR])
                    if state == 'busy':
                        # Released first: the worker is still being reaped (2 s grace) after the reset.
                        # The line discipline comes back just after CLEAR.
                        wait(lambda: term.pump(.01) or cooked(term.fd), 'cooked during the join', 1.5)
                        assert os.waitpid(term.pid, os.WNOHANG) == (0, 0), 'exited before the check'
                        # Restored once: a change made now survives the exit.
                        attrs = termios.tcgetattr(term.fd)
                        attrs[0] |= termios.IXANY
                        termios.tcsetattr(term.fd, termios.TCSANOW, attrs)
                    code = reaped(term.pid)
                    term.exited = True
                    while not term.closed: term.pump(.05)
                    after = bytes(term.raw[at:])
                    assert code == 0 and cooked(term.fd), (code, after[-400:])
                    assert BP_RESET in after and after.index(BP_RESET) < after.index(CLEAR), after[-400:]
                    # After a hangup nothing that could block follows the handback.
                    assert bool(exit_line(after)) == (sig == signal.SIGTERM), after[-400:]
                    if sig == signal.SIGTERM: assert after.index(CLEAR) < exit_line(after).start(), after[-400:]
                    assert term.screen.primary is None, 'left on the alternate screen'
                    if state == 'viewer': assert b'\x1b[?1002;1003;1004;1006;1016l' in after and b'\x1b[?1049l' in after
                    if state == 'busy':
                        assert termios.tcgetattr(term.fd)[0] & termios.IXANY, 'the line discipline was restored twice'
                        # The cancellation's receipt, published during the join, follows as plain text.
                        notice = b'partial side effects possible'
                        assert (notice in after[after.index(CLEAR):]) == (sig == signal.SIGTERM), after[-600:]
                finally:
                    term._close()
                print(f'{name} {state}: cooked once, modes off, status 0', flush=True)
            # The startup caret wait: no reply to CSI 6n. Hanu draws nothing more and hands the
            # terminal back within the 500 ms it allows a reply, so none reaches the shell.
            pid, fd = pty.fork()
            if pid == 0:
                try:
                    os.chdir(project)
                    fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack('HHHH', 32, 110, 0, 0))
                    os.execv(exe, ['hanu'])
                finally:
                    os._exit(127)
            raw = bytearray()
            try:
                def read(needle, seconds=5):
                    end = time.monotonic() + seconds
                    while needle not in raw:
                        assert time.monotonic() < end, (needle, bytes(raw[-300:]))
                        if select.select([fd], [], [], .05)[0]:
                            try: block = os.read(fd, 65536)
                            except OSError: block = b''
                            if not block: return False
                            raw.extend(block)
                    return True
                read(b'\x1b[6n')
                asked = len(raw)
                os.kill(pid, sig)
                began = time.monotonic()
                code = reaped(pid, 3)
                assert time.monotonic() - began < 1, 'the hand-back waited past the reply deadline'
                while read(b'\xff', 2): pass
                after = bytes(raw[asked:])
                assert code == 0 and cooked(fd) and b'Message Hanu' not in raw, (code, after)
                assert BP_RESET in after and CLEAR in after, after
            finally:
                os.close(fd)
            print(f'{name} during the caret wait: no frame, cooked, modes off', flush=True)


def check_suspend():
    """Ctrl+Z under an interactive bash: Hanu hands the terminal back and stops. After `bg` a
    finished turn writes nothing to the terminal; `fg` takes it back and draws the composer
    again below the shell's lines, with the answer that arrived meanwhile."""
    release = threading.Event()
    def reply(b,i,c):
        def stream():
            yield {'type':'response.output_text.delta','delta':'PARTIAL'}
            release.wait(20)
            yield complete(str(i), answer('ARRIVED-IN-BACKGROUND'))
        return stream(),False
    with Lab('suspend', reply), Terminal('suspend', shell=True) as term:
        hanu = os.tcgetpgrp(term.fd)  # the job, which outlives a killed shell
        try:
            at = term.submit('WAIT', 'working')
            term.until(at, [b'PARTIAL'])
            at = len(term.raw)
            # A kitty keyboard reply read in the same chunk as Ctrl+Z belongs to no one.
            os.write(term.fd, b'\x1a\x1b[?1u')
            term.until(at, [b'Stopped'])
            stopped = bytes(term.raw[at:])
            assert BP_RESET in stopped and stopped.index(CLEAR) < stopped.index(b'Stopped'), stopped
            at = len(term.raw)
            os.write(term.fd, b'bg\r')
            term.until(at, [term.prompt])
            # The turn ends in the background: Hanu must not draw, ask for the caret, read or set a mode.
            release.set()
            term.pump(1.5)
            end = time.monotonic() + 1.5
            while time.monotonic() < end: term.pump(.05)
            quiet = bytes(term.raw[at:])
            assert not any(seq in quiet for seq in (b'\x1b[?2026h', b'\x1b]7501', b'\x1b[6n', b'\x1b[>', b'Stopped')), quiet
            at = len(term.raw)
            os.write(term.fd, b'fg\r')
            term.until(at, [b'\x1b[6n'])
            term.until(at, [term.osc('done')])
            term.until(term.raw.index(term.osc('done'), at), [b'\x1b[?2026l'])
            assert not cooked(term.fd), 'raw mode not taken back'
            lines = term.screen.lines()
            assert sum(line.startswith('❯ Message Hanu') for line in lines) == 1, lines
            seen = '\n'.join(term.screen.history())  # scrollback, then the screen
            assert seen.count('ARRIVED-IN-BACKGROUND') == 1 and 'Stopped' in seen, seen
            print('suspend: Ctrl+Z, quiet in the background, fg redraws:\n' + '\n'.join(lines), flush=True)
            # Ctrl+Z, then fg straight away.
            at = len(term.raw)
            os.write(term.fd, b'\x1a')
            term.until(at, [b'Stopped'])
            at = len(term.raw)
            os.write(term.fd, b'fg\r')
            term.until(at, [b'\x1b[6n'])
            term.until(at, [b'\x1b[?2026l'])
            assert not cooked(term.fd), 'raw mode not taken back'
            assert sum(line.startswith('❯ Message Hanu') for line in term.screen.lines()) == 1, term.screen.lines()
            print('suspend: Ctrl+Z then fg redraws', flush=True)
            # Repeat from the expanded viewer. The shell owns primary until fg.
            at = len(term.raw)
            os.write(term.fd, b'\x0f')
            term.until(at, [b'Transcript'])
            os.write(term.fd, b'\x1a')
            term.until(at, [b'Stopped'])
            assert term.screen.primary is None and BP_RESET in term.raw[at:]
            at = len(term.raw)
            os.write(term.fd, b'bg\r')
            term.until(at, [term.prompt])
            os.write(term.fd, b'echo PANEL-SHELL\r')
            term.until(at, [b'PANEL-SHELL\r\n'])
            term.pump(.3)
            assert b'\x1b[?2026h' not in term.raw[at:]
            at = len(term.raw)
            os.write(term.fd, b'fg\r')
            term.until(at, [b'Transcript'])
            assert not cooked(term.fd) and term.screen.primary is not None
            os.write(term.fd, b'q')
            term.until(at, [b'Message Hanu'])
            assert 'PANEL-SHELL' in '\n'.join(term.screen.history()) and term.screen.primary is None
            # SIGTERM in the background exits without touching the terminal, which the shell owns:
            # under `stty tostop` a restore, a notice or the exit line would stop Hanu with SIGTTOU.
            at = len(term.raw)
            os.write(term.fd, b'\x1a')
            term.until(at, [b'Stopped'])
            at = len(term.raw)
            os.write(term.fd, b'bg\r')
            term.until(at, [term.prompt])
            at = len(term.raw)
            os.write(term.fd, b'stty tostop\r')
            term.until(at, [term.prompt])
            at = len(term.raw)
            # The quotes keep `status=` out of the echoed command: only the output has it.
            os.write(term.fd, b'kill -TERM %1; wait %1; echo stat""us=$?\r')
            term.until(at, [b'status='])
            term.until(term.raw.index(b'status=', at), [term.prompt])
            after = bytes(term.raw[at:])
            assert b'status=0' in after and not exit_line(after), after[-600:]
            assert not any(seq in after for seq in (b'\x1b[?2026h', b'\x1b[6n', CLEAR)), after[-600:]
            os.write(term.fd, b'exit\r')
            assert reaped(term.pid) == 0
            term.exited = True
            print('suspend: SIGTERM in the background under tostop exits silently, status 0', flush=True)
        finally:
            release.set()
            try: os.killpg(hanu, signal.SIGKILL)
            except ProcessLookupError: pass


def check_hangup(sentinel=None):
    """A real hangup, the PTY master closing, and SIGHUP while the terminal's output queue is
    full: Hanu exits through its handler with status 0 and never blocks on a write."""
    def reply(b,i,c): return [complete(str(i), answer('quiet'))],False
    with Lab('hangup', reply):
        term = Terminal('hangup-close', sentinel=sentinel)
        try:
            os.close(term.fd)
            term.fd = os.open('/dev/null', os.O_RDWR)  # for _close
            code = reaped(term.pid, 5)
            term.exited = True
            assert code == 0, code
        finally:
            term._close()
        print('hangup: the master closed, status 0', flush=True)
        term = Terminal('hangup-full', sentinel=sentinel)
        extra = None
        try:
            # Fill the queue through a second descriptor on the same terminal, then stop reading.
            TIOCGPTN = 0x80045430  # Linux; Python's termios lacks it
            n = struct.unpack('I', fcntl.ioctl(term.fd, TIOCGPTN, b'\0' * 4))[0]
            extra = os.open(f'/dev/pts/{n}', os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
            filled = 0
            try:
                while True: filled += os.write(extra, b'x' * 1024)
            except BlockingIOError: pass
            os.kill(term.pid, signal.SIGHUP)
            code = reaped(term.pid, 5)
            term.exited = True
            assert code == 0, code
        finally:
            if extra is not None: os.close(extra)
            term._close()
        print(f'hangup: SIGHUP with {filled} bytes queued, status 0', flush=True)


def check_exec():
    """/resume into another session after the binary was deleted: the exec fails, the terminal
    is already restored, and Hanu says how to resume that session by hand."""
    def reply(b,i,c): return [complete(str(i), answer('answer to ' + users(b)[-1]))],False
    keep = pathlib.Path(exe + '.keep')
    with Lab('exec', reply) as lab:
        other = lab.cli('-n', 'alpha', '-p', 'FIRST', '--json-events')[0]['start']['session_id']
        shutil.copy2(exe, keep)
        term = Terminal('exec')
        try:
            os.unlink(exe)
            def shown(needle):
                wait(lambda: term.pump(.02) or any(needle in line for line in term.screen.lines()), needle, 8)
            os.write(term.fd, b'/resume\r'); shown('Resume session')
            os.write(term.fd, b'alp'); shown('⌕ alp')
            at = len(term.raw)
            os.write(term.fd, b'\r')
            hint = f'could not relaunch: FileNotFound · hanu --resume {other}'.encode()
            term.until(at, [hint])
            code = reaped(term.pid)
            term.exited = True
            while not term.closed: term.pump(.05)
            after = bytes(term.raw[at:])
            assert code == 1 and cooked(term.fd), (code, after[-600:])
            assert after.index(CLEAR) < exit_line(after).start() < after.index(hint), after[-600:]
            assert after.count(b'FileNotFound') == 1, 'reported more than once: ' + repr(after[-600:])
            assert term.screen.primary is None
            print('exec failure:\n' + '\n'.join(line for line in term.screen.lines() if line.strip()), flush=True)
        finally:
            term._close()
            os.replace(keep, exe)


if __name__=='__main__':main()
