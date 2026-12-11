import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBindingObserver;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm2/xterm.dart';

import '../chat/claude_chat.dart';
import '../chat/outbox.dart';
import '../data/host_repository.dart';
import '../data/known_host_store.dart';
import '../data/secret_store.dart';
import '../db/db_session.dart';
import '../files/file_browser.dart';
import '../models/host_profile.dart';
import '../models/os_info.dart';
import '../notifications/direct_notify.dart';
import '../notifications/notify_key.dart';
import '../git/git_diff.dart';
import '../git/git_repo.dart';
import 'authorize_key.dart' as authorize;
import 'clipboard_terminal.dart';
import 'duplicate_command.dart';
import 'local_process.dart';
import 'isolate_transport.dart';
import 'local_transport.dart';
import 'open_command.dart';
import 'open_request.dart';
import 'tailnet_forwarder.dart';
import 'terminal_session.dart';
import 'tmux.dart';
import '../telemetry/app_log.dart';
import 'tab_tag.dart';

/// A local file waiting to go to the host — from the picker, or handed to us
/// by another app through the share sheet.
typedef SharedFile = ({String path, String name});

/// Makes the transport one connect goes through, handed that attempt's host
/// key question and sign-in banner hook: SSH's own, unless a test brings a
/// stand-in.
typedef TransportMaker = SessionTransport Function(
  Future<bool> Function(HostKeyCheck check)? confirmHostKey,
  void Function(String banner) onAuthBanner,
);

/// One of this machine's own shells, which are saved nowhere: the host a tab
/// of it runs on, and what the tab connects through — see `LocalTransport`.
typedef LocalShell = ({HostProfile host, TransportMaker transport});

/// Posts a notification that opens [hostId] when tapped, as a push does:
/// `NotificationGateway.showForHost`.
typedef ShowNotification = Future<void> Function({
  required String hostId,
  required String title,
  required String body,
});

/// What a session's terminal is running on the host, as
/// [LiveSession.foreground] reads it: whether the shell itself has the
/// terminal — sitting at a prompt rather than running something — the name of
/// whatever does (`claude`, `vim`, or the shell's own), and that program's
/// working directory.
typedef Foreground = ({bool shellInForeground, String program, String cwd});

/// [Foreground] and the foreground program's whole command line, for
/// Duplicate session: [argv] is null when nothing but the shell is there.
/// [exact] is false when the line is a program name alone, or a host without
/// `/proc` that can only print its arguments joined by spaces: such a line is
/// shown, never run unasked.
typedef ForegroundCommand = ({
  bool shellInForeground,
  String program,
  String cwd,
  List<String>? argv,
  bool exact,
});

/// One terminal that outlives the widget showing it.
///
/// The [Terminal] holds the scrollback, so it must be owned here rather than
/// inside a `State`. Creating it in the page meant navigating back disposed it
/// and threw the session away — which is precisely what "return me to my
/// session" has to avoid.
class LiveSession extends ChangeNotifier {
  LiveSession({
    required this._host,
    bool Function(int port)? forwardedElsewhere,
    this._transport,
    this._notifyKeys,
    this._onNotify,
    OpenSecretRing? openRing,
    this._writeLocalOpenSecret,
    String? tmuxName,
    bool restored = false,
    bool pickTmux = false,
  }) : _openRing = openRing ?? OpenSecretRing(),
       _tmuxName = tmuxName ?? _newTmuxName(),
       _autoConnect = restored,
       _restored = restored,
       _pickTmux = pickTmux,
       // A name the app did not make is only ever joined, however the tab
       // came by it — Attach, or a tab brought back that Attach once opened —
       // so nothing ever makes a session under somebody else's name.
       _attachTmuxOnly =
           pickTmux ||
           (tmuxName != null && !tmuxNamePattern.hasMatch(tmuxName)),
       _checkTmux = restored {
    forwarder = TailnetForwarder(
      onChanged: _notify,
      forwardedElsewhere: forwardedElsewhere,
    );
    // Wired up front, not at connect time: the view reports its size during
    // the first layout, which happens before the shell exists.
    _wireTerminal();
  }

  HostProfile _host;

  /// Makes what [connect] opens the shell with, when a test hands one in.
  /// Otherwise each attempt makes its own SSH transport. Either way it
  /// carries that attempt's host key and banner callbacks.
  final TransportMaker? _transport;

  /// Handed on to a session opened beside this one — a tmux session attached
  /// from this tab's menu — so a local shell's tab attaches over a local
  /// shell rather than reaching for SSH.
  TransportMaker? get transport => _transport;

  /// The relay keys, one per host, read at every connect: see
  /// [SessionManager.notifyKeys].
  final NotifyKeys? _notifyKeys;

  /// Shows what a host sent down this session's connection: see
  /// [SessionManager.onNotify].
  final ShowNotification? _onNotify;

  HostProfile get host => _host;

  /// Replaced when the saved profile changes while this session is open —
  /// see [SessionManager.updateHost].
  set host(HostProfile value) {
    _host = value;
    _syncForwarding();
    _notify();
  }

  /// Puts servers started in this session on the tailnet, when the host is
  /// set to. Outlives reconnects, so a server keeps its address across a
  /// dropped connection.
  late final TailnetForwarder forwarder;

  /// Forwarding follows the host's switch while connected, so turning it off
  /// takes the ports off the tailnet now rather than at the next connect.
  void _syncForwarding() {
    final session = _session;
    if (host.forwardPorts && isConnected && session is CommandCapable) {
      forwarder.start(session as CommandCapable);
    } else {
      forwarder.stop();
    }
  }

  /// Names this session among the others on the same host — a host can have
  /// several shells open at once, so its own id cannot tell their tabs apart.
  final int id = _nextId++;
  static int _nextId = 0;

  /// 10k lines: enough to scroll back through a build log, small enough not to
  /// strain a phone's memory. Every tmux pane gets the same.
  ///
  /// Every key a hardware keyboard sends is turned into bytes by this input
  /// handler, which makes it the one place to change what a key means. The
  /// kitty handler goes first so a program that has switched that protocol on
  /// still gets the protocol's own encoding, and a key's release goes only to
  /// a program that asked for it: see [_ReleaseOnlyIfAsked].
  ///
  /// And a program may copy to the clipboard but never read it: see
  /// [ClipboardTerminal].
  Terminal _newTerminal() => ClipboardTerminal(
    maxLines: 10000,
    onPrivateOSC: (code, args) => openRequests.handle(code, args),
    inputHandler: const _ReleaseOnlyIfAsked(
      CascadeInputHandler([
        KittyKeyboardInputHandler(),
        _ShiftEnterInputHandler(),
        defaultInputHandler,
      ]),
    ),
  );

  /// The shell's terminal, and in tmux mode the one shown until tmux is up.
  late final Terminal _terminal = _newTerminal();

  /// What a `jeansh <file>` in this session's terminals asks for, and the
  /// secret that tells it from a program printing the same bytes: see
  /// [OpenRequests]. [onOpenPath] is where an accepted path goes.
  late final openRequests = OpenRequests(
    ring: _openRing,
    onOpen: (path) => onOpenPath?.call(path),
    onRefused: () => onOpenRefused?.call(),
    onDropped: (count, why) => onOpenDropped?.call(count, why),
  );

  /// The secrets this host's connections made, shared by every tab on it.
  final OpenSecretRing _openRing;

  /// Writes a secret into this machine's `~/.config/jeansh`, for a local
  /// shell; null where there is nothing to write (a test, a phone).
  final void Function(String secret)? _writeLocalOpenSecret;
  void Function(String path)? onOpenPath;

  /// Said when a request has the command's shape and fails its checks.
  void Function()? onOpenRefused;

  /// Said when requests were right and not opened: how many, and why.
  void Function(int count, String reason)? onOpenDropped;

  /// Said when `jeansh` could not be set up, or was left alone: what, in
  /// words for the user.
  void Function(String message)? onOpenProblem;

  /// The terminal keystrokes go to: the shell's, or in tmux mode the focused
  /// pane's. What the key bar, the magic key and the upload all act on.
  Terminal get terminal => _tmux?.focused?.terminal ?? _terminal;

  /// This tab's tmux session, while one is attached — see [HostProfile.useTmux].
  TmuxSession? get tmux => _tmux;
  TmuxSession? _tmux;

  /// What the tmux session is called on the host. Made once per tab and kept
  /// across reconnects, which is what brings a dropped connection back to the
  /// same panes, and saved with the tab, which brings it back after the app
  /// restarts: see [SessionManager.restoreTabs]. Random rather than [id],
  /// which restarts with the app: a new tab must not land in a session left
  /// behind by an earlier run, or by another device.
  ///
  /// Or the name of a session already on the host, which Attach picked:
  /// then set once the host has been asked, see [_pickTmux].
  String get tmuxName => _tmuxName;
  String _tmuxName;
  static final _random = math.Random();
  static String _newTmuxName() =>
      'sshbox-${_random.nextInt(1 << 32).toRadixString(36)}';

  /// What the app's own tmux names look like: what [_newTmuxName] makes, and
  /// what tells a tab's session from one the user made by hand.
  static final tmuxNamePattern = RegExp(r'^sshbox-[0-9a-z]+$');

  /// Whether this tab's tmux session is one the app made, which its ✕ ends,
  /// as closing a tab always has. One the user made by hand, and joined
  /// through Attach, is left running when its tab closes: it was never the
  /// app's to end, and it may be somebody's whole day's work, at a terminal
  /// that is still attached to it.
  bool get ownTmux => tmuxNamePattern.hasMatch(_tmuxName);

  /// Whether [name] may be used as a tmux session name — of a tab brought
  /// back from an earlier run, whose name was Attach's pick as easily as the
  /// app's own.
  ///
  /// The name goes into a command on the host, but as a quoted argument and
  /// never as script (see `TmuxSession.quoteArgument`), so there is nothing
  /// to match a pattern against. What is left is that it has to be a name
  /// tmux could have: not empty, no control character — tmux stores those as
  /// escapes rather than as themselves — and short enough to be one.
  ///
  /// And one tmux can be asked for by name at all. A target starting with
  /// `$` is read as a session's id before it is read as a name, `=` or no
  /// `=`: measured on tmux 3.2a, a session named `$1` answers to `=$1` as
  /// the session whose id is $1, which is another one, and `$99` or `$$`
  /// answer to nothing. tmux writes `$` out as `\$` where a letter or `{`
  /// follows, which is why `$HOME` is safe and `$1` is not.
  static bool tmuxNameAllowed(String name) =>
      name.isNotEmpty &&
      name.length <= 256 &&
      !name.startsWith(r'$') &&
      !RegExp(r'[\x00-\x1f\x7f]').hasMatch(name);

  /// Brought back from an earlier run and not connected since: see
  /// [takeAutoConnect].
  bool _autoConnect;

  /// Brought back from an earlier run and not connected since — shown and
  /// its sheet closed, or its connect failed, as much as never shown. What a
  /// tap on its host's card comes back to rather than opening another tab
  /// beside it: see [SessionManager.restoredTab].
  bool get restored => _restored;
  bool _restored;

  /// Whether the next connect asks the host if [tmuxName] is still there
  /// before attaching, which would otherwise make a new one: a tab brought
  /// back from an earlier run, until it has connected.
  bool _checkTmux;

  /// Whether this tab joins a tmux session that was already running — what
  /// Attach opens — rather than making one of its own. It attaches and never
  /// creates, so a session gone since it was picked is said out loud instead
  /// of coming back as an empty one under the same name; and it keeps
  /// [_checkTmux] on, so every reconnect asks first and the tab offers to
  /// start a new session rather than quietly doing it.
  bool _attachTmuxOnly;

  /// Whether the next connect asks which of the host's tmux sessions to
  /// join, rather than knowing: Attach, from a tab or from a host's card. The
  /// question is [connect]'s `pickTmux`, asked once the connection is up.
  bool _pickTmux;

  /// Whether this tab has let its tmux session go on purpose — Detach —
  /// so [dispose] must leave it running. Set by [detach] alone.
  bool _detached = false;

  /// Whether letting this tab go ends its tmux session: only the ✕, only on
  /// a session the app made. Detach never does, and neither does closing a
  /// tab on a session somebody made by hand: see [ownTmux].
  bool get _killsTmux => !_detached && ownTmux && !keepTmuxOnClose();

  /// [_killsTmux], for a test.
  @visibleForTesting
  bool get killsTmuxOnClose => _killsTmux;

  /// Whether closing a tab leaves its tmux session running on the host
  /// rather than ending it: Settings' "Closing a tmux tab". A getter the app
  /// points at the setting, so this layer reads no UI.
  static bool Function() keepTmuxOnClose = () => false;

  /// How many tmux sessions a host may have before [onManyTmuxSessions] is
  /// told; 0 is never. Pointed at Settings by the app.
  static int Function() tmuxSessionLimit = () => 0;

  /// Told once per host per run, after a connect, that the host has [count]
  /// tmux sessions, more than the limit.
  static void Function(LiveSession session, int count)? onManyTmuxSessions;

  static final Set<String> _reminded = {};

  /// Forgets which hosts have been told, for a test.
  @visibleForTesting
  static void resetReminders() => _reminded.clear();

  /// Counts the host's tmux sessions, attached or not, over the connection
  /// just made, and says so when there are more than the limit. Never
  /// blocks the connect, and never says it twice for one host in a run: a
  /// failed count is left for the next connect to try again.
  Future<void> _remindIfMany(CommandCapable commands) async {
    final limit = tmuxSessionLimit();
    if (limit <= 0 || _reminded.contains(host.id)) return;
    try {
      final lines = await commands.run(TmuxSession.list).toList();
      final count = TmuxSession.parseList(lines).length;
      if (_disposed || count <= limit || !_reminded.add(host.id)) return;
      onManyTmuxSessions?.call(this, count);
    } catch (_) {
      // Nothing to say about a count that could not be had.
    }
  }

