import 'package:flutter/material.dart';

import '../../core/theme.dart';
import '../../models/models.dart';
import '../../widgets/common.dart';
import '../../widgets/loader.dart';
import '../../widgets/tiles.dart';
import '../agenda/agenda_screen.dart';
import '../home/invite.dart';
import 'commitment_detail_screen.dart';

/// "Commitments": everything you (or, for a manager drilling in, a team member) committed to.
class CommitmentsScreen extends StatefulWidget {
  const CommitmentsScreen({super.key, this.memberId, this.memberName});
  final String? memberId;
  final String? memberName;

  @override
  State<CommitmentsScreen> createState() => _CommitmentsScreenState();
}

enum _Source {
  calls('Calls', Icons.call_rounded),
  chats('Chats', Icons.chat_bubble_rounded),
  meetings('Meetings', Icons.groups_rounded);

  const _Source(this.label, this.icon);
  final String label;
  final IconData icon;
}

class _CommitmentsScreenState extends State<CommitmentsScreen> {
  bool _done = false;
  _Source _src = _Source.calls; // one source at a time; Calls first

  static _Source _sourceOf(Commitment c) => switch (c.source) {
        'chat' => _Source.chats,
        'meeting' => _Source.meetings,
        _ => _Source.calls,
      };

  /// Calls · Chats · Meetings: pick one. [waiting] (open items per source) shows on each, so
  /// nothing is missed in the sources you're not looking at.
  Widget _filters(BuildContext context, Map<_Source, int> waiting) {
    final accent = Theme.of(context).colorScheme.primary;
    final onAccent = Theme.of(context).colorScheme.onPrimary;
    return Row(children: [
      for (final s in _Source.values)
        Expanded(
          child: Padding(
            padding: EdgeInsets.only(right: s == _Source.values.last ? 0 : 8),
            child: Material(
              color: s == _src ? accent : AppColors.surface,
              shape: StadiumBorder(side: BorderSide(color: s == _src ? accent : AppColors.outline)),
              child: InkWell(
                customBorder: const StadiumBorder(),
                onTap: () => setState(() => _src = s),
                child: SizedBox(
                  height: 40,
                  child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Icon(s.icon, size: 17, color: s == _src ? onAccent : AppColors.textDim),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(s.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5, color: s == _src ? onAccent : AppColors.text)),
                    ),
                    if ((waiting[s] ?? 0) > 0) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                        decoration: BoxDecoration(
                          color: s == _src ? onAccent.withValues(alpha: .2) : accent.withValues(alpha: .18),
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text('${waiting[s]}',
                            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: s == _src ? onAccent : accent)),
                      ),
                    ],
                  ]),
                ),
              ),
            ),
          ),
        ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final forMember = widget.memberId != null;
    final body = Loader<List<Commitment>>(
      load: (b) => b.commitments(team: forMember, memberId: widget.memberId),
      builder: (context, everything, reload) {
        // Where each commitment came from; hand-added ones count with calls.
        bool shown(Commitment c) => forMember || _sourceOf(c) == _src;
        final all = everything.where(shown).toList();
        final now = DateTime.now();
        final endOfToday = DateTime(now.year, now.month, now.day, 23, 59);
        final mine = all.where((c) => !c.byClient).toList();
        final closed = mine.where((c) => c.status == CommitmentStatus.fulfilled || c.status == CommitmentStatus.missed).toList();
        final onTime = closed
            .where((c) =>
                c.status == CommitmentStatus.fulfilled && (c.dueAt == null || c.completedAt == null || !c.completedAt!.isAfter(c.dueAt!)))
            .length;
        final reliability = closed.isEmpty ? null : (100 * onTime / closed.length).round();

        final groups = <(String, List<Commitment>)>[];
        if (_done) {
          groups.add(('Kept', mine.where((c) => c.status == CommitmentStatus.fulfilled).toList()));
          groups.add(('Missed', mine.where((c) => c.status == CommitmentStatus.missed).toList()));
          groups.add(('Cancelled', mine.where((c) => c.status == CommitmentStatus.cancelled).toList()));
        } else {
          final live = mine.where((c) => c.isLive && !c.isOverdue).toList();
          groups.add(('Needs your review', mine.where((c) => c.status == CommitmentStatus.pendingReview).toList()));
          groups.add(('Overdue', mine.where((c) => c.isLive && c.isOverdue).toList()));
          groups.add(('Due today', live.where((c) => c.dueAt != null && c.dueAt!.isBefore(endOfToday)).toList()));
          groups.add((
            'This week',
            live
                .where((c) => c.dueAt != null && !c.dueAt!.isBefore(endOfToday) && c.dueAt!.isBefore(now.add(const Duration(days: 7))))
                .toList()
          ));
          groups.add((
            'Later or no deadline',
            live.where((c) => c.dueAt == null || !c.dueAt!.isBefore(now.add(const Duration(days: 7)))).toList()
          ));
          groups.add(('Waiting on the client', all.where((c) => c.byClient && c.isLive).toList()));
        }
        final openCount = mine.where((c) => c.isLive || c.status == CommitmentStatus.pendingReview).length;

        return RefreshIndicator(
          onRefresh: reload,
          child: ListView(padding: const EdgeInsets.fromLTRB(16, 12, 16, 32), children: [
            if (!forMember)
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 4, 0, 14),
                child: Row(children: [
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text('Commitments', maxLines: 1, softWrap: false, style: AppType.display(28, weight: FontWeight.w600)),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: IconButton(
                      tooltip: 'Calendar and reminders',
                      icon: const Icon(Icons.calendar_month_rounded),
                      onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                          builder: (_) => Scaffold(
                                appBar: AppBar(),
                                extendBodyBehindAppBar: false,
                                body: const AgendaScreen(),
                              ))),
                    ),
                  ),
                ]),
              ),
            if (!forMember)
              Padding(
                padding: const EdgeInsets.only(bottom: 14),
                child: _filters(context, {
                  for (final s in _Source.values)
                    s: everything.where((c) => _sourceOf(c) == s && (c.isLive || c.status == CommitmentStatus.pendingReview)).length,
                }),
              ),
            if (!forMember)
              // What Commit Call does with calls, chats and meetings; tap to invite people.
              Padding(
                padding: const EdgeInsets.only(bottom: 14),
                child: Material(
                  color: Theme.of(context).colorScheme.primary.withValues(alpha: .08),
                  borderRadius: BorderRadius.circular(16),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const InviteScreen())),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
                      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Icon(Icons.verified_rounded, size: 18, color: Theme.of(context).colorScheme.primary),
                        const SizedBox(width: 10),
                        const Expanded(child: Text(commitNotice, style: TextStyle(fontSize: 13, height: 1.35))),
                        const SizedBox(width: 6),
                        Icon(Icons.share_rounded, size: 18, color: Theme.of(context).colorScheme.primary),
                      ]),
                    ),
                  ),
                ),
              ),
            ...[
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(children: [
                    ScoreRing(value: reliability, size: 58, stroke: 6),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(reliability == null ? 'Building your track record' : '$reliability% kept on time',
                            style: Theme.of(context).textTheme.titleMedium),
                        const SizedBox(height: 2),
                        Text('$openCount open · ${closed.length} closed recently', style: Theme.of(context).textTheme.bodyMedium),
                      ]),
                    ),
                  ]),
                ),
              ),
              const SizedBox(height: 14),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, label: Text('Active'), icon: Icon(Icons.pending_actions_rounded)),
                  ButtonSegment(value: true, label: Text('History'), icon: Icon(Icons.history_rounded)),
                ],
                selected: {_done},
                onSelectionChanged: (s) => setState(() => _done = s.first),
                showSelectedIcon: false,
              ),
              for (final (label, items) in groups)
                if (items.isNotEmpty) ...[
                  SectionLabel('$label · ${items.length}', padding: const EdgeInsets.fromLTRB(4, 22, 4, 10)),
                  for (final c in items)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: CommitmentTile(
                        c: c,
                        onTap: () async {
                          await Navigator.of(context).push(MaterialPageRoute(builder: (_) => CommitmentDetailScreen(commitment: c)));
                          reload();
                        },
                      ),
                    ),
                ],
              if (groups.every((g) => g.$2.isEmpty))
                EmptyState(
                  icon: forMember ? Icons.handshake_rounded : _src.icon,
                  title: forMember ? 'Nothing here' : 'No ${_src.label.toLowerCase()} commitments ${_done ? 'closed yet' : 'open'}',
                  body: forMember
                      ? 'Commitments from calls, meetings and chats land here automatically.'
                      : switch (_src) {
                          _Source.calls => 'Promises made on recorded calls land here automatically after you review them.',
                          _Source.chats => 'Promises in your chats are found when you leave a chat, or tap ⋮ › Find commitments. '
                              'You can also long-press any message to track it.',
                          _Source.meetings => 'Promises made in recorded meetings land here, each from your own point of view.',
                        },
                ),
            ],
          ]),
        );
      },
    );
    if (!forMember) return body;
    return Scaffold(appBar: AppBar(title: Text(widget.memberName ?? 'Commitments')), body: body);
  }
}
