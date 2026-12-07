import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../chat/chat_service.dart';
import '../../core/theme.dart';
import '../../models/models.dart';
import '../../services/reminder_service.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import '../call/call_actions.dart';

/// Open the chat with someone on Commit Call (by their account), creating it on first use.
Future<void> openChatWith(BuildContext context, {required String userId, required String name}) async {
  final app = AppScope.read(context);
  final chat = app.chat;
  if (chat == null) {
    toast(context, 'Sign in to use chat.', icon: Icons.chat_bubble_outline_rounded);
    return;
  }
  // The app's main navigator: the sheet this was tapped in may already be closing.
  final nav = Navigator.of(context, rootNavigator: true);
  final messenger = ScaffoldMessenger.maybeOf(nav.context);
  try {
    final conv = await chat.conversationWith(userId);
    await nav.push(MaterialPageRoute(builder: (_) => ChatScreen(conversationId: conv, otherId: userId, otherName: name)));
  } catch (e) {
    messenger?.showSnackBar(const SnackBar(content: Text('Couldn’t open the chat. Check your connection.')));
  }
}

class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key, required this.conversationId, required this.otherId, required this.otherName});
  final String conversationId;
  final String otherId;
  final String otherName;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _text = TextEditingController();
  final _scroll = ScrollController();
  late final ChatService _chat = AppScope.read(context).chat!;
  late final AppState _app = AppScope.read(context);
  bool _loadingOlder = false;

  @override
  void initState() {
    super.initState();
    _app; // read now: dispose() can't look the app up any more
    _chat.openConversation = widget.conversationId;
    ReminderService.instance.clearMessage(widget.conversationId);
    _chat.addListener(_changed);
    _chat.loadLatest(widget.conversationId).then((_) => _chat.markRead(widget.conversationId));
    _scroll.addListener(() async {
      // reverse list: the top of the history is the end of the scroll
      if (!_loadingOlder && _scroll.position.pixels > _scroll.position.maxScrollExtent - 400) {
        _loadingOlder = true;
        await _chat.loadOlder(widget.conversationId);
        _loadingOlder = false;
      }
    });
    _text.addListener(() => setState(() {}));
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    // Leaving the chat: look for promises in what was said since the last look. Only new
    // messages are read, chit-chat never reaches the AI, and anything found waits for review.
    if (_chat.messagesOf(widget.conversationId).isNotEmpty) {
      _app.scanChat(widget.conversationId, withName: widget.otherName.split(' ').first);
    }
    if (_chat.openConversation == widget.conversationId) _chat.openConversation = null;
    _chat.removeListener(_changed);
    _text.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _text.text;
    if (text.trim().isEmpty) return;
    HapticFeedback.selectionClick();
    _text.clear();
    if (_scroll.hasClients) _scroll.jumpTo(0);
    await _chat.send(widget.conversationId, text);
  }

  void _messageMenu(ChatMessage m) {
    showModalBottomSheet<void>(
      context: context,
      builder: (s) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (m.id != null && !_app.isDemo)
            ListTile(
              leading: const Icon(Icons.handshake_outlined),
              title: const Text('Track as commitment'),
              subtitle: const Text('Get reminded, and see it in Commitments'),
              onTap: () {
                Navigator.pop(s);
                _track(m);
              },
            ),
          ListTile(
            leading: const Icon(Icons.copy_rounded),
            title: const Text('Copy'),
            onTap: () {
              Clipboard.setData(ClipboardData(text: m.body));
              Navigator.pop(s);
              toast(context, 'Copied', icon: Icons.copy_rounded);
            },
          ),
          if (m.state == SendState.failed) ...[
            ListTile(
              leading: const Icon(Icons.refresh_rounded),
              title: const Text('Try again'),
              onTap: () {
                Navigator.pop(s);
                _chat.retry(m);
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline_rounded, color: AppColors.danger),
              title: const Text('Delete', style: TextStyle(color: AppColors.danger)),
              onTap: () {
                Navigator.pop(s);
                _chat.discard(m);
              },
            ),
          ],
        ]),
      ),
    );
  }

  Future<void> _track(ChatMessage m) async {
    final first = widget.otherName.split(' ').first;
    final saved = await showModalBottomSheet<Commitment>(
      context: context,
      isScrollControlled: true,
      builder: (_) => TrackMessageSheet(message: m, mine: m.senderId == _chat.myId, otherFirstName: first),
    );
    if (saved != null && mounted) {
      _app.refresh();
      toast(
          context,
          _app.corporate && saved.membershipId == null
              ? 'Tracking it privately: you’ll find it under Personal.'
              : 'Tracking it in Commitments',
          icon: Icons.handshake_rounded);
    }
  }

  Future<void> _findCommitments() async {
    toast(context, 'Looking for commitments…', icon: Icons.search_rounded);
    final found = await _app.scanChat(widget.conversationId, announce: false);
    if (!mounted) return;
    final n = found?.length ?? 0;
    toast(
      context,
      found == null
          ? 'You’re offline. Try again when you’re connected.'
          : n == 0
              ? 'No new commitments in this chat. Long-press a message to track one yourself.'
              : _app.foundMessage(found),
      icon: Icons.handshake_rounded,
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = app.palette;
    final summary = _chat.chat(widget.conversationId);
    final blocked = summary?.blocked ?? false;
    final msgs = _chat.messagesOf(widget.conversationId);
    final readAt = summary?.otherReadAt;
    final first = widget.otherName.split(' ').first;
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Row(children: [
          Avatar(name: widget.otherName, size: 38),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(widget.otherName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w700)),
              Text('On Commit Call', style: TextStyle(fontSize: 12, color: p.accent, fontWeight: FontWeight.w600)),
            ]),
          ),
        ]),
        actions: [
          IconButton(
            tooltip: 'Call',
            icon: const Icon(Icons.call_rounded),
            onPressed: () => placeCall(context, name: widget.otherName, calleeUserId: widget.otherId),
          ),
          IconButton(
            tooltip: 'Video call',
            icon: const Icon(Icons.videocam_rounded),
            onPressed: () => placeCall(context, name: widget.otherName, calleeUserId: widget.otherId, video: true),
          ),
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (v == 'scan') return _findCommitments();
              await _chat.setBlocked(widget.otherId, v == 'block');
              if (context.mounted) toast(context, v == 'block' ? '$first is blocked' : '$first is unblocked');
            },
            itemBuilder: (_) => [
              if (!app.isDemo) const PopupMenuItem(value: 'scan', child: Text('Find commitments')),
              blocked
                  ? const PopupMenuItem(value: 'unblock', child: Text('Unblock'))
                  : const PopupMenuItem(value: 'block', child: Text('Block')),
            ],
          ),
        ],
      ),
      body: Column(children: [
        Expanded(
          child: msgs.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Avatar(name: widget.otherName, size: 72),
                      const SizedBox(height: 14),
                      Text('Say hi to $first', style: AppType.display(22, weight: FontWeight.w600)),
                      const SizedBox(height: 6),
                      const Text('Messages are private to the two of you.', style: TextStyle(color: AppColors.textDim)),
                    ]),
                  ),
                )
              : ListView.builder(
                  controller: _scroll,
                  reverse: true,
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
                  itemCount: msgs.length,
                  itemBuilder: (context, i) {
                    final m = msgs[msgs.length - 1 - i];
                    final older = i + 1 < msgs.length ? msgs[msgs.length - 2 - i] : null;
                    final newer = i > 0 ? msgs[msgs.length - i] : null;
                    final mine = m.senderId == _chat.myId;
                    final newDay = older == null || !_sameDay(older.createdAt, m.createdAt);
                    final groupedWithNewer = newer != null && newer.senderId == m.senderId && _sameDay(newer.createdAt, m.createdAt) &&
                        newer.createdAt.difference(m.createdAt).inMinutes < 3;
                    return Column(children: [
                      if (newDay) _DayChip(m.createdAt),
                      _Bubble(
                        m: m,
                        mine: mine,
                        tail: !groupedWithNewer,
                        read: mine && readAt != null && m.id != null && !m.createdAt.isAfter(readAt),
                        accent: p.accent,
                        onAccent: p.onAccent,
                        onLongPress: () => _messageMenu(m),
                        onTapFailed: () => _chat.retry(m),
                      ),
                    ]);
                  },
                ),
        ),
        if (blocked)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            color: AppColors.surface,
            child: Row(children: [
              Expanded(child: Text('You blocked $first. They can’t message you.', style: const TextStyle(color: AppColors.textDim))),
              TextButton(onPressed: () => _chat.setBlocked(widget.otherId, false), child: const Text('Unblock')),
            ]),
          )
        else
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
              child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Expanded(
                  child: TextField(
                    controller: _text,
                    minLines: 1,
                    maxLines: 5,
                    textCapitalization: TextCapitalization.sentences,
                    keyboardType: TextInputType.multiline,
                    decoration: InputDecoration(
                      hintText: 'Message',
                      filled: true,
                      fillColor: AppColors.surfaceHigh,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
                      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
                      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide(color: p.accent.withValues(alpha: .5))),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                AnimatedScale(
                  scale: _text.text.trim().isEmpty ? .85 : 1,
                  duration: const Duration(milliseconds: 160),
                  child: Material(
                    color: _text.text.trim().isEmpty ? AppColors.surfaceHigh : p.accent,
                    shape: const CircleBorder(),
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: _text.text.trim().isEmpty ? null : _send,
                      child: SizedBox(
                        width: 48,
                        height: 48,
                        child: Icon(Icons.send_rounded, color: _text.text.trim().isEmpty ? AppColors.textFaint : p.onAccent, size: 22),
                      ),
                    ),
                  ),
                ),
              ]),
            ),
          ),
      ]),
    );
  }
}

