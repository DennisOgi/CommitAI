import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';

/// "Call with Bello Foods ended": note what was promised, in a few taps. Used after an ordinary
/// phone call (which Commit Call can't record), from the after-call notification.
Future<bool?> showQuickCommitmentSheet(BuildContext context, {required String withName}) => showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _QuickCommitmentSheet(withName: withName),
    );

class _QuickCommitmentSheet extends StatefulWidget {
  const _QuickCommitmentSheet({required this.withName});
  final String withName;

  @override
  State<_QuickCommitmentSheet> createState() => _QuickCommitmentSheetState();
}

class _QuickCommitmentSheetState extends State<_QuickCommitmentSheet> {
  final _title = TextEditingController();
  bool _theirs = false;
  DateTime? _due;
  bool _busy = false;
  String? _error;

  String get _first => widget.withName.split(' ').first;

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  DateTime _at(int days, {int hour = 17}) {
    final n = DateTime.now().add(Duration(days: days));
    return DateTime(n.year, n.month, n.day, hour);
  }

  Future<void> _pick() async {
    final now = DateTime.now();
    final day = await showDatePicker(
        context: context, initialDate: _due ?? now.add(const Duration(days: 1)), firstDate: now, lastDate: now.add(const Duration(days: 730)));
    if (day == null || !mounted) return;
    setState(() => _due = DateTime(day.year, day.month, day.day, 17));
  }

  Future<void> _save() async {
    final title = _title.text.trim();
    if (title.isEmpty) {
      setState(() => _error = 'Say what was promised.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await AppScope.read(context).backend!.addCommitment(
            title: title,
            dueAt: _due,
            theirs: _theirs,
            clientName: widget.withName,
            quote: 'Noted after a phone call with ${widget.withName}',
          );
      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = AppScope.of(context).palette.accent;
    Widget chip(String label, DateTime? value) => ChoiceChip(
          label: Text(label),
          selected: _due == value || (value != null && _due != null && _due!.isAtSameMomentAs(value)),
          onSelected: (_) => setState(() => _due = value),
        );
    final today = _at(0, hour: DateTime.now().hour < 17 ? 17 : 21);
    final tomorrow = _at(1);
    final nextWeek = _at(7);
    final custom = _due != null && ![today, tomorrow, nextWeek].any((d) => d.isAtSameMomentAs(_due!));
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 0, 20, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Avatar(name: widget.withName, size: 40),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('After your call with $_first', style: AppType.display(20, weight: FontWeight.w600)),
              const Text('Note a promise and you’ll be reminded.', style: TextStyle(color: AppColors.textDim)),
            ]),
          ),
        ]),
        const SizedBox(height: 16),
        SegmentedButton<bool>(
          segments: [
            const ButtonSegment(value: false, label: Text('I promised'), icon: Icon(Icons.person_rounded, size: 18)),
            ButtonSegment(value: true, label: Text('$_first promised'), icon: const Icon(Icons.handshake_rounded, size: 18)),
          ],
          selected: {_theirs},
          showSelectedIcon: false,
          onSelectionChanged: (v) => setState(() => _theirs = v.first),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _title,
          autofocus: true,
          textCapitalization: TextCapitalization.sentences,
          maxLength: 200,
          decoration: InputDecoration(
            hintText: _theirs ? 'e.g. Send the signed contract' : 'e.g. Send the revised quote',
            errorText: _error,
          ),
          onSubmitted: (_) => _save(),
        ),
        Wrap(spacing: 8, runSpacing: 4, children: [
          chip('No deadline', null),
          chip('Today', today),
          chip('Tomorrow', tomorrow),
          chip('Next week', nextWeek),
          ActionChip(
            avatar: Icon(Icons.event_rounded, size: 18, color: custom ? accent : null),
            label: Text(custom ? shortDate(_due!) : 'Pick a day'),
            onPressed: _pick,
          ),
        ]),
        const SizedBox(height: 16),
        SizedBox(
          width: double.infinity,
          height: 52,
          child: FilledButton.icon(
            onPressed: _busy ? null : _save,
            icon: _busy
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.check_rounded),
            label: const Text('Save commitment'),
          ),
        ),
      ]),
    );
  }
}
