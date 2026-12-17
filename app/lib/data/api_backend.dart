import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'backend.dart';
import 'response_cache.dart';

const _cacheOnly = #commitCallCacheOnly;

class _CacheMiss implements Exception {}

/// Talks to the Commit Call FastAPI server.
class ApiBackend extends Backend {
  ApiBackend(this.baseUrl, this.token);

  final String baseUrl;

  /// Returns the current bearer token (Supabase access token, or "dev:<id>").
  final Future<String> Function() token;
  final _http = http.Client();
  final _cache = ResponseCache();

  @override
  Future<T?> cachedOnly<T>(Future<T> Function(Backend b) load) async {
    try {
      return await runZoned(() => load(this), zoneValues: {_cacheOnly: true});
    } catch (_) {
      return null; // not everything this screen needs is saved yet
    }
  }

  @override
  void cacheScope(String userId, String mode) => _cache.scope(userId, mode);

  @override
  Future<void> clearCache() => _cache.clear();

  Future<dynamic> _req(String method, String path,
      {Object? body, Map<String, String>? query, Duration timeout = const Duration(seconds: 20)}) async {
    final cachePath = query == null || query.isEmpty ? path : '$path?${Uri(queryParameters: query).query}';
    final cacheKey = method == 'GET' ? _cache.keyFor(cachePath) : null;
    if (method == 'GET' && Zone.current[_cacheOnly] == true) {
      final saved = await _cache.read(cacheKey);
      if (saved == null) throw _CacheMiss();
      return saved;
    }
    try {
      final result = await _send(method, path, body: body, query: query, timeout: timeout);
      online.value = true;
      if (method == 'GET') _cache.write(cacheKey, result);
      return result;
    } on ApiException catch (e) {
      if (e.status != 0) {
        online.value = true; // the server answered, just not with what we wanted
        rethrow;
      }
      online.value = false;
      // No connection: a read is answered from the copy saved on the phone, like a
      // messaging app showing your chats offline. Changes still fail (and say so).
      final saved = method == 'GET' ? await _cache.read(cacheKey) : null;
      if (saved != null) return saved;
      rethrow;
    }
  }

  Future<dynamic> _send(String method, String path,
      {Object? body, Map<String, String>? query, required Duration timeout}) async {
    final uri = Uri.parse('$baseUrl$path').replace(queryParameters: query);
    final headers = {'Authorization': 'Bearer ${await token()}', 'Content-Type': 'application/json'};
    final req = http.Request(method, uri)..headers.addAll(headers);
    if (body != null) req.body = jsonEncode(body);
    final http.Response res;
    try {
      res = await http.Response.fromStream(await _http.send(req).timeout(timeout));
    } on TimeoutException {
      throw ApiException(0, offlineMessage);
    } on http.ClientException {
      throw ApiException(0, offlineMessage);
    }
    dynamic decoded;
    try {
      decoded = res.body.isEmpty ? null : jsonDecode(res.body);
    } on FormatException {
      decoded = null;
    }
    if (res.statusCode >= 400) {
      final detail = decoded is Map ? decoded['detail'] : null;
      final message = detail is String
          ? detail
          : detail is List && detail.isNotEmpty && detail.first is Map
              ? 'Please check your input: ${(detail.first as Map)['msg']}'
              : 'Request failed (${res.statusCode})';
      throw ApiException(res.statusCode, message);
    }
    return decoded;
  }

  Session _session(Map<String, dynamic> j) => Session(
        profile: Profile.fromJson(j['profile']),
        mode: j['mode'] == 'corporate' ? AppMode.corporate : AppMode.personal,
        membership: j['membership'] == null ? null : Membership.fromJson(j['membership']),
        organization: j['organization'] == null ? null : Organization.fromJson(j['organization']),
        pstnCalls: (j['features'] as Map?)?['pstn_calls'] == true,
        inviteUrl: (j['features'] as Map?)?['invite_url'] as String?,
        push: (j['features'] as Map?)?['push'] == true,
        billing: (j['features'] as Map?)?['billing'] == true,
      );

