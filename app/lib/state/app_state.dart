import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';
import 'package:permission_handler/permission_handler.dart' as perm;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' as sb;

import '../agenda/agenda.dart';
import '../call/call_controller.dart';
import '../call/call_service.dart';
import '../chat/chat_service.dart';
import '../core/config.dart';
import '../core/theme.dart';
import '../data/api_backend.dart';
import '../data/backend.dart';
import '../data/demo_backend.dart';
import '../models/models.dart';
import '../services/contact_sync.dart';
import '../services/phone_link.dart';
import '../services/push_service.dart';
import '../services/reminder_service.dart';

enum AuthStatus { loading, signedOut, offline, onboarding, ready }

/// Result of a sign-in / sign-up attempt: an error to show, or a neutral notice.
class AuthNotice {
  const AuthNotice(this.text, {this.isError = true});
  final String text;
  final bool isError;
}

/// Turns auth / network failures into sentences people can act on.
String friendlyAuthError(Object e) {
  // Our own server's errors already carry a precise, readable message (including
  // "Can't reach the Commit Call server" when it's down), so don't second-guess them.
  if (e is ApiException) return e.message;
  final raw = e is sb.AuthException ? e.message : e.toString();
  final m = raw.toLowerCase();
  if (m.contains('invalid login credentials')) return 'That email and password don’t match. Check them and try again.';
  if (m.contains('already registered') || m.contains('already been registered')) {
    return 'An account with this email already exists. Sign in instead, or reset your password.';
  }
  if (m.contains('email not confirmed')) return 'Confirm your email first. We sent you a link.';
  if (m.contains('password should be') || m.contains('weak password')) return 'Choose a stronger password: at least 8 characters.';
  if (m.contains('rate limit') || m.contains('too many')) return 'Too many attempts. Wait a minute and try again.';
  if (m.contains('socket') || m.contains('failed host lookup') || m.contains('connection') || m.contains('network')) {
    return 'You seem to be offline. Check your connection and try again.';
  }
  return 'Something went wrong. Please try again.';
}

sealed class ModeSwitchResult {}

class NeedsCorporateLogin extends ModeSwitchResult {}

class Switched extends ModeSwitchResult {
  Switched(this.held);
  final List<HeldCall> held;
}

class SwitchFailed extends ModeSwitchResult {
  SwitchFailed(this.message);
  final String message;
}

class AppState extends ChangeNotifier {
  AuthStatus status = AuthStatus.loading;
  Backend? backend;
  Session? session;
  CallController? calls;

  /// Chat (needs a real account; not in the demo).
  ChatService? chat;
  bool switching = false;

  /// Set by onboarding when the user chose "Enter my corporate ID": the home screen
  /// opens the corporate sign-in once it appears.
  bool pendingWorkSetup = false;

  /// Bumped whenever data may have changed (mode switch, call ended, review saved).
  int dataVersion = 0;

  /// A short message for the home screen to show (e.g. "2 commitments found in your chat").
  final ValueNotifier<String?> notice = ValueNotifier(null);

  /// Look for commitments in a chat's new messages (called when leaving a chat, or from its menu).
  /// What's found waits in Commitments for review. Null when the scan couldn't run (offline).
  Future<List<Commitment>?> scanChat(String conversationId, {String? withName, bool announce = true}) async {
    final b = backend;
    if (b == null || b is DemoBackend) return const [];
    try {
      final found = await b.scanChat(conversationId);
      if (found.isNotEmpty) {
        refresh();
        if (announce) notice.value = foundMessage(found, withName: withName);
      }
      return found;
    } catch (_) {
      return null; // offline: the next scan picks these messages up
    }
  }

  /// "2 commitments found in your chat with Chidi…", saying where to review them: a chat with
  /// someone outside the company is kept private, so in Work mode it's under Personal.
  String foundMessage(List<Commitment> found, {String? withName}) {
    final n = found.length;
    final private = found.where((c) => c.membershipId == null).length;
    final where = corporate && private == n
        ? 'Switch to Personal to review ${n == 1 ? 'it' : 'them'} (private to you).'
        : corporate && private > 0
            ? 'Review them in Commitments; $private private one${private == 1 ? ' is' : 's are'} under Personal.'
            : 'Review ${n == 1 ? 'it' : 'them'} in Commitments.';
    return '$n commitment${n == 1 ? '' : 's'} found in your chat${withName == null ? '' : ' with $withName'}. $where';
  }

