import 'package:flutter/widgets.dart';

import '../session/tmux.dart' show PaneDirection;
import 'ctrl_click.dart';
import 'right_click.dart';
import 'tui.dart';

/// What a terminal pane's right-click menu acts on: the click, the
/// selection, and what the pane and its tab can do. Each null where it
/// cannot, its row then shown greyed out, as iTerm2 shows its own.
class PaneMenu {
  const PaneMenu({
    required this.selected,
    required this.link,
    required this.tab,
    required this.copy,
    required this.paste,
    required this.copyLink,
    required this.openUrl,
    required this.open,
    required this.download,
    this.showDiagram,
    required this.selectAll,
    required this.clearBuffer,
    required this.reset,
  });

  /// The selection's text, or null with nothing selected.
  final String? selected;

  /// The OSC 8 hyperlink clicked or selected.
  final String? link;
  final TabActions? tab;
  final VoidCallback? copy;
  final VoidCallback paste;
  final VoidCallback? copyLink;
  final void Function(Uri url) openUrl;

  /// What a Ctrl+tap on [link] does; null where the pane can open nothing.
  final void Function(LinkCandidate link)? open;

  /// Brings a file on the host down, as the files drawer's Download does;
  /// null where the session has no files to reach.
  final void Function(String path)? download;

  /// Draws the selection as the Mermaid diagram it holds (#131); null where
  /// it holds none, or nothing here can draw one.
  final VoidCallback? showDiagram;
  final VoidCallback selectAll;
  final VoidCallback clearBuffer;
  final VoidCallback reset;
}

final _email = RegExp(r'^[\w.+-]+@[\w-]+(\.[\w-]+)+$');

/// A file on the host by its path: absolute, from home, or from here.
final _path = RegExp(r'^(/|~/|\./|\.\./)[^\s]*[^/\s]$');

/// The same, once unescaped, so it may hold spaces.
final _spacedPath = RegExp(r'^(/|~/|\./|\.\./).*[^/]$');

/// A selection that is one path with bare spaces in it.
final _bareSpaced = RegExp(r'^(/|~/|\./|\.\./)[^;|&$`<>\n\\]*[^/\s;|&$`<>\\]$');