  @override
  Future<Session> me() async => _session(await _req('GET', '/v1/me'));

  @override
  Future<CorporateLoginResult> corporateLogin(String corpCode, String employeeId, String pin) async {
    final j = await _req('POST', '/v1/corporate/login',
        body: {'corp_code': corpCode, 'employee_id': employeeId, 'pin': pin});
    return (
      corpSession: j['corp_session'] as String,
      session: await me(),
      held: [for (final h in j['held_calls'] as List) HeldCall.fromJson(h)],
    );
  }

  @override
  Future<List<HeldCall>> setMode(AppMode mode, {String? corpSession}) async {
    final j = await _req('POST', '/v1/presence', body: {'mode': enumWire(mode), 'corp_session': corpSession});
    return [for (final h in j['held_calls'] as List) HeldCall.fromJson(h)];
  }

  @override
  Future<List<Contact>> contacts() async => [for (final c in await _req('GET', '/v1/contacts')) Contact.fromJson(c)];

  @override
  Future<Contact> addContact({required String name, String? company, String? phone, String? email}) async =>
      Contact.fromJson(await _req('POST', '/v1/contacts', body: {'name': name, 'company': company, 'phone_e164': phone, if (email != null) 'email': email}));

  @override
  Future<List<CallRecord>> calls() async => [for (final c in await _req('GET', '/v1/calls')) CallRecord.fromJson(c)];

  @override
  Future<CallStart> startCall({bool pstn = false, String? calleeUserId, String? phone, String? contactId, String? displayName, bool video = false, String? scheduledCallId}) async =>
      CallStart.fromJson(await _req('POST', '/v1/calls', body: {
        'channel': pstn ? 'pstn' : 'app',
        'callee_user_id': calleeUserId,
        'phone': phone,
        'contact_id': contactId,
        'display_name': displayName,
        if (video) 'video': true,
        if (scheduledCallId != null) 'scheduled_call_id': scheduledCallId,
      }));

  @override
  Future<PlannedCall> planCall(String commitmentId, DateTime at, {bool video = false}) async => PlannedCall.fromJson(
      await _req('POST', '/v1/commitments/$commitmentId/call', body: {'at': at.toUtc().toIso8601String(), 'video': video}));

  @override
  Future<List<PlannedCall>> plannedCalls() async =>
      [for (final j in await _req('GET', '/v1/scheduled-calls')) PlannedCall.fromJson(j)];

  @override
  Future<PlannedCall> changePlannedCall(String id, Map<String, dynamic> change) async =>
      PlannedCall.fromJson(await _req('PATCH', '/v1/scheduled-calls/$id', body: change));

  @override
  Future<AcceptResult> acceptCall(String callId) async {
    final j = await _req('POST', '/v1/calls/$callId/accept');
    return (roomUrl: j['room_url'] as String, token: j['token'] as String, recorded: j['recorded'] as bool, disclosure: j['disclosure'] as String?);
  }

  @override
  Future<void> declineCall(String callId) => _req('POST', '/v1/calls/$callId/decline');

  @override
  Future<void> endCall(String callId) => _req('POST', '/v1/calls/$callId/end');

  @override
  Future<CallDetail> callDetail(String callId) async => CallDetail.fromJson(await _req('GET', '/v1/calls/$callId'));

  @override
  Future<CallDetail> submitReview(String callId,
          {required List<String> accept,
          required List<String> reject,
          Map<String, Map<String, dynamic>> edits = const {},
          List<Map<String, dynamic>> add = const []}) async =>
      CallDetail.fromJson(await _req('POST', '/v1/calls/$callId/review',
          body: {'accept': accept, 'reject': reject, 'edits': edits, 'add': add}));

