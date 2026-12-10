/// What Duplicate session needs to know about a tab, and how it is said to the
/// new tab's shell. Everything read here comes from the host's own process
/// list, so it is data: refused when it holds a control character, quoted when
/// typed, never run on this machine.
library;

/// One line of `LiveSession`'s foreground script, parsed: the shell's pid,
/// whether it holds the terminal, the foreground program and its working
/// directory, and, when the host gave one, the program's argv. [exact] is
/// false for a line the host could only print joined by spaces.
typedef ForegroundReading = ({
  int? pid,
  bool shellInForeground,
  String program,
  String cwd,
  List<String>? argv,
  bool exact,
});

/// The line starting `sshbox\t` among [lines], the login shell's own chatter
/// ignored; null when there is none or it is short.
ForegroundReading? parseForegroundScript(Iterable<String> lines) {
  final fields = lines
      .firstWhere((line) => line.startsWith('sshbox\t'), orElse: () => '')
      .split('\t');
  if (fields.length < 5) return null;
  List<String>? argv;
  var exact = false;
  if (fields.length >= 7 && fields[5].isNotEmpty) {
    exact = fields[6] == '1';
    argv = exact
        ? _splitNul(fields[5])
        : [fields[5].replaceAll(RegExp('[\u0002\u0003]'), ' ')];
    if (argv.isEmpty) argv = null;
  }
  return (
    pid: int.tryParse(fields[1]),
    shellInForeground: fields[2] == '1',
    program: fields[3],
    cwd: fields[4],
    argv: argv,
    exact: argv != null && exact,
  );
}

/// `/proc/<pid>/cmdline` ends every argument with a NUL, which the script
/// turned into byte 1.
List<String> _splitNul(String line) {
  final parts = line.split('\u0001');
  if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
  return parts;
}

/// Whether [text] holds a C0 control, DEL or a C1 control. Typed into a
/// shell, one is read by readline or zle even inside quotes, so nothing with
/// one is ever typed.
bool hasControl(String text) =>
    RegExp('[\u0000-\u001f\u007f-\u009f]').hasMatch(text);

/// [arg] as one word to a POSIX shell, bare where nothing in it is special.
String quoteArg(String arg) => RegExp(r'^[A-Za-z0-9._/:@%+=,-]+$').hasMatch(arg)
    ? arg
    : "'${arg.replaceAll("'", r"'\''")}'";

/// [argv] as one command line, every argument quoted.
String commandLine(List<String> argv) => argv.map(quoteArg).join(' ');

/// [argv] without the flags that would have the new copy use the source's
/// Claude Code session: one session cannot be in two tabs. `--resume <id>`,
/// `-r <id>`, `--resume=<id>`, `--continue` and `-c`; [dropped] says whether
/// any went. Only a program whose name is `claude` is touched.
({List<String> argv, bool dropped}) stripResume(List<String> argv) {
  if (argv.isEmpty || argv.first.split('/').last != 'claude') {
    return (argv: argv, dropped: false);
  }
  final out = <String>[argv.first];
  var dropped = false;
  for (var i = 1; i < argv.length; i++) {
    final a = argv[i];
    if (a == '--continue' || a == '-c') {
      dropped = true;
    } else if (a == '--resume' || a == '-r') {
      dropped = true;
      // Its value, unless the next word is another flag, or there is none.
      if (i + 1 < argv.length && !argv[i + 1].startsWith('-')) i++;
    } else if (a.startsWith('--resume=')) {
      dropped = true;
    } else {
      out.add(a);
    }
  }
  return (argv: out, dropped: dropped);
}

/// What typing into the new shell does: go to [cwd] and, when [command] is
/// given, run it there. `&&`, so a folder that is gone runs nothing. Null when
/// [cwd] or [command] holds a control character, which is never typed.
String? duplicateInput({required String cwd, String? command}) {
  if (hasControl(cwd) || (command != null && hasControl(command))) return null;
  final go = 'cd ${quoteArg(cwd)}';
  return command == null || command.trim().isEmpty
      ? '$go\n'
      : '$go && ${command.trim()}\n';
}

/// The name a trusted program is known by: argv[0] without its folder.
String programName(List<String> argv) =>
    argv.isEmpty ? '' : argv.first.split('/').last;
