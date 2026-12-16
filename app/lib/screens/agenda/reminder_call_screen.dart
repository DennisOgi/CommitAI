import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../agenda/agenda.dart';
import '../../call/call_service.dart';
import '../../core/theme.dart';
import '../../models/models.dart';
import '../../services/reminder_service.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import '../commitments/planned_call.dart';

/// What the voice says: "Hi Dr. It's time for your call with Stella. Answer, and I'll ring them for you."
String spokenReminder(String kind, String what, DateTime? due, String fullName, {DateTime? now}) {
  final first = fullName.trim().split(RegExp(r'\s+')).first.replaceAll('.', '');
  final hi = first.isEmpty ? 'Hi.' : 'Hi $first.';
  String at(DateTime t) {
    final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
    final m = t.minute == 0 ? '' : ':${t.minute.toString().padLeft(2, '0')}';
    return '$h$m ${t.hour < 12 ? 'A M' : 'P M'}';
  }

  final task = what.trim().replaceAll(RegExp(r'[.!]+$'), '');
  final late = due != null && due.isBefore((now ?? DateTime.now()).subtract(const Duration(minutes: 2)));
  return switch (kind) {
    'p' => "$hi It's time for your call with $task. Answer, and I'll ring them for you.",
    'e' => due == null ? '$hi $task is starting.' : '$hi $task starts at ${at(due)}.',
    'c' => due == null
        ? '$hi A reminder about your commitment: $task.'
        : late
            ? '$hi Your commitment to ${_lower(task)} was due at ${at(due)}.'
            : '$hi Your commitment to ${_lower(task)} is due at ${at(due)}.',
    _ => '$hi Reminder: $task.',
  };
}

String _lower(String s) => s.isEmpty ? s : s[0].toLowerCase() + s.substring(1);

/// A high-priority reminder, shown like an incoming call: the phone rings until you answer.
/// [payload] is the notification's "remind:<kind>:<id>:<due ms>:<style>:<what>".
class ReminderCallScreen extends StatefulWidget {
  const ReminderCallScreen({super.key, required this.payload});
  final String payload;

  @override
  State<ReminderCallScreen> createState() => _ReminderCallScreenState();
}

