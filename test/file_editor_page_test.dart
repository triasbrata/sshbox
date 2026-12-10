import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:re_editor/re_editor.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/draft_store.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/telemetry/app_log.dart';
import 'package:sshbox/src/files/file_browser.dart';
import 'package:sshbox/src/ui/file_editor_page.dart';
import 'package:sshbox/src/ui/key_bar.dart';
import 'package:sshbox/src/ui/markdown_rich_editor.dart';
import 'package:sshbox/src/ui/mermaid_canvas.dart';
import 'package:sshbox/src/ui/mermaid_view.dart';
import 'package:sshbox/src/ui/settings_page.dart';
import 'package:sshbox/src/ui/text_size.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import 'fake_file_browser.dart';
import 'fake_file_picker.dart';
import 'fake_web_view.dart';

import 'package:sshbox/src/ui/tui.dart';

/// How many times the app log holds [line]: a test compares before and after.
int _logged(String line) => line.allMatches(appLog.current).length;

Future<void> _pumpEditor(
  WidgetTester tester,
  FakeFileBrowser browser, {
  String path = '/home/me/notes.txt',
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: FileEditorPage(browser: browser, path: path),
    ),
  );
  await tester.pumpAndSettle();
}

bool _canSave(WidgetTester tester) =>
    tester
        .widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.save_outlined),
        )
        .onPressed !=
    null;

/// A termul control by the word it gives a screen reader, which merges into
/// the bar around it rather than standing as a node of its own.
Finder _labelled(String label) => find.byWidgetPredicate(
  (widget) => widget is Semantics && widget.properties.label == label,
);

/// The source's text, which stays built behind Rich text.
CodeLineEditingController _editor(WidgetTester tester) => tester
    .widget<CodeEditor>(find.byType(CodeEditor, skipOffstage: false))
    .controller!;

/// The rich text's one field, which holds the whole file.
final _richFinder = find.descendant(
  of: find.byType(MarkdownRichEditor),
  matching: find.byType(EditableText),
);

TextEditingController _rich(WidgetTester tester) =>
    tester.widget<EditableText>(_richFinder).controller;

/// Puts the caret at [at] in the rich text, which draws what is around it as
/// text rather than apart.
Future<void> _richCaret(WidgetTester tester, int at) async {
  await tester.showKeyboard(_richFinder);
  _rich(tester).selection = TextSelection.collapsed(offset: at);
  await tester.pump();
}

/// Types [ins] over the selection, or at [at], as a keyboard does.
Future<void> _richType(WidgetTester tester, String ins, {int? at}) async {
  if (at != null) await _richCaret(tester, at);
  final v = _rich(tester).value;
  final sel = v.selection;
  tester.testTextInput.updateEditingValue(
    TextEditingValue(
      text: v.text.replaceRange(sel.start, sel.end, ins),
      selection: TextSelection.collapsed(offset: sel.start + ins.length),
    ),
  );
  await tester.pump();
}

/// Where the [k]th character of the rich text is on screen, once the caret
/// has made its section text.
Offset _richCharAt(WidgetTester tester, int k) {
  final editable = tester.state<EditableTextState>(_richFinder).renderEditable;
  final box = editable
      .getBoxesForSelection(TextSelection(baseOffset: k, extentOffset: k + 1))
      .first
      .toRect();
  return editable.localToGlobal(box.center);
}

/// Picks [entry] from the ⋮ menu. Not settled after, which would wait out the
/// toast these end with.
Future<void> _pick(WidgetTester tester, String entry) async {
  await tester.tap(find.byTooltip('More'));
  await tester.pumpAndSettle();
  await tester.tap(find.text(entry));
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
}

Future<void> _download(WidgetTester tester) => _pick(tester, 'Download');

/// A real 1×1 PNG: the engine decodes it for real here, which is what the
/// viewer's and the preview's failure states turn on.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEh'
  'QGAhKmMIQAAAABJRU5ErkJggg==',
);

/// Waits out the copies and their decodes, which are real file work rather
/// than anything on the test's fake clock.
Future<void> _settleImages(WidgetTester tester, {int wanted = 1}) async {
  for (
    var i = 0;
    i < 100 && find.byType(Image).evaluate().length < wanted;
    i++
  ) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
  }
}

/// What the app put on the clipboard, in place of the phone's own.
List<String> _useFakeClipboard() {
  final copied = <String>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      copied.add((call.arguments as Map)['text'] as String);
    }
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return copied;
}

const _unsavedWarning =
    "The download is the version on the server; your unsaved edits aren't "
    'in it.';

