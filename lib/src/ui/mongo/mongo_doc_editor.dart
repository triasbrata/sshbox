import 'package:flutter/material.dart';

import '../../db/mongo_format.dart';
import '../../db/mongo_json.dart';
import '../../db/mongo_pending.dart';
import '../termul/components.dart';
import '../termul/termul_palette.dart';
import '../termul/termul_theme.dart';

/// What the editor hands back: the document as edited, and whether the user
/// asked to write it at once.
class MongoEditResult {
  const MongoEditResult(this.doc, {this.saveNow = false});
  final Map<String, Object?> doc;
  final bool saveNow;
}

/// Opens the document editor: a dialog on a wide window, a full screen on a
/// phone. [isNew] starts in JSON, for a new document; otherwise it starts in
/// the fields, each with its type. [quickWrite] offers "Apply and save", for
/// a tab whose safe mode lets a write go without asking.
Future<MongoEditResult?> showMongoDocEditor(
  BuildContext context, {
  required Map<String, Object?> doc,
  required bool isNew,
  bool quickWrite = false,
  String? title,
}) {
  final phone = MediaQuery.sizeOf(context).width < 600;
  Widget body(BuildContext ctx) => MongoDocEditor(
    doc: doc,
    isNew: isNew,
    quickWrite: quickWrite,
    title: title ?? (isNew ? 'New document' : 'Edit document'),
  );
  if (phone) {
    return Navigator.of(context, rootNavigator: true).push<MongoEditResult>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (ctx) => Scaffold(
          backgroundColor: TermulThemeData.of(ctx).palette.panel,
          body: SafeArea(child: body(ctx)),
        ),
      ),
    );
  }
  return showDialog<MongoEditResult>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => Dialog(
      backgroundColor: TermulThemeData.of(ctx).palette.panel,
      shape: const RoundedRectangleBorder(),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720, maxHeight: 720),
        child: body(ctx),
      ),
    ),
  );
}

enum _Kind { string, number, boolean, nul, json }

class _Field {
  _Field(this.name, Object? value, {required this.existing})
    : original = value,
      controller = TextEditingController(text: fieldText(value));

  final String name;
  final Object? original;
  final bool existing;
  final TextEditingController controller;
  var removed = false;
  var kind = _Kind.string;
  String? error;
  Object? parsed;

  void dispose() => controller.dispose();
}

class MongoDocEditor extends StatefulWidget {
  const MongoDocEditor({
    super.key,
    required this.doc,
    required this.isNew,
    required this.quickWrite,
    required this.title,
  });

  final Map<String, Object?> doc;
  final bool isNew;
  final bool quickWrite;
  final String title;

  @override
  State<MongoDocEditor> createState() => _MongoDocEditorState();
}

class _MongoDocEditorState extends State<MongoDocEditor> {
  late var _json = widget.isNew;
  late List<_Field> _fields = _fieldsOf(widget.doc);
  late final _text = TextEditingController(text: mongoJsonText(widget.doc));
  JsonProblem? _problem;
  final _newName = TextEditingController();
  var _newKind = _Kind.string;
  String? _newError;

  List<_Field> _fieldsOf(Map<String, Object?> doc) => [
    for (final e in doc.entries) _Field(e.key, e.value, existing: true),
  ];

  @override
  void initState() {
    super.initState();
    if (widget.isNew) _checkJson();
  }

  @override
  void dispose() {
    for (final f in _fields) {
      f.dispose();
    }
    _text.dispose();
    _newName.dispose();
    super.dispose();
  }

  void _checkJson() {
    try {
      parseJsonObject(_text.text);
      _problem = null;
    } on JsonProblem catch (e) {
      _problem = e;
    }
  }

  /// The fields as the document they now spell; marks each field's error.
  /// Null when any field is wrong.
  Map<String, Object?>? _build() {
    final out = <String, Object?>{};
    var ok = true;
    for (final f in _fields) {
      if (f.removed) continue;
      try {
        f.parsed = f.existing
            ? parseFieldText(f.original, f.controller.text)
            : _parseNew(f);
        f.error = null;
      } on FormatException catch (e) {
        f.error = e.message;
        ok = false;
      }
      out[f.name] = f.parsed;
    }
    return ok ? out : null;
  }

