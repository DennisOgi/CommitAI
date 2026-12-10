import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../data/backend.dart';
import '../../core/theme.dart';
import '../../models/models.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import '../../widgets/tiles.dart';
import '../call/call_actions.dart';
import '../call/call_detail_screen.dart';
import '../chat/chat_screen.dart';
import 'invite.dart';
import '../commitments/commitment_detail_screen.dart';

/// Everything you can do with someone, from a tap on their name: call (app or phone),
/// message (SMS / WhatsApp), see the commitments between you, open the call, save them.
Future<void> showPersonSheet(
  BuildContext context, {
  required String name,
  String? phone,
  String? userId,
  String? contactId,
  String? callId,
  bool callHasDetail = false,
  bool isClient = false,
}) {
  // Loaded once per opening (not on every rebuild while the sheet is dragged).
  final b = AppScope.read(context).backend!;
  // The saved copy first (instant), then the fresh one from the server.
  Stream<(List<Commitment>, List<CallRecord>)> data() async* {
    Future<(List<Commitment>, List<CallRecord>)> both(Backend x) async {
      final r = await Future.wait<Object>([x.commitments(), x.calls()]);
      return (r[0] as List<Commitment>, r[1] as List<CallRecord>);
    }

    final saved = await b.cachedOnly(both);
    if (saved != null) yield saved;
    try {
      yield await both(b);
    } catch (e) {
      if (saved == null) rethrow; // offline but we have the saved copy: keep showing it
    }
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _PersonSheet(
      data: data(),
      name: name,
      phone: phone,
      userId: userId,
      contactId: contactId,
      callId: callId,
      callHasDetail: callHasDetail,
      isClient: isClient,
    ),
  );
}

class _PersonSheet extends StatelessWidget {
  const _PersonSheet({
    required this.data,
    required this.name,
    this.phone,
    this.userId,
    this.contactId,
    this.callId,
    this.callHasDetail = false,
    this.isClient = false,
  });
  final Stream<(List<Commitment>, List<CallRecord>)> data;
  final String name;
  final String? phone;
  final String? userId;
  final String? contactId;
  final String? callId;
  final bool callHasDetail;
  final bool isClient;

