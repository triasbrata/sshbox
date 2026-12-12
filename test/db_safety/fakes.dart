import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/safety/safety_gate.dart';
import 'package:sshbox/src/security/app_lock.dart';

class FakeBiometrics implements BiometricAuth {
  FakeBiometrics({
    this.isAvailable = true,
    this.result = BiometricResult.success,
  });
  bool isAvailable;
  BiometricResult result;
  final List<String> asked = [];

  @override
  Future<bool> available() async => isAvailable;

  @override
  Future<BiometricResult> authenticate(String reason) async {
    asked.add(reason);
    return result;
  }
}

/// Answers the dialogs as a test scripts them and records what they showed.
class ScriptedPrompter implements GatePrompter {
  GateAnswer Function(GateRequest r)? onConfirm;
  bool liftReadOnly = false;
  bool typedOk = true;
  final List<GateRequest> requests = [];
  final List<ReadOnlyBlock> blocks = [];
  final List<String> typedAsked = [];

  @override
  Future<GateAnswer> confirm(GateRequest request) async {
    requests.add(request);
    return onConfirm?.call(request) ?? const GateAnswer(confirmed: true);
  }

  @override
  Future<bool> offerEnableWrites(ReadOnlyBlock block) async {
    blocks.add(block);
    return liftReadOnly;
  }

  @override
  Future<bool> typedConfirmation(String expected, String reason) async {
    typedAsked.add(expected);
    return typedOk;
  }
}

DbConnection connectionWith(DbSafety safety, {DbKind kind = DbKind.postgres}) =>
    DbConnection(
      id: 'c1',
      kind: kind,
      hostId: 'h',
      port: kind.port,
      safety: safety,
    );
