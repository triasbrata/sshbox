import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart' show FilePicker;
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/ssh_keygen.dart';
import '../platform.dart';
import 'host_edit_page.dart' show SecretField;
import 'toast.dart';
import 'tui.dart';

/// What the generator hands back: the key, and the passphrase it is locked
/// with, which is stored beside it as an imported key's is.
class KeyGeneratorResult {
  const KeyGeneratorResult(this.key, this.passphrase);
  final GeneratedKey key;
  final String passphrase;
}

/// Swapped by tests for a call that makes the key on this isolate.
@visibleForTesting
Future<GeneratedKey> Function(
  KeyAlgorithm algorithm, {
  String? passphrase,
  String comment,
})
keyMaker = generateKey;

/// Asks which kind of key to make, a comment and an optional passphrase, and
/// makes it. Null when the user cancels.
Future<KeyGeneratorResult?> showKeyGenerator(
  BuildContext context, {
  String comment = '',
}) => showDialog<KeyGeneratorResult>(
  context: context,
  barrierDismissible: false,
  barrierColor: TermulThemeData.of(context).palette.text
      .withValues(alpha: 0.35),
  builder: (_) => _KeyGeneratorDialog(comment: comment),
);

class _KeyGeneratorDialog extends StatefulWidget {
  const _KeyGeneratorDialog({required this.comment});
  final String comment;

  @override
  State<_KeyGeneratorDialog> createState() => _KeyGeneratorDialogState();
}

class _KeyGeneratorDialogState extends State<_KeyGeneratorDialog> {
  late final TextEditingController _comment;
  final _passphrase = TextEditingController();
  final _again = TextEditingController();
  var _algorithm = KeyAlgorithm.ed25519;
  var _working = false;
  String? _problem;

  @override
  void initState() {
    super.initState();
    _comment = TextEditingController(text: widget.comment);
    _passphrase.addListener(_changed);
    _again.addListener(_changed);
  }

  void _changed() => setState(() => _problem = null);

  @override
  void dispose() {
    _comment.dispose();
    _passphrase.dispose();
    _again.dispose();
    super.dispose();
  }

