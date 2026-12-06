import 'package:duh_studio/engine.dart';
import 'package:duh_studio/main.dart';
import 'package:duh_studio/quick_save.dart';
import 'package:duh_studio/state.dart';
import 'package:duh_studio/ui/quick_save.dart';
import 'package:duh_studio/window.dart';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_engine.dart';

/// A window that records what quick save asked of it, and can act as the
/// person would on a card the runner showed.
class FakeWindow implements StudioWindow {
  FakeWindow({this.place = CardPlace.window});
  final CardPlace place;
  final List<String> calls = [];
  void Function(CardAction, String)? _handler;
  CardText? text;

  @override
  Future<CardPlace> becomeCard(Size size, CardText text) async {
    this.text = text;
    calls.add('card ${size.width.round()}x${size.height.round()}');
    return place;
  }

  @override
  Future<void> updateCard(CardText text) async {
    this.text = text;
    calls.add('update ${text.title}');
  }

  @override
  Future<void> back() async => calls.add('back');

  @override
  Future<void> prepare() async => calls.add('prepare');

  @override
  set onAction(void Function(CardAction action, String message)? handler) => _handler = handler;

  /// The person did [action] on the runner's card or notification.
  void act(CardAction action, [String message = '']) => _handler?.call(action, message);
}

Future<AppState> openApp(WidgetTester tester, FakeEngine engine, {StudioWindow? window}) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final app = AppState(engine, persist: false, watch: false, window: window)..quickSaveOn = true;
  await tester.pumpWidget(StudioApp(app: app));
  await app.openSpace('/tmp/fake-space');
  await tester.pumpAndSettle();
  return app;
}

Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pumpAndSettle();
}

/// Past the card's first moments, when keys other than Escape do nothing.
Future<void> afterGrace(WidgetTester tester) async {
  await tester.pump(QuickSaveCard.grace + const Duration(milliseconds: 50));
  await tester.pumpAndSettle();
}

