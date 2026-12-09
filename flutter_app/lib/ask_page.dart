import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_icon.dart';
import 'backend.dart';
import 'core_call.dart';
import 'i18n.dart';
import 'install_page.dart';
import 'package:maprisma_ui/actions.dart';
import 'package:maprisma_ui/voice.dart';
import 'shortcut_page.dart';
import 'theme.dart';

/// What the Ask page may do with an installed app: the same flows as the
/// app's own menu (open, uninstall, update, details).
typedef AppActions = ({
  void Function(Map app) open,
  Future<void> Function(Map app) uninstall,

  /// One review for the whole list; packages others need are left out.
  Future<void> Function(List<Map> apps) uninstallAll,
  Future<void> Function(Map app) update,
  Future<void> Function(Map app) updateAppImage,
  Future<void> Function({String? proposal}) updateSystem,
  Future<void> Function(Map app) details,

  /// Hide from the launcher's list (true) or show again (false).
  Future<void> Function(Map app, bool hidden) setHidden,

  /// 'flatpak', 'appimage', 'package' (with the whole system), or null.
  String? Function(Map app) updateKind,
});

/// Ask AI (docs/proposals/ask-ai.md, step 2): one question, one checked
/// proposal; every action goes through the normal reviews. Tokens are spent
/// only when the user clicks Ask (at most two answers per click).
class AskPage extends StatefulWidget {
  const AskPage({
    super.key,
    required this.core,
    required this.apps,
    required this.actions,
    this.aiEnabled = true,
  });
  final CoreCall core;

  /// The installed apps by key (from apps.list).
  final Map<String, Map<String, dynamic>> apps;
  final AppActions actions;
  final bool aiEnabled;
  @override
  State<AskPage> createState() => _AskPageState();
}

class _AskPageState extends State<AskPage> {
  final request = TextEditingController();
  List<Map<String, dynamic>> helpers = [];

  /// The helper an Ask uses now (the core's `chosen`).
  String? helper;

  /// The shared choice of all Maprisma apps: "auto" or a helper id.
  String choice = 'auto';

  /// Display name of the chosen helper when it is not available (null when
  /// `choice == 'auto'` or the chosen helper is installed).
  String? missingHelper;
  bool asking = false;
  Map<String, dynamic>? result;
  String? error;
  Map<String, dynamic> rules = {};
  String? lastRequest;

  /// What dictation heard so far (shown greyed under the field); empty: nothing.
  String heard = '';

  /// Flatpaks being updated now (their row shows a spinner).
  final Set<String> updating = {};

  /// Suggestions installed from this page (manager:package): shown as done.
  final Set<String> installedHere = {};
  bool updatingAll = false;
  bool uninstallingAll = false;
  bool applyingManage = false;
  bool manageDone = false;
  final Map<int, Set<String>> manageDeselected = {};

  /// Hidden or shown here, by key: the buttons follow at once.
  final Map<String, bool> hiddenNow = {};

  bool _isHidden(Map app) =>
      hiddenNow['${app['key']}'] ?? app['hidden'] == true;

  /// One action per app button (hide, install): a double click runs it once, not twice.
  final Map<String, AsyncAction> _actions = {};

  AsyncAction _action(String key) => _actions.putIfAbsent(
    key,
    () => AsyncAction(
      language: () => I18n.language,
      onError: (e, message) => _say(e is ServiceError ? trf('That did not work ({0}).', [e.code]) : message),
    ),
  );

  /// Hide / Unhide as a toggle: one click each way, nothing without it.
  Widget _hideButton(Map app) {
    final hidden = _isHidden(app);
    return TextButton.icon(
      onPressed: () => _action('hide:${app['key']}').run(() async {
        await widget.actions.setHidden(app, !hidden);
        if (mounted) setState(() => hiddenNow['${app['key']}'] = !hidden);
      }),
      icon: Icon(hidden ? Icons.visibility : Icons.visibility_off, size: 16),
      label: Text(hidden ? tr('Unhide') : tr('Hide')),
    );
  }

  /// Your own suggestions under the field (setting ask_prompts); null: the
  /// built-in ones. [editingPrompt]: the one being edited in place.
  List<String>? ownPrompts;
  int? editingPrompt;
  final promptEdit = TextEditingController();

  static const maxPrompts = 12;

  List<String> get builtInPrompts => [
    tr('Suggest a photo editor'),
    tr('Find an app to cut videos'),
    tr('Which installed app opens PDFs?'),
    tr('What can I update?'),
  ];

  List<String> get prompts => ownPrompts ?? builtInPrompts;

  @override
  void initState() {
    super.initState();
    _loadHelpers();
    _loadPrompts();
  }

  @override
  void dispose() {
    for (final action in _actions.values) {
      action.dispose();
    }
    request.dispose();
    _field.dispose();
    promptEdit.dispose();
    super.dispose();
  }

  Future<void> _loadPrompts() async {
    try {
      final settings = await widget.core('settings.get');
      final saved = settings['ask_prompts'];
      if (mounted && saved is List) {
        setState(() => ownPrompts = saved.cast<String>());
      }
    } on ServiceError {
      // The built-in suggestions stay.
    }
  }

  void _say(String text) => ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  /// Saves the list (null: back to the built-in suggestions).
  Future<void> _storePrompts(List<String>? next) async {
    try {
      final settings = await widget.core('settings.set', {
        'key': 'ask_prompts',
        'value': next,
      });
      if (!mounted) return;
      final saved = settings['ask_prompts'];
      setState(() {
        ownPrompts = saved is List ? saved.cast<String>() : null;
        editingPrompt = null;
      });
    } on ServiceError {
      _say(tr('Could not save the setting'));
    }
  }

  static String _tidy(String text) => text.trim();

  static const _tight = VisualDensity(horizontal: -4, vertical: -4);

