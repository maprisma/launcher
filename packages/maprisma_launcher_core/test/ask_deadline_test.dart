/// Ask AI's deadline covers the whole request: the helper, its children and
/// the draining of its output. A fake helper (no tokens) leaves children that
/// hold its stdout open; run() must still complete.
library;

import 'dart:async';
import 'dart:io';

import 'package:maprisma_launcher_core/maprisma_launcher_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

bool _alive(int pid) => File('/proc/$pid/stat').existsSync() &&
    !File('/proc/$pid/stat').readAsStringSync().contains(') Z ');

Future<int> _pidFrom(String path) async {
  for (var i = 0; i < 100 && !File(path).existsSync(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return int.parse(File(path).readAsStringSync().trim());
}

void main() {
  late Directory home;
  late Session session;
  final leftovers = <int>[];

  setUp(() {
    home = Directory.systemTemp.createTempSync('am-deadline-');
    Directory(p.join(home.path, 'bin')).createSync();
    session = Session(environment: {'HOME': home.path, 'PATH': '${home.path}/bin:/usr/bin:/bin'});
  });
  tearDown(() {
    for (final pid in leftovers) {
      Process.killPid(pid, ProcessSignal.sigkill);
    }
    leftovers.clear();
    home.deleteSync(recursive: true);
  });

  void fakeHermes(String body) {
    final fake = File(p.join(home.path, 'bin', 'hermes'))..writeAsStringSync('#!/bin/sh\ncat > /dev/null\n$body');
    Process.runSync('chmod', ['755', fake.path]);
  }

  test('a child holding stdout after the helper exits does not keep Ask waiting', () async {
    fakeHermes(r'''
sleep 60 &
echo $! > "$HOME/child"
printf '%s' '{"action":"list_hidden"}'
''');
    final answer = await AskRunner(session).run('hermes', 'q').timeout(const Duration(seconds: 15));
    expect(answer, '{"action":"list_hidden"}');
    final child = await _pidFrom(p.join(home.path, 'child'));
    leftovers.add(child);
    // Left in the helper's own process group: killed once the helper is done.
    for (var i = 0; i < 50 && _alive(child); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(_alive(child), isFalse);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('on the deadline the whole process group is killed and run() completes', () async {
    fakeHermes(r'''
sleep 60 &
echo $! > "$HOME/child"
wait
''');
    final clock = Stopwatch()..start();
    await expectLater(
      AskRunner(session, timeout: const Duration(seconds: 1)).run('hermes', 'q').timeout(const Duration(seconds: 15)),
      throwsA(isA<TimeoutException>().having((e) => e.message, 'message', 'The helper took too long.')),
    );
    expect(clock.elapsed, lessThan(const Duration(seconds: 10)));
    final child = await _pidFrom(p.join(home.path, 'child'));
    leftovers.add(child);
    for (var i = 0; i < 50 && _alive(child); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(_alive(child), isFalse);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a child that left the group and holds stdout still ends at the deadline', () async {
    fakeHermes(r'''
setsid sleep 60 &
echo $! > "$HOME/child"
sleep 0.3 # it has left the helper's group by now
printf '%s' '{"action":"list_hidden"}'
''');
    final clock = Stopwatch()..start();
    await expectLater(
      AskRunner(session, timeout: const Duration(seconds: 1)).run('hermes', 'q').timeout(const Duration(seconds: 15)),
      throwsA(isA<TimeoutException>()),
    );
    expect(clock.elapsed, lessThan(const Duration(seconds: 10)));
    leftovers.add(await _pidFrom(p.join(home.path, 'child')));
  }, timeout: const Timeout(Duration(seconds: 30)));
}
