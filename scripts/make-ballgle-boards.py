# Makes the boards for Ballgle: games/ballgle/boards.txt (letters + every word hiding in each one) and /tmp/ballgle-boards.sql (just the letters).
# Needs:  npm i word-list   and   pip install wordfreq      Run:  python3 scripts/make-ballgle-boards.py path/to/word-list/words.txt
import random, sys
from wordfreq import zipf_frequency
N, HOW_MANY = 4, 500
W = {w.strip() for w in open(sys.argv[1])}; W = {w for w in W if 3 <= len(w) <= 16 and w.isalpha() and w.isascii()}
P = {w[:i] for w in W for i in range(1, len(w) + 1)}
BAG = 'e'*22 + 't'*14 + 'a'*15 + 'o'*13 + 'i'*12 + 'n'*12 + 's'*13 + 'r'*13 + 'h'*8 + 'd'*8 + 'l'*11 + 'u'*6 + 'c'*6 + 'm'*6 + 'w'*4 + 'f'*4 + 'g'*5 + 'y'*4 + 'p'*6 + 'b'*5 + 'v'*2 + 'k'*3 + 'q' + 'j' + 'x' + 'z'
NEXT = [[r * N + c for r in range(k // N - 1, k // N + 2) for c in range(k % N - 1, k % N + 2) if 0 <= r < N and 0 <= c < N and r * N + c != k] for k in range(N * N)]
def words(b):
    out = set()
    def go(k, s, used):
        s += 'qu' if b[k] == 'q' else b[k]
        if s not in P: return
        if s in W: out.add(s)
        for j in NEXT[k]:
            if j not in used: go(j, s, used | {j})
    for k in range(N * N): go(k, '', {k})
    return out
random.seed(1227); boards = []; seen = set()
while len(boards) < HOW_MANY:
    b = ''.join(random.sample(BAG, N * N))
    if b in seen or max(b.count(c) for c in b) > 3 or not 4 <= sum(b.count(c) for c in 'aeiou') <= 8: continue
    w = words(b); easy = {x for x in w if zipf_frequency(x, 'en') >= 3.1} - {'niger', 'erect', 'erected', 'lesbians', 'lesbian'}; seen.add(b)
    if not 70 <= len(w) <= 330 or len(easy) < 45 or max(map(len, easy)) < 7 or sum(len(x) >= 5 for x in easy) < 9: continue
    boards.append((b, sorted(easy, key=lambda x: (-len(x), -zipf_frequency(x, 'en'))), sorted(w - easy, key=lambda x: (-len(x), x))))
open('games/ballgle/boards.txt', 'w').write('\n'.join(f"{b} {','.join(e)} {','.join(r)}" for b, e, r in boards) + '\n')
open('/tmp/ballgle-boards.sql', 'w').write(','.join(b for b, _, _ in boards))
n = sorted(len(e) + len(r) for _, e, r in boards); print(len(boards), 'boards; words each: fewest', n[0], 'middle', n[len(n)//2], 'most', n[-1], '; with a Qu:', sum('q' in b for b, _, _ in boards))
print('longest everyday words:', ', '.join(sorted({e[0] for _, e, _ in boards}, key=len)[-40:]))
