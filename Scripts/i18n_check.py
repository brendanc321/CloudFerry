#!/usr/bin/env python3
"""Check translation files against a fresh extraction of the L("中文", "English") strings.

For each Resources/Localizations/<code>.json ({ "<English template>": "<translated template>" }) reports:
  missing   English templates in the source that the file doesn't translate (shown in English in the app)
  stale     keys the source no longer has (harmless; safe to delete)
  errors    translations the app would reject (falls back to English): unknown placeholder, a placeholder
            run like {0}{1} split up, placeholders in a string that has none
  warnings  translations that drop a placeholder the English has

Usage: Scripts/i18n_check.py [--dir DIR] [--src DIR] [--list] [--all] [--strict] [--write-missing OUTDIR] [code ...]
  --list            print the keys behind each count (first 15 each; --all for everything)
  --strict          exit 1 on missing / stale too (default: only on errors)
  --write-missing   write <code>.missing.json files (English → "") for translators
"""
import sys, os, json, re, argparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from i18n_extract import extract  # noqa: E402

def parse(t):
    """Same rules as the app (TranslationTable.parse): {{ }} literal, {n} placeholder, other braces are text."""
    segs, buf, i = [], [], 0
    while i < len(t):
        c = t[i]
        if c == '{':
            if t.startswith('{{', i): buf.append('{'); i += 2; continue
            m = re.match(r'\{(\d+)\}', t[i:])
            if m:
                if buf: segs.append(('t', ''.join(buf))); buf = []
                segs.append(('a', int(m.group(1)))); i += len(m.group(0)); continue
        elif c == '}' and t.startswith('}}', i):
            buf.append('}'); i += 2; continue
        buf.append(c); i += 1
    if buf: segs.append(('t', ''.join(buf)))
    return segs

def runs(segs):
    out, last_arg = [], False
    for k, v in segs:
        if k == 'a':
            if last_arg: out[-1].append(v)
            else: out.append([v])
            last_arg = True
        else:
            last_arg = False
    return out

def validate(en, tr):
    """(error or None, warning or None)"""
    e, t = parse(en), parse(tr)
    eargs = [v for k, v in e if k == 'a']
    targs = [v for k, v in t if k == 'a']
    if not eargs:
        return ('has placeholders but the English has none: ' + ' '.join('{%d}' % a for a in targs), None) if targs else (None, None)
    slot_of = {}
    for si, run in enumerate(runs(e)):
        for a in run: slot_of[a] = si
    rs = runs(e)
    i = 0
    while i < len(t):
        k, v = t[i]
        if k == 't': i += 1; continue
        if v not in slot_of: return ('unknown placeholder {%d}' % v, None)
        run = rs[slot_of[v]]
        seq = [x for kk, x in t[i:i + len(run)] if kk == 'a']
        if v != run[0] or seq != run or any(kk != 'a' for kk, _ in t[i:i + len(run)]):
            return ('placeholders ' + ''.join('{%d}' % a for a in run) + ' must stay together, in this order', None)
        i += len(run)
    dropped = sorted(set(eargs) - set(targs))
    return None, ('drops ' + ' '.join('{%d}' % a for a in dropped)) if dropped else None

def main():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    ap = argparse.ArgumentParser()
    ap.add_argument('--dir', default=os.path.join(root, 'Resources', 'Localizations'))
    ap.add_argument('--src', default=os.path.join(root, 'Sources', 'CloudFerry'))
    ap.add_argument('--list', action='store_true')
    ap.add_argument('--all', action='store_true')
    ap.add_argument('--strict', action='store_true')
    ap.add_argument('--write-missing')
    ap.add_argument('codes', nargs='*')
    a = ap.parse_args()

    items, _ = extract(a.src)
    keys = [x['en'] for x in items]
    keyset = set(keys)
    files = sorted(f for f in os.listdir(a.dir) if f.endswith('.json') and not f.endswith('.missing.json')) if os.path.isdir(a.dir) else []
    if a.codes: files = [f for f in files if f[:-5] in a.codes]
    if not files:
        print(f'No translation files in {a.dir} ({len(keys)} strings in the source).'); return 0
    print(f'{len(keys)} strings in the source ({sum(1 for x in items if x["args"])} with placeholders)\n')
    print(f'{"lang":8} {"translated":>12} {"missing":>8} {"stale":>6} {"errors":>7} {"warnings":>9}')
    bad = False
    for f in files:
        code = f[:-5]
        try:
            d = json.load(open(os.path.join(a.dir, f), encoding='utf-8'))
            assert isinstance(d, dict) and all(isinstance(k, str) and isinstance(v, str) for k, v in d.items())
        except Exception as ex:
            print(f'{code:8} UNREADABLE: {ex}'); bad = True; continue
        missing = [k for k in keys if not d.get(k)]
        stale = [k for k in d if k not in keyset]
        errors, warnings = [], []
        for k in keys:
            if d.get(k):
                err, warn = validate(k, d[k])
                if err: errors.append((k, err))
                if warn: warnings.append((k, warn))
        done = len(keys) - len(missing) - len(errors)
        print(f'{code:8} {done:>5} ({100 * done / max(1, len(keys)):3.0f}%) {len(missing):>8} {len(stale):>6} {len(errors):>7} {len(warnings):>9}')
        if errors or (a.strict and (missing or stale)): bad = True
        if a.list:
            lim = None if a.all else 15
            for title, rows in (('missing', [(k, '') for k in missing]), ('stale', [(k, '') for k in stale]),
                                ('errors', errors), ('warnings', warnings)):
                if not rows: continue
                print(f'  {title}:')
                for k, why in rows[:lim]:
                    print(f'    {json.dumps(k, ensure_ascii=False)}' + (f'  → {why}' if why else ''))
                if lim and len(rows) > lim: print(f'    … {len(rows) - lim} more')
        if a.write_missing and missing:
            os.makedirs(a.write_missing, exist_ok=True)
            json.dump({k: '' for k in missing}, open(os.path.join(a.write_missing, code + '.missing.json'), 'w', encoding='utf-8'),
                      ensure_ascii=False, indent=1)
    return 1 if bad else 0

if __name__ == '__main__':
    sys.exit(main())
