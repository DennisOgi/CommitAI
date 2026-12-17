import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:permission_handler/permission_handler.dart';

import '../core/config.dart';
import '../data/backend.dart';
import '../data/demo_backend.dart';
import '../models/models.dart';
import 'call_engine.dart';
import 'call_service.dart';
import 'daily_call_engine.dart';
import 'demo_call_engine.dart';

enum CallPhase { idle, connecting, ringing, active, ended }

class Caption {
  Caption(this.speaker, this.text);
  final String speaker;
  final String text;
}

/// One live call at a time. Screens listen to this.
class CallController extends ChangeNotifier {
  CallController(this.backend, this.userName);

  final Backend backend;
  String userName;

  CallPhase phase = CallPhase.idle;
  CallRecord? call;
  String peerName = '';
  String peerDetail = '';
  bool recorded = false;
  String? disclosure;
  bool muted = false;
  bool speaker = false;
  bool outbound = true;

  /// Outgoing call: the other phone is actually ringing (until then the screen says "Calling…").
  bool peerRinging = false;

  /// A meeting (conference call) rather than a one-to-one call.
  bool meeting = false;

  /// Meeting: everyone else has left (or nobody has joined back yet). The meeting waits
  /// [aloneGrace] for someone to (re)join before it ends.
  bool alone = false;
  Timer? _aloneTimer;
  static const aloneGrace = Duration(seconds: 60);

  /// Video call: cameras on; [cameraOn] is mine.
  bool video = false;
  bool cameraOn = false;

  /// The live pictures for the call screen.
  CallEngine? get engine => _engine;
  DateTime? connectedAt;
  String? error;
  final List<LiveHint> hints = [];
  final List<Caption> captions = [];
  final List<String> flagged = []; // moments the employee marked as a promise

  /// Fires once when a recorded call ends, so the UI can open the review.
  final ValueNotifier<String?> reviewReady = ValueNotifier(null);

  CallEngine? _engine;
  StreamSubscription<CallEngineEvent>? _sub;
  Timer? _ticker;
  Timer? _ringWatch;
  static const ringTimeout = Duration(seconds: 60);

  bool get busy => phase != CallPhase.idle && phase != CallPhase.ended;

  /// Each dial / meeting / answer gets a number. Hanging up while the server is still setting the
  /// call up bumps it, so the setup that finishes later knows to stop instead of ringing anyway.
  int _attempt = 0;
  bool _abandoned(int attempt) => attempt != _attempt || phase == CallPhase.ended || phase == CallPhase.idle;

  /// The call was hung up while it was still being set up: end it on the server too, so the
  /// other phone stops ringing.
  Future<void> _abandon(String callId) async {
    try {
      await backend.endCall(callId).timeout(const Duration(seconds: 10));
    } catch (_) {}
  }
  Duration get elapsed => connectedAt == null ? Duration.zero : DateTime.now().difference(connectedAt!);

  Future<bool> _micOk() async {
    if (AppConfig.demoMode) return true;
    final status = await Permission.microphone.request();
    if (!status.isGranted) {
      error = 'Microphone access is needed to make calls.';
      notifyListeners();
      return false;
    }
    return true;
  }

