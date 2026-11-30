import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/library_backup.dart' show BackupCraft;
import '../models/draft_doc.dart' show DraftColor;
import '../models/draft_meta.dart';
import '../models/knit_stitches.dart';
import '../models/native_format.dart';
import '../print/knit_print.dart';
import '../print/print_export.dart' show PdfExportText;
import '../rust/dto.dart' show ColorDto, SeverityKind;
import '../rust/knit_dto.dart'
    show KnitIssueDto, KnitLocationDto, KnitLocationKind, KnitPatternDto, RepeatDto;
import '../state/knit_editor_providers.dart';
import '../state/knit_editor_state.dart';
import '../state/material_providers.dart' show openProjectProvider;
import '../theme/ply_colors.dart';
import '../widgets/cable_builder_dialog.dart';
import '../widgets/knit_chart_view.dart';
import '../widgets/knit_legend_sheet.dart';
import '../widgets/knit_planning_sheet.dart';
import '../widgets/knit_repeat_dialog.dart';
import '../widgets/knit_settings_sheet.dart';
import '../widgets/name_input_dialog.dart';
import '../widgets/project_materials_sheet.dart';
import '../widgets/rgb_color_picker.dart';
import '../widgets/unsaved_changes_guard.dart';
import 'knit_sections_screen.dart';
import 'knit_tracker_screen.dart';
import 'knit_written_screen.dart';

/// The knit editor's overflow-menu actions.
enum _EditorMenu {
  zoomIn,
  zoomOut,
  written,
  sections,
  knitRowByRow,
  pdf,
  legend,
  planning,
  materials,
  settings
}

/// The knitting chart editor (M5): paint a chart of stitch symbols, resize the grid, undo/redo, see
/// live stitch-count validation, and save to the on-device knit library. The knit analog of the
/// weaving `EditorScreen`; the gauge/yardage panel and cable placement layer on next.
class KnitEditorScreen extends ConsumerStatefulWidget {
  const KnitEditorScreen({this.openId, this.initialPattern, this.openTracker = false, super.key});

  /// When non-null, open this SAVED pattern (by id) instead of a fresh blank starter.
  final String? openId;

  /// When non-null (and [openId] is null), start editing this freshly-built pattern (from the New
  /// pattern setup screen) instead of the default blank 8x8.
  final KnitPatternDto? initialPattern;

  /// Open Knit row by row as soon as the saved pattern [openId] is on screen, as its menu entry does
  /// (a library tile's way to continue at the saved place, ADR 0023). Back from the tracker is this
  /// editor.
  final bool openTracker;

  @override
  ConsumerState<KnitEditorScreen> createState() => _KnitEditorScreenState();
}

