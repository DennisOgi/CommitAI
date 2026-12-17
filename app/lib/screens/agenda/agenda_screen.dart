import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart' show openAppSettings;

import '../../agenda/agenda.dart';
import '../../core/theme.dart';
import '../../models/models.dart';
import '../../services/reminder_service.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import '../booking/appointments_card.dart';
import '../commitments/commitment_detail_screen.dart';

/// One thing on the agenda: a calendar appointment, a commitment deadline, or my own reminder.
class _Item {
  _Item.event(CalEvent this.event, this.priority)
      : commitment = null,
        mine = null,
        at = event.begin;
  _Item.commitment(Commitment this.commitment)
      : event = null,
        mine = null,
        priority = PriorityLevel.parse(commitment.priority),
        at = commitment.dueAt!;
  _Item.mine(MyReminder this.mine)
      : event = null,
        commitment = null,
        priority = mine.priority,
        at = mine.at;

  final CalEvent? event;
  final Commitment? commitment;
  final MyReminder? mine;
  final PriorityLevel priority;
  final DateTime at;

  String get title => event?.title ?? commitment?.title ?? mine!.title;
  bool get done => mine?.done ?? (commitment != null && !commitment!.isLive);
  bool get allDay => event?.allDay ?? false;
}

bool _sameDay(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;
String _hm(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
const _days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// Agenda: everything coming up in one timeline (the phone's calendar, commitment deadlines and
/// the user's own reminders), each reminding as loudly as its priority says.
class AgendaScreen extends StatefulWidget {
  const AgendaScreen({super.key, this.embedded = false});

  /// Inside the Commitments page: calendar appointments and my reminders only, no page chrome.
  final bool embedded;

  @override
  State<AgendaScreen> createState() => _AgendaScreenState();
}

class _AgendaScreenState extends State<AgendaScreen> {
  DateTime _day = DateTime.now();
  bool _calendar = false;
  bool _loading = true;
  List<CalEvent> _events = [];
  List<Commitment> _commitments = [];
  List<MyReminder> _mine = [];
  Map<int, PriorityLevel> _eventPriority = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final app = AppScope.read(context);
    final uid = app.session?.profile.id;
    if (uid != null) AgendaStore.instance.scope(uid);
    final now = DateTime.now();
    final cal = await CalendarService.permitted();
    final results = await Future.wait([
      cal ? CalendarService.events(now.subtract(const Duration(days: 1)), now.add(const Duration(days: 45))) : Future.value(<CalEvent>[]),
      app.backend?.commitments().catchError((_) => <Commitment>[]) ?? Future.value(<Commitment>[]),
      AgendaStore.instance.reminders(),
      AgendaStore.instance.eventPriorities(),
    ]).catchError((_) => [<CalEvent>[], <Commitment>[], <MyReminder>[], <int, PriorityLevel>{}]);
    if (!mounted) return;
    setState(() {
      _calendar = cal;
      _events = results[0] as List<CalEvent>;
      _commitments = (results[1] as List<Commitment>).where((c) => !c.byClient && c.dueAt != null).toList();
      _mine = results[2] as List<MyReminder>;
      _eventPriority = results[3] as Map<int, PriorityLevel>;
      _loading = false;
    });
    // Keep the phone's reminders in step with what's on screen.
    await ReminderService.instance.syncAgenda(mine: _mine, events: _events, eventPriority: _eventPriority);
  }

  List<_Item> get _all {
    final linked = {for (final r in _mine) if (r.calendarEventId != null) r.calendarEventId};
    return [
      for (final e in _events)
        if (!linked.contains(e.id)) _Item.event(e, _eventPriority[e.id] ?? PriorityLevel.low),
      if (!widget.embedded) for (final c in _commitments) _Item.commitment(c),
      for (final r in _mine) _Item.mine(r),
    ]..sort((a, b) => a.at.compareTo(b.at));
  }

  Future<void> _connect() async {
    final ok = await CalendarService.request();
    if (!ok && mounted) {
      final open = await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          title: const Text('Allow calendar access'),
          content: const Text('Open Settings → Permissions → Calendar and choose Allow, then come back.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Open Settings')),
          ],
        ),
      );
      if (open == true) await openAppSettings();
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final p = AppScope.of(context).palette;
    final now = DateTime.now();
    final all = _all;
    final overdue = all.where((i) => !i.done && i.event == null && i.at.isBefore(now)).toList();
    final today = _sameDay(_day, now);
    final dayItems = all.where((i) => _sameDay(i.at, _day) && !(today && overdue.contains(i))).toList();
    if (widget.embedded) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 12, 4),
          child: Row(children: [
            const Expanded(child: SectionLabel('Calendar & reminders', padding: EdgeInsets.zero)),
            IconButton(tooltip: 'How reminders work', onPressed: () => _priorityHelp(context), icon: const Icon(Icons.help_outline_rounded, size: 20)),
            TextButton.icon(
              onPressed: () async {
                if (await _addSheet(context, _day, calendarAllowed: _calendar) == true) await _load();
              },
              icon: const Icon(Icons.add_alarm_rounded, size: 18),
              label: const Text('Reminder'),
            ),
          ]),
        ),
        _DayStrip(selected: _day, items: all, onPick: (d) => setState(() => _day = d)),
        if (!_calendar && CalendarService.supported)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Card(
              child: ListTile(
                leading: Icon(Icons.event_available_rounded, color: p.accent),
                title: const Text('Connect your calendar', style: TextStyle(fontWeight: FontWeight.w700)),
                subtitle: const Text('See your appointments here and get reminded your way.'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: _connect,
              ),
            ),
          ),
        if (_loading) const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator())),
        if (!_loading && today && overdue.isNotEmpty) ...[
          const SectionLabel('Overdue', padding: EdgeInsets.fromLTRB(20, 14, 20, 6)),
          for (final i in overdue) _tile(i, overdue: true),
        ],
        if (!_loading) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
            child: Text(
              today ? 'Today' : '${_days[_day.weekday - 1]} ${_day.day} ${_months[_day.month - 1]}',
              style: const TextStyle(fontWeight: FontWeight.w700, color: AppColors.textDim),
            ),
          ),
          if (dayItems.isEmpty)
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 4, 20, 8),
              child: Text('Nothing planned.', style: TextStyle(color: AppColors.textDim)),
            ),
          for (final i in dayItems) _tile(i),
        ],
      ]);
    }
    return Scaffold(
      backgroundColor: Colors.transparent,
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'agenda-add',
        onPressed: () async {
          if (await _addSheet(context, _day, calendarAllowed: _calendar) == true) await _load();
        },
        icon: const Icon(Icons.add_alarm_rounded),
        label: const Text('Reminder'),
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(padding: const EdgeInsets.only(bottom: 110), children: [
          PageTitle(
            'Agenda',
            trailing: IconButton(
              tooltip: 'How reminders work',
              onPressed: () => _priorityHelp(context),
              icon: const Icon(Icons.help_outline_rounded),
            ),
          ),
          _DayStrip(selected: _day, items: all, onPick: (d) => setState(() => _day = d)),
          if (!AppScope.of(context).isDemo) const AppointmentsCard(),
          if (!_calendar && CalendarService.supported)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Card(
                child: ListTile(
                  leading: Icon(Icons.event_available_rounded, color: p.accent),
                  title: const Text('Connect your calendar', style: TextStyle(fontWeight: FontWeight.w700)),
                  subtitle: const Text('See your appointments here and get reminded your way.'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: _connect,
                ),
              ),
            ),
          if (_loading) const Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator())),
          if (!_loading && today && overdue.isNotEmpty) ...[
            const SectionLabel('Overdue', padding: EdgeInsets.fromLTRB(20, 18, 20, 6)),
            for (final i in overdue) _tile(i, overdue: true),
          ],
          if (!_loading) ...[
            SectionLabel(
              today
                  ? 'Today'
                  : _sameDay(_day, now.add(const Duration(days: 1)))
                      ? 'Tomorrow'
                      : '${_days[_day.weekday - 1]} ${_day.day} ${_months[_day.month - 1]}',
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 6),
            ),
            if (dayItems.isEmpty)
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 8, 20, 0),
                child: Text('Nothing planned.', style: TextStyle(color: AppColors.textDim)),
              ),
            for (final i in dayItems) _tile(i),
          ],
        ]),
      ),
    );
  }

  Widget _tile(_Item i, {bool overdue = false}) {
    final p = AppScope.of(context).palette;
    final source = i.event != null
        ? (Icons.event_rounded, i.event!.color ?? AppColors.info, i.event!.calendar ?? 'Calendar')
        : i.commitment != null
            ? (Icons.handshake_rounded, p.accent, i.commitment!.clientName ?? 'Commitment')
            : (Icons.alarm_rounded, AppColors.warning, 'My reminder');
    return InkWell(
      onTap: () => _details(i),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
        child: Row(children: [
          SizedBox(
            width: 50,
            child: Text(i.allDay ? 'All day' : _hm(i.at),
                style: AppType.mono(13, color: overdue ? AppColors.danger : AppColors.textDim)),
          ),
          Container(width: 4, height: 42, decoration: BoxDecoration(color: source.$2, borderRadius: BorderRadius.circular(4))),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(i.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 15,
                    decoration: i.done ? TextDecoration.lineThrough : null,
                    color: i.done ? AppColors.textFaint : AppColors.text,
                  )),
              const SizedBox(height: 2),
              Row(children: [
                Icon(source.$1, size: 13, color: AppColors.textFaint),
                const SizedBox(width: 4),
                Flexible(child: Text(source.$3, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5, color: AppColors.textDim))),
              ]),
            ]),
          ),
          _PriorityChip(i.priority),
        ]),
      ),
    );
  }

  Future<void> _details(_Item i) async {
    final app = AppScope.read(context);
    var priority = i.priority;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (s) => StatefulBuilder(
        builder: (context, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(i.title, style: AppType.display(22, weight: FontWeight.w600)),
              const SizedBox(height: 4),
              Text(
                [
                  i.allDay ? 'All day' : '${_days[i.at.weekday - 1]} ${i.at.day} ${_months[i.at.month - 1]} · ${_hm(i.at)}',
                  if (i.event?.location?.isNotEmpty ?? false) i.event!.location!,
                ].join(' · '),
                style: const TextStyle(color: AppColors.textDim),
              ),
              const SizedBox(height: 18),
              const Text('Remind me', style: TextStyle(fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              _PriorityPicker(
                value: priority,
                onChanged: (v) async {
                  setSheet(() => priority = v);
                  if (i.event != null) {
                    await AgendaStore.instance.setEventPriority(i.event!.id, v);
                  } else if (i.mine != null) {
                    i.mine!.priority = v;
                    await AgendaStore.instance.update(i.mine!);
                  } else if (i.commitment != null) {
                    try {
                      await app.backend!.updateCommitmentPriority(i.commitment!.id, v.name);
                      await app.syncReminders();
                    } catch (_) {}
                  }
                  await _load();
                },
              ),
              const SizedBox(height: 16),
              if (i.commitment != null)
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.pop(s);
                    Navigator.of(context).push(MaterialPageRoute(builder: (_) => CommitmentDetailScreen(commitment: i.commitment!)));
                  },
                  icon: const Icon(Icons.open_in_new_rounded),
                  label: const Text('Open commitment'),
                ),
              if (i.commitment != null && _calendar)
                TextButton.icon(
                  onPressed: () async {
                    final id = await CalendarService.create(
                      title: i.commitment!.title,
                      start: i.at.subtract(const Duration(minutes: 30)),
                      notes: 'Commitment${i.commitment!.clientName != null ? ' to ${i.commitment!.clientName}' : ''} · Commit Call',
                      remindMinutesBefore: const [30],
                    );
                    if (context.mounted) {
                      Navigator.pop(s);
                      toast(context, id != null ? 'Added to your calendar' : 'Couldn’t add it to your calendar', icon: Icons.event_available_rounded);
                    }
                    await _load();
                  },
                  icon: const Icon(Icons.event_available_rounded),
                  label: const Text('Add to my calendar'),
                ),
              if (i.mine != null) ...[
                FilledButton.icon(
                  onPressed: () async {
                    i.mine!.done = !i.mine!.done;
                    await AgendaStore.instance.update(i.mine!);
                    if (context.mounted) Navigator.pop(s);
                    await _load();
                  },
                  icon: Icon(i.mine!.done ? Icons.undo_rounded : Icons.check_rounded),
                  label: Text(i.mine!.done ? 'Not done' : 'Mark done'),
                ),
                TextButton.icon(
                  onPressed: () async {
                    final cal = i.mine!.calendarEventId;
                    if (cal != null) await CalendarService.delete(cal).catchError((_) {});
                    await AgendaStore.instance.remove(i.mine!.id);
                    if (context.mounted) Navigator.pop(s);
                    await _load();
                  },
                  icon: const Icon(Icons.delete_outline_rounded, color: AppColors.danger),
                  label: const Text('Delete', style: TextStyle(color: AppColors.danger)),
                ),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------- pieces --

class _PriorityChip extends StatelessWidget {
  const _PriorityChip(this.p);
  final PriorityLevel p;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: '${p.label}: ${p.how}',
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(color: p.color.withValues(alpha: .14), borderRadius: BorderRadius.circular(99)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(p.icon, size: 14, color: p.color),
            const SizedBox(width: 4),
            Text(p.label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: p.color)),
          ]),
        ),
      );
}

