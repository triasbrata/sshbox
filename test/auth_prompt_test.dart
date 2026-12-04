import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/session/auth_prompt.dart';
import 'package:sshbox/src/session/dartssh2_transport.dart';
import 'package:sshbox/src/ui/connect_sheet.dart';
import 'package:sshbox/src/ui/termul/tui_button.dart';

SSHUserInfoRequest _round(
  List<(String, bool)> prompts, {
  String name = '',
  String instruction = '',
}) => SSHUserInfoRequest(name, instruction, [
  for (final (text, echo) in prompts) SSHUserInfoPrompt(text, echo),
]);

Finder _button(String label) =>
    find.byWidgetPredicate((w) => w is TuiButton && w.label == label);

void main() {
  group('KeyboardInteractiveAnswerer', () {
    test('a single prompt is asked, and the answer goes back', () async {
      final asked = <AuthPromptRequest>[];
      final answerer = KeyboardInteractiveAnswerer(
        savedPassword: null,
        ask: (request) async {
          asked.add(request);
          return ['123456'];
        },
      );
      final answers = await answerer.answer(
        _round([('Verification code: ', true)], name: 'MFA', instruction: 'x'),
      );
      expect(answers, ['123456']);
      expect(asked.single.name, 'MFA');
      expect(asked.single.instruction, 'x');
      expect(asked.single.prompts.single.text, 'Verification code: ');
      expect(asked.single.prompts.single.echo, isTrue);
    });

    test('two rounds are two questions: the password, then the code', () async {
      final asked = <List<String>>[];
      final answerer = KeyboardInteractiveAnswerer(
        savedPassword: null,
        ask: (request) async {
          asked.add([for (final p in request.prompts) p.text]);
          return [for (final p in request.prompts) p.echo ? 'code' : 'pw'];
        },
      );
      expect(await answerer.answer(_round([('Password: ', false)])), ['pw']);
      expect(await answerer.answer(_round([('Code: ', true)])), ['code']);
      expect(asked, [
        ['Password: '],
        ['Code: '],
      ]);
    });

    test('echo off is carried to the dialog as asked', () async {
      AuthPromptRequest? seen;
      final answerer = KeyboardInteractiveAnswerer(
        savedPassword: null,
        ask: (request) async {
          seen = request;
          return ['a', 'b'];
        },
      );
      await answerer.answer(_round([('Password: ', false), ('Code: ', true)]));
      expect([for (final p in seen!.prompts) p.echo], [false, true]);
    });

    test('cancel gives up: null, nothing tried after it', () async {
      final answerer = KeyboardInteractiveAnswerer(
        savedPassword: null,
        ask: (_) async => null,
      );
      expect(await answerer.answer(_round([('Code: ', true)])), isNull);
    });

    test('answerOrCancel throws on Cancel, so the connection closes at once '
        'instead of answering the server with nothing', () async {
      var asks = 0;
      final answerer = KeyboardInteractiveAnswerer(
        savedPassword: null,
        ask: (_) async {
          asks++;
          return null;
        },
      );
      await expectLater(
        answerer.answerOrCancel(_round([('Verification code: ', true)])),
        throwsA(isA<SignInCancelled>()),
      );
      expect(asks, 1);
      // A round that is answered still answers.
      final ok = KeyboardInteractiveAnswerer(
        savedPassword: null,
        ask: (_) async => ['1'],
      );
      expect(await ok.answerOrCancel(_round([('Code: ', true)])), ['1']);
    });

    test('a short answer list is a give-up, never a partial answer', () async {
      final answerer = KeyboardInteractiveAnswerer(
        savedPassword: null,
        ask: (_) async => ['only one'],
      );
      expect(
        await answerer.answer(_round([('a: ', true), ('b: ', true)])),
        isNull,
      );
    });

    test('the saved password answers the password question once, and the '
        'code is still asked', () async {
      final asked = <List<String>>[];
      final answerer = KeyboardInteractiveAnswerer(
        savedPassword: 'hunter2',
        ask: (request) async {
          asked.add([for (final p in request.prompts) p.text]);
          return ['654321'];
        },
      );
      // Password and code in one round: only the code is put to the user,
      // and the answers come back in the server's order.
      expect(
        await answerer.answer(
          _round([('Password: ', false), ('Verification code: ', true)]),
        ),
        ['hunter2', '654321'],
      );
      expect(asked, [
        ['Verification code: '],
      ]);
    });

    test('a wrong code is asked again; a password the server asks for a '
        'second time is no longer sent from storage', () async {
      var asks = 0;
      final answerer = KeyboardInteractiveAnswerer(
        savedPassword: 'hunter2',
        ask: (request) async {
          asks++;
          return ['typed'];
        },
      );
      expect(await answerer.answer(_round([('Password: ', false)])), [
        'hunter2',
      ]);
      expect(asks, 0);
      // The server said no and asked again.
      expect(await answerer.answer(_round([('Password: ', false)])), ['typed']);
      expect(asks, 1);
      // Wrong code, asked again each time it comes.
      expect(await answerer.answer(_round([('Code: ', true)])), ['typed']);
      expect(await answerer.answer(_round([('Code: ', true)])), ['typed']);
      expect(asks, 3);
    });

    test(
      'with nothing saved, even a password question is put to the user',
      () async {
        var asks = 0;
        final answerer = KeyboardInteractiveAnswerer(
          savedPassword: '',
          ask: (_) async {
            asks++;
            return ['typed'];
          },
        );
        expect(await answerer.answer(_round([('Password: ', false)])), [
          'typed',
        ]);
        expect(asks, 1);
      },
    );

    test(
      'a round with no questions is answered with nothing, unasked',
      () async {
        var asks = 0;
        final answerer = KeyboardInteractiveAnswerer(
          savedPassword: null,
          ask: (_) async {
            asks++;
            return const [];
          },
        );
        expect(
          await answerer.answer(_round(const [], name: 'notice')),
          isEmpty,
        );
        expect(asks, 0);
      },
    );
  });

  group('asksForPassword', () {
    bool asks(String text, {bool echo = false}) =>
        asksForPassword(AuthPromptField(text, echo: echo));

    test('the account password, only when it is hidden as typed', () {
      expect(asks('Password: '), isTrue);
      expect(asks('alice@host\'s password: '), isTrue);
      expect(asks('Password: ', echo: true), isFalse);
    });

    test('a code, a new password and a retyped one are never from storage', () {
      expect(asks('Verification code: '), isFalse);
      expect(asks('One-time password (OTP): '), isFalse);
      expect(asks('New password: '), isFalse);
      expect(asks('Retype new password: '), isFalse);
      expect(asks('Current password: ', echo: true), isFalse);
      expect(asks('Token: '), isFalse);
    });
  });

  test('a request survives the trip to the UI isolate', () {
    const request = AuthPromptRequest(
      name: 'n',
      instruction: 'i',
      prompts: [
        AuthPromptField('a: ', echo: true),
        AuthPromptField('b: ', echo: false),
      ],
    );
    final back = AuthPromptRequest.fromWire(request.toWire());
    expect(back.name, 'n');
    expect(back.instruction, 'i');
    expect(
      [for (final p in back.prompts) (p.text, p.echo)],
      [('a: ', true), ('b: ', false)],
    );
  });

  group('AuthPromptForm', () {
    Future<List<String>?> Function() mount(
      WidgetTester tester,
      AuthPromptRequest request,
      List<List<String>?> out,
    ) {
      return () async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: AuthPromptForm(request: request, onAnswer: out.add),
              ),
            ),
          ),
        );
        return null;
      };
    }

    const request = AuthPromptRequest(
      name: 'Two-factor',
      instruction: 'Enter both.',
      prompts: [
        AuthPromptField('Password: ', echo: false),
        AuthPromptField('Code: ', echo: true),
      ],
    );

    testWidgets('shows the server\'s words, hides what echo says to hide', (
      tester,
    ) async {
      final out = <List<String>?>[];
      await mount(tester, request, out)();
      expect(find.text('Two-factor'), findsOneWidget);
      expect(find.text('Enter both.'), findsOneWidget);
      final fields = tester
          .widgetList<TextField>(find.byType(TextField))
          .toList();
      expect(fields, hasLength(2));
      expect(fields[0].obscureText, isTrue);
      expect(fields[1].obscureText, isFalse);
      // A one-time code is not learnt by the keyboard.
      expect(fields[1].enableIMEPersonalizedLearning, isFalse);
      expect(out, isEmpty);
    });

    testWidgets('Continue sends every answer, in order', (tester) async {
      final out = <List<String>?>[];
      await mount(tester, request, out)();
      await tester.enterText(find.byType(TextField).at(0), 'pw');
      await tester.enterText(find.byType(TextField).at(1), '424242');
      await tester.tap(_button('Continue'));
      expect(out, [
        ['pw', '424242'],
      ]);
    });

    testWidgets('Enter in the last field sends; Cancel sends null', (
      tester,
    ) async {
      final out = <List<String>?>[];
      await mount(tester, request, out)();
      await tester.enterText(find.byType(TextField).at(1), '1');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      expect(out.single, ['', '1']);
      await tester.tap(_button('Cancel'));
      expect(out.last, isNull);
    });
  });
}
