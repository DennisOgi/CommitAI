import 'dart:async';

import 'package:flutter/foundation.dart';

export '../models/booking.dart';
import '../models/booking.dart';
import '../models/models.dart';

/// An incoming call surfaced to the UI (from FCM push, or the demo simulator).
class IncomingCall {
  IncomingCall({
    required this.callId,
    required this.callerName,
    required this.recorded,
    required this.mode,
    this.roomUrl,
    this.video = false,
    this.group = false,
    this.autoAccept = false,
  });

  /// Already accepted on the phone's native call screen: connect, don't ask again.
  final bool autoAccept;

  /// An invitation to a meeting (conference call).
  final bool group;
  final String callId;

  /// A video call (camera on).
  final bool video;
  final String callerName;
  final bool recorded;
  final AppMode mode;
  final String? roomUrl;
}

typedef CorporateLoginResult = ({String corpSession, Session session, List<HeldCall> held});
typedef AcceptResult = ({String roomUrl, String token, bool recorded, String? disclosure});

/// Shown when the phone can't reach the server (no data / Wi-Fi, or the server is down).
const offlineMessage = "You're offline. This needs an internet connection; your saved data is still here.";

abstract class Backend {
  /// False while the server can't be reached. Reads then come from the copy saved on the phone.
  final ValueNotifier<bool> online = ValueNotifier(true);
  /// Runs [load] answering every request from the copy saved on the phone (no network).
  /// Null when anything it needs isn't saved yet. Lets screens show instantly.
  Future<T?> cachedOnly<T>(Future<T> Function(Backend b) load) async => null;

  /// Whose data is being cached (user and mode), so accounts and modes never mix.
  void cacheScope(String userId, String mode) {}

  /// Forget cached data (sign-out).
  Future<void> clearCache() async {}

  /// Incoming calls and "held while you were at work" notices.
  final incoming = StreamController<IncomingCall>.broadcast();

  Future<Session> me();
  Future<CorporateLoginResult> corporateLogin(String corpCode, String employeeId, String pin);
  Future<List<HeldCall>> setMode(AppMode mode, {String? corpSession});

  Future<List<Contact>> contacts();
  Future<Contact> addContact({required String name, String? company, String? phone, String? email});

  Future<List<CallRecord>> calls();
  Future<CallStart> startCall({bool pstn = false, String? calleeUserId, String? phone, String? contactId, String? displayName, bool video = false, String? scheduledCallId});
  Future<AcceptResult> acceptCall(String callId);
  Future<void> declineCall(String callId);
  Future<void> endCall(String callId);
  Future<CallDetail> callDetail(String callId);
  Future<CallDetail> submitReview(
    String callId, {
    required List<String> accept,
    required List<String> reject,
    Map<String, Map<String, dynamic>> edits = const {},
    List<Map<String, dynamic>> add = const [],
  });

  Future<List<Commitment>> commitments({bool team = false, String? memberId, String? status});
  Future<Commitment> updateCommitment(String id, {CommitmentStatus? status, String? title, DateTime? dueAt, String? note});
  Future<void> comment(String id, String text);
  Future<void> nudge(String id);
  Future<List<CommitmentEvent>> events(String id);
  Future<Dashboard> dashboard({int days = 30});

  Future<void> registerDevice(String platform, String? pushToken);

  /// A chat message I just sent: push it to the other person's phones.
  Future<void> notifyChat(String conversationId, String messageId) async {}

  /// The employee flagged a moment of a live work call as a commitment.
  Future<void> flagMoment(String callId, int offsetMs) async {}

  /// Start a meeting with up to 5 people on Commit Call (voice or video).
  Future<CallStart> startMeeting(List<String> userIds, {bool video = false, String? scheduledCallId}) async =>
      throw UnsupportedError('Meetings need a Commit Call account.');

  /// Look for commitments in the messages of a chat not scanned yet. Returns what was found
  /// (waiting for review). Cheap to call: chit-chat never reaches the AI.
  Future<List<Commitment>> scanChat(String conversationId) async => const [];

  /// Track a commitment by hand, e.g. from a chat message. Goes straight to open (no review).
  Future<Commitment> addCommitment({
    required String title,
    DateTime? dueAt,
    bool theirs = false,
    String? quote,
    String? conversationId,
    String? messageId,
    String? clientName,
  }) async =>
      throw UnsupportedError('Not available in the demo.');

  /// How hard the app reminds about a commitment: "low" | "medium" | "high".
  Future<void> updateCommitmentPriority(String id, String priority) async {}

  /// Approve the call a commitment promised: Commit Call makes it at [at]. Again to change it.
  Future<PlannedCall> planCall(String commitmentId, DateTime at, {bool video = false}) async =>
      throw UnsupportedError('Planned calls need a Commit Call account.');

