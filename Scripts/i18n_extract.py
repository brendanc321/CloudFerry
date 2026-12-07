#!/usr/bin/env python3
"""Extract L("中文", "English") calls from Swift sources into a translation catalog.

Interpolations \\( … ) become {0}, {1} … placeholders (same order in zh and en); literal braces are doubled.
The English template is the key of every translation file (Resources/Localizations/<code>.json).
An English argument of the form `cond ? "one" : "many"` yields one entry per branch.

Usage: Scripts/i18n_extract.py [src_dir=Sources/CloudFerry] [out.json]   (no out → summary only)
"""
import sys, os, json, re

def parse_literal(s, i):
    """s[i] == '"'. Returns (segments, end_index) where segments is a list of ('t', text) / ('x', expr)."""
    assert s[i] == '"'
    if s.startswith('"""', i):
        return None, i + 3
    i += 1
    segs, buf = [], []
    while i < len(s):
        c = s[i]
        if c == '\\':
            n = s[i + 1]
            if n == '(':
                # interpolation: scan balanced parens, skipping nested string literals
                depth, j = 1, i + 2
                while j < len(s) and depth:
                    if s[j] == '"':
                        _, j = parse_literal(s, j); continue
                    if s[j] == '(': depth += 1
                    elif s[j] == ')': depth -= 1
                    j += 1
                if buf: segs.append(('t', ''.join(buf))); buf = []
                segs.append(('x', s[i + 2:j - 1]))
                i = j; continue
            esc = {'n': '\n', 't': '\t', '"': '"', '\\': '\\', "'": "'", '0': '\0', 'r': '\r'}
            if n == 'u':
                k = s.index('}', i); buf.append(chr(int(s[i + 3:k], 16))); i = k + 1; continue
            buf.append(esc.get(n, n)); i += 2; continue
        if c == '"':
            if buf: segs.append(('t', ''.join(buf)))
            return segs, i + 1
        buf.append(c); i += 1
    raise ValueError('unterminated')

def template(segs):
    out, n = [], 0
    for kind, v in segs:
        if kind == 't': out.append(v.replace('{', '{{').replace('}', '}}'))
        else: out.append('{%d}' % n); n += 1
    return ''.join(out), n

def ternary_branches(s, k):
    """English argument at s[k] that isn't a literal: `cond ? "a" : "b"` (branches may nest). Returns the
    branch literals' segments, or None when the argument has any other shape."""
    depth, j, lits = 0, k, []
    while j < len(s):
        c = s[j]
        if c == '"':
            prev = s[:j].rstrip()[-1:]
            segs, end = parse_literal(s, j)
            if segs is None or prev not in ('?', ':'): return None
            lits.append(segs); j = end; continue
        if c in '([{': depth += 1
        elif c in ')]}':
            if depth == 0: break
            depth -= 1
        elif c == ',' and depth == 0: return None
        j += 1
    return lits or None

def extract(src_dir):
    cat, order, skipped = {}, [], 0
    def add(esegs, zsegs, where):
        en, ne = template(esegs); zh, _ = template(zsegs)
        if not en.strip(): return
        if en not in cat:
            cat[en] = {'en': en, 'zh': zh, 'args': ne, 'where': where}
            order.append(en)
    for fn in sorted(os.listdir(src_dir)):
        if not fn.endswith('.swift'): continue
        s = open(os.path.join(src_dir, fn), encoding='utf-8').read()
        for m in re.finditer(r'(?<![A-Za-z0-9_])L\(\s*"', s):
            i = m.end() - 1
            where = f'{fn}:{s.count(chr(10), 0, m.start()) + 1}'
            try:
                zsegs, j = parse_literal(s, i)
                k = j
                while s[k] in ' \t\n': k += 1
                if s[k] != ',' or zsegs is None: skipped += 1; continue
                k += 1
                while s[k] in ' \t\n': k += 1
                if s[k] != '"':
                    branches = ternary_branches(s, k)
                    if branches is None: skipped += 1; continue
                    for b in branches: add(b, zsegs, where)
                    continue
                esegs, _ = parse_literal(s, k)
                if esegs is None: skipped += 1; continue
            except Exception:
                skipped += 1; continue
            add(esegs, zsegs, where)
    return [cat[e] for e in order], skipped

def main(argv):
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    src = argv[1] if len(argv) > 1 else os.path.join(root, 'Sources', 'CloudFerry')
    items, skipped = extract(src)
    dyn = sum(1 for x in items if x['args'])
    dest = 'summary only'
    if len(argv) > 2:
        json.dump(items, open(argv[2], 'w', encoding='utf-8'), ensure_ascii=False, indent=1)
        dest = argv[2]
    print(f'{len(items)} unique strings ({dyn} with placeholders), skipped {skipped} non-literal calls -> {dest}')

if __name__ == '__main__':
    main(sys.argv)
