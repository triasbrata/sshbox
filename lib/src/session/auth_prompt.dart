/// One round of a server's keyboard-interactive sign-in: a name, some
/// instructions and the questions it wants answered — a password, then a
/// one-time code, in separate rounds, as PAM and most 2FA setups ask.
class AuthPromptRequest {
  const AuthPromptRequest({
    required this.name,
    required this.instruction,
    required this.prompts,
  });

  final String name;
  final String instruction;
  final List<AuthPromptField> prompts;

  /// The wire form: plain values, so it crosses to the UI isolate.
  List<Object?> toWire() => [
    name,
    instruction,
    [for (final p in prompts) p.text],
    [for (final p in prompts) p.echo],
  ];

  factory AuthPromptRequest.fromWire(List<Object?> wire) {
    final texts = (wire[2]! as List).cast<String>();
    final echoes = (wire[3]! as List).cast<bool>();
    return AuthPromptRequest(
      name: wire[0]! as String,
      instruction: wire[1]! as String,
      prompts: [
        for (var i = 0; i < texts.length; i++)
          AuthPromptField(texts[i], echo: echoes[i]),
      ],
    );
  }
}

class AuthPromptField {
  const AuthPromptField(this.text, {required this.echo});

  final String text;

  /// Whether what is typed may be shown. A one-time code usually may, a
  /// password never.
  final bool echo;
}

/// Asks the user the questions of one round. The answers, one a question and
/// in order, or null when the user gave up — which ends the sign-in rather
/// than trying the next method.
typedef AuthPromptHandler = Future<List<String>?> Function(
  AuthPromptRequest request,
);

/// Whether [field] is asking for the account's own password, so the one saved
/// with the host can answer it. A code, a new password or a retyped one is
/// never answered from what is stored.
bool asksForPassword(AuthPromptField field) {
  if (field.echo) return false;
  final text = field.text.toLowerCase();
  if (!RegExp(r'\bpassword\b').hasMatch(text)) return false;
  return !RegExp(
    r'\b(new|old|retype|re-enter|again|code|otp|token|verification)\b',
  ).hasMatch(text);
}
