import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_core_kit/net.dart';
import 'package:maprisma_core_kit/testing.dart';
import 'package:maprisma_launcher/apps_page.dart';
import 'package:maprisma_launcher/main.dart' show readInstalledAppVersion;
import 'package:maprisma_ui/update.dart';

void main() {
  testWidgets('UpdateHeaderButton opens Settings on Updates section with UpdateSettingsSection', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final tmp = Directory.systemTemp.createTempSync('launcher-updater-test-');
    addTearDown(() => tmp.deleteSync(recursive: true));

    final updater = Updater(
      UpdateApp(
        id: 'launcher',
        repo: 'maprisma/launcher',
        assetPrefix: 'Maprisma-Launcher',
        version: '0.5.9',
      ),
      fetcher: FakeFetcher({
        defaultReleasesUrl: Reply(
          200,
          jsonEncode({
            'ok': true,
            'repos': {
              'maprisma/launcher': {
                'version': 'v0.6.0',
                'releaseUrl': 'https://github.com/maprisma/launcher/releases/tag/v0.6.0',
              },
            },
          }),
        ),
        defaultCompatFeedUrl: Reply(200, jsonEncode({'schema': 1, 'advisories': []})),
      }, Reply(404, '')),
      paths: UpdatePaths(configFile: '${tmp.path}/updates.json', cacheDir: '${tmp.path}/cache'),
      environment: const {'XDG_CURRENT_DESKTOP': 'COSMIC'},
      processRunner: FakeProcessRunner(),
    );
    addTearDown(updater.dispose);

    Future<Map<String, dynamic>> core(String method, [Map<String, dynamic> params = const {}]) async => switch (method) {
      'apps.list' => {'apps': [], 'groups': [], 'collapsed': [], 'settings': {}, 'running': [], 'updates': {}},
      'apps.sections' => {'sections': [], 'groups': [], 'collapsed': []},
      'apps.running' => {'running': []},
      'apps.facts' => {'facts': {}},
      'apps.updates' => {'apps': {}, 'flatpaks': {}},
      'packages.managers' => {'managers': []},
      'ask.helpers' => {'helpers': []},
      _ => {},
    };

    await tester.pumpWidget(
      MaterialApp(
        home: AppsPage(core: core, desktop: 'cosmic', updater: updater),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('maprisma-update-header-button')), findsNothing);

    await tester.runAsync(() => updater.checkNow(force: true));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('maprisma-update-header-button')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('maprisma-update-header-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('maprisma-update-menu-settings')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('maprisma-update-settings-section')), findsOneWidget);
    expect(find.textContaining('0.5.9'), findsOneWidget);
  });

  group('readInstalledAppVersion', () {
    test('reads version.json next to executable and strips +build suffix', () {
      final tmp = Directory.systemTemp.createTempSync('launcher-ver-test-');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final versionFile = File('${tmp.path}/data/flutter_assets/version.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(jsonEncode({'version': '0.5.15+25'}));
      expect(versionFile.existsSync(), isTrue);

      final version = readInstalledAppVersion(
        executablePath: '${tmp.path}/maprisma-launcher',
        fallback: '0.0.0',
      );
      expect(version, '0.5.15');
    });

    test('falls back when version.json is missing or invalid', () {
      final tmp = Directory.systemTemp.createTempSync('launcher-ver-missing-');
      addTearDown(() => tmp.deleteSync(recursive: true));

      expect(
        readInstalledAppVersion(
          executablePath: '${tmp.path}/maprisma-launcher',
          fallback: '0.5.15',
        ),
        '0.5.15',
      );

      File('${tmp.path}/data/flutter_assets/version.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('not json');

      expect(
        readInstalledAppVersion(
          executablePath: '${tmp.path}/maprisma-launcher',
          fallback: '0.5.15',
        ),
        '0.5.15',
      );

      File('${tmp.path}/data/flutter_assets/version.json')
          .writeAsStringSync(jsonEncode({'version': 'unknown'}));
      expect(
        readInstalledAppVersion(
          executablePath: '${tmp.path}/maprisma-launcher',
          fallback: '0.5.15',
        ),
        '0.5.15',
      );

      File('${tmp.path}/data/flutter_assets/version.json')
          .writeAsStringSync(jsonEncode({'version': '+25'}));
      expect(
        readInstalledAppVersion(
          executablePath: '${tmp.path}/maprisma-launcher',
          fallback: '0.5.15',
        ),
        '0.5.15',
      );
    });
  });
}
