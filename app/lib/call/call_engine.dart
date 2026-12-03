import 'dart:async';

import 'package:flutter/widgets.dart';

/// Media layer abstraction. [DailyCallEngine] is the real one; [DemoCallEngine]
/// simulates a client conversation so the whole product can be explored offline.
abstract class CallEngine {
  Stream<CallEngineEvent> get events;
  Future<void> join({required String roomUrl, required String token, required String userName, bool video = false});
  Future<void> leave();
  Future<void> setMuted(bool muted);
  Future<void> setSpeaker(bool on);

  // ---- video calls ----
  Future<void> setCamera(bool on);
  Future<void> flipCamera();

  /// Is the other person's camera on (their video is showing)?
  bool get remoteVideoOn;

  /// The live picture: mine ([local]) or the other person's.
  Widget videoView({required bool local});

  /// Everyone else on the call (a meeting can have several).
  List<CallPeer> get peers;

  /// One person's live picture (see [peers]).
  Widget peerView(String id);

  void dispose();
}

/// The other person turned their camera on or off (or it started showing).
class VideoChanged extends CallEngineEvent {}

/// Someone else on the call.
class CallPeer {
  const CallPeer(this.id, this.name, {this.videoOn = false, this.muted = false});
  final String id;
  final String name;
  final bool videoOn;
  final bool muted;
}

sealed class CallEngineEvent {}

class EngineJoined extends CallEngineEvent {}

class EngineLeft extends CallEngineEvent {}

/// A remote human joined (the client's app, or the dialled GSM/landline leg).
class RemoteJoined extends CallEngineEvent {
  RemoteJoined(this.name);
  final String name;
}

class RemoteLeft extends CallEngineEvent {}

/// App message from the Commit Call bot (commitment hints, captions).
class BotMessage extends CallEngineEvent {
  BotMessage(this.data);
  final Map<String, dynamic> data;
}

class EngineError extends CallEngineEvent {
  EngineError(this.message);
  final String message;
}

/// Joining the call room failed or timed out; [message] is fit to show the user.
class CallConnectException implements Exception {
  const CallConnectException(this.message);
  final String message;
  @override
  String toString() => message;
}
