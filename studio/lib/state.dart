import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/widgets.dart';

import 'engine.dart';
import 'quick_save.dart';
import 'ui/theme.dart' show Palette;
import 'window.dart';

/// "1 save", "3 saves": a number with its noun in the right form.
String count(int n, String one, [String? many]) => '$n ${n == 1 ? one : many ?? '${one}s'}';

/// What the inspector shows.
sealed class Selection {
  const Selection();
}

/// Your files (the unsaved work at the top of the timeline).
class WorkSelected extends Selection {
  const WorkSelected();
}

/// One save.
class SaveSelected extends Selection {
  const SaveSelected(this.version);
  final String version;
}

/// Files just saved in an editor, offered for a save (the quick-save card).
class QuickSave {
  QuickSave(this.files);
  final List<String> files;
}

/// The app's state: the open space and everything shown about it. Every
/// change goes through the [Engine], so the app and the CLI always agree.
class AppState extends ChangeNotifier {
  /// `persist`: remember recent spaces on disk. `watch`: notice changes to
  /// the folder. Tests turn both off (they run without real file access).
  AppState(this.engine, {String? configDir, this.persist = true, this.watch = true, StudioWindow? window})
      : _configDir = configDir ?? _defaultConfigDir(),
        window = window ?? StillWindow() {
    this.window.onAction = _onCardAction;
  }

  final Engine engine;
  final StudioWindow window;
  final String _configDir;
  final bool persist;
  final bool watch;

  /// Light, dark, or whatever the system says. Kept apart from the rest so
  /// changing it rebuilds the theme without rebuilding on every refresh.
  final appearance = ValueNotifier<ThemeMode>(ThemeMode.system);

  // Spaces
  List<String> recent = [];
  SpaceInfo? space;
  String? get folder => space?.root;

  // What's shown
  LookResult? look;
  List<SaveInfo> history = [];
  List<DraftInfo> drafts = [];
  List<LabelInfo> labels = [];
  List<PlaceInfo> places = [];
  Selection selection = const WorkSelected();
  SaveDetail? detail;
  final Map<String, List<Segment>> strips = {};

  // Sharing and health
  SyncInfo? sync;
  String? syncError;
  CheckResult? health;
  DateTime? checkedAt;

  // Activity
  String? busy;
  final Set<String> picking = {};
  final _messages = StreamController<String>.broadcast();
  Stream<String> get messages => _messages.stream;

  Timer? _poll;
  String _signature = '';

  // Quick save
  /// Offer a save when a file is saved in its editor. Off unless turned on.
  bool quickSaveOn = false;
  QuickSaveChoices quickSaveChoices = QuickSaveChoices();
  QuickSave? quickSave;

  /// The card is the whole window (it came forward over the editor), not
  /// a card inside Studio's usual screen.
  bool cardIsWindow = false;

  /// The runner was asked to show the card, so it's asked to take it back.
  bool _cardShown = false;
  final _settle = SettleTracker();

  /// How big the window is while it's the card.
  static const cardSize = Size(460, 250);

  /// The place sync shows: origin if there is one, else the first.
  PlaceInfo? get primaryPlace {
    if (places.isEmpty) return null;
    return places.firstWhere((p) => p.name == 'origin', orElse: () => places.first);
  }

  List<WorkFile> get workFiles => (look?.files ?? []).where((f) => f.state != WorkState.unchanged).toList();
  int get unchangedCount => (look?.files ?? []).where((f) => f.state == WorkState.unchanged).length;
  int get pickedCount => (look?.files ?? []).where((f) => f.picked != PickedKind.none).length;

  /// Saves on the open draft that the primary place doesn't have yet:
  /// history is linear, so they're the newest `toSend`.
  bool isUnsent(SaveInfo s) {
    final n = sync?.toSend ?? 0;
    final i = history.indexWhere((h) => h.version == s.version);
    return i >= 0 && i < n;
  }

  void say(String message) => _messages.add(message);

  // ---------------------------------------------------------------- spaces

  /// `%APPDATA%\duh-studio` on Windows, else `$XDG_CONFIG_HOME/duh-studio`
  /// or `~/.config/duh-studio`.
  static String _defaultConfigDir() => configDirFor(Platform.environment, windows: Platform.isWindows);

