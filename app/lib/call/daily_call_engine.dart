import 'dart:async';
import 'dart:convert';

import 'package:daily_flutter/daily_flutter.dart';
import 'package:flutter/widgets.dart';

import 'call_engine.dart';

/// Voice calls over Daily. This is the only file that touches the Daily SDK,
/// so SDK upgrades are contained here.
///
/// Daily is voice-only here: the camera stays off, and the Commit Call bot
/// (user id "commit-ai-bot") is hidden from the participant list.
class DailyCallEngine implements CallEngine {
  static const botUserId = 'commit-ai-bot';

  CallClient? _client;
  StreamSubscription<Event>? _sub;
  final _events = StreamController<CallEngineEvent>.broadcast();
  final Set<String> _humans = {};
  final _localVideo = VideoViewController();
  final _remoteVideo = VideoViewController();
  bool _remoteVideoOn = false;
  bool _front = true;
  final Map<String, VideoViewController> _peerVideo = {};
  List<CallPeer> _peers = const [];

  @override
  List<CallPeer> get peers => _peers;

  @override
  Widget peerView(String id) {
    final c = _peerVideo[id];
    return c == null ? const SizedBox.expand() : VideoView(controller: c, fit: VideoViewFit.cover);
  }

  @override
  bool get remoteVideoOn => _remoteVideoOn;

  @override
  Widget videoView({required bool local}) =>
      VideoView(controller: local ? _localVideo : _remoteVideo, fit: VideoViewFit.cover);

  /// Point the two video views at the current camera tracks (mine and the other person's).
  Future<void> _syncVideo() async {
    final client = _client;
    if (client == null) return;
    try {
      final me = client.participants.local;
      await _localVideo.setTrack(me.isCameraMuted ? null : me.media?.camera.track);
      final humans = client.participants.remote.values.where((p) => p.info.userId != botUserId).toList();
      final other = humans.firstOrNull;
      final on = other != null && !other.isCameraMuted && other.media?.camera.track != null;
      await _remoteVideo.setTrack(on ? other.media!.camera.track : null);
      // Everyone (meetings): one video view per person.
      final peers = <CallPeer>[];
      for (final h in humans) {
        final id = h.id.toString();
        final vid = !h.isCameraMuted && h.media?.camera.track != null;
        final ctl = _peerVideo.putIfAbsent(id, VideoViewController.new);
        await ctl.setTrack(vid ? h.media!.camera.track : null);
        peers.add(CallPeer(id, h.info.username ?? 'Guest', videoOn: vid, muted: h.isMicrophoneMuted));
      }
      for (final gone in _peerVideo.keys.where((k) => !peers.any((p) => p.id == k)).toList()) {
        _peerVideo.remove(gone)?.dispose();
      }
      final changed = on != _remoteVideoOn || peers.length != _peers.length ||
          [for (var i = 0; i < peers.length; i++) peers[i].videoOn != _peers[i].videoOn || peers[i].id != _peers[i].id || peers[i].muted != _peers[i].muted]
              .any((x) => x);
      _remoteVideoOn = on;
      _peers = peers;
      if (changed) _events.add(VideoChanged());
    } catch (_) {
      // A track that just went away; the next update fixes it.
    }
  }

  @override
  Future<void> setCamera(bool on) async {
    await _client?.setInputsEnabled(camera: on);
    await _syncVideo();
  }

  @override
  Future<void> flipCamera() async {
    _front = !_front;
    await _client?.setCameraFacingMode(facingMode: _front ? MediaTrackFacingMode.user : MediaTrackFacingMode.environment);
  }

  @override
  Stream<CallEngineEvent> get events => _events.stream;

  /// How long connecting to the call room may take before we give up and say so,
  /// instead of leaving the user on a call screen that never connects.
  static const joinTimeout = Duration(seconds: 25);

