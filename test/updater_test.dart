import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/ui/update_dialog.dart';
import 'package:sshbox/src/update/updater.dart';
import 'package:sshbox/src/ui/toast.dart';
import 'package:sshbox/src/ui/tui.dart';

import 'support/feed_signing.dart';
import 'tui_finders.dart';

/// A release's whole `latest.json`, with [platforms] as given.
String feedJson({
  String version = '1.0.63',
  int build = 67,
  Map<String, Object?> platforms = const {
    'linux': {
      'path': 'desktop/linux/Jeansh-1.0.63+67-linux-x64.tar.gz',
      'size': 100,
      'sha256':
          '0000000000000000000000000000000000000000000000000000000000000000',
    },
  },
}) => jsonEncode({'version': version, 'build': build, 'platforms': platforms});

/// Stands in for the network: every URL asked for, and what each answers.
class _Net {
  _Net(this.answers);

  /// By URL: the bytes it gives back, or the error it throws.
  final Map<String, Object> answers;
  final asked = <String>[];

  Future<Stream<List<int>>> fetch(Uri url) async {
    asked.add(url.toString());
    var answer = answers[url.toString()];
    // A feed is served with its signature, made with the test key, unless a
    // test says what the signature is (or that there is none, with an error).
    if (answer == null && url.path.endsWith('.sig')) {
      final feed = answers[url.toString().replaceFirst(RegExp(r'\.sig$'), '')];
      if (feed is List<int>) answer = utf8.encode(signFeed(feed));
    }
    if (answer == null) throw UpdateException('nothing at $url');
    if (answer is Exception) throw answer;
    // A body that arrives when the test says so, for cancelling.
    if (answer is Stream<List<int>>) return answer;
    final bytes = answer as List<int>;
    // In two pieces, as a real body arrives.
    return Stream.fromIterable([
      bytes.sublist(0, bytes.length ~/ 2),
      bytes.sublist(bytes.length ~/ 2),
    ]);
  }
}

const _feed = 'https://example.test/latest.json';
const _host = 'https://builds.example.test';

Updater _updater(
  _Net net, {
  String version = '1.0.62+66',
  String host = _host,
  Directory? downloads,
}) => Updater(
  fetch: net.fetch,
  host: host,
  version: version,
  feed: _feed,
  downloads: downloads,
);

/// An updater whose copy can put an update in place, but which only records
/// that it was asked to, or fails with [fails]: the real one quits the app.
class _Installing extends Updater {
  _Installing(_Net net, Directory downloads, {this.fails})
    : super(
        fetch: net.fetch,
        host: _host,
        version: '1.0.62+66',
        feed: _feed,
        downloads: downloads,
      );

  final UpdateException? fails;
  final installed = <String>[];

  @override
  String? get installRefusal => null;

  @override
  Future<void> restartInto(Update update, File archive) async {
    installed.add(archive.path);
    if (fails != null) throw fails!;
  }
}

/// A feed and a build that matches it, for a download that goes through.
_Net _goodBuild() {
  final bytes = utf8.encode('a build, near enough' * 100);
  return _Net({
    _feed: utf8.encode(
      feedJson(
        platforms: {
          'linux': {
            'path': 'desktop/linux/Jeansh-1.0.63+67-linux-x64.tar.gz',
            'size': bytes.length,
            'sha256': sha256.convert(bytes).toString(),
          },
        },
      ),
    ),
    _build: bytes,
  });
}

/// Check for updates, then Download, and the download let through: writing
/// the file is real I/O, which runs only outside the test's own clock.
Future<void> checkAndDownload(WidgetTester tester) async {
  await tester.tap(find.bySemanticsLabel('Check for updates'));
  await tester.pumpAndSettle();
  await tester.tap(find.bySemanticsLabel('Download'));
  for (var i = 0; i < 10; i++) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
  }
  await showToasts(tester);
}

/// A toast's overlay and its slide in, as the page tests pump one:
/// pumpAndSettle alone never shows it.
Future<void> showToasts(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
}

/// Where the linux build in [feedJson] is fetched from.
const _build = '$_host/desktop/linux/Jeansh-1.0.63+67-linux-x64.tar.gz';

/// The Settings row under the app's own toast wrapper, so what it says is on
/// screen to be read, as the app wraps it.
Future<void> pumpTile(WidgetTester tester, Updater updater) =>
    tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => ToastLayer(child: child!),
        home: Scaffold(body: UpdateTile(using: updater)),
      ),
    );

