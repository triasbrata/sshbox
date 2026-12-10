import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:re_editor/re_editor.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/draft_store.dart';
import '../files/file_browser.dart';
import '../files/transfers.dart';
import 'code_languages.dart';
import 'editor_wrap.dart';
import 'file_download.dart';
import 'key_bar.dart';
import 'mermaid_view.dart';
import 'save_chord.dart';
import 'markdown_rich_editor.dart';
import 'settings_page.dart' show terminalSettings;
import '../windows/windows.dart' show WindowKey;
import 'terminal_page.dart' show openUrl;
import 'toast.dart';
import 'tui.dart';
import 'text_size.dart';
import '../telemetry/app_log.dart';

/// One remote file in a tab: an image in a viewer, anything else in the
/// editor.
///
/// The choice is made by name alone, so it costs no round trip and survives an
/// app restart for free — the open tabs are saved as paths, and a path that
/// named an image still names one when it comes back.
class FileEditorPage extends StatelessWidget {
  const FileEditorPage({
    super.key,
    required this.browser,
    required this.path,
    this.onClose,
    this.draftKey,
    this.line,
    this.onOpenWeb,
    this.onOpenHtml,
    this.host,
  });

  final FileBrowser browser;
  final String path;
  final String? host;
  final void Function(Uri url)? onOpenWeb;

  /// Shows an HTML file in a web tab; null where there are none.
  final void Function(String path)? onOpenHtml;
  final VoidCallback? onClose;
  final String? draftKey;
  final int? line;

  @override
  Widget build(BuildContext context) => isImageFile(path)
      ? _ImageFileTab(
          browser: browser,
          path: path,
          host: host,
          onClose: onClose,
        )
      : _TextFileTab(
          browser: browser,
          path: path,
          host: host,
          onClose: onClose,
          draftKey: draftKey,
          line: line,
          onOpenWeb: onOpenWeb,
          onOpenHtml: onOpenHtml,
        );
}

/// The images Flutter decodes on its own.
///
/// Deliberately not the files drawer's image icon list, which also marks svg
/// and ico: dart:ui draws neither without a package, and heic and tiff go the
/// same way. Those stay editor files and say "This looks like a binary file",
/// which already offers Download — better than a viewer that can only fail.
final _imageNames = RegExp(
  r'\.(png|jpe?g|gif|webp|bmp|wbmp)$',
  caseSensitive: false,
);

bool isImageFile(String path) => _imageNames.hasMatch(path);

final _htmlNames = RegExp(r'\.html?$', caseSensitive: false);

bool isHtmlFile(String path) => _htmlNames.hasMatch(path);

/// The most of any one picture the app will bring down and decode, whether it
/// is a tab of its own or one image in a Markdown preview.
///
/// ponytail: 20 MB. Every screenshot and camera photo is a small fraction of
/// that, and the file is only half the cost — to draw it, Flutter decodes it
/// to width × height × 4 bytes of pixels, which no cap on the file can bound
/// tightly. Raise it when somebody has a real image bigger than this.
const _imageLimit = 20 * 1024 * 1024;

/// ponytail: 256 KB. The clipboard crosses to Android over the same ~1 MB
/// Binder transaction as everything else, as UTF-16, so the whole of a 1 MiB
/// file — the most the editor opens at all — would not fit. Raise it if
/// pasting a bigger file ever matters; a native clip beyond that would have
/// to go by file, as Copy image does.
const copyLimit = 256 * 1024;

/// What Copy content says instead of copying. One sentence for the file tab
/// and the tree alike, so the ceiling and the wording cannot drift apart.
String tooLargeToCopy(String name) =>
    '$name is too large to copy: the clipboard takes '
    '${formatBytes(copyLimit)} at most. Download it instead.';

/// Puts something on the clipboard and says so, or says why not. The file
/// tab's Copy entries and the tree's all end here, so they all say the same
/// thing.
Future<void> copyAndSay(
  BuildContext context,
  String name,
  Future<void> Function() copy,
) async {
  try {
    await copy();
    if (context.mounted) {
      showToast(context, 'Copied $name', type: TuiToastType.success);
    }
  } on PlatformException catch (error) {
    if (context.mounted) {
      showToast(
        context,
        'Could not copy $name: ${error.message ?? error.code}',
        type: TuiToastType.error,
      );
    }
  }
}

/// Opens one remote file for reading and, if you want, changing.
///
/// Pops `true` when something was actually saved, so the listing behind it
/// knows to reload the size and timestamp it is showing.
class _TextFileTab extends StatefulWidget {
  const _TextFileTab({
    required this.browser,
    required this.path,
    this.onClose,
    this.draftKey,
    this.line,
    this.onOpenWeb,
    this.onOpenHtml,
    this.host,
  });

  final FileBrowser browser;
  final String path;

  /// The host the file is on, as its tab names it, for the Transfers tab to
  /// say where a download came from.
  final String? host;

  /// See [FileEditorPage.onOpenHtml].
  final void Function(String path)? onOpenHtml;

  /// Opens a web link from the Markdown preview in a tab beside the shell,
  /// as a link in the terminal opens. Null sends it to the phone's browser.
  final void Function(Uri url)? onOpenWeb;

  /// Dismisses the editor when it is a pane rather than a screen.
  ///
  /// Null on a phone, where leaving means popping this route. Set on a tablet,
  /// where the editor sits beside the terminal and closing it just gives the
  /// terminal the width back.
  final VoidCallback? onClose;

  /// Names this file across app restarts, so an unsaved edit can be kept on
  /// the phone and offered back after Android kills the app in the background.
  /// Null keeps no draft.
  final String? draftKey;

  /// 1-based line to put the cursor on once the file is in, as a search
  /// result names it. A new value moves it there again.
  final int? line;

  @override
  State<_TextFileTab> createState() => _TextFileTabState();
}

enum _Conflict { overwrite, reload }

/// ponytail: prefs rewrite their whole store on every write, so drafts of big
/// files are skipped. Move drafts to files if losing those starts to matter.
const _draftLimit = 256 * 1024;

/// The text size a file tab reads at, which a diff tab reads at too: a size
/// picked in either is the size in both.
const editorFontSizeKey = 'editor.fontSize';
const _prefsWordWrap = 'editor.wordWrap';

class _TextFileTabState extends State<_TextFileTab> {
  final _controller = CodeLineEditingController();

  /// One for a dark page and one for a light, each made once: re_editor
  /// colours the whole file again whenever it is handed a different theme.
  late final _codeThemes = {
    for (final brightness in Brightness.values)
      brightness: codeThemeFor(widget.path, brightness),
  };

  late final _toolbar = MobileSelectionToolbarController(
    builder: _selectionMenu,
  );

  late final _find = CodeFindController(_controller);

  /// The text's own focus, so hardware keys are only taken while the text
  /// has it, and never from the find row's fields inside the editor.
  final _editorFocus = FocusNode(debugLabel: 'file editor text');

  /// What a hardware keyboard does in the text.
  ///
  /// re_editor binds all of this itself on a desktop, but on Android and iOS
  /// only Backspace and Enter. Everything else fell through to Flutter's own
  /// shortcuts, where an arrow means "move focus": the caret left the editor
  /// instead of moving.
  late final Map<ShortcutActivator, VoidCallback> _hardwareKeys = {
    for (final (key, direction) in const [
      (LogicalKeyboardKey.arrowLeft, AxisDirection.left),
      (LogicalKeyboardKey.arrowRight, AxisDirection.right),
      (LogicalKeyboardKey.arrowUp, AxisDirection.up),
      (LogicalKeyboardKey.arrowDown, AxisDirection.down),
    ]) ...{
      SingleActivator(key): () => _controller.moveCursor(direction),
      SingleActivator(key, shift: true): () =>
          _controller.extendSelection(direction),
    },
    const SingleActivator(LogicalKeyboardKey.arrowLeft, control: true):
        _controller.moveCursorToWordBoundaryBackward,
    const SingleActivator(LogicalKeyboardKey.arrowRight, control: true):
        _controller.moveCursorToWordBoundaryForward,
    const SingleActivator(
      LogicalKeyboardKey.arrowLeft,
      control: true,
      shift: true,
    ): _controller.extendSelectionToWordBoundaryBackward,
    const SingleActivator(
      LogicalKeyboardKey.arrowRight,
      control: true,
      shift: true,
    ): _controller.extendSelectionToWordBoundaryForward,
    const SingleActivator(LogicalKeyboardKey.home):
        _controller.moveCursorToLineStart,
    const SingleActivator(LogicalKeyboardKey.end):
        _controller.moveCursorToLineEnd,
    const SingleActivator(LogicalKeyboardKey.home, shift: true):
        _controller.extendSelectionToLineStart,
    const SingleActivator(LogicalKeyboardKey.end, shift: true):
        _controller.extendSelectionToLineEnd,
    // Tab too would otherwise move focus to the next widget.
    const SingleActivator(LogicalKeyboardKey.tab): () => _useTabs
        ? _controller.replaceSelection('\t')
        : _controller.applyIndent(),
    const SingleActivator(LogicalKeyboardKey.tab, shift: true):
        _controller.applyOutdent,
    const SingleActivator(LogicalKeyboardKey.delete): _controller.deleteForward,
    _command(LogicalKeyboardKey.keyA): _controller.selectAll,
    _command(LogicalKeyboardKey.keyC): _controller.copy,
    _command(LogicalKeyboardKey.keyX): _controller.cut,
    _command(LogicalKeyboardKey.keyV): _controller.paste,
    _command(LogicalKeyboardKey.keyZ): _controller.undo,
    _command(LogicalKeyboardKey.keyZ, shift: true): _controller.redo,
    _command(LogicalKeyboardKey.keyY): _controller.redo,
    _command(LogicalKeyboardKey.keyF): _find.findMode,
  };

