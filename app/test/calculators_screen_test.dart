import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ply/src/screens/calculators_screen.dart';
import 'package:ply/src/state/draft_editor_notifier.dart';
import 'package:ply/src/state/editor_providers.dart';

import 'planning_sheet_test.dart' show FakePlanningRepo;

// The Calculators tab: a sub-tab per craft with a calculator (weaving, knitting), each usable with no
// open pattern. The knitting calculators wire the pure maths (knit_calculators_test covers those) to
// live UI: results recompute as inputs change. The weaving calculator is the editor's planning
// calculator (planning_sheet_test covers it) with no draft.

/// A tall viewport so every card is built by the lazy ListView (the default 600px hides the last ones).
void _tall(WidgetTester t) {
  t.view.physicalSize = const Size(1000, 2600);
  t.view.devicePixelRatio = 1.0;
  addTearDown(() {
    t.view.resetPhysicalSize();
    t.view.resetDevicePixelRatio();
  });
}

Future<void> _pumpKnit(WidgetTester t) async {
  _tall(t);
  // A ProviderScope for the global unit preference (defaults to imperial).
  await t.pumpWidget(const ProviderScope(child: MaterialApp(home: KnitCalculatorsView())));
}

/// The whole tab; [repo] stands in for the weaving engine.
Future<ProviderContainer> _pumpTab(WidgetTester t, FakePlanningRepo repo) async {
  _tall(t);
  final c = ProviderContainer(overrides: [repositoryProvider.overrideWithValue(repo)]);
  addTearDown(c.dispose);
  await t.pumpWidget(UncontrolledProviderScope(
      container: c, child: const MaterialApp(home: CalculatorsScreen())));
  await t.pumpAndSettle();
  return c;
}

void main() {
  group('the sub-tabs', () {
    testWidgets('weaving and knitting each have a sub-tab, weaving first', (t) async {
      await _pumpTab(t, FakePlanningRepo());
      expect(find.widgetWithText(Tab, 'Weaving'), findsOneWidget);
      expect(find.widgetWithText(Tab, 'Knitting'), findsOneWidget);
      expect(find.text('Sett (ends per inch)'), findsOneWidget);
      expect(find.text('Estimate warp yarn'), findsOneWidget);
      expect(find.text('Estimate weft yarn'), findsOneWidget);
      expect(find.text('Planning calculator'), findsNothing,
          reason: 'the sub-tab names the craft, so the sheet title is not repeated');
      expect(find.text('Cast on 110 stitches'), findsNothing, reason: 'knitting is not shown');

      await t.tap(find.widgetWithText(Tab, 'Knitting'));
      await t.pumpAndSettle();
      expect(find.text('Cast on 110 stitches'), findsOneWidget);
      expect(find.text('Sett (ends per inch)'), findsNothing, reason: 'weaving is not shown');
    });

    testWidgets('switching sub-tabs keeps what was typed in each', (t) async {
      await _pumpTab(t, FakePlanningRepo());
      await t.enterText(find.widgetWithText(TextFormField, 'Wraps per inch'), '24');
      await t.tap(find.widgetWithText(Tab, 'Knitting'));
      await t.pumpAndSettle();
      await t.enterText(find.widgetWithText(TextField, 'Stitches per 4 in'), '24');
      await t.pump();
      expect(find.text('Cast on 132 stitches'), findsOneWidget); // (20+2) in x 6 sts/in

      await t.tap(find.widgetWithText(Tab, 'Weaving'));
      await t.pumpAndSettle();
      final wpi = t.widget<TextField>(find.widgetWithText(TextField, 'Wraps per inch'));
      expect(wpi.controller!.text, '24');
      await t.tap(find.widgetWithText(Tab, 'Knitting'));
      await t.pumpAndSettle();
      expect(find.text('Cast on 132 stitches'), findsOneWidget);
    });

    testWidgets('the weaving calculator works with no draft open', (t) async {
      final repo = FakePlanningRepo();
      final c = await _pumpTab(t, repo);
      final ends = t.widget<TextFormField>(find.widgetWithText(TextFormField, 'Warp ends'));
      expect(ends.controller!.text, isEmpty, reason: 'no draft to take the ends from');

      await t.enterText(find.widgetWithText(TextFormField, 'Wraps per inch'), '20');
      await t.tap(find.text('Suggest sett'));
      await t.pump();
      expect(repo.settWpi, 20.0);

      await t.enterText(find.widgetWithText(TextFormField, 'Picks per in'), '12');
      await t.enterText(find.widgetWithText(TextFormField, 'Woven width (in)'), '20');
      await t.enterText(find.widgetWithText(TextFormField, 'Woven length (yd)'), '60');
      await t.ensureVisible(find.text('Estimate weft'));
      await t.tap(find.text('Estimate weft'));
      await t.pump();
      expect(find.text('Total picks: 720'), findsOneWidget);
      expect(repo.weftDraft, isNull, reason: 'no draft goes to the engine');
      expect(find.byKey(const ValueKey('weft-strands-note')), findsNothing);
      expect(c.exists(draftEditorProvider), isFalse, reason: 'nothing is read from the editor');
    });
  });

  group('knitting', () {
    testWidgets('computes and shows every calculator result from the defaults', (t) async {
      await _pumpKnit(t);
      expect(find.text('Cast on 110 stitches'), findsOneWidget); // (20+2) in x 5 sts/in
      expect(find.text('Work 109 stitches'), findsOneWidget); // 120 x 20/22 resize
      expect(find.text('Work increase every 10 sts, 6 times.'), findsOneWidget);
      expect(find.text('~440 yards'), findsOneWidget);
    });

    testWidgets('toggling Decrease updates the spread wording', (t) async {
      await _pumpKnit(t);
      await t.tap(find.text('Decrease'));
      await t.pump();
      expect(find.text('Work decrease every 10 sts, 6 times.'), findsOneWidget);
    });

    testWidgets('the in/cm toggle drives the unit labels (global preference)', (t) async {
      await _pumpKnit(t);
      expect(find.text('Width (in)'), findsWidgets);
      await t.tap(find.text('cm'));
      await t.pump();
      expect(find.text('Width (cm)'), findsWidgets);
      expect(find.text('Width (in)'), findsNothing);
    });
  });
}