/// The updater is a desktop's, and under `flutter test` the platform is
/// Android, which has no desktop build to update. The widget tests take their
/// platform from a variant instead: a `testWidgets` must leave every
/// foundation debug variable unset.
void asLinux() {
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.linux);
  tearDown(() => debugDefaultTargetPlatformOverride = null);
}

void main() {
  // What a check found is app-wide: each test starts with nothing found.
  setUp(() {
    updateAvailable.value = null;
    updateDownload.value = null;
  });

  group('the version comparison', () {
    test('counts each part as a number, not as text', () {
      expect(isNewer('1.0.10', '1.0.9'), isTrue);
      expect(isNewer('1.0.9', '1.0.10'), isFalse);
      expect(isNewer('1.10.0', '1.9.99'), isTrue);
      expect(isNewer('2.0.0', '1.999.999'), isTrue);
    });

    test('takes the build number when the name is the same', () {
      expect(isNewer('1.0.62+67', '1.0.62+66'), isTrue);
      expect(isNewer('1.0.62+66', '1.0.62+66'), isFalse);
      expect(isNewer('1.0.62+65', '1.0.62+66'), isFalse);
    });
  });

  group('the feed', () {
    test('a good one gives the path, the size and the sha256', () {
      final update = parseFeed(feedJson(), 'linux');
      expect(update.version, '1.0.63');
      expect(update.build, 67);
      expect(update.label, '1.0.63+67');
      expect(update.name, 'Jeansh-1.0.63+67-linux-x64.tar.gz');
      expect(update.size, 100);
      expect(
        update.url(_host).toString(),
        '$_host/desktop/linux/Jeansh-1.0.63+67-linux-x64.tar.gz',
      );
    });

    test('a broken one says so rather than half-reading it', () {
      expect(
        () => parseFeed('{"version": "1.0.63", "platforms"', 'linux'),
        throwsA(isA<UpdateException>()),
      );
      expect(() => parseFeed('[]', 'linux'), throwsA(isA<UpdateException>()));
    });

    test('one with no build for this platform names it', () {
      expect(
        () => parseFeed(feedJson(), 'windows'),
        throwsA(
          isA<UpdateException>().having(
            (error) => error.message,
            'message',
            contains('no windows build'),
          ),
        ),
      );
    });

    test('a path that would leave the baked host is refused', () {
      for (final path in [
        'https://elsewhere.test/evil.tar.gz',
        '/etc/passwd',
        '../../evil.tar.gz',
        // Not an escape, but on Windows it would name a folder that is not
        // there and the write would fail with nothing to say.
        r'desktop\linux\Jeansh-1.0.63+67-windows-x64.zip',
      ]) {
        expect(
          () => parseFeed(
            feedJson(
              platforms: {
                'linux': {'path': path, 'size': 100, 'sha256': '0' * 64},
              },
            ),
            'linux',
          ),
          throwsA(isA<UpdateException>()),
          reason: path,
        );
      }
    });
  });

  group('checking', () {
    asLinux();

    test(
      'a build far too big to be one is refused before it is offered',
      () async {
        expect(
          () => parseFeed(
            feedJson(
              platforms: {
                'linux': {
                  'path': 'desktop/linux/Jeansh.tar.gz',
                  'size': 500 * 1024 * 1024 * 1024,
                  'sha256': '0' * 64,
                },
              },
            ),
            'linux',
          ),
          throwsA(
            isA<UpdateException>().having(
              (error) => error.message,
              'message',
              contains('too big'),
            ),
          ),
        );
      },
    );

    test(
      'an error that is not the updater\'s own still comes out as one',
      () async {
        // A certificate refused, a stalled read, a URL that is no URL: a
        // caller has one kind of error to catch, and the line says what it was.
        final net = _Net({_feed: TimeoutException('no answer in 60s')});
        await expectLater(
          _updater(net).check(),
          throwsA(
            isA<UpdateException>().having(
              (error) => error.message,
              'message',
              contains('no answer in 60s'),
            ),
          ),
        );
      },
    );

    test('offers a newer release', () async {
      final net = _Net({_feed: utf8.encode(feedJson())});
      final update = await _updater(net).check();
      expect(update?.label, '1.0.63+67');
      expect(net.asked, [_feed, '$_feed.sig']);
    });

    test(
      'offers nothing for a release this build already is, or older',
      () async {
        final net = _Net({_feed: utf8.encode(feedJson())});
        expect(await _updater(net, version: '1.0.63+67').check(), isNull);
        expect(await _updater(net, version: '1.0.64+68').check(), isNull);
      },
    );

    test('with no update host baked in, nothing is asked', () async {
      final net = _Net({_feed: utf8.encode(feedJson())});
      final updater = _updater(net, host: '');
      expect(updater.enabled, isFalse);
      expect(await updater.check(), isNull);
      expect(await updater.checkDaily(), isNull);
      expect(net.asked, isEmpty);
    });

    test(
      'nothing is asked on a phone, which updates through its store',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final net = _Net({_feed: utf8.encode(feedJson())});
        expect(_updater(net).enabled, isFalse);
        expect(await _updater(net).check(), isNull);
        expect(net.asked, isEmpty);
      },
    );
  });

  group('downloading', () {
    asLinux();

    late Directory into;
    setUp(() => into = Directory.systemTemp.createTempSync('update_test'));
    tearDown(() => into.deleteSync(recursive: true));

    /// A feed whose linux entry describes [bytes] with [digest] as its hash.
    String feedFor(List<int> bytes, {String? digest}) => feedJson(
      platforms: {
        'linux': {
          'path': 'desktop/linux/Jeansh-1.0.63+67-linux-x64.tar.gz',
          'size': bytes.length,
          'sha256': digest ?? sha256.convert(bytes).toString(),
        },
      },
    );

    test('keeps a file whose sha256 is the one the feed gives', () async {
      final bytes = utf8.encode('a build, near enough' * 100);
      final net = _Net({
        _feed: utf8.encode(feedFor(bytes)),
        '$_host/desktop/linux/Jeansh-1.0.63+67-linux-x64.tar.gz': bytes,
      });
      final updater = _updater(net);
      final update = (await updater.check())!;

      final seen = <double>[];
      final file = await updater.download(
        update,
        into: into,
        onProgress: (done, total) => seen.add(done / total),
      );

      expect(file!.path, '${into.path}${Platform.pathSeparator}${update.name}');
      expect(file.readAsBytesSync(), bytes);
      expect(seen.last, 1.0);
      expect(into.listSync().length, 1, reason: 'no .part left behind');
    });

    test('Cancel leaves nothing behind', () async {
      final body = StreamController<List<int>>();
      final cancel = Completer<void>();
      final updater = Updater(
        fetch: (_) async => body.stream,
        host: _host,
        version: '1.0.62+66',
        feed: _feed,
      );
      final update = parseFeed(feedJson(), 'linux');

      final download = updater.download(
        update,
        into: into,
        cancelled: cancel.future,
      );
      body.add([1, 2, 3]);
      await Future<void>.delayed(Duration.zero);
      cancel.complete();
      await Future<void>.delayed(Duration.zero);
      body.add([4, 5, 6]);
      await body.close();

      expect(await download, isNull);
      expect(into.listSync(), isEmpty);
    });

    test('a file that is not what the feed describes is deleted', () async {
      final bytes = utf8.encode('not the build it says');
      final net = _Net({
        _feed: utf8.encode(feedFor(bytes, digest: 'a' * 64)),
        '$_host/desktop/linux/Jeansh-1.0.63+67-linux-x64.tar.gz': bytes,
      });
      final updater = _updater(net);
      final update = (await updater.check())!;

      await expectLater(
        updater.download(update, into: into),
        throwsA(
          isA<UpdateException>().having(
            (error) => error.message,
            'message',
            allOf(contains(update.name), contains('SHA-256')),
          ),
        ),
      );
      expect(into.listSync(), isEmpty);
    });
  });

  testWidgets('a build with no update host says so in Settings', (
    tester,
  ) async {
    final net = _Net({_feed: utf8.encode(feedJson())});
    await pumpTile(tester, _updater(net, host: ''));

    expect(find.textContaining('takes no updates'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Check for updates'));
    await tester.pumpAndSettle();
    expect(net.asked, isEmpty);
  }, variant: TargetPlatformVariant.desktop());

  testWidgets('Check for updates offers what the feed names', (tester) async {
    final net = _Net({_feed: utf8.encode(feedJson())});
    await pumpTile(tester, _updater(net));

    await tester.tap(find.bySemanticsLabel('Check for updates'));
    await tester.pumpAndSettle();
    expect(net.asked, [_feed, '$_feed.sig']);
    expect(find.text('Jeansh 1.0.63 is out'), findsOneWidget);
    expect(find.bySemanticsLabel('Download'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a check that fails for any other reason leaves the row '
      'tappable and says why', (tester) async {
    // Not an UpdateException: a certificate refused, a stalled read, a URL
    // that is no URL. Caught as narrowly as UpdateException, the row would
    // spin for good.
    final net = _Net({_feed: TimeoutException('no answer in 60s')});
    await pumpTile(tester, _updater(net));

    await tester.tap(find.bySemanticsLabel('Check for updates'));
    // The check, then the toast's overlay and its slide in, as the other
    // page tests pump one: pumpAndSettle alone never shows it.
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));

    expect(find.byType(TuiSpinner), findsNothing);
    expect(
      tester.widget<TuiButton>(findTuiButton('Check for updates')).onPressed !=
          null,
      isTrue,
      reason: 'the row can be tapped again',
    );
    expect(find.textContaining('no answer in 60s'), findsOneWidget);
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a checked download offers Restart to update, which puts it in '
      'place', (tester) async {
    final downloads = Directory.systemTemp.createTempSync('update_widget');
    addTearDown(() => downloads.deleteSync(recursive: true));
    final updater = _Installing(_goodBuild(), downloads);
    await pumpTile(tester, updater);

    await checkAndDownload(tester);
    expect(find.text('Jeansh 1.0.63 is ready'), findsOneWidget);
    expect(find.textContaining('in your Downloads'), findsNothing);

    await tester.tap(find.bySemanticsLabel('Restart to update'));
    await tester.pump();
    expect(updater.installed, [
      '${downloads.path}${Platform.pathSeparator}'
          'Jeansh-1.0.63+67-linux-x64.tar.gz',
    ]);
    expect(find.text('Installing Jeansh 1.0.63'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a copy that cannot replace itself hands the file over and '
      'says why', (tester) async {
    final downloads = Directory.systemTemp.createTempSync('update_widget');
    addTearDown(() => downloads.deleteSync(recursive: true));
    // This test runner is no release's layout, so nothing may replace it.
    final updater = Updater(
      fetch: _goodBuild().fetch,
      host: _host,
      version: '1.0.62+66',
      feed: _feed,
      downloads: downloads,
    );
    expect(updater.install, isNull);
    await pumpTile(tester, updater);

    await checkAndDownload(tester);
    expect(find.text('Jeansh 1.0.63 is in your Downloads'), findsOneWidget);
    expect(find.bySemanticsLabel('Restart to update'), findsNothing);
    expect(find.textContaining('cannot replace itself'), findsOneWidget);
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('an update that cannot be put in place hands the file over and '
      'says why', (tester) async {
    final downloads = Directory.systemTemp.createTempSync('update_widget');
    addTearDown(() => downloads.deleteSync(recursive: true));
    final updater = _Installing(
      _goodBuild(),
      downloads,
      fails: const UpdateException('Could not unpack the update: no room.'),
    );
    await pumpTile(tester, updater);

    await checkAndDownload(tester);
    await tester.tap(find.bySemanticsLabel('Restart to update'));
    await showToasts(tester);

    expect(find.text('Jeansh 1.0.63 is in your Downloads'), findsOneWidget);
    expect(
      find.textContaining(
        'Could not unpack the update: no room. It is in your Downloads '
        'instead.',
      ),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('Cancel tapped twice does not throw', (tester) async {
    final downloads = Directory.systemTemp.createTempSync('update_widget');
    addTearDown(() => downloads.deleteSync(recursive: true));
    // A body that arrives only when this test says so, so Cancel is on
    // screen with the download still running under it.
    final body = StreamController<List<int>>();
    final net = _Net({_feed: utf8.encode(feedJson()), _build: body.stream});
    await pumpTile(tester, _updater(net, downloads: downloads));

    await tester.tap(find.bySemanticsLabel('Check for updates'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Download'));
    await tester.pump();
    body.add([1, 2, 3]);
    await tester.pump();

    await tester.tap(find.bySemanticsLabel('Cancel'));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('Cancel'));
    await tester.pump();
    expect(tester.takeException(), isNull);

    // The chunk that ends it, and the dialog goes with nothing kept. Writing
    // and deleting the file is real I/O, which only runs outside the test's
    // own clock, so the two are taken in turns.
    body.add([4, 5, 6]);
    await body.close();
    for (var i = 0; i < 5; i++) {
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Cancel'), findsNothing);
    expect(downloads.listSync(), isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