  /// Returns a message when the call couldn't ring (e.g. callee is at work).
  Future<String?> dial({
    required String name,
    String? detail,
    bool pstn = false,
    String? phone,
    String? calleeUserId,
    String? contactId,
    bool isClient = false,
    bool video = false,
    String? scheduledCallId,
  }) async {
    if (busy || !await _micOk()) return error;
    if (video && !await _cameraOk()) return error;
    _reset();
    outbound = true;
    this.video = video;
    cameraOn = video;
    speaker = video; // video calls are held at arm's length: loudspeaker
    peerName = name;
    peerDetail = detail ?? '';
    phase = CallPhase.connecting;
    final attempt = ++_attempt;
    notifyListeners();
    try {
      final start = await backend.startCall(
          pstn: pstn, phone: phone, calleeUserId: calleeUserId, contactId: contactId, displayName: name, video: video && !pstn,
          scheduledCallId: scheduledCallId);
      if (_abandoned(attempt)) {
        if (start.decision == 'ring') await _abandon(start.call.id);
        return null;
      }
      if (start.decision != 'ring') {
        phase = CallPhase.idle;
        notifyListeners();
        return start.message ?? '$name can\'t take calls right now.';
      }
      call = start.call;
      recorded = start.recorded;
      disclosure = start.disclosure;
      phase = CallPhase.ringing;
      unawaited(CallService.calling()); // "Calling…" is audible, then ringback once it really rings
      notifyListeners();
      await _join(start.roomUrl, start.token, scripted: recorded && isClient, attempt: attempt);
      if (_abandoned(attempt)) return null;
      _watchCall(); // "Calling…" until the other phone really rings (then ringback + "Ringing…")
      return null;
    } catch (e) {
      if (_abandoned(attempt)) return null;
      if (e is ApiException && e.status == 0 && call == null) {
        // Never reached the server: nothing to end or report.
        phase = CallPhase.idle;
        notifyListeners();
        return error = "You're offline. Calls need mobile data or Wi-Fi.";
      }
      error = e.toString();
      unawaited(backend.reportProblem('dial', error!, callId: call?.id));
      await hangUp(); // ends it on the server too, so the other phone stops ringing / waiting
      return error;
    }
  }

  Future<void> accept(IncomingCall incoming) async {
    // The call screen is already open when this runs, so every early exit must end the
    // call visibly (with the reason) rather than leave a screen with nothing to hang up.
    if (busy) {
      error = 'You are already on a call.';
      phase = CallPhase.ended;
      notifyListeners();
      return;
    }
    if (!await _micOk()) {
      phase = CallPhase.ended; // _micOk set the error message
      notifyListeners();
      unawaited(backend.declineCall(incoming.callId).catchError((_) {}));
      return;
    }
    // Video call without camera permission: still answer, as voice.
    final withCamera = incoming.video && await _cameraOk(quiet: true);
    _reset();
    outbound = false;
    meeting = incoming.group;
    video = incoming.video;
    cameraOn = withCamera;
    speaker = incoming.video || incoming.group; // video calls and meetings: loudspeaker
    peerName = incoming.callerName.split(' · ').first;
    peerDetail = incoming.callerName.contains(' · ') ? incoming.callerName.split(' · ').last : '';
    phase = CallPhase.connecting;
    final attempt = ++_attempt;
    notifyListeners();
    try {
      final r = await backend.acceptCall(incoming.callId);
      if (_abandoned(attempt)) return _abandon(incoming.callId);
      recorded = r.recorded;
      disclosure = r.disclosure;
      call = (await backend.callDetail(incoming.callId)).call;
      if (_abandoned(attempt)) return _abandon(incoming.callId);
      await _join(r.roomUrl, r.token, scripted: recorded, attempt: attempt);
      if (_abandoned(attempt)) return;
      _watchCall();
    } catch (e) {
      if (_abandoned(attempt)) return _abandon(incoming.callId);
      error = e.toString();
      unawaited(backend.reportProblem('accept', error!, callId: incoming.callId));
      await hangUp();
      if (call == null) unawaited(backend.endCall(incoming.callId).catchError((_) {}));
    }
  }

  /// Start a meeting with up to 5 people on Commit Call.
  Future<String?> startMeeting({required String title, required List<String> userIds, bool video = false, String? scheduledCallId}) async {
    if (busy || !await _micOk()) return error;
    if (video && !await _cameraOk()) return error;
    _reset();
    outbound = true;
    meeting = true;
    this.video = video;
    cameraOn = video;
    speaker = true; // a meeting is a speakerphone affair
    peerName = title;
    peerDetail = '${userIds.length} invited';
    phase = CallPhase.connecting;
    final attempt = ++_attempt;
    notifyListeners();
    try {
      final start = await backend.startMeeting(userIds, video: video, scheduledCallId: scheduledCallId);
      if (_abandoned(attempt)) {
        await _abandon(start.call.id);
        return null;
      }
      call = start.call;
      recorded = start.recorded; // commitments are found in meetings too (each person reviews their own)
      disclosure = start.disclosure;
      phase = CallPhase.ringing;
      unawaited(CallService.calling()); // "Calling…" is audible, then ringback once it really rings
      notifyListeners();
      await _join(start.roomUrl, start.token, scripted: false, attempt: attempt);
      if (_abandoned(attempt)) return null;
      _watchCall();
      return null;
    } catch (e) {
      if (_abandoned(attempt)) return null;
      error = e.toString();
      unawaited(backend.reportProblem('meeting', error!, callId: call?.id));
      await hangUp();
      return error;
    }
  }

