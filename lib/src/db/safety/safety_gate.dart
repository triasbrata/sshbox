import 'package:flutter/foundation.dart';

import '../../security/app_lock.dart';
import '../db_session.dart';
import 'audit_log.dart';
import 'classifier.dart';
import 'safety_prefs.dart';
import 'safety_settings.dart';

export 'audit_log.dart';
export 'classifier.dart';
export 'safety_settings.dart';

/// How a [SafetyGate.check] ended.
enum GateOutcome {
  allowed,

  /// A write on a read-only connection, and the user did not lift it.
  blockedReadOnly,
  cancelled,

  /// The biometric or the typed confirmation failed.
  authFailed,

  /// The object name typed was not the object's.
  nameMismatch,
}

class GateResult {
  const GateResult(this.outcome, [this.message = '']);

  static const ok = GateResult(GateOutcome.allowed);

  final GateOutcome outcome;

  /// Why it was refused, in words for a toast; empty when allowed.
  final String message;

  bool get allowed => outcome == GateOutcome.allowed;
}

/// One command with the classifier's verdict.
class GateCommand {
  const GateCommand(this.command, this.verdict);
  final PlannedCommand command;
  final CommandClass verdict;
}

/// What a confirmation dialog shows and asks. The UI builds the dialog from
/// this; the gate checks the answer.
class GateRequest {
  const GateRequest({
    required this.connectionName,
    required this.env,
    required this.level,
    required this.commands,
    required this.risk,
    required this.affectedRows,
    required this.typedTargets,
    required this.auth,
    required this.trustKinds,
    required this.trustScopes,
  });

  final String connectionName;
  final DbEnvironment env;
  final int level;

  /// The exact commands, in the order they will run.
  final List<GateCommand> commands;

  /// The worst of them.
  final CommandRisk risk;

  /// Rows the caller said it touches, summed; null when any is unknown.
  final int? affectedRows;

  /// Objects whose names the user must type; empty when none must be typed.
  /// For a destructive command that needs only a plain confirmation, see
  /// [destructiveTargets].
  final List<DestructiveTarget> typedTargets;

  /// A biometric (or a typed confirmation) follows the dialog.
  final bool auth;

  /// The kinds "Percayai" would cover; empty when no trust is offered.
  final Set<TrustKind> trustKinds;

  /// The scopes the dialog may offer: session always, "always" never on
  /// Production.
  final Set<TrustScope> trustScopes;

  bool get destructive => risk == CommandRisk.destructive;

  List<DestructiveTarget> get destructiveTargets => [
    for (final c in commands) ...c.verdict.targets,
  ];
}

class GateAnswer {
  const GateAnswer({this.confirmed = false, this.typed = const [], this.trust});

  static const cancel = GateAnswer();

  final bool confirmed;

  /// What was typed for each of [GateRequest.typedTargets], in order.
  final List<String> typed;

  /// "Percayai" picked, with its scope.
  final TrustScope? trust;
}

/// What a write blocked by read-only shows, with the offer to allow writes.
class ReadOnlyBlock {
  const ReadOnlyBlock({required this.connectionName, required this.commands});
  final String connectionName;
  final List<GateCommand> commands;
}

/// The dialogs. The widgets implement it; tests bring a fake.
abstract class GatePrompter {
  /// Shows the commands and asks. Return [GateAnswer.cancel] to refuse.
  Future<GateAnswer> confirm(GateRequest request);

  /// Tells the user writes are blocked and offers "Izinkan menulis".
  Future<bool> offerEnableWrites(ReadOnlyBlock block);

  /// Asks for [expected] typed, where the device has no biometric or it is
  /// switched off in Settings.
  Future<bool> typedConfirmation(String expected, String reason);
}

/// What every engine and page calls before it sends anything that can change
/// the database. Commands the app builds to browse (opening a table, a
/// refresh) are reads and are not checked.
abstract class DbSafetyGate implements Listenable {
  DbConnection get connection;

  /// The connection's saved safety settings.
  DbSafety get safety;

  /// Writes are refused right now.
  bool get readOnly;

  /// The safe-mode level in force in this tab.
  int get level;

  /// Kinds trusted in this tab, for the "dipercaya" badge.
  Set<TrustKind> get trusted;

  /// Classifies [commands], applies read-only, the level, trust and the
  /// destructive rules, asks what has to be asked, and writes the audit entry
  /// of every write let through. Run the commands only when the result
  /// [GateResult.allowed].
  Future<GateResult> check(List<PlannedCommand> commands, {int? affectedRows});

  /// Lifts read-only until the tab closes, after a biometric or typed
  /// confirmation. False when it was refused.
  Future<bool> disableReadOnly();

  /// Puts read-only back.
  void enableReadOnly();

  /// Changes the level for this tab only (the saved one is the connection's
  /// own setting). Lowering from 4 or 5 asks the device first. False when it
  /// was refused.
  Future<bool> setLevel(int level);

