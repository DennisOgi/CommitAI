import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../models/models.dart';
import '../../services/reminder_service.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import '../call/call_actions.dart';

/// "Today 2:00 PM", "Tomorrow 2:00 PM", "Fri 18 Dec 2:00 PM".
String callTimeLabel(DateTime d) {
  final now = DateTime.now();
  final days = DateTime(d.year, d.month, d.day).difference(DateTime(now.year, now.month, now.day)).inHours / 24;
  final day = switch (days.round()) { 0 => 'Today', 1 => 'Tomorrow', _ => shortDate(d) };
  return '$day ${clock(d)}';
}

String _first(String name) {
  final words = name.trim().split(RegExp(r'\s+'));
  const titles = {'dr', 'mr', 'mrs', 'ms', 'prof', 'chief', 'engr', 'barr', 'alhaji', 'pastor'};
  if (words.length > 1 && titles.contains(words.first.toLowerCase().replaceAll('.', ''))) return '${words[0]} ${words[1]}';
  return words.first;
}

/// Pick a day and time still ahead. Null when dismissed.
Future<DateTime?> pickCallTime(BuildContext context, {DateTime? initial}) async {
  final now = DateTime.now();
  final start = initial != null && initial.isAfter(now) ? initial : now.add(const Duration(hours: 1));
  final date = await showDatePicker(
    context: context,
    initialDate: start,
    firstDate: now,
    lastDate: now.add(const Duration(days: 365)),
    helpText: 'Which day?',
  );
  if (date == null || !context.mounted) return null;
  final time = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(start), helpText: 'What time?');
  if (time == null) return null;
  final at = DateTime(date.year, date.month, date.day, time.hour, time.minute);
  if (!at.isAfter(DateTime.now())) {
    if (context.mounted) toast(context, 'That time has already passed. Pick a later one.', icon: Icons.schedule_rounded);
    return null;
  }
  return at;
}

typedef CallPlan = ({DateTime at, bool video});

/// The approval itself: who, when, voice or video, and what will happen. Nothing is planned until
/// "Approve" is pressed. Returns the choice, or null.
Future<CallPlan?> showCallApproval(BuildContext context, {required CallAction action, DateTime? at, bool? video}) =>
    showModalBottomSheet<CallPlan>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _ApprovalSheet(action: action, at: at ?? action.at, video: video ?? action.video),
    );

class _ApprovalSheet extends StatefulWidget {
  const _ApprovalSheet({required this.action, required this.at, required this.video});
  final CallAction action;
  final DateTime? at;
  final bool video;

  @override
  State<_ApprovalSheet> createState() => _ApprovalSheetState();
}

class _ApprovalSheetState extends State<_ApprovalSheet> {
  late DateTime? _at = widget.at != null && widget.at!.isAfter(DateTime.now()) ? widget.at : null;
  late bool _video = widget.video;

  Future<void> _pick() async {
    final t = await pickCallTime(context, initial: _at);
    if (t != null && mounted) setState(() => _at = t);
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.action;
    final first = _first(a.name);
    const dim = TextStyle(color: AppColors.textDim, fontSize: 13.5, height: 1.45);
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Avatar(name: a.name, size: 46),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Call ${a.name}', style: Theme.of(context).textTheme.titleLarge, maxLines: 2, overflow: TextOverflow.ellipsis),
                Text(a.onApp ? 'On Commit Call' : '${prettyPhone(a.phone)} · from your phone line', style: dim),
              ]),
            ),
          ]),
          const SizedBox(height: 16),
          OutlinedButton.icon(
            onPressed: _pick,
            icon: const Icon(Icons.schedule_rounded),
            label: Text(_at == null ? 'Pick a day and time' : '${callTimeLabel(_at!)}  ·  change'),
          ),
          if (a.onApp) ...[
            const SizedBox(height: 12),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('Voice'), icon: Icon(Icons.call_rounded)),
                ButtonSegment(value: true, label: Text('Video'), icon: Icon(Icons.videocam_rounded)),
              ],
              selected: {_video},
              showSelectedIcon: false,
              onSelectionChanged: (s) => setState(() => _video = s.first),
            ),
          ],
          const SizedBox(height: 14),
          Text(
            a.onApp
                ? '$first is told now, and can accept or suggest another time. When it’s time, your phone rings first; '
                    'answer it and Commit Call calls $first. You can change or cancel it any time before.'
                : 'When it’s time, your phone rings. Answer it and your phone’s dialler opens with $first’s number, ready to call '
                    '(your network’s normal rate).',
            style: dim,
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _at == null ? null : () => Navigator.pop(context, (at: _at!, video: _video && a.onApp)),
            icon: const Icon(Icons.verified_rounded),
            label: const Text('Approve'),
          ),
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Not now')),
        ]),
      ),
    );
  }
}