  /// Latest incoming call waiting for an answer.
  final ValueNotifier<IncomingCall?> incoming = ValueNotifier(null);

  /// A tab the home screen should show now (by its label), e.g. after a notification was tapped.
  final ValueNotifier<String?> openTab = ValueNotifier(null);

  String? _corpSession;
  StreamSubscription<IncomingCall>? _incomingSub;
  SharedPreferences? _prefs;
  Timer? _ringPoll;
  final Set<String> _seenRings = {};

  /// The corporate session is a bearer credential, so it lives in the
  /// platform keystore (Keychain / Android Keystore), not SharedPreferences.
  static const _secure = FlutterSecureStorage();
  static const _corpKey = 'corp_session';

  Future<String?> _readCorp() async {
    try {
      return await _secure.read(key: _corpKey);
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeCorp(String? value) async {
    try {
      if (value == null) {
        await _secure.delete(key: _corpKey);
      } else {
        await _secure.write(key: _corpKey, value: value);
      }
    } catch (_) {
      // Keystore unavailable: the session then only lives in memory.
    }
  }

  AppMode get mode => session?.mode ?? AppMode.personal;
  bool get corporate => mode == AppMode.corporate;

  /// Signed out and during onboarding the app wears the brand colour (saffron, as in the icon);
  /// once in, it follows the mode.
  ModePalette get palette => status != AuthStatus.ready || corporate ? ModePalette.corporate : ModePalette.personal;
  bool get isManager => corporate && (session?.membership?.isManager ?? false);
  bool get isDemo => backend is DemoBackend;
  String get firstName => (session?.profile.fullName ?? '').split(' ').first;

  Future<void> boot() async {
    _prefs = await SharedPreferences.getInstance();
    // One-time migration from the old plain-text location.
    if (_prefs!.getString('corp_session') case final legacy?) {
      await _writeCorp(legacy);
      await _prefs!.remove('corp_session');
    }
    _corpSession = await _readCorp();
    try {
      if (AppConfig.demoMode) {
        final persona = _prefs!.getString('demo_persona');
        if (persona != null) return await startDemo(persona);
      } else if (AppConfig.supabaseEnabled && sb.Supabase.instance.client.auth.currentSession != null) {
        try {
          return await _attach(_supabaseBackend());
        } on ApiException catch (e) {
          if (e.status != 401) rethrow;
          await sb.Supabase.instance.client.auth.refreshSession();
          return await _attach(_supabaseBackend());
        }
      } else if (_prefs!.getString('dev_user') case final dev?) {
        return await startDev(dev);
      }
    } on ApiException catch (e) {
      if (e.status == 0 || e.status >= 500) {
        // Signed in, but the server is unreachable: don't throw the user out.
        status = AuthStatus.offline;
        notifyListeners();
        return;
      }
      // 401 / 404: the session is no longer valid.
      if (AppConfig.supabaseEnabled) await sb.Supabase.instance.client.auth.signOut().catchError((_) {});
    } catch (_) {
      // Fall through to sign-in.
    }
    status = AuthStatus.signedOut;
    notifyListeners();
  }

  /// From the offline screen.
  Future<void> retryBoot() async {
    status = AuthStatus.loading;
    notifyListeners();
    await boot();
  }

  ApiBackend _supabaseBackend() => _apiBackend(() async {
        final auth = sb.Supabase.instance.client.auth;
        var s = auth.currentSession;
        // The access token lasts an hour; after a night away it has expired. Renew it before
        // use instead of sending a stale one (which the server refuses).
        if (s != null && (s.isExpired || (s.expiresAt != null && DateTime.fromMillisecondsSinceEpoch(s.expiresAt! * 1000).difference(DateTime.now()).inSeconds < 60))) {
          try {
            // Offline, the sign-in library keeps retrying for a while: don't hold every request up.
            s = (await auth.refreshSession().timeout(const Duration(seconds: 5))).session ?? s;
          } catch (_) {
            // Offline: try with what we have; the server answer decides.
          }
        }
        return s?.accessToken ?? '';
      });

  ApiBackend _apiBackend(Future<String> Function() token) => ApiBackend(AppConfig.apiUrl, token);

  Future<void> startDemo(String persona) async {
    await _prefs?.setString('demo_persona', persona);
    await _attach(DemoBackend(persona: persona));
  }

  /// Local development against a DEV_AUTH server: "Bearer dev:<user id>".
  Future<void> startDev(String userId) async {
    await _prefs?.setString('dev_user', userId);
    await _attach(_apiBackend(() async => 'dev:$userId'));
  }

  Future<AuthNotice?> signInWithEmail(String email, String password) async {
    try {
      await sb.Supabase.instance.client.auth.signInWithPassword(email: email, password: password);
      await _attach(_supabaseBackend());
      return null;
    } catch (e) {
      return AuthNotice(friendlyAuthError(e));
    }
  }

  /// Signs the user straight in when the project doesn't require email confirmation;
  /// otherwise returns a notice asking them to confirm.
  Future<AuthNotice?> signUpWithEmail(String name, String email, String password, {String phone = ''}) async {
    try {
      final r = await sb.Supabase.instance.client.auth
          .signUp(email: email, password: password, data: {'full_name': name, if (phone.isNotEmpty) 'phone': phone});
      if (r.session == null) return AuthNotice('Check your inbox to confirm $email, then sign in.', isError: false);
      final b = _supabaseBackend();
      if (phone.isNotEmpty) {
        // Saved before the app opens, so friends who have this number see the new account.
        try {
          await b.setMyPhone(phone);
        } on ApiException catch (e) {
          phoneProblem = e.message; // shown on the home screen; the account itself is fine
        }
      }
      await _attach(b);
      return null;
    } catch (e) {
      return AuthNotice(friendlyAuthError(e));
    }
  }

  Future<AuthNotice> sendPasswordReset(String email) async {
    try {
      await sb.Supabase.instance.client.auth.resetPasswordForEmail(email);
      return AuthNotice('If an account exists for $email, a reset link is on its way.', isError: false);
    } catch (e) {
      return AuthNotice(friendlyAuthError(e));
    }
  }

  String? get _userId => session?.profile.id;
  bool get _onboarded => _prefs?.getBool('onboarded:$_userId') ?? false;

  /// First run for this account is done (or skipped).
  Future<void> completeOnboarding() async {
    await _prefs?.setBool('onboarded:$_userId', true);
    status = AuthStatus.ready;
    notifyListeners();
  }

  Future<void> _attach(Backend b) async {
    backend = b;
    final uid = AppConfig.supabaseEnabled ? sb.Supabase.instance.client.auth.currentUser?.id : null;
    Session? saved;
    if (uid != null && b is! DemoBackend) {
      b.cacheScope(uid, 'me');
      saved = await b.cachedOnly((x) => x.me());
    }
    if (saved != null) {
      session = saved;
      // Refresh quietly; a revoked login still signs out.
      unawaited(() async {
        try {
          b.cacheScope(uid!, 'me');
          final fresh = await b.me();
          if (backend == b) {
            session = fresh;
            notifyListeners();
          }
        } on ApiException catch (e) {
          if (e.status == 401 && backend == b) await signOut();
        } catch (_) {}
      }());
    } else {
      try {
        // A bad connection ("connected" but no internet) can take long to fail: don't keep the
        // user on the splash screen for it.
        session = await b.me().timeout(const Duration(seconds: 8),
            onTimeout: () => throw ApiException(0, offlineMessage));
      } on ApiException catch (e) {
        // No connection and nothing saved yet (e.g. first open after an update): open anyway
        // from the sign-in itself, like a messaging app, and fill in the rest once online.
        final fallback = e.status == 0 || e.status >= 500 ? _offlineSession() : null;
        if (fallback == null) rethrow;
        b.online.value = false; // shows the "Waiting for network" banner and starts checking
        session = fallback;
      }
    }
    _watchConnection(b);
    calls?.dispose();
    calls = CallController(b, session!.profile.fullName);
    chat?.dispose();
    chat = null;
    if (b is! DemoBackend && AppConfig.supabaseEnabled && sb.Supabase.instance.client.auth.currentSession != null) {
      final c = ChatService(session!.profile.id, onIncoming: (summary, m) {
        if (_pushCovers) return; // Android shows the pushed one
        unawaited(ReminderService.instance
            .showMessage(conversationId: summary.id, otherId: summary.otherId, from: summary.otherName, text: m.body));
      }, onSent: (conv, id) => unawaited(b.notifyChat(conv, id).catchError((_) {})));
      chat = c;
      unawaited(c.start());
    }
    await _incomingSub?.cancel();
    _incomingSub = b.incoming.stream.listen(_onIncomingCall);
    _startRingPolling(b);
    unawaited(_startStandby(b));
    unawaited(syncReminders());
    contactsSynced = b is! DemoBackend && await ContactSync.hasSynced(session!.profile.id);
    status = b is DemoBackend || _onboarded ? AuthStatus.ready : AuthStatus.onboarding;
    notifyListeners();
    unawaited(syncContacts()); // daily refresh: new contacts, and people who joined since
    _reviewTimer?.cancel();
    _reviewTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      checkNewReviews();
      syncPlannedCalls();
      syncAppointments();
    });
    unawaited(Future<void>.delayed(const Duration(seconds: 3), syncAppointments));
    unawaited(Future<void>.delayed(const Duration(seconds: 8), syncBusy));
    unawaited(Future<void>.delayed(const Duration(seconds: 5), checkNewReviews));
    unawaited(Future<void>.delayed(const Duration(seconds: 2), syncPlannedCalls));
  }

