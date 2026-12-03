import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/ui/ctrl_click.dart';
import 'package:xterm2/xterm.dart';

/// What a Ctrl+tap can find in terminal text. Pure string work, so each
/// shape of path gets a line of its own rather than a session to print it in.
void main() {
  /// Each link in [text] as `kind target line`, then the text it covers.
  List<String> links(String text) => [
    for (final link in findLinks(text))
      '${link.kind.name} ${link.target} ${link.line} '
          '${text.substring(link.start, link.end)}',
  ];

  test('a URL, without the sentence it ends', () {
    expect(links('docs at https://dart.dev/tools. Then'), [
      'url https://dart.dev/tools null https://dart.dev/tools',
    ]);
  });

  test('absolute and home paths', () {
    expect(links('ls /etc/hosts ~/dev'), [
      'path /etc/hosts null /etc/hosts',
      'path ~/dev null ~/dev',
    ]);
  });

  test('a relative path keeps its line and column apart, and leaves grep '
      'text behind', () {
    expect(links('lib/src/ui/magic_key.dart:12:3 lib/a.dart:3:import'), [
      'path lib/src/ui/magic_key.dart 12 lib/src/ui/magic_key.dart:12:3',
      'path lib/a.dart 3 lib/a.dart:3',
    ]);
  });

  test('quotes, brackets and trailing punctuation come off', () {
    expect(links('("./run.sh"), [../up/]; see lib/x.dart.'), [
      'path ./run.sh null ./run.sh',
      'path ../up/ null ../up/',
      'path lib/x.dart null lib/x.dart',
    ]);
  });

  test('a bare name is only a maybe; numbers and comment slashes are not '
      'names', () {
    expect(links('README.md, v1.2.3 or 3.14 //'), [
      'name README.md null README.md',
    ]);
  });

  group('paths with spaces and shell escapes', () {
    test('backslash escapes are one link, unescaped', () {
      expect(links(r'cat ~/ini\ file\(20\).txt now'), [
        r'path ~/ini file(20).txt null ~/ini\ file\(20\).txt',
      ]);
      expect(
        links(
          r'./a\ \&\ b\\c\'
          "'"
          'd.txt',
        ),
        [r"path ./a & b\c'd.txt null ./a\ \&\ b\\c\'d.txt"],
      );
    });

    test('a path at the line end, with a sentence stop and a line number', () {
      expect(links(r'see ~/my\ notes.md.'), [
        r'path ~/my notes.md null ~/my\ notes.md',
      ]);
      expect(links(r'/tmp/a\ b.dart:12:3 x'), [
        r'path /tmp/a b.dart 12 /tmp/a\ b.dart:12:3',
      ]);
      // An escaped closing bracket is part of the name, not punctuation.
      expect(links(r'(~/a\ b\))'), [r'path ~/a b) null ~/a\ b\)']);
    });

    test('quoted paths, single and double', () {
      expect(links("open '~/a b.txt' and \"./c d/e f\""), [
        'path ~/a b.txt null ~/a b.txt',
        'path ./c d/e f null ./c d/e f',
      ]);
      expect(links(r'"~/say \"hi\" $x.txt"'), [
        r'path ~/say "hi" $x.txt null ~/say \"hi\" $x.txt',
      ]);
    });

    test("ls's quoting: 'a b.txt' is a maybe, \$'…' decodes its bytes", () {
      expect(links("'my file (1).txt'  other"), [
        'name my file (1).txt null my file (1).txt',
      ]);
      expect(links(r"$'./caf\303\251 b.txt' x"), [
        r'path ./café b.txt null ./caf\303\251 b.txt',
      ]);
    });

    test('mixed with URLs and plain paths', () {
      expect(links(r'https://x.dev/a\ b ~/p\ q /etc/hosts'), [
        r'url https://x.dev/a\ null https://x.dev/a\',
        r'path ~/p q null ~/p\ q',
        'path /etc/hosts null /etc/hosts',
      ]);
    });

    test('a name that holds a command stays a name', () {
      expect(links(r'~/a\ $(touch\ x)\;`id`.txt'), [
        r'path ~/a $(touch x);`id`.txt null ~/a\ $(touch\ x)\;`id`.txt',
      ]);
    });

    test('false positives: no path prefix, no closing quote, controls', () {
      expect(links(r'foo\ bar baz'), isEmpty);
      expect(links("say 'hello world and ./x"), ['path ./x null ./x']);
      expect(links("'hello world'"), isEmpty);
      // A newline or tab in a name is refused, not opened.
      expect(links(r"$'./a\nb c'"), isEmpty);
      expect(links(r"$'./a\tb c'"), isEmpty);
      expect(links(r"$'./bad\377 c'"), isEmpty);
      expect(links(r'"//"'), isEmpty);
    });
  });

  test('the dropped-file path, escaped as iTerm2 writes it, is one link on '
      'any row of a wrapped line', () {
    const path = r'/Users/triasbratayudhana/Downloads/message\ \(48\).txt';
    for (final width in [80, 40, 30, 17]) {
      final terminal = Terminal()..resize(width, 8);
      terminal.write('\$ open $path now');
      final rows = (('\$ open $path now').length / width).ceil();
      for (var row = 0; row < rows; row++) {
        for (var x = 0; x < width; x++) {
          final at = row * width + x;
          if (at < 7 || at >= 7 + path.length) continue;
          expect(
            linkAt(terminal.buffer, CellOffset(x, row))?.target,
            '/Users/triasbratayudhana/Downloads/message (48).txt',
            reason: 'width $width cell $x,$row',
          );
        }
      }
    }
  });

  test('a path printed with bare spaces: the link is its first word and the '
      'longer names come back longest first', () {
    final terminal = Terminal()..resize(80, 4);
    terminal.write(
      '> /Users/x/Downloads/message (48).txt, then /etc/hosts\r\n'
      'ls /etc/hosts\r\n'
      '/tmp/a.txt:3 x',
    );
    final first = CellOffset(10, 0);
    expect(
      linkAt(terminal.buffer, first)?.target,
      '/Users/x/Downloads/message',
    );
    expect(pathExtensions(terminal.buffer, first), [
      '/Users/x/Downloads/message (48).txt, then',
      '/Users/x/Downloads/message (48).txt',
    ]);
    // Another path on the line ends the extending; a line number, a path
    // already at line end and a path with no more words have none.
    expect(pathExtensions(terminal.buffer, const CellOffset(5, 1)), isEmpty);
    expect(pathExtensions(terminal.buffer, const CellOffset(3, 2)), isEmpty);
  });

  test('a path the terminal wrapped is found whole, from either row', () {
    final terminal = Terminal()..resize(20, 5);
    // "open lib/src/ui/term" | "inal_page.dart now"
    terminal.write('open lib/src/ui/terminal_page.dart now');

    for (final cell in const [CellOffset(6, 0), CellOffset(3, 1)]) {
      expect(
        linkAt(terminal.buffer, cell)?.target,
        'lib/src/ui/terminal_page.dart',
      );
    }
    expect(linkAt(terminal.buffer, const CellOffset(1, 0)), isNull);
  });

  test('a file: hyperlink is a path on the host, whatever host it names; '
      'anything else is a URL for openUrl to rule on', () {
    String open(String address) {
      final link = hyperlinkTarget(address);
      return '${link.kind.name} ${link.target}';
    }

    expect(open('file:///home/me/notes.txt'), 'path /home/me/notes.txt');
    // How `ls --hyperlink` writes one, with the host's name in it.
    expect(
      open('file://box/home/me/my%20notes.txt'),
      'path /home/me/my notes.txt',
    );
    expect(open('https://dart.dev'), 'url https://dart.dev');
    expect(open('intent:#Intent;end'), 'url intent:#Intent;end');
    expect(open('COR-6025'), 'url COR-6025');
  });

  group('selectedText, what a copy out of the terminal takes', () {
    /// A terminal [width] columns wide with [text] written into it.
    Buffer drawn(String text, {int width = 80}) {
      final terminal = Terminal()..resize(width, 5);
      terminal.write(text);
      return terminal.buffer;
    }

    /// Rows [from] to [to], whole, as a selection dragged across them.
    BufferRange rows(int from, [int? to]) =>
        BufferRangeLine(CellOffset(0, from), CellOffset(80, to ?? from));

    test('keeps the gaps a program stepped over with the cursor, as spaces', () {
      // How a renderer like Claude Code's draws a line: a word, the cursor one
      // cell on, the next word, never a space written.
      final buffer = drawn(
        'git\x1b[1Cpush\x1b[1Corigin\x1b[1C--delete\x1b[1Csome-branch',
      );

      // xterm2's own reading, which every copy used to take.
      expect(buffer.getText(rows(0), true), 'gitpushorigin--deletesome-branch');
      expect(
        selectedText(buffer, rows(0)),
        'git push origin --delete some-branch',
      );
    });

    test('a wider jump is as many spaces as cells, but a tab stays a tab', () {
      expect(selectedText(drawn('a\x1b[3Cb'), rows(0)), 'a   b');
      final tabbed = drawn('a\tb\x1b[2Cc');
      expect(selectedText(tabbed, rows(0)), 'a\tb  c');
    });

    test('a line of ordinary spaces copies as it always did', () {
      final buffer = drawn('git push  origin   --delete some-branch   ');
      expect(
        selectedText(buffer, rows(0)),
        'git push  origin   --delete some-branch',
      );
      expect(selectedText(buffer, rows(0)), buffer.getText(rows(0), true));
    });

    test('blank cells after the last written one are never padded out', () {
      final buffer = drawn('one\x1b[5C\r\n\r\ntwo\x1b[1Cthree');
      expect(selectedText(buffer, rows(0, 2)), 'one\n\ntwo three');
      expect(
        selectedText(
          buffer,
          BufferRangeLine(const CellOffset(1, 0), const CellOffset(6, 0)),
        ),
        'ne',
      );
    });

    test('wide characters keep their width, a jump between them a space', () {
      final buffer = drawn('日本\x1b[1C語 ok');
      expect(selectedText(buffer, rows(0)), '日本 語 ok');
      // A selection starting on the right half of 本 still takes all of it.
      expect(
        selectedText(
          buffer,
          BufferRangeLine(const CellOffset(3, 0), const CellOffset(7, 0)),
        ),
        '本 語',
      );
    });

    test('a line that wrapped joins back up with nothing between its rows', () {
      // "abcdefgh j" | "kl mn", the second row carrying on from the first.
      final buffer = drawn('abcdefgh\x1b[1Cjkl\x1b[1Cmn', width: 10);
      expect(selectedText(buffer, rows(0, 1)), 'abcdefgh jkl mn');
      final plain = drawn('abcdefghijkl mn', width: 10);
      expect(selectedText(plain, rows(0, 1)), 'abcdefghijkl mn');
      expect(selectedText(plain, rows(0, 1)), plain.getText(rows(0, 1), true));

      // A wide character that did not fit in the last column goes to the next
      // row, leaving that column blank: no space for it.
      final wide = drawn('abcd日x', width: 5);
      expect(selectedText(wide, rows(0, 1)), 'abcd日x');
      expect(selectedText(wide, rows(0, 1)), wide.getText(rows(0, 1), true));
    });

    test('a block selection is its rows, one to a line', () {
      final buffer = drawn('ab\x1b[1Ccd\r\nef\x1b[1Cgh');
      expect(
        selectedText(
          buffer,
          BufferRangeBlock(const CellOffset(1, 0), const CellOffset(4, 1)),
        ),
        'b c\nf g',
      );
    });
  });
}
