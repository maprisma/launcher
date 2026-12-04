/// The dock beyond Omarchy: where it can run (layer shell + a window list),
/// KDE Plasma's and COSMIC's windows through a fake ToplevelWindows (no
/// compositor, no D-Bus), and Omarchy's own dock on the same edge.
library;

import 'dart:convert';
import 'dart:io';

import 'package:maprisma_launcher_core/maprisma_launcher_core.dart';
import 'package:maprisma_launcher_core/src/cosmic_windows.dart'
    show ToplevelWindows;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A compositor's window list in the shape COSMIC's helper and KDE's bridge give.
final class FakeToplevels extends ToplevelWindows {
  List<Map>? windows = [];
  final focused = <String>[];
  final closed = <String>[];
  bool answers = true;

  @override
  Future<List<Map>?> clients() async =>
      windows == null ? null : [for (final w in windows!) Map.of(w)];

  @override
  Future<bool> focus(String id) async {
    focused.add(id);
    return answers;
  }

  @override
  Future<bool> closeWindow(String id) async {
    closed.add(id);
    return answers;
  }
}

void writeExec(String path, String text) {
  File(path).writeAsStringSync(text);
  Process.runSync('chmod', ['755', path]);
}

final class Fixture {
  Fixture(
    this.desktop, {
    Map<String, String> env = const {},
    this.library = true,
    bool omarchyDock = false,
  }) {
    home = Directory.systemTemp.createTempSync('am-dock-desktops-');
    bin = p.join(home.path, 'bin');
    Directory(bin).createSync();
    for (final tool in ['sh', 'cat', 'dirname']) {
      final found = whichIn(tool, Platform.environment);
      if (found != null) Link(p.join(bin, tool)).createSync(found);
    }
    for (final program in ['firefox', 'nautilus']) {
      writeExec(p.join(bin, program), '#!/bin/sh\n');
    }
    writeExec(
      p.join(bin, 'hyprctl'),
      '#!/bin/sh\nprintf "%s\\n" "\$*" >> "$bin/hyprctl.log"\necho "[]"\n',
    );
    writeExec(
      p.join(bin, 'uwsm-app'),
      '#!/bin/sh\nprintf "%s\\n" "\$*" >> "$bin/uwsm.log"\n',
    );
    if (omarchyDock) {
      writeExec(
        p.join(bin, 'omarchy-dock'),
        '#!/bin/sh\nprintf "%s\\n" "\$*" >> "$bin/omarchy-dock.log"\n'
        'f="\$HOME/.config/omarchy/shell.json"\n'
        '[ "\$1 \$2" = "visibility off" ] && printf \'{"dock": {"visibility": "off"}}\' > "\$f"\nexit 0\n',
      );
    }
    final apps = p.join(home.path, 'data/applications');
    Directory(apps).createSync(recursive: true);
    File(p.join(apps, 'firefox.desktop')).writeAsStringSync(
      '[Desktop Entry]\nType=Application\nName=Firefox\nExec=firefox %u\nStartupWMClass=firefox\n',
    );
    File(p.join(apps, 'org.gnome.Nautilus.desktop')).writeAsStringSync(
      '[Desktop Entry]\nType=Application\nName=Files\nExec=nautilus --new-window\n',
    );
    omarchyDir = Directory(p.join(home.path, 'omarchy'))..createSync();
    core = CoreService(
      executable: p.join(bin, 'maprisma-launcher'),
      toplevels: windows,
      layerShellCheck: () => library,
      environment: {
        'HOME': home.path,
        'PATH': bin,
        'XDG_DATA_HOME': p.join(home.path, 'data'),
        'XDG_DATA_DIRS': p.join(home.path, 'none'),
        'XDG_CONFIG_HOME': p.join(home.path, '.config'),
        'OMARCHY_PATH': omarchyDir.path,
        'MAPRISMA_LAUNCHER_DESKTOP': desktop,
        ...env,
      },
    );
  }

  final String desktop;
  final bool library;
  final windows = FakeToplevels();
  late final Directory home, omarchyDir;
  late final String bin;
  late final CoreService core;
  String get firefox => p.join(home.path, 'data/applications/firefox.desktop');
  String get files =>
      p.join(home.path, 'data/applications/org.gnome.Nautilus.desktop');

  List<String> log(String name) {
    final f = File(p.join(bin, name));
    return f.existsSync() ? f.readAsLinesSync() : const [];
  }

