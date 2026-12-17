import 'package:flutter/material.dart';

import '../../core/theme.dart';
import '../../state/app_state.dart';
import 'in_call_screen.dart';

/// "Voice or video?" for someone on Commit Call, then call them that way.
Future<void> showCallChoice(BuildContext context,
    {required String name, required String userId, String? contactId, bool isClient = false}) {
  final accent = Theme.of(context).colorScheme.primary;
  Widget option(BuildContext sheet, IconData icon, String title, String subtitle, bool video) => ListTile(
        leading: CircleAvatar(backgroundColor: accent.withValues(alpha: .14), child: Icon(icon, color: accent)),
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
        subtitle: Text(subtitle),
        onTap: () {
          Navigator.pop(sheet);
          placeCall(context, name: name, calleeUserId: userId, contactId: contactId, isClient: isClient, video: video);
        },
      );
  return showModalBottomSheet<void>(
    context: context,
    builder: (sheet) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text('Call ${name.split(' ').first}', style: AppType.display(20, weight: FontWeight.w600)),
          ),
          option(sheet, Icons.call_rounded, 'Voice call',
              AppScope.read(context).session?.billing == true ? 'Over the internet · uses your minutes' : 'Over the internet \u00b7 free', false),
          option(sheet, Icons.videocam_rounded, 'Video call', 'Face to face \u00b7 free', true),
        ]),
      ),
    ),
  );
}

/// Start a meeting (conference call) and open the call screen.
Future<void> placeMeeting(BuildContext context,
    {required String title, required List<String> userIds, bool video = false, String? scheduledCallId}) async {
  final app = AppScope.read(context);
  final calls = app.calls!;
  if (calls.busy) return;
  final nav = Navigator.of(context);
  nav.push(MaterialPageRoute(fullscreenDialog: true, builder: (_) => const InCallScreen()));
  await calls.startMeeting(title: title, userIds: userIds, video: video, scheduledCallId: scheduledCallId);
}

/// "Calls to regular phone numbers are coming soon."
Future<void> showPhoneCallsComingSoon(BuildContext context, {String? name}) => showDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        icon: const Icon(Icons.schedule_rounded, size: 34),
        title: const Text('Phone calls coming soon'),
        content: Text(
          '${name != null && name.isNotEmpty && !name.startsWith('+') ? '$name isn’t on Commit Call yet. ' : ''}'
          'Calling regular mobile and landline numbers is coming soon. Until then you can call anyone on Commit Call for free.',
          textAlign: TextAlign.center,
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(d), child: const Text('OK'))],
      ),
    );

/// Opens the in-call screen and dials. If the callee can't take the call
/// (they're in Work mode, or off duty), shows why instead of ringing forever.
Future<void> placeCall(
  BuildContext context, {
  required String name,
  String? detail,
  bool pstn = false,
  String? phone,
  String? calleeUserId,
  String? contactId,
  bool isClient = false,
  bool video = false,
  String? scheduledCallId,
}) async {
  final app = AppScope.read(context);
  final calls = app.calls!;
  if (calls.busy) return;
  if (pstn && !app.pstnCalls) {
    // Calls to regular numbers aren't switched on yet. If that number belongs to someone on
    // Commit Call, call them on the app instead (free); otherwise explain.
    String? userId;
    if (phone != null) {
      try {
        final hits = await app.backend!.searchUsers(phone);
        if (hits.length == 1) userId = hits.first.userId;
      } catch (_) {}
    }
    if (!context.mounted) return;
    if (userId == null) {
      await showPhoneCallsComingSoon(context, name: name);
      return;
    }
    pstn = false;
    calleeUserId = userId;
  }
  final nav = Navigator.of(context);
  nav.push(MaterialPageRoute(fullscreenDialog: true, builder: (_) => const InCallScreen()));
  final blocked = await calls.dial(
    name: name,
    detail: detail,
    pstn: pstn,
    phone: phone,
    calleeUserId: calleeUserId,
    contactId: contactId,
    isClient: isClient,
    video: video,
    scheduledCallId: scheduledCallId,
  );
  if (blocked != null && calls.phase.index <= 1 && context.mounted) {
    nav.pop();
    calls.dismiss();
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.surface,
        icon: const Icon(Icons.do_not_disturb_on_rounded, color: AppColors.warning, size: 36),
        title: Text(blocked.toLowerCase().contains('microphone') ? 'Microphone needed' : '$name can\'t take this call'),
        content: Text(blocked, textAlign: TextAlign.center),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
      ),
    );
    app.refresh();
  }
}
