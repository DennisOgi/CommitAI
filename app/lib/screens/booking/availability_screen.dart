import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';

/// "9 AM", "1 PM".
String hourLabel(int h) => '${h % 12 == 0 ? 12 : h % 12} ${h < 12 || h == 24 ? 'AM' : 'PM'}';

/// Hours as ranges: {9, 10, 11, 14} → "9 AM – 12 PM, 2 PM – 3 PM".
String hoursSummary(Set<int> hours) {
  if (hours.isEmpty) return 'Not available';
  final sorted = hours.toList()..sort();
  final parts = <String>[];
  var start = sorted.first, prev = sorted.first;
  for (final h in [...sorted.skip(1), -1]) {
    if (h == prev + 1) {
      prev = h;
      continue;
    }
    parts.add('${hourLabel(start)} – ${hourLabel(prev + 1)}');
    start = prev = h;
  }
  return parts.join(', ');
}

/// When I'm free for calls, by the hour. Others see only the free times, never what fills the rest.
class AvailabilityScreen extends StatefulWidget {
  const AvailabilityScreen({super.key});

  @override
  State<AvailabilityScreen> createState() => _AvailabilityScreenState();
}

class _AvailabilityScreenState extends State<AvailabilityScreen> {
  Availability? _a;
  bool _saving = false, _dirty = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final a = await AppScope.read(context).backend!.myAvailability();
      if (!a.isSet) a.weekly.addAll({for (final d in weekdays.take(5)) d: {9, 10, 11, 12, 14, 15, 16}}); // a start
      if (mounted) setState(() => _a = a);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  void _change(VoidCallback f) => setState(() {
        f();
        _dirty = true;
      });

  Future<void> _save() async {
    final a = _a;
    if (a == null || _saving) return;
    setState(() => _saving = true);
    final app = AppScope.read(context);
    try {
      final saved = await app.backend!.saveAvailability(a);
      await app.syncBusy(force: true);
      if (!mounted) return;
      setState(() {
        _a = saved;
        _dirty = false;
      });
      toast(context, saved.open ? 'Saved. People can now book calls in these hours.' : 'Saved. Booking is off.',
          icon: Icons.event_available_rounded);
    } catch (e) {
      if (mounted) toast(context, '$e', icon: Icons.error_outline_rounded);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<Set<int>?> _pickHours(String title, Set<int> current) => showModalBottomSheet<Set<int>>(
        context: context,
        isScrollControlled: true,
        builder: (sheet) => _HoursSheet(title: title, initial: current),
      );

  Future<void> _addDay() async {
    final now = DateTime.now();
    final day = await showDatePicker(
        context: context, firstDate: now, lastDate: now.add(const Duration(days: 90)), helpText: 'Change one day');
    if (day == null || !mounted) return;
    final key = '${day.year}-${two(day.month)}-${two(day.day)}';
    final hours = await _pickHours('${shortDate(day)} only', _a!.overrides[key] ?? _a!.weekly[weekdays[day.weekday - 1]] ?? {});
    if (hours != null) _change(() => _a!.overrides[key] = hours);
  }

  @override
  Widget build(BuildContext context) {
    final p = AppScope.of(context).palette;
    final a = _a;
    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final leave = await showDialog<bool>(
          context: context,
          builder: (d) => AlertDialog(
            title: const Text('Save your free hours?'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(d, true), child: const Text('Discard')),
              FilledButton(onPressed: () => Navigator.pop(d, false), child: const Text('Save')),
            ],
          ),
        );
        if (!context.mounted) return;
        if (leave == true) {
          setState(() => _dirty = false);
          Navigator.pop(context);
        } else {
          await _save();
          if (context.mounted) Navigator.pop(context);
        }
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('My free hours')),
        bottomNavigationBar: a == null
            ? null
            : SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: FilledButton.icon(
                    onPressed: _saving ? null : _save,
                    icon: _saving
                        ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.check_rounded),
                    label: const Text('Save'),
                  ),
                ),
              ),
        body: a == null
            ? Center(child: _error == null ? const CircularProgressIndicator() : Text(_error!, textAlign: TextAlign.center))
            : ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 24), children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Let people book calls with me', style: TextStyle(fontWeight: FontWeight.w700)),
                  subtitle: const Text('People on Commit Call see only these free times, then ask for a call. '
                      'You approve each one.'),
                  value: a.open,
                  onChanged: (v) => _change(() => a.open = v),
                ),
                const SizedBox(height: 8),
                const SectionLabel('Every week', padding: EdgeInsets.fromLTRB(0, 8, 0, 4)),
                Wrap(spacing: 8, children: [
                  ActionChip(
                    label: const Text('Weekdays 9 – 5'),
                    onPressed: () => _change(() {
                      for (final d in weekdays) {
                        a.weekly[d] = weekdays.indexOf(d) < 5 ? {for (var h = 9; h < 17; h++) h} : {};
                      }
                    }),
                  ),
                  ActionChip(label: const Text('Clear all'), onPressed: () => _change(() => a.weekly.clear())),
                ]),
                for (var i = 0; i < 7; i++)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(weekdayNames[i]),
                    subtitle: Text(hoursSummary(a.weekly[weekdays[i]] ?? {}),
                        style: TextStyle(color: (a.weekly[weekdays[i]] ?? {}).isEmpty ? AppColors.textFaint : p.accent)),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () async {
                      final h = await _pickHours(weekdayNames[i], a.weekly[weekdays[i]] ?? {});
                      if (h != null) _change(() => a.weekly[weekdays[i]] = h);
                    },
                  ),
                const SectionLabel('Single days', padding: EdgeInsets.fromLTRB(0, 16, 0, 4)),
                const Text('A day off, or different hours on one date.', style: TextStyle(color: AppColors.textDim)),
                for (final e in (a.overrides.entries.toList()..sort((x, y) => x.key.compareTo(y.key))))
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(shortDate(DateTime.parse(e.key))),
                    subtitle: Text(e.value.isEmpty ? 'Away all day' : hoursSummary(e.value)),
                    trailing: IconButton(
                      tooltip: 'Back to the usual hours',
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () => _change(() => a.overrides.remove(e.key)),
                    ),
                  ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(onPressed: _addDay, icon: const Icon(Icons.edit_calendar_rounded), label: const Text('Change a day')),
                ),
                const SectionLabel('Booking rules', padding: EdgeInsets.fromLTRB(0, 16, 0, 4)),
                _Choice(
                  label: 'At least this much notice',
                  value: a.minNoticeHours,
                  options: const {0: 'None', 1: '1 hour', 2: '2 hours', 4: '4 hours', 12: '12 hours', 24: '1 day'},
                  onChanged: (v) => _change(() => a.minNoticeHours = v),
                ),
                _Choice(
                  label: 'Bookable up to',
                  value: a.daysAhead,
                  options: const {7: '1 week ahead', 14: '2 weeks ahead', 30: '30 days ahead', 60: '60 days ahead'},
                  onChanged: (v) => _change(() => a.daysAhead = v),
                ),
                const SizedBox(height: 10),
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Icon(Icons.lock_outline_rounded, size: 16, color: p.accent),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'If you connected your phone calendar in Agenda, times it already has are left out. '
                      'Only the times go to Commit Call, never what the appointments are.',
                      style: TextStyle(color: AppColors.textDim, fontSize: 12.5),
                    ),
                  ),
                ]),
              ]),
      ),
    );
  }
}

