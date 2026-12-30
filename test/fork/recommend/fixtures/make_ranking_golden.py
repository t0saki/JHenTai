#!/usr/bin/env python3
"""Reference implementation of the arrangement of the recommendation list, and the generator of
test/fork/recommend/fixtures/ranking_golden.json. The Dart code must give the same order.

usage: python3 -I make_ranking_golden.py ranking_golden.json"""
import json, sys


def arrange(entries, interval, per_creator=3, gap=8, gap_old=25, lookahead=400):
    """entries: dicts gid, display, old, creators, batch - best first (display descending, then gid descending).
    Returns the gids in the order of the list."""
    kept, per = [], {}
    for e in entries:
        if e['old']:
            if interval == 0:
                continue
            n = per.get(e['batch'], 0)
            if n >= per_creator:
                continue
            per[e['batch']] = n + 1
        kept.append(e)
    queues = {False: [e for e in kept if not e['old']], True: [e for e in kept if e['old']]}
    taken = {False: [False] * len(queues[False]), True: [False] * len(queues[True])}
    head = {False: 0, True: 0}
    left = {False: len(queues[False]), True: len(queues[True])}
    out, last_any, last_old, last_old_pos = [], {}, {}, None

    def valid(e, pos):
        for c in e['creators']:
            if c in last_any and pos - last_any[c] < gap:
                return False
            if e['old'] and c in last_old and pos - last_old[c] < gap_old:
                return False
        return True

    def first_untaken(old):
        while head[old] < len(queues[old]) and taken[old][head[old]]:
            head[old] += 1
        return head[old]

    def first_valid(old, pos):
        seen, i = 0, first_untaken(old)
        while i < len(queues[old]) and seen < lookahead:
            if not taken[old][i]:
                if valid(queues[old][i], pos):
                    return i
                seen += 1
            i += 1
        return None

    while left[False] + left[True] > 0:
        pos = len(out)
        old_allowed = left[True] > 0 and (left[False] == 0 or last_old_pos is None or pos - last_old_pos >= interval)
        jn = first_valid(False, pos) if left[False] > 0 else None
        jo = first_valid(True, pos) if old_allowed else None
        if jn is None and jo is None:
            if left[False] > 0:
                jn = first_untaken(False)
            else:
                jo = first_untaken(True)
        old = not (jn is not None and (jo is None or queues[False][jn]['display'] >= queues[True][jo]['display']))
        j = jo if old else jn
        e = queues[old][j]
        taken[old][j] = True
        left[old] -= 1
        out.append(e['gid'])
        for c in e['creators']:
            last_any[c] = pos
            if old:
                last_old[c] = pos
        if old:
            last_old_pos = pos
    return out


class Rng:
    """xorshift32, as in the trainer"""

    def __init__(self, seed):
        self.s = seed & 0xFFFFFFFF or 1

    def next(self, n):
        x = self.s
        x ^= (x << 13) & 0xFFFFFFFF
        x ^= x >> 17
        x ^= (x << 5) & 0xFFFFFFFF
        self.s = x & 0xFFFFFFFF
        return self.s % n


def make(seed, n, creators, old_percent, batches, multi_percent=10, none_percent=10, steps=200):
    r = Rng(seed)
    entries = []
    for i in range(n):
        old = r.next(100) < old_percent
        k = r.next(100)
        if k < none_percent:
            cs = []
        else:
            # a few creators have most galleries
            pick = lambda: 'artist:c%d' % min(r.next(creators), r.next(creators))
            cs = sorted({pick() for _ in range(3 if k >= 100 - multi_percent else 1)})
        batch = None
        if old:
            batch = 'artist:c%d' % r.next(batches)
            cs = sorted(set(cs) | {batch})
        entries.append({'gid': 1000 + i, 'display': r.next(steps) / 50.0 - 2.0, 'old': old, 'creators': cs, 'batch': batch})
    entries.sort(key=lambda e: (-e['display'], -e['gid']))
    return entries


def case(name, entries, **params):
    p = dict(interval=10, per_creator=3, gap=8, gap_old=25, lookahead=400)
    p.update(params)
    return {
        'name': name,
        **p,
        'entries': [[e['gid'], e['display'], 1 if e['old'] else 0, e['creators'], e['batch']] for e in entries],
        'expected': arrange(entries, **p),
    }


def main(path):
    cases = [
        case('empty', []),
        case('one new', make(1, 1, 5, 0, 1)),
        case('typical', make(2, 300, 60, 30, 20)),
        case('every 5', make(3, 300, 60, 30, 20), interval=5),
        case('every 20', make(4, 300, 60, 30, 20), interval=20),
        case('no old works', make(5, 200, 40, 40, 10), interval=0),
        case('mostly old', make(6, 200, 40, 90, 30)),
        case('only old', make(7, 120, 30, 100, 40)),
        case('few creators, the gap cannot hold', make(8, 150, 3, 20, 3, multi_percent=0, none_percent=0)),
        case('one creator', make(9, 60, 1, 30, 1, multi_percent=0, none_percent=0)),
        case('many ties', make(10, 250, 50, 25, 15, steps=6)),
        case('short lookahead', make(11, 250, 4, 25, 4, none_percent=0), lookahead=3),
        case('wide gaps', make(12, 250, 30, 30, 12), gap=20, gap_old=60, per_creator=5),
        case('no gaps', make(13, 200, 30, 30, 12), gap=1, gap_old=1),
        case('large', make(14, 700, 150, 12, 50)),
    ]
    with open(path, 'w') as f:
        json.dump(cases, f, separators=(',', ':'))
    for c in cases:
        print('%-40s %5d entries -> %5d listed' % (c['name'], len(c['entries']), len(c['expected'])))


if __name__ == '__main__':
    main(sys.argv[1])
