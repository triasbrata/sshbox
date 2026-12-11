import 'package:flutter/material.dart';

import '../../db/mongo_engine.dart';
import '../../db/safety/safety_gate.dart';

/// The Indexes tab. Filled in by the next milestone.
class MongoIndexes extends StatelessWidget {
  const MongoIndexes({
    super.key,
    required this.engine,
    required this.gate,
    required this.db,
    required this.collection,
  });

  final MongoEngine engine;
  final DbSafetyGate? gate;
  final String db;
  final String collection;

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
