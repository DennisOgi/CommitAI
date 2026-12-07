import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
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
            const Spacer(),
            SwipeToAnswer(onAnswer: _accept, onDecline: _decline),
            const SizedBox(height: 28),
          ]),
        ),
      ),
    );
  }
}

/// WhatsApp-style answer control: one phone handle in the middle of a track.
/// * swipe it **up** to answer (it turns green), **down** to decline (it turns red);
/// * animated arrows and labels above and below say so, all the time;
/// * a plain tap only shakes it and shows the hint, so a phone in a pocket can't answer itself;
/// * screen readers get "Answer" and "Decline" actions.
class SwipeToAnswer extends StatefulWidget {
  const SwipeToAnswer({super.key, required this.onAnswer, required this.onDecline});
  final VoidCallback onAnswer;
  final VoidCallback onDecline;

  @override
  State<SwipeToAnswer> createState() => _SwipeToAnswerState();
}

class _SwipeToAnswerState extends State<SwipeToAnswer> with TickerProviderStateMixin {
  static const _reach = 120.0; // how far the handle travels each way
  static const _trigger = 80.0; // past this (or a quick flick) it counts
  late final _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 1600))..repeat();
  late final _wiggle = AnimationController(vsync: this, duration: const Duration(milliseconds: 1200))..repeat();
  double _from = 0; // where the handle springs back from
  late final AnimationController _back = AnimationController(vsync: this, duration: const Duration(milliseconds: 220))
    ..addListener(() => setState(() => _drag = _from * (1 - Curves.easeOut.transform(_back.value))));
  late final _nudge = AnimationController(vsync: this, duration: const Duration(milliseconds: 700));
  double _drag = 0; // + up (answer), - down (decline)
  bool _done = false;
  bool _hint = false;

  @override
  void dispose() {
    _pulse.dispose();
    _wiggle.dispose();
    _back.dispose();
    _nudge.dispose();
    super.dispose();
  }

  void _finish(bool answer) {
    if (_done) return;
    _done = true;
    HapticFeedback.mediumImpact();
    setState(() => _drag = answer ? _reach : -_reach);
    answer ? widget.onAnswer() : widget.onDecline();
  }

  void _release(DragEndDetails d) {
    if (_done) return;
    final v = d.primaryVelocity ?? 0; // negative = upwards
    if (_drag > _trigger || v < -700) return _finish(true);
    if (_drag < -_trigger || v > 700) return _finish(false);
    _from = _drag;
    _back.forward(from: 0);
  }

  /// A tap doesn't answer: show how instead (a little up-down hop and the hint text).
  void _tapped() {
    HapticFeedback.selectionClick();
    setState(() => _hint = true);
    _nudge.forward(from: 0);
    Future.delayed(const Duration(seconds: 3), () {
      if (mounted) setState(() => _hint = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final up = (_drag / _reach).clamp(0.0, 1.0);
    final down = (-_drag / _reach).clamp(0.0, 1.0);
    final color = Color.lerp(Color.lerp(AppColors.success, const Color(0xFF2E7D5B), .15)!, AppColors.danger, down)!;
    return Semantics(
      label: 'Incoming call. Swipe up to answer, swipe down to decline.',
      customSemanticsActions: {
        const CustomSemanticsAction(label: 'Answer'): () => _finish(true),
        const CustomSemanticsAction(label: 'Decline'): () => _finish(false),
      },
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        _Cue(label: 'Swipe up to answer', color: AppColors.success, up: true, anim: _wiggle, fade: 1 - down, highlight: up),
        const SizedBox(height: 6),
        GestureDetector(
          onTap: _tapped,
          onVerticalDragStart: (_) => _back.stop(),
          onVerticalDragUpdate: (d) {
            if (_done) return;
            final before = _drag;
            setState(() => _drag = (_drag - d.delta.dy).clamp(-_reach, _reach));
            // A tick when crossing the point of no return, like a physical switch.
            if ((before.abs() < _trigger) != (_drag.abs() < _trigger)) HapticFeedback.selectionClick();
          },
          onVerticalDragEnd: _release,
          child: SizedBox(
            width: 170,
            height: 2 * _reach + 90,
            child: AnimatedBuilder(
              animation: Listenable.merge([_pulse, _wiggle, _nudge]),
              builder: (context, _) {
                final w = _wiggle.value;
                final idle = _drag == 0 && !_done;
                // The handset shakes like a ringing phone while nobody touches it.
                final shake = idle && w < .33 ? math.sin(w * 3 * math.pi * 6) * .28 * (1 - w * 3) : 0.0;
                final hop = _nudge.isAnimating ? -22 * math.sin(_nudge.value * math.pi * 2) * (1 - _nudge.value) : 0.0;
                return Stack(alignment: Alignment.center, children: [
                  // The track: shows where the handle can go.
                  Container(
                    width: 74,
                    height: 2 * _reach + 74,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(40),
                      gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [
                        AppColors.success.withValues(alpha: .10 + .25 * up),
                        Colors.white.withValues(alpha: .03),
                        AppColors.danger.withValues(alpha: .10 + .25 * down),
                      ]),
                      border: Border.all(color: Colors.white.withValues(alpha: .07)),
                    ),
                  ),
                  Positioned(top: 18, child: Icon(Icons.call_rounded, size: 20, color: AppColors.success.withValues(alpha: .5 + .5 * up))),
                  Positioned(bottom: 18, child: Icon(Icons.call_end_rounded, size: 20, color: AppColors.danger.withValues(alpha: .5 + .5 * down))),
                  Transform.translate(
                    offset: Offset(0, -_drag + hop),
                    child: Stack(alignment: Alignment.center, children: [
                      if (idle)
                        for (final k in [0.0, .5])
                          Builder(builder: (_) {
                            final t = (_pulse.value + k) % 1;
                            return Container(
                              width: 78 + 60 * t,
                              height: 78 + 60 * t,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(color: color.withValues(alpha: (1 - t) * .5), width: 2),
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
                        child: Transform.rotate(
                          // The handset tips over into "hang up" as it's pulled down.
                          angle: shake + down * math.pi * .75,
                          child: const Icon(Icons.call_rounded, color: Colors.white, size: 36),
                        ),
                      ),
                    ]),
                  ),
                ]);
              },
            ),
          ),
        ),
        const SizedBox(height: 6),
        _Cue(label: 'Swipe down to decline', color: AppColors.danger, up: false, anim: _wiggle, fade: 1 - up, highlight: down),
        AnimatedOpacity(
          opacity: _hint ? 1 : 0,
          duration: const Duration(milliseconds: 200),
          child: const Padding(
            padding: EdgeInsets.only(top: 10),
            child: Text('Swipe the phone, don’t tap it', style: TextStyle(color: AppColors.text, fontWeight: FontWeight.w600)),
          ),
        ),
      ]),
    );
  }
}

