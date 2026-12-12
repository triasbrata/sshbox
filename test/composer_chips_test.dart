import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/chat/claude_chat.dart';
import 'package:sshbox/src/ui/composer_chips.dart';
import 'package:sshbox/src/ui/terminal_schemes.dart';
import 'package:sshbox/src/ui/tui.dart';

Widget _app(Widget child) => MaterialApp(
  theme: jeanshTheme(terminalSchemes.first.palette(Brightness.dark)),
  home: Scaffold(
    body: Align(alignment: Alignment.bottomRight, child: child),
  ),
);

QuotaWindow _window(String label, double percent, {DateTime? resets}) =>
    QuotaWindow(label: label, percent: percent, resetsAt: resets);

void main() {
  group('parsing what Claude reports', () {
    test(
      'a rate_limit_event gives each window as a percentage with its reset',
      () {
        final quota = ChatQuota.fromRateLimitEvent({
          'type': 'rate_limit_event',
          'rate_limit_info': {
            'status': 'allowed',
            'resetsAt': 1797083400,
            'rateLimitType': 'five_hour',
            'unifiedWindows': {
              'five_hour': {
                'utilization': 0.25,
                'resetsAt': 1797083400,
                'status': 'allowed',
              },
              'seven_day': {
                'utilization': 0.59,
                'resetsAt': 1797213600,
                'status': 'allowed',
              },
            },
          },
        }, asOf: DateTime.utc(2026, 12, 12))!;
        expect(quota.windows.map((w) => w.label), ['Session (5 h)', 'Weekly']);
        expect(quota.windows.map((w) => w.percent.round()), [25, 59]);
        expect(
          quota.windows.first.resetsAt!.millisecondsSinceEpoch,
          1797083400000,
        );
        expect(quota.highest, 59);
        expect(quota.reachedUntil, isNull);
      },
    );

    test('a rejected status is a limit reached, lifting at its reset', () {
      final quota = ChatQuota.fromRateLimitEvent({
        'rate_limit_info': {
          'status': 'rejected',
          'resetsAt': 1797083400,
          'unifiedWindows': {
            'five_hour': {
              'utilization': 1.0,
              'resetsAt': 1797083400,
              'status': 'rejected',
            },
            'seven_day': {
              'utilization': 0.41,
              'resetsAt': 1797213600,
              'status': 'allowed',
            },
          },
        },
      }, asOf: DateTime.utc(2026, 12, 12))!;
      expect(quota.reachedUntil!.millisecondsSinceEpoch, 1797083400000);
    });

    test('a window with no utilization is left out, never shown as 0', () {
      final quota = ChatQuota.fromRateLimitEvent({
        'rate_limit_info': {
          'unifiedWindows': {
            'five_hour': {'resetsAt': 1797083400, 'status': 'allowed'},
          },
        },
      }, asOf: DateTime.utc(2026, 12, 12));
      expect(quota, isNull);
    });

    test('permissionMode of Claude maps to the modes this app offers', () {
      expect(ChatPermission.reported('default'), ChatPermission.manual);
      expect(ChatPermission.reported('manual'), ChatPermission.manual);
      expect(
        ChatPermission.reported('acceptEdits'),
        ChatPermission.acceptEdits,
      );
      expect(ChatPermission.reported('plan'), ChatPermission.plan);
      expect(ChatPermission.reported('auto'), ChatPermission.auto);
      expect(
        ChatPermission.reported('bypassPermissions'),
        ChatPermission.bypass,
      );
      // One this app does not offer is not made into another.
      expect(ChatPermission.reported('dontAsk'), isNull);
      expect(ChatPermission.reported(null), isNull);
    });

    test('Shift+Tab goes through four modes and never into Bypass', () {
      expect(nextMode(ChatPermission.manual), ChatPermission.acceptEdits);
      expect(nextMode(ChatPermission.acceptEdits), ChatPermission.plan);
      expect(nextMode(ChatPermission.plan), ChatPermission.auto);
      expect(nextMode(ChatPermission.auto), ChatPermission.manual);
      expect(nextMode(ChatPermission.bypass), ChatPermission.manual);
    });

    test(
      'a reset is said as 50m, 2h 5m and 3d 6h, and not once it is past',
      () {
        final now = DateTime.utc(2026, 12, 12, 10);
        expect(resetsIn(now.add(const Duration(minutes: 50)), now), '50m');
        expect(resetsIn(now.add(const Duration(minutes: 125)), now), '2h 5m');
        expect(resetsIn(now.add(const Duration(hours: 78)), now), '3d 6h');
        expect(resetsIn(now.add(const Duration(seconds: 5)), now), '1m');
        expect(resetsIn(now.subtract(const Duration(minutes: 1)), now), isNull);
      },
    );

    test('effort is shortened for the chip', () {
      expect(ComposerInfo.shortEffort('medium'), 'med');
      expect(ComposerInfo.shortEffort('xhigh'), 'xhigh');
    });
  });

  group('the info chip', () {
    Widget chip(ComposerInfo info, {VoidCallback? onCompact}) => _app(
      InfoChip(
        listenable: ValueNotifier(0),
        info: () => info,
        onPickModel: (_) {},
        onPickEffort: (_) {},
        onCompact: onCompact,
      ),
    );

    testWidgets(
      'reads model · effort · context %, and nothing it was not told',
      (tester) async {
        await tester.pumpWidget(
          chip(
            const ComposerInfo(
              modelName: 'Opus 5.5',
              effort: 'medium',
              contextTokens: 56200,
              contextWindow: 200000,
            ),
          ),
        );
        expect(find.text('Opus 5.5'), findsOneWidget);
        expect(find.text('med'), findsOneWidget);
        expect(find.text('28%'), findsOneWidget);
        expect(find.byType(ContextGauge), findsOneWidget);
        expect(find.byKey(const ValueKey('limit-dot')), findsNothing);

        // No effort and no context reported: neither is drawn, no 0%.
        await tester.pumpWidget(
          chip(const ComposerInfo(modelName: 'Opus 5.5')),
        );
        expect(find.text('med'), findsNothing);
        expect(find.byType(ContextGauge), findsNothing);
        expect(find.textContaining('%'), findsNothing);
      },
    );

    testWidgets('a dot shows from 70% of a limit, amber, and red from 90%', (
      tester,
    ) async {
      Color? dot() =>
          ((tester
                      .widget<Container>(
                        find.byKey(const ValueKey('limit-dot')),
                      )
                      .decoration!)
                  as BoxDecoration)
              .color;
      await tester.pumpWidget(
        chip(
          ComposerInfo(modelName: 'Opus 5.5', limits: [_window('Weekly', 69)]),
        ),
      );
      expect(find.byKey(const ValueKey('limit-dot')), findsNothing);

      await tester.pumpWidget(
        chip(
          ComposerInfo(
            modelName: 'Opus 5.5',
            limits: [_window('Session (5 h)', 12), _window('Weekly', 70)],
          ),
        ),
      );
      final p = TermulThemeData.of(tester.element(find.byType(InfoChip)))
          .palette;
      expect(dot(), p.yellow);

      await tester.pumpWidget(
        chip(
          ComposerInfo(
            modelName: 'Opus 5.5',
            limits: [_window('Session (5 h)', 90)],
          ),
        ),
      );
      expect(dot(), p.red);
    });

    testWidgets('the ring turns amber from 85% of the window', (tester) async {
      await tester.pumpWidget(
        chip(
          const ComposerInfo(
            modelName: 'Opus 5.5',
            contextTokens: 169000,
            contextWindow: 200000,
          ),
        ),
      );
      expect(
        tester.widget<ContextGauge>(find.byType(ContextGauge)).warn,
        false,
      );
      await tester.pumpWidget(
        chip(
          const ComposerInfo(
            modelName: 'Opus 5.5',
            contextTokens: 170000,
            contextWindow: 200000,
          ),
        ),
      );
      expect(tester.widget<ContextGauge>(find.byType(ContextGauge)).warn, true);
    });

    testWidgets('a click opens the details: only what was reported, the reset '
        'in red from 90%, and Compact now', (tester) async {
      tester.view
        ..physicalSize = const Size(1280, 720)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      var compacted = 0;
      final now = chatNow();
      await tester.pumpWidget(
        chip(
          ComposerInfo(
            modelId: 'claude-opus-5-5',
            modelName: 'Opus 5.5',
            effort: 'medium',
            contextTokens: 56200,
            contextWindow: 200000,
            tokensIn: 48100,
            tokensOut: 8100,
            costUsd: 0.42,
            running: '2 sessions on dev-box',
            canCompact: true,
            limits: [
              _window(
                'Session (5 h)',
                90,
                resets: now.add(const Duration(minutes: 50, seconds: 30)),
              ),
              _window(
                'Weekly',
                12,
                resets: now.add(const Duration(days: 3, hours: 6, minutes: 5)),
              ),
            ],
          ),
          onCompact: () => compacted++,
        ),
      );
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pumpAndSettle();
      expect(find.text('claude-opus-5-5'), findsOneWidget);
      expect(find.text('56k of 200k'), findsOneWidget);
      expect(find.text('↑ 48k in'), findsOneWidget);
      expect(find.text('↓ 8.1k out'), findsOneWidget);
      expect(find.text('5-hour limit'), findsOneWidget);
      expect(find.text('Weekly limit'), findsOneWidget);
      expect(find.text('resets in 50m'), findsOneWidget);
      expect(find.text('resets in 3d 6h'), findsOneWidget);
      expect(find.text(r'$0.42'), findsOneWidget);
      expect(find.text('2 sessions on dev-box'), findsOneWidget);
      final p = TermulThemeData.of(tester.element(find.byType(InfoChip)))
          .palette;
      expect(
        tester.widget<Text>(find.text('resets in 50m').last).style!.color,
        p.red,
      );
      expect(
        tester.widget<Text>(find.text('resets in 3d 6h').last).style!.color,
        isNot(p.red),
      );
      await tester.tap(find.text('COMPACT NOW'));
      await tester.pumpAndSettle();
      expect(compacted, 1);
    });

    testWidgets('a figure Claude did not report has no row at all', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(1280, 720)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(chip(const ComposerInfo(modelName: 'Opus 5.5')));
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pumpAndSettle();
      expect(find.text('Model'), findsOneWidget);
      for (final row in [
        'Effort',
        'Context',
        'Tokens',
        '5-hour limit',
        'Weekly limit',
        'Session cost',
        'Running',
      ]) {
        expect(find.text(row), findsNothing, reason: row);
      }
      expect(find.text('COMPACT NOW'), findsNothing);
    });

    testWidgets('on a phone the details are a bottom sheet', (tester) async {
      tester.view
        ..physicalSize = const Size(390, 700)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        chip(
          const ComposerInfo(
            modelName: 'Opus 5.5',
            effort: 'medium',
            contextTokens: 56200,
            contextWindow: 200000,
          ),
        ),
      );
      // A phone drops the version: Opus, not Opus 5.5.
      expect(find.text('Opus'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.text('Context'), findsOneWidget);
    });

    testWidgets('the model picker checks the one in use and says 1M context '
        'only where Claude reported that window', (tester) async {
      tester.view
        ..physicalSize = const Size(1280, 720)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      String? picked;
      await tester.pumpWidget(
        _app(
          InfoChip(
            listenable: ValueNotifier(0),
            info: () => const ComposerInfo(
              modelId: 'claude-opus-5-5',
              modelName: 'Opus 5.5',
              contextTokens: 1000,
              contextWindow: 1000000,
              canPickModel: true,
            ),
            onPickModel: (alias) => picked = alias,
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('detail-Model')));
      await tester.pumpAndSettle();
      expect(find.text('Opus 5.5'), findsNWidgets(2));
      for (final name in ['Sonnet', 'Haiku', 'Fable']) {
        expect(find.text(name), findsOneWidget, reason: name);
      }
      expect(find.text('1M context'), findsOneWidget);
      expect(find.byIcon(Icons.check), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('choice-haiku')));
      await tester.pumpAndSettle();
      expect(picked, 'haiku');
    });

    testWidgets('the effort picker lists the five levels and warns on the '
        'high ones', (tester) async {
      tester.view
        ..physicalSize = const Size(1280, 720)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      String? picked;
      await tester.pumpWidget(
        _app(
          InfoChip(
            listenable: ValueNotifier(0),
            info: () => const ComposerInfo(
              modelName: 'Opus 5.5',
              effort: 'medium',
              canPickEffort: true,
            ),
            onPickEffort: (level) => picked = level,
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('detail-Effort')));
      await tester.pumpAndSettle();
      for (final level in ChatEffort.levels) {
        expect(find.byKey(ValueKey('choice-$level')), findsOneWidget);
      }
      expect(find.text('slower · more tokens'), findsNWidgets(2));
      expect(find.text('slowest · most tokens'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('choice-xhigh')));
      await tester.pumpAndSettle();
      expect(picked, 'xhigh');
    });
  });

  group('the mode chip', () {
    testWidgets('shows the mode, tooltip says Shift+Tab, and Bypass is red', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(ModeChip(mode: ChatPermission.acceptEdits, onPick: (_) {})),
      );
      expect(find.text('Accept edits'), findsOneWidget);
      expect(find.byIcon(Icons.edit_outlined), findsOneWidget);
      expect(
        tester.widget<TuiTooltip>(find.byType(TuiTooltip)).message,
        'Shift+Tab to change',
      );
      final p = TermulThemeData.of(tester.element(find.byType(ModeChip)))
          .palette;
      await tester.pumpWidget(
        _app(ModeChip(mode: ChatPermission.bypass, onPick: (_) {})),
      );
      expect(tester.widget<Text>(find.text('Bypass')).style!.color, p.red);
    });

    testWidgets('the picker lists the five modes, Manual marked default, and '
        'gives the pick back', (tester) async {
      tester.view
        ..physicalSize = const Size(1280, 720)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      ChatPermission? picked;
      await tester.pumpWidget(
        _app(
          ModeChip(
            mode: ChatPermission.manual,
            onPick: (mode) => picked = mode,
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('mode-chip')));
      await tester.pumpAndSettle();
      for (final mode in composerModes) {
        expect(find.byKey(ValueKey('choice-${mode.name}')), findsOneWidget);
      }
      expect(find.text('default'), findsOneWidget);
      expect(find.byIcon(Icons.check), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('choice-plan')));
      await tester.pumpAndSettle();
      expect(picked, ChatPermission.plan);
    });

    testWidgets('a mode that cannot be changed opens nothing', (tester) async {
      await tester.pumpWidget(
        _app(
          ModeChip(
            mode: ChatPermission.plan,
            enabled: false,
            disabledHint: 'Read-only.',
            onPick: (_) => fail('picked'),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('mode-chip')));
      await tester.pumpAndSettle();
      expect(find.text('Auto'), findsNothing);
    });
  });

  group('the context bar', () {
    testWidgets('says how full it is and Compact does what it is given', (
      tester,
    ) async {
      var n = 0;
      await tester.pumpWidget(
        _app(ContextFullBar(percent: 85, onCompact: () => n++)),
      );
      expect(
        find.text('Context 85% full · Compact frees space'),
        findsOneWidget,
      );
      await tester.tap(find.text('COMPACT'));
      expect(n, 1);
    });
  });
}
