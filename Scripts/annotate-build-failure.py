#!/usr/bin/env python3
"""Expose bounded failure context as Actions annotations; keep the raw log separate."""
import collections
import re
import sys

ANSI = re.compile(r'\x1b\[[0-9;]*[A-Za-z]|\x1b\]8;.*?(?:\x1b\\|\x07)')
ERROR = re.compile(r'error:|failed -|failed \(|fatal error:|\*\* BUILD FAILED|make(?:\[\d+\])?: \*\*\*', re.I)


def contexts(lines):
    before = collections.deque(maxlen=2)
    selected = []
    remaining = 0
    hits = 0
    for raw in lines:
        line = ANSI.sub('', raw).rstrip('\r\n')[:2000]
        if ERROR.search(line) and hits < 20:
            hits += 1
            if remaining == 0:
                selected.extend(before)
            selected.append(line)
            remaining = 4
        elif remaining:
            selected.append(line)
            remaining -= 1
        before.append(line)
    return list(dict.fromkeys(selected))[-100:]


def annotation(lines):
    text = '\n'.join(lines)[:12000]
    return '::error title=Package build failure::' + text.replace('%', '%25').replace('\r', '%0D').replace('\n', '%0A')


def main():
    with open(sys.argv[1], encoding='utf-8', errors='replace') as log:
        lines = contexts(log)
    if not lines:
        lines = ['Build failed without a recognized error line. Download the package-build diagnostic artifact.']
    print(annotation(lines))


if __name__ == '__main__':
    main()