  /// Call -> how: Commit Call (internet voice), video, or the phone network (mobile / landline).
  Future<void> _callOptions(BuildContext context) {
    final app = AppScope.read(context);
    final onApp = userId != null;
    final root = Navigator.of(context);
    void go(VoidCallback f) {
      Navigator.pop(context); // the options
      root.pop(); // this sheet
      f();
    }

    Widget option(IconData icon, String title, String subtitle, VoidCallback? onTap) => ListTile(
          enabled: onTap != null,
          leading: CircleAvatar(
            backgroundColor: (onTap == null ? AppColors.textFaint : app.palette.accent).withValues(alpha: .14),
            child: Icon(icon, color: onTap == null ? AppColors.textFaint : app.palette.accent),
          ),
          title: Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
          subtitle: Text(subtitle),
          onTap: onTap,
        );

    return showModalBottomSheet<void>(
      context: context,
      builder: (_) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text('Call ${name.split(' ').first}', style: AppType.display(20, weight: FontWeight.w600)),
            ),
            option(Icons.wifi_calling_3_rounded, 'Commit Call', onApp ? 'Voice over the internet \u00b7 free' : 'Not on Commit Call yet',
                onApp ? () => go(() => placeCall(context, name: name, calleeUserId: userId, contactId: contactId, isClient: isClient)) : null),
            option(Icons.videocam_rounded, 'Video call', onApp ? 'Face to face \u00b7 free' : 'Not on Commit Call yet',
                onApp ? () => go(() => placeCall(context, name: name, calleeUserId: userId, contactId: contactId, isClient: isClient, video: true)) : null),
          ]),
        ),
      ),
    );
  }

  /// Message someone who isn't on Commit Call: invite them by SMS or WhatsApp.
  Future<void> _inviteOptions(BuildContext context, String digits) {
    final invite = inviteMessage(AppScope.read(context));
    return showModalBottomSheet<void>(
      context: context,
      builder: (s) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Text('${name.split(' ').first} isn\u2019t on Commit Call yet', style: AppType.display(20, weight: FontWeight.w600)),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text('Invite them to chat here for free.', style: TextStyle(color: AppColors.textDim)),
            ),
            if (phone != null)
              ListTile(
                leading: const Icon(Icons.sms_rounded),
                title: const Text('Invite by SMS'),
                onTap: () => openSms([phone!], invite),
              ),
            if (whatsappDigits(phone) != null)
              ListTile(
                leading: const Icon(Icons.chat_rounded),
                title: const Text('Invite on WhatsApp'),
                onTap: () async {
                  if (!await openWhatsApp(phone, invite) && context.mounted) {
                    toast(context, 'WhatsApp isn\u2019t installed on this phone.', icon: Icons.error_outline_rounded);
                  }
                },
              ),
            ListTile(
              leading: const Icon(Icons.group_add_rounded),
              title: const Text('Invite more friends'),
              subtitle: const Text('Pick from your contacts'),
              onTap: () {
                Navigator.pop(s);
                Navigator.of(context, rootNavigator: true).push(MaterialPageRoute(builder: (_) => const InviteScreen()));
              },
            ),
            if (phone == null)
              const ListTile(leading: Icon(Icons.info_outline_rounded), title: Text('Add their phone number to invite them.')),
          ]),
        ),
      ),
    );
  }



  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final digits = (phone ?? '').replaceAll(RegExp(r'[^0-9]'), '');
    final first = name.split(' ').first;
    void close() => Navigator.pop(context);
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: .62,
      minChildSize: .4,
      maxChildSize: .92,
      builder: (context, scroll) => ListView(controller: scroll, padding: const EdgeInsets.fromLTRB(20, 0, 20, 24), children: [
        Center(child: Avatar(name: name, size: 64)),
        const SizedBox(height: 10),
        Text(name, textAlign: TextAlign.center, style: AppType.display(24, weight: FontWeight.w600)),
        if (phone != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(prettyPhone(phone), textAlign: TextAlign.center, style: AppType.mono(13, color: AppColors.textDim)),
          ),
        if (userId != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Center(child: Pill('On Commit Call', color: app.palette.accent, dense: true, icon: Icons.verified_rounded)),
          ),
        const SizedBox(height: 18),
        // Calls (voice / video), then Messages, then Meetings.
        Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
          _Action(Icons.call_rounded, 'Call', () => _callOptions(context)),
          _Action(Icons.chat_bubble_rounded, 'Message', () {
            if (userId != null) {
              close();
              openChatWith(context, userId: userId!, name: name);
            } else {
              _inviteOptions(context, digits);
            }
          }),
          _Action(Icons.groups_rounded, 'Meeting', () {
            if (userId == null) {
              _inviteOptions(context, digits);
              return;
            }
            close();
            showMeetingSheet(context, firstUserId: userId!, firstName: name);
          }),
        ]),
        const SizedBox(height: 22),
        SectionLabel('Commitments with $first', padding: const EdgeInsets.fromLTRB(0, 0, 0, 8)),
        StreamBuilder<(List<Commitment>, List<CallRecord>)>(
          // Commitments made on any call with this person: same account, same number, or same name.
          stream: data,
          builder: (context, snap) {
            if (snap.hasError) {
              return const Text('Couldn’t load commitments.', style: TextStyle(color: AppColors.textDim));
            }
            if (!snap.hasData) {
              return const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator(strokeWidth: 2)));
            }
            final (all, calls) = snap.data!;
            final lower = name.toLowerCase();
            final theirCalls = {
              if (callId != null) callId!,
              for (final k in calls)
                if ((userId != null && k.counterpartUserId == userId) ||
                    (phone != null && k.counterpartNumber == phone) ||
                    k.counterpartName.toLowerCase() == lower)
                  k.id,
            };
            final mine = all.where((c) => theirCalls.contains(c.callId) || (c.clientName ?? '').toLowerCase() == lower).toList();
            if (mine.isEmpty) {
              return Text('Nothing yet. Commitments made on calls with $first will show here.',
                  style: const TextStyle(color: AppColors.textDim, fontSize: 13.5));
            }
            return Column(children: [
              for (final c in mine.take(6))
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: CommitmentTile(
                    c: c,
                    onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => CommitmentDetailScreen(commitment: c))),
                  ),
                ),
            ]);
          },
        ),
        const SizedBox(height: 8),
        if (callId != null && callHasDetail)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.receipt_long_rounded),
            title: const Text('Call details and transcript'),
            onTap: () {
              close();
              Navigator.of(context).push(MaterialPageRoute(builder: (_) => CallDetailScreen(callId: callId!)));
            },
          ),
        if (contactId == null && (userId != null || phone != null))
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.person_add_alt_1_rounded),
            title: const Text('Save to contacts'),
            onTap: () async {
              try {
                if (userId != null) {
                  await app.backend!.addAppUser(name: name, userId: userId!);
                } else {
                  await app.backend!.addContact(name: name, phone: phone);
                }
                if (context.mounted) {
                  close();
                  toast(context, '$first saved', icon: Icons.check_rounded);
                  app.refresh();
                }
              } catch (e) {
                if (context.mounted) toast(context, '$e', icon: Icons.error_outline_rounded);
              }
            },
          ),
      ]),
    );
  }
}