  /// The connection a Resume question is being asked over, while it is.
  TerminalSession? _pickSession;

  /// Ends the tmux session [name] from the Resume list and lists what is
  /// left, or null when this tab is not asking or the host would not say.
  Future<List<TmuxSessionInfo>?> endTmuxSession(String name) async {
    final session = _pickSession;
    if (session is! CommandCapable || !tmuxNameAllowed(name)) return null;
    try {
      await (session as CommandCapable).run(TmuxSession.end(name)).toList();
      final lines = await (session as CommandCapable)
          .run(TmuxSession.list)
          .toList();
      return TmuxSession.parseList(lines);
    } catch (_) {
      return null;
    }
  }

  bool _tmuxGone = false;

  /// This tab's tmux session is no longer on the host: it restarted, or the
  /// session was ended there. [startNewTmux] makes a new one instead.
  bool get tmuxGone => _tmuxGone;

  /// Resume found no tmux session at all on the host, and said nothing else
  /// is wrong: [startNewTmux] makes a new one instead.
  bool _tmuxNone = false;
  bool get tmuxNone => _tmuxNone;

  /// Resume made this tab's host use tmux for this tab alone, the saved host
  /// having it off: saved with the tab, so it comes back attached to the same
  /// session after a restart rather than as a plain shell.
  bool tmuxForced = false;

  /// True once, for a tab brought back from an earlier run that has not
  /// connected since: what makes it connect the first time it shows.
  bool takeAutoConnect() {
    final auto = _autoConnect;
    _autoConnect = false;
    return auto;
  }

  /// Gives up on the tmux session that went: the next connect makes a new one
  /// under the same name — including one this tab had only attached to, the
  /// user having been told it is no longer there and asked for a new one.
  ///
  /// A session the user had made by hand is the exception: the new one is
  /// the app's own, under a name of its own, so it is recorded, and the ✕
  /// ends it, like any other the app made.
  void startNewTmux() {
    if (!ownTmux) _tmuxName = _newTmuxName();
    _checkTmux = false;
    _attachTmuxOnly = false;
    _pickTmux = false;
    _tmuxGone = false;
    _tmuxNone = false;
  }

  /// Files that were open over this session when the app last went away,
  /// opened again once it connects: a file tab reads through the connection.
  final List<String> _restoredFiles = [];

  /// Why this host's tmux could not be used, for the page to say once.
  String? _tmuxProblem;

  /// Hands the reason over and forgets it, so it is said once per connect.
  String? takeTmuxProblem() {
    final problem = _tmuxProblem;
    _tmuxProblem = null;
    return problem;
  }

  /// A paste tmux refused, for the page to say once: a paste that did not
  /// arrive must never look as if it did.
  String? _pasteProblem;

  String? takePasteProblem() {
    final problem = _pasteProblem;
    _pasteProblem = null;
    return problem;
  }

  void _pasteFailed(String message) {
    _pasteProblem = message;
    _notify();
  }

  /// Set by the page while it is on screen, so armed key-bar modifiers can be
  /// folded into outgoing keystrokes. Lives here as a hook rather than a
  /// dependency so this layer never has to import UI code.
  String Function(String data)? outputTransform;

  TerminalSession? _session;
  StreamSubscription<String>? _outputSubscription;
  String? _error;
  String? _remoteTitle;
  bool _connecting = false;
  bool _wired = false;
  bool _disposed = false;

  /// Whether [dispose] has run: a listener must not be added to, or removed
  /// from, a session that has.
  bool get isDisposed => _disposed;

  final _gone = Completer<void>();

  /// Completes as [dispose] runs, for what has to close with the session —
  /// a connect sheet — without a notify that every listener would hear.
  Future<void> get whenDisposed => _gone.future;
  (int columns, int rows) _size = (80, 24);

  /// Teardown is asynchronous but [dispose] is not, so every notify has to be
  /// guarded — otherwise closing a session throws "used after being disposed"
  /// once the pending disconnect finishes.
  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  /// Text the server sent during authentication, if any.
  String? _authBanner;

  /// A link pulled out of that text. Tailscale SSH uses this to make the user
  /// prove who they are in a browser before letting the session through.
  Uri? _authUrl;

  static final _urlPattern = RegExp(r'https?://\S+');

  bool get connecting => _connecting;
  String? get error => _error;
  String? get authBanner => _authBanner;
  Uri? get authUrl => _authUrl;

  /// Pulls the first link out of an authentication banner.
  ///
  /// Tailscale SSH's check arrives as prose with a URL in the middle of it,
  /// so there is no structure to rely on beyond finding the link.
  static Uri? extractAuthUrl(String banner) {
    final match = _urlPattern.firstMatch(banner);
    if (match == null) return null;
    // Trailing punctuation is common when the URL ends a sentence.
    final raw = match.group(0)!.replaceAll(RegExp(r'[.,;:)\]]+$'), '');
    return Uri.tryParse(raw);
  }

  /// Where the transport hands over what the server said.
  void _onAuthBanner(String banner) {
    _authBanner = banner.trim();
    _authUrl = extractAuthUrl(banner);
    _notify();
  }

  String? get remoteTitle => _remoteTitle;
  String get title => _remoteTitle ?? host.displayName;

  /// True only while a shell is actually attached — what the host list uses to
  /// decide between "resume" and "connect".
  bool get isConnected => _session?.status.value == SessionStatus.connected;

  /// True once the shell has gone — closed by the far end, dropped, never
  /// reached, or given up on — as opposed to not having been asked for yet.
  bool get ended =>
      !isConnected && !_connecting && (_session != null || _error != null);

  final List<String> _openFiles = [];

  /// Absolute paths of the files opened from the drawer, in tab order. They
  /// are read over this session, so they cannot outlive it — closing the
  /// shell takes its file tabs with it.
  List<String> get openFiles => List.unmodifiable(_openFiles);

  /// Opening a file already on the strip is a no-op: it selects the tab that
  /// is already there rather than stacking a second copy of the same file.
  void openFile(String path) {
    if (_openFiles.contains(path)) return;
    _openFiles.add(path);
    _notify();
  }

  void closeFile(String path) {
    if (_openFiles.remove(path)) _notify();
  }

  bool _chatOpen = false;

  /// Whether this session has a chat tab beside its shell. At most one: it is
  /// this host's one conversation, not a document there can be several of.
  bool get chatOpen => _chatOpen;

  /// Whether Claude can be run beside the shell at all — a transport that
  /// carries only a terminal, as mosh does, cannot.
  ///
  /// This machine's own shells can too: Claude runs beside them as a process
  /// of its own, as it does on an exec channel — but for PowerShell, where
  /// [chatRefusal] says to open a WSL shell.
  bool get canChat => _session is ChannelCapable;

  /// The connection whose Claude Code passed [chatRefusal]. Asked once a
  /// connection, since a version does not change under a session unless it
  /// is upgraded — and a refusal is not kept, so after an upgrade the next
  /// tap asks again without a reconnect.
  Object? _claudeFitOn;

  /// Why chat cannot open on this host — no Claude Code, or one older than
  /// [ClaudeChat.minimumVersion] — or null when it can.
  Future<String?> chatRefusal() async {
    final session = _session;
    if (session is! ChannelCapable || !isConnected) return 'Not connected.';
    if (identical(_claudeFitOn, session)) return null;
    final String output;
    try {
      final channel = await (session as ChannelCapable).open(
        ClaudeChat.versionCommand(),
      );
      try {
        output = await utf8.decoder
            .bind(channel.output)
            .join()
            .timeout(const Duration(seconds: 20));
      } finally {
        channel.close();
      }
    } catch (error) {
      return 'Could not ask the host which Claude Code it has: $error';
    }
    final why = ClaudeChat.versionRefusal(output);
    if (why == null) _claudeFitOn = session;
    return why;
  }

  /// Starts [command] on the host beside the shell, in raw bytes both ways:
  /// what the jeansh-agent install runs. Throws where the connection is down
  /// or cannot carry one.
  Future<CommandChannel> openChannel(String command) async {
    final session = _session;
    if (session is! ChannelCapable || !isConnected) {
      throw const SshSessionException('Not connected.');
    }
    return (session as ChannelCapable).open(command);
  }

  /// A command with a terminal of its own on the host, beside the shell:
  /// Agent mode's tmux under an agent. Throws where the connection is down or
  /// cannot carry one. Its size is the one it opens at.
  Future<CommandChannel> openPty(
    String command, {
    int columns = 120,
    int rows = 24,
  }) async {
    final session = _session;
    if (session is! TerminalChannelCapable || !isConnected) {
      throw const SshSessionException('Not connected.');
    }
    return (session as TerminalChannelCapable).openTerminal(
      command,
      columns: columns,
      rows: rows,
    );
  }

  ClaudeChat? _chat;

  /// The conversation the chat tab shows, made the first time it is asked
  /// for and kept until the tab closes.
  ///
  /// It outlives a reconnect: the process on the host dies with the
  /// connection, but what was said is here, and its [ClaudeChat.restart]
  /// resumes the same conversation on the new one by its id.
  ClaudeChat get chat => _chat ??= ClaudeChat(
    open: (command) async {
      final session = _session;
      if (session is! ChannelCapable || !isConnected) {
        throw const SshSessionException('Not connected.');
      }
      return (session as ChannelCapable).open(command);
    },
    // A terminal of its own on the host, for typing into a running session
    // through `claude attach`, which will not run without one.
    openTerminal: (command) async {
      final session = _session;
      if (session is! TerminalChannelCapable || !isConnected) {
        throw const SshSessionException('Not connected.');
      }
      return (session as TerminalChannelCapable).openTerminal(command);
    },
    cwd: host.fileRoot.trim().isEmpty ? null : host.fileRoot,
    // The plan's usage is the host account's: chats on one host share it.
    hostKey: host.id,
    // Every message is kept on this device until the session records it.
    outbox: OutboxStore.shared,
    // Lets a message that waits for a reconnect wait for it, rather than use
    // up its retries against a connection that is being made again.
    connected: () => isConnected,
  );

  void openChat() {
    if (_chatOpen) return;
    _chatOpen = true;
    _notify();
  }

  /// Closing the tab takes the conversation with it: the process on the host
  /// is ended, and what was said goes with it, as a shell's tab does.
  void closeChat() {
    if (!_chatOpen) return;
    _chatOpen = false;
    _chat?.dispose();
    _chat = null;
    _notify();
  }

  bool _gitOpen = false;

  /// Whether this session has a git tab beside its shell. At most one, as the
  /// chat is: it is this host's repositories, and the picker inside it is how
  /// you move between them.
  bool get gitOpen => _gitOpen;

  /// Puts [publicLine] on this host's `~/.ssh/authorized_keys`, over the
  /// connection that is already up, as Termius's key install does.
  Future<authorize.AuthorizeResult> authorizeKey(String publicLine) async {
    final session = _session;
    if (session == null || !isConnected) {
      throw const authorize.AuthorizeKeyException(
        'Not connected\nReconnect this tab, then try again.',
      );
    }
    return await authorize.authorizeKey(session, publicLine);
  }

  /// Signs in to [draft] with only the key [pem], on a connection of its own
  /// that is closed again at once, to prove a key just installed works.
  /// Null when it signed in, otherwise why not. The key is held in memory for
  /// the test and written nowhere; a host key not already trusted is refused,
  /// as this session's own check already pinned it.
  Future<String?> testKeySignIn(
    HostProfile draft,
    String pem,
    String passphrase,
  ) async {
    final secrets = InMemorySecretStore();
    await secrets.write(SecretKeys.privateKey(draft.id), pem);
    await secrets.write(SecretKeys.passphrase(draft.id), passphrase);
    final transport =
        _transport?.call(null, (_) {}) ?? IsolateTransport(onAuthBanner: (_) {});
    TerminalSession? opened;
    try {
      opened = await transport
          .connect(
            host: draft.copyWith(authMethod: SshAuthMethod.privateKey),
            secrets: secrets,
            columns: 80,
            rows: 24,
            shell: false,
          )
          .timeout(const Duration(seconds: 25));
      return null;
    } on TimeoutException {
      return 'The host did not answer in time.';
    } on SshSessionException catch (error) {
      return error.message;
    } on Object {
      return 'The host refused it.';
    } finally {
      try {
        await opened?.dispose();
      } on Object {
        // Closing a test connection is not the user's business.
      }
    }
  }

  /// Whether git can be run beside the shell at all. A transport that carries
  /// only a terminal cannot, and the key bar's button is dead there.
  bool get canGit => _session is CommandCapable;

  GitRepos? _repos;

  /// The repositories the git tab shows, found the first time it is asked for
  /// and kept until the tab closes. Rooted at the host's file tree root when
  /// it has one, so a host that opens in `~/projects` looks for repositories
  /// there rather than across the whole home.
  GitRepos get repos => _repos ??= GitRepos(
    run: (command) {
      final session = _session;
      if (session is! CommandCapable || !isConnected) {
        throw const SshSessionException('Not connected.');
      }
      return (session as CommandCapable).run(command);
    },
    start: host.fileRoot.trim().isEmpty
        ? GitRepos.loginHome
        : host.fileRoot.trim(),
  );

  void openGit() {
    if (_gitOpen) return;
    _gitOpen = true;
    _notify();
  }

  void closeGit() {
    if (!_gitOpen) return;
    _gitOpen = false;
    _repos?.dispose();
    _repos = null;
    _notify();
  }

  final List<GitDiff> _diffs = [];

  /// The diffs opened from this session's git panel, in tab order. Each is a
  /// file tab of its own holding what git printed; the panel keeps the lists,
  /// and a diff outlives the panel that opened it, since it runs its own
  /// command over this session rather than through the panel.
  List<GitDiff> get diffs => List.unmodifiable(_diffs);