  Object? _parseNew(_Field f) {
    final t = f.controller.text;
    switch (f.kind) {
      case _Kind.string:
        return t;
      case _Kind.number:
        final n = num.tryParse(t.trim());
        if (n == null) throw const FormatException('A number');
        return n;
      case _Kind.boolean:
        final b = t.trim().toLowerCase();
        if (b != 'true' && b != 'false') {
          throw const FormatException('true or false');
        }
        return b == 'true';
      case _Kind.nul:
        return null;
      case _Kind.json:
        try {
          return parseRelaxedJson(t);
        } on JsonProblem catch (e) {
          throw FormatException(e.toString());
        }
    }
  }

  Map<String, Object?>? get _current {
    if (_json) {
      try {
        return parseJsonObject(_text.text);
      } on JsonProblem {
        return null;
      }
    }
    return _build();
  }

  void _toJson() {
    final doc = _build();
    if (doc == null) {
      setState(() {});
      return;
    }
    setState(() {
      _text.text = mongoJsonText(doc);
      _checkJson();
      _json = true;
    });
  }

  void _toFields() {
    final Map<String, Object?> doc;
    try {
      doc = parseJsonObject(_text.text);
    } on JsonProblem catch (e) {
      setState(() => _problem = e);
      return;
    }
    for (final f in _fields) {
      f.dispose();
    }
    setState(() {
      _fields = _fieldsOf(doc);
      _json = false;
      // The original for "changed" is the document opened, not this one.
      _problem = null;
    });
  }

  void _addField() {
    final name = _newName.text.trim();
    if (name.isEmpty) {
      setState(() => _newError = 'A field needs a name');
      return;
    }
    if (_fields.any((f) => f.name == name && !f.removed)) {
      setState(() => _newError = '"$name" is already there');
      return;
    }
    setState(() {
      _fields.add(
        _Field(name, '', existing: false)
          ..kind = _newKind
          ..controller.text = switch (_newKind) {
            _Kind.boolean => 'true',
            _Kind.number => '0',
            _Kind.nul => 'null',
            _Kind.json => '{}',
            _ => '',
          },
      );
      _newName.clear();
      _newError = null;
    });
  }

  bool _changed(_Field f) {
    if (!f.existing) return true;
    try {
      return parseFieldText(f.original, f.controller.text).toString() !=
          f.original.toString();
    } on FormatException {
      return true;
    }
  }

