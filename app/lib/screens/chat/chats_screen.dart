import 'dart:async';

import 'package:flutter/material.dart';

import '../../chat/chat_service.dart';
import '../../core/theme.dart';
import '../../models/models.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import '../../core/format.dart';
import '../home/invite.dart';
import 'chat_screen.dart';

/// The Chats tab: conversations, newest first, with unread counts and read ticks, and a search
/// bar that finds chats, words in messages, people on Commit Call, and contacts to invite.
class ChatsScreen extends StatefulWidget {
  const ChatsScreen({super.key});

  @override
  State<ChatsScreen> createState() => _ChatsScreenState();
}

class _ChatsScreenState extends State<ChatsScreen> {
  final _search = TextEditingController();
  String _q = '';
  Timer? _debounce;
  List<ChatMessage> _messages = [];
  List<PlatformUser> _people = [];
  List<Contact>? _contacts;
  bool _searching = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _onQuery(String v) {
    setState(() => _q = v);
    _debounce?.cancel();
    final q = v.trim();
    if (q.length < 2) {
      setState(() {
        _messages = [];
        _people = [];
        _searching = false;
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 300), () => _run(q));
  }

  Future<void> _run(String q) async {
    final app = AppScope.read(context);
    setState(() => _searching = true);
    _contacts ??= await app.backend!.contacts().catchError((_) => <Contact>[]);
    final results = await Future.wait<Object>([
      app.chat?.searchMessages(q) ?? Future.value(<ChatMessage>[]),
      app.backend!.searchUsers(q).catchError((_) => <PlatformUser>[]),
    ]);
    if (!mounted || _q.trim() != q) return;
    setState(() {
      _messages = results[0] as List<ChatMessage>;
      _people = results[1] as List<PlatformUser>;
      _searching = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final chat = app.chat;
    if (chat == null) {
      return const Center(
        child: EmptyState(
            icon: Icons.chat_bubble_outline_rounded, title: 'Chat', body: 'Create an account to chat with people on Commit Call.'),
      );
    }
    return ListenableBuilder(
      listenable: chat,
      builder: (context, _) {
        final chats = chat.chats;
        final q = _q.trim().toLowerCase();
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
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: TextField(
                controller: _search,
                onChanged: _onQuery,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'Search chats, messages and people',
                  prefixIcon: const Icon(Icons.search_rounded),
                  suffixIcon: _q.isEmpty
                      ? null
                      : IconButton(
                          tooltip: 'Clear',
                          icon: const Icon(Icons.close_rounded),
                          onPressed: () {
                            _search.clear();
                            _onQuery('');
                          },
                        ),
                ),
              ),
            ),
            if (q.isNotEmpty)
              ..._results(context, chat, q)
            else if (!chat.loaded)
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

  /// Search results: chats, then messages, then people on Commit Call, then contacts to invite.
  List<Widget> _results(BuildContext context, ChatService chat, String q) {
    final chatHits = chat.chats.where((c) => c.otherName.toLowerCase().contains(q) || (c.preview ?? '').toLowerCase().contains(q)).toList();
    final inChats = {for (final c in chat.chats) c.otherId};
    final contacts = (_contacts ?? const <Contact>[])
        .where((c) => c.name.toLowerCase().contains(q) || (c.phone ?? '').replaceAll(' ', '').contains(q.replaceAll(' ', '')))
        .toList();
    final onApp = [
      for (final c in contacts)
        if (c.onApp && !inChats.contains(c.appUserId)) c
    ];
    final knownIds = {...inChats, for (final c in onApp) c.appUserId};
    final strangers = [
      for (final u in _people)
        if (!knownIds.contains(u.userId)) u
    ];
    final invite = [
      for (final c in contacts)
        if (!c.onApp && c.phone != null) c
    ].take(20).toList();
    final nothing = chatHits.isEmpty && _messages.isEmpty && onApp.isEmpty && strangers.isEmpty && invite.isEmpty;
    final accent = Theme.of(context).colorScheme.primary;
    Widget label(String t) => SectionLabel(t, padding: const EdgeInsets.fromLTRB(20, 14, 20, 4));
    return [
      if (chatHits.isNotEmpty) ...[label('Chats'), for (final c in chatHits) _ChatTile(c: c, myId: chat.myId)],
      if (_messages.isNotEmpty) ...[
        label('Messages'),
        for (final m in _messages)
          Builder(builder: (context) {
            final c = chat.chat(m.conversationId);
            final who = c?.otherName ?? 'Chat';
            return ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 20),
              leading: Avatar(name: who, size: 40),
              title: Text(who, style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: _Highlight(text: (m.senderId == chat.myId ? 'You: ' : '') + m.body, query: q, accent: accent),
              trailing: Text(_when(m.createdAt), style: const TextStyle(fontSize: 12, color: AppColors.textFaint)),
              onTap: c == null
                  ? null
                  : () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => ChatScreen(conversationId: c.id, otherId: c.otherId, otherName: c.otherName))),
            );
          }),
      ],
      if (onApp.isNotEmpty || strangers.isNotEmpty) ...[
        label('On Commit Call'),
        for (final c in onApp)
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 20),
            leading: Avatar(name: c.name, size: 40),
            title: Text(c.name, style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: const Text('Contact \u00b7 tap to chat'),
            onTap: () => openChatWith(context, userId: c.appUserId!, name: c.name),
          ),
        for (final u in strangers)
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 20),
            leading: Avatar(name: u.fullName, size: 40),
            title: Text(u.fullName, style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text(u.emailHint ?? 'Tap to chat'),
            onTap: () => openChatWith(context, userId: u.userId, name: u.fullName),
          ),
      ],
      if (invite.isNotEmpty) ...[
        label('Invite to Commit Call'),
        for (final c in invite)
          ListTile(
            contentPadding: const EdgeInsets.fromLTRB(20, 0, 12, 0),
            leading: Avatar(name: c.name, size: 40),
            title: Text(c.name, style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text(prettyPhone(c.phone)),
            trailing: TextButton(onPressed: () => showInviteSheet(context, name: c.name, phone: c.phone), child: const Text('Invite')),
            onTap: () => showInviteSheet(context, name: c.name, phone: c.phone),
          ),
      ],
      if (_searching)
        const Padding(
            padding: EdgeInsets.all(16),
            child: Center(child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)))),
      if (nothing && !_searching)
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 0),
          child: Text(
            q.length < 2 ? 'Keep typing to search messages and people.' : 'Nothing found for \u201c${_q.trim()}\u201d.',
            textAlign: TextAlign.center,
            style: const TextStyle(color: AppColors.textDim),
          ),
        ),
    ];
  }
}