  /// Opening a diff already on the strip goes back to its tab rather than
  /// stacking a second copy, the way opening a file does.
  void openDiff(GitDiff diff) {
    if (_diffs.any((open) => open.key == diff.key)) return;
    _diffs.add(diff);
    _notify();
  }

  void closeDiff(String key) {
    final before = _diffs.length;
    _diffs.removeWhere((open) => open.key == key);
    if (_diffs.length != before) _notify();
  }

  final List<WebTab> _webTabs = [];

  /// The web pages opened from links in this session, in tab order. They sit
  /// beside its shell and close with it, but need nothing of its connection
  /// — the phone fetches them itself — so a reconnect leaves them open.
  List<WebTab> get webTabs => List.unmodifiable(_webTabs);

  /// A link already showing in one of this session's tabs returns that tab
  /// rather than opening a second, as a file does.
  ///
  /// The session's own sign-in link, opened while it waits at that sign-in,
  /// is the sign-in prompt's Open link, in the connect sheet or on the
  /// shell's page. Its tab closes once the session is through, and whoever
  /// was still on it lands back in the shell they were signing in for.
  WebTab openWeb(Uri url) {
    final open = _webTabs.where((tab) => tab.url == url).firstOrNull;
    if (open != null) return open;
    final tab = WebTab._(url).._signIn = _connecting && url == _authUrl;
    _webTabs.add(tab);
    _notify();
    return tab;
  }

  /// An HTML file on the host, shown in a web tab. Asked for again, it goes
  /// back to the tab it already has. Never saved: see [_savedUrl].
  WebTab openHtml(String path) {
    final open = _webTabs.where((tab) => tab.htmlPath == path).firstOrNull;
    if (open != null) return open;
    final tab = WebTab._(Uri.parse('about:blank'))
      ..htmlPath = path
      .._title = path.split('/').last;
    _webTabs.add(tab);
    _notify();
    return tab;
  }

  void closeWeb(WebTab tab) {
    if (_webTabs.remove(tab)) _notify();
  }

  /// Where a web tab's page has got to, as its view reports it, so the strip
  /// names the tab after it.
  void updateWeb(WebTab tab, {required Uri url, String? title}) {
    if (tab._url == url && tab._title == title) return;
    tab
      .._url = url
      .._title = title ?? (tab.htmlPath == null ? null : tab._title);
    _notify();
  }

  /// The host's own name for itself, cut at the first dot: what a default
  /// bash `\h` or zsh `%m` prompt shows, so `DESKTOP-L2EPDPG` where the host
  /// list says "WSL via tailnet". Asked for when the connection comes up
  /// rather than when a tab is drawn, so a file opened straight away already
  /// has it. Forgotten with the connection: an edited profile's next one may
  /// reach another machine.
  String? _hostname;

  /// A file tab's host: the machine's own name once it has said it, and the
  /// host list's until then, or for good on a host that cannot say.
  String get fileTabHost => _hostname ?? host.displayName;

  /// A file tab's name: [fileTabHost], then the file.
  String fileTabTitle(String path) =>
      '$fileTabHost · ${RemotePath.basename(path)}';

  /// A diff tab's name, the same way: [fileTabHost], then what the diff calls
  /// itself — "main.dart · diff". A key with no diff left can only be a tab
  /// on its way out.
  String diffTabTitle(String key) {
    final diff = _diffs.where((open) => open.key == key).firstOrNull;
    return '$fileTabHost · ${diff?.title ?? 'diff'}';
  }

  void _wireTerminal() {
    if (_wired) return;
    _wired = true;

    _terminal.onTitleChange = (title) {
      _remoteTitle = title;
      _notify();
    };

    _terminal.onResize = (width, height, pixelWidth, pixelHeight) {
      _size = (width, height);
      _session?.resize(width, height, pixelWidth, pixelHeight);
    };

    _terminal.onOutput = (data) {
      final transformed = outputTransform?.call(data) ?? data;
      if (_holdInput(transformed)) return;
      _session?.send(transformed);
    };
  }

  /// The most input held while a shell is still being connected: 64 KB.
  static const heldInputLimit = 64 * 1024;

  /// What was typed, pasted or tapped before the channel was ready, in order,
  /// for [_releaseInput] to write once it is.
  final _held = <String>[];

  /// True from the start of a connect until its shell is up or it is over.
  bool _holdingInput = false;
  int _heldSize = 0;
  bool _heldOverflow = false;

  String? _inputProblem;

  /// Says, once, that input never reached the shell (or only part of it did),
  /// for the page to show: input that vanishes must not look as if it went.
  String? takeInputProblem() {
    final problem = _inputProblem;
    _inputProblem = null;
    return problem;
  }

  /// Holds [data] and returns true while a connect is on its way and nothing
  /// can take it yet. Past [heldInputLimit] the rest is dropped, and said.
  bool _holdInput(String data) {
    if (!_holdingInput) return false;
    if (_heldSize + data.length > heldInputLimit) {
      _heldOverflow = true;
    } else {
      _held.add(data);
      _heldSize += data.length;
    }
    return true;
  }

  /// The shell is up: what was held goes in, in order.
  void _releaseInput() {
    _holdingInput = false;
    final held = List.of(_held);
    final overflow = _heldOverflow;
    _held.clear();
    _heldSize = 0;
    _heldOverflow = false;
    for (final data in held) {
      sendRaw(data);
    }
    if (overflow) {
      _inputProblem =
          'Too much was typed before the shell was ready: '
          'part of it was not sent.';
    }
  }

  /// The connect failed or was given up on: what was held is dropped, never
  /// typed into a later connection, and the user is told.
  void _dropInput() {
    _holdingInput = false;
    final any = _held.isNotEmpty || _heldOverflow;
    _held.clear();
    _heldSize = 0;
    _heldOverflow = false;
    if (any) {
      _inputProblem = 'What you typed was not sent: the shell did not start.';
    }
  }

  /// Bumped by every connect and by [abandon], so a connect that comes
  /// through after it was given up on lets its connection go rather than
  /// taking over the tab.
  int _attempt = 0;

  /// Connects if there is no live shell, and does nothing while one is up or
  /// on its way.
  ///
  /// [pickTmux] is Attach's question, for a tab made to ask it: which of the
  /// tmux sessions on the host to join, given every one there is. Null from
  /// it, or no question to ask, and nothing is joined.
  Future<void> connect({
    required SecretStore secrets,
    Future<bool> Function(HostKeyCheck check)? confirmHostKey,
    Future<String?> Function(List<TmuxSessionInfo> found)? pickTmux,
    (int columns, int rows)? size,
  }) async {
    if (isConnected || _connecting) return;
    _autoConnect = false;

    _wireTerminal();
    if (size != null) _size = size;

    final attempt = ++_attempt;
    bool current() => attempt == _attempt && !_disposed;
    _connecting = true;
    _holdingInput = true;
    appLog.add(
      'connect: session $id start'
      '${isLocalHostId(host.id) ? ' local' : ' ssh'}${host.useTmux ? ' tmux' : ''}',
    );
    _error = null;
    _tmuxNone = false;
    _authBanner = null;
    _authUrl = null;
    _notify();

    try {
      // A banner for an attempt given up on is not this one's sign-in.
      void banner(String text) {
        if (current()) _onAuthBanner(text);
      }

      final askedKey = confirmHostKey == null
          ? null
          : (HostKeyCheck check) {
              appLog.add('connect: session $id host key prompt shown');
              return confirmHostKey(check);
            };
      final transport =
          _transport?.call(askedKey, banner) ??
          IsolateTransport(confirmHostKey: askedKey, onAuthBanner: banner);
      // The key this host's servers sign a push to the relay with, and the
      // host a tap opens, for a script on the host to read rather than anyone
      // copying them over by hand; never the FCM token. A host's first
      // connect registers its key while SSH signs in, and the shell waits a
      // little more for it at most: a relay out of reach leaves it to the
      // next connect, and this one goes without. `LC_` because sshd takes
      // only the names its AcceptEnv lists, and Debian, Ubuntu and macOS ship
      // `AcceptEnv LANG LC_*`: how iTerm2's `LC_TERMINAL` gets through. The
      // direct way's two join them from [_openNotifyPort]. A shell on this
      // machine has no host to send from, so no key.
      final key = isLocalHostId(host.id)
          ? null
          : _notifyKeys?.forConnect(host.id);
      // A shell on this machine gets a secret of its own for each connect,
      // written to its `~/.config/jeansh/open-secret`; a failure to write is
      // said, since `jeansh <file>` would then do nothing. Its clock is ours.
      if (isLocalHostId(host.id)) {
        openRequests.clockOffset = 0;
        final write = _writeLocalOpenSecret;
        if (write != null) {
          final secret = openRequests.ring.issue();
          try {
            write(secret);
          } catch (error) {
            appLog.warn('connect: session $id jeansh secret not written');
            _sayOpenProblem(
              error is OpenInstallException
                  ? error.message
                  : 'Could not set up the jeansh command here: $error',
            );
          }
        }
      }
      Future<Map<String, String>> environment(ForwardCapable connection) async {
        final value = await key?.timeout(
          const Duration(seconds: 3),
          onTimeout: () => null,
        );
        // The push key and the open secret go to files on the host, in one
        // exec and before the shell starts, so a profile can read them at
        // the first login. Never the environment, which an `ssh` started
        // from the shell would hand on. The shell opens whatever comes of
        // it: a timeout or a failure is said, not waited on.
        // The direct way's port is asked for first, its secret going the same
        // way, to a private file: see [DirectNotify.credentialLine].
        final notify = _onNotify == null
            ? null
            : await _openNotifyPort(connection);
        if (host.installOpenCommand || value != null || notify != null) {
          await _installOpenCommand(
            connection,
            key: value,
            notifyLine: notify?.line,
          );
        }
        return {
          // That this terminal shows an OSC 8 hyperlink and a Ctrl+tap opens
          // it, for a profile to turn `FORCE_HYPERLINK` on from, so Claude
          // Code writes a link as its label alone rather than `LABEL (URL)`:
          // `[ -n "$LC_SSHBOX_HYPERLINKS" ] && export FORCE_HYPERLINK=1`.
          // Not `FORCE_HYPERLINK` itself, which sshd takes only where
          // `AcceptEnv` names it — Debian's `LANG LC_*` does not — and a name
          // refused costs the channel every variable here, the key's too.
          // Sent always, where the key's two need a relay key, which a
          // desktop without FCM never has. A tmux tab needs none of this:
          // its script sets `FORCE_HYPERLINK` itself (see [TmuxSession]).
          'LC_SSHBOX_HYPERLINKS': '1',
          ...?notify?.environment,
        };
      }

      // What the shell is opened at, to be put right once it is up.
      var opened = _size;
      Future<TerminalSession> open({required bool shell}) {
        opened = _size;
        return transport.connect(
          host: host,
          secrets: secrets,
          columns: _size.$1,
          rows: _size.$2,
          shell: shell,
          beforeShell: environment,
        );
      }

      var session = await open(shell: !host.useTmux);
      if (host.useTmux && _pickTmux) {
        final picked = await _pick(session, pickTmux, current);
        if (picked == null) {
          await session.dispose();
          return;
        }
        _tmuxName = picked;
        _pickTmux = false;
      }
      if (host.useTmux && _checkTmux && await _tmuxMissing(session)) {
        await session.dispose();
        if (current()) {
          _tmuxGone = true;
          _error =
              'The tmux session $tmuxName is no longer on '
              '${host.displayName}: the host restarted, or the session was '
              'ended there.';
        }
        return;
      }
      final tmux = host.useTmux ? await _attachTmux(session) : null;
      if (host.useTmux && tmux == null) {
        // The plain shell the host would have had without the switch.
        await session.dispose();
        session = await open(shell: true);
      }

      if (!current()) {
        // Given up on while it connected, so nothing will ever show it. A
        // tab that has closed takes its tmux session with it, as closing a
        // tab always does — one the app made, and not after Detach; one
        // still open keeps it for its next reconnect.
        if (_disposed && _killsTmux) await tmux?.kill();
        tmux?.dispose();
        await session.dispose();
        return;
      }

      _tmux = tmux;
      // A tab that only ever attaches keeps asking: the session is somebody
      // else's, and it can be gone by the next reconnect.
      _checkTmux = _attachTmuxOnly;
      _tmuxGone = false;
      _restored = false;
      for (final path in _restoredFiles) {
        if (!_openFiles.contains(path)) _openFiles.add(path);
      }
      _restoredFiles.clear();
      _outputSubscription = session.output.listen(_terminal.write);
      session.status.addListener(_onStatusChanged);
      _session = session;
      _releaseInput();
      // A page laid out while this waited — at a sign-in, beside its web
      // tab — had no shell yet to tell its size to.
      if (_size != opened) session.resize(_size.$1, _size.$2, 0, 0);
      // Through the sign-in: its page has done its work.
      _webTabs.removeWhere((tab) => tab._signIn);
      _syncForwarding();
      unawaited(_fetchHostname());
      unawaited(_saveOs(secrets));
      if (!isLocalHostId(host.id) && session is CommandCapable) {
        unawaited(_measureClock(session as CommandCapable));
      }
      appLog.add('connect: session $id connected');
      if (host.useTmux && session is CommandCapable) {
        unawaited(_remindIfMany(session as CommandCapable));
      }
    } on SshSessionException catch (error) {
      appLog.warn('connect: session $id failed ${error.runtimeType}');
      if (current()) _error = error.message;
    } catch (error) {
      appLog.warn('connect: session $id failed ${error.runtimeType}');
      if (current()) _error = error.toString();
    } finally {
      // Still holding means no shell came of it: nothing was written, and
      // nothing will be, to this or to a later connection.
      if (current() && _holdingInput) _dropInput();
      if (current()) {
        _connecting = false;
        _notify();
      }
      _flushOpenProblems();
    }
  }