  void _done({required bool saveNow}) {
    final doc = _current;
    if (doc == null) {
      setState(() {
        if (_json) _checkJson();
      });
      return;
    }
    Navigator.of(context).pop(MongoEditResult(doc, saveNow: saveNow));
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final muted = TextStyle(color: p.muted, fontSize: 12);
    final valid = _json
        ? _problem == null
        : _fields.every((f) => f.error == null);
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    widget.title.toUpperCase(),
                    style: Theme.of(context).textTheme.labelSmall!
                        .copyWith(color: p.accent, letterSpacing: 0.4),
                  ),
                ),
              ),
              TuiButton(
                label: 'fields',
                variant: _json
                    ? TuiButtonVariant.ghost
                    : TuiButtonVariant.primary,
                onPressed: _json ? _toFields : null,
              ),
              const SizedBox(width: 6),
              TuiButton(
                label: 'json',
                variant: _json
                    ? TuiButtonVariant.primary
                    : TuiButtonVariant.ghost,
                onPressed: _json ? null : _toJson,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: SingleChildScrollView(
              child: _json ? _jsonBody(muted) : _fieldsBody(p, muted),
            ),
          ),
          const SizedBox(height: 12),
          OverflowBar(
            alignment: MainAxisAlignment.spaceBetween,
            spacing: 8,
            overflowSpacing: 8,
            children: [
              TuiButton(
                label: 'cancel',
                variant: TuiButtonVariant.ghost,
                onPressed: () => Navigator.of(context).pop(),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 8,
                children: [
                  if (widget.quickWrite && !widget.isNew)
                    TuiButton(
                      label: 'apply and save',
                      variant: TuiButtonVariant.ghost,
                      onPressed: valid ? () => _done(saveNow: true) : null,
                    ),
                  TuiButton(
                    label: widget.isNew ? 'add' : 'apply',
                    onPressed: valid ? () => _done(saveNow: false) : null,
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _jsonBody(TextStyle muted) {
    final p = _problem;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TuiField(
          label: 'Document (Extended JSON)',
          controller: _text,
          maxLines: null,
          minLines: 10,
          autocorrect: false,
          enableSuggestions: false,
          errorText: p?.toString(),
          onChanged: (_) => setState(_checkJson),
        ),
        if (p != null) _Snippet(text: _text.text, problem: p),
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            'Unquoted keys, single quotes, ObjectId("…") and ISODate("…") '
            'are fine. A document with no _id gets one from the server.',
            style: muted,
          ),
        ),
      ],
    );
  }

  Widget _fieldsBody(TermulPalette p, TextStyle muted) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final f in _fields)
        if (!f.removed) _row(f, p),
      const SizedBox(height: 12),
      Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        spacing: 8,
        children: [
          Expanded(
            child: TuiField(
              label: 'New field',
              controller: _newName,
              autocorrect: false,
              enableSuggestions: false,
              errorText: _newError,
              onChanged: (_) => setState(() => _newError = null),
            ),
          ),
          TuiButton(
            label: '+ add',
            variant: TuiButtonVariant.ghost,
            onPressed: _addField,
          ),
        ],
      ),
      const SizedBox(height: 8),
      TuiSelect<_Kind>(
        options: const [
          (_Kind.string, 'String'),
          (_Kind.number, 'Number'),
          (_Kind.boolean, 'Boolean'),
          (_Kind.nul, 'Null'),
          (_Kind.json, 'Object / array'),
        ],
        value: _newKind,
        onChanged: (k) => setState(() => _newKind = k),
      ),
    ],
  );

  Widget _row(_Field f, TermulPalette p) {
    final changed = _changed(f);
    final type = f.existing
        ? mongoTypeName(f.original)
        : switch (f.kind) {
            _Kind.string => 'String',
            _Kind.number => 'Number',
            _Kind.boolean => 'Boolean',
            _Kind.nul => 'Null',
            _Kind.json => 'Object',
          };
    final isId = f.name == '_id';
    return Container(
      key: ValueKey('field-${f.name}'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: changed ? p.yellow.withValues(alpha: 0.08) : null,
        border: Border.all(color: changed ? p.yellow : p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  f.name,
                  style: TextStyle(
                    color: p.accent,
                    fontFamily: TermulFonts.mono,
                    fontSize: 13,
                  ),
                ),
              ),
              TuiBadge(label: type),
              if (changed && f.existing)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: TuiButton(
                    label: 'revert',
                    variant: TuiButtonVariant.ghost,
                    onPressed: () => setState(() {
                      f.controller.text = fieldText(f.original);
                      f.error = null;
                    }),
                  ),
                ),
              if (!isId)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: TuiButton(
                    label: 'remove',
                    variant: TuiButtonVariant.ghost,
                    onPressed: () => setState(() => f.removed = true),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          TuiField(
            label: f.name,
            controller: f.controller,
            enabled: !isId,
            autocorrect: false,
            enableSuggestions: false,
            maxLines: type == 'Object' || type == 'Array' ? null : 1,
            minLines: type == 'Object' || type == 'Array' ? 3 : null,
            errorText: f.error,
            onChanged: (_) => setState(() => _build()),
          ),
        ],
      ),
    );
  }
}

/// The line a JSON problem is on, with a caret under the column.
class _Snippet extends StatelessWidget {
  const _Snippet({required this.text, required this.problem});

  final String text;
  final JsonProblem problem;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final lines = text.split('\n');
    final line = problem.line <= lines.length ? lines[problem.line - 1] : '';
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        key: const ValueKey('json-problem-snippet'),
        width: double.infinity,
        padding: const EdgeInsets.all(8),
        color: p.surface,
        child: Text(
          '$line\n${' ' * (problem.column - 1)}^ ${problem.message}',
          style: TextStyle(
            color: p.red,
            fontFamily: TermulFonts.mono,
            fontSize: 12,
          ),
        ),
      ),
    );
  }
}

/// The same snippet for the query bar's fields.
class MongoProblemSnippet extends StatelessWidget {
  const MongoProblemSnippet({
    super.key,
    required this.text,
    required this.problem,
  });
  final String text;
  final JsonProblem problem;

  @override
  Widget build(BuildContext context) => _Snippet(text: text, problem: problem);
}