/// On a commitment to call someone: "Call Stella · Tomorrow 2:00 PM · Approve", and once approved,
/// how it stands. Nothing is shown for other commitments.
class CallActionChip extends StatefulWidget {
  const CallActionChip({super.key, required this.c, this.onChanged});
  final Commitment c;
  final VoidCallback? onChanged;

  @override
  State<CallActionChip> createState() => _CallActionChipState();
}

class _CallActionChipState extends State<CallActionChip> {
  bool _busy = false;

  Future<void> _tap() async {
    if (_busy) return;
    final c = widget.c, a = c.action!;
    final planned = a.scheduled;
    if (planned != null) {
      await showPlannedCall(context, planned, action: a);
      if (!mounted) return;
      setState(() => c.dueAt = a.scheduled?.at ?? c.dueAt);
      widget.onChanged?.call();
      return;
    }
    final plan = await showCallApproval(context, action: a);
    if (plan == null || !mounted) return;
    setState(() => _busy = true);
    final app = AppScope.read(context);
    try {
      a.scheduled = await app.planCall(c.id, plan.at, video: plan.video);
      c.dueAt = plan.at;
      if (!c.isLive) c.status = CommitmentStatus.open;
      widget.onChanged?.call();
      if (mounted) toast(context, 'Approved. I’ll ring you ${callTimeLabel(plan.at).toLowerCase()}.', icon: Icons.check_circle_rounded);
    } catch (e) {
      if (mounted) toast(context, '$e', icon: Icons.error_outline_rounded);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.c.action;
    final s = widget.c.status;
    if (a == null || s == CommitmentStatus.fulfilled || s == CommitmentStatus.cancelled) return const SizedBox.shrink();
    final accent = Theme.of(context).colorScheme.primary;
    final first = _first(a.name);
    final p = a.scheduled;
    final (String text, String? end, Color color) = p == null
        ? ('Call $first · ${a.at == null ? 'pick a time' : callTimeLabel(a.at!)}', 'Approve', accent)
        : switch (p.response) {
            'suggested' => ('$first suggests ${callTimeLabel(p.suggestedAt ?? p.at)}', 'Answer', AppColors.warning),
            'declined' => ('$first can’t take this call', 'Change', AppColors.danger),
            'accepted' => ('Calling $first · ${callTimeLabel(p.at)}', 'Accepted', AppColors.success),
            _ => ('Calling $first · ${callTimeLabel(p.at)}', null, AppColors.success),
          };
    final video = p?.video ?? a.video;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Material(
        color: color.withValues(alpha: .12),
        shape: StadiumBorder(side: BorderSide(color: color.withValues(alpha: .45))),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _tap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 14, 9),
            child: Row(children: [
              if (_busy)
                SizedBox(width: 17, height: 17, child: CircularProgressIndicator(strokeWidth: 2, color: color))
              else
                Icon(video ? Icons.videocam_rounded : (p == null ? Icons.call_rounded : Icons.phone_forwarded_rounded), size: 17, color: color),
              const SizedBox(width: 8),
              Expanded(
                child: Text(text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.text)),
              ),
              if (end != null) ...[
                const SizedBox(width: 8),
                Text(end, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: color)),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

/// Calls planned with me, both ways: the ones waiting for my answer first. Hidden when there are none.
class PlannedCallsCard extends StatelessWidget {
  const PlannedCallsCard({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return ValueListenableBuilder<List<PlannedCall>>(
      valueListenable: app.plannedCalls,
      builder: (context, all, _) {
        final now = DateTime.now().subtract(const Duration(minutes: 30));
        final list = all.where((p) => p.active && p.at.isAfter(now) && !(p.response == 'declined' && !p.outgoing)).toList()
          ..sort((a, b) => a.needsMe == b.needsMe ? a.at.compareTo(b.at) : (a.needsMe ? -1 : 1));
        if (list.isEmpty) return const SizedBox.shrink();
        return Card(
          margin: const EdgeInsets.only(bottom: 14),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(children: [for (final p in list.take(5)) _PlannedRow(p)]),
          ),
        );
      },
    );
  }
}

class _PlannedRow extends StatelessWidget {
  const _PlannedRow(this.p);
  final PlannedCall p;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final first = _first(p.name);
    final status = p.outgoing
        ? switch (p.response) {
            'accepted' => '$first accepted',
            'suggested' => '$first suggests ${callTimeLabel(p.suggestedAt ?? p.at)}',
            'declined' => '$first can’t take it',
            _ => p.userId == null ? 'From your phone line' : 'Waiting for $first to answer',
          }
        : switch (p.response) {
            'accepted' => 'You accepted',
            'suggested' => 'You suggested ${callTimeLabel(p.suggestedAt ?? p.at)}',
            _ => 'Is this time good for you?',
          };
    return ListTile(
      onTap: () => showPlannedCall(context, p),
      leading: Icon(
          p.video ? Icons.videocam_rounded : (p.outgoing ? Icons.phone_forwarded_rounded : Icons.phone_callback_rounded),
          color: p.needsMe ? AppColors.warning : accent),
      title: Text(p.outgoing ? 'You’ll call ${p.name}' : '${p.name} will call you',
          maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14.5)),
      subtitle: Text('${callTimeLabel(p.at)} · $status', maxLines: 2, overflow: TextOverflow.ellipsis),
      trailing: p.needsMe
          ? FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(76, 38), padding: const EdgeInsets.symmetric(horizontal: 14)),
              onPressed: () => showPlannedCall(context, p),
              child: const Text('Answer'),
            )
          : const Icon(Icons.chevron_right_rounded, color: AppColors.textFaint),
    );
  }
}