  /// False while the server can't be reached: the app keeps working from saved data.
  bool get online => backend?.online.value ?? true;
  VoidCallback? _onlineListener;
  Backend? _watched;

  void _watchConnection(Backend b) {
    if (_onlineListener != null) _watched?.online.removeListener(_onlineListener!);
    var was = b.online.value;
    _watched = b;
    _onlineListener = () {
      final now = b.online.value;
      if (now == was || backend != b) return;
      was = now;
      notifyListeners();
      if (now) {
        _probe?.cancel();
        unawaited(_backOnline(b));
      } else {
        _startProbe(b);
      }
    };
    b.online.addListener(_onlineListener!);
    if (!b.online.value) _startProbe(b);
  }

  Timer? _probe;

  /// While offline, check now and then whether the server is back (the answer flips `online`).
  void _startProbe(Backend b) {
    _probe?.cancel();
    _probe = Timer.periodic(const Duration(seconds: 10), (t) async {
      if (backend != b || b.online.value) return t.cancel();
      try {
        await b.me();
      } catch (_) {}
    });
  }

  /// Connection is back: bring the profile and every screen up to date.
  Future<void> _backOnline(Backend b) async {
    try {
      final uid = session?.profile.id;
      if (uid != null) b.cacheScope(uid, mode.name);
      final fresh = await b.me();
      if (backend != b) return;
      session = fresh;
    } on ApiException catch (e) {
      if (e.status == 401 && backend == b) return signOut();
    } catch (_) {}
    refresh();
    unawaited(chat?.refreshChats());
  }

