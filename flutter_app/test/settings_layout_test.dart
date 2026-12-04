import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_launcher/settings_page.dart';

/// Settings: sections on the left, the chosen one's rows on the right, and
/// Find in Settings over all of them.
void main() {
  final calls = <Map<String, dynamic>>[];
  var choice = 'auto';
  Map<String, dynamic> helpers() {
    final list = [
      {'command': 'claude', 'name': 'Claude Code', 'installed': true, 'signed_in': true, 'verified': true},
      {'command': 'codex', 'name': 'Codex', 'installed': false, 'signed_in': false, 'verified': true},
      {'command': 'agy', 'name': 'Antigravity', 'installed': true, 'signed_in': true, 'verified': true},
      {'command': 'gemini', 'name': 'Gemini CLI', 'installed': true, 'signed_in': true, 'catalog': true, 'verified': false},
    ];
    final installed = [for (final h in list) if (h['installed'] == true) h['command']];
    final chosen = choice == 'auto' ? installed.firstOrNull : (installed.contains(choice) ? choice : null);
    final missing = choice != 'auto' && chosen == null
        ? (list.where((h) => h['command'] == choice).firstOrNull?['name'] ?? (choice == 'grok' ? 'Grok' : choice))
        : null;
    return {
      'helpers': list,
      'choice': choice,
      'chosen': chosen,
      'missing': ?missing,
    };
  }
  Future<Map<String, dynamic>> core(String method, [Map<String, dynamic> params = const {}]) async {
    calls.add({'method': method, ...params});
    if (method == 'ai.helper.set') choice = params['helper'] as String;
    return switch (method) {
      'packages.managers' => <String, dynamic>{'managers': []},
      'ask.helpers' || 'ai.helper.set' => helpers(),
      _ => <String, dynamic>{},
    };
  }

  Future<void> mount(WidgetTester tester, {bool popupPossible = true}) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsPage(
          core: core,
          settings: const {'language': 'auto'},
          onChanged: (_) {},
          popupPossible: popupPossible,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('settings-section-general')));
    await tester.pumpAndSettle();
  }

  testWidgets('a section shows only its own rows, with what they do', (tester) async {
    await mount(tester);
    for (final id in ['general', 'layout', 'sizes', 'apps', 'screenshots']) {
      expect(find.byKey(ValueKey('settings-section-$id')), findsOneWidget, reason: id);
    }
    expect(find.byKey(const ValueKey('settings-reset')), findsOneWidget);
    expect(find.text('Language'), findsOneWidget);
    expect(find.byKey(const ValueKey('view-buttons')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('settings-section-layout')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('view-buttons')), findsOneWidget);
    expect(find.text('Language'), findsNothing);
    // The explanation is under the name, not only in its tooltip.
    expect(find.textContaining('Corners of the window'), findsOneWidget);
    expect(tester.widget<ListTile>(find.byKey(const ValueKey('settings-section-layout'))).selected, isTrue);
  });

  testWidgets('Window: off Hyprland the row says popups fall back to a window', (tester) async {
    await mount(tester);
    expect(find.textContaining('Popups need Hyprland'), findsNothing);
    await mount(tester, popupPossible: false);
    expect(find.textContaining('Popups need Hyprland'), findsOneWidget);
  });

  testWidgets('Find in Settings shows the matching rows of every section', (tester) async {
    await mount(tester);
    await tester.enterText(find.byKey(const ValueKey('settings-find')), 'screenshot');
    await tester.pumpAndSettle();
    // From General: the rows of Screenshots, under its name.
    expect(find.byKey(const ValueKey('screenshot-key')), findsOneWidget);
    expect(find.text('Language'), findsNothing);
    expect(tester.widget<ListTile>(find.byKey(const ValueKey('settings-section-general'))).selected, isFalse);

    await tester.enterText(find.byKey(const ValueKey('settings-find')), 'zzz-nothing');
    await tester.pumpAndSettle();
    expect(find.text('No setting matches “zzz-nothing”'), findsOneWidget);

    await tester.tap(find.byTooltip('Clear'));
    await tester.pumpAndSettle();
    expect(find.text('Language'), findsOneWidget);
  });

  testWidgets('Apps & AI: the AI helper is the shared choice, Automatic first', (tester) async {
    calls.clear();
    choice = 'auto';
    await mount(tester);
    await tester.tap(find.byKey(const ValueKey('settings-section-apps')));
    await tester.pumpAndSettle();
    expect(find.text('AI helper'), findsOneWidget);
    expect(find.text('Applies to all Maprisma apps; also in Maprisma Settings › AI.'), findsOneWidget);
    expect(find.text('Automatic · Claude Code'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ai-helper')));
    await tester.pumpAndSettle();
    expect(find.text('Codex'), findsNothing, reason: 'not installed');
    expect(find.text('Gemini CLI (untested)'), findsOneWidget);
    await tester.tap(find.text('Antigravity').last);
    await tester.pumpAndSettle();
    expect(calls.where((c) => c['method'] == 'ai.helper.set').single['helper'], 'agy');
    expect(find.text('Antigravity'), findsOneWidget);
  });

  testWidgets('Apps & AI: an unavailable shared helper is shown as unavailable, never Automatic', (tester) async {
    calls.clear();
    choice = 'codex';
    addTearDown(() => choice = 'auto');
    await mount(tester);
    await tester.tap(find.byKey(const ValueKey('settings-section-apps')));
    await tester.pumpAndSettle();
    expect(find.text('Automatic · Claude Code'), findsNothing);
    expect(find.text('Codex (Not available)'), findsOneWidget);
    expect(find.byKey(const ValueKey('ai-helper-unavailable')), findsOneWidget);
    expect(
      find.text('Codex is not available. Start it or choose another helper in Maprisma Settings.'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('ai-helper')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Automatic').last);
    await tester.pumpAndSettle();
    expect(calls.where((c) => c['method'] == 'ai.helper.set').single['helper'], 'auto');
    expect(find.byKey(const ValueKey('ai-helper-unavailable')), findsNothing);
    expect(find.text('Automatic · Claude Code'), findsOneWidget);
  });
}
