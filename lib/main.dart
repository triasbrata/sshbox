import 'package:flutter/material.dart';

import 'src/app.dart';
import 'src/security/app_lock.dart';
import 'src/session/port_forwards.dart';
import 'src/session/session_log.dart';
import 'src/telemetry/crash_reporting.dart';
import 'src/telemetry/telemetry.dart';
import 'src/ui/duplicate_tab.dart';
import 'src/ui/image_cache_limit.dart';
import 'src/ui/onboarding_page.dart';
import 'src/ui/right_click.dart';
import 'src/ui/settings_index.dart';
import 'src/ui/settings_page.dart';
import 'src/ui/tab_order.dart';
import 'src/ui/text_size.dart';
import 'src/ui/title_bar.dart';
import 'src/ui/tui.dart';
import 'src/platform.dart';
import 'src/windows/windows.dart';
import 'src/telemetry/app_log.dart';

Future<void> main() async {
  JeanshBinding.ensureInitialized(
    ctrlOpensLinks: () => linkModifier.chosen == LinkModifier.control,
  );
  capImageCache(PaintingBinding.instance.imageCache);
  // termul's notice, which the licences page shows: see tui.dart.
  registerTermulLicense();
  // First, before anything saves a setting: whether this is a fresh install,
  // which starts on termul's onboarding.
  await onboardingDone.load();
  // Before the first frame, so a shell opens in the chosen font with the
  // chosen keys and the app in its chosen colours, rather than changing a
  // moment later when they arrive.
  await terminalSettings.load();
  await uiTextSize.load();
  await keyBarSettings.load();
  await appTheme.load();
  await gitInDrawer.load();
  await tabPosition.load();
  await duplicateTab.load();
  await duplicateTrust.load();
  await chatEnterSends.load();
  await localTmux.load();
  await showDotfiles.load();
  await copyOnSelect.load();
  await clipboardWrite.load();
  await askBeforeClosing.load();
  await closeKeepsTmux.load();
  await tmuxSessionLimit.load();
  await localOpenCommand.load();
  await linkModifier.load();
  await settingsSection.load();
  // Before the first frame, so a lock that is on starts locked.
  await appLock.load();
  // Likewise, so the first tab is never drawn under the Mac's window buttons.
  await watchTitleBar();
  // Before any session can connect, so its entry joins the saved log rather
  // than being wiped by it.
  await sessionLog.load();
  // Before any host is saved: the first time, it takes the port forwards
  // hosts kept themselves, which a host's next save no longer writes.
  await portForwards.load();
  // Before the app runs, because whether Sentry is started at all depends on
  // it: turned off, `SentryFlutter.init` is never called and no crash handler
  // is ever installed. See `runWithCrashReporting`.
  await telemetryOn.load();
  // Last run's log becomes the previous one a bug report can carry.
  await appLog.load();
  // Whether the runner can open more than one window decides what the app is
  // the root of: one view, which `runApp` gives it, or one a window, which
  // `runWidget` leaves to it. See [WindowSet].
  final windows = isDesktop ? ChannelWindowBackend() : null;
  final multi = windows != null && await windows.supported;
  await runWithCrashReporting(
    () => multi
        ? runWidget(SshboxApp(windows: windows, multiWindow: true))
        : runApp(const SshboxApp(windows: SingleWindow())),
  );
}
