import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ======================================================================= priority ==

/// How hard Commit Call reminds you.
enum PriorityLevel {
  low('Low', 'A quiet notification', Icons.notifications_none_rounded, Color(0xFF8B93A7)),
  medium('Medium', 'A notification with an alarm beep', Icons.notifications_active_rounded, Color(0xFFF2B544)),
  high('High', 'Your phone rings like a call until you answer', Icons.phone_in_talk_rounded, Color(0xFFF26B5B));

  const PriorityLevel(this.label, this.how, this.icon, this.color);
  final String label;
  final String how;
  final IconData icon;
  final Color color;

  static PriorityLevel parse(String? v) => PriorityLevel.values.firstWhere((p) => p.name == v, orElse: () => PriorityLevel.medium);
}

// ======================================================================= calendar ==

/// An appointment from the phone's calendar.
class CalEvent {
  CalEvent({
    required this.id,
    required this.title,
    required this.begin,
    required this.end,
    this.description,
    this.location,
    this.allDay = false,
    this.color,
    this.calendar,
    this.hasAlarm = false,
  });
  final int id;
  final String title;
  final DateTime begin;
  final DateTime end;
  final String? description;
  final String? location;
  final bool allDay;
  final Color? color;
  final String? calendar;
  final bool hasAlarm;

  factory CalEvent.fromMap(Map m) => CalEvent(
        id: (m['id'] as num).toInt(),
        title: '${m['title'] ?? '(No title)'}',
        // All-day events are stored in UTC midnight; show them on the right local day.
        begin: m['allDay'] == true
            ? DateTime.fromMillisecondsSinceEpoch((m['begin'] as num).toInt(), isUtc: true).let((d) => DateTime(d.year, d.month, d.day))
            : DateTime.fromMillisecondsSinceEpoch((m['begin'] as num).toInt()),
        end: DateTime.fromMillisecondsSinceEpoch((m['end'] as num).toInt()),
        description: m['description'] as String?,
        location: m['location'] as String?,
        allDay: m['allDay'] == true,
        color: m['color'] == null ? null : Color((m['color'] as num).toInt() | 0xFF000000),
        calendar: m['calendar'] as String?,
        hasAlarm: m['hasAlarm'] == true,
      );
}

extension _Let<T> on T {
  R let<R>(R Function(T) f) => f(this);
}

/// The phone's calendar (Android). Nothing is read until the user allows it.
class CalendarService {
  static const _ch = MethodChannel('commitai/calendar');

  static bool get supported => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<bool> permitted() async {
    if (!supported) return false;
    try {
      return await Permission.calendarFullAccess.isGranted;
    } catch (_) {
      return false;
    }
  }

  /// Ask for calendar access. Returns true when allowed; false when refused (or blocked:
  /// [openAppSettings] then).
  static Future<bool> request() async {
    if (!supported) return false;
    final s = await Permission.calendarFullAccess.request();
    return s.isGranted;
  }

  static Future<List<CalEvent>> events(DateTime from, DateTime to) async {
    if (!await permitted()) return [];
    final rows = await _ch.invokeMethod<List>('events', {'from': from.millisecondsSinceEpoch, 'to': to.millisecondsSinceEpoch});
    return [for (final r in rows ?? const []) CalEvent.fromMap(r as Map)];
  }

  /// Add an appointment to the phone calendar; returns its id.
  static Future<int?> create({
    required String title,
    required DateTime start,
    Duration length = const Duration(minutes: 30),
    String? notes,
    List<int> remindMinutesBefore = const [],
  }) async {
    if (!await permitted()) return null;
    final id = await _ch.invokeMethod<num>('create', {
      'title': title,
      'description': notes,
      'start': start.millisecondsSinceEpoch,
      'end': start.add(length).millisecondsSinceEpoch,
      'reminders': remindMinutesBefore,
    });
    return id?.toInt();
  }

  static Future<void> delete(int id) async {
    if (!await permitted()) return;
    await _ch.invokeMethod('delete', {'id': id});
  }
}

// ======================================================================= my reminders ==

/// A reminder or appointment the user created in Commit Call (kept on the phone).
class MyReminder {
  MyReminder({
    required this.id,
    required this.title,
    required this.at,
    this.notes,
    this.priority = PriorityLevel.medium,
    this.done = false,
    this.calendarEventId,
  });
  final String id;
  String title;
  DateTime at;
  String? notes;
  PriorityLevel priority;
  bool done;
  int? calendarEventId; // also in the phone calendar

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'at': at.toIso8601String(),
        'notes': notes,
        'priority': priority.name,
        'done': done,
        'cal': calendarEventId,
      };

  factory MyReminder.fromJson(Map<String, dynamic> j) => MyReminder(
        id: j['id'],
        title: j['title'] ?? '',
        at: DateTime.parse(j['at']),
        notes: j['notes'],
        priority: PriorityLevel.parse(j['priority']),
        done: j['done'] == true,
        calendarEventId: (j['cal'] as num?)?.toInt(),
      );
}

/// The user's own reminders and the priority they gave calendar appointments, per account.
class AgendaStore {
  AgendaStore._();
  static final instance = AgendaStore._();

  String _user = 'anon';
  void scope(String userId) => _user = userId;

  Future<SharedPreferences> get _p => SharedPreferences.getInstance();
  String get _rKey => 'agenda_reminders:$_user';
  String get _pKey => 'agenda_event_priority:$_user';

  Future<List<MyReminder>> reminders() async {
    final raw = (await _p).getString(_rKey);
    if (raw == null) return [];
    try {
      return [for (final j in jsonDecode(raw) as List) MyReminder.fromJson(Map<String, dynamic>.from(j as Map))];
    } catch (_) {
      return [];
    }
  }

  Future<void> saveReminders(List<MyReminder> all) async {
    // Keep a year of history at most.
    final cutoff = DateTime.now().subtract(const Duration(days: 365));
    await (await _p).setString(_rKey, jsonEncode([for (final r in all) if (r.at.isAfter(cutoff)) r.toJson()]));
  }

  Future<MyReminder> add({required String title, required DateTime at, String? notes, required PriorityLevel priority, int? calendarEventId}) async {
    final all = await reminders();
    final r = MyReminder(
      id: '${DateTime.now().microsecondsSinceEpoch}${Random().nextInt(999)}',
      title: title,
      at: at,
      notes: notes,
      priority: priority,
      calendarEventId: calendarEventId,
    );
    all.add(r);
    await saveReminders(all);
    return r;
  }

  Future<void> update(MyReminder r) async {
    final all = await reminders();
    final i = all.indexWhere((x) => x.id == r.id);
    if (i >= 0) all[i] = r;
    await saveReminders(all);
  }

  Future<void> remove(String id) async {
    final all = await reminders()..removeWhere((x) => x.id == id);
    await saveReminders(all);
  }

  /// PriorityLevel given to calendar appointments (default: low — the calendar app reminds too).
  Future<Map<int, PriorityLevel>> eventPriorities() async {
    final raw = (await _p).getString(_pKey);
    if (raw == null) return {};
    try {
      return {for (final e in (jsonDecode(raw) as Map).entries) int.parse('${e.key}'): PriorityLevel.parse('${e.value}')};
    } catch (_) {
      return {};
    }
  }

  Future<void> setEventPriority(int eventId, PriorityLevel p) async {
    final all = await eventPriorities();
    all[eventId] = p;
    await (await _p).setString(_pKey, jsonEncode({for (final e in all.entries) '${e.key}': e.value.name}));
  }
}
