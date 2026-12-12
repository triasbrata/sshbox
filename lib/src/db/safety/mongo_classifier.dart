import 'dart:convert';

import 'risk.dart';

const _readCommands = {
  'find',
  'aggregate',
  'count',
  'distinct',
  'getmore',
  'killcursors',
  'listcollections',
  'listdatabases',
  'listindexes',
  'collstats',
  'dbstats',
  'serverstatus',
  'hello',
  'ismaster',
  'ping',
  'buildinfo',
  'connectionstatus',
  'hostinfo',
  'currentop',
  'usersinfo',
  'rolesinfo',
  'listcommands',
  'getparameter',
  'getcmdlineopts',
  'whatsmyuri',
  'top',
  'validate',
  'explain',
  'dbhash',
  'datasize',
  'collmod_readonly',
  'lockinfo',
  'replsetgetstatus',
  'replsetgetconfig',
  'features',
  'getlasterror',
  'logout',
  'endsessions',
  'startsession',
  'refreshsessions',
};

const _ddlCommands = {
  'create',
  'createindexes',
  'collmod',
  'renamecollection',
  'converttocapped',
  'createuser',
  'updateuser',
  'grantrolestouser',
  'revokerolesfromuser',
  'createrole',
  'updaterole',
  'grantprivilegestorole',
  'revokeprivilegesfromrole',
  'grantrolestorole',
  'revokerolesfromrole',
  'setparameter',
  'compact',
  'fsync',
  'reindex',
  'shardcollection',
  'movechunk',
  'enablesharding',
  'profile',
  'setfeaturecompatibilityversion',
  'replsetreconfig',
  'replsetstepdown',
  'replsetfreeze',
  'logrotate',
  'createsearchindexes',
  'updatesearchindex',
};

const _dataCommands = {
  'insert',
  'update',
  'delete',
  'findandmodify',
  'mapreduce',
  'bulkwrite',
  'applyops',
  'killop',
};

const _destructiveCommands = {
  'drop',
  'dropdatabase',
  'dropindexes',
  'dropallusersfromdatabase',
  'dropuser',
  'droprole',
  'dropallrolesfromdatabase',
  'dropsearchindex',
  'shutdown',
  'killallsessions',
  'repairdatabase',
};

bool _isEmptyFilter(Object? q) => q == null || (q is Map && q.isEmpty);

bool _pipelineWrites(Object? pipeline) {
  if (pipeline is! List) return false;
  for (final stage in pipeline) {
    if (stage is Map) {
      if (stage.containsKey(r'$out') || stage.containsKey(r'$merge')) {
        return true;
      }
      for (final v in stage.values) {
        // $facet, $lookup, $unionWith carry pipelines of their own.
        if (v is Map) {
          if (_pipelineWrites(v['pipeline'])) return true;
          for (final inner in v.values) {
            if (inner is List && _pipelineWrites(inner)) return true;
          }
        }
      }
    }
  }
  return false;
}

/// Classifies a MongoDB command given as JSON, as the Command tab and the
/// Find and Aggregate tabs build it. Anything it cannot read is data-changing.
CommandClass classifyMongo(String json) {
  final Object? decoded;
  try {
    decoded = jsonDecode(json);
  } catch (_) {
    return const CommandClass(CommandRisk.data, unclassified: true);
  }
  if (decoded is! Map || decoded.isEmpty) {
    return const CommandClass(CommandRisk.data, unclassified: true);
  }
  return classifyMongoCommand(Map<String, Object?>.from(decoded));
}

CommandClass classifyMongoCommand(Map<String, Object?> command) {
  final name = command.keys.first;
  final lower = name.toLowerCase();
  final target = command[name];
  final db = command[r'$db'];
  final collection = target is String ? target : '?';
  String qualified(String c) => db is String && db.isNotEmpty ? '$db.$c' : c;

  CommandClass destructive(String n, String what) => CommandClass(
    CommandRisk.destructive,
    targets: [DestructiveTarget(n, what)],
  );

  if (lower == 'drop') {
    return destructive(qualified(collection), 'drop');
  }
  if (lower == 'dropdatabase') {
    return destructive(db is String && db.isNotEmpty ? db : 'database', name);
  }
  if (lower == 'dropindexes') {
    // The index is what goes: its name is what is typed to confirm. All of
    // them ("*") is the collection's indexes.
    final index = command['index'];
    return destructive(
      index is String && index != '*' ? index : qualified(collection),
      'dropIndexes on ${qualified(collection)}',
    );
  }
  if (_destructiveCommands.contains(lower)) {
    return destructive(target is String ? target : name, name);
  }
  if (lower == 'delete') {
    final deletes = command['deletes'];
    if (deletes is List &&
        deletes.any((d) => d is Map && _isEmptyFilter(d['q']))) {
      return destructive(qualified(collection), 'delete with an empty filter');
    }
    return const CommandClass(CommandRisk.data);
  }
  if (lower == 'update') {
    final updates = command['updates'];
    if (updates is List &&
        updates.any(
          (u) => u is Map && _isEmptyFilter(u['q']) && u['multi'] == true,
        )) {
      return destructive(qualified(collection), 'update of every document');
    }
    return const CommandClass(CommandRisk.data);
  }
  if (lower == 'aggregate') {
    return _pipelineWrites(command['pipeline'])
        ? const CommandClass(CommandRisk.data)
        : CommandClass.read.withStatements(1);
  }
  if (lower == 'explain') {
    return CommandClass.read.withStatements(1);
  }
  if (_readCommands.contains(lower)) return CommandClass.read.withStatements(1);
  if (_ddlCommands.contains(lower)) return const CommandClass(CommandRisk.ddl);
  if (_dataCommands.contains(lower)) {
    return const CommandClass(CommandRisk.data);
  }
  return const CommandClass(CommandRisk.data, unclassified: true);
}

extension on CommandClass {
  CommandClass withStatements(int n) => CommandClass(
    risk,
    targets: targets,
    unclassified: unclassified,
    statements: n,
  );
}