  /// Asks the host for a port on its loopback that comes down this
  /// connection, for a server to notify the phone straight through it with
  /// no FCM: see [DirectNotify]. What it returns joins the shell's
  /// variables. A host that will not — `AllowTcpForwarding no`, or anything
  /// else — leaves this connection without them, and nothing is said.
  ///
  /// Asked for on every connection that opens a shell or tmux, before it
  /// does, and gone with that connection: the host stops listening when it
  /// ends, and no channel comes after.
  Future<({Map<String, String> environment, String line})?> _openNotifyPort(
    ForwardCapable connection,
  ) async {
    final show = _onNotify!;
    try {
      // The shell waits on this, so a host that never answers must not
      // hold it up.
      final port = await connection
          .listen('127.0.0.1', 0)
          .timeout(const Duration(seconds: 10));
      final direct = DirectNotify(
        (title, body) => show(hostId: host.id, title: title, body: body),
      );
      // A caller that hangs up before its answer is nobody's problem.
      port.connections.listen((tunnel) => direct.serve(tunnel).ignore());
      return (
        environment: direct.environment(port.port),
        line: direct.credentialLine(port.port),
      );
    } catch (_) {
      return null;
    }
  }

  /// Starts this tab's tmux session on the connection [session] holds, and
  /// says why not when it cannot.
  Future<TmuxSession?> _attachTmux(TerminalSession session) async {
    appLog.add('tmux: attach session $id${_attachTmuxOnly ? ' existing' : ''}');
    final TmuxSession tmux;
    try {
      final host = session as ChannelCapable;
      tmux = TmuxSession(
        name: tmuxName,
        channel: await host.open(
          _attachTmuxOnly
              ? TmuxSession.attachExisting(tmuxName)
              : TmuxSession.command(tmuxName),
        ),
        newTerminal: _newTerminal,
        transform: (data) => outputTransform?.call(data) ?? data,
        onChanged: _notify,
        onEnded: _onTmuxEnded,
        onPasteFailed: _pasteFailed,
        size: _size,
        // A session the app did not make is left as its owner set it up:
        // see [TmuxSession.record]. By its name rather than by how the tab
        // came to it, since a tab brought back, or given a new session, has
        // forgotten that it came by Attach — and the name goes into the
        // record's pipe as script.
        record: ownTmux ? _host.recordPanes : null,
      );
    } catch (error) {
      _tmuxProblem = '$error';
      return null;
    }
    // A host that neither starts tmux nor says why must not leave the tab
    // spinning.
    final attached = await tmux.attached.timeout(
      const Duration(seconds: 20),
      onTimeout: () => false,
    );
    if (attached) return tmux;
    tmux.dispose();
    _tmuxProblem = tmux.problem ?? 'tmux did not answer.';
    return null;
  }

  /// Whether this tab's tmux session is gone from the host, asked before a
  /// tab brought back from an earlier run attaches: attaching would make a
  /// new one. A host that cannot say counts as still having it, and the
  /// attach says what is wrong.
  Future<bool> _tmuxMissing(TerminalSession session) async {
    if (session is! CommandCapable) return false;
    try {
      final lines = await (session as CommandCapable)
          .run(TmuxSession.exists(tmuxName))
          .toList();
      final last = lines.lastWhere(
        (line) => line.trim().isNotEmpty,
        orElse: () => '',
      );
      return last.trim() == 'no';
    } catch (_) {
      return false;
    }
  }

  /// Attach's question, asked once the connection is up and before tmux is
  /// touched: which of the host's tmux sessions this tab joins. The listing
  /// goes over the connection the tab is about to use anyway, as a command
  /// rather than as a tmux client, so asking makes no session and costs no
  /// connection of its own — which is why Attach can be offered from a
  /// host's card, with nothing of that host open.
  ///
  /// Null, with [_error] saying why, when there is nothing to join: no
  /// sessions, or what the host printed instead of any, such as tmux not
  /// being installed. Null and nothing said when the question went away
  /// unanswered, its sheet closed.
  Future<String?> _pick(
    TerminalSession session,
    Future<String?> Function(List<TmuxSessionInfo> found)? ask,
    bool Function() current,
  ) async {
    final List<String> lines;
    _pickSession = session;
    try {
      lines = session is CommandCapable
          ? await (session as CommandCapable).run(TmuxSession.list).toList()
          : const [];
    } catch (error) {
      if (current()) _error = '$error';
      return null;
    }
    final found = TmuxSession.parseList(lines);
    if (!current()) return null;
    if (found.isEmpty || ask == null) {
      // Nothing printed at all is a host with tmux and no sessions; any text
      // is the host saying something else is wrong, which a new session
      // would meet too.
      _tmuxNone = lines.every((line) => line.trim().isEmpty);
      _error = lines.lastWhere(
        (line) => line.trim().isNotEmpty,
        orElse: () => 'No tmux sessions are running on ${host.displayName}.',
      );
      return null;
    }
    try {
      final picked = await ask(found);
      return current() ? picked : null;
    } finally {
      _pickSession = null;
    }
  }

  /// Lets go of this tab's tmux session and leaves it running on the host:
  /// Detach, for walking away from something long-running and coming back to
  /// it later through Attach.
  ///
  /// Nothing reaches what is running: tmux is asked to detach this client,
  /// the connection is let go, and the session, its panes and their pipes
  /// stay exactly as they were. [dispose] is told not to kill it, so the tab
  /// closing behind this cannot end it after all.
  Future<void> detach() async {
    // Before anything that can return: a tab asked to detach must not kill,
    // whether or not it still has tmux to detach from — a connect still under
    // way comes back to a tab that has closed, and ends what it attached to
    // only where this is not set.
    _detached = true;
    final tmux = _tmux;
    if (tmux == null) return;
    appLog.add('tmux: detach session $id');
    await tmux.detach();
    await _teardown();
    _notify();
  }

  /// tmux ending is this tab's shell ending, however it came about — the last
  /// pane exited, the session was killed elsewhere, the connection dropped —
  /// and it ends the way a plain shell does: the panes keep their last
  /// screen, and the tab offers to reconnect.
  void _onTmuxEnded() => unawaited(_session?.dispose());

  void _onStatusChanged() {
    _syncForwarding();
    final status = _session?.status.value;
    if (status == SessionStatus.closed) {
      appLog.add('connect: session $id closed');
      _terminal.write('\r\n\x1b[2m[session closed]\x1b[0m\r\n');
    } else if (status == SessionStatus.failed) {
      appLog.warn('connect: session $id dropped');
      _error = _session?.failure;
    }
    _notify();
  }

  void resize(int columns, int rows, int pixelWidth, int pixelHeight) {
    _size = (columns, rows);
    _session?.resize(columns, rows, pixelWidth, pixelHeight);
  }

  /// Bypasses [outputTransform] — key bar entries are already complete
  /// escape sequences. In tmux mode, to the focused pane.
  void sendRaw(String data) {
    if (_holdInput(data)) return;
    final tmux = _tmux;
    if (tmux != null) {
      tmux.send(data);
    } else {
      _session?.send(data);
    }
  }

  /// Sends the shell to a directory — the one way anything does, so every
  /// `cd` is checked here: the files drawer's Open in terminal and Follow,
  /// and the git panel's Open in terminal. Returns why it did not, or null.
  ///
  /// The newline is what makes it run something. With a program in the
  /// foreground, that something is the program's input — `cd` sent to Claude
  /// Code is a message to it — so the host is asked first, and anything short
  /// of "the shell is at its prompt" types nothing. A shell already there
  /// types nothing either: opening a folder and shutting it again is two taps
  /// on one place.
  ///
  /// In a tab set to use tmux, tmux answers for the focused pane, and the
  /// `cd` goes there.
  ///
  /// ponytail: inside a tmux started by hand the probe sees tmux, not the
  /// pane's shell, so every `cd` is refused as "tmux is running".
  Future<String?> changeDirectory(String path) async {
    if (hasControl(path)) return controlRefusal;
    var slow = false;
    final now = await foreground().timeout(
      const Duration(milliseconds: 1500),
      onTimeout: () {
        slow = true;
        return null;
      },
    );
    if (now == null) {
      return slow
          ? 'No answer from the host in time — not moving the shell'
          : 'The host cannot say what the shell is running — not moving it';
    }
    if (!now.shellInForeground) {
      return '${now.program} is running — not moving the shell';
    }
    if (now.cwd != path) sendRaw('cd ${shellQuote(path)}\n');
    return null;
  }

  /// Whether [path] holds a C0 control, DEL or a C1 control. A path typed
  /// into a shell arrives as keystrokes, and readline and zle act on those
  /// even inside single quotes: in a folder named `/x^Utouch pwned #`, ^U
  /// wipes `cd '/x` and the Enter runs `touch pwned`. Such names come from
  /// the host — a listing, `git worktree list` — so a cloned repository or
  /// a tarball can hold one, and nothing with one in it is ever typed.
  static bool hasControl(String path) =>
      RegExp('[\u0000-\u001f\u007f-\u009f]').hasMatch(path);

  /// What is said when [hasControl] keeps a path from the shell.
  static const controlRefusal =
      "That folder's name holds a control character — not typing it into "
      'the shell';

  /// Wraps a path so the shell sees exactly these characters: bare when
  /// nothing in it is special, so what lands at the prompt reads as typed.
  static String shellQuote(String path) =>
      RegExp(r'^[A-Za-z0-9._/-]+$').hasMatch(path)
      ? path
      : "'${path.replaceAll("'", r"'\''")}'";

  /// Whether this session's transport can move files at all.
  bool get canUploadFiles => _session is FileUploadCapable;

  /// Whether this session's transport exposes a browsable filesystem.
  bool get canBrowseFiles => _session is FileBrowseCapable;

  /// Opens a file browser on this session. The caller closes it.
  FileBrowser openFileBrowser() {
    final session = _session;
    if (session is! FileBrowseCapable) {
      throw const SshSessionException('This session cannot browse files.');
    }
    final browsable = session as FileBrowseCapable;
    return browsable.openFileBrowser();
  }

  FileBrowser? _fileBrowser;

  /// The browser every file tab on this session reads through.
  ///
  /// Shared rather than one per tab: the tabs are all reading the same host
  /// over the same shell, and a browser per tab is a channel per tab sitting
  /// idle on the server. It is closed with the session, and dropped on a
  /// reconnect because it is bound to the client that went away.
  FileBrowser get fileBrowser => _fileBrowser ??= openFileBrowser();

  /// This session's login shell on the host, once [foreground] has found it.
  /// Forgotten with the connection: the next one starts another shell.
  int? _shellPid;

  /// What this session's terminal is running on the host, and where. Null
  /// when the host cannot say: not Linux, or no way to run a command beside
  /// the shell.
  ///
  /// One exec channel on the connection the shell already holds, reading
  /// `/proc`. The shell is found by `SSH_CONNECTION` — the client's address
  /// and port as the host saw them, which no two open connections share — as
  /// the oldest process with a terminal that carries this connection's value
  /// while its parent does not. sshd and tailscaled put it only in what they
  /// start, and everything else on the connection, this command included,
  /// comes after the shell. Not a marker of our own sent with the shell: a
  /// host may refuse the variables sent with it, as sshd does any its
  /// AcceptEnv does not list, and Tailscale SSH any its tailnet policy does
  /// not.
  ///
  /// The terminal's foreground process group is then whatever the user is
  /// looking at, and its cwd is where a relative path it printed starts from:
  /// Claude Code's project, not wherever the shell was when it started it.
  ///
  /// In tmux mode, tmux answers instead, for the focused pane.
  ///
  /// ponytail: the shell's own terminal only. Inside a tmux or screen started
  /// by hand the pane is on a terminal of its own, and this reports the
  /// multiplexer's client.
  Future<Foreground?> foreground() async {
    final tmux = _tmux;
    if (tmux != null) return isConnected ? tmux.foreground() : null;
    final read = await _runForegroundScript(_shellPid);
    if (read == null) return null;
    _shellPid = read.pid;
    return (
      shellInForeground: read.shellInForeground,
      program: read.program,
      cwd: read.cwd,
    );
  }

  /// What the terminal runs, with its whole command line, for Duplicate
  /// session. In tmux mode the focused pane's shell pid is asked of tmux and
  /// the same script reads what holds that pane's terminal.
  Future<ForegroundCommand?> foregroundCommand() async {
    final tmux = _tmux;
    if (tmux != null) {
      if (!isConnected) return null;
      final now = await tmux.foreground();
      if (now == null) return null;
      if (now.shellInForeground) {
        return (
          shellInForeground: true,
          program: now.program,
          cwd: now.cwd,
          argv: null,
          exact: true,
        );
      }
      final pid = await tmux.panePid();
      final read = pid == null
          ? null
          : _nativeLocal
          ? readLocalForeground(pid)
          : await _runForegroundScript(pid);
      final argv = read?.argv;
      return (
        shellInForeground: false,
        program: now.program,
        cwd: now.cwd,
        argv: argv ?? [now.program],
        exact: argv != null && read!.exact,
      );
    }
    final local = _session;
    final read = _nativeLocal
        ? local is LocalProcessCapable && (local as LocalProcessCapable).shellPid != null
              ? readLocalForeground((local as LocalProcessCapable).shellPid!)
              : null
        : await _runForegroundScript(_shellPid);
    if (read == null) return null;
    if (!_nativeLocal) _shellPid = read.pid;
    return (
      shellInForeground: read.shellInForeground,
      program: read.program,
      cwd: read.cwd,
      argv: read.shellInForeground ? null : read.argv ?? [read.program],
      exact: !read.shellInForeground && read.argv != null && read.exact,
    );
  }

  /// Whether this is a shell on this machine whose kernel can be asked
  /// directly, see `readLocalForeground`: macOS and Linux, never a WSL
  /// distro, whose pids are Windows'.
  bool get _nativeLocal =>
      localForegroundAvailable &&
      isLocalHostId(host.id) &&
      wslDistroOf(host.id) == null;

