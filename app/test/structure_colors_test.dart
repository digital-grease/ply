import 'package:flutter_test/flutter_test.dart';
import 'package:ply/src/data/draft_repository.dart';
import 'package:ply/src/models/draft_doc.dart';

// A whole-draft structure (overshot, shadow weave, double weave) keeps the weaver's palette: the
// generator's two colors are roles (0 ground, 1 figure) placed onto the draft's own colors
// ([DraftRepository.inPaletteOf]). Plain, twill and satin keep the colors by applying over the draft
// (structure_overlay_test).

const white = DraftColor(r: 255, g: 255, b: 255);
const black = DraftColor(r: 0, g: 0, b: 0);
const green = DraftColor(r: 0, g: 255, b: 0);
const light = DraftColor(r: 219, g: 219, b: 219); // the generators' own colors
const dark = DraftColor(r: 45, g: 45, b: 45);

DraftDoc draft(List<DraftColor> palette, List<int> warp, List<int> weft) => DraftDoc.blank().copyWith(
      palette: palette,
      threading: [for (final _ in warp) const [1]],
      drive: DraftTreadled(
        tieup: List.generate(6, (_) => const <int>[]),
        treadling: [for (final _ in weft) const [1]],
      ),
      warpColors: warp,
      weftColors: weft,
    );

/// An overshot-like generated draft: a ground warp (0), pattern (1) and tabby (0) picks alternating.
DraftDoc overshotLike({List<DraftColor> palette = const [light, dark]}) =>
    draft(palette, const [0, 0, 0, 0], const [1, 0, 1, 0]);

/// A shadow-weave-like generated draft: light (0) and dark (1) alternate in both directions.
DraftDoc shadowLike() => draft(const [light, dark], const [0, 1, 0, 1], const [1, 0, 1, 0]);

void main() {
  test('a new draft keeps its white and black: the warp color is the ground, black the figure', () {
    final base = DraftDoc.blank(); // white, black; no threads yet
    final out = DraftRepository.inPaletteOf(base, overshotLike());
    expect(out.palette, const [white, black]);
    expect(out.warpColors, const [0, 0, 0, 0]);
    expect(out.weftColors, const [1, 0, 1, 0]);
  });

  test("the warp's color becomes the ground and the weft's the figure", () {
    // Green warp, black weft, with white still in the palette.
    final base = draft(const [white, black, green], const [2, 2, 2, 0], const [1, 1, 0]);
    final out = DraftRepository.inPaletteOf(base, overshotLike());
    expect(out.palette, const [white, black, green], reason: 'the palette is kept as it was');
    expect(out.warpColors, const [2, 2, 2, 2], reason: 'the ground warp is green');
    expect(out.weftColors, const [1, 2, 1, 2], reason: 'black pattern picks, green tabby');
  });

  test('a weft in the same color as the warp takes the next different color for the figure', () {
    final base = draft(const [green, white, black], const [0, 0], const [0, 0]);
    final out = DraftRepository.inPaletteOf(base, shadowLike());
    expect(out.palette, const [green, white, black]);
    expect(out.warpColors, const [0, 1, 0, 1], reason: 'green and white alternate');
    expect(out.weftColors, const [1, 0, 1, 0]);
  });

  test("a palette with no second color gains the generator's figure color, and only that", () {
    final base = draft(const [green], const [0, 0], const [0]);
    final out = DraftRepository.inPaletteOf(base, shadowLike());
    expect(out.palette, const [green, dark]);
    expect(out.warpColors, const [0, 1, 0, 1]);

    // Two entries of the same color are still one color: the figure would not show.
    final twins = draft(const [white, white], const [0], const [1]);
    expect(DraftRepository.inPaletteOf(twins, shadowLike()).palette, const [white, white, dark]);
  });

  test('ties go to the lower palette index, and indices outside the palette are not counted', () {
    final tie = draft(const [white, black, green], const [2, 1, 1, 2], const [9, 9, 9]);
    final out = DraftRepository.inPaletteOf(tie, overshotLike());
    expect(out.warpColors.first, 1, reason: 'black and green tie on the warp: black, the lower');
    expect(out.weftColors.first, 0, reason: 'no counted weft color: the first one unlike black');
  });

  test('a third generated color is added to the palette', () {
    final base = draft(const [white, black], const [0], const [1]);
    final gen = draft(const [light, dark, green], const [0, 1, 2], const [2, 1, 0]);
    final out = DraftRepository.inPaletteOf(base, gen);
    expect(out.palette, const [white, black, green]);
    expect(out.warpColors, const [0, 1, 2]);
    expect(out.weftColors, const [2, 1, 0]);
  });

  test('the palette never shrinks, so a brush on any color stays valid', () {
    final base = draft(
        const [white, black, green, DraftColor(r: 1, g: 2, b: 3)], const [0, 0], const [1, 1]);
    for (final gen in [overshotLike(), shadowLike()]) {
      final out = DraftRepository.inPaletteOf(base, gen);
      expect(out.palette.take(4), base.palette);
      expect(out.palette.length, 4);
    }
  });

  test('only colors change: the generated structure is untouched', () {
    final gen = shadowLike();
    final out = DraftRepository.inPaletteOf(DraftDoc.blank(), gen);
    expect(out.threading, gen.threading);
    expect(out.drive, gen.drive);
    expect(out.shafts, gen.shafts);
  });
}