/// Start a meeting with up to 5 people on Commit Call, voice or video. [firstUserId] comes
/// ticked (from someone's profile); from the bottom bar nobody is ticked yet.
Future<void> showMeetingSheet(BuildContext context, {String? firstUserId, String? firstName}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _MeetingSheet(firstUserId: firstUserId, firstName: firstName),
    );

class _MeetingSheet extends StatefulWidget {
  const _MeetingSheet({this.firstUserId, this.firstName});
  final String? firstUserId;
  final String? firstName;

  @override
  State<_MeetingSheet> createState() => _MeetingSheetState();
}

class _MeetingSheetState extends State<_MeetingSheet> {
  static const _max = 5;
  late final Map<String, String> _picked = {
    if (widget.firstUserId != null) widget.firstUserId!: widget.firstName ?? 'Commit Call user',
  };
  late final Future<List<Contact>> _contacts = AppScope.read(context).backend!.contacts();
  List<PlatformUser> _found = [];
  String _q = '';
  bool _video = false;

  Future<void> _search(String v) async {
    setState(() => _q = v);
    if (v.trim().length < 2) {
      setState(() => _found = []);
      return;
    }
    try {
      final r = await AppScope.read(context).backend!.searchUsers(v.trim());
      if (mounted && _q == v) setState(() => _found = r);
    } catch (_) {}
  }

  void _toggle(String id, String name) {
    setState(() {
      if (_picked.containsKey(id)) {
        _picked.remove(id);
      } else if (_picked.length < _max) {
        _picked[id] = name;
      } else {
        toast(context, 'A meeting can have up to $_max people besides you.', icon: Icons.info_outline_rounded);
      }
    });
  }

  Widget _row(String id, String name, String subtitle) => CheckboxListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 4),
        value: _picked.containsKey(id),
        onChanged: (_) => _toggle(id, name),
        secondary: Avatar(name: name),
        title: Text(name, style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Text(subtitle),
      );

  @override
  Widget build(BuildContext context) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: .85,
        maxChildSize: .95,
        builder: (context, scroll) => Column(children: [
          Expanded(
            child: FutureBuilder<List<Contact>>(
              future: _contacts,
              builder: (context, snap) {
                final q = _q.trim().toLowerCase();
                final onApp = (snap.data ?? const <Contact>[])
                    .where((c) => c.onApp && c.appUserId != widget.firstUserId && (q.isEmpty || c.name.toLowerCase().contains(q)))
                    .toList();
                final known = {widget.firstUserId, for (final c in onApp) c.appUserId};
                final others = _found.where((u) => !known.contains(u.userId)).toList();
                return ListView(controller: scroll, padding: const EdgeInsets.fromLTRB(16, 0, 16, 12), children: [
                  Text('New meeting', style: AppType.display(22, weight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  Text('${_picked.length} of $_max invited · free on Commit Call', style: const TextStyle(color: AppColors.textDim)),
                  const SizedBox(height: 12),
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: false, label: Text('Voice'), icon: Icon(Icons.call_rounded, size: 18)),
                      ButtonSegment(value: true, label: Text('Video'), icon: Icon(Icons.videocam_rounded, size: 18)),
                    ],
                    selected: {_video},
                    showSelectedIcon: false,
                    onSelectionChanged: (v) => setState(() => _video = v.first),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    onChanged: _search,
                    decoration: const InputDecoration(hintText: 'Add people: name, number or email', prefixIcon: Icon(Icons.person_search_rounded)),
                  ),
                  const SizedBox(height: 6),
                  if (widget.firstUserId != null) _row(widget.firstUserId!, widget.firstName ?? 'Commit Call user', 'Invited'),
                  if (snap.hasData && onApp.isEmpty && others.isEmpty && q.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(16),
                      child: Text('None of your contacts are on Commit Call yet. Search by name, number or email above.',
                          textAlign: TextAlign.center, style: TextStyle(color: AppColors.textDim)),
                    ),
                  if (!snap.hasData) const Padding(padding: EdgeInsets.all(20), child: Center(child: CircularProgressIndicator())),
                  for (final c in onApp) _row(c.appUserId!, c.name, 'Contact'),
                  for (final u in others) _row(u.userId, u.fullName, u.emailHint ?? 'On Commit Call'),
                  for (final e in _picked.entries.where((e) => e.key != widget.firstUserId && !onApp.any((c) => c.appUserId == e.key) && !others.any((u) => u.userId == e.key)))
                    _row(e.key, e.value, 'Invited'),
                ]);
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: SizedBox(
                width: double.infinity,
                height: 52,
                child: FilledButton.icon(
                  onPressed: _picked.isEmpty
                      ? null
                      : () {
                          final names = _picked.values.map((n) => n.split(' ').first).toList();
                          final title = names.length == 1 ? 'Meeting with ${names.first}' : 'Meeting with ${names.take(3).join(', ')}${names.length > 3 ? ' +${names.length - 3}' : ''}';
                          Navigator.pop(context);
                          placeMeeting(context, title: title, userIds: _picked.keys.toList(), video: _video);
                        },
                  icon: Icon(_video ? Icons.videocam_rounded : Icons.groups_rounded),
                  label: Text('Start ${_video ? 'video ' : ''}meeting'),
                ),
              ),
            ),
          ),
        ]),
      );
}

