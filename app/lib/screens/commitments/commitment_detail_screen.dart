import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../agenda/agenda.dart';
import '../../core/theme.dart';
import '../../models/models.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import '../../chat/chat_service.dart';
import '../call/call_detail_screen.dart';
import '../chat/chat_screen.dart';
import 'planned_call.dart';

class CommitmentDetailScreen extends StatefulWidget {
  const CommitmentDetailScreen({super.key, required this.commitment});
  final Commitment commitment;

  @override
  State<CommitmentDetailScreen> createState() => _CommitmentDetailScreenState();
}

class _CommitmentDetailScreenState extends State<CommitmentDetailScreen> {
  late Commitment c = widget.commitment;
  late PriorityLevel _priority = PriorityLevel.parse(widget.commitment.priority);

  Future<void> _setPriority(PriorityLevel p) async {
    final app = AppScope.read(context);
    final before = _priority;
    setState(() => _priority = p);
    try {
      await app.backend!.updateCommitmentPriority(c.id, p.name);
      app.refresh();
      await app.syncReminders();
      if (mounted) toast(context, '${p.label} priority: ${p.how.toLowerCase()}', icon: p.icon);
    } catch (e) {
      if (mounted) {
        setState(() => _priority = before);
        toast(context, '$e', icon: Icons.error_outline_rounded);
      }
    }
  }
  List<CommitmentEvent> _events = [];
  final _comment = TextEditingController();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _loadEvents();
  }

  Future<void> _loadEvents() async {
    try {
      final e = await AppScope.read(context).backend!.events(c.id);
      if (mounted) setState(() => _events = e);
    } catch (_) {
      // Offline and the history was never opened before: the commitment itself still shows.
    }
  }

  Future<void> _set(CommitmentStatus s, {String? note}) async {
    setState(() => _busy = true);
    final app = AppScope.read(context);
    try {
      final updated = await app.backend!.updateCommitment(c.id, status: s, note: note);
      if (!mounted) return;
      setState(() => c = updated);
      app.refresh();
      await _loadEvents();
      if (mounted && s == CommitmentStatus.fulfilled) toast(context, 'Marked as kept. Nice work.', icon: Icons.check_circle_rounded);
    } catch (e) {
      if (mounted) toast(context, '$e', icon: Icons.cloud_off_rounded); // e.g. offline: nothing changed
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reschedule() async {
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: (c.dueAt ?? now).isBefore(now) ? now : c.dueAt!,
      firstDate: now,
      lastDate: now.add(const Duration(days: 365)),
      helpText: 'New deadline (agree it with the client)',
    );
    if (date == null || !mounted) return;
    final app = AppScope.read(context);
    final updated = await app.backend!.updateCommitment(c.id,
        dueAt: DateTime(date.year, date.month, date.day, 17), status: c.status == CommitmentStatus.missed ? CommitmentStatus.open : null);
    if (!mounted) return;
    setState(() => c = updated);
    app.refresh();
    _loadEvents();
  }

  Future<void> _nudge() async {
    await AppScope.read(context).backend!.nudge(c.id);
    if (!mounted) return;
    toast(context, 'Nudged ${c.employeeName?.split(' ').first ?? 'them'} with the exact commitment.', icon: Icons.notifications_active_rounded);
    _loadEvents();
  }

  Future<void> _sendComment() async {
    final text = _comment.text.trim();
    if (text.isEmpty) return;
    _comment.clear();
    await AppScope.read(context).backend!.comment(c.id, text);
    _loadEvents();
  }

  /// The chat a chat commitment was made in, if it's on this phone.
  ChatSummary? _chatSummary(AppState app) => c.conversationId == null ? null : app.chat?.chat(c.conversationId!);

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final s = statusStyle(c);
    final t = Theme.of(context).textTheme;
    final mine = c.membershipId == app.session?.membership?.id;
    final managing = app.isManager && !mine;
    return Scaffold(
      appBar: AppBar(title: Text(categoryLabel(c.category))),
      body: ListView(padding: const EdgeInsets.fromLTRB(20, 4, 20, 24), children: [
        Wrap(spacing: 8, children: [
          Pill(s.label, color: s.color, icon: s.icon),
          Pill('${_priority.label} priority', color: _priority.color, icon: _priority.icon),
          if (c.byClient) const Pill('Client’s commitment', color: AppColors.info),
        ]),
        const SizedBox(height: 10),
        if (!c.byClient && c.isLive)
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const Text('Remind me', style: TextStyle(fontWeight: FontWeight.w700)),
                const SizedBox(height: 8),
                SegmentedButton<PriorityLevel>(
                  segments: [for (final p in PriorityLevel.values) ButtonSegment(value: p, label: Text(p.label), icon: Icon(p.icon, size: 18))],
                  selected: {_priority},
                  showSelectedIcon: false,
                  onSelectionChanged: (s) => _setPriority(s.first),
                ),
                const SizedBox(height: 6),
                Text(_priority.how, style: TextStyle(color: _priority.color, fontSize: 12.5, fontWeight: FontWeight.w600)),
              ]),
            ),
          ),
        const SizedBox(height: 14),
        Text(c.title, style: t.headlineSmall),
        const SizedBox(height: 8),
        Text([if (c.employeeName != null && !mine) c.employeeName!, if (c.clientName != null) 'for ${c.clientName}'].join(' '),
            style: t.bodyLarge?.copyWith(color: AppColors.textDim)),
        if (c.action != null)
          CallActionChip(
            c: c,
            onChanged: () {
              if (mounted) setState(() {});
              _loadEvents();
            },
          ),
        const SizedBox(height: 18),
        Row(children: [
          Expanded(child: _Fact(icon: Icons.schedule_rounded, label: 'Deadline', value: c.dueAt == null ? 'None set' : '${shortDate(c.dueAt!)}, ${clock(c.dueAt!)}', sub: dueLabel(c.dueAt))),
          const SizedBox(width: 10),
          Expanded(child: _Fact(icon: Icons.auto_awesome_rounded, label: 'AI confidence', value: '${(c.confidence * 100).round()}%', sub: c.dueText != null ? 'Said: “${c.dueText}”' : null)),
        ]),
        if (c.quote != null && c.quote != 'Historical commitment.') ...[
          const SizedBox(height: 14),
          Card(
            child: InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: c.callId != null
                  ? () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => CallDetailScreen(callId: c.callId!)))
                  : _chatSummary(app) != null
                      ? () => Navigator.of(context).push(MaterialPageRoute(
                          builder: (_) => ChatScreen(
                              conversationId: c.conversationId!, otherId: _chatSummary(app)!.otherId, otherName: _chatSummary(app)!.otherName)))
                      : null,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Icon(Icons.format_quote_rounded, color: app.palette.accent),
                  const SizedBox(height: 4),
                  Text(c.quote!, style: const TextStyle(fontSize: 16, color: AppColors.text, fontStyle: FontStyle.italic, height: 1.45)),
                  const SizedBox(height: 10),
                  Row(children: [
                    Text(
                      c.source == 'chat'
                          ? 'Written in the chat'
                          : 'Said ${c.quoteOffsetMs != null ? 'at ${two(c.quoteOffsetMs! ~/ 60000)}:${two((c.quoteOffsetMs! ~/ 1000) % 60)} ' : ''}'
                              'in the ${c.source == 'meeting' ? 'meeting' : 'call'}',
                      style: t.bodySmall,
                    ),
                    const Spacer(),
                    if (c.callId != null)
                      Text(c.source == 'meeting' ? 'Open meeting ›' : 'Open call ›',
                          style: TextStyle(color: app.palette.accent, fontWeight: FontWeight.w600, fontSize: 13))
                    else if (_chatSummary(app) != null)
                      Text('Open chat ›', style: TextStyle(color: app.palette.accent, fontWeight: FontWeight.w600, fontSize: 13)),
                  ]),
                ]),
              ),
            ),
          ),
        ],
        const SizedBox(height: 18),
        if (mine && c.status == CommitmentStatus.pendingReview) ...[
          // Found by the AI (chat, meeting or call) and not reviewed yet: nothing reaches a
          // manager until it's confirmed here (or 24 hours pass, for confident findings).
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const Text('Is this a real commitment?', style: TextStyle(fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                Text(
                  app.corporate && c.membershipId != null
                      ? 'Confirm to track it. Your manager sees it once confirmed (or after 24 hours).'
                      : 'Confirm to track it and get reminders. Only you can see it.',
                  style: const TextStyle(color: AppColors.textDim, fontSize: 13),
                ),
                const SizedBox(height: 12),
                Row(children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _busy ? null : () => _set(CommitmentStatus.cancelled, note: 'Not a commitment'),
                      child: const Text('Not a commitment'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _busy ? null : () => _set(CommitmentStatus.open),
                      icon: const Icon(Icons.check_rounded),
                      label: const Text('Confirm'),
                    ),
                  ),
                ]),
                TextButton(onPressed: _busy ? null : _reschedule, child: const Text('Change the deadline')),
              ]),
            ),
          ),
        ] else if (c.isLive || c.status == CommitmentStatus.missed) ...[
          if (mine && !c.byClient) ...[
            FilledButton.icon(
              onPressed: _busy ? null : () => _set(CommitmentStatus.fulfilled),
              icon: const Icon(Icons.check_rounded),
              label: const Text('Mark as kept'),
            ),
            const SizedBox(height: 10),
            Row(children: [
              if (c.status != CommitmentStatus.inProgress)
                Expanded(child: OutlinedButton(onPressed: _busy ? null : () => _set(CommitmentStatus.inProgress), child: const Text('Working on it'))),
              if (c.status != CommitmentStatus.inProgress) const SizedBox(width: 10),
              Expanded(child: OutlinedButton(onPressed: _busy ? null : _reschedule, child: const Text('Reschedule'))),
            ]),
          ],
          if (c.byClient && mine)
            FilledButton.icon(onPressed: _busy ? null : () => _set(CommitmentStatus.fulfilled), icon: const Icon(Icons.inbox_rounded), label: const Text('Client delivered')),
          if (managing) ...[
            FilledButton.icon(onPressed: _nudge, icon: const Icon(Icons.notifications_active_rounded), label: Text('Nudge ${c.employeeName?.split(' ').first ?? ''}')),
            const SizedBox(height: 10),
            OutlinedButton(
              onPressed: _busy ? null : () => _set(CommitmentStatus.disputed, note: 'Flagged by manager'),
              child: const Text('Flag for discussion'),
            ),
          ],
        ],
        const SectionLabel('Activity', padding: EdgeInsets.fromLTRB(0, 26, 0, 10)),
        for (final e in _events.reversed) _EventRow(e: e),
        const SizedBox(height: 10),
        TextField(
          controller: _comment,
          onSubmitted: (_) => _sendComment(),
          decoration: InputDecoration(
            hintText: managing ? 'Ask for an update…' : 'Add a note for your manager…',
            suffixIcon: IconButton(icon: Icon(Icons.send_rounded, color: app.palette.accent), onPressed: _sendComment),
          ),
        ),
      ]),
    );
  }
}