bool _sameDay(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;

String _clock(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

class _DayChip extends StatelessWidget {
  const _DayChip(this.day);
  final DateTime day;

  static const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final label = _sameDay(day, now)
        ? 'Today'
        : _sameDay(day, now.subtract(const Duration(days: 1)))
            ? 'Yesterday'
            : '${day.day} ${_months[day.month - 1]}${day.year == now.year ? '' : ' ${day.year}'}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        decoration: BoxDecoration(color: AppColors.surfaceHigh, borderRadius: BorderRadius.circular(99)),
        child: Text(label, style: const TextStyle(fontSize: 12, color: AppColors.textDim, fontWeight: FontWeight.w600)),
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble({
    required this.m,
    required this.mine,
    required this.tail,
    required this.read,
    required this.accent,
    required this.onAccent,
    required this.onLongPress,
    required this.onTapFailed,
  });
  final ChatMessage m;
  final bool mine;
  final bool tail;
  final bool read;
  final Color accent;
  final Color onAccent;
  final VoidCallback onLongPress;
  final VoidCallback onTapFailed;

  @override
  Widget build(BuildContext context) {
    final bg = mine ? accent : AppColors.surfaceHigh;
    final fg = mine ? onAccent : AppColors.text;
    const r = Radius.circular(20);
    const small = Radius.circular(6);
    final failed = m.state == SendState.failed;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Padding(
        padding: EdgeInsets.only(top: 2, bottom: tail ? 8 : 2, left: mine ? 56 : 0, right: mine ? 0 : 56),
        child: GestureDetector(
          onLongPress: onLongPress,
          onTap: failed ? onTapFailed : null,
          child: Opacity(
            opacity: m.state == SendState.sending ? .75 : 1,
            child: Container(
              padding: const EdgeInsets.fromLTRB(14, 9, 10, 7),
              decoration: BoxDecoration(
                color: failed ? AppColors.danger.withValues(alpha: .18) : bg,
                borderRadius: BorderRadius.only(
                  topLeft: r,
                  topRight: r,
                  bottomLeft: mine || !tail ? r : small,
                  bottomRight: !mine || !tail ? r : small,
                ),
              ),
              child: Wrap(alignment: WrapAlignment.end, crossAxisAlignment: WrapCrossAlignment.end, spacing: 8, children: [
                Text(m.body, style: TextStyle(color: failed ? AppColors.text : fg, fontSize: 15.5, height: 1.3)),
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Text(_clock(m.createdAt),
                        style: TextStyle(fontSize: 11, color: (failed ? AppColors.text : fg).withValues(alpha: .65))),
                    if (mine) ...[
                      const SizedBox(width: 3),
                      Icon(
                        failed
                            ? Icons.error_rounded
                            : m.state == SendState.sending
                                ? Icons.schedule_rounded
                                : read
                                    ? Icons.done_all_rounded
                                    : Icons.done_rounded,
                        size: 15,
                        color: failed
                            ? AppColors.danger
                            : read
                                ? const Color(0xFF7CC7FF)
                                : fg.withValues(alpha: .7),
                      ),
                    ],
                  ]),
                ),
                if (failed)
                  const Padding(
                    padding: EdgeInsets.only(top: 2),
                    child: Text('Not sent · tap to retry', style: TextStyle(fontSize: 11.5, color: AppColors.danger, fontWeight: FontWeight.w600)),
                  ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}


/// "Track as commitment" from a chat message: who promised, what, and by when.
class TrackMessageSheet extends StatefulWidget {
  const TrackMessageSheet({super.key, required this.message, required this.mine, required this.otherFirstName});
  final ChatMessage message;
  final bool mine;
  final String otherFirstName;

  @override
  State<TrackMessageSheet> createState() => _TrackMessageSheetState();
}

class _TrackMessageSheetState extends State<TrackMessageSheet> {
  late final _title = TextEditingController(text: _suggestTitle(widget.message.body));
  late bool _theirs = !widget.mine;
  DateTime? _due;
  bool _busy = false;
  String? _error;

  static String _suggestTitle(String body) {
    final t = body.trim().replaceAll(RegExp(r'\s+'), ' ');
    return t.length <= 120 ? t : '${t.substring(0, 117)}…';
  }

  Future<void> _pickDue() async {
    final now = DateTime.now();
    final day = await showDatePicker(
      context: context,
      initialDate: _due ?? now.add(const Duration(days: 1)),
      firstDate: now,
      lastDate: now.add(const Duration(days: 730)),
    );
    if (day == null || !mounted) return;
    final time = await showTimePicker(context: context, initialTime: const TimeOfDay(hour: 17, minute: 0));
    if (!mounted) return;
    setState(() => _due = DateTime(day.year, day.month, day.day, time?.hour ?? 17, time?.minute ?? 0));
  }

  Future<void> _save() async {
    if (_title.text.trim().isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final m = widget.message;
      final saved = await AppScope.read(context).backend!.addCommitment(
        title: _title.text.trim(),
        dueAt: _due,
        theirs: _theirs,
        quote: m.body,
        conversationId: m.conversationId,
        messageId: m.id,
      );
      if (mounted) Navigator.pop(context, saved);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = AppScope.of(context).palette;
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 8, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Track as commitment', style: AppType.display(20, weight: FontWeight.w600)),
          const SizedBox(height: 14),
          SegmentedButton<bool>(
            segments: [
              const ButtonSegment(value: false, label: Text('I promised')),
              ButtonSegment(value: true, label: Text('${widget.otherFirstName} promised')),
            ],
            selected: {_theirs},
            onSelectionChanged: (v) => setState(() => _theirs = v.first),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _title,
            maxLength: 200,
            minLines: 1,
            maxLines: 3,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(labelText: 'What was promised'),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.event_rounded, color: p.accent),
            title: Text(_due == null
                ? 'No deadline'
                : '${MaterialLocalizations.of(context).formatMediumDate(_due!)} · '
                    '${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(_due!))}'),
            subtitle: const Text('You’re reminded a day and 2 hours before'),
            trailing: _due == null ? const Icon(Icons.add_rounded) : IconButton(icon: const Icon(Icons.close_rounded), onPressed: () => setState(() => _due = null)),
            onTap: _pickDue,
          ),
          if (_error != null) Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(_error!, style: const TextStyle(color: AppColors.danger)),
          ),
          FilledButton(onPressed: _busy ? null : _save, child: Text(_busy ? 'Saving…' : 'Track it')),
        ]),
      ),
    );
  }
}
