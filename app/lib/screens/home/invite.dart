import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../models/models.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';

/// Shown under Calls / Chats / Meetings, and sent as the invite.
const commitNotice = 'Let’s talk, chat and hold virtual meetings on CommitCall app so we can keep track of all that we agree: Download the app and sign up now.';

/// The invite text, with the download link when one is set on the server (INVITE_URL).
String inviteMessage(AppState app) {
  final url = app.session?.inviteUrl;
  return url != null && url.isNotEmpty ? '$commitNotice $url' : commitNotice;
}

/// International digits for WhatsApp ("0803 123 4567" -> "2348031234567"). WhatsApp only
/// recognises full international numbers; a local one opens as "not on WhatsApp".
String? whatsappDigits(String? phone, {String countryCode = '234'}) {
  if (phone == null) return null;
  var d = phone.replaceAll(RegExp(r'[^0-9]'), '');
  if (d.isEmpty) return null;
  if (d.startsWith('00')) d = d.substring(2);
  if (!phone.trim().startsWith('+') && d.startsWith('0')) d = '$countryCode${d.substring(1)}';
  return d.length >= 10 ? d : null;
}

/// Open WhatsApp with a message ready for [phone] (or the share picker when [phone] is null).
Future<bool> openWhatsApp(String? phone, String text) async {
  final digits = whatsappDigits(phone);
  final app = Uri.parse(digits == null
      ? 'whatsapp://send?text=${Uri.encodeComponent(text)}'
      : 'whatsapp://send?phone=$digits&text=${Uri.encodeComponent(text)}');
  try {
    if (await launchUrl(app, mode: LaunchMode.externalApplication)) return true;
  } catch (_) {}
  // WhatsApp app not found: the web link (which offers to open or install it).
  final web = Uri.parse(digits == null
      ? 'https://wa.me/?text=${Uri.encodeComponent(text)}'
      : 'https://wa.me/$digits?text=${Uri.encodeComponent(text)}');
  try {
    return await launchUrl(web, mode: LaunchMode.externalApplication);
  } catch (_) {
    return false;
  }
}

/// One SMS to several people at once.
Future<bool> openSms(List<String> phones, String text) async {
  try {
    return await launchUrl(Uri(scheme: 'sms', path: phones.join(','), queryParameters: {'body': text}),
        mode: LaunchMode.externalApplication);
  } catch (_) {
    return false;
  }
}

/// "Invite friends": tick contacts who aren't on Commit Call yet, then invite them by SMS (all at
/// once) or WhatsApp (one after another: WhatsApp doesn't let apps message several people at once).
class InviteScreen extends StatefulWidget {
  const InviteScreen({super.key});

  @override
  State<InviteScreen> createState() => _InviteScreenState();
}

