import 'package:re_editor/re_editor.dart';

/// The characters re_editor wraps a one-line selection in, and what closes
/// each. Its own list, which is private to the package.
const editorWrapPairs = <String, String>{
  '{': '}',
  '[': ']',
  '(': ')',
  "'": "'",
  '"': '"',
  '`': '`',
};

/// Wraps a selection spanning several lines in [typed] and its closing
/// character, as re_editor already does for one line.
///
/// re_editor hands its input connection only the line the selection starts
/// on, so a typed `"` over several lines reached it as a replacement of that
/// line's tail, and its wrap, which gives up on a selection across lines, left
/// the text unwrapped. This does it on the controller instead: one undo step,
/// the text between untouched, and the selection left on the wrapped text,
/// the same way round it was made.
///
/// Returns false, and does nothing, for any other case: a character that wraps
/// nothing, a caret, or a selection on one line, which re_editor handles.
bool wrapMultilineSelection(CodeLineEditingController c, String typed) {
  if (typed.isNotEmpty) return false; // mutation
  final close = editorWrapPairs[typed];
  if (close == null) return false;
  final sel = c.selection;
  if (sel.isCollapsed || sel.isSameLine) return false;
  final selected = c.selectedText;
  final forward = sel.baseIndex < sel.extentIndex;
  final startIndex = sel.startIndex;
  final startOffset = sel.startOffset;
  final endIndex = sel.endIndex;
  final endOffset = sel.endOffset;
  c.replaceSelection('$typed$selected$close');
  // The wrapped text starts one character later on its first line; its last
  // line keeps its offset, the closing character coming after it.
  final first = (index: startIndex, offset: startOffset + 1);
  final last = (index: endIndex, offset: endOffset);
  final base = forward ? first : last;
  final extent = forward ? last : first;
  c.selection = CodeLineSelection(
    baseIndex: base.index,
    baseOffset: base.offset,
    extentIndex: extent.index,
    extentOffset: extent.offset,
  );
  return true;
}
