#!/usr/bin/env bash
# Runs integration_test/ against the real desktop app, natively and unattended.
#
# One script, three platforms, because each is headless in a different way:
#
#   Linux    a virtual framebuffer, so genuinely no display at all
#   Windows  a window in the runner's own session that nobody looks at
#   macOS    the same
#
# Only Linux is headless in the strict sense. Saying otherwise would be a lie
# a CI log would eventually tell on.
#
#   tools/e2e_desktop.sh            # this machine's platform
#   tools/e2e_desktop.sh linux      # or windows, macos
#   tools/e2e_desktop.sh linux --plain-name 'a diff'   # the rest goes to
#                                   # flutter test, here to run one test
#
# Exits non-zero if any test fails, which is what a release gate reads.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

target="${1:-}"
if [ -z "$target" ]; then
  case "$(uname -s)" in
    Linux) target=linux ;;
    Darwin) target=macos ;;
    MINGW* | MSYS* | CYGWIN*) target=windows ;;
    *) echo "Unknown platform $(uname -s); pass linux, windows or macos" >&2
       exit 2 ;;
  esac
fi
shift $(($# > 0 ? 1 : 0))

tests=${E2E_TESTS:-integration_test/desktop_smoke_test.dart}

# A run narrowed to some tests, or the no-portal one, is that run alone:
# the window phases follow only a whole run.
phases=1
[ -n "${JEANSH_E2E_NO_PORTAL:-}" ] && phases=
[ -n "${E2E_TESTS:-}" ] && phases=
# One share of the tests (JEANSH_E2E_SHARD=i/n): the window phases follow
# share 0 alone, so a split run still has them once.
case "${JEANSH_E2E_SHARD:-0/1}" in 0/*) ;; *) phases= ;; esac
for arg in "$@"; do
  case "$arg" in --plain-name* | --name* | -n) phases= ;; esac
done
export JEANSH_E2E_PHASES=$phases

# integration_test/window_place_test.dart, once a phase, each a fresh start
# of the app on the same data folder: the window is moved, comes back,
# maximized comes back, and a rectangle saved off every screen comes back on
# the one there is — that last one written here, between runs, where the app
# keeps it. Nothing of a Jeansh used on this machine is touched: Linux runs in
# the run's own data folder (below), Windows in a throwaway %APPDATA%, and on
# a Mac the two keys the window keeps are put back as they were. The
# arguments given to this script are the smoke tests' alone.
window_phases() {
  local target=$1 rc=0 data=""
  if [ "$target" = windows ]; then
    data=$(mktemp -d)
    mkdir -p "$data/cloud.brata/Jeansh"
  fi
  local domain=dev.triasbrata.sshbox frame='NSWindow Frame Jeansh'
  local full=JeanshWindowFullScreen kept_frame="" kept_full=""
  if [ "$target" = macos ]; then
    kept_frame=$(defaults read "$domain" "$frame" 2>/dev/null) || kept_frame=""
    kept_full=$(defaults read "$domain" "$full" 2>/dev/null) || kept_full=""
    defaults delete "$domain" "$frame" 2>/dev/null || true
    defaults delete "$domain" "$full" 2>/dev/null || true
  fi
  # oversize (#155, window 4): a rectangle saved bigger than the screen, which
  # the window must come back fitted to. Linux always; Windows and macOS when
  # E2E_EXTRA_WINDOW_PHASES names it.
  local phases="move restore maximized offscreen ${E2E_EXTRA_WINDOW_PHASES:-}"
  [ "$target" = linux ] && phases="$phases oversize"
  for phase in $phases; do
    if [ "$phase" = oversize ]; then
      case "$target" in
        linux)
          # No window manager: under openbox a window larger than the screen is
          # cut to it by the manager whatever the runner asked for (a runner that
          # never fitted it came back 1280x900 all the same), so the fit is only
          # the runner's own with none to do it.
          [ -z "${WP_WM_PID:-}" ] || kill "$WP_WM_PID" 2>/dev/null || true
          sleep 1
          printf '%s\n' '100 100 5000 4000 0 0' \
            >"$XDG_DATA_HOME/cloud.brata.terminal/window.txt" ;;
        windows) printf '%s\n' '0 0 8000 6000 0' \
                   >"$data/cloud.brata/Jeansh/window.txt" ;;
        macos) defaults write "$domain" "$frame" \
                 '0 0 8000 6000 0 0 1440 900 ' ;;
      esac
    fi
    if [ "$phase" = offscreen ]; then
      case "$target" in
        linux) printf '%s\n' '-5000 -5000 760 520 0 0' \
                 >"$XDG_DATA_HOME/cloud.brata.terminal/window.txt" ;;
        windows) printf '%s\n' '-6000 -6000 -5240 -5480 0' \
                   >"$data/cloud.brata/Jeansh/window.txt" ;;
        macos) defaults write "$domain" "$frame" \
                 '-6000 -6000 760 520 0 0 1440 900 ' ;;
      esac
    fi
    if [ "$target" = windows ]; then
      APPDATA=$(cygpath -w "$data") flutter test \
        integration_test/window_place_test.dart -d windows \
        --dart-define=JEANSH_E2E_WINDOW=$phase || { rc=1; break; }
    else
      flutter test integration_test/window_place_test.dart -d "$target" \
        --dart-define=JEANSH_E2E_WINDOW=$phase || { rc=1; break; }
    fi
  done
  if [ "$target" = macos ]; then
    defaults delete "$domain" "$frame" 2>/dev/null || true
    defaults delete "$domain" "$full" 2>/dev/null || true
    [ -n "$kept_frame" ] && defaults write "$domain" "$frame" "$kept_frame"
    [ -n "$kept_full" ] && defaults write "$domain" "$full" -bool "$kept_full"
  fi
  [ -n "$data" ] && rm -rf "$data"
  return $rc
}

# lost_result OUT DONE_NOW DONE_BEFORE: whether a phase that exited non-zero
# is only a result flutter_tools lost: its output holds the finalization error
# for the listener dir and no failed test, and the test wrote a new "phase X
# done" line (DONE_NOW above DONE_BEFORE) after its checks. tools/
# test_e2e_desktop_lost.sh holds each of these to its word.
lost_result() {
  grep -q 'unhandled error during finalization of test' "$1" &&
    grep -q 'PathNotFoundException.*flutter_test_listener' "$1" &&
    ! grep -q '❌' "$1" && ! grep -q 'Some tests failed' "$1" &&
    [ "$2" -gt "$3" ]
}

# integration_test/multi_window_phases_test.dart, several windows (#344): a
# phase a fresh start of the app on a data folder of its own, under a window
# manager. The last phase ends with the app quitting, since its last window
# closes, so flutter test is expected to fail there: what it must have seen
# is written to a file by the test and by a watcher that outlives it, and
# read here.
mw_phases() {
  local rc=0 lost=0 data note out done_before done_now
  data=$(mktemp -d)
  note="$data/jeansh-e2e-mw-last.txt"
  for phase in ${E2E_MW_PHASES:-t1 t2 t3 t4 save restore buttons churn drop last}; do
    echo "experiment: ${JEANSH_WIN_EXPERIMENT:-control} phase: $phase"
    # A drag between windows is run with no window manager, as the smoke
    # tests' file drops are: under openbox the same drag reached no window.
    if [ "$phase" = drop ] && [ -n "${MW_WM_PID:-}" ]; then
      kill "$MW_WM_PID" 2>/dev/null
      MW_WM_PID=
      sleep 1
    fi
    if [ "$phase" = last ]; then
      JEANSH_E2E_MW_DIR=$data XDG_DATA_HOME=$data timeout 240 flutter test \
        integration_test/multi_window_phases_test.dart -d linux \
        --dart-define=JEANSH_E2E_MWINDOW=$phase 2>&1 | tee "$data/last.log" || true
      # The process is gone when the test never got to write "windows left"
      # (3 s after the click) or the watcher saw it end; and no question.
      if grep -q ready "$note" 2>/dev/null && ! grep -q asked "$note" &&
        { grep -q ended "$note" || ! grep -q 'windows left' "$note"; }; then
        echo "✅ multi-window: the last window closed with no question and the process ended"
      else
        echo "❌ multi-window: the last window: $(cat "$note" 2>/dev/null | tr '\n' ' ')"
        echo "trace: $(cat "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null | tr '\n' ' ')"
        echo "--- the last phase's output, its tail:"
        tail -n 80 "$data/last.log"
        rc=1
      fi
    elif [ "$phase" = bisect ]; then
      JEANSH_E2E_MW_DIR=$data XDG_DATA_HOME=$data timeout 240 flutter test \
        integration_test/multi_window_phases_test.dart -d linux \
        --dart-define=JEANSH_E2E_MWINDOW=$phase 2>&1 | tee "$data/bisect.log" || true
      echo "BISECT RESULT: $(grep -a bisect "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null | tr '\n' ' ')"
      if [ -n "$BISECT_LOG" ]; then
        echo "--- the jeansh: lines of the app's stderr, in order:"
        grep -a "jeansh:" "$data/bisect.log" | tail -n 600
        echo "--- the last 60 lines of the output:"
        tail -n 60 "$data/bisect.log"
      fi
      rm -f "$data/jeansh-e2e-mw-trace.txt"
    elif [ "$phase" = churn ]; then
      # The app's stderr is in flutter test's output, kept to be read for a
      # crash line. A repeated churn phase (E2E_MW_PHASES="churn churn …")
      # starts from an empty trace, so each run counts its own rounds.
      rm -f "$data/jeansh-e2e-mw-trace.txt"
      JEANSH_E2E_MW_DIR=$data XDG_DATA_HOME=$data timeout 400 flutter test \
        integration_test/multi_window_phases_test.dart -d linux \
        --dart-define=JEANSH_E2E_MWINDOW=$phase 2>&1 | tee "$data/churn.log" || true
      rounds=$(grep -c 'churn round' "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null)
      echo "churn run result: $rounds of 10 rounds"
      grep -a 'win:' "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null | tail -n 12 | sed 's/^/last win line: /'
      crashes=$(grep -ciE 'segmentation|signal 11|core dumped|CRITICAL|Lost connection' "$data/churn.log")
      if [ "$rounds" = 10 ] && [ "$crashes" = 0 ]; then
        echo "✅ multi-window: 10 of 10 A+B+C rounds, no quit, no crash line in stderr"
      else
        echo "❌ multi-window: $rounds of 10 A+B+C rounds, $crashes crash lines"
        echo "trace: $(cat "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null | tr '\n' ' ' | tail -c 6000)"
        rc=1
      fi
    else
      # The first four checks are independent: a data folder each, so one
      # that fails leaves no window behind for the next.
      case "$phase" in
        t[1-4] | drop | mv2 | mv3) home=$(mktemp -d) ;;
        *) home=$data ;;
      esac
      # flutter_tools sometimes loses the result of a test that ran: its own
      # temp dir is deleted by its shutdown hook before the listener
      # finalizer, which then fails ("unhandled error during finalization"),
      # and flutter test exits 1 with "0 tests passed" although the test's
      # checks all ran (the app was alive and quiet at its last close in the
      # runner log of passing and failing phases alike). Exactly that, and
      # only that, is accepted, and only when the test wrote its "phase X
      # done" line after its checks, which it does after _runPhase returns:
      # a failed check throws first and writes "failed" instead.
      out=$data/$phase.log
      done_before=$(grep -c "phase $phase done," "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null || true)
      if ! JEANSH_E2E_MW_DIR=$data XDG_DATA_HOME=$home timeout 420 flutter test \
        integration_test/multi_window_phases_test.dart -d linux \
        --dart-define=JEANSH_E2E_MWINDOW=$phase 2>&1 | tee "$out"; then
        done_now=$(grep -c "phase $phase done," "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null || true)
        if lost_result "$out" "${done_now:-0}" "${done_before:-0}"; then
          lost=$((lost + 1))
          echo "⚠ phase $phase: result lost by flutter_tools, accepted on its finished marker"
          echo "::warning::multi-window phase $phase: result lost by flutter_tools, accepted on its finished marker"
        else
          rc=1
          echo "trace: $(cat "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null | tr '\n' ' ')"
        fi
      fi
    fi
  done
  [ "$lost" = 0 ] || echo "multi-window: $lost phase result(s) lost by flutter_tools in this job, accepted on their finished markers"
  rm -rf "$data"
  return $rc
}

if [ "$target" = mw-phases ]; then
  openbox >/dev/null 2>&1 &
  wm=$!
  MW_WM_PID=$wm
  sleep 1
  rc=0
  mw_phases || rc=1
  # The drop phase stops the window manager itself, so there may be none left
  # to kill; under `set -e` that failed kill would end the script with 1.
  kill $wm 2>/dev/null || true
  exit $rc
fi

# The several-windows phases on Windows (#344), the ones that prove the
# Windows runner's own windows: the key that opens one, the close button of
# each, the first closing while another stays, and the windows coming back
# after a restart. Win32 calls from the app's own process (integration_test/
# win_desk.dart) press the keys and click; no window manager here, no
# maximize or minimize, no file drag. A data folder (APPDATA) a phase for the
# independent ones, one for the phases that follow each other.
mw_phases_windows() {
  local rc=0 data home note phase rounds flutter_rc
  # A phase that ends with the app killed exits non-zero: the loop goes on.
  set +e
  data=$(mktemp -d)
  note="$data/jeansh-e2e-mw-last.txt"
  for phase in ${E2E_MW_PHASES:-t1 t2 t3 t4 save restore churn last}; do
    echo "experiment: windows phase: $phase"
    # No window of a phase before is left on the screen to be counted.
    taskkill //F //IM Jeansh.exe >/dev/null 2>&1
    # The app's saved windows and tabs live in the user's own profile, whatever
    # APPDATA says: a phase that is not the second half of one starts without
    # them.
    case "$phase" in
      restore | mvr) ;;
      *) rm -rf "$APPDATA/cloud.brata" ;;
    esac
    case "$phase" in
      t[1-4] | last | mv2 | mv3 | wbuttons | wbuttons_side | whit | walt | wdrop) home=$(mktemp -d) ;;
      *) home=$data ;;
    esac
    # The runner's own log of what it does to each window and how the process
    # ends (appended, one "---- start, pid N" a launch), under the APPDATA the
    # phase runs with: emptied before a phase, shown after it.
    runner_log="$(cygpath -u "$home")/cloud.brata/Jeansh/runner.log"
    rm -f "$runner_log"
    JEANSH_E2E_MW_DIR=$(cygpath -m "$data") APPDATA=$(cygpath -w "$home") \
      timeout 300 flutter test integration_test/multi_window_phases_test.dart \
      -d windows --dart-define=JEANSH_E2E_MWINDOW=$phase 2>&1 | tee "$data/$phase.log"
    flutter_rc=${PIPESTATUS[0]}
    echo "exit: phase $phase flutter test exit code $flutter_rc"
    echo "--- runner.log after phase $phase:"
    tail -n 80 "$runner_log" 2>&1 | cut -c1-240
    echo "--- end of runner.log"
    # What Windows says of a Jeansh.exe that crashed in this phase: an
    # Application Error event carries the exception code (0xc0000005 is an
    # access violation); no event means the process left by itself.
    powershell -NoProfile -Command "Get-WinEvent -FilterHashtable @{LogName='Application'; StartTime=(Get-Date).AddMinutes(-8)} -ErrorAction SilentlyContinue | Where-Object { \$_.Id -in 1000,1001,1002 -or \$_.Message -match 'Jeansh' } | ForEach-Object { \$m = (\$_.Message -replace '\\s+',' '); 'event: ' + \$_.TimeCreated.ToString('HH:mm:ss') + ' id ' + \$_.Id + ' ' + \$_.ProviderName + ' ' + \$m.Substring(0, [Math]::Min(700, \$m.Length)) }" 2>&1 | head -12
    echo "bad state: $(grep "phase $phase .*bad state tolerated" "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null | tail -1)"
    echo "trace tail: $(tail -n 14 "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null | tr '\n' '|' | cut -c1-1800)"
    case "$phase" in
      last)
        if grep -q ready "$note" 2>/dev/null && ! grep -q asked "$note" &&
          { grep -q ended "$note" || ! grep -q 'windows left' "$note"; }; then
          echo "✅ multi-window: the last window closed with no question and the process ended"
        else
          echo "❌ multi-window: the last window: $(tr '\n' ' ' <"$note" 2>/dev/null)"
          echo "trace: $(tr '\n' ' ' <"$data/jeansh-e2e-mw-trace.txt" 2>/dev/null)"
          rc=1
        fi ;;
      churn)
        rounds=$(grep -c 'churn round' "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null)
        if [ "$rounds" = 10 ]; then
          echo "✅ multi-window: 10 of 10 A+B+C rounds, no quit"
        else
          echo "❌ multi-window: $rounds of 10 A+B+C rounds"
          echo "trace: $(tr '\n' ' ' <"$data/jeansh-e2e-mw-trace.txt" 2>/dev/null | tail -c 6000)"
          rc=1
        fi ;;
      *)
        if [ "$flutter_rc" != 0 ]; then
          rc=1
          echo "trace: $(tr '\n' ' ' <"$data/jeansh-e2e-mw-trace.txt" 2>/dev/null)"
        fi ;;
    esac
  done
  rm -rf "$data"
  return $rc
}

# The several-windows phases on macOS: the key that opens a window (Cmd+N),
# each window's close (Cmd+W), the first closing while another stays, the
# windows coming back after a restart, and A+B+C opened and closed ten times.
# Real mouse and key events come from tools/mw_mac_tool.swift, compiled here
# once. The app's saved windows and tabs live in its defaults domain: a phase
# that is not the second half of one starts with that cleared.
mw_phases_macos() {
  local rc=0 data note phase rounds flutter_rc tool domain=dev.triasbrata.sshbox
  local runner_log="$HOME/Library/Application Support/$domain/runner.log"
  # A phase that ends with the app quitting exits non-zero: the loop goes on.
  set +e
  data=$(mktemp -d)
  note="$data/jeansh-e2e-mw-last.txt"
  tool="$data/mwtool"
  # macOS has no timeout of its own; coreutils' is gtimeout, and none is fine.
  local mwtimeout=""
  if command -v timeout >/dev/null 2>&1; then mwtimeout="timeout 600"
  elif command -v gtimeout >/dev/null 2>&1; then mwtimeout="gtimeout 600"; fi
  swiftc -O "$ROOT/tools/mw_mac_tool.swift" -o "$tool" || {
    echo "❌ multi-window: the mac input tool did not compile"
    return 1
  }
  for phase in ${E2E_MW_PHASES:-t1 t2 t3 t4 save restore churn wf last}; do
    echo "experiment: macos phase: $phase"
    case "$phase" in
      restore | mvr) ;;
      # The first-run slides are done: their Skip is tapped through the test
      # binding's own first view, which a runner with several views has not.
      *) defaults delete "$domain" >/dev/null 2>&1
         defaults write "$domain" flutter.sshbox.onboarding.done -bool true
         # The close chain's phases that count presses and not questions.
         case "$phase" in
           mc4) defaults write "$domain" flutter.sshbox.close.ask -bool true ;;
         esac ;;
    esac
    rm -f "$runner_log"
    JEANSH_E2E_MW_DIR="$data" JEANSH_E2E_MW_TOOL="$tool" \
      ${mwtimeout:-} flutter test integration_test/multi_window_phases_test.dart \
      -d macos --dart-define=JEANSH_E2E_MWINDOW=$phase 2>&1 | tee "$data/$phase.log"
    flutter_rc=${PIPESTATUS[0]}
    echo "exit: phase $phase flutter test exit code $flutter_rc"
    echo "--- runner.log after phase $phase:"
    tail -n 80 "$runner_log" 2>&1 | cut -c1-240
    echo "--- end of runner.log"
    echo "runner.log counts after phase $phase: released $(grep -c 'NSWindow released' "$runner_log" 2>/dev/null), still held $(grep -c 'STILL HELD' "$runner_log" 2>/dev/null)"
    # What macOS says of a Jeansh that crashed in this phase.
    ls -t "$HOME/Library/Logs/DiagnosticReports" 2>/dev/null | grep -i "jeansh\|sshbox" | head -3 | sed 's/^/crash report: /'
    echo "bad state: $(grep "phase $phase .*bad state tolerated" "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null | tail -1)"
    echo "trace tail: $(tail -n 14 "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null | tr '\n' '|' | cut -c1-1800)"
    case "$phase" in
      last)
        if grep -q ready "$note" 2>/dev/null && ! grep -q asked "$note" &&
          { grep -q ended "$note" || ! grep -q 'windows left' "$note"; }; then
          echo "✅ multi-window: the last window closed with no question and the process ended"
        else
          echo "❌ multi-window: the last window: $(tr '\n' ' ' <"$note" 2>/dev/null)"
          echo "trace: $(tr '\n' ' ' <"$data/jeansh-e2e-mw-trace.txt" 2>/dev/null)"
          rc=1
        fi ;;
      churn)
        rounds=$(grep -c 'churn round' "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null)
        if [ "$rounds" = 10 ]; then
          echo "✅ multi-window: 10 of 10 A+B+C rounds, no quit"
        else
          echo "❌ multi-window: $rounds of 10 A+B+C rounds"
          echo "trace: $(tr '\n' ' ' <"$data/jeansh-e2e-mw-trace.txt" 2>/dev/null | tail -c 6000)"
          rc=1
        fi ;;
      wf)
        # #394: the verdict is the trace's own line, not flutter's exit code.
        if grep -q 'wf: held' "$data/jeansh-e2e-mw-trace.txt" 2>/dev/null; then
          echo "✅ window-focus: one click switched windows, and no window took the key back"
        else
          echo "❌ window-focus: $(tr '\n' ' ' <"$data/jeansh-e2e-mw-trace.txt" 2>/dev/null | tail -c 5000)"
          rc=1
        fi ;;
      *)
        if [ "$flutter_rc" != 0 ]; then
          rc=1
          echo "trace: $(tr '\n' ' ' <"$data/jeansh-e2e-mw-trace.txt" 2>/dev/null)"
        fi ;;
    esac
  done
  # What the phases left in the app's defaults (the windows the last of them
  # saved, the first-run flag) is not left for the tests that follow: a second
  # saved window shows a second Home in the keychain test.
  defaults delete "$domain" >/dev/null 2>&1
  rm -f "$runner_log"
  rm -rf "$data"
  return $rc
}

# Closing and moving panes on macOS (#385), the ⌘ variants: a Local shell in
# tmux (brew's, on a server of its own), real mouse and key events from
# tools/mw_mac_tool.swift, tmux asked what it holds. A phase says "done" in a
# file of its own, read here rather than flutter test's exit code.
pane_phases_macos() {
  local rc=0 data phase tool domain=dev.triasbrata.sshbox
  set +e
  data=$(mktemp -d)
  tool="$data/mwtool"
  swiftc -O "$ROOT/tools/mw_mac_tool.swift" -o "$tool" || {
    echo "❌ pane-close-move: the mac input tool did not compile"
    return 1
  }
  TMUX_TMPDIR=$(mktemp -d)
  export TMUX_TMPDIR
  unset TMUX TMUX_PANE
  for phase in ${E2E_PANE_PHASES:-m1 m2}; do
    echo "experiment: pane phase: $phase"
    # h5 is the app started again on h4's data and tmux server (#393).
    if [ "$phase" != h5 ]; then
      tmux kill-server 2>/dev/null
      defaults delete "$domain" >/dev/null 2>&1
      defaults write "$domain" flutter.sshbox.onboarding.done -bool true
    fi
    rm -f "$data/pane-$phase.result"
    JEANSH_E2E_PANE_DIR="$data" JEANSH_E2E_MW_TOOL="$tool" flutter test \
      integration_test/pane_close_move_test.dart -d macos \
      --dart-define=JEANSH_E2E_PANE=$phase 2>&1 | tee "$data/$phase.log"
    if [ "$(cat "$data/pane-$phase.result" 2>/dev/null)" = done ]; then
      echo "✅ pane-close-move: $phase passed"
    else
      echo "❌ pane-close-move: $phase failed: $(cat "$data/pane-$phase.result" 2>/dev/null)"
      echo "trace: $(tr '\n' '|' <"$data/pane-trace.txt" 2>/dev/null | tail -c 3000)"
      rc=1
    fi
    if [ "$phase" != h4 ]; then
      tmux kill-server 2>/dev/null
    fi
    sleep 3
  done
  defaults delete "$domain" >/dev/null 2>&1
  rm -rf "$data" "$TMUX_TMPDIR"
  return $rc
}

# The Linux run's second half, inside its Xvfb (below), with a window
# manager to maximize under, there from the start as on a desktop.
if [ "$target" = window-phases ]; then
  openbox >/dev/null 2>&1 &
  wm=$!
  WP_WM_PID=$wm
  sleep 1
  rc=0
  window_phases linux || rc=1
  kill $wm 2>/dev/null || true
  exit $rc
fi

# Closing and moving panes (#385), a process each: a Local shell in tmux, real
# X input from xdotool under a window manager, and tmux asked what it holds.
# A phase writes "done" to a file of its own after its checks, which is read
# here rather than flutter test's exit code, since flutter_tools sometimes
# loses the result of a test that ran ("unhandled error during finalization").
if [ "$target" = pane-phases ]; then
  openbox >/dev/null 2>&1 &
  wm=$!
  sleep 1
  rc=0
  data=$(mktemp -d)
  set +e
  for phase in ${E2E_PANE_PHASES:-p1 p2 p3 p4 p5 p6 p7 c1}; do
    echo "experiment: pane phase: $phase"
    # No tmux server of a phase before, and a clean app: no tab restored; but
    # h5 is the app started again on h4's data and tmux server (#393).
    if [ "$phase" != h5 ]; then
      tmux kill-server 2>/dev/null
      home=$(mktemp -d)
    fi
    rm -f "$data/pane-$phase.result"
    JEANSH_E2E_PANE_DIR=$data XDG_DATA_HOME=$home timeout 300 flutter test \
      integration_test/pane_close_move_test.dart -d linux \
      --dart-define=JEANSH_E2E_PANE=$phase 2>&1 | tee "$data/$phase.log"
    if [ "$(cat "$data/pane-$phase.result" 2>/dev/null)" = done ]; then
      echo "✅ pane-close-move: $phase passed"
    else
      echo "❌ pane-close-move: $phase failed: $(cat "$data/pane-$phase.result" 2>/dev/null)"
      echo "trace: $(tr '\n' '|' <"$data/pane-trace.txt" 2>/dev/null | tail -c 3000)"
      rc=1
    fi
    if [ "$phase" != h4 ]; then
      rm -rf "$home"
      # Its tmux server gone before the next app starts one.
      tmux kill-server 2>/dev/null
    fi
    sleep 3
  done
  rm -rf "$data"
  kill $wm 2>/dev/null || true
  exit $rc
fi

# Reordering tabs and the Tab position setting (#392), a process a phase: real
# X input from xdotool under a window manager. r2 and s2 are the app started
# again on the data folder r1 and s1 left; every other phase has a clean one.
# A phase writes "done" to a file of its own after its checks, read here rather
# than flutter test's exit code.
if [ "$target" = strip-phases ]; then
  openbox >/dev/null 2>&1 &
  wm=$!
  sleep 1
  rc=0
  data=$(mktemp -d)
  home=
  set +e
  for phase in ${E2E_STRIP_PHASES:-r1 r2 s1 s2 s3 g1 g2 g3 g4 n1 n2}; do
    echo "experiment: strip phase: $phase"
    case "$phase" in r2 | s2 | g4) ;; *) rm -rf "$home"; home=$(mktemp -d) ;; esac
    rm -f "$data/strip-$phase.result"
    JEANSH_E2E_STRIP_DIR=$data XDG_DATA_HOME=$home timeout 300 flutter test \
      integration_test/tab_strip_test.dart -d linux \
      --dart-define=JEANSH_E2E_STRIP=$phase 2>&1 | tee "$data/$phase.log"
    if [ "$(cat "$data/strip-$phase.result" 2>/dev/null)" = done ]; then
      echo "✅ tab-strip: $phase passed"
    else
      echo "❌ tab-strip: $phase failed: $(cat "$data/strip-$phase.result" 2>/dev/null)"
      echo "trace: $(tr '\n' '|' <"$data/strip-trace.txt" 2>/dev/null | tail -c 3000)"
      rc=1
    fi
    sleep 2
  done
  rm -rf "$data" "$home"
  kill $wm 2>/dev/null || true
  exit $rc
fi

# The close chord and Ask before closing (#391), a process a phase: real X
# keys from xdotool under a window manager, a clean data folder each. A phase
# writes "done" to a file of its own after its checks, or "ready" when its last
# step is the app ending (the last window closing), read here rather than
# flutter test's exit code.
if [ "$target" = close-phases ]; then
  openbox >/dev/null 2>&1 &
  wm=$!
  sleep 1
  rc=0
  data=$(mktemp -d)
  home=
  set +e
  for phase in ${E2E_CLOSE_PHASES:-k1 k2 k3 k4}; do
    echo "experiment: close phase: $phase"
    rm -rf "$home"; home=$(mktemp -d)
    rm -f "$data/close-$phase.result"
    JEANSH_E2E_CLOSE_DIR=$data XDG_DATA_HOME=$home timeout 300 flutter test \
      integration_test/close_chain_test.dart -d linux \
      --dart-define=JEANSH_E2E_CLOSE=$phase 2>&1 | tee "$data/$phase.log"
    verdict=$(cat "$data/close-$phase.result" 2>/dev/null)
    if [ "$verdict" = done ] || [ "$verdict" = ready ]; then
      echo "✅ close-chain: $phase passed ($verdict)"
    else
      echo "❌ close-chain: $phase failed: $verdict"
      echo "trace: $(tr '\n' '|' <"$data/close-trace.txt" 2>/dev/null | tail -c 3000)"
      rc=1
    fi
    sleep 2
  done
  rm -rf "$data" "$home"
  kill $wm 2>/dev/null || true
  exit $rc
fi

case "$target" in
  linux)
    for tool in xvfb-run dbus-run-session gnome-keyring-daemon dunst; do
      command -v "$tool" >/dev/null || {
        echo "$tool is missing. On Debian/Ubuntu:" >&2
        echo "  sudo apt-get install -y xvfb dbus-x11 gnome-keyring dunst" >&2
        exit 2
      }
    done
    # Its own D-Bus, because the app asks for notifications and for
    # org.freedesktop.secrets, where saved passwords live. And on that bus
    # what every desktop session has: a Secret Service, unlocked with an empty
    # password, and a notification server, dunst. Without them libsecret times
    # out and a transfer's notification fails, and either reads as an app bug
    # rather than a runner missing half a desktop.
    #
    # All in a data folder of the run's own, gone after it: the keyring's
    # files, the app's own preferences and saved tabs, and the tmux server a
    # Local shell starts, killed as the run ends. A run starts from a clean
    # app, as on CI, and never opens this machine's keyring, leaves a restored
    # tab behind for a Jeansh someone uses here, or touches their tmux.
    #
    # And only the virtual display. xvfb-run sets DISPLAY but leaves
    # WAYLAND_DISPLAY, and GTK tries Wayland first: on a machine with a
    # Wayland session — WSLg has one — the app drew on the real desktop and
    # copied to the real clipboard, which WSLg shares with Windows, over
    # whatever the user had copied.
    #
    # JEANSH_E2E_NO_PORTAL=1 leaves every XDG portal off that bus, as on a
    # desktop that runs none: the bus offers the services the machine has,
    # less each *portal* one, so nothing can start one.
    bus=()
    if [ -n "${JEANSH_E2E_NO_PORTAL:-}" ]; then
      services=$(mktemp -d)
      for service in /usr/share/dbus-1/services/*.service; do
        case "$service" in *portal*) ;; *) ln -s "$service" "$services/" ;; esac
      done
      config=$(mktemp)
      sed "s#<standard_session_servicedirs */>#<servicedir>$services</servicedir>#" \
        /usr/share/dbus-1/session.conf > "$config"
      bus=(--config-file="$config")
    fi
    # Not exec when a no-portal bus was made, so its files go with the run.
    if [ -n "${JEANSH_E2E_NO_PORTAL:-}" ]; then
      trap 'rm -rf "$services" "$config"' EXIT
      run=
    else
      run=exec
    fi
    $run xvfb-run -a --server-args="-screen 0 1280x900x24" \
      dbus-run-session "${bus[@]}" -- sh -c '
        unset WAYLAND_DISPLAY && export GDK_BACKEND=x11
        XDG_DATA_HOME=$(mktemp -d) && export XDG_DATA_HOME
        TMUX_TMPDIR=$XDG_DATA_HOME && export TMUX_TMPDIR
        unset TMUX TMUX_PANE
        trap "kill \$notifier 2>/dev/null; tmux kill-server 2>/dev/null; rm -rf \"$XDG_DATA_HOME\"" EXIT
        # A throwaway password and a default keyring named login: with an
        # empty one the first secret written pops a prompt nobody sees, and
        # saving a host hangs for ever.
        mkdir -p "$XDG_DATA_HOME/keyrings" && printf login >"$XDG_DATA_HOME/keyrings/default"
        printf e2e | gnome-keyring-daemon --unlock --components=secrets >/dev/null
        dunst >/dev/null 2>&1 & notifier=$!
        tests=$1 && shift
        # E2E_MW_ONLY=1: the several-windows phases alone, no smoke run.
        [ -z "$E2E_MW_ONLY" ] || exec "$0" mw-phases
        # E2E_PANE_ONLY=1: the pane phases alone, no smoke run.
        [ -z "$E2E_PANE_ONLY" ] || exec "$0" pane-phases
        # E2E_STRIP_ONLY=1: the tab strip phases alone.
        [ -z "$E2E_STRIP_ONLY" ] || exec "$0" strip-phases
        # E2E_CLOSE_ONLY=1: the close chain phases alone.
        [ -z "$E2E_CLOSE_ONLY" ] || exec "$0" close-phases
        rc=0
        flutter test "$tests" -d linux "$@" || rc=1
        # Only after a whole run, as above.
        [ -z "$JEANSH_E2E_PHASES" ] || "$0" window-phases || rc=1
        # E2E_NO_MW: the several-windows phases are a job of their own.
        [ -z "$JEANSH_E2E_PHASES" ] || [ -n "${E2E_NO_MW:-}" ] || "$0" mw-phases || rc=1
        exit $rc' "$ROOT/tools/e2e_desktop.sh" "$tests" "$@"
    ;;
  windows | macos)
    # E2E_MW_ONLY=1: the several-windows phases alone, no smoke run.
    if [ -n "${E2E_WINDOW_ONLY:-}" ]; then
      # No window of a run before is saved in the profile to come back.
      [ "$target" != windows ] || rm -rf "$APPDATA/cloud.brata"
      window_phases "$target"
      exit $?
    fi
    if [ -n "${E2E_MW_ONLY:-}" ] && [ "$target" = windows ]; then
      mw_phases_windows
      exit $?
    fi
    if [ -n "${E2E_MW_ONLY:-}" ] && [ "$target" = macos ]; then
      mw_phases_macos
      exit $?
    fi
    if [ -n "${E2E_PANE_ONLY:-}" ] && [ "$target" = macos ]; then
      pane_phases_macos
      exit $?
    fi
    rc=0
    flutter test "$tests" -d "$target" "$@" || rc=1
    # Only after a whole run, as above.
    [ -z "$JEANSH_E2E_PHASES" ] || window_phases "$target" || rc=1
    [ -z "$JEANSH_E2E_PHASES" ] || [ "$target" != windows ] || mw_phases_windows || rc=1
    [ -z "$JEANSH_E2E_PHASES" ] || [ "$target" != macos ] || [ -n "${E2E_NO_MW:-}" ] || mw_phases_macos || rc=1
    exit $rc
    ;;
  *)
    echo "Unknown target '$target'; expected linux, windows or macos" >&2
    exit 2
    ;;
esac