void main() {
  group('the rules', () {
    test('what editors leave behind is never offered', () {
      for (final p in [
        'scene.blend1',
        'scene.blend12',
        'body.FCBak',
        'body.FCStd1',
        'poster.psd~',
        '~\$report.docx',
        '.~lock.notes.odt#',
        'art/.DS_Store',
        'Thumbs.db',
        'render.tmp',
        'notes.txt.swp',
        'autosave/scene.blend',
        'Backup/poster.psd',
      ]) {
        expect(leftBehind(p), isTrue, reason: p);
      }
      for (final p in ['scene.blend', 'body.FCStd', 'poster.psd', 'art/backup-plan.txt', 'template.kra']) {
        expect(leftBehind(p), isFalse, reason: p);
      }
    });

    test('the editor is guessed from the extension', () {
      expect(editorFor('scene.blend'), 'Blender');
      expect(editorFor('art/Poster.PSD'), 'Photoshop');
      expect(editorFor('body.FCStd'), 'FreeCAD');
      expect(editorFor('notes.txt'), isNull);
      expect(editorFor('Makefile'), isNull);
    });

    test('a file counts once it changed and then held still', () {
      final t = SettleTracker();
      expect(t.feed({'a': '1:1', 'b': '1:1'}), isEmpty, reason: 'the first look is what is there');
      expect(t.feed({'a': '2:2', 'b': '1:1'}), isEmpty, reason: 'a is still being written');
      expect(t.feed({'a': '3:3', 'b': '1:1'}), isEmpty, reason: 'a grew again');
      expect(t.feed({'a': '3:3', 'b': '1:1'}), {'a'});
      expect(t.feed({'a': '3:3', 'b': '1:1'}), isEmpty, reason: 'once only');
    });

    test('a new file counts too, and one deleted mid-write does not', () {
      final t = SettleTracker()..feed({'a': '1:1'});
      t.feed({'a': '1:1', 'new': '5:5', 'gone': '1:2'});
      expect(t.feed({'a': '1:1', 'new': '5:5'}), {'new'});
    });

    test('forgetting starts over, so what Studio wrote is not offered', () {
      final t = SettleTracker()..feed({'a': '1:1'});
      t.feed({'a': '2:2'});
      t.forget();
      expect(t.feed({'a': '2:2'}), isEmpty);
      expect(t.feed({'a': '2:2'}), isEmpty);
    });

    test('choices are kept per space and survive a round trip', () {
      final c = QuickSaveChoices()
        ..set('/one', 'a.blend', QuickSaveChoice.always)
        ..set('/one', 'b.psd', QuickSaveChoice.never)
        ..set('/two', 'a.blend', QuickSaveChoice.never);
      final back = QuickSaveChoices.fromJson(c.toJson());
      expect(back.choiceFor('/one', 'a.blend'), QuickSaveChoice.always);
      expect(back.choiceFor('/one', 'b.psd'), QuickSaveChoice.never);
      expect(back.choiceFor('/two', 'a.blend'), QuickSaveChoice.never);
      expect(back.choiceFor('/two', 'b.psd'), isNull);
      back.set('/one', 'a.blend', null);
      expect(back.choiceFor('/one', 'a.blend'), isNull);
    });

    test('broken choices mean asking again', () {
      expect(QuickSaveChoices.fromJson('nonsense').inSpace('/one'), isEmpty);
      final c = QuickSaveChoices.fromJson({
        '/one': {'a.blend': 'sometimes', 'b.psd': 'never'},
        '/two': 3,
      });
      expect(c.inSpace('/one'), {'b.psd': QuickSaveChoice.never});
    });
  });

  group('the switch', () {
    testWidgets('turning it on lets the runner ask for what it needs', (tester) async {
      final window = FakeWindow();
      final app = AppState(FakeEngine(), persist: false, watch: false, window: window);
      await app.setQuickSaveOn(true);
      expect(window.calls, ['prepare']);
      await app.setQuickSaveOn(false);
      expect(window.calls, ['prepare']);
    });

    test('it is off until turned on', () {
      expect(AppState(FakeEngine(), persist: false, watch: false).quickSaveOn, isFalse);
    });

    testWidgets('turned off in the top bar, nothing is offered or saved; on again, it is', (tester) async {
      final engine = FakeEngine(files: {'scene.blend': WorkState.changed, 'poster.psd': WorkState.changed});
      final app = await openApp(tester, engine);
      app.quickSaveChoices.set('/tmp/fake-space', 'poster.psd', QuickSaveChoice.always);
      await tester.tap(find.byIcon(Icons.bookmark_added_rounded));
      await tester.pumpAndSettle();
      expect(app.quickSaveOn, isFalse);
      await app.noticeSaved(['scene.blend', 'poster.psd']);
      await tester.pumpAndSettle();
      expect(app.quickSave, isNull);
      expect(engine.calls, isEmpty, reason: 'not even the file set to always');

      await tester.tap(find.byIcon(Icons.bookmark_border_rounded));
      await tester.pumpAndSettle();
      await app.noticeSaved(['scene.blend']);
      await tester.pumpAndSettle();
      expect(find.text('Save scene.blend in DUH?'), findsOneWidget);
    });

    testWidgets('turning it off closes an open card, and the palette turns it on', (tester) async {
      final engine = FakeEngine(files: {'scene.blend': WorkState.changed});
      final app = await openApp(tester, engine);
      await app.noticeSaved(['scene.blend']);
      await tester.pumpAndSettle();
      await app.setQuickSaveOn(false);
      await tester.pumpAndSettle();
      expect(find.byType(QuickSaveCard), findsNothing);
      final on = commandsFor(app).firstWhere((c) => c.title.startsWith('Turn on quick save'));
      expect(on.title, isNotEmpty);
      await on.run(tester.element(find.byType(StudioApp)));
      expect(app.quickSaveOn, isTrue);
    });

    test('it stays on or off after a restart, beside the appearance', () async {
      final dir = Directory.systemTemp.createTempSync('duh-studio-settings');
      addTearDown(() => dir.deleteSync(recursive: true));
      final first = AppState(FakeEngine(), configDir: dir.path, watch: false);
      await first.setAppearance(ThemeMode.dark);
      await first.setQuickSaveOn(true);
      final again = AppState(FakeEngine(), configDir: dir.path, watch: false);
      await again.loadSettings();
      expect(again.quickSaveOn, isTrue);
      expect(again.appearance.value, ThemeMode.dark);
      await again.setQuickSaveOn(false);
      final third = AppState(FakeEngine(), configDir: dir.path, watch: false);
      await third.loadSettings();
      expect(third.quickSaveOn, isFalse);
    });
  });

  group('the card', () {
    testWidgets('saving in an editor offers a save, and Enter makes it', (tester) async {
      final engine = FakeEngine(files: {'scene.blend': WorkState.changed, 'notes.txt': WorkState.changed});
      final app = await openApp(tester, engine);
      await app.noticeSaved(['scene.blend']);
      await tester.pumpAndSettle();
      expect(find.text('Save scene.blend in DUH?'), findsOneWidget);
      expect(find.text('You just saved it in Blender.'), findsOneWidget);
      expect(find.text('What changed? Empty: “Update 1 file”'), findsOneWidget);
      await afterGrace(tester);
      await press(tester, LogicalKeyboardKey.enter);
      expect(engine.calls, ['pick scene.blend', 'save Update 1 file']);
      expect(app.quickSave, isNull);
      expect(find.byType(QuickSaveCard), findsNothing);
      expect(engine.files['notes.txt'], WorkState.changed, reason: 'only the file saved in the editor');
    });

    testWidgets('a message typed on the card names the save', (tester) async {
      final engine = FakeEngine(files: {'body.FCStd': WorkState.changed});
      final app = await openApp(tester, engine);
      await app.noticeSaved(['body.FCStd']);
      await tester.pumpAndSettle();
      await afterGrace(tester);
      await tester.enterText(find.byType(TextField).last, 'Thicker walls');
      await press(tester, LogicalKeyboardKey.enter);
      expect(engine.calls.last, 'save Thicker walls');
    });

    testWidgets('keys pressed just after it opens do nothing, except Escape', (tester) async {
      final engine = FakeEngine(files: {'scene.blend': WorkState.changed});
      final app = await openApp(tester, engine);
      await app.noticeSaved(['scene.blend']);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
      await tester.pump();
      expect(engine.calls, isEmpty);
      expect(app.quickSave, isNotNull);
      await press(tester, LogicalKeyboardKey.escape);
      expect(app.quickSave, isNull);
      expect(engine.calls, isEmpty);
      expect(engine.files['scene.blend'], WorkState.changed, reason: 'still there for the usual Save');
    });

    testWidgets('saving again while it is open adds to the same card', (tester) async {
      final engine = FakeEngine(files: {'scene.blend': WorkState.changed, 'poster.psd': WorkState.new_});
      final app = await openApp(tester, engine);
      await app.noticeSaved(['scene.blend']);
      await app.noticeSaved(['poster.psd', 'scene.blend']);
      await tester.pumpAndSettle();
      expect(find.byType(QuickSaveCard), findsOneWidget);
      expect(find.text('Save these 2 files in DUH?'), findsOneWidget);
      await afterGrace(tester);
      await press(tester, LogicalKeyboardKey.enter);
      expect(engine.calls.first, 'pick scene.blend,poster.psd');
    });

    testWidgets('left-behind, unchanged and unknown files are not offered', (tester) async {
      final engine = FakeEngine(files: {
        'scene.blend': WorkState.unchanged,
        'scene.blend1': WorkState.new_,
      });
      final app = await openApp(tester, engine);
      await app.noticeSaved(['scene.blend', 'scene.blend1', 'ignored.log']);
      await tester.pumpAndSettle();
      expect(app.quickSave, isNull);
    });

    testWidgets('"always" saves now and from then on without a card', (tester) async {
      final engine = FakeEngine(files: {'scene.blend': WorkState.changed});
      final app = await openApp(tester, engine);
      await app.noticeSaved(['scene.blend']);
      await tester.pumpAndSettle();
      await afterGrace(tester);
      await tester.tap(find.text('Always save this file without asking'));
      await tester.pumpAndSettle();
      expect(engine.calls, ['pick scene.blend', 'save Update 1 file']);
      expect(app.quickSave, isNull);

      engine.files['scene.blend'] = WorkState.changed;
      await app.refresh();
      await app.noticeSaved(['scene.blend']);
      await tester.pumpAndSettle();
      expect(app.quickSave, isNull);
      expect(engine.calls.length, 4);
      expect(find.text('Saved scene.blend without asking, as you chose'), findsOneWidget);
    });

    testWidgets('"don\'t ask" closes it and stays quiet, until the palette undoes it', (tester) async {
      final engine = FakeEngine(files: {'poster.psd': WorkState.changed});
      final app = await openApp(tester, engine);
      await app.noticeSaved(['poster.psd']);
      await tester.pumpAndSettle();
      await afterGrace(tester);
      await tester.tap(find.text('Don\'t ask about this file'));
      await tester.pumpAndSettle();
      expect(app.quickSave, isNull);
      expect(engine.calls, isEmpty);
      await app.noticeSaved(['poster.psd']);
      await tester.pumpAndSettle();
      expect(app.quickSave, isNull);

      final undo = commandsFor(app).firstWhere((c) => c.title.contains('poster.psd'));
      expect(undo.title, 'Offer to save poster.psd when it\'s saved in its editor');
      await undo.run(tester.element(find.byType(StudioApp)));
      await app.noticeSaved(['poster.psd']);
      await tester.pumpAndSettle();
      expect(app.quickSave, isNotNull);
    });

    testWidgets('it mentions files picked earlier, which go in the same save', (tester) async {
      final engine = FakeEngine(files: {'scene.blend': WorkState.changed, 'notes.txt': WorkState.changed});
      final app = await openApp(tester, engine);
      await engine.pick('/tmp/fake-space', ['notes.txt']);
      await app.refresh();
      await app.noticeSaved(['scene.blend']);
      await tester.pumpAndSettle();
      expect(find.text('You just saved it in Blender. Also saves 1 file you picked earlier.'), findsOneWidget);
    });

    testWidgets('when the window can come forward, it becomes the card and goes back', (tester) async {
      final engine = FakeEngine(files: {'scene.blend': WorkState.changed});
      final window = FakeWindow();
      final app = await openApp(tester, engine, window: window);
      await app.noticeSaved(['scene.blend']);
      await tester.pumpAndSettle();
      expect(window.calls, ['card 460x250']);
      expect(app.cardIsWindow, isTrue);
      expect(find.byKey(const ValueKey('quick save window')), findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      expect(window.calls, ['card 460x250', 'back']);
      expect(app.cardIsWindow, isFalse);
    });

    testWidgets('when it can\'t, the card opens inside Studio', (tester) async {
      final engine = FakeEngine(files: {'scene.blend': WorkState.changed});
      final window = FakeWindow(place: CardPlace.inside);
      final app = await openApp(tester, engine, window: window);
      await app.noticeSaved(['scene.blend']);
      await tester.pumpAndSettle();
      expect(app.cardIsWindow, isFalse);
      expect(find.byKey(const ValueKey('quick save')), findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      expect(window.calls, ['card 460x250', 'back'], reason: 'told it\'s gone, though nothing moved');
    });

    testWidgets('a card shown elsewhere also waits inside Studio, and is withdrawn when it closes', (tester) async {
      final engine = FakeEngine(files: {'scene.blend': WorkState.changed});
      final window = FakeWindow(place: CardPlace.elsewhere);
      final app = await openApp(tester, engine, window: window);
      await app.noticeSaved(['scene.blend']);
      await tester.pumpAndSettle();
      expect(app.cardIsWindow, isFalse);
      expect(find.byKey(const ValueKey('quick save')), findsOneWidget);
      expect(window.text?.title, 'Save scene.blend in DUH?');
      expect(window.text?.subtitle, 'You just saved it in Blender.');
      expect(window.text?.hint, 'What changed? Empty: “Update 1 file”');
      expect(window.text?.colors['accent'], '#7c3aed');
      await press(tester, LogicalKeyboardKey.escape);
      expect(window.calls.last, 'back');
    });

    testWidgets('Save on the runner\'s card saves, with what was typed there', (tester) async {
      final engine = FakeEngine(files: {'scene.blend': WorkState.changed});
      final window = FakeWindow(place: CardPlace.elsewhere);
      final app = await openApp(tester, engine, window: window);
      await app.noticeSaved(['scene.blend']);
      await tester.pumpAndSettle();
      window.act(CardAction.save, 'Wider rim');
      await tester.pumpAndSettle();
      expect(engine.calls, ['pick scene.blend', 'save Wider rim']);
      expect(app.quickSave, isNull);
      expect(window.calls.last, 'back');
    });

    testWidgets('the runner\'s other buttons do what the card\'s do', (tester) async {
      final engine = FakeEngine(files: {'a.blend': WorkState.changed, 'b.psd': WorkState.changed, 'c.kra': WorkState.changed});
      final window = FakeWindow(place: CardPlace.elsewhere);
      final app = await openApp(tester, engine, window: window);

      await app.noticeSaved(['a.blend']);
      window.act(CardAction.close);
      await tester.pumpAndSettle();
      expect(app.quickSave, isNull);
      expect(engine.calls, isEmpty);

      await app.noticeSaved(['b.psd']);
      window.act(CardAction.never);
      await tester.pumpAndSettle();
      expect(app.quickSaveChoices.choiceFor('/tmp/fake-space', 'b.psd'), QuickSaveChoice.never);
      expect(engine.calls, isEmpty);

      await app.noticeSaved(['c.kra']);
      window.act(CardAction.open);
      await tester.pumpAndSettle();
      expect(app.quickSave, isNotNull, reason: 'Open only brings Studio forward');
      window.act(CardAction.always);
      await tester.pumpAndSettle();
      expect(app.quickSaveChoices.choiceFor('/tmp/fake-space', 'c.kra'), QuickSaveChoice.always);
      expect(engine.calls, ['pick c.kra', 'save Update 1 file']);
    });

    testWidgets('files joining an open card update the runner\'s', (tester) async {
      final engine = FakeEngine(files: {'a.blend': WorkState.changed, 'b.psd': WorkState.changed});
      final window = FakeWindow(place: CardPlace.elsewhere);
      final app = await openApp(tester, engine, window: window);
      await app.noticeSaved(['a.blend']);
      await app.noticeSaved(['b.psd']);
      expect(window.calls.last, 'update Save these 2 files in DUH?');
      expect(window.text?.subtitle, 'You just saved them.');
    });
  });
}