/// Everything that can be done about a planned call, from either side.
Future<void> showPlannedCall(BuildContext context, PlannedCall p, {CallAction? action}) async {
  final app = AppScope.read(context);
  final first = _first(p.name);

  Future<void> run(Future<void> Function() change, String done) async {
    try {
      await change();
      if (context.mounted) toast(context, done, icon: Icons.check_circle_rounded);
    } catch (e) {
      if (context.mounted) toast(context, '$e', icon: Icons.error_outline_rounded);
      unawaited(app.syncPlannedCalls());
    }
  }

  final choice = await showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (sheet) {
      Widget option(String id, IconData icon, String label, {Color? color}) => ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(icon, color: color),
            title: Text(label, style: TextStyle(color: color, fontWeight: FontWeight.w600)),
            onTap: () => Navigator.pop(sheet, id),
          );
      final suggested = p.suggestedAt;
      return SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(p.outgoing ? 'Call to ${p.name}' : '${p.name} will call you', style: Theme.of(sheet).textTheme.titleLarge),
            const SizedBox(height: 4),
            Text('${callTimeLabel(p.at)} · ${p.video ? 'video' : 'voice'} call',
                style: const TextStyle(color: AppColors.textDim, fontSize: 14.5)),
            const SizedBox(height: 12),
            if (p.outgoing) ...[
              if (p.response == 'suggested' && suggested != null && suggested.isAfter(DateTime.now()))
                FilledButton.icon(
                  onPressed: () => Navigator.pop(sheet, 'agree'),
                  icon: const Icon(Icons.check_rounded),
                  label: Text('Agree to ${callTimeLabel(suggested)}'),
                ),
              option('now', p.video ? Icons.videocam_rounded : Icons.call_rounded, 'Call now'),
              option('change', Icons.schedule_rounded, 'Change the time'),
              option('cancel', Icons.event_busy_rounded, 'Cancel this call', color: AppColors.danger),
            ] else ...[
              if (p.response != 'accepted')
                FilledButton.icon(
                  onPressed: () => Navigator.pop(sheet, 'accept'),
                  icon: const Icon(Icons.check_rounded),
                  label: const Text('Accept'),
                ),
              option('suggest', Icons.schedule_rounded, 'Suggest another time'),
              option('decline', Icons.event_busy_rounded, 'I can’t take this call', color: AppColors.danger),
              const Text('Keep Commit Call open or in the background at that time, so it can ring.',
                  style: TextStyle(color: AppColors.textDim, fontSize: 12.5)),
            ],
          ]),
        ),
      );
    },
  );
  if (choice == null || !context.mounted) return;
  switch (choice) {
    case 'now':
      await makePlannedCall(context, p.id);
    case 'agree':
      await run(() async => action?.scheduled = await app.planCall(p.commitmentId!, p.suggestedAt!, video: p.video), 'Agreed. $first has been told.');
    case 'change':
      final at = await pickCallTime(context, initial: p.suggestedAt ?? p.at);
      if (at == null) return;
      await run(() async => action?.scheduled = await app.planCall(p.commitmentId!, at, video: p.video), 'Moved to ${callTimeLabel(at)}');
    case 'cancel':
      await run(() async {
        await app.changePlannedCall(p.id, {'cancel': true});
        action?.scheduled = null;
      }, 'Call cancelled');
    case 'accept':
      await run(() => app.changePlannedCall(p.id, {'response': 'accepted'}), 'Accepted. $first has been told.');
    case 'decline':
      await run(() => app.changePlannedCall(p.id, {'response': 'declined'}), '$first has been told you can’t take it.');
    case 'suggest':
      final at = await pickCallTime(context, initial: p.at);
      if (at == null) return;
      await run(() => app.changePlannedCall(p.id, {'response': 'suggested', 'suggested_at': at.toUtc().toIso8601String()}),
          'Suggested ${callTimeLabel(at)} to $first');
  }
}

