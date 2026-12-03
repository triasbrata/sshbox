import 'package:flutter/material.dart';

import '../session/tmux.dart' show PaneDirection;
import 'pane_chrome.dart';
import 'tui.dart';
import '../telemetry/app_log.dart';

/// Tabs shown together, each page in a pane of its own, the way tmux splits
/// a window: see [TabGroupView]. A group keeps only its tabs' ids, so a tab
/// that closes simply leaves it.
class TabGroup {
  TabGroup(this.ids);

  /// The tabs, in pane order: left to right, or top to bottom.
  final List<String> ids;

  /// Top to bottom rather than side by side.
  bool stacked = false;

  /// What each pane has been dragged to. Its share of the room is its weight
  /// over theirs all, and a pane never dragged weighs 1: a tab joining gets
  /// an even share without taking back what the others were given.
  final Map<String, double> weights = {};

  double weightOf(String id) => weights[id] ?? 1;

  /// The pane last focused, which the group's own button goes back to.
  String? focused;

  /// The panes focused, newest last: where closing the focused one lands.
  final List<String> recent = [];

  /// Notes that [id] has the focus now.
  void noteFocus(String? id) {
    focused = id;
    if (id == null) return;
    recent
      ..remove(id)
      ..add(id);
  }

  /// The pane focused most recently other than [id], among those still in
  /// the group; the neighbour in order when none was.
  String? recentExcept(String id) {
    for (final other in recent.reversed) {
      if (other != id && ids.contains(other)) return other;
    }
    final at = ids.indexOf(id);
    if (at < 0 || ids.length < 2) return null;
    return ids[at + 1 < ids.length ? at + 1 : at - 1];
  }

  /// The view's, so it keeps its panes as tabs open or close before it.
  final key = GlobalKey();

  /// The same group as a new one, keeping only [keep]'s ids: what another
  /// window's strip is given when the group moves there. A new one because
  /// [key] may stand in a single place of the tree.
  TabGroup copyOnly(Set<String> keep) {
    final copy =
        TabGroup([
            for (final id in ids)
              if (keep.contains(id)) id,
          ])
          ..stacked = stacked
          ..focused = keep.contains(focused) ? focused : null;
    for (final id in copy.ids) {
      final weight = weights[id];
      if (weight != null) copy.weights[id] = weight;
    }
    copy.recent.addAll(recent.where(copy.ids.contains));
    return copy;
  }
}

/// Every tab group on the strip. The groups last as long as the app: tab ids
/// are made afresh by each run, so there is nothing yet to save them by.
class TabGroups extends ChangeNotifier {
  final List<TabGroup> _all = [];

  TabGroup? of(String id) =>
      _all.where((group) => group.ids.contains(id)).firstOrNull;

  /// Puts [id] in a pane beside [target]: at the end of [target]'s group, or
  /// in a new group of the two. A tab in another group leaves that first.
  void join(String id, String target) {
    if (id == target) return;
    appLog.add('action tab group');
    _leave(id);
    final group = of(target);
    if (group == null) {
      _all.add(TabGroup([target, id]));
    } else {
      group.ids.add(id);
    }
    notifyListeners();
  }

  /// Puts a group made elsewhere on the strip, as a group moved from another
  /// window arrives. A group of fewer than two is none.
  void adopt(TabGroup group) {
    if (group.ids.length < 2) return;
    for (final id in group.ids) {
      _leave(id);
    }
    _all.add(group);
    notifyListeners();
  }

  /// Lets go of [ids], whose tabs went to another window. Quietly: a group
  /// left with one tab is none.
  void forget(Iterable<String> ids) {
    for (final id in ids) {
      _leave(id);
    }
    notifyListeners();
  }

  /// Takes [id] out of its group, back into a tab of its own.
  void leave(String id) {
    appLog.add('action tab take out');
    _leave(id);
    notifyListeners();
  }

  /// A group left with one tab is no group.
  void _leave(String id) {
    final group = of(id);
    if (group == null) return;
    group.ids.remove(id);
    group.weights.remove(id);
    if (group.ids.length < 2) _all.remove(group);
  }

  /// Every tab of [group] back into a tab of its own.
  void ungroup(TabGroup group) {
    appLog.add('action tab ungroup');
    _all.remove(group);
    notifyListeners();
  }

  /// Trades [id]'s pane for the one after it, or the one before for the last.
  void swap(String id) {
    final ids = of(id)?.ids;
    if (ids == null) return;
    final at = ids.indexOf(id);
    final other = at + 1 < ids.length ? at + 1 : at - 1;
    ids[at] = ids[other];
    ids[other] = id;
    notifyListeners();
  }

  bool _along(TabGroup group, PaneDirection direction) => group.stacked
      ? direction == PaneDirection.up || direction == PaneDirection.down
      : direction == PaneDirection.left || direction == PaneDirection.right;

  static bool _back(PaneDirection direction) =>
      direction == PaneDirection.left || direction == PaneDirection.up;

