import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/models/host_profile.dart';

void main() {
  const host = HostProfile(
    id: 'h',
    label: 'h',
    host: 'example.test',
    username: 'me',
  );

  test('a new host keeps no pane record', () {
    expect(host.recordPanes, isFalse);
  });

  test('a host saved with its record on, or off, keeps that', () {
    for (final on in [true, false]) {
      final back = HostProfile.fromJson(
        host.copyWith(recordPanes: on).toJson(),
      );
      expect(back.recordPanes, on);
    }
  });

  test('a host saved before the choice existed keeps recording, as it did', () {
    final json = host.toJson()..remove('recordPanes');
    expect(HostProfile.fromJson(json).recordPanes, isTrue);
  });

  test('Agent mode is off for a new host and survives a save', () {
    expect(host.agentMode, isFalse);
    final back = HostProfile.fromJson(host.copyWith(agentMode: true).toJson());
    expect(back.agentMode, isTrue);
    expect(back.copyWith(useTmux: true).agentMode, isTrue);
    final json = host.toJson()..remove('agentMode');
    expect(HostProfile.fromJson(json).agentMode, isFalse);
  });
}
