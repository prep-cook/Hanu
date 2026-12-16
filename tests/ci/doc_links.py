"""Check local Markdown links in docs/ and the en/zh design file pairs."""

from functools import cache
from pathlib import Path
import re
from urllib.parse import unquote, urlsplit

DOCS = Path(__file__).resolve().parents[2] / 'docs'


@cache
def prose(path):
    return re.sub(r'^```[^\n]*\n.*?^``` *$', '', path.read_text(), flags=re.M | re.S)


@cache
def anchors(path):
    text = prose(path)
    ids = set(re.findall(r'<a id="([^"]+)"', text))
    headings = set()
    for title in re.findall(r'^#{1,6} +(.+)$', text, re.M):
        slug = re.sub(r'[^\w -]', '', title.strip().lower()).replace(' ', '-')
        name = slug
        i = 0
        while name in headings:
            i += 1
            name = f'{slug}-{i}'
        headings.add(name)
    return ids | headings


errors = []
en, zh = ({p.name for p in (DOCS / lang / 'design').glob('*.md')} for lang in ('en', 'zh'))
for name in sorted(en ^ zh):
    errors.append(f'Unpaired design section: {name}')
count = 0
for page in sorted(DOCS.rglob('*.md')):
    for dest in re.findall(r'\]\(([^)\s]+)\)', prose(page)):
        url = urlsplit(dest)
        if url.scheme or url.netloc:
            continue
        count += 1
        target = page.parent / unquote(url.path) if url.path else page
        if not target.exists() or (url.fragment and unquote(url.fragment) not in anchors(target)):
            errors.append(f'{page.relative_to(DOCS.parent)}: {dest}')
if errors:
    raise SystemExit('\n'.join(errors))
print(f'{count} local links resolve; {len(en)} design section pairs match.')
