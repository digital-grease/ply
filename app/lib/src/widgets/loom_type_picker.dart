import 'package:flutter/material.dart';

import '../models/draft_doc.dart';
import '../models/loom_check.dart' show LoomPlan;
import '../models/loom_profile.dart';
import '../models/loom_type.dart';

/// Show the loom-type chooser. Returns the picked [LoomType], or null if dismissed. Used by the
/// editor's loom-type setting; a new draft starts from [showNewDraftLoomPicker], which also offers
/// My looms.
Future<LoomType?> showLoomTypePicker(BuildContext context, {LoomType? current}) {
  return showDialog<LoomType>(
    context: context,
    builder: (ctx) => SimpleDialog(
      title: const Text('Loom type'),
      children: [
        for (final loom in LoomType.values)
          ListTile(
            title: Text(loom.label),
            subtitle: Text(loom.description),
            trailing: loom == current ? const Icon(Icons.check) : null,
            onTap: () => Navigator.pop(ctx, loom),
          ),
      ],
    ),
  );
}

/// What a new draft starts from: a loom type, and the loom from My looms it was picked as, if any.
class NewDraftLoom {
  const NewDraftLoom(this.type, {this.loom});

  /// One of My looms: its recorded type (a jack loom when none is recorded), and the loom itself.
  NewDraftLoom.of(LoomProfile loom) : this(loom.type ?? LoomType.jack, loom: loom);

  final LoomType type;

  /// The loom from My looms, or null when only a type was picked.
  final LoomProfile? loom;

  /// The blank draft to open: set up for [type], with the loom's shafts and treadles where it records
  /// them (a liftplan loom has no treadles either way).
  DraftDoc get blankDraft => blankDraftForLoom(
        type,
        shafts: loom?.shafts?.clamp(1, LoomLimits.maxShafts),
        treadles: loom?.treadles?.clamp(0, LoomLimits.maxTreadles),
      );

  /// The loom the draft is planned for, so the editor checks the draft against it from the start;
  /// null when only a type was picked.
  LoomPlan? get plan => loom == null ? null : LoomPlan(loomId: loom!.id, loomName: loom!.name);
}

/// Choose what a new draft is for: one of [looms] (My looms), or a loom type. Returns null if
/// dismissed. [loomsNote] says why My looms is not offered (it could not be read, or a newer Ply wrote
/// it); with no looms and no note, a line says where to add them.
Future<NewDraftLoom?> showNewDraftLoomPicker(
  BuildContext context, {
  List<LoomProfile> looms = const [],
  String? loomsNote,
}) {
  return showDialog<NewDraftLoom>(
    context: context,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      final muted =
          theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
      // Headings and notes line up with the list tiles' text (16 in from the dialog's edge).
      Widget heading(String text) => Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text(text, style: theme.textTheme.titleSmall),
          );
      Widget note(String text) => Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(text, style: muted),
          );
      return SimpleDialog(
        title: const Text('Loom for the new draft'),
        children: [
          if (looms.isNotEmpty) ...[
            heading('My looms'),
            for (final loom in looms)
              ListTile(
                key: ValueKey('new-draft-loom-${loom.id}'),
                title: Text(loom.displayName),
                subtitle: Text(loom.summary),
                onTap: () => Navigator.pop(ctx, NewDraftLoom.of(loom)),
              ),
            const Divider(),
            heading('Or a loom type'),
          ] else if (loomsNote != null)
            note(loomsNote)
          else
            note('To start from your own loom, add it in Settings, under My looms.'),
          for (final type in LoomType.values)
            ListTile(
              title: Text(type.label),
              subtitle: Text(type.description),
              onTap: () => Navigator.pop(ctx, NewDraftLoom(type)),
            ),
        ],
      );
    },
  );
}