/// iTerm2's pane menu, as far as Jeansh has each of its items, in its order.
///
/// Not here, Jeansh having nothing like them: New Window, Add Trigger, Send
/// Selection, Snippets, Annotations, Broadcast Input, Lock Pane, Bury and
/// AutoFill. New Tab and Terminal State are submenus in iTerm2; termul has
/// none, so New tab… opens a second menu where the first was, and Reset
/// terminal stands alone.
List<TuiMenuEntry<VoidCallback>> paneMenuEntries(
  BuildContext context,
  Offset at,
  PaneMenu menu,
) {
  final tab = menu.tab;
  final selected = menu.selected?.trim();
  final words = selected == null || selected.isEmpty ? null : selected;
  final single = words != null && !words.contains(RegExp(r'\s'));
  final email = single && _email.hasMatch(words) ? words : null;
  final path = single && _path.hasMatch(words) ? words : null;
  // A selection with spaces is one link only when it is a single escaped or
  // quoted path covering all of it, quotes aside: `~/my\ file.txt`, `'./a b'`.
  final found = words == null || words.contains('\n')
      ? const <LinkCandidate>[]
      : findLinks(words);
  final LinkCandidate? whole =
      words != null &&
          !single &&
          found.length == 1 &&
          found.single.kind != LinkKind.url &&
          found.single.start <= 1 &&
          words.length - found.single.end <= 1
      ? found.single
      : null;
  // A path a program printed with bare spaces, selected whole by the user:
  // nothing a shell would act on in it, so a command is never mistaken for one.
  final bare =
      words != null && !single && whole == null && _bareSpaced.hasMatch(words)
      ? words
      : null;
  final target = single
      ? (found.length == 1 ? found.single : null)
      : whole ??
            (bare == null
                ? null
                : (
                    kind: LinkKind.path,
                    target: bare,
                    line: null,
                    start: 0,
                    end: bare.length,
                  ));
  final spaced =
      whole != null &&
          whole.kind == LinkKind.path &&
          _spacedPath.hasMatch(whole.target)
      ? whole.target
      : bare;

  TuiMenuItem<VoidCallback> item(String label, VoidCallback? onTap) =>
      menuAction(label, onTap ?? () {}, enabled: onTap != null);

  final newTab = tab?.newTab;
  final open = menu.open;
  final download = menu.download;
  return [
    item(
      'New tab…',
      newTab == null
          ? null
          : () async {
              final targets = await newTab();
              if (!context.mounted || targets.isEmpty) return;
              await showActionsAt(context, at, [
                for (final (label, onTap) in targets) menuAction(label, onTap),
              ]);
            },
    ),
    const TuiMenuDivider(),
    item(
      'Search the web for selection',
      words == null
          ? null
          : () => menu.openUrl(
              Uri.https('www.google.com', '/search', {'q': words}),
            ),
    ),
    item(
      'Send email to selected address',
      email == null
          ? null
          : () => menu.openUrl(Uri(scheme: 'mailto', path: email)),
    ),
    item(
      (path ?? spaced) == null
          ? 'Download with scp'
          : 'Download ${path ?? spaced}',
      (path ?? spaced) == null || download == null
          ? null
          : () => download((path ?? spaced)!),
    ),
    item(
      'Open selection',
      target == null || open == null ? null : () => open(target),
    ),
    if (menu.showDiagram != null) item('Show as diagram', menu.showDiagram),
    const TuiMenuDivider(),
    item(
      _splitLabel(tab, 'Split pane vertically', 'beside'),
      tab?.splitSideBySide,
    ),
    item(
      _splitLabel(tab, 'Split pane horizontally', 'below'),
      tab?.splitStacked,
    ),
    item('Move into a group…', tab?.groupWith),
    item('Take out of group', tab?.takeOutOfGroup),
    item('Add to tag…', tab?.addToTag),
    item('Remove from tag', tab?.removeFromTag),
    item('Rename tab…', tab?.renameTab),
    item(tab?.moveLabel ?? 'Move to window…', tab?.moveToWindow),
    item('Swap with the next pane', tab?.swap),
    item('Move pane left', tab?.move[PaneDirection.left]),
    item('Move pane right', tab?.move[PaneDirection.right]),
    item('Move pane up', tab?.move[PaneDirection.up]),
    item('Move pane down', tab?.move[PaneDirection.down]),
    const TuiMenuDivider(),
    item('Copy', menu.copy),
    item('Paste', menu.paste),
    if (menu.copyLink != null) item('Copy link address', menu.copyLink),
    item('Select all', menu.selectAll),
    item('Clear buffer', menu.clearBuffer),
    const TuiMenuDivider(),
    item('Edit session…', tab?.editSession),
    item('Close pane', tab?.closePane),
    if (tab != null)
      menuAction('Close tab', tab.close, destructive: true)
    else
      item('Close tab', null),
    item('Restart', tab?.restart),
    const TuiMenuDivider(),
    item('Duplicate session', tab?.duplicate),
    item('Detach', tab?.detach),
    item('Close and keep running', tab?.closeKeepRunning),
    item('Attach to a session…', tab?.attach),
    item('Pane record', tab?.record),
    const TuiMenuDivider(),
    item('Reset terminal', menu.reset),
  ];
}

/// What a split item says: its own words for a tmux split; where there is no
/// tmux, that it opens a new session; while a tmux tab has no connection,
/// why it cannot yet.
String _splitLabel(TabActions? tab, String tmuxLabel, String where) {
  if (tab == null) return tmuxLabel;
  final wait = tab.splitWait;
  if (wait != null) return '$tmuxLabel ($wait)';
  if (tab.splitReconnect) {
    return tmuxLabel.replaceFirst('Split pane', 'Reconnect and split');
  }
  if (tab.splitInGroup) return 'Open a new session $where';
  return tmuxLabel;
}
