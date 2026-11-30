import 'package:flutter_test/flutter_test.dart';
import 'package:ply/src/data/draft_repository.dart';
import 'package:ply/src/models/draft_doc.dart';

// Generate structure keeps the weaver's treadling when the threading or the tie-up changes and
// Treadling is not chosen: [DraftRepository.fitTreadling] carries it onto the new tie-up, keeping
// its pattern when it can (a straight or point treadling is redrawn over the new treadles; any
// other is kept when the tie-up has every treadle it presses, and becomes straight otherwise).

List<List<int>> rows(List<int> treadles) => [for (final t in treadles) [t]];
List<int> singles(List<List<int>> rows) => [for (final r in rows) r.single];

const P = PickRole.pattern;
const T = PickRole.tabby;
const U = PickRole.unknown;

/// A 4-end draft with [treadling] on a tie-up of [treadles] treadles.
DraftDoc draft(
  List<int> treadling, {
  int treadles = 4,
  List<PickRole> roles = const [],
  List<ShotGroup> groups = const [],
}) =>
    DraftDoc(
      name: 'mine',
      shafts: 4,
      treadles: treadles,
      shed: Shed.rising,
      unit: MeasureUnit.inches,
      threading: rows(const [1, 2, 3, 4]),
      drive: DraftTreadled(
        tieup: [for (var i = 0; i < treadles; i++) [i % 4 + 1]],
        treadling: rows(treadling),
      ),
      palette: const [DraftColor(r: 255, g: 255, b: 255), DraftColor(r: 0, g: 0, b: 0)],
      warpColors: const [0, 0, 0, 0],
      weftColors: List.filled(treadling.length, 1),
      notes: '',
      pickRoles: roles,
      shotGroups: groups,
    );

/// A generated tie-up of [n] treadles (one shaft each, enough for the treadling logic).
List<List<int>> tieup(int n) => [for (var i = 0; i < n; i++) [i % 4 + 1]];

List<int> treadlingOf(DraftDoc d) => singles((d.drive as DraftTreadled).treadling);

