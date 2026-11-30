import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/library_backup.dart' show BackupCraft;
import '../models/double_weave_layers.dart';
import '../models/draft_doc.dart';
import '../models/draft_meta.dart';
import '../models/loom_check.dart' show LoomPlan;
import '../models/loom_type.dart';
import '../print/print_export.dart' show PdfExportText;
import '../print/weave_print.dart';
import '../rust/dto.dart' show DraftDto;
import '../state/backup_providers.dart' show backupFileAccessProvider;
import '../state/draft_editor_notifier.dart';
import '../state/editor_providers.dart';
import '../state/loom_providers.dart';
import '../state/material_providers.dart' show openProjectProvider;
import '../state/weave_plan_providers.dart';
import '../util/responsive.dart';
import '../widgets/book_view_sheet.dart';
import '../widgets/dimensions_bar.dart';
import '../widgets/draft_notes_dialog.dart';
import '../widgets/draft_layout.dart';
import '../widgets/integrated_draft_view.dart';
import '../widgets/loom_check_panel.dart';
import '../widgets/loom_plan_sheet.dart';
import '../widgets/loom_type_picker.dart';
import '../widgets/project_materials_sheet.dart';
import '../widgets/save_draft_dialog.dart';
import '../widgets/unsaved_changes_guard.dart';
import '../widgets/validation_panel.dart';
import '../widgets/woven_preview.dart';
import 'layer_inspector_screen.dart';
import 'weave_plan_screen.dart';
import 'weave_tracker_screen.dart';

/// The less-frequent AppBar actions tucked into the overflow (⋮) menu. The `toggle*` entries are
/// switches (shed direction, and the gridline / long-float / texture view chrome) rather than
/// one-shot actions.
enum _OverflowAction {
  zoomIn,
  zoomOut,
  loomType,
  loomPlan,
  weavePlan,
  materials,
  notes,
  convert,
  viewLayers,
  bookView,
  weavePickByPick,
  printPdf,
  toggleShed,
  toggleGridlines,
  toggleFloats,
  toggleThreadTexture
}

/// The interactive weaving editor: a live drawdown and the editable tie-up grid. Tapping a
/// tie-up cell toggles it and the drawdown re-renders live (engine recompute is microseconds;
/// the preview provider is latest-wins). Undo/redo walk the snapshot history; Save persists via
/// the repository's dual path.
class EditorScreen extends ConsumerStatefulWidget {
  const EditorScreen({
    this.wifText,
    this.initialDoc,
    required this.title,
    this.id,
    this.meta,
    this.initialLoomType,
    this.initialLoomPlan,
    this.openTracker = false,
    super.key,
  }) : assert((wifText == null) != (initialDoc == null),
            'provide exactly one of wifText (import/open) or initialDoc (new draft)');

  /// The draft's source WIF text: parsed into the editor and kept for the verbatim save path.
  /// Mutually exclusive with [initialDoc].
  final String? wifText;

  /// A from-scratch draft to open DIRECTLY (the Library "New draft" path), bypassing WIF parsing.
  /// Such a draft has no original WIF, so its `sourceWif` stays null (it always re-serializes on
  /// save) and its `meta` is null until the first save prompts for it. Mutually exclusive with
  /// [wifText].
  final DraftDoc? initialDoc;

  /// Display title (app bar + fallback save name).
  final String title;

  /// Library id when editing a SAVED draft; null when editing an unsaved import.
  final String? id;

  /// Existing sidecar metadata for a saved draft, preserved across save.
  final DraftMeta? meta;

  /// The loom type chosen for a from-scratch draft (the new-draft flow). Ignored when editing a saved
  /// draft (its loom type comes from [meta]); defaults to [LoomType.jack] when null.
  final LoomType? initialLoomType;

  /// The loom from My looms a from-scratch draft is planned for (the new-draft flow), checked against
  /// from the start and saved with the draft. Ignored when editing a saved draft (its plan comes from
  /// [meta]).
  final LoomPlan? initialLoomPlan;

  /// Open Weave pick by pick as soon as the draft is on screen, as its menu entry does (a library
  /// tile's way to continue at the saved place, ADR 0023). Back from the tracker is this editor.
  final bool openTracker;

