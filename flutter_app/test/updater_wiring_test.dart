import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_core_kit/net.dart';
import 'package:maprisma_launcher/apps_page.dart';
import 'package:maprisma_ui/update.dart';

final class _FakeFetcher implements Fetcher {
  _FakeFetcher(this.replies);
  final Map<String, Reply> replies;

  @override
  Future<Reply> get(
    String url, {
    Map<String, String> headers = const {},
    int maxBytes = 8 << 20,
    String? etag,
  }) async => replies[url] ?? Reply(404, '');
}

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
      fetcher: _FakeFetcher({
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
      }),
      paths: UpdatePaths(configFile: '${tmp.path}/updates.json', cacheDir: '${tmp.path}/cache'),
      environment: const {'XDG_CURRENT_DESKTOP': 'COSMIC'},
      runCommand: (_, {timeout = const Duration(seconds: 2), maxBytes = 256 * 1024, okCodes = const {0}}) async => null,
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
}
