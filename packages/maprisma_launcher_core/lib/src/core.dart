/// The core service: requests from the GUI (docs/protocol.md) answered from
/// the scan, the user's files and the desktop adapter. Runs in the GUI's
/// background isolate.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'ask_ai_rules.dart';

import 'package:path/path.dart' as p;

import 'admin.dart';
import 'local_appimages.dart';
import 'apps.dart';
import 'ai_choice.dart';
import 'ask_ai.dart';
import 'package:maprisma_core_kit/process.dart';
import 'appimage_updates.dart';
import 'config.dart';
import 'desktop_entries.dart';
import 'keyboard_layout.dart';
import 'desktops.dart';
import 'dock.dart';
import 'facts.dart';
import 'groups.dart' as groups;
import 'github_releases.dart';
import 'icon_theme.dart';
import 'icons.dart';
import 'hyprland.dart';
import 'cosmic_windows.dart';
import 'kde_windows.dart';
import 'mcp.dart';
import 'plugins.dart';
import 'launch.dart';
import 'newapps.dart';
import 'origins.dart' show defaultRoles;
import 'packages.dart';
import 'running.dart';
import 'shortcut_service.dart';
import 'svg_inline.dart';
import 'pty.dart';
import 'tray.dart';
import 'updates.dart';
import 'protocol.dart';
import 'shortcuts.dart' show defaultMods;

const coreVersion = '0.5.12';

/// An entry's stable key: its desktop file, else its kind and id.
String appKey(Map app) {
  final path = app['desktop_path'] as String? ?? '';
  return path.isNotEmpty ? path : 'argv:${app['desktop_id']}';
}

final class CoreService {
  CoreService({
    Map<String, String>? environment,
    Session? session,
    String? configDir,
    String? executable,
    GithubReleases? githubReleases,
    ToplevelWindows? toplevels,
    bool Function()? layerShellCheck,
  }) : session = session ?? Session(environment: environment ?? const {}),
       githubReleases = githubReleases ?? GithubReleases(),
       executable = executable ?? Platform.resolvedExecutable,
       _toplevelsGiven = toplevels,
       _layerShell = layerShellCheck ?? layerShellInstalled {
    desktop = detectDesktop(this.session);
    store = ConfigStore(this.session, dir: configDir);
    settings = Settings(store);
  }

  final Session session;

  /// Public GitHub release metadata (no credentials; cached briefly).
  final GithubReleases githubReleases;

  /// This program (the dock and the window are both `maprisma-launcher`).
  final String executable;
  late final Desktop desktop;
  late final ConfigStore store;
  late final Settings settings;
  Map<String, dynamic> imported = const {};
  bool _started = false;
  IconTheme? _icons;
  String? _iconThemeName;
  final _apps = <String, Map<String, dynamic>>{};
  List<Map<String, dynamic>> _list = [];
  Set<String> _running = {};
  late final _facts = AppFacts(session);

  /// Global shortcuts: the desktop's backend (none on generic desktops).
  late final shortcuts = ShortcutService(
    backendFor(desktop, store),
    store,
    keyboardLayout: () => detectKeyboardLayout(session.environment),
  );
  late final _managers = Managers(session);

  /// The last search's results: only these can be installed.
  List<Found> _found = [];
  final _localReviews = <String, Map<String, dynamic>>{};
  late final _ask = AskRunner(session);
  late final _iconChoices = IconChoices(session, store);
  late final _cosmic = CosmicWindows(session, executable);

  /// The windows of COSMIC or KDE Plasma (null elsewhere: Omarchy has Hyprland's).
  /// Tests give a fake one for those desktops.
  final ToplevelWindows? _toplevelsGiven;
  late final ToplevelWindows? _toplevels = switch (desktop) {
    CosmicDesktop() => _toplevelsGiven ?? _cosmic,
    KdeDesktop() => _toplevelsGiven ?? KdeWindows(session),
    _ => null,
  };

  /// gtk-layer-shell is installed (tests decide).
  final bool Function() _layerShell;
  Map<String, String>? _runStates;
  late final _hyprland = Hyprland(session);
  late final _plugins = ShellPlugins(session);
  late final _admin = Admin(session);
  late final _tray = Tray(session);

  /// pi's usable models (`pi --list-models`), read again at most once a minute.
  List<({String provider, String model})> _piOnline = const [];
  DateTime? _piOnlineAt;
  Future<List<({String provider, String model})>> _piOnlineNow() async {
    final at = _piOnlineAt;
    if (at == null ||
        DateTime.now().difference(at) > const Duration(minutes: 1)) {
      // pi did not answer in time: keep the last list rather than none.
      final listed = await piListedModels(session);
      if (listed != null) _piOnline = listed;
      _piOnlineAt = DateTime.now();
    }
    return _piOnline;
  }

  /// The app's terminals (install, uninstall, system update), by id.
  final _terms = <String, PtySession>{};
  int _termCount = 0;
  final _termProposals = <String, Map<String, dynamic>>{};
  void _finishTerm(String id, PtySession pty, {bool closing = false}) {
    if (!pty.ended && !closing) return;
    final params = _termProposals.remove(id);
    if (params != null) _logSteps('term.start', params,
        !pty.ended ? 'cancelled' : pty.exitCode == 0 ? 'done' : 'failed');
  }

  /// The dock's settings and pinned apps (settings.json, keys dock_*).
  late final dock = DockStore(store);

  /// The order COSMIC's or KDE's windows were active in (the dock's clicks).
  final _dockFocus = ToplevelFocusOrder();

  /// The last full list (apps.list's entries): what the dock shows.
  List<Map<String, dynamic>> _listed = const [];

  /// The last plugin list: only these ids are opened, moved, updated, removed.
  Map<String, Map<String, dynamic>> _pluginList = {};
  Map<String, int> _pluginUpdates = {};
  DateTime? _pluginUpdatesAt;

  /// The last compositor window list: only these addresses can be focused.
  List<Map> _clients = const [];

  /// Change icon: the last search's online candidates, by url (only these
  /// can be previewed or chosen).
  final _iconCandidates = <String, Candidate>{};
  Map<String, dynamic> _updates = {
    'apps': {},
    'flatpaks': {},
    'appimages': {},
    'appimage_unknown': {},
  };
  final Set<String> _appImageBusy = {};
  DateTime? _updatesAt;
  Future<Map<String, dynamic>>? _checking;

