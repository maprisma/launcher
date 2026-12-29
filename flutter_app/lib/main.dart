import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:maprisma_core_kit/files.dart' show privateFilesMessageFormatter;
import 'package:maprisma_launcher_core/maprisma_launcher_core.dart' show saveScreenshotNote, saveScreenshotTo, screenshotFolder;
import 'package:maprisma_ui/update.dart';
import 'package:maprisma_ui/voice.dart' show VoiceInput;
import 'package:maprisma_ui/window.dart';
import 'package:maprisma_ui/window_style.dart';
import 'package:maprisma_ui/errors.dart' show installMaprismaErrorHandlers;

import 'apps_page.dart';
import 'backend.dart';
import 'core_call.dart';
import 'dock_app.dart';
import 'window_shots.dart';
import 'i18n.dart';

export 'apps_page.dart' show AppView, WideLayout;
export 'core_call.dart';
import 'terminal_page.dart';
import 'skin.dart';
import 'theme.dart';

const _fallbackAppVersion = '0.5.17';

/// Reads the installed app version from `data/flutter_assets/version.json`
/// next to the running executable, stripping any `+build` suffix.
/// Falls back to [fallback] when unavailable (e.g. under `flutter_tester`).
String readInstalledAppVersion({
  String? executablePath,
  String fallback = _fallbackAppVersion,
}) {
  try {
    final exeDir = File(executablePath ?? Platform.resolvedExecutable).parent.path;
    final file = File('$exeDir${Platform.pathSeparator}data${Platform.pathSeparator}flutter_assets${Platform.pathSeparator}version.json');
    if (file.existsSync()) {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is Map) {
        final raw = decoded['version'];
        if (raw is String) {
          final candidate = raw.trim().split('+').first.trim();
          if (candidate.isNotEmpty && SemVer.tryParse(candidate) != null) {
            return candidate;
          }
        }
      }
    }
  } on Object {
    // Fall back to compile-time fallback (e.g. under flutter_tester).
  }
  return fallback;
}

/// The runner's channel: "shown" (the window came back), "titlebar"
/// (dark or light), "hide".
const windowChannel = MethodChannel('maprisma-launcher/window');

/// Counts the times the window was shown again (--toggle, a second start).
final shownAgain = ValueNotifier<int>(0);

/// Whether the window has the focus (the runner's focus/blur).
final windowFocused = ValueNotifier<bool>(true);

/// Counts clicks outside the popup window (hyprland_focus_grab_v1 cleared).
final clickedOutside = ValueNotifier<int>(0);

/// While a dialog of another window runs (the folder chooser), the popup
/// loses the focus on purpose and must stay open (Maprisma's PopupGuard).
abstract final class PopupGuard {
  static final changed = ValueNotifier<int>(0);
  static int _depth = 0;
  static bool get busy => _depth > 0;

  /// For as long as a page needs it (the app's terminal while it runs).
  static void hold() {
    _depth++;
    changed.value++;
  }

  static void release() {
    _depth = _depth > 0 ? _depth - 1 : 0;
    changed.value++;
  }

  static Future<T> around<T>(Future<T> Function() open) async {
    hold();
    try {
      return await open();
    } finally {
      release();
    }
  }
}