/// Low / Medium / High with what each one does.
class _PriorityPicker extends StatelessWidget {
  const _PriorityPicker({required this.value, required this.onChanged});
  final PriorityLevel value;
  final ValueChanged<PriorityLevel> onChanged;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SegmentedButton<PriorityLevel>(
          segments: [
            for (final p in PriorityLevel.values) ButtonSegment(value: p, label: Text(p.label), icon: Icon(p.icon, size: 18)),
          ],
          selected: {value},
          showSelectedIcon: false,
          onSelectionChanged: (s) => onChanged(s.first),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
          child: Text(value.how, style: TextStyle(color: value.color, fontSize: 13, fontWeight: FontWeight.w600)),
        ),
      ]);
}

class _DayStrip extends StatelessWidget {
  const _DayStrip({required this.selected, required this.items, required this.onPick});
  final DateTime selected;
  final List<_Item> items;
  final ValueChanged<DateTime> onPick;

  @override
  Widget build(BuildContext context) {
    final p = AppScope.of(context).palette;
    final today = DateTime.now();
    return SizedBox(
      height: 76,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        itemCount: 21,
        itemBuilder: (context, n) {
          final d = DateTime(today.year, today.month, today.day + n);
          final on = _sameDay(d, selected);
          final count = items.where((i) => _sameDay(i.at, d) && !i.done).length;
          final hot = items.any((i) => _sameDay(i.at, d) && !i.done && i.priority == PriorityLevel.high);
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: () => onPick(d),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                width: 52,
                decoration: BoxDecoration(
                  color: on ? p.accent : AppColors.surfaceHigh,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Text(n == 0 ? 'Today' : _days[d.weekday - 1],
                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: on ? p.onAccent : AppColors.textDim)),
                  const SizedBox(height: 2),
                  Text('${d.day}', style: AppType.display(20, weight: FontWeight.w700, color: on ? p.onAccent : AppColors.text)),
                  const SizedBox(height: 3),
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: count == 0 ? Colors.transparent : (hot ? PriorityLevel.high.color : (on ? p.onAccent : p.accent)),
                    ),
                  ),
                ]),
              ),
            ),
          );
        },
      ),
    );
  }
}

