#!/usr/bin/env python3
"""E40 S1: the compiler-warning ratchet.

Reads an xcodebuild log (compiler diagnostics, not source text), removes duplicates and compares the
warning counts with ci/swift_warning_baseline.txt. The baseline only falls:

  check    LOG BASELINE   fail if any (file, message) has MORE warnings than the baseline, or a new one appears.
                          Also fails if a count FELL, so the PR that fixes a warning lowers the baseline in the
                          same change (otherwise the spare room would hide a later regression).
  update   LOG BASELINE   rewrite the baseline from the log (use on a log from the CI toolchain).
  no-raise OLD NEW        fail if NEW (the baseline in this PR) raises any count or adds a key compared with OLD
                          (the baseline on the base branch). N60_BASELINE_RAISE_OK=1 skips the failure.

Baseline line: "<count>\\t<file relative to the repo>\\t<message>". Line numbers are left out so edits that move code
do not change the baseline. Duplicates (same file, line, column and message, as printed per architecture, per target
or again in a build summary) count once.

Run with: python3 -I ci/check_swift_warnings.py ...
"""
import os
import re
import sys

DIAG = re.compile(r'^(?P<file>/[^:\n]+?):(?P<line>\d+):(?P<col>\d+): warning: (?P<msg>.*)$')
BARE = re.compile(r'^(?:[A-Za-z0-9_+.\- ]+: )?warning: (?P<msg>.*)$')
HEX = re.compile(r'0x[0-9a-fA-F]+')


def relative(path, roots):
    for r in roots:
        if r and path.startswith(r.rstrip('/') + '/'):
            return path[len(r.rstrip('/')) + 1:]
    m = re.search(r'/(NotchSixty[A-Za-z]*|core|ci)/', path)
    return path[m.start() + 1:] if m else os.path.basename(path)


def parse_log(text, roots):
    seen = set()
    counts = {}
    for raw in text.splitlines():
        line = raw.strip()
        m = DIAG.match(line)
        if m:
            f = relative(m.group('file'), roots)
            msg = HEX.sub('0x', m.group('msg'))
            key = (f, m.group('line'), m.group('col'), msg)
        else:
            m = BARE.match(line)
            if not m:
                continue
            msg = HEX.sub('0x', m.group('msg'))
            f = '-'
            key = (f, '0', '0', msg)
        if key in seen:
            continue
        seen.add(key)
        counts[(f, msg)] = counts.get((f, msg), 0) + 1
    return counts


def read_baseline(path):
    counts = {}
    with open(path, encoding='utf-8') as fh:
        for n, line in enumerate(fh, 1):
            line = line.rstrip('\n')
            if not line or line.startswith('#'):
                continue
            parts = line.split('\t', 2)
            if len(parts) != 3 or not parts[0].isdigit():
                raise ValueError('%s:%d: not "<count>\\t<file>\\t<message>"' % (path, n))
            counts[(parts[1], parts[2])] = int(parts[0])
    return counts


HEADER = (
    '# Compiler-warning baseline (E40 S1). Written by ci/check_swift_warnings.py update from a CI log.\n'
    '# It only falls: CI fails on any count above it, and on any count below it until this file is lowered.\n'
    '# Lines: <count><TAB><file><TAB><message>.\n'
)


def write_baseline(path, counts):
    with open(path, 'w', encoding='utf-8') as fh:
        fh.write(HEADER)
        for (f, msg), c in sorted(counts.items()):
            fh.write('%d\t%s\t%s\n' % (c, f, msg))


def cmd_check(log, baseline):
    if not os.path.isfile(log):
        print('error: build log not found: %s' % log)
        return 2
    if not os.path.isfile(baseline):
        print('error: baseline not found: %s' % baseline)
        return 2
    text = open(log, encoding='utf-8', errors='replace').read()
    if 'BUILD SUCCEEDED' not in text:
        print('error: %s has no "BUILD SUCCEEDED" line; not a complete build log' % log)
        return 2
    roots = [os.environ.get('GITHUB_WORKSPACE', ''), os.getcwd()]
    cur = parse_log(text, roots)
    base = read_baseline(baseline)
    worse, better = [], []
    for k in sorted(set(cur) | set(base)):
        c, b = cur.get(k, 0), base.get(k, 0)
        if c > b:
            worse.append((k, b, c))
        elif c < b:
            better.append((k, b, c))
    print('Warnings: %d now, %d in the baseline.' % (sum(cur.values()), sum(base.values())))
    for (f, msg), b, c in worse:
        print('::error file=%s::New or more warnings (%d, baseline %d): %s' % (f, c, b, msg))
    for (f, msg), b, c in better:
        print('::error file=%s::Fewer warnings (%d, baseline %d); lower the baseline: %s' % (f, c, b, msg))
    if worse or better:
        print('\nTo regenerate after a fix: python3 -I ci/check_swift_warnings.py update <log> ci/swift_warning_baseline.txt')
        print('Never raise the baseline to make a PR pass; fix the warning instead.')
        return 1
    print('Warning baseline holds.')
    return 0


def cmd_update(log, baseline):
    text = open(log, encoding='utf-8', errors='replace').read()
    roots = [os.environ.get('GITHUB_WORKSPACE', ''), os.getcwd()]
    write_baseline(baseline, parse_log(text, roots))
    return 0


def cmd_no_raise(old, new):
    if not os.path.isfile(old):
        print('No baseline on the base branch yet; nothing to compare.')
        return 0
    o, n = read_baseline(old), read_baseline(new)
    raised = [(k, o.get(k, 0), c) for k, c in sorted(n.items()) if c > o.get(k, 0)]
    for (f, msg), b, c in raised:
        print('::error file=ci/swift_warning_baseline.txt::Baseline raised (%d to %d) for %s: %s' % (b, c, f, msg))
    if raised and os.environ.get('N60_BASELINE_RAISE_OK') != '1':
        print('The baseline may only fall. An owner-approved raise needs the "baseline-raise" label.')
        return 1
    if raised:
        print('Baseline raised with the baseline-raise label.')
    return 0


def main(argv):
    if len(argv) != 4 or argv[1] not in ('check', 'update', 'no-raise'):
        print(__doc__)
        return 2
    return {'check': cmd_check, 'update': cmd_update, 'no-raise': cmd_no_raise}[argv[1]](argv[2], argv[3])


if __name__ == '__main__':
    sys.exit(main(sys.argv))