  @visibleForTesting
  static String configDirFor(Map<String, String> env, {required bool windows}) {
    if (windows) {
      final appData = env['APPDATA'] ?? '${env['USERPROFILE'] ?? '.'}\\AppData\\Roaming';
      return '$appData\\duh-studio';
    }
    final home = env['HOME'] ?? '.';
    return '${env['XDG_CONFIG_HOME'] ?? '$home/.config'}/duh-studio';
  }

  // -------------------------------------------------------------- settings

  Future<void> loadSettings() async {
    try {
      final f = File('$_configDir/settings.json');
      if (!await f.exists()) return;
      final json = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      appearance.value = ThemeMode.values.firstWhere((m) => m.name == json['appearance'], orElse: () => ThemeMode.system);
      quickSaveOn = json['quickSave'] == true;
    } catch (_) {
      // A broken settings file means defaults, not a broken app.
    }
    try {
      final f = File('$_configDir/quick-save.json');
      if (await f.exists()) quickSaveChoices = QuickSaveChoices.fromJson(jsonDecode(await f.readAsString()));
    } catch (_) {
      // The same: everything is asked about again.
    }
  }

  Future<void> setAppearance(ThemeMode mode) async {
    appearance.value = mode;
    await _saveSettings();
  }

  /// Turn quick save on or off. Off closes an open card; nothing is
  /// offered or saved from an editor until it's on again.
  Future<void> setQuickSaveOn(bool on) async {
    quickSaveOn = on;
    notifyListeners();
    if (!on && quickSave != null) await closeQuickSave();
    if (on) await window.prepare();
    await _saveSettings();
  }

  Future<void> _saveSettings() async {
    if (!persist) return;
    try {
      await Directory(_configDir).create(recursive: true);
      await File('$_configDir/settings.json').writeAsString(jsonEncode({
        'appearance': appearance.value.name,
        'quickSave': quickSaveOn,
      }));
    } catch (_) {}
  }

  /// System → dark → light → system.
  Future<void> nextAppearance() => setAppearance(switch (appearance.value) {
        ThemeMode.system => ThemeMode.dark,
        ThemeMode.dark => ThemeMode.light,
        ThemeMode.light => ThemeMode.system,
      });

  Future<void> loadRecent() async {
    try {
      final f = File('$_configDir/recent.json');
      if (await f.exists()) {
        recent = (jsonDecode(await f.readAsString()) as List).cast<String>();
        notifyListeners();
      }
    } catch (_) {
      recent = [];
    }
  }

  Future<void> _remember(String root) async {
    recent = [root, ...recent.where((r) => r != root)].take(12).toList();
    if (!persist) return;
    try {
      await Directory(_configDir).create(recursive: true);
      await File('$_configDir/recent.json').writeAsString(jsonEncode(recent));
    } catch (_) {
      // Remembering is a convenience; never fail an open over it.
    }
  }

  Future<void> forgetRecent(String root) async {
    recent = recent.where((r) => r != root).toList();
    notifyListeners();
    if (!persist) return;
    try {
      await File('$_configDir/recent.json').writeAsString(jsonEncode(recent));
    } catch (_) {}
  }

  Future<bool> openSpace(String folder) => _enter(() => engine.openSpace(folder), 'Opening');
  Future<bool> startSpace(String folder) => _enter(() => engine.startSpace(folder), 'Starting a space');
  Future<bool> getSpace(String url, String dest, List<String> options) =>
      _enter(() => engine.getSpace(url, dest, options), 'Getting a copy');

  Future<bool> _enter(Future<SpaceInfo> Function() how, String what) async {
    busy = what;
    notifyListeners();
    try {
      final s = await how();
      _close();
      space = s;
      _settle.forget();
      selection = const WorkSelected();
      await _remember(s.root);
      await refresh();
      unawaited(refreshSync());
      if (watch) _poll = Timer.periodic(const Duration(milliseconds: 1500), (_) => _checkForChanges());
      return true;
    } catch (e) {
      say(explain(e));
      return false;
    } finally {
      busy = null;
      notifyListeners();
    }
  }

  void _close() {
    _poll?.cancel();
    _poll = null;
    space = null;
    look = null;
    history = [];
    drafts = [];
    labels = [];
    places = [];
    detail = null;
    strips.clear();
    sync = null;
    syncError = null;
    health = null;
    checkedAt = null;
    _signature = '';
    _settle.forget();
    quickSave = null;
    cardIsWindow = false;
    if (_cardShown) {
      _cardShown = false;
      unawaited(window.back());
    }
  }

