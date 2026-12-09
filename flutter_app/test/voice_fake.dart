// The fake `maprisma-voice` (FakeVoice) now comes from the kit's test library
// (package:maprisma_core_kit/testing.dart); only the widget-test pump helper stays here.

import 'package:flutter_test/flutter_test.dart';

export 'package:maprisma_core_kit/testing.dart' show FakeVoice;

/// Lets the fake program run: real time (its I/O) and frames (the widget's microtasks) in turn.
Future<void> settle(WidgetTester tester, [int ms = 600]) async {
  for (var i = 0; i < ms ~/ 20; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}