  @override
  Future<void> join({required String roomUrl, required String token, required String userName, bool video = false}) async {
    try {
      final client = _client ??= await CallClient.create().timeout(const Duration(seconds: 10));
      await _sub?.cancel();
      _sub = client.events.listen(_onEvent);
      await client.setUsername(userName).timeout(const Duration(seconds: 5));
      // Microphone on and camera off as part of joining (Daily's documented way), so the mic
      // permission prompt and publishing happen in one step.
      await client
          .join(
            url: Uri.parse(roomUrl),
            token: token,
            clientSettings: ClientSettingsUpdate.set(
              inputs: InputSettingsUpdate.set(
                camera: CameraInputSettingsUpdate.set(isEnabled: BoolUpdate.set(video)),
                microphone: const MicrophoneInputSettingsUpdate.set(isEnabled: BoolUpdate.set(true)),
              ),
            ),
          )
          .timeout(joinTimeout);
      // Whoever was already in the room (the caller, when we're answering) never sends a
      // "participant joined" event, so register them now. Otherwise we'd never notice them leave.
      for (final p in client.participants.remote.values) {
        if (p.info.userId == botUserId) continue;
        if (_humans.add(p.id.toString())) _events.add(RemoteJoined(p.info.username ?? 'Caller'));
      }
      if (video) {
        // Make sure the camera is really on (rooms can start with video off).
        await client.setInputsEnabled(camera: true, microphone: true);
        await _syncVideo();
      } else {
        await _defaultAudioRoute(client); // voice: earpiece like a phone call; video stays on the speaker
      }
    } on TimeoutException {
      _events.add(EngineError('Couldn’t connect the call audio (timed out).'));
      throw const CallConnectException('Couldn’t connect the call audio. Check your connection and try again.');
    } catch (e) {
      _events.add(EngineError('Could not connect the call: $e'));
      throw CallConnectException('Couldn’t connect the call: $e');
    }
  }

  void _onEvent(Event event) {
    event.whenOrNull<void>(
      callStateUpdated: (data) {
        data.whenOrNull(
          joined: (_) => _events.add(EngineJoined()),
          left: () => _events.add(EngineLeft()),
        );
      },
      participantUpdated: (_) => _syncVideo(),
      participantJoined: (p) {
        _syncVideo();
        if (p.info.isLocal || p.info.userId == botUserId) return;
        _humans.add(p.id.toString());
        _events.add(RemoteJoined(p.info.username ?? 'Caller'));
      },
      participantLeft: (p) {
        _syncVideo();
        if (_humans.remove(p.id.toString()) && _humans.isEmpty) _events.add(RemoteLeft());
      },
      appMessageReceived: (data, from) {
        try {
          final decoded = jsonDecode(data);
          if (decoded is Map<String, dynamic>) _events.add(BotMessage(decoded));
        } on FormatException {
          // Not ours.
        }
      },
      error: (message) => _events.add(EngineError(message)),
    );
  }

  /// Start on the earpiece like a normal phone call, unless a headset or Bluetooth is connected.
  Future<void> _defaultAudioRoute(CallClient client) async {
    try {
      final devices = client.availableDevices.microphone;
      bool has(String s) => devices.any((d) => '${d.label} ${d.deviceId}'.toLowerCase().contains(s));
      if (has('bluetooth') || has('headset') || has('wired') || has('usb')) return;
      final earpiece = devices.where((d) => '${d.label} ${d.deviceId}'.toLowerCase().contains('earpiece')).firstOrNull;
      if (earpiece != null) await client.setAudioDevice(deviceId: earpiece.deviceId);
    } catch (_) {
      // Leave Daily's default route.
    }
  }

  @override
  Future<void> leave() async {
    _humans.clear();
    await _client?.leave();
  }

  @override
  Future<void> setMuted(bool muted) async => _client?.setInputsEnabled(microphone: !muted);

  /// On mobile, Daily exposes audio routes (earpiece, speakerphone, bluetooth,
  /// wired) as the available audio devices.
  @override
  Future<void> setSpeaker(bool on) async {
    final client = _client;
    if (client == null) return;
    final devices = client.availableDevices.microphone; // mobile audio routes live here
    final want = devices.where((d) {
      final label = '${d.label} ${d.deviceId}'.toLowerCase();
      return on ? label.contains('speaker') : (label.contains('earpiece') || label.contains('phone') && !label.contains('speaker'));
    }).firstOrNull;
    if (want != null) await client.setAudioDevice(deviceId: want.deviceId);
  }

  bool _disposed = false;

  @override
  void dispose() {
    if (_disposed) return; // a call hung up mid-join can be cleaned up twice
    _disposed = true;
    _localVideo.dispose();
    _remoteVideo.dispose();
    for (final c in _peerVideo.values) {
      c.dispose();
    }
    _peerVideo.clear();
    _sub?.cancel();
    _client?.dispose();
    _client = null;
    _events.close();
  }
}
