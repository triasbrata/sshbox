import 'package:flutter/material.dart';

import '../db/safety/safety_gate.dart';
import 'termul/components.dart';
import 'termul/termul_theme.dart';

/// Below this width a confirmation takes the whole screen.
const _phoneWidth = 600.0;

bool _phone(BuildContext c) => MediaQuery.sizeOf(c).width < _phoneWidth;

/// Shows [body] as a dialog on a wide window, as a full screen on a phone.
Future<T?> _present<T>(
  BuildContext context,
  String title,
  Widget Function(BuildContext) body,
) {
  if (!_phone(context)) {
    return showDialog<T>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => body(ctx),
    );
  }
  return Navigator.of(context, rootNavigator: true).push<T>(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (ctx) {
        final p = TermulThemeData.of(ctx).palette;
        return Scaffold(
          backgroundColor: p.panel,
          body: SafeArea(child: body(ctx)),
        );
      },
    ),
  );
}

/// Shell of one safety dialog: [TuiDialog] on a wide window, a full-screen
/// column on a phone.
class _Shell extends StatelessWidget {
  const _Shell({
    required this.title,
    required this.child,
    required this.actions,
  });

  final String title;
  final Widget child;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    if (!_phone(context)) {
      return TuiDialog(
        title: title,
        maxWidth: 520,
        actions: actions,
        child: SingleChildScrollView(child: child),
      );
    }
    final p = TermulThemeData.of(context).palette;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              title.toUpperCase(),
              style: Theme.of(context).textTheme.labelSmall!
                  .copyWith(color: p.accent, letterSpacing: 0.4),
            ),
          ),
          const SizedBox(height: 12),
          Expanded(child: SingleChildScrollView(child: child)),
          const SizedBox(height: 12),
          OverflowBar(
            alignment: MainAxisAlignment.spaceBetween,
            spacing: 8,
            overflowSpacing: 8,
            children: [
              actions.first,
              if (actions.length > 1)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final a in actions.skip(1))
                      Padding(
                        padding: const EdgeInsets.only(left: 8),
                        child: a,
                      ),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CommandBox extends StatelessWidget {
  const _CommandBox(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return Container(
      width: double.infinity,
      constraints: const BoxConstraints(maxHeight: 180),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: p.surface,
        border: Border.all(color: p.border),
      ),
      child: SingleChildScrollView(
        child: SelectableText(
          text,
          style: TextStyle(
            fontFamily: TermulFonts.mono,
            fontSize: 12.5,
            color: p.text,
          ),
        ),
      ),
    );
  }
}

class _EnvBadge extends StatelessWidget {
  const _EnvBadge(this.env, this.name);
  final DbEnvironment env;
  final String name;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return Row(
      children: [
        if (env != DbEnvironment.none) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            color: env.color,
            child: Text(
              env.label.toUpperCase(),
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          const SizedBox(width: 8),
        ],
        Flexible(
          child: Text(name, style: TextStyle(color: p.muted, fontSize: 12)),
        ),
      ],
    );
  }
}

/// The confirmation of a batch of commands: the exact text, how many rows,
/// what a destructive command takes, the names to type, and "Trust".
class GateConfirmView extends StatefulWidget {
  const GateConfirmView({super.key, required this.request, required this.done});

  final GateRequest request;
  final ValueChanged<GateAnswer> done;

  @override
  State<GateConfirmView> createState() => _GateConfirmViewState();
}

class _GateConfirmViewState extends State<GateConfirmView> {
  late final List<TextEditingController> _typed = [
    for (final _ in widget.request.typedTargets) TextEditingController(),
  ];
  bool _trust = false;
  TrustScope _scope = TrustScope.session;

  GateRequest get r => widget.request;

  @override
  void dispose() {
    for (final c in _typed) {
      c.dispose();
    }
    super.dispose();
  }

  bool get _namesOk {
    for (var i = 0; i < r.typedTargets.length; i++) {
      if (!r.typedTargets[i].matches(_typed[i].text)) return false;
    }
    return true;
  }

  String get _title => r.destructive
      ? 'Destructive command'
      : r.risk.isWrite
      ? 'Confirm change'
      : 'Confirm query';

