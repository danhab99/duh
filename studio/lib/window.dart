import 'package:flutter/services.dart';

/// Studio's one window, as quick save moves it: from wherever it is to a
/// small card in front of the editor, and back. Each system's runner does
/// the moving (studio/window/), as far as that system allows.
abstract class StudioWindow {
  /// Become a card of about [size], centred on the screen the person is
  /// working on, in front, asking for the keyboard. False when it didn't:
  /// Studio was already the window in use, or this system doesn't let an
  /// app move itself (Wayland). The card then opens inside the window.
  Future<bool> becomeCard(Size size);

  /// Back to where it was, handing the keyboard back to the editor.
  Future<void> back();
}

class ChannelWindow implements StudioWindow {
  static const _channel = MethodChannel('dev.duh.studio/window');

  @override
  Future<bool> becomeCard(Size size) async {
    try {
      return await _channel.invokeMethod<bool>('becomeCard', {'width': size.width, 'height': size.height}) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> back() async {
    try {
      await _channel.invokeMethod<void>('back');
    } on MissingPluginException {
      // Nothing moved.
    } on PlatformException {
      // Nothing more to do: the window stays where it is.
    }
  }
}

/// Never moves: tests, and anywhere there's no window to move.
class StillWindow implements StudioWindow {
  @override
  Future<bool> becomeCard(Size size) async => false;
  @override
  Future<void> back() async {}
}
