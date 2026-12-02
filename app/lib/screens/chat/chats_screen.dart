import 'dart:async';

import 'package:flutter/material.dart';

import '../../chat/chat_service.dart';
import '../../core/theme.dart';
import '../../models/models.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import 'chat_screen.dart';

/// The Chats tab: conversations, newest first, with unread counts and read ticks.
class ChatsScreen extends StatelessWidget {
  const ChatsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final chat = app.chat;
    if (chat == null) {
      return const Center(
        child: EmptyState(icon: Icons.chat_bubble_outline_rounded, title: 'Chat', body: 'Create an account to chat with people on Commit Call.'),
      );
    }
    return ListenableBuilder(
      listenable: chat,
      builder: (context, _) {
        final chats = chat.chats;
        return RefreshIndicator(
          onRefresh: chat.refreshChats,
          child: ListView(padding: const EdgeInsets.only(bottom: 110), children: [
            PageTitle(
              'Chats',
              trailing: IconButton.filledTonal(
                tooltip: 'New chat',
                onPressed: () => _newChat(context),
                icon: const Icon(Icons.edit_square),
              ),
            ),
            if (!chat.loaded)
              const Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator()))
            else if (chats.isEmpty)
              EmptyState(
                icon: Icons.forum_rounded,
                title: 'No chats yet',
                body: 'Message anyone on Commit Call, free.',
                action: FilledButton.icon(
                  onPressed: () => _newChat(context),
                  icon: const Icon(Icons.edit_square, size: 18),
                  label: const Text('Start a chat'),
                ),
              )
            else
              for (final c in chats) _ChatTile(c: c, myId: chat.myId),
          ]),
        );
      },
    );
  }
}

class _ChatTile extends StatelessWidget {
  const _ChatTile({required this.c, required this.myId});
  final ChatSummary c;
  final String myId;

  @override
  Widget build(BuildContext context) {
    final p = AppScope.of(context).palette;
    final mineLast = c.lastSenderId == myId;
    final read = mineLast && c.otherReadAt != null && c.lastAt != null && !c.lastAt!.isAfter(c.otherReadAt!);
    final unread = c.unread > 0 && !c.blocked;
    return InkWell(
      onTap: () => Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => ChatScreen(conversationId: c.id, otherId: c.otherId, otherName: c.otherName))),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
        child: Row(children: [
          Avatar(name: c.otherName, size: 50),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(c.otherName,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              const SizedBox(height: 3),
              Row(children: [
                if (mineLast) ...[
                  Icon(read ? Icons.done_all_rounded : Icons.done_rounded, size: 16, color: read ? const Color(0xFF7CC7FF) : AppColors.textFaint),
                  const SizedBox(width: 3),
                ],
                Expanded(
                  child: Text(
                    c.blocked ? 'Blocked' : (c.preview ?? ''),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 14, color: unread ? AppColors.text : AppColors.textDim, fontWeight: unread ? FontWeight.w600 : FontWeight.w400),
                  ),
                ),
              ]),
            ]),
          ),
          const SizedBox(width: 10),
          Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Text(c.lastAt == null ? '' : _when(c.lastAt!),
                style: TextStyle(fontSize: 12, color: unread ? p.accent : AppColors.textFaint, fontWeight: unread ? FontWeight.w700 : FontWeight.w400)),
            const SizedBox(height: 6),
            if (unread)
              Container(
                constraints: const BoxConstraints(minWidth: 22),
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(color: p.accent, borderRadius: BorderRadius.circular(99)),
                child: Text(c.unread > 99 ? '99+' : '${c.unread}',
                    textAlign: TextAlign.center, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: p.onAccent)),
              )
            else
              const SizedBox(height: 18),
          ]),
        ]),
      ),
    );
  }
}

String _when(DateTime t) {
  final now = DateTime.now();
  if (t.year == now.year && t.month == now.month && t.day == now.day) {
    return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }
  final days = DateTime(now.year, now.month, now.day).difference(DateTime(t.year, t.month, t.day)).inDays;
  if (days == 1) return 'Yesterday';
  if (days < 7) return const ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'][t.weekday - 1];
  return '${t.day}/${t.month}/${t.year % 100}';
}

/// Pick someone to message: your contacts on Commit Call, or search everyone.
Future<void> _newChat(BuildContext context) => showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => const _NewChatSheet(),
    );

class _NewChatSheet extends StatefulWidget {
  const _NewChatSheet();

  @override
  State<_NewChatSheet> createState() => _NewChatSheetState();
}

class _NewChatSheetState extends State<_NewChatSheet> {
  late final Future<List<Contact>> _contacts = AppScope.read(context).backend!.contacts();
  String _q = '';
  List<PlatformUser> _found = [];
  Timer? _debounce;

  void _search(String v) {
    setState(() => _q = v);
    _debounce?.cancel();
    if (v.trim().length < 2) {
      setState(() => _found = []);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 350), () async {
      try {
        final r = await AppScope.read(context).backend!.searchUsers(v.trim());
        if (mounted && _q == v) setState(() => _found = r);
      } catch (_) {}
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  void _open(String userId, String name) {
    Navigator.pop(context);
    openChatWith(context, userId: userId, name: name);
  }

  @override
  Widget build(BuildContext context) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: .8,
        maxChildSize: .95,
        builder: (context, scroll) => FutureBuilder<List<Contact>>(
          future: _contacts,
          builder: (context, snap) {
            final q = _q.trim().toLowerCase();
            final onApp = (snap.data ?? const <Contact>[])
                .where((c) => c.onApp && (q.isEmpty || c.name.toLowerCase().contains(q)))
                .toList();
            final known = {for (final c in onApp) c.appUserId};
            final others = _found.where((u) => !known.contains(u.userId)).toList();
            return ListView(controller: scroll, padding: const EdgeInsets.fromLTRB(16, 0, 16, 24), children: [
              Text('New chat', style: AppType.display(22, weight: FontWeight.w600)),
              const SizedBox(height: 12),
              TextField(
                autofocus: false,
                onChanged: _search,
                decoration: const InputDecoration(hintText: 'Search name, number or email', prefixIcon: Icon(Icons.search_rounded)),
              ),
              const SizedBox(height: 8),
              if (!snap.hasData) const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator())),
              if (snap.hasData && onApp.isEmpty && others.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(20),
                  child: Text(q.length < 2 ? 'None of your contacts are on Commit Call yet. Search to find people.' : 'No one found.',
                      textAlign: TextAlign.center, style: const TextStyle(color: AppColors.textDim)),
                ),
              for (final c in onApp)
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  leading: Avatar(name: c.name),
                  title: Text(c.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: const Text('Contact'),
                  onTap: () => _open(c.appUserId!, c.name),
                ),
              if (others.isNotEmpty) const SectionLabel('On Commit Call', padding: EdgeInsets.fromLTRB(4, 16, 4, 6)),
              for (final u in others)
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  leading: Avatar(name: u.fullName),
                  title: Text(u.fullName, style: const TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text(u.emailHint ?? ''),
                  onTap: () => _open(u.userId, u.fullName),
                ),
            ]);
          },
        ),
      );
}
