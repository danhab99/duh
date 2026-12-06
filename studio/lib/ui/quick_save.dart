import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../engine.dart';
import '../quick_save.dart';
import '../state.dart';
import 'theme.dart';
import 'widgets.dart';

/// The quick-save card: files just saved in an editor, offered for a save.
/// Enter saves, Escape closes. For its first [grace], keys other than
/// Escape do nothing: the person just pressed Ctrl+S in their editor and
/// may still be typing.
class QuickSaveCard extends StatefulWidget {
  const QuickSaveCard({super.key, required this.app, this.fillsWindow = false});
  final AppState app;

  /// The card is the whole window, not a card over Studio's screen.
  final bool fillsWindow;

  static const grace = Duration(milliseconds: 300);

  @override
  State<QuickSaveCard> createState() => _QuickSaveCardState();
}

class _QuickSaveCardState extends State<QuickSaveCard> {
  final _card = FocusNode(debugLabel: 'quick save');
  final _field = FocusNode(debugLabel: 'quick save message');
  final _message = TextEditingController();
  late final Timer _graceTimer;
  bool _inGrace = true;

  AppState get app => widget.app;

  @override
  void initState() {
    super.initState();
    // Studio's own screen already has the keyboard; the card takes it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _card.requestFocus();
    });
    _graceTimer = Timer(QuickSaveCard.grace, () {
      if (!mounted) return;
      setState(() => _inGrace = false);
      _field.requestFocus();
    });
  }

  @override
  void dispose() {
    _graceTimer.cancel();
    _card.dispose();
    _field.dispose();
    _message.dispose();
    super.dispose();
  }

  void _save() {
    if (app.busy == null) app.saveQuickSave(_message.text);
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent) return _inGrace ? KeyEventResult.handled : KeyEventResult.ignored;
    if (e.logicalKey == LogicalKeyboardKey.escape) {
      app.closeQuickSave();
      return KeyEventResult.handled;
    }
    if (_inGrace) return KeyEventResult.handled;
    if (e.logicalKey == LogicalKeyboardKey.enter || e.logicalKey == LogicalKeyboardKey.numpadEnter) {
      _save();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final files = app.quickSave?.files ?? const <String>[];
    if (files.isEmpty) return const SizedBox.shrink();
    final names = files.map((f) => f.split('/').last).toList();
    final editors = files.map(editorFor).toSet();
    final editor = editors.length == 1 ? editors.single : null;
    final one = files.length == 1;
    final alsoPicked = app.workFiles.where((w) => w.picked != PickedKind.none && !files.contains(w.path)).length;
    final busy = app.busy != null;

    final card = Focus(
      focusNode: _card,
      autofocus: true,
      onKeyEvent: _onKey,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(22, 20, 22, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(Icons.bookmark_add_outlined, color: p.accent, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                one ? 'Save ${names.single} in DUH?' : 'Save these ${files.length} files in DUH?',
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ]),
          const SizedBox(height: 4),
          Text(
            [
              editor == null ? 'You just saved ${one ? 'it' : 'them'}.' : 'You just saved ${one ? 'it' : 'them'} in $editor.',
              if (alsoPicked > 0) 'Also saves ${count(alsoPicked, 'file')} you picked earlier.',
            ].join(' '),
            style: TextStyle(color: p.muted, fontSize: 13),
          ),
          if (!one) ...[
            const SizedBox(height: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 64),
              child: SingleChildScrollView(
                child: Text(names.join(', '), style: TextStyle(color: p.text, fontSize: 13)),
              ),
            ),
          ],
          const SizedBox(height: 12),
          TextField(
            controller: _message,
            focusNode: _field,
            enabled: !busy,
            onSubmitted: (_) => _save(),
            decoration: InputDecoration(
              // The suggested message's first line, as it will be once the
              // files are picked (asking before picking says "Nothing changed").
              hintText: 'What changed? Empty: “Update ${count(files.length + alsoPicked, 'file')}”',
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          Row(children: [
            TextButton(
              onPressed: busy ? null : () => app.closeQuickSave(),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text('Not now', style: TextStyle(color: p.muted)),
                const SizedBox(width: 8),
                const KeyHint('Esc'),
              ]),
            ),
            const Spacer(),
            FilledButton(
              onPressed: busy ? null : _save,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text(busy ? 'Saving…' : 'Save'),
                const SizedBox(width: 8),
                const KeyHint('Enter', onAccent: true),
              ]),
            ),
          ]),
          const SizedBox(height: 6),
          Wrap(spacing: 4, children: [
            _Choice(
              busy ? null : () => app.chooseQuickSave(QuickSaveChoice.always),
              one ? 'Always save this file without asking' : 'Always save these without asking',
            ),
            _Choice(
              busy ? null : () => app.chooseQuickSave(QuickSaveChoice.never),
              one ? 'Don\'t ask about this file' : 'Don\'t ask about these',
            ),
          ]),
        ]),
      ),
    );

    if (widget.fillsWindow) {
      return Material(color: p.panel, child: SafeArea(child: SingleChildScrollView(child: card)));
    }
    return Stack(children: [
      Positioned.fill(
        child: GestureDetector(
          onTap: busy ? null : () => app.closeQuickSave(),
          child: ColoredBox(color: p.scrim),
        ),
      ),
      Center(
        child: Material(
          color: p.panel,
          elevation: 24,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: BorderSide(color: p.line)),
          child: SizedBox(width: AppState.cardSize.width, child: card),
        ),
      ),
    ]);
  }
}

class _Choice extends StatelessWidget {
  const _Choice(this.onPressed, this.label);
  final VoidCallback? onPressed;
  final String label;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6), minimumSize: const Size(0, 30)),
      child: Text(label, style: TextStyle(color: p.faint, fontSize: 12)),
    );
  }
}
