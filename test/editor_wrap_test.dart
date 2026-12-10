import 'package:flutter_test/flutter_test.dart';
import 'package:re_editor/re_editor.dart';
import 'package:sshbox/src/ui/editor_wrap.dart';

CodeLineEditingController _ctl(String text, CodeLineSelection sel) {
  final c = CodeLineEditingController.fromText(text);
  c.selection = sel;
  return c;
}

CodeLineSelection _sel(int bi, int bo, int ei, int eo) => CodeLineSelection(
  baseIndex: bi,
  baseOffset: bo,
  extentIndex: ei,
  extentOffset: eo,
);

void main() {
  group('wrapMultilineSelection', () {
    const text = 'one\n  two\nthree\nfour';

    test('wraps lines 2-4 with each pair, text between untouched', () {
      editorWrapPairs.forEach((open, close) {
        final c = _ctl(text, _sel(1, 2, 3, 2));
        expect(wrapMultilineSelection(c, open), isTrue, reason: open);
        expect(
          c.text,
          'one\n  $open'
          'two\nthree\nfo$close'
          'ur',
        );
        // The selection stays on the wrapped text, as on one line.
        expect(c.selection, _sel(1, 3, 3, 2));
        expect(c.selectedText, 'two\nthree\nfo');
      });
    });

    test('a backward selection wraps the same and stays backward', () {
      final c = _ctl(text, _sel(3, 2, 1, 2));
      expect(wrapMultilineSelection(c, '"'), isTrue);
      expect(c.text, 'one\n  "two\nthree\nfo"ur');
      expect(c.selection, _sel(3, 2, 1, 3));
    });

    test('a selection ending at the start of the next line', () {
      final c = _ctl(text, _sel(1, 0, 2, 0));
      expect(wrapMultilineSelection(c, '('), isTrue);
      expect(c.text, 'one\n(  two\n)three\nfour');
      expect(c.selection, _sel(1, 1, 2, 0));
    });

    test('a selection ending at a line end', () {
      final c = _ctl(text, _sel(0, 0, 1, 5));
      expect(wrapMultilineSelection(c, '['), isTrue);
      expect(c.text, '[one\n  two]\nthree\nfour');
    });

    test('a CRLF file is held as \\n by the page, so wraps as any other', () {
      // The page keeps the file's own break aside and saves it back.
      final c = _ctl('a\nb\nc', _sel(0, 0, 2, 1));
      expect(wrapMultilineSelection(c, '"'), isTrue);
      expect(c.text, '"a\nb\nc"');
    });

    test('one undo step restores the text', () {
      final c = _ctl(text, _sel(1, 2, 3, 2));
      wrapMultilineSelection(c, '"');
      c.undo();
      expect(c.text, text);
    });

    test('does nothing on one line, a caret or another character', () {
      var c = _ctl(text, _sel(1, 0, 1, 4));
      expect(wrapMultilineSelection(c, '"'), isFalse);
      expect(c.text, text);
      c = _ctl(text, _sel(1, 2, 1, 2));
      expect(wrapMultilineSelection(c, '"'), isFalse);
      c = _ctl(text, _sel(0, 0, 2, 1));
      expect(wrapMultilineSelection(c, 'x'), isFalse);
      expect(c.text, text);
    });
  });
}