class _KnitEditorScreenState extends ConsumerState<KnitEditorScreen>
    with UnsavedChangesGuard<KnitEditorScreen> {
  bool _loading = true;
  String? _error;
  String? _id; // the saved pattern id; null until the first save
  String _name = 'Knitting pattern';
  DateTime? _savedAt;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final repo = ref.read(knitRepositoryProvider);
      if (widget.openId != null) {
        // Open a saved pattern: read its chart + bump lastOpened. The id is adopted only after the
        // file parsed, so a pattern that fails to open (unreadable, or saved by a newer Ply) can never
        // become this session's save target; Save is also disabled while [_error] is set.
        final pattern = await repo.readPattern(widget.openId!);
        final entry = await repo.openKnit(widget.openId!);
        if (!mounted) return;
        _id = entry.id;
        _name = entry.meta.name;
        // The project the planning calculator offers linked swatches for (ADR 0016).
        ref.read(openProjectProvider.notifier).state = (craft: BackupCraft.knitting, id: _id);
        _savedAt = entry.meta.savedAt;
        ref.read(knitEditorProvider.notifier).load(pattern);
      } else if (widget.initialPattern != null) {
        // Built by the New pattern setup screen (size / gauge / construction / starting stitch).
        // Yield once so the provider write lands AFTER this build frame: `_load` is kicked off from
        // initState (which runs DURING build), and Riverpod forbids mutating a provider then. The
        // other two branches defer naturally by awaiting their async load first; this one has nothing
        // to await, so it must yield explicitly or it throws "modify a provider while building".
        await Future<void>.delayed(Duration.zero);
        if (!mounted) return;
        ref.read(knitEditorProvider.notifier).load(widget.initialPattern!);
      } else {
        // A fresh pattern: the engine blank carries the builtin legend; start it as an 8x8 grid on a
        // clean state so the starter has no undo history.
        final blank = await repo.blank();
        if (!mounted) return;
        final starter = KnitEditorState(pattern: blank).resizeChart(8, 8).pattern;
        ref.read(knitEditorProvider.notifier).load(starter);
      }
      if (widget.openId == null) {
        ref.read(openProjectProvider.notifier).state = (craft: BackupCraft.knitting, id: null);
      }
      setState(() => _loading = false);
      if (widget.openTracker && _id != null) _openTracker();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e is NativeFormatException ? e.message : 'Could not open the knitting pattern: $e';
        _loading = false;
      });
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  /// Step the chart zoom by [delta] pixels-per-cell, clamped to the editor's bounds.
  void _zoom(int delta) {
    final z = ref.read(knitZoomProvider);
    final next = (z + delta).clamp(kKnitZoomMin, kKnitZoomMax);
    if (next != z) ref.read(knitZoomProvider.notifier).state = next;
  }

  /// Dirty-on-exit guard input (see [UnsavedChangesGuard]). Nothing is unsaved while loading or after
  /// a failed open (the provider may still hold a PREVIOUS session's pattern until this one loads);
  /// otherwise it is the editor state's identity-based [KnitEditorState.isDirty].
  @override
  bool get hasUnsavedChanges => !_loading && _error == null && ref.read(knitEditorProvider).isDirty;

  /// The normal save flow (the Save button and the leave prompt's Save both run it, via
  /// [guardedSave], which also makes a second request join an in-flight one). Saves in place: the
  /// editor stays open. Resolves true only when the pattern was written.
  @override
  Future<bool> performSave() async {
    // Capture ONCE: this exact instance is what gets written AND what becomes the saved baseline, so
    // an edit landing during the write's async gap still reads as unsaved afterwards.
    final pattern = ref.read(knitEditorProvider).pattern;
    // A pattern needs something to knit: chart cells, or sections (a construction can be written
    // without a chart, for example a shoulder in short rows).
    if ((pattern.chart.width == 0 || pattern.chart.rows.isEmpty) && pattern.sections.isEmpty) {
      _snack('Add some rows and stitches before saving.');
      return false;
    }
    var name = _name;
    if (_id == null) {
      final entered = await promptForName(
        context,
        title: 'Name this pattern',
        confirmLabel: 'Save',
        initial: name,
        fieldLabel: 'Pattern name',
        validator: projectNameProblem,
      );
      if (entered == null) return false; // cancelled or left blank
      name = entered;
    }
    if (!mounted) return false; // the name dialog is an async gap
    setState(() => _saving = true);
    try {
      final repo = ref.read(knitRepositoryProvider);
      final now = DateTime.now();
      final meta =
          DraftMeta(name: name, craft: 'Knitting', savedAt: _savedAt ?? now, lastOpened: now);
      final id = await repo.saveKnit(pattern: pattern, meta: meta, id: _id);
      // Written. If the editor was discarded while the write was in flight, stop here: `ref` is
      // unusable once disposed, and the next session's load resets the baseline anyway.
      if (!mounted) return true;
      ref.read(knitEditorProvider.notifier).markSaved(pattern);
      ref.read(openProjectProvider.notifier).state = (craft: BackupCraft.knitting, id: id);
      setState(() {
        _id = id;
        _name = name;
        _savedAt ??= now;
        _saving = false;
      });
      _snack('Saved to your knit patterns.');
      return true;
    } on NativeFormatException catch (e) {
      // The file on disk is one this build must not replace (a newer Ply's, say). Forget the id so the
      // next Save asks for a name and creates a NEW pattern, leaving the original untouched.
      if (!mounted) return false;
      setState(() {
        _id = null;
        _saving = false;
      });
      _snack('${e.message} Save again to keep your changes as a new pattern.');
      return false;
    } catch (e) {
      if (!mounted) return false;
      setState(() => _saving = false);
      _snack('Could not save: $e');
      return false;
    }
  }

  /// Open the row-by-row tracker on the pattern as it is on screen. Progress is kept with the saved
  /// pattern, so an unsaved pattern is asked to be saved first; the tracker never writes the pattern.
  /// Its Show on chart comes back here and highlights the row, as a finding's Show does.
  void _openTracker() {
    final id = _id;
    if (id == null) {
      _snack('Save the pattern first to keep your place.');
      return;
    }
    final editor = ref.read(knitEditorProvider);
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => KnitTrackerScreen(
        projectId: id,
        pattern: editor.pattern,
        name: _name,
        unsavedEdits: editor.isDirty,
        onShow: (where) {
          if (mounted) showKnitPlace(context, ref, where);
        },
      ),
    ));
  }

  /// Fill the current selection with the active stitch + color (one undo entry), then clear it. A cable
  /// brush spans columns and can't fill a region, so it is blocked with a hint instead of a silent
  /// no-op.
  void _fillSelection() {
    final sel = ref.read(knitSelectionProvider);
    if (sel == null) return;
    final stitch = ref.read(activeKnitStitchProvider);
    final legend = ref.read(knitEditorProvider).pattern.legend.stitches;
    final isCable = stitch >= 0 && stitch < legend.length && legend[stitch].cable != null;
    if (isCable) {
      _snack('Cables span columns and can’t fill a region — pick a single stitch.');
      return;
    }
    final brush = ref.read(activeKnitColorProvider);
    ref.read(knitEditorProvider.notifier).fillRegion(
          sel.rowMin,
          sel.colMin,
          sel.rowMax,
          sel.colMax,
          stitch,
          brush >= 0 ? brush : null,
          keepColor: brush == knitColorKeep,
          keepStitch: stitch == knitStitchKeep,
        );
    ref.read(knitSelectionProvider.notifier).state = null; // clear after filling
  }

  /// Mark the selected stitches as a repeat (a number of times, or to the end of the row) on every
  /// selected row, or remove the repeats they overlap, then clear the selection. One undo entry.
  Future<void> _repeatSelection() async {
    final sel = ref.read(knitSelectionProvider);
    if (sel == null) return;
    final editor = ref.read(knitEditorProvider);
    final rows = editor.pattern.chart.rows;
    // Preselect the count of a repeat already marked on exactly these stitches (first selected row).
    RepeatDto? initial;
    if (sel.rowMin >= 0 && sel.rowMin < rows.length) {
      for (final s in rows[sel.rowMin].repeats) {
        if (s.start == sel.colMin && s.end == sel.colMax + 1) initial = s.count;
      }
    }
    final choice = await showRepeatDialog(
      context,
      where: describeRepeatSelection(
        colMin: sel.colMin,
        colMax: sel.colMax,
        rowMin: sel.rowMin,
        rowMax: sel.rowMax,
        width: editor.pattern.chart.width,
      ),
      canRemove: editor.hasRepeatIn(sel.rowMin, sel.colMin, sel.rowMax, sel.colMax),
      initial: initial,
    );
    if (choice == null || !mounted) return;
    final notifier = ref.read(knitEditorProvider.notifier);
    switch (choice) {
      case MarkRepeatChoice(:final count):
        notifier.markRepeat(sel.rowMin, sel.colMin, sel.rowMax, sel.colMax, count);
      case RemoveRepeatChoice():
        notifier.clearRepeats(sel.rowMin, sel.colMin, sel.rowMax, sel.colMax);
    }
    ref.read(knitSelectionProvider.notifier).state = null;
  }

  @override
  Widget build(BuildContext context) {
    final canUndo = ref.watch(knitEditorProvider.select((s) => s.canUndo));
    final canRedo = ref.watch(knitEditorProvider.select((s) => s.canRedo));
    final select = ref.watch(knitToolProvider) == KnitTool.select;
    final selection = ref.watch(knitSelectionProvider);
    // Dirty-on-exit guard: canPop=false routes the back button / system back through the leave
    // prompt. Selecting the bool keeps the rebuild to when it flips, not every paint.
    final edited = ref.watch(knitEditorProvider.select((s) => s.isDirty));
    // Offered once the knitter has a material or swatch, or the pattern links one (ADR 0016).
    final offerMaterials =
        ref.watch(offerProjectMaterialsProvider((craft: BackupCraft.knitting, id: _id)));
    return PopScope<Object?>(
      canPop: _loading || _error != null || !edited,
      onPopInvokedWithResult: onLeaveRequested,
      child: Scaffold(
        appBar: AppBar(
          title: Text(_name),
          actions: [
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: select ? 'Selecting (tap to draw)' : 'Drawing (tap to select)',
              isSelected: select,
              icon: Icon(select ? Icons.select_all : Icons.edit_outlined),
              onPressed: () {
                final next = select ? KnitTool.paint : KnitTool.select;
                ref.read(knitToolProvider.notifier).state = next;
                if (next == KnitTool.paint) ref.read(knitSelectionProvider.notifier).state = null;
              },
            ),
            if (select && selection != null) ...[
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: 'Fill selection',
                icon: const Icon(Icons.format_color_fill),
                onPressed: _fillSelection,
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: 'Mark repeat',
                icon: const Icon(Icons.repeat),
                onPressed: _repeatSelection,
              ),
            ],
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: 'Save',
              icon: _saving
                  ? const SizedBox(
                      width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.save_outlined),
              // Nothing to save while loading or after a failed open (the provider may still hold a
              // PREVIOUS session's pattern).
              onPressed: _saving || _loading || _error != null ? null : guardedSave,
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: 'Undo',
              icon: const Icon(Icons.undo),
              onPressed: canUndo ? () => ref.read(knitEditorProvider.notifier).undo() : null,
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: 'Redo',
              icon: const Icon(Icons.redo),
              onPressed: canRedo ? () => ref.read(knitEditorProvider.notifier).redo() : null,
            ),
            PopupMenuButton<_EditorMenu>(
              tooltip: 'More',
              onSelected: (m) => switch (m) {
                _EditorMenu.zoomIn => _zoom(kKnitZoomStep),
                _EditorMenu.zoomOut => _zoom(-kKnitZoomStep),
                _EditorMenu.written => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => KnitWrittenScreen(patternName: _name)),
                  ),
                _EditorMenu.sections => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => const KnitSectionsScreen()),
                  ),
                _EditorMenu.knitRowByRow => _openTracker(),
                _EditorMenu.pdf => printOrShareKnitPdf(context, ref, name: _name),
                _EditorMenu.legend => showKnitLegendSheet(context),
                _EditorMenu.planning => showKnitPlanningSheet(context),
                _EditorMenu.materials =>
                  showProjectMaterials(context, craft: BackupCraft.knitting, id: _id),
                _EditorMenu.settings => showKnitSettingsSheet(context),
              },
              itemBuilder: (_) => [
                const PopupMenuItem(
                  value: _EditorMenu.zoomIn,
                  child: ListTile(
                    leading: Icon(Icons.zoom_in),
                    title: Text('Zoom in'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                const PopupMenuItem(
                  value: _EditorMenu.zoomOut,
                  child: ListTile(
                    leading: Icon(Icons.zoom_out),
                    title: Text('Zoom out'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                const PopupMenuDivider(),
                const PopupMenuItem(
                  value: _EditorMenu.written,
                  child: ListTile(
                    leading: Icon(Icons.format_list_numbered),
                    title: Text('Written instructions'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                // Sections are edited on the pattern loaded here; not while loading or after a failed
                // open (the provider may still hold a PREVIOUS session's pattern).
                PopupMenuItem(
                  value: _EditorMenu.sections,
                  enabled: !_loading && _error == null,
                  child: const ListTile(
                    leading: Icon(Icons.view_agenda_outlined),
                    title: Text('Sections'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                // Knit the pattern row by row, keeping your place (ADR 0023). Not while loading or
                // after a failed open.
                PopupMenuItem(
                  value: _EditorMenu.knitRowByRow,
                  enabled: !_loading && _error == null,
                  child: const ListTile(
                    leading: Icon(Icons.playlist_play),
                    title: Text('$kKnitTrackerTitle…'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                // Nothing to print while loading or after a failed open (the provider may still hold
                // a PREVIOUS session's pattern).
                PopupMenuItem(
                  value: _EditorMenu.pdf,
                  enabled: !_loading && _error == null,
                  child: const ListTile(
                    leading: Icon(Icons.print_outlined),
                    title: Text(PdfExportText.action),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                const PopupMenuItem(
                  value: _EditorMenu.legend,
                  child: ListTile(
                    leading: Icon(Icons.menu_book_outlined),
                    title: Text('Stitch key'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                const PopupMenuItem(
                  value: _EditorMenu.planning,
                  child: ListTile(
                    leading: Icon(Icons.calculate_outlined),
                    title: Text('Gauge & yardage'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                if (offerMaterials)
                  const PopupMenuItem(
                    value: _EditorMenu.materials,
                    child: ListTile(
                      leading: Icon(Icons.inventory_2_outlined),
                      title: Text('$kProjectMaterialsTitle…'),
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                const PopupMenuItem(
                  value: _EditorMenu.settings,
                  child: ListTile(
                    leading: Icon(Icons.tune),
                    title: Text('Pattern settings'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
              ],
            ),
          ],
        ),
        body: _buildBody(),
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
        child: Padding(
            padding: const EdgeInsets.all(32), child: Text(_error!, textAlign: TextAlign.center)),
      );
    }
    return const Column(
      children: [
        Expanded(child: KnitChartView()),
        _KnitValidationBar(),
        Divider(height: 1),
        _KnitToolBar(),
      ],
    );
  }
}

/// The inline validation band: full stitch-count balancing + structural issues. ZERO CHROME WHEN
/// CLEAN. Collapsed to a one-line summary (worst severity drives the tone); tap to expand a bounded,
/// scrollable list with Errors sorted first. Severity-coded (Errors red, Warnings amber).
class _KnitValidationBar extends ConsumerWidget {
  const _KnitValidationBar();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final issues = ref.watch(knitValidationProvider).valueOrNull ?? const <KnitIssueDto>[];
    if (issues.isEmpty) return const SizedBox.shrink();

    final colors = Theme.of(context).colorScheme;
    final warning = Theme.of(context).extension<PlyColors>()?.warning ?? const Color(0xFFB26A00);
    final errors = issues.where((i) => i.severity == SeverityKind.error).length;
    final warnings = issues.length - errors;
    final hasError = errors > 0;
    final tone = hasError ? colors.error : warning;
    final bg = hasError ? colors.errorContainer : warning.withValues(alpha: 0.12);
    final headerIcon = hasError ? Icons.error_outline : Icons.warning_amber_rounded;
    final expanded = ref.watch(knitIssuesExpandedProvider);

    // Errors first, then warnings, preserving the engine's order within each group.
    final sorted = [
      ...issues.where((i) => i.severity == SeverityKind.error),
      ...issues.where((i) => i.severity != SeverityKind.error),
    ];

    return Material(
      elevation: 1,
      color: bg,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            liveRegion: true,
            button: true,
            label: _summary(errors, warnings),
            child: InkWell(
              onTap: () => ref.read(knitIssuesExpandedProvider.notifier).state = !expanded,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  children: [
                    Icon(headerIcon, size: 20, color: tone),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        issues.length == 1 ? issues.first.message : _summary(errors, warnings),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ),
                    Icon(expanded ? Icons.expand_less : Icons.expand_more, size: 20, color: tone),
                  ],
                ),
              ),
            ),
          ),
          if (expanded)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 160),
              child: ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                itemCount: sorted.length,
                separatorBuilder: (_, __) => const SizedBox(height: 4),
                itemBuilder: (_, i) {
                  final issue = sorted[i];
                  final isErr = issue.severity == SeverityKind.error;
                  final place = issue.place;
                  final location = issue.location;
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(isErr ? Icons.error_outline : Icons.warning_amber_rounded,
                          size: 16, color: isErr ? colors.error : warning),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // The place in words (ADR 0021), so a finding says where it is.
                            if (place != null)
                              Text(place,
                                  style: Theme.of(context)
                                      .textTheme
                                      .labelSmall
                                      ?.copyWith(fontWeight: FontWeight.bold)),
                            Text(issue.message, style: Theme.of(context).textTheme.bodySmall),
                          ],
                        ),
                      ),
                      if (location != null)
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: () => showKnitPlace(context, ref, location),
                          child:
                              Text('Show', semanticsLabel: 'Show ${place ?? 'it'} in the pattern'),
                        ),
                    ],
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  static String _summary(int errors, int warnings) {
    final parts = <String>[];
    if (errors > 0) parts.add('$errors ${errors == 1 ? 'error' : 'errors'}');
    if (warnings > 0) parts.add('$warnings ${warnings == 1 ? 'warning' : 'warnings'}');
    return parts.isEmpty ? 'No issues' : parts.join(', ');
  }
}

/// Go to a validation finding's place (ADR 0021): a chart cell, row or repeat is selected and brought
/// into view, in whichever tool is in use (the chart keeps scrolling; the select tool's Fill and Mark
/// repeat then work on it); a section finding opens the Sections screen at its step, outlined.
void showKnitPlace(BuildContext context, WidgetRef ref, KnitLocationDto location) {
  final row = location.row;
  switch (location.kind) {
    case KnitLocationKind.step:
      final section = location.section;
      Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => KnitSectionsScreen(focusSection: section, focusStep: location.step)));
      return;
    case KnitLocationKind.cell || KnitLocationKind.row || KnitLocationKind.repeat:
      final chart = ref.read(knitEditorProvider).pattern.chart;
      if (row == null || row < 0 || row >= chart.rows.length || chart.width == 0) return;
      final last = chart.width - 1;
      final (from, to) = switch (location.kind) {
        KnitLocationKind.cell => (location.column ?? 0, location.column ?? 0),
        KnitLocationKind.repeat => (location.column ?? 0, (location.endColumn ?? 1) - 1),
        _ => (0, last),
      };
      int clamp(int c) => c < 0 ? 0 : (c > last ? last : c);
      final a = clamp(from), b = clamp(to < from ? from : to);
      ref.read(knitSelectionProvider.notifier).state = KnitSelection(row, a, row, b);
      final reveal = ref.read(knitRevealProvider.notifier);
      reveal.state = KnitReveal(row, a, b, (reveal.state?.serial ?? 0) + 1);
  }
}

/// The short, user-facing name of a brush-picker section.
String _categoryLabel(KnitBrushCategory c) => switch (c) {
      KnitBrushCategory.basic => 'Basic',
      KnitBrushCategory.decreases => 'Decreases',
      KnitBrushCategory.increases => 'Increases',
      KnitBrushCategory.cables => 'Cables',
    };

/// The bottom tool bar: rows/cols steppers + the stitch brush picker.
class _KnitToolBar extends ConsumerWidget {
  const _KnitToolBar();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dims = ref.watch(
        knitEditorProvider.select((s) => (s.pattern.chart.width, s.pattern.chart.rows.length)));
    final active = ref.watch(activeKnitStitchProvider);
    // Watch the legend so custom cable brushes appear/select live. The legend object identity only
    // changes when a cable is added (other edits reuse it), so this rebuilds rarely.
    final legend = ref.watch(knitEditorProvider.select((s) => s.pattern.legend));
    final category = ref.watch(knitBrushCategoryProvider);
    final cols = dims.$1;
    final rows = dims.$2;

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _Stepper(
                    label: 'Sts', value: cols, onChanged: (v) => _resize(context, ref, v, rows)),
                const SizedBox(width: 16),
                _Stepper(
                    label: 'Rows', value: rows, onChanged: (v) => _resize(context, ref, cols, v)),
              ],
            ),
            const SizedBox(height: 6),
            // Collapsible brush SECTIONS: pick a category to show just that group of stitches, so the
            // full vocabulary (basic + decreases + increases + cables) stays compact instead of one
            // long scroll. The active brush is unaffected — this only filters which chips are visible.
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final cat in KnitBrushCategory.values)
                  ChoiceChip(
                    label: Text(_categoryLabel(cat)),
                    selected: category == cat,
                    onSelected: (_) => ref.read(knitBrushCategoryProvider.notifier).state = cat,
                  ),
              ],
            ),
            const SizedBox(height: 6),
            SizedBox(
              height: 40,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  // "Keep" — paint only the color, leaving the cell's stitch symbol in place (the
                  // mirror of the color row's "Keep"). Always available, in every section.
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      label: const Text('Keep'),
                      tooltip: 'Keep the stitch — paint only the color',
                      selected: active == knitStitchKeep,
                      onSelected: (_) =>
                          ref.read(activeKnitStitchProvider.notifier).state = knitStitchKeep,
                    ),
                  ),
                  // The selected section's stitch brushes (or, for Cables, the live legend cables).
                  if (category == KnitBrushCategory.cables) ...[
                    // Custom cable brushes (legend entries carrying a CableDefDto).
                    for (var i = 0; i < legend.stitches.length; i++)
                      if (legend.stitches[i].cable != null)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            avatar: const Icon(Icons.swap_calls, size: 16),
                            label: Text(legend.stitches[i].symbol),
                            tooltip: 'Cable ${legend.stitches[i].symbol}',
                            selected: active == i,
                            onSelected: (_) => _selectStitch(ref, i),
                          ),
                        ),
                    // "+ cable" — define a new custom cable, which becomes the active brush.
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ActionChip(
                        avatar: const Icon(Icons.add, size: 16),
                        label: const Text('Cable'),
                        onPressed: () => _addCable(context, ref),
                      ),
                    ),
                  ] else
                    for (final b in kKnitBrushes)
                      if (b.category == category)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            label: Text(b.symbol),
                            tooltip: b.label,
                            selected: active == b.id,
                            onSelected: (_) => _selectStitch(ref, b.id),
                          ),
                        ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            const _KnitColorRow(),
          ],
        ),
      ),
    );
  }

  /// Resize the chart, and say so when that clipped or removed an authored repeat (never silently).
  static void _resize(BuildContext context, WidgetRef ref, int width, int rows) {
    final cuts = ref.read(knitEditorProvider.notifier).resizeChart(width, rows);
    final message = repeatCutsMessage(cuts);
    if (message == null) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// Open the cable builder; on confirm, add the cable to the legend and make it the active brush so
  /// the next chart tap places it.
  Future<void> _addCable(BuildContext context, WidgetRef ref) async {
    final cable = await showCableBuilder(context);
    if (cable == null || !context.mounted) return;
    final id = ref.read(knitEditorProvider.notifier).addCable(cable, cableSymbol(cable));
    _selectStitch(ref, id);
  }

  /// Select a real stitch brush AND drop the color brush to "Keep", so the next tap paints ONLY the
  /// stitch, leaving any colorwork under it. The mirror of [_KnitColorRow._selectColor]: the two
  /// rows act as independent layer pickers, so choosing one tool never clobbers the other layer.
  static void _selectStitch(WidgetRef ref, int id) {
    ref.read(activeKnitStitchProvider.notifier).state = id;
    ref.read(activeKnitColorProvider.notifier).state = knitColorKeep;
  }
}

