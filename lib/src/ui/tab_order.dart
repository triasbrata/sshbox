import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../telemetry/app_log.dart';
import 'tab_groups.dart';

/// Where the tab strip sits: along the top, as it always has, or down the
/// left or right edge. A phone-width window keeps Top whatever is chosen.
enum TabPosition { top, left, right }

/// The app's one choice of [TabPosition], saved for the next start.
class TabPositionSetting extends ValueNotifier<TabPosition> {
  TabPositionSetting() : super(TabPosition.top);

  static const _key = 'sshbox.tabs.position';

  /// Where a window narrower than this keeps the top strip.
  static const double narrowBelow = 600;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString(_key);
    value =
        TabPosition.values.where((p) => p.name == name).firstOrNull ??
        TabPosition.top;
  }

  Future<void> choose(TabPosition position) async {
    value = position;
    appLog.add('setting tab position ${position.name}');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, position.name);
  }
}

final tabPosition = TabPositionSetting();

/// [ids] (the tabs in their natural order) laid out as [order] — stable keys
/// of the tabs, as the user last dragged them — says. A tab [order] does not
/// name, one opened since, goes right after the tab before it in the natural
/// order, so a file stays beside its shell wherever the shell was dragged to.
/// With no [order] the natural order is kept.
List<String> applyTabOrder(
  List<String> ids,
  String Function(String id) keyOf,
  List<String> order,
) {
  if (order.isEmpty) return ids;
  final rank = {for (final (i, key) in order.indexed) key: i};
  final known = ids.where((id) => rank.containsKey(keyOf(id))).toList()
    ..sort((a, b) => rank[keyOf(a)]!.compareTo(rank[keyOf(b)]!));
  final result = [...known];
  String? before;
  for (final id in ids) {
    if (rank.containsKey(keyOf(id))) {
      before = id;
      continue;
    }
    final at = before == null ? 0 : result.indexOf(before) + 1;
    result.insert(at, id);
    before = id;
  }
  return result;
}

/// Keys made unique: a key met again gets `#2`, `#3`… so two tabs with the
/// same stable key (two pages open on one address) keep an order apiece.
Map<String, String> uniqueKeys(Map<String, String> keyOfId) {
  final seen = <String, int>{};
  return {
    for (final e in keyOfId.entries)
      e.key: () {
        final n = seen.update(e.value, (n) => n + 1, ifAbsent: () => 1);
        return n == 1 ? e.value : '${e.value}#$n';
      }(),
  };
}

/// [slots] (a tab's id on its own, or a [TabGroup]) with the slot at [from]
/// moved to the place [to] names, counted in the list as it was; the ids that
/// come out, a group's tabs together in pane order.
List<String> moveSlot(List<Object> slots, int from, int to) {
  final list = [...slots];
  final slot = list.removeAt(from);
  final at = to > from ? to - 1 : to;
  list.insert(at.clamp(0, list.length), slot);
  return [
    for (final s in list)
      if (s is TabGroup) ...s.ids else s as String,
  ];
}
