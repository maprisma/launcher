import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_launcher/i18n.dart';
import 'package:maprisma_launcher/settings_page.dart';
import 'package:maprisma_launcher/skin.dart';
import 'package:maprisma_launcher/theme.dart';
import 'package:maprisma_ui/window_style.dart';

/// ThemeData properties as text (`#hash` ids cut), for themes built twice:
/// appTheme's slider and switch themes hold fresh objects on every build.
Map<String, String> themeText(ThemeData t) => {
  for (final p in t.copyWith(extensions: const []).toDiagnosticsNode().getProperties())
    p.name!: '${p.value}'.replaceAll(RegExp(r'#[0-9a-f]{5}'), ''),
};

void main() {
  // Adapter tests: palette, ids and the compact recipe are the kit's
  // (maprisma_ui 0.7.0, tested there against this app's old skin.dart); here
  // only Launcher's own choices are pinned: its tweaks, its desktop colours,
  // labels via tr and its accent swatch.
  test('applySkinToTheme is the kit applySkin with compact recipe and filled inputs', () {
    final bases = {
      'light': appTheme(Brightness.light, const {'background': '#ffffff', 'foreground': '#111111'}, 10),
      'dark square': appTheme(Brightness.dark, const {}, 0),
      // No Corners: radius 12.
      'bare': ThemeData(useMaterial3: true),
    };
    for (final entry in bases.entries) {
      final base = entry.value;
      for (final radius in const <double?>[null, 6]) {
        for (final id in appSkins.skip(1)) {
          final kit = applySkin(
            base,
            id,
            radius: radius ?? base.extension<Corners>()?.radius ?? 12,
            tweaks: const SkinTweaks(recipe: SkinRecipe.compact, inputs: SkinInputs.fillAndFocus),
          );
          final app = applySkinToTheme(base, id, radius: radius);
          final reason = '${entry.key} $id r=$radius';
          expect(app.copyWith(extensions: const []) == kit.copyWith(extensions: const []), isTrue, reason: reason);
          expect(app.extension<AppSkin>(), kit.extension<AppSkin>(), reason: reason);
          expect(app.extensions.keys.toSet(), kit.extensions.keys.toSet(), reason: reason);
        }
      }
    }
  });

  test('appTheme replaces the desktop colours with the three skin colours', () {
    // red/green/orange/yellow are no skin colours: replaced, the desktop's are gone.
    const desktop = {
      'background': '#ffffff', 'foreground': '#111111', 'accent': '#3584e4', 'muted': '#777777', 'selection': '#ccddee',
      'red': '#c01c28', 'green': '#26a269', 'orange': '#e66100', 'yellow': '#f6d32d',
    };
    // Sanity: unskinned, this palette's own marks and red are used (else the test can't see a leak).
    final plain = appTheme(Brightness.light, desktop, 10).extension<MarkColors>()!;
    expect(plain.running, isNot(const Color(0xff3a944a)));
    Color? border(InputBorder? b) => (b as OutlineInputBorder?)?.borderSide.color;
    expect(border(appTheme(Brightness.light, desktop, 10).inputDecorationTheme.errorBorder), const Color(0xffc01c28));
    for (final id in appSkins.skip(1)) {
      final app = appTheme(Brightness.light, desktop, 10, skin: id);
      final expected = applySkinToTheme(appTheme(Brightness.light, skinStyle(id)!.desktopColors(extended: false), 10), id);
      expect(themeText(app), themeText(expected), reason: id);
      final ma = app.extension<MarkColors>()!, mb = expected.extension<MarkColors>()!;
      expect([ma.running, ma.update, ma.fresh], [mb.running, mb.update, mb.fresh], reason: id);
      expect([ma.running, ma.update, ma.fresh], const [Color(0xff3a944a), Color(0xffed5b00), Color(0xffc88800)], reason: id);
      expect(border(app.inputDecorationTheme.errorBorder), border(expected.inputDecorationTheme.errorBorder), reason: id);
      expect(border(app.inputDecorationTheme.focusedErrorBorder), border(expected.inputDecorationTheme.focusedErrorBorder), reason: id);
      expect(border(app.inputDecorationTheme.errorBorder), isNot(const Color(0xffc01c28)), reason: id);
    }
  });

  test('skin labels come from the app catalog', () {
    addTearDown(() => I18n.useTable('en', const {}));
    final de = jsonDecode(File('assets/translations/de.json').readAsStringSync()) as Map<String, Object?>;
    I18n.useTable('de', de);
    expect(skinLabel('cozy', tr), 'Gemütlich');
    expect(skinLabel('native', tr), 'Nativ');
    expect(skinLabel('zen', tr), 'Zen');
    expect(normalizeAppSkin(null), followSkin);
    expect(resolveAppSkin(null, globalSkin: 'cozy'), 'cozy');
    expect(resolveAppSkin('follow', globalSkin: 'synthwave'), 'synthwave');
    expect(resolveAppSkin('native', globalSkin: 'cozy'), 'native');
  });

  test('applySkinToTheme keeps native untouched and skins cards, surfaces, and borders', () {
    final lightBase = appTheme(Brightness.light, {'background': '#ffffff', 'foreground': '#111111'}, 10);
    expect(identical(applySkinToTheme(lightBase, 'native'), lightBase), isTrue);

    final skinned = appTheme(Brightness.light, {'background': '#ffffff', 'foreground': '#111111'}, 10, skin: 'synthwave');
    final st = skinStyle('synthwave')!;
    expect(skinned.brightness, Brightness.dark);
    expect(skinned.scaffoldBackgroundColor, st.windowBg);
    expect(skinned.colorScheme.primary, st.accent);
    expect(skinned.colorScheme.onSurface, st.foreground);
    expect(skinned.colorScheme.outlineVariant, st.borderTint.withValues(alpha: 0.42));
    expect(skinned.cardTheme.color, Color.alphaBlend(st.bgTint.withValues(alpha: 0.28), st.windowBg));
    final shape = skinned.cardTheme.shape! as RoundedRectangleBorder;
    expect(shape.side.color, st.borderTint.withValues(alpha: 0.48));
    expect(shape.side.width, st.borderWidth);
    expect(skinned.extension<AppSkin>()?.skin, 'synthwave');
  });

  test('skinned theme composes cleanly with withWindowAlpha', () {
    final base = appTheme(Brightness.dark, const {}, 12, skin: 'disco');
    final glassy = withWindowAlpha(base, glassyAlpha);
    expect(glassy.scaffoldBackgroundColor.a, closeTo(glassyAlpha, 1e-6));
    expect(glassy.cardTheme.color!.a, closeTo((1 + glassyAlpha) / 2, 1e-6));
    expect(glassy.colorScheme.surfaceContainerLow.a, closeTo((1 + glassyAlpha) / 2, 1e-6));
    expect(glassy.popupMenuTheme.color!.a, closeTo(1.0, 1e-6));
    expect(glassy.dialogTheme.backgroundColor!.a, closeTo(1.0, 1e-6));
  });

  testWidgets('SettingsPage offers App skin next to Corners and saves chosen skin', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    I18n.useTable('en', const {'Cozy': 'Cozy (tr)'});
    addTearDown(() => I18n.useTable('en', const {}));
    final saved = <(String, Object?)>[];
    var current = <String, dynamic>{'corners': 'windows', 'skin': 'follow'};

    Future<Map<String, dynamic>> fakeCore(String method, [Map<String, dynamic>? params]) async {
      if (method == 'settings.set') {
        final key = params!['key'] as String;
        final value = params['value'];
        saved.add((key, value));
        current = {...current, key: value};
        return current;
      }
      if (method == 'packages.managers') return {'managers': []};
      if (method == 'admin.state') return {'available': false};
      if (method == 'dock.state') return {'available': false};
      if (method == 'ask.helpers') return {'helpers': []};
      return {};
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(Brightness.dark, const {}, 12),
        home: SettingsPage(
          core: fakeCore,
          settings: current,
          onChanged: (next) => current = next,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('settings-section-layout')));
    await tester.pumpAndSettle();

    expect(find.text('App skin'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('app-skin')));
    await tester.pumpAndSettle();

    expect(find.text('Follow Maprisma'), findsWidgets);
    expect(find.text('Synthwave'), findsOneWidget);
    expect(find.text('Cozy (tr)'), findsOneWidget); // the label goes through tr
    expect(find.text('Terminal'), findsOneWidget);
    expect(find.text('Disco'), findsOneWidget);
    expect(find.text('Zen'), findsOneWidget);
    // Each non-native skin has its accent as the swatch dot.
    for (final id in appSkins.skip(1)) {
      expect(
        find.byWidgetPredicate((w) => w is Container && w.decoration == BoxDecoration(color: skinStyle(id)!.accent, shape: BoxShape.circle)),
        findsWidgets,
        reason: id,
      );
    }

    await tester.tap(find.text('Synthwave').last);
    await tester.pumpAndSettle();

    expect(saved, [('skin', 'synthwave')]);
    expect(current['skin'], 'synthwave');
  });
}
