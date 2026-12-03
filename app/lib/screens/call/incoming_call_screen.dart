import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../models/models.dart';
import '../../state/app_state.dart';
import '../../call/call_service.dart';
import '../../widgets/common.dart';
import 'in_call_screen.dart';

/// Foreground incoming-call UI. (Background calls use the native screen via CallKit.)
class IncomingCallScreen extends StatefulWidget {
  const IncomingCallScreen({super.key, required this.call});
  final IncomingCall call;

  @override
  State<IncomingCallScreen> createState() => _IncomingCallScreenState();
}

class _IncomingCallScreenState extends State<IncomingCallScreen> with SingleTickerProviderStateMixin {
  late final _wave = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400))..repeat(reverse: true);
  Timer? _timeout;
  Timer? _watch;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    _timeout = Timer(const Duration(seconds: 45), () => _close('Missed call'));
    // If the caller gives up (or another device answers), stop ringing here too.
    _watch = Timer.periodic(const Duration(seconds: 2), (_) async {
      try {
        if (!mounted) return;
        final status = (await AppScope.read(context).backend!.callDetail(widget.call.callId)).call.status;
        if (status != 'ringing') _close(status == 'active' ? null : 'Missed call');
      } catch (_) {}
    });
  }

  void _close(String? message) {
    if (_done || !mounted) return;
    _done = true;
    _stop();
    final app = AppScope.read(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    Navigator.of(context).maybePop();
    app.refresh();
    if (message != null) {
      messenger?.showSnackBar(SnackBar(content: Text('$message from ${widget.call.callerName.split(' · ').first}')));
    }
  }

  void _stop() {
    _timeout?.cancel();
    _watch?.cancel();
    CallService.stopRing();
  }

  @override
  void dispose() {
    _stop();
    _wave.dispose();
    super.dispose();
  }

  Future<void> _accept() async {
    if (_done) return;
    _done = true;
    _stop();
    final calls = AppScope.read(context).calls!;
    Navigator.of(context).pushReplacement(MaterialPageRoute(fullscreenDialog: true, builder: (_) => const InCallScreen()));
    await calls.accept(widget.call);
  }

  Future<void> _decline() async {
    if (_done) return;
    _done = true;
    _stop();
    final app = AppScope.read(context);
    await app.calls!.decline(widget.call);
    app.refresh();
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final work = widget.call.mode == AppMode.corporate;
    final p = work ? ModePalette.corporate : ModePalette.personal;
    final parts = widget.call.callerName.split(' · ');
    return Scaffold(
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
              begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [p.gradient.first.withValues(alpha: .55), AppColors.bg]),
        ),
        child: SafeArea(
          child: Column(children: [
            const SizedBox(height: 24),
            Pill(
                work
                    ? 'Work call · recorded'
                    : widget.call.recorded
                        ? 'Personal · recorded temporarily'
                        : 'Personal call',
                color: work ? const Color(0xFFC4BDFF) : p.accent,
                icon: work ? Icons.business_center_rounded : Icons.person_rounded),
            const Spacer(),
            AnimatedBuilder(
              animation: _wave,
              builder: (context, child) => Transform.scale(scale: 1 + _wave.value * .05, child: child),
              child: Avatar(name: parts.first, size: 120),
            ),
            const SizedBox(height: 22),
            Text(parts.first, style: AppType.display(38, weight: FontWeight.w500)),
            if (parts.length > 1) Text(parts.last, style: const TextStyle(fontSize: 16, color: AppColors.textDim)),
            const SizedBox(height: 6),
            Row(mainAxisSize: MainAxisSize.min, children: [
              if (widget.call.video) const Icon(Icons.videocam_rounded, size: 18, color: AppColors.textDim),
              if (widget.call.video) const SizedBox(width: 6),
              Text(
                  widget.call.group
                      ? (widget.call.video ? 'Video meeting invite' : 'Meeting invite')
                      : widget.call.video
                          ? 'Incoming video call'
                          : 'Incoming call · Commit Call',
                  style: const TextStyle(color: AppColors.textDim, fontSize: 15)),
            ]),
            const Spacer(flex: 2),
            Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, crossAxisAlignment: CrossAxisAlignment.end, children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: _Action(color: AppColors.danger, icon: Icons.call_end_rounded, label: 'Decline', onTap: _decline, rotate: false),
              ),
              _AnswerButton(onAnswer: _accept),
            ]),
            const SizedBox(height: 48),
          ]),
        ),
      ),
    );
  }
}