class _InviteScreenState extends State<InviteScreen> with WidgetsBindingObserver {
  late final Future<List<Contact>> _contacts = AppScope.read(context).backend!.contacts();
  final Set<String> _picked = {};
  final Set<String> _sent = {};
  String _q = '';
  String? _waiting; // sent to WhatsApp; marked done when the user comes back

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _waiting != null) {
      setState(() {
        _sent.add(_waiting!);
        _waiting = null;
      });
    }
  }

  Future<void> _whatsappNext(List<Contact> picked) async {
    final next = picked.where((c) => !_sent.contains(c.id)).firstOrNull;
    if (next == null) return;
    _waiting = next.id;
    final ok = await openWhatsApp(next.phone, inviteMessage(AppScope.read(context)));
    if (!ok && mounted) {
      _waiting = null;
      toast(context, 'WhatsApp isn’t installed on this phone.', icon: Icons.error_outline_rounded);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Invite friends')),
      body: FutureBuilder<List<Contact>>(
        future: _contacts,
        builder: (context, snap) {
          if (!snap.hasData) return const Center(child: CircularProgressIndicator());
          final q = _q.toLowerCase();
          final candidates = snap.data!.where((c) => !c.onApp && c.phone != null).toList();
          final shown = candidates.where((c) => q.isEmpty || c.name.toLowerCase().contains(q) || (c.phone ?? '').contains(q)).toList();
          final picked = candidates.where((c) => _picked.contains(c.id)).toList();
          final allShownPicked = shown.isNotEmpty && shown.every((c) => _picked.contains(c.id));
          final left = picked.where((c) => !_sent.contains(c.id)).length;
          return Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: TextField(
                onChanged: (v) => setState(() => _q = v),
                decoration: const InputDecoration(hintText: 'Search contacts', prefixIcon: Icon(Icons.search_rounded)),
              ),
            ),
            CheckboxListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 20),
              value: allShownPicked,
              onChanged: shown.isEmpty
                  ? null
                  : (v) => setState(() => v == true ? _picked.addAll(shown.map((c) => c.id)) : _picked.removeAll(shown.map((c) => c.id))),
              title: Text('Select all${q.isEmpty ? '' : ' shown'} (${shown.length})', style: const TextStyle(fontWeight: FontWeight.w700)),
            ),
            const Divider(height: 1),
            Expanded(
              child: shown.isEmpty
                  ? const Center(child: Text('Everyone you know is already on Commit Call, or no contacts match.', style: TextStyle(color: AppColors.textDim)))
                  : ListView.builder(
                      itemCount: shown.length,
                      itemBuilder: (context, i) {
                        final c = shown[i];
                        final sent = _sent.contains(c.id);
                        return CheckboxListTile(
                          contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                          value: _picked.contains(c.id),
                          onChanged: (v) => setState(() => v == true ? _picked.add(c.id) : _picked.remove(c.id)),
                          secondary: Avatar(name: c.name),
                          title: Text(c.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                          subtitle: Text(sent ? 'Invited on WhatsApp' : prettyPhone(c.phone),
                              style: TextStyle(color: sent ? AppColors.success : AppColors.textDim)),
                        );
                      },
                    ),
            ),
            if (picked.isNotEmpty)
              SafeArea(
                top: false,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                  decoration: const BoxDecoration(color: AppColors.surface, border: Border(top: BorderSide(color: AppColors.outline))),
                  child: Row(children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () async {
                          final ok = await openSms([for (final c in picked) c.phone!], inviteMessage(app));
                          if (!ok && context.mounted) toast(context, 'No messaging app found.', icon: Icons.error_outline_rounded);
                        },
                        icon: const Icon(Icons.sms_rounded),
                        label: Text('SMS (${picked.length})'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: left == 0 ? null : () => _whatsappNext(picked),
                        icon: const Icon(Icons.chat_rounded),
                        label: Text(left == 0
                            ? 'All sent'
                            : picked.length == 1
                                ? 'WhatsApp'
                                : 'WhatsApp ${picked.length - left + 1}/${picked.length}'),
                      ),
                    ),
                  ]),
                ),
              ),
          ]);
        },
      ),
    );
  }
}


/// Someone isn't on Commit Call: invite them, with the message shown first.
/// SMS goes from the user's own phone (their airtime pays for it); WhatsApp uses data.
Future<void> showInviteSheet(BuildContext context, {required String name, String? phone}) {
  final app = AppScope.read(context);
  final text = inviteMessage(app);
  final first = name.split(' ').first;
  final accent = Theme.of(context).colorScheme.primary;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (s) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('$first isn\u2019t on Commit Call yet', style: AppType.display(20, weight: FontWeight.w600)),
          const SizedBox(height: 4),
          const Text('Send them this invite to chat with you:', style: TextStyle(color: AppColors.textDim)),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: AppColors.surfaceHigh, borderRadius: BorderRadius.circular(14)),
            child: Text(text, style: const TextStyle(fontSize: 13.5, height: 1.4)),
          ),
          const SizedBox(height: 8),
          if (phone != null)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: CircleAvatar(backgroundColor: accent.withValues(alpha: .14), child: Icon(Icons.sms_rounded, color: accent)),
              title: const Text('Send by SMS', style: TextStyle(fontWeight: FontWeight.w700)),
              subtitle: const Text('From your phone \u00b7 your network\u2019s SMS rate is charged to your airtime'),
              onTap: () async {
                Navigator.pop(s);
                if (!await openSms([phone], text) && context.mounted) {
                  toast(context, 'No messaging app found on this phone.', icon: Icons.error_outline_rounded);
                }
              },
            ),
          if (whatsappDigits(phone) != null)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: CircleAvatar(backgroundColor: accent.withValues(alpha: .14), child: Icon(Icons.chat_rounded, color: accent)),
              title: const Text('Send on WhatsApp', style: TextStyle(fontWeight: FontWeight.w700)),
              subtitle: const Text('Uses your internet data'),
              onTap: () async {
                Navigator.pop(s);
                if (!await openWhatsApp(phone, text) && context.mounted) {
                  toast(context, 'WhatsApp isn\u2019t installed on this phone.', icon: Icons.error_outline_rounded);
                }
              },
            ),
          if (phone == null)
            const ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.info_outline_rounded),
              title: Text('Add their phone number to invite them.'),
            ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.group_add_rounded),
            title: const Text('Invite more people'),
            subtitle: const Text('Pick several from your contacts'),
            onTap: () {
              Navigator.pop(s);
              Navigator.of(context, rootNavigator: true).push(MaterialPageRoute(builder: (_) => const InviteScreen()));
            },
          ),
        ]),
      ),
    ),
  );
}
