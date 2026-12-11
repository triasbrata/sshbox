import 'package:flutter/painting.dart';

/// The environment a connection is tagged with. It colours the tab and sets
/// the safe defaults.
enum DbEnvironment {
  none('None'),
  production('Production'),
  staging('Staging'),
  development('Development');

  const DbEnvironment(this.label);
  final String label;

  /// The colour of the bar on the tab and header; null for none.
  Color? get color => switch (this) {
    DbEnvironment.none => null,
    DbEnvironment.production => const Color(0xFFD64545),
    DbEnvironment.staging => const Color(0xFFD9A21B),
    DbEnvironment.development => const Color(0xFF3FA66B),
  };

  bool get isProduction => this == DbEnvironment.production;
}

/// What a trust covers: data-changing commands or structure changes.
enum TrustKind { data, ddl }

/// How long a trust lasts. Production allows [session] only.
enum TrustScope { session, always }

/// Safe-mode level, 1 to 5.
///
/// 1 runs without asking; 2 confirms every command; 3 confirms data-changing
/// ones; 4 asks for the device's biometric (or a typed confirmation) before
/// every command; 5 before data-changing ones.
const safeLevels = [1, 2, 3, 4, 5];

/// What a connection keeps for the safety layer, saved with it.
class DbSafety {
  const DbSafety({
    this.env = DbEnvironment.none,
    this.readOnly = false,
    this.level = 1,
    this.alwaysTrusted = const {},
  }) : assert(level >= 1 && level <= 5);

  /// What a connection saved before safe mode had: none, writable, level 1.
  static const legacy = DbSafety();

  /// The defaults tagging a connection [env] gives: Production opens
  /// read-only at level 3, the others write freely at level 1.
  factory DbSafety.defaultsFor(DbEnvironment env) => DbSafety(
    env: env,
    readOnly: env.isProduction,
    level: env.isProduction ? 3 : 1,
  );

  final DbEnvironment env;
  final bool readOnly;
  final int level;

  /// Kinds trusted "always for this connection". Never holds anything for
  /// Production, whatever was saved.
  final Set<TrustKind> alwaysTrusted;

  Set<TrustKind> get effectiveAlways =>
      env.isProduction ? const {} : alwaysTrusted;

  DbSafety copyWith({
    DbEnvironment? env,
    bool? readOnly,
    int? level,
    Set<TrustKind>? alwaysTrusted,
  }) => DbSafety(
    env: env ?? this.env,
    readOnly: readOnly ?? this.readOnly,
    level: level ?? this.level,
    alwaysTrusted: alwaysTrusted ?? this.alwaysTrusted,
  );

  Map<String, dynamic> toJson() => {
    'env': env.name,
    'readOnly': readOnly,
    'level': level,
    'trust': [for (final k in effectiveAlways) k.name],
  };

  /// Reads what [toJson] wrote. Missing or odd values fall back to the
  /// legacy defaults, so an old connection opens writable at level 1.
  factory DbSafety.fromJson(Object? json) {
    if (json is! Map) return legacy;
    final env = DbEnvironment.values.firstWhere(
      (e) => e.name == json['env'],
      orElse: () => DbEnvironment.none,
    );
    final rawLevel = json['level'];
    final level = rawLevel is int && rawLevel >= 1 && rawLevel <= 5
        ? rawLevel
        : 1;
    final trust = <TrustKind>{};
    final rawTrust = json['trust'];
    if (rawTrust is List) {
      for (final t in rawTrust) {
        for (final k in TrustKind.values) {
          if (k.name == t) trust.add(k);
        }
      }
    }
    return DbSafety(
      env: env,
      readOnly: json['readOnly'] == true,
      level: level,
      alwaysTrusted: env.isProduction ? const {} : trust,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is DbSafety &&
      other.env == env &&
      other.readOnly == readOnly &&
      other.level == level &&
      other.alwaysTrusted.length == alwaysTrusted.length &&
      other.alwaysTrusted.containsAll(alwaysTrusted);

  @override
  int get hashCode => Object.hash(env, readOnly, level, alwaysTrusted.length);
}
