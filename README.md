# Jeansh

[![Coverage](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Ftriasbrata%2Fsshbox%2Fbadges%2Fcoverage.json)](https://github.com/triasbrata/sshbox/actions/workflows/ci.yml?query=branch%3Amain)

A mobile-first SSH client built with Flutter, targeting Android and iOS.

It was called sshbox; the Dart and Kotlin package names, the `sshbox://`
deep-link scheme and the repo keep that name.

## License

Source-available, not open source: see [LICENSE](LICENSE). The official
builds, on Google Play, are paid for. Build it yourself from this repository
and you may use your build for free, but you may not give it, or the source,
to anyone else. Pull requests are welcome from collaborators, and whatever is
contributed may ship in the paid builds.

## Why this stack

| Layer | Choice | Reason |
| --- | --- | --- |
| Terminal emulator | [`xterm2`](https://pub.dev/packages/xterm2) 5.2.0 | Maintained fork of `xterm.dart`; the original has gone quiet |
| SSH | [`dartssh2`](https://pub.dev/packages/dartssh2) 4.1.0 | Pure Dart, so Android and iOS run identical code with no JNI or cinterop |
| Secrets | `flutter_secure_storage` 11 | Android Keystore and iOS Keychain |
| Host list | `shared_preferences` | Non-secret metadata only |
| Web tabs | [`webview_flutter`](https://pub.dev/packages/webview_flutter) 4.14 | Android System WebView — Chrome's engine — inside a tab; a Custom Tab is an activity of its own and cannot be one |

A local shell was never on the table: iOS forbids `fork`/`exec` outright, and
on Android the W^X rules since API 29 stop an app executing binaries from its
own data directory — which is why Termux is pinned to `targetSdk 28` and left
Google Play. An SSH client sidesteps all of it.

## Architecture

```
lib/
  main.dart
  src/
    app.dart                        MaterialApp, dark-only theme
    models/host_profile.dart        a saved destination, holds no secrets
    data/
      host_repository.dart          host list in shared_preferences
      secret_store.dart             passwords and keys in the platform keystore
      known_host_store.dart         trust-on-first-use host key pinning
    session/
      terminal_session.dart         protocol-agnostic session interface
      dartssh2_transport.dart       the SSH implementation of it
      tailnet_forwarder.dart        servers started in a session, onto the tailnet
      tmux.dart                     tmux control mode: a tab's panes and layout
    files/
      file_browser.dart             protocol-agnostic filesystem interface
      sftp_file_browser.dart        the SFTP implementation of it
    ui/
      tabs_shell.dart               pinned host list + a tab per session/file
      hosts_page.dart               host list
      host_edit_page.dart           add / edit a host
      terminal_page.dart            TerminalView wired to a session
      tmux_panes.dart               tmux's panes laid out as tmux laid them out
      key_bar.dart                  the accessory keyboard row
      ctrl_click.dart               the URLs and paths a Ctrl+tap opens
      file_browser_page.dart        a VS Code-style file tree, as a drawer
      file_editor_page.dart         read and edit one remote file, in a tab
      web_page.dart                 a web page opened from a link, in a tab
      file_search_page.dart         find text under a directory
      settings_page.dart            Settings: the terminal's font and size
assets/
  fonts/<family>/                   the terminal's fonts, each with its license
```

`dartssh2` is imported in exactly two files, `dartssh2_transport.dart` and
`sftp_file_browser.dart`. Both are SSH implementations of an interface that
mentions no protocol; everything else is written against the interface.

### The one structural decision that matters

`dartssh2` is never wired directly into the terminal widget. Everything the UI
touches goes through `TerminalSession` / `SessionTransport` in
`session/terminal_session.dart`, which mention SSH nowhere.

That seam exists for mosh. On mobile the operating system suspends a
backgrounded app and its TCP connection dies — iOS gives roughly 30 seconds.
Mosh survives suspension and IP changes, and it is the single biggest reason
Termius and Blink feel better than a plain SSH client. Adding it here means
writing one more `SessionTransport` and changing the line that picks it; no
widget has to learn that anything changed.

`FileBrowser` in `files/file_browser.dart` is the same move made twice. Today
the only implementation is SFTP over the session already open. Later a daemon
on the host could replace it — HTTP for the CRUD, and a WebSocket only where streaming
actually pays: search results arriving as they are found, transfer progress,
file watching. None of that is decided yet, and the interface does not care
which arrives.

The interface is deliberately shaped by what the pages need rather than by
what SFTP offers. Modelling it on SFTP would force a daemon into a
round-trip-per-entry shape and throw away the one advantage it has.

### Security decisions already made

- **Host keys are pinned on first use** (`known_host_store.dart`). A changed
  key is refused rather than silently accepted, which is the difference
  between having and not having MITM protection. `KnownHostStore.forget()`
  is what a user needs after legitimately rebuilding a server.
- **Secrets never touch `shared_preferences`.** They only go to
  `SecretStore`, backed by the platform keystore. To gate reads behind a
  fingerprint, swap `AndroidOptions()` for `AndroidOptions.biometric()` in
  `secret_store.dart` — that is the entire change.
- **`INTERNET` is declared in the main manifest.** Flutter only puts it in the
  debug manifest, so a release build would otherwise ship unable to connect.
- **Cleartext HTTP is allowed** (`network_security_config.xml`), for the web
  tabs: a dev server on a host, or one forwarded to the tailnet, is plain
  `http`, which the WebView otherwise refuses outright. The only other HTTP
  in the app is HTTPS to the notification relay, and the direct
  notifications' tiny server, which answers inside SSH channels rather than
  on a socket — so it changes what a web tab may load and nothing more.
- **Editing a host leaves blank credential fields alone**, so changing a port
  cannot silently wipe a stored key.

### The key bar

`ui/key_bar.dart` is the piece that makes the app usable at all. A soft
keyboard has no Ctrl, Esc, Tab or arrows, which rules out vim, less, tmux and
job control. The bar arms a sticky Ctrl or Alt, and `applyModifiers` folds it
into the next character on its way out — tap `CTRL`, then `c`, and the remote
end receives a real `0x03`.

Cursor keys follow `terminal.cursorKeysMode`, emitting the SS3 form
(`ESC O A`) when an application requests DECCKM and CSI (`ESC [ A`) otherwise.
Sending the wrong one is why arrow keys produce garbage in vim in many
hand-rolled terminals.

The terminal page has no header: the tab strip already names the session. Its
two buttons open the bar instead, dressed as keys — the files drawer, then
upload, then `ESC` and the rest. Without a shell the keys go and those two
stay, greyed out, the way the header used to show them.

A hardware keyboard's Shift+Enter goes out as `ESC CR`, what Alt+Enter sends,
rather than the bare `CR` a terminal otherwise has for it — so Claude Code,
zsh and fish start a new line instead of submitting. It is decided once,
in the input handler of the session's `Terminal` (`session_manager.dart`); a
program that switches on the kitty keyboard protocol gets `CSI 13;2u` instead.
`test/hardware_keyboard_test.dart` holds it there.

The terminal itself doubles as an arrow pad (`SwipeKeyPad`). Long-press a
blank spot (a space, past the end of a line, the padding) until it buzzes,
then, still holding, drag towards the arrow you want; reach further and it
repeats faster. A plain drag scrolls the scrollback, and a double tap sends
Tab.

Long-press a character instead and it selects the word, with a lighter tick;
still holding, drag to widen it word by word. Once you lift, it looks and
works like selected text anywhere else on Android: Flutter's own handles at
each end, which you drag a cell at a time (they may cross), and the platform's
toolbar above it with Copy, Paste and Select all. The toolbar steps aside while
a handle is held. A drag anywhere else scrolls, and the handles and toolbar
follow the text as it scrolls or as output pushes it up. Copy (which says so),
Paste (xterm2's own, as Ctrl+V), a tap on the terminal or any key sent to the
shell ends it. A mouse selects with a drag as before.

### The magic key

`ui/magic_key.dart` floats a round Enter key over the terminal, for when the
keyboard is down. Tap it for Enter. Drag it to move it; throw it at a side and
it tucks in half off the screen. Left alone for a few seconds it fades to 60%
so the output under it shows through; a touch brings it straight back.

Hold it and two rings of keys open round it, each on its own band. The inner
ring has the arrows where they point, with ESC, TAB, `^C` and `^D` between.
The outer ring holds, behind each of those, one or two keys that go with it
(`magicSubKeys`): PgUp and Home behind ↑, PgDn and End behind ↓, Home or End
and a word jump behind ← and →, Shift+Tab behind TAB, a double ESC behind ESC,
`^Z` and `^\` behind `^C`, `^L` and `^R` behind `^D`. The first of each pair
sits right behind its key and the second one step clockwise. Slide toward a
key and lift to send it. How far you slide picks the ring: a little way up is
↑, straight on further is PgUp, and leaning clockwise out there is Home.
Lifting in the middle sends nothing. Near an edge both rings fan into the room
that is left, each outer key still behind its inner one.

Tucked into a side, that fan reaches halfway across the screen, so there the
outer ring is a short pull instead: slide toward a key until it lights up, go
on about 30 dp and the key behind it lights up, ease back and the inner key
has it again. The switch back sits a few dp inside the switch out, so a thumb
resting on the line does not flicker between the two. Out there it only ever
lights a key behind the one you pulled toward — straight on for the first,
a lean clockwise for the second — never one hanging off its neighbour, however
tightly a corner packs the fan.

### Ctrl+tap

VS Code's Ctrl+click, for a touch screen. With CTRL armed on the bar — or Ctrl
held on a hardware keyboard, which covers a mouse click with Ctrl — every URL
and path on screen gets a thin underline, and a tap on one opens it instead of
raising the keyboard: a URL in a web tab beside the shell, a folder as the
root of the files drawer, a file in a tab of its own, the way one picked in
the drawer opens. The tap types nothing, a program reading the mouse does not see it, and
it uses CTRL up whether it hit anything or not. A path that is not there says
**Not found:** and the path.

**On a desktop the key is yours to pick.** Settings → **Open links with**
chooses which key a click holds: ⌘ (the default) or Ctrl on a Mac, where
iTerm2, Terminal and VS Code all open links on ⌘-click and Ctrl+click is a
right click; Ctrl (the default) or Alt on Linux and Windows. Whichever is
picked, the other one opens nothing, and its click reaches the program in the
terminal as a click. A phone or tablet has only Ctrl — a hardware keyboard's,
or the bar's CTRL — so it offers no choice, and a key saved on another
platform gives way to that platform's default. `LinkModifierSetting` in
`ui/settings_page.dart` holds it.

**Links open in a tab.** A Ctrl+tapped URL, a forwarded port's **Open** and a
Tailscale sign-in all go through `openUrl` in `ui/terminal_page.dart`, which
opens a web page in a tab of its own beside the shell it came from — see
[Tabs](#tabs). With no shell to put it beside — the web tab's own **Open in
browser**, or a port's toast still up after its tab closed — the page goes to
a Custom Tab instead: the phone's default browser — Chrome, Firefox, Edge —
draws it over the app with its own engine, cookies and sign-ins, and Back
comes back to the app. A browser that cannot do Custom Tabs gets the link as
an ordinary page; `mailto:` and the like go wherever Android sends them; and
when nothing takes it a red toast says **No app can open** and the link.
No `<queries>` is needed for this: url_launcher fires the Custom Tabs intent
without asking the package manager first, which is the only thing Android 11's
package visibility restricts.

The text is read back from the terminal's own buffer (`ui/ctrl_click.dart`),
rows the terminal wrapped joined up again, and quotes, brackets and the full
stop of a sentence taken off. A `:12` or `:12:3` after a path is read and
dropped — the editor cannot open at a line yet — and grep's `path:3:text`
works too. A bare `README.md` is tried when tapped but never underlined: it
could as easily be a word with a dot in it, and asking the host about every
one would be a round trip each.

**A relative path starts where the program that printed it is.** When Claude
Code prints `lib/src/ui/magic_key.dart`, that is relative to Claude Code's
project, not to wherever the shell was. `LiveSession.foreground()` asks the
host which process has the terminal and where it is, from `/proc`, on an exec
channel beside the shell:

- The shell is the oldest process with a terminal whose environment carries
  this connection's `SSH_CONNECTION` — the phone's address and port, which no
  two connections share — and whose parent's does not. sshd and tailscaled
  set it only in what they start, and everything else on the connection
  comes later. A marker variable sent with the shell would be simpler, but
  dartssh2 fails the shell when sshd refuses one, and Tailscale SSH drops them
  unless the tailnet policy lists them.
- Field 8 of `/proc/<shell>/stat` is the terminal's foreground process group,
  and its `cwd` is the answer. Its name, and whether it is the shell itself,
  come back with it.
- The shell's pid is kept until the connection goes.

On a host without `/proc` — anything but Linux — a relative path is taken from
home, and the snack bar says so when that misses. In a tab set to use tmux,
tmux answers instead, for the focused pane — see [tmux](#tmux). Inside a tmux
or screen started by hand, what it finds is the multiplexer's client rather
than the pane.

### Settings and fonts

The gear in the host list's bar opens Settings (`ui/settings_page.dart`). Its
one section so far is **Terminal**: a preview, the font size (9 to 24, 13 by
default) and the font, each font's row drawn in that font. The preview is
drawn by xterm2's own view, so its cells, colours and glyphs are what a shell
gets. A choice applies at once to every open terminal, tmux's panes included —
each is re-measured in the new cells and tmux is told how many fit now — and
is saved as `sshbox.terminal.fontFamily` and `sshbox.terminal.fontSize`.
`main` reads them before the first frame, so a shell never opens in one font
and resizes into the other a moment later.

The fonts ship in the APK, so they work offline:

| Font | From | Notes |
| --- | --- | --- |
| Cascadia Mono | [microsoft/cascadia-code](https://github.com/microsoft/cascadia-code) 2407.24 | PowerShell's and Windows Terminal's font |
| Cascadia Code | the same | Cascadia with ligatures; xterm2 draws a cell at a time, so none form in the terminal |
| CaskaydiaCove Nerd Font Mono | [ryanoasis/nerd-fonts](https://github.com/ryanoasis/nerd-fonts) 3.5.1 | Cascadia Code patched with prompt glyphs |
| JetBrains Mono | [JetBrains/JetBrainsMono](https://github.com/JetBrains/JetBrainsMono) 2.304 | |
| Fira Code | [tonsky/FiraCode](https://github.com/tonsky/FiraCode) 6.2 | |
| System monospace | Android | the default, and what the terminal drew with before |

Each is the static Regular and Bold TTF from the official release, in
`assets/fonts/<family>/` beside its license, the SIL Open Font License 1.1.
Italic is left to Flutter's slant. Together they add about 5 MB to the APK,
3.5 MB of it the Nerd Font. Adding one means its files under `assets/fonts/`,
its family in `pubspec.yaml`, and a row in `terminalFonts`;
`test/settings_page_test.dart` fails if the two names differ, which would
otherwise draw in the system font without a word.

**Prompt glyphs never show as boxes.** spaceship and powerlevel10k draw
powerline arrows and a git branch from Unicode's Private Use Area, which no
ordinary font covers — Android's monospace included. Whatever font is picked,
those glyphs fall back to CaskaydiaCove Nerd Font Mono, whose Mono build draws
them a cell wide, and then to xterm2's own list, which ends at the system
monospace; emoji and CJK go where they always went.

## Running it

```sh
flutter pub get
flutter run
```

Tests:

```sh
flutter test
```

### Building for macOS and iOS

On a Mac with Xcode:

```sh
tools/build_apple.sh                  # macos, ios-sim and ios, release
tools/build_apple.sh macos            # just the Mac app
tools/build_apple.sh --team ABCDE12345 ios   # a signed .ipa
```

It runs `flutter pub get`, `flutter analyze` and `flutter test`
(`--skip-checks` drops the last two), then builds each target and leaves its
packages in `dist/<version>+<build>/` with a `SHA256SUMS`:

| Target | Package | Notes |
| --- | --- | --- |
| `macos` | `Jeansh-…-macos.zip`, `Jeansh-…-macos.dmg` | Signed ad hoc ("Sign to Run Locally"): it runs on the Mac that built it; another Mac's Gatekeeper refuses it until the quarantine flag is cleared (`xattr -dr com.apple.quarantine Jeansh.app`) |
| `ios-sim` | `Jeansh-…-ios-simulator.zip` | Always a debug build. `xcrun simctl install booted Runner.app` |
| `ios` | `Jeansh-…-ios-unsigned.ipa` | Without `--team`: unsigned, to sign later or sideload |
| `ios --team ID` | `Jeansh-…-ios.ipa`, `…-ios-dSYMs.zip` | Archived and exported with automatic signing; `--export-method` picks `debugging` (default), `release-testing`, `app-store-connect` or `enterprise` |

A signed build needs Xcode signed in to the team's Apple account (Xcode →
Settings → Accounts) so it can fetch a provisioning profile, or an App Store
Connect API key in `ASC_KEY_PATH`, `ASC_KEY_ID` and `ASC_ISSUER_ID`. A device
only takes a `debugging` build once it is registered with the team.

The Flutter SDK comes from `$FLUTTER` if set, else the version `.fvmrc` pins,
through fvm (installed if missing), else `flutter` on `PATH`.

The macOS app keeps its secrets in the login keychain, not the data protection
keychain `flutter_secure_storage` uses by default, which only answers an app
signed with a provisioning profile (`lib/src/data/secret_store.dart`). Because
an ad hoc signature changes with every build, macOS asks for the keychain
password the first time a new build reads a saved secret. Its sandbox allows
outgoing connections (SSH, web tabs), listening sockets (`ssh -L` port
forwards) and reading a file the user picks (private keys, uploads).

### UI flows

`.maestro/` holds [Maestro](https://maestro.mobile.dev) flows:

```sh
maestro --device <serial> test .maestro/
```

| Flow | Covers | Needs |
| --- | --- | --- |
| `seed_host` | makes the host the others need, through the Add sheet and the host editor, then connects once and trusts the key | an sshd and its credentials, passed as `SSH_HOST`, `SSH_PORT`, `SSH_USER`, `SSH_PASSWORD` |
| `smoke` | app starts, host list renders | nothing |
| `deeplink_resume` | `sshbox://host/<id>` opens that host's terminal — the same payload a notification carries | nothing |
| `tabs` | opening a host adds a tab, switching away keeps the session, closing the tab ends it | a reachable host with a stored credential — a tab that cannot connect offers reconnect in place of its close button |
| `connect_and_keybar` | SSH connects and the accessory key bar renders | a reachable host with a stored credential |
| `file_browser` | the file tree opens and shows a listing rather than an error | a reachable host with a stored credential |

**Run `seed_host` first on a clean device.** Every flow but `smoke` and
`deeplink_resume` waits on a host row, and a fresh emulator has none — without
it they all fail at their first `extendedWaitUntil`, for a reason that has
nothing to do with the build under test.

**The trust prompt.** A first connection to a host raises `Trust <where>?` from
`connect_sheet.dart`, and no flow used to press it, so every connecting flow
hung on a button nobody would touch and reported it as a timeout somewhere
unrelated. Each now carries an optional `Trust` tap, and `seed_host` answers it
for real — the one place it is *not* optional, since on a clean device that
prompt must appear.

**Every feature the user has passed says what guards it.** `e2e/coverage.yaml`
maps each `UAT passed` row in CLAUDE.md to its guard — a flow, an
`integration_test`, the widget tests, or an honest `manual` with the reason —
and `python3 tool/e2e_coverage.py` fails when a passed feature has none. Most
are guarded by the widget tests and want no flow at all; e2e is for where the
real platform is load-bearing.

Two things worth knowing before editing these:

**Substring matching hides bugs.** Maestro matches substrings, so an
assertion can pass against the wrong widget entirely: `tabs` asserted "Host"
and was matched by the "Hosts" section header, which is itself only drawn when
the list has hosts and a heading. A green assertion on the wrong widget is
worse than a red one. Assert on something that can only be the thing you mean.

**A host selector must match the card and nothing else.** Flutter merges a
card's texts into one accessibility node and Maestro regex-matches the whole
string, so plain text will not match. Two ways to get it wrong, both made here:

- *Anchored at the name* — `"(?s)WSL via.*"` — matches a host that has never
  connected, but the first connection saves its OS and from then on the card
  leads with the badge (`"24.04.5 LTS\nWSL via tailnet\n…"`), so it stops
  matching the moment the host is used.
- *Open at the front* — `"(?s).*WSL via.*"` — also matches
  `"Close WSL via tailnet"`, the close button of a tab restored from a session
  the app was killed in. Maestro takes the first, deepest match, which is that
  button, so "tap the host" closed the tab instead. It looked like a dead tap in
  the app and was blamed on it; it was this selector.

What only the card has is several lines — label, user@host, auth — where a
tab's name and its close button are one each. So flows use
`'(?s).*${HOST_LABEL}.*\n.*'`, single-quoted so YAML leaves the `\n` to the
regex. Aiming at a tab's name instead, as `duplicate_session` does to long-press
it, use the anchored form, which a close button starting "Close" cannot match.

**Every flow closes what it opens.** A session left live survives the app being
stopped and comes back as a restored tab, which a later flow then trips over. A
gating flow's clean-up is optional, since a gate must never fail on its own
housekeeping; everywhere else it is required.

**`-e` does not override a flow's `env:`.** In Maestro 2.10 a flow's own `env:`
block is applied after the command line's, so `maestro test -e HOST_LABEL=…` is
silently ignored wherever the flow defaults it. Leave out of `env:` anything a
caller must set — `seed_host` keeps no connection defaults for exactly this
reason — and change a shared default like `HOST_LABEL` in every flow at once.

**Never upload Maestro's whole results folder.** It writes every variable into
`maestro.log` and every typed string into `commands.json`, passwords included.
The gate uploads screenshots alone.

**Device choice matters.** Maestro installs a driver APK, and MIUI/HyperOS
refuses new-package installs over adb, so flows cannot run on a Xiaomi device
without lifting that restriction.

**Check the device's ABI before building for it.** The Galaxy A13 (SM-A135F)
here is `armeabi-v7a` only — arm64 hardware shipped with a 32-bit userspace.
An APK built `--target-platform android-arm64` installs onto it perfectly
happily and then dies at launch with `Could not find 'libflutter.so'`, which
reads like an app bug and is not one. `adb shell getprop ro.product.cpu.abilist`
settles it; a plain `flutter build apk --debug` covers every ABI and sidesteps
the question. `connect_and_keybar` additionally fails on
any device that cannot reach the host — that failure is the assertion doing
its job, since the keys only render on a live session.

`test/ssh_transport_live_test.dart` performs a real handshake against an sshd
on `127.0.0.1:22` using a deliberately wrong credential — reaching a clean
"authentication rejected" proves the socket, key exchange, host key pinning
and error mapping all work. It skips itself when nothing is listening on
port 22.

From an Android emulator the host machine is reachable at `10.0.2.2`, so a
local sshd is the easiest first target.

## Authentication

Three modes, chosen per host:

| Mode | What is stored | Notes |
| --- | --- | --- |
| Password | password, in the keystore | Fails fast if none is saved, rather than hanging on repeated prompts |
| Key | private key + passphrase, in the keystore | OpenSSH or PEM |
| Tailscale | **nothing** | tailscaled decides; the first connection may ask you to sign in through a link |

### Tailscale SSH

When a host uses Tailscale SSH, the app sends no credential at all. dartssh2
always appends `none` as the last authentication method to try, so configuring
no identity, no password callback and no keyboard-interactive handler leaves
`none` as the only one attempted — which is exactly what tailscaled expects.
Anything else would be offered first and rejected before it got there.

If the tailnet policy calls for a check, tailscaled sends the URL as an SSH
auth banner and holds the connection open. `session_manager.dart` pulls the
link out of that text and the terminal shows it with a button, which opens it
in a web tab beside the shell; finishing the sign-in is what releases the
session, so there is nothing to submit in the app, and the tab closes itself
once the session is through.
`authTimeout` is raised to five minutes for this mode, because a human is in
the loop.

Once the check passes, later sessions connect straight through until it
expires — which is why this mode ends up being the least friction of the three.

**Reachability, not preference, decides the address.** An emulator cannot see
the tailnet at all (its NAT does not route to the host's tailscale interface),
so it has to use `10.0.2.2` and the system sshd. Only real devices on the
tailnet can use Tailscale SSH.

### Forwarding ports to the tailnet

With **Forward ports to the tailnet** on in the host editor, a server started
in a session goes on the tailnet by itself. Run `vite` on the host, it listens
on `localhost:3000`, and a moment later a blue toast at the top says **Port
3000 is on `<host>.<tailnet>.ts.net:3001`**, with **Open**, for five seconds.
The server stopping takes it off again, and a toast says **Port 3000 closed**;
so does the tab closing.

```
vite ── localhost:3000 ◀── tailscale serve --tcp 3001 ◀── <host>.ts.net:3001
                           (run on the host, over the session's SSH)
```

A phone cannot make a port appear under the server's MagicDNS name, so the
work happens on the host, over the connection the shell already holds:

- **Watching.** A loop on its own exec channel reads `/proc/net/tcp` every two
  seconds and sends back only the listening sockets. A port counts when it is
  the user's own, on loopback or every address, below the ephemeral range
  (32768), not a debugger's, and was not already listening when the session
  connected — a session forwards what it started, not everything the box
  runs. A server listening on IPv4 and IPv6 both is one forward.
- **Debuggers never.** Some ports are not forwarded whoever opened them: V8's
  inspector on 9229, and 9230–9239 where more than one runs (node, deno, and
  workerd under miniflare, wrangler and vite's Cloudflare plugin); Chrome's
  DevTools on 9222; Bun's inspector on 6499; node's old `--debug` on 5858; and
  vite's old HMR port, 24678. They come up beside a dev server rather than
  being one — `vite dev` with Cloudflare's plugin opens workerd's inspector on
  9229 next to vite — and an inspector runs whatever code whoever connects
  sends it. On the tailnet it would be remote code execution on the host, for
  every device the tailnet lets in.
- **Forwarding.** One `tailscale serve --tcp <public> tcp://localhost:<port>`
  per server, in the foreground on a pty channel. Foreground rather than
  `--bg` because tailscaled drops a foreground config the moment its process
  goes, however it goes — `kill -9` included — so a phone that vanishes
  mid-session leaves nothing behind on the host.
- **The public port** is the first one above the server's that nothing on the
  host listens on, so 3000 goes to 3001. The tab remembers it: after a dropped
  connection the same server comes back at the same address.
- **Two tabs on one host** forward a server once. If the tab that forwarded it
  closes while the server keeps running, the other one takes it over.

The channels are closed with dartssh2's `destroy`, not `close`: `close` only
sends EOF and waits for the far end to finish, and neither the loop nor
`tailscale serve` reads stdin, so both would run on until the connection
dropped.

Closing the channel hangs up `tailscale serve` under OpenSSH, whose pty goes
with it. Tailscale SSH keeps the pty until the whole connection goes, and a
`serve` with nothing to write never notices: it kept serving and kept its
public port, so each restart of a server was forwarded one port further up —
3001, then 3002, 3003 — beside forwards that never went. So a forward that ends,
when its server stops, the tab closes or forwarding is switched off, is also
killed by its exact command line (`pkill -xf 'tailscale serve --tcp 3001
tcp://localhost:3000'`) on a channel of its own, and the server's next start
gets the same public port back. Without a connection there is nothing to send
that on, and no need: the host ends what the connection was running.

**What the host needs:** Linux, Tailscale, and permission to change the serve
config without root — `sudo tailscale set --operator=$USER`, once. Without it
the forward is refused, and a red toast in the blue one's place says **Port
3000 not forwarded** with tailscale's own words under it, for eight seconds.
A host that cannot forward at all (no tailscale, not Linux), or whose watch
fails, says **Not forwarding ports** and why, the same way. A refused forward
is not retried until its server restarts. Each forward holds a channel, and
OpenSSH allows ten per connection by default (`MaxSessions`), so about seven
fit beside the shell, the watch and the file browser.

**Recent Vite refuses hostnames it does not know.** Opened at `…ts.net:3001`
it answers "Blocked request. This host is not allowed"; add
`server: { allowedHosts: ['.ts.net'] }` to `vite.config.js`.

**It opens the port to the whole tailnet**, not only this phone — every device
the tailnet's ACLs let reach the host. That is why it is off by default, and
set per host.

## Sessions and resuming

`session/session_manager.dart` owns every open terminal, keyed by host id. The
`Terminal` object holds the scrollback, so it lives there rather than inside a
widget `State` — creating it in the page meant navigating back disposed it and
threw the session away.

`SessionManager.openOrCreate(host)` is the whole "take me back to my session,
or start a new one" rule, in one place. A tap in the host list and a tap on a
notification both route through `SshboxApp.openHost`, so they cannot drift
apart.

## Tabs

`ui/tabs_shell.dart` is the app's one screen: the host list pinned on the left,
then one tab per open session. Nothing is pushed on the navigator — the tab
strip is a *view* of `SessionManager`, so which tabs exist, in what order, and
which one is showing all come from the registry that already owned the
sessions. Opening a host selects its tab; closing a tab is the only thing that
ends a session.

The pages sit in an `IndexedStack`, so every terminal keeps its scrollback,
key bar and connection while another one is on screen. Only the visible page
may hold focus (`ExcludeFocus`), because hidden terminals still have focus
nodes — without it keystrokes land in whichever terminal grabbed focus last,
which means typed commands going to the wrong host. A tab shown again puts the
focus back on its terminal (the focused pane, with tmux), its file's text or
its web view, without raising the soft keyboard, so a hardware keyboard types
into what is on screen; only letters in a file wait for a tap into the text,
since re_editor takes them through the soft keyboard's connection.

**Files get tabs too.** The folder button opens the files drawer over the
shell; tapping a file there gives it a tab of its own, named
`<host> · <file>` — the host by its own name, the one its prompt shows, so
`DESKTOP-L2EPDPG · main.dart` rather than `WSL via tailnet · main.dart` — next
to the session it was read over. The session asks the host once per
connection, as it comes up (`uname -n`, cut at the first dot the way bash's
`\h` and zsh's `%m` cut it); until the answer arrives, or on a host that cannot
give one, the tab carries the host list's name instead. Picking
the same file again returns to its tab rather than opening a second one, and
closing a session takes its file tabs with it — they are read over that
session and cannot outlive it.

**So do links.** A web link from a session — Ctrl+tapped, a forwarded port's
**Open**, a sign-in check — gets a tab beside that session's shell, after its
files, under a globe. It is named by the page's own title once one has
loaded, and by the host until then: `box.ts.net` while
`http://box.ts.net:3001` loads. Android System WebView draws it, Chrome's
engine, through `webview_flutter`. A link already showing in one of the
session's tabs goes back to that tab. The tab closes with its ×, and with its
shell, whose link it was; but it needs nothing of the connection — the phone
fetches the page itself — so a shell reconnecting leaves it open. A sign-in
check's tab also closes itself once the session is through the check, and
whoever was still on it lands back in the shell. Some identity providers,
Google in particular, refuse to sign in inside an embedded web view; a check
that goes through one needs the bar's **Open in browser**, below. The app
does not pass the web view off as a browser to get past that: the providers'
policies forbid it.

A slim bar over the page (`ui/web_page.dart`) has back, forward, reload — stop
while a page loads, with a thin line under the bar for how far — the address,
and **Open in browser**, which hands the page to the phone's browser the way a
link with no shell opens. Tap the address to edit it and Go loads it; one
typed without a scheme gets `https://`. JavaScript is on, as in any browser,
and a popup opens in the same tab. What a page opens that is not for the web —
`mailto:`, `tel:`, `intent:` — goes to Android, as it would from a browser.

Keys typed in a web tab go to the page. The key bar and the magic key are the
shell page's, so a web tab shows neither, and the hidden terminal cannot take
focus back (`ExcludeFocus`, above). A hardware keyboard's Tab and arrows
would still be taken by Flutter to move its own focus — a web view has no key
handling of its own — so the page hands every key straight on to the view.

**A tab whose shell has ended** — closed by the host, dropped, or never
reached — trades its close button for a reconnect one, a cable. The terminal
page has no header left to hold it. Closing such a tab instead is **Close
session** in the host's menu on the host list. A tab that has not been asked
to connect yet, for the one frame before its page does, keeps its close button
rather than flashing the other.

**Long-press a shell's tab** for **Duplicate session**: another shell on the
same host, opened the way a tap in the host list opens one — at the end of the
strip, and shown. It starts where any new shell on the host starts, not in
the folder the first one had reached. A file or web tab has no menu. On a
host set to use tmux the menu also splits and closes panes — see
[tmux](#tmux).

**Room on the strip.** A phone fits about one and a half tabs, so the space
goes where it is read: the selected tab gets 180dp of name — enough for
`host · file.dart` — and the rest get 110dp and an ellipsis. A file tab too
narrow for its name cuts the host rather than the file, which is what tells two
files on one host apart. The pinned host list drops to its icon while you are
on a session, and selecting a tab scrolls it into view, so a notification tap
never lands on a tab that is off the right-hand edge.

**Deep link:** `sshbox://host/<hostId>` opens that host, resuming its terminal
if one is still open. Test it without any push infrastructure:

```sh
adb shell am start -a android.intent.action.VIEW -d "sshbox://host/<hostId>"
```

Both entry points are handled: `getInitialLink()` for a tap that cold-starts
the app, and `uriLinkStream` for one that arrives while it is already running.
Missing the first is the usual reason a notification only works when the app
was already open.

### Staying connected in the background

`session/session_keepalive.dart` runs an Android foreground service for as
long as any session is connected, and stops it when the last one closes. The
persistent notification it shows is a requirement of the platform, not
information the user needs — hence the low-importance channel.

This is not optional polish. Android freezes a backgrounded app and its TCP
connections die with it, and the bar for "backgrounded" is low: opening the
file picker to upload something was enough to drop a live shell before this
existed. Termux and Termius both run such a service for the same reason.

Android 14 wants the service type declared in two places that must agree —
`FOREGROUND_SERVICE_DATA_SYNC` in the manifest, and
`ForegroundServiceTypes.dataSync` when starting the service.

**What a session still does not survive:** the app process actually being
killed. Sessions live in memory, so if Android reclaims the app there is
nothing to return to and the next open is a fresh connection. iOS has no
equivalent to any of this — a suspended app there always reconnects, so the
keep-alive is a no-op off Android.

### Multi-window and floating windows

Split screen on a tablet and the OEM floating window (Samsung's pop-up view,
the Android desktop windowing shell) are one system feature, and the app only
has to declare it can be resized: `android:resizeableActivity` plus a
`<layout>` giving the window its minimum and default bounds. There is no
Flutter-side code for it.

Two things already in place are what make that declaration safe:

- `android:configChanges` lists `screenSize|smallestScreenSize|screenLayout|
  density`, so a resize reconfigures the activity instead of recreating it.
  Without that, dragging the split-screen divider would restart `MainActivity`
  and take every live shell with it.
- `TerminalView` reports its new size on every layout pass, which reaches
  `LiveSession.onResize` and then `shell.resizeTerminal` — so `vim` and `tmux`
  on the far end reflow to the new window instead of drawing to a size that no
  longer exists.

The declared minimum is 320x280dp: the tab strip (44dp) and key bar (48dp)
leave roughly eleven terminal rows between them.

**One window, not two.** Dragging out a second Jeansh window gives it a second
Flutter engine, and therefore its own `SessionManager` — the two windows would
not share sessions. Sharing them means moving sessions out of the isolate, so
Jeansh is meant to be one window beside another app, not beside itself.

## tmux

With **Use tmux** on in the host editor, a tab on that host is a tmux session,
and tmux's panes are the app's own terminals: laid out the way tmux split
them, with a thin line between, and no status bar, no borders drawn in text
and no Ctrl-b. Long-press the tab for **Split right**, **Split down** and
**Close pane**. They act on the focused pane, the one last touched, which is
outlined; the key bar, the magic key, the swipe pad and both keyboards type
into it. The tab's icon turns into a split pane to say which mode it is in.

```
tab ── SSH exec channel, no pty ── tmux -u -C new-session -A -s sshbox-<id>
         %output %1 <bytes>       ──▶ pane %1's Terminal
         send-keys -t %1 -H <hex> ◀── what is typed into it
```

This is tmux's control mode, the way iTerm2 uses it (`session/tmux.dart`).
The tab writes tmux commands and reads back replies and notifications; each
pane is an xterm2 `Terminal` fed from its own `%output`.

- **One tmux session per tab**, named `sshbox-<id>` with an id made when the
  tab opens. A dropped connection reattaches to it: the panes come back with
  their programs still running, each filled in from `capture-pane` along with
  its cursor and screen. Closing the tab kills it. The id is random rather
  than the tab's number, so a tab never lands in a session left behind by an
  earlier run of the app, or by another device.
- **tmux decides the sizes.** The tab tells tmux how many cells it has room
  for (`refresh-client -C WxH`), tmux answers with a layout, and each pane's
  view goes at exactly its cells, with the divider in the one cell tmux leaves
  between neighbours. `ui/tmux_panes.dart` measures a cell the way xterm2
  does.
- **Keys go as hex** (`send-keys -H`), so no byte is read as tmux syntax or
  looked up as a key binding: Ctrl-b is just Ctrl-b to the program.
- **Output is read as bytes.** tmux writes control bytes in `%output` as
  octal but UTF-8 as it is, so a character a pane wrote in two reads arrives
  split across two lines, and each pane decodes its own.
- **What a terminal says back on its own is dropped.** tmux is the programs'
  real terminal and has already answered "what are you" and "where is the
  cursor"; the pane's `Terminal` answering as well would type its answer
  into the program.
- **tmux knows where each pane is.** A split starts in the focused pane's
  folder, and `LiveSession.foreground()` asks tmux for the focused pane's
  program and folder rather than reading `/proc`, which would find tmux
  itself: a relative path Ctrl+tapped in a pane starts from that pane.
- **No tmux on the host** falls back to a plain shell, and says why.

It needs tmux on the host; it was built against 3.2a.
`test/tmux_live_test.dart` runs the real thing when tmux is installed where
the tests run — split, type, drop and reattach, kill — against a tmux server
of its own.

**Not yet:** tmux windows as tabs (a tab shows its session's current window),
dragging a divider to resize, copy mode, and zooming a pane. Nor does a tab
come back after Android kills the app: its session is left running on the
host, as is one closed while its connection was already down (`tmux ls`
lists them as `sshbox-…`).

## Notifications

A notification carries a `sshbox://host/<hostId>` payload, so tapping one goes
through the same router as a deep link — there is no second code path to keep
in sync.

The whole flow, as sequence diagrams: [docs/notification-architecture.md](docs/notification-architecture.md).

`notifications/notification_gateway.dart` displays them and handles taps,
including `getNotificationAppLaunchDetails()` for a tap that cold-starts the
app. `notifications/push_messaging.dart` is only the delivery half: FCM hands
over a message, the gateway does the rest.

**Message shape** — data-only, deliberately:

```json
{ "data": { "hostId": "1788717544349041", "title": "Build done", "body": "…" } }
```

A `notification` block would let Android post its own notification while the
app is backgrounded, and that one carries no payload to route with.

Every shell the app opens is told two ways to reach the phone: a port on the
host that comes straight down its own connection, and the host's own key for
the relay that sends the push. See [Sending one from a server](#sending-one-from-a-server).
**Copy notification key** on a host's edit page copies its relay key for a
server that won't take it.

**Testing without a server:** `sshbox://notify/<hostId>` posts a notification
locally, so the whole notify → tap → resume path can be exercised with adb:

```sh
adb shell "am start -a android.intent.action.VIEW \
  -d 'sshbox://notify/<hostId>?title=Build%20done&body=Tap%20to%20return'"
```

Firebase config lives in `android/app/google-services.json` and the
`applicationId` must match the `package_name` inside it.

### Sending one from a server

Two ways, and neither needs anything on the server but curl: straight down
the SSH connection while its session is open, and through the relay
otherwise.

**Straight down the connection.** Before a connection opens its shell, it
asks the host to listen on a port of the host's own loopback for us — `ssh
-R` on `127.0.0.1`, a port the host picks. What connects there comes down
that connection to the app, which answers it itself, as a tiny HTTP server
would, and shows it as a notification that opens the host when tapped. No
FCM, no relay, no internet: it works while the session is open, in the
background too. Nothing listens on the phone.

```sh
curl --connect-timeout 2 -m 5 "$LC_SSHBOX_NOTIFY_URL" \
  -H "Authorization: Bearer $LC_SSHBOX_NOTIFY_SECRET" \
  --data-urlencode "title=Build" \
  --data-urlencode "body=build done"
```

Only `POST /v1/send` is answered, with the connection's secret as its bearer
token. The body is a form, as there, or JSON: `body` is required and cut at
1000 characters, and `title` is "Jeansh" when left out, cut at 100. It
answers 200 `{"ok":true}`; 401 for a wrong secret; 400, 404, 405, or 413
past 16 KB otherwise; and hangs up on a request that has not arrived in five
seconds. A host that will not forward — `AllowTcpForwarding no`, say — still
connects, and its shells get neither variable.

**Through the relay.** [jeansh-notify](https://github.com/triasbrata/jeansh-notify),
a Cloudflare Worker at `https://jeansh-notify.brata.cloud`, holds the Firebase
credentials and sends a push, which reaches the phone with no session open.
Every request to it is signed, the way Indonesia's SNAP payment API signs
one, with a key only that host holds:

| Header | Holds |
| --- | --- |
| `X-PARTNER-ID` | the key id: the push key up to its colon |
| `X-TIMESTAMP` | the time, `yyyy-MM-ddTHH:mm:ssTZD`, as in `2026-09-14T08:15:30+07:00` |
| `X-EXTERNAL-ID` | 16 to 64 of `A-Z a-z 0-9 -`, new for each request |
| `X-SIGNATURE` | the ECDSA P-256 SHA-256 signature, DER, in standard base64 |

What is signed is
`<METHOD>:<PATH>:<lowercase hex SHA-256 of the body>:<X-TIMESTAMP>:<X-EXTERNAL-ID>`;
an empty body hashes the empty string. The relay checks the signature with
the key's public half and sends the push for the host the key belongs to.
With openssl and curl:

```sh
# A push through the relay, signed with this host's key, which Jeansh writes to
# ~/.config/jeansh/notify-key. Title and
relay_notify() {
  key=$(cat ~/.config/jeansh/notify-key) || return 1
relay_notify() {
  esc() { printf %s "$1" | sed 's/[\\"]/\\&/g'; }
  body=$(printf '{"title":"%s","body":"%s"}' "$(esc "$1")" "$(esc "$2")")
  ts=$(date -u +%Y-%m-%dT%H:%M:%S+00:00)
  id=$(openssl rand -hex 16)
  hash=$(printf %s "$body" | openssl dgst -sha256 -r | cut -d' ' -f1)
  # The key reaches openssl on a file descriptor: never on disk or in ps.
  sig=$(printf 'POST:/v1/send:%s:%s:%s' "$hash" "$ts" "$id" |
    openssl dgst -sha256 -sign /dev/fd/3 3<<EOF | openssl base64 -A
-----BEGIN PRIVATE KEY-----
$(printf %s "${key#*:}" | fold -w 64)
-----END PRIVATE KEY-----
EOF
  )
  curl -fsS https://jeansh-notify.brata.cloud/v1/send \
    -H 'Content-Type: application/json' \
    -H "X-PARTNER-ID: ${key%%:*}" -H "X-TIMESTAMP: $ts" \
    -H "X-EXTERNAL-ID: $id" -H "X-SIGNATURE: $sig" \
    --data-binary "$body"
}
```

The relay repo's [notify.sh](https://github.com/triasbrata/jeansh-notify/blob/main/notify.sh)
does the same, after trying the direct way, and installs as `sshbox-notify`.

**One key per host.** The key is `<key id>:<private key>`, the
private key PKCS#8 DER in standard base64. Jeansh writes it to
`~/.config/jeansh/notify-key` on the host (0600, in a 0700 folder) at every
connect, before the shell starts, and does not put it in the environment.
Older versions sent it as `LC_SSHBOX_KEY`; a script that still reads that
reads the file instead:

```sh
LC_SSHBOX_KEY=$(cat ~/.config/jeansh/notify-key)
```

or sends with `jeansh notify "Title" "body"` (direct way first, then the
relay), which needs the **jeansh command** switch on the host's edit page.
The file is written whether or not that switch is on. Each saved host has its own: a
P-256 key pair the app makes at the host's first connect and registers with
the relay (`POST /v1/register`, with the phone's FCM token, the public key's
SPKI DER in base64 and the host id). The key id is `jnk_` and the first 32
characters of the base64url SHA-256 of that SPKI, worked out on both sides.
The relay gets only the public half; the FCM token goes to no server. When
FCM replaces the token, every key is registered again for the new one and
keeps its id, so servers holding it carry on. With the relay out of reach, a
connect leaves the file as it was and the next one tries again. Deleting a
host revokes its key (`DELETE /v1/key`, signed with that key). **Settings →
Notifications → Reset notification keys** revokes every host's key, for when
one has got out: servers holding an old key stop notifying until their host
reconnects and gets a new one.

The two together, the direct way first:

```sh
notify() {
  curl -fsS --connect-timeout 2 -m 5 "$LC_SSHBOX_NOTIFY_URL" \
    -H "Authorization: Bearer $LC_SSHBOX_NOTIFY_SECRET" \
    --data-urlencode "title=$1" --data-urlencode "body=$2" >/dev/null ||
  relay_notify "$1" "$2" >/dev/null
}

# then, at the end of something slow:
make build; notify Build "build selesai"
```

Jeansh passes these with every shell it opens, plain or tmux:

| Variable | Holds |
| --- | --- |
| `LC_SSHBOX_NOTIFY_URL` | `http://127.0.0.1:<port>/v1/send`, the port the host listens on for this connection |
| `LC_SSHBOX_NOTIFY_SECRET` | this connection's own secret, 32 random bytes in base64url |
| `LC_SSHBOX_HYPERLINKS` | `1`: this terminal opens OSC 8 hyperlinks — see [Links in the terminal](#links-in-the-terminal) |

The first two only when the host listens for us, and the last always. The
host's relay key is a file, not a variable: see **One key per host** above.

**The server has to accept them.** OpenSSH takes only the variables its
`AcceptEnv` lists. Debian, Ubuntu and macOS ship `AcceptEnv LANG LC_*`, which
is why every name starts with `LC_`, the trick iTerm2's `LC_TERMINAL` uses.
Elsewhere, add `AcceptEnv LC_SSHBOX_*` (or `LC_*`) to `sshd_config` and reload
sshd. Tailscale SSH passes them only when the tailnet policy's SSH rule lists
them in `acceptEnv`, as in `"acceptEnv": ["LC_SSHBOX_*"]`, on Tailscale 1.76
or later. A server that refuses them still connects, and its shells get no
direct URL or secret: those are new with each connection and cannot be set by
hand. The relay key does not need `AcceptEnv`: it is a file.

In tmux mode a tab adds the two direct-way names, and `FORCE_HYPERLINK`
(see [Links in the terminal](#links-in-the-terminal)), to tmux's
`update-environment`, once per tmux server, so tmux copies them into the tab's
session when it makes it and at every reattach. A new pane gets this
connection's values even when the tmux server was started by something else;
a pane already running keeps the ones it started with, whose direct URL went
with the connection that gave it — which is what the relay in `notify` above
is for.

**A host's key goes to that host only.** It signs notifications to this
phone and does nothing else, and the relay sends them as that host's, so a
key that gets out of one host cannot speak for another. Deleting the host
revokes it; if one gets out, reset them.

**Keeping the key on the host it was made for.** It is a file on that host
and in no variable, so an `ssh` started from a Jeansh shell has nothing of it
to send on. The same goes for the secret the `jeansh <file>` command signs
with, in `~/.config/jeansh/open-secret`, replaced on every connect. What is
left in the environment, the direct URL and its secret, is of use on the host
that made it only. To also stop the client sending any `LC_*` names onward:

```
# ~/.ssh/config, before any `Host *` block that sends LC_*
Host *
    SendEnv -LC_SSHBOX_*
```

or, per call, `ssh -o 'SendEnv -LC_SSHBOX_*' other-host`. Jeansh edits
neither this file nor a profile for you.

**The direct way's ceiling.** The port is on the host's loopback, so on a
server others log in to, once the connection has ended another local user can
listen on that port and read what a shell left over from the connection sends
to it. They get the text of that one message and nothing more: the secret
stops them sending anything to the phone. It is also why the key
never goes to the direct URL — whoever held the port would hold the key.

## Links in the terminal

A program can print a link as a label with its address hidden, an OSC 8
hyperlink, and Jeansh keeps the address. **Ctrl+tap** opens it — CTRL on the
key bar, or held on a keyboard — as it opens a URL or a path written out; a
`file:` link opens that file on the host. Nothing opens one without Ctrl, and
**long-pressing the label** offers **Copy link address**, which shows where it
goes before anything opens it. From the terminal, a Markdown preview, a chat
or a web tab, only `http`, `https`, `mailto` and `tel` links open; any other
scheme — `intent:`, `javascript:`, a `file:` on the phone, the app's own
`sshbox:` — is refused, with Copy.

Claude Code writes its links this way only when it believes the terminal can
show them, and otherwise as `COR-6025 (https://…)`. `FORCE_HYPERLINK=1` tells
it so:

- **tmux mode** sets it for every pane a tab starts, through
  `update-environment` as above; a shell already running keeps what it had,
  so open a new pane or reconnect. A pane in a Jeansh session then writes
  links for any terminal attached to it, and one attached through tmux older
  than 3.4 shows the label alone.
- **The local shell** on a desktop has it.
- **A plain SSH shell** cannot be sent it: sshd takes only the names
  `AcceptEnv` lists, and one it refuses would cost Jeansh every variable in
  the table above. Jeansh sends `LC_SSHBOX_HYPERLINKS=1` instead, for the
  host's shell profile (`~/.profile`, `~/.bashrc` or `~/.zshrc`) to act on:

```sh
[ -n "$LC_SSHBOX_HYPERLINKS" ] && export FORCE_HYPERLINK=1
```

Inside tmux 3.4 or later Claude Code writes hyperlinks already, counting tmux
as a terminal that shows them.

## Uploading files

The paperclip at the front of the key bar picks a local file, sends it to `/tmp`
on the host over SFTP, and types the resulting remote path at the prompt — so
the next thing you write is a command that uses it.

File transfer is an optional capability (`FileUploadCapable`), probed for
rather than assumed, because not every transport can do it — mosh cannot. The
upload is chunked against the file offset rather than read whole: dartssh2
offers no streaming write, and loading a video into memory is not something a
phone forgives. Filenames are scrubbed to `[A-Za-z0-9._-]`, since they arrive
from Android's picker and end up on a command line.

### Sharing into a session

Any app's share sheet lists Jeansh. The file lands in `/tmp` on the session you
were last in, and its path is typed at the prompt — the same path the paperclip
takes, so there is one upload routine and not two.

A share usually starts the app from dead, which means there is nothing to
upload to yet: the file waits until a host is opened, then goes. Android hands
over a `content://` URI owned by the sending app, which SFTP cannot read, so
`MainActivity` copies it into our cache first and passes only the path across
the method channel.

Android only. iOS needs a separate Share Extension target to appear in its
share sheet.

## Browsing files

The folder button that opens the key bar slides the remote filesystem in as a
drawer from the right. A drawer rather than a screen
because tapping outside it returns you to the terminal in one gesture, from
however deep in the tree you had wandered.

**It is laid out like VS Code's Explorer.** Dense one-line rows, a chevron on
each folder, a file-type icon on each file in the colours VS Code's default
theme uses, and a guide line down every open folder. Tap a folder to open it
in place, tap a file to open it as a tab. The root's header carries VS Code's
four actions — new file, new folder, refresh, collapse all. Everything else
is a context menu: long-press a row, or
right-click it with a mouse, for new file or folder inside it, set as root,
open in terminal, type path in terminal (shell-quoted, so the next thing you
write is a command that uses it), copy path, rename and delete. Rows are 32dp
rather than VS Code's 22px, which a finger cannot hit reliably.

**The tree hangs from one root.** **Set as root** re-hangs the tree from a
folder; the root's name on its header opens a menu of the folders above it,
which is the way back out. Back undoes the last re-rooting. The root, the
open folders and the scroll position survive the drawer closing, so picking a
file and coming back does not fold everything shut or jump back to the top;
a new root starts at its top.

**Where the tree starts is part of the host's config.** The host editor has a
**File tree root** field — blank is the login home, and `~/…` or a bare
relative path is taken from home, because SFTP expands neither itself. Each
new connection opens the tree there. **Save root to host config** in the
drawer's overflow menu writes the current root into that field, after a
dialog confirming it: unlike everything else in the drawer it outlives the
session. The saved profile is re-read before writing, so saving a root never
reverts an edit made to the host since the session opened.

The row menu also sends the shell to a folder with `cd`. **Follow in terminal**
in the overflow menu does that without being asked: every folder tapped, to
open it or to shut it, and every new root. Tapping a file only opens it, and
opening the drawer or refreshing moves nothing. Off by default, because it
types into a live shell on every tap.

Every `cd`, asked for or followed, first asks the host what the terminal is
running, through the `LiveSession.foreground()` a Ctrl+tap uses. Only a shell
sitting at its prompt gets the `cd` — and not even then when it is already in
that folder, so opening and shutting one types a single `cd`. With a program
in the foreground, where a `cd` would land as input to it, nothing is typed
and an amber toast names it: `claude is running — not moving the shell`. A
host that cannot say (not Linux, the probe failed) or does not answer within
1.5s gets nothing typed either, and the toast says which. In a tab set to use
tmux, tmux answers for the focused pane and the `cd` goes to it; inside a tmux
started by hand the probe sees tmux rather than the pane's shell, so every
`cd` is refused there.

**Toasts** (`ui/toast.dart`, on the `toastification` package) are cards in
their kind's colour — blue info, green success, amber warning, red error —
that slide in at the top, under the status bar. Each goes by itself after a
second, counting down along its bottom edge; a touch holds it, a swipe or its
× sends it off sooner. They stack rather than queue, three at most, so a
refusal for every folder tapped is on screen at once instead of each waiting
its turn, and words already showing are not said twice. A message's first
line is its title and any more go under it, since the title stops at two.

**A picked file opens as a tab**, named `<host> · <file>`, beside the session
it was read over:

```
files drawer ──tap──▶ tab `<host> · <file>`
   └── SFTP, over the session already open
```

One answer on every screen size, rather than a pane on a tablet and a pushed
screen on a phone — the tab strip is already the app's way of holding more
than one thing at once, and a file is one more thing. Picking a file that is
already open returns to its tab rather than stacking a second copy, and
closing a session takes its file tabs with it: they are read over that
session's own browser, which cannot outlive it. Every file tab on a session
shares that one browser, because a browser per tab is a channel per tab
sitting idle on the server.

Everything the pages touch goes through `FileBrowser`. They import no SSH, no
SFTP and no HTTP, which is what makes the transport swappable later.

**Errors are normalised in the adapter, not the pages.** SFTP status codes and
a daemon's HTTP responses look nothing alike, and letting either leak would
make the UI fluent in two error languages. `FileBrowserException` carries one
readable line plus a `fault` for the handful of cases a user can act on
differently — too large, not text, permission denied, gone.

**Refusing beats guessing.** A file over 1 MiB is not truncated into the
editor, it is refused with its size; a file with a NUL byte in it is refused as
binary; a file that is not valid UTF-8 is refused rather than decoded loosely,
because showing mojibake means saving mojibake back over the original.

### Search

Search is an optional capability (`FileSearchCapable`), probed for the same way
file upload is. Over SFTP it shells out to `grep -rnIF` on the session's own
connection — literal string, binaries skipped, capped at 500 hits — and runs on
submit rather than per keystroke, because each run is a process walking a tree
on the far end.

That is honestly the weaker half of the promise: a daemon could stream ranked
hits as it finds them. Having two implementations of unequal quality is exactly
why search is stated as a separate capability rather than folded into
`FileBrowser`.

## Releasing

### Build numbers

`pubspec.yaml`'s `version: X.Y.Z+N` holds the version name, X.Y.Z, which
users see, and the build number, N, which is Android's `versionCode` and
iOS's `CFBundleVersion`.

CI numbers every release, and nothing on this machine does: each push to
`main` that changes the app gets the next patch and build number as a
`vX.Y.Z` tag, and each build writes that number into its own copy of
`pubspec.yaml` (see From CI below). So the line in the repository decides
only X.Y. For a new major or minor, set it there by hand, or with
`tool/release.sh --name X.Y`, and push. Its Z and N stay as they were and
are only what a local build reports. The repository has no git hooks.

### A release from this machine

Without `android/key.properties`, a release build falls back to the debug key,
and Play refuses a bundle signed with it. So make an upload key once. Keep it
outside the repo, and back it up: if it's lost, only Play support can reset
it.

```sh
keytool -genkeypair -v -keystore ~/keys/jeansh-upload.jks \
  -keyalg RSA -keysize 2048 -validity 10000 -alias upload
```

Then write `android/key.properties`, which git ignores. It's a Java
properties file, so double any backslash in a password.

```properties
storeFile=/home/you/keys/jeansh-upload.jks
storePassword=…
keyAlias=upload
keyPassword=…
```

Then, from a clean tree:

```sh
tool/release.sh                # or: tool/release.sh --name 1.1
```

The script:
1. refuses to run without the key, or with uncommitted changes;
2. builds `build/app/outputs/bundle/release/app-release.aab`;
3. checks that the bundle isn't debug-signed;
4. prints the bundle's versionName and versionCode.

`--name` first sets X.Y in `pubspec.yaml` and keeps N: `--name 1.1` turns
1.0.13+13 into 1.1.13+13. Commit that change afterwards.

### Publishing to Play, from the same machine

The release goes to Play from here, with `--publish`, or from CI below.

```sh
tool/release.sh --publish --dry-run   # everything but the commit
tool/release.sh --publish             # the real one
```

`--publish` builds as above and then hands the bundle to
`tool/play_publish.py`, which speaks the Play Developer API v3 with a service
account: it opens an edit, refuses a build number Play already has, uploads
the bundle, puts it on a track and commits. It needs `python3` and `openssl`:
between them they read the key, sign the sign-in token and speak the API,
without a single pip package. Nothing it prints is a secret, so its output is
safe to paste anywhere.

| Flag | Means |
| --- | --- |
| `--publish` | upload and release. Without it nothing is ever uploaded, and no plain `flutter build` can publish by accident |
| `--dry-run` | open the edit, upload the bundle, set the track — then drop the edit instead of committing, so no tester sees anything |
| `--track <id>` | the track to release on. The default, `alpha`, is what Play calls Closed testing. A custom closed track's id is the last part of its address in the Play Console; `production` is refused, and rolls out from the Console by hand |
| `--draft` | leave the release a draft rather than rolling it out. Play takes nothing else until the app has been published once |

The service account's JSON key is read from `$PLAY_SERVICE_ACCOUNT_JSON`, or
from `~/keys/jeansh-play-service-account.json` beside the upload keystore.
Keep it outside the repo — git ignores `*service-account*.json` in case one
lands there anyway. To make one:

1. **Google Cloud**, in the project the Play account is linked to: enable the
   **Google Play Android Developer API**, create a service account, and create
   a **JSON key** for it.
2. **Play Console → Users and permissions:** invite the service account's
   email address, and give it, for Jeansh, **Release apps to testing tracks**.
   Permissions take a few minutes to reach the API.
3. Save the JSON at the path above, `chmod 600` it.

`tool/release.sh --publish` checks the key and the track before the build, not
after it. Any failure before the commit drops the Play edit again, so a run
that dies half way leaves nothing behind and can just be run again.

Release notes are not sent. `store/RELEASE_NOTES.md` and
`store/RELEASE_NOTES.id.md` still describe 1.0 as the first release, and notes
that stale are worse for a real tester than none at all: paste them into the
Play Console instead, where they can be read before they go out.

`tool/test_play_publish.sh` checks what the publisher refuses — a missing or
malformed key, a bad track, `production`, a missing bundle — and that no
output holds the key. It needs no credentials and reaches no network. The
happy path can only be checked against Play itself.

If Play answers the commit with "Changes cannot be sent for review
automatically", the app has a change waiting that only the Console can send:
finish that release there once, then `--publish` again.

### From CI

The repository is public, so GitHub Actions costs nothing.

- `.github/workflows/ci.yml` runs `tool/test_release_flow.sh`,
  `tool/e2e_coverage.py`, `flutter analyze` and `flutter test` on every pull
  request and every push to `main`, as the job `check`.
  `tool/e2e_coverage.py` fails `check` when a CLAUDE.md feature reads "UAT
  passed" and `e2e/coverage.yaml` does not say what guards it, so no feature
  the user has passed can lose its guard without `check` going red; a row
  gets its entry in the same commit, `guard: todo` being always allowed.
  `tool/test_release_flow.sh` checks, among the release flow's
  own steps, that every call of one workflow from another is one GitHub will
  start: a called workflow's jobs may ask for no more permissions than the
  job calling it grants, and a call must pass the inputs it declares. GitHub
  refuses a run that breaks either before any job exists, with nothing but
  "a workflow file issue" to show for it, and actionlint does not check the
  first.

  `flutter test` runs with `--coverage`, and the share of `lib/`'s lines
  the tests reach shows on each run's summary. On `main`, the job `badge`
  then writes it to `coverage.json` on the `badges` branch — that file and
  nothing else, replaced by one commit each time — which the badge at the
  top of this README reads through shields.io. Only the run for `main`'s
  newest commit writes it. A file no test imports at all is left out of the
  count rather than counted as 0%, since lcov lists only what the tests
  load.
- `.github/workflows/tag.yml` numbers every release and drives it through
  the gate. Releases come in batches, not one per push. Commits that change
  the app (`lib/`, `android/`, `ios/`, `macos/`, `linux/`, `windows/`,
  `assets/`, `third_party/`, `pubspec.*`) gather until there are **ten**
  since the last release, or until one of them is a **new feature**, which
  releases at once and takes everything gathered with it. A feature says so
  with a trailer in its commit message, beside `Co-Authored-By:`:

  ```
  Release: feature
  ```

  or `git commit --trailer 'Release: feature'`. Merge commits, and commits
  that change nothing the app is built from, count towards neither; the
  trailer on one of those is ignored. A push short of a release says how
  many have gathered and stops. An urgent fix that cannot wait for ten can
  carry the same trailer. `tool/test_release_flow.sh` runs the step against
  each of these cases in a throwaway repo.

  A release gets the next version: after the highest release tag,
  `vX.Y.Z` annotated `Jeansh X.Y.Z, build N`, comes `vX.Y.(Z+1)` with build
  N+1 on the pushed commit. It goes to X.Y.0 when `pubspec.yaml`'s version
  line asks for a new X.Y by hand, which is all that line still decides.
  Nothing is committed back to `main`.

  That number is not a release yet. It is tagged as a candidate,
  `vX.Y.Z-rc.1`, and `e2e.yml` builds it and drives it on a device:

  - **passed** — `promote` tags the same commit `vX.Y.Z`, with the same
    message, and the run calls `release.yml` for it;
  - **failed** — nothing is promoted, nothing is published, and an issue
    `vX.Y.Z did not pass its end-to-end tests` is opened, naming the
    candidate and linking the run. The next push that changes the app tries
    the same number again as `-rc.2`, and on; each of those that fails is a
    comment on the same issue rather than an issue of its own, and the
    candidate that passes closes it when it is promoted. A candidate's tag is
    never moved or reused, so the rc number is a count of how many tries a
    release has had.

  Only release tags are counted from, so a candidate that never passed
  cannot become the number the next release follows — which also settles
  git's own version order, where `v1.0.68-rc.1` sorts after `v1.0.68`.

  Both tags are made with the run's own `GITHUB_TOKEN`. A tag made that way
  starts no workflow of its own, so the one run drives every stage.
- `.github/workflows/e2e.yml` is the gate: it takes the candidate's tag and
  the version to build it as, drives the app, and reports back whether that
  passed and what share of `lib/` it reached. Nothing it builds is ever
  kept — the candidate is built to be driven and thrown away, and only
  `release.yml`'s own build, from the promoted tag, is published. Its
  coverage shows in the promotion's log line and in the issue when the gate
  fails; a run that could not measure coverage is not a failed one.

  What drives the app, and on which platform, is deliberately not the
  pipeline's business: **the suite belongs to the e2e session**, and more
  than one can live in there as long as one pass or fail and one coverage
  number come out. The tag, the version, the exit status and that number are
  the whole of what the release pipeline depends on.
- `.github/workflows/release.yml` releases a tag's commit. `tag.yml` calls
  it. From the Actions tab you can run it by hand with a tag, to release
  that tag again, or with none, for `main` as it stands. `version` reads
  the tag's number, and each build writes it into its own copy of
  `pubspec.yaml`.
  - `android` runs `tool/release.sh --publish`, which releases on Closed
    testing. Mobile goes straight to its store, and nowhere else. Run by
    hand it is a `--dry-run` unless its box is unticked.
  - `desktop` builds Linux (`tools/build_desktop.sh`), Windows (the same
    zip, built on Windows itself) and macOS (`tools/build_apple.sh`, signed
    ad-hoc), and keeps each in the private R2 bucket `jeansh-builds`, under
    `desktop/<linux|windows|macos>/` with its `SHA256SUMS`. Only the latest
    build is kept: each release replaces the one before, whose files are
    deleted. A dry run, or a run for `main` as it stands, builds but keeps
    nothing, so it never replaces a real release. Nothing else keeps a
    build: no Actions artifact, no build on a GitHub release, and the public
    run log names neither the bucket nor an object. Each build has the host
    it will look for its own updates on baked in, from the repository
    variable `JEANSH_UPDATE_HOST`; unset leaves the updater off.
  - `feed` writes `latest.json` and puts it on the tag's GitHub release, the
    one thing this repository publishes. It reads the three builds back out
    of R2, so the names, sizes and SHA-256s it gives are the objects that are
    really there, and it stops rather than publish a feed whose files are not
    this release's. The feed carries a path under each build's own baked-in
    host and never a URL, so it cannot point a build anywhere else; there is
    no binary on the release and it does not say where the builds are served
    from. See *Updating a desktop build* below, and
    `lib/src/update/updater.dart`.
  - `notes`, once both and `feed` succeed, hands the pull requests merged
    into the app since the last release that has notes, with their
    descriptions, to a model through OpenRouter (`tool/release_notes.py`,
    `anthropic/claude-sonnet-5` unless the repository variable
    `RELEASE_NOTES_MODEL` names another). Commits pushed without a pull
    request go along as their messages, and so does a pull request GitHub
    will not describe. A pull request with a commit carrying
    `Release: feature` is marked as a feature, and each feature gets its
    name, what it does and the steps to use it: where in the app, which
    button, shortcut or command. The other changes are bullets. The model
    writes the notes in English and Indonesian, and they are put first in
    `site/releases.json` in the same bucket. [jeansh.brata.cloud/releases](https://jeansh.brata.cloud/releases)
    reads that one file through an R2 binding, so a release shows there
    without a deploy. The same notes, English then Indonesian, replace the
    one line `feed` gave the tag's GitHub release. `tool/test_release_notes.py`
    checks what it does with a reply.

    "Since the last release that has notes", rather than since the last
    tag, because this job waits on every build: a release with a red build
    gets no notes, even when Play has already taken it, and its changes are
    told in the next release's notes rather than never. The list itself
    says which release that is. A candidate never is one, and a tag released
    again by hand counts from the release before it.
    `tool/test_release_flow.sh` runs this step against a stand-in for R2
    and for the model.

The release reads these secrets from the `release` environment, which only
`main` can deploy to. So they reach no workflow on any other branch or tag,
and a `v*` tag made anywhere else releases nothing:

| Secret | Holds |
| --- | --- |
| `ANDROID_UPLOAD_KEYSTORE_BASE64` | the upload keystore, from `base64 -w0 jeansh-upload.jks` |
| `ANDROID_UPLOAD_STORE_PASSWORD` | the keystore's password |
| `ANDROID_UPLOAD_KEY_ALIAS` | `upload` |
| `ANDROID_UPLOAD_KEY_PASSWORD` | the key's password |
| `PLAY_SERVICE_ACCOUNT_JSON` | the service account's JSON key, its contents rather than a path |
| `R2_ACCESS_KEY_ID` | an R2 API token's Access Key ID, **Object Read & Write** on `jeansh-builds` only |
| `R2_SECRET_ACCESS_KEY` | that token's Secret Access Key |
| `R2_ENDPOINT` | `https://<account id>.r2.cloudflarestorage.com` |
| `R2_BUCKET` | `jeansh-builds` |
| `OPENROUTER_API_KEY` | an OpenRouter API key, for the release notes |
| `JEANSH_SENTRY_DSN` | the Sentry DSN crash reporting sends to, baked into every build, Android and desktop. Not truly a secret, but kept as one so it stays out of the public run log. Unset leaves crash reporting off |

And two repository variables, which are not secrets and are visible to
anyone who can read the settings:

| Variable | Holds |
| --- | --- |
| `JEANSH_UPDATE_HOST` | where the desktop builds are served from, e.g. `https://builds.jeansh.brata.cloud`, baked into each build. Unset leaves the updater off |
| `RELEASE_NOTES_MODEL` | the OpenRouter model the notes are written by, if not `anthropic/claude-sonnet-5` |

Only collaborators can contribute. Pull requests and issues can only be
opened by collaborators. On `main`, a ruleset refuses deletion and force
pushes and asks anyone but an admin for a pull request with one approval and
a green `check`. Another ruleset lets only an admin move or delete a `v*`
tag. Anyone who can write may make one, since GitHub will not let Actions
bypass a ruleset on a personal repository, but a tag releases only when
`tag.yml` makes it on `main`. A workflow from a fork waits for approval, `GITHUB_TOKEN` is read-only
by default, and secret scanning with push protection, Dependabot alerts and
private vulnerability reporting are on.

### Updating a desktop build

Android updates through Play and iOS through the App Store. A desktop build
looks after itself: `lib/src/update/updater.dart` reads a feed, and Settings →
Updates → **Check for updates** asks it at any time. Jeansh also looks once a
day when it starts, and says nothing unless there is something newer.

The feed and the download are deliberately apart:

- **The feed** is `latest.json`, an asset of the newest GitHub release, read
  from `https://github.com/triasbrata/sshbox/releases/latest/download/latest.json`.
  It is metadata only — a version, a build number, and for each of linux,
  windows and macos a path, a size and a SHA-256.
- **The download** is the path from the feed, under the host baked into the
  build at compile time. So the feed never decides which host a build
  downloads from, and a path that could leave that host (an absolute URL, a
  root path, a `..`, a backslash) is refused unread, as is a build the feed
  says is far bigger than any Jeansh build could be.
- **The signature** is `latest.json.sig` beside it: an ed25519 signature over
  `latest.json`'s exact bytes, made in CI by `tools/sign_feed.sh` with the
  release environment's secret `UPDATE_FEED_SIGNING_KEY`. The build carries the
  public key (`lib/src/update/feed_key.dart`) and refuses a feed with no
  signature or a wrong one, saying that a newer release can be downloaded by
  hand from the site. Make the key pair once with `tools/feed_key.sh`, which
  prints only the public key, then
  `gh secret set UPDATE_FEED_SIGNING_KEY --env release < <the private key file>`
  and commit the public key. Until then the file holds a test key, and a
  release build that holds it takes no updates (`tools/check_feed_key.sh` stops
  the desktop builds and the feed before that). The first release with the real
  key goes out to apps whose old updater ignores signatures, so it installs;
  from it on every update is checked.

Two `--dart-define`s carry it, which `tools/build_desktop.sh` and
`tools/build_apple.sh` pass on:

| Define | Holds |
| --- | --- |
| `JEANSH_UPDATE_HOST` | where the builds are served, e.g. `https://dl.jeansh.brata.cloud`; taken from the environment variable of the same name |
| `JEANSH_VERSION` | this build's own `X.Y.Z+N`, which the feed is compared against |

Without `JEANSH_UPDATE_HOST` the updater is off, and Settings says the build
takes no updates. A debug build has neither, so nothing is ever checked while
developing.

What comes down is checked against the feed's SHA-256 before it is kept, and
deleted if it does not match. Nothing is run and nothing is replaced: the file
lands in the user's Downloads and the dialog says what to do with it.

`release.yml`'s `feed` job publishes the feed on every release, reading the
sizes and hashes back out of R2 so they describe the objects that are really
there. One thing is still needed for it to work end to end:

**Serve the bucket.** `jeansh-builds` is private with no public URL today. A
Worker or a custom domain in front of `desktop/` would give
`JEANSH_UPDATE_HOST` something to point at. Then set the repository variable
`JEANSH_UPDATE_HOST`, and the next release bakes it into each build. Until
then every build says it takes no updates, which is the intent: half a
feed and no host would be worse than none.

Serving `desktop/` puts the paid builds where anyone holding a path can fetch
them. That is what an updater with no sign-in means, and the licence already
allows anyone to build Jeansh themselves for free; if the official builds
should stay behind something, the Worker in front of the bucket is where that
belongs, not the feed.

Signing the feed is the next step and is not done: an ed25519 key in CI, its
public key baked in beside the host, and the signature checked before the feed
is believed. Today the feed is trusted because GitHub serves it over TLS and
only an admin can publish a release, and the SHA-256 in it is what guards the
download.

### The first upload, by hand

Play's API can't upload to an app that has never had a bundle, so the first
one goes through the Play Console:
1. create the app;
2. upload the bundle from `tool/release.sh` to Internal testing;
3. accept Play App Signing.

After that, `tool/release.sh --publish` does it.

`store/` holds the listing, the privacy policy and the release notes, in
English and Indonesian. `store/PLAY_CONSOLE.md` walks through the rest of the
Console: Data safety, the foreground service declaration, content rating and
testing.

## Not done yet

- **APNs / iOS push.** Only FCM on Android is wired.
- **Your own relay.** Its address is one constant, `notifyRelay` in
  `notifications/notify_key.dart`; a self-hosted
  [jeansh-notify](https://github.com/triasbrata/jeansh-notify) means changing
  it and building.
- **mosh.** The seam is in place, the transport is not. No mature mosh
  implementation exists in Dart, so this is real work, not a wiring job.
- **Downloading a file to the phone.** The browser reads and writes text in
  place; pulling a binary down to local storage is not wired.
- **A daemon on the host**, to replace SFTP where it is slow. `FileBrowser` is
  the seam; nothing has been written against it yet.
- **Biometric unlock**, key generation and import from file, and a font
  size per orientation (Settings has one for both).
- **More of a browser in a web tab:** downloads (handed to the phone's browser
  for now), `<input type=file>`, popups as tabs of their own, Back stepping
  back through a page's history, and HTTP auth prompts. Google refuses to sign
  in inside any embedded web view, so a Google login in a web tab — a
  Tailscale check that goes through Google included — needs **Open in
  browser**.
