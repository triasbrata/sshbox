import 'dart:convert';

/// A folder or a key in the tree view.
class KeyNode {
  KeyNode(this.name, this.path);

  /// The last part, as the row shows it.
  final String name;

  /// The key itself for a leaf; for a folder, the prefix including its last
  /// delimiter, which a pattern `prefix*` finds the keys under.
  final String path;

  final folders = <String, KeyNode>{};
  final keys = <KeyNode>[];

  /// The key's type, for a leaf.
  String type = '';
  bool isKey = false;

  /// Every key under this folder.
  int count = 0;
}

/// [keys] grouped into folders at each of [delimiters] (a key is split at
/// whichever of them comes first, so `a:b/c` is `a` › `b/c` with `:` first
/// and `a:b` › `c` with both). A key that is also a prefix of others shows
/// as a folder with a leaf of its own named after it.
KeyNode buildKeyTree(
  Iterable<String> keys,
  List<String> delimiters, {
  Map<String, String> types = const {},
}) {
  final ds = [
    for (final d in delimiters)
      if (d.isNotEmpty) d,
  ];
  final root = KeyNode('', '');
  for (final key in keys) {
    var node = root;
    node.count++;
    var rest = key;
    var prefix = '';
    while (true) {
      var at = -1;
      var width = 0;
      for (final d in ds) {
        final i = rest.indexOf(d);
        if (i > 0 && (at < 0 || i < at)) {
          at = i;
          width = d.length;
        }
      }
      // A delimiter at the very end leaves no name after it: the key stays
      // whole.
      if (at < 0 || at + width >= rest.length) break;
      final name = rest.substring(0, at);
      prefix = '$prefix$name${rest.substring(at, at + width)}';
      node = node.folders.putIfAbsent(name, () => KeyNode(name, prefix));
      node.count++;
      rest = rest.substring(at + width);
    }
    final leaf = KeyNode(rest, key)
      ..isKey = true
      ..type = types[key] ?? '';
    node.keys.add(leaf);
  }
  return root;
}

/// The folders of [node] in name order, then its keys in name order.
List<KeyNode> childrenOf(KeyNode node) => [
  for (final name in node.folders.keys.toList()..sort()) node.folders[name]!,
  ...node.keys..sort((a, b) => a.name.compareTo(b.name)),
];

/// `12 · 8%` for a folder holding [count] of [total] keys.
String folderShare(int count, int total) {
  if (total <= 0) return '$count';
  final percent = count * 100 / total;
  final text = percent >= 10 || percent == 0
      ? percent.toStringAsFixed(0)
      : percent.toStringAsFixed(1);
  return '$count · $text%';
}

/// How a string value is shown.
enum ValueFormat {
  text('Text'),
  json('JSON'),
  hex('Hex'),
  base64('Base64');

  const ValueFormat(this.label);
  final String label;
}

/// [value] shown as [format]. JSON that does not parse stays as it is (the
/// editor says so); Hex and Base64 are of the UTF-8 bytes.
String showValue(String value, ValueFormat format) => switch (format) {
  ValueFormat.text => value,
  ValueFormat.json => _pretty(value),
  ValueFormat.hex => _hex(utf8.encode(value)),
  ValueFormat.base64 => base64.encode(utf8.encode(value)),
};

/// Whether [value] is JSON.
bool isJson(String value) {
  try {
    jsonDecode(value);
    return value.trim().startsWith(RegExp(r'[{\["]')) ||
        num.tryParse(value.trim()) != null;
  } catch (_) {
    return false;
  }
}

String _pretty(String value) {
  try {
    return const JsonEncoder.withIndent('  ').convert(jsonDecode(value));
  } catch (_) {
    return value;
  }
}

String _hex(List<int> bytes) {
  final out = StringBuffer();
  for (var i = 0; i < bytes.length; i += 16) {
    final row = bytes.sublist(i, (i + 16).clamp(0, bytes.length));
    out
      ..write(i.toRadixString(16).padLeft(8, '0'))
      ..write('  ')
      ..write(
        row
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join(' ')
            .padRight(47),
      )
      ..write('  ')
      ..writeln(
        row
            .map((b) => b >= 32 && b < 127 ? String.fromCharCode(b) : '.')
            .join(),
      );
  }
  return out.toString().trimRight();
}

/// What an edit made in a format goes back to: JSON is saved compact only if
/// it was compact, so a pretty-printed edit is minified; Hex and Base64 are
/// decoded to the text they stand for. Null when [shown] cannot be read as
/// [format].
String? hideValue(String shown, ValueFormat format) {
  try {
    return switch (format) {
      ValueFormat.text => shown,
      ValueFormat.json => jsonEncode(jsonDecode(shown)),
      ValueFormat.base64 => utf8.decode(base64.decode(shown.trim())),
      ValueFormat.hex => utf8.decode([
        for (final m in RegExp(r'\b[0-9a-fA-F]{2}\b').allMatches(
          shown
              .split('\n')
              .map(
                (l) =>
                    l.length > 10 ? l.substring(10, l.length.clamp(0, 57)) : '',
              )
              .join(' '),
        ))
          int.parse(m.group(0)!, radix: 16),
      ]),
    };
  } catch (_) {
    return null;
  }
}

/// `3 d 4 h`, `45 s`, `No limit`.
String showTtl(int? ms) {
  if (ms == null) return 'No limit';
  final s = ms ~/ 1000;
  if (s < 60) return ms < 1000 ? '$ms ms' : '$s s';
  if (s < 3600) return '${s ~/ 60} min ${s % 60} s';
  if (s < 86400) return '${s ~/ 3600} h ${(s % 3600) ~/ 60} min';
  return '${s ~/ 86400} d ${(s % 86400) ~/ 3600} h';
}

/// `1.2 KB`.
String showBytes(int? bytes) {
  if (bytes == null) return '—';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1 << 20) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1 << 20)).toStringAsFixed(1)} MB';
}

/// Seconds a TTL box means: `90`, `90s`, `5m`, `2h`, `1d`; null for no
/// number. Zero or less is refused by the caller.
int? parseTtlSeconds(String text) {
  final m = RegExp(r'^\s*(\d+)\s*([smhd]?)\s*$').firstMatch(text);
  if (m == null) return null;
  final n = int.parse(m.group(1)!);
  return n *
      switch (m.group(2)) {
        'm' => 60,
        'h' => 3600,
        'd' => 86400,
        _ => 1,
      };
}
