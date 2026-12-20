"""The TUI's language: HANU_LANGUAGE, and the `language` key over the locale."""
import json, os, pathlib, re, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from fixture import Lab, Terminal, answer, complete, project, setup, wait


def screen(term, pattern, what):
    def seen():
        term.pump(.02)
        return any(re.search(pattern, line) for line in term.screen.lines())
    wait(seen, what, 12)
    return next(line for line in term.screen.lines() if re.search(pattern, line))


def settings(term, tabs, key, source, session, agents, stats):
    start = term.submit('/status', None)
    term.until(start, [b'\x1b[?1049h'])
    screen(term, '^  ' + tabs + '$', 'settings tabs')
    screen(term, '^  ' + key + ' +env HANU_API_KEY$', 'translated key row')
    for keys, marker in [(b'\t', source), (b'\t', session), (b']', agents), (b'\t', stats)]:
        os.write(term.fd, keys)
        screen(term, marker, marker)
    os.write(term.fd, b'q')
    term.until(start, [b'\x1b[?1049l'])


def main():
    setup()
    def reply(body, i, conn):
        return [complete(str(i), answer('ok'))], False

    with Lab('language', reply):
        os.environ['HANU_LANGUAGE'] = 'zh-TW'
        with Terminal('language-env') as term:
            os.write(term.fd, b'/')
            row = screen(term, r'/rewind +\[ID\] · ', 'zh-TW popup row')
            assert row.endswith('[ID] · 回到較早的回合'), row
            screen(term, r'^工作階段 +↑/↓ 選擇 · Tab 自動完成 · Enter 執行 · Esc 關閉$', 'zh-TW group title and keys')
            assert not any(line.startswith('Session') for line in term.screen.lines())
            os.write(term.fd, b'\x15')
            settings(term, '狀態 · 設定 · 用量 · 統計', '金鑰', '寫入: 使用者', '尚無回應',
                     '這個工作階段沒有執行過子代理程式', '使用天數')
            term.submit('hello')  # the exit line names a session with a turn
            print('HANU_LANGUAGE=zh-TW:', row.strip(), flush=True)
        del os.environ['HANU_LANGUAGE']

        # The config key outranks the locale.
        os.environ['LANG'] = 'zh_TW.UTF-8'
        config = project / '.hanu/config.json'
        config.write_text(json.dumps({**json.loads(config.read_text()), 'language': 'zh-CN'}))
        with Terminal('language-key') as term:
            os.write(term.fd, b'/')
            row = screen(term, r'/rewind +\[ID\] · ', 'zh-CN popup row')
            assert row.endswith('[ID] · 回到较早的轮次'), row
            at = len(term.raw)
            os.write(term.fd, b'help\r')
            term.until(at, ['帮助 · Hanu'.encode()])
            at = len(term.raw)
            os.write(term.fd, b'q')
            term.until(at, [b'\x1b[?1049l'])
            settings(term, '状态 · 配置 · 用量 · 统计', '密钥', '写入: 用户', '暂无响应',
                     '此会话未运行过子智能体', '活跃天数')
            term.submit('hello')
            print('LANG=zh_TW.UTF-8 with "language": "zh-CN":', row.strip(), flush=True)
    print('PASS language: HANU_LANGUAGE selects zh-TW; the language key outranks LANG', flush=True)


if __name__ == '__main__':
    main()