  Future<void> decline(IncomingCall incoming) => backend.declineCall(incoming.callId);

  Future<void> _join(String roomUrl, String token, {required bool scripted, required int attempt}) async {
    final b = backend;
    final engine = _engine = b is DemoBackend
        ? DemoCallEngine(backend: b, callId: call!.id, peerName: peerName, scripted: scripted)
        : DailyCallEngine();
    _sub = engine.events.listen(_onEngine);
    unawaited(CallService.start(peerName));
    await engine.join(roomUrl: roomUrl, token: token, userName: userName, video: cameraOn);
    if (_abandoned(attempt)) {
      // Hung up while joining: a leave sent mid-join can be lost, so leave again now.
      try {
        await engine.leave().timeout(const Duration(seconds: 5));
      } catch (_) {}
      engine.dispose();
      return;
    }
    if (speaker) unawaited(engine.setSpeaker(true)); // match the sound to what the screen shows
    if (!outbound) _connected();
  }

  /// Watches the call on the server for as long as it lasts:
  /// * while an outbound call rings: give up after [ringTimeout], and stop if the other side
  ///   declined or the call was missed;
  /// * once connected: if the other side hung up (the server marks the call completed), end it
  ///   here too, even if the audio connection didn't tell us.
  void _watchCall() {
    if (backend is DemoBackend) return;
    final started = DateTime.now();
    _ringWatch?.cancel();
    var checking = false;
    _ringWatch = Timer.periodic(const Duration(milliseconds: 1500), (t) async {
      final c = call;
      if (checking) return;
      if (c == null || phase == CallPhase.ended || phase == CallPhase.idle) {
        t.cancel();
        return;
      }
      if (phase == CallPhase.ringing && DateTime.now().difference(started) > ringTimeout) {
        t.cancel();
        error = 'No answer.';
        await hangUp();
        return;
      }
      // Once connected, every few seconds is enough.
      if (phase == CallPhase.active && t.tick % 3 != 0) return;
      checking = true;
      try {
        final d = await backend.callDetail(c.id);
        final status = d.call.status;
        if (phase == CallPhase.ringing && d.peerRinging && !peerRinging) {
          peerRinging = true;
          unawaited(CallService.ringback());
          notifyListeners();
        }
        if (status == 'ringing' || status == 'active') return;
        if (phase == CallPhase.ended || phase == CallPhase.idle) return;
        t.cancel();
        if (phase == CallPhase.ringing || phase == CallPhase.connecting) {
          error = status == 'rejected'
              ? (meeting ? 'Nobody joined the meeting.' : '$peerName declined the call.')
              : 'No answer.';
        }
        await hangUp(); // the other side ended it
      } catch (_) {
        // Transient network errors shouldn't drop the call.
      } finally {
        checking = false;
      }
    });
  }