void _priorityHelp(BuildContext context) => showModalBottomSheet<void>(
      context: context,
      builder: (_) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('How reminders work', style: AppType.display(22, weight: FontWeight.w600)),
            const SizedBox(height: 12),
            for (final p in PriorityLevel.values)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: CircleAvatar(backgroundColor: p.color.withValues(alpha: .15), child: Icon(p.icon, color: p.color)),
                title: Text(p.label, style: const TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text(switch (p) {
                  PriorityLevel.low => 'A quiet notification. Commitments: 2 hours before. Appointments: 15 minutes before.',
                  PriorityLevel.medium => 'An alarm beep. Commitments: the day before and 2 hours before. Appointments: 30 minutes before.',
                  PriorityLevel.high =>
                    'Rings like a call until you answer (even with the app closed). Commitments: beeps the day before and 2 hours before, then rings 30 minutes before. Appointments: rings 10 minutes before.',
                }),
              ),
            const SizedBox(height: 4),
            const Text('Commitments from calls get their priority from the AI; you can change any of them.',
                style: TextStyle(color: AppColors.textDim, fontSize: 13)),
          ]),
        ),
      ),
    );

/// New reminder / appointment.
Future<bool?> _addSheet(BuildContext context, DateTime day, {required bool calendarAllowed}) => showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _AddReminder(day: day, calendarAllowed: calendarAllowed),
    );