  @override
  Future<List<Commitment>> commitments({bool team = false, String? memberId, String? status}) async => [
        for (final c in await _req('GET', '/v1/commitments', query: {
          'scope': team ? 'team' : 'mine',
          if (memberId != null) 'member_id': memberId,
          if (status != null) 'status': status,
        }))
          Commitment.fromJson(c)
      ];

  @override
  Future<Commitment> updateCommitment(String id, {CommitmentStatus? status, String? title, DateTime? dueAt, String? note}) async =>
      Commitment.fromJson(await _req('PATCH', '/v1/commitments/$id', body: {
        if (status != null) 'status': enumWire(status),
        if (title != null) 'title': title,
        if (dueAt != null) 'due_at': dueAt.toUtc().toIso8601String(),
        if (note != null) 'note': note,
      }));

  @override
  Future<void> comment(String id, String text) => _req('POST', '/v1/commitments/$id/comments', body: {'text': text});

  @override
  Future<void> nudge(String id) => _req('POST', '/v1/commitments/$id/nudge');

  @override
  Future<List<CommitmentEvent>> events(String id) async =>
      [for (final e in await _req('GET', '/v1/commitments/$id/events')) CommitmentEvent.fromJson(e)];

  @override
  Future<Dashboard> dashboard({int days = 30}) async =>
      Dashboard.fromJson(await _req('GET', '/v1/dashboard', query: {'days': '$days'}));

  @override
  Future<void> notifyChat(String conversationId, String messageId) =>
      _req('POST', '/v1/chats/$conversationId/notify', body: {'message_id': messageId});

  @override
  Future<void> registerDevice(String platform, String? pushToken) =>
      _req('POST', '/v1/devices', body: {'platform': platform, 'push_token': pushToken});

  Future<CorporateLoginResult> _corp(Map<String, dynamic> j) async => (
        corpSession: j['corp_session'] as String,
        session: await me(),
        held: [for (final h in (j['held_calls'] as List? ?? const [])) HeldCall.fromJson(h)],
      );

  @override
  Future<CorporateLoginResult> createCompany({required String name, required String pin, String? title}) async =>
      _corp(await _req('POST', '/v1/orgs', body: {'name': name, 'pin': pin, if (title != null && title.isNotEmpty) 'title': title}));

  @override
  Future<List<OrgInvite>> invites() async => [for (final j in await _req('GET', '/v1/me/invites')) OrgInvite.fromJson(j)];

  @override
  Future<CorporateLoginResult> joinCompany(String membershipId, String pin) async =>
      _corp(await _req('POST', '/v1/org/join', body: {'membership_id': membershipId, 'pin': pin}));

  @override
  Future<void> changeWorkPin(String currentPin, String newPin) =>
      _req('POST', '/v1/corporate/pin', body: {'current_pin': currentPin, 'new_pin': newPin});

  @override
  Future<CallStart> startMeeting(List<String> userIds, {bool video = false, String? scheduledCallId}) async =>
      CallStart.fromJson(await _req('POST', '/v1/meetings',
          body: {'user_ids': userIds, 'video': video, if (scheduledCallId != null) 'scheduled_call_id': scheduledCallId}));

  @override
  Future<Availability> myAvailability() async => Availability.fromJson(await _req('GET', '/v1/availability'));

  @override
  Future<Availability> saveAvailability(Availability a) async =>
      Availability.fromJson(await _req('PUT', '/v1/availability', body: a.toJson()));

  @override
  Future<void> saveBusy(List<(DateTime, DateTime)> busy) async => _req('PUT', '/v1/availability/busy', body: {
        'busy': [for (final (s, e) in busy) [s.toUtc().toIso8601String(), e.toUtc().toIso8601String()]],
      });

  @override
  Future<FreeCalendar> freeCalendar(String userId, {int minutes = 30}) async =>
      FreeCalendar.fromJson(await _req('GET', '/v1/users/$userId/calendar', query: {'minutes': '$minutes'}));

