#!/usr/bin/env python3
"""A stand-in for Claude Code's terminal behaviour, for the e2e that checks
typing follows the window that is key (#463 follow-up).

    e2e_focus_tui.py LOG

It turns on what Claude Code turns on (alternate screen, focus events 1004,
bracketed paste 2004, mouse 1000, 1002 and SGR 1006), redraws a spinner every
100 ms like a busy session, and appends every chunk it is typed to LOG as its
repr, so a runner can read, from the host, which window's program got a key.
"""
import os
import select
import sys
import termios
import tty

log = sys.argv[1]
out = sys.stdout


def say(text):
    out.write(text)
    out.flush()


say('\x1b[?1049h\x1b[?1004h\x1b[?2004h\x1b[?1000h\x1b[?1002h\x1b[?1006h\x1b[2J')
open(log, 'a').close()
fd = sys.stdin.fileno()
saved = termios.tcgetattr(fd)
tty.setraw(fd)
frames = 0
try:
    while True:
        ready, _, _ = select.select([fd], [], [], 0.1)
        if ready:
            data = os.read(fd, 4096)
            if not data:
                break
            with open(log, 'a') as f:
                f.write(repr(data.decode('utf-8', 'replace')) + '\n')
        frames += 1
        say('\x1b[1;1Hworking %s %d tokens\x1b[K' % ('|/-\\'[frames % 4], frames))
finally:
    termios.tcsetattr(fd, termios.TCSADRAIN, saved)
    say('\x1b[?1049l\x1b[?1004l\x1b[?2004l\x1b[?1000l\x1b[?1002l\x1b[?1006l')