void main() {
  setUp(() => DraftStore.shared = DraftStore(InMemorySecretStore()));

  testWidgets('Ctrl with the wheel over an image tab zooms the picture only, '
      'not the UI text', (tester) async {
    SharedPreferences.setMockInitialValues({});
    uiTextSize.value = 1;
    final browser = FakeFileBrowser()..binary['/home/me/pic.png'] = _png;
    await tester.pumpWidget(
      UiZoomWheel(
        onZoom: (d) => uiTextSize.zoom(d),
        child: MaterialApp(
          home: FileEditorPage(browser: browser, path: '/home/me/pic.png'),
        ),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(InteractiveViewer), findsOneWidget);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(
      pointer.hover(tester.getCenter(find.byType(InteractiveViewer))),
    );
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, -100)));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(uiTextSize.value, 1);

    // Anywhere else in the page, the same turn zooms the text.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendEventToBinding(pointer.hover(const Offset(2, 2)));
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, -100)));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(uiTextSize.value, 1.1);
    uiTextSize.value = 1;
  });
  // The editor reads its text size and wrap setting when it opens.
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('Open in browser tab', () {
    Future<List<String>> pump(
      WidgetTester tester,
      String path, {
      bool offered = true,
    }) async {
      final browser = FakeFileBrowser()..contents[path] = '<h1>x</h1>';
      final opened = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: FileEditorPage(
            browser: browser,
            path: path,
            onOpenHtml: offered ? opened.add : null,
          ),
        ),
      );
      await tester.pumpAndSettle();
      return opened;
    }

    testWidgets('an HTML file offers it, and a text file does not', (
      tester,
    ) async {
      final opened = await pump(tester, '/home/me/a.html');
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open in browser tab'));
      await tester.pump();
      expect(opened, ['/home/me/a.html']);

      await pump(tester, '/home/me/notes.txt');
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      expect(find.text('Download'), findsOneWidget);
      expect(find.text('Open in browser tab'), findsNothing);
    });

    testWidgets('is not offered without web tabs', (tester) async {
      await pump(tester, '/home/me/a.htm', offered: false);
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      expect(find.text('Open in browser tab'), findsNothing);
    });

    testWidgets('and a button in the top bar, for an HTML file alone', (
      tester,
    ) async {
      final opened = await pump(tester, '/home/me/a.html');
      await tester.tap(find.byTooltip('Open in browser tab'));
      await tester.pump();
      expect(opened, ['/home/me/a.html']);

      await pump(tester, '/home/me/notes.txt');
      expect(find.byTooltip('Open in browser tab'), findsNothing);
      await pump(tester, '/home/me/a.html', offered: false);
      expect(find.byTooltip('Open in browser tab'), findsNothing);
    });
  });

  testWidgets('shows what the file holds', (tester) async {
    final browser = FakeFileBrowser();
    await _pumpEditor(tester, browser);

    expect(_editor(tester).text, 'first line\nsecond line\n');
    // Undo stops at the file as it came, not at the empty page before it.
    expect(_editor(tester).canUndo, isFalse);
  });

  testWidgets('keeps a CRLF file CRLF', (tester) async {
    final browser = FakeFileBrowser()
      ..contents['/home/me/notes.txt'] = 'one\r\ntwo\r\n';
    final opened = _logged('action editor open');
    final saves = _logged('action editor save');
    await _pumpEditor(tester, browser);
    expect(_logged('action editor open'), opened + 1);

    // Its line endings alone are not an edit.
    expect(_canSave(tester), isFalse);

    _editor(tester).text = 'one\ntwo\nthree\n';
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithIcon(IconButton, Icons.save_outlined));
    await tester.pumpAndSettle();

    expect(browser.contents['/home/me/notes.txt'], 'one\r\ntwo\r\nthree\r\n');
    expect(_logged('action editor save'), saves + 1);
    expect(_canSave(tester), isFalse);
  });

  testWidgets('remembers word wrap and text size', (tester) async {
    final browser = FakeFileBrowser();
    await _pumpEditor(tester, browser);
    CodeEditor editor() => tester.widget<CodeEditor>(find.byType(CodeEditor));
    Future<void> pick(String item) async {
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(item));
      await tester.pumpAndSettle();
    }

    expect(editor().wordWrap, isTrue);
    expect(editor().style!.fontSize, 13);

    await pick('Word wrap');
    await pick('Larger text');
    expect(editor().wordWrap, isFalse);
    expect(editor().style!.fontSize, 14);

    // Opened again, it comes back the way it was left.
    await tester.pumpWidget(const SizedBox());
    await _pumpEditor(tester, browser);
    expect(editor().wordWrap, isFalse);
    expect(editor().style!.fontSize, 14);
  });

  testWidgets('cannot save until something changed', (tester) async {
    final browser = FakeFileBrowser();
    await _pumpEditor(tester, browser);

    expect(_canSave(tester), isFalse);

    _editor(tester).text = 'edited\n';
    await tester.pumpAndSettle();
    expect(_canSave(tester), isTrue);

    // Typed back to what it was: there is nothing to send, so the button goes
    // quiet again rather than offering a write that changes nothing.
    _editor(tester).text = 'first line\nsecond line\n';
    await tester.pumpAndSettle();
    expect(_canSave(tester), isFalse);
  });

  testWidgets('saving writes through and settles', (tester) async {
    final browser = FakeFileBrowser();
    await _pumpEditor(tester, browser);

    _editor(tester).text = 'rewritten\n';
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithIcon(IconButton, Icons.save_outlined));
    // Not settled, which would wait out the toast: its overlay, the toast,
    // and its slide in.
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));

    expect(browser.contents['/home/me/notes.txt'], 'rewritten\n');
    expect(
      find.descendant(
        of: find.byType(TuiToastCard),
        matching: find.text('Saved notes.txt'),
      ),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    expect(_canSave(tester), isFalse);

    // The save moved the file on; the next one must start from there rather
    // than mistaking its own earlier save for somebody else's.
    _editor(tester).text = 'again\n';
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithIcon(IconButton, Icons.save_outlined));
    await tester.pumpAndSettle();
    expect(browser.contents['/home/me/notes.txt'], 'again\n');
    expect(find.text('Changed on the host'), findsNothing);
  });

  testWidgets('will not save over a version someone else saved', (
    tester,
  ) async {
    final browser = FakeFileBrowser();
    await _pumpEditor(tester, browser);

    _editor(tester).text = 'mine\n';
    await tester.pumpAndSettle();
    browser.externalEdit('/home/me/notes.txt', 'theirs\n');

    await tester.tap(find.widgetWithIcon(IconButton, Icons.save_outlined));
    await tester.pumpAndSettle();
    expect(find.text('Changed on the host'), findsOneWidget);
    expect(browser.contents['/home/me/notes.txt'], 'theirs\n');

    await tester.tap(find.bySemanticsLabel('Overwrite'));
    await tester.pumpAndSettle();
    expect(browser.contents['/home/me/notes.txt'], 'mine\n');
    expect(_canSave(tester), isFalse);
  });

  testWidgets('a conflict can take the host version instead', (tester) async {
    final browser = FakeFileBrowser();
    await _pumpEditor(tester, browser);

    _editor(tester).text = 'mine\n';
    await tester.pumpAndSettle();
    browser.externalEdit('/home/me/notes.txt', 'theirs\n');

    await tester.tap(find.widgetWithIcon(IconButton, Icons.save_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Reload'));
    await tester.pumpAndSettle();

    expect(_editor(tester).text, 'theirs\n');
    expect(_canSave(tester), isFalse);
  });

  testWidgets('reloading asks before dropping an edit', (tester) async {
    final browser = FakeFileBrowser();
    await _pumpEditor(tester, browser);
    final reloads = _logged('action editor reload');
    String text() => _editor(tester).text;

    _editor(tester).text = 'half typed';
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pumpAndSettle();
    expect(find.text('Discard changes?'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Keep editing'));
    await tester.pumpAndSettle();
    expect(text(), 'half typed');
    // Kept editing: nothing was reloaded, so nothing is logged.
    expect(_logged('action editor reload'), reloads);

    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Discard'));
    await tester.pumpAndSettle();
    expect(text(), 'first line\nsecond line\n');
    expect(_logged('action editor reload'), reloads + 1);
  });

  group('find', () {
    // re_editor searches in an isolate, whose answer only comes back in real
    // time rather than on the test's fake clock.
    Future<void> untilShown(WidgetTester tester, String text) async {
      for (var i = 0; i < 100 && find.text(text).evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
    }

    testWidgets('finds, steps between matches and replaces them all', (
      tester,
    ) async {
      await _pumpEditor(tester, FakeFileBrowser());

      await tester.tap(find.byTooltip('Find'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Find'), 'line');
      await untilShown(tester, '1/2');
      expect(find.text('1/2'), findsOneWidget);

      await tester.tap(_labelled('Next match'));
      await untilShown(tester, '2/2');
      expect(find.text('2/2'), findsOneWidget);
      expect(_editor(tester).selection.extentIndex, 1);

      await tester.tap(_labelled('Replace'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Replace with'),
        'row',
      );
      await tester.tap(find.text('All'));
      await tester.pumpAndSettle();
      expect(_editor(tester).text, 'first row\nsecond row\n');
    });

    testWidgets('says so when there is nothing to find', (tester) async {
      await _pumpEditor(tester, FakeFileBrowser());

      await tester.tap(find.byTooltip('Find'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Find'), 'nope');
      await untilShown(tester, 'No results');
      expect(find.text('No results'), findsOneWidget);

      await tester.tap(_labelled('Close find'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, 'Find'), findsNothing);
    });
  });

  testWidgets('goes to a line', (tester) async {
    await _pumpEditor(tester, FakeFileBrowser());

    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Go to line…'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(
        of: find.byType(TuiDialog),
        matching: find.byType(TextField),
      ),
      '2',
    );
    await tester.tap(find.bySemanticsLabel('go'));
    await tester.pumpAndSettle();

    expect(_editor(tester).selection.extentIndex, 1);
  });

  testWidgets('opens at the line asked for, and moves when asked again', (
    tester,
  ) async {
    final browser = FakeFileBrowser();
    Widget editor(int line) => MaterialApp(
      home: FileEditorPage(
        browser: browser,
        path: '/home/me/notes.txt',
        line: line,
      ),
    );

    await tester.pumpWidget(editor(2));
    await tester.pumpAndSettle();
    expect(_editor(tester).selection.extentIndex, 1);

    await tester.pumpWidget(editor(1));
    await tester.pumpAndSettle();
    expect(_editor(tester).selection.extentIndex, 0);
  });

  group('hardware keyboard', () {
    // The test's platform is Android, where re_editor binds no keys of its
    // own beyond Backspace and Enter: exactly the tablet's case.
    Future<CodeLineEditingController> focused(
      WidgetTester tester, [
      FakeFileBrowser? browser,
    ]) async {
      await _pumpEditor(tester, browser ?? FakeFileBrowser());
      await tester.tap(find.byType(CodeEditor));
      // Past the double-tap window the tap opened, so no timer outlives it.
      await tester.pump(const Duration(seconds: 1));
      final editor = _editor(tester)
        ..selection = const CodeLineSelection.collapsed(index: 0, offset: 0);
      await tester.pump();
      return editor;
    }

    (int, int) caret(CodeLineEditingController editor) =>
        (editor.selection.extentIndex, editor.selection.extentOffset);

    Future<void> press(
      WidgetTester tester,
      LogicalKeyboardKey key, {
      LogicalKeyboardKey? holding,
    }) async {
      if (holding != null) await tester.sendKeyDownEvent(holding);
      await tester.sendKeyEvent(key);
      if (holding != null) await tester.sendKeyUpEvent(holding);
      // A frame first, for a toast the key raised: the package takes it in on
      // the frame after, and a second's jump before that would run out its
      // countdown with nothing on screen to close, leaving it up for good.
      await tester.pump();
      // A moved caret restarts its blink on a timer; let it run out.
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('a quote typed over several lines wraps them (#468)', (
      tester,
    ) async {
      final editor = await focused(tester);
      editor
        ..text = 'one\ntwo\nthree\nfour'
        ..selection = const CodeLineSelection(
          baseIndex: 1,
          baseOffset: 0,
          extentIndex: 2,
          extentOffset: 5,
        );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.quote, character: '"');
      await tester.pump(const Duration(seconds: 1));
      expect(editor.text, 'one\n"two\nthree"\nfour');
      expect(editor.selectedText, 'two\nthree');
      // A quote with a caret, or on one line, is not this path's.
      expect(editor.selection.baseIndex, 1);
    });

    testWidgets('a quote with a caret is not taken for a wrap (#468)', (
      tester,
    ) async {
      final editor = await focused(tester);
      editor
        ..text = 'one\ntwo'
        ..selection = const CodeLineSelection.collapsed(index: 0, offset: 3);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.quote, character: '"');
      await tester.pump(const Duration(seconds: 1));
      expect(editor.text.split('\n').last, 'two');
      expect(editor.text.contains('"one'), isFalse);
    });

    testWidgets('arrows, Home and End move the cursor', (tester) async {
      final editor = await focused(tester);

      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(caret(editor), (0, 1));
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(caret(editor).$1, 1);
      await press(tester, LogicalKeyboardKey.end);
      expect(caret(editor), (1, 'second line'.length));
      await press(tester, LogicalKeyboardKey.arrowLeft);
      expect(caret(editor), (1, 'second line'.length - 1));
      await press(tester, LogicalKeyboardKey.home);
      expect(caret(editor), (1, 0));
      await press(tester, LogicalKeyboardKey.arrowUp);
      // Still the editor's keys: focus did not wander off to another widget.
      expect(caret(editor).$1, 0);
    });

    testWidgets('Shift selects, and Ctrl goes by word', (tester) async {
      final editor = await focused(tester);

      await press(
        tester,
        LogicalKeyboardKey.arrowRight,
        holding: LogicalKeyboardKey.controlLeft,
      );
      expect(caret(editor), (0, 'first'.length));

      await press(
        tester,
        LogicalKeyboardKey.end,
        holding: LogicalKeyboardKey.shiftLeft,
      );
      expect(editor.selectedText, ' line');
    });

    testWidgets('Ctrl+Z undoes and Ctrl+S saves', (tester) async {
      final browser = FakeFileBrowser();
      final editor = await focused(tester, browser);

      editor.text = 'edited\n';
      await tester.pumpAndSettle();
      await press(
        tester,
        LogicalKeyboardKey.keyS,
        holding: LogicalKeyboardKey.controlLeft,
      );
      await tester.pumpAndSettle();
      expect(browser.contents['/home/me/notes.txt'], 'edited\n');

      await press(
        tester,
        LogicalKeyboardKey.keyZ,
        holding: LogicalKeyboardKey.controlLeft,
      );
      expect(editor.text, 'first line\nsecond line\n');
    });
  });

  group('key bar', () {
    // Wide enough for every key at once, so none has to be scrolled to.
    setUp(() {
      final view =
          TestWidgetsFlutterBinding.instance.platformDispatcher.views.single;
      view.physicalSize = const Size(3200, 800);
      view.devicePixelRatio = 1;
    });
    tearDown(
      () => TestWidgetsFlutterBinding.instance.platformDispatcher.views.single
          .reset(),
    );

    Future<void> press(WidgetTester tester, String key) async {
      await tester.tap(find.text(key));
      await tester.pumpAndSettle();
    }

    (int, int) caret(WidgetTester tester) => (
      _editor(tester).selection.extentIndex,
      _editor(tester).selection.extentOffset,
    );

    testWidgets('moves the cursor and types where it is', (tester) async {
      await _pumpEditor(tester, FakeFileBrowser());
      final editor = _editor(tester);
      bool canUndo() =>
          tester
              .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.undo))
              .onPressed !=
          null;
      expect(canUndo(), isFalse);

      editor.selection = const CodeLineSelection.collapsed(index: 0, offset: 0);
      await tester.pumpAndSettle();

      await press(tester, '→');
      expect(caret(tester), (0, 1));
      await press(tester, '↓');
      expect(caret(tester).$1, 1);
      await press(tester, 'END');
      expect(caret(tester), (1, 'second line'.length));

      await press(tester, '{');
      await press(tester, 'TAB');
      expect(editor.text, 'first line\nsecond line{  \n');
      expect(canUndo(), isTrue);

      final typed = editor.text;
      await tester.tap(find.byTooltip('Undo'));
      await tester.pumpAndSettle();
      expect(editor.text, isNot(typed));
      await tester.tap(find.byTooltip('Redo'));
      await tester.pumpAndSettle();
      expect(editor.text, typed);
    });

    testWidgets('Tab types a real tab in a Makefile', (tester) async {
      final browser = FakeFileBrowser()..contents['/srv/Makefile'] = 'all:\n';
      await _pumpEditor(tester, browser, path: '/srv/Makefile');
      _editor(tester).selection = const CodeLineSelection.collapsed(
        index: 1,
        offset: 0,
      );
      await tester.pumpAndSettle();

      await press(tester, 'TAB');
      expect(_editor(tester).text, 'all:\n\t');
    });

    testWidgets('is not there without a file to act on', (tester) async {
      final browser = FakeFileBrowser()
        ..failReadWith = const FileBrowserException(
          'This looks like a binary file.',
          fault: FileBrowserFault.notText,
        );
      await _pumpEditor(tester, browser);
      expect(find.byType(EditorKeyBar), findsNothing);
    });
  });

  group('sudo', () {
    const denied = FileBrowserException(
      'Could not open: permission denied.',
      fault: FileBrowserFault.permissionDenied,
    );
    final passwordField = find.descendant(
      of: find.byType(TuiDialog),
      matching: find.byType(TextField),
    );
    String text(WidgetTester tester) => _editor(tester).text;

    // The page's spinner keeps turning behind the password dialog, so nothing
    // settles while it is up: pump just long enough for it to open.
    Future<void> untilPrompted(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('opens a file the login may not read', (tester) async {
      final browser = SudoFakeFileBrowser()..failReadWith = denied;
      await _pumpEditor(tester, browser);

      await tester.tap(find.text('OPEN WITH SUDO'));
      await untilPrompted(tester);
      expect(find.bySemanticsLabel('sudo password'), findsOneWidget);
      await tester.enterText(passwordField, 'hunter2');
      await tester.tap(find.bySemanticsLabel('Continue'));
      await tester.pumpAndSettle();

      expect(text(tester), 'first line\nsecond line\n');
      expect(find.textContaining('as root'), findsOneWidget);

      // The save goes the same way, on the password already given.
      _editor(tester).text = 'root edit\n';
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithIcon(IconButton, Icons.save_outlined));
      await tester.pumpAndSettle();
      expect(browser.contents['/home/me/notes.txt'], 'root edit\n');
      expect(browser.sudoWrites, ['/home/me/notes.txt']);
      // Tried without one first, for a sudo that might not have asked.
      expect(browser.passwordsTried, [null, 'hunter2', 'hunter2']);
    });

    testWidgets('a file opened with sudo is never kept as a draft', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final browser = SudoFakeFileBrowser()..failReadWith = denied;
      await tester.pumpWidget(
        MaterialApp(
          home: FileEditorPage(
            browser: browser,
            path: '/home/me/notes.txt',
            draftKey: 'box:/home/me/notes.txt',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('OPEN WITH SUDO'));
      await untilPrompted(tester);
      await tester.enterText(passwordField, 'hunter2');
      await tester.tap(find.bySemanticsLabel('Continue'));
      await tester.pumpAndSettle();

      _editor(tester).text = 'root secret\n';
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpWidget(const SizedBox());

      expect(await DraftStore.shared.read('box:/home/me/notes.txt'), isNull);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys().where((k) => k.contains('draft')), isEmpty);
    });

    testWidgets('asks for no password where sudo does not', (tester) async {
      final browser = SudoFakeFileBrowser()
        ..failReadWith = denied
        ..sudoPassword = null;
      await _pumpEditor(tester, browser);

      await tester.tap(find.text('OPEN WITH SUDO'));
      await tester.pumpAndSettle();

      expect(find.bySemanticsLabel('sudo password'), findsNothing);
      expect(text(tester), 'first line\nsecond line\n');
    });

    testWidgets('a wrong password is turned down and asked for again', (
      tester,
    ) async {
      final browser = SudoFakeFileBrowser()..failReadWith = denied;
      await _pumpEditor(tester, browser);

      await tester.tap(find.text('OPEN WITH SUDO'));
      await untilPrompted(tester);
      await tester.enterText(passwordField, 'wrong');
      await tester.tap(find.bySemanticsLabel('Continue'));
      await tester.pumpAndSettle();
      expect(find.text('sudo did not accept that password.'), findsOneWidget);

      await tester.tap(find.text('OPEN WITH SUDO'));
      await untilPrompted(tester);
      await tester.enterText(passwordField, 'hunter2');
      await tester.tap(find.bySemanticsLabel('Continue'));
      await tester.pumpAndSettle();
      expect(text(tester), 'first line\nsecond line\n');
    });

    testWidgets('a save the login is refused can go through sudo', (
      tester,
    ) async {
      final browser = SudoFakeFileBrowser()
        ..failWriteWith = const FileBrowserException(
          'Could not save: permission denied.',
          fault: FileBrowserFault.permissionDenied,
        );
      await _pumpEditor(tester, browser);

      _editor(tester).text = 'edited\n';
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithIcon(IconButton, Icons.save_outlined));
      // Not settled, which would wait out the toast the offer is on.
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        browser.contents['/home/me/notes.txt'],
        'first line\nsecond line\n',
      );

      await tester.tap(
        find.descendant(
          of: find.byType(TuiToastCard),
          matching: find.text('SAVE WITH SUDO'),
        ),
      );
      await untilPrompted(tester);
      await tester.enterText(passwordField, 'hunter2');
      await tester.tap(find.bySemanticsLabel('Continue'));
      await tester.pumpAndSettle();

      expect(browser.contents['/home/me/notes.txt'], 'edited\n');
      expect(_canSave(tester), isFalse);
      expect(find.textContaining('as root'), findsOneWidget);
    });

    testWidgets('offers nothing where the transport has no sudo', (
      tester,
    ) async {
      final browser = FakeFileBrowser()..failReadWith = denied;
      await _pumpEditor(tester, browser);

      expect(find.text('Could not open: permission denied.'), findsOneWidget);
      expect(find.text('OPEN WITH SUDO'), findsNothing);
    });
  });

  testWidgets('offers back an edit the app never got to save', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final browser = FakeFileBrowser();
    Widget editor() => MaterialApp(
      home: FileEditorPage(
        browser: browser,
        path: '/home/me/notes.txt',
        draftKey: 'box:/home/me/notes.txt',
      ),
    );
    String text() => _editor(tester).text;

    await tester.pumpWidget(editor());
    await tester.pumpAndSettle();
    _editor(tester).text = 'draft\n';
    await tester.pump(const Duration(seconds: 3));

    // The app goes away with the edit unsaved, and comes back to the file.
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(editor());
    await tester.pumpAndSettle();

    const banner = 'There are unsaved edits to this file from last time.';
    expect(find.text(banner), findsOneWidget);
    expect(text(), 'first line\nsecond line\n');

    await tester.tap(find.bySemanticsLabel('Restore'));
    await tester.pumpAndSettle();
    expect(find.text(banner), findsNothing);
    expect(text(), 'draft\n');

    await tester.tap(find.widgetWithIcon(IconButton, Icons.save_outlined));
    await tester.pumpAndSettle();
    expect(browser.contents['/home/me/notes.txt'], 'draft\n');

    // Saved, so there is nothing left to offer next time.
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(editor());
    await tester.pumpAndSettle();
    expect(find.text(banner), findsNothing);
  });

  testWidgets('guards an unsaved edit against a stray back', (tester) async {
    final browser = FakeFileBrowser();
    await _pumpEditor(tester, browser);

    _editor(tester).text = 'half typed';
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();

    // There is no undo on the far end, so leaving has to be deliberate.
    expect(find.text('Discard changes?'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Keep editing'));
    await tester.pumpAndSettle();
    expect(find.byType(CodeEditor), findsOneWidget);
  });

  testWidgets('refuses a file too large to edit, and says how large', (
    tester,
  ) async {
    final browser = FakeFileBrowser()
      ..failReadWith = const FileBrowserException(
        '48 MB is too large to open here. Use the terminal for a file this '
        'size.',
        fault: FileBrowserFault.tooLarge,
      );
    await _pumpEditor(tester, browser);

    expect(find.textContaining('too large to open here'), findsOneWidget);
    // No field at all: a truncated edit saved back would destroy the rest.
    expect(find.byType(CodeEditor), findsNothing);
    expect(_canSave(tester), isFalse);
  });

  testWidgets('refuses a binary file', (tester) async {
    final browser = FakeFileBrowser()
      ..failReadWith = const FileBrowserException(
        'This looks like a binary file.',
        fault: FileBrowserFault.notText,
      );
    await _pumpEditor(tester, browser);

    expect(find.text('This looks like a binary file.'), findsOneWidget);
    expect(find.byType(CodeEditor), findsNothing);
  });

  group('copy content', () {
    testWidgets('copies the whole file as it is on screen', (tester) async {
      final copied = _useFakeClipboard();
      final browser = FakeFileBrowser();
      await _pumpEditor(tester, browser);

      // An edit not saved yet is part of "all of it": this is Select all and
      // Copy in one tap, not a second Download.
      _editor(tester).text = 'first line\nsecond line\nand a third\n';
      await tester.pumpAndSettle();

      await _pick(tester, 'Copy content');

      expect(copied, ['first line\nsecond line\nand a third\n']);
      expect(
        find.descendant(
          of: find.byType(TuiToastCard),
          matching: find.text('Copied notes.txt'),
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
      // Copying is not saving: the host still has what it had.
      expect(
        browser.contents['/home/me/notes.txt'],
        'first line\nsecond line\n',
      );
    });

    testWidgets('one past the clipboard ceiling says so and copies nothing', (
      tester,
    ) async {
      final copied = _useFakeClipboard();
      // 3400 lines of 80 characters: 272 KB, past the 256 KB ceiling and well
      // inside the 1 MiB the editor opens at all.
      final browser = FakeFileBrowser()
        ..contents['/home/me/notes.txt'] =
            '${List.filled(3400, 'x' * 79).join('\n')}\n';
      await _pumpEditor(tester, browser);

      await _pick(tester, 'Copy content');

      expect(copied, isEmpty);
      expect(find.textContaining('too large to copy'), findsOneWidget);
      await tester.pumpAndSettle();
    });

    testWidgets('is offered on a text file, and Copy image is not', (
      tester,
    ) async {
      await _pumpEditor(tester, FakeFileBrowser());
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();

      expect(find.text('Copy content'), findsOneWidget);
      expect(find.text('Copy image'), findsNothing);
    });

    testWidgets('is not offered for a file that would not open', (
      tester,
    ) async {
      final browser = FakeFileBrowser()
        ..failReadWith = const FileBrowserException(
          'This looks like a binary file.',
          fault: FileBrowserFault.notText,
        );
      await _pumpEditor(tester, browser);
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();

      expect(find.text('Copy content'), findsNothing);
      // Download still is: it only ever needed the path.
      expect(find.bySemanticsLabel('Download'), findsOneWidget);
    });
  });

  testWidgets('closes the pane instead of popping when embedded', (
    tester,
  ) async {
    var closed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: FileEditorPage(
          browser: FakeFileBrowser(),
          path: '/home/me/notes.txt',
          onClose: () => closed = true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();

    expect(closed, isTrue);
  });

  testWidgets('still guards unsaved work when embedded', (tester) async {
    var closed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: FileEditorPage(
          browser: FakeFileBrowser(),
          path: '/home/me/notes.txt',
          onClose: () => closed = true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    _editor(tester).text = 'half typed';
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();

    // Closing a pane is as final as leaving a screen: the edits are gone
    // either way, so the question is the same.
    expect(find.text('Discard changes?'), findsOneWidget);
    expect(closed, isFalse);

    await tester.tap(find.bySemanticsLabel('Discard'));
    await tester.pumpAndSettle();
    expect(closed, isTrue);
  });

  group('download', () {
    testWidgets('is on the menu in Rich text and in Source', (tester) async {
      const readme = '/home/me/README.md';
      final browser = FakeFileBrowser()..contents[readme] = '# Title\n';
      await _pumpEditor(tester, browser, path: readme);
      Future<void> expectOnMenu() async {
        await tester.tap(find.byTooltip('More'));
        await tester.pumpAndSettle();
        expect(find.bySemanticsLabel('Download'), findsOneWidget);
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();
      }

      expect(find.byType(MarkdownRichEditor), findsOneWidget);
      await expectOnMenu();
      await tester.tap(find.bySemanticsLabel('source'));
      await tester.pumpAndSettle();
      expect(find.byType(MarkdownRichEditor), findsNothing);
      await expectOnMenu();
    });

    testWidgets('saves the bytes on the host, without asking when clean', (
      tester,
    ) async {
      final picker = useFakePicker();
      // CRLF, which the editor holds as LF: what is saved is the host's.
      final browser = FakeFileBrowser()
        ..contents['/home/me/notes.txt'] = 'one\r\ntwo\r\n';
      await _pumpEditor(tester, browser);

      await _download(tester);
      expect(find.text(_unsavedWarning), findsNothing);
      expect(picker.saved?.name, 'notes.txt');
      expect(picker.saved?.bytes, utf8.encode('one\r\ntwo\r\n'));
      expect(
        find.descendant(
          of: find.byType(TuiToastCard),
          matching: find.text('Saved notes.txt'),
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    });

    testWidgets('with unsaved edits, asks first and saves the host version', (
      tester,
    ) async {
      final picker = useFakePicker();
      await _pumpEditor(tester, FakeFileBrowser());
      _editor(tester).text = 'edited\n';
      await tester.pumpAndSettle();

      await _download(tester);
      expect(find.text(_unsavedWarning), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Cancel'));
      await tester.pumpAndSettle();
      expect(picker.saved, isNull);

      await _download(tester);
      await tester.tap(find.bySemanticsLabel('Download'));
      await tester.pumpAndSettle();
      expect(picker.saved?.bytes, utf8.encode('first line\nsecond line\n'));
      // The edit stays, still unsaved.
      expect(_editor(tester).text, 'edited\n');
      expect(_canSave(tester), isTrue);
    });

    testWidgets('a file opened with sudo the login may not read says so', (
      tester,
    ) async {
      final picker = useFakePicker();
      final browser = SudoFakeFileBrowser()
        ..failReadWith = const FileBrowserException(
          'Could not open: permission denied.',
          fault: FileBrowserFault.permissionDenied,
        )
        ..sudoPassword = null;
      await _pumpEditor(tester, browser);
      await tester.tap(find.text('OPEN WITH SUDO'));
      await tester.pumpAndSettle();

      await _download(tester);
      expect(picker.saved, isNull);
      expect(
        find.descendant(
          of: find.byType(TuiToastCard),
          matching: find.textContaining('a download does not go through sudo'),
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    });
  });

  group('markdown', () {
    const readme = '/home/me/README.md';

    Future<FakeFileBrowser> pumpReadme(
      WidgetTester tester,
      String text, {
      void Function(Uri url)? onOpenWeb,
      FakeFileBrowser? on,
    }) async {
      final browser = (on ?? FakeFileBrowser())..contents[readme] = text;
      await tester.pumpWidget(
        MaterialApp(
          home: FileEditorPage(
            browser: browser,
            path: readme,
            onOpenWeb: onOpenWeb,
          ),
        ),
      );
      await tester.pumpAndSettle();
      return browser;
    }

    // termul's Source / Rich text switch in the file's header.
    Future<void> toggle(WidgetTester tester, String label) async {
      await tester.tap(find.bySemanticsLabel(label));
      await tester.pumpAndSettle();
    }

    /// Text drawn by the Markdown package: a table, a fence, a picture.
    Finder rendered(Finder finder) =>
        find.descendant(of: find.byType(MarkdownBody), matching: finder);

    testWidgets('a code block, a table and a quote draw in termul\'s palette, '
        'not Material\'s greys', (tester) async {
      await pumpReadme(
        tester,
        '```sh\necho hi\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |\n',
      );
      final bodies = tester.widgetList<MarkdownBody>(find.byType(MarkdownBody));
      expect(bodies, isNotEmpty);
      final p = TermulThemeData.of(
        tester.element(find.byType(MarkdownBody).first),
      ).palette;
      final theme = Theme.of(tester.element(find.byType(MarkdownBody).first));
      expect(p.surface, isNot(theme.colorScheme.surfaceContainerHighest));
      for (final body in bodies) {
        final sheet = body.styleSheet!;
        final code = sheet.codeblockDecoration! as BoxDecoration;
        expect(code.color, p.surface);
        expect((code.border! as Border).top.color, p.border);
        expect(sheet.tableBorder!.top.color, p.border);
        expect(sheet.code!.backgroundColor, p.surface);
        expect(sheet.a!.color, p.accent);
        expect(sheet.checkbox!.color, p.accent);
        final quote = sheet.blockquoteDecoration! as BoxDecoration;
        expect((quote.border! as Border).left.color, p.border);
        final rule = sheet.horizontalRuleDecoration! as BoxDecoration;
        expect((rule.border! as Border).top.color, p.border);
      }
    });

    testWidgets('only a Markdown file has rich text, and opens in it', (
      tester,
    ) async {
      await _pumpEditor(tester, FakeFileBrowser());
      expect(find.bySemanticsLabel('rich text'), findsNothing);
      expect(find.bySemanticsLabel('source'), findsNothing);
      expect(find.byType(MarkdownRichEditor), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await pumpReadme(tester, '# Title\n');
      expect(find.byType(MarkdownRichEditor), findsOneWidget);
      // One field over the whole file, as it is written.
      expect(_richFinder, findsOneWidget);
      expect(_rich(tester).text, '# Title\n');
      // On a phone, its own bar over the keyboard, rather than the source's
      // keys.
      expect(find.byType(MarkdownRichBar), findsOneWidget);
      expect(find.byType(EditorKeyBar), findsNothing);

      await toggle(tester, 'source');
      expect(find.byType(MarkdownRichEditor), findsNothing);
      expect(find.byType(EditorKeyBar), findsOneWidget);
    });

    testWidgets('on a desktop the formatting floats over a selection', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        await pumpReadme(tester, 'one two three\n');
        expect(find.byType(MarkdownRichBar), findsNothing);
        expect(find.byType(EditorKeyBar), findsNothing);
        await _richCaret(tester, 4);
        _rich(tester).selection = const TextSelection(
          baseOffset: 4,
          extentOffset: 7,
        );
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        expect(find.byType(MarkdownFloatingBar), findsOneWidget);
        await tester.tap(
          find.descendant(
            of: find.byType(MarkdownFloatingBar),
            matching: find.text('I'),
          ),
        );
        await tester.pump();
        expect(_editor(tester).text, 'one _two_ three\n');
        expect(_canSave(tester), isTrue);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('shows what Source changed, and Source keeps its place', (
      tester,
    ) async {
      await pumpReadme(tester, '# Title\n\nfirst paragraph\n');
      await toggle(tester, 'source');
      final editor = tester.state(find.byType(CodeEditor));
      _editor(tester)
        ..text = '# Edited\n\nsecond paragraph\n'
        ..selection = const CodeLineSelection.collapsed(index: 2, offset: 3);
      await tester.pumpAndSettle();

      await toggle(tester, 'rich text');
      expect(_rich(tester).text, '# Edited\n\nsecond paragraph\n');
      expect(_canSave(tester), isTrue);

      await toggle(tester, 'source');
      expect(_editor(tester).text, '# Edited\n\nsecond paragraph\n');
      expect(_editor(tester).selection.extentIndex, 2);
      expect(_editor(tester).selection.extentOffset, 3);
      // The same editor rather than a new one, so its scroll came back too.
      expect(tester.state(find.byType(CodeEditor)), same(editor));
    });

    testWidgets('a reload comes back to where the rich text was left', (
      tester,
    ) async {
      await pumpReadme(
        tester,
        List.generate(200, (i) => 'Paragraph number $i.').join('\n\n'),
      );
      double at() =>
          tester.widget<EditableText>(_richFinder).scrollController!.offset;
      expect(at(), 0);

      await tester.drag(_richFinder, const Offset(0, -600));
      await tester.pumpAndSettle();
      final left = at();
      expect(left, greaterThan(0));

      await tester.tap(find.byTooltip('Reload from host'));
      await tester.pumpAndSettle();
      expect(at(), left);

      // Source throws the rich text away as surely as a reload does.
      await toggle(tester, 'source');
      await toggle(tester, 'rich text');
      expect(at(), left);
    });

    testWidgets('a link opens with Ctrl and a click or a long press, and a '
        'plain tap only puts the caret there', (tester) async {
      final opened = <Uri>[];
      const text =
          'See [the docs](https://example.com/docs) or [setup](docs/setup.md).\n';
      await pumpReadme(tester, text, onOpenWeb: opened.add);
      // The caret at the end, beside neither link, so both read as their
      // words.
      await _richCaret(tester, text.length - 1);
      await tester.tapAt(_richCharAt(tester, text.indexOf('docs]')));
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      expect(_rich(tester).selection.isCollapsed, isTrue);

      // The caret in it shows its markup, which moves its words.
      final docs = _richCharAt(tester, text.indexOf('docs]'));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.tapAt(docs);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(opened, [Uri.parse('https://example.com/docs')]);

      await tester.longPressAt(_richCharAt(tester, text.indexOf('docs]')));
      await tester.pumpAndSettle();
      expect(opened, hasLength(2));

      await tester.longPressAt(_richCharAt(tester, text.indexOf('tup]')));
      // Not settled, which would wait out the toast.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(opened, hasLength(2));
      expect(
        find.descendant(
          of: find.byType(TuiToastCard),
          matching: find.textContaining('docs/setup.md'),
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
      expect(_editor(tester).text, text);
    });

    group('rich text', () {
      const doc =
          '# Title\n'
          '\n'
          'first paragraph\n'
          '\n'
          '* item one\n'
          '* item two\n'
          '- [ ] a task\n'
          '\n'
          '| t |\n'
          '|---|\n'
          '| x |\n';

      Future<void> save(WidgetTester tester) async {
        await tester.tap(find.byTooltip('Save to host'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
      }

      /// The lines of [after] that are not [before]'s.
      List<String> changed(String before, String after) {
        final a = before.split('\n');
        final b = after.split('\n');
        return [
          for (var i = 0; i < b.length; i++)
            if (i >= a.length || a[i] != b[i]) b[i],
        ];
      }

      testWidgets('opened and saved untouched, the file is as it was', (
        tester,
      ) async {
        final browser = await pumpReadme(tester, doc);
        await _richCaret(tester, 3);
        for (final key in [
          LogicalKeyboardKey.arrowDown,
          LogicalKeyboardKey.arrowDown,
          LogicalKeyboardKey.arrowRight,
          LogicalKeyboardKey.arrowDown,
          LogicalKeyboardKey.arrowDown,
        ]) {
          await tester.sendKeyEvent(key);
        }
        await tester.pumpAndSettle();
        expect(_canSave(tester), isFalse);
        expect(_editor(tester).text, doc);
        expect(browser.contents[readme], doc);
      });

      testWidgets('typing in a paragraph saves that line and nothing else', (
        tester,
      ) async {
        final browser = await pumpReadme(tester, doc);
        await _richType(tester, ' new', at: doc.indexOf('first') + 5);
        expect(_canSave(tester), isTrue);
        expect(find.text('Unsaved changes'), findsOneWidget);
        await save(tester);
        final saved = browser.contents[readme]!;
        expect(
          saved,
          doc.replaceFirst('first paragraph', 'first new paragraph'),
        );
        expect(changed(doc, saved), ['first new paragraph']);
      });

      testWidgets('a heading and a list item keep their markers', (
        tester,
      ) async {
        final browser = await pumpReadme(tester, doc);
        await _richType(tester, '!', at: doc.indexOf('Title') + 5);
        await _richType(tester, ' more', at: doc.indexOf('item two') + 9);
        await save(tester);
        final saved = browser.contents[readme]!;
        expect(changed(doc, saved), ['# Title!', '* item two more']);
      });

      testWidgets('a task box ticks with a tap and saves one character', (
        tester,
      ) async {
        final browser = await pumpReadme(tester, doc);
        await tester.tap(find.byType(TuiCheckbox));
        await tester.pumpAndSettle();
        expect(_canSave(tester), isTrue);
        await save(tester);
        final saved = browser.contents[readme]!;
        expect(saved, doc.replaceFirst('- [ ] a task', '- [x] a task'));
        expect(changed(doc, saved), ['- [x] a task']);
      });

      testWidgets('a table draws rendered, opens as its source with the caret '
          'in it, and is edited in place', (tester) async {
        final browser = await pumpReadme(tester, doc);
        expect(find.byType(Table), findsOneWidget);
        await _richCaret(tester, doc.indexOf('| x |') + 3);
        expect(find.byType(Table), findsNothing);
        await _richType(tester, 'y');
        await save(tester);
        expect(changed(doc, browser.contents[readme]!), ['| xy |']);
      });

      testWidgets('bold, italic and code from the bar go round a selection '
          'and come off again', (tester) async {
        final browser = await pumpReadme(tester, 'first paragraph\n');
        Future<void> mark(String label) async {
          final c = _rich(tester);
          final at = c.text.indexOf('first');
          await _richCaret(tester, at);
          c.selection = TextSelection(baseOffset: at, extentOffset: at + 5);
          await tester.pump();
          await tester.tap(
            find.descendant(
              of: find.byType(MarkdownRichBar),
              matching: find.text(label),
            ),
          );
          await tester.pumpAndSettle();
        }

        await mark('B');
        expect(_editor(tester).text, '**first** paragraph\n');
        await mark('B');
        expect(_editor(tester).text, 'first paragraph\n');
        await mark('I');
        expect(_editor(tester).text, '_first_ paragraph\n');
        await mark('I');
        await mark('</>');
        expect(_editor(tester).text, '`first` paragraph\n');
        await save(tester);
        expect(browser.contents[readme], '`first` paragraph\n');
      });

      testWidgets('H1, H2 and quote from the bar change the line\'s prefix '
          'alone', (tester) async {
        await pumpReadme(tester, 'Title\n\nbody\n');
        Future<void> press(String label) async {
          await tester.tap(
            find.descendant(
              of: find.byType(MarkdownRichBar),
              matching: find.text(label),
            ),
          );
          await tester.pumpAndSettle();
        }

        await _richCaret(tester, 2);
        await press('H2');
        expect(_editor(tester).text, '## Title\n\nbody\n');
        await press('H1');
        expect(_editor(tester).text, '# Title\n\nbody\n');
        await press('H1');
        expect(_editor(tester).text, 'Title\n\nbody\n');
        await _richCaret(tester, 9);
        await press('❝');
        expect(_editor(tester).text, 'Title\n\n> body\n');
      });

      testWidgets('LINK links the selection, and an empty address takes it '
          'off', (tester) async {
        await pumpReadme(tester, 'first paragraph\n');
        Future<void> link(String address, TextSelection selection) async {
          await _richCaret(tester, 0);
          _rich(tester).selection = selection;
          await tester.pump();
          await tester.tap(find.text('LINK'));
          await tester.pumpAndSettle();
          await tester.enterText(
            find.descendant(
              of: find.byType(TuiDialog),
              matching: find.byType(TextField),
            ),
            address,
          );
          await tester.tap(find.bySemanticsLabel('Apply'));
          await tester.pumpAndSettle();
        }

        await link(
          'https://example.com',
          const TextSelection(baseOffset: 0, extentOffset: 5),
        );
        expect(
          _editor(tester).text,
          '[first](https://example.com) paragraph\n',
        );
        await link('', const TextSelection.collapsed(offset: 3));
        expect(_editor(tester).text, 'first paragraph\n');
      });

      testWidgets('Enter goes on with a list, and Backspace at an item takes '
          'its marker', (tester) async {
        await pumpReadme(tester, 'one\n\n- item\n');
        await _richType(tester, '\n', at: 11);
        expect(_editor(tester).text, 'one\n\n- item\n- \n');
        await _richType(tester, 'next');
        expect(_editor(tester).text, 'one\n\n- item\n- next\n');
        await _richCaret(tester, 14);
        tester.testTextInput.updateEditingValue(
          TextEditingValue(
            text: 'one\n\n- item\n-next\n',
            selection: const TextSelection.collapsed(offset: 13),
          ),
        );
        await tester.pump();
        expect(_editor(tester).text, 'one\n\n- item\nnext\n');
        // Enter in a paragraph is a line break, as typed.
        await _richType(tester, '\n', at: 2);
        expect(_editor(tester).text, 'on\ne\n\n- item\nnext\n');
      });

      testWidgets('undo and redo take back typing, from the keys and the bar', (
        tester,
      ) async {
        await pumpReadme(tester, 'first paragraph\n\nsecond\n');
        await _richType(tester, ' a', at: 5);
        await _richType(tester, 'b');
        expect(_editor(tester).text, 'first ab paragraph\n\nsecond\n');

        // One run of typing is one step.
        const command = LogicalKeyboardKey.controlLeft;
        await tester.sendKeyDownEvent(command);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
        await tester.sendKeyUpEvent(command);
        await tester.pumpAndSettle();
        expect(_editor(tester).text, 'first paragraph\n\nsecond\n');
        expect(_rich(tester).text, 'first paragraph\n\nsecond\n');
        expect(_canSave(tester), isFalse);

        await tester.sendKeyDownEvent(command);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyY);
        await tester.sendKeyUpEvent(command);
        await tester.pumpAndSettle();
        expect(_editor(tester).text, 'first ab paragraph\n\nsecond\n');
        await tester.tap(find.byTooltip('Undo'));
        await tester.pumpAndSettle();
        expect(_rich(tester).text, 'first paragraph\n\nsecond\n');
        await tester.tap(find.byTooltip('Redo'));
        await tester.pumpAndSettle();
        expect(_rich(tester).text, 'first ab paragraph\n\nsecond\n');
      });

      testWidgets('text an input method is still composing is underlined', (
        tester,
      ) async {
        await pumpReadme(tester, '**bold**\n');
        await _richCaret(tester, 8);
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '**bold**かな\n',
            selection: TextSelection.collapsed(offset: 10),
            composing: TextRange(start: 8, end: 10),
          ),
        );
        await tester.pump();
        final span = _rich(tester).buildTextSpan(
          context: tester.element(_richFinder),
          withComposing: true,
        );
        final underlined = <String>[];
        span.visitChildren((s) {
          if (s is TextSpan &&
              s.style?.decoration == TextDecoration.underline) {
            underlined.add(s.text!);
          }
          return true;
        });
        expect(underlined.join(), 'かな');
        expect(_editor(tester).text, '**bold**かな\n');
      });
    });

    testWidgets('renders a table, code, tasks, and a picture that is not '
        'there as its alt text', (tester) async {
      terminalSettings.value = terminalStyleOf('JetBrains Mono', 13);
      addTearDown(() => terminalSettings.value = TerminalSettings.defaultStyle);
      await pumpReadme(tester, '''
| Name | Value |
|------|-------|
| a    | 1     |

```sh
echo hello
```

- [x] done
- [ ] todo

![the logo](img/logo.png)
''');

      bool sideways(Widget widget) =>
          widget is SingleChildScrollView &&
          widget.scrollDirection == Axis.horizontal;
      expect(
        find.ancestor(
          of: find.byType(Table),
          matching: find.byWidgetPredicate(sideways),
        ),
        findsOneWidget,
      );
      final code = find.text('echo hello');
      expect(
        find.ancestor(of: code, matching: find.byWidgetPredicate(sideways)),
        findsOneWidget,
      );
      expect(
        tester.widget<Text>(code).textSpan!.style!.fontFamily,
        'JetBrains Mono',
      );
      final boxes = tester.widgetList<TuiCheckbox>(find.byType(TuiCheckbox));
      expect(boxes.map((b) => b.value), [true, false]);
      // Nothing on the host by that name, so the alt text stands in for it.
      expect(rendered(find.textContaining('the logo')), findsOneWidget);
      expect(find.byType(Image), findsNothing);
    });

    testWidgets('a picture beside the document is fetched and drawn', (
      tester,
    ) async {
      final browser = FakeFileBrowser()..binary['/home/me/img/logo.png'] = _png;
      await pumpReadme(tester, '![the logo](img/logo.png)\n', on: browser);
      await _settleImages(tester);

      expect(find.byType(Image), findsOneWidget);
      expect(browser.downloads.single.from, '/home/me/img/logo.png');
      // The picture itself, not the words that stand in for one.
      expect(rendered(find.textContaining('the logo')), findsNothing);
    });

    testWidgets('a web picture is never fetched, and one that will not open '
        'says why', (tester) async {
      final browser = await pumpReadme(tester, '''
![a badge](https://img.shields.io/badge.png)

![a drawing](drawing.svg)

![gone](img/gone.png)
''');
      await tester.pumpAndSettle();

      // Only the host path was asked for: nothing told the web anything.
      expect(browser.downloads.single.from, '/home/me/img/gone.png');
      expect(find.byType(Image), findsNothing);
      expect(rendered(find.textContaining('a badge')), findsOneWidget);
      expect(
        rendered(
          find.textContaining('a drawing — not a picture this app can draw'),
        ),
        findsOneWidget,
      );
      expect(
        rendered(find.textContaining('gone — Could not open')),
        findsOneWidget,
      );
    });

    testWidgets('a path is read as a shell would read it', (tester) async {
      final browser = await pumpReadme(tester, '''
![a](~/pics/a.png)

![b](../shared/b.png)

![c](/etc/logo.png)

![d](img/d%20one.png)
''');
      await tester.pumpAndSettle();

      expect(
        browser.downloads.map((download) => download.from),
        unorderedEquals([
          // `~` is the login home, as it is everywhere else in the app.
          '/home/me/pics/a.png',
          // Relative to the document, `..` walked.
          '/home/shared/b.png',
          '/etc/logo.png',
          // A space is a space by the time it reaches the host.
          '/home/me/img/d one.png',
        ]),
      );
    });

    testWidgets('a picture past the cap, and a document past its budget, are '
        'not brought down', (tester) async {
      final browser = FakeFileBrowser();
      for (final name in ['one', 'two', 'three', 'four', 'five']) {
        browser
          ..binary['/home/me/$name.png'] = _png
          ..statedSize['/home/me/$name.png'] = 15 * 1024 * 1024;
      }
      browser
        ..binary['/home/me/huge.png'] = _png
        ..statedSize['/home/me/huge.png'] = 21 * 1024 * 1024;
      await pumpReadme(tester, '''
![huge](huge.png)

![one](one.png)

![two](two.png)

![three](three.png)

![four](four.png)

![five](five.png)
''', on: browser);
      await _settleImages(tester, wanted: 4);
      await tester.pumpAndSettle();

      expect(
        rendered(
          find.textContaining('huge — 21.0 MB is too large to show here'),
        ),
        findsOneWidget,
      );
      // Four at 15 MB fit the 64 MB the document gets; the fifth does not.
      expect(find.byType(Image), findsNWidgets(4));
      expect(
        rendered(
          find.textContaining('five — the preview has already fetched 64.0 MB'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('the copies it brought down go when the tab closes', (
      tester,
    ) async {
      final browser = FakeFileBrowser()..binary['/home/me/img/logo.png'] = _png;
      await pumpReadme(tester, '![the logo](img/logo.png)\n', on: browser);
      await _settleImages(tester);
      final copy = File(browser.downloads.single.to);
      expect(copy.existsSync(), isTrue);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();

      expect(copy.existsSync(), isFalse);
      expect(copy.parent.existsSync(), isFalse);
    });

    testWidgets(
      'draws a mermaid block as a diagram, and leaves other code be',
      (tester) async {
        WebViewPlatform.instance = FakeWebViewPlatform();
        await pumpReadme(tester, '''
```mermaid
flowchart LR
  A --> B
```

```sh
echo hello
```

Run `make` first.
''');

        expect(
          tester.widget<MermaidBlock>(find.byType(MermaidBlock)).source,
          'flowchart LR\n  A --> B\n',
        );
        expect(rendered(find.textContaining('A --> B')), findsNothing);
        expect(find.text('echo hello'), findsOneWidget);

        await toggle(tester, 'source');
        expect(find.byType(MermaidBlock), findsNothing);
        expect(_editor(tester).text, contains('```mermaid\nflowchart LR\n'));
      },
    );

    testWidgets('every code block gets a copy button; inline code and a '
        'mermaid diagram do not', (tester) async {
      WebViewPlatform.instance = FakeWebViewPlatform();
      await pumpReadme(tester, '''
```sh
echo hello
```

```
no language here
```

```mermaid
flowchart LR
  A --> B
```

Run `make` first.
''');

      // The two fences, and neither the diagram nor `make`.
      expect(find.byTooltip('Copy code'), findsNWidgets(2));
      expect(find.byType(MermaidCanvas), findsOneWidget);
      expect(find.byType(MermaidView), findsNothing);
    });

    testWidgets('the copy button copies the block, fences and all left out', (
      tester,
    ) async {
      final copied = _useFakeClipboard();
      await pumpReadme(tester, '''
Before it.

```dart
void main() {
  print('hi');
}
```

After it.
''');

      await tester.tap(find.byTooltip('Copy code'));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));

      // No fences, no language tag, and no trailing line break: what is
      // pasted is the code and nothing else.
      expect(copied, ["void main() {\n  print('hi');\n}"]);
      expect(
        find.descendant(
          of: find.byType(TuiToastCard),
          matching: find.text('Copied code block'),
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    });

    testWidgets('Find from Rich text finds in Source', (tester) async {
      await pumpReadme(tester, '# Title\n');

      await tester.tap(find.byTooltip('Find'));
      await tester.pumpAndSettle();
      expect(find.byType(MarkdownRichEditor), findsNothing);
      expect(find.widgetWithText(TextField, 'Find'), findsOneWidget);
    });

    testWidgets('a file past Rich text\'s limit opens in Source and says why', (
      tester,
    ) async {
      final big = 'word ' * (MarkdownRichEditor.limit ~/ 5 + 1);
      await tester.pumpWidget(
        MaterialApp(
          home: FileEditorPage(
            browser: FakeFileBrowser()..contents[readme] = big,
            path: readme,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(MarkdownRichEditor), findsNothing);
      expect(find.byType(CodeEditor), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(TuiToastCard),
          matching: find.textContaining('Too large for Rich text'),
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
      // Asked for again, it stays in Source.
      await toggle(tester, 'rich text');
      expect(find.byType(MarkdownRichEditor), findsNothing);
      await tester.pumpAndSettle();
    });
  });

  group('image', () {
    final png = _png;
    const shot = '/home/me/shot.png';

    /// Pumps the tab and waits out the copy and its decode, which are real
    /// file work rather than anything on the test's fake clock.
    Future<void> pumpImage(
      WidgetTester tester,
      FakeFileBrowser browser, {
      String path = shot,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: FileEditorPage(browser: browser, path: path),
        ),
      );
      for (
        var i = 0;
        i < 100 && find.byType(TuiSpinner).evaluate().isNotEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
    }

    testWidgets('an image opens in the viewer rather than the editor', (
      tester,
    ) async {
      final browser = FakeFileBrowser()..binary[shot] = png;
      await pumpImage(tester, browser);

      expect(find.byType(InteractiveViewer), findsOneWidget);
      expect(find.byType(Image), findsOneWidget);
      // Nothing that only means anything for text.
      expect(find.byType(CodeEditor), findsNothing);
      expect(find.byType(EditorKeyBar), findsNothing);
      expect(
        find.widgetWithIcon(IconButton, Icons.save_outlined),
        findsNothing,
      );
      expect(find.byTooltip('Find'), findsNothing);
      expect(find.bySemanticsLabel('preview'), findsNothing);
      // What it is and how big, out of the way in the title.
      expect(find.text('shot.png'), findsOneWidget);
      expect(find.text('1 × 1 · ${png.length} B'), findsOneWidget);
    });

    testWidgets('a text file still opens the editor', (tester) async {
      await _pumpEditor(tester, FakeFileBrowser());

      expect(find.byType(CodeEditor), findsOneWidget);
      expect(find.byType(InteractiveViewer), findsNothing);
    });

    testWidgets('one past the cap says so instead of opening it', (
      tester,
    ) async {
      final browser = FakeFileBrowser()
        ..binary[shot] = png
        ..statedSize[shot] = 21 * 1024 * 1024;
      await pumpImage(tester, browser);

      expect(find.textContaining('too large to show here'), findsOneWidget);
      expect(find.byType(Image), findsNothing);
      // Download is still the way to get at it.
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Download'), findsOneWidget);
      // Nothing was decoded, so there is nothing to put on the clipboard.
      expect(find.text('Copy image'), findsNothing);
    });

    testWidgets('Copy image hands Android the copy it drew', (tester) async {
      final picker = useFakePicker();
      final browser = FakeFileBrowser()..binary[shot] = png;
      await pumpImage(tester, browser);

      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      // Nothing here is text, so there is no content to copy.
      expect(find.text('Copy content'), findsNothing);
      await tester.tap(find.text('Copy image'));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));

      // The picture the viewer is showing, not a second trip to the host.
      expect(picker.copiedImage?.path, browser.downloads.single.to);
      expect(picker.copiedImage?.name, 'shot.png');
      expect(browser.downloads, hasLength(1));
      expect(
        find.descendant(
          of: find.byType(TuiToastCard),
          matching: find.text('Copied shot.png'),
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    });

    testWidgets('one that will not decode says so, and still downloads', (
      tester,
    ) async {
      final picker = useFakePicker();
      final browser = FakeFileBrowser()
        ..binary[shot] = utf8.encode('not really a png');
      await pumpImage(tester, browser);

      expect(
        find.textContaining('not an image this app can open'),
        findsOneWidget,
      );
      expect(find.byType(InteractiveViewer), findsNothing);

      await _download(tester);
      expect(picker.saved?.name, 'shot.png');
      expect(picker.saved?.bytes, utf8.encode('not really a png'));
      await tester.pumpAndSettle();
    });

    testWidgets('the copy it brought down goes when the tab closes', (
      tester,
    ) async {
      final browser = FakeFileBrowser()..binary[shot] = png;
      await pumpImage(tester, browser);
      final copy = File(browser.downloads.single.to);
      expect(copy.existsSync(), isTrue);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();

      expect(copy.existsSync(), isFalse);
      expect(copy.parent.existsSync(), isFalse);
    });
  });

  group('a picture opened large', () {
    /// 68 bytes of PNG that say they are 30000 × 30000: decoded, 3.6 GB.
    final huge = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAdTAAAHUwCAYAAABmJ/i6AAAAC0lEQVR4nGNgQAUAABAA'
      'ATm9j2UAAAAASUVORK5CYII=',
    );

    /// One pixel.
    final pixel = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA'
      '60e6kgAAAABJRU5ErkJggg==',
    );

    Future<void> open(WidgetTester tester, Uint8List bytes) async {
      await tester.pumpWidget(
        MaterialApp(home: PictureView(image: MemoryImage(bytes))),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump();
    }

    test('its size is read from its header, not by decoding it', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      expect(await pictureSize(MemoryImage(huge)), const Size(30000, 30000));
    });

    testWidgets('one claiming more pixels than may be drawn is refused, never '
        'decoded', (tester) async {
      await open(tester, huge);
      expect(find.textContaining('too large to show'), findsOneWidget);
      expect(find.textContaining('30000 × 30000'), findsOneWidget);
      expect(find.byType(Image), findsNothing);
    });

    testWidgets('one that may be drawn is decoded no larger than twice the '
        'screen', (tester) async {
      await open(tester, pixel);
      final image = tester.widget<Image>(find.byType(Image)).image;
      expect(image, isA<ResizeImage>());
      final view = tester.view;
      final most = (view.physicalSize.longestSide * 2).ceil();
      expect((image as ResizeImage).width, most);
      expect(image.height, most);
      expect(image.allowUpscaling, isFalse);
    });
  });

  group('the command key', () {
    // ⌘ on a Mac and an iPad, Ctrl everywhere else.
    bool apple() =>
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.iOS;
    LogicalKeyboardKey command() =>
        apple() ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;
    LogicalKeyboardKey other() =>
        apple() ? LogicalKeyboardKey.controlLeft : LogicalKeyboardKey.metaLeft;
    final every = TargetPlatformVariant.all();

    /// Every key that reaches past the page, which wraps the page here as a
    /// terminal's tab strip would sit round it.
    late List<LogicalKeyboardKey> behind;

    Future<_CountingBrowser> pump(
      WidgetTester tester, {
      String path = '/home/me/notes.txt',
      String? text,
    }) async {
      behind = [];
      final browser = _CountingBrowser();
      if (text != null) browser.contents[path] = text;
      await tester.pumpWidget(
        MaterialApp(
          home: Focus(
            onKeyEvent: (_, event) {
              if (event is KeyDownEvent) behind.add(event.logicalKey);
              return KeyEventResult.ignored;
            },
            child: FileEditorPage(browser: browser, path: path),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return browser;
    }

    /// The text behind the preview, which finders skip by default.
    CodeLineEditingController hidden(WidgetTester tester) => tester
        .widget<CodeEditor>(find.byType(CodeEditor, skipOffstage: false))
        .controller!;

    /// Whether the save's own toast came up for the last [chord].
    var toasted = false;

    Future<void> chord(
      WidgetTester tester,
      LogicalKeyboardKey key,
      LogicalKeyboardKey holding,
    ) async {
      await tester.sendKeyDownEvent(holding);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(holding);
      // The toast comes in on the frame after; then its countdown runs out.
      await tester.pump();
      await tester.pump();
      toasted = find.textContaining('Saved ').evaluate().isNotEmpty;
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
    }

    Future<void> focusText(WidgetTester tester) async {
      await tester.tap(find.byType(CodeEditor));
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('⌘S or Ctrl+S saves from the text, types no s and reaches '
        'nothing behind, and the other key does not', (tester) async {
      final browser = await pump(tester);
      await focusText(tester);
      _editor(tester).text = 'edited\n';
      await tester.pumpAndSettle();

      await chord(tester, LogicalKeyboardKey.keyS, other());
      expect(browser.writes, 0);
      expect(_canSave(tester), isTrue);
      // Ctrl on a Mac is not the page's key, so it goes on as any other key
      // would; Super elsewhere types nothing, so the page keeps it.
      expect(behind.contains(LogicalKeyboardKey.keyS), apple());
      expect(_editor(tester).text, 'edited\n');
      behind.clear();

      await chord(tester, LogicalKeyboardKey.keyS, command());
      expect(browser.writes, 1);
      expect(browser.contents['/home/me/notes.txt'], 'edited\n');
      expect(_editor(tester).text, 'edited\n');
      expect(_canSave(tester), isFalse);
      expect(toasted, isTrue);
      expect(behind, isNot(contains(LogicalKeyboardKey.keyS)));
    }, variant: every);

    testWidgets('with nothing to save it writes nothing, and still takes the '
        'key', (tester) async {
      final browser = await pump(tester);
      await focusText(tester);

      await chord(tester, LogicalKeyboardKey.keyS, command());
      expect(browser.writes, 0);
      expect(toasted, isFalse);
      expect(_editor(tester).text, 'first line\nsecond line\n');
      expect(behind, isNot(contains(LogicalKeyboardKey.keyS)));
    }, variant: every);

    testWidgets('saves with the find bar open and its field focused, typing '
        'no s there', (tester) async {
      final browser = await pump(tester);
      _editor(tester).text = 'edited\n';
      await tester.tap(find.byTooltip('Find'));
      await tester.pumpAndSettle();
      final field = find.widgetWithText(TextField, 'Find');
      await tester.tap(field);
      await tester.pump(const Duration(seconds: 1));
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<TextField>(),
        isNotNull,
      );

      await chord(tester, LogicalKeyboardKey.keyS, command());
      expect(browser.writes, 1);
      expect(browser.contents['/home/me/notes.txt'], 'edited\n');
      expect(tester.widget<TextField>(field).controller?.text ?? '', isEmpty);
      expect(behind, isNot(contains(LogicalKeyboardKey.keyS)));
    }, variant: every);

    testWidgets('saves with a toolbar button focused', (tester) async {
      final browser = await pump(tester);
      _editor(tester).text = 'edited\n';
      await tester.pumpAndSettle();
      Focus.of(tester.element(find.byIcon(Icons.refresh))).requestFocus();
      await tester.pump();

      await chord(tester, LogicalKeyboardKey.keyS, command());
      expect(browser.writes, 1);
      expect(behind, isNot(contains(LogicalKeyboardKey.keyS)));
    }, variant: every);

    testWidgets('saves with Markdown in Rich text, opened in it and '
        'switched to it', (tester) async {
      const readme = '/home/me/README.md';
      final browser = await pump(tester, path: readme, text: '# Title\n');
      expect(find.byType(MarkdownRichEditor), findsOneWidget);
      // Opened in Rich text with nothing tapped, the page holds the keys.
      hidden(tester).text = '# Edited\n';
      await tester.pumpAndSettle();
      await chord(tester, LogicalKeyboardKey.keyS, command());
      expect(browser.writes, 1);
      expect(browser.contents[readme], '# Edited\n');

      await tester.tap(find.bySemanticsLabel('source'));
      await tester.pumpAndSettle();
      _editor(tester).text = '# Again\n';
      await tester.tap(find.bySemanticsLabel('rich text'));
      await tester.pumpAndSettle();
      await chord(tester, LogicalKeyboardKey.keyS, command());
      expect(browser.writes, 2);
      expect(browser.contents[readme], '# Again\n');
      expect(behind, isNot(contains(LogicalKeyboardKey.keyS)));
    }, variant: every);

    // re_editor binds these itself on a desktop; on a phone and an iPad the
    // page does, and an iPad's are ⌘.
    testWidgets('select all, cut, paste, undo and redo go by the command key', (
      tester,
    ) async {
      _useFakeClipboard();
      await pump(tester);
      await focusText(tester);
      final editor = _editor(tester);

      await chord(tester, LogicalKeyboardKey.keyA, other());
      expect(editor.selectedText, isEmpty);
      await chord(tester, LogicalKeyboardKey.keyA, command());
      expect(editor.selectedText, 'first line\nsecond line\n');

      editor.selection = const CodeLineSelection(
        baseIndex: 0,
        baseOffset: 0,
        extentIndex: 0,
        extentOffset: 5,
      );
      await chord(tester, LogicalKeyboardKey.keyX, command());
      expect(editor.text, ' line\nsecond line\n');
      await chord(tester, LogicalKeyboardKey.keyZ, command());
      expect(editor.text, 'first line\nsecond line\n');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await chord(tester, LogicalKeyboardKey.keyZ, command());
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(editor.text, ' line\nsecond line\n');
    }, variant: every);
  });
}

/// A browser that counts what was written to it.
class _CountingBrowser extends FakeFileBrowser {
  int writes = 0;

  @override
  Future<FileStamp> writeText(
    String path,
    String content, {
    FileStamp? expected,
  }) {
    writes++;
    return super.writeText(path, content, expected: expected);
  }
}
