/// A call Commit Call makes for the user at a set time, approved from a commitment.
class PlannedCall {
  PlannedCall({
    required this.id,
    required this.outgoing,
    required this.name,
    required this.at,
    this.commitmentId,
    this.userId,
    this.phone,
    this.video = false,
    this.status = 'scheduled',
    this.response = 'pending',
    this.suggestedAt,
    this.meeting = false,
    this.appointmentId,
  });

  /// A meeting booked on a calendar (not a one-to-one call).
  final bool meeting;

  /// Booked on someone's calendar (not promised in a commitment).
  final String? appointmentId;

  final String id;

  /// True: I make the call. False: somebody will call me.
  final bool outgoing;

  /// The other person.
  final String name;
  final DateTime at;
  final String? commitmentId;
  final String? userId;

  /// Not on Commit Call: the number to dial from the user's own line.
  final String? phone;
  final bool video;

  /// scheduled | done | cancelled
  final String status;

  /// What the person being called said: pending | accepted | suggested | declined.
  final String response;
  final DateTime? suggestedAt;

  bool get active => status == 'scheduled';

  /// Waiting for this user to answer something.
  bool get needsMe => active && (outgoing ? response == 'suggested' || response == 'declined' : response == 'pending');

  factory PlannedCall.fromJson(Map<String, dynamic> j) => PlannedCall(
        id: j['id'] as String,
        outgoing: j['outgoing'] == true,
        name: (j['name'] as String?) ?? 'Someone',
        at: DateTime.parse(j['at'] as String).toLocal(),
        commitmentId: j['commitment_id'] as String?,
        userId: j['user_id'] as String?,
        phone: j['phone'] as String?,
        video: j['video'] == true,
        status: (j['status'] as String?) ?? 'scheduled',
        response: (j['response'] as String?) ?? 'pending',
        suggestedAt: j['suggested_at'] == null ? null : DateTime.parse(j['suggested_at'] as String).toLocal(),
        meeting: j['meeting'] == true,
        appointmentId: j['appointment_id'] as String?,
      );
}

/// What Commit Call offers to do about a commitment. Today: make the call that was promised.
class CallAction {
  CallAction({required this.name, this.userId, this.phone, this.video = false, this.at, this.scheduled});

  final String name;
  final String? userId;
  final String? phone;
  final bool video;

  /// The time that was said, when it was clear and is still ahead. Null: ask for one.
  final DateTime? at;

  /// The approved call, if any.
  PlannedCall? scheduled;

  bool get onApp => userId != null;

  static CallAction? fromJson(Map<String, dynamic>? j) => j == null || j['type'] != 'call'
      ? null
      : CallAction(
          name: (j['name'] as String?) ?? 'them',
          userId: j['user_id'] as String?,
          phone: j['phone'] as String?,
          video: j['video'] == true,
          at: j['at'] == null ? null : DateTime.parse(j['at'] as String).toLocal(),
          scheduled: j['scheduled'] == null ? null : PlannedCall.fromJson(j['scheduled'] as Map<String, dynamic>),
        );
}