  /// [key] with the platform's command key: ⌘ on a Mac and an iPad, as
  /// re_editor itself binds a Mac, and Ctrl everywhere else. Not both: on a
  /// Mac Ctrl+A goes to the start of the line, and on Linux and Windows the
  /// Super key is the desktop's.
  static SingleActivator _command(
    LogicalKeyboardKey key, {
    bool shift = false,
  }) => switch (defaultTargetPlatform) {
    TargetPlatform.macOS ||
    TargetPlatform.iOS => SingleActivator(key, meta: true, shift: shift),
    _ => SingleActivator(key, control: true, shift: shift),
  };

  /// The whole page's own stop, round every field, button and the preview:
  /// it hears ⌘S or Ctrl+S from wherever the focus is on the page, and holds
  /// the focus itself while the preview, which takes none, is up.
  final _pageFocus = FocusNode(
    debugLabel: 'file editor page',
    skipTraversal: true,
  );

  /// ⌘S or Ctrl+S saves, as the Save button does, from anywhere on the page.
  /// Taken whether or not there is anything to save, so it never goes on to
  /// type an s or reach whatever is behind the page.
  /// Android's hardware Ctrl+S, taken before the input method, saves here
  /// while this page holds the focus (see [SaveChord]), as [_onPageKey] does.
  void _claimSaveChord() =>
      SaveChord.want(this, _pageFocus.hasFocus ? _saveFromChord : null);

  void _saveFromChord() {
    if (_canSave) _save();
  }