  void shellJson(Object value) =>
      File(p.join(home.path, '.config/omarchy/shell.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync(jsonEncode(value));

  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    final reply =
        jsonDecode(
              await core.handleAsync(
                jsonEncode({
                  'id': 1,
                  'protocol': 1,
                  'method': method,
                  'params': params,
                }),
              ),
            )
            as Map;
    if (reply['error'] case final Map e) {
      throw ServiceError('${e['code']}', e['message'] as String?);
    }
    return Map<String, dynamic>.from(reply['result'] as Map);
  }

  Future<String> code(
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    try {
      await call(method, params);
      return 'ok';
    } on ServiceError catch (e) {
      return e.code;
    }
  }

  void dispose() => home.deleteSync(recursive: true);
}

const wayland = {'XDG_SESSION_TYPE': 'wayland', 'WAYLAND_DISPLAY': 'wayland-0'};

void main() {
  group('dockAvailability', () {
    ({bool available, String? reason, String? windows}) a(
      String desktop, {
      bool hyprland = false,
      bool wayland = true,
      bool library = true,
    }) => dockAvailability(
      desktop,
      hyprland: hyprland,
      wayland: wayland,
      library: library,
    );

    test('Omarchy and any Hyprland: Hyprland windows', () {
      expect(a('omarchy', hyprland: true), (
        available: true,
        reason: null,
        windows: 'hyprland',
      ));
      expect(a('generic', hyprland: true), (
        available: true,
        reason: null,
        windows: 'hyprland',
      ));
      expect(a('omarchy'), (
        available: false,
        reason: 'no_window_backend',
        windows: null,
      ));
    });

    test('KDE Plasma and COSMIC: their toplevels, on Wayland only', () {
      expect(a('kde'), (available: true, reason: null, windows: 'toplevels'));
      expect(a('cosmic'), (
        available: true,
        reason: null,
        windows: 'toplevels',
      ));
      expect(a('kde', wayland: false), (
        available: false,
        reason: 'x11_session',
        windows: null,
      ));
    });

    test('GNOME has no layer shell; Sway and the rest no window list', () {
      expect(a('gnome'), (
        available: false,
        reason: 'no_layer_shell_desktop',
        windows: null,
      ));
      expect(a('gnome', library: false).reason, 'no_layer_shell_desktop');
      expect(a('generic'), (
        available: false,
        reason: 'no_window_backend',
        windows: null,
      ));
    });

    test('without gtk-layer-shell: the package is named', () {
      expect(a('kde', library: false), (
        available: false,
        reason: 'no_layer_shell',
        windows: 'toplevels',
      ));
      expect(
        a('omarchy', hyprland: true, library: false).reason,
        'no_layer_shell',
      );
    });
  });

  group('toplevels for the dock', () {
    test(
      'the focus order: active now 0, then the order they were active in; closed ones forgotten',
      () {
        final order = ToplevelFocusOrder();
        Map w(String id, {bool active = false}) => {
          'id': id,
          'app_id': 'firefox',
          'active': active,
        };
        Map<String, Object?> ranks(List<Map> c) => {
          for (final x in c) x['address'] as String: x['focusHistoryID'],
        };
        expect(ranks(order.clients([w('a', active: true), w('b')])), {
          'a': 0,
          'b': 1 << 20,
        });
        expect(ranks(order.clients([w('a'), w('b', active: true)])), {
          'a': 2,
          'b': 0,
        });
        // Nothing active (the desktop has the focus): no window counts as focused.
        expect(ranks(order.clients([w('a'), w('b')])), {'a': 2, 'b': 1});
        expect(ranks(order.clients([w('a')])), {'a': 1});
        // A bad id never reaches the dock.
        expect(
          order
              .clients([
                {'id': 'x\n', 'app_id': 'firefox'},
                w('a'),
              ])
              .map((c) => c['address']),
          ['a'],
        );
      },
    );

    test(
      'windows of an app: the app list matching (app_id), most recently active first',
      () {
        final firefox = {
          'desktop_id': 'firefox.desktop',
          'exec': 'firefox %u',
          'startup_class': 'firefox',
        };
        final clients = ToplevelFocusOrder().clients([
          {'id': '{1}', 'app_id': 'firefox'},
          {'id': '{2}', 'app_id': 'firefox', 'active': true},
          {'id': '{3}', 'app_id': 'Alacritty'},
        ]);
        expect(
          [
            for (final c in dockToplevelWindowsOf(firefox, clients))
              c['address'],
          ],
          ['{2}', '{1}'],
        );
        final items = dockItems(
          [
            firefox,
            {'desktop_id': 'x.desktop', 'name': 'X', 'exec': 'x'},
          ],
          const [],
          clients,
          windowsOf: dockToplevelWindowsOf,
        );
        expect(
          [
            for (final (app, w, pinned) in items)
              [app['desktop_id'], w.length, pinned],
          ],
          [
            ['firefox.desktop', 2, false],
          ],
        );
      },
    );
  });

  group('KDE Plasma (fake toplevels)', () {
    late Fixture f;
    setUp(() => f = Fixture('kde', env: wayland));
    tearDown(() => f.dispose());

    test('state: available, no Omarchy bar, the edge is the setting', () async {
      f.shellJson({
        'bar': {'position': 'bottom'},
      }); // Not read off Omarchy.
      final state = await f.call('dock.state');
      expect(
        [state['available'], state['reason'], state['windows']],
        [true, null, 'toplevels'],
      );
      expect([state['bar'], state['edge']], [null, 'bottom']);
      expect(
        (state['watch'] as List).any((w) => '$w'.contains('omarchy')),
        isFalse,
      );
      expect(state.containsKey('omarchy_dock'), isFalse);
      expect(state['conflict'], isFalse);
    });

    test(
      'items, activate (start, last window, the next one) and close through the toplevels',
      () async {
        await f.call('apps.list');
        await f.call('dock.pin', {'key': f.files});
        f.windows.windows = [
          {'id': '{a}', 'app_id': 'firefox', 'title': 'One', 'active': true},
          {'id': '{b}', 'app_id': 'firefox', 'title': 'Two'},
          {'id': 'bad\n', 'app_id': 'firefox'},
          {'id': '{c}', 'app_id': 'other'},
        ];
        final items = await f.call('dock.items', {'rescan': true});
        final list = (items['items'] as List).cast<Map>();
        expect(
          [
            for (final i in list) [i['name'], i['pinned'], i['windows']],
          ],
          [
            ['Files', true, []],
            [
              'Firefox',
              false,
              ['{a}', '{b}'],
            ],
          ],
        );
        expect(items['active'], '{a}');

        expect(await f.call('dock.activate', {'key': f.firefox}), {
          'focused': '{b}',
        });
        expect(f.windows.focused, ['{b}']);
        // {b} is active now: the click goes back to {a}, the one before.
        f.windows.windows = [
          {'id': '{a}', 'app_id': 'firefox'},
          {'id': '{b}', 'app_id': 'firefox', 'active': true},
        ];
        expect(await f.call('dock.activate', {'key': f.firefox}), {
          'focused': '{a}',
        });
        // Nothing active: the last one used.
        f.windows.windows = [
          {'id': '{a}', 'app_id': 'firefox'},
          {'id': '{b}', 'app_id': 'firefox'},
        ];
        expect(await f.call('dock.activate', {'key': f.firefox}), {
          'focused': '{b}',
        });
        expect(
          await f.call('dock.activate', {'key': f.files}),
          containsPair('started', true),
        );
        expect(await f.call('dock.close', {'key': f.firefox}), {'closed': 2});
        expect(f.windows.closed, ['{b}', '{a}']);
        expect(f.log('hyprctl.log'), isEmpty);

        f.windows.answers = false;
        expect(
          await f.code('dock.activate', {'key': f.firefox}),
          'focus_failed',
        );
        // The window list is not there now: pinned apps only, nothing breaks.
        f.windows.windows = null;
        final none = await f.call('dock.items');
        expect(
          [for (final i in (none['items'] as List).cast<Map>()) i['windows']],
          [[]],
        );
        expect(none['active'], isNull);
      },
    );

    test('start: switched on and available here', () async {
      writeExec(
        p.join(f.bin, 'maprisma-launcher'),
        '#!/bin/sh\nprintf "%s\\n" "\$*" >> "${p.join(f.bin, 'self.log')}"\n',
      );
      expect(await f.call('dock.start'), {'started': false, 'reason': 'off'});
      await f.call('dock.set', {'key': 'dock_enabled', 'value': true});
      expect(await f.call('dock.start'), {'started': true});
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(f.log('self.log'), ['--dock']);
    });

    test('X11 Plasma: no layer shell', () async {
      final x = Fixture('kde', env: {'XDG_SESSION_TYPE': 'x11'});
      addTearDown(x.dispose);
      final state = await x.call('dock.state');
      expect([state['available'], state['reason']], [false, 'x11_session']);
    });
  });

  test('COSMIC: the same toplevels', () async {
    final f = Fixture('cosmic', env: wayland);
    addTearDown(f.dispose);
    await f.call('apps.list');
    f.windows.windows = [
      {'id': '7', 'app_id': 'firefox', 'active': true},
    ];
    final items = await f.call('dock.items', {'rescan': true});
    expect(
      [
        for (final i in (items['items'] as List).cast<Map>())
          [i['name'], i['windows']],
      ],
      [
        [
          'Firefox',
          ['7'],
        ],
      ],
    );
    expect((await f.call('dock.state'))['available'], isTrue);
  });

  test('GNOME and Sway: unavailable, with the reason; start refuses', () async {
    final gnome = Fixture('gnome', env: wayland);
    addTearDown(gnome.dispose);
    await gnome.call('dock.set', {'key': 'dock_enabled', 'value': true});
    var state = await gnome.call('dock.state');
    expect(
      [state['available'], state['reason']],
      [false, 'no_layer_shell_desktop'],
    );
    expect(await gnome.call('dock.start'), {
      'started': false,
      'reason': 'no_layer_shell_desktop',
    });
    final sway = Fixture(
      'generic',
      env: {...wayland, 'XDG_CURRENT_DESKTOP': 'sway'},
    );
    addTearDown(sway.dispose);
    state = await sway.call('dock.state');
    expect([state['available'], state['reason']], [false, 'no_window_backend']);
    final missing = Fixture('kde', env: wayland, library: false);
    addTearDown(missing.dispose);
    expect((await missing.call('dock.state'))['reason'], 'no_layer_shell');
  });

  group("Omarchy's own dock", () {
    test(
      'its settings from shell.json: missing keys, the old autohide, garbage',
      () {
        expect(omarchyDockConfig({}), {
          'visibility': 'first-app',
          'position': 'bottom',
        });
        expect(omarchyDockConfig(null), {
          'visibility': 'first-app',
          'position': 'bottom',
        });
        expect(omarchyDockConfig('x'), {
          'visibility': 'first-app',
          'position': 'bottom',
        });
        expect(omarchyDockConfig({'dock': 7}), {
          'visibility': 'first-app',
          'position': 'bottom',
        });
        expect(
          omarchyDockConfig({
            'dock': {'autohide': true},
          }),
          {'visibility': 'hidden', 'position': 'bottom'},
        );
        expect(
          omarchyDockConfig({
            'dock': {'autohide': 'yes'},
          }),
          {'visibility': 'first-app', 'position': 'bottom'},
        );
        expect(
          omarchyDockConfig({
            'dock': {
              'visibility': ' OFF ',
              'autohide': true,
              'position': 'Left',
            },
          }),
          {'visibility': 'off', 'position': 'left'},
        );
        expect(
          omarchyDockConfig({
            'dock': {'visibility': 'sometimes', 'position': 'middle'},
          }),
          {'visibility': 'first-app', 'position': 'bottom'},
        );
        expect(
          omarchyDockConfig({
            'dock': {
              'visibility': ['always'],
              'position': 3,
            },
          }),
          {'visibility': 'first-app', 'position': 'bottom'},
        );
        expect(
          omarchyDockConfig({
            'dock': {'visibility': 'always', 'position': 'top'},
          }),
          {'visibility': 'always', 'position': 'top'},
        );
      },
    );

    test('in each other\'s way: ours on, theirs not off, the same edge', () {
      final theirs = {'visibility': 'hidden', 'position': 'bottom'};
      expect(
        dockConflict(ourEnabled: true, ourEdge: 'bottom', omarchyDock: theirs),
        isTrue,
      );
      expect(
        dockConflict(ourEnabled: false, ourEdge: 'bottom', omarchyDock: theirs),
        isFalse,
      );
      expect(
        dockConflict(ourEnabled: true, ourEdge: 'left', omarchyDock: theirs),
        isFalse,
      );
      expect(
        dockConflict(
          ourEnabled: true,
          ourEdge: 'bottom',
          omarchyDock: {...theirs, 'visibility': 'off'},
        ),
        isFalse,
      );
      expect(
        dockConflict(ourEnabled: true, ourEdge: 'bottom', omarchyDock: null),
        isFalse,
      );
    });

    test(
      'read from shell.json (Omarchy\'s defaults without one), only where it is installed',
      () {
        final home = Directory.systemTemp.createTempSync('am-omarchy-dock-');
        addTearDown(() => home.deleteSync(recursive: true));
        final omarchy = p.join(home.path, 'omarchy');
        final session = Session(
          environment: {
            'HOME': home.path,
            'PATH': p.join(home.path, 'bin'),
            'OMARCHY_PATH': omarchy,
          },
        );
        expect(omarchyDock(session), isNull);
        Directory(
          p.join(omarchy, 'shell/plugins/dock'),
        ).createSync(recursive: true);
        expect(omarchyDock(session), {
          'visibility': 'first-app',
          'position': 'bottom',
        });
        File(p.join(omarchy, 'config/omarchy/shell.json'))
          ..createSync(recursive: true)
          ..writeAsStringSync('{"dock": {"position": "left"}}');
        expect(omarchyDock(session), {
          'visibility': 'first-app',
          'position': 'left',
        });
        final mine = File(p.join(home.path, '.config/omarchy/shell.json'))
          ..createSync(recursive: true);
        expect(
          omarchyDock(session)!['position'],
          'left',
        ); // Empty: the defaults, as omarchy-shell-config.
        mine.writeAsStringSync('{"dock": {"visibility": "hidden"}}');
        expect(omarchyDock(session), {
          'visibility': 'hidden',
          'position': 'bottom',
        });
        mine.writeAsStringSync('{not json');
        expect(omarchyDock(session), {
          'visibility': 'first-app',
          'position': 'bottom',
        });
      },
    );

    test(
      'Omarchy: the conflict in dock.state, turned off only by dock.omarchy_off',
      () async {
        final f = Fixture(
          'omarchy',
          omarchyDock: true,
          env: {
            'HYPRLAND_INSTANCE_SIGNATURE': 'test',
            'XDG_CURRENT_DESKTOP': 'Hyprland',
          },
        );
        addTearDown(f.dispose);
        f.shellJson({
          'dock': {'visibility': 'hidden'},
        });
        var state = await f.call('dock.state');
        expect(state['omarchy_dock'], {
          'visibility': 'hidden',
          'position': 'bottom',
        });
        expect(state['conflict'], isFalse); // Ours is off.
        state = await f.call('dock.set', {
          'key': 'dock_enabled',
          'value': true,
        });
        expect(state['conflict'], isTrue);
        expect(f.log('omarchy-dock.log'), isEmpty); // Never on its own.
        state = await f.call('dock.set', {
          'key': 'dock_position',
          'value': 'left',
        });
        expect(state['conflict'], isFalse);
        state = await f.call('dock.set', {
          'key': 'dock_position',
          'value': 'bottom',
        });
        expect(state['conflict'], isTrue);

        state = await f.call('dock.omarchy_off');
        expect(f.log('omarchy-dock.log'), ['visibility off']);
        expect(state['omarchy_dock'], {
          'visibility': 'off',
          'position': 'bottom',
        });
        expect(state['conflict'], isFalse);
      },
    );

    test(
      'dock.omarchy_off: Omarchy only, and only with omarchy-dock',
      () async {
        final kde = Fixture('kde', env: wayland, omarchyDock: true);
        addTearDown(kde.dispose);
        expect(await kde.code('dock.omarchy_off'), 'not_available');
        expect(kde.log('omarchy-dock.log'), isEmpty);
        final bare = Fixture(
          'omarchy',
          env: {
            'HYPRLAND_INSTANCE_SIGNATURE': 'test',
            'XDG_CURRENT_DESKTOP': 'Hyprland',
          },
        );
        addTearDown(bare.dispose);
        expect(await bare.code('dock.omarchy_off'), 'not_available');
        expect(
          (await bare.call('dock.state')).containsKey('omarchy_dock'),
          isFalse,
        );
      },
    );

    test('a failing omarchy-dock: an error, the state unchanged', () async {
      final f = Fixture(
        'omarchy',
        env: {
          'HYPRLAND_INSTANCE_SIGNATURE': 'test',
          'XDG_CURRENT_DESKTOP': 'Hyprland',
        },
      );
      addTearDown(f.dispose);
      writeExec(p.join(f.bin, 'omarchy-dock'), '#!/bin/sh\nexit 1\n');
      f.shellJson({
        'dock': {'visibility': 'always'},
      });
      expect(await f.code('dock.omarchy_off'), 'failed');
      expect((await f.call('dock.state'))['omarchy_dock'], {
        'visibility': 'always',
        'position': 'bottom',
      });
    });
  });
}