class _Action extends StatelessWidget {
  const _Action(this.icon, this.label, this.onTap);
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = AppScope.of(context).palette.accent;
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Column(children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(color: accent.withValues(alpha: .14), shape: BoxShape.circle),
            child: Icon(icon, color: accent),
          ),
          const SizedBox(height: 6),
          Text(label, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
        ]),
      ),
    );
  }
}

/// A meeting in Recents: who was in it, and what to do next (message or call one of them,
/// or meet again with the same people).
Future<void> showMeetingRecentSheet(BuildContext context, CallRecord call,
        {bool hasDetail = false}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (s) {
        final app = AppScope.of(s);
        final accent = app.palette.accent;
        final people = call.participants;
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: .55,
          minChildSize: .35,
          maxChildSize: .9,
          builder: (context, scroll) => ListView(
              controller: scroll,
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
              children: [
                Center(
                  child: Container(
                    width: 64,
                    height: 64,
                    decoration: BoxDecoration(
                        color: accent.withValues(alpha: .14),
                        shape: BoxShape.circle),
                    child: Icon(
                        call.video
                            ? Icons.video_camera_front_rounded
                            : Icons.groups_rounded,
                        color: accent,
                        size: 30),
                  ),
                ),
                const SizedBox(height: 10),
                Text(call.counterpartName,
                    textAlign: TextAlign.center,
                    style: AppType.display(22, weight: FontWeight.w600)),
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    [
                      whenLabel(call.startedAt),
                      if (call.length != null) duration(call.length!),
                      '${people.length + 1} people'
                    ].join(' · '),
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: AppColors.textDim),
                  ),
                ),
                const SizedBox(height: 16),
                if (people.isNotEmpty)
                  FilledButton.icon(
                    onPressed: () {
                      Navigator.pop(s);
                      placeMeeting(context,
                          title: call.counterpartName,
                          userIds: [for (final p in people) p.userId],
                          video: call.video);
                    },
                    icon: const Icon(Icons.groups_rounded),
                    label: const Text('Meet again'),
                  ),
                const SizedBox(height: 8),
                const SectionLabel('In this meeting',
                    padding: EdgeInsets.fromLTRB(0, 14, 0, 6)),
                if (people.isEmpty)
                  const Text(
                      'The people in this meeting aren’t on Commit Call any more.',
                      style: TextStyle(color: AppColors.textDim)),
                for (final p in people)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Avatar(name: p.name),
                    title: Text(p.name,
                        style: const TextStyle(fontWeight: FontWeight.w600)),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      IconButton(
                        tooltip: 'Message ${p.name.split(' ').first}',
                        icon: Icon(Icons.chat_bubble_rounded, color: accent),
                        onPressed: () {
                          Navigator.pop(s);
                          openChatWith(context, userId: p.userId, name: p.name);
                        },
                      ),
                      IconButton(
                        tooltip: 'Call ${p.name.split(' ').first}',
                        icon: Icon(Icons.call_rounded, color: accent),
                        onPressed: () {
                          Navigator.pop(s);
                          placeCall(context,
                              name: p.name, calleeUserId: p.userId);
                        },
                      ),
                    ]),
                    onTap: () {
                      Navigator.pop(s);
                      showPersonSheet(context, name: p.name, userId: p.userId);
                    },
                  ),
                if (hasDetail)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.receipt_long_rounded),
                    title: const Text('Meeting details and transcript'),
                    onTap: () {
                      Navigator.pop(s);
                      Navigator.of(context).push(MaterialPageRoute(
                          builder: (_) => CallDetailScreen(callId: call.id)));
                    },
                  ),
              ]),
        );
      },
    );
