import 'package:flutter/services.dart';

/// Where the quick-save card went.
enum CardPlace {
  /// Studio's window became the card, in front of the editor.
  window,

  /// Studio was the window in use: the card is inside it.
  inside,

  /// Studio couldn't come forward (the system said no, or it's in Do Not
  /// Disturb), so the card waits inside Studio and the runner put it
  /// elsewhere too, if it could: a card of its own over the editor, or a
  /// notification with a Save button.
  elsewhere,
}

/// What the person did with a card the runner showed (a native card or a
/// notification) rather than Studio.
enum CardAction { save, close, always, never, open }

/// What the card says and how it looks, for a runner that draws its own.
class CardText {
  const CardText({
    required this.title,
    required this.subtitle,
    required this.hint,
    required this.always,
    required this.never,
    required this.colors,
  });

  final String title, subtitle, hint, always, never;

  /// '#rrggbb' by name: panel, text, muted, faint, accent, onAccent, line,
  /// field.
  final Map<String, String> colors;

  Map<String, Object> toMap() => {
        'title': title,
        'subtitle': subtitle,
        'hint': hint,
        'always': always,
        'never': never,
        'colors': colors,
      };
}

/// Studio's one window, as quick save moves it, and whatever else each
/// system's runner can show for it (studio/window/). Every system does the
/// most it allows; see the "Quick save" part of docs/studio/DESIGN.md.
abstract class StudioWindow {
  /// Show the card for [text], about [size] big: Studio's window becoming
  /// it, in front, if it can.
  Future<CardPlace> becomeCard(Size size, CardText text);

  /// The card says something new (more files joined it).
  Future<void> updateCard(CardText text);

  /// The card is gone: the window goes back to where it was, the keyboard
  /// back to the editor, and anything shown elsewhere is withdrawn.
  Future<void> back();

  /// Quick save was turned on: ask now for anything it will need (on macOS,
  /// permission to notify), not in the middle of someone's work.
  Future<void> prepare();

  /// Called with what the person did on a card shown elsewhere.
  set onAction(void Function(CardAction action, String message)? handler);
}

class ChannelWindow implements StudioWindow {
  ChannelWindow() {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'action') return;
      final args = call.arguments;
      final name = args is Map ? args['action'] : null;
      final message = args is Map && args['message'] is String ? args['message'] as String : '';
      final action = CardAction.values.where((a) => a.name == name).firstOrNull;
      if (action != null) _handler?.call(action, message);
    });
  }

  static const _channel = MethodChannel('dev.duh.studio/window');
  void Function(CardAction, String)? _handler;

  @override
  set onAction(void Function(CardAction action, String message)? handler) => _handler = handler;

  Future<T?> _call<T>(String method, [Object? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<CardPlace> becomeCard(Size size, CardText text) async {
    final place = await _call<Object>('becomeCard', {'width': size.width, 'height': size.height, ...text.toMap()});
    return switch (place) {
      // A runner from before there were places said only whether it moved.
      true => CardPlace.window,
      final String name => CardPlace.values.where((p) => p.name == name).firstOrNull ?? CardPlace.inside,
      _ => CardPlace.inside,
    };
  }

  @override
  Future<void> updateCard(CardText text) => _call<void>('updateCard', text.toMap());

  @override
  Future<void> back() => _call<void>('back');

  @override
  Future<void> prepare() => _call<void>('prepare');
}

/// Never moves or shows anything: tests, and anywhere there's no window.
class StillWindow implements StudioWindow {
  @override
  Future<CardPlace> becomeCard(Size size, CardText text) async => CardPlace.inside;
  @override
  Future<void> updateCard(CardText text) async {}
  @override
  Future<void> back() async {}
  @override
  Future<void> prepare() async {}
  @override
  set onAction(void Function(CardAction action, String message)? handler) {}
}
