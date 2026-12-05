import 'package:flutter/material.dart';

import '../session/tab_tag.dart';
import 'tab_groups.dart';
import 'termul/termul_palette.dart';

export '../session/tab_tag.dart';

/// Tab tags: a name and a colour put on tabs to keep them together in the
/// strip, as a browser's tab groups do. They are apart from [TabGroup], which
/// shows tabs side by side in one page; a tag only gathers chips.

/// [name]'s colour in [p]: an unknown name reads as blue.
Color tagColor(TermulPalette p, String name) => switch (name) {
  'cyan' => p.cyan,
  'green' => p.green,
  'yellow' => p.yellow,
  'red' => p.red,
  'magenta' => p.magenta,
  'accent' => p.accent,
  'dim' => p.dim,
  _ => p.blue,
};

/// A tag's label on the strip, standing in the list of slots ahead of the
/// slots of its tabs.
class TagLabel {
  const TagLabel(this.tagId);

  final String tagId;

  @override
  bool operator ==(Object other) => other is TagLabel && other.tagId == tagId;

  @override
  int get hashCode => Object.hash(TagLabel, tagId);
}

/// What the strip is given to draw and change tags with. Tab ids here are the
/// strip's own; the shell turns them into the keys that survive a restart.
class TabTagging {
  const TabTagging({
    required this.tags,
    required this.tagOf,
    required this.titles,
    required this.onNewTag,
    required this.onSetTag,
    required this.onToggle,
    required this.onRenameTag,
    required this.onColorTag,
    required this.onUngroup,
    required this.onCloseAll,
    required this.onRenameTab,
  });

  final List<TabTag> tags;

  /// Each tagged tab's tag id, by the tab's id.
  final Map<String, String> tagOf;

  /// Each renamed tab's own title, by the tab's id.
  final Map<String, String> titles;

  /// Makes a tag and puts [ids] in it.
  final void Function(List<String> ids, String name, String color) onNewTag;

  /// Puts [ids] in the tag [tagId], or takes them out of any with null.
  final void Function(List<String> ids, String? tagId) onSetTag;
  final void Function(String tagId) onToggle;
  final void Function(String tagId, String name) onRenameTag;
  final void Function(String tagId, String color) onColorTag;

  /// Lets go of the tag, the tabs staying.
  final void Function(String tagId) onUngroup;

  /// Closes every tab of the tag, [ids].
  final Future<void> Function(String tagId, List<String> ids) onCloseAll;

  /// Names the tab [id] [title]; null or empty gives its own name back.
  final void Function(String id, String? title) onRenameTab;
}

/// [slots] (a tab's id, or a [TabGroup]) with each tag's slots gathered after
/// its [TagLabel], at the place the tag's first slot was. [tagOfSlot] says
/// which tag a slot is in, or null.
List<Object> clusterByTag(
  List<Object> slots,
  String? Function(Object slot) tagOfSlot,
) {
  final out = <Object>[];
  final done = <String>{};
  for (final slot in slots) {
    final tag = tagOfSlot(slot);
    if (tag == null) {
      out.add(slot);
    } else if (done.add(tag)) {
      out.add(TagLabel(tag));
      out.addAll(slots.where((other) => tagOfSlot(other) == tag));
    }
  }
  return out;
}

/// What of [full] is drawn: a collapsed tag keeps its label, and the slot
/// showing, so the tab in front never vanishes.
List<Object> visibleSlots(
  List<Object> full, {
  required bool Function(String tagId) collapsed,
  required String? Function(Object slot) tagOfSlot,
  required Object? shown,
}) => [
  for (final slot in full)
    if (slot is TagLabel ||
        tagOfSlot(slot) == null ||
        !collapsed(tagOfSlot(slot)!) ||
        slot == shown)
      slot,
];

/// What dragging a slot did to the tags.
class TagDrop {
  const TagDrop(this.full, this.tag, this.changed);

  /// Every slot in its new order, labels included.
  final List<Object> full;

  /// The tag the dragged tab or group is in now; null for none. Meaningless
  /// for a dragged label.
  final String? tag;

  /// Whether that is not the tag it was in.
  final bool changed;
}

/// [full] with the slot at [from] moved before the entry that was at [to]
/// (null for the end), both counted in [full] as it is.
///
/// A tag's label takes its tabs along. A tab dropped between two tabs of one
/// tag, straight after its label, or straight after a tab of the tag it is
/// already in, is in that tag; dropped anywhere else it is in none.
TagDrop moveWithTags(
  List<Object> full,
  int from,
  int? to,
  String? Function(Object slot) tagOfSlot,
) {
  final slot = full[from];
  final end = to ?? full.length;
  if (slot is TagLabel) {
    final run = [
      slot,
      for (var i = from + 1; i < full.length; i++)
        if (full[i] is! TagLabel && tagOfSlot(full[i]) == slot.tagId) full[i],
    ];
    if (end >= from && end <= from + run.length) {
      return TagDrop(full, null, false);
    }
    final list = [...full]..removeRange(from, from + run.length);
    final at = end > from ? end - run.length : end;
    list.insertAll(at.clamp(0, list.length), run);
    return TagDrop(list, null, false);
  }
  final list = [...full]..removeAt(from);
  final at = (end > from ? end - 1 : end).clamp(0, list.length);
  list.insert(at, slot);
  String? tagBefore(int i) {
    if (i < 0) return null;
    final e = list[i];
    return e is TagLabel ? e.tagId : tagOfSlot(e);
  }

  final own = tagOfSlot(slot);
  final prev = tagBefore(at - 1);
  // The next entry's tag only when it is a tab: a label starts another run.
  final nextEntry = at + 1 < list.length ? list[at + 1] : null;
  final next = nextEntry == null || nextEntry is TagLabel
      ? null
      : tagOfSlot(nextEntry);
  final prevIsLabel = at > 0 && list[at - 1] is TagLabel;
  final tag = prev != null && (prevIsLabel || prev == next || prev == own)
      ? prev
      : null;
  return TagDrop(list, tag, tag != own);
}
