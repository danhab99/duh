/// Quick save's rules: which files count as just saved in an editor, which
/// editor that probably was, and what the person said about each file.
/// Nothing here touches the screen or the engine. The spec is the "Quick
/// save" part of docs/studio/DESIGN.md.
library;

/// What an editor leaves next to the real file (backups, temporary copies,
/// lock files), which no one means to save. Paths use `/`.
bool leftBehind(String path) {
  final parts = path.split('/');
  final name = parts.last;
  final lower = name.toLowerCase();
  if (parts.any((p) => _autosaveFolder.hasMatch(p))) return true;
  if (name.endsWith('~') || name.startsWith('~\$') || name.startsWith('.~lock.')) return true;
  if (lower == '.ds_store' || lower == 'thumbs.db' || lower == 'desktop.ini') return true;
  return _leftBehindName.hasMatch(lower);
}

final _autosaveFolder = RegExp(r'^(autosaves?|auto-?save|backups?)$', caseSensitive: false);
final _leftBehindName = RegExp(
  r'(\.blend\d+'                 // Blender's numbered backups
  r'|\.fcbak|\.fcstd\d+'         // FreeCAD's
  r'|\.tmp|\.temp|\.bak|\.swp|\.swo|\.part|\.crdownload'
  r'|\.kra-autosave\.kra|\.autosave)$',
);

/// The editor a file probably came from, from its extension, to say "you
/// saved it in Blender". `null` when it's anyone's guess.
String? editorFor(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0) return null;
  return _editors[path.substring(dot + 1).toLowerCase()];
}

const _editors = {
  'blend': 'Blender',
  'psd': 'Photoshop',
  'psb': 'Photoshop',
  'fcstd': 'FreeCAD',
  'kra': 'Krita',
  'xcf': 'GIMP',
  'ai': 'Illustrator',
  'indd': 'InDesign',
  'aep': 'After Effects',
  'prproj': 'Premiere Pro',
  'afphoto': 'Affinity Photo',
  'afdesign': 'Affinity Designer',
  'afpub': 'Affinity Publisher',
  'clip': 'Clip Studio Paint',
  'ma': 'Maya',
  'mb': 'Maya',
  'max': '3ds Max',
  'c4d': 'Cinema 4D',
  'hip': 'Houdini',
  'hiplc': 'Houdini',
  'skp': 'SketchUp',
  'f3d': 'Fusion',
  'sldprt': 'SolidWorks',
  'sldasm': 'SolidWorks',
  'kdenlive': 'Kdenlive',
  'drp': 'DaVinci Resolve',
  'aup3': 'Audacity',
  'als': 'Ableton Live',
  'flp': 'FL Studio',
  'rpp': 'REAPER',
};

/// Notices files that changed and then held still. Fed what the folder
/// looks like (path -> size and time) at each look; a file counts once it
/// changed in one look and was the same in the next, since big files are
/// written a piece at a time.
class SettleTracker {
  Map<String, String>? _last;
  final Set<String> _moving = {};

  /// The files that just settled.
  Set<String> feed(Map<String, String> stamps) {
    final last = _last;
    _last = stamps;
    if (last == null) return {};
    final settled = <String>{};
    for (final MapEntry(key: path, value: stamp) in stamps.entries) {
      if (last[path] != stamp) {
        _moving.add(path);
      } else if (_moving.remove(path)) {
        settled.add(path);
      }
    }
    _moving.removeWhere((p) => !stamps.containsKey(p));
    return settled;
  }

  /// Start over: the next look is what the folder is, not a change. For
  /// when Studio itself changed files (bringing one back, rewinding).
  void forget() {
    _last = null;
    _moving.clear();
  }
}

/// What the card says, for [files] just saved, with [alsoPicked] other
/// files picked earlier (they go in the same save). The same words wherever
/// the card is drawn: in Studio, or by a runner over the editor.
class CardWords {
  CardWords(List<String> files, int alsoPicked)
      : title = files.length == 1
            ? 'Save ${_name(files.single)} in DUH?'
            : 'Save these ${files.length} files in DUH?',
        subtitle = [
          _savedIn(files),
          if (alsoPicked > 0) 'Also saves $alsoPicked ${alsoPicked == 1 ? 'file' : 'files'} you picked earlier.',
        ].join(' '),
        // The suggested message's first line, as it will be once the files
        // are picked (asking DUH before picking says "Nothing changed").
        hint = 'What changed? Empty: “Update ${files.length + alsoPicked} ${files.length + alsoPicked == 1 ? 'file' : 'files'}”',
        always = files.length == 1 ? 'Always save this file without asking' : 'Always save these without asking',
        never = files.length == 1 ? 'Don\'t ask about this file' : 'Don\'t ask about these',
        names = files.map(_name).toList();

  final String title, subtitle, hint, always, never;
  final List<String> names;

  static String _name(String path) => path.split('/').last;

  static String _savedIn(List<String> files) {
    final editors = files.map(editorFor).toSet();
    final editor = editors.length == 1 ? editors.single : null;
    final what = files.length == 1 ? 'it' : 'them';
    return editor == null ? 'You just saved $what.' : 'You just saved $what in $editor.';
  }
}

/// What someone chose about quick save for a file, per space.
enum QuickSaveChoice {
  /// Save it without asking.
  always,

  /// Don't ask, and don't save.
  never,
}

/// Everyone's choices, by space folder and then by file. Kept in Studio's
/// settings, not in the space.
class QuickSaveChoices {
  QuickSaveChoices([Map<String, Map<String, QuickSaveChoice>>? bySpace]) : _bySpace = bySpace ?? {};

  final Map<String, Map<String, QuickSaveChoice>> _bySpace;

  QuickSaveChoice? choiceFor(String space, String path) => _bySpace[space]?[path];

  Map<String, QuickSaveChoice> inSpace(String space) => Map.unmodifiable(_bySpace[space] ?? const {});

  void set(String space, String path, QuickSaveChoice? choice) {
    final files = _bySpace.putIfAbsent(space, () => {});
    if (choice == null) {
      files.remove(path);
      if (files.isEmpty) _bySpace.remove(space);
    } else {
      files[path] = choice;
    }
  }

  Map<String, dynamic> toJson() => {
        for (final MapEntry(key: space, value: files) in _bySpace.entries)
          space: {for (final MapEntry(key: path, value: c) in files.entries) path: c.name},
      };

  /// Unknown entries are dropped: a broken file means asking again, not a
  /// broken app.
  static QuickSaveChoices fromJson(Object? json) {
    final out = QuickSaveChoices();
    if (json is! Map) return out;
    for (final MapEntry(key: space, value: files) in json.entries) {
      if (space is! String || files is! Map) continue;
      for (final MapEntry(key: path, value: name) in files.entries) {
        final c = QuickSaveChoice.values.where((v) => v.name == name).firstOrNull;
        if (path is String && c != null) out.set(space, path, c);
      }
    }
    return out;
  }
}
