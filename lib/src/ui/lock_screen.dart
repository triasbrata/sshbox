import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../security/app_lock.dart';
import 'termul/components.dart';
import 'termul/termul_theme.dart';

/// The first early key handler of the app: while [lock] is locked, no key
/// reaches the app's chords (Settings, new window, the close chain, text
/// size, pane moves) or any widget under the lock screen.
///
/// Keys typed into the lock screen's own field still arrive, with their
/// editing chords, Ctrl+Alt (AltGr) and Option's characters; every other
/// chord with Ctrl, ⌘ or Alt is taken. It must be registered before the
/// app's own handlers: early handlers run in the order they were added.
KeyEventResult Function(KeyEvent) lockKeyGuard(AppLock lock) {
  return (event) {
    return KeyEventResult.ignored; // mutation: the guard takes nothing
    // ignore: dead_code
    final context = FocusManager.instance.primaryFocus?.context;
    final inLock = context?.findAncestorWidgetOfExactType<LockScreen>() != null;
    if (!inLock) return KeyEventResult.handled;
    final keys = HardwareKeyboard.instance;
    if (keys.isMetaPressed) return KeyEventResult.handled;
    if (keys.isControlPressed && !keys.isAltPressed) {
      final editing = {
        LogicalKeyboardKey.keyA,
        LogicalKeyboardKey.keyC,
        LogicalKeyboardKey.keyV,
        LogicalKeyboardKey.keyX,
      };
      return editing.contains(event.logicalKey)
          ? KeyEventResult.ignored
          : KeyEventResult.handled;
    }
    if (keys.isAltPressed && !keys.isControlPressed) {
      // Option+key typing a character is typing; Alt+arrow is a chord.
      final typed = event.character;
      return typed != null && typed.isNotEmpty
          ? KeyEventResult.ignored
          : KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  };
}

/// Puts the app lock over [child]: the lock screen while it is locked, a plain
/// cover while the app is inactive and the window may be snapshotted.
///
/// [child] stays in the tree, so sessions go on connected and tabs keep their
/// state; it is only not painted, not focusable and not reachable while
/// locked. A touch or a key anywhere restarts the idle clock.
class AppLockGate extends StatefulWidget {
  const AppLockGate({super.key, required this.lock, required this.child});

  final AppLock lock;
  final Widget child;

  @override
  State<AppLockGate> createState() => _AppLockGateState();
}

class _AppLockGateState extends State<AppLockGate> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_key);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_key);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  bool _key(KeyEvent event) {
    widget.lock.touch();
    return false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      widget.lock.lifecycle(state);

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.lock,
      builder: (context, _) {
        final locked = widget.lock.locked;
        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) => widget.lock.touch(),
          onPointerSignal: (_) => widget.lock.touch(),
          child: Stack(
            fit: StackFit.expand,
            children: [
              ExcludeFocus(
                excluding: locked,
                child: ExcludeSemantics(
                  excluding: locked,
                  child: Offstage(offstage: locked, child: widget.child),
                ),
              ),
              if (locked)
                LockScreen(lock: widget.lock)
              else if (widget.lock.covered)
                const LockCover(),
            ],
          ),
        );
      },
    );
  }
}

/// What stands in for the app while it is inactive: the name and nothing else.
class LockCover extends StatelessWidget {
  const LockCover({super.key});

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return ColoredBox(
      key: const ValueKey('app-lock-cover'),
      color: p.bg,
      child: const Center(child: TuiText('JEANSH', bold: true, size: 16)),
    );
  }
}

/// The lock screen: biometrics first if they are on, a PIN or password
/// otherwise, and the one way out for a forgotten one.
class LockScreen extends StatelessWidget {
  const LockScreen({super.key, required this.lock});

  final AppLock lock;

  @override
  Widget build(BuildContext context) {
    // Its own Overlay: this sits above the app's navigator, which is what
    // gives a text field its Overlay for selection handles and menus. An
    // entry is built once, so what changes lives in the body's own state.
    return Overlay(
      initialEntries: [
        OverlayEntry(
          builder: (context) => Material(
            key: const ValueKey('app-lock-screen'),
            color: TermulThemeData.of(context).palette.bg,
            child: _LockBody(lock: lock),
          ),
        ),
      ],
    );
  }
}

class _LockBody extends StatefulWidget {
  const _LockBody({required this.lock});

  final AppLock lock;