  KeyEventResult _onPageKey(FocusNode _, KeyEvent event) {
    final keys = HardwareKeyboard.instance;
    final save = _command(LogicalKeyboardKey.keyS);
    if (!save.accepts(event, keys)) {
      // Super is no typing key on Linux and Windows: a Super+letter the
      // desktop let by types nothing, as in other editors, where it typed
      // the letter. The text input only hears what no widget took.
      final apple =
          defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.iOS;
      final typed = event.character;
      // X11 reports the key as Super, which Flutter does not count as meta.
      final superDown =
          keys.isMetaPressed ||
          keys.logicalKeysPressed.contains(LogicalKeyboardKey.superKey);
      if (!apple &&
          superDown &&
          event is! KeyUpEvent &&
          typed != null &&
          typed.isNotEmpty &&
          typed.codeUnitAt(0) >= 0x20) {
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent && _canSave) _save();
    return KeyEventResult.handled;
  }

  KeyEventResult _onHardwareKey(FocusNode _, KeyEvent event) {
    if (!_editorFocus.hasPrimaryFocus) return KeyEventResult.ignored;
    // A quote or bracket over a selection of several lines: re_editor wraps
    // only one line's, so it is done here, before the key reaches it.
    final typed = event.character;
    if (event is KeyDownEvent &&
        typed != null &&
        !HardwareKeyboard.instance.isControlPressed &&
        !HardwareKeyboard.instance.isMetaPressed &&
        !HardwareKeyboard.instance.isAltPressed &&
        wrapMultilineSelection(_controller, typed)) {
      return KeyEventResult.handled;
    }
    for (final MapEntry(key: activator, value: action)
        in _hardwareKeys.entries) {
      if (activator.accepts(event, HardwareKeyboard.instance)) {
        action();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  /// What is on the host, as far as we know, in the editor's own `\n` form.
  /// Compared against the field to decide whether there is anything to save —
  /// a user who types a character and deletes it again has not made a change.
  String _original = '';

  /// The line break the file on the host uses. The editor works in `\n`
  /// throughout, since re_editor splits on any break and joins on one, and the
  /// file's own goes back in on save: a CRLF file stays CRLF, rather than
  /// reading as changed from the first frame and being saved as LF.
  String _lineBreak = '\n';

  bool _dirty = false;

  /// Whether this is a Markdown file, which can be read rendered as well.
  late final _markdown = RegExp(
    r'\.(md|markdown)$',
    caseSensitive: false,
  ).hasMatch(widget.path);

  /// Whether the file is edited as it reads rather than as written. A
  /// Markdown file opens that way, unless it was opened at a line.
  late bool _rich = _markdown && widget.line == null;

  /// How far down the rich text was scrolled, kept here because it is thrown
  /// away and built again by a reload, which shows a spinner in its place,
  /// and by a trip to Source. Set as it scrolls, never with [setState]: it is
  /// only read when the rich text is built again.
  double _richAt = 0;

  /// What the rich text's bar acts on: the block with the caret.
  final _richBar = MarkdownRichController();

  /// The pictures the rich text has fetched, kept here rather than in it so
  /// they outlive a reload or a trip to Source, and go when the tab does.
  late final _images = _PreviewImages(
    widget.browser,
    RemotePath.parent(widget.path),
  );

  /// Whether the key bar's Tab types a tab rather than spaces.
  bool _useTabs = false;

  double _fontSize = 13;

  /// On by default, as the plain field it replaced always wrapped: a long
  /// line on a phone is otherwise a long way off to the right.
  bool _wordWrap = true;

  /// The version of the file [_original] came from. A save that finds
  /// anything else on the host stops and asks instead of writing over it.
  FileStamp? _stamp;

  /// A draft from an earlier run, waiting on the banner to restore or drop it.
  RemoteText? _draft;

  Timer? _draftTimer;

  /// Set once the user has chosen to throw the edit away, so the flush on the
  /// way out does not store it again.
  bool _dropDraft = false;

  /// Whether the file was last read or saved through sudo. Reloads and saves
  /// keep going that way until the editor closes.
  bool _asRoot = false;

  /// What sudo was last given and took. Held only here, never stored, and
  /// gone with the editor.
  String? _sudoPassword;

  SudoCapable? get _sudo => switch (widget.browser) {
    final SudoCapable sudo => sudo,
    _ => null,
  };

  String? _error;
  FileBrowserFault? _fault;
  bool _loading = true;
  bool _saving = false;
  bool _saved = false;

  /// The download under way, which its bar follows.
  Transfer? _transfer;

  bool get _embedded => widget.onClose != null;

  bool get _canSave => !_loading && _error == null && _dirty && !_saving;

  /// Leaves the editor: closes the pane when embedded, pops the route when it
  /// is one. Everywhere that gives up on the file goes through here.
  void _leave() {
    final close = widget.onClose;
    if (close != null) {
      close();
      return;
    }
    Navigator.of(context).pop(_saved);
  }

  @override
  void initState() {
    super.initState();
    appLog.add('action editor open');
    _controller.addListener(_onEdited);
    _pageFocus.addListener(_claimSaveChord);
    unawaited(_restoreLook());
    _load();
  }

  Future<void> _restoreLook() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _fontSize = prefs.getDouble(editorFontSizeKey) ?? _fontSize;
      _wordWrap = prefs.getBool(_prefsWordWrap) ?? _wordWrap;
    });
  }

  Future<void> _setLook({double? fontSize, bool? wordWrap}) async {
    setState(() {
      if (fontSize != null) _fontSize = fontSize.clamp(9, 24).toDouble();
      if (wordWrap != null) _wordWrap = wordWrap;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(editorFontSizeKey, _fontSize);
    await prefs.setBool(_prefsWordWrap, _wordWrap);
  }

  @override
  void dispose() {
    // Flushed rather than dropped: closing a session takes its file tabs down
    // without asking, and this is all that is left of the edit.
    if (_draftTimer?.isActive ?? false) {
      _draftTimer!.cancel();
      unawaited(_storeDraft());
    }
    _find.dispose();
    _editorFocus.dispose();
    SaveChord.want(this, null);
    _pageFocus.dispose();
    _images.dispose();
    _richBar.dispose();
    _controller.removeListener(_onEdited);
    _controller.dispose();
    super.dispose();
  }

  /// Whether the tabs were showing this page when it last looked; null until
  /// its first look.
  bool? _shown;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Shown again after another tab, the text takes the keys back, as a
    // shell's terminal does, and after the frame for the same reason. A new
    // tab needs none of this: re_editor focuses its text once the file is in.
    //
    // ponytail: without the soft keyboard, which re_editor raises only for a
    // focus still holding its keyboard token, so the token is taken straight
    // back. Arrows and shortcuts work at once, but typed letters wait for a
    // tap into the text: on Android they come through the keyboard's
    // connection, which re_editor opens with that token. Leave the token if a
    // soft keyboard on every switch to a file is the lesser evil.
    final shown = Visibility.of(context);
    // Its window turning key does the same: Flutter keeps one focus for
    // every window, so the text of the window the user just left would go on
    // taking the keys. Not over a dialog of this window.
    final key = WindowKey.of(context);
    final windowTurned = key && _windowKey == false;
    _windowKey = key;
    if (shown && (_shown == false || windowTurned)) {
      if (_shown == false || (ModalRoute.of(context)?.isCurrent ?? true)) {
        _focusText();
      }
    }
    _shown = shown;
  }

  /// Whether this page's window was the key one when it last looked.
  bool? _windowKey;

  /// Hands the text the keys after the frame, without the soft keyboard: see
  /// [didChangeDependencies]. Never while the rich text hides it.
  void _focusText() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _loading || _error != null) return;
      // The rich text takes focus only where it is tapped, which would raise
      // the soft keyboard; meanwhile the page holds it and ⌘S still saves.
      if (_rich) return _pageFocus.requestFocus();
      _editorFocus.requestFocus();
      // Only where there is a soft keyboard to keep down. On a desktop the
      // token is what opens re_editor's text input at all: taken back, keys
      // arrived and typed nothing, after Source or a switch of tabs.
      if (_softKeyboard) _editorFocus.consumeKeyboardToken();
    });
  }

  static bool get _softKeyboard =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  @override
  void didUpdateWidget(_TextFileTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    final line = widget.line;
    if (line != null && line != oldWidget.line && !_loading && _error == null) {
      // A line is a place in the text, so a Markdown file shows its source.
      _rich = false;
      _jumpTo(line);
    }
  }

  /// Puts the cursor at the start of 1-based [line] and scrolls it into the
  /// middle of the view.
  void _jumpTo(int line) {
    _controller.selection = CodeLineSelection.collapsed(
      index: (line - 1).clamp(0, _controller.lineCount - 1),
      offset: 0,
    );
    _controller.makeCursorCenterIfInvisible();
  }

  Future<void> _goToLine() async {
    final line = await showTuiGoToLineDialog(
      context,
      current: _controller.selection.baseIndex + 1,
      max: _controller.lineCount,
    );
    if (line != null && mounted) _jumpTo(line);
  }

  /// Rich text or as written. Source comes back with its cursor and scroll
  /// position as they were: the text stays built behind the rich text, and
  /// both edit the one text, so nothing typed in either is lost.
  void _setRich(bool rich) {
    if (rich && _tooBigForRich) return;
    setState(() => _rich = rich);
    _focusText();
  }

  /// Rich text lays the whole file out on every key; past its limit it says
  /// so and the file stays in Source.
  bool get _tooBigForRich {
    if (_controller.text.length <= MarkdownRichEditor.limit) return false;
    showToast(
      context,
      'Too large for Rich text (over '
      '${MarkdownRichEditor.limit ~/ 1024} KB): showing Source.',
      type: TuiToastType.warning,
    );
    return true;
  }

  /// The document as the rich text changed it, into the one text both modes
  /// edit: the dirty marker, the draft, Save and undo all follow from there.
  /// [coalesce] folds a run of typing into one undo step, as re_editor folds
  /// its own; the caret goes where the change was, for a trip to Source.
  void _onRichChanged(String text, {required bool coalesce}) {
    final old = _controller.text;
    var at = 0;
    while (at < old.length && at < text.length && old[at] == text[at]) {
      at++;
    }
    final before = text.substring(0, at);
    final line = '\n'.allMatches(before).length;
    final value = CodeLineEditingValue(
      codeLines: CodeLines.fromText(text),
      selection: CodeLineSelection.collapsed(
        index: line,
        offset: at - (before.lastIndexOf('\n') + 1),
      ),
    );
    if (coalesce) {
      _controller.value = value;
    } else {
      _controller.runRevocableOp(() => _controller.value = value);
    }
  }

  /// Opens a link from the rich text, which takes Ctrl or ⌘ and a click, or
  /// a long press, so that a plain tap can put the caret in it.
  void _openRichLink(MdLink link) =>
      _openPreviewLink(link.href, link.href, link.title ?? '');

  Future<String?> _askLink(String? current) => showDialog<String>(
    context: context,
    builder: (_) => _TextPrompt(
      title: 'link',
      label: 'Address',
      helper: 'Leave it empty to take the link off.',
      action: 'Apply',
      initial: current,
    ),
  );

  /// Runs [action], which works on the text, bringing Source back first if
  /// the rich text is up: then after the frame, once the text can take focus.
  void _inSource(VoidCallback action) {
    if (!_rich) {
      action();
      return;
    }
    setState(() => _rich = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) action();
    });
  }

  /// A link tapped in the preview. A web address opens the way a link in the
  /// terminal does. Anything relative is a file on the host or a heading in
  /// this one, so it is named rather than fetched.
  void _openPreviewLink(String text, String? href, String title) {
    final url = Uri.tryParse(href ?? '');
    if (url != null && url.hasScheme) {
      unawaited(openUrl(context, url, inTab: widget.onOpenWeb));
      return;
    }
    showToast(context, 'Not opened: ${href ?? text} is relative to this file');
  }

  /// The controller reports every caret move as well as every edit, so the
  /// page is rebuilt only when that flips whether there is anything to save.
  ///
  /// ponytail: `text` joins every line on each report, O(n) a keystroke;
  /// fine up to the 1 MiB read limit. Compare `codeLines` if it starts to lag.
  void _onEdited() {
    final dirty = _controller.text != _original;
    if (dirty != _dirty) setState(() => _dirty = dirty);
    if (widget.draftKey == null) return;
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(seconds: 2), _storeDraft);
  }

  Future<void> _storeDraft() async {
    final key = widget.draftKey;
    // A draft still waiting on the banner is not this edit's to overwrite.
    if (key == null || _draft != null || _dropDraft) return;
    // Read before the first await: on the way out the field is disposed next.
    final text = _controller.text;
    final stamp = _stamp;
    final dirty = text != _original;

    if (!dirty) {
      await DraftStore.shared.remove(key);
      return;
    }
    // A file opened through sudo is one the user could not read as
    // themselves: never copied into a draft.
    if (_asRoot) return;
    if (text.length > _draftLimit) return;
    await DraftStore.shared.write(key, (
      text: text,
      modified: stamp?.modified?.millisecondsSinceEpoch,
      size: stamp?.size,
    ));
  }

  Future<RemoteText?> _readDraft() async {
    final key = widget.draftKey;
    if (key == null) return null;
    final draft = await DraftStore.shared.read(key);
    if (draft == null) return null;
    final modified = draft.modified;
    return (
      text: draft.text,
      stamp: (
        modified: modified == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(modified),
        size: draft.size,
      ),
    );
  }

  Future<void> _clearDraft() async {
    final key = widget.draftKey;
    if (key == null) return;
    await DraftStore.shared.remove(key);
  }

  void _restoreDraft() {
    final draft = _draft;
    if (draft == null) return;
    setState(() {
      _draft = null;
      // The draft was made against this version. If the host has moved on
      // since, saving raises the same question any other conflicting save
      // does, rather than quietly writing over the newer file.
      _stamp = draft.stamp;
      _controller.text = draft.text;
    });
  }

  void _discardStoredDraft() {
    setState(() => _draft = null);
    unawaited(_clearDraft());
  }

  /// [root] reads through sudo. Left out, the file is read the way it was
  /// last read.
  Future<void> _load({bool? root}) async {
    final asRoot = root ?? _asRoot;
    setState(() {
      _loading = true;
      _error = null;
      _fault = null;
    });

    try {
      final read = await _read(root: asRoot);
      final draft = await _readDraft();
      if (!mounted) return;
      final text = read.text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
      setState(() {
        _lineBreak = read.text.contains('\r\n')
            ? '\r\n'
            : read.text.contains('\r')
            ? '\r'
            : '\n';
        final name = RemotePath.basename(widget.path).toLowerCase();
        _useTabs =
            RegExp(r'^\t', multiLine: true).hasMatch(text) ||
            name == 'makefile' ||
            name == 'gnumakefile' ||
            name.endsWith('.mk');
        _original = text;
        _stamp = read.stamp;
        _controller.text = text;
        // Undo stops at the file as it came, not at the empty page before it.
        _controller.clearHistory();
        _dirty = false;
        _loading = false;
        _asRoot = asRoot;
        // A draft that matches the host has nothing left to offer.
        _draft = draft != null && draft.text != text ? draft : null;
      });
      if (_rich && _tooBigForRich) setState(() => _rich = false);
      // re_editor focuses the text itself, but a file opening rendered has
      // no text on show to focus.
      if (_rich) _focusText();
      final line = widget.line;
      // After the frame: centring the cursor needs the new text laid out.
      if (line != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _jumpTo(line);
        });
      }
    } on FileBrowserException catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error.message;
        _fault = error.fault;
        _loading = false;
      });
    }
  }

  Future<RemoteText> _read({required bool root}) async {
    final sudo = _sudo;
    if (!root || sudo == null) return widget.browser.readText(widget.path);
    final read = await _asRootWith(
      (password) => sudo.sudoReadText(widget.path, password: password),
    );
    return read ??
        (throw const FileBrowserException(
          'sudo needs your password to open this file.',
          fault: FileBrowserFault.permissionDenied,
        ));
  }

  /// Null when sudo wanted a password and the user would not give one.
  Future<FileStamp?> _write(
    String text, {
    required bool root,
    required bool overwrite,
  }) {
    final expected = overwrite ? null : _stamp;
    final sudo = _sudo;
    if (!root || sudo == null) {
      return widget.browser.writeText(widget.path, text, expected: expected);
    }
    return _asRootWith(
      (password) => sudo.sudoWriteText(
        widget.path,
        text,
        password: password,
        expected: expected,
      ),
    );
  }

  /// Runs [attempt] through sudo: with the password already given here, else
  /// first without one (a sudo that does not ask needs none) and then with
  /// one the user types. Null when they would not give one.
  Future<T?> _asRootWith<T>(
    Future<T> Function(String? password) attempt,
  ) async {
    final known = _sudoPassword;
    try {
      return await attempt(known);
    } on FileBrowserException catch (error) {
      if (error.fault != FileBrowserFault.permissionDenied) rethrow;
      // A password that stopped working is asked for afresh next time.
      if (known != null) {
        _sudoPassword = null;
        rethrow;
      }
    }
    if (!mounted) return null;
    final password = await showDialog<String>(
      context: context,
      builder: (_) => const _TextPrompt(
        title: 'sudo password',
        label: 'Password',
        helper: 'Kept only while this file is open.',
        action: 'Continue',
        obscure: true,
      ),
    );
    if (password == null || !mounted) return null;
    final result = await attempt(password);
    _sudoPassword = password;
    return result;
  }

  Future<void> _reload() async {
    if (_dirty && !await _confirmDiscard()) return;
    appLog.add('action editor reload');
    await _load();
  }

  /// [overwrite] skips the check that the host still has the version this
  /// edit started from — only ever set once the user has said so. [root]
  /// saves through sudo; left out, the file is saved the way it was read.
  Future<void> _save({bool overwrite = false, bool? root}) async {
    final asRoot = root ?? _asRoot;
    appLog.add('action editor save');
    setState(() => _saving = true);
    final text = _controller.text;
    var conflict = false;

    try {
      final stamp = await _write(
        _lineBreak == '\n' ? text : text.replaceAll('\n', _lineBreak),
        root: asRoot,
        overwrite: overwrite,
      );
      if (stamp == null || !mounted) return;
      setState(() {
        // Not `_controller.text`: the user may have typed while the write was
        // in flight, and those keystrokes are genuinely still unsaved.
        _original = text;
        _dirty = _controller.text != text;
        _stamp = stamp;
        _saved = true;
        _asRoot = asRoot;
      });
      if (!_dirty) unawaited(_clearDraft());
      showToast(
        context,
        'Saved ${RemotePath.basename(widget.path)}',
        type: TuiToastType.success,
      );
    } on FileBrowserException catch (error) {
      if (!mounted) return;
      if (error.fault == FileBrowserFault.changed) {
        conflict = true;
      } else {
        // Readable but not writable, like /etc/hosts: saving as root is the
        // one way left to get the edit onto the host.
        final offerSudo =
            error.fault == FileBrowserFault.permissionDenied &&
            !asRoot &&
            _sudo != null;
        showToast(
          context,
          error.message,
          type: TuiToastType.error,
          action: offerSudo
              ? (
                  label: 'Save with sudo',
                  onPressed: () {
                    if (mounted) _save(root: true);
                  },
                )
              : null,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }

    if (conflict && mounted) await _resolveConflict(root: asRoot);
  }

  Future<void> _resolveConflict({required bool root}) async {
    final choice = await showDialog<_Conflict>(
      context: context,
      builder: (context) => TuiDialog(
        title: 'save',
        message: 'Changed on the host',
        detail:
            '${RemotePath.basename(widget.path)} was saved on the host after '
            'you opened it. Overwrite that version with yours, or reload it '
            'and drop your edits?',
        actions: [
          TuiButton(
            label: 'Cancel',
            logName: 'Cancel',
            variant: TuiButtonVariant.ghost,
            onPressed: () => Navigator.of(context).pop(),
          ),
          TuiButton(
            label: 'Reload',
            logName: 'Reload',
            variant: TuiButtonVariant.ghost,
            onPressed: () => Navigator.of(context).pop(_Conflict.reload),
          ),
          TuiButton(
            label: 'Overwrite',
            logName: 'Overwrite',
            variant: TuiButtonVariant.danger,
            onPressed: () => Navigator.of(context).pop(_Conflict.overwrite),
          ),
        ],
      ),
    );
    if (!mounted) return;
    switch (choice) {
      case _Conflict.overwrite:
        await _save(overwrite: true, root: root);
      case _Conflict.reload:
        await _load(root: root);
      case null:
        break;
    }
  }

  Future<bool> _confirmDiscard() async {
    final discard = await showTuiConfirmDialog(
      context,
      title: 'unsaved',
      message: 'Discard changes?',
      detail:
          'Your edits to ${RemotePath.basename(widget.path)} have not been '
          'saved to the host.',
      confirmLabel: 'Discard',
      cancelLabel: 'Keep editing',
    );
    return discard && mounted;
  }

  Future<void> _leaveIfConfirmed() async {
    if (_dirty) {
      if (!await _confirmDiscard()) return;
      _dropDraft = true;
      unawaited(_clearDraft());
    }
    _leave();
  }

  /// Saves the file on the phone as the host has it, the way the files
  /// drawer's Download does. An edit not saved yet is not in that, so it
  /// asks first.
  Future<void> _download() async {
    if (_dirty) {
      final go = await showTuiConfirmDialog(
        context,
        title: 'download',
        message:
            "The download is the version on the server; your unsaved "
            "edits aren't in it.",
        confirmLabel: 'Download',
        cancelLabel: 'Cancel',
        confirmVariant: TuiButtonVariant.primary,
      );
      if (!go) return;
    }
    if (!mounted) return;
    await downloadFile(
      context,
      widget.browser,
      widget.path,
      host: widget.host ?? '',
      // Opened through sudo, while a download reads as the login.
      denied: _asRoot
          ? 'Could not download ${RemotePath.basename(widget.path)}: your '
                'login may not read it, and a download does not go through sudo.'
          : null,
      onTransfer: (transfer) {
        if (mounted) setState(() => _transfer = transfer);
      },
    );
  }

  /// Puts the file on the clipboard as it is on screen, unsaved edits and
  /// all: this is Select all and Copy in one tap, for the text being looked
  /// at. Download is already there for the version on the host.
  Future<void> _copyContent() {
    final name = RemotePath.basename(widget.path);
    final text = _controller.text;
    if (text.length > copyLimit) {
      showToast(context, tooLargeToCopy(name), type: TuiToastType.warning);
      return Future.value();
    }
    return copyAndSay(
      context,
      name,
      () => Clipboard.setData(ClipboardData(text: text)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final canSave = _canSave;

    return PopScope<bool>(
      // An unsaved edit on a phone is one stray back-swipe from being gone,
      // and there is no undo on the far end. Embedded, back always has work to
      // do here first: close the pane rather than leave the terminal behind it.
      canPop: !_embedded && !_dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _leaveIfConfirmed();
      },
      child: Focus(
        focusNode: _pageFocus,
        onKeyEvent: _onPageKey,
        child: Scaffold(
          appBar: TuiAppBar(
            automaticallyImplyLeading: false,
            leading: IconButton(
              tooltip: _embedded ? 'Close file' : 'Back',
              icon: Icon(_embedded ? Icons.close : Icons.arrow_back),
              onPressed: _leaveIfConfirmed,
            ),
            bottom: _saving
                ? const PreferredSize(
                    preferredSize: Size.fromHeight(3),
                    child: TuiProgressBar(),
                  )
                : null,
            actions: [
              IconButton(
                tooltip: 'Find',
                onPressed: _loading || _error != null
                    ? null
                    : () => _inSource(_find.findMode),
                icon: const Icon(Icons.search),
              ),
              // Beside Reload and Save, where it is seen, rather than only in
              // the menu behind More.
              if (widget.onOpenHtml != null && isHtmlFile(widget.path))
                IconButton(
                  tooltip: 'Open in browser tab',
                  onPressed: () => widget.onOpenHtml!(widget.path),
                  icon: const Icon(Icons.open_in_browser),
                ),
              IconButton(
                tooltip: 'Reload from host',
                onPressed: _loading || _saving ? null : _reload,
                icon: const Icon(Icons.refresh),
              ),
              IconButton(
                tooltip: 'Save to host',
                onPressed: canSave ? _save : null,
                icon: const Icon(Icons.save_outlined),
              ),
              MenuButton<VoidCallback>(
                tooltip: 'More',
                onSelected: (action) => action(),
                entries: [
                  // Only the path is needed, so a file that would not open as
                  // text can still be saved on the phone.
                  menuAction('Download', _download, enabled: _transfer == null),
                  if (widget.onOpenHtml != null && isHtmlFile(widget.path))
                    menuAction(
                      'Open in browser tab',
                      () => widget.onOpenHtml!(widget.path),
                    ),
                  // Nothing to copy while the file is still coming, and nothing
                  // worth copying when it would not open as text.
                  if (!_loading && _error == null)
                    menuAction('Copy content', _copyContent),
                  const TuiMenuDivider(),
                  if (!_loading && _error == null) ...[
                    menuAction(
                      'Find and replace',
                      () => _inSource(_find.replaceMode),
                    ),
                    menuAction('Go to line…', () => _inSource(_goToLine)),
                    const TuiMenuDivider(),
                  ],
                  menuAction(
                    'Word wrap',
                    () => _setLook(wordWrap: !_wordWrap),
                    checked: _wordWrap,
                  ),
                  menuAction(
                    'Larger text',
                    () => _setLook(fontSize: _fontSize + 1),
                  ),
                  menuAction(
                    'Smaller text',
                    () => _setLook(fontSize: _fontSize - 1),
                  ),
                ],
              ),
            ],
          ),
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_transfer case final transfer?) TransferBar(transfer),
              Expanded(child: _editorChrome()),
            ],
          ),
          bottomNavigationBar: _loading || _error != null
              ? null
              : _rich && MarkdownRichEditor.floatingBar
              // On a desktop the formatting floats over a selection.
              ? null
              : _rich
              ? MarkdownRichBar(
                  controller: _richBar,
                  history: _controller,
                  canUndo: () => _controller.canUndo,
                  canRedo: () => _controller.canRedo,
                  onUndo: _controller.undo,
                  onRedo: _controller.redo,
                )
              : EditorKeyBar(controller: _controller, useTabs: _useTabs),
        ),
      ),
    );
  }

  /// termul's file chrome round the text: the file's name, where it is or
  /// that it is unsaved, and Source or Rich text for Markdown. The same body
  /// goes in both of termul's slots, so the text stays built behind the rich
  /// text, with its cursor and scroll position, as it always has.
  Widget _editorChrome() {
    // The text and the rich text at the content size, termul's chrome round
    // them at the UI's.
    final body = ContentText(child: _buildBody());
    return TuiCodeEditor(
      path: RemotePath.basename(widget.path),
      subtitle: [
        if (_asRoot) 'as root',
        RemotePath.parent(widget.path),
      ].join(' · '),
      dirty: _dirty,
      loading: _loading,
      showModeToggle: _markdown,
      mode: _rich ? TuiCodeViewMode.richText : TuiCodeViewMode.source,
      onModeChanged: _error != null
          ? null
          : (mode) => _setRich(mode == TuiCodeViewMode.richText),
      banner: _draft == null ? null : _draftBanner(),
      sourceChild: body,
      previewChild: body,
    );
  }

  /// termul's word across the top of the text: an earlier edit kept.
  Widget _draftBanner() {
    final p = TermulThemeData.of(context).palette;
    return Container(
      color: p.selection,
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      child: Row(
        children: [
          const Expanded(
            child: TuiText(
              'There are unsaved edits to this file from last time.',
              size: 12,
            ),
          ),
          TuiButton(
            label: 'Discard',
            logName: 'Discard',
            variant: TuiButtonVariant.ghost,
            onPressed: _discardStoredDraft,
          ),
          const SizedBox(width: 8),
          TuiButton(
            label: 'Restore',
            logName: 'Restore',
            onPressed: _restoreDraft,
          ),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) return const Center(child: TuiSpinner());

    final error = _error;
    if (error != null) {
      return _EditorError(
        message: error,
        fault: _fault,
        onSudo: _fault == FileBrowserFault.permissionDenied && _sudo != null
            ? () => _load(root: true)
            : null,
      );
    }

    return Column(
      children: [
        Expanded(
          // The text stays built behind the rich text, so Source comes back
          // with its cursor and scroll position; out of focus meanwhile, so
          // no key reaches text nobody can see.
          child: IndexedStack(
            index: _rich ? 1 : 0,
            sizing: StackFit.expand,
            children: [
              ExcludeFocus(
                excluding: _rich,
                // re_editor opens the keyboard with autocorrect, smart
                // punctuation and capitalisation all off, as a plain text
                // file needs.
                child: Focus(
                  // Not a stop of its own: it only hears the keys the text
                  // lets by.
                  canRequestFocus: false,
                  skipTraversal: true,
                  onKeyEvent: _onHardwareKey,
                  child: CodeEditor(
                    controller: _controller,
                    focusNode: _editorFocus,
                    wordWrap: _wordWrap,
                    toolbarController: _toolbar,
                    findController: _find,
                    findBuilder: (context, find, readOnly) => _FindBar(find),
                    // On a desktop re_editor binds ⌘S or Ctrl+S itself, by
                    // platform as the page does, and consumes it doing
                    // nothing unless it is told what saving is.
                    shortcutOverrideActions: {
                      CodeShortcutSaveIntent:
                          CallbackAction<CodeShortcutSaveIntent>(
                            onInvoke: (_) {
                              if (_canSave) _save();
                              return null;
                            },
                          ),
                    },
                    style: CodeEditorStyle(
                      fontSize: _fontSize,
                      // Files are code and config far more often than prose,
                      // and both are unreadable in a proportional face once
                      // alignment matters.
                      fontFamily: TermulFonts.mono,
                      codeTheme: _codeThemes[Theme.of(context).brightness],
                    ),
                    indicatorBuilder: (context, editing, chunks, notifier) =>
                        DefaultCodeLineNumber(
                          controller: editing,
                          notifier: notifier,
                        ),
                  ),
                ),
              ),
              if (_rich)
                ValueListenableBuilder(
                  // Code in the terminal's font, following Settings.
                  valueListenable: terminalSettings,
                  builder: (context, terminal, _) => ListenableBuilder(
                    // An undo or a redo changes the text without this page
                    // rebuilding, and the rich text must read it back.
                    listenable: _controller,
                    builder: (context, _) => MarkdownRichEditor(
                      text: _controller.text,
                      controller: _richBar,
                      onChanged: _onRichChanged,
                      codeFont: TextStyle(
                        fontFamily: terminal.fontFamily,
                        fontFamilyFallback: terminal.fontFamilyFallback,
                      ),
                      blockBuilder: (context, markdown) => _MarkdownBlock(
                        markdown: markdown,
                        images: _images,
                        styleSheet: _markdownSheet(context),
                      ),
                      onOpenLink: _openRichLink,
                      onRefused: (message) => showToast(
                        context,
                        message,
                        type: TuiToastType.warning,
                      ),
                      askLink: _askLink,
                      onUndo: _controller.undo,
                      onRedo: _controller.redo,
                      at: _richAt,
                      onScroll: (at) => _richAt = at,
                    ),
                  ),
                )
              else
                const SizedBox.shrink(),
            ],
          ),
        ),
      ],
    );
  }

  /// The menu over a selection on a touch screen, drawn the way the platform
  /// draws it for any other text field.
  Widget _selectionMenu({
    required BuildContext context,
    required TextSelectionToolbarAnchors anchors,
    required CodeLineEditingController controller,
    required VoidCallback onDismiss,
    required VoidCallback onRefresh,
  }) {
    final selected = !controller.selection.isCollapsed;
    ContextMenuButtonItem item(ContextMenuButtonType type, VoidCallback run) =>
        ContextMenuButtonItem(
          type: type,
          onPressed: () {
            run();
            onDismiss();
          },
        );

    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: anchors,
      buttonItems: [
        if (selected) item(ContextMenuButtonType.cut, controller.cut),
        if (selected) item(ContextMenuButtonType.copy, controller.copy),
        item(ContextMenuButtonType.paste, controller.paste),
        if (!controller.isAllSelected)
          ContextMenuButtonItem(
            type: ContextMenuButtonType.selectAll,
            onPressed: () {
              controller.selectAll();
              // Stays up over the new selection, ready to copy it.
              onRefresh();
            },
          ),
      ],
    );
  }
}