  Future<void> _make() async {
    if (_passphrase.text != _again.text) {
      setState(() => _problem = 'The two passphrases differ');
      return;
    }
    try {
      cleanKeyComment(_comment.text);
    } on FormatException catch (error) {
      setState(() => _problem = error.message);
      return;
    }
    setState(() {
      _working = true;
      _problem = null;
    });
    try {
      final key = await keyMaker(
        _algorithm,
        passphrase: _passphrase.text,
        comment: _comment.text,
      );
      if (mounted) {
        Navigator.of(context).pop(KeyGeneratorResult(key, _passphrase.text));
      }
    } on Object {
      if (mounted) {
        setState(() {
          _working = false;
          _problem = 'The key could not be made. Try again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return TuiDialog(
      title: 'Generate SSH key',
      maxWidth: 460,
      actions: [
        TuiButton(
          label: 'Cancel',
          logName: 'Cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: _working ? null : () => Navigator.of(context).pop(),
        ),
        TuiButton(
          label: _working ? 'Generating…' : 'Generate',
          logName: 'Generate key',
          prefix: '▸',
          onPressed: _working ? null : _make,
        ),
      ],
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TuiSelect<KeyAlgorithm>(
              options: [for (final a in KeyAlgorithm.values) (a, a.label)],
              value: _algorithm,
              onChanged: _working
                  ? null
                  : (value) => setState(() => _algorithm = value),
            ),
            const SizedBox(height: 8),
            TuiText(_algorithm.hint, tone: TuiTextTone.dim, size: 11),
            const SizedBox(height: 16),
            TuiField(
              label: 'Comment',
              controller: _comment,
              hint: 'me@laptop',
              helper: 'Optional. Shown after the key on the host.',
              autocorrect: false,
              enabled: !_working,
            ),
            const SizedBox(height: 16),
            SecretField(
              controller: _passphrase,
              label: 'Passphrase',
              what: 'passphrase',
              helper:
                  'Optional. Locks the private key; you will need it each '
                  'time it signs in.',
            ),
            const SizedBox(height: 16),
            SecretField(
              controller: _again,
              label: 'Passphrase again',
              what: 'passphrase',
            ),
            if (_problem != null) ...[
              const SizedBox(height: 12),
              Semantics(
                liveRegion: true,
                child: TuiText(_problem!, tone: TuiTextTone.accent, size: 12),
              ),
            ],
            if (_working) ...[
              const SizedBox(height: 12),
              const TuiText(
                'RSA keys take up to a minute.',
                tone: TuiTextTone.dim,
                size: 11,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// A saved host that has a private key of its own, to be picked from.
typedef KeyHostChoice = ({String hostId, String name, String detail});

/// Asks which host's key to use, or null if cancelled.
Future<String?> showKeyHostPicker(
  BuildContext context,
  List<KeyHostChoice> choices,
) => showDialog<String>(
  context: context,
  barrierColor: TermulThemeData.of(context).palette.text
      .withValues(alpha: 0.35),
  builder: (ctx) => TuiDialog(
    title: 'Use the key of another host',
    maxWidth: 420,
    actions: [
      TuiButton(
        label: 'Cancel',
        logName: 'Cancel',
        variant: TuiButtonVariant.ghost,
        onPressed: () => Navigator.of(ctx).pop(),
      ),
    ],
    child: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const TuiText(
            'The key is copied to this host; each host keeps its own copy.',
            tone: TuiTextTone.dim,
            size: 11,
          ),
          const SizedBox(height: 12),
          for (final choice in choices) ...[
            Align(
              alignment: Alignment.centerLeft,
              child: TuiButton(
                label: '${choice.name}  ${choice.detail}',
                logName: 'Pick a host key',
                variant: TuiButtonVariant.ghost,
                onPressed: () => Navigator.of(ctx).pop(choice.hostId),
              ),
            ),
            const SizedBox(height: 8),
          ],
        ],
      ),
    ),
  ),
);

/// Writes [text] where the user picks, as [name]. Swapped by tests.
@visibleForTesting
Future<bool> Function(String name, String text) exportText = _exportText;

Future<bool> _exportText(String name, String text) async {
  final bytes = Uint8List.fromList(utf8.encode(text));
  if (isDesktop) {
    final location = await FileSelectorPlatform.instance.getSaveLocation(
      options: SaveDialogOptions(suggestedName: name),
    );
    if (location == null) return false;
    await XFile.fromData(bytes, name: name).saveTo(location.path);
    return true;
  }
  final saved = await FilePicker.saveFile(fileName: name, bytes: bytes);
  return saved != null;
}

/// The public half of a key as the user sees it: the line, its fingerprint,
/// and what can be done with them. Nothing here is secret.
class PublicKeyPanel extends StatelessWidget {
  const PublicKeyPanel({
    super.key,
    required this.info,
    required this.fileName,
    this.onInstall,
    this.busy = false,
  });

  final PublicKeyInfo info;

  /// What Export suggests: `id_ed25519.pub`.
  final String fileName;

  /// Put the key on the connected host; null where there is no connection to
  /// do it over.
  final VoidCallback? onInstall;

  /// An install or a test is running.
  final bool busy;

  Future<void> _copy(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: info.line));
    if (context.mounted) {
      showToast(context, 'Public key copied', type: TuiToastType.success);
    }
  }

  Future<void> _export(BuildContext context) async {
    try {
      final saved = await exportText(fileName, '${info.line}\n');
      if (saved && context.mounted) {
        showToast(context, 'Public key saved', type: TuiToastType.success);
      }
    } on Object {
      if (context.mounted) {
        showToast(
          context,
          "Couldn't save the file",
          type: TuiToastType.warning,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return TuiBox(
      title: 'Public key',
      expanded: false,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectableText(
            info.line,
            key: const ValueKey('public-key-line'),
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              height: 1.4,
              color: p.text,
            ),
          ),
          const SizedBox(height: 10),
          SelectableText(
            info.fingerprint,
            key: const ValueKey('public-key-fingerprint'),
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 11,
              color: p.muted,
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              TuiButton(
                label: 'Copy public key',
                logName: 'Copy public key',
                prefix: '⧉',
                variant: TuiButtonVariant.ghost,
                onPressed: () => unawaited(_copy(context)),
              ),
              TuiButton(
                label: 'Export .pub',
                logName: 'Export public key',
                variant: TuiButtonVariant.ghost,
                onPressed: () => unawaited(_export(context)),
              ),
              if (onInstall != null)
                TuiButton(
                  label: busy ? 'Working…' : 'Install on this host',
                  logName: 'Install key on host',
                  prefix: '▸',
                  onPressed: busy ? null : onInstall,
                ),
            ],
          ),
        ],
      ),
    );
  }
}