  /// Takes back a trust: the tab's and the saved one.
  void revoke(TrustKind kind);

  /// The tab closed: session state goes.
  void dispose();
}

class SafetyGate extends ChangeNotifier implements DbSafetyGate {
  SafetyGate({
    required this.connection,
    required this.label,
    required this.prompter,
    this.biometrics = const LocalBiometricAuth(),
    DbAuditLog? audit,
    Future<bool> Function()? biometricsEnabled,
    this.onSafetyChanged,
    DateTime Function()? now,
  }) : _audit = audit ?? InMemoryDbAuditLog(),
       _biometricsEnabled =
           biometricsEnabled ?? DbSafetyPrefs.biometricsEnabled,
       _now = now ?? DateTime.now,
       _safety = connection.safety {
    _readOnly = _safety.readOnly;
    _level = _safety.level;
  }

  @override
  final DbConnection connection;

  /// The connection's name as the tab shows it; the typed fallback asks for
  /// it.
  final String label;
  final GatePrompter prompter;
  final BiometricAuth biometrics;
  final DbAuditLog _audit;
  final Future<bool> Function() _biometricsEnabled;
  final DateTime Function() _now;

  /// Told when "always" trust is granted or revoked, so the connection can be
  /// saved.
  final void Function(DbSafety safety)? onSafetyChanged;

  DbSafety _safety;
  late bool _readOnly;
  late int _level;
  final Set<TrustKind> _sessionTrust = {};
  bool _disposed = false;

  @override
  DbSafety get safety => _safety;

  @override
  bool get readOnly => _readOnly;

  @override
  int get level => _level;

  @override
  Set<TrustKind> get trusted => {..._sessionTrust, ..._safety.effectiveAlways};

  bool _isTrusted(TrustKind k) =>
      _sessionTrust.contains(k) || _safety.effectiveAlways.contains(k);

  Future<bool> _authenticate(
    String reason, {
    required bool typedAlready,
  }) async {
    if (await _biometricsEnabled() && await biometrics.available()) {
      final r = await biometrics.authenticate(reason);
      if (r == BiometricResult.success) return true;
      if (r == BiometricResult.failed) return false;
    }
    if (typedAlready) return true;
    return prompter.typedConfirmation(label, reason);
  }

  @override
  Future<bool> disableReadOnly() async {
    if (!_readOnly) return true;
    final ok = await _authenticate(
      'Allow writes to $label until this tab closes',
      typedAlready: false,
    );
    if (!ok || _disposed) return false;
    _readOnly = false;
    notifyListeners();
    return true;
  }

  @override
  Future<bool> setLevel(int level) async {
    if (level == _level) return true;
    if (_level >= 4 && level < _level) {
      final ok = await _authenticate(
        'Lower the safe-mode level of $label',
        typedAlready: false,
      );
      if (!ok || _disposed) return false;
    }
    _level = level;
    notifyListeners();
    return true;
  }

  @override
  void enableReadOnly() {
    if (_readOnly) return;
    _readOnly = true;
    notifyListeners();
  }

  @override
  void revoke(TrustKind kind) {
    final had = _sessionTrust.remove(kind);
    if (_safety.alwaysTrusted.contains(kind)) {
      _safety = _safety.copyWith(
        alwaysTrusted: {..._safety.alwaysTrusted}..remove(kind),
      );
      onSafetyChanged?.call(_safety);
      notifyListeners();
    } else if (had) {
      notifyListeners();
    }
  }