/// It's time (or "Call now"): make the planned call. Looks it up again first, so one that was
/// cancelled or changed in the meantime is never dialled.
Future<void> makePlannedCall(BuildContext context, String id) async {
  final app = AppScope.read(context);
  if (app.calls?.busy ?? false) {
    toast(context, 'Finish this call first, then tap “Call now” in Commitments.', icon: Icons.call_rounded);
    return;
  }
  await app.syncPlannedCalls();
  final p = app.plannedCalls.value.where((x) => x.id == id && x.active && x.outgoing).firstOrNull;
  if (!context.mounted) return;
  if (p == null) {
    toast(context, 'This call was already made or cancelled.', icon: Icons.event_busy_rounded);
    return;
  }
  if (p.userId == null) {
    final opened = await launchUrl(Uri(scheme: 'tel', path: p.phone));
    if (!opened) {
      if (context.mounted) toast(context, 'Couldn’t open your phone’s dialler.', icon: Icons.error_outline_rounded);
      return;
    }
    try {
      await app.changePlannedCall(id, {'dialled': true});
    } catch (_) {}
    if (context.mounted) toast(context, 'Spoke to ${_first(p.name)}? Mark the commitment as kept.', icon: Icons.task_alt_rounded);
    return;
  }
  if (p.meeting) {
    await placeMeeting(context, title: 'Meeting with ${_first(p.name)}', userIds: [p.userId!], video: p.video, scheduledCallId: id);
  } else {
    await placeCall(context, name: p.name, calleeUserId: p.userId, video: p.video, scheduledCallId: id);
  }
  app.refresh();
}

/// "In 10 min" while it rings: the call itself moves, so the other person knows too. Offline, this
/// phone just rings again.
Future<void> snoozePlannedCall(AppState app, String payload) async {
  try {
    await app.changePlannedCall(payload.split(':')[2], {'delay_minutes': 10});
  } catch (_) {
    await ReminderService.instance.snooze(payload);
  }
}
