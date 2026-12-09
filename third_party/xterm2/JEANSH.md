# xterm2 5.2.0, with the wheel kept after a scroll position change

Copied from pub.dev's xterm2 5.2.0 (MIT, LICENSE beside this): lib/,
pubspec.yaml, LICENSE, README.md and CHANGELOG.md. Left out as bulk rather
than as a change: example/, media/, test/, tool/, script/ and bin/.

One change, in lib/src/ui/infinite_scroll_view.dart, `set position`: it now
moves `_onScroll` from the old ScrollPosition to the new one. 5.2.0 moved
`markNeedsLayout` instead, which `attach()` never added, so `_onScroll` stayed
on the old position.

Why (JEANSH-H): for a program that reads the mouse — Claude Code's fullscreen
view — xterm2 turns a scroll into wheel events through that `_onScroll`.
Flutter's Scrollable makes a new ScrollPosition whenever its dependencies
change, and they change when the terminal is moved in the tree: a tab page,
held by a GlobalKey, moves to another slot of the tabs' IndexedStack when a
tab before it opens or closes. From then on the wheel sent nothing, for as
long as the terminal lived, while PageUp still worked. Rebuilt from scratch
(leaving the alternate screen and coming back, a new tab) it worked again.

xterm2 5.3.0 has the same fix ("Keep application scrolling active when
Flutter replaces its scroll position") along with many other changes in how
keys and the mouse are encoded.

**Remove this override when we move to xterm2 >= 5.3.0:** delete
third_party/xterm2 and its dependency_overrides entry in pubspec.yaml
together.

## Packed scrollback

`BufferLine.pack()` holds a line that has left the viewport as bytes (printable
ASCII one byte a cell, trailing blanks dropped, colours and attributes as
runs) instead of 16 bytes a cell across the line's whole capacity. Every
method of the line unpacks it again first, so nothing is lost; the 256 most
recently unpacked lines are packed again as newer ones are read.
`Buffer.compactScrollback` packs the lines that left the viewport after each
`Terminal.write` and after a reflow. Measured at 10000 lines of typical output:
80 columns 19.5 MB to 0.55 MB, 120 columns 19.5 to 0.62, 250 columns 39.1 to 0.92.
Tests: test/xterm_line_pack_test.dart. Not in upstream xterm2.

## CSI 21 t is not answered

`CSI 21 t` (report window title) is ignored, as `20 t` already was. The title is
what a program set with OSC 0 or 2, and the report writes it to the program's
input, so a file shown with `cat` could put text, a command and a newline
among them, at the shell's prompt. Tests: test/terminal_title_report_test.dart.
Not in upstream xterm2.