void main() {
  group('fitTreadling', () {
    test('a straight treadling is redrawn over more or fewer treadles', () {
      final up = DraftRepository.fitTreadling(rows(const [1, 2, 3, 4, 1, 2, 3, 4]), 5);
      expect(singles(up.treadling), const [1, 2, 3, 4, 5, 1, 2, 3]);
      expect(up.fit, TreadlingFit.redrawn);
      final down = DraftRepository.fitTreadling(rows(const [1, 2, 3, 4, 1, 2, 3, 4]), 2);
      expect(singles(down.treadling), const [1, 2, 1, 2, 1, 2, 1, 2]);
      expect(down.fit, TreadlingFit.redrawn);
    });

    test('a point treadling is redrawn as a point over the new treadles', () {
      final up = DraftRepository.fitTreadling(rows(const [1, 2, 3, 4, 3, 2, 1, 2, 3, 4]), 6);
      expect(singles(up.treadling), const [1, 2, 3, 4, 5, 6, 5, 4, 3, 2]);
      expect(up.fit, TreadlingFit.redrawn);
      final plain = DraftRepository.fitTreadling(rows(const [1, 2, 3, 2, 1, 2]), 2);
      expect(singles(plain.treadling), const [1, 2, 1, 2, 1, 2]);
    });

    test('the same treadle count, or a run the new count draws the same, is kept', () {
      final same = rows(const [1, 2, 3, 4, 3, 2]);
      final kept = DraftRepository.fitTreadling(same, 4);
      expect(kept.fit, TreadlingFit.kept);
      expect(identical(kept.treadling, same), isTrue);
      final short = DraftRepository.fitTreadling(rows(const [1, 2, 3]), 5);
      expect(short.fit, TreadlingFit.kept, reason: '1, 2, 3 is the start of a straight over 5 too');
    });

    test('any other treadling is kept exactly when the tie-up has every treadle it presses', () {
      final mine = [
        [2],
        [2],
        [4],
        [1, 3], // two treadles at once
        <int>[], // a pick with no treadle
        [4],
      ];
      final out = DraftRepository.fitTreadling(mine, 4);
      expect(out.fit, TreadlingFit.kept);
      expect(out.treadling, mine);
      expect(out.highest, 4);
      expect(DraftRepository.fitTreadling(rows(const [1, 1, 1]), 5).fit, TreadlingFit.kept,
          reason: 'one treadle throughout is not a straight treadling, and it fits');
      expect(DraftRepository.fitTreadling(rows(const [2, 3, 4, 1]), 4).fit, TreadlingFit.kept,
          reason: 'a straight run that does not start at treadle 1 is kept as it is');
    });

    test('a treadling that needs a treadle the tie-up lacks becomes straight', () {
      final out = DraftRepository.fitTreadling(rows(const [1, 6, 2, 5, 1, 6]), 4);
      expect(out.fit, TreadlingFit.replaced);
      expect(singles(out.treadling), const [1, 2, 3, 4, 1, 2]);
      expect(out.highest, 6);
      final pair = DraftRepository.fitTreadling(const [
        [1, 5],
        [2],
      ], 4);
      expect(pair.fit, TreadlingFit.replaced, reason: 'treadle 5, pressed with 1, is gone');
    });

    test('nothing to fit is kept', () {
      expect(DraftRepository.fitTreadling(const [], 4).fit, TreadlingFit.kept);
      expect(DraftRepository.fitTreadling(rows(const [1, 2]), 0).fit, TreadlingFit.kept);
    });
  });

  group('Generate structure without Treadling keeps the treadling', () {
    test('a new tie-up redraws a straight treadling and keeps everything else about the picks', () {
      final base = draft(const [1, 2, 3, 4, 1, 2], roles: const [P, T, P, T, P, T]);
      final out = DraftRepository.applyBasicStructure(
        base: base,
        effShafts: 5,
        genThreading: rows(const [1, 2, 3, 4, 5]),
        genTieup: tieup(5),
      );
      expect(treadlingOf(out), const [1, 2, 3, 4, 5, 1]);
      expect(out.treadles, 5);
      expect(out.picks, 6);
      expect(out.weftColors, base.weftColors);
      expect(out.pickRoles, const [P, T, P, T, U, U],
          reason: 'only the picks whose treadles changed lose their role');
    });

    test('a treadling of my own that fits the new tie-up stays exactly', () {
      final base = draft(const [1, 1, 2, 3, 3, 4],
          roles: const [P, P, T, P, P, T], groups: const [ShotGroup(0, 2), ShotGroup(3, 2)]);
      final out = DraftRepository.applyBasicStructure(
        base: base,
        effShafts: 5,
        genThreading: rows(const [1, 2, 3, 4, 5]),
        genTieup: tieup(5),
      );
      expect(treadlingOf(out), const [1, 1, 2, 3, 3, 4]);
      expect(out.pickRoles, base.pickRoles);
      expect(out.shotGroups, base.shotGroups, reason: 'the double shots still share their sheds');
    });

    test('one that needs a treadle the new tie-up lacks becomes straight', () {
      final base = draft(const [1, 1, 2, 3, 3, 4], groups: const [ShotGroup(0, 2), ShotGroup(3, 2)]);
      final out = DraftRepository.applyBasicStructure(
        base: base,
        effShafts: 4,
        genTieup: tieup(2), // plain weave
      );
      expect(treadlingOf(out), const [1, 2, 1, 2, 1, 2]);
      expect(out.treadles, 2);
      expect(out.shotGroups, isEmpty, reason: 'their picks were treadled again');
    });

    test('a new threading alone leaves the treadling as it is, straight or not', () {
      final base = draft(const [1, 2, 3, 4, 1, 2]);
      final out = DraftRepository.applyBasicStructure(
        base: base,
        effShafts: 4,
        genThreading: rows(const [1, 2, 3, 4, 3, 2]),
      );
      expect(treadlingOf(out), const [1, 2, 3, 4, 1, 2]);
      expect(out.drive, base.drive);
    });

    test('choosing Treadling still lays a straight treadling over the chosen picks', () {
      final out = DraftRepository.applyBasicStructure(
        base: draft(const [1, 1, 2, 3, 3, 4]),
        effShafts: 4,
        genTieup: tieup(4),
        applyTreadling: true,
        effTreadles: 4,
        picks: 6,
      );
      expect(treadlingOf(out), const [1, 2, 3, 4, 1, 2]);
    });
  });
}