class _Choice extends StatelessWidget {
  const _Choice({required this.label, required this.value, required this.options, required this.onChanged});
  final String label;
  final int value;
  final Map<int, String> options;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) => ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(label),
        trailing: DropdownButton<int>(
          value: options.containsKey(value) ? value : options.keys.first,
          underline: const SizedBox.shrink(),
          items: [for (final e in options.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
          onChanged: (v) => v == null ? null : onChanged(v),
        ),
      );
}

/// Pick hours of the day (each chip is one hour, e.g. "9 AM" means 9:00 – 10:00).
class _HoursSheet extends StatefulWidget {
  const _HoursSheet({required this.title, required this.initial});
  final String title;
  final Set<int> initial;

  @override
  State<_HoursSheet> createState() => _HoursSheetState();
}

class _HoursSheetState extends State<_HoursSheet> {
  late final Set<int> _h = {...widget.initial};

  @override
  Widget build(BuildContext context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(widget.title, style: AppType.display(20)),
            const SizedBox(height: 4),
            Text(_h.isEmpty ? 'Not available' : hoursSummary(_h), style: const TextStyle(color: AppColors.textDim)),
            const SizedBox(height: 12),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (var h = 6; h < 23; h++)
                FilterChip(
                  label: Text(hourLabel(h)),
                  selected: _h.contains(h),
                  showCheckmark: false,
                  onSelected: (on) => setState(() => on ? _h.add(h) : _h.remove(h)),
                ),
            ]),
            const SizedBox(height: 10),
            Row(children: [
              TextButton(onPressed: () => setState(_h.clear), child: const Text('Not available')),
              TextButton(onPressed: () => setState(() => _h..clear()..addAll({for (var h = 9; h < 17; h++) h})), child: const Text('9 – 5')),
              const Spacer(),
              FilledButton(onPressed: () => Navigator.pop(context, _h), child: const Text('Done')),
            ]),
          ]),
        ),
      );
}