  /// Calls planned with me, both ways (and ones the caller just cancelled).
  Future<List<PlannedCall>> plannedCalls() async => const [];

  /// Accept / suggest / decline one made to me, or cancel / delay one of mine.
  Future<PlannedCall> changePlannedCall(String id, Map<String, dynamic> change) async =>
      throw UnsupportedError('Planned calls need a Commit Call account.');

  // ---- Booking calls on calendars ----
  Future<Availability> myAvailability() async => Availability();
  Future<Availability> saveAvailability(Availability a) async => throw UnsupportedError('Needs a Commit Call account.');

  /// Busy times from the phone's calendar ([start, end] only, never titles).
  Future<void> saveBusy(List<(DateTime, DateTime)> busy) async {}
  Future<FreeCalendar> freeCalendar(String userId, {int minutes = 30}) async =>
      throw UnsupportedError('Needs a Commit Call account.');
  Future<Appointment> book(String userId, {required DateTime start, required int minutes, required String kind, String? note}) async =>
      throw UnsupportedError('Needs a Commit Call account.');
  Future<List<Appointment>> appointments() async => const [];

  /// confirm | decline | cancel
  Future<Appointment> answerAppointment(String id, String action) async => throw UnsupportedError('Needs a Commit Call account.');

  // ---- Minutes and billing ----
  Future<BillingSummary?> billing() async => null;

  /// Starts a card payment: returns (reference, page to open).
  Future<(String, String)> startTopUp(String bundle, {bool saveCard = true}) async =>
      throw UnsupportedError('Needs a Commit Call account.');

  /// success | pending | failed
  Future<String> paymentStatus(String reference) async => 'failed';
  Future<BillingSummary?> setAutoTopUp(bool on, {String? bundle}) async => null;
  Future<BillingSummary?> forgetCard() async => null;

  // ---- Company onboarding (not available in the demo) ----
  Never _noDemo() => throw UnsupportedError('Not available in the demo.');

  /// Register a company; the user becomes its admin and is switched to Work mode.
  Future<CorporateLoginResult> createCompany({required String name, required String pin, String? title}) async => _noDemo();
  Future<List<OrgInvite>> invites() async => [];
  Future<CorporateLoginResult> joinCompany(String membershipId, String pin) async => _noDemo();
  Future<void> changeWorkPin(String currentPin, String newPin) async => _noDemo();
  Future<OrgOverview> orgOverview() async => _noDemo();
  Future<void> updateOrg(Map<String, dynamic> patch) async => _noDemo();
  Future<List<OrgMember>> orgMembers() async => [];
  Future<MemberCredentials> addMember(Map<String, dynamic> member) async => _noDemo();

  /// Each result is either credentials or an error message for that row.
  Future<List<(MemberCredentials?, String?, String)>> addMembers(List<Map<String, dynamic>> members) async => _noDemo();
  Future<OrgMember> updateMember(String id, Map<String, dynamic> patch) async => _noDemo();
  Future<MemberCredentials> resetMemberPin(String id, {bool unlinkAccount = false}) async => _noDemo();

  /// People on Commit Call matching a name (2+ letters) or an exact email.
  Future<List<PlatformUser>> searchUsers(String q) async => [];

  /// Save someone found by search as a contact.
  Future<Contact> addAppUser({required String name, required String userId}) =>
      throw UnsupportedError('Not available in the demo.');

  /// The user's own phone number, so people who have it saved see them on Commit Call.
  /// "" removes it. Returns the saved number in international format.
  Future<String?> setMyPhone(String phone) async => phone.isEmpty ? null : phone;

  /// "Let people find me" on/off. Returns the saved value.
  Future<bool> setDiscoverable(bool on) async => on;

  /// Personal-call recording on/off. Returns the saved value.
  Future<bool> setRecordPersonalCalls(bool on) async => on;

  /// Import the phone's address book into personal contacts.
  /// Each entry: {name, phones: [...], emails: [...]}. Returns (imported, skipped, onApp).
  Future<({int imported, int skipped, int onApp})> importContacts(List<Map<String, dynamic>> contacts) async =>
      (imported: 0, skipped: contacts.length, onApp: 0);

  /// Send a client-side failure (e.g. couldn't join the call audio) to the server log.
  Future<void> reportProblem(String where, String message, {String? callId}) async {}

  /// Calls ringing for this user now (polled when push isn't configured).
  Future<List<IncomingCall>> ringing() async => const [];

  /// Run extraction on a call without a live bot (demo + dev servers).
  Future<void> simulateExtraction(String callId);
}

class ApiException implements Exception {
  ApiException(this.status, this.message);
  final int status;
  final String message;
  @override
  String toString() => message;
}