  /// The bookmark by the field: what you typed becomes a suggestion.
  Future<void> _savePrompt() async {
    final text = _tidy(request.text);
    final list = prompts;
    if (text.isEmpty) {
      _say(tr('Write a request first, then save it as a suggestion.'));
    } else if (list.contains(text)) {
      _say(tr('That is already a suggestion.'));
    } else if (list.length >= maxPrompts) {
      _say(trf('At most {0} suggestions: remove one first.', ['$maxPrompts']));
    } else {
      await _storePrompts([...list, text]);
      if (mounted) _say(tr('Saved as suggestion.'));
    }
  }

  void _editPrompt(int index) => setState(() {
    editingPrompt = index;
    promptEdit.text = prompts[index];
    promptEdit.selection = TextSelection.collapsed(
      offset: promptEdit.text.length,
    );
  });

  /// Enter or ✓ saves the edit (empty removes it); Esc cancels.
  Future<void> _finishEdit(bool save) async {
    final index = editingPrompt;
    if (index == null) return;
    final list = [...prompts];
    final text = _tidy(promptEdit.text);
    if (!save || index >= list.length || text == list[index]) {
      setState(() => editingPrompt = null);
      return;
    }
    if (text.isEmpty) {
      list.removeAt(index);
    } else if (list.contains(text)) {
      _say(tr('That is already a suggestion.'));
      return;
    } else {
      list[index] = text;
    }
    await _storePrompts(list);
  }

  Future<void> _removePrompt(int index) =>
      _storePrompts([...prompts]..removeAt(index));

