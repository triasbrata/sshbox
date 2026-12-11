// ignore_for_file: sort_child_properties_last

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../data/known_host_store.dart';
import '../files/file_browser.dart' show formatBytes;
import '../models/host_profile.dart';
import '../session/local_transport.dart';
import '../session/session_manager.dart';
import '../telemetry/app_log.dart';
import '../ui/termul/components.dart';
import '../ui/toast.dart';
import 'agent_install.dart';

/// [AgentRemote] over a live session: commands on an exec channel beside the
/// shell, files over the session's SFTP.
class LiveAgentRemote implements AgentRemote {
  LiveAgentRemote(this.session);
  final LiveSession session;

  @override
  Future<String> exec(
    String command, {
    String stdin = '',
    Duration timeout = const Duration(seconds: 150),
  }) async {
    final channel = await session.openChannel(command);
    final output = StringBuffer();
    final done = Completer<void>();
    void finish([Object? _]) {
      if (!done.isCompleted) done.complete();
    }

    final sub = channel.output.listen(
      (bytes) => output.write(utf8.decode(bytes, allowMalformed: true)),
      onDone: finish,
      onError: finish,
    );
    try {
      if (stdin.isNotEmpty) {
        channel.write(Uint8List.fromList(utf8.encode(stdin)));
      }
      await done.future.timeout(timeout);
    } on TimeoutException {
      throw const AgentInstallException('The host did not answer in time.');
    } finally {
      unawaited(sub.cancel());
      channel.close();
    }
    return output.toString();
  }

  @override
  Future<String> home() => session.fileBrowser.resolveHome();

  @override
  Future<void> upload(String localPath, String remotePath) =>
      session.fileBrowser.upload(localPath, remotePath);
}

/// Replaced by tests, which have no known-hosts store.
@visibleForTesting
Future<List<KnownHost>> Function(HostProfile host)? agentPinsFor;

Future<String?> _trustKey(HostProfile host) async {
  final pins = await (agentPinsFor ?? KnownHostStore().pinsFor)(host);
  return agentTrustKey(
    username: host.username,
    address: host.host,
    port: host.port,
    fingerprints: [for (final p in pins) p.fingerprint],
  );
}

/// Makes sure jeansh-agent is on [session]'s host, for Chat and Agent mode:
/// finds what is there, asks once before the first install, installs, and
/// updates a stale one with only a notice. Never throws; says why in
/// [AgentInstall.message].
///
/// [release], [installer] and [consent] are only for tests.
Future<AgentInstall> ensureAgent(
  LiveSession session, {
  required BuildContext ctx,
  @visibleForTesting AgentRelease? release,
  @visibleForTesting AgentInstaller? installer,
  @visibleForTesting AgentConsent? consent,
}) async {
  final store = consent ?? agentConsent;
  final host = session.host;
  if (isLocalHostId(host.id)) {
    return const AgentInstall.failed(
      'jeansh-agent is installed on servers over SSH, not on this computer.',
    );
  }
  final rel = release ?? currentAgentRelease();
  if (rel == null) {
    return const AgentInstall.failed(
      'This build has no release version to match jeansh-agent to.',
    );
  }
  final worker =
      installer ??
      AgentInstaller(remote: LiveAgentRemote(session), release: rel);
  try {
    final seen = await worker.inspect();
    final key = await _trustKey(host);
    final action = decideAgentAction(
      installed: seen.installed,
      wanted: rel.version,
      consented: key != null && store.accepted(key),
    );
    appLog.add('agent install: ${action.name}');
    switch (action) {
      case AgentAction.none:
        await store.record(host.id, seen.installed);
        return AgentInstall.installed(
          path: await _path(worker),
          version: seen.installed!,
        );
      case AgentAction.ask:
        if (key != null && store.declinedThisRun(key)) {
          return const AgentInstall.declined();
        }
        if (!ctx.mounted) return const AgentInstall.declined();
        final size = await worker.sizeOf(seen.target);
        if (!ctx.mounted) return const AgentInstall.declined();
        final yes = await askAgentInstall(
          ctx,
          hostName: host.displayName,
          target: seen.target,
          size: size,
        );
        if (yes != true) {
          if (key != null) store.decline(key);
          return const AgentInstall.declined();
        }
        if (key != null) await store.accept(key);
        await worker.install(seen.target);
      case AgentAction.install:
        await worker.install(seen.target);
      case AgentAction.update:
        await worker.install(seen.target);
    }
    final now = await worker.installedVersion();
    if (now == null) {
      return const AgentInstall.failed(
        'It was installed, but the host will not run it.',
      );
    }
    await store.record(host.id, now);
    if (action == AgentAction.update && ctx.mounted) {
      showToast(
        ctx,
        'jeansh-agent updated to $now on ${host.displayName}',
        logAs: 'agent updated',
      );
    }
    return AgentInstall.installed(
      path: await _path(worker),
      version: now,
      updated: action == AgentAction.update,
    );
  } on AgentInstallException catch (error) {
    appLog.add('agent install: failed');
    return AgentInstall.failed(error.message);
  } catch (_) {
    appLog.add('agent install: failed');
    return const AgentInstall.failed('Could not reach the host to install it.');
  }
}

