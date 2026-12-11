import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../agenda/agenda.dart';
import '../models/models.dart';

/// Deadline reminders scheduled on the phone itself.
///
/// The server also sends reminders by push, but push needs Firebase; these local notifications
/// work without it and fire even when the app is closed. For each of the user's live
/// commitments with a deadline we schedule two: a day before and 2 hours before.
///
/// Reminders are kept per mode (Personal / Work) because each mode lists its own commitments;
/// syncing one mode replaces only that mode's reminders.
class ReminderService {
  ReminderService._();
  static final instance = ReminderService._();

  final _plugin = FlutterLocalNotificationsPlugin();
  bool _ready = false;

  static bool get supported => !kIsWeb && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS);


  /// Tapping a notification: its payload (e.g. "chat:<conversation>|<user>|<name>").
  static void Function(String payload, String? action)? onTap;

  Future<void> _init() async {
    if (_ready || !supported) return;
    tzdata.initializeTimeZones();
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(requestAlertPermission: false, requestBadgePermission: false, requestSoundPermission: false),
      ),
      onDidReceiveNotificationResponse: (r) {
        final p = r.payload;
        if (p != null) onTap?.call(p, r.actionId);
      },
    );
    _ready = true;
    // Opened the app by tapping a notification while it was closed.
    final launch = await _plugin.getNotificationAppLaunchDetails();
    final p = launch?.notificationResponse?.payload;
    if ((launch?.didNotificationLaunchApp ?? false) && p != null) onTap?.call(p, launch?.notificationResponse?.actionId);
  }

  static const _messages = NotificationDetails(
    android: AndroidNotificationDetails(
      'chat_messages',
      'Messages',
      channelDescription: 'New chat messages',
      importance: Importance.high,
      priority: Priority.high,
      category: AndroidNotificationCategory.message,
    ),
    iOS: DarwinNotificationDetails(),
  );

  /// A new chat message (one notification per conversation, replaced by the latest).
  static const _reviews = NotificationDetails(
    android: AndroidNotificationDetails(
      'commitments_ready',
      'Commitments to review',
      channelDescription: 'Commitments found in your calls, meetings and chats',
      importance: Importance.high,
      priority: Priority.high,
    ),
    iOS: DarwinNotificationDetails(),
  );

  /// New commitments found in a call or meeting (one notification per call).
  Future<void> showReview({required String callId, required int count, required String what}) async {
    if (!supported) return;
    try {
      await _init();
      await _plugin.show(
        id: 800000 + callId.hashCode.abs() % 99999,
        title: '$count commitment${count == 1 ? '' : 's'} from your $what',
        body: 'Tap to review and approve.',
        notificationDetails: _reviews,
        payload: 'review:$callId',
      );
    } catch (_) {}
  }

  Future<void> showMessage({required String conversationId, required String otherId, required String from, required String text}) async {
    if (!supported) return;
    try {
      await _init();
      await _plugin.show(
        id: 900000 + conversationId.hashCode.abs() % 99999,
        title: from,
        body: text.length > 200 ? '${text.substring(0, 200)}…' : text,
        notificationDetails: _messages,
        payload: 'chat:$conversationId|$otherId|$from',
      );
    } catch (_) {}
  }

  Future<void> clearMessage(String conversationId) async {
    if (!supported || !_ready) return;
    try {
      await _plugin.cancel(id: 900000 + conversationId.hashCode.abs() % 99999);
    } catch (_) {}
  }

  /// Ask for notification permission (Android 13+ / iOS). Safe to call repeatedly.
  Future<void> requestPermission() async {
    if (!supported) return;
    await _init();
    await _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.requestNotificationsPermission();
    await _plugin.resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()?.requestPermissions(alert: true, sound: true);
  }

  // ------------------------------------------------------------------ priority --
  // low    -> a quiet notification
  // medium -> a notification with an alarm beep
  // high   -> rings like an incoming call (full screen, ringtone on repeat) until answered

  static const _quiet = NotificationDetails(
    android: AndroidNotificationDetails(
      'remind_quiet',
      'Reminders (low priority)',
      channelDescription: 'Quiet reminders',
      importance: Importance.defaultImportance,
      priority: Priority.defaultPriority,
      playSound: false,
      enableVibration: false,
    ),
    iOS: DarwinNotificationDetails(presentSound: false),
  );

  static final _beep = NotificationDetails(
    android: AndroidNotificationDetails(
      'remind_alarm',
      'Reminders (medium priority)',
      channelDescription: 'Reminders with an alarm beep',
      importance: Importance.high,
      priority: Priority.high,
      sound: const UriAndroidNotificationSound('content://settings/system/alarm_alert'),
      audioAttributesUsage: AudioAttributesUsage.alarm,
      enableVibration: true,
      vibrationPattern: Int64List.fromList([0, 500, 300, 500]),
    ),
    iOS: const DarwinNotificationDetails(presentSound: true),
  );

  static final _call = NotificationDetails(
    android: AndroidNotificationDetails(
      'remind_call',
      'Reminders (high priority)',
      channelDescription: 'Important reminders that ring like a call',
      importance: Importance.max,
      priority: Priority.max,
      category: AndroidNotificationCategory.alarm,
      fullScreenIntent: true,
      sound: const UriAndroidNotificationSound('content://settings/system/ringtone'),
      audioAttributesUsage: AudioAttributesUsage.alarm,
      enableVibration: true,
      vibrationPattern: Int64List.fromList([0, 900, 600, 900, 600, 900]),
      additionalFlags: Int32List.fromList([4]), // FLAG_INSISTENT: keeps ringing until handled
      ongoing: true,
      autoCancel: false,
      timeoutAfter: 90000, // stop ringing after 90 s if ignored
      visibility: NotificationVisibility.public,
      actions: const [
        AndroidNotificationAction('done', 'Done', showsUserInterface: true, cancelNotification: true),
        AndroidNotificationAction('snooze', 'Snooze 10 min', showsUserInterface: true, cancelNotification: true),
      ],
    ),
    iOS: const DarwinNotificationDetails(presentSound: true, interruptionLevel: InterruptionLevel.timeSensitive),
  );

  NotificationDetails _details(_Style s) => switch (s) { _Style.quiet => _quiet, _Style.beep => _beep, _Style.call => _call };

  /// When to remind, by priority, for a commitment deadline.
  static List<(Duration, _Style, String)> _deadlinePlan(PriorityLevel p) => switch (p) {
        PriorityLevel.low => [(const Duration(hours: 2), _Style.quiet, 'Due in 2 hours')],
        PriorityLevel.medium => [
            (const Duration(days: 1), _Style.beep, 'Due tomorrow'),
            (const Duration(hours: 2), _Style.beep, 'Due in 2 hours'),
          ],
        PriorityLevel.high => [
            (const Duration(days: 1), _Style.beep, 'Due tomorrow'),
            (const Duration(hours: 2), _Style.beep, 'Due in 2 hours'),
            (const Duration(minutes: 30), _Style.call, 'Due in 30 minutes'),
          ],
      };

  /// When to remind, by priority, for an appointment.
  static List<(Duration, _Style, String)> _appointmentPlan(PriorityLevel p) => switch (p) {
        PriorityLevel.low => [(const Duration(minutes: 15), _Style.quiet, 'In 15 minutes')],
        PriorityLevel.medium => [(const Duration(minutes: 30), _Style.beep, 'In 30 minutes')],
        PriorityLevel.high => [
            (const Duration(hours: 1), _Style.beep, 'In 1 hour'),
            (const Duration(minutes: 10), _Style.call, 'Starting in 10 minutes'),
          ],
      };

  /// A reminder the user set for an exact time: at that time, styled by priority.
  static List<(Duration, _Style, String)> _atPlan(PriorityLevel p) =>
      [(Duration.zero, switch (p) { PriorityLevel.low => _Style.quiet, PriorityLevel.medium => _Style.beep, PriorityLevel.high => _Style.call }, 'Reminder')];

  Future<List<String>> _schedule({
    required String key,
    required String kind, // c = commitment, r = my reminder, e = calendar appointment
    required String id,
    required String what,
    required DateTime when,
    required List<(Duration, _Style, String)> plan,
  }) async {
    final now = DateTime.now();
    final ids = <String>[];
    for (final (i, (lead, style, title)) in plan.indexed) {
      final at = when.subtract(lead);
      if (!at.isAfter(now)) continue;
      final nid = _hash('$key:$id:$i');
      await _plugin.zonedSchedule(
        id: nid,
        scheduledDate: tz.TZDateTime.from(at.toUtc(), tz.UTC),
        notificationDetails: _details(style),
        androidScheduleMode: style == _Style.quiet ? AndroidScheduleMode.inexactAllowWhileIdle : AndroidScheduleMode.exactAllowWhileIdle,
        title: style == _Style.call ? '$title · $what' : title,
        body: style == _Style.call ? 'Commit Call reminder' : what,
        payload: 'remind:$kind:$id:${when.millisecondsSinceEpoch}:${style.name}:$what',
      );
      ids.add('$nid');
    }
    return ids;
  }

  Future<void> _cancelKey(SharedPreferences prefs, String key) async {
    for (final id in prefs.getStringList(key) ?? const <String>[]) {
      await _plugin.cancel(id: int.parse(id));
    }
  }

  /// Replace this mode's commitment reminders (only the user's own, live, dated ones), by priority.
  Future<void> sync(AppMode mode, List<Commitment> items) async {
    if (!supported) return;
    try {
      await _init();
      final prefs = await SharedPreferences.getInstance();
      final key = 'reminder_ids_${mode.name}';
      await _cancelKey(prefs, key);
      final scheduled = <String>[];
      for (final c in items) {
        if (c.byClient || !c.isLive || c.dueAt == null) continue;
        scheduled.addAll(await _schedule(
          key: 'c${mode.name}',
          kind: 'c',
          id: c.id,
          what: c.clientName == null ? c.title : '${c.title} · ${c.clientName}',
          when: c.dueAt!,
          plan: _deadlinePlan(PriorityLevel.parse(c.priority)),
        ));
      }
      await prefs.setStringList(key, scheduled);
    } catch (e) {
      // Reminders are a convenience; never let them break the app.
      debugPrint('reminder sync failed: $e');
    }
  }

  /// Replace the reminders for the user's own reminders and calendar appointments (next 2 weeks).
  Future<void> syncAgenda({required List<MyReminder> mine, required List<CalEvent> events, required Map<int, PriorityLevel> eventPriority}) async {
    if (!supported) return;
    try {
      await _init();
      final prefs = await SharedPreferences.getInstance();
      const key = 'reminder_ids_agenda';
      await _cancelKey(prefs, key);
      final horizon = DateTime.now().add(const Duration(days: 14));
      final scheduled = <String>[];
      final linked = {for (final r in mine) if (r.calendarEventId != null) r.calendarEventId};
      for (final r in mine) {
        if (r.done || r.at.isAfter(horizon)) continue;
        scheduled.addAll(await _schedule(key: 'r', kind: 'r', id: r.id, what: r.title, when: r.at, plan: _atPlan(r.priority)));
      }
      for (final e in events) {
        if (e.allDay || linked.contains(e.id) || e.begin.isAfter(horizon)) continue; // my own: reminded above
        final p = eventPriority[e.id] ?? PriorityLevel.low;
        scheduled.addAll(await _schedule(
            key: 'e', kind: 'e', id: '${e.id}', what: e.title, when: e.begin, plan: _appointmentPlan(p)));
      }
      await prefs.setStringList(key, scheduled);
    } catch (e) {
      debugPrint('agenda reminder sync failed: $e');
    }
  }

  /// "Snooze 10 min": remind again in 10 minutes, the same way.
  Future<void> snooze(String payload) async {
    if (!supported) return;
    final parts = payload.split(':');
    if (parts.length < 6) return;
    final style = _Style.values.firstWhere((x) => x.name == parts[4], orElse: () => _Style.beep);
    final what = parts.sublist(5).join(':');
    try {
      await _init();
      await _plugin.zonedSchedule(
        id: _hash('snooze:$payload:${DateTime.now().millisecondsSinceEpoch}'),
        scheduledDate: tz.TZDateTime.now(tz.UTC).add(const Duration(minutes: 10)),
        notificationDetails: _details(style),
        androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
        title: style == _Style.call ? 'Reminder · $what' : 'Reminder',
        body: style == _Style.call ? 'Commit Call reminder' : what,
        payload: payload,
      );
    } catch (_) {}
  }

  /// A high-priority reminder ringing right now (its payload), if any: the app shows its call
  /// screen when opened from the full-screen alert or brought back while it rings.
  Future<String?> ringingReminder() async {
    if (!supported) return null;
    try {
      await _init();
      for (final n in await _plugin.getActiveNotifications()) {
        final p = n.payload ?? '';
        if (p.startsWith('remind:') && p.split(':').length > 4 && p.split(':')[4] == 'call') return p;
      }
    } catch (_) {}
    return null;
  }

  /// Stop a ringing reminder (it's on screen now).
  Future<void> stopRinging() async {
    if (!supported || !_ready) return;
    try {
      final active = await _plugin.getActiveNotifications();
      for (final n in active) {
        if ((n.payload ?? '').startsWith('remind:') && n.id != null) await _plugin.cancel(id: n.id!);
      }
    } catch (_) {}
  }

  static int _hash(String s) {
    var h = 0;
    for (final unit in s.codeUnits) {
      h = (h * 31 + unit) & 0x7fffffff;
    }
    return h;
  }

  /// Remove every reminder (e.g. on sign-out).
  Future<void> clear() async {
    if (!supported) return;
    try {
      await _init();
      await _plugin.cancelAll();
      final prefs = await SharedPreferences.getInstance();
      for (final m in AppMode.values) {
        await prefs.remove('reminder_ids_${m.name}');
      }
      await prefs.remove('reminder_ids_agenda');
    } catch (_) {}
  }

}

enum _Style { quiet, beep, call }