  /// Whether [id]'s pane has anywhere to go on [direction]: along the
  /// group's own axis while there is a pane that way, and across it only for
  /// a group of two, which turns round.
  bool canMove(String id, PaneDirection direction) {
    final group = of(id);
    if (group == null) return false;
    if (!_along(group, direction)) return group.ids.length == 2;
    final at = group.ids.indexOf(id);
    return _back(direction) ? at > 0 : at < group.ids.length - 1;
  }

  /// Moves [id]'s pane one place on [direction]; see [canMove].
  void move(String id, PaneDirection direction) {
    if (!canMove(id, direction)) return;
    appLog.add('action pane move');
    final group = of(id)!;
    if (!_along(group, direction)) {
      group.stacked = !group.stacked;
      group.ids
        ..remove(id)
        ..insert(_back(direction) ? 0 : 1, id);
    } else {
      final at = group.ids.indexOf(id);
      final to = _back(direction) ? at - 1 : at + 1;
      group.ids[at] = group.ids[to];
      group.ids[to] = id;
    }
    notifyListeners();
  }

  /// Whether [drop] would do anything: both panes of one group, and an edge
  /// along the group's axis or, for a group of two, across it.
  bool canDrop(String id, String target, PaneDirection? edge) {
    final group = of(id);
    if (group == null || id == target || of(target) != group) return false;
    return edge == null || _along(group, edge) || group.ids.length == 2;
  }

  /// What a drag of [id]'s pane onto [target]'s does: the middle (a null
  /// [edge]) trades their places, an edge puts [id] before or after [target]
  /// when that is along the group's axis, and turns a group of two round when
  /// it is across. Anything else leaves things as they are.
  void drop(String id, String target, PaneDirection? edge) {
    if (!canDrop(id, target, edge)) return;
    final group = of(id)!;
    if (edge == null) {
      appLog.add('action pane drop');
      final a = group.ids.indexOf(id);
      final b = group.ids.indexOf(target);
      group.ids[a] = target;
      group.ids[b] = id;
      notifyListeners();
      return;
    }
    final along = _along(group, edge);
    appLog.add('action pane drop');
    if (!along) group.stacked = !group.stacked;
    group.ids.remove(id);
    final at = group.ids.indexOf(target);
    group.ids.insert(_back(edge) ? at : at + 1, id);
    notifyListeners();
  }

  /// Side by side becomes stacked, and stacked side by side.
  void flip(TabGroup group) {
    group.stacked = !group.stacked;
    notifyListeners();
  }

  /// Lets go of the tabs no longer open, [ids] being those that are. Quietly:
  /// it runs as the tabs are built.
  void keepOnly(List<String> ids) {
    for (final group in _all) {
      group.ids.removeWhere((id) => !ids.contains(id));
      group.recent.removeWhere((id) => !group.ids.contains(id));
      if (!group.ids.contains(group.focused)) group.focused = null;
    }
    _all.removeWhere((group) => group.ids.length < 2);
  }

  /// The strip's order, [ids], with each group's tabs gathered where its
  /// first pane's tab would be: a tab's id on its own, else its group.
  List<Object> slots(List<String> ids) {
    final slots = <Object>[];
    for (final id in ids) {
      final group = of(id);
      if (group == null) {
        slots.add(id);
      } else if (group.ids.first == id) {
        slots.add(group);
      }
    }
    return slots;
  }
}

/// A group's pages, each in a pane: side by side or stacked, a grip between
/// each two that drags to share the room out anew, and the focused pane
/// outlined, as tmux draws its panes.
///
/// Only the focused pane may hold focus, as only the showing tab may, so no
/// key goes to a pane that is not outlined. Touching a pane focuses it.
class TabGroupView extends StatelessWidget {
  const TabGroupView({
    super.key,
    required this.group,
    required this.pages,
    required this.focused,
    required this.onFocus,
    this.groups,
    this.onClosePane,
  });

  final TabGroup group;

  /// Where dropped panes are moved; null draws no handles.
  final TabGroups? groups;

  /// Closes one pane's tab; null draws no ×.
  final void Function(String id)? onClosePane;

  /// Every open tab's page, by id; the group shows its own.
  final Map<String, Widget> pages;

  /// The pane that holds the keys: null while the group is not showing.
  final String? focused;

  final void Function(String id) onFocus;

  /// termul's split view: its grip, its 48dp floor, its accent outline, and
  /// only the outlined pane holding focus.
  @override
  Widget build(BuildContext context) => TuiSplitView(
    axis: group.stacked ? TuiSplitAxis.vertical : TuiSplitAxis.horizontal,
    focusedId: focused,
    onFocus: onFocus,
    onWeightsChanged: group.weights.addAll,
    panes: [
      for (final id in group.ids)
        TuiSplitPane(
          id: id,
          weight: group.weightOf(id),
          child: PaneChrome(
            scope: group,
            id: id,
            shown: groups != null,
            onClose: onClosePane == null ? null : () => onClosePane!(id),
            accepts: (source, edge) =>
                groups?.canDrop(source, id, edge) ?? false,
            onDrop: (source, edge) => groups?.drop(source, id, edge),
            child: pages[id]!,
          ),
        ),
    ],
  );
}
