"""stream-growth.py's stand-in for an agent's output: colored log lines plus an in-place redrawn status block, like a TUI.

usage: stream-output.py [lines per second]"""
import sys, time
rate = float(sys.argv[1]) if len(sys.argv) > 1 else 20.0
n = 0
w = sys.stdout.write
while True:
    n += 1
    w(f"\x1b[38;5;{n % 200 + 16}m[{n:07d}]\x1b[0m streaming line {n} \u276f \u23fa item {n * 7919 % 100003} lorem ipsum dolor sit amet\r\n")
    if n % 10 == 0:
        # a 4-line status block, erased and redrawn in place (claude's spinner/status area)
        w("\x1b[1m\u273b Working\u2026\x1b[0m " + "\u2588" * (n % 40) + "\r\n\u23bf status " + str(n) + "\r\n\u2500" * 1 + "\u2500" * 60 + "\r\n> \r\n")
        w("\x1b[4A\x1b[J")
    sys.stdout.flush()
    time.sleep(1.0 / rate)
