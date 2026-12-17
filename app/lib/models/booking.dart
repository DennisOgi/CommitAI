/// Calendly-style booking: when people are free, and the calls booked into that time.
library;

const weekdays = ['mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun'];
const weekdayNames = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];

/// The hours I'm free for calls (by the hour), per weekday, plus single days changed.
class Availability {
  Availability({
    Map<String, Set<int>>? weekly,
    Map<String, Set<int>>? overrides,
    this.timezone = 'Africa/Lagos',
    this.daysAhead = 30,
    this.minNoticeHours = 2,
    this.open = true,
  })  : weekly = weekly ?? {},
        overrides = overrides ?? {};

  final Map<String, Set<int>> weekly;

  /// "2026-12-24" → hours that day only (empty: away all day).
  final Map<String, Set<int>> overrides;
  String timezone;
  int daysAhead;
  int minNoticeHours;
  bool open;

  bool get isSet => weekly.values.any((h) => h.isNotEmpty) || overrides.isNotEmpty;

  static Map<String, Set<int>> _hours(Object? j) => {
        for (final e in ((j as Map?) ?? const {}).entries) '${e.key}': {for (final h in (e.value as List)) (h as num).toInt()},
      };

  factory Availability.fromJson(Map<String, dynamic> j) => Availability(
        weekly: _hours(j['weekly']),
        overrides: _hours(j['overrides']),
        timezone: (j['timezone'] as String?) ?? 'Africa/Lagos',
        daysAhead: (j['days_ahead'] as num?)?.toInt() ?? 30,
        minNoticeHours: (j['min_notice_hours'] as num?)?.toInt() ?? 2,
        open: j['open'] != false,
      );

  Map<String, dynamic> toJson() => {
        'timezone': timezone,
        'weekly': {for (final e in weekly.entries) if (e.value.isNotEmpty) e.key: (e.value.toList()..sort())},
        'overrides': {for (final e in overrides.entries) e.key: (e.value.toList()..sort())},
        'days_ahead': daysAhead,
        'min_notice_hours': minNoticeHours,
        'open': open,
      };
}

/// Someone's free slots, as I see them.
class FreeCalendar {
  FreeCalendar({required this.name, required this.minutes, required this.days});
  final String name;
  final int minutes;

  /// Day → start times (local), only days that have any.
  final Map<DateTime, List<DateTime>> days;

  factory FreeCalendar.fromJson(Map<String, dynamic> j) {
    final days = <DateTime, List<DateTime>>{};
    for (final d in (j['days'] as List? ?? const [])) {
      for (final s in (d['slots'] as List)) {
        final t = DateTime.parse(s as String).toLocal();
        days.putIfAbsent(DateTime(t.year, t.month, t.day), () => []).add(t);
      }
    }
    return FreeCalendar(name: (j['name'] as String?) ?? 'Someone', minutes: (j['minutes'] as num?)?.toInt() ?? 30, days: days);
  }
}

/// A call booked on a calendar: audio, video or a meeting.
class Appointment {
  Appointment({
    required this.id,
    required this.hosting,
    required this.userId,
    required this.name,
    required this.start,
    required this.end,
    required this.kind,
    required this.status,
    this.note,
  });

  final String id;

  /// True: it's on my calendar (someone asked me). False: I asked them.
  final bool hosting;
  final String userId;
  final String name;
  final DateTime start;
  final DateTime end;

  /// audio | video | meeting
  final String kind;

  /// pending | confirmed | declined | cancelled
  final String status;
  final String? note;

  bool get live => status == 'pending' || status == 'confirmed';
  bool get needsMe => hosting && status == 'pending';
  String get label => switch (kind) { 'video' => 'Video call', 'meeting' => 'Meeting', _ => 'Call' };

  factory Appointment.fromJson(Map<String, dynamic> j) => Appointment(
        id: j['id'] as String,
        hosting: j['hosting'] == true,
        userId: j['user_id'] as String,
        name: (j['name'] as String?) ?? 'Someone',
        start: DateTime.parse(j['start'] as String).toLocal(),
        end: DateTime.parse(j['end'] as String).toLocal(),
        kind: (j['kind'] as String?) ?? 'audio',
        status: (j['status'] as String?) ?? 'pending',
        note: j['note'] as String?,
      );
}

/// Free minutes this month, prepaid minutes, card and auto top-up.
class BillingSummary {
  BillingSummary(this.j);
  final Map<String, dynamic> j;

  bool get enforced => j['enforced'] == true;
  int get freeAllowance => (j['free_allowance_minutes'] as num?)?.toInt() ?? 0;
  int get freeLeft => (j['free_left_minutes'] as num?)?.toInt() ?? 0;
  int get paid => (j['paid_minutes'] as num?)?.toInt() ?? 0;
  bool get freePaused => j['free_paused'] == true;
  int get total => (freePaused ? 0 : freeLeft) + (paid > 0 ? paid : 0);
  DateTime? get resetsOn => DateTime.tryParse('${j['resets_on']}');
  List<Bundle> get bundles => [for (final b in (j['bundles'] as List? ?? const [])) Bundle(b as Map<String, dynamic>)];
  Map<String, dynamic>? get card => j['card'] as Map<String, dynamic>?;
  bool get autoTopUp => j['auto_topup'] == true;
  String? get autoBundle => j['auto_bundle'] as String?;
  int get lowBalance => (j['low_balance_minutes'] as num?)?.toInt() ?? 10;
  List<Map<String, dynamic>> get history => [for (final h in (j['history'] as List? ?? const [])) h as Map<String, dynamic>];
}

class Bundle {
  Bundle(this.j);
  final Map<String, dynamic> j;
  String get id => j['id'] as String;
  String get name => j['name'] as String;
  int get naira => (j['naira'] as num).toInt();
  int get minutes => (j['minutes'] as num).toInt();
}