Future<void> main(List<String> args) async {
  // `maprisma-launcher --dock`: the dock, a process of its own (dock_app.dart).
  if (args.contains('--dock')) return runDock();
  WidgetsFlutterBinding.ensureInitialized();
  installMaprismaErrorHandlers(appId: 'maprisma-launcher');
  privateFilesMessageFormatter = trf;
  VoiceInput.formatMessage = trf;
  final backend = await Backend.start();
  final look = await backend.call('desktop.look').catchError((_) => <String, dynamic>{});
  final settings = await backend.call('settings.get').catchError((_) => <String, dynamic>{});
  await I18n.use(settings['language'] as String? ?? 'auto');
  // The dock comes up with the app wherever it is possible and switched on
  // (the core decides; a running one only re-reads its settings). On Omarchy
  // the bar widget also starts it with the shell.
  backend.call('dock.start').ignore();
  // Rule 5a: the window opens at the size the user left it (popup mode places its own).
  if (!isPopup(settings, look)) {
    final size = parseWindowSize(settings['window_size']);
    if (size != null) windowChannel.invokeMethod('size', [size.$1, size.$2]).ignore();
  }
  windowChannel.setMethodCallHandler((call) async {
    if (call.method == 'shown') shownAgain.value++;
    if (call.method == 'focus') windowFocused.value = true;
    if (call.method == 'blur') windowFocused.value = false;
    if (call.method == 'outside') clickedOutside.value++;
  });
  runApp(MaprismaLauncherApp(core: backend.call, look: look, settings: settings, startUpdater: true));
}

/// Popup mode (Settings › Window): on Omarchy and Hyprland by default. Only
/// Hyprland can place and size the popup (the core's window.popup); on COSMIC,
/// KDE and the rest "Popup" falls back to a normal, decorated window.
bool isPopup(Map settings, Map look) {
  if (!popupPossible(look)) return false;
  final mode = settings['window_mode'] as String? ?? 'auto';
  return mode == 'popup' || mode == 'auto';
}

/// A session where popup mode works: Omarchy or any Hyprland.
bool popupPossible(Map look) => look['desktop'] == 'omarchy' || look['hyprland'] == true;

class MaprismaLauncherApp extends StatefulWidget {
  const MaprismaLauncherApp({
    super.key,
    required this.core,
    required this.look,
    this.settings = const {},
    this.updater,
    this.startUpdater = false,
  });
  final CoreCall core;
  final Map<String, dynamic> look;
  final Map<String, dynamic> settings;
  final Updater? updater;
  final bool startUpdater;
  @override
  State<MaprismaLauncherApp> createState() => _MaprismaLauncherState();
}

class _MaprismaLauncherState extends State<MaprismaLauncherApp> with WidgetsBindingObserver {
  late Map<String, dynamic> look = widget.look;
  late String cornersSetting = widget.settings['corners'] as String? ?? 'windows';
  late String skinSetting = normalizeAppSkin(widget.settings[skinKey] as String?);
  late Map<String, dynamic> settings = widget.settings;
  late final Updater _updater;
  late final bool _ownsUpdater;

  /// Popup mode (Settings › Window): on Omarchy by default the window floats
  /// centred at the saved size without a title bar, as the old App Manager's
  /// card, and goes away with Esc or a click elsewhere.
  bool get popup => isPopup(settings, look);

  /// Esc that no page took: leave a field, Back on a side page, hide on the list (rule 5a).
  late final _esc = EscFallback(onClose: () => windowChannel.invokeMethod('hide').ignore());

  /// Outside popup mode the window's size is saved half a second after the last resize.
  late final _windowSize = WindowSizeKeeper(
    saved: parseWindowSize(widget.settings['window_size']),
    geometry: () => windowChannel.invokeMethod<Object?>('geometry'),
    save: (w, h) async {
      final fresh = await widget.core('settings.set', {'key': 'window_size', 'value': [w, h]});
      if (mounted) setState(() => settings = Map<String, dynamic>.from(fresh));
    },
    // Maprisma Tiling on KDE sizes the window without GTK knowing (window_size.dart)
    tiled: () => tiledByMaprismaTiling('com.maprisma.Launcher'),
  );

  /// Hyprland: the window's place, kept while it is shown (window_size.dart). The window is put
  /// back by the keeper each time it shows; the popup by the core's window.popup, which gets the
  /// place (else it centres the popup).
  late final _windowPlace = WindowPlaceKeeper(
    saved: parseWindowPosition(widget.settings['window_position']),
    save: (x, y) async {
      final fresh = await widget.core('settings.set', {'key': 'window_position', 'value': [x, y]});
      if (mounted) setState(() => settings = Map<String, dynamic>.from(fresh));
    },
  );

