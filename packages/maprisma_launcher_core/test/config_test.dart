import 'dart:convert';
import 'dart:io';

import 'package:maprisma_launcher_core/maprisma_launcher_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory home;
  late ConfigStore store;
  setUp(() {
    home = Directory.systemTemp.createTempSync('am-config-');
    store = ConfigStore(Session(environment: {'HOME': home.path}));
  });
  tearDown(() => home.deleteSync(recursive: true));

  void old(String app, String name, Object data) =>
      File(p.join(home.path, '.config', app, name))
        ..createSync(recursive: true)
        ..writeAsStringSync(jsonEncode(data));

  test('first start copies the newer old app, apps page only, originals stay', () {
    old('gnome-launcher', 'groups.json', {'apps': {'groups': []}});
    sleep(const Duration(milliseconds: 20));
    old('applauncher', 'groups.json', {
      'apps': {'groups': [{'id': 'g1', 'name': 'AI'}]},
      'plugins': {'groups': []},
    });
    old('applauncher', 'hidden.json', ['x']);
    final result = store.importOldConfig();
    expect(result['from'], p.join(home.path, '.config/applauncher'));
    expect(result['copied'], ['groups.json', 'hidden.json']);
    expect(store.readJson('groups.json'), {
      'apps': {'groups': [{'id': 'g1', 'name': 'AI'}]},
    });
    expect(loadHidden(store), {'x'});
    expect(File(p.join(home.path, '.config/applauncher/groups.json')).existsSync(), isTrue);
    // Once there are own files, nothing is copied again.
    expect(store.importOldConfig(), isEmpty);
  });

  test('files are private and written through no symlink', () {
    final target = File(p.join(home.path, 'elsewhere.json'))..writeAsStringSync('{}');
    Directory(store.dir).createSync(recursive: true);
    Link(store.path('settings.json')).createSync(target.path);
    Link(store.path('.hidden.json.$pid.tmp')).createSync(target.path);
    store.writeJson('settings.json', {'a': 1});
    saveHidden(store, {'b'});
    expect(target.readAsStringSync(), '{}');
    expect(FileSystemEntity.isLinkSync(store.path('settings.json')), isFalse);
    expect(File(store.path('settings.json')).statSync().modeString(), 'rw-------');
    expect(File(store.path('hidden.json')).statSync().modeString(), 'rw-------');
  });

  test('settings: defaults, checked values, old icon size', () {
    final settings = Settings(store);
    expect(settings.read()['view'], 'list');
    expect(settings.read()['icon_sizes'], defaultIconSizes);
    store.writeJson('settings.json', {'app_icon_size': 56, 'view': 'bogus', 'shown_layouts': []});
    expect(settings.read()['icon_sizes'], {...defaultIconSizes, 'cards': 56, 'list': 44});
    expect(settings.read()['view'], 'list');
    expect(settings.read()['shown_layouts'], wideLayouts);
    settings.set('view', 'groups');
    settings.set('icon_size', {'view': 'icons', 'size': 96});
    expect(settings.read()['view'], 'groups');
    expect((settings.read()['icon_sizes'] as Map)['icons'], 96);
    expect(() => settings.set('view', 'x'), throwsArgumentError);
    expect(() => settings.set('icon_size', {'view': 'icons', 'size': 97}), throwsArgumentError);
    expect(() => settings.set('nope', 1), throwsArgumentError);
    // Unknown keys of the old app stay in the file.
    expect(settings.raw()['app_icon_size'], 56);
    expect(settings.read()['language'], 'auto');
    settings.set('language', 'de');
    expect(settings.read()['language'], 'de');
    settings.set('language', 'auto');
    expect(settings.raw().containsKey('language'), isFalse);
    expect(() => settings.set('language', 'xx'), throwsArgumentError);
    store.writeJson('settings.json', {...settings.raw(), 'dock_pinned': ['x'], 'size': [900, 700]});
    settings.reset();
    expect(settings.read()['view'], 'list');
    expect(settings.read()['icon_sizes'], defaultIconSizes);
    expect(settings.raw()['dock_pinned'], ['x']);
    expect(settings.read()['size'], [900, 700]);
    // The window's own size (rule 5a) is kept apart from the popup's; a broken one is no size.
    expect(settings.read()['window_size'], isNull);
    settings.set('window_size', [1000, 720]);
    expect(settings.read()['window_size'], [1000, 720]);
    expect(() => settings.set('window_size', [1000]), throwsArgumentError);
    store.writeJson('settings.json', {...settings.raw(), 'window_size': ['x', 3]});
    expect(settings.read()['window_size'], isNull);
    // Hyprland: the window's place, [x, y] whole numbers (may be negative).
    expect(settings.read()['window_position'], isNull);
    settings.set('window_position', [-20, 42]);
    expect(settings.read()['window_position'], [-20, 42]);
    expect(() => settings.set('window_position', [1.5, 2]), throwsArgumentError);
    expect(() => settings.set('window_position', [200000, 2]), throwsArgumentError);
    expect(settings.read()['screenshot_key'], isTrue);
    expect(settings.read()['close_outside'], isTrue);
    expect(settings.read()['close_after_launch'], isTrue);
    expect(settings.read()['screenshot_folder'], isNull);
    settings.set('screenshot_key', false);
    settings.set('close_outside', false);
    settings.set('close_after_launch', false);
    expect(settings.read()['close_after_launch'], isFalse);
    expect(() => settings.set('close_after_launch', 'yes'), throwsArgumentError);
    expect(settings.read()['github_source'], isTrue);
    settings.set('github_source', false);
    expect(settings.read()['github_source'], isFalse);
    settings.set('screenshot_folder', '/tmp/shots');
    expect(settings.read()['screenshot_key'], isFalse);
    expect(settings.read()['close_outside'], isFalse);
    expect(settings.read()['screenshot_folder'], '/tmp/shots');
    expect(() => settings.set('screenshot_folder', 'relative'), throwsArgumentError);
    settings.set('screenshot_folder', null);
    expect(settings.raw().containsKey('screenshot_folder'), isFalse);
  });

  test('corners: slightly rounded is new, the old values stay, unknown ones are windows', () {
    final settings = Settings(store);
    expect(settings.read()['corners'], 'windows');
    for (final value in ['slight', 'windows', 'rounded', 'square']) {
      settings.set('corners', value);
      expect(settings.read()['corners'], value);
    }
    expect(() => settings.set('corners', 'pill'), throwsArgumentError);
    store.writeJson('settings.json', {...settings.raw(), 'corners': 'pill'});
    expect(settings.read()['corners'], 'windows');
  });

  test('skin: defaults to follow, omits follow on save, normalizes unknown values, resets cleanly', () {
    final settings = Settings(store);
    expect(settings.read()['skin'], 'follow');
    for (final value in ['native', 'synthwave', 'cozy', 'terminal', 'disco', 'zen']) {
      settings.set('skin', value);
      expect(settings.read()['skin'], value);
      expect(settings.raw()['skin'], value);
    }
    settings.set('skin', 'follow');
    expect(settings.read()['skin'], 'follow');
    expect(settings.raw().containsKey('skin'), isFalse);
    expect(() => settings.set('skin', 'neon'), throwsArgumentError);
    store.writeJson('settings.json', {...settings.raw(), 'skin': 'unknown'});
    expect(settings.read()['skin'], 'native');
    settings.set('skin', 'synthwave');
    settings.reset();
    expect(settings.read()['skin'], 'follow');
    expect(settings.raw().containsKey('skin'), isFalse);
  });

  test('ask prompts: own list or null for the built-in ones; bad lists refused', () {
    final settings = Settings(store);
    expect(settings.read()['ask_prompts'], isNull);
    settings.set('ask_prompts', ['Find a photo editor', 'What can I update?']);
    expect(settings.read()['ask_prompts'], ['Find a photo editor', 'What can I update?']);
    expect(() => settings.set('ask_prompts', ['a', 'a']), throwsArgumentError);
    expect(() => settings.set('ask_prompts', [' a']), throwsArgumentError);
    expect(() => settings.set('ask_prompts', ['']), throwsArgumentError);
    expect(() => settings.set('ask_prompts', [for (var i = 0; i < 13; i++) 'p$i']), throwsArgumentError);
    expect(() => settings.set('ask_prompts', ['x' * 2001]), throwsArgumentError);
    store.writeJson('settings.json', {...settings.raw(), 'ask_prompts': [1, 2]});
    expect(settings.read()['ask_prompts'], isNull);
    settings.set('ask_prompts', null);
    expect(settings.raw().containsKey('ask_prompts'), isFalse);
  });

  test('header order: known buttons once, the missing ones appended; bad values refused', () {
    expect(headerOrder(null), headerButtons);
    expect(headerOrder(['settings', 'ask', 'settings', 'nope', 3]),
        ['settings', 'ask', 'running', 'marks', 'hidden', 'reload', 'plugins']);
    final dir = Directory.systemTemp.createTempSync('am-header-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final settings = Settings(ConfigStore(Session(environment: {'HOME': dir.path, 'XDG_CONFIG_HOME': dir.path})));
    expect(settings.read()['header_order'], headerButtons);
    settings.set('header_order', ['ask', 'settings']);
    expect((settings.read()['header_order'] as List).take(3), ['ask', 'settings', 'running']);
    expect(() => settings.set('header_order', ['rm -rf']), throwsArgumentError);
    settings.reset();
    expect(settings.read()['header_order'], headerButtons);
  });
}