  late final Map<
    String,
    Future<Map<String, dynamic>> Function(Map<String, dynamic>)
  >
  routes = _guardRoutes({
    'core.hello': (_) async => {
      'version': coreVersion,
      'protocol': protocolVersion,
      'desktop': desktop.name,
      'imported': imported,
    },
    'desktop.look': (_) => desktop.look(),
    'apps.list': (_) => _listApps(),
    'apps.launch': (params) => _launch(params, null),
    'apps.action': (params) => _launch(params, _string(params, 'action')),
    'apps.sections': _sections,
    // Package facts for cards and Details: one pacman call, the database
    // read directly, one flatpak list; cached until a database changes.
    'apps.facts': (_) async => {'facts': await _facts.all(_apps)},
    'apps.running': (_) async {
      final (names, exes) = processNames();
      final stamp = store.stamp();
      // Hyprland (Omarchy or any other) knows the windows: "active" (open
      // windows) or "background".
      if (_hyprland.available) {
        _clients = await _hyprland.clients();
        final states = _hyprland.states(_apps, _clients, names, exes);
        _runStates = states;
        _running = states.keys.toSet();
        return {'running': _running.toList(), 'states': states, 'config_stamp': stamp};
      }
      if (_toplevels case final windows?) {
        final clients = await windows.clients();
        _clients = clients ?? const [];
        if (clients != null) {
          final states = cosmicStates(_apps, clients, names, exes);
          _runStates = states;
          _running = states.keys.toSet();
          return {'running': _running.toList(), 'states': states, 'config_stamp': stamp};
        }
      }
      _runStates = null;
      _running = runningApps(_apps, names, exes);
      return {'running': _running.toList(), 'config_stamp': stamp};
    },
    'apps.windows': (params) async {
      final app = _app(params);
      if (_toplevels case final windows?) {
        _clients = await windows.clients() ?? const [];
        return {'windows': windows.windowsOf(app, _clients)};
      }
      if (!_hyprland.available) return {'windows': const []};
      _clients = await _hyprland.clients();
      return {'windows': _hyprland.windowsOf(app, _clients)};
    },
    // Close: the compositor asks each app window (or the chosen one) to
    // close as its ✕; the app may still ask to save. Only windows listed now.
    'apps.close': (params) async {
      final app = _app(params);
      if (_toplevels case final windows?) {
        final clients = await windows.clients();
        if (clients == null) throw ServiceError('not_available');
        _clients = clients;
        var closed = 0;
        for (final w in windows.windowsOf(app, clients)) {
          if (params['address'] != null && params['address'] != w['address']) {
            continue;
          }
          if (await windows.closeWindow(w['address'] as String)) closed++;
        }
        return {'closed': closed};
      }
      if (!_hyprland.available) throw ServiceError('not_available');
      _clients = await _hyprland.clients();
      final address = params['address'];
      var closed = 0;
      for (final w in _hyprland.windowsOf(app, _clients)) {
        if (address != null && w['address'] != address) continue;
        if (Hyprland.validAddress(w['address']) &&
            await _hyprland.closeWindow(w['address'] as String)) {
          closed++;
        }
      }
      return {'closed': closed};
    },
    'window.focus': (params) async {
      final address = _string(params, 'address');
      if (_toplevels case final windows?) {
        if (!CosmicWindows.validId(address) ||
            !_clients.any((c) => c['id'] == address)) {
          throw ServiceError('not_found');
        }
        if (!await windows.focus(address)) throw ServiceError('focus_failed');
        return {'focused': true};
      }
      // Only a window Hyprland listed just now.
      if (!_clients.any((c) => c['address'] == address)) {
        throw ServiceError('not_found');
      }
      if (!await _hyprland.focus(address)) throw ServiceError('focus_failed');
      return {'focused': true};
    },
    'apps.open_floating': (params) async {
      if (!await _hyprland.execFloating(_startArgv(_app(params)))) {
        throw ServiceError('launch_failed');
      }
      return {'started': true};
    },
    'apps.open_on_workspace': (params) async {
      final workspace = params['workspace'];
      if (workspace is! int) throw ServiceError('bad_params');
      if (!await _hyprland.execOnWorkspace(
        _startArgv(_app(params)),
        workspace,
      )) {
        throw ServiceError('launch_failed');
      }
      return {'started': true};
    },
    'workspaces.list': (_) async =>
        await _hyprland.workspaces() ?? {'workspaces': const [], 'free': null},
    // Open as administrator: off by default; on only after polkit confirmed
    // the password, for this login session only.
    'admin.state': (_) async => {
      'enabled': _admin.enabled(),
      'available':
          session.which('pkexec') != null &&
          _admin.sessionDir() != null &&
          _admin.sessionToken() != null,
    },
    'admin.enable': (params) async {
      if (params['on'] != true) {
        _admin.setEnabled(false);
        return {'enabled': false};
      }
      if (!await _admin.confirmPassword()) throw ServiceError('not_confirmed');
      try {
        _admin.setEnabled(true);
      } on FileSystemException {
        throw ServiceError('no_session');
      }
      return {'enabled': true};
    },
    'apps.admin_check': (params) async => {
      'can': _admin.enabled() && await _admin.command(_app(params)) != null,
    },
    // The app's own tray Quit (never a signal from us): its label, or null.
    // The app's own terminal: only commands the core builds itself (a
    // package the last search found, an app's uninstall plan, the system
    // update); the page shows the output and passes the keys on.
    'term.start': (params) async {
      final (argv, command) = await _termCommand(params);
      _checkProposal('term.start', params);
      // Ended terminals nobody closed (the page went away): let them go.
      for (final id in [
        for (final e in _terms.entries)
          if (e.value.ended) e.key,
      ]) {
        final ended = _terms.remove(id)!;
        _finishTerm(id, ended);
        ended.close();
      }
      _updatesAt = null; // An install or update changes what is out of date.
      if (_terms.values.where((t) => !t.ended).length >= 4) {
        throw ServiceError('busy');
      }
      final cols = params['cols'], rows = params['rows'];
      final id = 't${++_termCount}';
      final pty = await PtySession.start(
        id,
        argv,
        session,
        title: '${params['action']}',
        command: command,
        cols: cols is int ? cols : 100,
        rows: rows is int ? rows : 30,
      );
      if (pty == null) throw ServiceError('no_pty');
      _terms[id] = pty;
      if (params.containsKey('proposal')) _termProposals[id] = Map.of(params);
      return {'id': id, 'command': command};
    },
    'term.read': (params) async {
      final pty = _term(params);
      _finishTerm('${params['id']}', pty);
      return {
        'data': base64Encode(pty.take()),
        'ended': pty.ended,
        'code': pty.exitCode,
      };
    },
    'term.write': (params) async {
      final pty = _term(params);
      final data = params['data'];
      if (data is! String || data.length > 64 * 1024) {
        throw ServiceError('bad_params');
      }
      List<int> bytes;
      try {
        bytes = base64Decode(data);
      } on FormatException {
        throw ServiceError('bad_params');
      }
      return {'accepted': pty.write(bytes), 'ended': pty.ended};
    },
    'term.resize': (params) async {
      final cols = params['cols'], rows = params['rows'];
      if (cols is! int || rows is! int) throw ServiceError('bad_params');
      _term(params).resize(cols, rows);
      return {'resized': true};
    },
    'term.close': (params) async {
      final pty = _terms.remove('${params['id']}');
      if (pty != null) _finishTerm('${params['id']}', pty, closing: true);
      pty?.close();
      return {'closed': pty != null};
    },
    'apps.quit_check': (params) async {
      final found = await _tray.quitFor(_app(params));
      return {'label': found?.$2['label']};
    },
    'apps.quit': (params) async {
      // Looked up again: tray menus and their ids change at any time.
      final found = await _tray.quitFor(_app(params));
      if (found == null) throw ServiceError('no_quit');
      if (!await _tray.click(found.$1, found.$2['id'] as int)) {
        throw ServiceError('quit_failed');
      }
      return {'clicked': true};
    },
    'apps.admin_launch': (params) async {
      if (!_admin.enabled()) throw ServiceError('not_enabled');
      if (!await _admin.launch(_app(params))) {
        throw ServiceError('launch_failed');
      }
      return {'started': true};
    },
    'plugins.list': (_) async {
      final list = await _plugins.list();
      _pluginList = {for (final pl in list) pl['plugin_id'] as String: pl};
      return {
        'plugins': [
          for (final pl in list)
            {...pl, 'behind': ?_pluginUpdates[pl['plugin_id']]},
        ],
      };
    },
    'plugins.open': (params) async {
      if (!await _plugins.open(_plugin(params)['plugin_id'] as String)) {
        throw ServiceError('open_failed');
      }
      return {'opened': true};
    },
    'plugins.bar': (params) async {
      final plugin = _plugin(params);
      final section = params['section'];
      if (section != null && !barSections.contains(section)) {
        throw ServiceError('bad_params');
      }
      if (!await _plugins.setInBar(
        plugin['plugin_id'] as String,
        params['placed'] == true,
        section as String?,
      )) {
        throw ServiceError('bar_failed');
      }
      return {'done': true};
    },
    'plugins.remove_plan': (params) async =>
        _plugins.removalNote(_plugin(params)['plugin_id'] as String),
    'plugins.remove': (params) async {
      final plugin = _plugin(params);
      if (plugin['removable'] != true ||
          !await _plugins.remove(plugin['plugin_id'] as String)) {
        throw ServiceError('remove_failed');
      }
      return {'removed': true};
    },
    // updates.plugin_updates: the user's git checkouts behind origin's
    // default branch, at most every 30 minutes unless forced.
    'plugins.updates': (params) async {
      final fresh =
          _pluginUpdatesAt != null &&
          DateTime.now().difference(_pluginUpdatesAt!) <
              const Duration(minutes: 30);
      if (!fresh || params['force'] == true) {
        final ids = _pluginList.keys
            .where(
              (id) =>
                  Directory(p.join(_plugins.userDir, id, '.git')).existsSync(),
            )
            .take(200);
        final counts = await Future.wait([
          for (final id in ids) _plugins.behind(id),
        ]);
        _pluginUpdates = {
          for (final (i, id) in ids.indexed)
            if ((counts[i] ?? 0) > 0) id: counts[i]!,
        };
        _pluginUpdatesAt = DateTime.now();
      }
      return {'behind': _pluginUpdates};
    },
    'plugins.update': (params) async {
      final id = _plugin(params)['plugin_id'] as String;
      final (ok, message) = await _plugins.update(id);
      if (!ok) throw ServiceError('update_failed', message);
      _pluginUpdates.remove(id);
      return {'updated': true};
    },
    'window.popup': (params) async {
      final width = params['width'], height = params['height'];
      if (width is! int || height is! int) throw ServiceError('bad_params');
      if (!_hyprland.available)
        return {'placed': false, 'reason': 'not Hyprland'};
      // Where the user left it (x, y, both or neither), else centred.
      final x = params['x'], y = params['y'];
      return _hyprland.placePopup(pid, width, height, at: x is int && y is int ? (x, y) : null);
    },
    'updates.check': (params) => _checkUpdates(force: params['force'] == true),
    'updates.appimage': (params) async {
      final app = _app(params);
      final key = appKey(app);
      if (!_appImageBusy.add(key)) throw ServiceError('busy');
      try {
        final release = (_updates['appimages'] as Map?)?[key];
        if (release is! Map) throw ServiceError('no_update');
        try {
          await AppImageUpdates(session).install(app, release, beforeChange: () => _checkProposal('updates.appimage', params));
        } on ServiceError {
          rethrow;
        } on Object catch (e) {
          throw ServiceError('update_failed', '$e');
        }
        (_updates['appimages'] as Map).remove(key);
        _updatesAt = null;
        _facts.invalidate();
        await _listApps();
        return _updatesView();
      } finally {
        _appImageBusy.remove(key);
      }
    },
    'updates.appimage_restore': (params) async {
      final app = _app(params);
      final key = appKey(app);
      if (!_appImageBusy.add(key)) throw ServiceError('busy');
      try {
        await AppImageUpdates(session).restore(app, beforeChange: () => _checkProposal('updates.appimage_restore', params));
        _updatesAt = null;
        _facts.invalidate();
        await _listApps();
        return _updatesView();
      } on ServiceError {
        rethrow;
      } on Object catch (e) {
        throw ServiceError('restore_failed', '$e');
      } finally {
        _appImageBusy.remove(key);
      }
    },
    'updates.flatpak': (params) async {
      final plan = uninstallPlan(_app(params), session);
      if (plan == null || plan.$1 != 'flatpak') {
        throw ServiceError('bad_params');
      }
      final (ok, message) = await UpdateCheck(
        session,
      ).runFlatpakUpdate(plan.$2!);
      if (!ok) throw ServiceError('update_failed', message);
      (_updates['flatpaks'] as Map).remove(plan.$2);
      return _updatesView();
    },
    'updates.system': (_) async {
      final command = desktop.systemUpdate();
      if (command == null || !await startDetached(command, session)) {
        throw ServiceError('no_updater');
      }
      _updatesAt = null; // Check again the next time.
      return {'started': true};
    },
    'apps.hide': (params) async {
      final app = _app(params);
      final id = app['desktop_id'] as String;
      final isHidden = store.withLock(() {
        final hidden = loadHidden(store);
        params['hidden'] == true ? hidden.add(id) : hidden.remove(id);
        saveHidden(store, hidden);
        return hidden.contains(id);
      });
      return {'hidden': isHidden};
    },
    'groups.get': (_) async => _groupsView(_loadGroups()),
    'groups.place': (params) => _editGroups((data) {
      final app = _app(params);
      final gid = _string(params, 'group');
      final target = params['target'];
      final targetApp = target is String ? _apps[target] : null;
      final targetId = targetApp?['desktop_id'] as String?;
      groups.place(
        data,
        app['desktop_id'] as String,
        gid,
        targetId,
        _memberIds(data, gid),
        after: params['after'] == true,
      );
    }),
    'groups.add': (params) => _editGroups((data) {
      final gid = groups.addGroup(data, _string(params, 'name'));
      final key = params['key'];
      if (key is String && _apps[key] != null) {
        groups.place(
          data,
          _apps[key]!['desktop_id'] as String,
          gid,
          null,
          _memberIds(data, gid),
        );
      }
      return gid;
    }),
    'groups.rename': (params) => _editGroups(
      (data) => groups.renameGroup(
        data,
        _string(params, 'id'),
        _string(params, 'name'),
      ),
    ),
    'groups.delete': (params) =>
        _editGroups((data) => groups.deleteGroup(data, _string(params, 'id'))),
    'groups.move': (params) => _editGroups((data) {
      final delta = params['delta'];
      if (delta != 1 && delta != -1) throw ServiceError('bad_params');
      groups.moveGroup(data, _string(params, 'id'), delta as int);
    }),
    'groups.reorder': (params) => _editGroups(
      (data) => groups.reorderGroup(
        data,
        _string(params, 'id'),
        _string(params, 'target'),
        after: params['after'] == true,
      ),
    ),
    'groups.toggle': (params) => _editGroups((data) {
      final gid = _string(params, 'id');
      final foldable = {
        ...groups.groupIds(data),
        groups.other,
        groups.running,
        ...desktop.origins,
      };
      if (!foldable.contains(gid)) throw ServiceError('bad_params');
      groups.toggleCollapsed(data, gid);
    }),
    'ask.helpers': (_) => _askHelpers(),
    // The shared helper choice of all Maprisma apps (ai_choice.dart).
    'ai.helper.set': (params) async {
      final value = params['helper'];
      if (value is! String || !validAiChoice(value))
        throw ServiceError('bad_params');
      try {
        writeAiChoice(session, value);
      } on FileSystemException catch (e) {
        throw ServiceError('write_failed', e.message);
      }
      return _askHelpers();
    },
    'ask.run': (params) async => _propose(await _askRun(params)),
    'ask.manage_apply': (params) => _applyManage(params),
    'ask.rules': (_) async {
      final r = readAskAiRules(session);
      return {'level': r.level, 'actions': r.actions, 'sources': r.sources, 'folders': r.folders, 'broken': r.broken};
    },
    'ask.settings': (_) async => {'started': await startDetached(['maprisma-settings', '--page', 'ai'], session)},
    'ask.cancel': (_) async {
      _ask.cancel();
      return {'cancelled': true};
    },
    'ask.signin': (params) async {
      final helper = helpers
          .where((h) => h.command == params['command'])
          .firstOrNull;
      final terminal = desktop.terminal();
      // A catalog helper has no sign-in command here.
      if (helper == null || helper.login.isEmpty || terminal == null)
        throw ServiceError('bad_params');
      // The helper's own sign-in, from the table: no text of the user in it.
      if (!await startDetached([
        ...terminal,
        'sh',
        '-c',
        helper.login,
      ], session)) {
        throw ServiceError('no_terminal');
      }
      return {'started': true};
    },
    // A website from Details: only http(s), no control characters, the
    // desktop's opener, never a shell.
    'icons.search': (params) async {
      final app = _app(params);
      final query = '${params['query'] ?? ''}'.trim();
      if (query.isEmpty || query.length > 100) throw ServiceError('bad_params');
      final icons = await _iconTheme();
      final q = fold(query).replaceAll(' ', '');
      final theme =
          (icons
                  .names()
                  .where((n) => fold(n).replaceAll(' ', '').contains(q))
                  .toList()
                ..sort())
              .take(maxThemeResults)
              .map((n) => {'name': n, 'file': icons.lookup(n)})
              .map(
                (t) => {
                  ...t,
                  if (t['file'] case final String f)
                    'file': drawableIcon(f, const {}, session),
                },
              )
              .where((t) => t['file'] != null)
              .toList();
      final online = await _iconChoices.online(
        query,
        app['cli_command'] as String?,
      );
      _iconCandidates
        ..clear()
        ..addEntries(online.map((c) => MapEntry(c.$3, c)));
      return {
        'theme': theme,
        'online': [
          for (final c in online)
            {'collection': collectionNames[c.$1], 'slug': c.$2, 'url': c.$3},
        ],
      };
    },
    'icons.preview': (params) async {
      final candidate = _iconCandidates[params['url']];
      if (candidate == null) throw ServiceError('not_found');
      return {'file': await _iconChoices.preview(candidate, _color(params))};
    },
    'icons.set': (params) async {
      final app = _app(params);
      final id = app['desktop_id'] as String;
      final overrides = _iconChoices.load();
      if (params['name'] case final String name) {
        final icons = await _iconTheme();
        if (!icons.names().contains(name) || !_iconChoices.validValue(name)) {
          throw ServiceError('not_found');
        }
        overrides[id] = name;
      } else {
        final candidate = _iconCandidates[params['url']];
        if (candidate == null) throw ServiceError('not_found');
        final got = await _iconChoices.download(candidate, _color(params));
        if (got == null) throw ServiceError('download_failed');
        overrides[id] = _iconChoices.storeFile(id, got.$1, got.$2);
      }
      _iconChoices.save(overrides);
      return {'set': true};
    },
    'icons.reset': (params) async {
      final app = _app(params);
      final overrides = _iconChoices.load()..remove(app['desktop_id']);
      _iconChoices.save(overrides);
      return {'reset': true};
    },
    'open.url': (params) async {
      final url = _string(params, 'url');
      final uri = Uri.tryParse(url);
      if (uri == null ||
          !(uri.isScheme('http') || uri.isScheme('https')) ||
          uri.host.isEmpty ||
          url.length > 2000 ||
          url.contains(RegExp(r'[\x00-\x20\x7f]'))) {
        throw ServiceError('bad_params');
      }
      final opener = session.which('xdg-open');
      if (opener == null || !await startDetached([opener, url], session)) {
        throw ServiceError('no_opener');
      }
      return {'started': true};
    },
    'packages.managers': (_) async => _managersView(),
    'packages.search': (params) async {
      final query = _string(params, 'query').trim();
      if (query.isEmpty ||
          query.length > 100 ||
          query.contains(RegExp(r'[\x00-\x1f]'))) {
        throw ServiceError('bad_params');
      }
      final found = await _searchApps([query], _enabledManagers());
      _found = found.results;
      return {'results': _found, 'github_unavailable': found.githubUnavailable};
    },
    'packages.install_plan': (params) async => _installPlan(params),
    'packages.install': (params) async {
      if (params['manager'] == 'local') {
        final plan = _localReviews['${params['package']}'];
        if (plan == null) throw ServiceError('not_found');
        try {
          installLocalAppImage(plan);
        } on FileSystemException catch (e) {
          throw ServiceError('local_install_failed', e.message);
        }
        await _listApps();
        return {'started': true, 'installed': true};
      }
      final plan = await _installPlan(params);
      _checkProposal('packages.install', params);
      final command = plan['argv'] as List<String>;
      if (desktop.terminal() == null) throw ServiceError('no_terminal');
      if (!await startDetached(command, session)) {
        throw ServiceError('no_terminal');
      }
      return {'started': true};
    },
    'apps.uninstall_plan': (params) async => _uninstallPlan(_app(params)),
    'apps.uninstall': (params) => _uninstall(_app(params), beforeChange: () => _checkProposal('apps.uninstall', params)),
    'apps.uninstall_all_plan': (params) async => _uninstallAllPlan(params),
    'shortcuts.state': (params) async => shortcuts.view(_app(params), params),
    'shortcuts.set': (params) async => shortcuts.assign(_app(params), params, beforeChange: () => _checkProposal('shortcuts.set', params)),
    'shortcuts.remove': (params) async =>
        shortcuts.remove(_app(params), params, beforeChange: () => _checkProposal('shortcuts.remove', params)),
    'shortcuts.disable': (params) async =>
        shortcuts.disable(_app(params), params, beforeChange: () => _checkProposal('shortcuts.disable', params)),
    'shortcuts.restore': (params) async =>
        shortcuts.restore(_app(params), params, beforeChange: () => _checkProposal('shortcuts.restore', params)),
    'shortcuts.sync': (params) async {
      if (params['proposal'] != null) throw ServiceError('bad_params');
      return shortcuts.sync();
    },
    'shortcuts.labels': (_) => shortcuts.labels(),
    'shortcuts.default_mods': (params) async {
      final mods = ShortcutService.mods(params['mods']);
      shortcuts.saveDefaultMods(mods.isEmpty ? defaultMods : mods);
      return {'default_mods': shortcuts.defaultMods()};
    },
    // The dock (Omarchy, Hyprland, KDE Plasma, COSMIC): settings, pinned apps, what it shows.
    'dock.state': (_) => _dockState(),
    'dock.set': (params) async {
      final key = _string(params, 'key');
      try {
        store.withLock(() {
          dock.set(key, params['value']);
          if (key == 'dock_enabled' || key == 'dock_autostart') {
            final d = dock.read();
            syncDockAutostart(
              enabled: d['dock_enabled'] == true && d['dock_autostart'] == true,
              executable: dockAutostartExecutable(session, executable),
              configHome: store.configHome,
            );
          }
        });
      } on ArgumentError {
        throw ServiceError('bad_params');
      }
      return _dockState();
    },
    'dock.reset': (_) async {
      store.withLock(() {
        dock.reset();
        syncDockAutostart(
          enabled: false,
          executable: dockAutostartExecutable(session, executable),
          configHome: store.configHome,
        );
      });
      return _dockState();
    },
    'dock.pin': (params) async {
      final id = _app(params)['desktop_id'] as String;
      final pinned = store.withLock(() {
        params['pinned'] == false ? dock.unpin(id) : dock.pin(id);
        return dock.pinned();
      });
      return {'pinned': pinned};
    },
    'dock.move': (params) async {
      final id = _string(params, 'id'), target = _string(params, 'target');
      final pinned = store.withLock(() {
        final ids = dock.pinned();
        if (!ids.contains(id) || !ids.contains(target)) {
          throw ServiceError('not_found');
        }
        dock.setPinned(
          movePinned(ids, id, target, after: params['after'] == true),
        );
        return dock.pinned();
      });
      return {'pinned': pinned};
    },
    'dock.items': (params) async {
      if (params['rescan'] == true || _listed.isEmpty) {
        _listed = [
          for (final a in (await _listApps())['apps'] as List)
            a as Map<String, dynamic>,
        ];
      }
      final clients = await _dockClients();
      final items = dockItems(_listed, dock.pinned(), clients, windowsOf: _dockMatch);
      final active = clients
          .where((c) => c['focusHistoryID'] == 0)
          .firstOrNull?['address'];
      return {
        'items': [
          for (final (app, windows, pinned) in items)
            {
              'key': app['key'],
              'desktop_id': app['desktop_id'],
              'name': app['name'],
              'icon_file': app['icon_file'],
              'actions': [
                for (final a in (app['actions'] as List? ?? const []).take(6))
                  if (a is Map) {'id': a['id'], 'name': a['name']},
              ],
              'pinned': pinned,
              'windows': [
                for (final w in windows)
                  if (_dockValid(w['address'])) w['address'],
              ],
              'new_window_action': hasNewWindowAction(app),
            },
        ],
        'active': _dockValid(active) ? active : null,
      };
    },
    // A click: not running, start it; running, its last window; already
    // focused, the next one. Only windows the compositor lists right now.
    'dock.activate': (params) async {
      final app = _app(params);
      final windows = [
        for (final w in _dockMatch(app, await _dockClients()))
          if (_dockValid(w['address'])) w,
      ];
      if (windows.isEmpty) return _launch(params, null);
      final active = windows.indexWhere((w) => w['focusHistoryID'] == 0);
      final target =
          windows[active >= 0 ? (active + 1) % windows.length : 0]['address']
              as String;
      final focused = switch (_toplevels) {
        final toplevels? => await toplevels.focus(target),
        null => await _hyprland.focus(target),
      };
      if (!focused) throw ServiceError('focus_failed');
      return {'focused': target};
    },
    'dock.close': (params) async {
      final app = _app(params);
      var closed = 0;
      for (final w in _dockMatch(app, await _dockClients())) {
        final address = w['address'];
        if (!_dockValid(address)) continue;
        final done = switch (_toplevels) {
          final toplevels? => await toplevels.closeWindow(address as String),
          null => await _hyprland.closeWindow(address as String),
        };
        if (done) closed++;
      }
      return {'closed': closed};
    },
    // The dock process (`maprisma-launcher --dock`): a running one re-reads its settings.
    'dock.start': (_) async {
      final (:available, :reason, windows: _) = _dockAvailability();
      if (!available || dock.read()['dock_enabled'] != true) {
        return {'started': false, 'reason': reason ?? 'off'};
      }
      return {
        'started': await startDetached([executable, '--dock'], session),
      };
    },
    // Omarchy's own dock on the same edge: turned off only on the user's
    // click in Settings › Dock (never by the app itself, never over MCP).
    'dock.omarchy_off': (_) async {
      final program = session.which('omarchy-dock');
      if (desktop is! OmarchyDesktop || program == null) {
        throw ServiceError('not_available');
      }
      final out = await readBoundedText(
        [program, 'visibility', 'off'],
        maxBytes: 16 * 1024,
        timeout: const Duration(seconds: 10),
        environment: session.environment,
        includeParentEnvironment: false,
      );
      if (out == null) throw ServiceError('failed');
      return _dockState();
    },
    'dock.open_manager': (_) async {
      if (!await startDetached([executable, '--toggle'], session)) {
        throw ServiceError('launch_failed');
      }
      return {'started': true};
    },
    'settings.get': (_) async => settings.read(),
    'settings.reset': (_) async => store.withLock(() {
      settings.reset();
      return settings.read();
    }),
    'settings.set': (params) async {
      try {
        final Map<String, dynamic> updated = store.withLock(() {
          settings.set(_string(params, 'key'), params['value']);
          return settings.read();
        });
        return updated;
      } on ArgumentError {
        throw ServiceError('bad_params');
      }
    },
  });

