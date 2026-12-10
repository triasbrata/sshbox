/// What a shell on this machine is running, read natively and exactly, for
/// Duplicate session: the app runs on the same machine, so the foreground job
/// of the shell's terminal, its working directory and its argv come from the
/// kernel rather than from a `ps` that joins the arguments with spaces.
///
/// Linux reads `/proc`; macOS asks `sysctl(KERN_PROCARGS2)` and
/// `proc_pidinfo`, through `dart:ffi`. Nothing else is run.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'duplicate_command.dart';

/// Whether this build can read a local shell's foreground job at all.
bool localForegroundAvailable = Platform.isMacOS || Platform.isLinux;

/// What the shell whose pid is [shellPid] is running, or null when the kernel
/// would not say. Replaced by tests.
ForegroundReading? Function(int shellPid) readLocalForeground = _readNative;

ForegroundReading? _readNative(int shellPid) {
  try {
    if (Platform.isLinux) return _readLinux(shellPid);
    if (Platform.isMacOS) return _readMac(shellPid);
  } catch (_) {
    // A process gone between asking and reading: the host cannot say.
  }
  return null;
}

// ---------------------------------------------------------------- Linux

/// The fields of `/proc/<pid>/stat` after the command name, which may hold
/// spaces and parentheses: state, ppid, pgrp, session, tty_nr, tpgid.
({int pgrp, int tpgid})? parseProcStat(String stat) {
  final end = stat.lastIndexOf(')');
  if (end < 0) return null;
  final rest = stat.substring(end + 1).trim().split(' ');
  if (rest.length < 6) return null;
  final pgrp = int.tryParse(rest[2]);
  final tpgid = int.tryParse(rest[5]);
  return pgrp == null || tpgid == null ? null : (pgrp: pgrp, tpgid: tpgid);
}

/// `/proc/<pid>/cmdline`: each argument ends in a NUL.
List<String> parseCmdline(List<int> bytes) {
  if (bytes.isEmpty) return const [];
  final parts = utf8.decode(bytes, allowMalformed: true).split('\u0000');
  if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
  return parts;
}

ForegroundReading? _readLinux(int shell) {
  final stat = parseProcStat(File('/proc/$shell/stat').readAsStringSync());
  if (stat == null || stat.tpgid <= 0) return null;
  final fg = stat.tpgid;
  final inShell = stat.tpgid == stat.pgrp;
  String cwd;
  try {
    cwd = Link('/proc/$fg/cwd').targetSync();
  } on FileSystemException {
    cwd = Link('/proc/$shell/cwd').targetSync();
  }
  List<String>? argv;
  try {
    argv = parseCmdline(File('/proc/$fg/cmdline').readAsBytesSync());
  } on FileSystemException {
    argv = null;
  }
  var program = '';
  try {
    program = File('/proc/$fg/comm').readAsStringSync().trim();
  } on FileSystemException {
    // No name; argv has one.
  }
  if (argv != null && argv.isEmpty) argv = null;
  return (
    pid: shell,
    shellInForeground: inShell,
    program: program.isNotEmpty ? program : (argv?.first.split('/').last ?? ''),
    cwd: cwd,
    argv: inShell ? null : argv,
    exact: argv != null,
  );
}

// ---------------------------------------------------------------- macOS

/// What `sysctl(CTL_KERN, KERN_PROCARGS2, pid)` returns: an int32 `argc`, the
/// executable's path, NUL padding, then `argc` NUL-terminated arguments as
/// they were passed (the environment follows, and is left unread).
({String exec, List<String> argv})? parseProcArgs2(Uint8List data) {
  if (data.length < 5) return null;
  final argc = ByteData.sublistView(data).getInt32(0, Endian.host);
  if (argc < 0 || argc > 100000) return null;
  var i = 4;
  int end(int from) {
    var j = from;
    while (j < data.length && data[j] != 0) {
      j++;
    }
    return j;
  }

  var j = end(i);
  final exec = utf8.decode(data.sublist(i, j), allowMalformed: true);
  i = j;
  while (i < data.length && data[i] == 0) {
    i++;
  }
  final argv = <String>[];
  for (var n = 0; n < argc; n++) {
    if (i >= data.length) return null;
    j = end(i);
    argv.add(utf8.decode(data.sublist(i, j), allowMalformed: true));
    i = j + 1;
  }
  return (exec: exec, argv: argv);
}