  void closeSpace() {
    _close();
    notifyListeners();
  }

  @override
  void dispose() {
    message.dispose();
    _poll?.cancel();
    _messages.close();
    super.dispose();
  }

  // --------------------------------------------------------------- refresh

  /// Reload everything shown about the open space.
  Future<void> refresh() async {
    final f = folder;
    if (f == null) return;
    try {
      final results = await Future.wait([
        engine.look(f),
        engine.history(f, max: 500),
        engine.drafts(f),
        engine.labels(f),
        engine.places(f),
      ]);
      if (folder != f) return;
      look = results[0] as LookResult;
      history = results[1] as List<SaveInfo>;
      drafts = results[2] as List<DraftInfo>;
      labels = results[3] as List<LabelInfo>;
      places = results[4] as List<PlaceInfo>;
      space = SpaceInfo(root: space!.root, name: space!.name, draft: look!.draft);
      if (watch) _signature = (await _scan(f)).signature;
      _pruneStrips();
      final sel = selection;
      if (sel is SaveSelected) {
        if (history.any((h) => h.version == sel.version)) {
          detail ??= await engine.inspect(f, sel.version);
        } else {
          selection = const WorkSelected();
          detail = null;
        }
      }
    } catch (e) {
      say(explain(e));
    }
    notifyListeners();
  }

  void _pruneStrips() {
    final live = {for (final w in workFiles) _stripKey(w)};
    strips.removeWhere((k, _) => !live.contains(k));
  }

  String _stripKey(WorkFile w) => '${w.path}|${w.size}|${w.state.name}|${w.picked.name}';

  /// The change strip for a file in "your files", computed once per state.
  List<Segment>? stripFor(WorkFile w) {
    final key = _stripKey(w);
    final cached = strips[key];
    if (cached != null) return cached;
    if (w.state == WorkState.missing || w.picked == PickedKind.deleted) return const [];
    final f = folder;
    if (f == null) return null;
    strips[key] = const [];
    engine.compareFile(f, w.path).then((s) {
      strips[key] = s;
      notifyListeners();
    }).catchError((Object _) {});
    return null;
  }