  String _scopeLabel(TrustScope s) => s == TrustScope.session
      ? 'for this session'
      : 'always for this connection';

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final rows = r.affectedRows;
    final targets = r.destructiveTargets;
    final kinds = r.trustKinds;
    return _Shell(
      title: _title,
      actions: [
        TuiButton(
          label: 'cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: () => widget.done(GateAnswer.cancel),
        ),
        TuiButton(
          label: r.destructive ? 'run it' : 'send',
          variant: r.destructive
              ? TuiButtonVariant.danger
              : TuiButtonVariant.primary,
          onPressed: _namesOk
              ? () => widget.done(
                  GateAnswer(
                    confirmed: true,
                    typed: [for (final c in _typed) c.text],
                    trust: _trust && kinds.isNotEmpty ? _scope : null,
                  ),
                )
              : null,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _EnvBadge(r.env, r.connectionName),
          const SizedBox(height: 10),
          for (final c in r.commands) _CommandBox(c.command.text),
          if (rows != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '$rows ${rows == 1 ? 'row' : 'rows'} affected',
                style: TextStyle(color: p.muted, fontSize: 12),
              ),
            ),
          if (targets.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final t in targets)
              Text(
                '${t.what}: ${t.name}',
                style: TextStyle(
                  color: p.red,
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                ),
              ),
            if (r.typedTargets.isEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'This cannot be undone.',
                  style: TextStyle(color: p.muted, fontSize: 12),
                ),
              ),
          ],
          for (var i = 0; i < r.typedTargets.length; i++)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: TuiField(
                label: 'Type ${r.typedTargets[i].name} to confirm',
                controller: _typed[i],
                autofocus: i == 0,
                autocorrect: false,
                enableSuggestions: false,
                onChanged: (_) => setState(() {}),
              ),
            ),
          if (r.auth)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                'Your device will ask to confirm next.',
                style: TextStyle(color: p.muted, fontSize: 12),
              ),
            ),
          if (kinds.isNotEmpty) ...[
            const SizedBox(height: 12),
            TuiCheckbox(
              value: _trust,
              label:
                  'Trust ${kinds.map((k) => k == TrustKind.data ? 'data changes' : 'structure changes').join(' and ')}, do not ask again',
              onChanged: (v) => setState(() => _trust = v ?? false),
            ),
            if (_trust)
              for (final s in TrustScope.values)
                if (r.trustScopes.contains(s))
                  Padding(
                    padding: const EdgeInsets.only(left: 24, top: 4),
                    child: TuiCheckbox(
                      value: _scope == s,
                      label: _scopeLabel(s),
                      onChanged: (_) => setState(() => _scope = s),
                    ),
                  ),
            if (r.env.isProduction)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'Production connections can be trusted for the session only.',
                  style: TextStyle(color: p.dim, fontSize: 11),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _AllowWritesView extends StatelessWidget {
  const _AllowWritesView({required this.block, required this.done});
  final ReadOnlyBlock block;
  final ValueChanged<bool> done;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return _Shell(
      title: 'Read-only',
      actions: [
        TuiButton(
          label: 'keep read-only',
          variant: TuiButtonVariant.ghost,
          onPressed: () => done(false),
        ),
        TuiButton(
          label: 'allow writes',
          variant: TuiButtonVariant.danger,
          onPressed: () => done(true),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${block.connectionName} is read-only, so this was not sent.',
            style: TextStyle(color: p.text, fontSize: 14),
          ),
          const SizedBox(height: 10),
          for (final c in block.commands.where((c) => c.verdict.risk.isWrite))
            _CommandBox(c.command.text),
          const SizedBox(height: 6),
          Text(
            'Allowing writes asks your device to confirm, and lasts until this '
            'tab closes.',
            style: TextStyle(color: p.muted, fontSize: 12),
          ),
        ],
      ),
    );
  }
}

class _TypedView extends StatefulWidget {
  const _TypedView({
    required this.expected,
    required this.reason,
    required this.done,
  });
  final String expected;
  final String reason;
  final ValueChanged<bool> done;

  @override
  State<_TypedView> createState() => _TypedViewState();
}

class _TypedViewState extends State<_TypedView> {
  final _c = TextEditingController();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final ok = _c.text.trim() == widget.expected;
    return _Shell(
      title: 'Confirm',
      actions: [
        TuiButton(
          label: 'cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: () => widget.done(false),
        ),
        TuiButton(
          label: 'confirm',
          onPressed: ok ? () => widget.done(true) : null,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${widget.reason}. No fingerprint or face is available, so type '
            'the connection name instead.',
            style: TextStyle(color: p.muted, fontSize: 12),
          ),
          const SizedBox(height: 12),
          TuiField(
            label: 'Type ${widget.expected}',
            controller: _c,
            autofocus: true,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (_) => setState(() {}),
          ),
        ],
      ),
    );
  }
}

/// The dialogs the gate asks through. [context] gives the context to show
/// them over, read at each ask so it follows the tab.
class DialogGatePrompter implements GatePrompter {
  DialogGatePrompter(this.context);

  final BuildContext Function() context;

  BuildContext? _ctx() {
    final c = context();
    return c.mounted ? c : null;
  }

  @override
  Future<GateAnswer> confirm(GateRequest request) async {
    final c = _ctx();
    if (c == null) return GateAnswer.cancel;
    final answer = await _present<GateAnswer>(
      c,
      'confirm',
      (ctx) => GateConfirmView(
        request: request,
        done: (a) => Navigator.of(ctx).pop(a),
      ),
    );
    return answer ?? GateAnswer.cancel;
  }

  @override
  Future<bool> offerEnableWrites(ReadOnlyBlock block) async {
    final c = _ctx();
    if (c == null) return false;
    return await _present<bool>(
          c,
          'read-only',
          (ctx) => _AllowWritesView(
            block: block,
            done: (v) => Navigator.of(ctx).pop(v),
          ),
        ) ??
        false;
  }

  @override
  Future<bool> typedConfirmation(String expected, String reason) async {
    final c = _ctx();
    if (c == null) return false;
    return await _present<bool>(
          c,
          'confirm',
          (ctx) => _TypedView(
            expected: expected,
            reason: reason,
            done: (v) => Navigator.of(ctx).pop(v),
          ),
        ) ??
        false;
  }
}