class _ReminderCallScreenState extends State<ReminderCallScreen> with SingleTickerProviderStateMixin {
  late final _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400))..repeat();
  late final List<String> _p = widget.payload.split(':');
  Timer? _autoStop;

  String get _kind => _p.length > 1 ? _p[1] : '';
  String get _id => _p.length > 2 ? _p[2] : '';
  DateTime? get _due => _p.length > 3 ? DateTime.fromMillisecondsSinceEpoch(int.tryParse(_p[3]) ?? 0) : null;
  String get _what => _p.length > 5 ? _p.sublist(5).join(':') : 'Reminder';

  @override
  void initState() {
    super.initState();
    // The notification was ringing; on screen now, ring from here (and stop the notification).
    ReminderService.instance.stopRinging();
    CallService.ring(_what);
    _autoStop = Timer(const Duration(seconds: 60), () {
      _over = true;
      CallService.stopRing();
    });
    // A few rings, then a voice says what it's about; again later if still unanswered.
    for (final s in const [4, 28]) {
      _voice.add(Timer(Duration(seconds: s), _say));
    }
  }

  bool _over = false;
  final _voice = <Timer>[];

  Future<void> _say() async {
    if (_over || !mounted) return;
    final app = AppScope.read(context);
    if (!app.speakReminders) return;
    final text = spokenReminder(_kind, _what, _due, app.session?.profile.fullName ?? '');
    await CallService.stopRing();
    await CallService.speak(text);
    if (!_over && mounted) await CallService.ring(_what); // keep ringing until answered
  }

  @override
  void dispose() {
    _over = true;
    for (final t in _voice) {
      t.cancel();
    }
    CallService.stopSpeaking();
    _autoStop?.cancel();
    CallService.stopRing();
    _pulse.dispose();
    super.dispose();
  }

  Future<void> _done() async {
    _over = true;
    HapticFeedback.mediumImpact();
    unawaited(CallService.stopSpeaking());
    await CallService.stopRing();
    if (!mounted) return;
    final app = AppScope.read(context);
    try {
      if (_kind == 'c') {
        await app.backend?.updateCommitment(_id, status: CommitmentStatus.fulfilled);
        app.refresh();
        unawaited(app.syncReminders());
      } else if (_kind == 'r') {
        final all = await AgendaStore.instance.reminders();
        final r = all.where((x) => x.id == _id).firstOrNull;
        if (r != null) {
          r.done = true;
          await AgendaStore.instance.update(r);
        }
      }
    } catch (_) {}
    if (mounted) {
      Navigator.of(context).pop();
      toast(context, 'Done. Nicely kept.', icon: Icons.check_circle_rounded);
    }
  }

  /// An approved call: answered, so now Commit Call rings the other person.
  Future<void> _callNow() async {
    _over = true;
    HapticFeedback.mediumImpact();
    unawaited(CallService.stopSpeaking());
    await CallService.stopRing();
    if (!mounted) return;
    final nav = Navigator.of(context);
    nav.pop();
    final ctx = nav.overlay?.context;
    if (ctx != null && ctx.mounted) await makePlannedCall(ctx, _id);
  }

  Future<void> _snooze() async {
    _over = true;
    unawaited(CallService.stopSpeaking());
    await CallService.stopRing();
    if (!mounted) return;
    if (_kind == 'p') {
      await snoozePlannedCall(AppScope.read(context), widget.payload);
    } else {
      await ReminderService.instance.snooze(widget.payload);
    }
    if (mounted) {
      Navigator.of(context).pop();
      toast(context, _kind == 'p' ? 'I’ll ring you again in 10 minutes' : 'I’ll remind you again in 10 minutes', icon: Icons.snooze_rounded);
    }
  }

  @override
  Widget build(BuildContext context) {
    final planned = _kind == 'p';
    final red = planned ? AppColors.success : const Color(0xFFF26B5B);
    final due = _due;
    final label = switch (_kind) { 'p' => 'Time to call', 'c' => 'Commitment due', 'e' => 'Appointment', _ => 'Reminder' };
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [red.withValues(alpha: .35), AppColors.bg]),
          ),
          child: SafeArea(
            child: Column(children: [
              const SizedBox(height: 28),
              Pill(planned ? 'The call you approved' : 'Commit Call reminder', color: red, icon: Icons.phone_in_talk_rounded),
              const Spacer(),
              AnimatedBuilder(
                animation: _pulse,
                builder: (_, __) => SizedBox(
                  width: 190,
                  height: 190,
                  child: Stack(alignment: Alignment.center, children: [
                    for (final k in [0.0, .5])
                      Builder(builder: (_) {
                        final t = (_pulse.value + k) % 1;
                        return Container(
                          width: 110 + 80 * t,
                          height: 110 + 80 * t,
                          decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: red.withValues(alpha: (1 - t) * .6), width: 2)),
                        );
                      }),
                    Container(
                      width: 110,
                      height: 110,
                      decoration: BoxDecoration(color: red, shape: BoxShape.circle, boxShadow: [BoxShadow(color: red.withValues(alpha: .5), blurRadius: 30)]),
                      child: Transform.rotate(
                        angle: math.sin(_pulse.value * math.pi * 8) * .15,
                        child: Icon(planned ? Icons.phone_forwarded_rounded : Icons.alarm_rounded, color: Colors.white, size: 52),
                      ),
                    ),
                  ]),
                ),
              ),
              const SizedBox(height: 24),
              Text(label.toUpperCase(), style: const TextStyle(letterSpacing: 1.6, fontSize: 12, fontWeight: FontWeight.w800, color: AppColors.textDim)),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 28),
                child: Text(_what, textAlign: TextAlign.center, style: AppType.display(30, weight: FontWeight.w600)),
              ),
              if (due != null && due.millisecondsSinceEpoch > 0) ...[
                const SizedBox(height: 8),
                Text('${planned ? 'Planned for' : _kind == 'e' ? 'Starts' : 'Due'} ${due.hour.toString().padLeft(2, '0')}:${due.minute.toString().padLeft(2, '0')}',
                    style: const TextStyle(color: AppColors.textDim, fontSize: 16)),
              ],
              const Spacer(flex: 2),
              Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                _Big(icon: Icons.snooze_rounded, label: 'Snooze 10 min', color: AppColors.surfaceHigh, onTap: _snooze),
                if (planned)
                  _Big(icon: Icons.call_rounded, label: 'Call now', color: AppColors.success, onTap: _callNow)
                else
                  _Big(
                    icon: _kind == 'e' ? Icons.check_rounded : Icons.task_alt_rounded,
                    label: _kind == 'e' ? 'Got it' : 'Done',
                    color: AppColors.success,
                    onTap: _kind == 'e'
                        ? () async {
                            await CallService.stopRing();
                            if (context.mounted) Navigator.of(context).pop();
                          }
                        : _done),
              ]),
              SizedBox(height: planned ? 18 : 48),
              if (planned) ...[
                // Not calling isn't cancelling: it stays in Commitments, to call later or cancel there.
                TextButton(
                  onPressed: () async {
                    await CallService.stopRing();
                    if (context.mounted) Navigator.of(context).pop();
                  },
                  child: const Text('Not now', style: TextStyle(color: AppColors.textDim)),
                ),
                const SizedBox(height: 12),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

class _Big extends StatelessWidget {
  const _Big({required this.icon, required this.label, required this.color, required this.onTap});
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Column(children: [
        GestureDetector(
          onTap: onTap,
          child: Container(
            width: 76,
            height: 76,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            child: Icon(icon, color: Colors.white, size: 32),
          ),
        ),
        const SizedBox(height: 10),
        Text(label, style: const TextStyle(color: AppColors.textDim, fontWeight: FontWeight.w600)),
      ]);
}