/// `struct proc_bsdinfo` (PROC_PIDTBSDINFO): `pbi_pgid` at 100 and `e_tpgid`,
/// the pgid holding the controlling terminal, at 112.
const bsdInfoSize = 136;

({int pgid, int tpgid})? parseBsdInfo(Uint8List data) {
  if (data.length < bsdInfoSize) return null;
  final view = ByteData.sublistView(data);
  return (
    pgid: view.getUint32(100, Endian.host),
    tpgid: view.getUint32(112, Endian.host),
  );
}

/// `struct proc_vnodepathinfo` (PROC_PIDVNODEPATHINFO): the current
/// directory's `vnode_info` (152 bytes) and then its path, 1024 bytes.
const vnodePathInfoSize = 2352;

String? parseVnodePath(Uint8List data) {
  if (data.length < 152 + 1024) return null;
  final path = data.sublist(152, 152 + 1024);
  var n = 0;
  while (n < path.length && path[n] != 0) {
    n++;
  }
  return n == 0 ? null : utf8.decode(path.sublist(0, n), allowMalformed: true);
}

typedef _SysctlC = Int Function(
  Pointer<Int>,
  UnsignedInt,
  Pointer<Void>,
  Pointer<Size>,
  Pointer<Void>,
  Size,
);
typedef _SysctlDart = int Function(
  Pointer<Int>,
  int,
  Pointer<Void>,
  Pointer<Size>,
  Pointer<Void>,
  int,
);
typedef _PidInfoC = Int Function(Int, Int, Uint64, Pointer<Void>, Int);
typedef _PidInfoDart = int Function(int, int, int, Pointer<Void>, int);

Uint8List? _pidInfo(_PidInfoDart pidinfo, int pid, int flavor, int size) {
  final buf = calloc<Uint8>(size);
  try {
    final n = pidinfo(pid, flavor, 0, buf.cast(), size);
    return n <= 0 ? null : Uint8List.fromList(buf.asTypedList(size));
  } finally {
    calloc.free(buf);
  }
}

Uint8List? _procArgs(_SysctlDart sysctl, int pid) {
  // KERN_ARGMAX is the most it can hold; ask for that.
  var size = 1 << 20;
  final name = calloc<Int>(3);
  final len = calloc<Size>(1);
  Pointer<Uint8>? buf;
  try {
    name[0] = 1; // CTL_KERN
    name[1] = 49; // KERN_PROCARGS2
    name[2] = pid;
    buf = calloc<Uint8>(size);
    len.value = size;
    if (sysctl(name, 3, buf.cast(), len, nullptr, 0) != 0) return null;
    size = len.value;
    return Uint8List.fromList(buf.asTypedList(size));
  } finally {
    if (buf != null) calloc.free(buf);
    calloc.free(name);
    calloc.free(len);
  }
}

ForegroundReading? _readMac(int shell) {
  final lib = DynamicLibrary.process();
  final sysctl = lib.lookupFunction<_SysctlC, _SysctlDart>('sysctl');
  final pidinfo = lib.lookupFunction<_PidInfoC, _PidInfoDart>('proc_pidinfo');
  final bsd = parseBsdInfo(
    _pidInfo(pidinfo, shell, 3, bsdInfoSize) ?? Uint8List(0),
  );
  if (bsd == null || bsd.tpgid == 0) return null;
  final fg = bsd.tpgid;
  final inShell = fg == bsd.pgid;
  final args = parseProcArgs2(_procArgs(sysctl, fg) ?? Uint8List(0));
  final cwd =
      parseVnodePath(
        _pidInfo(pidinfo, fg, 9, vnodePathInfoSize) ?? Uint8List(0),
      ) ??
      parseVnodePath(
        _pidInfo(pidinfo, shell, 9, vnodePathInfoSize) ?? Uint8List(0),
      );
  if (cwd == null) return null;
  final argv = args == null || args.argv.isEmpty ? null : args.argv;
  return (
    pid: shell,
    shellInForeground: inShell,
    program: (args?.exec ?? '').split('/').last,
    cwd: cwd,
    argv: inShell ? null : argv,
    exact: argv != null,
  );
}
