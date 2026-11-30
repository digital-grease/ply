import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../models/draft_doc.dart';
import '../models/draft_issue.dart';
import '../models/draft_meta.dart';
import '../models/drawdown_region.dart';
import '../models/project_materials.dart' show ProjectMaterials;
import '../models/shadow_weave_params.dart';
import '../models/weft_work.dart' show withSoundShotGroups;
import '../rust/api.dart';
import '../rust/dto.dart';
import 'draft_notes_file.dart';
import 'progress_repository.dart' show ProgressRepository;
import 'sidecar_read.dart' show readListedSidecars;
import 'sidecar_writes.dart';

/// The one place the app touches `dart:io` and the generated bridge symbols.
///
/// Screens and editor state depend on this repository, never on `api.dart`/`dto.dart`
/// directly. It owns:
///   - the render path (WIF text or [DraftDoc] -> decoded [ui.Image]) including the
///     orientation contract (the engine emits the final end-1-right / pick-1-top bitmap),
///   - the ONLY mapping between the domain [DraftDoc] and the wire `DraftDto` (so the
///     generated symbols never leak into the model/UI/state layers),
///   - on-device persistence as a `<documents>/drafts/<id>.{wif,json,png}` triplet,
///   - the filesystem-as-index `list()` (no separate index.json).
///
/// Since Phase 2.3 the editor speaks the transparent `DraftDto` end to end (no opaque,
/// single-use `Draft` handle): a [DraftDoc] can be rendered, validated, and written
/// repeatedly with no use-after-free.
///
/// Renders are BOUNDED by the engine's device budget: a draft too large for the requested pitch is
/// drawn at the largest pitch that fits (the views scale the image anyway), and only a draft too
/// large even at one pixel per intersection throws a typed [RenderFailure]. Use
/// [previewErrorMessage] to turn that into a sentence for the UI.
class DraftRepository {
  DraftRepository({@visibleForTesting Directory? draftsDirOverride})
      : _draftsDirCache = draftsDirOverride;

  /// Pixels-per-intersection for saved thumbnails. Small: tiles are ~180px wide.
  static const int _thumbCellPx = 4;

  static const Uuid _uuid = Uuid();

  Directory? _draftsDirCache;