/// One image in a file tab: fitted to the tab, pinch to zoom and pan, and a
/// double-tap between the whole image and every one of its pixels.
///
/// There is nothing here to edit, so the editor's Save, Find, Go to line and
/// Markdown toggle are not offered and there is no key bar. Download is, since
/// that only ever needed the path — an image the app cannot draw can still be
/// saved on the phone and opened by something that can.
class _ImageFileTab extends StatefulWidget {
  const _ImageFileTab({
    required this.browser,
    required this.path,
    this.host,
    this.onClose,
  });

  final FileBrowser browser;
  final String path;

  /// The host the file is on, as its tab names it, for the Transfers tab to
  /// say where a download came from.
  final String? host;

  /// Dismisses the tab when it is a pane rather than a screen: see
  /// [FileEditorPage.onClose].
  final VoidCallback? onClose;

  @override
  State<_ImageFileTab> createState() => _ImageFileTabState();
}

class _ImageFileTabState extends State<_ImageFileTab> {
  /// The app's own copy and the directory holding it. The file comes down a
  /// chunk at a time, as a download does, so nothing but the decoded image is
  /// ever held in memory, and the copy goes when the tab does.
  Directory? _temp;
  FileImage? _image;

  /// What the host says the file is, and what it turned out to be.
  int _bytes = 0;
  int? _width;
  int? _height;