  void _connected() {
    unawaited(CallService.stopRingback());
    if (phase == CallPhase.active) return;
    phase = CallPhase.active;
    connectedAt = DateTime.now();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => notifyListeners());
    notifyListeners();
  }

  void _onEngine(CallEngineEvent e) {
    switch (e) {
      case RemoteJoined():
        _aloneTimer?.cancel();
        if (alone) {
          alone = false;
          notifyListeners();
        }
        _connected();
      case RemoteLeft():
        if (meeting && phase == CallPhase.active) {
          // Others may still be ringing, or come back: don't end the meeting straight away.
          alone = true;
          notifyListeners();
          _aloneTimer?.cancel();
          _aloneTimer = Timer(aloneGrace, () {
            if (alone && busy) hangUp();
          });
        } else {
          hangUp();
        }
      case BotMessage(:final data):
        if (data['type'] == 'commitment_detected') {
          hints.insert(0, LiveHint.fromJson(data));
          HapticFeedback.lightImpact();
        } else if (data['type'] == 'caption') {
          captions.add(Caption(data['speaker'] ?? 'unknown', data['text'] ?? ''));
          if (captions.length > 60) captions.removeAt(0);
        }
        notifyListeners();
      case EngineError(:final message):
        error = message;
        notifyListeners();
      case EngineLeft():
        // We were dropped from the room (network loss, room expired) without hanging up.
        if (phase == CallPhase.active || phase == CallPhase.ringing) {
          error = 'Call disconnected.';
          hangUp();
        }
      case EngineJoined():
        break;
      case VideoChanged():
        notifyListeners();
    }
  }

  Future<void> toggleMute() async {
    muted = !muted;
    notifyListeners();
    await _engine?.setMuted(muted);
  }

  Future<bool> _cameraOk({bool quiet = false}) async {
    if (AppConfig.demoMode) return true;
    final status = await Permission.camera.request();
    if (!status.isGranted && !quiet) {
      error = 'Camera access is needed for video calls.';
      notifyListeners();
    }
    return status.isGranted;
  }

  Future<void> toggleCamera() async {
    if (!cameraOn && !await _cameraOk()) return;
    cameraOn = !cameraOn;
    notifyListeners();
    await _engine?.setCamera(cameraOn);
  }

  Future<void> flipCamera() async => _engine?.flipCamera();

  Future<void> toggleSpeaker() async {
    speaker = !speaker;
    notifyListeners();
    await _engine?.setSpeaker(speaker);
  }

  /// "That was a promise" — the employee marks a moment the AI might miss.
  void flagMoment() {
    flagged.add('Commitment at ${elapsed.inMinutes}:${(elapsed.inSeconds % 60).toString().padLeft(2, '0')}');
    HapticFeedback.mediumImpact();
    notifyListeners();
    // Tell the server so extraction looks hardest at this moment (best effort).
    final c = call;
    if (c != null && recorded) unawaited(backend.flagMoment(c.id, elapsed.inMilliseconds).catchError((_) {}));
  }

  /// Ends the call. Always closes the call screen, whatever state the call got stuck in.
  Future<void> hangUp() async {
    if (phase == CallPhase.ended) return;
    _attempt++; // anything still setting this call up stops when it finishes
    final c = call;
    final wasRecorded = recorded;
    final wasConnected = connectedAt != null;
    // Decide the review before telling the UI, so the call screen can open it straight away
    // (the review screen itself waits for the transcript to be processed).
    if (c != null && wasRecorded && wasConnected) reviewReady.value = c.id;
    phase = CallPhase.ended;
    _ticker?.cancel();
    _ringWatch?.cancel();
    _aloneTimer?.cancel();
    alone = false;
    notifyListeners();
    unawaited(CallService.stop());
    if (c != null) {
      // Tell the server first, so the other phone hangs up even if leaving the room is slow.
      try {
        await backend.endCall(c.id).timeout(const Duration(seconds: 10));
        if (wasRecorded && wasConnected && backend is DemoBackend) {
          unawaited(backend.simulateExtraction(c.id)); // demo stands in for the bot
        }
      } catch (_) {
        // Best effort; the server also ends the call when the room empties.
      }
    }
    final engine = _engine;
    _engine = null;
    try {
      await engine?.leave().timeout(const Duration(seconds: 5));
    } catch (_) {
      // A slow or failed leave must not keep the user on the call screen.
    }
    engine?.dispose();
    await _sub?.cancel();
  }

  void dismiss() {
    _reset();
    phase = CallPhase.idle;
    notifyListeners();
  }

  void _reset() {
    meeting = false;
    alone = false;
    _aloneTimer?.cancel();
    video = false;
    cameraOn = false;
    peerRinging = false;
    call = null;
    error = null;
    muted = false;
    speaker = false;
    connectedAt = null;
    recorded = false;
    disclosure = null;
    hints.clear();
    captions.clear();
    flagged.clear();
    _ticker?.cancel();
  }

  @override
  void dispose() {
    _aloneTimer?.cancel();
    unawaited(CallService.stop());
    _ticker?.cancel();
    _ringWatch?.cancel();
    _sub?.cancel();
    _engine?.dispose();
    super.dispose();
  }
}
