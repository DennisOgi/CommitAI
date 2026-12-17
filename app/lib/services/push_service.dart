import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_callkit_incoming/entities/entities.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../core/config.dart';
import '../data/backend.dart';
import '../models/models.dart';
import 'reminder_service.dart';

/// Reaching the phone while the app is closed (Firebase Cloud Messaging).
///
/// Incoming calls arrive as data-only pushes from the server:
///   {type: incoming_call, call_id, caller_name, mode, recorded, video, group, device_key}
///   {type: call_ended, call_id, caller_name}   the caller hung up first
/// With the app closed or in the background they raise the native call screen; with the app open
/// they go straight to its own. Everything else (messages, commitments to review, planned calls)
/// is an ordinary notification, shown by Android itself.
class PushService {
  static Backend? _backend;
  static bool _listening = false;

  /// News for the open app: what kind of thing changed ("review_call", "scheduled_call").
  static void Function(String type)? onNews;

  /// Switch push on for the signed-in user. True only when calls really can reach this phone while
  /// the app is closed; otherwise the app keeps checking for calls by itself, as before.
  static Future<bool> start(Backend backend) async {
    if (!AppConfig.pushEnabled || AppConfig.demoMode || kIsWeb || !(Platform.isAndroid || Platform.isIOS)) return false;
    try {
      if (Firebase.apps.isEmpty) await Firebase.initializeApp(); // throws when built without google-services.json
      final fm = FirebaseMessaging.instance;
      FirebaseMessaging.onBackgroundMessage(firebaseBackgroundHandler);
      await fm.requestPermission();
      // No Google Play services (some Huawei phones): no token, so no push.
      final token = await fm.getToken().timeout(const Duration(seconds: 20), onTimeout: () => null);
      if (token == null) return false;
      await backend.registerDevice(_platform, token);
      _backend = backend;
      await ReminderService.instance.createChannels();
      if (!_listening) {
        _listening = true;
        _listen(fm);
      }
      unawaited(_answerAcceptedWhileClosed());
      return true;
    } catch (e) {
      debugPrint('push unavailable: $e');
      return false;
    }
  }

  /// Signing out: this phone must stop ringing for this account.
  static Future<void> stop() async {
    final b = _backend;
    if (b == null) return;
    _backend = null;
    await Future.wait([
      b.registerDevice(_platform, null).catchError((_) {}),
      FirebaseMessaging.instance.deleteToken().catchError((_) {}),
    ]).timeout(const Duration(seconds: 5), onTimeout: () => const []);
  }

  static String get _platform => Platform.isIOS ? 'ios' : 'android';

  static void _listen(FirebaseMessaging fm) {
    fm.onTokenRefresh.listen((t) => _backend?.registerDevice(_platform, t).catchError((_) {}));
    FirebaseMessaging.onMessage.listen((m) {
      final type = m.data['type'];
      if (type == 'incoming_call') {
        _backend?.incoming.add(_toIncoming(m.data));
      } else if (type is String) {
        onNews?.call(type); // chat messages also arrive through the live connection
      }
    });
    // A tapped notification, with the app in the background or opened from it.
    FirebaseMessaging.onMessageOpenedApp.listen(_open);
    fm.getInitialMessage().then((m) {
      if (m != null) _open(m);
    });
    FlutterCallkitIncoming.onEvent.listen((event) async {
      if (event == null) return;
      final body = Map<String, dynamic>.from(event.body as Map);
      switch (event.event) {
        case Event.actionCallAccept:
          await _answer(body);
        case Event.actionCallDecline:
          await tellServer(_extra(body), 'declined');
        default:
          break;
      }
    });
  }

  static Map<String, dynamic> _extra(Map<String, dynamic> body) => Map<String, dynamic>.from((body['extra'] as Map?) ?? const {});

  static final _answered = <String>{};