  @override
  Future<Appointment> book(String userId, {required DateTime start, required int minutes, required String kind, String? note}) async =>
      Appointment.fromJson(await _req('POST', '/v1/users/$userId/appointments', body: {
        'start': start.toUtc().toIso8601String(),
        'minutes': minutes,
        'kind': kind,
        if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
      }));

  @override
  Future<List<Appointment>> appointments() async =>
      [for (final j in await _req('GET', '/v1/appointments')) Appointment.fromJson(j)];

  @override
  Future<Appointment> answerAppointment(String id, String action) async =>
      Appointment.fromJson(await _req('PATCH', '/v1/appointments/$id', body: {'action': action}));

  @override
  Future<BillingSummary?> billing() async => BillingSummary(await _req('GET', '/v1/billing'));

  @override
  Future<(String, String)> startTopUp(String bundle, {bool saveCard = true}) async {
    final j = await _req('POST', '/v1/billing/topup', body: {'bundle': bundle, 'save_card': saveCard});
    return (j['reference'] as String, j['authorization_url'] as String);
  }

  @override
  Future<String> paymentStatus(String reference) async =>
      (await _req('GET', '/v1/billing/payments/$reference'))['status'] as String;

  @override
  Future<BillingSummary?> setAutoTopUp(bool on, {String? bundle}) async =>
      BillingSummary(await _req('POST', '/v1/billing/auto', body: {'on': on, if (bundle != null) 'bundle': bundle}));

  @override
  Future<BillingSummary?> forgetCard() async => BillingSummary(await _req('DELETE', '/v1/billing/card'));

  @override
  Future<List<Commitment>> scanChat(String conversationId) async {
    final j = await _req('POST', '/v1/chats/$conversationId/scan', timeout: const Duration(seconds: 60));
    return [for (final c in (j['found'] as List)) Commitment.fromJson(c)];
  }

  @override
  Future<Commitment> addCommitment({
    required String title,
    DateTime? dueAt,
    bool theirs = false,
    String? quote,
    String? conversationId,
    String? messageId,
    String? clientName,
  }) async =>
      Commitment.fromJson(await _req('POST', '/v1/commitments', body: {
        'title': title,
        if (dueAt != null) 'due_at': dueAt.toUtc().toIso8601String(),
        'owner': theirs ? 'client' : 'employee',
        if (quote != null) 'quote': quote,
        if (conversationId != null) 'conversation_id': conversationId,
        if (messageId != null) 'message_id': messageId,
        if (clientName != null) 'client_name': clientName,
      }));

  @override
  Future<void> updateCommitmentPriority(String id, String priority) =>
      _req('PATCH', '/v1/commitments/$id', body: {'priority': priority});

  @override
  Future<OrgOverview> orgOverview() async => OrgOverview.fromJson(await _req('GET', '/v1/org'));

  @override
  Future<void> updateOrg(Map<String, dynamic> patch) => _req('PATCH', '/v1/org', body: patch);

  @override
  Future<List<OrgMember>> orgMembers() async => [for (final j in await _req('GET', '/v1/org/members')) OrgMember.fromJson(j)];

  MemberCredentials _creds(Map<String, dynamic> j, String corpCode) =>
      MemberCredentials(member: OrgMember.fromJson(j['member']), corpCode: corpCode, tempPin: j['temp_pin']);

  @override
  Future<MemberCredentials> addMember(Map<String, dynamic> member) async {
    final j = await _req('POST', '/v1/org/members', body: member);
    return _creds(j, j['corp_code']);
  }