  /// Runs [_foregroundScript] on an exec channel beside the shell, with the
  /// shell's pid in [pid], or none to have it found. Null when the host
  /// cannot say.
  Future<ForegroundReading?> _runForegroundScript(int? pid) async {
    final session = _session;
    if (session is! CommandCapable || !isConnected) return null;
    // Through `sh`, because the login shell may be fish.
    final script = _foregroundScript.replaceAll("'", r"'\''");
    try {
      final lines = await (session as CommandCapable)
          .run("sh -c '$script' sh ${pid ?? ''}")
          .toList();
      return parseForegroundScript(lines);
    } catch (_) {
      // A dropped connection is announced elsewhere; here it only means the
      // host cannot say.
      return null;
    }
  }

  /// Asks the host for [_hostname], on an exec channel beside the shell the
  /// way [foreground] asks. tmux mode asks the same way: it is the same
  /// machine.
  ///
  /// `uname -n` rather than `hostname -s`: it is the name `\h` and `%m` are
  /// cut from, every Unix has it, and it never waits on DNS the way an older
  /// `hostname -s` does. A host without it, Windows say, prints nothing on
  /// stdout and keeps the host list's name.
  Future<void> _fetchHostname() async {
    final session = _session;
    if (session is! CommandCapable) return;
    try {
      final lines = await (session as CommandCapable).run('uname -n').toList();
      // The last line: anything before it is the login shell's own chatter.
      final name = lines
          .lastWhere((line) => line.trim().isNotEmpty, orElse: () => '')
          .trim()
          .split('.')
          .first;
      // A reconnect since asking has its own answer coming.
      if (name.isEmpty || !identical(_session, session)) return;
      _hostname = name;
      _notify();
    } catch (_) {
      // Only a tab's name rides on it, and that has its fallback.
    }
  }

  /// What went wrong with the install while the connect was still under way.
  /// A toast shown then lands under the connect sheet and is gone before it
  /// closes, so it is held and said when the connect ends, whether it
  /// worked or not.
  final _heldOpenProblems = <String>[];

  void _sayOpenProblem(String message) {
    if (_connecting) {
      _heldOpenProblems.add(message);
    } else {
      onOpenProblem?.call(message);
    }
  }

  void _flushOpenProblems() {
    if (_heldOpenProblems.isEmpty) return;
    final held = List<String>.of(_heldOpenProblems);
    _heldOpenProblems.clear();
    if (_disposed) return;
    for (final message in held) {
      onOpenProblem?.call(message);
    }
  }

  /// How long the host has to answer the install.
  @visibleForTesting
  static Duration openInstallTimeout = const Duration(seconds: 10);

  /// Puts this host's push [key] and, when its switch is on, `jeansh` and
  /// this connect's secret on the host, in one exec: see
  /// [openCommandInstallScript]. The log says what the host answered and
  /// nothing else; whatever is not an install is said to the user, since
  /// `jeansh` and a push from the host would then do nothing and nothing
  /// else would say why. Never longer than [openInstallTimeout], and the
  /// shell opens whatever comes of it.
  ///
  /// Both go to the script on its standard input, never on its command line,
  /// which any local user can read.
  Future<void> _installOpenCommand(
    Object session, {
    String? key,
    String? notifyLine,
  }) async {
    final open = host.installOpenCommand;
    final secret = open ? openRequests.ring.issue() : null;
    var timedOut = false;
    final output = StringBuffer();
    CommandChannel? channel;
    StreamSubscription<Uint8List>? subscription;
    final done = Completer<void>();
    // A stream that errors goes on to finish, which calls both.
    void finish([Object? _]) {
      if (!done.isCompleted) done.complete();
    }

    final clock = Stopwatch()..start();
    try {
      if (session is! ChannelCapable) throw StateError('no channel');
      // The open counts against the same ceiling: a host that never confirms
      // the channel does not hold the shell. One that comes later is closed.
      final opening = session.open(openCommandInstallScript());
      channel = await opening.timeout(
        openInstallTimeout,
        onTimeout: () {
          unawaited(opening.then((late) => late.close(), onError: (_) {}));
          throw TimeoutException('open', openInstallTimeout);
        },
      );
      subscription = channel.output.listen(
        (bytes) => output.write(utf8.decode(bytes, allowMalformed: true)),
        onDone: finish,
        onError: finish,
      );
      channel.write(
        Uint8List.fromList(
          utf8.encode('${secret ?? '-'}\n${key ?? '-'}\n${notifyLine ?? '-'}\n'),
        ),
      );
      final left = openInstallTimeout - clock.elapsed;
      await done.future.timeout(left.isNegative ? Duration.zero : left);
    } on TimeoutException {
      timedOut = true;
    } catch (_) {
      // Gives the channel back, whatever the host was doing with it.
    } finally {
      unawaited(subscription?.cancel());
      channel?.close();
    }
    final lines = output
        .toString()
        .split('\n')
        .where((line) => line.trim().isNotEmpty)
        .toList();
    final answer = lines.isEmpty ? '' : lines.last.trim();
    const known = {
      openInstalled,
      openCurrent,
      openLeftAlone,
      openSecretLink,
      openKeyed,
    };
    appLog.add(
      'connect: session $id jeansh command '
      '${known.contains(answer)
          ? answer
          : timedOut
          ? 'timed out'
          : 'failed'}',
    );
    if (_disposed) return;
    final what = open && key != null
        ? 'the jeansh command and the push key'
        : open
        ? 'the jeansh command'
        : 'the push key';
    final message = switch (answer) {
      openInstalled || openCurrent || openKeyed => null,
      openLeftAlone =>
        "The jeansh command was not put on this host: ~/.local/bin/jeansh is "
            "not the app's own, so it was left alone. jeansh <file> there "
            "will not open files in Jeansh.",
      openSecretLink =>
        'Jeansh did not set up $what on this host: ~/.config/jeansh is a '
            'link, so nothing was written there.',
      _ when timedOut =>
        'The host did not answer in time when Jeansh set up $what, so it '
            'may not be there.',
      _ => 'Setting up $what on this host failed, so it is not there.',
    };
    if (message != null) _sayOpenProblem(message);
  }

  /// How far the host's clock is from ours, from its own `date +%s` over the
  /// command channel, taking the middle of the round trip as when it was
  /// read: a host's clock can be minutes off, and `jeansh` requests are
  /// timed on it. Until it answers, or if it cannot, only a request's nonce
  /// guards against a replay: see [OpenRequests].
  Future<void> _measureClock(CommandCapable session) async {
    final lines = <String>[];
    final done = Completer<void>();
    // A stream that errors goes on to finish, which calls both.
    void finish([Object? _]) {
      if (!done.isCompleted) done.complete();
    }

    final started = DateTime.now().millisecondsSinceEpoch;
    final subscription = session
        .run('date +%s')
        .listen(lines.add, onDone: finish, onError: finish);
    try {
      await done.future.timeout(const Duration(seconds: 5));
    } catch (_) {
      // No offset.
    } finally {
      await subscription.cancel();
    }
    final host = lines.isEmpty ? null : int.tryParse(lines.last.trim());
    if (host == null) return;
    final ended = DateTime.now().millisecondsSinceEpoch;
    openRequests.clockOffset = (host - ((started + ended) ~/ 2000)).clamp(
      -OpenRequests.maxOffset,
      OpenRequests.maxOffset,
    );
  }

  /// Asks the host what it runs and saves that on its profile for the host
  /// list, on every connect: an edited address may reach another machine.
  /// Silent: the connection never waits on it, and a failure is no answer.
  Future<void> _saveOs(SecretStore secrets) async {
    final session = _session;
    if (session is! CommandCapable) return;
    try {
      final os = await OsInfo.detect((session as CommandCapable).run);
      if (os != null && await HostRepository(secrets).saveOs(host.id, os)) {
        _notify();
      }
    } catch (_) {
      // The host list keeps what it had.
    }
  }

  /// Finds the shell as [foreground] describes, unless its pid comes in `$1`,
  /// and prints one line: `sshbox`, the pid, 1 when the terminal's foreground
  /// group (field 8 of `/proc/<pid>/stat`) is the shell's own (field 5), that
  /// group's program name, its cwd — or the shell's, when the program's
  /// cannot be read — its command line, the arguments split by byte 1 (a
  /// newline or tab inside one becomes byte 2 or 3, so the line stays one line
  /// and [parseForegroundScript] refuses it), and 1 when that line is exact.
  /// With no `/proc` the pid must come in `$1` and `ps` answers, joining the
  /// arguments with spaces: not exact. Prints nothing where neither works.
  static const _foregroundScript = r'''
[ -n "$1" ] || [ -n "$SSH_CONNECTION" ] || exit
if [ -n "$1" ] && [ ! -d /proc/self ]; then
  g=$(ps -o pgid= -p "$1" | tr -d " ")
  t=$(ps -o tpgid= -p "$1" | tr -d " ")
  [ -n "$t" ] || exit
  [ "$g" = "$t" ] && s=1 || s=0
  d=$(lsof -a -p "$t" -d cwd -Fn 2>/dev/null | sed -n "s/^n//p")
  printf "sshbox\t%s\t%s\t%s\t%s\t%s\t0\n" "$1" "$s" "$(ps -o comm= -p "$t" | sed "s,.*/,,")" "$d" "$(ps -ww -o args= -p "$t" | tr "\n\t" "\2\3")"
  exit
fi
shells() {
  for e in $(grep -lsF "SSH_CONNECTION=$SSH_CONNECTION" /proc/[0-9]*/environ); do
    s=$(cat "${e%/environ}/stat" 2>/dev/null) || continue
    set -- ${s##*) }
    [ "$5" = 0 ] || grep -qsF "SSH_CONNECTION=$SSH_CONNECTION" "/proc/$2/environ" ||
      echo "${20} ${e%/environ}"
  done
}
p=/proc/$1
[ -n "$1" ] && [ -r "$p/stat" ] || p=$(shells | sort -n | head -n 1 | cut -d " " -f 2)
[ -n "$p" ] || exit
s=$(cat "$p/stat")
set -- ${s##*) }
f=/proc/$6
[ "$6" = "$3" ] && t=1 || t=0
d=$(readlink "$f/cwd" || readlink "$p/cwd")
printf "sshbox\t%s\t%s\t%s\t%s\t%s\t1\n" "${p#/proc/}" "$t" "$(cat "$f/comm" 2>/dev/null)" "$d" "$(tr "\0\n\t" "\1\2\3" < "$f/cmdline" 2>/dev/null)"''';

  @visibleForTesting
  static const foregroundScriptForTest = _foregroundScript;

  /// Shares handed to this session from outside the terminal page, waiting for
  /// the page to be on screen and the shell to be up: each a [SharedFile] to
  /// upload, or a [String] to paste at the prompt.
  ///
  /// A share can arrive while the app is dead, so it has to wait somewhere
  /// that outlives the widget — same reason the terminal does.
  final List<Object> _pendingUploads = [];

  bool get hasPendingUploads => _pendingUploads.isNotEmpty;

  void queueUploads(Iterable<Object> shares) {
    if (shares.isEmpty) return;
    _pendingUploads.addAll(shares);
    _notify();
  }

  /// Hands the queue over and empties it, so a redraw cannot upload twice.
  List<Object> takePendingUploads() {
    final taken = List<Object>.of(_pendingUploads);
    _pendingUploads.clear();
    return taken;
  }

  /// Shares that arrived while a chat tab was the one showing: they go into
  /// that chat's box rather than to the terminal — see [queueUploads].
  final List<Object> _pendingChatShares = [];

  bool get hasPendingChatShares => _pendingChatShares.isNotEmpty;

  void queueChatShares(Iterable<Object> shares) {
    if (shares.isEmpty) return;
    _pendingChatShares.addAll(shares);
    _notify();
  }

  List<Object> takePendingChatShares() {
    final taken = List<Object>.of(_pendingChatShares);
    _pendingChatShares.clear();
    return taken;
  }

  /// Uploads into `/tmp` on the remote host and returns the path to type.
  Future<String> uploadToTmp({
    required String localPath,
    required String fileName,
    void Function(int sent, int total)? onProgress,
    Future<void>? cancel,
  }) async {
    final session = _session;
    // `is!` already rules out null. The explicit cast that follows is what
    // pins the static type down: promoting a nullable field to an unrelated
    // interface leaves the analyzer describing it as one half or the other.
    if (session is! FileUploadCapable) {
      throw const SshSessionException('This session cannot transfer files.');
    }
    final uploader = session as FileUploadCapable;
    return uploader.uploadToTmp(
      localPath: localPath,
      fileName: fileName,
      onProgress: onProgress,
      cancel: cancel,
    );
  }

  /// [kill] ends the tmux session too — closing the tab. A reconnect leaves
  /// it running, to come back to.
  Future<void> _teardown({bool kill = false}) async {
    forwarder.stop();
    final tmux = _tmux;
    _tmux = null;
    if (kill) await tmux?.kill();
    tmux?.dispose();
    final session = _session;
    _session = null;
    _shellPid = null;
    _hostname = null;
    final browser = _fileBrowser;
    _fileBrowser = null;
    await browser?.close();
    await _outputSubscription?.cancel();
    _outputSubscription = null;
    session?.status.removeListener(_onStatusChanged);
    await session?.dispose();
  }

  Future<void> disconnect() async {
    await _teardown();
    _notify();
  }

  Future<void> reconnect({
    required SecretStore secrets,
    Future<bool> Function(HostKeyCheck check)? confirmHostKey,
    Future<String?> Function(List<TmuxSessionInfo> found)? pickTmux,
  }) async {
    appLog.add('connect: session $id reconnect');
    await disconnect();
    _terminal.write('\x1b[2J\x1b[H');
    await connect(
      secrets: secrets,
      confirmHostKey: confirmHostKey,
      pickTmux: pickTmux,
    );
  }

  /// Gives up on the connect under way — what closing its sheet does. A host
  /// key it was asking about has been refused by then, and a connection it
  /// still makes is let go when it comes. The tab, if it has one, is left
  /// ended, offering to reconnect.
  void abandon() {
    if (!_connecting) return;
    _attempt++;
    _connecting = false;
    _dropInput();
    _error = 'Connection cancelled.';
    _notify();
  }

  @override
  void dispose() {
    // Flag first: teardown continues after this method returns, and anything
    // it triggers must not touch a disposed notifier.
    _disposed = true;
    if (!_gone.isCompleted) _gone.complete();
    // Closing the tab ends its tmux session — except where [detach] has
    // already let it go on purpose, or the session was never the app's.
    unawaited(_teardown(kill: _killsTmux));
    _chat?.dispose();
    _chat = null;
    // Not only the git tab's: the panel also opens in the terminal's drawer,
    // which never closes them.
    _repos?.dispose();
    _repos = null;
    openRequests.dispose();
    _terminal.dispose();
    super.dispose();
  }
}

