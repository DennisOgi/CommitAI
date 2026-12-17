import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';

/// Someone's calendar, Calendly-style: their free times only. Pick one and ask for a call,
/// video call or meeting; they approve it, and at that time Commit Call connects you.
class BookCallScreen extends StatefulWidget {
  const BookCallScreen({super.key, required this.userId, required this.name});
  final String userId;
  final String name;

  @override
  State<BookCallScreen> createState() => _BookCallScreenState();
}

class _BookCallScreenState extends State<BookCallScreen> {
  FreeCalendar? _cal;
  String? _error;
  int _minutes = 30;
  String _kind = 'audio';
  DateTime? _day, _slot;
  bool _sending = false;
  final _note = TextEditingController();

  String get _first => widget.name.split(' ').first;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _error = null;
      _slot = null;
    });
    try {
      final cal = await AppScope.read(context).backend!.freeCalendar(widget.userId, minutes: _minutes);
      if (!mounted) return;
      setState(() {
        _cal = cal;
        if (_day == null || !cal.days.containsKey(_day)) _day = cal.days.keys.isEmpty ? null : cal.days.keys.first;
      });
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.status == 404 ? '$_first hasn’t shared when they’re free yet.' : e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _book() async {
    final slot = _slot;
    if (slot == null || _sending) return;
    setState(() => _sending = true);
    final app = AppScope.read(context);
    try {
      await app.backend!.book(widget.userId, start: slot, minutes: _minutes, kind: _kind, note: _note.text);
      await app.syncAppointments();
      if (!mounted) return;
      Navigator.pop(context);
      toast(context, 'Asked. $_first approves it, then Commit Call rings you at ${clock(slot)} on ${shortDate(slot)}.',
          icon: Icons.event_available_rounded);
    } on ApiException catch (e) {
      if (!mounted) return;
      toast(context, e.message, icon: Icons.error_outline_rounded);
      if (e.status == 409) await _load();
    } catch (e) {
      if (mounted) toast(context, '$e', icon: Icons.error_outline_rounded);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = AppScope.of(context).palette;
    final cal = _cal;
    final slots = cal == null || _day == null ? const <DateTime>[] : cal.days[_day] ?? const [];
    return Scaffold(
      appBar: AppBar(title: Text('Book $_first')),
      bottomNavigationBar: _slot == null
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: FilledButton.icon(
                  onPressed: _sending ? null : _book,
                  icon: const Icon(Icons.send_rounded),
                  label: Text('Ask for ${shortDate(_slot!)}, ${clock(_slot!)}'),
                ),
              ),
            ),
      body: _error != null
          ? EmptyState(icon: Icons.event_busy_rounded, title: 'No calendar', body: _error!)
          : cal == null
              ? const Center(child: CircularProgressIndicator())
              : ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 24), children: [
                  Center(
                    child: SegmentedButton<String>(
                      segments: const [
                        ButtonSegment(value: 'audio', icon: Icon(Icons.call_rounded), label: Text('Call')),
                        ButtonSegment(value: 'video', icon: Icon(Icons.videocam_rounded), label: Text('Video')),
                        ButtonSegment(value: 'meeting', icon: Icon(Icons.groups_rounded), label: Text('Meeting')),
                      ],
                      selected: {_kind},
                      onSelectionChanged: (v) => setState(() => _kind = v.first),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(children: [
                    const Text('How long', style: TextStyle(color: AppColors.textDim)),
                    const Spacer(),
                    for (final m in const [15, 30, 60])
                      Padding(
                        padding: const EdgeInsets.only(left: 6),
                        child: ChoiceChip(
                          label: Text(m == 60 ? '1 hour' : '$m min'),
                          selected: _minutes == m,
                          onSelected: (_) {
                            setState(() => _minutes = m);
                            _load();
                          },
                        ),
                      ),
                  ]),
                  const SizedBox(height: 14),
                  if (cal.days.isEmpty)
                    const EmptyState(icon: Icons.event_busy_rounded, title: 'No free times', body: 'Nothing free in the coming weeks. Try a shorter call.')
                  else ...[
                    SizedBox(
                      height: 72,
                      child: ListView(scrollDirection: Axis.horizontal, children: [
                        for (final d in cal.days.keys)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: _DayChip(day: d, selected: d == _day, accent: p.accent, onTap: () => setState(() {
                                  _day = d;
                                  _slot = null;
                                })),
                          ),
                      ]),
                    ),
                    const SizedBox(height: 14),
                    Wrap(spacing: 8, runSpacing: 8, children: [
                      for (final s in slots)
                        ChoiceChip(label: Text(clock(s)), selected: s == _slot, onSelected: (_) => setState(() => _slot = s)),
                    ]),
                    const SizedBox(height: 18),
                    TextField(
                      controller: _note,
                      maxLength: 500,
                      maxLines: 2,
                      decoration: InputDecoration(hintText: 'What’s it about? (optional, $_first sees this)'),
                    ),
                  ],
                ]),
    );
  }
}

class _DayChip extends StatelessWidget {
  const _DayChip({required this.day, required this.selected, required this.accent, required this.onTap});
  final DateTime day;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final parts = shortDate(day).split(' '); // "Mon 14 Dec"
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        width: 58,
        decoration: BoxDecoration(
          color: selected ? accent.withValues(alpha: .18) : AppColors.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: selected ? accent : AppColors.outline),
        ),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Text(parts[0], style: const TextStyle(fontSize: 12, color: AppColors.textDim)),
          Text(parts[1], style: AppType.display(20, color: selected ? accent : AppColors.text)),
          Text(parts[2], style: const TextStyle(fontSize: 11, color: AppColors.textFaint)),
        ]),
      ),
    );
  }
}
