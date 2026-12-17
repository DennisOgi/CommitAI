import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import 'availability_screen.dart';

/// In Agenda: calls booked on my calendar or that I asked for, with Approve / Decline, and the
/// way into "My free hours".
class AppointmentsCard extends StatelessWidget {
  const AppointmentsCard({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = app.palette;
    return ValueListenableBuilder<List<Appointment>>(
      valueListenable: app.appointments,
      builder: (context, all, _) {
        final live = all.where((a) => a.live || a.status == 'declined').toList();
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                ListTile(
                  leading: Icon(Icons.event_available_rounded, color: p.accent),
                  title: const Text('Booked calls', style: TextStyle(fontWeight: FontWeight.w700)),
                  subtitle: Text(live.isEmpty
                      ? 'Share your free hours so people can book a call with you.'
                      : '${live.length} booked or asked for'),
                  trailing: TextButton(
                    onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AvailabilityScreen())),
                    child: const Text('My free hours'),
                  ),
                ),
                for (final a in live) _AppointmentTile(a: a),
              ]),
            ),
          ),
        );
      },
    );
  }
}

class _AppointmentTile extends StatelessWidget {
  const _AppointmentTile({required this.a});
  final Appointment a;

  Future<void> _answer(BuildContext context, String action) async {
    final app = AppScope.read(context);
    if (action == 'cancel') {
      final go = await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          title: Text('Cancel this ${a.label.toLowerCase()}?'),
          content: Text('${a.name.split(' ').first} is told.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Keep it')),
            FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Cancel it')),
          ],
        ),
      );
      if (go != true) return;
    }
    try {
      await app.backend!.answerAppointment(a.id, action);
      await app.syncAppointments();
      await app.syncPlannedCalls();
      if (context.mounted) {
        toast(context, switch (action) {
          'confirm' => 'Approved. Commit Call connects you at ${clock(a.start)}.',
          'decline' => 'Declined. ${a.name.split(' ').first} is told.',
          _ => 'Cancelled.',
        }, icon: Icons.event_available_rounded);
      }
    } catch (e) {
      if (context.mounted) toast(context, '$e', icon: Icons.error_outline_rounded);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = AppScope.of(context).palette;
    final first = a.name.split(' ').first;
    final status = switch (a.status) {
      'pending' => a.hosting ? 'Asks for' : 'Waiting for $first',
      'confirmed' => 'Booked',
      'declined' => 'Declined',
      _ => 'Cancelled',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Avatar(name: a.name, size: 36),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${a.label} with ${a.name}', style: const TextStyle(fontWeight: FontWeight.w600)),
              Text('${shortDate(a.start)} · ${clock(a.start)} – ${clock(a.end)}', style: const TextStyle(color: AppColors.textDim, fontSize: 13)),
              if (a.note != null) Text('“${a.note}”', style: const TextStyle(color: AppColors.textDim, fontSize: 13, fontStyle: FontStyle.italic)),
            ]),
          ),
          Pill(status, color: a.status == 'confirmed' ? AppColors.success : a.live ? p.accent : AppColors.textFaint, dense: true),
        ]),
        if (a.needsMe)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              TextButton(onPressed: () => _answer(context, 'decline'), child: const Text('Decline')),
              const SizedBox(width: 6),
              FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size(0, 40)),
                onPressed: () => _answer(context, 'confirm'),
                child: const Text('Approve'),
              ),
            ]),
          )
        else if (a.live)
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(onPressed: () => _answer(context, 'cancel'), child: const Text('Cancel')),
          ),
      ]),
    );
  }
}