/// What a tab shows: the shell on a host, a file opened over that shell, or
/// a web page a link in it opened.
enum TabKind { terminal, chat, git, diff, file, web }

/// A web page in a tab beside the shell whose link opened it.
class WebTab {
  WebTab._(this._url);

  /// Names the tab for as long as it is open. Its address cannot: that
  /// changes with every link followed on the page.
  final int id = _nextId++;
  static int _nextId = 0;

  Uri _url;
  String? _title;

  /// Opened by the session's sign-in — see [LiveSession.openWeb].
  bool _signIn = false;

  /// The file on the host this tab shows, when it was opened by
  /// [LiveSession.openHtml] rather than from a link.
  String? htmlPath;

  /// Where the page is now: the link it opened at, until it moves on.
  Uri get url => _url;

  /// What the tab is called: the page's own title once it has loaded one,
  /// and until then the host it is on — what a browser's tab shows while a
  /// page loads.
  String get title {
    final title = _title?.trim() ?? '';
    if (title.isNotEmpty) return title;
    return _url.host.isNotEmpty ? _url.host : '$_url';
  }
}

/// A database open in a tab of its own — see `DbBrowserPage`. It keeps its
/// own connection, so it hangs off no session, and its tab comes after every
/// session's.
class DbTab {
  DbTab._(this.db, this.title);

  /// Names the tab for as long as it is open.
  final int id = _nextId++;
  static int _nextId = 0;

  final DbConnection db;

  /// What the tab is called: the database's name, or its kind and host.
  final String title;
}

/// Registry of open terminals, keyed by session id. A host can have any number
/// of them: each tap in the host list opens another.
///
/// This is also where "take me back to my session" is decided, in one place,
/// so a notification tap and a shared file land on the same terminal.
///
/// Sessions live only as long as the app process. If Android kills the app
/// there is nothing to return to, and the next open is a fresh connection —
/// keeping a backgrounded connection alive for long needs a foreground
/// service, and on iOS is not possible at all.
/// A tab as it is shown: what [SessionManager.select] is given.
typedef _Landing = ({
  int? id,
  TabKind kind,
  String? path,
  WebTab? web,
  DbTab? db,
  bool transfers,
});

class SessionManager extends ChangeNotifier {
  SessionManager({
    this.notifyKeys,
    this.onNotify,
    this.onOpenRefused,
    this.onOpenDropped,
    this.onOpenProblem,
    this.writeLocalOpenSecret,
    this.savedKey = defaultSavedKey,
  });

  /// The close chord's step for this window, set by the tab shell showing
  /// it: closes the smallest thing the user is in (see `closeSmallest` there).
  /// Null where no shell shows this window's tabs.
  Future<void> Function()? closeSmallest;

  /// Where this manager's tabs are saved. The first window's is
  /// [defaultSavedKey], the one every build before several windows wrote, so
  /// what an older build saved comes back as that window's tabs; another
  /// window has a key of its own, see `WindowRegistry`.
  String savedKey;

  /// Handed to every session: what to say when a `jeansh` request is refused.
  final void Function()? onOpenRefused;

  /// What to say when requests were right and could not be opened.
  final void Function(int count, String reason)? onOpenDropped;

  /// What to say when `jeansh` could not be set up on a host or here.
  final void Function(String message)? onOpenProblem;

  /// Puts a secret in this machine's `~/.config/jeansh/open-secret`, for a
  /// local shell. Null, as in a test, and nothing is written.
  final void Function(String secret)? writeLocalOpenSecret;

  /// One ring of secrets per host, shared by every tab on it: the file on
  /// the host holds the latest connect's, whichever tab made it.
  final Map<String, OpenSecretRing> _openRings = {};

  /// The relay keys, one per host: what each connection hands its host as
  /// `LC_SSHBOX_KEY`, what a host's edit page copies and what Settings
  /// resets. Null where push is not wired, as in most tests, and then no
  /// connection hands one.
  final NotifyKeys? notifyKeys;

  /// Shows a notification a host sent straight down one of its connections
  /// — see [DirectNotify] — as a push is shown, a tap opening the host.
  /// Null, and no connection offers the host that way.
  final ShowNotification? onNotify;

  /// Insertion-ordered, and that order is the tab order.
  final Map<int, LiveSession> _sessions = {};

  /// The session the user is in: the one whose tab is showing, or the last
  /// one shown while the host list is up. What a file shared from another app
  /// is sent to.
  LiveSession? _active;

  LiveSession? get active => _active;

  /// Which tab is showing: a session id, or null for the pinned host list.
  int? _activeId;
  TabKind _activeKind = TabKind.terminal;

  /// Which file, when the showing tab is a file tab.
  String? _activePath;

  /// Which page, when the showing tab is a web tab.
  WebTab? _activeWeb;

  List<LiveSession> get sessions => List.unmodifiable(_sessions.values);

  /// Asks every attached tmux session whether the mouse modes its panes hold
  /// are the ones the local terminals hold, and puts those right. For when
  /// the app comes back: while it was inactive or the machine asleep, output
  /// can have been dropped, and a pane that will not scroll is noticed only by
  /// a tap otherwise. Throttled per pane, as a tap's check is.
  void resyncTmuxModes({String why = 'resume'}) {
    for (final session in sessions) {
      final tmux = session.tmux;
      if (tmux != null) unawaited(tmux.resyncAllModes(why: why));
    }
  }

  /// The tabs shown, newest last: where closing the tab showing lands on is
  /// the one shown before it that is still open, as in a browser. The host
  /// list is always there to fall to.
  final List<_Landing> _recent = [
    (
      id: null,
      kind: TabKind.terminal,
      path: null,
      web: null,
      db: null,
      transfers: false,
    ),
  ];

  _Landing get _here => (
    id: _activeId,
    kind: _activeKind,
    path: _activePath,
    web: _activeWeb,
    db: _activeDb,
    transfers: _transfersActive,
  );

  void _remember() {
    final here = _here;
    _recent
      ..remove(here)
      ..add(here);
    if (_recent.length > 64) _recent.removeAt(0);
  }

  bool _stillOpen(_Landing tab) {
    if (tab.transfers) return _transfersTab;
    if (tab.db != null) return _dbTabs.contains(tab.db);
    final id = tab.id;
    if (id == null) return true;
    final session = _sessions[id];
    if (session == null) return false;
    return switch (tab.kind) {
      TabKind.terminal => true,
      TabKind.chat => session.chatOpen,
      TabKind.git => session.gitOpen,
      TabKind.diff => session.diffs.any((diff) => diff.key == tab.path),
      TabKind.file => session.openFiles.contains(tab.path),
      TabKind.web => tab.web != null && session.webTabs.contains(tab.web),
    };
  }

  /// With the host list showing, brings back the tab shown most recently
  /// that is still open, any tab when none was shown. False when no tab is
  /// open at all.
  bool showRecentTab() {
    final tab = _recent.reversed
        .where(
          (tab) =>
              _stillOpen(tab) &&
              (tab.id != null || tab.db != null || tab.transfers),
        )
        .firstOrNull;
    if (tab != null) {
      select(
        tab.id,
        kind: tab.kind,
        path: tab.path,
        web: tab.web,
        db: tab.db,
        transfers: tab.transfers,
      );
      return true;
    }
    final session = _sessions.values.firstOrNull;
    if (session != null) {
      select(session.id);
      return true;
    }
    final db = _dbTabs.firstOrNull;
    if (db != null) {
      select(null, db: db);
      return true;
    }
    if (_transfersTab) {
      select(null, transfers: true);
      return true;
    }
    return false;
  }

  /// Shows the tab shown most recently that is still open, after the one
  /// showing was closed. False when none is, and the caller falls back.
  bool _landOnRecent() {
    _recent.removeWhere((tab) => !_stillOpen(tab));
    // A tab before the host list, which is always there to fall to.
    final tab =
        _recent.reversed
            .where((tab) => tab.id != null || tab.db != null || tab.transfers)
            .firstOrNull ??
        _recent.lastOrNull;
    if (tab == null) return false;
    select(
      tab.id,
      kind: tab.kind,
      path: tab.path,
      web: tab.web,
      db: tab.db,
      transfers: tab.transfers,
    );
    return true;
  }

  int? get activeId => _activeId;

  /// Which kind of tab is showing. Meaningless while [activeId] is null.
  TabKind get activeKind => _activeKind;

  /// The file the showing tab holds, when [activeKind] is [TabKind.file].
  String? get activePath => _activePath;

  /// The page the showing tab holds, when [activeKind] is [TabKind.web].
  WebTab? get activeWeb => _activeWeb;

  int? _activeLine;

  /// The line a search result asked the showing file tab to open at. Dropped
  /// when another tab is shown, so coming back does not move the cursor.
  int? get activeLine => _activeLine;

  /// Databases open in tabs of their own, after every session's: see
  /// [openDb].
  final List<DbTab> _dbTabs = [];

  List<DbTab> get dbTabs => List.unmodifiable(_dbTabs);

  /// The database whose tab is showing. [activeId] is null then, as for the
  /// host list: a database's tab hangs off no session.
  DbTab? _activeDb;

  DbTab? get activeDb => _activeDb;

  /// Whether the Transfers tab is on the strip, after every other: see
  /// [showTransfers]. Not saved with the tabs: what it lists ends with the
  /// app.
  bool _transfersTab = false;

  bool get transfersTab => _transfersTab;

  /// Whether the Transfers tab is the one showing. [activeId] is null then,
  /// as for the host list.
  bool _transfersActive = false;

  bool get transfersActive => _transfersActive;

  /// null selects the pinned host list, or with [db], that database's tab,
  /// or with [transfers], the Transfers tab.
  void select(
    int? id, {
    TabKind kind = TabKind.terminal,
    String? path,
    WebTab? web,
    DbTab? db,
    bool transfers = false,
  }) {
    final showTransfers = id == null && db == null && transfers;
    if (_activeId == id &&
        _activeKind == kind &&
        _activePath == path &&
        _activeWeb == web &&
        _activeDb == db &&
        _transfersActive == showTransfers) {
      return;
    }
    _activeId = id;
    _activeKind = kind;
    // A diff tab is named by its key the way a file tab is named by its path:
    // one session can have several of either, and this is what tells them
    // apart on the strip.
    _activePath = kind == TabKind.file || kind == TabKind.diff ? path : null;
    _activeWeb = kind == TabKind.web ? web : null;
    _activeDb = id == null ? db : null;
    _transfersActive = showTransfers;
    if (showTransfers) _transfersTab = true;
    _activeLine = null;
    // Going back to the host list leaves the last session standing as the
    // active one: a file shared from another app still has somewhere to go.
    if (id != null) _active = _sessions[id];
    _remember();
    notifyListeners();
  }

  /// Opens [db] in a tab of its own, named [title], after every session's,
  /// and shows it. A database already open just goes back to its tab.
  void openDb(DbConnection db, String title) {
    var tab = _dbTabs.where((tab) => tab.db.id == db.id).firstOrNull;
    if (tab == null) {
      appLog.add('tab: opened database tab');
      _dbTabs.add(tab = DbTab._(db, title));
    }
    select(null, db: tab);
  }

  /// Closes a database's tab, which lets its connection go. The one showing
  /// lands on its left-hand neighbour: the database before it, else the last
  /// session's shell, else the host list.
  void closeDb(DbTab tab) {
    final index = _dbTabs.indexOf(tab);
    if (index < 0) return;
    appLog.add('tab: closed database tab');
    _dbTabs.removeAt(index);
    if (_activeDb != tab) {
      notifyListeners();
    } else if (_landOnRecent()) {
      // Back where the user was before it.
    } else if (index > 0) {
      select(null, db: _dbTabs[index - 1]);
    } else {
      select(_sessions.keys.lastOrNull);
    }
  }

  /// Puts the Transfers tab on the strip, after every other, and with
  /// [select], shows it.
  void showTransfers({bool select = false}) {
    if (select) {
      this.select(null, transfers: true);
    } else if (!_transfersTab) {
      _transfersTab = true;
      notifyListeners();
    }
  }

  /// Takes the Transfers tab off the strip; what it lists carries on. The
  /// one showing lands on its left-hand neighbour: the last database, else
  /// the last session's shell, else the host list.
  void closeTransfers() {
    if (!_transfersTab) return;
    _transfersTab = false;
    final db = _dbTabs.lastOrNull;
    if (!_transfersActive) {
      notifyListeners();
    } else if (_landOnRecent()) {
      // Back where the user was before it.
    } else if (db != null) {
      select(null, db: db);
    } else {
      select(_sessions.keys.lastOrNull);
    }
  }

