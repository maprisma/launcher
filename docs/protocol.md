# App Manager protocol (version 1)

GUI (`flutter_app`) ↔ core (`packages/appmanager_core`, in a background isolate).
A request is `{"id", "protocol": 1, "method", "params"}`, the answer `{"id", "result"}` or
`{"id", "error": {"code", "message"?}}`. Requests ≤ 64 KiB, answers ≤ 4 MiB.

| Route | Params | Result |
|---|---|---|
| `core.hello` | — | `version`, `protocol`, `desktop`, `imported` (what the first start copied) |
| `desktop.look` | — | `desktop` (omarchy, gnome, cosmic, generic), `colors` (background, foreground, accent, selection, muted, red, yellow, orange, green; empty on generic), `rounding` (px or null), `icon_theme`, `fonts` (`ui`, `mono`: the desktop's interface and monospace families, each left out when unknown) |
| `apps.list` | — | `apps`: the scan (keys as launcher_core.parse_desktop_files) plus `key`, `icon_file`, `hidden`, `group`, `origin`, `roles`; `icon_theme`; the groups |
| `apps.launch` | `key` | `started`; errors `unknown_app`, `launch_failed` |
| `apps.action` | `key`, `action` | as apps.launch, for one of the entry's own actions |
| `apps.sections` | `view` (groups, origin), `keys` (the shown entries, in order) | `sections` [{`id`, `keys`}], plus the groups |
| `apps.hide` | `proposal`?, `key`, `hidden` | `hidden` |
| `apps.facts` | — | `facts`: {app key: size, package, version, … (details.app_facts)} |
| `apps.running` | — | `running` (app keys), `config_stamp` (groups/hidden/settings disk stamp for live reload); on Omarchy and COSMIC also `states` {key: `active` (open windows) or `background`} |
| `apps.windows` | `key` | `windows` (the app's Hyprland or COSMIC windows: `address`, `title`, `workspace`; empty on desktops without a window source) |
| `apps.close` | `key`, `address`? (one window `apps.windows` listed; none: all) | `closed` (how many of the app's windows were asked to close, as their ✕); `not_available` without Hyprland/COSMIC window management |
| `window.focus` | `address` (one `apps.windows` just listed) | `focused`; `not_found`, `focus_failed` |
| `apps.open_floating` | `key` | `started` (Hyprland exec with float); `launch_failed` |
| `apps.open_on_workspace` | `key`, `workspace` (int) | `started`; `bad_params`, `launch_failed` |
| `workspaces.list` | — | `workspaces` (in use, with their apps), `free` (the next empty one) |
| `window.popup` | `width`, `height` | Omarchy: the popup floated and centred (`placed`); elsewhere `placed` false |
| `term.start` | `proposal`?, `action` (`install` + `manager`, `package` from the last search; `uninstall` + `key`; `uninstall_all` + `keys`, `manager`: that manager's packages of the combined plan, minus blocked ones, in one line; `system`), `cols`?, `rows`? | `id`, `command` (shown); the program runs in a pseudo terminal (setsid -w -c, sudo asks there); `not_found`, `not_terminal` (nothing needs a terminal / the desktop's own updater), `no_pty`, `busy` (4 at once) |
| `term.read` | `id` | `data` (base64, the output since the last read, at most 1 MiB kept), `ended`, `code` |
| `term.write` / `term.resize` / `term.close` | `id` + `data` (base64, ≤ 64 KiB) / `cols`, `rows` / — | `accepted`, `ended` / `resized` / `closed` (a running program gets a hangup) |
| `apps.quit_check` | `key` | `label`: the app's own tray Quit entry (StatusNotifierItem menu), or null |
| `apps.quit` | `key` | `clicked` (that entry, looked up again; we never end processes); `no_quit`, `quit_failed` |
| `admin.state` | — | `enabled` (this login session), `available` (pkexec and a session to tie it to) |
| `admin.enable` | `on` | `enabled`; turning it on asks polkit for the password first (`not_confirmed`) |
| `apps.admin_check` / `apps.admin_launch` | `key` | `can` / `started`; `not_enabled`, `launch_failed` |
| `apps.uninstall_plan` | `key` | `kind` (null, `flatpak`, `package` + `manager`, `webapp`, `omarchy` + `how`, `trash`), `what`, `warnings`, `needed_by` (packages: installed packages that still need it) |
| `apps.uninstall` | `proposal`?, `key` | what the plan said: started in a terminal, or done |
| `apps.uninstall_all_plan` | `keys` | `packages` (per `manager`: `what` (each once), `apps`, `omarchy`), `blocked` (`what`, `needed_by`, `apps`: other installed packages still need it, pacman would refuse), `others` (no terminal: trash, Flatpak, Omarchy entries), `skipped` (web apps, nothing owns it) |
| `updates.check` | `force`? | `apps` {desktop path: [package, old, new]}, `flatpaks` {key: …}, `appimages` {key: release details}, `appimage_unknown` {key: reason}, `appimage_restorable` [keys], `checked` |
| `updates.flatpak` | `proposal`?, `key` | the updates; `bad_params`, `update_failed` |
| `updates.appimage` | `proposal`?, `key` | installs a verified newer AppImage from embedded GitHub update information at its existing path, keeping the previous binary as `.bak`; `no_update`, `busy`, `update_failed` |
| `updates.appimage_restore` | `proposal`?, `key` | swaps the previous AppImage back into its existing path; `busy`, `restore_failed` |
| `updates.system` | `proposal`? | `started` (the desktop's own updater); `no_updater` |
| `packages.managers` | — | `managers` [{`id`, `label`, `program`, `enabled`}]: the installed package managers, then always `{id: github, label: GitHub, program: "", enabled}` — the app source switch `github_source` (setting, default true; Settings › App sources). With it off, `packages.search` and `ask.run` make no GitHub lookups (`github_unavailable` false), web discovery is skipped, an explicit GitHub request answers `github_off`, and `packages.install_plan` refuses `manager: github` (`not_found`). Results of `packages.search` and `ask.run` are ranked by name match to the queries (exact package/app name or its last id part first, then prefix, contains, description-only), equal matches in the managers' order; `ask.run` puts the AUR after official packages of the same match |
| `packages.search` | `query` | `results` of the enabled managers and public GitHub repositories (`manager: github`, `installable`), `github_unavailable` (GitHub failed; package results kept) |
| `packages.install_plan` / `packages.install` | `proposal`?, `manager`, `package` (from the last search) | `argv`, `command` (shown), `aur`, `github`? (a checksum-verified AppImage into `~/Applications`) / `started`; `not_found`, `no_terminal` |
| `ask.helpers` | — | `helpers` [{`command` (the helper id: every agent of Maprisma's helpers catalog with an `ask` — `/usr/lib/maprisma/data/helpers.json` when at least as new as the shipped copy — in its order; claude, codex, agy, pi and hermes with the Launcher's own stricter setups and always listed, other catalog agents only when installed; then `pi:<provider>/<model>` for pi's other models), `name`, `installed`, `signed_in` (a catalog agent: when installed), `model_server`? + `address`? (pi or Hermes with a model server on a loopback address, `host:port`; still an AI agent; no helper is promised to keep a question on this PC, the Ask page names the helper and this address with a note that it may pass the question on; a server that is down is an `ask.run` error such as "Ollama is not running.", nothing is started), `catalog`? (run by the catalog's argv), `verified` (false: "(untested)"), `login`, `note`}], `choice` (the shared choice of all Maprisma apps, `${XDG_CONFIG_HOME:-~/.config}/maprisma-ai/settings.json` key `helper`: `auto` or an id; missing/invalid = `auto`; before that file exists, the Launcher's former `ask_helper`), `chosen` (the id it means now: when `choice` is `auto`, the first installed that seems signed in, else the first installed; when `choice` names a helper, that helper only if installed, else null — never falls back to another helper), `missing`? (display name of `choice` when `choice` is not `auto` and `chosen` is null), `web_search` (the shared file's boolean `web_search`, set in Maprisma Settings › AI; missing/invalid = false), `web_helpers` (helper ids with a web-only mode: `claude`), `shared_file` |
| `ai.helper.set` | `helper` (`auto` or an id matching `^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,160}$`) | writes the shared choice (other keys kept; tmp + rename, folder 0700, file 0600) and answers as `ask.helpers`; `bad_params`, `write_failed` |
| `ask.rules` | — | current shared rules: `level`, `actions`, `sources`, `folders`, `broken`; reads again on each call |
| `ask.settings` | — | `started`: detached `maprisma-settings --page ai`, argv without a shell |
| `ask.run` | `helper` (optional for an explicit GitHub request), `request`, `answer`?, `language`? | explicit GitHub listing/install requests or repository URLs search public repository names and descriptions (an installed helper may suggest close spelling corrections, checked lexically): picks include repositories without installers (`installable: false`, Open via `open.url`); compatible checksummed AppImage picks have `installable: true`, `manager: github`, `repository`, `asset`, `url`, `sha256`; `source: github`; API errors: `github_failed`. General searches include GitHub too (`github_unavailable` on a partial failure). Web discovery (below): `web: true`, `web_found` [{`site`?, `repository`}]; an install answer with no picks carries `web_search` `off` / `unsupported`. Otherwise the checked answer: `action` install (`picks`, `installed`, `summary`), `manage` (`summary`, `steps`: validated internal MCP tool calls for groups/dock/settings, `proposal`, `already_done`?), remove / update / explain / hide / unhide (`apps`), list_hidden (`apps`: the hidden ones, from the core), shortcuts (`apps`; none named: every app with a shortcut, from the core), remove_shortcut (`apps`, `shortcut` label to mark), add_shortcut (`apps`: one, `mods`, `key`? — a proposal the shortcut card presets), update_system, clarify (`question`, `choices`), redirect (`hint`); `no_helper` (with a message naming the unavailable helper when one was requested or chosen; never substitutes another helper), `helper_failed` (with the reason) |
| `ask.manage_apply` | `proposal`?, `steps` ([{`tool`, `arguments`}]) | applies validated Ask AI internal management steps via the shared MCP tool dispatcher (creating/renaming/deleting/reordering/toggling groups, moving apps into groups, pinning/unpinning dock apps, or changing safe launcher settings); gated by `launcher.groups` when `proposal` is present; returns `applied`, `groups`, `settings` |
| `ask.cancel` / `ask.signin` | — / `command` | `cancelled` / `started` (the helper's login in a terminal; `bad_params` for a catalog agent, which has no login here) |
| `icons.search` | `key`, `query` | `theme` [{`name`, `file`}], `online` [{`collection`, `slug`, `url`}] |
| `icons.preview` | `url` (one just found), `color`? | `file` |
| `icons.set` / `icons.reset` | `key`, `name` or `url`, `color`? / `key` | `set` / `reset`; `not_found`, `download_failed` |
| `open.url` | `url` (http/https only) | `started`; `bad_params`, `no_opener` |
| `plugins.list` | — | Omarchy shell plugins: `plugins` [{`plugin_id`, `name`, `description`, `version`, `bar_widget`, `in_bar`, `openable`, `removable`, `plugin_dir`, `behind`?}] |
| `plugins.open` / `plugins.bar` | `plugin_id` / + `placed`, `section`? | `opened` / `done`; `open_failed`, `bar_failed` |
| `plugins.remove_plan` / `plugins.remove` | `plugin_id` | `note` (link, backup, deleted, loses), `loses_work`, counts / `removed` |
| `plugins.updates` / `plugins.update` | `force`? / `plugin_id` | `behind` {id: commits} / `updated`; `update_failed` |
| `groups.get` | — | `groups` [{`id`, `name`, `builtin`, `new`}], `collapsed`, `origins` |
| `groups.place` | `key`, `group`, `target`?, `after`? | the groups; refusals as `refused` with the reason |
| `groups.add` | `name`, `key`? | the groups, `result` = new id |
| `groups.rename` / `groups.delete` / `groups.move` / `groups.reorder` / `groups.toggle` | `id` (+ `name` / `delta` ±1 / `target`, `after`) | the groups |
| `shortcuts.state` | `key`, `mods`? (the key map's modifiers), `action`?, `editing`? ({`mods`, `key`, `action`, `external`}: the shortcut being changed), `fresh`? (read the desktop again) | `available`, `desktop` (GNOME, COSMIC, Omarchy; null on generic), `default_mods`, `actions`, `shortcuts` [{`mods`, `key`, `then`?, `label`, `source` (launcher, external), `action`, `replaces`, `duplicate` / `file`, `description`, `issue`? (`unregistered`, `stale`)}], `disabled` [{…, `description`, `source`}], then `keys` [{`key`, `label`, `level`, `owner`}] for every key of the map (with `mods`) or `suggestions` (without) |
| `shortcuts.set` | `proposal`?, `key`, `mods`, `combo_key` (one of the key map's keys), `action`?, `editing`? | `saved`, `level`, `owner`; `refused` when the key already does this, `not_available`, `not_applied` (the desktop refused it; nothing changed) |
| `shortcuts.remove` / `shortcuts.disable` / `shortcuts.restore` | `proposal`?, `key`, `combo` {`mods`, `key`, `then`?} | `saved`; `not_found` |
| `shortcuts.sync` | — | `saved`; `not_available`, `not_applied` (re-applies all saved shortcuts to the current desktop) |
| `shortcuts.labels` | — | `labels`: {app key: [combo labels]} of the launcher's shortcuts |
| `shortcuts.default_mods` | `mods` (empty: back to Super + Shift) | `default_mods` |
| `dock.state` | — | `settings` (dock_*: dock_core.settings), `bar` (Omarchy: shell.json's edge; null elsewhere), `edge` (never the bar's; off Omarchy the setting), `sizes` {`band`, `item`, `room`, `grow`}, `available` (a layer-shell desktop with a window list — Omarchy or any Hyprland, KDE Plasma or COSMIC on Wayland — and gtk-layer-shell), `reason` (`no_layer_shell_desktop` GNOME, `x11_session`, `no_window_backend` Sway and the rest, `no_layer_shell` package missing), `windows` (`hyprland`, `toplevels`), `omarchy_dock`? (Omarchy with its own dock installed: {`visibility`, `position`} from shell.json), `conflict` (ours on, Omarchy's not off, the same edge), `look` (empty while unavailable), `indicator_color`, `corners`, `watch` (files the dock follows; shell.json only on Omarchy) |
| `dock.set` / `dock.reset` | `key`, `value` (a dock_* setting; not `dock_pinned`) / — | the state; `bad_params` |
| `dock.pin` | `key`, `pinned`? (false: unpin) | `pinned` (desktop ids, in order) |
| `dock.move` | `id`, `target` (both pinned), `after`? | `pinned`; `not_found` |
| `dock.items` | `rescan`? | `items` [{`key`, `desktop_id`, `name`, `icon_file`, `actions` (≤ 6), `pinned`, `windows` (Hyprland addresses or COSMIC/KDE toplevel ids, last focused first), `new_window_action`}], `active` (focused window) |
| `dock.activate` | `key` | `focused` (its next window, from a fresh window list) or `started`; `focus_failed`, `launch_failed` |
| `dock.close` | `key` | `closed` (windows asked to close) |
| `dock.start` / `dock.open_manager` | — | `started` (`maprisma-launcher --dock` only when on and available, else `reason`; `--toggle`) |
| `dock.omarchy_off` | — | the state after `omarchy-dock visibility off` (argv, no shell, 10 s); Omarchy only, only on the user's click in Settings › Dock (not an MCP tool); `not_available`, `failed` |
| `settings.get` / `settings.set` / `settings.reset` | — / `key`, `value` / — | the checked settings; `bad_params` when a value does not fit |

Errors: `bad_request`, `unknown_route`, `bad_params`, `unknown_app`, `refused` (with `message`), `internal`.

Shortcut levels (`keys[].level`): `free`, `same` (already opens this), `retarget` (opens another action of this
app), `launcher` (another app's launcher shortcut: it moves), `custom` (the user's own shortcut), `desktop` (the
desktop's default: GNOME, COSMIC, Omarchy). Modifiers are SUPER, SHIFT, CTRL, ALT; keys only those of the key map
(`keyMapRows` in shortcuts.dart); actions only the entry's own.

COSMIC window routes use the bundled `maprisma-launcher-windows` helper (then PATH),
with bounded output and a deadline. It uses ext-foreign-toplevel-list and COSMIC
toplevel info/management, waits up to 500 ms for the initial info batch, and
returns stable opaque identifiers in the existing `address` field. Identifiers
must be nonempty, at most 512 characters, and contain no control characters.
Focus accepts only a previously listed id; close re-reads windows and only
closes those belonging to the requested app.

COSMIC matches app_id case-insensitively against desktop_id (without .desktop),
StartupWMClass, or the Exec basename. Terminal-command entries never claim
a terminal window; their running command gives them `background` state.
`active` means an open window, including unfocused windows on other workspaces.
The Running card/section and footer Running filter select only `active` when
states are supplied, while background marks remain in ordinary groups.
GNOME/generic retain process-based running selection without states. If the
COSMIC helper is missing or unavailable, states are omitted and process-based
selection is used until a window snapshot can be obtained.

App search uses bounded spacing/hyphen alternatives (search_terms.dart). `packages.search` and Ask AI include public GitHub repositories (no credentials; metadata cached for five minutes, at most 40 entries). Only x86_64/arm64 AppImages of the latest stable release with a published `sha256:` asset digest are installable; the download is checked with `sha256sum` and linked into `~/Applications` without replacing a file or running it.

Web discovery is a shared setting, not a per-question switch: `web_search: true` in `maprisma-ai/settings.json` (Maprisma Settings › AI) and a helper with a web-only mode (only Claude Code: `--tools WebSearch,WebFetch`, `--allowedTools WebSearch,WebFetch`, hooks and MCP still off). Then `ask.run` asks the web when an install request found nothing in the packages and on GitHub, or straight away when the request names a website (a URL or a domain, not github.com). The helper may only name `https://github.com/owner/repo` identities and the page it found them on; the core resolves their latest stable release itself and the GUI shows "Found on the web: site → github.com/owner/repo" and the usual install review. Web answers never supply commands or download links. Setting off: `web_search: off`; another helper: `web_search: unsupported` (Codex's `--search` and Antigravity have no web-only mode).

Downloaded AppImages are also a `packages.search` / `ask.run` source with
`manager: "local"`, `package` equal to the exact listed filename, derived `name`,
`size` (bytes), and `installable: true`. Downloads is read from the regular,
non-symlink `~/.config/user-dirs.dirs` (64 KiB maximum), otherwise `~/Downloads`.
The scan examines at most 50 immediate entries, accepts user-owned regular files
up to 2 GiB by `.AppImage` / `.appimage` suffix or ELF + type-2 magic, and excludes
installed filenames or SHA-256 matches in the standalone AppImage directories.

`packages.install_plan` accepts listed local ids and retains a review snapshot;
it returns `local: true`, `source`, `size`, `sha256`, `uid`, `destination`
(`~/Applications/<filename>`), an empty `argv`, and a human-readable `command`.
`packages.install` for local requires that snapshot and runs directly without a
terminal or network. It rechecks the opened source's ownership, type, size and
SHA-256, copies to a staging file on the destination filesystem, fsyncs, chmods
755 and atomically renames without replacing an existing destination. Identical
destinations are accepted; differing destinations are refused. Changed sources
return `local_install_failed` with reason `the file changed since the review`.
Success returns `{started: true, installed: true}` and rescans standalone apps.

## Shared Ask AI rules and provenance

Contract: [Settings' ask-ai-rules.md](../../maprisma-settings/docs/ask-ai-rules.md).
`ask.run` attaches a random, session-only core-issued `proposal` to each install
pick. Installed-app actions (including mutation controls inside shortcut and
hidden-app lists) return `proposals: {appKey: id}`. Update answers also return
`system_proposal` for the whole-system button. Each id binds the action id(s),
target (exact package filename/id or app key, `system` for system updates), and
install source. It survives reviews, shortcut edits, batch operations, embedded
terminals and outside-terminal fallbacks. Manual operations omit `proposal`.

Every execution route annotated above checks the id, action, target and source
and re-reads the rules. It checks again after asynchronous preparation, before
the first change (including AppImage downloads and shortcut desktop snapshots).
`packages.install_plan` carries provenance through review but does not execute
or log a step. Unknown, mismatched, expired (after core restart) or disabled
proposals return `ask_ai_blocked` with message exactly
`Switched off in Maprisma Settings › AI` and append `blocked` to the shared log.

For `term.start` with `action: uninstall_all`, `proposal` is a map `{appKey: id}`
covering every requested `keys` member, rather than one unbound batch id. The
combined plan still excludes packages needed by other apps. After preparation,
only the selected manager group's executed targets are logged, each with its own
proposal as `op`. Other steps accept a single string id.

Mapping: installs → `launcher.install` (sources pacman/aur/apt/dnf/zypper/flatpak/
snap/github/local); uninstall → `launcher.remove`; per-app updates and restore →
`launcher.update`; whole-system update → `launcher.update_system`; hide/unhide →
`launcher.hide`; all four shortcut changes → `launcher.shortcuts`; internal
group/dock/setting organization (`ask.manage_apply`) → `launcher.groups`. All action
switches in a proposal must allow execution. `ask.rules` supplies the GUI's
current display state; disabled actions stay visible with the shared-settings
link. Execution always checks the latest state independently of that display.

Rules live in `${XDG_CONFIG_HOME:-~/.config}/maprisma-ai/settings.json`.
Missing file/key means review/default allow; unreadable, oversized (>64 KiB) or
malformed data is restrictive. Explicit JSON nulls are malformed (unlike absent
keys), including null maps, levels and `ask_ai`. Unknown ids are ignored.
Downloads off prevents both Ask-only scan paths and blocks previously issued
local-install proposals, including cached reviews. Manual Install apps search
and execution remain available. Source switches do not hide discoveries.

The helper writer takes libc `flock(LOCK_EX)` on persistent `settings.lock`,
reads under the lock, refuses an existing unreadable/malformed file, writes a
0600 O_EXCL temp, fsyncs and renames. Other keys are preserved. Actions use
`${XDG_STATE_HOME:-~/.local/state}/maprisma-ai/actions.jsonl`, with persistent
`actions.lock` and the same libc flock. Owned regular descriptors are opened
O_NOFOLLOW; complete UTF-8 records use `time`, `op`, `app: launcher`, `action`,
`target` (max 200 characters), `result`. Rotation (>1000 lines or 1 MiB) keeps
500 complete lines under the lock, with a synced exclusive temp and rename.
Logging failures never prevent execution. Direct work logs `done`/`failed`;
terminal handoff logs `started`. Embedded-terminal polling records known
`done`/`failed` outcomes once; closing a running terminal logs `cancelled`.
Detached terminal outcomes remain `started` because they cannot be observed.
Merely displaying a disabled action or cancelling an unexecuted review creates
no log entry.

## MCP server (stdio)

`maprisma-launcher mcp [--config-dir PATH]` (which execs bundled `lib/maprisma-launcher-core mcp`)
and `maprisma-launcher-core mcp [--config-dir PATH]` expose a local JSON-RPC 2.0 MCP server over
stdin/stdout (`protocolVersion: "2024-11-05"`, 256 KiB max line length, `additionalProperties: false`).
Config mutations share `config.lock` (`flock`) with the GUI, and `apps.running` includes `config_stamp`
so an open Launcher window reloads changes automatically.

Tools (15): `launcher_apps_list`, `launcher_apps_hide`, `launcher_apps_launch`, `launcher_groups_list`,
`launcher_groups_create`, `launcher_groups_rename`, `launcher_groups_delete`, `launcher_groups_move_apps`,
`launcher_groups_reorder`, `launcher_groups_toggle`, `launcher_dock_state`, `launcher_dock_pin`,
`launcher_shortcuts_list`, `launcher_settings_get`, `launcher_settings_set`.

Ask AI's `manage` action shares the internal-management subset of these tools (`launcher_groups_*`,
`launcher_dock_pin`, `launcher_settings_set`) and executes reviewed proposals through the same
dispatcher via `ask.manage_apply`.