/// [text] with every match of [query] in bold accent.
class _Highlight extends StatelessWidget {
  const _Highlight({required this.text, required this.query, required this.accent});
  final String text;
  final String query;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final lower = text.toLowerCase();
    final spans = <TextSpan>[];
    var i = 0;
    while (query.isNotEmpty) {
      final j = lower.indexOf(query, i);
      if (j < 0) break;
      if (j > i) spans.add(TextSpan(text: text.substring(i, j)));
      spans.add(TextSpan(text: text.substring(j, j + query.length), style: TextStyle(color: accent, fontWeight: FontWeight.w800)));
      i = j + query.length;
    }
    if (i < text.length) spans.add(TextSpan(text: text.substring(i)));
    return Text.rich(TextSpan(style: const TextStyle(color: AppColors.textDim, fontSize: 13.5), children: spans),
        maxLines: 2, overflow: TextOverflow.ellipsis);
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
      onTap: () => Navigator.of(context)
          .push(MaterialPageRoute(builder: (_) => ChatScreen(conversationId: c.id, otherId: c.otherId, otherName: c.otherName))),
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
                  Icon(read ? Icons.done_all_rounded : Icons.done_rounded,
                      size: 16, color: read ? const Color(0xFF7CC7FF) : AppColors.textFaint),
                  const SizedBox(width: 3),
                ],
                Expanded(
                  child: Text(
                    c.blocked ? 'Blocked' : (c.preview ?? ''),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 14,
                        color: unread ? AppColors.text : AppColors.textDim,
                        fontWeight: unread ? FontWeight.w600 : FontWeight.w400),
                  ),
                ),
              ]),
            ]),
          ),
          const SizedBox(width: 10),
          Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Text(c.lastAt == null ? '' : _when(c.lastAt!),
                style: TextStyle(
                    fontSize: 12, color: unread ? p.accent : AppColors.textFaint, fontWeight: unread ? FontWeight.w700 : FontWeight.w400)),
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
            final onApp =
                (snap.data ?? const <Contact>[]).where((c) => c.onApp && (q.isEmpty || c.name.toLowerCase().contains(q))).toList();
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
              if (q.isNotEmpty) ...[
                for (final c in (snap.data ?? const <Contact>[])
                    .where((c) => !c.onApp && c.phone != null && c.name.toLowerCase().contains(q))
                    .take(15)) ...[
                  if (c ==
                      (snap.data ?? const <Contact>[]).firstWhere((x) => !x.onApp && x.phone != null && x.name.toLowerCase().contains(q)))
                    const SectionLabel('Invite to Commit Call', padding: EdgeInsets.fromLTRB(4, 16, 4, 6)),
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    leading: Avatar(name: c.name),
                    title: Text(c.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: const Text('Not on Commit Call yet'),
                    trailing:
                        TextButton(onPressed: () => showInviteSheet(context, name: c.name, phone: c.phone), child: const Text('Invite')),
                    onTap: () => showInviteSheet(context, name: c.name, phone: c.phone),
                  ),
                ],
              ],
            ]);
          },
        ),
      );
}
