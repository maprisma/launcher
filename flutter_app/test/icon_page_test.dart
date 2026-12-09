import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_launcher/backend.dart';
import 'package:maprisma_launcher/icon_page.dart';

void main() {
  final resets = <Object?>[];
  late Completer<void> gate;
  Object? failWith;

  Future<Map<String, dynamic>> core(String method, [Map<String, dynamic> params = const {}]) async {
    switch (method) {
      case 'icons.search':
        return {'theme': [], 'online': []};
      case 'icons.reset':
        resets.add(params['key']);
        await gate.future;
        if (failWith case final error?) throw error;
        return {};
    }
    return {};
  }

  /// The app list with "Change icon" open on top; [results] gets what the page popped with.
  Future<void> openIconPage(WidgetTester tester, List<Object?> results) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async => results.add(
                await Navigator.push<bool>(
                  context,
                  MaterialPageRoute(
                    builder: (_) => IconPage(core: core, app: const {'key': 'k1', 'name': 'Pinta', 'icon_chosen': true}),
                  ),
                ),
              ),
              child: const Text('the list'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('the list'));
    await tester.pumpAndSettle();
  }

  // The gate is made inside each test: a Completer made in setUp lives outside the test's fake
  // time, and what waits on it would never go on.
  setUp(() {
    resets.clear();
    failWith = null;
  });

  testWidgets('"Use its own icon" clicked twice resets once and goes back once', (tester) async {
    final results = <Object?>[];
    gate = Completer<void>();
    await openIconPage(tester, results);
    await tester.tap(find.text('Use its own icon'));
    await tester.pump();
    await tester.tap(find.text('Use its own icon'));
    await tester.pump();
    expect(resets, ['k1']);
    gate.complete();
    await tester.pumpAndSettle();
    expect(resets, ['k1']);
    expect(results, [true]);
    expect(find.byType(IconPage), findsNothing);
    expect(find.text('the list'), findsOneWidget); // not popped past the page
  });

  testWidgets('a reset the core refuses is said on the page, which stays usable', (tester) async {
    final results = <Object?>[];
    gate = Completer<void>();
    failWith = ServiceError('not_found');
    await openIconPage(tester, results);
    await tester.tap(find.text('Use its own icon'));
    gate.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('That did not work (not_found).'), findsOneWidget);
    expect(find.byType(IconPage), findsOneWidget);
    expect(results, isEmpty);
    failWith = null;
    await tester.tap(find.text('Use its own icon'));
    await tester.pumpAndSettle();
    expect(resets, ['k1', 'k1']);
    expect(results, [true]);
  });
}