  /// Whether clicking outside the popup hides it (Settings › Close on click outside).
  bool get closeOutside => settings['close_outside'] != false;

  Timer? _blurHide;

  void _syncGrab() {
    windowChannel.invokeMethod('grab', popup && closeOutside && !PopupGuard.busy).ignore();
  }

  void _onOutside() {
    if (popup && closeOutside && !PopupGuard.busy) windowChannel.invokeMethod('hide').ignore();
  }

  void _onFocus() {
    _blurHide?.cancel();
    _syncGrab();
    if (windowFocused.value || !popup || !closeOutside || PopupGuard.busy) return;
    // A moment's grace for focus that comes straight back.
    _blurHide = Timer(const Duration(milliseconds: 250), () {
      if (!windowFocused.value && popup && closeOutside && !PopupGuard.busy) {
        windowChannel.invokeMethod('hide').ignore();
      }
    });
  }

  /// While the popup is placed (shown at GTK's default size, then resized to the saved one), a
  /// size change is not the user's: it is not saved.
  bool _placing = false;
  Timer? _sizeSave, _placed;

  Future<void> _placePopup() async {
    _placed?.cancel();
    _placing = true;
    try {
      await _placePopupNow();
    } finally {
      _placed = Timer(const Duration(milliseconds: 700), () => _placing = false);
    }
  }