  @override
  Future<GateResult> check(
    List<PlannedCommand> commands, {
    int? affectedRows,
  }) async {
    final items = [
      for (final c in commands) GateCommand(c, classifyCommand(c)),
    ];
    var risk = CommandRisk.read;
    for (final i in items) {
      risk = CommandRisk.max(risk, i.verdict.risk);
    }
    if (risk == CommandRisk.read && _level != 2 && _level != 4) {
      return GateResult.ok;
    }

    if (risk.isWrite && _readOnly) {
      final lift = await prompter.offerEnableWrites(
        ReadOnlyBlock(connectionName: label, commands: items),
      );
      if (!lift) {
        return const GateResult(
          GateOutcome.blockedReadOnly,
          'This connection is read-only.',
        );
      }
      if (!await disableReadOnly()) {
        return const GateResult(
          GateOutcome.authFailed,
          'Writes stay blocked: the confirmation failed.',
        );
      }
    }

    final env = _safety.env;
    final level = _level;
    final destructive = risk == CommandRisk.destructive;
    final kinds = <TrustKind>{
      for (final i in items)
        if (i.verdict.risk == CommandRisk.data) TrustKind.data,
      for (final i in items)
        if (i.verdict.risk == CommandRisk.ddl) TrustKind.ddl,
    };
    final trustedPass =
        !destructive &&
        risk.isWrite &&
        kinds.isNotEmpty &&
        kinds.every(_isTrusted);

    final levelConfirm = switch (level) {
      1 => false,
      2 || 4 => true,
      _ => risk.isWrite,
    };
    final levelAuth = switch (level) {
      4 => true,
      5 => risk.isWrite,
      _ => false,
    };
    final needConfirm = destructive || (levelConfirm && !trustedPass);
    final needAuth = (destructive && level >= 4) || (levelAuth && !trustedPass);
    if (!needConfirm && !needAuth) {
      await _record(items, trusted: trustedPass);
      return GateResult.ok;
    }

    final typedRequired =
        destructive && trusted.isEmpty && (env.isProduction || level >= 3);
    final typedTargets = <DestructiveTarget>[
      if (typedRequired)
        for (final i in items) ...i.verdict.targets,
    ];
    final offerTrust = !destructive && risk.isWrite && level >= 2;
    final request = GateRequest(
      connectionName: label,
      env: env,
      level: level,
      commands: items,
      risk: risk,
      affectedRows: _sum(items, affectedRows),
      typedTargets: typedTargets,
      auth: needAuth,
      trustKinds: offerTrust ? kinds : const {},
      trustScopes: offerTrust
          ? {TrustScope.session, if (!env.isProduction) TrustScope.always}
          : const {},
    );
    final answer = await prompter.confirm(request);
    if (!answer.confirmed) {
      return const GateResult(GateOutcome.cancelled, 'Cancelled.');
    }
    if (typedTargets.isNotEmpty) {
      var ok = answer.typed.length >= typedTargets.length;
      for (var i = 0; ok && i < typedTargets.length; i++) {
        ok = typedTargets[i].matches(answer.typed[i]);
      }
      if (!ok) {
        return const GateResult(
          GateOutcome.nameMismatch,
          'The name typed is not the name of the object.',
        );
      }
    }
    if (needAuth) {
      final ok = await _authenticate(
        'Confirm the commands sent to $label',
        typedAlready: typedTargets.isNotEmpty,
      );
      if (!ok) {
        return const GateResult(
          GateOutcome.authFailed,
          'Not sent: the confirmation failed.',
        );
      }
    }
    final trust = answer.trust;
    if (trust != null && request.trustScopes.contains(trust)) {
      if (trust == TrustScope.session) {
        _sessionTrust.addAll(request.trustKinds);
      } else {
        _safety = _safety.copyWith(
          alwaysTrusted: {..._safety.alwaysTrusted, ...request.trustKinds},
        );
        onSafetyChanged?.call(_safety);
      }
      notifyListeners();
    }
    await _record(items, trusted: false);
    return GateResult.ok;
  }

  int? _sum(List<GateCommand> items, int? given) {
    if (given != null) return given;
    var sum = 0;
    for (final i in items) {
      final n = i.command.affectedRows;
      if (n == null) return null;
      sum += n;
    }
    return items.isEmpty ? null : sum;
  }

  Future<void> _record(List<GateCommand> items, {required bool trusted}) async {
    for (final i in items) {
      if (!i.verdict.risk.isWrite) continue;
      try {
        await _audit.add(
          AuditEntry(
            at: _now(),
            connectionId: connection.id,
            connectionName: label,
            env: _safety.env,
            risk: i.verdict.risk,
            command: i.command.text,
            trusted: trusted,
          ),
        );
      } catch (_) {
        // The trail failing must not block the user's own command.
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _sessionTrust.clear();
    super.dispose();
  }
}

/// A gate for tests of the pages and engines that call one: it records what
/// it was asked and answers as told.
class FakeSafetyGate extends ChangeNotifier implements DbSafetyGate {
  FakeSafetyGate({
    required this.connection,
    this.result = GateResult.ok,
    bool readOnly = false,
    this.level = 1,
  }) {
    _readOnly = readOnly;
  }

  @override
  final DbConnection connection;

  /// What every [check] answers, unless [results] has one queued.
  GateResult result;
  final List<GateResult> results = [];

  /// Every list passed to [check], in order.
  final List<List<PlannedCommand>> checked = [];
  late bool _readOnly;
  bool disableAnswer = true;

  @override
  DbSafety get safety => connection.safety;

  @override
  bool get readOnly => _readOnly;

  @override
  int level;

  @override
  Set<TrustKind> get trusted => const {};

  @override
  Future<GateResult> check(
    List<PlannedCommand> commands, {
    int? affectedRows,
  }) async {
    checked.add(commands);
    return results.isNotEmpty ? results.removeAt(0) : result;
  }

  @override
  Future<bool> disableReadOnly() async {
    if (disableAnswer) {
      _readOnly = false;
      notifyListeners();
    }
    return disableAnswer;
  }

  @override
  void enableReadOnly() {
    _readOnly = true;
    notifyListeners();
  }

  @override
  void revoke(TrustKind kind) {}

  @override
  Future<bool> setLevel(int level) async {
    this.level = level;
    notifyListeners();
    return true;
  }
}