  /// A session built from the phone's own sign-in, for opening with no connection and nothing
  /// saved. Null when there is no signed-in account to build it from.
  Session? _offlineSession() {
    if (!AppConfig.supabaseEnabled) return null;
    final user = sb.Supabase.instance.client.auth.currentUser;
    if (user == null) return null;
    final meta = user.userMetadata ?? const {};
    final name = (meta['full_name'] as String?)?.trim();
    return Session(
      profile: Profile(id: user.id, fullName: name == null || name.isEmpty ? (user.email ?? '').split('@').first : name),
      mode: AppMode.personal,
    );
  }

  Timer? _ringWatch;
  Timer? _reviewTimer;

  /// Calls planned with me, both ways ("I'll call you tomorrow at 2", approved).
  final plannedCalls = ValueNotifier<List<PlannedCall>>(const []);

  /// Calls booked on my calendar, or that I asked for (Calendly-style).
  final appointments = ValueNotifier<List<Appointment>>(const []);

  Future<void> syncAppointments() async {
    final b = backend;
    if (b == null || b is DemoBackend) return;
    try {
      appointments.value = await b.appointments();
    } catch (_) {}
  }

  DateTime? _busySynced;

  /// Times my phone's calendar already has are not offered to people booking me. Only start and
  /// end are sent, never titles. At most once an hour unless [force].
  Future<void> syncBusy({bool force = false}) async {
    final b = backend;
    if (b == null || b is DemoBackend || !CalendarService.supported) return;
    if (!force && _busySynced != null && DateTime.now().difference(_busySynced!) < const Duration(hours: 1)) return;
    try {
      if (!await CalendarService.permitted()) return;
      final now = DateTime.now();
      final events = await CalendarService.events(now, now.add(const Duration(days: 60)));
      await b.saveBusy([for (final e in events) if (!e.allDay && e.end.isAfter(now)) (e.begin, e.end)]);
      _busySynced = now;
    } catch (_) {}
  }

