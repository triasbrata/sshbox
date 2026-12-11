import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../db/sql_engine.dart';
import '../../db/sql_export.dart';
import '../file_download.dart' show saveDownloadedFile;
import '../toast.dart';
import '../tui.dart';

/// Asks for a format, and for the table name an INSERT writes into (what
/// the result came from, or `table_name` when it came from no one table),
/// then saves the file through the OS dialog.
Future<void> exportResult(
  BuildContext context,
  SqlDialect dialect,
  SqlResultSet set, {
  String? table,
}) async {
  final format = await showDialog<SqlExportFormat>(
    context: context,
    builder: (context) => TuiDialog(
      title: 'Export this result',
      actions: [
        TuiButton(
          label: 'Cancel',
          logName: 'Cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final f in SqlExportFormat.values)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: TuiButton(
                key: ValueKey('export-${f.name}'),
                label: f.label,
                logName: 'Export ${f.label}',
                variant: TuiButtonVariant.ghost,
                onPressed: () => Navigator.of(context).pop(f),
              ),
            ),
        ],
      ),
    ),
  );
  if (format == null || !context.mounted) return;
  var name = '';
  if (format == SqlExportFormat.insert) {
    final asked = await showDialog<String>(
      context: context,
      builder: (context) => _TableName(table ?? 'table_name'),
    );
    if (asked == null || !context.mounted) return;
    name = qualifiedTable(dialect, asked);
  }
  final text = export(format, dialect, name, set);
  await exportText(context, text, 'result.${format.extension}');
}

/// `schema.table` as the dialect quotes it; a name that is none stays one
/// quoted piece.
String qualifiedTable(SqlDialect d, String typed) {
  final parts = typed
      .split('.')
      .map((s) => s.trim().replaceAll(RegExp(r'[`"\[\]]'), ''))
      .where((s) => s.isNotEmpty)
      .toList();
  return parts.isEmpty ? d.quote('table_name') : parts.map(d.quote).join('.');
}

class _TableName extends StatefulWidget {
  const _TableName(this.initial);
  final String initial;

  @override
  State<_TableName> createState() => _TableNameState();
}

class _TableNameState extends State<_TableName> {
  late final _name = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TuiDialog(
    title: 'Table for the INSERTs',
    actions: [
      TuiButton(
        label: 'Cancel',
        logName: 'Cancel',
        variant: TuiButtonVariant.ghost,
        onPressed: () => Navigator.of(context).pop(),
      ),
      TuiButton(
        label: 'Export',
        logName: 'Export',
        onPressed: () => Navigator.of(context).pop(_name.text),
      ),
    ],
    child: TextField(
      key: const ValueKey('export-table'),
      controller: _name,
      autofocus: true,
      decoration: const InputDecoration(hintText: 'schema.table'),
    ),
  );
}

/// Where an export goes: the OS's save dialog, from a file of the app's own.
Future<void> exportText(BuildContext context, String text, String name) async {
  final dir = await Directory.systemTemp.createTemp('jeansh-export');
  final file = File('${dir.path}/$name');
  try {
    await file.writeAsString(text);
    final saved = await saveDownloadedFile(file.path, name, (_) async => true);
    if (context.mounted && saved != null) showToast(context, 'Saved $name');
  } on Object catch (e) {
    if (context.mounted) {
      showToast(context, 'Could not save $name: $e', type: TuiToastType.error);
    }
  } finally {
    await dir.delete(recursive: true);
  }
}