/// The colorwork palette row: select the active brush color (or "symbol only"), long-press a swatch
/// to edit its RGB, "+" to add a color. Painting then applies the active stitch AND this color.
class _KnitColorRow extends ConsumerWidget {
  const _KnitColorRow();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final palette = ref.watch(knitEditorProvider.select((s) => s.pattern.palette));
    final active = ref.watch(activeKnitColorProvider);
    final notifier = ref.read(knitEditorProvider.notifier);
    final cs = Theme.of(context).colorScheme;

    return SizedBox(
      height: 34,
      child: Row(
        children: [
          // A leading label so the colorwork palette is DISCOVERABLE: without it the row reads as a
          // lone white square + plus (owner feedback 2026-06-15 — "didn't realize it was there").
          // "Colors" mirrors the weave editor's color affordance; the tooltip explains colorwork.
          Tooltip(
            message: 'Yarn colors for colorwork: pick one, then paint cells. "Keep" adds a symbol '
                'without changing a cell\'s color; "No color" clears it.',
            child: Padding(
              padding: const EdgeInsets.only(right: 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.palette_outlined, size: 18, color: cs.onSurfaceVariant),
                  const SizedBox(width: 4),
                  Text('Colors', style: Theme.of(context).textTheme.labelMedium),
                ],
              ),
            ),
          ),
          Expanded(
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                // "Keep" — paint the stitch symbol but leave the cell's existing color untouched
                // (so a symbol can be added over a colored square). The default brush.
                _Swatch(
                  selected: active == knitColorKeep,
                  tooltip: 'Keep color (add a symbol without changing the cell color)',
                  onTap: () => ref.read(activeKnitColorProvider.notifier).state = knitColorKeep,
                  child: Icon(Icons.edit_outlined, size: 16, color: cs.onSurfaceVariant),
                ),
                // "No color" — clear a cell's colorwork (a symbol-only cell).
                _Swatch(
                  selected: active == knitColorNone,
                  tooltip: 'No color (clear the cell colorwork)',
                  onTap: () => _selectColor(ref, knitColorNone),
                  child:
                      Icon(Icons.format_color_reset_outlined, size: 16, color: cs.onSurfaceVariant),
                ),
                for (var i = 0; i < palette.length; i++)
                  _Swatch(
                    selected: active == i,
                    fill: Color.fromARGB(255, palette[i].r, palette[i].g, palette[i].b),
                    tooltip: 'Color ${i + 1} (long-press to edit)',
                    onTap: () => _selectColor(ref, i),
                    onLongPress: () async {
                      final c = palette[i];
                      final picked = await showRgbColorPicker(context,
                          initial: DraftColor(r: c.r, g: c.g, b: c.b), title: 'Edit color');
                      if (picked != null) {
                        notifier.setPaletteColor(
                            i, ColorDto(r: picked.r, g: picked.g, b: picked.b));
                      }
                    },
                  ),
                _Swatch(
                  tooltip: 'Add color',
                  onTap: () async {
                    final picked = await showRgbColorPicker(context,
                        initial: const DraftColor(r: 128, g: 128, b: 128), title: 'Add color');
                    if (picked != null) {
                      notifier.addPaletteColor(ColorDto(r: picked.r, g: picked.g, b: picked.b));
                    }
                  },
                  child: Icon(Icons.add, size: 16, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Select a colorwork brush (a palette index or "No color") AND drop the stitch brush to "Keep",
  /// so the next tap paints ONLY the color, leaving any stitch symbol under it. The mirror of
  /// [_KnitToolBar._selectStitch]. ("Keep color" is excluded — it means "leave the colour alone", so
  /// it must not also pin the stitch.)
  static void _selectColor(WidgetRef ref, int brush) {
    ref.read(activeKnitColorProvider.notifier).state = brush;
    ref.read(activeKnitStitchProvider.notifier).state = knitStitchKeep;
  }
}

/// A tappable palette swatch: a filled square (or an icon affordance), ringed when selected.
class _Swatch extends StatelessWidget {
  const _Swatch({
    required this.onTap,
    this.onLongPress,
    this.fill,
    this.child,
    this.selected = false,
    required this.tooltip,
  });

  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Color? fill;
  final Widget? child;
  final bool selected;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Tooltip(
        message: tooltip,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          borderRadius: BorderRadius.circular(6),
          child: Container(
            width: 30,
            height: 30,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: fill ?? cs.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: selected ? cs.primary : cs.outlineVariant,
                width: selected ? 2 : 1,
              ),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// A compact -/value/+ stepper, clamped at 0 (and a sane upper bound).
class _Stepper extends StatelessWidget {
  const _Stepper({required this.label, required this.value, required this.onChanged});
  final String label;
  final int value;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('$label ', style: Theme.of(context).textTheme.labelLarge),
        IconButton(
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.remove_circle_outline),
          tooltip: 'Fewer $label',
          onPressed: value > 0 ? () => onChanged(value - 1) : null,
        ),
        Text('$value', style: Theme.of(context).textTheme.titleMedium),
        IconButton(
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.add_circle_outline),
          tooltip: 'More $label',
          onPressed: value < 200 ? () => onChanged(value + 1) : null,
        ),
      ],
    );
  }
}
