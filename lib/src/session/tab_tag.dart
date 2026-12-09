// A tab tag's data, kept apart from how the strip draws it so the session
// manager can save it.

/// The swatches a tag's colour is picked from, by the palette slot they read,
/// so a tag follows the theme rather than holding a fixed colour.
const tagColors = [
  'blue',
  'cyan',
  'green',
  'yellow',
  'red',
  'magenta',
  'accent',
  'dim',
];

/// One tag: what its label on the strip says and how it is drawn.
class TabTag {
  TabTag({
    required this.id,
    required this.name,
    this.color = 'blue',
    this.collapsed = false,
  });

  final String id;
  String name;

  /// One of [tagColors].
  String color;

  /// Whether the tag's tabs are folded away behind its label.
  bool collapsed;

  Map<String, Object> toJson() => {
    'id': id,
    'name': name,
    'color': color,
    if (collapsed) 'collapsed': true,
  };

  static TabTag? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final name = json['name'];
    if (id is! String || name is! String) return null;
    final color = json['color'];
    return TabTag(
      id: id,
      name: name,
      color: color is String && tagColors.contains(color) ? color : 'blue',
      collapsed: json['collapsed'] == true,
    );
  }

  TabTag copy() =>
      TabTag(id: id, name: name, color: color, collapsed: collapsed);
}