  /// `<applicationDocumentsDirectory>/drafts`, created once and memoized.
  /// On Android this resolves to `…/app_flutter/drafts` (app-private storage).
  Future<Directory> _draftsDir() async {
    final cached = _draftsDirCache;
    if (cached != null) return cached;
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'drafts'));
    await dir.create(recursive: true);
    _draftsDirCache = dir;
    return dir;
  }

  String _wifPath(Directory d, String id) => p.join(d.path, '$id.wif');
  String _jsonPath(Directory d, String id) => p.join(d.path, '$id.json');
  String _pngPath(Directory d, String id) => p.join(d.path, '$id.png');

  // ---------------------------------------------------------------------------
  // Rendering
  // ---------------------------------------------------------------------------

  /// Parse [wifText] and render it to a decoded [ui.Image] at [cellPx] pixels per
  /// intersection. Used by the Library/import path (which carries raw WIF text).
  ///
  /// Errors (UTF-8/parse/engine) propagate to the caller, which renders them as a
  /// friendly SnackBar.
  Future<ui.Image> renderDrawdown(String wifText, {required int cellPx}) async {
    final dto = await parseWifDto(text: wifText);
    final preview = await renderPreviewDto(dto: dto, cellPx: cellPx);
    return _decodePreview(preview);
  }

  /// Render an editor [DraftDoc] to a decoded [ui.Image] at [cellPx] pixels per
  /// intersection. The live editor calls this on every edit; recompute is microseconds.
  ///
  /// [gridlines] draws cell-boundary seams; [floatThreshold] (> 0) tints floats of that length or
  /// more; [threadTexture] shades each cell as a rounded woven strand. All default OFF — a plain
  /// cloth, byte-identical to the pre-overlay render — so the thumbnail path keeps a clean preview
  /// while the live editor toggles overlays per view.
  Future<ui.Image> renderDto(
    DraftDoc doc, {
    required int cellPx,
    bool gridlines = false,
    int floatThreshold = 0,
    bool threadTexture = false,
  }) async {
    final options = (gridlines || floatThreshold > 0 || threadTexture)
        ? RenderOptionsDto(
            gridlines: gridlines, floatThreshold: floatThreshold, threadTexture: threadTexture)
        : null;
    final preview =
        await renderPreviewDto(dto: toDto(doc), cellPx: cellPx, options: options);
    return _decodePreview(preview);
  }

  /// Render one [region] of [doc]'s drawdown to a decoded [ui.Image] at (up to) [cellPx] pixels per
  /// intersection: the editor's viewport path for a draft too large to render whole on every edit.
  /// Cells are uniform (per-thread thickness ignored, like the structural editor) and the image is
  /// exactly the matching crop of the whole render: the region's highest end at the left, its first
  /// pick at the top. The engine computes only the region (plus a small margin for the float tint),
  /// so its cost follows the region, not the draft. Over the device budget the pitch drops to what
  /// fits (scale the image to the region's cells); a region with too many intersections throws a
  /// [RenderFailure] of kind `tooLarge`, an empty or out-of-draft region one of kind `invalidRegion`.
  /// The overlay flags are as for [renderDto].
  Future<ui.Image> renderRegion(
    DraftDoc doc,
    DrawdownRegion region, {
    required int cellPx,
    bool gridlines = false,
    int floatThreshold = 0,
    bool threadTexture = false,
  }) async {
    for (final (name, v) in [
      ('endStart', region.endStart),
      ('endCount', region.endCount),
      ('pickStart', region.pickStart),
      ('pickCount', region.pickCount),
      ('cellPx', cellPx),
    ]) {
      if (v < 0 || v > 0xFFFFFFFF) throw RangeError.range(v, 0, 0xFFFFFFFF, name);
    }
    final options = (gridlines || floatThreshold > 0 || threadTexture)
        ? RenderOptionsDto(
            gridlines: gridlines, floatThreshold: floatThreshold, threadTexture: threadTexture)
        : null;
    final preview = await renderRegionDto(
      dto: toDto(doc),
      region: DrawdownRegionDto(
        endStart: region.endStart,
        endCount: region.endCount,
        pickStart: region.pickStart,
        pickCount: region.pickCount,
      ),
      cellPx: cellPx,
      options: options,
    );
    return _decodePreview(preview);
  }

  /// The raw RGBA pixels of [region] of [doc]'s drawdown, uniform cells, no overlays, undecoded: a
  /// printed draft reads the engine's interlacement and colors from these one crossing at a time, so
  /// they never round-trip through a [ui.Image]. Same bounds and failures as [renderRegion]; the
  /// image's width over the region's ends is the pitch the engine actually used.
  Future<PreviewImage> renderRegionPixels(
    DraftDoc doc,
    DrawdownRegion region, {
    required int cellPx,
  }) {
    for (final (name, v) in [
      ('endStart', region.endStart),
      ('endCount', region.endCount),
      ('pickStart', region.pickStart),
      ('pickCount', region.pickCount),
      ('cellPx', cellPx),
    ]) {
      if (v < 0 || v > 0xFFFFFFFF) throw RangeError.range(v, 0, 0xFFFFFFFF, name);
    }
    return renderRegionDto(
      dto: toDto(doc),
      region: DrawdownRegionDto(
        endStart: region.endStart,
        endCount: region.endCount,
        pickStart: region.pickStart,
        pickCount: region.pickCount,
      ),
      cellPx: cellPx,
    );
  }

  /// Parse WIF text straight into an editor [DraftDoc] (parse to the wire DTO, then map to the
  /// domain). The editor's entry point when opening a draft to edit.
  Future<DraftDoc> parseDoc(String wifText) async =>
      fromDto(await parseWifDto(text: wifText));

  /// Resize [doc] to the given dimensions via the engine (prunes stale shaft/treadle refs on a
  /// shrink, pads blanks on a grow, keeps warp/weft coupled). The result never carries a dangling
  /// reference. (Named `resizeDoc` to avoid colliding with the generated `resizeDto`.)
  Future<DraftDoc> resizeDoc(
    DraftDoc doc, {
    required int ends,
    required int picks,
    required int shafts,
    required int treadles,
  }) async =>
      fromDto(await resizeDto(
        dto: toDto(doc),
        ends: ends,
        picks: picks,
        shafts: shafts,
        treadles: treadles,
      ));

  /// Convert [doc] from a treadled drive to a canonical liftplan-driven copy via the engine
  /// (per-pick raised shafts baked in honoring the source shed, the tie-up + treadling dropped,
  /// shed -> Rising, treadles -> 0). The rendered cloth is UNCHANGED: a sinking-shed tie-up is
  /// already complemented into the liftplan. One-way -- factoring a liftplan back into a tie-up is
  /// deferred (CLAUDE.md). (Named `toLiftplanDoc` to avoid colliding with the generated
  /// `toLiftplanDto`, exactly as `resizeDoc` avoids `resizeDto`.) Throws if the DTO can't convert
  /// back to a `Draft` (the engine's `Err`, surfaced by frb as a thrown exception).
  Future<DraftDoc> toLiftplanDoc(DraftDoc doc) async =>
      fromDto(await toLiftplanDto(dto: toDto(doc)));

  /// Remove palette color [idx] via the engine, SAFELY remapping every warp/weft reference so none
  /// dangles (a thread using the removed color falls back to color 0; threads past it renumber down
  /// by one). The result `validate()`s clean. Throws (the engine `Err`, surfaced by frb) if [idx] is
  /// out of range or the palette has only one color. (Named `removeColorDoc` to avoid colliding with
  /// the generated `removePaletteColorDto`, as `resizeDoc`/`toLiftplanDoc` do.)
  Future<DraftDoc> removeColorDoc(DraftDoc doc, int idx) async =>
      fromDto(await removePaletteColorDto(dto: toDto(doc), index: idx));

  /// Generate a complete draft for a weave structure (Phase 3): the engine builds the tie-up
  /// ([family] + [over]/[under]/[counter]) and threading ([threading]) sized to [ends] x [picks],
  /// and we lay a STRAIGHT treadling over them (pick i presses treadle `(i % treadles) + 1`) so a
  /// twill shows its diagonal. Without [applyTreadling], the draft's own treadling stays, fitted to
  /// the new tie-up ([fitTreadling]). The result is derived from [base] so its palette/unit/name
  /// carry over; warp/weft colors are reset to fit (warp -> color 0, weft -> color 1 when the palette
  /// has one).
  /// Twill's shaft count is `over + under`; Plain/Satin use [shafts]. The editor commits the result
  /// as one undo entry. Shadow weave takes its own parameters: use [generateShadowWeaveDoc] (passing
  /// [StructureFamily.shadowWeave] here throws an [ArgumentError]).
  Future<DraftDoc> generateStructureDoc(
    DraftDoc base, {
    required StructureFamily family,
    required ThreadingKind threading,
    required int shafts,
    required int over,
    required int under,
    required int counter,
    required int ends,
    required int picks,
    int block = 4,
    // Double weave only: the construction to weave (two independent layers, a tube, or double width
    // with the fold on one side). Two independent layers is the cloth this call has always made.
    LayerConstruction construction = LayerConstruction.twoLayers,
    // Composable application (basic families only): write only the chosen components, optionally at an
    // end/pick offset, OVER the existing draft (non-destructive). Defaults reproduce a whole-cloth
    // generate from a blank draft.
    bool applyThreading = true,
    bool applyTieup = true,
    bool applyTreadling = true,
    int endStart = 0,
    int pickStart = 0,
  }) async {
    if (family == StructureFamily.shadowWeave) {
      throw ArgumentError.value(
          family, 'family', 'Shadow weave takes its own parameters; use generateShadowWeaveDoc');
    }
    // Whole-draft structures (overshot / double weave) are interdependent, so the engine builds them
    // complete and returns a ready `DraftDto` (see [_adoptGenerated]).
    // (Plain/Twill/Satin fall through to the Dart tie-up + threading composition below.)
    const wholeDraft = {
      StructureFamily.overshot,
      StructureFamily.doubleWeave,
    };
    if (wholeDraft.contains(family)) {
      for (final (name, v) in [('ends', ends), ('picks', picks), ('block', block)]) {
        if (v < 0 || v > 0xFFFFFFFF) throw RangeError.range(v, 0, 0xFFFFFFFF, name);
      }
      if (family == StructureFamily.doubleWeave && construction == LayerConstruction.none) {
        throw ArgumentError.value(construction, 'construction', 'Choose a construction to weave');
      }
      final generated = family == StructureFamily.doubleWeave
          ? await generateDoubleWeaveDto(
              ends: ends,
              picks: picks,
              construction: constructionKind(construction),
            )
          : await generateStructureDto(
              family: family,
              ends: ends,
              picks: picks,
              block: block,
            );
      return _adoptGenerated(base, generated);
    }

    // --- Basic families (plain / twill / satin): COMPOSABLE, NON-DESTRUCTIVE application. Write only
    // the chosen components, optionally at an end/pick offset, OVER the existing draft — so a structure
    // can be laid into a band (mix) or one component swapped (modify) without wiping colors, thickness,
    // or the untouched regions. All components + offset 0 onto a blank draft == the old whole-cloth.
    final effShafts = family == StructureFamily.twill ? over + under : shafts;
    // Guard the wire fields (u16 shafts/over/under/counter, u32 ends/picks/offsets) against silent
    // truncation, the same THROW-don't-truncate policy the other wrappers use.
    for (final (name, v) in [
      ('shafts', effShafts),
      ('over', over),
      ('under', under),
      ('counter', counter),
    ]) {
      if (v < 0 || v > 0xFFFF) throw RangeError.range(v, 0, 0xFFFF, name);
    }
    for (final (name, v) in [
      ('ends', ends),
      ('picks', picks),
      ('endStart', endStart),
      ('pickStart', pickStart),
    ]) {
      if (v < 0 || v > 0xFFFFFFFF) throw RangeError.range(v, 0, 0xFFFFFFFF, name);
    }

    // The generated tie-up names RAISED shafts (rising shed). Onto a sinking-shed draft it becomes
    // the complement over the structure's shafts (which the result adopts whenever a tie-up is
    // applied), so the generated straight treadling weaves the same cloth on that loom.
    final risingTieup = await generateTieupDto(
      family: family,
      shafts: effShafts,
      over: over,
      under: under,
      counter: counter,
    );
    final genTieup = base.shed == Shed.sinking
        ? await tieupForShedDto(rows: risingTieup, shafts: effShafts, shed: ShedKind.sinking)
        : risingTieup;
    final genThreading = applyThreading
        ? [
            for (final r
                in await generateThreadingDto(kind: threading, ends: ends, shafts: effShafts))
              r.toList()
          ]
        : null;
    return applyBasicStructure(
      base: base,
      effShafts: effShafts,
      genThreading: genThreading,
      genTieup: applyTieup ? [for (final r in genTieup) r.toList()] : null,
      applyTreadling: applyTreadling,
      effTreadles: genTieup.length,
      picks: picks,
      endStart: endStart,
      pickStart: pickStart,
    );
  }

  static ShedKind _shedKind(Shed shed) => switch (shed) {
        Shed.rising => ShedKind.rising,
        Shed.sinking => ShedKind.sinking,
      };

  /// Generate an authentic shadow-weave draft (Atwater or Powell) from [params]: the engine builds
  /// the threading from the block widths and layout, the twill tie-up, the treadling as drawn in and
  /// the dark/light color orders, sized in whole repeats ([ShadowWeaveParams.ends] x
  /// [ShadowWeaveParams.picks]). Like the other whole-draft structures it replaces the cloth and
  /// keeps [base]'s identity (see [_adoptGenerated]). Throws the engine's message (surfaced by frb)
  /// for parameters it refuses, and a [RangeError] for a value the wire cannot carry.
  Future<DraftDoc> generateShadowWeaveDoc(DraftDoc base, ShadowWeaveParams params) async {
    for (final (name, v) in [
      ('shafts', params.shafts),
      ('warpRepeats', params.warpRepeats),
      ('weftRepeats', params.weftRepeats),
      for (final u in params.blockUnits) ('blockUnits', u),
    ]) {
      if (v < 0 || v > 0xFFFF) throw RangeError.range(v, 0, 0xFFFF, name);
    }
    final generated = await generateShadowWeaveDto(params: shadowParamsDto(params));
    return _adoptGenerated(base, generated);
  }

  /// The wire form of [params]: one block entry per block in twill order (A first).
  @visibleForTesting
  static ShadowParamsDto shadowParamsDto(ShadowWeaveParams params) => ShadowParamsDto(
        system: switch (params.system) {
          ShadowSystem.atwater => ShadowSystemKind.atwater,
          ShadowSystem.powell => ShadowSystemKind.powell,
        },
        shafts: params.shafts,
        layout: switch (params.layout) {
          ShadowLayout.repeat => ShadowLayoutKind.repeat,
          ShadowLayout.point => ShadowLayoutKind.point,
        },
        blocks: [
          for (var b = 0; b < params.blockUnits.length; b++)
            ShadowBlockDto(block: b, units: params.blockUnits[b]),
        ],
        direction: params.reverseTwill ? TwillDirectionKind.reverse : TwillDirectionKind.forward,
        weftPhase: params.featheryEdges ? WeftPhaseKind.swapped : WeftPhaseKind.standard,
        warpRepeats: params.warpRepeats,
        weftRepeats: params.weftRepeats,
        balance: params.balanced,
      );

  /// Adopt an engine-generated whole draft onto [base]: keep the user's draft IDENTITY (name, notes),
  /// unit and colors ([inPaletteOf]), take the structure and which thread gets which color from the
  /// generator. Every generator assumes a RISING shed, so on a sinking-shed draft (counterbalance /
  /// countermarch) the engine re-expresses it with the complementary tie-up: same cloth, tie-up
  /// naming the sinking shafts.
  Future<DraftDoc> _adoptGenerated(DraftDoc base, DraftDto generated) async {
    final gen = fromDto(await draftWithShedDto(dto: generated, shed: _shedKind(base.shed)));
    return inPaletteOf(base, gen).copyWith(
      name: base.name,
      notes: base.notes,
      unit: base.unit,
    );
  }

  /// [generated] recolored into [base]'s palette, so a whole-draft structure (overshot, shadow weave,
  /// double weave) keeps the weaver's colors the way plain, twill and satin do. The generated colors
  /// are two roles: 0 is the ground (overshot's warp and tabby, shadow weave's light threads, double
  /// weave's top layer) and 1 the figure (the pattern weft, the dark threads, the bottom layer).
  ///
  /// The ground takes the color the draft's warp uses most; the figure the color its weft uses most
  /// when that is a different color, otherwise the first different color in the palette (the pattern
  /// must contrast with the ground to show). Only a palette with no second color gains one: the
  /// generator's. The palette is otherwise kept as it is, so the brush and every color the weaver
  /// added stay where they were. Ties go to the lower palette index.
  @visibleForTesting
  static DraftDoc inPaletteOf(DraftDoc base, DraftDoc generated) {
    final palette = List<DraftColor>.of(base.palette);
    if (palette.isEmpty || generated.palette.isEmpty) return generated;
    int? mostUsed(List<int> uses) {
      final counts = <int, int>{};
      for (final i in uses) {
        if (i >= 0 && i < palette.length) counts[i] = (counts[i] ?? 0) + 1;
      }
      int? best;
      for (final MapEntry(key: i, value: n) in counts.entries) {
        if (best == null || n > counts[best]! || (n == counts[best]! && i < best)) best = i;
      }
      return best;
    }

    final ground = mostUsed(base.warpColors) ?? 0;
    var figure = mostUsed(base.weftColors);
    if (figure == null || palette[figure] == palette[ground]) {
      figure = null;
      for (var i = 0; i < palette.length; i++) {
        if (palette[i] != palette[ground]) {
          figure = i;
          break;
        }
      }
    }
    // Where each generated color lands in the kept palette.
    final to = <int>[];
    for (var i = 0; i < generated.palette.length; i++) {
      if (i == 0) {
        to.add(ground);
      } else if (i == 1 && figure != null) {
        to.add(figure);
      } else {
        palette.add(generated.palette[i]);
        to.add(palette.length - 1);
      }
    }
    int map(int i) => i >= 0 && i < to.length ? to[i] : i;
    return generated.copyWith(
      palette: palette,
      warpColors: [for (final c in generated.warpColors) map(c)],
      weftColors: [for (final c in generated.weftColors) map(c)],
    );
  }

  /// The PURE overlay step of [generateStructureDoc] for basic families, split out so it is
  /// host-unit-testable without the FFI threading/tie-up generators. Overlays the (already generated)
  /// [genThreading] patch at [endStart] (null = leave threading), [genTieup] (null = leave the tie-up),
  /// and/or a straight treadling of [picks] picks (one treadle per pick, wrapping [effTreadles]) at
  /// [pickStart], OVER [base] — preserving the base's colors/thickness (resized to the new dimensions)
  /// and any untouched regions. A liftplan base is converted to treadled iff the drive is touched.
  /// A new tie-up without [applyTreadling] keeps the base's treadling, fitted to the new tie-up's
  /// treadles by [fitTreadling].
  static DraftDoc applyBasicStructure({
    required DraftDoc base,
    required int effShafts,
    List<List<int>>? genThreading,
    List<List<int>>? genTieup,
    bool applyTreadling = false,
    int effTreadles = 0,
    int picks = 0,
    int endStart = 0,
    int pickStart = 0,
  }) {
    // THREADING: overlay the generated draw at [endStart, endStart + len).
    final threadingRows = [for (final r in base.threading) r.toList()];
    if (genThreading != null) {
      final need = endStart + genThreading.length;
      while (threadingRows.length < need) {
        threadingRows.add(<int>[1]); // grow with a default shaft-1 end
      }
      for (var i = 0; i < genThreading.length; i++) {
        threadingRows[endStart + i] = genThreading[i].toList();
      }
    }

    // DRIVE: touching the tie-up or treadling yields a treadled drive (a liftplan base is converted).
    final baseDrive = base.drive;
    var tieupRows =
        baseDrive is DraftTreadled ? [for (final r in baseDrive.tieup) r.toList()] : <List<int>>[];
    var treadlingRows = baseDrive is DraftTreadled
        ? [for (final r in baseDrive.treadling) r.toList()]
        : <List<int>>[];
    final touchesDrive = genTieup != null || applyTreadling;
    // A LIFTPLAN base has no tie-up or treadling to keep: touching the drive replaces the liftplan
    // with the generated tie-up + treadling, so anything they do not fully cover would silently lose
    // its lifts (a tie-up alone left no picks at all; a short treadling dropped the rest). Refuse
    // instead, unless both are applied and the treadling covers every existing pick from pick 1.
    if (baseDrive is DraftLiftplan && touchesDrive && base.picks > 0) {
      final coversAll = genTieup != null && applyTreadling && pickStart == 0 && picks >= base.picks;
      if (!coversAll) {
        throw StructureApplyRefused(
          'This draft is driven by a lift plan, and generating a tie-up or treadling replaces it. '
          'Apply both the tie-up and the treadling, starting at pick 1 and covering all '
          '${base.picks} picks, so no pick loses its lifts.',
        );
      }
    }
    if (genTieup != null) {
      tieupRows = [for (final r in genTieup) r.toList()];
    }
    // A new tie-up without a new treadling keeps the weaver's treadling, fitted to the tie-up's
    // treadles ([fitTreadling]), so changing the structure or the threading never discards a
    // treadling that still works. [refitted] marks the picks whose treadles the fitting changed.
    List<bool>? refitted;
    if (genTieup != null && !applyTreadling && baseDrive is DraftTreadled) {
      final fitted = fitTreadling(treadlingRows, tieupRows.length).treadling;
      refitted = [
        for (var p = 0; p < treadlingRows.length; p++) !_sameTreadles(fitted[p], treadlingRows[p])
      ];
      treadlingRows = fitted;
    }
    if (applyTreadling) {
      final need = pickStart + picks;
      while (treadlingRows.length < need) {
        treadlingRows.add(<int>[1]);
      }
      for (var i = 0; i < picks; i++) {
        treadlingRows[pickStart + i] = [effTreadles == 0 ? 0 : (i % effTreadles) + 1];
      }
    }

    final newEnds = threadingRows.length;
    final DraftDrive newDrive =
        touchesDrive ? DraftTreadled(tieup: tieupRows, treadling: treadlingRows) : base.drive;
    final newPicks = touchesDrive ? treadlingRows.length : base.picks;
    final newShafts = (genThreading != null || genTieup != null) ? effShafts : base.shafts;
    final newTreadles =
        touchesDrive ? (tieupRows.isNotEmpty ? tieupRows.length : base.treadles) : base.treadles;

    // Colors + thickness: PRESERVE the base, resized to the new dimensions. A fresh cloth (no weft
    // colors yet) seeds its weft with the contrasting palette index 1 so the drawdown reads; an
    // existing cloth keeps its colors and pads any new threads with 0.
    List<int> resizeInts(List<int> src, int len, int pad) => src.length == len
        ? src.toList()
        : (src.length > len
            ? src.sublist(0, len)
            : [...src, ...List<int>.filled(len - src.length, pad)]);
    List<double> resizeDbls(List<double> src, int len) => src.isEmpty
        ? const <double>[] // empty == "all 1.0"; keep it uniform rather than materialize
        : (src.length == len
            ? src.toList()
            : (src.length > len
                ? src.sublist(0, len)
                : [...src, ...List<double>.filled(len - src.length, 1.0)]));
    final weftPad = base.weftColors.isEmpty ? (base.palette.length > 1 ? 1 : 0) : 0;

    // The picks whose treadles were rewritten: the generated treadling's span, or a pick the fitting
    // of a kept treadling changed.
    bool retreadled(int p) =>
        (applyTreadling && p >= pickStart && p < pickStart + picks) ||
        (refitted != null && p < refitted.length && refitted[p]);

    // Pick roles stay coupled to the picks like the weft colors (new picks are unknown). A pick whose
    // shed the generated treadling REPLACES gets an unknown role too: plain, twill, and satin record
    // no roles, and the old role described the shed that is gone.
    List<PickRole> resizeRoles(List<PickRole> src, int len) {
      if (src.isEmpty) return const <PickRole>[];
      return [
        for (var p = 0; p < len; p++)
          p < src.length && !retreadled(p) ? src[p] : PickRole.unknown,
      ];
    }

    // Shuttles and strands describe the weft, not the shed, so they stay with their picks like the
    // weft colors (new picks: unknown shuttle, one strand). A shot group is an instruction about a
    // shed, so a group over picks whose shed the generated treadling REPLACES is dropped; any other
    // group is kept only while its picks still share one shed.
    bool groupRetreadled(ShotGroup g) {
      for (var p = g.start; p < g.end; p++) {
        if (retreadled(p)) return true;
      }
      return false;
    }

    final out = base.copyWith(
      shafts: newShafts,
      treadles: newTreadles,
      threading: threadingRows,
      drive: newDrive,
      warpColors: resizeInts(base.warpColors, newEnds, 0),
      weftColors: resizeInts(base.weftColors, newPicks, weftPad),
      warpThickness: resizeDbls(base.warpThickness, newEnds),
      weftThickness: resizeDbls(base.weftThickness, newPicks),
      pickRoles: resizeRoles(base.pickRoles, newPicks),
      pickShuttles:
          base.pickShuttles.isEmpty ? null : [for (var p = 0; p < newPicks; p++) base.shuttleAt(p)],
      pickStrands:
          base.pickStrands.isEmpty ? null : [for (var p = 0; p < newPicks; p++) base.strandsAt(p)],
      shotGroups: [
        for (final g in base.shotGroups)
          if (!groupRetreadled(g)) g,
      ],
      // A per-thread retained WARP/WEFT section desyncs when its axis changes, so it is dropped then;
      // the file's credit and every other kept section stay (null leaves base.retained untouched).
      retained: retainedForSize(base, ends: newEnds, picks: newPicks),
    );
    return withSoundShotGroups(out);
  }

  /// [treadling] carried onto a tie-up of [treadles] treadles, keeping its pattern when it can.
  ///
  /// A straight or point treadling (one treadle a pick, from treadle 1 up to its highest and, for a
  /// point, back down) is drawn again over all [treadles], so it stays straight or pointed on a
  /// tie-up with more or fewer treadles ([TreadlingFit.redrawn]). Any other treadling is kept exactly
  /// when the tie-up has every treadle it presses ([TreadlingFit.kept]). One that presses a treadle
  /// the tie-up does not have cannot be kept, and becomes a straight treadling
  /// ([TreadlingFit.replaced]). `highest` is the highest treadle [treadling] pressed. The number of
  /// picks never changes.
  static ({List<List<int>> treadling, TreadlingFit fit, int highest}) fitTreadling(
    List<List<int>> treadling,
    int treadles,
  ) {
    var highest = 0;
    for (final row in treadling) {
      for (final t in row) {
        if (t > highest) highest = t;
      }
    }
    if (treadles < 1 || treadling.isEmpty) {
      return (treadling: treadling, fit: TreadlingFit.kept, highest: highest);
    }
    final shape = _treadlingShape(treadling, highest);
    if (shape != null) {
      final drawn = [
        for (var i = 0; i < treadling.length; i++) [_shapeTreadle(shape, i, treadles)],
      ];
      var same = true;
      for (var i = 0; i < treadling.length && same; i++) {
        same = _sameTreadles(drawn[i], treadling[i]);
      }
      return (
        treadling: same ? treadling : drawn,
        fit: same ? TreadlingFit.kept : TreadlingFit.redrawn,
        highest: highest,
      );
    }
    if (highest <= treadles) {
      return (treadling: treadling, fit: TreadlingFit.kept, highest: highest);
    }
    return (
      treadling: [
        for (var i = 0; i < treadling.length; i++) [_shapeTreadle(_Shape.straight, i, treadles)],
      ],
      fit: TreadlingFit.replaced,
      highest: highest,
    );
  }

  /// The treadle pick [i] presses in a [shape] treadling over [treadles] treadles (1-based).
  static int _shapeTreadle(_Shape shape, int i, int treadles) {
    if (shape == _Shape.straight || treadles < 2) return i % treadles + 1;
    final k = i % (2 * treadles - 2); // up 1..n, then back down n-1..2
    return k < treadles ? k + 1 : 2 * treadles - 1 - k;
  }

  /// Whether [treadling] is a straight or a point treadling over its [highest] treadle (see
  /// [fitTreadling]), or null for any other. A single treadle, pressed throughout, is neither.
  static _Shape? _treadlingShape(List<List<int>> treadling, int highest) {
    if (highest < 2 || treadling.any((row) => row.length != 1)) return null;
    for (final shape in _Shape.values) {
      if (shape == _Shape.point && highest < 3) continue; // over 2 treadles a point is straight
      var matches = true;
      for (var i = 0; i < treadling.length && matches; i++) {
        matches = treadling[i][0] == _shapeTreadle(shape, i, highest);
      }
      if (matches) return shape;
    }
    return null;
  }

  static bool _sameTreadles(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  // ---------------------------------------------------------------------------
  // Planning calculators (Phase 5.1) — pure engine math, no draft mutation.
  // ---------------------------------------------------------------------------

  /// Suggest a sett (ends per inch) from wraps-per-inch and a [structure] name
  /// ("plain" | "twill" | "satin"). Thin pass-through to the engine; the result is already rounded.
  /// (Named `suggestSettCalc` to avoid colliding with the generated `suggestSett`.)
  Future<double> suggestSettCalc(double wpi, String structure) =>
      suggestSett(wpi: wpi, structure: structure);

  /// Estimate warp length + total warp yarn for a plan. [takeupPercent] is entered as a PERCENT
  /// (10 = 10%) and converted to the engine's fraction here. Returns `(warpLength, totalWarp)` in the
  /// draft's unit. (Named `estimateWarpPlan` to avoid colliding with the generated `estimateWarpDto`.)
  Future<(double warpLength, double totalWarp)> estimateWarpPlan({
    required double finishedLength,
    required int items,
    required int ends,
    required double loomWaste,
    required double takeupPercent,
  }) async {
    // Guard the u32 wire fields against silent mod-2^32 truncation (the same THROW-don't-truncate
    // policy `_checkU16`/`_indicesToU32` enforce for ids/indices). The UI validators cap far below
    // this; this is the backstop for any direct caller.
    for (final (name, v) in [('items', items), ('ends', ends)]) {
      if (v < 0 || v > 0xFFFFFFFF) throw RangeError.range(v, 0, 0xFFFFFFFF, name);
    }
    final est = await estimateWarpDto(
      plan: WarpPlanDto(
        finishedLength: finishedLength,
        items: items,
        ends: ends,
        loomWaste: loomWaste,
        takeupShrinkage: takeupPercent / 100.0,
      ),
    );
    return (est.warpLength, est.totalWarp);
  }

  /// Estimate weft picks + total weft yarn for a plan. [takeupPercent] is entered as a PERCENT
  /// (10 = 10%, width-direction weft take-up + selvedge allowance) and converted to the engine's
  /// fraction here. Returns `(picks, totalWeft)` — `picks` is a count, `totalWeft` is in the draft's
  /// unit. (Named `estimateWeftPlan` to avoid colliding with the generated `estimateWeftDto`.)
  ///
  /// With a [draft] that records strands per pick, the engine counts them: the draft's picks are the
  /// repeat, and every pick woven carries the draft's average strands per pick (M8-06). `picks` stays
  /// the number of passes.
  Future<(int picks, double totalWeft)> estimateWeftPlan({
    required double picksPerUnit,
    required double width,
    required double wovenLength,
    required int items,
    required double takeupPercent,
    DraftDoc? draft,
  }) async {
    // Guard the u32 wire field against silent mod-2^32 truncation (THROW-don't-truncate, as the warp
    // wrapper and `_indicesToU32` do). The UI validators cap far below; this is the backstop.
    if (items < 0 || items > 0xFFFFFFFF) throw RangeError.range(items, 0, 0xFFFFFFFF, 'items');
    final plan = WeftPlanDto(
      picksPerUnit: picksPerUnit,
      width: width,
      wovenLength: wovenLength,
      items: items,
      takeup: takeupPercent / 100.0,
    );
    final est = draft != null && draft.pickStrands.isNotEmpty
        ? await estimateWeftForDraftDto(plan: plan, dto: toDto(draft))
        : await estimateWeftDto(plan: plan);
    return (est.picks, est.totalWeft);
  }

  /// Decode an engine [PreviewImage] into a [ui.Image].
  ///
  /// ORIENTATION CONTRACT (the single place it lives): `PreviewImage.rgba` is RGBA8,
  /// row-major, TOP-TO-BOTTOM — `render_rgba` (ply-weave) already emits the conventional
  /// weaving orientation (end 1 at the right, pick 1 at the top) via a final 180° flip. So
  /// decode width x height as-is and do NOT flip again; alpha is always 255. frb maps the Rust
  /// `Vec<u8>` to a tightly-packed `Uint8List` (stride = width*4), exactly what
  /// `decodeImageFromPixels` wants (no rowBytes).
  Future<ui.Image> _decodePreview(PreviewImage preview) {
    // A zero-area bitmap (a 0-end or 0-pick draft, e.g. an ungrown blank) has an empty
    // pixel buffer; `decodeImageFromPixels` never invokes its callback for it, so a bare
    // Completer would HANG forever (the same trap IntegratedDraftView guards the live
    // preview against). Fail fast instead — callers (the thumbnail) swallow it.
    if (preview.width == 0 || preview.height == 0) {
      return Future<ui.Image>.error(
        StateError('cannot decode a ${preview.width}x${preview.height} (zero-area) preview'),
      );
    }
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      preview.rgba,
      preview.width,
      preview.height,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    return completer.future;
  }

  /// Validate an editor [DraftDoc], returning structured [DraftIssue]s (empty = clean) the
  /// editor can color, list, and check at print or share. Runs through the engine validator over
  /// the wire DTO.
  Future<List<DraftIssue>> validateDto(DraftDoc doc) async {
    final issues = await validateDraft(dto: toDto(doc));
    return issues.map(_issueFromDto).toList();
  }

  // ---------------------------------------------------------------------------
  // Persistence
  // ---------------------------------------------------------------------------

  /// Save a draft as the `<id>.{wif,json,png}` triplet and return its id.
  ///
  /// [meta] is written as the sidecar, except two keys written apart from a save: whenever a
  /// sidecar for [id] is already on disk, its `notes` and its `materials` links are kept as they are
  /// there, whatever [meta] holds (an editor's meta is the one it opened the draft with). Only a
  /// first save writes [meta]'s notes; to change a saved draft's notes, use [setNotes]. A sidecar
  /// that is there but cannot be read (a device error) refuses the save with a [DraftSaveRefused],
  /// before anything is written, rather than write [meta]'s older notes and links over it; a file
  /// there that reads but is not a sidecar (not UTF-8 or JSON, or not an object) is replaced by
  /// [meta] as before (the library does not list it).
  ///
  /// Writes are atomic (tmp -> rename) and ordered: `.wif` first, sidecar last, so
  /// `list()` never observes a `.json` without its `.wif`. The thumbnail is
  /// best-effort — a failure there never fails the save.
  ///
  /// M1 persists the *original imported* WIF text verbatim (lossless, and it sidesteps
  /// the single-use-handle problem); `writeWif` is reserved for the M2 editor.
  Future<String> save({
    required String wifText,
    required DraftMeta meta,
    String? id,
  }) async {
    final dir = await _draftsDir();
    final draftId = id ?? _uuid.v4();
    // 0. A sidecar there that cannot be read refuses the save before anything is written (it is
    // read again under the lock below, which refuses the same way should it fail only then).
    if (id != null) await _keysOnDisk(dir, draftId);
    try {
      // 1. Source of truth first.
      await _atomicWriteString(File(_wifPath(dir, draftId)), wifText);
      // 2. Best-effort thumbnail (non-fatal).
      await _writeThumbnail(dir, draftId, wifText);
      // 3. Sidecar last: its presence signals "this draft is complete". Two of its keys are written
      // apart from a save, as they change: the draft's links to the library's materials and
      // swatches (the materials sheet, ADR 0016) and its notes ([setNotes], ADR 0007). A save
      // carries both forward from the sidecar on disk rather than from the meta the editor opened
      // with, so it never undoes either.
      await SidecarWrites.run(_jsonPath(dir, draftId),
          () async => _writeSidecar(dir, draftId, await _withKeysOnDisk(dir, draftId, meta)));
      return draftId;
    } on FileSystemException catch (e) {
      throw Exception('Could not save the draft: ${e.message}');
    }
  }

  /// Save an editor [DraftDoc] as the `<id>.{wif,json,png}` triplet, dual-path.
  ///
  /// If [sourceWif] is non-null the draft is persisted BYTE-IDENTICAL to it: the path the editor
  /// takes while the draft is only cosmetically changed (it also preserves source comments and
  /// exact formatting). Otherwise the doc is re-serialized via `write_wif`, which normalizes
  /// formatting and drops source COMMENTS but preserves the data: modeled sections, per-thread
  /// thickness (M4), and unrecognized sections kept verbatim in `retained` (M3) all round-trip (see
  /// docs/WIF_MAPPING.md). The editor chooses the verbatim path while its `dirtyStructural` flag is
  /// false. Returns the saved draft id.
  Future<String> saveDto(
    DraftDoc doc, {
    required DraftMeta meta,
    String? id,
    String? sourceWif,
  }) async {
    return save(wifText: await resolveSaveWif(doc, sourceWif), meta: meta, id: id);
  }

  /// Resolve the WIF text [saveDto] will persist: the original [sourceWif] VERBATIM when present
  /// (the lossless path), otherwise a fresh `write_wif(toDto(doc))` re-serialization (lossy at
  /// the WIF header). Extracted so this load-bearing dual-path branch is host-testable: the
  /// verbatim arm short-circuits the FFI `writeWif`, so it runs with no native lib.
  @visibleForTesting
  Future<String> resolveSaveWif(DraftDoc doc, String? sourceWif) async =>
      sourceWif ?? await writeWif(dto: toDto(doc));

  /// Re-render the thumbnail of saved draft [id] from its `.wif` (a library restore leaves the
  /// rebuildable thumbnail out of the backup). Best-effort like the save path: a draft that cannot
  /// be read or drawn keeps no thumbnail and the Library shows its placeholder.
  Future<void> rebuildThumbnail(String id) async {
    final dir = await _draftsDir();
    final String wifText;
    try {
      wifText = await File(_wifPath(dir, id)).readAsString();
    } on FileSystemException {
      return;
    }
    await _writeThumbnail(dir, id, wifText);
  }

  /// Whether saved draft [id] has a cloth to draw (at least one warp end and one pick), read from its
  /// WIF without the engine; null when the file cannot be read. A draft with none keeps the plain
  /// placeholder in the library: there is nothing to draw, which is not a failure (ADR 0021).
  Future<bool?> hasCloth(String id) async {
    try {
      return wifHasCloth(await File(_wifPath(await _draftsDir(), id)).readAsString());
    } on FileSystemException {
      return null;
    }
  }

  /// [hasCloth] for WIF text, sized as the engine sizes a draft: the ends are the `[THREADING]`
  /// entries (up to `[WARP] Threads`, or the highest numbered entry), the picks those of
  /// `[TREADLING]`, or of `[LIFTPLAN]` when the treadling has none.
  static bool wifHasCloth(String wif) {
    String? section;
    final threads = <String, int>{};
    final top = <String, int>{};
    final data = <String>{};
    for (final raw in const LineSplitter().convert(wif)) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith(';')) continue;
      if (line.startsWith('[') && line.endsWith(']')) {
        section = line.substring(1, line.length - 1).trim().toUpperCase();
        top.putIfAbsent(section, () => 0);
        continue;
      }
      final eq = line.indexOf('=');
      if (eq < 0 || section == null) continue;
      final key = line.substring(0, eq).trim();
      final value = line.substring(eq + 1).trim();
      if ((section == 'WARP' || section == 'WEFT') && key.toLowerCase() == 'threads') {
        threads[section] = int.tryParse(value) ?? 0;
      } else if (int.tryParse(key) case final n?) {
        if (n > (top[section] ?? 0)) top[section] = n;
        if (value.isNotEmpty) data.add(section);
      }
    }
    int count(String s, String sized) =>
        top.containsKey(s) ? math.max(top[s]!, threads[sized] ?? 0) : 0;
    final ends = count('THREADING', 'WARP');
    final picks = data.contains('TREADLING') || !top.containsKey('LIFTPLAN')
        ? count('TREADLING', 'WEFT')
        : count('LIFTPLAN', 'WEFT');
    return ends > 0 && picks > 0;
  }

  /// Render a small PNG thumbnail next to the draft. Best-effort: a null PNG encode
  /// or any render error is swallowed (the Library then shows a placeholder; only a save or a
  /// library restore writes the thumbnail again).
  Future<void> _writeThumbnail(Directory dir, String id, String wifText) async {
    ui.Image? img;
    try {
      img = await renderDrawdown(wifText, cellPx: _thumbCellPx);
      final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
      if (bytes == null) return; // encode failed; render lazily later
      await _atomicWriteBytes(
        File(_pngPath(dir, id)),
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
    } catch (_) {
      // Never fail a save over a thumbnail.
    } finally {
      img?.dispose();
    }
  }

  /// List every complete draft, newest-opened first. Scans `*.json` sidecars and
  /// pairs each with its sibling `.wif` (skipping any sidecar whose `.wif` is gone)
  /// and optional `.png`. The sidecars are read with the restore's bounds ([readListedSidecars]): a
  /// malformed one within them is skipped, not fatal; a large one is decoded on a background
  /// isolate and lists with what the Library shows; one past them is not decoded and lists, by the
  /// name at its head, whenever it starts as a JSON object (JSON or not). Nothing on disk is
  /// changed.
  Future<List<DraftEntry>> list() async {
    final dir = await _draftsDir();
    if (!await dir.exists()) return const [];
    final found = <({String id, File sidecar, File wif})>[];
    await for (final ent in dir.list()) {
      if (ent is! File || p.extension(ent.path) != '.json') continue;
      final id = p.basenameWithoutExtension(ent.path);
      try {
        final wifFile = File(_wifPath(dir, id));
        if (!await wifFile.exists()) continue; // sidecar without its .wif: skip
        found.add((id: id, sidecar: ent, wif: wifFile));
      } catch (_) {
        continue; // one bad sidecar must not break the whole Library
      }
    }
    final metas = await readListedSidecars([for (final f in found) f.sidecar], craft: 'Weaving');
    final entries = <DraftEntry>[];
    for (var i = 0; i < found.length; i++) {
      final meta = metas[i];
      if (meta == null) continue; // not a sidecar, or unreadable: skipped, as before
      try {
        final pngFile = File(_pngPath(dir, found[i].id));
        entries.add(DraftEntry(
          id: found[i].id,
          meta: meta,
          wifPath: found[i].wif.path,
          thumbPath: await pngFile.exists() ? pngFile.path : null,
        ));
      } catch (_) {
        continue;
      }
    }
    entries.sort((a, b) => b.meta.lastOpened.compareTo(a.meta.lastOpened));
    return entries;
  }

  /// Read the raw WIF text for a saved draft (re-parsed by the caller on demand).
  Future<String> readWif(String id) async {
    final dir = await _draftsDir();
    try {
      return await File(_wifPath(dir, id)).readAsString();
    } on FileSystemException catch (e) {
      throw Exception('Could not open the draft file: ${e.message}');
    }
  }

  /// Mark a draft opened (bumps `lastOpened`, rewrites the sidecar) and return the
  /// refreshed entry. Used when navigating into a saved draft.
  Future<DraftEntry> open(String id) async {
    final dir = await _draftsDir();
    // Under the sidecar lock (ADR 0016), so a link written at the same moment is not lost.
    final bumped = await SidecarWrites.run(_jsonPath(dir, id), () async {
      final meta = await _readSidecar(dir, id);
      final bumped = meta.copyWith(lastOpened: DateTime.now());
      await _writeSidecar(dir, id, bumped);
      return bumped;
    });
    final pngFile = File(_pngPath(dir, id));
    return DraftEntry(
      id: id,
      meta: bumped,
      wifPath: _wifPath(dir, id),
      thumbPath: await pngFile.exists() ? pngFile.path : null,
    );
  }

  /// Rename a draft (display name only; the uuid filename never changes).
  Future<void> rename(String id, String newName) async {
    final dir = await _draftsDir();
    await SidecarWrites.run(_jsonPath(dir, id), () async {
      final meta = await _readSidecar(dir, id);
      await _writeSidecar(dir, id, meta.copyWith(name: newName));
    });
  }

  /// The notes saved with draft [id], as its sidecar on disk holds them now (empty when it has
  /// none), read under the sidecar lock (ADR 0016) so a write already under way lands first. A
  /// sidecar over 1 MB is read and decoded on a background isolate; one over 64 MB, past the
  /// backup's limits for a sidecar, or holding a number too large for a double is refused (see
  /// [readNotesFile]). Throws a [DraftNotesException] when they could not be changed here (see
  /// [setNotes]), so the weaver is told before typing anything.
  Future<String> readNotes(String id) async => (await readNotesWithDigest(id)).notes;

  /// [readNotes], with a fingerprint of the notes ([notesDigest], worked out where the sidecar is
  /// read) to pass to [setNotes] as `expectedDigest`.
  Future<({String notes, String digest})> readNotesWithDigest(String id) async {
    final dir = await _draftsDir();
    final path = _jsonPath(dir, id);
    final read = await SidecarWrites.run(path, () => readNotesFile(path));
    if (read.problem case final problem?) throw DraftNotesException(problem.message);
    return (notes: read.notes!, digest: read.digest!);
  }

  /// Replace the notes saved with draft [id] by [notes] (ADR 0007, amendment of 2026-11-18, item 7).
  ///
  /// An edit of the sidecar's `notes` alone, under the sidecar lock (ADR 0016): every other key
  /// keeps its value and its place, unknown keys included, and the file is replaced atomically as a
  /// save replaces it (read and rewritten on a background isolate past 1 MB). The `.wif` and the
  /// thumbnail are not touched, and neither are `lastOpened` and `savedAt`, so changing the notes
  /// never marks the draft edited and runs no check. A save takes the notes from the sidecar on disk
  /// (see [save]), so an editor that opened the draft before this never undoes it, and this never
  /// undoes a save.
  ///
  /// With [expectedDigest] (the [notesDigest] of the notes as the weaver opened them, from
  /// [readNotesWithDigest]), refuses when the notes on disk are no longer those, so a second notes
  /// editor on the same draft never overwrites the first one's change. Refuses, writing nothing: notes over [DraftMeta.maxNotesChars] (an [ArgumentError]; the
  /// notes editor never asks for that), and with a [DraftNotesException] everything [readNotes]
  /// refuses.
  Future<void> setNotes(String id, String notes, {String? expectedDigest}) async {
    if (notes.length > DraftMeta.maxNotesChars) {
      throw ArgumentError.value(
          notes.length, 'notes', 'more than ${DraftMeta.maxNotesChars} characters');
    }
    final dir = await _draftsDir();
    final path = _jsonPath(dir, id);
    await SidecarWrites.run(path, () async {
      final edit = await rewriteNotesFile(path, notes, expectedDigest: expectedDigest);
      if (edit.problem case final problem?) throw DraftNotesException(problem.message);
      await _atomicWriteString(File(path), edit.rewritten!);
    });
  }

  /// Delete a draft's whole triplet. Tolerates already-missing files.
  ///
  /// Sidecar first: removing the `.json` drops the draft from the filesystem index
  /// atomically (`list()` keys off `*.json`), mirroring save()'s sidecar-last ordering
  /// so a concurrent scan never sees a half-deleted draft as present.
  Future<void> delete(String id) async {
    final dir = await _draftsDir();
    final owned = [_jsonPath(dir, id), _wifPath(dir, id), _pngPath(dir, id)];
    // Also any `.tmp` an interrupted atomic save (or links write, ADR 0016) left behind: it holds
    // draft content too, and the delete promises the draft is gone. The sidecar goes first, under
    // the sidecar lock, so a link being written cannot bring it back.
    Future<void> remove(Iterable<String> paths) async {
      for (final path in paths) {
        final f = File(path);
        if (await f.exists()) {
          try {
            await f.delete();
          } catch (_) {
            // Tolerate races / permission quirks; a leftover file is harmless.
          }
        }
      }
    }

    final json = owned.first;
    await SidecarWrites.run(json, () => remove([json, '$json.tmp', '$json.links.tmp']));
    await remove([for (final o in owned.skip(1)) ...[o, '$o.tmp']]);
    // The progress record (ADR 0023), after the sidecar: a progress write checks the sidecar under
    // its lock, so none can land after this.
    await ProgressRepository.deleteFilesIn(dir.path, id);
  }

  // ---------------------------------------------------------------------------
  // Sidecar I/O + atomic write helpers
  // ---------------------------------------------------------------------------

  Future<DraftMeta> _readSidecar(Directory dir, String id) async {
    final jsonFile = File(_jsonPath(dir, id));
    return DraftMeta.fromJson(
      jsonDecode(await jsonFile.readAsString()) as Map<String, dynamic>,
    );
  }

  Future<void> _writeSidecar(Directory dir, String id, DraftMeta meta) async {
    await _atomicWriteString(File(_jsonPath(dir, id)), jsonEncode(meta.toJson()));
  }

  /// The sidecar keys written apart from a save, which a save takes from the sidecar on disk (see
  /// [save]): the links to the library's materials and swatches, and the notes.
  static const List<String> _keysKeptOnDisk = [ProjectMaterials.key, 'notes'];

  /// [meta] with each of [_keysKeptOnDisk] as the sidecar on disk holds it now (or without it, when
  /// the sidecar holds none: no links, no notes). No sidecar yet (a first save), or a file that is
  /// not a sidecar, leaves [meta] as it is; a sidecar that cannot be read refuses ([_keysOnDisk]).
  Future<DraftMeta> _withKeysOnDisk(Directory dir, String id, DraftMeta meta) async {
    final disk = await _keysOnDisk(dir, id);
    if (disk == null) return meta;
    try {
      final json = meta.toJson();
      for (final key in _keysKeptOnDisk) {
        json.remove(key);
        if (disk.containsKey(key)) json[key] = disk[key];
      }
      return DraftMeta.fromJson(json);
    } catch (_) {
      return meta;
    }
  }

  /// The sidecar of draft [id] as a JSON object, or null when there is none or the file is not a
  /// sidecar (not UTF-8 or JSON, or not an object). Throws a [DraftSaveRefused] when it is there but
  /// the device cannot read it, so a save never writes older notes and links over it.
  Future<Map<String, dynamic>?> _keysOnDisk(Directory dir, String id) async {
    final file = File(_jsonPath(dir, id));
    final Uint8List bytes;
    try {
      if (!await file.exists()) return null;
      bytes = await file.readAsBytes();
    } on FileSystemException catch (e) {
      throw DraftSaveRefused(
          "This draft's details could not be read, so it was not saved (its notes and links are "
          'kept as they are). Try again.',
          detail: '$e');
    }
    try {
      final disk = jsonDecode(utf8.decode(bytes));
      return disk is Map<String, dynamic> ? disk : null;
    } on FormatException {
      return null;
    }
  }

  /// Write [contents] durably and atomically: flush to `<path>.tmp`, then rename
  /// over the target (rename is atomic on the same filesystem). A crash mid-write
  /// leaves only the `.tmp`, which `list()` ignores (it isn't a `.json`/`.wif`).
  Future<void> _atomicWriteString(File target, String contents) async {
    final tmp = File('${target.path}.tmp');
    await tmp.writeAsString(contents, flush: true);
    await tmp.rename(target.path);
  }

  Future<void> _atomicWriteBytes(File target, List<int> bytes) async {
    final tmp = File('${target.path}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(target.path);
  }

  // ---------------------------------------------------------------------------
  // DTO mapping — the ONLY DraftDoc <-> DraftDto bridge.
  //
  // Pure type-shape translation (no FFI, no I/O): the 1-based id <-> 0-based and the u16/u32
  // BASE conversions already happen inside the Rust bridge (dto.rs From/TryFrom), so HERE both
  // sides carry 1-based plain ints. The two real jobs are (1) the typed-list <-> plain-list
  // shape change, and (2) WIRE-RANGE reconciliation in [toDto], because DraftDoc holds 64-bit
  // ints with no range invariant while the wire narrows to u8/u16/u32 and the FFI encoder would
  // otherwise SILENTLY truncate (mod 2^bits) before the value reaches Rust. Two policies, by
  // value kind: color channels CLAMP to 0..255 (a near-boundary slider value is plausible), but
  // ids and palette indices THROW outside u16/u32 (a truncated id is a wrong id, never a
  // near-boundary value). In-range-but-dangling ids/indices pass through and are caught by the
  // engine's validate() instead.
  // ---------------------------------------------------------------------------

  /// Map a domain [DraftDoc] to the wire `DraftDto`. Color channels are clamped to 0..255.
  DraftDto toDto(DraftDoc doc) {
    return DraftDto(
      name: doc.name,
      shafts: doc.shafts,
      treadles: doc.treadles,
      shed: switch (doc.shed) {
        Shed.rising => ShedKind.rising,
        Shed.sinking => ShedKind.sinking,
      },
      unit: switch (doc.unit) {
        MeasureUnit.inches => UnitKind.inches,
        MeasureUnit.centimeters => UnitKind.centimeters,
      },
      threading: _rowsToU16(doc.threading),
      drive: switch (doc.drive) {
        DraftTreadled(:final tieup, :final treadling) => DriveDto.treadled(
            tieup: _rowsToU16(tieup),
            treadling: _rowsToU16(treadling),
          ),
        DraftLiftplan(:final liftplan) => DriveDto.liftplan(
            liftplan: _rowsToU16(liftplan),
          ),
      },
      palette: [
        for (final c in doc.palette)
          ColorDto(r: _clampChannel(c.r), g: _clampChannel(c.g), b: _clampChannel(c.b)),
      ],
      warpColors: _indicesToU32(doc.warpColors),
      weftColors: _indicesToU32(doc.weftColors),
      // Thickness is a relative f32 with no narrowing hazard (unlike ids/indices), so it maps
      // straight across as a Float32List. Empty stays empty (the engine's "uniform grid" case).
      warpThickness: Float32List.fromList(doc.warpThickness),
      weftThickness: Float32List.fromList(doc.weftThickness),
      notes: doc.notes,
      retained: [
        for (final s in doc.retained)
          RetainedSectionDto(
            name: s.name,
            entries: [
              for (final e in s.entries) RetainedEntryDto(key: e.key, value: e.value),
            ],
          ),
      ],
      pickRoles: [for (final r in doc.pickRoles) _roleKind(r)],
      // Unknown shuttles cross as 0 (the wire's sentinel); ids and counts are range-checked so a
      // corrupt value throws instead of truncating mod 256.
      pickShuttles: Uint8List.fromList([for (final s in doc.pickShuttles) _checkU8(s ?? 0)]),
      pickStrands: Uint8List.fromList([for (final n in doc.pickStrands) _checkU8(n)]),
      shotGroups: [
        for (final g in doc.shotGroups)
          ShotGroupDto(start: _checkU32(g.start), picks: _checkU32(g.count)),
      ],
      shuttleStarts: [
        for (final e in doc.shuttleStarts.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))
          ShuttleStartDto(
            shuttle: _checkU8(e.key),
            side: e.value == ShuttleSide.left ? ShuttleSideKind.left : ShuttleSideKind.right,
          ),
      ],
      construction: constructionKind(doc.construction),
    );
  }

  /// The wire form of a declared construction.
  static LayerConstructionKind constructionKind(LayerConstruction c) => switch (c) {
        LayerConstruction.none => LayerConstructionKind.none,
        LayerConstruction.twoLayers => LayerConstructionKind.twoLayers,
        LayerConstruction.tube => LayerConstructionKind.tube,
        LayerConstruction.doubleWidthFoldLeft => LayerConstructionKind.doubleWidthFoldLeft,
        LayerConstruction.doubleWidthFoldRight => LayerConstructionKind.doubleWidthFoldRight,
      };

  static LayerConstruction _construction(LayerConstructionKind k) => switch (k) {
        LayerConstructionKind.none => LayerConstruction.none,
        LayerConstructionKind.twoLayers => LayerConstruction.twoLayers,
        LayerConstructionKind.tube => LayerConstruction.tube,
        LayerConstructionKind.doubleWidthFoldLeft => LayerConstruction.doubleWidthFoldLeft,
        LayerConstructionKind.doubleWidthFoldRight => LayerConstruction.doubleWidthFoldRight,
      };

  static int _checkU8(int v) {
    if (v < 0 || v > 0xFF) throw RangeError.range(v, 0, 0xFF, 'u8');
    return v;
  }

  static int _checkU32(int v) {
    if (v < 0 || v > 0xFFFFFFFF) throw RangeError.range(v, 0, 0xFFFFFFFF, 'u32');
    return v;
  }

  static PickRoleKind _roleKind(PickRole r) => switch (r) {
        PickRole.unknown => PickRoleKind.unknown,
        PickRole.pattern => PickRoleKind.pattern,
        PickRole.tabby => PickRoleKind.tabby,
        PickRole.topLayer => PickRoleKind.topLayer,
        PickRole.bottomLayer => PickRoleKind.bottomLayer,
      };

  static PickRole _role(PickRoleKind k) => switch (k) {
        PickRoleKind.unknown => PickRole.unknown,
        PickRoleKind.pattern => PickRole.pattern,
        PickRoleKind.tabby => PickRole.tabby,
        PickRoleKind.topLayer => PickRole.topLayer,
        PickRoleKind.bottomLayer => PickRole.bottomLayer,
      };

  /// Map a wire `DraftDto` back to a domain [DraftDoc].
  DraftDoc fromDto(DraftDto dto) {
    return DraftDoc(
      name: dto.name,
      shafts: dto.shafts,
      treadles: dto.treadles,
      shed: switch (dto.shed) {
        ShedKind.rising => Shed.rising,
        ShedKind.sinking => Shed.sinking,
      },
      unit: switch (dto.unit) {
        UnitKind.inches => MeasureUnit.inches,
        UnitKind.centimeters => MeasureUnit.centimeters,
      },
      threading: _rowsFromU16(dto.threading),
      drive: switch (dto.drive) {
        DriveDto_Treadled(:final tieup, :final treadling) => DraftTreadled(
            tieup: _rowsFromU16(tieup),
            treadling: _rowsFromU16(treadling),
          ),
        DriveDto_Liftplan(:final liftplan) => DraftLiftplan(
            liftplan: _rowsFromU16(liftplan),
          ),
      },
      palette: [
        for (final c in dto.palette) DraftColor(r: c.r, g: c.g, b: c.b),
      ],
      warpColors: List<int>.of(dto.warpColors),
      weftColors: List<int>.of(dto.weftColors),
      warpThickness: List<double>.of(dto.warpThickness),
      weftThickness: List<double>.of(dto.weftThickness),
      notes: dto.notes,
      retained: [
        for (final s in dto.retained)
          RetainedSection(
            s.name,
            [for (final e in s.entries) RetainedEntry(e.key, e.value)],
          ),
      ],
      pickRoles: [for (final k in dto.pickRoles) _role(k)],
      pickShuttles: [for (final s in dto.pickShuttles) s == 0 ? null : s],
      pickStrands: List<int>.of(dto.pickStrands),
      shotGroups: [for (final g in dto.shotGroups) ShotGroup(g.start, g.picks)],
      shuttleStarts: {
        for (final s in dto.shuttleStarts)
          s.shuttle: s.side == ShuttleSideKind.left ? ShuttleSide.left : ShuttleSide.right,
      },
      construction: _construction(dto.construction),
    );
  }

  DraftIssue _issueFromDto(ValidationIssueDto issue) => issueFromDto(issue);

  /// The wire issue as the editor's [DraftIssue]: its severity, words, code, place and location
  /// (ADR 0021).
  static DraftIssue issueFromDto(ValidationIssueDto issue) => DraftIssue(
        severity: switch (issue.severity) {
          SeverityKind.error => IssueSeverity.error,
          SeverityKind.warning => IssueSeverity.warning,
          SeverityKind.unsupported => IssueSeverity.unsupported,
          SeverityKind.info => IssueSeverity.info,
        },
        message: issue.message,
        code: issue.code,
        place: issue.place,
        location: switch (issue.location) {
          null => null,
          final l => DraftPlace(
              kind: switch (l.kind) {
                WeaveLocationKind.threading => DraftPlaceKind.threading,
                WeaveLocationKind.tieUp => DraftPlaceKind.tieUp,
                WeaveLocationKind.treadling => DraftPlaceKind.treadling,
                WeaveLocationKind.liftPlan => DraftPlaceKind.liftPlan,
                WeaveLocationKind.warpColor => DraftPlaceKind.warpColor,
                WeaveLocationKind.weftColor => DraftPlaceKind.weftColor,
                WeaveLocationKind.pick => DraftPlaceKind.pick,
                WeaveLocationKind.picks => DraftPlaceKind.picks,
                WeaveLocationKind.pickList => DraftPlaceKind.pickList,
                WeaveLocationKind.pickRanges => DraftPlaceKind.pickRanges,
                WeaveLocationKind.shaft => DraftPlaceKind.shaft,
                WeaveLocationKind.shuttle => DraftPlaceKind.shuttle,
              },
              end: l.end,
              pick: l.pick,
              lastPick: l.lastPick,
              shaft: l.shaft,
              treadle: l.treadle,
              color: l.color,
              shuttle: l.shuttle,
            ),
        },
      );

  /// Clamp a color channel to the wire's 0..255 (u8) range (see the mapping note above).
  /// Channels CLAMP (not throw) because an out-of-range channel is a plausible near-boundary
  /// editor value (a slider overshoot) where clamping is the right behavior.
  static int _clampChannel(int v) => v < 0 ? 0 : (v > 255 ? 255 : v);

  /// Plain `List<List<int>>` -> wire `List<Uint16List>` (one row per entry), guarding each id
  /// against the u16 range. Ids THROW (not clamp): a shaft/treadle id outside 0..65535 is not a
  /// near-boundary value but corruption, and `Uint16List.fromList` would otherwise silently
  /// truncate it mod 65536 into a different, valid-looking id. (An in-range but semantically
  /// dangling id, e.g. shaft 5 of a 2-shaft draft, is NOT caught here on purpose; it stays a
  /// clean u16 and the engine's `validate()` reports it as an Error.)
  static List<Uint16List> _rowsToU16(List<List<int>> rows) =>
      [for (final r in rows) Uint16List.fromList([for (final v in r) _checkU16(v)])];

  static int _checkU16(int v) {
    if (v < 0 || v > 0xFFFF) {
      throw RangeError.range(v, 0, 0xFFFF, 'shaft/treadle id');
    }
    return v;
  }

  /// Plain `List<int>` of palette indices -> wire `Uint32List`, guarding each against the u32
  /// range for the same reason ids throw (a negative index would wrap to a huge positive). An
  /// in-range index past the palette end stays valid here and is flagged by `validate()`.
  static Uint32List _indicesToU32(List<int> indices) {
    for (final v in indices) {
      if (v < 0 || v > 0xFFFFFFFF) {
        throw RangeError.range(v, 0, 0xFFFFFFFF, 'color index');
      }
    }
    return Uint32List.fromList(indices);
  }

  /// Wire `List<Uint16List>` -> plain growable `List<List<int>>`.
  static List<List<int>> _rowsFromU16(List<Uint16List> rows) =>
      [for (final r in rows) List<int>.of(r)];
}

