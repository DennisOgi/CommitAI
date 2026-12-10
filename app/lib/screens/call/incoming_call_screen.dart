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

/// The answer control: a glass track with the phone handle in the middle.
/// * slide the handle **right** to answer (the track fills green), **left** to decline (red);
/// * the ends are labelled "Decline" and "Answer", and soft chevrons drift outwards from the
///   handle so it's obvious it moves;
/// * a plain tap only nudges it and shows the hint, so a phone in a pocket can't answer itself;
/// * screen readers get "Answer" and "Decline" actions.
class SwipeToAnswer extends StatefulWidget {
  const SwipeToAnswer({super.key, required this.onAnswer, required this.onDecline});
  final VoidCallback onAnswer;
  final VoidCallback onDecline;

  @override
  State<SwipeToAnswer> createState() => _SwipeToAnswerState();
}

class _SwipeToAnswerState extends State<SwipeToAnswer> with TickerProviderStateMixin {
  static const _height = 76.0;
  static const _knob = 64.0;
  static const _trigger = .72; // share of the way to an end that counts
  late final _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800))..repeat();
  late final _drift = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400))..repeat();
  late final _nudge = AnimationController(vsync: this, duration: const Duration(milliseconds: 650));
  double _from = 0;
  late final AnimationController _back = AnimationController(vsync: this, duration: const Duration(milliseconds: 260))
    ..addListener(() => setState(() => _pos = _from * (1 - Curves.easeOutBack.transform(_back.value))));
  double _pos = 0; // -1 (decline end) … 0 (middle) … 1 (answer end)
  bool _done = false;
  bool _hint = false;

  @override
  void dispose() {
    _pulse.dispose();
    _drift.dispose();
    _nudge.dispose();
    _back.dispose();
    super.dispose();
  }

  void _finish(bool answer) {
    if (_done) return;
    _done = true;
    HapticFeedback.mediumImpact();
    setState(() => _pos = answer ? 1 : -1);
    answer ? widget.onAnswer() : widget.onDecline();
  }

  void _release(DragEndDetails d) {
    if (_done) return;
    final v = d.primaryVelocity ?? 0;
    if (_pos > _trigger || (v > 900 && _pos > .25)) return _finish(true);
    if (_pos < -_trigger || (v < -900 && _pos < -.25)) return _finish(false);
    _from = _pos;
    _back.forward(from: 0);
  }

  void _tapped() {
    if (_done) return;
    HapticFeedback.selectionClick();
    setState(() => _hint = true);
    _nudge.forward(from: 0);
    Future.delayed(const Duration(seconds: 3), () {
      if (mounted) setState(() => _hint = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Incoming call. Slide right to answer, left to decline.',
      customSemanticsActions: {
        const CustomSemanticsAction(label: 'Answer'): () => _finish(true),
        const CustomSemanticsAction(label: 'Decline'): () => _finish(false),
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: LayoutBuilder(builder: (context, box) {
          final width = math.min(box.maxWidth, 360.0);
          final travel = (width - _knob - 12) / 2; // from the middle to either end
          return Column(mainAxisSize: MainAxisSize.min, children: [
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: Text(
                _hint ? 'Slide the button, don’t tap it' : 'Slide to answer or decline',
                key: ValueKey(_hint),
                style: TextStyle(
                    color: _hint ? AppColors.text : AppColors.textDim, fontWeight: FontWeight.w600, fontSize: 13.5, letterSpacing: .2),
              ),
            ),
            const SizedBox(height: 14),
            GestureDetector(
              onTap: _tapped,
              onHorizontalDragStart: (_) => _back.stop(),
              onHorizontalDragUpdate: (d) {
                if (_done) return;
                final before = _pos;
                setState(() => _pos = (_pos + d.delta.dx / travel).clamp(-1.0, 1.0));
                if ((before.abs() < _trigger) != (_pos.abs() < _trigger)) HapticFeedback.selectionClick();
              },
              onHorizontalDragEnd: _release,
              child: AnimatedBuilder(
                animation: Listenable.merge([_pulse, _drift, _nudge]),
                builder: (context, _) {
                  final answer = _pos.clamp(0.0, 1.0);
                  final decline = (-_pos).clamp(0.0, 1.0);
                  final idle = _pos == 0 && !_done;
                  final hop = _nudge.isAnimating ? math.sin(_nudge.value * math.pi * 3) * 14 * (1 - _nudge.value) : 0.0;
                  final knobColor = Color.lerp(Color.lerp(Colors.white, AppColors.success, answer)!, AppColors.danger, decline)!;
                  final iconColor = answer > .5 || decline > .5 ? Colors.white : AppColors.success;
                  final x = _pos * travel + hop;
                  return SizedBox(
                    width: width,
                    height: _height,
                    child: Stack(alignment: Alignment.center, clipBehavior: Clip.none, children: [
                      // Glass track, tinting toward the side you're heading for.
                      Container(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(_height / 2),
                          color: Color.lerp(Color.lerp(Colors.white.withValues(alpha: .07), AppColors.success.withValues(alpha: .28), answer),
                              AppColors.danger.withValues(alpha: .28), decline),
                          border: Border.all(color: Colors.white.withValues(alpha: .10)),
                        ),
                      ),
                      // The two ends.
                      Positioned(
                        left: 6,
                        child: _End(icon: Icons.call_end_rounded, color: AppColors.danger, lit: decline, fade: 1 - answer),
                      ),
                      Positioned(
                        right: 6,
                        child: _End(icon: Icons.call_rounded, color: AppColors.success, lit: answer, fade: 1 - decline),
                      ),
                      // Chevrons drifting outward from the handle while it's untouched.
                      if (idle) ...[
                        Transform.translate(offset: const Offset(_knob / 2 + 24, 0), child: _Chevrons(t: _drift.value, right: true)),
                        Transform.translate(offset: const Offset(-_knob / 2 - 24, 0), child: _Chevrons(t: _drift.value, right: false)),
                      ],
                      // The handle.
                      Transform.translate(
                        offset: Offset(x, 0),
                        child: Stack(alignment: Alignment.center, children: [
                          if (idle)
                            Builder(builder: (_) {
                              final t = _pulse.value;
                              return Container(
                                width: _knob + 26 * t,
                                height: _knob + 26 * t,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  border: Border.all(color: Colors.white.withValues(alpha: (1 - t) * .35), width: 2),
                                ),
                              );
                            }),
                          Container(
                            width: _knob,
                            height: _knob,
                            decoration: BoxDecoration(
                              color: knobColor,
                              shape: BoxShape.circle,
                              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: .35), blurRadius: 18, offset: const Offset(0, 6))],
                            ),
                            child: Transform.rotate(
                              angle: decline * math.pi * .75, // the handset tips into "hang up"
                              child: Icon(Icons.call_rounded, color: iconColor, size: 30),
                            ),
                          ),
                        ]),
                      ),
                    ]),
                  );
                },
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: width,
              child: const Row(children: [
                SizedBox(width: 8),
                Text('Decline', style: TextStyle(color: AppColors.textDim, fontWeight: FontWeight.w600, fontSize: 13)),
                Spacer(),
                Text('Answer', style: TextStyle(color: AppColors.textDim, fontWeight: FontWeight.w600, fontSize: 13)),
                SizedBox(width: 8),
              ]),
            ),
          ]);
        }),
      ),
    );
  }
}