  Future<PlannedCall> planCall(String commitmentId, DateTime at, {bool video = false}) async {
    final p = await backend!.planCall(commitmentId, at, video: video);
    refresh(); // also sets the alarm
    unawaited(syncReminders()); // its own "due soon" reminders give way to the call
    return p;
  }

  Future<PlannedCall> changePlannedCall(String id, Map<String, dynamic> change) async {
    if (change['response'] == 'accepted') _answeredHere.add(id);
    final p = await backend!.changePlannedCall(id, change);
    refresh();
    unawaited(syncReminders());
    return p;
  }

  /// Bring planned calls up to date: the alarms on this phone, the list on screen, and a
  /// notification for anything new from the other side (asked once per change).
  Future<void> syncPlannedCalls({bool announce = true}) async {
    final b = backend, uid = session?.profile.id;
    if (b == null || uid == null || b is DemoBackend || _pushCovers) return;
    try {
      final all = await b.plannedCalls();
      if (backend != b) return;
      plannedCalls.value = all;
      await ReminderService.instance.syncPlanned(all);
      final key = 'announced_plans:$uid';
      final seen = _prefs?.getStringList(key) ?? const <String>[];
      final fresh = <String>[];
      for (final p in all) {
        final tag = '${p.id}:${p.status}:${p.response}:${(p.suggestedAt ?? p.at).millisecondsSinceEpoch}';
        if (seen.contains(tag)) continue;
        // Mine: only what they answered. Theirs: a new call, a new time or a cancellation.
        final tell = p.outgoing ? p.response != 'pending' : !p.active || p.response == 'pending' || p.response == 'accepted';
        fresh.add(tag);
        // Accepting it here isn't news, only a time that moved afterwards is.
        final mineAlready = !p.outgoing && p.active && p.response == 'accepted' && _answeredHere.remove(p.id);
        if (announce && tell && !mineAlready && (!p.active || p.at.isAfter(DateTime.now()))) await ReminderService.instance.showPlanned(p);
      }
      if (fresh.isNotEmpty) {
        final keep = [...seen, ...fresh];
        await _prefs?.setStringList(key, keep.length > 300 ? keep.sublist(keep.length - 300) : keep);
      }
    } catch (_) {
      // Offline: the alarms already set still ring.
    }
  }

  final _answeredHere = <String>{};

  /// Tell the user when commitments from a call, meeting or chat are waiting for them
  /// (without push this is how they find out). Each one is announced once.
  Future<void> checkNewReviews({bool announce = true}) async {
    final b = backend, uid = session?.profile.id;
    if (b == null || uid == null || b is DemoBackend || _pushCovers) return;
    try {
      final waiting = await b.commitments(status: 'pending_review');
      final key = 'announced_reviews:$uid';
      final seen = (_prefs?.getStringList(key) ?? const <String>[]).toSet();
      final fresh = waiting.where((c) => !seen.contains(c.id) && c.callId != null).toList();
      if (fresh.isEmpty) return;
      final byCall = <String, List<Commitment>>{};
      for (final c in fresh) {
        byCall.putIfAbsent(c.callId!, () => []).add(c);
      }
      for (final e in byCall.entries) {
        final what = e.value.first.source == 'meeting'
            ? 'meeting'
            : e.value.first.source == 'chat'
                ? 'chat'
                : 'call';
        if (announce) await ReminderService.instance.showReview(callId: e.key, count: e.value.length, what: what);
      }
      final all = {...seen, ...fresh.map((c) => c.id)}.toList();
      await _prefs?.setStringList(key, all.length > 500 ? all.sublist(all.length - 500) : all);
      dataVersion++;
      notifyListeners();
    } catch (_) {
      // Offline: try again next minute.
    }
  }