Future<String> _path(AgentInstaller worker) async =>
    '${await worker.remote.home()}/.local/share/jeansh/jeansh-agent';

/// The question before the first install on a host: true to install.
Future<bool?> askAgentInstall(
  BuildContext context, {
  required String hostName,
  required AgentTarget target,
  required int? size,
}) => showDialog<bool>(
  context: context,
  barrierDismissible: false,
  builder: (ctx) => TuiDialog(
    title: 'Install jeansh-agent on $hostName?',
    maxWidth: 440,
    child: Text(
      'Chat and Agent mode keep Claude Code running on the server with a '
      'small helper, jeansh-agent.\n\n'
      '• Download: ${target.asset}, '
      '${size == null ? 'a few MB' : formatBytes(size)}, from '
      'github.com/triasbrata/sshbox/releases, checked against its SHA-256.\n'
      '• Where: ~/.local/share/jeansh/ in your home folder, only you can '
      'run it. No sudo.\n'
      '• It stores agent state in ~/.local/state/jeansh/agents and '
      'workspaces in ~/.local/share/jeansh/workspaces.\n'
      '• Newer versions install themselves later, with a notice.\n'
      '• You can remove it from this host\'s settings.',
      style: Theme.of(ctx).textTheme.bodyMedium,
    ),
    actions: [
      TuiButton(
        label: 'Not now',
        variant: TuiButtonVariant.ghost,
        logName: 'Agent install not now',
        onPressed: () => Navigator.pop(ctx, false),
      ),
      TuiButton(
        label: 'Install',
        logName: 'Agent install',
        onPressed: () => Navigator.pop(ctx, true),
      ),
    ],
  ),
);

/// "Remove from server": confirms, with a second box for the workspaces,
/// then removes. True when it did.
Future<bool> removeAgentFromServer(
  BuildContext context,
  LiveSession session, {
  @visibleForTesting AgentInstaller? installer,
  @visibleForTesting AgentConsent? consent,
}) async {
  final store = consent ?? agentConsent;
  var workspaces = false;
  final go = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, set) => TuiDialog(
        title: 'Remove jeansh-agent?',
        maxWidth: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Agents running on ${session.host.displayName} are stopped, the '
              'program and its state are deleted.',
              style: Theme.of(ctx).textTheme.bodyMedium,
            ),
            const SizedBox(height: 12),
            TuiCheckboxRow(
              value: workspaces,
              onChanged: (v) => set(() => workspaces = v ?? false),
              child: Text(
                'Also delete saved workspaces (~/.local/share/jeansh/workspaces)',
                style: Theme.of(ctx).textTheme.bodyMedium,
              ),
            ),
          ],
        ),
        actions: [
          TuiButton(
            label: 'Cancel',
            variant: TuiButtonVariant.ghost,
            logName: 'Agent remove cancel',
            onPressed: () => Navigator.pop(ctx, false),
          ),
          TuiButton(
            label: 'Remove',
            variant: TuiButtonVariant.danger,
            logName: 'Agent remove',
            onPressed: () => Navigator.pop(ctx, true),
          ),
        ],
      ),
    ),
  );
  if (go != true) return false;
  final worker =
      installer ??
      AgentInstaller(
        remote: LiveAgentRemote(session),
        release:
            currentAgentRelease() ??
            const AgentRelease(version: '0.0.0', baseUrl: 'https://invalid/'),
      );
  try {
    await worker.remove(deleteWorkspaces: workspaces);
  } on AgentInstallException catch (error) {
    if (context.mounted) {
      showToast(context, error.message, type: TuiToastType.warning);
    }
    return false;
  } catch (_) {
    if (context.mounted) {
      showToast(
        context,
        'Could not reach the host to remove it.',
        type: TuiToastType.warning,
      );
    }
    return false;
  }
  await store.record(session.host.id, null);
  final key = await _trustKey(session.host);
  if (key != null) await store.forget(key);
  if (context.mounted) {
    showToast(context, 'jeansh-agent removed from ${session.host.displayName}');
  }
  return true;
}

/// The host settings' line: "jeansh-agent: installed, version X" and Remove
/// from server. Nothing at all while no agent is known to be installed there.
class AgentHostRow extends StatelessWidget {
  const AgentHostRow({
    super.key,
    required this.hostId,
    required this.session,
    @visibleForTesting this.consent,
  });

  final String hostId;

  /// The connection Remove goes over; null when there is none, which then
  /// asks the user to connect first.
  final LiveSession? session;
  final AgentConsent? consent;

  @override
  Widget build(BuildContext context) {
    final store = consent ?? agentConsent;
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final version = store.installedVersion(hostId);
        if (version == null) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'jeansh-agent: installed, version $version',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
              TuiButton(
                label: 'Remove from server',
                variant: TuiButtonVariant.ghost,
                logName: 'Agent remove from server',
                onPressed: () {
                  final live = session;
                  if (live == null || !live.isConnected) {
                    showToast(
                      context,
                      'Connect to the host first, then remove jeansh-agent.',
                      type: TuiToastType.warning,
                    );
                    return;
                  }
                  unawaited(
                    removeAgentFromServer(context, live, consent: store),
                  );
                },
              ),
            ],
          ),
        );
      },
    );
  }
}