/// Moving chevrons and a label: "Swipe up to answer" / "Swipe down to decline".
class _Cue extends StatelessWidget {
  const _Cue({required this.label, required this.color, required this.up, required this.anim, required this.fade, required this.highlight});
  final String label;
  final Color color;
  final bool up;
  final Animation<double> anim;
  final double fade;
  final double highlight;

  @override
  Widget build(BuildContext context) {
    final arrows = AnimatedBuilder(
      animation: anim,
      builder: (_, __) => Column(mainAxisSize: MainAxisSize.min, children: [
        for (var i = 0; i < 3; i++)
          Builder(builder: (_) {
            // A wave running in the swipe direction: each chevron lights up in turn.
            final phase = ((anim.value * 3) - (up ? 2 - i : i)) % 3;
            final a = (1 - (phase - .5).abs() * 1.6).clamp(.15, 1.0);
            return Align(
              heightFactor: .45,
              child: Icon(up ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                  size: 26, color: color.withValues(alpha: a.toDouble())),
            );
          }),
      ]),
    );
    final text = Text(label,
        style: TextStyle(
            color: Color.lerp(AppColors.textDim, color, highlight), fontWeight: FontWeight.w700, fontSize: 13.5, letterSpacing: .2));
    return Opacity(
      opacity: fade.clamp(.25, 1.0),
      child: Column(mainAxisSize: MainAxisSize.min, children: up ? [text, const SizedBox(height: 4), arrows] : [arrows, const SizedBox(height: 4), text]),
    );
  }
}
