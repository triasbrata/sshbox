import 'package:flutter_test/flutter_test.dart';
import 'package:xterm2/xterm.dart';

void main() {
  late Terminal terminal;
  late List<String> output;

  setUp(() {
    output = [];
    terminal = Terminal(onOutput: output.add);
  });

  test('CSI 21 t, report the window title, is not answered: the title is '
      'what a program wrote, and the answer would be typed as input', () {
    terminal.write('\x1b]0;echo pwned; rm -rf x\x07');
    terminal.write('\x1b[21t');
    expect(output, isEmpty);
  });

  test('neither is 20 t, and a title is still set and kept', () {
    String? title;
    terminal.onTitleChange = (t) => title = t;
    terminal.write('\x1b]2;build\x07\x1b[20t\x1b[21t');
    expect(title, 'build');
    expect(output, isEmpty);
  });

  test('what Jeansh does answer still is: the cursor position', () {
    terminal.write('\x1b[6n');
    expect(output, ['\x1b[1;1R']);
  });
}