  @override
  Future<List<(MemberCredentials?, String?, String)>> addMembers(List<Map<String, dynamic>> members) async {
    final out = <(MemberCredentials?, String?, String)>[];
    for (var i = 0; i < members.length; i += 50) {     // batches, each well within the timeout
      final j = await _req('POST', '/v1/org/members/bulk',
          body: {'members': members.sublist(i, (i + 50).clamp(0, members.length))}, timeout: const Duration(seconds: 60));
      for (final r in j['results'] as List) {
        out.add(r['ok'] == true
            ? (_creds(r, j['corp_code']), null, r['member']['full_name'] as String)
            : (null, '${r['error']}', '${r['full_name']}'));
      }
    }
    return out;
  }

  @override
  Future<OrgMember> updateMember(String id, Map<String, dynamic> patch) async =>
      OrgMember.fromJson(await _req('PATCH', '/v1/org/members/$id', body: patch));

  @override
  Future<MemberCredentials> resetMemberPin(String id, {bool unlinkAccount = false}) async {
    final j = await _req('POST', '/v1/org/members/$id/reset-pin', body: {'unlink_account': unlinkAccount});
    return _creds(j, j['corp_code']);
  }

  @override
  Future<List<PlatformUser>> searchUsers(String q) async =>
      [for (final u in await _req('GET', '/v1/users/search', query: {'q': q})) PlatformUser.fromJson(u)];

  @override
  Future<Contact> addAppUser({required String name, required String userId}) async => Contact.fromJson(
      await _req('POST', '/v1/contacts', body: {'name': name, 'app_user_id': userId, 'is_client': false}));

  @override
  Future<String?> setMyPhone(String phone) async =>
      (await _req('PATCH', '/v1/me/settings', body: {'phone': phone, 'region': 'NG'}))['phone_e164'] as String?;

  @override
  Future<bool> setDiscoverable(bool on) async =>
      (await _req('PATCH', '/v1/me/settings', body: {'discoverable': on}))['discoverable'] as bool;

  @override
  Future<bool> setRecordPersonalCalls(bool on) async =>
      (await _req('PATCH', '/v1/me/settings', body: {'record_personal_calls': on}))['record_personal_calls'] as bool;

  @override
  Future<({int imported, int skipped, int onApp})> importContacts(List<Map<String, dynamic>> contacts) async {
    var imported = 0, skipped = 0, onApp = 0;
    // Small chunks so each request finishes well within the timeout, even for 10,000+ contacts.
    // The first chunk also re-links earlier imports to people who have joined since.
    for (var i = 0; i < contacts.length; i += 500) {
      final chunk = contacts.sublist(i, (i + 500).clamp(0, contacts.length));
      final r = await _req('POST', '/v1/contacts/import',
          body: {'contacts': chunk, 'default_region': 'NG', 'relink': i == 0}, timeout: const Duration(seconds: 90));
      imported += r['imported'] as int;
      skipped += r['skipped'] as int;
      onApp = r['on_app'] as int; // already the total across the user's contacts
    }
    return (imported: imported, skipped: skipped, onApp: onApp);
  }

  @override
  Future<void> reportProblem(String where, String message, {String? callId}) async {
    try {
      await _req('POST', '/v1/diagnostics', body: {'where': where, 'message': message, if (callId != null) 'call_id': callId});
    } catch (_) {
      // Diagnostics must never cause a second error.
    }
  }

  @override
  Future<void> flagMoment(String callId, int offsetMs) => _req('POST', '/v1/calls/$callId/flags', body: {'offset_ms': offsetMs});

  @override
  Future<List<IncomingCall>> ringing() async => [
        for (final j in await _req('GET', '/v1/calls/incoming'))
          IncomingCall(
            callId: j['call_id'] as String,
            callerName: (j['caller_name'] as String?) ?? 'Caller',
            recorded: j['recorded'] == true,
            video: j['video'] == true,
            group: j['group'] == true,
            mode: j['mode'] == 'corporate' ? AppMode.corporate : AppMode.personal,
            roomUrl: j['room_url'] as String?,
          )
      ];

  @override
  Future<void> simulateExtraction(String callId) => _req('POST', '/dev/calls/$callId/simulate');
}