  /// Opens a file picked in the drawer as a tab of its own, and shows it.
  /// Picking a file that already has a tab just goes back to it. [line] is
  /// where a search result found what was asked for.
  void openFile(int id, String path, {int? line}) {
    final session = _sessions[id];
    if (session == null) return;
    appLog.add('tab: opened file tab on session $id');
    session.openFile(path);
    select(id, kind: TabKind.file, path: path);
    if (line != null) {
      _activeLine = line;
      notifyListeners();
    }
  }

  /// Closing a file tab lands on the shell it was opened from — the session
  /// itself keeps running.
  void closeFile(int id, String path) {
    final session = _sessions[id];
    if (session == null) return;
    appLog.add('tab: closed file tab on session $id');
    session.closeFile(path);
    if (_activeId == id && _activeKind == TabKind.file && _activePath == path) {
      if (!_landOnRecent()) select(id);
    }
  }

  /// Opens this session's chat with Claude in a tab beside its shell, and
  /// shows it. Asking again goes back to the tab already there.
  void openChat(int id) {
    final session = _sessions[id];
    if (session == null) return;
    appLog.add('tab: opened chat tab on session $id');
    session.openChat();
    select(id, kind: TabKind.chat);
  }

  /// Closing the chat tab lands on the shell it sits beside, and ends the
  /// Claude running for it.
  void closeChat(int id) {
    final session = _sessions[id];
    if (session == null) return;
    appLog.add('tab: closed chat tab on session $id');
    session.closeChat();
    if (_activeId == id && _activeKind == TabKind.chat && !_landOnRecent()) {
      select(id);
    }
  }

  /// Opens this session's git panel in a tab beside its shell, and shows it.
  /// Asking again goes back to the tab already there.
  void openGit(int id) {
    final session = _sessions[id];
    if (session == null) return;
    appLog.add('tab: opened repository tab on session $id');
    session.openGit();
    select(id, kind: TabKind.git);
  }

  /// Opens a diff from this session's git panel in a file tab of its own, and
  /// shows it. The same diff asked for again goes back to the tab it is in.
  void openDiff(int id, GitDiff diff) {
    final session = _sessions[id];
    if (session == null) return;
    appLog.add('tab: opened diff tab on session $id');
    session.openDiff(diff);
    select(id, kind: TabKind.diff, path: diff.key);
  }

  /// Closing a diff lands on the shell it was opened beside; the git panel,
  /// wherever it is, is untouched.
  void closeDiff(int id, String key) {
    final session = _sessions[id];
    if (session == null) return;
    appLog.add('tab: closed diff tab on session $id');
    session.closeDiff(key);
    if (_activeId == id && _activeKind == TabKind.diff && _activePath == key) {
      if (!_landOnRecent()) select(id);
    }
  }

  /// Closing the git tab lands on the shell it sits beside, and lets go of
  /// the repositories it found.
  void closeGit(int id) {
    final session = _sessions[id];
    if (session == null) return;
    appLog.add('tab: closed repository tab on session $id');
    session.closeGit();
    if (_activeId == id && _activeKind == TabKind.git && !_landOnRecent()) {
      select(id);
    }
  }

  /// Opens a link as a web page in a tab beside the session's shell, and
  /// shows it. A link already open there just goes back to its tab.
  void openWeb(int id, Uri url) {
    final session = _sessions[id];
    if (session == null) return;
    appLog.add('tab: opened web tab on session $id');
    select(id, kind: TabKind.web, web: session.openWeb(url));
  }

  /// Opens an HTML file on the host in a web tab beside the session's shell.
  void openHtml(int id, String path) {
    final session = _sessions[id];
    if (session == null) return;
    appLog.add('tab: opened html tab on session $id');
    select(id, kind: TabKind.web, web: session.openHtml(path));
  }

  /// Closing a web tab lands on the shell whose link opened it.
  void closeWeb(int id, WebTab web) {
    final session = _sessions[id];
    if (session == null) return;
    appLog.add('tab: closed web tab on session $id');
    session.closeWeb(web);
    if (_activeWeb == web && !_landOnRecent()) select(id);
  }

  /// Passes a session's change on to the tabs. A web tab the session closed
  /// itself — a sign-in's, once the session is through it — lands on its
  /// shell, as closing one by hand does, not on the host list.
  void _onSessionChanged() {
    final web = _activeWeb;
    if (web != null && _active?.webTabs.contains(web) == false) {
      select(_activeId);
    } else {
      notifyListeners();
    }
  }

  int get liveCount => _sessions.values.where((s) => s.isConnected).length;

  /// Every session open on this host, in tab order.
  List<LiveSession> sessionsFor(String hostId) =>
      _sessions.values.where((s) => s.host.id == hostId).toList();

  /// Another terminal on this host, with no tab yet: the connect sheet
  /// connects it, and [add] gives it one once it is up, or once its sign-in
  /// has gone to a web tab beside it. [transport] is a test's, as
  /// [LiveSession] takes one.
  ///
  /// [tmuxName] and [restored] bring back a tab saved by an earlier run: see
  /// [restoreTabs]. [pickTmux] is Attach instead: a tmux session already
  /// running on the host, picked once the connection is up and joined rather
  /// than made — see [LiveSession.connect].
  LiveSession create(
    HostProfile host, {
    TransportMaker? transport,
    String? tmuxName,
    bool restored = false,
    bool pickTmux = false,
  }) {
    late final LiveSession created;
    created = LiveSession(
      host: host,
      forwardedElsewhere: (port) =>
          sessionsFor(created.host.id)
              .any((s) => s != created && s.forwarder.isForwarding(port)),
      transport: transport,
      notifyKeys: notifyKeys,
      onNotify: onNotify,
      openRing: _openRings.putIfAbsent(host.id, OpenSecretRing.new),
      writeLocalOpenSecret: writeLocalOpenSecret,
      tmuxName: tmuxName,
      restored: restored,
      pickTmux: pickTmux,
    );
    // A `jeansh <file>` typed in this session opens as the files drawer's
    // pick does. The session may have closed since: openFile checks.
    created.onOpenPath = (path) => openFile(created.id, path);
    created.onOpenRefused = onOpenRefused;
    created.onOpenDropped = onOpenDropped;
    created.onOpenProblem = onOpenProblem;
    return created;
  }

  /// Gives [session] its tab, at the end of the strip, and shows it.
  void add(LiveSession session) {
    session.addListener(_onSessionChanged);
    _sessions[session.id] = session;
    _active = session;
    _activeId = session.id;
    _activeKind = TabKind.terminal;
    _activePath = null;
    _activeWeb = null;
    _activeDb = null;
    _transfersActive = false;
    _remember();
    notifyListeners();
  }

  /// [create] and [add] at once: a tab before its shell is up, which only a
  /// test wants.
  @visibleForTesting
  LiveSession open(HostProfile host, {TransportMaker? transport}) {
    final session = create(host, transport: transport);
    appLog.add('tab: opened terminal for session ${session.id}');
    add(session);
    return session;
  }

  /// Takes the user back to a terminal on this host — the one they were last
  /// in, else its newest — and shows it. Null when it has none: a new one
  /// connects in its sheet first.
  LiveSession? resume(String hostId) {
    final existing = _active?.host.id == hostId
        ? _active
        : sessionsFor(hostId).lastOrNull;
    if (existing != null) select(existing.id);
    return existing;
  }

  /// The tab a tap on [hostId]'s card connects rather than opening another:
  /// the first on the strip of those brought back from an earlier run and
  /// not connected since, so a tap after another walks them left to right,
  /// and once every one has connected, the card opens a new tab again. The
  /// first rather than the one used last because nothing saved says which
  /// that was — the saved tabs keep their order and no more — and the strip
  /// is what the user can see. Null when there is none.
  LiveSession? restoredTab(String hostId) =>
      sessionsFor(hostId).where((s) => s.restored).firstOrNull;

  /// Closes a tab and leaves its tmux session running on the host: Detach.
  ///
  /// [LiveSession.detach] does the leaving first, so by the time [close]
  /// disposes the session there is no tmux left to end and it has been told
  /// not to end one anyway. The tab's ✕ still goes to [close] alone and
  /// still kills a session the app made; the two paths meet nowhere.
  Future<void> detach(int id) async {
    await _sessions[id]?.detach();
    await close(id);
  }

  Future<void> close(int id) async {
    final ids = _sessions.keys.toList();
    final index = ids.indexOf(id);
    final session = _sessions.remove(id);
    if (session == null) return;
    appLog.add('tab: closed terminal for session $id');
    session.removeListener(_onSessionChanged);
    session.dispose();

    // Closing the tab you are looking at lands on its left-hand neighbour,
    // falling back to the host list — the same move every tabbed UI makes.
    if (_activeId == id) {
      _recent.removeWhere((tab) => tab.id == id);
      _activeId = index > 0 ? ids[index - 1] : null;
      _activeKind = TabKind.terminal;
      _activePath = null;
      _activeWeb = null;
      _activeDb = null;
      _transfersActive = false;
      // Better than the neighbour: the tab the user was in before this one.
      _landOnRecent();
    }
    if (identical(_active, session)) {
      _active = _activeId == null ? null : _sessions[_activeId];
    }
    notifyListeners();
  }

  /// Takes the tab [id] out of this window for another, with its connection
  /// untouched: nothing is closed, disconnected or disposed, so the shell,
  /// its scrollback and every tab hanging off it carry on in whichever window
  /// [adopt]s it. The tab showing lands where closing it would: on the tab
  /// shown before it, else the host list. Null when there is no such tab.
  LiveSession? release(int id) {
    final ids = _sessions.keys.toList();
    final index = ids.indexOf(id);
    final session = _sessions.remove(id);
    if (session == null) return null;
    appLog.add('tab: moved terminal for session $id to another window');
    session.removeListener(_onSessionChanged);
    _recent.removeWhere((tab) => tab.id == id);
    if (_activeId == id) {
      _activeId = index > 0 ? ids[index - 1] : null;
      _activeKind = TabKind.terminal;
      _activePath = null;
      _activeWeb = null;
      _activeDb = null;
      _transfersActive = false;
      _landOnRecent();
    }
    if (identical(_active, session)) {
      _active = _activeId == null ? null : _sessions[_activeId];
    }
    notifyListeners();
    return session;
  }

  /// Starts saving this window's tabs as they change, for a window that has
  /// nothing to bring back and so never ran [restoreTabs]: tabs moved into
  /// it have to be there at the next start.
  void beginSaving() {
    if (_saving) return;
    _saving = true;
    notifyListeners();
  }

  /// Takes in a session another window [release]d: at the end of the strip,
  /// shown, and from now on asking this window for what a manager is asked.
  void adopt(LiveSession session) {
    session.onOpenPath = (path) => openFile(session.id, path);
    session.onOpenRefused = onOpenRefused;
    session.onOpenDropped = onOpenDropped;
    session.onOpenProblem = onOpenProblem;
    session.forwarder.forwardedElsewhere = (port) =>
        sessionsFor(session.host.id)
            .any((s) => s != session && s.forwarder.isForwarding(port));
    appLog.add('tab: took in terminal for session ${session.id}');
    add(session);
  }

  /// Takes a database's tab in from another window, and shows it. A database
  /// already open here just goes back to its tab.
  void adoptDb(DbTab tab) {
    final own = _dbTabs.where((t) => t.db.id == tab.db.id).firstOrNull;
    if (own == null) _dbTabs.add(tab);
    select(null, db: own ?? tab);
  }

  /// Hands an edited profile to every session open on its host, so their
  /// tab names, next reconnects and file tree roots follow the edit instead
  /// of the profile as it was when each tab opened.
  void updateHost(HostProfile host) {
    for (final session in sessionsFor(host.id)) {
      session.host = host;
    }
  }

  /// Closes every session on this host — what deleting the host needs.
  Future<void> closeHost(String hostId) async {
    for (final session in sessionsFor(hostId)) {
      await close(session.id);
    }
  }

  Future<void> closeAll() async {
    for (final id in _sessions.keys.toList()) {
      await close(id);
    }
  }

  /// Where the open tabs are saved as they change: see [restoreTabs].
  static const defaultSavedKey = 'sshbox.tabs.v1';

  /// Whether tab changes are saved: from the end of [restoreTabs], so what it
  /// brings back is not written over first, until [shutdown].
  bool _saving = false;

  /// What was last written, so an unchanged list is not written again.
  String? _saved;

  /// The order the user dragged the tabs into, by each tab's stable key (see
  /// the tab strip's `tabKeyOf`): saved with the tabs, and applied by the
  /// strip. Empty until a tab is dragged, which leaves the natural order.
  List<String> get tabOrder => List.unmodifiable(_tabOrder);
  List<String> _tabOrder = const [];

  /// The window's tab tags, in the order they were made, and which tag each
  /// tab is in, both by the tab's stable key like [tabOrder]. Saved with the
  /// tabs. A tag with no tab left in it is gone.
  List<TabTag> get tags => List.unmodifiable(_tags);
  final List<TabTag> _tags = [];
  Map<String, String> get tabTags => Map.unmodifiable(_tabTags);
  final Map<String, String> _tabTags = {};

  /// The titles the user gave tabs, by stable key; a tab with none reads as
  /// it always did.
  Map<String, String> get tabTitles => Map.unmodifiable(_tabTitles);
  final Map<String, String> _tabTitles = {};

  /// Makes a tag and puts the tabs [keys] in it, taking them out of any other.
  TabTag newTag(List<String> keys, String name, String color) {
    appLog.add('action tab tag new');
    var n = 1;
    while (_tags.any((tag) => tag.id == 'g$n')) {
      n++;
    }
    final tag = TabTag(
      id: 'g$n',
      name: name.trim(),
      color: tagColors.contains(color) ? color : 'blue',
    );
    _tags.add(tag);
    setTag(keys, tag.id);
    return tag;
  }