  @override
  State<_LockBody> createState() => _LockBodyState();
}

class _LockBodyState extends State<_LockBody> {
  final _pin = TextEditingController();
  final _focus = FocusNode();
  Timer? _tick;
  String? _problem;
  bool _busy = false;
  bool _forgot = false;
  bool _wasWaiting = false;

  AppLock get _lock => widget.lock;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final waiting = _lock.lockedUntil != null;
      // The field was off for the wait: the cursor goes back to it.
      final back = _wasWaiting && !waiting;
      _wasWaiting = waiting;
      if (_lock.failures > 0) setState(() {});
      // After the rebuild that turns the field on again.
      if (back) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focus.requestFocus();
        });
      }
    });
    if (_lock.biometricsOn) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _biometric());
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    _pin.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _biometric() async {
    if (_busy || !mounted) return;
    final result = await _lock.unlockWithBiometrics();
    if (!mounted) return;
    setState(() {
      _problem = switch (result) {
        BiometricResult.success => null,
        BiometricResult.failed => 'Not recognised. Use your PIN or password.',
        BiometricResult.unavailable =>
          'Biometrics are not available. Use your PIN or password.',
      };
    });
  }

  Future<void> _submit() async {
    final text = _pin.text;
    if (_busy || text.isEmpty) return;
    setState(() => _busy = true);
    final result = await _lock.unlock(text);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _pin.clear();
      _problem = switch (result) {
        UnlockResult.ok => null,
        UnlockResult.wrong => 'Wrong PIN or password.',
        UnlockResult.lockedOut => null,
      };
    });
    _focus.requestFocus();
  }

  Future<void> _wipe() async {
    setState(() => _busy = true);
    await _lock.wipeAndDisable();
  }

  String? _wait() {
    final span = _lock.lockoutLeft;
    if (span == null) return null;
    final left = (span.inMilliseconds / 1000).ceil();
    return left >= 60
        ? 'Too many wrong tries. Try again in ${(left / 60).ceil()} min.'
        : 'Too many wrong tries. Try again in $left s.';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _lock,
      builder: (context, _) {
        final wait = _lock.lockedUntil == null ? null : _wait();
        return SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: _forgot ? _forgotBody() : _body(wait),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _body(String? wait) {
    final locked = wait != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const TuiText('JEANSH', bold: true, size: 16),
        const SizedBox(height: 4),
        const TuiText('Locked', tone: TuiTextTone.muted),
        const SizedBox(height: 24),
        TuiField(
          label: 'PIN or password',
          controller: _pin,
          focusNode: _focus,
          obscure: true,
          autofocus: true,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          enabled: !locked && !_busy,
          errorText: wait ?? _problem,
          onSubmitted: (_) => _submit(),
        ),
        const SizedBox(height: 16),
        TuiButton(
          label: 'Unlock',
          logName: 'Unlock',
          onPressed: locked || _busy ? null : _submit,
        ),
        if (_lock.biometricsOn) ...[
          const SizedBox(height: 8),
          TuiButton(
            label: 'Use biometrics',
            logName: 'Use biometrics',
            variant: TuiButtonVariant.ghost,
            onPressed: _busy ? null : _biometric,
          ),
        ],
        const SizedBox(height: 8),
        TuiButton(
          label: 'Forgot PIN',
          logName: 'Forgot PIN',
          variant: TuiButtonVariant.ghost,
          onPressed: _busy ? null : () => setState(() => _forgot = true),
        ),
      ],
    );
  }

  Widget _forgotBody() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const TuiText('FORGOT PIN', bold: true, size: 16),
        const SizedBox(height: 16),
        const TuiText(
          'There is no way round the lock. Turning it off deletes every '
          'saved password, private key and passphrase on this device. Your '
          'hosts stay, and you enter their secrets again.',
          tone: TuiTextTone.yellow,
        ),
        const SizedBox(height: 24),
        TuiButton(
          label: 'Delete secrets and turn off',
          logName: 'Wipe secrets',
          variant: TuiButtonVariant.danger,
          onPressed: _busy ? null : _wipe,
        ),
        const SizedBox(height: 8),
        TuiButton(
          label: 'Back',
          logName: 'Back to lock',
          variant: TuiButtonVariant.ghost,
          onPressed: _busy ? null : () => setState(() => _forgot = false),
        ),
      ],
    );
  }
}