class _AddReminder extends StatefulWidget {
  const _AddReminder({required this.day, required this.calendarAllowed});
  final DateTime day;
  final bool calendarAllowed;

  @override
  State<_AddReminder> createState() => _AddReminderState();
}

class _AddReminderState extends State<_AddReminder> {
  final _title = TextEditingController();
  final _notes = TextEditingController();
  late DateTime _date = widget.day;
  TimeOfDay _time = TimeOfDay.fromDateTime(DateTime.now().add(const Duration(hours: 1)));
  PriorityLevel _priority = PriorityLevel.medium;
  late bool _toCalendar = widget.calendarAllowed;
  bool _busy = false;
  String? _error;

  DateTime get _at => DateTime(_date.year, _date.month, _date.day, _time.hour, _time.minute);

  Future<void> _save() async {
    if (_title.text.trim().isEmpty) return setState(() => _error = 'What should we remind you about?');
    if (!_at.isAfter(DateTime.now())) return setState(() => _error = 'Pick a time in the future.');
    setState(() {
      _busy = true;
      _error = null;
    });
    int? eventId;
    if (_toCalendar) {
      try {
        eventId = await CalendarService.create(
          title: _title.text.trim(),
          start: _at,
          notes: _notes.text.trim().isEmpty ? null : _notes.text.trim(),
        );
      } catch (_) {
        // Still keep the reminder in Commit Call.
      }
    }
    await AgendaStore.instance.add(
      title: _title.text.trim(),
      at: _at,
      notes: _notes.text.trim().isEmpty ? null : _notes.text.trim(),
      priority: _priority,
      calendarEventId: eventId,
    );
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text('New reminder', style: AppType.display(22, weight: FontWeight.w600)),
            const SizedBox(height: 14),
            TextField(
              controller: _title,
              autofocus: true,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(labelText: 'What', hintText: 'e.g. Send the revised quote to Ada'),
            ),
            const SizedBox(height: 12),
            Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () async {
                    final d = await showDatePicker(
                        context: context, initialDate: _date, firstDate: DateTime.now().subtract(const Duration(days: 1)), lastDate: DateTime.now().add(const Duration(days: 730)));
                    if (d != null) setState(() => _date = d);
                  },
                  icon: const Icon(Icons.calendar_today_rounded, size: 18),
                  label: Text('${_days[_date.weekday - 1]} ${_date.day} ${_months[_date.month - 1]}'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () async {
                    final t = await showTimePicker(context: context, initialTime: _time);
                    if (t != null) setState(() => _time = t);
                  },
                  icon: const Icon(Icons.schedule_rounded, size: 18),
                  label: Text(_time.format(context)),
                ),
              ),
            ]),
            const SizedBox(height: 16),
            const Text('Priority', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            _PriorityPicker(value: _priority, onChanged: (v) => setState(() => _priority = v)),
            const SizedBox(height: 12),
            TextField(controller: _notes, maxLines: 2, decoration: const InputDecoration(labelText: 'Notes (optional)')),
            if (widget.calendarAllowed)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Also add to my phone calendar'),
                value: _toCalendar,
                onChanged: (v) => setState(() => _toCalendar = v),
              ),
            if (_error != null)
              Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error!, style: const TextStyle(color: AppColors.danger))),
            const SizedBox(height: 12),
            FilledButton(onPressed: _busy ? null : _save, child: const Text('Save reminder')),
          ]),
        ),
      );
}