class _Action extends StatelessWidget {
  const _Action({required this.color, required this.icon, required this.label, required this.onTap, required this.rotate});
  final Color color;
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool rotate;

  @override
  Widget build(BuildContext context) => Column(children: [
        GestureDetector(
          onTap: onTap,
          child: Container(
            width: 78,
            height: 78,
            decoration: BoxDecoration(
                color: color, shape: BoxShape.circle, boxShadow: [BoxShadow(color: color.withValues(alpha: .5), blurRadius: 24)]),
            child: Transform.rotate(angle: rotate ? math.pi * .75 : 0, child: Icon(icon, color: Colors.white, size: 34)),
          ),
        ),
        const SizedBox(height: 10),
        Text(label, style: const TextStyle(color: AppColors.textDim, fontWeight: FontWeight.w600)),
      ]);
}

/// The green answer button, alive like a ringing phone: expanding rings, a wiggling handset,
/// a gentle bounce. Tap it, or swipe it up, to answer.
class _AnswerButton extends StatefulWidget {
  const _AnswerButton({required this.onAnswer});
  final VoidCallback onAnswer;

  @override
  State<_AnswerButton> createState() => _AnswerButtonState();
}

class _AnswerButtonState extends State<_AnswerButton> with TickerProviderStateMixin {
  late final _ring = AnimationController(vsync: this, duration: const Duration(milliseconds: 1600))..repeat();
  late final _wiggle = AnimationController(vsync: this, duration: const Duration(milliseconds: 1200))..repeat();
  double _drag = 0; // how far it's been swiped up (px)
  bool _done = false;

  @override
  void dispose() {
    _ring.dispose();
    _wiggle.dispose();
    super.dispose();
  }

  void _answer() {
    if (_done) return;
    _done = true;
    HapticFeedback.mediumImpact();
    widget.onAnswer();
  }

  @override
  Widget build(BuildContext context) {
    const color = AppColors.success;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      GestureDetector(
        onTap: _answer,
        onVerticalDragUpdate: (d) => setState(() => _drag = (_drag - d.delta.dy).clamp(0, 140)),
        onVerticalDragEnd: (d) {
          if (_drag > 70 || (d.primaryVelocity ?? 0) < -600) {
            _answer();
          } else {
            setState(() => _drag = 0);
          }
        },
        child: AnimatedBuilder(
          animation: Listenable.merge([_ring, _wiggle]),
          builder: (context, _) {
            final w = _wiggle.value;
            // Handset shakes for the first third of each beat, then rests (like a ringing phone).
            final shake = w < .33 ? math.sin(w * 3 * math.pi * 6) * .28 * (1 - w * 3) : 0.0;
            final bounce = _drag > 0 ? 0.0 : -6 * math.sin(w * math.pi).abs() * (w < .5 ? 1 : 0);
            return Transform.translate(
              offset: Offset(0, -_drag + bounce),
              child: SizedBox(
                width: 150,
                height: 150,
                child: Stack(alignment: Alignment.center, children: [
                  for (final k in [0.0, .5])
                    Builder(builder: (_) {
                      final t = (_ring.value + k) % 1;
                      return Container(
                        width: 78 + 70 * t,
                        height: 78 + 70 * t,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: color.withValues(alpha: (1 - t) * .55), width: 2),
                        ),
                      );
                    }),
                  Container(
                    width: 78,
                    height: 78,
                    decoration: BoxDecoration(
                      color: color,
                      shape: BoxShape.circle,
                      boxShadow: [BoxShadow(color: color.withValues(alpha: .55), blurRadius: 26)],
                    ),
                    child: Transform.rotate(angle: shake, child: const Icon(Icons.call_rounded, color: Colors.white, size: 36)),
                  ),
                ]),
              ),
            );
          },
        ),
      ),
      const SizedBox(height: 2),
      Row(mainAxisSize: MainAxisSize.min, children: [
        AnimatedBuilder(
          animation: _wiggle,
          builder: (_, child) => Transform.translate(offset: Offset(0, -4 * math.sin(_wiggle.value * math.pi)), child: child),
          child: const Icon(Icons.keyboard_arrow_up_rounded, size: 18, color: AppColors.textDim),
        ),
        const Text('Answer', style: TextStyle(color: AppColors.textDim, fontWeight: FontWeight.w600)),
      ]),
    ]);
  }
}