class _Fact extends StatelessWidget {
  const _Fact({required this.icon, required this.label, required this.value, this.sub});
  final IconData icon;
  final String label;
  final String value;
  final String? sub;

  @override
  Widget build(BuildContext context) => Card(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(icon, size: 15, color: AppColors.textFaint),
              const SizedBox(width: 6),
              Text(label.toUpperCase(), style: Theme.of(context).textTheme.labelSmall),
            ]),
            const SizedBox(height: 8),
            Text(value, style: const TextStyle(fontWeight: FontWeight.w700, color: AppColors.text, fontSize: 15)),
            if (sub != null) Text(sub!, style: const TextStyle(fontSize: 12, color: AppColors.textDim), maxLines: 1, overflow: TextOverflow.ellipsis),
          ]),
        ),
      );
}

class _EventRow extends StatelessWidget {
  const _EventRow({required this.e});
  final CommitmentEvent e;

  @override
  Widget build(BuildContext context) {
    final (IconData icon, String text) = switch (e.kind) {
      'created' => (
          Icons.auto_awesome_rounded,
          e.payload['manual'] == true
              ? '${e.actorName} added this'
              : 'Found by Commit Call in the ${switch (e.payload['source']) { 'chat' => 'chat', 'meeting' => 'meeting', _ => 'call' }}'
        ),
      'confirmed' => (Icons.verified_rounded, e.payload['auto'] == true ? 'Auto-shared (not reviewed within 24h)' : '${e.actorName} confirmed it'),
      'status_changed' => (Icons.swap_horiz_rounded, '${e.actorName} moved it to ${(e.payload['to'] ?? '').toString().replaceAll('_', ' ')}'),
      'due_changed' => (Icons.event_repeat_rounded, '${e.actorName} changed the deadline'),
      'comment' => (Icons.chat_bubble_rounded, '${e.actorName}: ${e.payload['text']}'),
      'nudge' => (Icons.notifications_active_rounded, '${e.actorName} sent a nudge'),
      'reminder' => (Icons.alarm_rounded, 'Reminder sent'),
      'escalated' => (Icons.priority_high_rounded, 'Deadline passed: manager alerted'),
      _ => (Icons.circle, e.kind),
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, size: 17, color: AppColors.textDim),
        const SizedBox(width: 12),
        Expanded(child: Text(text, style: const TextStyle(color: AppColors.text, fontSize: 14))),
        Text(whenLabel(e.at), style: const TextStyle(fontSize: 12, color: AppColors.textFaint)),
      ]),
    );
  }
}