/// One end of the track: a soft disc that lights up as the handle gets close.
class _End extends StatelessWidget {
  const _End({required this.icon, required this.color, required this.lit, required this.fade});
  final IconData icon;
  final Color color;
  final double lit;
  final double fade;

  @override
  Widget build(BuildContext context) => Opacity(
        opacity: fade.clamp(.2, 1.0),
        child: Container(
          width: 64,
          height: 64,
          decoration: BoxDecoration(shape: BoxShape.circle, color: color.withValues(alpha: .16 + .5 * lit)),
          child: Icon(icon, color: Color.lerp(color, Colors.white, lit), size: 26),
        ),
      );
}

/// Three chevrons lighting up one after another, pointing the way the handle can go.
class _Chevrons extends StatelessWidget {
  const _Chevrons({required this.t, required this.right});
  final double t;
  final bool right;

  @override
  Widget build(BuildContext context) {
    final icons = [
      for (var i = 0; i < 3; i++)
        Builder(builder: (_) {
          final phase = ((t * 3) - i) % 3;
          final a = (1 - (phase - .5).abs() * 1.4).clamp(.12, .9);
          return Align(
            widthFactor: .5,
            child: Icon(right ? Icons.chevron_right_rounded : Icons.chevron_left_rounded,
                size: 22, color: Colors.white.withValues(alpha: a.toDouble())),
          );
        }),
    ];
    return Row(mainAxisSize: MainAxisSize.min, children: right ? icons : icons.reversed.toList());
  }
}