  @override
  ConsumerState<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends ConsumerState<EditorScreen> {
  bool _loading = true;
  String? _error;

  /// Whether the lossy-re-serialize warning has already been accepted this session, so we warn
  /// at most once (the user consents to dropping the imported WIF's extra header data once, not
  /// on every save).
  bool _warnedLossy = false;

  /// True while a save is in flight, to reject a re-entrant Save tap (and disable the button).
  bool _saving = false;

  /// True while a Treadled->Liftplan conversion is in flight (across the confirm dialog AND the FFI
  /// hop), to reject a re-entrant Convert tap and disable the button. Twin of [_saving].
  bool _converting = false;

  /// True while the leave-guard flow is open (the "Leave without saving?" dialog and, on the Save
  /// branch, the nested save). The back path is NOT a disable-able button, so a second system back
  /// fired during the dialog (or during the nested save's write, when no barrier is on screen and
  /// canPop is still false) would otherwise re-enter [_onLeave] and stack a second dialog or pop the
  /// wrong route. This flag drops that re-entrant back. Twin of [_saving].
  bool _leaving = false;

  /// True once SOMETHING has begun popping the editor (a successful save OR a Discard). Both exit
  /// paths route through [_popEditor], which latches this synchronously, so whichever fires first
  /// wins and the other is a no-op. Without it, a back+Discard that races a Save already in flight
  /// would double-pop past the parent route: the Discard pops the editor, then the resumed save —
  /// still `mounted` during the exit transition — would pop a SECOND time.
  bool _exiting = false;

  /// True while the notes are being read, shown or written, so choosing Notes again (while large
  /// notes are still being read) opens no second notes editor, and Save waits: a save landing while
  /// the notes dialog is up would pop that dialog instead of the editor. Twin of [_saving].
  bool _notesOpen = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      // A new draft opens its in-memory doc directly (no WIF, no source); an import/open parses its
      // WIF text and keeps it for the verbatim save path. Either way the provider writes below must
      // land AFTER the first build — the WIF path defers via the parse await; the in-memory path
      // yields a microtask so it never modifies a provider during initState.
      final DraftDoc doc;
      final String? source;
      if (widget.initialDoc != null) {
        doc = widget.initialDoc!;
        source = null;
        await Future<void>.microtask(() {});
      } else {
        doc = await ref.read(repositoryProvider).parseDoc(widget.wifText!);
        source = widget.wifText;
      }
      if (!mounted) return;
      ref.read(draftEditorProvider.notifier).load(doc, sourceWif: source);
      // Reset the inline-panel chrome for this fresh editor session: editorIssuesExpandedProvider is
      // a global StateProvider, so a previous draft's expanded state would otherwise bleed into this
      // one.
      ref.read(editorIssuesExpandedProvider.notifier).state = false;
      // Re-arm the open-time auto-fit so THIS draft sizes its pitch to the viewport (a prior draft's
      // manual zoom would otherwise stick).
      ref.read(zoomUserSetProvider.notifier).state = false;
      // Seed the loom type: a saved draft carries it in the sidecar meta; a from-scratch draft uses
      // the new-draft choice (or jack). Persisted back into the sidecar on save.
      ref.read(loomTypeProvider.notifier).state =
          widget.meta?.loomType ?? widget.initialLoomType ?? LoomType.jack;
      // Seed the Book view pin from the sidecar's `overshotTreadling` (false for a from-scratch or
      // imported draft); it is auto-set when an Overshot structure is generated and persisted back
      // on save. It only pins a Book view button; the editor grid is one row per pick regardless.
      ref.read(overshotTreadlingProvider.notifier).state =
          widget.meta?.overshotTreadling ?? false;
      // Seed the loom this draft is planned for (ADR 0014) from the sidecar, or for a from-scratch
      // draft from the new-draft choice; saved back on save. The loom group starts collapsed for each
      // session.
      ref.read(draftLoomPlanProvider.notifier).state = _startingLoomPlan;
      ref.read(loomCheckExpandedProvider.notifier).state = false;
      // Seed the warp and weft plan (ADR 0019) from the sidecar; saved back on save. A plan this build
      // cannot read stays in the sidecar as it is, and the worksheet does not offer to replace it.
      ref.read(draftWeavePlanProvider.notifier).state = widget.meta?.weavePlan;
      ref.read(draftWeavePlanLockedProvider.notifier).state =
          widget.meta?.hasUnreadablePlan ?? false;
      // The project the planning calculator offers linked swatches for (ADR 0016).
      ref.read(openProjectProvider.notifier).state =
          (craft: BackupCraft.weaving, id: widget.id);
      setState(() => _loading = false);
      // Nothing is edited yet, so the tracker is told there are no unsaved changes.
      if (widget.openTracker) _openTracker(false);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Could not open this pattern for editing: $e';
        _loading = false;
      });
    }
  }

  /// The loom plan this session started from: the saved draft's, or the new-draft choice. A new draft
  /// planned for a loom is not unsaved work until something else changes.
  LoomPlan? get _startingLoomPlan =>
      widget.meta != null ? widget.meta!.loomPlan : widget.initialLoomPlan;

  Future<void> _save() async {
    // Re-entrancy guard: a fast double-tap of Save (the clean path has no modal dialog to
    // serialize it) would otherwise fire two saves and two pops, minting a duplicate library
    // entry and over-popping the route. The flag is set synchronously BEFORE the first await,
    // so the second tap's handler returns immediately; the button is also disabled while saving.
    if (_saving || _notesOpen) return;
    setState(() => _saving = true);
    try {
      final repo = ref.read(repositoryProvider);
      // Capture ONCE: this exact draft instance is the one we persist.
      final state = ref.read(draftEditorProvider);

      // The one hard stop: an empty cloth. A from-scratch draft starts 0x0 (the editor shows a
      // placeholder until it's grown via the dimensions bar). An empty draft isn't a meaningful
      // library entry, and its 0-area drawdown can't be rendered into a thumbnail. Refuse rather
      // than persist a degenerate cloth. (The repo's decode also fails fast on 0-area as a backstop,
      // but blocking here gives the weaver a clear reason instead of a swallowed save.)
      //
      // Saving never checks for problems (ADR 0021): a draft with errors saves like any other, and
      // its problems stay listed in the validation band. Whether a pattern is ready to make or share
      // is checked only when it is printed or shared.
      if (state.draft.ends == 0 || state.draft.picks == 0) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Add at least one end and one pick before saving.')));
        return;
      }

      // Dual path. A cosmetically-clean draft saves its imported WIF BYTE-IDENTICAL (lossless).
      // A structurally-edited one is re-serialized via write_wif, which drops the WIF header's
      // thickness/spacing and any unrecognized sections. Warn (once) before that loss, but ONLY
      // when there is an imported original to lose: a from-scratch draft has no sourceWif and
      // nothing extra to drop, so it re-serializes silently.
      final reSerializing = state.dirtyStructural;
      if (reSerializing && state.sourceWif != null && !_warnedLossy) {
        final proceed = await _confirmLossySave();
        if (proceed != true || !mounted) return; // cancelled (or unmounted mid-dialog)
        _warnedLossy = true;
      }

      // LATEST-WINS (mirrors _convertToLiftplan / DimensionsBar._resize). Belt and braces: the lossy
      // dialog above is modal, so no tap reaches the canvas while it is open, but if an edit did land
      // across that await the captured `state` is stale. Persisting it would drop that edit AND could
      // pick the wrong save path (its dirtyStructural/sourceWif are from the stale snapshot). Bail so
      // the user re-saves on the current draft.
      if (!mounted || !identical(ref.read(draftEditorProvider).draft, state.draft)) return;

      // METADATA. A saved/imported draft reuses its existing sidecar meta (overwrite in place); a
      // from-scratch draft (no meta) prompts for name/author/notes on its FIRST save — that names the
      // new library entry. Cancelling the prompt aborts the save. (The prompt is a modal, so no edit
      // can land between the latest-wins check above and the persist below.)
      final DraftMeta meta;
      // The doc to persist. A from-scratch draft adopts the prompt name into the document itself
      // (below), so its WIF carries a [TEXT] Title matching the sidecar — without that, write_wif
      // would emit no name and a reopen would default to "Untitled". An edit keeps its doc as-is.
      var docToSave = state.draft;
      final loomType = ref.read(loomTypeProvider);
      final overshotTreadling = ref.read(overshotTreadlingProvider);
      final loomPlan = ref.read(draftLoomPlanProvider);
      final weavePlan = ref.read(draftWeavePlanProvider);
      if (widget.meta != null) {
        // Pass a field only when this session changed it: an untouched one keeps whatever the sidecar
        // held, including a value written by a newer build that this one could not interpret.
        final old = widget.meta!;
        meta = old.copyWith(
            loomType: loomType == old.loomType ? null : loomType,
            overshotTreadling: overshotTreadling == old.overshotTreadling ? null : overshotTreadling,
            loomPlan: loomPlan == old.loomPlan ? null : loomPlan,
            clearLoomPlan: loomPlan == null && old.loomPlan != null,
            weavePlan: weavePlan == old.weavePlan ? null : weavePlan,
            clearWeavePlan: weavePlan == null && old.weavePlan != null,
            lastOpened: DateTime.now());
      } else {
        final input = await showSaveDraftDialog(context, initialName: widget.title);
        if (input == null || !mounted) return; // cancelled the name prompt
        final now = DateTime.now();
        meta = DraftMeta(
          name: input.name,
          craft: 'Weaving',
          author: input.author,
          notes: input.notes,
          loomType: loomType,
          overshotTreadling: overshotTreadling,
          loomPlan: loomPlan,
          weavePlan: weavePlan,
          savedAt: now,
          lastOpened: now,
        );
        docToSave = state.draft.copyWith(name: input.name);
      }
      final messenger = ScaffoldMessenger.of(context);
      // Captured before the write: if the editor is left while it is under way, `ref` is gone by
      // the time it lands.
      final container = ProviderScope.containerOf(context, listen: false);
      final sourceWif = reSerializing ? null : state.sourceWif;
      await repo.saveDto(docToSave, meta: meta, id: widget.id, sourceWif: sourceWif);
      if (!mounted || _exiting) {
        // Left (a Discard) while the write was under way: the draft is saved all the same, but the
        // caller saw no `true`, so tell the weaving library to list it again.
        container.read(draftLibraryWritesProvider.notifier).state++;
        return;
      }
      // Feedback ONCE. An edit pops back to the preview (which shows nothing), so the editor owns the
      // confirmation. A from-scratch draft (meta == null) pops to the Library, which shows its own
      // "Saved to library." — staying silent here avoids a double toast and matches the import path.
      if (widget.meta != null) {
        messenger.showSnackBar(const SnackBar(content: Text('Saved.')));
      }
      _popEditor(true);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Could not save: $e')));
      }
    } finally {
      // Re-enable if we didn't pop (cancel/error); a successful save unmounts, so skip then.
      if (mounted) setState(() => _saving = false);
    }
  }

  /// PopScope handler for the back button / system back. Only fires for a BLOCKED pop (canPop=false,
  /// i.e. the draft is dirty); a clean draft pops straight through (didPop=true) with no prompt. On
  /// a block, ask whether to discard, save, or keep editing.
  ///
  /// - Discard: an UNCONDITIONAL `Navigator.pop()` (not maybePop, so PopScope does not re-intercept)
  ///   with NO result, so callers see "nothing saved" (no library refresh).
  /// - Save: delegate to [_save], which runs the full save flow (empty-cloth stop, lossy warning,
  ///   latest-wins, metadata prompt) and pops `true` ONLY on success. A cancelled or refused save
  ///   simply leaves us in the editor, which is the right outcome for a back that the user backed
  ///   out of.
  /// - Keep editing (or a dismissed dialog): stay put.
  ///
  /// The `result` of the blocked pop is unused: the only pop we ever want to honor here is decided
  /// by the user's dialog choice, not by a value the framework carried. (PopScope is typed `<bool>`
  /// purely to match the callers' `push<bool>` route type.)
  Future<void> _onLeave(bool didPop, bool? _) async {
    if (didPop) return;
    // Re-entrancy: a second back during the leave dialog (or during the Save branch's nested save,
    // whose write leaves no barrier on screen) must not stack another dialog. Set
    // _leaving synchronously BEFORE the first await so the second back returns immediately. NOTE we
    // do NOT gate on _saving: a back DURING an in-flight AppBar save SHOULD still open the prompt;
    // the double-pop that could follow is handled by the shared _exiting latch in _popEditor.
    if (_leaving) return;
    _leaving = true;
    try {
      final action = await _confirmLeave() ?? LeaveAction.keepEditing;
      if (!mounted) return;
      switch (action) {
        case LeaveAction.discard:
          _popEditor(); // single-pop latched; no result -> callers see "nothing saved"
        case LeaveAction.save:
          await _save(); // pops true on success; a refused/cancelled save just leaves us here
        case LeaveAction.keepEditing:
          break;
      }
    } finally {
      // A successful save/discard unmounts; only reset when we stayed.
      if (mounted) _leaving = false;
    }
  }

  /// Pop the editor exactly ONCE. Both exit paths — a successful [_save] (`result == true`, so the
  /// caller refreshes) and a Discard (`result == null`, so it does not) — route here. The [_exiting]
  /// latch makes whichever fires first win: a Discard that races a Save already in flight pops here
  /// first, and when the resumed save reaches here it is a no-op (no second pop past the parent).
  /// The canPop() guard is belt-and-suspenders for a hypothetical root-route editor.
  void _popEditor([bool? result]) {
    if (_exiting || !mounted) return;
    final navigator = Navigator.of(context);
    if (!navigator.canPop()) return;
    _exiting = true;
    navigator.pop(result);
  }

  /// Ask what to do about unsaved edits when leaving. Returns null if the dialog is dismissed. The
  /// dialog itself is shared with the knit and nalbind editors (`unsaved_changes_guard.dart`).
  Future<LeaveAction?> _confirmLeave() => showLeaveWithoutSavingDialog(context);

  /// Confirm a lossy re-serialize. Returns true to proceed, false/null to cancel.
  Future<bool?> _confirmLossySave() {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Save changes?'),
        content: const Text(
          'Saving your edits rewrites the pattern file. Notes, colors, and any sections Ply '
          "doesn't edit are kept — but RESIZING the draft drops its original per-thread yarn "
          "thickness and spacing, and file comments and exact formatting aren't preserved.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Save anyway'),
          ),
        ],
      ),
    );
  }

  /// Convert the open treadled draft to a canonical liftplan (the engine bakes the per-pick raised
  /// shafts in, so the cloth is unchanged), committed as ONE undo entry. One-way and lossy (the
  /// tie-up + treadling are dropped), so it confirms first. Mirrors [_save]/[DimensionsBar._resize]:
  /// the FFI lives here in the widget layer; the notifier stays FFI-free.
  Future<void> _convertToLiftplan() async {
    // Serialize/re-entrancy: set synchronously BEFORE the first await so a double-tap (or a tap
    // while the dialog is open) returns immediately; the button is also disabled while converting.
    if (_converting) return;
    if (ref.read(draftEditorProvider).draft.drive is! DraftTreadled) return; // already a liftplan
    setState(() => _converting = true);
    final repo = ref.read(repositoryProvider);
    final notifier = ref.read(draftEditorProvider.notifier);
    try {
      final proceed = await _confirmConvertToLiftplan();
      if (proceed != true || !mounted) return; // cancelled (or unmounted mid-dialog)
      // Re-read post-dialog: a structural edit (e.g. a dimensions-bar resize) could have landed
      // while the modal was open, so re-check the variant before committing a stale/liftplan result.
      final cur = ref.read(draftEditorProvider).draft;
      if (cur.drive is! DraftTreadled) return;
      final next = await repo.toLiftplanDoc(cur); // the FFI hop (engine Err -> thrown -> caught)
      if (!mounted) return;
      // LATEST-WINS. The confirm dialog's modal barrier only blocks input while it is OPEN; during
      // this FFI hop the AppBar (Undo/Redo) and the dimensions bar / paint Listener are live again.
      // If any edit landed, `cur` is stale -- committing the liftplan derived from it would silently
      // overwrite that edit and wipe redo. Drop the stale result (the user can re-convert).
      // `identical` is sound: DraftDoc is immutable and the notifier only swaps whole instances.
      if (!identical(ref.read(draftEditorProvider).draft, cur)) return;
      notifier.commitEdit(next); // one undo entry; no-op if next == cur; seals any open stroke
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Could not convert: $e')));
      }
    } finally {
      if (mounted) setState(() => _converting = false);
    }
  }

  /// Confirm the one-way, lossy Treadled->Liftplan conversion. Returns true to proceed, false/null
  /// to cancel. Shown every time (not suppressed once-per-session like the lossy-save warning): the
  /// conversion is a rare, deliberate structural act that must not fire on a mis-tap.
  Future<bool?> _confirmConvertToLiftplan() {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Convert to liftplan?'),
        content: const Text(
          'This replaces the tie-up and treadling with a per-pick liftplan. The woven cloth stays '
          'exactly the same, but the tie-up and treadling are not kept and Ply cannot convert a '
          'liftplan back. You can still undo this right after.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Convert'),
          ),
        ],
      ),
    );
  }

  /// Open the read-only double-weave layer inspector on a snapshot of the current draft.
  void _openLayers() {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => LayerInspectorScreen(draft: ref.read(draftEditorProvider).draft),
    ));
  }

  /// Pick a loom type and apply its preset to the open draft. The chosen type is remembered in
  /// [loomTypeProvider] and persisted to the sidecar on save.
  Future<void> _chooseLoomType() async {
    final current = ref.read(loomTypeProvider);
    final picked = await showLoomTypePicker(context, current: current);
    if (picked == null || picked == current || !mounted) return;
    await _applyLoomType(picked);
  }

  /// Apply [loom]'s preset: set the shed direction, and switch the drive when the loom demands it.
  /// Table/dobby are liftplan-driven, so moving TO them converts the tie-up + treadling to a liftplan
  /// (one-way, via the existing confirm). The reverse — a liftplan back to a tie-up loom — can't be
  /// refactored yet, so moving a liftplan draft to a floor loom is refused with an explanation rather
  /// than silently mislabeling it.
  Future<void> _applyLoomType(LoomType loom) async {
    final isLiftplan = ref.read(draftEditorProvider).draft.drive is DraftLiftplan;
    if (!loom.prefersLiftplan && isLiftplan) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text("This is a liftplan draft (table/dobby style); converting it back to a "
              "tie-up loom isn't supported yet.")));
      return;
    }
    if (loom.prefersLiftplan && !isLiftplan) {
      await _convertToLiftplan(); // one-way, confirmed
      // Bail if the user cancelled the confirm (or an error left it treadled): don't relabel it.
      if (!mounted || ref.read(draftEditorProvider).draft.drive is! DraftLiftplan) return;
    }
    ref.read(draftEditorProvider.notifier).setShed(loom.defaultShed);
    ref.read(loomTypeProvider.notifier).state = loom;
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Loom type: ${loom.label}')));
    }
  }

  @override
  Widget build(BuildContext context) {
    // A shot group an edit split or dissolved as a side effect (a painted shed, a pruned treadle) is
    // said once, so a deliberate double shot never disappears silently.
    ref.listen<String?>(shotGroupNoticeProvider, (_, notice) {
      if (notice == null) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(notice)));
      ref.read(shotGroupNoticeProvider.notifier).state = null;
    });
    final ready = !_loading && _error == null;
    // Narrow select: the AppBar only needs the two undo/redo booleans, which flip at stroke
    // boundaries, so a multi-cell drag does not rebuild the AppBar per painted cell.
    final (canUndo, canRedo) =
        ref.watch(draftEditorProvider.select((s) => (s.canUndo, s.canRedo)));
    // The convert action is only meaningful on a treadled draft (the reverse is deferred); watch
    // just the variant so it flips disabled the frame a conversion commits.
    final isTreadled =
        ref.watch(draftEditorProvider.select((s) => s.draft.drive is DraftTreadled));
    final notifier = ref.read(draftEditorProvider.notifier);
    final pencil = ref.watch(editorToolProvider) == EditorTool.pencil;
    // Dirty-on-exit guard. `dirtyStructural` is sticky-true from the first edit until a save (and a
    // save EXITS the editor), so it is a complete "has unsaved work" signal for one session — every
    // edit reducer sets it (colors via setWarp/WeftColor, resize/convert/remove via commitEdit,
    // drags via endStroke). We ALSO treat an OPEN drag-paint stroke (strokeBase != null) as dirty:
    // its painted cells are already in `draft`, but `dirtyStructural` is not set until the stroke
    // seals, so without this a system back fired mid-stroke (e.g. a two-finger edge-swipe during the
    // VERY FIRST stroke, when dirtyStructural is still false) would see canPop=true and pop the
    // editor, silently dropping that stroke. Both are cheap bools, so the selector stays per-cell
    // cheap and the rebuild fires only when the combined flag flips. canPop=false routes the back
    // button / system back through _onLeave; the Save action's own `Navigator.pop(true)` is an
    // UNCONDITIONAL pop (PopScope gates only maybePop), so saving still exits without re-prompting.
    final dirty = ref.watch(
        draftEditorProvider.select((s) => s.dirtyStructural || s.strokeBase != null));
    // A changed loom choice is unsaved work too (it is saved with the draft). Only once loaded: the
    // plan provider still holds the previous session's value until _load seeds it.
    final planChanged = ready && ref.watch(draftLoomPlanProvider) != _startingLoomPlan;
    // So is a changed warp and weft plan (ADR 0019), saved with the draft the same way.
    final weavePlanChanged = ready && ref.watch(draftWeavePlanProvider) != widget.meta?.weavePlan;
    // "Loom for this draft" is offered once the weaver has a loom, or when the draft names one; with
    // neither, the menu looks as it always did.
    final hasLooms =
        ref.watch(loomLibraryProvider.select((a) => a.valueOrNull?.looms.isNotEmpty ?? false));
    // "Materials and swatches" likewise: offered once the crafter has a material or swatch, or the
    // draft links one (ADR 0016).
    final offerMaterials = ref.watch(
        offerProjectMaterialsProvider((craft: BackupCraft.weaving, id: widget.id)));
    return PopScope<bool>(
      canPop: !dirty && !planChanged && !weavePlanChanged,
      onPopInvokedWithResult: _onLeave,
      child: Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        // Seven icon actions plus the back button overflow a default AppBar on a standard phone, so
        // tighten the action buttons (the same compact density the DimensionsBar steppers use). The
        // title still ellipsizes first; this keeps every action hit-testable down to a ~360dp width.
        actions: ready
            ? [
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: pencil ? 'Pencil (tap to pan)' : 'Pan (tap to draw)',
                  isSelected: pencil,
                  onPressed: () => ref.read(editorToolProvider.notifier).state =
                      pencil ? EditorTool.hand : EditorTool.pencil,
                  icon: Icon(pencil ? Icons.draw : Icons.pan_tool_outlined),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Undo',
                  onPressed: canUndo ? notifier.undo : null,
                  icon: const Icon(Icons.undo),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Redo',
                  onPressed: canRedo ? notifier.redo : null,
                  icon: const Icon(Icons.redo),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Save',
                  onPressed: _saving || _notesOpen ? null : _save,
                  icon: const Icon(Icons.save_outlined),
                ),
                // Overflow: the less-frequent actions (zoom, convert) move here so the bar stays
                // uncrowded on a narrow phone (the M2 crowding follow-up). Convert is disabled on a
                // liftplan / mid-conversion but stays listed so it's discoverable.
                PopupMenuButton<_OverflowAction>(
                  tooltip: 'More actions',
                  onSelected: (a) {
                    switch (a) {
                      case _OverflowAction.zoomIn:
                        _zoom(1);
                      case _OverflowAction.zoomOut:
                        _zoom(-1);
                      case _OverflowAction.loomType:
                        _chooseLoomType();
                      case _OverflowAction.loomPlan:
                        chooseLoomForDraft(context, ref);
                      case _OverflowAction.weavePlan:
                        Navigator.of(context).push(MaterialPageRoute<void>(
                            builder: (_) => WeavePlanScreen(projectId: widget.id)));
                      case _OverflowAction.materials:
                        showProjectMaterials(context,
                            craft: BackupCraft.weaving, id: widget.id);
                      case _OverflowAction.notes:
                        _editNotes();
                      case _OverflowAction.convert:
                        _convertToLiftplan();
                      case _OverflowAction.viewLayers:
                        _openLayers();
                      case _OverflowAction.bookView:
                        showBookViewSheet(context);
                      case _OverflowAction.weavePickByPick:
                        _openTracker(dirty);
                      case _OverflowAction.printPdf:
                        printOrShareWeavePdf(context, ref,
                            name: widget.title, credit: widget.meta?.author);
                      case _OverflowAction.toggleShed:
                        final cur = ref.read(draftEditorProvider).draft.shed;
                        notifier.setShed(
                            cur == Shed.sinking ? Shed.rising : Shed.sinking);
                      case _OverflowAction.toggleGridlines:
                        final p = ref.read(showGridlinesProvider.notifier);
                        p.state = !p.state;
                      case _OverflowAction.toggleFloats:
                        final p = ref.read(highlightFloatsProvider.notifier);
                        p.state = !p.state;
                      case _OverflowAction.toggleThreadTexture:
                        final p = ref.read(showThreadTextureProvider.notifier);
                        p.state = !p.state;
                    }
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(
                      value: _OverflowAction.zoomIn,
                      child: ListTile(
                          dense: true, leading: Icon(Icons.zoom_in), title: Text('Zoom in')),
                    ),
                    const PopupMenuItem(
                      value: _OverflowAction.zoomOut,
                      child: ListTile(
                          dense: true, leading: Icon(Icons.zoom_out), title: Text('Zoom out')),
                    ),
                    const PopupMenuItem(
                      value: _OverflowAction.loomType,
                      child: ListTile(
                          dense: true,
                          leading: Icon(Icons.precision_manufacturing_outlined),
                          title: Text('Loom type…')),
                    ),
                    // Which of My looms this draft is planned for, and the loom check (ADR 0014).
                    if (hasLooms || ref.read(draftLoomPlanProvider) != null)
                      const PopupMenuItem(
                        value: _OverflowAction.loomPlan,
                        child: ListTile(
                            dense: true,
                            leading: Icon(Icons.fact_check_outlined),
                            title: Text('$kLoomForDraftTitle…')),
                      ),
                    // The warp, weft and finishing worksheet (ADR 0019), offered for every draft.
                    const PopupMenuItem(
                      value: _OverflowAction.weavePlan,
                      child: ListTile(
                          dense: true,
                          leading: Icon(Icons.straighten),
                          title: Text('$kWeavePlanTitle…')),
                    ),
                    // The draft's links to the library's materials and swatches (ADR 0016).
                    if (offerMaterials)
                      const PopupMenuItem(
                        value: _OverflowAction.materials,
                        child: ListTile(
                            dense: true,
                            leading: Icon(Icons.inventory_2_outlined),
                            title: Text('$kProjectMaterialsTitle…')),
                      ),
                    // The notes from the draft's first save (ADR 0007): a saved draft only, since
                    // the first save asks for them. Changing them writes the notes alone, so the
                    // draft is not marked edited. Not while a save is under way.
                    if (widget.id != null)
                      PopupMenuItem(
                        value: _OverflowAction.notes,
                        enabled: !_saving,
                        child: const ListTile(
                            dense: true,
                            leading: Icon(Icons.notes),
                            title: Text('$kDraftNotesTitle…')),
                      ),
                    PopupMenuItem(
                      value: _OverflowAction.convert,
                      enabled: isTreadled && !_converting,
                      child: const ListTile(
                          dense: true,
                          leading: Icon(Icons.swap_horiz),
                          title: Text('Convert to liftplan')),
                    ),
                    // Layered double-weave inspector — only for drafts that can carry two layers.
                    if (supportsLayerView(ref.read(draftEditorProvider).draft))
                      const PopupMenuItem(
                        value: _OverflowAction.viewLayers,
                        child: ListTile(
                            dense: true,
                            leading: Icon(Icons.layers_outlined),
                            title: Text('View layers')),
                      ),
                    // The separate Book view: the treadling grouped into runs of identical picks,
                    // with counts, pick ranges, and every weft color. Offered for every draft; it
                    // never reshapes the editor grid (one row per pick).
                    const PopupMenuItem(
                      value: _OverflowAction.bookView,
                      child: ListTile(
                          dense: true,
                          leading: Icon(Icons.format_list_numbered),
                          title: Text(kBookViewTitle)),
                    ),
                    // Weave the draft pick by pick, keeping your place (ADR 0023): a saved draft
                    // only, since the place is kept with the saved project.
                    const PopupMenuItem(
                      value: _OverflowAction.weavePickByPick,
                      child: ListTile(
                          dense: true,
                          leading: Icon(Icons.playlist_play),
                          title: Text('$kWeaveTrackerTitle…')),
                    ),
                    // A printable book draft of the draft as it is now, unsaved edits included. A
                    // separate action from saving or exporting the WIF file.
                    const PopupMenuItem(
                      value: _OverflowAction.printPdf,
                      child: ListTile(
                          dense: true,
                          leading: Icon(Icons.print_outlined),
                          title: Text(PdfExportText.action)),
                    ),
                    // Shed direction: rising (jack/table/dobby) raises the tied shafts; sinking
                    // (counterbalance/countermarch) lowers them, so the engine raises the complement
                    // and the cloth inverts. Fully modeled + round-trips through WIF; this is its
                    // first UI. Checked = sinking.
                    CheckedPopupMenuItem(
                      value: _OverflowAction.toggleShed,
                      checked: ref.read(draftEditorProvider).draft.shed == Shed.sinking,
                      child: const Text('Sinking shed'),
                    ),
                    const PopupMenuDivider(),
                    // View overlays (checkable): reflect the current toggle state at open time.
                    CheckedPopupMenuItem(
                      value: _OverflowAction.toggleGridlines,
                      checked: ref.read(showGridlinesProvider),
                      child: const Text('Gridlines'),
                    ),
                    CheckedPopupMenuItem(
                      value: _OverflowAction.toggleFloats,
                      checked: ref.read(highlightFloatsProvider),
                      child: const Text('Highlight long floats'),
                    ),
                    CheckedPopupMenuItem(
                      value: _OverflowAction.toggleThreadTexture,
                      checked: ref.read(showThreadTextureProvider),
                      child: const Text('Thread texture'),
                    ),
                  ],
                ),
              ]
            : null,
      ),
      body: _buildBody(),
      ),
    );
  }

  /// Show the saved draft's notes to read and change (ADR 0007). They are read from the sidecar on
  /// disk and written there alone, never through the editor's state: the draft is not marked edited,
  /// and a later Save keeps them (a save takes the notes on disk, not those of [EditorScreen.meta]).
  Future<void> _editNotes() async {
    final id = widget.id;
    if (id == null || _saving || _notesOpen) return;
    setState(() => _notesOpen = true);
    try {
      final files = ref.read(backupFileAccessProvider);
      await editDraftNotes(context, ref.read(repositoryProvider),
          id: id,
          draftName: widget.title,
          saveFile: (name, bytes) => files.save(name, bytes, dialogTitle: 'Save notes'),
          // Read again once the notes are in: no dialog over an editor that is saving or leaving.
          stillWanted: () => mounted && !_saving && !_exiting);
    } finally {
      if (mounted) {
        setState(() => _notesOpen = false);
      } else {
        _notesOpen = false;
      }
    }
  }

  /// Open the pick-by-pick tracker on the draft as it is on screen. Progress is kept with the saved
  /// project, so an unsaved draft is asked to be saved first; the tracker never writes the draft.
  void _openTracker(bool unsavedEdits) {
    final id = widget.id;
    if (id == null) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Save the draft first to keep your place.')));
      return;
    }
    final DraftDto dto;
    try {
      dto = ref.read(repositoryProvider).toDto(ref.read(draftEditorProvider).draft);
    } catch (e) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Could not read the draft: $e')));
      return;
    }
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => WeaveTrackerScreen(
        projectId: id,
        draft: dto,
        name: widget.title,
        unsavedEdits: unsavedEdits,
      ),
    ));
  }

  /// Step the on-screen cell pitch up (+1) or down (-1) through the zoom levels (snapping an off-level
  /// pitch a pinch may have left). A manual zoom claims control of the pitch so the open-time auto-fit
  /// never overrides the user afterward. Shares [stepZoomLevel] with the on-canvas zoom controls.
  void _zoom(int dir) {
    ref.read(zoomCellProvider.notifier).state =
        stepZoomLevel(ref.read(zoomCellProvider), dir);
    ref.read(zoomUserSetProvider.notifier).state = true;
  }

  Widget _buildBody() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(_error!, textAlign: TextAlign.center),
        ),
      );
    }
    // PHONE (portrait/narrow): a vertical stack — the validation band sits between the draft and the
    // always-visible dimensions bar, with INTRINSIC height (it shrinks the drawdown only when there
    // are issues, zero chrome otherwise).
    //
    // TABLET/LANDSCAPE (wide): the controls move into a fixed side RAIL so the cloth keeps the full
    // height instead of being crushed by the bar below it. The DimensionsBar still scrolls
    // horizontally within the rail; the validation band sits under it.
    if (isWide(context)) {
      // The control rail takes a SHARE of the width (clamped to a usable band) rather than a fixed
      // 320: on a small tablet a fixed rail crowded the cloth, on a large one it wasted space the
      // cloth could use. The cloth Expanded then gets every remaining pixel and grows/pans within it.
      final railWidth = (MediaQuery.sizeOf(context).width * 0.30).clamp(280.0, 360.0);
      return Row(
        children: [
          const Expanded(
            child: Column(
              children: [
                LayeredDrawdownNote(),
                Expanded(child: IntegratedDraftView()),
              ],
            ),
          ),
          const VerticalDivider(width: 1),
          SizedBox(
            width: railWidth,
            child: const Column(
              children: [
                DimensionsBar(),
                ValidationPanel(),
                // The loom group takes what is left of the rail's height, and scrolls in it when
                // expanded, so the rail never overflows.
                Flexible(child: SingleChildScrollView(child: LoomCheckPanel())),
              ],
            ),
          ),
        ],
      );
    }
    // The draft is FLEXIBLE (loose), not Expanded, so when it fits with room to spare the cloth
    // shrinks to its content and the dimensions bar rises into the freed whitespace under it. When the
    // cloth is short enough to leave real space below the controls, a tiled YARN PREVIEW fills it (its
    // own thickness-aware render, labeled as an approximate look). A tall draft fills the viewport and
    // scrolls, so the preview is omitted rather than crushing the editable cloth.
    final dims = ref.watch(draftEditorProvider.select((s) => (
          s.draft.ends,
          s.draft.picks,
          s.draft.shafts,
          s.draft.treadles,
          s.draft.drive is DraftTreadled,
        )));
    final cell = ref.watch(zoomCellProvider);
    return LayoutBuilder(builder: (context, c) {
      final hasCloth = dims.$1 > 0 && dims.$2 > 0;
      final showSwatch = hasCloth &&
          DraftLayout(
                ends: dims.$1,
                picks: dims.$2,
                shafts: dims.$3,
                treadles: dims.$4,
                hasTieup: dims.$5,
                cell: cell.toDouble(),
              ).totalSize.height <
              c.maxHeight * 0.45;
      return Column(
        children: [
          const LayeredDrawdownNote(),
          const Flexible(child: IntegratedDraftView()),
          const ValidationPanel(),
          const LoomCheckPanel(),
          const DimensionsBar(),
          if (showSwatch) const Expanded(child: WovenPreview()),
        ],
      );
    });
  }
}

/// Over the drawdown of a double weave (any pick marked top or bottom layer): a one-line caption that
/// the drawdown is every intersection of both layers, not the face of the cloth (audit R-11). Nothing
/// for any other draft.
class LayeredDrawdownNote extends ConsumerWidget {
  const LayeredDrawdownNote({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final layered = ref.watch(draftEditorProvider.select((s) => hasLayerRoles(s.draft)));
    if (!layered) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
      child: Row(
        children: [
          Icon(Icons.layers_outlined, size: 16, color: cs.onSurfaceVariant),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              kLayeredDrawdownNote,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}
