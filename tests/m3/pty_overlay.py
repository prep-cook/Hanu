"""Byte oracle: Tab completion, wheel input, bounded archive and resumed OSC cwd."""
import os, pathlib, socket, subprocess, sys, termios
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, exe, locate, project, setup, tool, users, write_png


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
            key(b'\x0f',b'UNIQUE-REAL-EOF');key(b'\x1b[H','L · End ↓'.encode())
            help_at=len(term.raw);key(b'/help\r',b'/rewind [ID]');term.until(help_at,[b'n/N next/previous'])
            assert b'/theme [main|moon|dawn|mist]' in term.raw[help_at:]
            key(b'/rew\t\r',b'committed boundary tree');key(b'\x1b',b'Hanu');key(b'/con\t\r',b'(read only)');key(b'q',b'Hanu');assert len(lab.wires)==2
        # A project may select a theme but cannot supply (or poison) the palette.
        shadow=project/'.hanu/themes';shadow.mkdir();(shadow/'moon.json').write_text('{')
        with Terminal('raw-resumed',['--resume',sd.name,'--theme','moon']) as term:
            cwd=str(project/'bounded').encode();assert b'\x1b]7;file://'+socket.gethostname().encode()+cwd+b'\x1b\\' in term.raw and b'\x1b]2;'+cwd+b'\x1b\\' in term.raw
            colors={
                b'main':(b'38;35;58',b'224;222;244'),
                b'moon':(b'57;53;82',b'224;222;244'),
                b'dawn':(b'242;233;225',b'87;82;121'),
                b'mist':(b'220;231;241',b'51;65;85'),
            }
            def truecolor(frame,name):
                overlay,text=colors[name]
                assert b'\x1b[48;2;'+overlay+b'm' in frame and b'\x1b[38;2;'+text+b'm' in frame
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
            (themes/'sky.json').write_text('{"base":"mist","colors":{"overlay_bg":"#123456","text":"#456789"}}')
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
            for args in ([],['absent'],['moon']):
                proc=subprocess.run([exe,'--resume',sd.name,'--theme',*args],cwd=project,stdin=slave,stdout=slave,stderr=subprocess.PIPE,timeout=5)
                assert proc.returncode!=0 and b'error: InvalidTheme' in proc.stderr,proc.stderr[-800:]
        finally:
            os.close(slave);os.close(master)
        print('real PTY: Tab opened three modals; bounded 512 KiB, both wheel directions, Home/End, Esc/q resumed OSC 7/2, first frame before idle, semicolon RGB on moon/dawn/mist/main/moon, distinct mist user colors, dawn/mist/user JSON Tab, invalid startup rejected, Kitty opt-in and cleanup; no extra creates',flush=True)

if __name__=='__main__':main()