  /// A call is ringing for us. Ring the phone *now*, from here: the incoming-call screen isn't
  /// drawn while the app is in the background, so ringing can't wait for it.
  void _onIncomingCall(IncomingCall call) {
    if (call.autoAccept) {
      _seenRings.add(call.callId);
      _ringWatch?.cancel();
      unawaited(CallService.stopRing());
      incoming.value = call; // connects straight away, without ringing again
      return;
    }
    // The same call can arrive twice: pushed, and found by the app's own check.
    if (backend is! DemoBackend && !_seenRings.add(call.callId)) return;
    incoming.value = call;
    if (backend is DemoBackend) return;
    if (pushReady) unawaited(PushService.takeOver(call.callId));
    unawaited(CallService.ring(call.callerName.split(' · ').first, work: call.mode == AppMode.corporate));
    _ringWatch?.cancel();
    final b = backend!, started = DateTime.now();
    _ringWatch = Timer.periodic(const Duration(seconds: 2), (t) async {
      // Stop ringing once it's answered, declined, given up on, or after 45 seconds.
      if ((calls?.busy ?? false) || DateTime.now().difference(started) > const Duration(seconds: 45)) {
        t.cancel();
        await CallService.stopRing();
        return;
      }
      try {
        if ((await b.callDetail(call.callId)).call.status != 'ringing') {
          t.cancel();
          await CallService.stopRing();
        }
      } catch (_) {}
    });
  }

  /// Calls and news reach this phone by push, even with the app closed. False until Firebase is
  /// set up on the server and this phone has registered: the app then checks by itself, as before.
  bool pushReady = false;

  bool get _inBackground => switch (WidgetsBinding.instance.lifecycleState) {
        null || AppLifecycleState.resumed || AppLifecycleState.inactive => false,
        _ => true,
      };

  /// Push is doing the work right now (so the app must not ring or notify a second time).
  bool get _pushCovers => pushReady && _inBackground;

  Future<void> startPush() async {
    final b = backend;
    if (b == null || b is DemoBackend) return;
    final ok = session?.push == true && await PushService.start(b);
    if (backend != b || ok == pushReady) return;
    pushReady = ok;
    if (ok) {
      await CallService.standby(false); // no more permanent "Ready for calls" notification
      await _askBattery();
    } else {
      await _startStandby(b);
    }
  }

  /// Back on screen: catch up quietly, as the notifications were already shown by push.
  void resumed() {
    if (!pushReady) return;
    unawaited(checkNewReviews(announce: false));
    unawaited(syncPlannedCalls(announce: false));
  }

  /// Reminders that ring also say what they're about, out loud. On by default.
  bool get speakReminders => _prefs?.getBool('speak_reminders') ?? true;

  Future<void> setSpeakReminders(bool on) async {
    await _prefs?.setBool('speak_reminders', on);
    notifyListeners();
  }

  /// "Ring when the app is in the background" (Android). On by default.
  bool get ringInBackground => _prefs?.getBool('ring_in_background') ?? true;

  Future<void> setRingInBackground(bool on) async {
    await _prefs?.setBool('ring_in_background', on);
    final b = backend;
    if (on && b != null) {
      await _startStandby(b, askBattery: true);
    } else {
      await CallService.standby(false);
    }
    notifyListeners();
  }

