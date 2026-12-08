import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/ui/pane_ops.dart';

void main() {
  bool? chord(
    TargetPlatform platform, {
    bool control = false,
    bool shift = false,
    bool alt = false,
    bool meta = false,
  }) => cycleWindowsChord(
    control: control,
    shift: shift,
    alt: alt,
    meta: meta,
    platform: platform,
  );

  test('⌘` is next and ⌘⇧` previous on a Mac, nothing else is', () {
    expect(chord(TargetPlatform.macOS, meta: true), isFalse);
    expect(chord(TargetPlatform.macOS, meta: true, shift: true), isTrue);
    expect(chord(TargetPlatform.macOS), isNull);
    expect(chord(TargetPlatform.macOS, meta: true, control: true), isNull);
    expect(chord(TargetPlatform.macOS, meta: true, alt: true), isNull);
    for (final p in [TargetPlatform.linux, TargetPlatform.windows]) {
      expect(chord(p, meta: true), isNull);
      expect(chord(p, control: true), isNull);
    }
  });

  test('the key is told by where it sits or what it types', () {
    expect(
      isCycleKey(LogicalKeyboardKey.keyA, PhysicalKeyboardKey.backquote),
      isTrue,
    );
    expect(
      isCycleKey(LogicalKeyboardKey.backquote, PhysicalKeyboardKey.keyA),
      isTrue,
    );
    expect(
      isCycleKey(LogicalKeyboardKey.tilde, PhysicalKeyboardKey.keyA),
      isTrue,
    );
    expect(
      isCycleKey(LogicalKeyboardKey.keyA, PhysicalKeyboardKey.keyA),
      isFalse,
    );
  });
}