  /// One suggestion: click asks with it, ✎ edits it in place, × removes it.
  Widget _promptChip(int index, String text, ColorScheme scheme) {
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(cornerSizes(context).control),
      side: BorderSide(color: scheme.outlineVariant),
    );
    if (editingPrompt == index) {
      return Material(
        shape: shape,
        color: scheme.surfaceContainerHigh,
        child: Padding(
          padding: const EdgeInsets.only(left: 12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 320,
                child: CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.escape): () =>
                        _finishEdit(false),
                  },
                  child: TextField(
                    key: const ValueKey('prompt-edit'),
                    controller: promptEdit,
                    autofocus: true,
                    maxLength: 2000,
                    decoration: InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      counterText: '',
                      hintText: tr('Edit suggestion'),
                    ),
                    onSubmitted: (_) => _finishEdit(true),
                  ),
                ),
              ),
              IconButton(
                tooltip: tr('Save'),
                visualDensity: _tight,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                iconSize: 18,
                onPressed: () => _finishEdit(true),
                icon: const Icon(Icons.check),
              ),
            ],
          ),
        ),
      );
    }
    return Material(
      shape: shape,
      color: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: _canAsk
                ? () {
                    request.text = text;
                    _ask();
                  }
                : null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: Tooltip(
                  message: text,
                  child: Text(
                    text.replaceAll('\n', ' '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _canAsk
                        ? null
                        : TextStyle(color: scheme.onSurface.withValues(alpha: 0.38)),
                  ),
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: tr('Edit suggestion'),
            visualDensity: _tight,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 30),
            iconSize: 16,
            onPressed: () => _editPrompt(index),
            icon: const Icon(Icons.edit_outlined),
          ),
          IconButton(
            tooltip: tr('Remove suggestion'),
            visualDensity: _tight,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 30),
            iconSize: 16,
            onPressed: () => _removePrompt(index),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
    );
  }

  /// The helpers and the shared choice (read again each time the page opens).
  Future<void> _loadHelpers() async {
    final r = await widget.core('ask.helpers');
    if (mounted) setState(() => _takeHelpers(r));
  }

  void _takeHelpers(Map<String, dynamic> r) {
    helpers = [
      for (final h in r['helpers'] as List) Map<String, dynamic>.from(h),
    ];
    choice = r['choice'] is String ? r['choice'] as String : 'auto';
    helper = r['chosen'] as String?;
    final missing = r['missing'];
    missingHelper = missing is String && missing.isNotEmpty
        ? missing
        : (choice != 'auto' && helper == null ? _nameForChoice(choice) : null);
  }

  String _nameForChoice(String id) {
    final entry = helpers.where((h) => h['command'] == id).firstOrNull;
    if (entry?['name'] case final String name when name.isNotEmpty) return name;
    return id;
  }

  bool get _canAsk => helper != null && chosen != null;

  String? get _unavailableName =>
      choice != 'auto' && !_canAsk ? (missingHelper ?? _nameForChoice(choice)) : null;

  /// A new choice goes to the shared file (Maprisma Settings › AI and every
  /// Maprisma app use the same one).
  Future<void> _choose(String value) async {
    try {
      final r = await widget.core('ai.helper.set', {'helper': value});
      if (mounted) setState(() => _takeHelpers(r));
    } on ServiceError {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Could not save the setting'))),
        );
      }
    }
  }

  /// The drop-down's value: always the shared choice (including when that
  /// helper is unavailable, never silently claiming Automatic).
  String get _shownChoice =>
      _unavailableName != null ||
          helpers.any((h) => h['installed'] == true && h['command'] == choice)
      ? choice
      : 'auto';

  /// What a question to [h] costs: an agent's plan or tokens; pi / Hermes with a model
  /// server use that server.
  static String _helperHint(Map<String, dynamic>? h) => h?['model_server'] == true
      ? trf('{0} uses its model server, only when you click Ask.', [h?['name'] ?? ''])
      : trf('Uses your {0} plan or tokens, only when you click Ask.', [h?['name'] ?? '']);

  /// Where a question to [h] goes, always shown before Ask: the helper, for pi / Hermes
  /// with a model server its address, and that it may pass the question on. No helper is
  /// promised to keep a question on this PC.
  static String destinationNote(Map<String, dynamic> h) {
    final name = '${h['name'] ?? ''}';
    final address = '${h['address'] ?? ''}';
    final where = address.isEmpty
        ? trf('Your question goes to {0}.', [name])
        : trf('Your question goes to {0} and its model server at {1}.', [name, address]);
    final further = trf(
      '{0} may pass your question on to other services (for example a cloud model); Maprisma Launcher cannot check this.',
      [name],
    );
    return '$where $further';
  }

  /// A helper's name, "(untested)" when the catalog's entry was never tried.
  static String helperLabel(Map h) =>
      '${h['name']}${h['verified'] == false ? tr(' (untested)') : ''}';

  Map<String, dynamic>? get chosen =>
      helpers.where((h) => h['command'] == helper).firstOrNull;

  /// The core's reason, without Dart's "Bad state: " and at most one line.
  static String? _why(String? reason) {
    if (reason == null || reason.trim().isEmpty) return null;
    final line = reason
        .replaceFirst(RegExp(r'^(Bad state|StateError|Exception): '), '')
        .split('\n')
        .first
        .trim();
    return line.length > 300 ? '${line.substring(0, 300)}…' : line;
  }

  Future<void> _ask({String? answer}) async {
    final text = answer == null ? request.text.trim() : (lastRequest ?? '');
    if (text.isEmpty || !_canAsk || asking) return;
    setState(() {
      asking = true;
      error = null;
      if (answer == null) {
        hiddenNow.clear(); // A new question: the apps as they are now.
        manageDeselected.clear();
        manageDone = false;
        applyingManage = false;
      }
      if (answer == null) result = null;
      lastRequest = text;
    });
    try {
      final r = await widget.core('ask.run', {
        'request': text,
        'helper': helper,
        'language': I18n.language,
        'answer': ?answer,
      });
      final currentRules = await widget.core('ask.rules');
      if (mounted) setState(() { rules = currentRules; result = r; });
    } on ServiceError catch (e) {
      if (mounted) {
        setState(
          () => error = e.code == 'helper_failed'
              // Why, when the core knows (e.g. "Ollama is not running.").
              ? [tr('The helper did not answer.'), ?_why(e.reason)].join(' ')
              : e.code == 'no_helper' && _why(e.reason) != null
              ? _why(e.reason)!
              : e.code == 'github_off'
              ? tr('GitHub is switched off as an app source. Switch it on in Settings › App sources.')
              : trf('That did not work ({0}).', [e.code]),
        );
      }
    } finally {
      if (mounted) setState(() => asking = false);
    }
  }

  Future<void> _stop() => widget.core('ask.cancel');

  Future<void> _openRepository(Map pick) async {
    try {
      await widget.core('open.url', {'url': pick['repository']});
    } on ServiceError catch (e) {
      if (mounted) {
        setState(() => error = trf('That did not work ({0}).', [e.code]));
      }
    }
  }

  /// A started request in the field, the cursor at its end (the user names the app).
  void _start(String text) {
    request.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _field.requestFocus();
  }

  final _field = FocusNode();

  /// The hint card: what Ask AI can do with keyboard shortcuts.
  Widget _shortcutHint(ColorScheme scheme) => Container(
    key: const ValueKey('ask-shortcut-hint'),
    margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
    padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
    decoration: BoxDecoration(
      color: scheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(corners(context)),
      border: Border.all(color: scheme.outlineVariant),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.keyboard_outlined, size: 16, color: scheme.primary),
            const SizedBox(width: 8),
            Text(
              tr('Manage shortcuts for an app'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          tr(
            'List the keys that open your apps, remove one, or add a new one with the shortcut card.',
          ),
          style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            ActionChip(
              avatar: const Icon(Icons.list, size: 16),
              label: Text(tr('List all shortcuts')),
              onPressed: _canAsk
                  ? () {
                      request.text = tr('List the shortcuts of all apps');
                      _ask();
                    }
                  : null,
            ),
            ActionChip(
              avatar: const Icon(Icons.remove_circle_outline, size: 16),
              label: Text(tr('Remove a shortcut…')),
              onPressed: _canAsk ? () => _start(tr('Remove the shortcut of ')) : null,
            ),
            ActionChip(
              avatar: const Icon(Icons.add_circle_outline, size: 16),
              label: Text(tr('Add a shortcut…')),
              onPressed: _canAsk ? () => _start(tr('Add a shortcut for ')) : null,
            ),
          ],
        ),
      ],
    ),
  );

  /// Ctrl+Enter: a line break at the cursor (Enter alone asks).
  void _newLine() {
    final value = request.value;
    if (asking) return;
    final sel = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: value.text.length);
    // The field's own limit (2000) holds for the line break too.
    if (value.text.length - (sel.end - sel.start) + 1 > 2000) return;
    final text = value.text.replaceRange(sel.start, sel.end, '\n');
    request.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: sel.start + 1),
    );
  }

  /// Back (button, Esc, Backspace): from an answer to the Ask AI start
  /// (the words stay in the field), from there out of the page.
  void _back() {
    if (result != null || error != null) {
      setState(() {
        result = null;
        error = null;
        editingPrompt = null;
      });
      _field.requestFocus();
      return;
    }
    Navigator.maybePop(context);
  }

  /// Backspace goes back, except while typing (in the field: once it is
  /// empty, so deleting the last letter does not leave the page at once).
  bool _backspaceGoesBack() {
    final focus = FocusManager.instance.primaryFocus;
    if (editingPrompt != null) return false;
    if (focus == _field) return request.text.isEmpty && result != null;
    return focus?.context?.widget is! EditableText;
  }

  Widget _header(ColorScheme scheme, {required bool ready}) => Padding(
    padding: const EdgeInsets.fromLTRB(8, 12, 16, 4),
    child: Row(
      children: [
        TextButton.icon(
          onPressed: _back,
          icon: const Icon(Icons.arrow_back, size: 18),
          label: Text(tr('Back')),
        ),
        const Spacer(),
        Text(
          !widget.aiEnabled || (helpers.isNotEmpty && !ready)
              ? tr('INSTALL APPS')
              : tr('ASK AI'),
          style: TextStyle(
            letterSpacing: 1.2,
            fontWeight: FontWeight.w700,
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    ),
  );

  /// No helper yet (or AI disabled in Settings): show the Install apps package
  /// search directly, with a compact hint explaining why Ask AI is not
  /// available and which helpers can be connected.
  Widget _onboarding(ColorScheme scheme) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(corners(context)),
            border: Border.all(color: scheme.outlineVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.aiEnabled) ...[
                Row(
                  children: [
                    Icon(
                      Icons.auto_awesome_outlined,
                      size: 16,
                      color: markColors(context).update,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        tr(
                          'To get app suggestions from an AI, connect an AI helper:',
                        ),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final h in helpers)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(cornerSizes(context).small),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.smart_toy_outlined, size: 14),
                            const SizedBox(width: 4),
                            Text(
                              helperLabel(h),
                              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              h['installed'] != true
                                  ? tr('Not installed')
                                  : h['signed_in'] == true
                                  ? tr('Ready')
                                  : tr('Installed — needs sign-in'),
                              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
              Row(
                children: [
                  if (!widget.aiEnabled) ...[
                    Icon(
                      Icons.auto_awesome_outlined,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: Text(
                      tr(
                        'Without AI, Install apps searches the packages by name.',
                      ),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      Expanded(child: InstallPage(core: widget.core, embedded: true)),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final ready =
        widget.aiEnabled && helpers.any((h) => h['installed'] == true);
    return Scaffold(
      body: Focus(
        autofocus: true,
        onKeyEvent: (_, event) {
          if (event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.escape) {
            _back();
            return KeyEventResult.handled;
          }
          if (event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.backspace &&
              _backspaceGoesBack()) {
            _back();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: Column(
          children: [
            _header(scheme, ready: ready),
            if (!widget.aiEnabled || (helpers.isNotEmpty && !ready))
              Expanded(child: _onboarding(scheme)),
            if (ready) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                child: Row(
                  children: [
                    Text(tr('Helper:')),
                    const SizedBox(width: 8),
                    DropdownButton<String>(
                      key: const ValueKey('ask-helper'),
                      borderRadius: BorderRadius.circular(corners(context)),
                      value: _shownChoice,
                      underline: const SizedBox.shrink(),
                      items: [
                        if (_unavailableName != null)
                          DropdownMenuItem(
                            value: choice,
                            child: Text('$_unavailableName (${tr('Not available')})'),
                          ),
                        DropdownMenuItem(
                          value: 'auto',
                          child: Text(
                            choice == 'auto' && chosen != null
                                ? '${tr('Automatic')} · ${helperLabel(chosen!)}'
                                : tr('Automatic'),
                          ),
                        ),
                        for (final h in helpers.where(
                          (h) => h['installed'] == true,
                        ))
                          DropdownMenuItem(
                            value: h['command'] as String,
                            // No helper is "on this PC": every one is an AI agent, also
                            // pi or Hermes with a model server (which may be Ollama).
                            child: Text(
                              '${helperLabel(h)}${h['signed_in'] == true ? '' : ' (${tr('needs sign-in')})'}',
                            ),
                          ),
                      ],
                      onChanged: asking
                          ? null
                          : (v) => v == null || v == choice ? null : _choose(v),
                    ),
                    const SizedBox(width: 8),
                    if (chosen != null)
                      Expanded(
                        // Cut to one line here; the whole text in the tooltip.
                        child: Tooltip(
                          message: _helperHint(chosen),
                          child: Text(
                            '${_helperHint(chosen)} ${tr('Enter asks, Ctrl+Enter: new line.')}',
                            key: const ValueKey('ask-helper-hint'),
                            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              // Where the question goes and that it may go further: always shown, wrapped.
              if (chosen != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 2, 16, 0),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      destinationNote(chosen!),
                      key: const ValueKey('ask-helper-destination'),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              if (_unavailableName != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      trf(
                        '{0} is not available. Start it or choose another helper in Maprisma Settings.',
                        [_unavailableName!],
                      ),
                      key: const ValueKey('ask-helper-unavailable'),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.error,
                      ),
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                // Enter asks; Ctrl+Enter starts a new line (where the cursor is).
                child: CallbackShortcuts(
                  bindings: {
                    const SingleActivator(
                      LogicalKeyboardKey.enter,
                      control: true,
                    ): _newLine,
                    const SingleActivator(
                      LogicalKeyboardKey.numpadEnter,
                      control: true,
                    ): _newLine,
                  },
                  child: TextField(
                    controller: request,
                    focusNode: _field,
                    autofocus: true,
                    minLines: 1,
                    maxLines: 4,
                    maxLength: 2000,
                    keyboardType: TextInputType.multiline,
                    textInputAction: TextInputAction.send,
                    decoration: InputDecoration(
                      hintText: tr(
                        'What do you need? e.g. “something to edit photos”',
                      ),
                      counterText: '',
                      helperText: heard.isEmpty ? null : heard,
                      helperMaxLines: 2,
                      suffixIcon: asking
                          ? IconButton(
                              tooltip: tr('Stop'),
                              onPressed: _stop,
                              icon: const Icon(Icons.stop_circle_outlined),
                            )
                          : Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                MicButton(
                                  appId: 'com.maprisma.Launcher',
                                  tr: tr,
                                  controller: request,
                                  focusNode: _field,
                                  onPartial: (t) {
                                    if (mounted) setState(() => heard = t);
                                  },
                                ),
                                IconButton(
                                  tooltip: tr('Save as suggestion'),
                                  onPressed: _savePrompt,
                                  icon: const Icon(Icons.bookmark_add_outlined),
                                ),
                                IconButton(
                                  tooltip: tr('Ask'),
                                  onPressed: _canAsk ? () => _ask() : null,
                                  icon: Icon(Icons.send, color: _canAsk ? scheme.primary : null),
                                ),
                              ],
                            ),
                    ),
                    onSubmitted: _canAsk ? (_) => _ask() : null,
                  ),
                ),
              ),
              if (asking)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    children: [
                      const LinearProgressIndicator(),
                      if (RegExp(
                        r'update|upgrade|newer version|aktualisier',
                        caseSensitive: false,
                      ).hasMatch(lastRequest ?? ''))
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(tr('Checking updates…')),
                        ),
                    ],
                  ),
                ),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(error!, style: TextStyle(color: scheme.error)),
                ),
              Expanded(
                child: result != null
                    ? _result(scheme, result!)
                    : asking
                    ? const SizedBox.shrink()
                    // The suggestions and the shortcut card scroll in a small window.
                    : SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                              ),
                              child: Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  for (final (index, text) in prompts.indexed)
                                    _promptChip(index, text, scheme),
                                  if (ownPrompts != null)
                                    IconButton(
                                      tooltip: tr(
                                        'Back to the built-in suggestions',
                                      ),
                                      onPressed: () => _storePrompts(null),
                                      icon: const Icon(Icons.undo, size: 18),
                                    ),
                                ],
                              ),
                            ),
                            _shortcutHint(scheme),
                          ],
                        ),
                      ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  bool _allowed(String action, {String? source}) => rules['level'] != 'answers' &&
      (rules['actions'] as Map?)?[action] != false &&
      (source == null || (rules['sources'] as Map?)?[source] != false) &&
      (source != 'local' || (rules['folders'] as Map?)?['downloads'] != false);

  Widget _gate(String action, Widget child, {String? source}) => _allowed(action, source: source)
      ? child : AskAiBlocked(core: widget.core);

  Widget _gateUpdates(List<Map> apps, Widget child) => apps.every((app) {
    final kind = widget.actions.updateKind(app);
    return kind == 'package' ? _allowed('launcher.update_system') :
        (kind == 'flatpak' || kind == 'appimage') ? _allowed('launcher.update') : true;
  }) ? child : AskAiBlocked(core: widget.core);

  Future<void> _systemUpdate() => widget.actions.updateSystem(proposal: result?['system_proposal'] as String?);

  String? _rowAction(Map app) => switch (result?['action']) {
    'hide' || 'unhide' || 'list_hidden' => 'launcher.hide',
    'remove' => 'launcher.remove',
    'update' => switch (widget.actions.updateKind(app)) {
      'package' => 'launcher.update_system',
      'flatpak' || 'appimage' => 'launcher.update',
      _ => null,
    },
    _ => null,
  };

  Widget _appRow(Map app, List<Widget> buttons) {
    final action = _rowAction(app);
    final blocked = action != null && !_allowed(action);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      ListTile(
        leading: AppIcon(app['icon_file'] as String?, size: 32),
        title: Text('${app['name']}'),
        subtitle: Text(tr(app['description'] as String? ?? ''), maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: blocked ? null : Wrap(spacing: 4, children: buttons),
      ),
      if (blocked) AskAiBlocked(core: widget.core),
    ]);
  }

  Widget _result(ColorScheme scheme, Map<String, dynamic> r) {
    final a = widget.actions;
    final apps = [
      for (final k in (r['apps'] as List? ?? const [])) if (widget.apps[k] case final app?) {...app, 'proposal': ?(r['proposals'] as Map?)?[k]},
    ];
    final installed = [
      for (final k in (r['installed'] as List? ?? const [])) if (widget.apps[k] case final app?) {...app, 'proposal': ?(r['proposals'] as Map?)?[k]},
    ];
    final children = <Widget>[
      if (r['github_unavailable'] == true)
        Text(tr('GitHub search is unavailable. Package results are still shown.')),
    ];
    switch (r['action']) {
      case 'install':
        final picks = [
          for (final x in r['picks'] as List? ?? const [])
            Map<String, dynamic>.from(x),
        ];
        if ('${r['summary'] ?? ''}'.isNotEmpty) {
          children.add(Text('${r['summary']}'));
        }
        if (installed.isNotEmpty) {
          children.add(_section(tr('Already installed')));
          for (final app in installed) {
            children.add(
              _appRow(app, [
                TextButton(
                  onPressed: () => a.open(app),
                  child: Text(tr('Open')),
                ),
              ]),
            );
          }
        }
        // Web discovery: where each repository was found (the core verified
        // its release itself; the web supplied no download or command).
        for (final hit in r['web_found'] as List? ?? const []) {
          if (hit is! Map) continue;
          final repo = 'github.com/${hit['repository']}';
          children.add(
            Text(
              hit['site'] is String
                  ? trf('Found on the web: {0} → {1}', [hit['site'], repo])
                  : trf('Found on the web: {0}', [repo]),
            ),
          );
        }
        if (picks.isEmpty && installed.isEmpty) {
          children.add(
            Text(
              r['source'] == 'github'
                  ? tr('No repositories were found on GitHub.')
                  : trf('Nothing found for “{0}”.', [
                      (r['queries'] as List? ?? const []).join(', '),
                    ]),
            ),
          );
          if (r['web_search'] == 'off') {
            children.add(Text(tr('Web search is off (Maprisma Settings › AI).')));
          } else if (r['web_search'] == 'unsupported') {
            children.add(
              Text(
                tr(
                  'Web search needs Claude Code as the AI helper (Maprisma Settings › AI).',
                ),
              ),
            );
          }
        }
        if (picks.isNotEmpty) {
          children.add(
            _section(
              r['source'] == 'github'
                  ? tr('GitHub repositories')
                  : tr('Suggestions'),
            ),
          );
        }
        for (final pick in picks) {
          final aur = pick['aur'] == true;
          children.add(
            Card(
              child: ListTile(
                title: Text('${pick['package']}  ${pick['version'] ?? ''}'),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (pick['installed'] != true && (pick['manager'] != 'github' || pick['installable'] == true) && !_allowed('launcher.install', source: '${pick['manager']}'))
                      AskAiBlocked(core: widget.core),
                    if ('${pick['reason'] ?? ''}'.isNotEmpty)
                      Text('${pick['reason']}'),
                    Text(
                      '${pick['description'] ?? ''}',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
                leading: Chip(
                  visualDensity: VisualDensity.compact,
                  label: Text(
                    _source(pick),
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
                  backgroundColor: aur
                      ? markColors(context).update.withValues(alpha: .2)
                      : null,
                ),
                trailing:
                    pick['manager'] == 'github' && pick['installable'] != true
                    ? TextButton(
                        onPressed: () => _openRepository(pick),
                        child: Text(tr('Open')),
                      )
                    : pick['installed'] == true
                    ? Icon(
                        Icons.check_circle,
                        color: markColors(context).running,
                      )
                    : installedHere.contains('${pick['manager']}:${pick['package']}')
                    ? Row(
                        key: const ValueKey('pick-done'),
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.check_circle, color: markColors(context).running),
                          const SizedBox(width: 8),
                          Text(tr('Done')),
                        ],
                      )
                    : !_allowed('launcher.install', source: '${pick['manager']}')
                    ? null
                    : TextButton(
                        onPressed: () => _action('install:${pick['manager']}:${pick['package']}').run(() async {
                          if (await reviewInstall(context, widget.core, pick, _source(pick)) && mounted) {
                            setState(() => installedHere.add('${pick['manager']}:${pick['package']}'));
                          }
                        }),
                        child: Text(tr('Install…')),
                      ),
              ),
            ),
          );
        }
      case 'hide' || 'unhide' || 'list_hidden':
        final listing = r['action'] == 'list_hidden';
        children.add(
          _section(
            listing
                ? trn('{0} hidden app', '{0} hidden apps', apps.length)
                : r['action'] == 'hide'
                ? tr('Hide from the list')
                : tr('Show in the list again'),
          ),
        );
        if (apps.isEmpty) {
          children.add(
            Text(listing ? tr('No app is hidden.') : tr('Nothing to change.')),
          );
        }
        for (final app in apps) {
          children.add(_appRow(app, [_hideButton(app)]));
        }
      case 'remove':
        // "Uninstall all" on the heading's line, in the column of the row buttons.
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 8, right: 16),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    tr('Uninstall'),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                if (uninstallingAll)
                  const Padding(
                    padding: EdgeInsets.all(10),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else if (apps.length > 1)
                  _gate('launcher.remove', TextButton(
                    onPressed: () => _uninstallAll(apps),
                    child: Text(tr('Uninstall all')),
                  )),
              ],
            ),
          ),
        );
        for (final app in apps) {
          children.add(
            _appRow(app, [
              TextButton(
                onPressed: () => a.uninstall(app),
                child: Text(tr('Uninstall…')),
              ),
            ]),
          );
        }
      case 'update':
        // "Update all" on the heading's line, in the column of the row buttons.
        final updatable = apps.where(
          (app) => const {
            'flatpak',
            'appimage',
            'package',
          }.contains(a.updateKind(app)),
        );
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 8, right: 16),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    tr('Update'),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                if (updatingAll)
                  const Padding(
                    padding: EdgeInsets.all(10),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else
                  _gateUpdates(apps, TextButton(
                    onPressed: updatable.isEmpty || updating.isNotEmpty
                        ? null
                        : () => _updateAll(apps),
                    child: Text(tr('Update all')),
                  )),
              ],
            ),
          ),
        );
        for (final app in apps) {
          final key = '${app['key']}';
          children.add(
            _appRow(app, [
              switch (a.updateKind(app)) {
                // A Flatpak updates alone; the row shows it is working.
                ('flatpak' || 'appimage') when updating.contains(key) =>
                  const Padding(
                    padding: EdgeInsets.all(10),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                'flatpak' => TextButton(
                  onPressed: () async {
                    setState(() => updating.add(key));
                    try {
                      await a.update(app);
                    } finally {
                      if (mounted) setState(() => updating.remove(key));
                    }
                  },
                  child: Text(tr('Update')),
                ),
                'appimage' => TextButton(
                  onPressed: () async {
                    setState(() => updating.add(key));
                    try {
                      await a.updateAppImage(app);
                    } finally {
                      if (mounted) setState(() => updating.remove(key));
                    }
                  },
                  child: Text(tr('Update')),
                ),
                // A package: on Arch never alone, so with the whole system.
                'package' => TextButton(
                  onPressed: _systemUpdate,
                  child: Text(tr('Update system…')),
                ),
                _ => Text(
                  tr('No update known'),
                  style: TextStyle(color: scheme.onSurfaceVariant),
                ),
              },
            ]),
          );
        }
        children.add(
          Align(
            alignment: Alignment.centerLeft,
            child: _gate('launcher.update_system', TextButton(
              onPressed: _systemUpdate,
              child: Text(tr('Update system…')),
            )),
          ),
        );
      case 'update_system':
        children.add(
          Text(
            tr(
              'Updates the whole system in a terminal (on Arch never one package alone).',
            ),
          ),
        );
        children.add(
          Align(
            alignment: Alignment.centerLeft,
            child: _gate('launcher.update_system', FilledButton(
              onPressed: _systemUpdate,
              child: Text(tr('Update system…')),
            )),
          ),
        );
      case 'explain':
        if ('${r['answer'] ?? ''}'.isNotEmpty) {
          children.add(SelectableText('${r['answer']}'));
        }
        for (final app in apps) {
          children.add(
            _appRow(app, [
              TextButton(onPressed: () => a.open(app), child: Text(tr('Open'))),
              TextButton(
                onPressed: () => a.details(app),
                child: Text(tr('Details…')),
              ),
            ]),
          );
        }
      // Shortcuts: the app's shortcut card (shortcut_page.dart); every change is a click there.
      case 'shortcuts' || 'remove_shortcut' || 'add_shortcut':
        final adding = r['action'] == 'add_shortcut';
        final label = '${r['shortcut'] ?? ''}';
        // Adding: the card's own "Add a shortcut" is the heading.
        if (!adding) {
          children.add(
            _section(
              r['action'] == 'shortcuts'
                  ? trn(
                      'Shortcuts of {0} app',
                      'Shortcuts of {0} apps',
                      apps.length,
                    )
                  : label.isEmpty
                  ? tr('Remove a shortcut')
                  : trf('Remove {0}', [label]),
            ),
          );
        }
        if (apps.isEmpty) children.add(Text(tr('No app has a shortcut yet.')));
        if (r['action'] == 'remove_shortcut' && apps.isNotEmpty) {
          children.add(
            Text(
              tr('Click ✕ at a shortcut to remove it.'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          );
        }
        for (final app in apps) {
          children.add(
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [ShortcutPage(
              // A new answer: new cards.
              key: ValueKey(
                'ask-shortcuts-${identityHashCode(r)}-${app['key']}',
              ),
              core: widget.core,
              app: app,
              embedded: true,
              readOnly: !_allowed('launcher.shortcuts'),
              full: adding,
              mods: adding
                  ? (r['mods'] as List? ?? const []).cast<String>()
                  : null,
              comboKey: adding ? r['key'] as String? : null,
              highlight: label.isEmpty ? null : label,
            ),
              if (!_allowed('launcher.shortcuts')) AskAiBlocked(core: widget.core),
            ]),
          );
        }
      case 'clarify':
        children.add(
          Text(
            '${r['question']}',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        );
        children.add(const SizedBox(height: 8));
        children.add(
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final choice in (r['choices'] as List? ?? const []))
                ActionChip(
                  label: Text('$choice'),
                  onPressed: _canAsk ? () => _ask(answer: '$choice') : null,
                ),
            ],
          ),
        );
        children.add(
          Text(
            tr('Choosing asks the helper once more.'),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        );
      case 'manage':
        final steps = [
          for (final s in r['steps'] as List? ?? const [])
            Map<String, dynamic>.from(s as Map),
        ];
        if ('${r['summary'] ?? ''}'.isNotEmpty) {
          children.add(Text('${r['summary']}'));
        }
        if (steps.isEmpty) {
          children.add(
            Text(
              r['already_done'] == true
                  ? tr('Already done — nothing to change.')
                  : tr('Nothing to change.'),
            ),
          );
        } else {
          final runnable = _selectedManageSteps(steps);
          children.add(
            Padding(
              padding: const EdgeInsets.only(top: 8, right: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      tr('Proposed changes'),
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (applyingManage)
                    const Padding(
                      padding: EdgeInsets.all(10),
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  else if (manageDone)
                    Row(
                      key: const ValueKey('manage-done'),
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.check_circle,
                          color: markColors(context).running,
                        ),
                        const SizedBox(width: 8),
                        Text(tr('Done')),
                      ],
                    )
                  else if (_allowed('launcher.groups'))
                    FilledButton.icon(
                      key: const ValueKey('manage-apply'),
                      onPressed: runnable.isEmpty
                          ? null
                          : () => _applyManage(r, runnable),
                      icon: const Icon(Icons.check, size: 16),
                      label: Text(tr('Apply')),
                    ),
                ],
              ),
            ),
          );
          if (!_allowed('launcher.groups')) {
            children.add(AskAiBlocked(core: widget.core));
          }
          for (final (index, step) in steps.indexed) {
            children.add(_manageStepCard(scheme, index, step));
          }
        }
      default:
        final hint = '${r['hint'] ?? ''}';
        children.add(
          Text(
            hint.isNotEmpty
                ? hint
                : tr(
                    'Maprisma Launcher can find, install, update, remove, organize and explain apps and manage their shortcuts.',
                  ),
          ),
        );
    }
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        for (final c in children)
          Padding(padding: const EdgeInsets.only(bottom: 8), child: c),
      ],
    );
  }

  /// Every app of the list with an update, one after another (each row shows
  /// its own progress); packages update with the whole system, once, at the end.
  Future<void> _updateAll(List<Map> apps) async {
    final a = widget.actions;
    setState(() => updatingAll = true);
    var system = false;
    try {
      for (final app in apps) {
        if (!mounted) return;
        final kind = a.updateKind(app);
        final key = '${app['key']}';
        if (kind == 'flatpak' || kind == 'appimage') {
          setState(() => updating.add(key));
          try {
            if (kind == 'flatpak') {
              await a.update(app);
            } else {
              await a.updateAppImage(app);
            }
          } finally {
            if (mounted) setState(() => updating.remove(key));
          }
        } else if (kind == 'package') {
          system = true;
        }
      }
      if (system && mounted) _systemUpdate();
    } finally {
      if (mounted) setState(() => updatingAll = false);
    }
  }

  Future<void> _uninstallAll(List<Map> apps) async {
    setState(() => uninstallingAll = true);
    try {
      await widget.actions.uninstallAll(apps);
    } finally {
      if (mounted) setState(() => uninstallingAll = false);
    }
  }

  /// Build the MCP tool steps to run, omitting any apps the user unchecked.
  List<Map<String, dynamic>> _selectedManageSteps(
    List<Map<String, dynamic>> steps,
  ) {
    final out = <Map<String, dynamic>>[];
    for (final (index, step) in steps.indexed) {
      final tool = step['tool'] as String;
      final args = Map<String, dynamic>.from(step['arguments'] as Map);
      final rawApps = args['apps'];
      if (rawApps is List) {
        final skipped = manageDeselected[index] ?? const <String>{};
        final kept = [
          for (final k in rawApps.cast<String>())
            if (!skipped.contains(k)) k,
        ];
        if ((tool == 'launcher_groups_move_apps' || tool == 'launcher_dock_pin') &&
            kept.isEmpty) {
          continue;
        }
        args['apps'] = kept;
      }
      out.add({'tool': tool, 'arguments': args});
    }
    return out;
  }

  Future<void> _applyManage(
    Map<String, dynamic> r,
    List<Map<String, dynamic>> steps,
  ) async {
    setState(() {
      applyingManage = true;
      error = null;
    });
    try {
      await widget.core('ask.manage_apply', {
        'steps': steps,
        'proposal': ?r['proposal'],
      });
      if (mounted) {
        setState(() => manageDone = true);
      }
    } on ServiceError catch (e) {
      if (mounted) {
        setState(
          () => error = e.reason != null && e.reason!.isNotEmpty
              ? tr(e.reason!)
              : trf('That did not work ({0}).', [e.code]),
        );
      }
    } finally {
      if (mounted) setState(() => applyingManage = false);
    }
  }

  static IconData _manageIcon(String tool) => switch (tool) {
    'launcher_groups_create' => Icons.create_new_folder_outlined,
    'launcher_groups_rename' => Icons.drive_file_rename_outline,
    'launcher_groups_delete' => Icons.delete_outline,
    'launcher_groups_move_apps' => Icons.drive_file_move_outlined,
    'launcher_groups_reorder' => Icons.swap_vert,
    'launcher_groups_toggle' => Icons.unfold_less,
    'launcher_dock_pin' => Icons.push_pin_outlined,
    'launcher_settings_set' => Icons.tune,
    _ => Icons.auto_awesome_outlined,
  };

  static String _manageTitle(Map<String, dynamic> step) {
    final tool = step['tool'] as String;
    final args = step['arguments'] as Map;
    final groupName = '${step['group_name'] ?? args['group'] ?? args['name'] ?? ''}';
    return switch (tool) {
      'launcher_groups_create' => trf('Create group “{0}”', [groupName]),
      'launcher_groups_rename' => trf('Rename group “{0}” to “{1}”', [
        '${step['old_name'] ?? args['group'] ?? ''}',
        groupName,
      ]),
      'launcher_groups_delete' => trf('Delete group “{0}”', [groupName]),
      'launcher_groups_move_apps' => step['creates_group'] == true
          ? trf('Create group “{0}” and move apps into it', [groupName])
          : trf('Move apps to “{0}”', [groupName]),
      'launcher_groups_reorder' => args['target'] != null
          ? (args['after'] == true
              ? trf('Place group “{0}” after “{1}”', [
                  groupName,
                  '${step['target_name'] ?? args['target']}',
                ])
              : trf('Place group “{0}” before “{1}”', [
                  groupName,
                  '${step['target_name'] ?? args['target']}',
                ]))
          : (args['delta'] == -1
              ? trf('Move group “{0}” up', [groupName])
              : trf('Move group “{0}” down', [groupName])),
      'launcher_groups_toggle' => trf('Toggle group “{0}”', [groupName]),
      'launcher_dock_pin' => args['pinned'] == true
          ? tr('Pin to the dock')
          : tr('Unpin from the dock'),
      'launcher_settings_set' => trf('Change setting {0} to {1}', [
        '${args['key']}',
        '${args['value']}',
      ]),
      _ => tool,
    };
  }

  Widget _manageStepCard(
    ColorScheme scheme,
    int index,
    Map<String, dynamic> step,
  ) {
    final tool = step['tool'] as String;
    final args = step['arguments'] as Map;
    final appKeys = [
      for (final k in args['apps'] as List? ?? const [])
        if (k is String && widget.apps[k] != null) k,
    ];
    final skipped = manageDeselected[index] ?? const <String>{};
    final allowed = _allowed('launcher.groups');
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              dense: true,
              leading: Icon(_manageIcon(tool), color: scheme.primary),
              title: Text(
                _manageTitle(step),
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              trailing: appKeys.isEmpty
                  ? null
                  : Text(
                      trn('{0} app', '{0} apps', appKeys.length - skipped.length),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
            ),
            for (final key in appKeys)
              if (widget.apps[key] case final app?)
                CheckboxListTile(
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: !skipped.contains(key),
                  onChanged: (!allowed || manageDone || applyingManage)
                      ? null
                      : (checked) => setState(() {
                          final set = manageDeselected.putIfAbsent(
                            index,
                            () => <String>{},
                          );
                          if (checked == true) {
                            set.remove(key);
                          } else {
                            set.add(key);
                          }
                        }),
                  secondary: AppIcon(app['icon_file'] as String?, size: 28),
                  title: Text('${app['name']}'),
                  subtitle: (app['description'] as String? ?? '').isEmpty
                      ? null
                      : Text(
                          tr(app['description'] as String? ?? ''),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                ),
          ],
        ),
      ),
    );
  }

  /// A pick's source label: AUR, GitHub or the package manager.
  static String _source(Map pick) => pick['aur'] == true
      ? 'AUR'
      : pick['manager'] == 'local'
      ? tr('AppImage in Downloads')
      : pick['manager'] == 'github'
      ? 'GitHub'
      : '${pick['manager']}';

  Widget _section(String title) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
  );
}

/// A denied proposal remains visible and points to the shared switches.
class AskAiBlocked extends StatelessWidget {
  const AskAiBlocked({super.key, required this.core});
  final CoreCall core;
  @override
  Widget build(BuildContext context) => Wrap(
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      TextButton(onPressed: null, child: Text(tr('Switched off in Maprisma Settings › AI'))),
      TextButton(onPressed: () => core('ask.settings'), child: Text(tr('Maprisma Settings › AI'))),
    ],
  );
}
