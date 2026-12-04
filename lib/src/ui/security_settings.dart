import 'package:flutter/material.dart';

import '../security/app_lock.dart';
import 'termul/components.dart';
import 'termul/termul_theme.dart';
import 'toast.dart';

/// Settings › Security: the app lock and what goes with it.
class SecuritySettings extends StatefulWidget {
  const SecuritySettings({super.key, required this.lock});

  final AppLock lock;

  @override
  State<SecuritySettings> createState() => _SecuritySettingsState();
}

class _SecuritySettingsState extends State<SecuritySettings> {
  bool _biometricsAvailable = false;

  AppLock get _lock => widget.lock;

  @override
  void initState() {
    super.initState();
    _lock.biometrics.available().then((ok) {
      if (mounted) setState(() => _biometricsAvailable = ok);
    });
  }

  Future<void> _turnOn() async {
    final set = await showDialog<_NewPin>(
      context: context,
      builder: (_) => _SetPinDialog(
        offerBiometrics: _biometricsAvailable,
        title: 'Set a PIN or password',
      ),
    );
    if (set == null) return;
    await _lock.enable(set.pin, withBiometrics: set.biometrics);
    if (mounted) showToast(context, 'App lock on');
  }

  Future<void> _turnOff() async {
    final pin = await showDialog<String>(
      context: context,
      builder: (_) => const _AskPinDialog(title: 'Turn off app lock'),
    );
    if (pin == null) return;
    final done = await _lock.disable(pin);
    if (!mounted) return;
    showToast(context, done ? 'App lock off' : 'Wrong PIN or password');
  }

  Future<void> _change() async {
    final old = await showDialog<String>(
      context: context,
      builder: (_) => const _AskPinDialog(title: 'Current PIN or password'),
    );
    if (old == null || !mounted) return;
    if (!await _lock.check(old)) {
      if (mounted) showToast(context, 'Wrong PIN or password');
      return;
    }
    if (!mounted) return;
    final set = await showDialog<_NewPin>(
      context: context,
      builder: (_) => const _SetPinDialog(title: 'New PIN or password'),
    );
    if (set == null) return;
    await _lock.change(old, set.pin);
    if (mounted) showToast(context, 'PIN changed');
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _lock,
      builder: (context, _) {
        final on = _lock.enabled;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TuiSwitch(
              label: 'App lock',
              logName: 'App lock',
              value: on,
              onChanged: (want) => want ? _turnOn() : _turnOff(),
            ),
            if (!on) ...[
              const SizedBox(height: 8),
              const TuiText(
                'Ask for a PIN or password to open Jeansh. Sessions stay '
                'connected while it is locked.',
                tone: TuiTextTone.muted,
                size: 12,
              ),
            ],
            if (on) ...[
              const SizedBox(height: 16),
              if (_biometricsAvailable)
                TuiSwitch(
                  label: 'Unlock with biometrics',
                  logName: 'App lock biometrics',
                  value: _lock.biometricsOn,
                  onChanged: _lock.setBiometrics,
                ),
              const SizedBox(height: 16),
              const TuiText('Lock when idle for', tone: TuiTextTone.muted),
              const SizedBox(height: 8),
              TuiSelect<int>(
                options: [
                  for (final m in AppLock.idleChoices)
                    (m, m == 0 ? 'Never' : '$m min'),
                ],
                value: _lock.idleMinutes,
                onChanged: _lock.setIdleMinutes,
              ),
              const SizedBox(height: 16),
              const TuiText(
                'Lock after leaving the app',
                tone: TuiTextTone.muted,
              ),
              const SizedBox(height: 8),
              TuiSelect<int>(
                options: const [(0, 'Immediately'), (60, 'After 1 min')],
                value: _lock.leaveSeconds,
                onChanged: _lock.setLeaveSeconds,
              ),
              const SizedBox(height: 16),
              TuiSwitch(
                label: 'Hide content in app switcher and screenshots',
                logName: 'App lock hide content',
                value: _lock.hideContent,
                onChanged: _lock.setHideContent,
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  TuiButton(
                    label: 'Lock now',
                    logName: 'Lock now',
                    variant: TuiButtonVariant.ghost,
                    onPressed: _lock.lock,
                  ),
                  TuiButton(
                    label: 'Change PIN',
                    logName: 'Change PIN',
                    variant: TuiButtonVariant.ghost,
                    onPressed: _change,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              const TuiText(
                'Forgot the PIN? There is no way round it: the lock screen '
                'can turn the lock off, and that deletes every saved '
                'password and key.',
                tone: TuiTextTone.muted,
                size: 12,
              ),
            ],
          ],
        );
      },
    );
  }
}

class _NewPin {
  const _NewPin(this.pin, this.biometrics);
  final String pin;
  final bool biometrics;
}

/// Where a PIN or password is chosen, typed twice.
class _SetPinDialog extends StatefulWidget {
  const _SetPinDialog({required this.title, this.offerBiometrics = false});

  final String title;
  final bool offerBiometrics;

  @override
  State<_SetPinDialog> createState() => _SetPinDialogState();
}

class _SetPinDialogState extends State<_SetPinDialog> {
  static const minLength = 4;
  final _pin = TextEditingController();
  final _again = TextEditingController();
  bool _biometrics = true;
  String? _problem;

  @override
  void dispose() {
    _pin.dispose();
    _again.dispose();
    super.dispose();
  }

  void _save() {
    if (_pin.text.length < minLength) {
      setState(() => _problem = 'At least $minLength characters.');
    } else if (_pin.text != _again.text) {
      setState(() => _problem = 'The two do not match.');
    } else {
      Navigator.pop(
        context,
        _NewPin(_pin.text, widget.offerBiometrics && _biometrics),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return TuiDialog(
      title: widget.title,
      actions: [
        TuiButton(
          label: 'Cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: () => Navigator.pop(context),
        ),
        TuiButton(label: 'Save', logName: 'Save PIN', onPressed: _save),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TuiField(
            label: 'PIN or password',
            controller: _pin,
            obscure: true,
            autofocus: true,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
          ),
          const SizedBox(height: 12),
          TuiField(
            label: 'Again',
            controller: _again,
            obscure: true,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            errorText: _problem,
            onSubmitted: (_) => _save(),
          ),
          if (widget.offerBiometrics) ...[
            const SizedBox(height: 12),
            TuiSwitch(
              label: 'Unlock with biometrics',
              value: _biometrics,
              onChanged: (on) => setState(() => _biometrics = on),
            ),
          ],
        ],
      ),
    );
  }
}

/// Asks for the lock's PIN, to turn it off or change it.
class _AskPinDialog extends StatefulWidget {
  const _AskPinDialog({required this.title});

  final String title;

  @override
  State<_AskPinDialog> createState() => _AskPinDialogState();
}

class _AskPinDialogState extends State<_AskPinDialog> {
  final _pin = TextEditingController();

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return TuiDialog(
      title: widget.title,
      actions: [
        TuiButton(
          label: 'Cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: () => Navigator.pop(context),
        ),
        TuiButton(
          label: 'Continue',
          logName: 'Confirm PIN',
          onPressed: () => Navigator.pop(context, _pin.text),
        ),
      ],
      child: DefaultTextStyle.merge(
        style: TextStyle(color: p.text),
        child: TuiField(
          label: 'PIN or password',
          controller: _pin,
          obscure: true,
          autofocus: true,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
      ),
    );
  }
}