  /// Keep the app able to notice calls in the background (no push yet), and ask once to be
  /// exempt from battery restrictions, which some phones (Tecno, Infinix, Xiaomi…) apply hard.
  Future<void> _startStandby(Backend b, {bool askBattery = false}) async {
    if (b is DemoBackend || pushReady || kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    if (!ringInBackground) return;
    await CallService.standby(true);
    await _askBattery(again: askBattery);
  }

  Future<void> _askBattery({bool again = false}) async {
    if (again || !(_prefs?.getBool('asked_battery') ?? false)) {
      await _prefs?.setBool('asked_battery', true);
      try {
        if (!await perm.Permission.ignoreBatteryOptimizations.isGranted) {
          await perm.Permission.ignoreBatteryOptimizations.request();
        }
      } catch (_) {}
    }
  }

  /// Without push (FCM) the app finds incoming calls by polling while it is open.
  void _startRingPolling(Backend b) {
    _ringPoll?.cancel();
    _seenRings.clear();
    if (b is DemoBackend) return;
    _ringPoll = Timer.periodic(const Duration(seconds: 3), (_) async {
      if (backend != b || (calls?.busy ?? false) || incoming.value != null) return;
      if (_pushCovers) return; // closed or in the background: calls are pushed
      try {
        for (final call in await b.ringing()) {
          if (!_seenRings.contains(call.callId)) b.incoming.add(call);
        }
      } catch (_) {
        // Offline or server restarting; try again on the next tick.
      }
    });
  }

  Future<void> signOut() async {
    unawaited(PhoneLink.instance.disable()); // caller ID and Contacts rows belong to this account
    if (corporate) await backend?.setMode(AppMode.personal).catchError((_) => <HeldCall>[]);
    await ReminderService.instance.clear();
    await backend?.clearCache();
    _ringPoll?.cancel();
    _ringWatch?.cancel();
    _reviewTimer?.cancel();
    await PushService.stop().catchError((_) {}); // while still signed in
    pushReady = false;
    await CallService.stopRing();
    await CallService.standby(false);
    await _prefs?.remove('demo_persona');
    await _prefs?.remove('dev_user');
    await _writeCorp(null);
    _corpSession = null;
    if (AppConfig.supabaseEnabled) await sb.Supabase.instance.client.auth.signOut().catchError((_) {});
    await _incomingSub?.cancel();
    if (_onlineListener != null) _watched?.online.removeListener(_onlineListener!);
    _onlineListener = null;
    _watched = null;
    _probe?.cancel();
    calls?.dispose();
    calls = null;
    chat?.dispose();
    chat = null;
    backend = null;
    session = null;
    status = AuthStatus.signedOut;
    notifyListeners();
  }

  void refresh() {
    dataVersion++;
    unawaited(syncPlannedCalls());
    notifyListeners();
    unawaited(syncReminders());
  }

  /// Re-schedule on-device deadline reminders for this mode's own commitments.
  Future<void> syncReminders() async {
    final b = backend;
    if (b == null || b is DemoBackend || !ReminderService.supported) return;
    try {
      await ReminderService.instance.sync(mode, await b.commitments());
    } catch (_) {
      // Offline: keep the reminders already scheduled.
    }
    // Calendar appointments and my own reminders (next 2 weeks), by their priority.
    try {
      AgendaStore.instance.scope(session!.profile.id);
      final now = DateTime.now();
      await ReminderService.instance.syncAgenda(
        mine: await AgendaStore.instance.reminders(),
        events: await CalendarService.events(now, now.add(const Duration(days: 14))),
        eventPriority: await AgendaStore.instance.eventPriorities(),
      );
    } catch (_) {}
  }

  bool get recordsPersonalCalls => session?.profile.recordPersonalCalls ?? true;

  /// Calls to regular phone numbers available? (Demo: yes, it's simulated.)
  bool get pstnCalls => isDemo || (session?.pstnCalls ?? false);

  /// Set when the number typed at sign-up couldn't be saved (e.g. used by another account).
  String? phoneProblem;

  String? get myPhone => session?.profile.phone;

  /// Save (or remove, with "") the user's own phone number. Returns an error message or null.
  Future<String?> setMyPhone(String phone) async {
    try {
      final saved = await backend!.setMyPhone(phone.trim());
      session?.profile.phone = saved;
      phoneProblem = null;
      dataVersion++;
      notifyListeners();
      return null;
    } on ApiException catch (e) {
      return e.message;
    } catch (e) {
      return e.toString();
    }
  }

  /// Phone contacts imported on this phone at least once (the Contacts tab then stops offering it).
  bool contactsSynced = false;

  /// Import / refresh phone contacts if permission is given. Quiet: no UI, no permission prompt.
  /// Returns the result when an import actually ran.
  Future<({int imported, int skipped, int onApp})?> syncContacts({bool force = false}) async {
    final b = backend, id = session?.profile.id;
    if (b == null || id == null || b is DemoBackend) return null;
    try {
      final r = await ContactSync.run(b, id, force: force);
      if (r != null) {
        contactsSynced = true;
        dataVersion++;
        notifyListeners();
      }
      return r;
    } catch (_) {
      return null; // offline etc.: the next daily sync tries again
    }
  }

  bool get discoverable => session?.profile.discoverable ?? true;

  /// The "Let people find me" switch.
  Future<String?> setDiscoverable(bool on) async {
    try {
      final saved = await backend!.setDiscoverable(on);
      session?.profile.discoverable = saved;
      notifyListeners();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// The "Record my personal calls" switch.
  Future<String?> setRecordPersonalCalls(bool on) async {
    try {
      final saved = await backend!.setRecordPersonalCalls(on);
      session?.profile.recordPersonalCalls = saved;
      notifyListeners();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// The mode toggle. Entering Work mode needs a corporate session; within its
  /// 12-hour window a biometric check replaces the PIN.
  Future<ModeSwitchResult> switchTo(AppMode target) async {
    if (target == mode || switching) return Switched(const []);
    if (calls?.busy ?? false) return SwitchFailed('Finish your current call before switching.');
    if (target == AppMode.corporate) {
      if (_corpSession == null) return NeedsCorporateLogin();
      // No biometric confirmation (cancelled, unavailable, not enrolled) → full corporate login.
      if (!await _confirmIdentity()) return NeedsCorporateLogin();
    }
    switching = true;
    notifyListeners();
    try {
      final held = await backend!.setMode(target, corpSession: _corpSession);
      session = await backend!.me();
      unawaited(syncReminders()); // the new mode has its own commitments
      return Switched(held);
    } on ApiException catch (e) {
      if (e.status == 401) {
        _corpSession = null;
        await _writeCorp(null);
        return NeedsCorporateLogin();
      }
      return SwitchFailed(e.message);
    } catch (e) {
      return SwitchFailed(e.toString());
    } finally {
      switching = false;
      dataVersion++;
      notifyListeners();
    }
  }

  Future<String?> corporateLogin(String code, String employeeId, String pin) =>
      _enterWork(() => backend!.corporateLogin(code, employeeId, pin));

  /// Register a company: the user becomes its admin, in Work mode.
  Future<String?> createCompany({required String name, required String pin, String? title}) =>
      _enterWork(() => backend!.createCompany(name: name, pin: pin, title: title));

  /// Accept an email invite with a PIN of the user's choosing.
  Future<String?> joinCompany(String membershipId, String pin) => _enterWork(() => backend!.joinCompany(membershipId, pin));

  Future<String?> changeWorkPin(String currentPin, String newPin) async {
    try {
      await backend!.changeWorkPin(currentPin, newPin);
      session?.membership?.mustChangePin = false;
      notifyListeners();
      return null;
    } on ApiException catch (e) {
      return e.message;
    } catch (e) {
      return e.toString();
    }
  }

  Future<String?> _enterWork(Future<CorporateLoginResult> Function() go) async {
    try {
      final r = await go();
      _corpSession = r.corpSession;
      await _writeCorp(r.corpSession);
      session = r.session;
      dataVersion++;
      notifyListeners();
      return null;
    } on ApiException catch (e) {
      return e.message;
    } on UnsupportedError catch (e) {
      return e.message ?? 'Not available in the demo.';
    } catch (e) {
      return e.toString();
    }
  }

  Future<bool> _confirmIdentity() async {
    if (isDemo) return true;
    final auth = LocalAuthentication();
    try {
      if (!await auth.isDeviceSupported()) return false;
      return await auth.authenticate(
        localizedReason: 'Confirm it\'s you to switch to Work mode',
        options: const AuthenticationOptions(stickyAuth: true),
      );
    } catch (_) {
      return false; // fail closed: the corporate PIN is asked instead
    }
  }

  @override
  void dispose() {
    _ringPoll?.cancel();
    _incomingSub?.cancel();
    calls?.dispose();
    super.dispose();
  }
}

/// Makes [AppState] available to the tree; dependents rebuild on change.
class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child}) : super(notifier: state);

  static AppState of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;

  static AppState? maybeOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AppScope>()?.notifier;

  /// Read without subscribing (for callbacks).
  static AppState read(BuildContext context) => context.getInheritedWidgetOfExactType<AppScope>()!.notifier!;
}
