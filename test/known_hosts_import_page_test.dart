import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show Uint8List;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/ui/known_hosts_page.dart';
import 'package:sshbox/src/ui/tui.dart';

/// A picker that hands over [next] without asking anyone.
class _FakePicker extends FilePickerPlatform {
  PlatformFile? next;
  var cleared = 0;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => next;

  @override
  Future<void> clearTemporaryFiles() async => cleared++;
}

final class _PickedFile extends PlatformFile {
  _PickedFile(this.name, String text, {int? claimedLength})
    : _bytes = utf8.encode(text),
      _claimed = claimedLength;

  @override
  final String name;
  final Uint8List _bytes;
  final int? _claimed;

  @override
  Uri get uri => Uri.file('/data/cache/file_picker/1/$name');

  @override
  get xFile => throw UnimplementedError();

  @override
  int? lengthSync() => _claimed ?? _bytes.length;

  @override
  Future<int> length() async => _claimed ?? _bytes.length;

  @override
  Future<Uint8List> readAsBytes() async => _bytes;

  @override
  Stream<Uint8List> readAsByteStream() => Stream.value(_bytes);
}

void main() {
  final repository = HostRepository(InMemorySecretStore());
  final blob = base64.encode(utf8.encode('a key blob'));
  final line = 'imported.example ssh-ed25519 $blob me@box';

  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(home: KnownHostsPage(repository: repository)),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openImport(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Import known_hosts'));
    await tester.pumpAndSettle();
  }

  testWidgets('a pasted known_hosts is pinned, and the result is said', (
    tester,
  ) async {
    await open(tester);
    await openImport(tester);
    await tester.enterText(
      find.descendant(
        of: find.byType(TuiDialog),
        matching: find.byType(TextField),
      ),
      '$line\n|1|c2FsdA==|aGFzaA== ssh-ed25519 $blob',
    );
    await tester.tap(find.bySemanticsLabel('Import'));
    // The store's writes chain on a static future of the real zone.
    for (var i = 0; i < 20 && find.text('IMPORTED').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(
      find.text('1 key pinned.'),
      findsOneWidget,
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data)
          .join('|'),
    );
    expect(find.textContaining('1 hashed host'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Done'));
    await tester.pumpAndSettle();
    expect(find.text('imported.example'), findsOneWidget);
    expect(find.text('ssh-ed25519'), findsOneWidget);
  });

  testWidgets('Choose file reads the picked file into the box, and the '
      "picker's copy is cleared", (tester) async {
    final picker = _FakePicker();
    final real = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = real);
    await open(tester);
    await openImport(tester);

    picker.next = _PickedFile('known_hosts', line);
    await tester.tap(find.bySemanticsLabel('Choose file'));
    await tester.pumpAndSettle();
    expect(find.text(line), findsOneWidget);
    expect(picker.cleared, 1);
  });

  testWidgets('a file that is too big is refused, not read', (tester) async {
    final picker = _FakePicker();
    final real = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = real);
    await open(tester);
    await openImport(tester);

    picker.next = _PickedFile(
      'huge',
      line,
      claimedLength: maxKnownHostsFileBytes + 1,
    );
    await tester.tap(find.bySemanticsLabel('Choose file'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text(line), findsNothing);
    expect(find.text('That file is too big for a known_hosts'), findsOneWidget);
    expect(picker.cleared, 1);
  });

  testWidgets('Cancel, or an empty box, pins nothing', (tester) async {
    await open(tester);
    await openImport(tester);
    await tester.tap(find.bySemanticsLabel('Cancel'));
    await tester.pumpAndSettle();
    await openImport(tester);
    await tester.tap(find.bySemanticsLabel('Import'));
    await tester.pumpAndSettle();
    expect(find.text('Nothing trusted yet'), findsOneWidget);
  });
}