  /// "Accept" on the native call screen: take the call in the app, without asking again.
  static Future<void> _answer(Map<String, dynamic> body) async {
    final d = _extra(body), id = '${body['id']}';
    if (d['call_id'] == null || !_answered.add(id)) return;
    await FlutterCallkitIncoming.endCall(id).catchError((_) {}); // the app's own call screen takes over
    // Opened by this very tap: the app may still be signing in.
    for (var i = 0; i < 50 && !(_backend?.incoming.hasListener ?? false); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    _backend?.incoming.add(_toIncoming(d, autoAccept: true));
  }

  /// The app was closed when "Accept" was pressed, so nobody was listening yet.
  static Future<void> _answerAcceptedWhileClosed() async {
    try {
      final calls = await FlutterCallkitIncoming.activeCalls();
      for (final c in (calls as List? ?? const [])) {
        final body = Map<String, dynamic>.from(c as Map);
        final accepted = body['isAccepted'] == true || body['accepted'] == true;
        final rang = DateTime.tryParse('${_extra(body)['rang_at']}');
        // Only one just accepted: a leftover from an earlier call must not be dialled into.
        if (accepted && rang != null && DateTime.now().difference(rang) < const Duration(seconds: 90)) {
          await _answer(body);
        } else if (accepted) {
          await FlutterCallkitIncoming.endCall('${body['id']}').catchError((_) {});
        }
      }
    } catch (_) {}
  }

  /// The app itself is now ringing for this call: take down the native alert, without declining.
  static Future<void> takeOver(String callId) async {
    if (_backend == null) return;
    await FlutterCallkitIncoming.hideCallkitIncoming(CallKitParams(id: callId)).catchError((_) {});
  }

  static Future<void> _open(RemoteMessage m) async {
    final d = m.data;
    final payload = switch (d['type']) {
      'chat_message' when d['conversation_id'] != null => 'chat:${d['conversation_id']}|${d['sender_id'] ?? ''}|${d['sender_name'] ?? 'Chat'}',
      'review_call' when d['call_id'] != null => 'review:${d['call_id']}',
      'scheduled_call' when d['id'] != null => 'plan:${d['id']}',
      'appointment' => 'agenda:',
      'billing' => 'billing:',
      _ => null,
    };
    if (payload == null) return;
    // On a cold start the app may still be getting ready: give it a moment.
    for (var i = 0; i < 20 && ReminderService.onTap == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    await Future<void>.delayed(const Duration(milliseconds: 600));
    ReminderService.onTap?.call(payload, null);
  }

  static IncomingCall _toIncoming(Map<String, dynamic> d, {bool autoAccept = false}) => IncomingCall(
        callId: d['call_id'] as String,
        callerName: (d['caller_name'] as String?) ?? 'Caller',
        recorded: d['recorded'] == 'true',
        mode: d['mode'] == 'corporate' ? AppMode.corporate : AppMode.personal,
        roomUrl: d['room_url'] as String?,
        video: d['video'] == 'true' || d['video'] == true,
        group: d['group'] == 'true' || d['group'] == true,
        autoAccept: autoAccept,
      );

  /// Tell the server this phone is "ringing" (so the caller hears it ring), or that the user
  /// "declined". Uses the call's own one-time key: a closed app can't sign in. False: call is over.
  static Future<bool> tellServer(Map<String, dynamic> d, String event) async {
    final key = d['device_key'], id = d['call_id'];
    if (key == null || id == null) return true;
    try {
      final r = await http
          .post(Uri.parse('${AppConfig.apiUrl}/v1/calls/$id/device'),
              headers: {'Content-Type': 'application/json'}, body: jsonEncode({'key': key, 'event': event}))
          .timeout(const Duration(seconds: 10));
      return r.statusCode != 200 || (jsonDecode(r.body) as Map)['ringing'] == true;
    } catch (_) {
      return true; // can't tell: keep ringing
    }
  }
}

bool _backgroundListening = false;

/// Runs while the app is closed or in the background, outside the app itself.
@pragma('vm:entry-point')
Future<void> firebaseBackgroundHandler(RemoteMessage message) async {
  final d = Map<String, dynamic>.from(message.data);
  final id = d['call_id'] as String?;
  if (id == null) return;
  final params = _native(d);
  if (d['type'] == 'call_ended') {
    // Hide first: "endCall" alone on a call still ringing would count as the user declining it.
    await FlutterCallkitIncoming.hideCallkitIncoming(params);
    await FlutterCallkitIncoming.endCall(id);
    await FlutterCallkitIncoming.showMissCallNotification(params);
    return;
  }
  if (d['type'] != 'incoming_call') return;
  // "Ring when the app is closed" switched off in the menu.
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  if (!(prefs.getBool('ring_in_background') ?? true)) return;
  if (!_backgroundListening) {
    _backgroundListening = true;
    // "Decline" on the lock screen, with the app closed: the caller is told straight away.
    FlutterCallkitIncoming.onEvent.listen((e) {
      if (e?.event != Event.actionCallDecline) return;
      final body = Map<String, dynamic>.from(e!.body as Map);
      PushService.tellServer(Map<String, dynamic>.from((body['extra'] as Map?) ?? const {}), 'declined');
    });
  }
  await FlutterCallkitIncoming.showCallkitIncoming(params);
  if (!await PushService.tellServer(d, 'ringing')) {
    await FlutterCallkitIncoming.hideCallkitIncoming(params); // they hung up before it got here
    await FlutterCallkitIncoming.endCall(id);
  }
}

CallKitParams _native(Map<String, dynamic> d) {
  final work = d['mode'] == 'corporate';
  return CallKitParams(
    id: d['call_id'] as String,
    nameCaller: (d['caller_name'] as String?) ?? 'Caller',
    appName: 'Commit Call',
    handle: [
      if (d['group'] == 'true') 'Meeting',
      if (work) 'Work call · recorded' else 'Commit Call',
    ].join(' · '),
    type: d['video'] == 'true' ? 1 : 0,
    duration: 45000,
    textAccept: 'Accept',
    textDecline: 'Decline',
    extra: {...d, 'rang_at': DateTime.now().toIso8601String()},
    missedCallNotification: const NotificationParams(showNotification: true, isShowCallback: false, subtitle: 'Missed call'),
    android: AndroidParams(
      isCustomNotification: true,
      isShowLogo: false,
      isShowFullLockedScreen: true,
      ringtonePath: 'system_ringtone_default',
      backgroundColor: work ? '#4338CA' : '#0F766E',
      actionColor: '#FFFFFF',
      incomingCallNotificationChannelName: 'Incoming calls (app closed)',
      missedCallNotificationChannelName: 'Missed calls',
    ),
    ios: const IOSParams(handleType: 'generic', supportsVideo: false, audioSessionMode: 'voiceChat'),
  );
}
