import 'dart:convert';

import 'package:file_picker/file_picker.dart' show FilePicker;
import 'package:flutter/material.dart';

import '../data/host_repository.dart';
import '../data/known_host_store.dart';
import '../models/host_profile.dart';
import 'toast.dart';
import 'tui.dart';

/// The most a `known_hosts` file the user picks may weigh.
const maxKnownHostsFileBytes = 2 * 1024 * 1024;

/// The host keys the user has trusted, each with the saved hosts that use it,
/// and a way to forget one.
///
/// A key is pinned when the user trusts it while connecting, when its
/// fingerprint is the one the server actually offered, or when they import
/// their own `~/.ssh/known_hosts` (pasted or picked): that is the user's word
/// for those keys, and an import never replaces a key already pinned.
/// Forgetting one only makes the next connection ask again.
class KnownHostsPage extends StatefulWidget {
  const KnownHostsPage({super.key, required this.repository});

  /// Read for the names of the saved hosts behind each key, nothing more.
  final HostRepository repository;

  @override
  State<KnownHostsPage> createState() => _KnownHostsPageState();
}

class _KnownHostsPageState extends State<KnownHostsPage> {
  final _store = KnownHostStore();
  List<KnownHost>? _pins;
  List<HostProfile> _hosts = const [];

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final pins = await _store.pins();
    final hosts = await widget.repository.load();
    if (!mounted) return;
    setState(() {
      _pins = pins;
      _hosts = hosts;
    });
  }

  Future<void> _forget(KnownHost pin) async {
    final confirmed = await showTuiConfirmDialog(
      context,
      title: 'known host',
      message: 'Forget this key?',
      detail:
          'The next connection to ${_address(pin)} asks you to trust it '
          'again.',
      confirmLabel: 'Forget',
      cancelLabel: 'Cancel',
    );

    if (!confirmed) return;
    await _store.forget(pin.host, pin.port, keyType: pin.keyType);
    await _reload();
  }

  /// Pins the keys of a `known_hosts` file the user pastes or picks.
  Future<void> _import() async {
    final text = await showDialog<String>(
      context: context,
      builder: (_) => const _ImportDialog(),
    );
    if (text == null || text.trim().isEmpty || !mounted) return;
    final result = await _store.importKnownHosts(text);
    await _reload();
    if (!mounted) return;
    final left = [
      if (result.hashed > 0)
        '${result.hashed} hashed host${result.hashed == 1 ? '' : 's'} (a '
            'hash cannot be turned back into a name)',
      if (result.skipped > 0)
        '${result.skipped} wildcard, marker or unusable '
            'entr${result.skipped == 1 ? 'y' : 'ies'}',
    ];
    await showDialog<void>(
      context: context,
      builder: (context) => TuiDialog(
        title: 'imported',
        actions: [
          TuiButton(label: 'Done', onPressed: () => Navigator.pop(context)),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${result.added} key${result.added == 1 ? '' : 's'} pinned'
              '${result.unchanged > 0 ? ', ${result.unchanged} already pinned' : ''}.',
            ),
            if (left.isNotEmpty) Text('Left out: ${left.join('; ')}.'),
            if (result.conflicts.isNotEmpty)
              Text(
                'Not replaced, a different key is pinned: '
                '${result.conflicts.join(', ')}. Forget the pinned one first '
                'if the file is right.',
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: TuiAppBar(
        title: const Text('Known hosts'),
        actions: [
          IconButton(
            tooltip: 'Import known_hosts',
            onPressed: _import,
            icon: const Icon(Icons.file_download_outlined),
          ),
        ],
      ),
      body: switch (_pins) {
        null => const Center(child: TuiSpinner()),
        // TODO(termul): empty state, until termul has one.
        [] => Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.fingerprint,
                  size: 48,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                const SizedBox(height: 16),
                Text('Nothing trusted yet', style: theme.textTheme.titleMedium),
                const SizedBox(height: 8),
                Text(
                  'When you trust a server\'s fingerprint on first connect, '
                  'it\'s kept here. Jeansh warns you if that key ever changes.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
        final pins => ListView.separated(
          padding: const EdgeInsets.only(bottom: 24),
          itemCount: pins.length,
          separatorBuilder: (_, _) => const Divider(height: 1),
          itemBuilder: (context, index) {
            final pin = pins[index];
            final names = [
              for (final host in _hosts)
                // Either address: a key trusted over the alternative one is
                // pinned under it, and still belongs to this saved host.
                if (host.addresses.contains(pin.host) && host.port == pin.port)
                  host.displayName,
            ];
            return ListTile(
              title: Text(_address(pin)),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (names.isNotEmpty) Text(names.join(', ')),
                  if (pin.keyType != KnownHostStore.legacyType)
                    Text(pin.keyType),
                  // As the trust prompt shows it, to hold the two side by side.
                  SelectableText(
                    pin.fingerprint,
                    style: TextStyle(
                      fontFamily: TermulFonts.mono,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
              trailing: IconButton(
                tooltip: 'Forget',
                onPressed: () => _forget(pin),
                icon: const Icon(Icons.delete_outline),
              ),
            );
          },
        ),
      },
    );
  }
}

/// What to import: a pasted `known_hosts`, or the file the user picks, put in
/// the box to be read before it is pinned.
class _ImportDialog extends StatefulWidget {
  const _ImportDialog();

  @override
  State<_ImportDialog> createState() => _ImportDialogState();
}

class _ImportDialogState extends State<_ImportDialog> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _choose() async {
    final file = await FilePicker.pickFile();
    if (file == null) return;
    try {
      // Sized before it is read, so no large file lands in memory.
      if (await file.length() > maxKnownHostsFileBytes) {
        if (mounted) {
          showToast(
            context,
            'That file is too big for a known_hosts',
            type: TuiToastType.warning,
          );
        }
        return;
      }
      final text = utf8.decode(await file.readAsBytes(), allowMalformed: true);
      if (mounted) _text.text = text;
    } on Exception {
      if (mounted) {
        showToast(
          context,
          "Couldn't read that file",
          type: TuiToastType.warning,
        );
      }
    } finally {
      await FilePicker.clearTemporaryFiles();
    }
  }

  @override
  Widget build(BuildContext context) {
    return TuiDialog(
      title: 'import known_hosts',
      actions: [
        TuiButton(
          label: 'Cancel',
          logName: 'Cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        TuiButton(
          label: 'Choose file',
          logName: 'Choose file',
          variant: TuiButtonVariant.ghost,
          onPressed: _choose,
        ),
        TuiButton(
          label: 'Import',
          onPressed: () => Navigator.of(context).pop(_text.text),
        ),
      ],
      child: TuiField(
        label: 'known_hosts',
        controller: _text,
        autofocus: true,
        minLines: 4,
        maxLines: 8,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
        helper:
            'Paste ~/.ssh/known_hosts, or choose the file. Hashed hosts are '
            'left out; a key already pinned is never replaced.',
      ),
    );
  }
}

/// The host, and its port when it is not SSH's own. An IPv6 host is
/// bracketed as OpenSSH writes it, or `fe80::1:2222` would read as one
/// address.
String _address(KnownHost pin) => pin.port == 22
    ? pin.host
    : pin.host.contains(':')
    ? '[${pin.host}]:${pin.port}'
    : '${pin.host}:${pin.port}';
