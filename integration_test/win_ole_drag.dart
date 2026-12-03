// A Windows file manager's drag, for the smoke test: a small WinForms window
// offers a file with DoDragDrop (an OLE drag, as Explorer's), and the pointer,
// moved with real mouse events, takes it to a point on the screen and lets go.

import 'dart:io';

import 'win_desk.dart';

const winDragSourceScript = r"""
param([string]$path)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$f = New-Object System.Windows.Forms.Form
$f.Text = 'e2e drag source'
$f.StartPosition = 'Manual'
$f.Location = New-Object System.Drawing.Point(10, 560)
$f.Size = New-Object System.Drawing.Size(300, 120)
$f.TopMost = $true
$l = New-Object System.Windows.Forms.Label
$l.Text = 'drag'
$l.Dock = 'Fill'
$l.Add_MouseDown({
  $d = New-Object System.Windows.Forms.DataObject
  $c = New-Object System.Collections.Specialized.StringCollection
  [void]$c.Add($path)
  $d.SetFileDropList($c)
  [void]$l.DoDragDrop($d, [System.Windows.Forms.DragDropEffects]::Copy)
})
$f.Controls.Add($l)
[System.Windows.Forms.Application]::Run($f)
""";

/// [path] dragged from the source window to the screen point ([x], [y]).
Future<void> winOleDrag(Directory dir, String path, int x, int y) async {
  final script = File('${dir.path}/drag_source.ps1')
    ..writeAsStringSync(winDragSourceScript);
  final source = await Process.start('powershell', [
    '-STA',
    '-NoProfile',
    '-ExecutionPolicy',
    'Bypass',
    '-File',
    script.path,
    path,
  ]);
  try {
    // A form takes a moment to show.
    await Future<void>.delayed(const Duration(seconds: 6));
    await winDrag(160, 620, x, y);
    await Future<void>.delayed(const Duration(seconds: 2));
  } finally {
    source.kill();
  }
}