  /// The popup resized by hand (a border drag): its size is saved, so it opens at it next time.
  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (!popup) return _windowSize.resized();
    if (_placing) return;
    _sizeSave?.cancel();
    _sizeSave = Timer(const Duration(milliseconds: 800), _saveSize);
  }

  Future<void> _saveSize() async {
    if (!popup || _placing || !mounted) return;
    final view = WidgetsBinding.instance.platformDispatcher.views.firstOrNull;
    if (view == null || view.devicePixelRatio <= 0) return;
    final w = (view.physicalSize.width / view.devicePixelRatio).round();
    final h = (view.physicalSize.height / view.devicePixelRatio).round();
    if (w < 420 || h < 300) return; // hidden or not laid out yet
    final old = settings['size'];
    if (old is List && old.length == 2 && old[0] is int && old[1] is int &&
        ((old[0] as int) - w).abs() <= 2 && ((old[1] as int) - h).abs() <= 2) {
      return;
    }
    try {
      final fresh = await widget.core('settings.set', {'key': 'size', 'value': [w, h]});
      if (mounted) setState(() => settings = Map<String, dynamic>.from(fresh));
    } on Object {
      // not saved: the next resize tries again
    }
  }

  Future<void> _placePopupNow() async {
    _syncGrab();
    if (!popup) return;
    windowChannel.invokeMethod('decorated', false).ignore();
    final size = settings['size'];
    final width = size is List && size.length == 2 ? size[0] as int : 1100;
    final height = size is List && size.length == 2 ? size[1] as int : 760;
    // Just shown: Hyprland may not list the window for a moment.
    for (var i = 0; i < 10; i++) {
      try {
        final at = parseWindowPosition(settings['window_position']);
        final done = await widget.core('window.popup', {'width': width, 'height': height, if (at != null) 'x': at.$1, if (at != null) 'y': at.$2});
        if (done['placed'] == true || done['reason'] != 'no window yet') {
          _syncGrab();
          return;
        }
      } on Object {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  /// F12: a picture of this window and a note (window_shots.dart, the core's screenshot.dart).
  final _shotArea = GlobalKey();
  final _navigator = GlobalKey<NavigatorState>();
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  bool _shooting = false;

  /// F12 without Ctrl, Shift, Alt or Super, wherever the keyboard is (also in a dialog).
  bool _shotKey(KeyEvent event) {
    if (event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.f12) return false;
    final keys = HardwareKeyboard.instance;
    if (keys.isControlPressed || keys.isShiftPressed || keys.isAltPressed || keys.isMetaPressed) return false;
    if (settings['screenshot_key'] == false) return false;
    // Never while the app's terminal runs: sudo may be asking for the
    // password, and the note's field would take the rest of it.
    if (TerminalPage.running.value > 0) return false;
    unawaited(takeScreenshot());
    return true;
  }

  void _toast(String text) =>
      _messenger.currentState?.showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 6)));

  /// The window as it is now into a PNG (it draws itself: no screenshot program), then the
  /// dialog for a note. F12 again while the note is asked for takes no second picture.
  Future<void> takeScreenshot() async {
    final context = _navigator.currentContext;
    if (context == null || _shooting) return;
    _shooting = true;
    String path;
    try {
      final area = _shotArea.currentContext?.findRenderObject();
      if (area is! RenderRepaintBoundary || !area.hasSize || area.size.isEmpty) throw NoPicture();
      final time = DateTime.now();
      final image = await area.toImage(pixelRatio: MediaQuery.devicePixelRatioOf(context));
      final ByteData? data;
      try {
        data = await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
      if (data == null) throw NoPicture();
      path = saveScreenshotTo(
        settings['screenshot_folder'] as String?,
        screenshotFolder(),
        data.buffer.asUint8List(),
        at: time,
      );
    } on Object catch (e) {
      _shooting = false;
      _toast(trf('The screenshot could not be saved: {0}', [shotError(e)]));
      return;
    }
    try {
      if (!context.mounted) return;
      final note = await showDialog<String>(context: context, builder: (_) => ScreenshotNoteDialog(path: path));
      try {
        saveScreenshotNote(path, note ?? '');
      } on Object catch (e) {
        _toast(trf('The note could not be saved: {0}', [shotError(e)]));
      }
    } finally {
      _shooting = false;
    }
  }

  /// Settings › Corners, App skin and Language take effect at once.
  void _onSettings(Map<String, dynamic> settings) {
    final wasPopup = popup;
    setState(() {
      this.settings = settings;
      cornersSetting = settings['corners'] as String? ?? 'windows';
      skinSetting = normalizeAppSkin(settings[skinKey] as String?);
    });
    _syncTitlebar();
    I18n.use(settings['language'] as String? ?? 'auto');
    // Settings › Window switched: the title bar comes back, or the popup floats.
    if (wasPopup != popup) {
      if (popup) {
        _placePopup();
      } else {
        windowChannel.invokeMethod('decorated', true).ignore();
      }
    }
    _syncGrab();
  }

  @override
  void initState() {
    super.initState();
    _ownsUpdater = widget.updater == null;
    _updater = widget.updater ??
        Updater(
          UpdateApp(
            id: 'launcher',
            repo: 'maprisma/launcher',
            assetPrefix: 'Maprisma-Launcher',
            version: readInstalledAppVersion(),
          ),
          language: I18n.language,
        );
    if (widget.startUpdater) {
      unawaited(_updater.start());
    }
    WidgetsBinding.instance.addObserver(this);
    shownAgain.addListener(_reloadLook);
    shownAgain.addListener(_placePopup);
    windowFocused.addListener(_onFocus);
    windowFocused.addListener(_focusLook);
    _lookTimer = Timer.periodic(const Duration(seconds: 5), (_) => _lookTick());
    _windowStyle = WindowStyleWatcher();
    _globalSkin = GlobalSkinWatcher()..addListener(_syncTitlebar);
    clickedOutside.addListener(_onOutside);
    PopupGuard.changed.addListener(_syncGrab);
    HardwareKeyboard.instance.addHandler(_shotKey);
    _esc.attach();
    _windowPlace.start();
    WidgetsBinding.instance.addPostFrameCallback((_) => _placePopup());
    _syncTitlebar();
  }

  @override
  void dispose() {
    _blurHide?.cancel();
    _sizeSave?.cancel();
    _placed?.cancel();
    shownAgain.removeListener(_reloadLook);
    shownAgain.removeListener(_placePopup);
    windowFocused.removeListener(_onFocus);
    windowFocused.removeListener(_focusLook);
    _lookTimer?.cancel();
    _windowStyle?.dispose();
    _globalSkin?.removeListener(_syncTitlebar);
    _globalSkin?.dispose();
    clickedOutside.removeListener(_onOutside);
    PopupGuard.changed.removeListener(_syncGrab);
    HardwareKeyboard.instance.removeHandler(_shotKey);
    _esc.detach();
    _windowSize.dispose();
    _windowPlace.dispose();
    if (_ownsUpdater) _updater.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() => _reloadLook();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!popup) _windowPlace.lifecycle(AppLifecycleStateName.values.byName(state.name));
    if (state == AppLifecycleState.resumed) _reloadLook();
  }

  /// Maprisma Theme can change the scheme at any time: the look is read again every few
  /// seconds while the window is up (a hidden popup waits until it is shown again).
  Timer? _lookTimer;

  /// Maprisma Settings › App windows: see-through windows for all Maprisma apps (window_style.dart).
  WindowStyleWatcher? _windowStyle;
  /// Maprisma Settings › All Maprisma apps: global App Skin for apps set to Follow Maprisma.
  GlobalSkinWatcher? _globalSkin;

  void _lookTick() {
    if (popup && !windowFocused.value) return;
    _reloadLook();
  }

  void _focusLook() {
    if (windowFocused.value) _reloadLook();
  }

  /// A theme switch while hidden shows when the window comes back; the window
  /// is rebuilt only when the look changed.
  Future<void> _reloadLook() async {
    try {
      final fresh = await widget.core('desktop.look');
      if (!mounted || jsonEncode(fresh) == jsonEncode(look)) return;
      setState(() => look = fresh);
      _syncTitlebar();
    } on Object {
      // The old look stays.
    }
  }

  String get _effectiveSkin => resolveAppSkin(skinSetting, globalSkin: _globalSkin?.value);

  void _syncTitlebar() {
    final platform = WidgetsBinding.instance.platformDispatcher.platformBrightness;
    final dark = appTheme(platform, look['colors'] as Map? ?? {}, 12, skin: _effectiveSkin).brightness == Brightness.dark;
    windowChannel.invokeMethod('titlebar', dark).ignore();
  }

  @override
  Widget build(BuildContext context) {
    final radius = cornerRadius(cornersSetting, look['rounding'] as int?);
    final listenables = <Listenable>[?_windowStyle, ?_globalSkin];
    if (listenables.isEmpty) return _app(context, radius, 1);
    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) => _app(context, radius, _windowStyle?.value ?? 1),
    );
  }

  Widget _app(BuildContext context, double radius, double alpha) {
    return ValueListenableBuilder(
      valueListenable: I18n.changed,
      builder: (context, _, _) => MaterialApp(
        navigatorKey: _navigator,
        navigatorObservers: [_esc],
        scaffoldMessengerKey: _messenger,
        // The picture F12 takes: the whole window, dialogs included.
        builder: (context, child) => RepaintBoundary(key: _shotArea, child: _esc.wrap(child!)),
        title: 'Maprisma Launcher',
        debugShowCheckedModeBanner: false,
        theme: withWindowAlpha(
          appTheme(
            MediaQuery.platformBrightnessOf(context),
            look['colors'] as Map? ?? {},
            radius,
            fonts: look['fonts'] as Map?,
            skin: _effectiveSkin,
          ),
          alpha,
        ),
        home: AppsPage(
          core: widget.core,
          desktop: '${look['desktop'] ?? ''}',
          shownAgain: shownAgain,
          onHide: () => windowChannel.invokeMethod('hide').ignore(),
          onSettings: _onSettings,
          windowRounding: look['rounding'] as int?,
          popupPossible: popupPossible(look),
          updater: _updater,
        ),
      ),
    );
  }
}