  String? _error;
  FileBrowserFault? _fault;
  bool _loading = true;

  /// Stops the copy part way: the tab closed, or the file is past [_imageLimit].
  final _stop = Completer<void>();
  bool _tooLarge = false;

  /// The download under way from the ⋮ menu, which its bar follows.
  Transfer? _transfer;

  bool get _embedded => widget.onClose != null;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    if (!_stop.isCompleted) _stop.complete();
    // The decoded pixels are cached under the copy's path, and that path goes
    // with the copy.
    final image = _image;
    if (image != null) unawaited(image.evict());
    // Still loading, and the copy is the download's to clear up on its way
    // out: see the end of [_load].
    if (!_loading) _cleanup();
    super.dispose();
  }

  /// Removes the app's copy. Idempotent, so whichever of the tab closing and
  /// the copy finishing comes last does it, and neither has to know.
  void _cleanup() {
    final temp = _temp;
    _temp = null;
    try {
      temp?.deleteSync(recursive: true);
    } on FileSystemException {
      // Already gone, or never made.
    }
  }

  Future<void> _load() async {
    // On Android, Flutter points systemTemp at the app's own code cache.
    final temp = Directory.systemTemp.createTempSync('image');
    _temp = temp;
    final copy = '${temp.path}/file';
    try {
      await widget.browser.download(
        widget.path,
        copy,
        onProgress: (received, total) {
          _bytes = total;
          // The size lands with the first chunk, so a file past the cap is
          // stopped there rather than pulled down in full to be turned away.
          if (total > _imageLimit && !_stop.isCompleted) {
            _tooLarge = true;
            _stop.complete();
          }
        },
        cancel: _stop.future,
      );
      if (!mounted) return;
      // Checked again for a transport that finishes rather than stopping.
      if (_tooLarge || _bytes > _imageLimit) return _refuse();

      final image = FileImage(File(copy));
      final size = await pictureSize(image);
      if (!mounted) return;
      setState(() {
        _image = image;
        _width = size.width.round();
        _height = size.height.round();
        _loading = false;
      });
    } on FileBrowserException catch (error) {
      if (!mounted) return;
      if (_tooLarge) return _refuse();
      setState(() {
        _error = error.message;
        _fault = error.fault;
        _loading = false;
      });
    } catch (_) {
      // Whatever the decoder made of it, the answer is the same: this is not
      // an image we can draw. Its own words are for a log, not for a page.
      if (!mounted) return;
      setState(() {
        _error =
            'Could not show ${RemotePath.basename(widget.path)}: it is not an '
            'image this app can open. Download it to open it on the phone.';
        _loading = false;
      });
    } finally {
      // The tab went while this was in flight, so dispose left the copy alone.
      if (!mounted) _cleanup();
    }
  }

  void _refuse() {
    setState(() {
      _error =
          '${formatBytes(_bytes)} is too large to show here. Download it to '
          'open it on the phone.';
      _fault = FileBrowserFault.tooLarge;
      _loading = false;
    });
  }

  /// The image's own pixel size, which is also its decode: a failure here is a
  /// file that is not an image, and what is drawn comes back from the same
  /// cached decode rather than a second one.

  void _leave() {
    final close = widget.onClose;
    if (close != null) {
      close();
      return;
    }
    Navigator.of(context).pop();
  }

  /// The same save dialog the files drawer and the editor use.
  Future<void> _download() => downloadFile(
    context,
    widget.browser,
    widget.path,
    host: widget.host ?? '',
    onTransfer: (transfer) {
      if (mounted) setState(() => _transfer = transfer);
    },
  );

  /// Puts the picture itself on the clipboard, to paste into a chat or an
  /// editor.
  ///
  /// The app's own copy is what goes, the same file the viewer draws, so
  /// nothing comes down twice. No cap of its own beyond [_imageLimit], which is
  /// all the tab would show anyway: only a URI crosses to the pasting app,
  /// never the bytes.
  Future<void> _copyImage() {
    final image = _image;
    if (image == null) return Future.value();
    final name = RemotePath.basename(widget.path);
    return copyAndSay(
      context,
      name,
      () => copyImageToClipboard(image.file.path, name),
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = _width == null
        ? RemotePath.parent(widget.path)
        : '$_width × $_height · ${formatBytes(_bytes)}';

    return Scaffold(
      appBar: TuiAppBar(
        automaticallyImplyLeading: false,
        leading: IconButton(
          tooltip: _embedded ? 'Close file' : 'Back',
          icon: Icon(_embedded ? Icons.close : Icons.arrow_back),
          onPressed: _leave,
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              RemotePath.basename(widget.path),
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              size,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
        actions: [
          MenuButton<VoidCallback>(
            tooltip: 'More',
            onSelected: (action) => action(),
            entries: [
              // Only the path is needed, so an image that would not open here
              // can still be saved on the phone.
              menuAction('Download', _download, enabled: _transfer == null),
              // Only once there is a picture to copy, and only where there is
              // a clipboard that takes one: MainActivity's, over the channel.
              if (_image != null &&
                  defaultTargetPlatform == TargetPlatform.android)
                menuAction('Copy image', _copyImage),
            ],
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_transfer case final transfer?) TransferBar(transfer),
          Expanded(child: _buildBody()),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) return const Center(child: TuiSpinner());

    final error = _error;
    if (error != null) return _EditorError(message: error, fault: _fault);

    return PictureView(image: _image!, width: _width, height: _height);
  }
}

/// A picture to look at: fitted to the space, pinch to zoom and pan, and a
/// double-tap between the whole of it and its own pixels, where it was
/// tapped. The image tab's viewer, and the chat's.
class PictureView extends StatefulWidget {
  const PictureView({super.key, required this.image, this.width, this.height});

  final ImageProvider image;

  /// Its size in pixels, found by decoding it when not given.
  final int? width;
  final int? height;

  @override
  State<PictureView> createState() => _PictureViewState();
}

class _PictureViewState extends State<PictureView> {
  final _view = TransformationController();

  /// Where the last double-tap landed, which the zoom keeps under the finger.
  Offset _tapped = Offset.zero;

  int? _width;
  int? _height;

  /// Set when its size could not be read: no picture to draw.
  bool _unreadable = false;

  @override
  void initState() {
    super.initState();
    _width = widget.width;
    _height = widget.height;
    if (_width == null) {
      pictureSize(widget.image).then(
        (size) {
          if (!mounted) return;
          setState(() {
            _width = size.width.round();
            _height = size.height.round();
          });
        },
        onError: (Object _) {
          if (mounted) setState(() => _unreadable = true);
        },
      );
    }
  }

  @override
  void dispose() {
    _view.dispose();
    super.dispose();
  }

  /// Double-tap: every pixel, at the point tapped, or back to the whole image.
  void _toggleZoom(Size viewport) {
    if (_view.value.getMaxScaleOnAxis() > 1.01) {
      _view.value = Matrix4.identity();
      return;
    }
    final width = _width;
    if (width == null || _height == null) return;
    // 1 is the image fitted to the tab, so 100% is however much larger than
    // that its own pixels are on this screen's.
    final fitted = applyBoxFit(
      BoxFit.contain,
      Size(width.toDouble(), _height!.toDouble()),
      viewport,
    ).destination;
    final full =
        width / (fitted.width * MediaQuery.devicePixelRatioOf(context));
    // Already showing every pixel, or more: there is nothing to zoom to.
    if (full <= 1.01) return;
    final scale = math.min(full, 8.0);
    _view.value = Matrix4.identity()
      ..translateByDouble(
        -_tapped.dx * (scale - 1),
        -_tapped.dy * (scale - 1),
        0,
        1,
      )
      ..scaleByDouble(scale, scale, scale, 1);
  }

  @override
  Widget build(BuildContext context) {
    final width = _width;
    final height = _height;
    if (width == null || height == null) {
      return Center(
        child: _unreadable
            ? const Icon(Icons.broken_image_outlined, size: 40)
            : const TuiSpinner(),
      );
    }
    // Its size is what it says of itself, and a picture of a few KB can say
    // 30000 × 30000, which decoded is gigabytes: past the cap it is not
    // drawn at all.
    if (width * height > pictureMaxPixels) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'This picture is too large to show: $width × $height pixels, '
            'where ${pictureMaxPixels ~/ 1000000} million is the most.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    // Decoded at no more than twice the screen each way, whatever it is.
    final screen =
        MediaQuery.sizeOf(context) * MediaQuery.devicePixelRatioOf(context);
    final most = (math.max(screen.width, screen.height) * 2).ceil();
    // A mid grey behind it: what a transparent PNG leaves showing is as often
    // white as black, and this is the one ground neither disappears into,
    // light theme or dark.
    return ColoredBox(
      color: const Color(0xFF6E6E6E),
      child: LayoutBuilder(
        builder: (context, box) => GestureDetector(
          onDoubleTapDown: (details) => _tapped = details.localPosition,
          onDoubleTap: () => _toggleZoom(box.biggest),
          child: Listener(
            // The picture takes the wheel for its own zoom, so with Ctrl held it
            // is not the UI text's too.
            onPointerSignal: UiZoomWheel.keep,
            child: InteractiveViewer(
              transformationController: _view,
              maxScale: 8,
              child: Image(
                image: ResizeImage(
                  widget.image,
                  width: most,
                  height: most,
                  policy: ResizeImagePolicy.fit,
                  allowUpscaling: false,
                ),
                fit: BoxFit.contain,
                // A copy that went away under us, or a file that was never a
                // picture after all.
                errorBuilder: (context, _, _) => const Center(
                  child: Icon(Icons.broken_image_outlined, size: 40),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens [image], called [name], over the page in [PictureView].
Future<void> showPicture(
  BuildContext context,
  ImageProvider image,
  String name,
) => Navigator.of(context).push(
  MaterialPageRoute<void>(
    builder: (context) => Scaffold(
      appBar: TuiAppBar(
        automaticallyImplyLeading: false,
        leading: IconButton(
          tooltip: 'Close',
          icon: const Icon(Icons.close),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text(name, overflow: TextOverflow.ellipsis),
      ),
      body: PictureView(image: image),
    ),
  ),
);

/// The most pixels [PictureView] will draw a picture of.
///
/// ponytail: 50 million — a 50 MP camera's photo fits, and it is drawn at
/// no more than twice the screen anyway; past it the file's own claim of its
/// size is what would be decoded, which a tiny file can make gigabytes.
const pictureMaxPixels = 50 * 1000 * 1000;

/// The size [provider] says it is, in pixels, read from its header without
/// decoding it: a picture may claim a size that would not fit in memory.
/// Throws when it is no picture this app can read.
Future<Size> pictureSize(ImageProvider provider) async {
  final Uint8List bytes = switch (provider) {
    FileImage(:final file) => await file.readAsBytes(),
    MemoryImage(:final bytes) => bytes,
    _ => throw ArgumentError('Not a picture of a file or of bytes'),
  };
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    final size = Size(
      descriptor.width.toDouble(),
      descriptor.height.toDouble(),
    );
    descriptor.dispose();
    return size;
  } finally {
    buffer.dispose();
  }
}

class _EditorError extends StatelessWidget {
  const _EditorError({required this.message, this.fault, this.onSudo});

  final String message;
  final FileBrowserFault? fault;

  /// Set when the login was refused and sudo might still get the file open.
  final VoidCallback? onSudo;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final icon = switch (fault) {
      FileBrowserFault.tooLarge => Icons.straighten,
      FileBrowserFault.notText => Icons.data_object,
      FileBrowserFault.permissionDenied => Icons.lock_outline,
      _ => Icons.error_outline,
    };

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 16),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium,
            ),
            if (onSudo != null) ...[
              const SizedBox(height: 16),
              TuiButton(
                label: 'Open with sudo',
                logName: 'Open with sudo',
                prefix: '#',
                onPressed: onSudo,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// One picture in a Markdown preview: what came of fetching it, and when that
/// will be known.
class _Picture {
  FileImage? image;

  /// Why there is no picture, as a phrase to put after the alt text, or null
  /// while there might still be one.
  String? failure;

  /// Completes once [image] or [failure] is set.
  late final Future<void> done;

  bool get settled => image != null || failure != null;
}

/// The pictures a Markdown preview has brought down, held by the file tab
/// rather than by the preview.
///
/// The preview's widgets are thrown away often — by Source, by a reload, and
/// by the list itself as a picture scrolls out of view — and a second trip to
/// the host for a picture already on the phone would cost both a round trip
/// and a frame of alt text, and a frame at the wrong height moves the scroll
/// position the reader was put back to. Asked for a picture already in hand,
/// this answers in the same frame, so nothing shifts.
class _PreviewImages {
  _PreviewImages(this.browser, this.directory);

  final FileBrowser browser;

  /// The directory holding the .md file, which a relative source is taken
  /// from, as every other Markdown renderer takes it.
  final String directory;

  /// ponytail: 64 MB over the document, on top of [_imageLimit] for any one
  /// picture. The preview's list builds its children as they scroll into view,
  /// so a long article only fetches what is read; this is the ceiling on what
  /// one tab can leave in the app's cache. Count pictures instead, or drop the
  /// ones scrolled far away, if a real article ever hits it.
  static const _budget = 64 * 1024 * 1024;

  final _pictures = <String, _Picture>{};

  /// Completes when the tab closes, stopping every download still in flight.
  final _closed = Completer<void>();

  Directory? _temp;
  int _spent = 0;
  int _fetching = 0;
  int _next = 0;

  /// What became of [source], fetching it on the first ask.
  _Picture of(String source) {
    final known = _pictures[source];
    if (known != null) return known;
    final picture = _pictures[source] = _Picture();
    picture.done = _fetch(source, picture);
    return picture;
  }

  /// [source] as a path on the host: a relative one against the document's own
  /// directory, `~` against the login home — the app's paths take it
  /// everywhere else — and `..` walked, which stops at the root as it does on
  /// the host. Nothing is confined beyond that: the login can read these files
  /// in the terminal anyway, and only a name [isImageFile] knows is ever
  /// fetched at all.
  Future<String> _resolve(String source) async => source.startsWith('~')
      ? RemotePath.resolve(source, await browser.resolveHome())
      : RemotePath.normalize(RemotePath.join(directory, source));

  Future<void> _fetch(String source, _Picture picture) async {
    _fetching++;
    final stop = Completer<void>();
    var refused = '';
    try {
      final path = await _resolve(source);
      if (!isImageFile(path)) {
        picture.failure = 'not a picture this app can draw';
        return;
      }
      // On Android, Flutter points systemTemp at the app's own code cache.
      final temp = _temp ??= Directory.systemTemp.createTempSync('preview');
      final copy = '${temp.path}/${_next++}';
      var bytes = 0;
      await browser.download(
        path,
        copy,
        onProgress: (received, total) {
          bytes = total;
          if (refused.isNotEmpty) return;
          // The size lands with the first chunk, so one past a ceiling is
          // stopped there rather than pulled down in full to be turned away.
          if (total > _imageLimit) {
            refused = '${formatBytes(total)} is too large to show here';
          } else if (_spent + total > _budget) {
            refused =
                'the preview has already fetched '
                '${formatBytes(_budget)} of pictures';
          }
          if (refused.isNotEmpty) stop.complete();
        },
        cancel: Future.any([stop.future, _closed.future]),
      );
      // Checked again for a transport that finishes rather than stopping.
      if (refused.isNotEmpty) return;
      _spent += bytes;
      picture.image = FileImage(File(copy));
    } on FileBrowserException catch (error) {
      // Its messages are already fit to put in front of a reader: not there,
      // permission denied, the connection gone.
      picture.failure = error.message;
    } catch (_) {
      picture.failure = 'could not be fetched';
    } finally {
      // A refusal stops the download part way, so it arrives here as a
      // cancellation: the ceiling is what the reader wants to be told about.
      if (refused.isNotEmpty) picture.failure = refused;
      _fetching--;
      // The tab went while this was in flight, so dispose left the copies
      // alone: see [dispose].
      if (_closed.isCompleted && _fetching == 0) _remove();
    }
  }

  /// Removes the app's copies. Idempotent, so whichever of the tab closing and
  /// the last fetch finishing comes last does it, and neither has to know.
  void _remove() {
    final temp = _temp;
    _temp = null;
    try {
      temp?.deleteSync(recursive: true);
    } on FileSystemException {
      // Already gone, or never made.
    }
  }

  void dispose() {
    if (!_closed.isCompleted) _closed.complete();
    for (final picture in _pictures.values) {
      // The decoded pixels are cached under the copy's path, and that path
      // goes with the copy.
      final image = picture.image;
      if (image != null) unawaited(image.evict());
    }
    // A download still writing into the directory would fail on its way out
    // rather than stopping cleanly, so the last one out clears up.
    if (_fetching == 0) _remove();
  }
}

/// A picture that is not shown: its alt text in italics behind a picture icon,
/// and why not when there is a why.
Widget _imageAlt(
  BuildContext context,
  String label, {
  String? because,
  bool loading = false,
}) {
  final theme = Theme.of(context);
  return Text.rich(
    TextSpan(
      children: [
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: loading
              ? const SizedBox(width: 14, height: 14, child: TuiSpinner())
              : const Icon(Icons.image_outlined, size: 16),
        ),
        TextSpan(text: ' $label${because == null ? '' : ' — $because'}'),
      ],
    ),
    style: theme.textTheme.bodyMedium!.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      fontStyle: FontStyle.italic,
    ),
  );
}

/// One picture in the Markdown preview, as wide as the page and no wider.
///
/// Until it is in, and if it never comes, the alt text stands in its place as
/// it always did, with the reason beside it.
class _MarkdownImage extends StatefulWidget {
  const _MarkdownImage({
    required this.images,
    required this.source,
    required this.label,
  });

  final _PreviewImages images;

  /// The path as the document writes it, before it is resolved.
  final String source;

  /// The alt text, or the source itself when there is none.
  final String label;

  @override
  State<_MarkdownImage> createState() => _MarkdownImageState();
}

class _MarkdownImageState extends State<_MarkdownImage> {
  late final _Picture _picture = widget.images.of(widget.source);

  @override
  void initState() {
    super.initState();
    // One already in hand draws in this very frame, and waits for nothing.
    if (!_picture.settled) {
      _picture.done.whenComplete(() {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final image = _picture.image;
    if (image == null) {
      return _imageAlt(
        context,
        widget.label,
        because: _picture.failure,
        loading: !_picture.settled,
      );
    }
    return Image(
      image: image,
      // No width of its own: a picture wider than the page is fitted to it and
      // a small one is left alone, which is what an image tag means in prose.
      //
      // ponytail: decoded at its own size, so a page of 4000-pixel screenshots
      // leans on Flutter's own image cache to bound it. Decode at the page's
      // width with ResizeImage if a real article ever runs a tablet out of
      // memory.
      errorBuilder: (context, _, _) => _imageAlt(
        context,
        widget.label,
        because: 'not a picture this app can draw',
      ),
    );
  }
}

/// The sheet Markdown is drawn with in a file tab, editable or not: the
/// theme's, with code in the terminal's own font. Built under a listener of
/// [terminalSettings], so it follows Settings as it changes.
MarkdownStyleSheet _markdownSheet(BuildContext context) {
  final terminal = terminalSettings.value;
  final theme = Theme.of(context);
  final p = TermulThemeData.of(context).palette;
  final body = theme.textTheme.bodyMedium!;
  // termul's palette throughout: the theme leaves Material's own greys for
  // a code block's fill and edge, and the package picks a fixed blue for
  // links and a colour that vanishes on a dark page for checkboxes.
  return MarkdownStyleSheet.fromTheme(theme).copyWith(
    a: TextStyle(
      color: p.accent,
      decoration: TextDecoration.underline,
      decorationColor: p.accent,
    ),
    code: body.copyWith(
      fontFamily: terminal.fontFamily,
      fontFamilyFallback: terminal.fontFamilyFallback,
      fontSize: body.fontSize! * 0.9,
      backgroundColor: p.surface,
    ),
    codeblockDecoration: BoxDecoration(
      color: p.surface,
      border: Border.all(color: p.border),
    ),
    tableBorder: TableBorder.all(color: p.border),
    tableHead: body.copyWith(fontWeight: FontWeight.w600, color: p.text),
    tableBody: body.copyWith(color: p.text),
    tableHeadAlign: TextAlign.left,
    tableCellsPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    blockquoteDecoration: BoxDecoration(
      border: Border(left: BorderSide(color: p.border, width: 3)),
    ),
    horizontalRuleDecoration: BoxDecoration(
      border: Border(top: BorderSide(color: p.border)),
    ),
    checkbox: body.copyWith(color: p.accent),
    // Sized to what they hold, so a wide one scrolls sideways the way a code
    // block does, rather than squeezing.
    tableColumnWidth: const IntrinsicColumnWidth(),
  );
}

/// A table, a code fence or a picture of a Markdown file, drawn in the rich
/// text while the caret is not in it. Nothing in it takes a tap: a tap puts
/// the caret there instead, which shows its source to edit.
///
/// A picture on the host is fetched and drawn, through [_PreviewImages]. A web
/// one is still never fetched and shows as its alt text: the document comes
/// off somebody's server, and `![](https://tracker/…)` in it would tell a
/// third party which file the user is reading, which is not a thing a reader
/// should do behind their back.
class _MarkdownBlock extends StatelessWidget {
  const _MarkdownBlock({
    required this.markdown,
    required this.images,
    required this.styleSheet,
  });

  final String markdown;

  /// The pictures fetched for this document, kept by the tab so they outlive
  /// the rich text.
  final _PreviewImages images;

  final MarkdownStyleSheet styleSheet;

  @override
  Widget build(BuildContext context) => MarkdownBody(
    data: markdown,
    builders: {'code': CodeBlockBuilder()},
    imageBuilder: (uri, title, alt) {
      final label = alt == null || alt.isEmpty ? '$uri' : alt;
      // Anything with a scheme or a host is somebody else's server: see
      // the class comment.
      if (uri.hasScheme || uri.hasAuthority) {
        return _imageAlt(context, label);
      }
      return _MarkdownImage(
        images: images,
        // Without the query a raw link carries, and with `%20` read back
        // as the space it stands for: what is left is a path on the host.
        // Uri.parse escapes a bare `%` on its way in, so this never throws
        // on one.
        source: Uri.decodeComponent(uri.path),
        label: label,
      );
    },
    styleSheet: styleSheet,
  );
}

/// The Markdown preview's code, and chat's: a ```mermaid fence is a diagram, as
/// [MermaidBuilder] draws it, any other block gets a button that copies it,
/// and inline code is left to the package.
///
/// A mermaid fence gets no button in a file: Source has the whole file, that
/// block included; chat's, with no Source, gets one through [copyable].
class CodeBlockBuilder extends MermaidBuilder {
  /// [copyable] as [MermaidBuilder]'s: chat's, which has no Source view.
  /// [wrap] folds a long line onto the next row, as chat does, rather than
  /// scrolling sideways as the preview does; the text itself is unchanged.
  CodeBlockBuilder({super.copyable, this.wrap = false});

  final bool wrap;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final diagram = super.visitElementAfterWithContext(
      context,
      element,
      preferredStyle,
      parentStyle,
    );
    if (diagram != null) return diagram;
    // Inline code is no block: it keeps the package's own span and gets no
    // button. What tells the two apart is the line break the parser puts at
    // the end of every block and never at the end of inline code — the <pre>
    // around a block is gone by the time a builder is asked about its code.
    final source = element.textContent;
    if (!source.endsWith('\n')) return null;
    return _CodeBlock(
      // That last break is the fence's, not the code's: pasting a block
      // should not bring a blank line along.
      source: source.substring(0, source.length - 1),
      style: preferredStyle,
      wrap: wrap,
    );
  }
}

/// One code block in the Markdown preview: the source, scrolling sideways as
/// the package's own does, and a button that copies the whole of it.
///
/// No ceiling of its own — the preview stops at 100 KB, well inside what the
/// clipboard takes.
class _CodeBlock extends StatefulWidget {
  const _CodeBlock({required this.source, this.style, this.wrap = false});

  final String source;
  final TextStyle? style;
  final bool wrap;

  @override
  State<_CodeBlock> createState() => _CodeBlockState();
}

class _CodeBlockState extends State<_CodeBlock> {
  /// Its own, because a scrollbar needs the controller its view is on.
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Expanded(
        child: widget.wrap
            ? Padding(
                padding: const EdgeInsets.all(8),
                child: Text.rich(
                  TextSpan(text: widget.source, style: widget.style),
                ),
              )
            : Scrollbar(
                controller: _scroll,
                child: SingleChildScrollView(
                  controller: _scroll,
                  scrollDirection: Axis.horizontal,
                  // What MarkdownStyleSheet.codeblockPadding gives a block the
                  // package builds itself, which this stands in for.
                  padding: const EdgeInsets.all(8),
                  child: Text.rich(
                    TextSpan(text: widget.source, style: widget.style),
                  ),
                ),
              ),
      ),
      // Beside the code, not over it: an overlay would cover the first line
      // of a wide block and take the drag that scrolls it. 40 dp square, so a
      // one-line block does not grow to fit a full-sized button.
      TuiIconButton(
        icon: '⎘',
        tooltip: 'Copy code',
        size: 40,
        onPressed: () => copyAndSay(
          context,
          'code block',
          () => Clipboard.setData(ClipboardData(text: widget.source)),
        ),
      ),
    ],
  );
}

/// Find, and replace once asked for, across the top of the editor.
///
/// re_editor runs the search and keeps the state; this is only the face, sized
/// for a finger rather than a mouse.
class _FindBar extends StatelessWidget implements PreferredSizeWidget {
  const _FindBar(this.controller);

  final CodeFindController controller;

  static const _rowHeight = 44.0;

  @override
  Size get preferredSize {
    final value = controller.value;
    if (value == null) return Size.zero;
    return Size.fromHeight(_rowHeight * (value.replaceMode ? 2 : 1) + 1);
  }

  /// termul's find bar over re_editor's search.
  @override
  Widget build(BuildContext context) {
    final value = controller.value;
    if (value == null) return const SizedBox.shrink();
    final result = value.result;
    final found = result != null;
    // A search that found nothing also comes back without a result, so the
    // pattern is what tells "nothing yet" from "nothing there".
    final count = value.searching || value.option.pattern.isEmpty
        ? ''
        : found
        ? '${result.index + 1}/${result.matches.length}'
        : 'No results';
    return TuiFindBar(
      findController: controller.findInputController,
      findFocusNode: controller.findInputFocusNode,
      replaceController: controller.replaceInputController,
      replaceFocusNode: controller.replaceInputFocusNode,
      replaceMode: value.replaceMode,
      matchLabel: count,
      onPrevious: found ? controller.previousMatch : null,
      onNext: found ? controller.nextMatch : null,
      onToggleReplace: controller.toggleMode,
      onClose: controller.close,
      onReplace: found ? controller.replaceMatch : null,
      onReplaceAll: found ? controller.replaceAllMatches : null,
    );
  }
}

/// Asks for one line of text: the sudo password, a line number.
///
/// Owns its field's controller for the same reason the file browser's name
/// prompt does: the dialog's future completes as the route starts leaving,
/// while the field is still being built for the dismiss animation.
class _TextPrompt extends StatefulWidget {
  const _TextPrompt({
    required this.title,
    required this.label,
    required this.action,
    this.helper,
    this.obscure = false,
    this.initial,
  });

  final String title;
  final String label;
  final String action;
  final String? helper;
  final bool obscure;

  /// What the field holds to begin with.
  final String? initial;

  @override
  State<_TextPrompt> createState() => _TextPromptState();
}

class _TextPromptState extends State<_TextPrompt> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.of(context).pop(_controller.text);

  @override
  Widget build(BuildContext context) {
    return TuiDialog(
      title: widget.title,
      actions: [
        TuiButton(
          label: 'Cancel',
          logName: 'Cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        TuiButton(label: widget.action, onPressed: _submit),
      ],
      child: TuiField(
        label: widget.label,
        controller: _controller,
        autofocus: true,
        obscure: widget.obscure,
        autocorrect: false,
        enableSuggestions: false,
        helper: widget.helper,
        onSubmitted: (_) => _submit(),
      ),
    );
  }
}