  /// Puts [keys] in the tag [tagId], or in none with null.
  void setTag(List<String> keys, String? tagId) {
    if (tagId != null && !_tags.any((tag) => tag.id == tagId)) return;
    appLog.add(tagId == null ? 'action tab tag remove' : 'action tab tag add');
    for (final key in keys) {
      if (tagId == null) {
        _tabTags.remove(key);
      } else {
        _tabTags[key] = tagId;
      }
    }
    _dropEmptyTags();
    notifyListeners();
  }

  void _dropEmptyTags() => _tags.removeWhere(
    (tag) => !_tabTags.values.contains(tag.id),
  );

  void toggleTag(String tagId) {
    final tag = _tags.where((tag) => tag.id == tagId).firstOrNull;
    if (tag == null) return;
    tag.collapsed = !tag.collapsed;
    appLog.add('action tab tag fold');
    notifyListeners();
  }

  void renameTag(String tagId, String name) {
    final tag = _tags.where((tag) => tag.id == tagId).firstOrNull;
    if (tag == null || name.trim().isEmpty || tag.name == name.trim()) return;
    tag.name = name.trim();
    appLog.add('action tab tag rename');
    notifyListeners();
  }

  void colorTag(String tagId, String color) {
    final tag = _tags.where((tag) => tag.id == tagId).firstOrNull;
    if (tag == null || !tagColors.contains(color) || tag.color == color) return;
    tag.color = color;
    appLog.add('action tab tag colour');
    notifyListeners();
  }

  /// Lets go of the tag; its tabs stay.
  void ungroupTag(String tagId) {
    appLog.add('action tab tag ungroup');
    _tabTags.removeWhere((_, id) => id == tagId);
    _dropEmptyTags();
    notifyListeners();
  }

  /// Names the tab [key] [title]; null or blank gives its own name back.
  void setTabTitle(String key, String? title) {
    final text = title?.trim() ?? '';
    if (text.isEmpty) {
      if (_tabTitles.remove(key) == null) return;
      appLog.add('action tab title reset');
    } else {
      if (_tabTitles[key] == text) return;
      _tabTitles[key] = text;
      appLog.add('action tab rename');
    }
    notifyListeners();
  }

  /// Forgets what is kept of the tabs [keys], as they close or go to another
  /// window.
  void forgetTabs(Iterable<String> keys) {
    var changed = false;
    for (final key in keys) {
      changed = (_tabTags.remove(key) != null) | changed;
      changed = (_tabTitles.remove(key) != null) | changed;
    }
    if (!changed) return;
    _dropEmptyTags();
    notifyListeners();
  }

  /// Takes in what a window handed over with its tabs: their titles, and the
  /// tags that came whole, under a new id where this window has one by that
  /// name already.
  void adoptTabState({
    Map<String, String> titles = const {},
    List<TabTag> tags = const [],
    Map<String, String> tagged = const {},
  }) {
    _tabTitles.addAll(titles);
    final renamed = <String, String>{};
    for (final tag in tags) {
      var id = tag.id;
      var n = 1;
      while (_tags.any((other) => other.id == id)) {
        id = '${tag.id}_${n++}';
      }
      renamed[tag.id] = id;
      _tags.add(TabTag(
        id: id,
        name: tag.name,
        color: tag.color,
        collapsed: tag.collapsed,
      ));
    }
    for (final e in tagged.entries) {
      final id = renamed[e.value];
      if (id != null) _tabTags[e.key] = id;
    }
    notifyListeners();
  }

  /// How wide the tab list is when it sits at a side, saved per window.
  double get sideWidth => _sideWidth;
  double _sideWidth = 200;

  void setSideWidth(double width) {
    if (width == _sideWidth) return;
    _sideWidth = width;
    notifyListeners();
  }

  /// Remembers [keys] as the strip's order, saved at once.
  void setTabOrder(List<String> keys) {
    if (listEquals(keys, _tabOrder)) return;
    _tabOrder = List.of(keys);
    notifyListeners();
  }

  @override
  void notifyListeners() {
    super.notifyListeners();
    _save();
  }

  /// The open tabs as they are saved: what finds each again, and nothing
  /// secret. Each terminal's host and tmux name, its files, and its web
  /// pages by address alone; then the databases, by id.
  void _save() {
    if (!_saving) return;
    final json = jsonEncode({
      'sessions': [
        for (final session in _sessions.values)
          {
            'hostId': session.host.id,
            'tmux': session.tmuxName,
            if (session.tmuxForced) 'tmuxForced': true,
            // Whether the chat tab was on the strip, never what was said in
            // it: the conversation lives in the Claude the host ran, and that
            // went when the app did.
            if (session._chatOpen) 'chat': true,
            // The same for the git tab: which repositories there are, and
            // which was picked, are found again on the host it asks.
            if (session._gitOpen) 'git': true,
            'files': [...session._restoredFiles, ...session._openFiles],
            'web': [
              for (final web in session._webTabs)
                if (!web._signIn && web.htmlPath == null) ?_savedUrl(web.url),
            ],
          },
      ],
      'databases': [for (final tab in _dbTabs) tab.db.id],
      if (_tabOrder.isNotEmpty) 'order': _tabOrder,
      if (_tags.isNotEmpty) ...{
        'tags': [for (final tag in _tags) tag.toJson()],
        'tagOf': _tabTags,
      },
      if (_tabTitles.isNotEmpty) 'titles': _tabTitles,
      if (_sideWidth != 200) 'sideWidth': _sideWidth,
    });
    if (json == _saved) return;
    _saved = json;
    unawaited(
      SharedPreferences.getInstance().then(
        (prefs) => prefs.setString(savedKey, json),
      ),
    );
  }

  /// A web page's address as it is saved: without credentials, query or
  /// fragment, which can carry a token, and never a Tailscale sign-in, whose
  /// link works once.
  static String? _savedUrl(Uri url) =>
      (url.isScheme('http') || url.isScheme('https')) &&
          url.host != 'login.tailscale.com'
      ? Uri(
          scheme: url.scheme,
          host: url.host,
          port: url.hasPort ? url.port : null,
          path: url.path,
        ).toString()
      : null;

  /// Brings back the tabs open when the app last went away, as a browser
  /// does, and saves them from then on as they change. Each terminal comes
  /// back unconnected, under its old tmux name, and connects the first time
  /// its tab shows; its files come back once it has. A tab whose host or
  /// database has been deleted since does not come back. [transport] is a
  /// test's, as [create] takes one.
  ///
  /// This machine's own shells are in no list of saved hosts, so
  /// [localShell] says what a tab of one comes back on, given its host id:
  /// null for a saved host's. One can never have been deleted, so it always
  /// comes back, and its connect says so if it can no longer open.
  Future<void> restoreTabs({
    required List<HostProfile> hosts,
    required List<DbConnection> databases,
    TransportMaker? transport,
    LocalShell? Function(String hostId)? localShell,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final saved =
          jsonDecode(prefs.getString(savedKey) ?? '{}') as Map<String, dynamic>;
      for (final tab in saved['sessions'] as List? ?? const []) {
        if (tab is! Map<String, dynamic>) continue;
        final id = tab['hostId'];
        final local = id is String ? localShell?.call(id) : null;
        final saved =
            local?.host ?? hosts.where((host) => host.id == id).firstOrNull;
        if (saved == null) continue;
        // A tab Resume opened on a host with tmux off comes back on tmux, the
        // host itself staying as saved.
        final forced = tab['tmuxForced'] == true && !saved.useTmux;
        final host = forced ? saved.copyWith(useTmux: true) : saved;
        final tmux = tab['tmux'];
        final session = create(
          host,
          transport: local?.transport ?? transport,
          // The app's own name, or one Attach picked: either is the session
          // this tab was last in, and losing it would start an empty one
          // under a name the user knows.
          tmuxName: tmux is String && LiveSession.tmuxNameAllowed(tmux)
              ? tmux
              : null,
          restored: true,
        );
        session.tmuxForced = forced;
        session._chatOpen = tab['chat'] == true;
        session._gitOpen = tab['git'] == true;
        session._restoredFiles.addAll(
          (tab['files'] as List? ?? const []).whereType<String>(),
        );
        for (final url
            in (tab['web'] as List? ?? const []).whereType<String>()) {
          final uri = Uri.tryParse(url);
          if (uri != null && _savedUrl(uri) != null) session.openWeb(uri);
        }
        session.addListener(_onSessionChanged);
        _sessions[session.id] = session;
      }
      final width = saved['sideWidth'];
      if (width is num) _sideWidth = width.toDouble().clamp(120.0, 480.0);
      _tabOrder = [
        ...(saved['order'] as List? ?? const []).whereType<String>(),
      ];
      _tags
        ..clear()
        ..addAll([
          for (final json in saved['tags'] as List? ?? const [])
            ?TabTag.fromJson(json),
        ]);
      _tabTags.clear();
      final tagOf = saved['tagOf'];
      if (tagOf is Map) {
        for (final e in tagOf.entries) {
          if (e.key is String &&
              e.value is String &&
              _tags.any((tag) => tag.id == e.value)) {
            _tabTags[e.key as String] = e.value as String;
          }
        }
      }
      _dropEmptyTags();
      _tabTitles.clear();
      final titles = saved['titles'];
      if (titles is Map) {
        for (final e in titles.entries) {
          if (e.key is String && e.value is String && e.value != '') {
            _tabTitles[e.key as String] = e.value as String;
          }
        }
      }
      for (final id in saved['databases'] as List? ?? const []) {
        final db = databases.where((db) => db.id == id).firstOrNull;
        if (db == null || _dbTabs.any((tab) => tab.db.id == id)) continue;
        final host = hosts.where((host) => host.id == db.hostId).firstOrNull;
        _dbTabs.add(DbTab._(db, db.displayName(host)));
      }
    } catch (_) {
      // A corrupt list costs its tabs, not the app's start.
    }
    _saving = true;
    notifyListeners();
  }

  /// What the app going away does: every connection is let go, and every
  /// tmux session left running on its host for its tab to come back to, as
  /// the tabs were last saved. Only a tab's own close ends its tmux session.
  /// Closes every tab and saves nothing more: the window that held them is
  /// gone, and a save after this would bring it back at the next start.
  Future<void> retire() async {
    _saving = false;
    await closeAll();
  }

  Future<void> shutdown() async {
    _saving = false;
    for (final session in _sessions.values.toList()) {
      await session.disconnect();
    }
  }
}

/// Sends Shift+Enter from a hardware keyboard as ESC CR — Alt+Enter.
///
/// A terminal has no byte of its own for Shift+Enter, and xterm2 sends the
/// same CR as for Enter, so Claude Code submits a message you meant to break
/// onto a new line. ESC CR is what it reads as "new line, don't send", as do
/// zsh and fish — and what Claude Code's own `/terminal-setup` binds
/// Shift+Enter to in terminals that lack it.
class _ShiftEnterInputHandler implements TerminalInputHandler {
  const _ShiftEnterInputHandler();

  @override
  String? call(TerminalKeyboardEvent event) {
    if (event.type == TerminalKeyEventType.release) return null;
    if (event.key != TerminalKey.enter || !event.shift) return null;
    if (event.ctrl || event.alt || event.superKey) return null;
    return '\x1b\r';
  }
}

/// Keeps a key's release to itself unless the program asked for releases,
/// which it does with kitty's flag 2, "report event types".
///
/// xterm2's kitty handler encodes a release whenever the protocol is on, and
/// without flag 2 it has nothing to mark it with, so the release went out as
/// the press all over again. Claude Code pushes flags 1 and 4 (`ESC [>5u`),
/// so one hardware Ctrl+T reached it twice, and Shift+Enter made two new
/// lines. The key bar was never affected, since it sends bytes rather than
/// presses and releases. Every other handler already drops releases.
///
/// And a modifier pressed alone — ⌘, Ctrl, Alt, Shift, Super, Hyper, or a
/// lock key, Caps, Num or Scroll Lock — goes out only to a program that
/// asked for every key as an escape code, kitty's flag 8. The
/// protocol reports a lone modifier under that flag alone, but xterm2 sent
/// one under any flag, `ESC [57444;9u` for ⌘ under Claude Code's 1 and 4.
/// Anything sent counts as typing, which lets a selection go, so on a Mac,
/// where ⌘ is also the link key, pressing ⌘ to copy wiped the selection and
/// ⌘C copied nothing (#126).
class _ReleaseOnlyIfAsked implements TerminalInputHandler {
  const _ReleaseOnlyIfAsked(this._keys);

  final TerminalInputHandler _keys;

  static const _reportEventTypes = 0x02;
  static const _reportAllKeys = 0x08;

  static const _modifiers = {
    TerminalKey.shiftLeft,
    TerminalKey.shiftRight,
    TerminalKey.controlLeft,
    TerminalKey.controlRight,
    TerminalKey.altLeft,
    TerminalKey.altRight,
    TerminalKey.metaLeft,
    TerminalKey.metaRight,
    TerminalKey.shift,
    TerminalKey.control,
    TerminalKey.alt,
    TerminalKey.meta,
    TerminalKey.superKey,
    TerminalKey.hyper,
    TerminalKey.capsLock,
    TerminalKey.numLock,
    TerminalKey.scrollLock,
  };

  @override
  String? call(TerminalKeyboardEvent event) {
    final mode = event.state.kittyKeyboardMode;
    if (event.type == TerminalKeyEventType.release &&
        mode & _reportEventTypes == 0) {
      return null;
    }
    if (_modifiers.contains(event.key) && mode & _reportAllKeys == 0) {
      return null;
    }
    return _keys(event);
  }
}

/// Calls [onResume] each time the app comes back to the foreground, which on a
/// desktop is also a window taking focus again: Flutter reports both as
/// inactive and then resumed. An observer, not an AppLifecycleListener, which
/// asserts on a state jump a real minimize on Linux makes.
class ResumeObserver with WidgetsBindingObserver {
  ResumeObserver(this.onResume);

  final void Function() onResume;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) onResume();
  }
}