/// A user-facing sentence for a failed preview render. The engine already falls back to the largest
/// resolution that fits the device budget, so a [RenderFailure] means the draft is too large to draw
/// even at one pixel per intersection (or memory ran out); anything else keeps its own message.
String previewErrorMessage(Object error) {
  if (error is RenderFailure) {
    return switch (error.kind) {
      RenderFailureKind.tooLarge => 'This draft is too large to preview on this device.',
      RenderFailureKind.outOfMemory => 'There was not enough memory to draw this preview.',
      RenderFailureKind.invalidDraft => 'This draft could not be drawn.',
      RenderFailureKind.invalidRegion => 'This part of the draft could not be drawn.',
    };
  }
  return '$error';
}

/// A user-facing sentence for a failed VIEWPORT render (the editor's region path for a large
/// draft). The draft itself is never too large there, only the part in view: too many intersections
/// fit on screen at the current zoom, so the fix is to zoom in. Other failures read as in
/// [previewErrorMessage].
String regionPreviewErrorMessage(Object error) {
  if (error is RenderFailure && error.kind == RenderFailureKind.tooLarge) {
    return 'Too much of this draft is in view to draw at once. Zoom in to see the cloth.';
  }
  return previewErrorMessage(error);
}

/// How [DraftRepository.fitTreadling] carried a treadling onto a new tie-up.
enum TreadlingFit {
  /// Exactly as it was: the tie-up has every treadle it presses.
  kept,

  /// A straight or point treadling, drawn again over the new tie-up's treadles.
  redrawn,

  /// It pressed a treadle the new tie-up does not have, so it is now a straight treadling.
  replaced,
}

/// The treadling patterns [DraftRepository.fitTreadling] draws again over a new tie-up.
enum _Shape { straight, point }

/// Why [DraftRepository.applyBasicStructure] refused to apply a generated structure: applying it
/// would have lost existing picks. [toString] is the plain message shown to the user.
class StructureApplyRefused implements Exception {
  const StructureApplyRefused(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Why [DraftRepository.readNotes] or [DraftRepository.setNotes] could not read or change a draft's
/// notes. [message] is the plain sentence shown to the user.
class DraftNotesException implements Exception {
  const DraftNotesException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Why [DraftRepository.save] refused to save a draft: its sidecar is there but could not be read,
/// so writing would put older notes and links over it. [message] is the plain sentence shown to the
/// user; [detail] is for logs.
class DraftSaveRefused implements Exception {
  const DraftSaveRefused(this.message, {this.detail});
  final String message;
  final String? detail;

  @override
  String toString() => message;
}