  /// A cheap fingerprint of the folder (names, sizes, times) and of DUH's
  /// own records, to notice edits and saves made elsewhere without reading
  /// any file's contents. Also each of the folder's files, by its path in
  /// the space, with its size and time, for quick save.
  static Future<({String signature, Map<String, String> stamps})> _scan(String root) async {
    final b = StringBuffer();
    final stamps = <String, String>{};
    try {
      await for (final e in Directory(root).list(recursive: true, followLinks: false)) {
        final rel = e.path.substring(root.length).replaceAll(r'\', '/');
        final inDuh = rel.startsWith('/.duh/');
        if (inDuh && !(rel.startsWith('/.duh/refs') || rel == '/.duh/index')) continue;
        if (e is File) {
          final s = await e.stat();
          final stamp = '${s.size}:${s.modified.microsecondsSinceEpoch}';
          b.write('$rel:$stamp;');
          if (!inDuh) stamps[rel.substring(1)] = stamp;
        }
      }
    } catch (_) {}
    return (signature: b.toString(), stamps: stamps);
  }

  bool _checking = false;
  Future<void> _checkForChanges() async {
    final f = folder;
    if (f == null || _checking || busy != null || picking.isNotEmpty) return;
    _checking = true;
    try {
      final scan = await _scan(f);
      final settled = _settle.feed(scan.stamps);
      if (scan.signature != _signature) {
        _signature = scan.signature;
        await refresh();
      }
      if (settled.isNotEmpty && folder == f) await noticeSaved(settled);
    } finally {
      _checking = false;
    }
  }

  // ------------------------------------------------------------- selection

  Future<void> select(Selection s) async {
    selection = s;
    detail = null;
    notifyListeners();
    final f = folder;
    if (s is SaveSelected && f != null) {
      try {
        final d = await engine.inspect(f, s.version);
        if (selection is SaveSelected && (selection as SaveSelected).version == s.version) {
          detail = d;
          notifyListeners();
        }
      } catch (e) {
        say(explain(e));
      }
    }
  }

  /// Move the selection up (-1) or down (+1) the timeline.
  void step(int delta) {
    final order = <Selection>[const WorkSelected(), ...history.map((h) => SaveSelected(h.version))];
    final sel = selection;
    final i = sel is WorkSelected ? 0 : order.indexWhere((o) => o is SaveSelected && o.version == (sel as SaveSelected).version);
    final j = (i + delta).clamp(0, order.length - 1);
    if (j != i) select(order[j]);
  }

  // --------------------------------------------------------------- actions

  /// Run a change, then refresh. Errors become messages; returns success.
  Future<bool> _do(String what, Future<void> Function(String folder) action, {String? done, bool touchesFiles = true}) async {
    final f = folder;
    if (f == null) return false;
    busy = what;
    notifyListeners();
    try {
      await action(f);
      if (done != null) say(done);
      return true;
    } catch (e) {
      say(explain(e));
      return false;
    } finally {
      busy = null;
      // What Studio itself just wrote isn't someone saving in an editor.
      if (touchesFiles) _settle.forget();
      await refresh();
    }
  }

  Future<void> togglePick(WorkFile w) async {
    final f = folder;
    if (f == null || picking.contains(w.path)) return;
    picking.add(w.path);
    notifyListeners();
    try {
      if (w.picked != PickedKind.none && w.state != WorkState.changed) {
        await engine.unpick(f, [w.path]);
      } else {
        await engine.pick(f, [w.path]);
      }
    } catch (e) {
      say(explain(e));
    } finally {
      picking.remove(w.path);
      await refresh();
    }
  }

  Future<void> pickAll() async {
    final f = folder;
    if (f == null) return;
    final paths = workFiles
        .where((w) => w.picked == PickedKind.none || w.state == WorkState.changed)
        .map((w) => w.path)
        .toList();
    if (paths.isEmpty) return;
    picking.addAll(paths);
    notifyListeners();
    try {
      await engine.pick(f, paths);
    } catch (e) {
      say(explain(e));
    } finally {
      picking.removeAll(paths);
      await refresh();
    }
  }

  Future<void> unpickAll() async {
    final paths = workFiles.where((w) => w.picked != PickedKind.none).map((w) => w.path).toList();
    if (paths.isEmpty) return;
    await _do('Un-picking', (f) => engine.unpick(f, paths));
  }

  Future<String> suggestMessage() async {
    final f = folder;
    if (f == null) return '';
    try {
      return await engine.suggestMessage(f);
    } catch (_) {
      return '';
    }
  }

  /// The message being written for the next save.
  final message = TextEditingController();

  /// Save your work: what's picked, or everything changed if nothing is,
  /// with the message written (or the suggested one).
  Future<bool> saveWork() async {
    if (workFiles.isEmpty) {
      say('Nothing to save: no files have changed.');
      return false;
    }
    if (pickedCount == 0) await pickAll();
    final text = message.text.trim().isEmpty ? await suggestMessage() : message.text.trim();
    final ok = await save(text);
    if (ok) message.clear();
    return ok;
  }

  Future<bool> save(String message) async {
    final ok = await _do('Saving', (f) => engine.save(f, message), touchesFiles: false);
    if (ok) {
      final s = history.isNotEmpty ? history.first : null;
      say(s == null ? 'Saved' : 'Saved “${s.message.split('\n').first}”');
      unawaited(refreshSync());
    }
    return ok;
  }

  Future<bool> bringBack(String path, {String? from, String? asPath}) => _do(
        'Bringing back $path',
        (f) => engine.bringBack(f, path, from: from, asPath: asPath),
        done: asPath == null ? 'Brought back $path' : 'Saved a copy of $path as $asPath',
      );

  Future<bool> startDraft(String name, {String? at, bool open = true}) => _do('Starting draft $name', (f) async {
        await engine.startDraft(f, name, at: at);
        if (open) await engine.openDraft(f, name);
      }, done: open ? 'Opened the new draft $name' : 'Started draft $name');

  Future<bool> openDraft(String name) async {
    final ok = await _do('Opening $name', (f) => engine.openDraft(f, name), done: 'Opened draft $name');
    if (ok) {
      selection = const WorkSelected();
      unawaited(refreshSync());
    }
    return ok;
  }

  Future<bool> deleteDraft(String name) => _do('Deleting $name', (f) => engine.deleteDraft(f, name), done: 'Deleted draft $name');
  Future<bool> renameDraft(String name) => _do('Renaming', (f) => engine.renameDraft(f, name), done: 'Renamed the draft to $name');
  Future<bool> addLabel(String name, String version) =>
      _do('Labelling', (f) => engine.addLabel(f, name, version), done: 'Labelled it $name');
  Future<bool> removeLabel(String name) => _do('Removing label', (f) => engine.removeLabel(f, name), done: 'Removed label $name');

  Future<bool> rewind(String version, RewindMode mode) async {
    final ok = await _do('Rewinding', (f) => engine.rewind(f, version, mode), done: 'Rewound');
    if (ok) {
      selection = const WorkSelected();
      unawaited(refreshSync());
    }
    return ok;
  }

  Future<bool> addPlace(String name, String url, List<String> options) async {
    final ok = await _do('Adding $name', (f) => engine.addPlace(f, name, url, options), done: 'Added the place $name');
    if (ok) unawaited(refreshSync());
    return ok;
  }

  Future<bool> removePlace(String name) => _do('Removing $name', (f) => engine.removePlace(f, name), done: 'Removed the place $name');

  Future<void> refreshSync() async {
    final f = folder;
    final p = primaryPlace;
    if (f == null || p == null) {
      sync = null;
      notifyListeners();
      return;
    }
    try {
      sync = await engine.syncStatus(f, p.name);
      syncError = null;
    } catch (e) {
      sync = null;
      syncError = explain(e);
    }
    notifyListeners();
  }

  Future<bool> send({String? place, String? draft, bool force = false}) async {
    final p = place ?? primaryPlace?.name;
    if (p == null) return false;
    final ok = await _do('Sending to $p', (f) async {
      final t = await engine.send(f, p, draft: draft, force: force);
      say(t.saves == 0 ? '$p already had everything' : 'Sent ${count(t.saves, 'save')} to $p/${t.draft} (${_bytes(t.bytes)})');
    });
    await refreshSync();
    return ok;
  }

  Future<bool> receive({String? place, String? draft, String? into}) async {
    final p = place ?? primaryPlace?.name;
    if (p == null) return false;
    final ok = await _do('Receiving from $p', (f) async {
      final t = await engine.receive(f, p, draft: draft, into: into);
      say(t.saves == 0 ? 'Nothing new from $p' : 'Received ${count(t.saves, 'save')} into ${t.draft} (${_bytes(t.bytes)})');
    });
    await refreshSync();
    return ok;
  }

  Future<CheckResult?> check({String? place}) async {
    final f = folder;
    if (f == null) return null;
    busy = place == null ? 'Checking every save' : 'Checking $place';
    notifyListeners();
    try {
      final r = await engine.check(f, place: place);
      if (place == null) {
        health = r;
        checkedAt = DateTime.now();
      }
      return r;
    } catch (e) {
      say(explain(e));
      return null;
    } finally {
      busy = null;
      notifyListeners();
    }
  }

  Future<List<JournalItem>> journal() async {
    final f = folder;
    final d = space?.draft;
    if (f == null || d == null) return [];
    try {
      return await engine.journal(f, d);
    } catch (e) {
      say(explain(e));
      return [];
    }
  }

  // ------------------------------------------------------------ quick save

  /// Files that were just saved in an editor (changed, then held still).
  /// Those turned off are dropped, those set to always are saved straight
  /// away, and the rest are offered on the card: one card, which files
  /// saved later join.
  Future<void> noticeSaved(Iterable<String> paths) async {
    final root = folder;
    if (root == null || !quickSaveOn) return;
    final shown = {for (final w in workFiles) w.path: w};
    final fresh = [
      for (final p in paths)
        if (shown[p] case final w? when w.state != WorkState.missing && !leftBehind(p)) p,
    ]..sort();
    final always = [for (final p in fresh) if (quickSaveChoices.choiceFor(root, p) == QuickSaveChoice.always) p];
    final ask = [for (final p in fresh) if (quickSaveChoices.choiceFor(root, p) == null) p];
    if (always.isNotEmpty && busy == null) {
      await _quickSave(always, '', done: (name) => 'Saved $name without asking, as you chose');
    }
    if (ask.isEmpty) return;
    final open = quickSave;
    if (open != null) {
      quickSave = QuickSave([...open.files, ...ask.where((p) => !open.files.contains(p))]);
      notifyListeners();
      if (_cardShown) await window.updateCard(cardText());
      return;
    }
    quickSave = QuickSave(ask);
    notifyListeners();
    _cardShown = true;
    final place = await window.becomeCard(cardSize, cardText());
    if (quickSave == null) {
      // Closed while the window was still moving; closing already asked
      // for it back, but the runner may have been mid-way.
      await window.back();
      return;
    }
    cardIsWindow = place == CardPlace.window;
    notifyListeners();
  }

  /// The words on the card, and the colors Studio is showing, for a runner
  /// that draws the card itself.
  CardText cardText() {
    final files = quickSave?.files ?? const <String>[];
    final words = CardWords(files, alsoPickedForCard);
    final dark = switch (appearance.value) {
      ThemeMode.dark => true,
      ThemeMode.light => false,
      ThemeMode.system => WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark,
    };
    final p = dark ? Palette.dark : Palette.light;
    String hex(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
    return CardText(
      title: words.title,
      subtitle: words.subtitle,
      hint: words.hint,
      always: words.always,
      never: words.never,
      colors: {
        'panel': hex(p.panel),
        'text': hex(p.text),
        'muted': hex(p.muted),
        'faint': hex(p.faint),
        'accent': hex(p.accent),
        'onAccent': hex(p.onAccent),
        'line': hex(p.line),
        'field': hex(p.raised),
      },
    );
  }

  /// Files picked earlier that the card's save would take along.
  int get alsoPickedForCard {
    final files = quickSave?.files ?? const <String>[];
    return workFiles.where((w) => w.picked != PickedKind.none && !files.contains(w.path)).length;
  }

  /// What the person did on a card the runner showed (its own card over
  /// the editor, or a notification).
  void _onCardAction(CardAction action, String message) {
    if (quickSave == null) return;
    switch (action) {
      case CardAction.save:
        if (busy == null) saveQuickSave(message);
      case CardAction.close:
        closeQuickSave();
      case CardAction.always:
        chooseQuickSave(QuickSaveChoice.always);
      case CardAction.never:
        chooseQuickSave(QuickSaveChoice.never);
      case CardAction.open:
        // The runner brought Studio forward; the card is inside it.
        break;
    }
  }

  /// Save the card's files, with [message] or the suggested one, and close it.
  Future<bool> saveQuickSave(String message) async {
    final q = quickSave;
    if (q == null) return false;
    final ok = await _quickSave(q.files, message);
    if (ok) await closeQuickSave();
    return ok;
  }

  /// Close the card; the files stay changed, for the usual Save.
  Future<void> closeQuickSave() async {
    quickSave = null;
    cardIsWindow = false;
    notifyListeners();
    if (_cardShown) {
      _cardShown = false;
      await window.back();
    }
  }

  /// Remember [choice] for the card's files, and act on it: always also
  /// saves them now, never closes the card.
  Future<void> chooseQuickSave(QuickSaveChoice choice) async {
    final q = quickSave;
    final root = folder;
    if (q == null || root == null) return;
    for (final p in q.files) {
      quickSaveChoices.set(root, p, choice);
    }
    await _rememberQuickSaveChoices();
    if (choice == QuickSaveChoice.always) {
      await saveQuickSave('');
    } else {
      await closeQuickSave();
    }
  }

  /// Ask about [path] again when it's saved in an editor.
  Future<void> forgetQuickSaveChoice(String path) async {
    final root = folder;
    if (root == null) return;
    quickSaveChoices.set(root, path, null);
    await _rememberQuickSaveChoices();
    notifyListeners();
  }

  Future<bool> _quickSave(List<String> files, String message, {String Function(String name)? done}) async {
    var text = message.trim();
    final ok = await _do('Saving', (f) async {
      await engine.pick(f, files);
      if (text.isEmpty) text = await engine.suggestMessage(f);
      await engine.save(f, text);
    }, touchesFiles: false);
    if (ok) {
      final name = files.length == 1 ? files.single.split('/').last : count(files.length, 'file');
      say(done?.call(name) ?? 'Saved “${text.split('\n').first}”');
      unawaited(refreshSync());
    }
    return ok;
  }

  Future<void> _rememberQuickSaveChoices() async {
    if (!persist) return;
    try {
      await Directory(_configDir).create(recursive: true);
      await File('$_configDir/quick-save.json').writeAsString(jsonEncode(quickSaveChoices.toJson()));
    } catch (_) {}
  }

  static String _bytes(int n) {
    if (n >= 1000000) return '${(n / 1e6).toStringAsFixed(1)} MB';
    if (n >= 1000) return '${(n / 1e3).toStringAsFixed(1)} KB';
    return '$n B';
  }
}