  final _proposals = <String, ({Set<String> actions, String target, String? source})>{};
  final _manageProposals = <String, List<Map<String, dynamic>>>{};

  String _proposal(Set<String> actions, String target, [String? source]) {
    final random = Random.secure();
    final id = List.generate(24, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    _proposals[id] = (actions: actions, target: target, source: source);
    return id;
  }

  Map<String, dynamic> _propose(Map<String, dynamic> result) {
    final r = Map<String, dynamic>.from(result);
    final action = switch (r['action']) {
      'install' => 'launcher.install',
      'remove' => 'launcher.remove',
      'hide' || 'unhide' || 'list_hidden' => 'launcher.hide',
      'shortcuts' || 'add_shortcut' || 'remove_shortcut' => 'launcher.shortcuts',
      'update' => 'launcher.update',
      'manage' => 'launcher.groups',
      _ => null,
    };
    if (action == 'launcher.install') {
      r['picks'] = [for (final raw in r['picks'] as List? ?? []) {
        ...Map<String, dynamic>.from(raw),
        'proposal': _proposal({action!}, '${raw['package']}', '${raw['manager']}'),
      }];
    } else if (action == 'launcher.groups') {
      final steps = [
        for (final s in r['steps'] as List? ?? const [])
          Map<String, dynamic>.from(s as Map),
      ];
      if (steps.isNotEmpty) {
        final id = _proposal({'launcher.groups'}, 'manage');
        _manageProposals[id] = steps;
        r['proposal'] = id;
      }
    } else if (action != null) {
      r['proposals'] = {for (final key in r['apps'] as List? ?? [])
        '$key': _proposal({action}, '$key')};
    }
    if (r['action'] == 'update' || r['action'] == 'update_system') {
      r['system_proposal'] = _proposal({'launcher.update_system'}, 'system');
    }
    return r;
  }

  String? _stepAction(String method, Map<String, dynamic> params) => switch (method) {
    'packages.install' => 'launcher.install',
    'apps.uninstall' => 'launcher.remove',
    'apps.hide' => 'launcher.hide',
    'ask.manage_apply' => 'launcher.groups',
    'shortcuts.set' || 'shortcuts.remove' || 'shortcuts.disable' || 'shortcuts.restore' => 'launcher.shortcuts',
    'updates.flatpak' || 'updates.appimage' || 'updates.appimage_restore' => 'launcher.update',
    'updates.system' => 'launcher.update_system',
    'term.start' => switch (params['action']) {
      'install' => 'launcher.install',
      'uninstall' || 'uninstall_all' => 'launcher.remove',
      'system' => 'launcher.update_system',
      _ => null,
    },
    _ => null,
  };

  List<({String id, String action, String target, String? source})> _steps(String method, Map<String, dynamic> params) {
    final action = _stepAction(method, params);
    if (action == null || !params.containsKey('proposal')) return [];
    final targets = params['action'] == 'uninstall_all'
        ? (params['_ask_targets'] as List? ?? params['keys'] as List? ?? []).map((e) => '$e').toList()
        : [
            action == 'launcher.install'
                ? '${params['package']}'
                : action == 'launcher.update_system'
                ? 'system'
                : action == 'launcher.groups'
                ? 'manage'
                : '${params['key']}',
          ];
    return [for (final target in targets) (
      id: params['proposal'] is Map ? '${(params['proposal'] as Map)[target]}' : '${params['proposal']}',
      action: action,
      target: target,
      source: action == 'launcher.install' ? '${params['manager']}' : null,
    )];
  }

  void _logSteps(String method, Map<String, dynamic> params, String result) {
    for (final step in _steps(method, params)) {
      appendAskAiLog(session, op: step.id, app: 'launcher', action: step.action,
          target: step.source == null ? step.target : '${step.target} (${step.source})', result: result);
    }
  }

  static bool _manageStepAllowed(Map<String, dynamic> requested, Map<String, dynamic> proposed) {
    if (requested['tool'] != proposed['tool']) return false;
    final reqArgs = requested['arguments'];
    final propArgs = proposed['arguments'];
    if (reqArgs is! Map || propArgs is! Map) return false;
    final tool = requested['tool'] as String;
    if (tool == 'launcher_groups_move_apps' ||
        tool == 'launcher_dock_pin' ||
        tool == 'launcher_groups_create') {
      // Allow the user in the review UI to uncheck individual apps, never add new ones.
      final propApps = (propArgs['apps'] as List? ?? const []).cast<String>().toSet();
      final reqApps = (reqArgs['apps'] as List? ?? const []);
      if (reqApps.any((a) => a is! String || !propApps.contains(a))) return false;
      if ((tool == 'launcher_groups_move_apps' || tool == 'launcher_dock_pin') &&
          reqApps.isEmpty) {
        return false;
      }
      final reqRest = Map<String, dynamic>.from(reqArgs)..remove('apps');
      final propRest = Map<String, dynamic>.from(propArgs)..remove('apps');
      return jsonEncode(reqRest) == jsonEncode(propRest);
    }
    return jsonEncode(reqArgs) == jsonEncode(propArgs);
  }

  void _checkProposal(String method, Map<String, dynamic> params) {
    for (final step in _steps(method, params)) {
      final p = _proposals[step.id];
      var ok = p != null &&
          p.actions.contains(step.action) &&
          p.target == step.target &&
          p.source == step.source &&
          askAiAllowed(session, step.action, source: step.source);
      if (ok && method == 'ask.manage_apply') {
        final proposedSteps = _manageProposals[step.id];
        final rawSteps = params['steps'];
        if (proposedSteps == null || rawSteps is! List || rawSteps.isEmpty) {
          ok = false;
        } else {
          // Each requested step must match a distinct proposed step (in order).
          var pi = 0;
          for (final rs in rawSteps) {
            if (rs is! Map) {
              ok = false;
              break;
            }
            final req = Map<String, dynamic>.from(rs);
            while (pi < proposedSteps.length && !_manageStepAllowed(req, proposedSteps[pi])) {
              pi++;
            }
            if (pi >= proposedSteps.length) {
              ok = false;
              break;
            }
            pi++;
          }
        }
      }
      if (!ok) {
        _logSteps(method, params, 'blocked');
        throw ServiceError('ask_ai_blocked', 'Switched off in Maprisma Settings › AI');
      }
    }
    if (params.containsKey('proposal') && _stepAction(method, params) == null && method == 'term.start') {
      throw ServiceError('ask_ai_blocked', 'Switched off in Maprisma Settings › AI');
    }
  }

  Future<Map<String, dynamic>> _applyManage(Map<String, dynamic> params) async {
    final rawSteps = params['steps'];
    if (rawSteps is! List || rawSteps.isEmpty || rawSteps.length > maxManageSteps) {
      throw ServiceError('bad_params');
    }
    final applied = <Map<String, dynamic>>[];
    for (final item in rawSteps) {
      if (item is! Map) throw ServiceError('bad_params');
      final tool = item['tool'];
      final rawArgs = item['arguments'];
      if (tool is! String || !askAiManageToolNames.contains(tool) || rawArgs is! Map) {
        throw ServiceError('bad_params');
      }
      final args = Map<String, dynamic>.from(rawArgs);
      if (tool == 'launcher_settings_set' && !askAiSafeSettings.contains(args['key'])) {
        throw ServiceError('bad_params');
      }
      try {
        final out = await callLauncherMcpTool(this, tool, args);
        applied.add({'tool': tool, 'result': out});
      } on FormatException catch (e) {
        throw ServiceError('bad_params', e.message);
      }
    }
    return {
      'applied': applied,
      'groups': _groupsView(_loadGroups()),
      'settings': settings.read(),
    };
  }

  Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)> _guardRoutes(
      Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)> routes) =>
    routes.map((method, route) => MapEntry(method, (rawParams) async {
      final params = Map<String, dynamic>.of(rawParams)..remove('_ask_targets');
      _checkProposal(method, params);
      try {
        final result = await route(params);
        if (_stepAction(method, params) != null) {
          _logSteps(method, params, method == 'term.start' || (result['started'] == true && result['installed'] != true) ? 'started' : 'done');
        }
        return result;
      } catch (e) {
        if (e is! ServiceError || e.code != 'ask_ai_blocked') _logSteps(method, params, 'failed');
        rethrow;
      }
    }));

  /// Whether the dock can run here (dock.dart's dockAvailability).
  ({bool available, String? reason, String? windows}) _dockAvailability() {
    final env = session.environment;
    return dockAvailability(
      desktop.name,
      hyprland: _hyprland.available,
      wayland: (env['WAYLAND_DISPLAY'] ?? '').isNotEmpty ||
          env['XDG_SESSION_TYPE'] == 'wayland',
      library: _layerShell(),
    );
  }

  /// The dock's windows: COSMIC's or KDE's toplevels in Hyprland's shape
  /// (ToplevelFocusOrder), else Hyprland's clients. Empty when there is no list now.
  Future<List<Map>> _dockClients() async {
    if (_toplevels case final windows?) {
      final list = await windows.clients();
      if (list == null) return const [];
      return _clients = _dockFocus.clients(list);
    }
    return _clients = dockClients(await _hyprland.clients());
  }

  List<Map> _dockMatch(Map app, List<Map> clients) => _toplevels != null
      ? dockToplevelWindowsOf(app, clients)
      : dockWindowsOf(app, clients);

  bool _dockValid(Object? address) => _toplevels != null
      ? ToplevelWindows.validId(address)
      : Hyprland.validAddress(address);

  /// The dock's settings, the edge it really uses (never the bar's), its
  /// sizes, the theme, and whether it can run here. Omarchy only: its bar's
  /// edge (shell.json) and its own dock on the same edge (`conflict`).
  Future<Map<String, dynamic>> _dockState() async {
    final values = dock.read();
    final omarchy = desktop is OmarchyDesktop;
    final bar = omarchy ? barPosition(session) : null;
    final edge = dockEdge(values, bar);
    final (band, item, room) = dockSizes(values);
    final (:available, :reason, :windows) = _dockAvailability();
    // The theme only where the dock can run (GNOME's look asks gsettings).
    final look = available ? await desktop.look() : const <String, dynamic>{};
    final theirs = omarchy ? omarchyDock(session) : null;
    return {
      'settings': values,
      'bar': bar,
      'edge': edge,
      'sizes': {
        'band': band,
        'item': item,
        'room': room,
        'grow': dockGrow(values),
      },
      'available': available,
      'reason': reason,
      'windows': windows,
      'omarchy_dock': ?theirs,
      'conflict': dockConflict(
        ourEnabled: values['dock_enabled'] == true,
        ourEdge: edge,
        omarchyDock: theirs,
      ),
      'look': look,
      'indicator_color': dockIndicatorColor(
        values,
        look['colors'] as Map? ?? const {},
      ),
      'corners': settings.read()['corners'],
      // The dock follows these files (the app's settings and icons, Omarchy's bar edge).
      'watch': [
        store.path('settings.json'),
        store.path('icons.json'),
        if (omarchy) omarchyShellJson(session),
      ],
    };
  }

  void _start() {
    if (_started) return;
    _started = true;
    try {
      imported = store.importOldConfig();
    } on Object {
      imported = {'error': true};
    }
  }

  static String _string(Map<String, dynamic> params, String key) {
    final value = params[key];
    if (value is! String || value.isEmpty || value.length > 4096) {
      throw ServiceError('bad_params');
    }
    return value;
  }

  Map<String, dynamic> _app(Map<String, dynamic> params) {
    final key = params['key'];
    final app = key is String ? _apps[key] : null;
    if (app == null) throw ServiceError('unknown_app');
    return app;
  }

  groups.GroupData loadGroupsData() => _loadGroups();

  groups.GroupData _loadGroups() {
    final data = store.readJson('groups.json');
    return groups.cleanPage(data is Map ? data['apps'] : null, desktop.origins);
  }

  void _saveGroups(groups.GroupData page) {
    final data = store.readJson('groups.json');
    store.writeJson('groups.json', {
      ...(data is Map ? data : const {}),
      'apps': page,
    });
  }

  Map<String, dynamic> _groupsView(groups.GroupData data) => {
    'groups': [
      for (final g in data['groups'] as List)
        {
          'id': g['id'],
          'name': g['name'],
          'builtin': groups.builtinNames.containsKey(g['id']),
          'new': g['new'] == true,
        },
    ],
    'collapsed': data['collapsed'],
    'origins': desktop.origins,
  };

  /// group_member_ids: the ids of a group's entries in the order they show.
  List<String> _memberIds(groups.GroupData data, String gid) {
    // All entries, hidden ones too: their places stay when they come back.
    final section = groups
        .sections(_list, data)
        .where((s) => s.$1 == gid)
        .firstOrNull;
    return [
      for (final a in section?.$2 ?? const <Map>[]) a['desktop_id'] as String,
    ];
  }

  Future<Map<String, dynamic>> _editGroups(
    dynamic Function(groups.GroupData) edit,
  ) async => store.withLock(() {
    final data = _loadGroups();
    Object? result;
    try {
      result = edit(data);
    } on groups.GroupError catch (e) {
      throw ServiceError('refused', e.message);
    }
    _saveGroups(data);
    return {..._groupsView(data), 'result': ?result};
  });

  Future<IconTheme> _iconTheme() async {
    final name = await desktop.iconTheme();
    if (_icons == null || name != _iconThemeName) {
      _icons = IconTheme(session, name);
      _iconThemeName = name;
    }
    return _icons!;
  }

  Future<Map<String, dynamic>> _listApps() async {
    _start();
    final apps = await scanApps(session);
    final icons = await _iconTheme();
    final hidden = loadHidden(store);
    final defaults = desktop.defaultDesktops();
    final data = _loadGroups();
    final chosen = _iconChoices.load();
    // Icons that colour themselves by stylesheet (Breeze) are shown from a
    // copy with the colours inlined: Flutter's SVG renderer ignores <style>.
    final palette = await desktop.themeColors();
    String? drawable(String? file) =>
        file == null ? null : drawableIcon(file, palette, session);
    final seen = cleanSeen(store.readJson('seen.json', cap: 512 * 1024));
    final installed = {
      for (final a in apps)
        if (a['installed_at'] case final num at) a['desktop_id'] as String: at,
    };
    if (noteSeen(
      seen,
      [for (final a in apps) a['desktop_id'] as String],
      'apps',
      installed: installed,
    )) {
      _saveSeen(seen);
    }
    _apps.clear();
    _list = apps;
    final out = <Map<String, dynamic>>[];
    for (final app in apps) {
      final key = appKey(app);
      _apps[key] = app;
      out.add({
        ...app,
        'key': key,
        // icons.apply: the icon chosen by hand, else the entry's own.
        'icon_file': drawable(
          _chosenIcon(chosen[app['desktop_id']], icons) ??
              icons.lookup(app['icon'] as String? ?? '') ??
              icons.lookup('application-x-executable'),
        ),
        'icon_chosen': chosen.containsKey(app['desktop_id']),
        'hidden': hidden.contains(app['desktop_id']),
        'group': groups.groupOf(app, data),
        'origin': desktop.origin(app, defaults),
        'roles': desktop.defaultRoles(app),
        'new': isNewApp(seen, app['desktop_id'] as String),
        'uninstall': uninstallPlan(app, session)?.$1,
      });
    }
    return {'apps': out, 'icon_theme': _iconThemeName, ..._groupsView(data)};
  }

  /// The sections of the groups or origin view for the entries shown (in
  /// list order, given by key): [{id, keys}], empty ones included.
  Future<Map<String, dynamic>> _sections(Map<String, dynamic> params) async {
    final view = params['view'];
    final keys = params['keys'];
    if ((view != 'groups' && view != 'origin') || keys is! List) {
      throw ServiceError('bad_params');
    }
    final entries = [
      for (final k in keys)
        if (k is String && _apps[k] != null) _apps[k]!,
    ];
    final data = _loadGroups();
    final defaults = desktop.defaultDesktops();
    final running = params['running'] == true
        ? (Map app) => inRunningCard(appKey(app), _running, _runStates)
        : null;
    final sections = view == 'groups'
        ? groups.sections(entries, data, isRunning: running)
        : groups.originSections(
            entries,
            desktop.origins,
            (app) => desktop.origin(app, defaults),
            isRunning: running,
          );
    return {
      'sections': [
        for (final (id, members) in sections)
          {
            'id': id,
            'keys': [for (final a in members) appKey(a)],
          },
      ],
      ..._groupsView(data),
    };
  }

  /// Both manual search and Ask AI use the same real sources. A failed public
  /// lookup must not erase package results or masquerade as "no matches".
  Future<({List<Found> results, bool githubUnavailable})> _searchApps(
    List<String> queries,
    List<String> managers, {bool ask = false}
  ) async {
    final results = <Found>[
      for (final f in (ask && readAskAiRules(session).folders['downloads'] == false ? <Found>[] : await downloadedAppImages(session)))
        if (queries.any(
          (q) =>
              q.toLowerCase().contains('${f['name']}'.toLowerCase()) ||
              '${f['package']}'.toLowerCase().contains(q.toLowerCase()),
        ))
          f,
    ];
    var githubUnavailable = false;
    void add(Iterable<Found> found) {
      for (final f in found) {
        if (!results.any(
          (r) => r['manager'] == f['manager'] && r['package'] == f['package'],
        )) {
          results.add(f);
        }
      }
    }

    for (final query in queries) {
      add(await _managers.search(query, managers));
    }
    if (_githubOn) {
      for (final query in queries.take(2)) {
        try {
          add(await githubReleases.search(query));
        } on Object {
          githubUnavailable = true;
          break;
        }
      }
    }
    return (results: rankFound(results, queries), githubUnavailable: githubUnavailable);
  }

  /// Settings › App sources › GitHub (on by default).
  bool get _githubOn => settings.read()['github_source'] != false;

  /// Web discovery (shared setting on, a web-only helper): the helper may only
  /// name official GitHub repositories and the page it found them on; the
  /// core looks up their latest stable release itself. No web-supplied
  /// command or download link is ever used.
  Future<Map<String, dynamic>> _webDiscovery(
    String command,
    String request,
    String? language,
  ) async {
    Map<String, dynamic> discovery;
    try {
      discovery = checkWebAsk(
        firstJson(
          await _ask.run(
            command,
            webAskPrompt(request, language: language),
            web: true,
          ),
        ),
      );
    } on Object catch (e) {
      throw ServiceError('helper_failed', '$e');
    }
    _found = [];
    final sources = discovery['found'] as List<Map<String, dynamic>>;
    try {
      for (final hit in sources) {
        List<Found> found;
        try {
          found = await githubReleases.search(hit['repository'] as String);
        } on GithubLookupFailure catch (e) {
          if (e.status == 404) continue; // Not a repository: ignored.
          rethrow;
        }
        for (final f in found) {
          if (!_found.any((x) => x['package'] == f['package'])) {
            _found.add({...f, 'web_site': ?hit['site']});
          }
        }
      }
    } on Object {
      _found = [];
      throw ServiceError('github_failed');
    }
    return {
      'action': 'install',
      'source': 'github',
      'web': true,
      'summary': discovery['summary'],
      'picks': _found,
      'installed': <String>[],
      'queries': [for (final hit in sources) hit['repository']],
      'web_found': [
        for (final f in _found)
          {'site': ?f['web_site'], 'repository': f['package']},
      ],
    };
  }

  Map<String, String> _knownHelperNames() => {
    for (final h in helpers) h.command: h.name,
  };

  /// Ask AI's helpers, the shared choice (`choice`: "auto" or an id; before
  /// the shared file exists, the Launcher's former `ask_helper`) and the
  /// helper it means now (`chosen`, null when none is installed or when the
  /// chosen helper is unavailable, in which case `missing` names it).
  Future<Map<String, dynamic>> _askHelpers() async {
    final states = await helperStates(session, piOnline: await _piOnlineNow());
    final choice = readAiChoice(session, legacy: settings.raw()['ask_helper']);
    final chosen = resolveAiChoice(choice, states);
    final missing = unavailableAiChoice(
      choice,
      states,
      knownNames: _knownHelperNames(),
    );
    return {
      'helpers': states,
      'choice': choice,
      'chosen': chosen,
      'missing': ?missing,
      // Web discovery: on in Maprisma Settings › AI, and only for helpers with
      // a web-only mode (webSearchHelpers).
      'web_search': readAiWebSearch(session),
      'web_helpers': webSearchHelpers.toList(),
      'shared_file': p.join(aiSettingsDir(session), aiSettingsName),
    };
  }

  /// Ask AI: one click, at most two answers, never a retry. The helper only
  /// sees facts; every name it returns is checked here.
  Future<Map<String, dynamic>> _askRun(Map<String, dynamic> params) async {
    final request = _string(params, 'request').trim();
    if (request.length > 2000) throw ServiceError('bad_params');
    // An explicit GitHub request works without a helper too.
    final command = params['helper'] is String
        ? params['helper'] as String
        : '';
    final piOnline = await _piOnlineNow();
    final states = await helperStates(session, piOnline: piOnline);
    final state = states.where((h) => h['command'] == command).firstOrNull;
    final language = params['language'] is String
        ? params['language'] as String
        : null;
    // Preserve an explicit GitHub source instead of substituting unrelated packages.
    final github = githubQuery(request);
    if (github != null && !_githubOn) throw ServiceError('github_off');
    if (github != null) {
      try {
        // A helper may correct spelling, but only nearby names survive the
        // shared lexical check. Search results, never the helper, supply repos.
        var suggestions = <String>[];
        if (state != null && state['installed'] == true) {
          try {
            final text = await _ask.run(
              command,
              askPrompt(
                request: request,
                installed: const [],
                managers: const ['github'],
              ),
              piOnline: piOnline,
            );
            final checked = checkAsk(firstJson(text), const {});
            suggestions = (checked['queries'] as List? ?? const [])
                .cast<String>();
          } on Object {
            // An optional spelling hint must not prevent the search.
          }
        }
        _found = await githubReleases.search(github, suggestions: suggestions);
      } on Object {
        _found = [];
        throw ServiceError('github_failed');
      }
      return {
        'action': 'install',
        'summary': '',
        'picks': _found,
        'installed': <String>[],
        'queries': [github],
        'source': 'github',
      };
    }
    if (state == null || state['installed'] != true) {
      final target = command.isNotEmpty
          ? command
          : readAiChoice(session, legacy: settings.raw()['ask_helper']);
      final missing = unavailableAiChoice(
        target,
        states,
        knownNames: _knownHelperNames(),
      );
      throw ServiceError(
        'no_helper',
        missing != null
            ? '$missing is not available. Start it or choose another helper in Maprisma Settings.'
            : null,
      );
    }
    final answer = params['answer'] is String
        ? (params['answer'] as String)
        : null;
    // Web discovery is a shared setting (Maprisma Settings › AI), never a
    // per-question switch, and needs a helper with a web-only mode.
    final web = !readAiWebSearch(session)
        ? 'off'
        : webSearchHelpers.contains(command)
        ? 'on'
        : 'unsupported';
    // A named website goes to the web straight away (no package guesses).
    if (web == 'on' && answer == null && namesWebsite(request)) {
      return _webDiscovery(command, request, language);
    }
    if (_apps.isEmpty) await _listApps();
    // An Ask AI request must see updates even if the background check is still running.
    if (RegExp(
      r'update|upgrade|newer version|aktualisier',
      caseSensitive: false,
    ).hasMatch(request)) {
      await _checkUpdates().timeout(
        const Duration(seconds: 15),
        onTimeout: _updatesView,
      );
    }
    // Short ids keep the prompt small; they map back to the keys here.
    final keys = _apps.keys.toList();
    final ids = {for (var i = 0; i < keys.length; i++) 'a$i': keys[i]};
    final hidden = loadHidden(store);
    final groupData = _loadGroups();
    final pinnedSet = dock.pinned().toSet();
    final defaults = desktop.defaultDesktops();
    final availableFlatpaks = _updatesView()['flatpaks'] as Map;
    // The keys that open each app now (any source), so "remove Super + B" finds its app.
    final keysNow = await shortcuts.allLabels(_apps);
    List<Map> facts(Iterable<String> only) => [
      for (final e in ids.entries)
        if (only.isEmpty || only.contains(e.key))
          if (_apps[e.value] case final app?)
            {
              'id': e.key,
              'name': app['name'],
              'description': '${app['description'] ?? ''}'.length > 80
                  ? '${app['description']}'.substring(0, 80)
                  : app['description'],
              'origin': desktop.origin(app, defaults),
              'group': groups.groupOf(app, groupData),
              if (pinnedSet.contains(app['desktop_id'])) 'pinned': true,
              if ((_updates['apps'] as Map).containsKey(app['desktop_path']) ||
                  (_updates['appimages'] as Map).containsKey(e.value) ||
                  availableFlatpaks.containsKey(e.value))
                'update': true,
              if ((_updates['appimage_unknown'] as Map).containsKey(e.value))
                'update_status': 'unknown',
              if (uninstallPlan(app, session) case (
                final kind,
                _,
              ) when kind != 'webapp')
                'removable': true,
              // Hidden apps too (marked), so they can be listed and unhidden.
              if (hidden.contains(app['desktop_id'])) 'hidden': true,
              'shortcuts': ?keysNow[e.value],
            },
    ];
    final promptGroups = <Map>[
      for (final g in groupData['groups'] as List)
        {
          'id': g['id'],
          'name': groups.displayName(g['id'] as String, groupData),
          if (groups.builtinNames.containsKey(g['id'])) 'builtin': true,
        },
      {'id': groups.other, 'name': 'Other', 'builtin': true},
    ];
    final managers = _enabledManagers();
    final downloaded = readAskAiRules(session).folders['downloads'] == false ? <Found>[] : await downloadedAppImages(session);
    String text;
    try {
      text = await _ask.run(
        piOnline: piOnline,
        command,
        askPrompt(
          request: request,
          answer: answer,
          installed: facts(const []),
          groups: promptGroups,
          downloaded: [
            for (final f in downloaded)
              {
                'manager': 'local',
                'package': f['package'],
                'name': f['name'],
                'size': f['size'],
              },
          ],
          managers: [...managers, if (_githubOn) 'github'],
          language: language,
        ),
      );
    } on Object catch (e) {
      throw ServiceError('helper_failed', '$e');
    }
    final first = checkAsk(firstJson(text), ids.keys.toSet());
    List<String> toKeys(Object? list) => [
      for (final id in (list as List? ?? const [])) ?ids[id],
    ];
    switch (first['action']) {
      case 'search':
        final queries = (first['queries'] as List).cast<String>();
        // Keep a short literal search as well as the helper's interpretation:
        // a partial or misspelled app name must not disappear from discovery.
        final literal =
            RegExp(r'^[\w .+-]{1,40}$').hasMatch(request) &&
            request.split(RegExp(r'\s+')).length <= 3;
        final combined = await _searchApps([
          ...{if (literal) request, ...queries},
        ], managers, ask: true);
        // Best name matches first (the helper's queries name the app; a broad
        // one like "code" must not push the app itself out of the list), and
        // within the same match official repositories before the AUR
        // (Antigravity's review, 6b). Downloaded AppImages stay in front.
        final ranked = rankFound(
          combined.results.where((f) => f['manager'] != 'local').toList(),
          [...{if (literal) request, ...queries}],
          aurLast: true,
        );
        final merged = [...downloaded, ...ranked];
        final found = merged.take(maxSearchResults).toList();
        _found = found;
        final already = first['installed'] as List;
        if (found.isEmpty) {
          // Nothing in the packages or on GitHub: the web, when it is on.
          if (web == 'on' && _githubOn && !combined.githubUnavailable) {
            return {
              ...await _webDiscovery(command, request, language),
              'installed': toKeys(already),
            };
          }
          return {
            'action': 'install',
            'summary': '',
            'picks': [],
            'installed': toKeys(already),
            'queries': first['queries'],
            'github_unavailable': combined.githubUnavailable,
            'web_search': web,
          };
        }
        String second;
        try {
          second = await _ask.run(
            piOnline: piOnline,
            command,
            picksPrompt(
              request: request,
              answer: answer,
              found: [
                for (final f in found)
                  {
                    'manager': f['manager'],
                    'package': f['package'],
                    'version': f['version'],
                    'description': '${f['description'] ?? ''}'.length > 120
                        ? '${f['description']}'.substring(0, 120)
                        : f['description'],
                    if (f['manager'] == 'local') ...{
                      'name': f['name'],
                      'size': f['size'],
                      'installable': true,
                    },
                    if (f['manager'] == 'github')
                      'installable': f['installable'],
                    if (f['aur'] == true) 'aur': true,
                    if (f['installed'] == true) 'installed': true,
                  },
              ],
              installed: facts(already.cast<String>()),
              language: language,
            ),
          );
        } on Object catch (e) {
          throw ServiceError('helper_failed', '$e');
        }
        final picks = checkPicks(firstJson(second), found, ids.keys.toSet());
        return {
          'action': 'install',
          'summary': picks['summary'],
          'picks': picks['picks'],
          'installed': toKeys(
            {...already, ...picks['installed'] as List}.toList(),
          ),
          'queries': first['queries'],
          'github_unavailable': combined.githubUnavailable,
        };
      case 'manage':
        return _prepareManagePlan(
          first,
          toKeys,
          groupData,
          pinnedSet,
        );
      case 'remove' || 'update' || 'explain':
        return {...first, 'apps': toKeys(first['apps'])};
      // Hide only what shows, unhide only what is hidden; each still needs the user's click.
      case 'hide':
        return {
          ...first,
          'apps': [
            for (final k in toKeys(first['apps']))
              if (!hidden.contains(_apps[k]?['desktop_id'])) k,
          ],
        };
      case 'unhide':
        return {
          ...first,
          'apps': [
            for (final k in toKeys(first['apps']))
              if (hidden.contains(_apps[k]?['desktop_id'])) k,
          ],
        };
      // Shortcuts: the GUI shows the shortcut card per app; every change is the user's click there.
      case 'shortcuts':
        final apps = toKeys(first['apps']);
        String name(String k) => '${_apps[k]?['name']}'.toLowerCase();
        // None named: every app with a shortcut, by name.
        return {
          'action': 'shortcuts',
          'apps': apps.isNotEmpty
              ? apps
              : ([...keysNow.keys]..sort((a, b) => name(a).compareTo(name(b)))),
        };
      case 'remove_shortcut' || 'add_shortcut':
        return {...first, 'apps': toKeys(first['apps'])};
      case 'list_hidden':
        // The core knows: no ids from the helper needed.
        return {
          'action': 'list_hidden',
          'apps': [
            for (final e in _apps.entries)
              if (hidden.contains(e.value['desktop_id'])) e.key,
          ],
        };
      default:
        return first;
    }
  }

  /// Turn a checked Ask AI `manage` answer into validated MCP tool steps with
  /// display metadata (resolved group names, app keys, no-op filtering).
  Map<String, dynamic> _prepareManagePlan(
    Map<String, dynamic> first,
    List<String> Function(Object?) toKeys,
    groups.GroupData groupData,
    Set<String> pinnedSet,
  ) {
    final steps = <Map<String, dynamic>>[];
    final virtualGroups = <String, String>{}; // lower -> clean display name
    var skippedNoops = 0;

    for (final raw in first['steps'] as List? ?? const []) {
      if (raw is! Map) continue;
      final tool = raw['tool'] as String;
      final args = Map<String, dynamic>.from(raw['arguments'] as Map);
      switch (tool) {
        case 'launcher_groups_create':
          final name = groups.cleanName(args['name']);
          if (name.isEmpty) continue;
          final appKeys = toKeys(args['apps']);
          final existing = resolveGroupRef(name, groupData);
          if (existing != null) {
            // Group already exists: if apps were given, convert to a move into it.
            final toMove = [
              for (final k in appKeys)
                if (_apps[k] != null && groups.groupOf(_apps[k]!, groupData) != existing) k,
            ];
            if (toMove.isNotEmpty) {
              steps.add({
                'tool': 'launcher_groups_move_apps',
                'arguments': {'apps': toMove, 'group': existing},
                'group_name': groups.displayName(existing, groupData),
              });
            } else if (appKeys.isNotEmpty) {
              skippedNoops++;
            }
            continue;
          }
          if (groups.nameTaken(groupData, name, null) ||
              virtualGroups.containsKey(name.toLowerCase())) {
            continue;
          }
          virtualGroups[name.toLowerCase()] = name;
          steps.add({
            'tool': tool,
            'arguments': {'name': name, if (appKeys.isNotEmpty) 'apps': appKeys},
            'group_name': name,
          });

        case 'launcher_groups_rename':
          final gid = resolveGroupRef('${args['group']}', groupData);
          final newName = groups.cleanName(args['name']);
          if (gid == null || gid == groups.other || newName.isEmpty) continue;
          final oldName = groups.displayName(gid, groupData);
          if (oldName == newName) {
            skippedNoops++;
            continue;
          }
          if (groups.nameTaken(groupData, newName, gid)) continue;
          steps.add({
            'tool': tool,
            'arguments': {'group': gid, 'name': newName},
            'old_name': oldName,
            'group_name': newName,
          });

        case 'launcher_groups_delete':
          final gid = resolveGroupRef('${args['group']}', groupData);
          if (gid == null || gid == groups.other) continue;
          steps.add({
            'tool': tool,
            'arguments': {'group': gid},
            'group_name': groups.displayName(gid, groupData),
          });

        case 'launcher_groups_move_apps':
          final appKeys = toKeys(args['apps']);
          if (appKeys.isEmpty) continue;
          final groupRef = '${args['group']}';
          final existing = resolveGroupRef(groupRef, groupData);
          if (existing != null) {
            final toMove = [
              for (final k in appKeys)
                if (_apps[k] != null && groups.groupOf(_apps[k]!, groupData) != existing) k,
            ];
            if (toMove.isEmpty) {
              skippedNoops++;
              continue;
            }
            steps.add({
              'tool': tool,
              'arguments': {'apps': toMove, 'group': existing},
              'group_name': groups.displayName(existing, groupData),
            });
          } else if (virtualGroups.containsKey(groupRef.trim().toLowerCase())) {
            final vName = virtualGroups[groupRef.trim().toLowerCase()]!;
            steps.add({
              'tool': tool,
              'arguments': {'apps': appKeys, 'group': vName},
              'group_name': vName,
            });
          } else {
            final cleaned = groups.cleanName(groupRef);
            if (cleaned.isEmpty || groups.nameTaken(groupData, cleaned, null)) continue;
            virtualGroups[cleaned.toLowerCase()] = cleaned;
            steps.add({
              'tool': tool,
              'arguments': {'apps': appKeys, 'group': cleaned, 'create': true},
              'group_name': cleaned,
              'creates_group': true,
            });
          }

        case 'launcher_groups_reorder':
          final gid = resolveGroupRef('${args['group']}', groupData);
          if (gid == null || gid == groups.other) continue;
          if (args['target'] case final String targetRef) {
            final tid = resolveGroupRef(targetRef, groupData);
            if (tid == null || tid == groups.other || tid == gid) continue;
            final after = args['after'] == true;
            steps.add({
              'tool': tool,
              'arguments': {'group': gid, 'target': tid, 'after': after},
              'group_name': groups.displayName(gid, groupData),
              'target_name': groups.displayName(tid, groupData),
            });
          } else if (args['delta'] == -1 || args['delta'] == 1) {
            steps.add({
              'tool': tool,
              'arguments': {'group': gid, 'delta': args['delta']},
              'group_name': groups.displayName(gid, groupData),
            });
          }

        case 'launcher_groups_toggle':
          final gid = resolveGroupRef('${args['group']}', groupData);
          if (gid == null) continue;
          steps.add({
            'tool': tool,
            'arguments': {'group': gid},
            'group_name': groups.displayName(gid, groupData),
          });

        case 'launcher_dock_pin':
          final pinned = args['pinned'] == true;
          final appKeys = [
            for (final k in toKeys(args['apps']))
              if (_apps[k] != null &&
                  pinnedSet.contains(_apps[k]!['desktop_id']) != pinned)
                k,
          ];
          if (appKeys.isEmpty) {
            skippedNoops++;
            continue;
          }
          steps.add({
            'tool': tool,
            'arguments': {'apps': appKeys, 'pinned': pinned},
          });

        case 'launcher_settings_set':
          final key = args['key'] as String;
          if (!askAiSafeSettings.contains(key)) continue;
          steps.add({
            'tool': tool,
            'arguments': {'key': key, 'value': args['value']},
          });
      }
    }
    return {
      'action': 'manage',
      'summary': first['summary'] ?? '',
      'steps': steps,
      if (steps.isEmpty && skippedNoops > 0) 'already_done': true,
    };
  }

  /// A chosen icon's file: ours (when still there) or the theme's.
  static String? _chosenIcon(String? chosen, IconTheme icons) {
    if (chosen == null) return null;
    if (chosen.startsWith('/')) {
      return File(chosen).existsSync() ? chosen : null;
    }
    return icons.lookup(chosen);
  }

  static String? _color(Map<String, dynamic> params) {
    final c = params['color'];
    return c is String && RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(c) ? c : null;
  }

  Map<String, dynamic> _plugin(Map<String, dynamic> params) {
    final plugin = _pluginList[params['plugin_id']];
    if (plugin == null) throw ServiceError('unknown_plugin');
    return plugin;
  }

  /// How a normal start runs the app (for Hyprland's exec with a rule):
  /// uwsm-app with the desktop file on Omarchy, else the entry's own argv.
  List<String> _startArgv(Map app) {
    if (app['argv'] case final List argv when argv.isNotEmpty) {
      return [for (final a in argv) '$a'];
    }
    final path = app['desktop_path'] as String? ?? '';
    final uwsm = session.which('uwsm-app');
    if (path.isNotEmpty && uwsm != null) return [uwsm, '--', path];
    final command = path.isEmpty ? null : desktopCommand(path, session);
    if (command == null) throw ServiceError('launch_failed');
    return command.argv;
  }

  List<String> _enabledManagers() =>
      (settings.read()['package_managers'] as List?)?.cast<String>() ??
      _managers.defaults();

  Map<String, dynamic> _managersView() {
    final there = _managers.installed();
    final enabled = _enabledManagers();
    return {
      'managers': [
        for (final (id, label, _) in managerKinds)
          if (there[id] case final program?)
            {
              'id': id,
              'label': label,
              'program': p.basename(program),
              'enabled': enabled.contains(id),
            },
        // Not a program: public GitHub releases (checksummed AppImages).
        {'id': 'github', 'label': 'GitHub', 'program': '', 'enabled': _githubOn},
      ],
    };
  }

  /// What an install will run: only a package the last search found, of an
  /// enabled manager; the exact command line is shown before it runs.
  Future<Map<String, dynamic>> _installPlan(Map<String, dynamic> params) async {
    final manager = _string(params, 'manager'),
        package = _string(params, 'package');
    final found = _found
        .where((f) => f['manager'] == manager && f['package'] == package)
        .firstOrNull;
    if (found == null ||
        (manager == 'github' && !_githubOn) ||
        (manager != 'github' &&
            manager != 'local' &&
            !_enabledManagers().contains(manager))) {
      throw ServiceError('not_found');
    }
    if (manager == 'local') {
      final plan = localInstallPlan(session, found);
      _localReviews[package] = plan;
      return plan;
    }
    // The app's own terminal needs no outside one; packages.install does.
    final terminal = desktop.terminal();
    final argv = manager == 'github'
        ? githubInstall(session, found, terminal ?? const [])
        : _managers.installCommand(manager, found, terminal ?? const []);
    if (argv == null) throw ServiceError('not_found');
    return {
      'manager': manager,
      'package': package,
      'argv': argv,
      // Shown to the user: the line the terminal runs, with the package in it.
      'command': manager == 'github'
          ? argv.sublist(argv.indexOf('-c') + 1).join('\n')
          : _shownCommand(argv),
      if (manager == 'github') 'github': true,
      'aur': manager == 'aur',
    };
  }

  static String _shownCommand(List<String> argv) {
    final i = argv.indexOf('-c');
    if (i < 0 || i + 1 >= argv.length) return argv.join(' ');
    var line = argv[i + 1].split(';').first;
    final args = argv.sublist(i + 3);
    for (var n = 0; n < args.length; n++) {
      line = line.replaceAll('"\$${n + 1}"', args[n]);
    }
    return line;
  }

  PtySession _term(Map<String, dynamic> params) =>
      _terms['${params['id']}'] ?? (throw ServiceError('not_found'));

  /// A terminal line without the outside terminal's "Press Enter" at the end.
  static List<String> _bare(List<String> argv) => [
    for (final a in argv)
      a.replaceAll("; echo; read -r -p 'Press Enter to close. ' _", ''),
  ];

  /// What the app's terminal runs for an action, and the line it shows.
  Future<(List<String>, String)> _termCommand(
    Map<String, dynamic> params,
  ) async {
    switch (params['action']) {
      case 'install':
        final manager = _string(params, 'manager'),
            package = _string(params, 'package');
        final found = _found
            .where((f) => f['manager'] == manager && f['package'] == package)
            .firstOrNull;
        if (found == null ||
            (manager != 'github' &&
                manager != 'local' &&
                !_enabledManagers().contains(manager))) {
          throw ServiceError('not_found');
        }
        final argv = manager == 'github'
            ? githubInstall(session, found, const [])
            : _managers.installCommand(manager, found, const []);
        if (argv == null) throw ServiceError('not_found');
        return (
          _bare(argv),
          manager == 'github'
              ? '${found['repository']} → ${found['asset']}'
              : _shownCommand(argv),
        );
      case 'uninstall':
        final app = _app(params);
        final plan = await _uninstallPlan(app);
        final what = plan['what'] as String?;
        if (what == null) throw ServiceError('cannot_uninstall');
        List<String>? argv;
        if (plan['kind'] == 'package') {
          argv = _managers.removeCommand(
            plan['manager'] as String,
            what,
            const [],
          );
        } else if (plan['kind'] == 'omarchy' &&
            plan['how'] == 'package' &&
            validPackage(what)) {
          // omarchy-remove-launcher-entry runs this in its own terminal.
          argv = ['sh', '-c', 'sudo pacman -Rns -- "\$1"', 'uninstall', what];
        } else if (plan['kind'] == 'omarchy' &&
            plan['how'] == 'flatpak' &&
            validPackage(what)) {
          argv = ['sh', '-c', 'flatpak uninstall -- "\$1"', 'uninstall', what];
        }
        // Other kinds (trash, web apps, a Flatpak alone) need no terminal.
        if (argv == null) throw ServiceError('not_terminal');
        return (_bare(argv), _shownCommand(argv));
      case 'uninstall_all':
        // The packages of the apps' combined plan, of one manager, each once;
        // never those other installed packages still need.
        final manager = _string(params, 'manager');
        final plan = await _uninstallAllPlan(params);
        final group = (plan['packages'] as List)
            .cast<Map>()
            .where((g) => g['manager'] == manager)
            .firstOrNull;
        if (group == null) throw ServiceError('not_terminal');
        params['_ask_targets'] = [for (final app in group['apps'] as List) app['key']];
        final argv = _managers.removeManyCommand(
          manager,
          (group['what'] as List).cast<String>(),
          const [],
        );
        if (argv == null) throw ServiceError('not_terminal');
        return (_bare(argv), _shownCommand(argv));
      case 'system':
        final argv = desktop.systemUpdateInner();
        if (argv == null) throw ServiceError('not_terminal');
        return (
          argv,
          argv.length == 3 && argv[1] == '-c'
              ? argv[2]
              : argv.map(p.basename).join(' '),
        );
      default:
        throw ServiceError('bad_params');
    }
  }

  /// details.uninstall_plan, extended: the owning package of any system
  /// manager (pacman, apt, dnf, zypper), Snap apps, and warnings for default
  /// apps and Omarchy's own packages.
  Future<Map<String, dynamic>> _uninstallPlan(Map app) async {
    final plan = uninstallPlan(app, session);
    final desktopPath = app['desktop_path'] as String? ?? '';
    final roles = defaultRoles(app, session);
    final warnings = [if (roles.isNotEmpty) 'default'];
    if (plan == null) return {'kind': null};
    // Omarchy: its own omarchy-remove-launcher-entry decides how (as the old
    // App Manager did), also for Omarchy's web apps and TUIs. Browser-made web
    // apps stay the browser's.
    final remover = session.which('omarchy-remove-launcher-entry');
    if (desktop is OmarchyDesktop &&
        remover != null &&
        desktopPath.isNotEmpty &&
        plan.$1 != 'webapp') {
      final how = await _omarchyRemoval(app);
      if (how != null) {
        if (how.$1 == 'package' &&
            (desktop as OmarchyDesktop).basePackages.contains(how.$2)) {
          warnings.add('omarchy');
        }
        return {
          'kind': 'omarchy',
          'how': how.$1,
          'what': how.$2,
          'warnings': warnings,
          if (how.$1 == 'package')
            'needed_by': await _managers.neededBy('pacman', how.$2),
        };
      }
    }
    if (plan.$1 == 'package') {
      if (app['sandboxed'] == true && desktopPath.contains('/snapd/')) {
        final name = p.basename(desktopPath).split('_').first;
        return {
          'kind': 'package',
          'manager': 'snap',
          'what': name,
          'warnings': warnings,
        };
      }
      final owner = await _managers.ownerOf(desktopPath);
      if (owner == null) return {'kind': null};
      if (desktop is OmarchyDesktop &&
          (desktop as OmarchyDesktop).basePackages.contains(owner.$2)) {
        warnings.add('omarchy');
      }
      return {
        'kind': 'package',
        'manager': owner.$1,
        'what': owner.$2,
        'warnings': warnings,
        'needed_by': await _managers.neededBy(owner.$1, owner.$2),
      };
    }
    return {'kind': plan.$1, 'what': plan.$2, 'warnings': warnings};
  }

  /// The plans of several apps (`keys`) at once, for "Uninstall all":
  /// system packages by manager, each once, with the apps they bring down;
  /// `blocked`: packages others still need (pacman would refuse them, and the
  /// whole line with them); `others`: removed one by one without a terminal;
  /// `skipped`: web apps and apps nothing can remove.
  Future<Map<String, dynamic>> _uninstallAllPlan(
    Map<String, dynamic> params,
  ) async {
    final keys = params['keys'];
    if (keys is! List || keys.isEmpty || keys.length > 500) {
      throw ServiceError('bad_params');
    }
    final byPackage = <(String, String), List<Map>>{};
    final needs = <(String, String), List<String>>{};
    final warned = <(String, String)>{};
    final others = <Map<String, dynamic>>[];
    final skipped = <Map<String, dynamic>>[];
    for (final key in keys.toSet()) {
      final app = key is String ? _apps[key] : null;
      if (app == null) continue;
      final plan = await _uninstallPlan(app);
      final kind = plan['kind'];
      final what = plan['what'] as String?;
      final entry = {'key': key, 'name': app['name']};
      final (String, String)? package = switch (kind) {
        'package' => (plan['manager'] as String, what!),
        'omarchy' when plan['how'] == 'package' => ('pacman', what!),
        _ => null,
      };
      if (package != null) {
        byPackage.putIfAbsent(package, () => []).add(entry);
        needs[package] = (plan['needed_by'] as List? ?? const []).cast();
        if ((plan['warnings'] as List? ?? const []).contains('omarchy')) {
          warned.add(package);
        }
      } else if (kind == null || kind == 'webapp') {
        skipped.add({...entry, 'kind': kind, 'what': what});
      } else {
        others.add({...entry, 'kind': kind, 'how': plan['how'], 'what': what});
      }
    }
    // A package stays removable when all that need it go too; one that cannot
    // go keeps those it needs, so repeat until nothing changes.
    final going = byPackage.keys.toSet();
    final blocked = <(String, String), List<String>>{};
    for (var changed = true; changed;) {
      changed = false;
      for (final package in going.toList()) {
        final names = {
          for (final g in going)
            if (g.$1 == package.$1) g.$2,
        };
        final rest = needs[package]!.where((n) => !names.contains(n)).toList();
        if (rest.isNotEmpty) {
          blocked[package] = rest;
          going.remove(package);
          changed = true;
        }
      }
    }
    List<Map> appsOf(Iterable<(String, String)> packages) => [
      for (final p in packages) ...byPackage[p]!,
    ];
    final managers = {for (final g in going) g.$1};
    return {
      'packages': [
        for (final m in managers)
          {
            'manager': m,
            'what': [
              for (final g in going)
                if (g.$1 == m) g.$2,
            ],
            'apps': appsOf(going.where((g) => g.$1 == m)),
            'omarchy': [
              for (final g in going)
                if (g.$1 == m && warned.contains(g)) g.$2,
            ],
          },
      ],
      'blocked': [
        for (final e in blocked.entries)
          {
            'manager': e.key.$1,
            'what': e.key.$2,
            'needed_by': e.value,
            'apps': byPackage[e.key],
          },
      ],
      'others': others,
      'skipped': skipped,
    };
  }

  /// What omarchy-remove-launcher-entry will do, in its own order: Omarchy
  /// web app, TUI, your own entry, a pacman package, a Flatpak; null: nothing.
  Future<(String, String)?> _omarchyRemoval(Map app) async {
    final path = app['desktop_path'] as String;
    final text = readDesktopFile(path);
    if (text == null) return null;
    final exec =
        RegExp(r'^Exec=(.*)$', multiLine: true).firstMatch(text)?[1] ?? '';
    final name = '${app['name']}';
    if (RegExp(
      r'omarchy-launch-webapp|omarchy-webapp-handler',
    ).hasMatch(exec)) {
      return ('webapp', name);
    }
    if (RegExp(
      r'(^|\s)(\$TERMINAL|xdg-terminal-exec)\s.*-e(\s|$)',
    ).hasMatch(exec)) {
      return ('tui', name);
    }
    final env = session.environment;
    final userApps = p.join(
      env['XDG_DATA_HOME']?.isNotEmpty == true
          ? env['XDG_DATA_HOME']!
          : p.join(session.home, '.local/share'),
      'applications',
    );
    if (p.dirname(path) == userApps) return ('own', name);
    final owner = await _managers.ownerOf(path);
    if (owner != null && owner.$1 == 'pacman') return ('package', owner.$2);
    if (app['sandboxed'] == true && path.contains('/flatpak/')) {
      return ('flatpak', app['desktop_id'] as String);
    }
    return null;
  }

  Future<Map<String, dynamic>> _uninstall(Map app, {void Function()? beforeChange}) async {
    final plan = await _uninstallPlan(app);
    final what = plan['what'] as String?;
    beforeChange?.call();
    switch (plan['kind']) {
      case 'omarchy':
        final remover = session.which('omarchy-remove-launcher-entry')!;
        final argv = [remover, app['desktop_id'] as String, '${app['name']}'];
        // Packages and Flatpaks open Omarchy's floating terminal; the rest is done at once.
        if (plan['how'] == 'package' || plan['how'] == 'flatpak') {
          if (!await startDetached(argv, session)) {
            throw ServiceError('uninstall_failed');
          }
          return {'started': true};
        }
        final out = await readBoundedText(
          argv,
          timeout: const Duration(seconds: 60),
          environment: session.environment,
          includeParentEnvironment: false,
        );
        if (out == null) throw ServiceError('uninstall_failed');
        return {'done': true};
      case 'trash':
        final moved = what == null ? null : moveToTrash(what, session);
        if (moved == null) throw ServiceError('uninstall_failed');
        return {'done': true, 'trash': moved};
      case 'flatpak':
        final flatpak = session.which('flatpak');
        final out = flatpak == null
            ? null
            : await readBoundedText(
                [flatpak, 'uninstall', '-y', '--noninteractive', what!],
                maxBytes: 64 * 1024,
                timeout: const Duration(seconds: 300),
              );
        if (out == null) throw ServiceError('uninstall_failed');
        return {'done': true};
      case 'package':
        final terminal = desktop.terminal();
        final argv = terminal == null
            ? null
            : _managers.removeCommand(
                plan['manager'] as String,
                what!,
                terminal,
              );
        if (argv == null || !await startDetached(argv, session)) {
          throw ServiceError('no_terminal');
        }
        return {'started': true};
      default:
        throw ServiceError('cannot_uninstall');
    }
  }

  void _saveSeen(SeenData seen) {
    try {
      store.writeJson('seen.json', seen);
    } on FileSystemException {
      // The marks are a convenience: a read-only config only loses them.
    }
  }

  Map<String, dynamic> _updatesView() => {
    'apps': _updates['apps'],
    'appimages': _updates['appimages'],
    'appimage_unknown': _updates['appimage_unknown'],
    'appimage_restorable': [
      for (final e in _apps.entries)
        if (AppImageUpdates(session).canRestore(e.value)) e.key,
    ],
    'flatpaks': {
      for (final e in _apps.entries)
        if (uninstallPlan(e.value, session) case ('flatpak', final id?))
          if ((_updates['flatpaks'] as Map)[id] case final List v) e.key: v,
    },
    'checked': _updatesAt?.toIso8601String(),
  };

  /// updates.check, at most every 30 minutes unless forced; one at a time.
  Future<Map<String, dynamic>> _checkUpdates({bool force = false}) {
    final fresh =
        _updatesAt != null &&
        DateTime.now().difference(_updatesAt!) < const Duration(minutes: 30);
    if (fresh && !force) return Future.value(_updatesView());
    return _checking ??= () async {
      try {
        final (packageUpdates, appImageUpdates) = await (
          UpdateCheck(
            session,
          ).check([for (final a in _list) a['desktop_path'] as String? ?? '']),
          AppImageUpdates(session).check(_apps),
        ).wait;
        _updates = {
          ...packageUpdates,
          'appimages': appImageUpdates['updates'],
          'appimage_unknown': appImageUpdates['unknown'],
        };
        _updatesAt = DateTime.now();
        return _updatesView();
      } finally {
        _checking = null;
      }
    }();
  }

  Future<Map<String, dynamic>> _launch(
    Map<String, dynamic> params,
    String? action,
  ) async {
    final app = _app(params);
    final seen = cleanSeen(store.readJson('seen.json', cap: 512 * 1024));
    if (openedApp(seen, app['desktop_id'] as String)) {
      _saveSeen(seen); // Opened once: no longer new.
    }
    final ok = action == null
        ? await desktop.launch(app)
        : await launchApp(
            app,
            session,
            terminal: desktop.terminal(),
            action: action,
          );
    if (!ok) throw ServiceError('launch_failed');
    return {'started': true};
  }

  Future<String> handleAsync(String frame) async {
    int? id;
    try {
      final request = Request.decode(frame);
      id = request.id;
      final route = routes[request.method];
      if (route == null) throw ServiceError('unknown_route');
      final result = await route(request.params);
      return jsonEncode({'id': id, 'result': result});
    } on ServiceError catch (e) {
      return jsonEncode({
        'id': id,
        'error': {'code': e.code, 'message': ?e.reason},
      });
    } on FormatException {
      return jsonEncode({
        'id': id,
        'error': {'code': 'bad_request'},
      });
    } catch (e) {
      return jsonEncode({
        'id': id,
        'error': {'code': 'internal'},
      });
    }
  }

  void dispose() {
    for (final t in _terms.values) {
      _finishTerm(t.id, t, closing: true);
      t.close();
    }
    _terms.clear();
    _proposals.clear();
    _manageProposals.clear();
  }
}
