import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' as sb;

/// One conversation in the chat list.
class ChatSummary {
  ChatSummary({
    required this.id,
    required this.otherId,
    required this.otherName,
    this.lastAt,
    this.preview,
    this.lastSenderId,
    this.unread = 0,
    this.otherReadAt,
    this.blocked = false,
  });
  final String id;
  final String otherId;
  final String otherName;
  DateTime? lastAt;
  String? preview;
  String? lastSenderId;
  int unread;
  DateTime? otherReadAt;
  bool blocked;

  factory ChatSummary.fromJson(Map<String, dynamic> j) => ChatSummary(
        id: j['id'],
        otherId: j['other_id'],
        otherName: j['other_name'] ?? 'Commit Call user',
        lastAt: _dt(j['last_message_at']),
        preview: j['last_message_preview'],
        lastSenderId: j['last_sender_id'],
        unread: (j['unread'] ?? 0) as int,
        otherReadAt: _dt(j['other_read_at']),
        blocked: j['blocked'] == true,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'other_id': otherId,
        'other_name': otherName,
        'last_message_at': lastAt?.toIso8601String(),
        'last_message_preview': preview,
        'last_sender_id': lastSenderId,
        'unread': unread,
        'other_read_at': otherReadAt?.toIso8601String(),
        'blocked': blocked,
      };
}

enum SendState { sending, sent, failed }

class ChatMessage {
  ChatMessage({
    this.id,
    required this.clientId,
    required this.conversationId,
    required this.senderId,
    required this.body,
    required this.createdAt,
    this.state = SendState.sent,
  });
  String? id;
  final String clientId;
  final String conversationId;
  final String senderId;
  final String body;
  DateTime createdAt;
  SendState state;

  factory ChatMessage.fromRow(Map<String, dynamic> r) => ChatMessage(
        id: r['id'],
        clientId: r['client_id'],
        conversationId: r['conversation_id'],
        senderId: r['sender_id'],
        body: r['body'] ?? '',
        createdAt: _dt(r['created_at']) ?? DateTime.now(),
      );
}

DateTime? _dt(Object? v) => v == null ? null : DateTime.tryParse('$v')?.toLocal();

String _uuid() {
  final r = Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

/// Commit Call chat, straight to Supabase with the user's own login (row-level security means
/// only the two people in a conversation can read it), and Supabase Realtime for instant
/// delivery and read receipts.
///
/// * Sending is optimistic: the message shows at once, then is confirmed; on a bad connection it
///   retries, and a resend can never duplicate (each message carries its own client id).
/// * When the app comes back from the background (or the connection drops) it catches up.
class ChatService extends ChangeNotifier with WidgetsBindingObserver {
  ChatService(this.myId, {this.onIncoming, this.onSent});

  final String myId;

  /// A message of mine was saved: tell the server, so the other phone gets a notification even
  /// when Commit Call is closed there.
  final void Function(String conversationId, String messageId)? onSent;

  /// A message from someone else arrived while its chat isn't on screen (for a notification).
  final void Function(ChatSummary chat, ChatMessage message)? onIncoming;

  sb.SupabaseClient get _db => sb.Supabase.instance.client;
  sb.RealtimeChannel? _channel;

  List<ChatSummary> chats = [];
  bool loaded = false;
  final Map<String, List<ChatMessage>> _messages = {}; // conversation → oldest first
  final Set<String> _complete = {}; // conversations whose whole history is loaded
  String? openConversation; // the chat on screen right now
  Timer? _retry;
  bool _disposed = false;

  int get unreadTotal => chats.fold(0, (n, c) => n + (c.blocked ? 0 : c.unread));
  List<ChatMessage> messagesOf(String conv) => _messages[conv] ?? const [];
  bool hasAllHistory(String conv) => _complete.contains(conv);
  ChatSummary? chat(String conv) => chats.where((c) => c.id == conv).firstOrNull;

  // ------------------------------------------------------------------ lifecycle --
  Future<void> start() async {
    WidgetsBinding.instance.addObserver(this);
    await _restoreList();
    _subscribe();
    await refreshChats();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _catchUp();
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _retry?.cancel();
    final ch = _channel;
    if (ch != null) unawaited(_db.removeChannel(ch));
    super.dispose();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _subscribe() {
    final ch = _db.channel('chat:$myId');
    ch
        .onPostgresChanges(
          event: sb.PostgresChangeEvent.insert,
          schema: 'public',
          table: 'messages',
          callback: (p) => _onMessage(ChatMessage.fromRow(p.newRecord)),
        )
        .onPostgresChanges(
          event: sb.PostgresChangeEvent.all,
          schema: 'public',
          table: 'conversation_reads',
          callback: (p) => _onRead(p.newRecord),
        )
        .subscribe((status, _) {
      // Reconnected after a drop: fetch anything we missed meanwhile.
      if (status == sb.RealtimeSubscribeStatus.subscribed) _catchUp();
    });
    _channel = ch;
  }

  Future<void> _catchUp() async {
    await refreshChats();
    final open = openConversation;
    if (open != null) await loadLatest(open);
    _resendFailed();
  }

  // ------------------------------------------------------------------ chat list --
  Future<void> refreshChats() async {
    try {
      final rows = await _db.rpc('my_chats') as List;
      chats = [for (final r in rows) ChatSummary.fromJson(Map<String, dynamic>.from(r as Map))];
      loaded = true;
      _notify();
      unawaited(_saveList());
    } catch (_) {
      // Offline: keep what we have.
    }
  }

  Future<void> _saveList() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('chats:$myId', jsonEncode([for (final c in chats.take(200)) c.toJson()]));
    } catch (_) {}
  }

  Future<void> _restoreList() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('chats:$myId');
      if (raw == null) return;
      chats = [for (final r in jsonDecode(raw) as List) ChatSummary.fromJson(Map<String, dynamic>.from(r as Map))];
      loaded = true;
      _notify();
    } catch (_) {}
  }

  /// The conversation with [otherUserId] (created on first use).
  Future<String> conversationWith(String otherUserId) async => (await _db.rpc('start_chat', params: {'other': otherUserId})) as String;

  // ------------------------------------------------------------------ messages --
  static const _page = 50;

  /// Newest page (also used to catch up).
  Future<void> loadLatest(String conv) async {
    try {
      final rows = await _db
          .from('messages')
          .select()
          .eq('conversation_id', conv)
          .order('created_at', ascending: false)
          .limit(_page) as List;
      _merge(conv, [for (final r in rows) ChatMessage.fromRow(Map<String, dynamic>.from(r as Map))]);
      if (rows.length < _page && (_messages[conv]?.length ?? 0) <= rows.length) _complete.add(conv);
      _notify();
    } catch (_) {}
  }

  /// Older messages, for scrolling up.
  Future<void> loadOlder(String conv) async {
    final list = _messages[conv];
    if (list == null || list.isEmpty || _complete.contains(conv)) return;
    final oldest = list.firstWhere((m) => m.id != null, orElse: () => list.first);
    try {
      final rows = await _db
          .from('messages')
          .select()
          .eq('conversation_id', conv)
          .lt('created_at', oldest.createdAt.toUtc().toIso8601String())
          .order('created_at', ascending: false)
          .limit(_page) as List;
      if (rows.length < _page) _complete.add(conv);
      _merge(conv, [for (final r in rows) ChatMessage.fromRow(Map<String, dynamic>.from(r as Map))]);
      _notify();
    } catch (_) {}
  }

  void _merge(String conv, List<ChatMessage> incoming) {
    final list = _messages.putIfAbsent(conv, () => []);
    for (final m in incoming) {
      final i = list.indexWhere((x) => (m.id != null && x.id == m.id) || (x.senderId == m.senderId && x.clientId == m.clientId));
      if (i >= 0) {
        list[i]
          ..id = m.id
          ..createdAt = m.createdAt
          ..state = SendState.sent;
      } else {
        list.add(m);
      }
    }
    list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
  }

  void _onMessage(ChatMessage m) {
    final known = _messages.containsKey(m.conversationId);
    if (known) _merge(m.conversationId, [m]);
    final summary = chat(m.conversationId);
    if (summary == null) {
      unawaited(refreshChats()); // a new conversation started by someone else
    } else {
      summary
        ..lastAt = m.createdAt
        ..preview = m.body.length > 140 ? m.body.substring(0, 140) : m.body
        ..lastSenderId = m.senderId;
      if (m.senderId != myId && openConversation != m.conversationId) summary.unread += 1;
      chats.sort((a, b) => (b.lastAt ?? DateTime(0)).compareTo(a.lastAt ?? DateTime(0)));
    }
    if (m.senderId != myId) {
      if (openConversation == m.conversationId) {
        unawaited(markRead(m.conversationId));
      } else if (summary != null && !summary.blocked) {
        onIncoming?.call(summary, m);
      }
    }
    _notify();
  }

  void _onRead(Map<String, dynamic> r) {
    if (r['user_id'] == myId || r['user_id'] == null) return;
    final c = chat('${r['conversation_id']}');
    final at = _dt(r['last_read_at']);
    if (c != null && at != null && (c.otherReadAt == null || at.isAfter(c.otherReadAt!))) {
      c.otherReadAt = at;
      _notify();
    }
  }

  /// I've read everything on screen in [conv].
  Future<void> markRead(String conv) async {
    final list = _messages[conv];
    final c = chat(conv);
    if (c != null && c.unread != 0) {
      c.unread = 0;
      _notify();
    }
    final last = list?.where((m) => m.id != null).lastOrNull;
    if (last == null) return;
    try {
      await _db.rpc('mark_chat_read', params: {'conv': conv, 'upto': last.createdAt.toUtc().toIso8601String()});
    } catch (_) {}
  }

  /// Send a message: shows at once, confirmed when the server has it, retried if it fails.
  Future<void> send(String conv, String text) async {
    final body = text.trim();
    if (body.isEmpty) return;
    final m = ChatMessage(
      clientId: _uuid(),
      conversationId: conv,
      senderId: myId,
      body: body.length > 4000 ? body.substring(0, 4000) : body,
      createdAt: DateTime.now(),
      state: SendState.sending,
    );
    _messages.putIfAbsent(conv, () => []).add(m);
    _notify();
    await _deliver(m);
  }

  Future<void> _deliver(ChatMessage m) async {
    m.state = SendState.sending;
    _notify();
    try {
      final row = await _db
          .from('messages')
          .upsert({'conversation_id': m.conversationId, 'client_id': m.clientId, 'body': m.body},
              onConflict: 'sender_id,client_id', ignoreDuplicates: true)
          .select()
          .maybeSingle();
      if (row != null) {
        _merge(m.conversationId, [ChatMessage.fromRow(row)]);
        final id = row['id'] as String?;
        if (id != null) onSent?.call(m.conversationId, id);
      } else {
        // Already saved by an earlier attempt: pick it up from the server.
        final again = await _db.from('messages').select().eq('sender_id', myId).eq('client_id', m.clientId).maybeSingle();
        if (again != null) _merge(m.conversationId, [ChatMessage.fromRow(again)]);
      }
      m.state = SendState.sent;
      final c = chat(m.conversationId);
      if (c == null) {
        unawaited(refreshChats()); // first message of a new conversation
      } else {
        c
          ..lastAt = m.createdAt
          ..preview = m.body
          ..lastSenderId = myId;
        chats.sort((a, b) => (b.lastAt ?? DateTime(0)).compareTo(a.lastAt ?? DateTime(0)));
      }
    } on sb.PostgrestException catch (e) {
      // Refused (blocked, too fast…): no point retrying automatically.
      m.state = SendState.failed;
      lastError = e.message.contains('row-level security') ? 'This person isn’t accepting your messages.' : e.message;
    } catch (_) {
      m.state = SendState.failed; // offline: retried when we're back
      _retry ??= Timer(const Duration(seconds: 5), () {
        _retry = null;
        _resendFailed();
      });
    }
    _notify();
  }

  /// Last reason a message couldn't be sent (shown under it).
  String? lastError;

  void _resendFailed() {
    for (final list in _messages.values) {
      for (final m in list.where((m) => m.state == SendState.failed && m.senderId == myId).toList()) {
        unawaited(_deliver(m));
      }
    }
  }

  Future<void> retry(ChatMessage m) => _deliver(m);

  void discard(ChatMessage m) {
    _messages[m.conversationId]?.remove(m);
    _notify();
  }

  // ------------------------------------------------------------------ search --
  /// Messages (in my conversations only: row-level security) containing [q], newest first.
  Future<List<ChatMessage>> searchMessages(String q) async {
    final term = q.trim();
    if (term.length < 2) return [];
    // ilike wildcards in what the user typed are taken literally.
    final safe = term.replaceAll('\\', '\\\\').replaceAll('%', '\\%').replaceAll('_', '\\_');
    try {
      final rows = await _db.from('messages').select().ilike('body', '%$safe%').order('created_at', ascending: false).limit(40) as List;
      return [for (final r in rows) ChatMessage.fromRow(Map<String, dynamic>.from(r as Map))];
    } catch (_) {
      return [];
    }
  }

  // ------------------------------------------------------------------ blocking --
  Future<void> setBlocked(String otherId, bool block) async {
    if (block) {
      await _db.from('chat_blocks').upsert({'blocker': myId, 'blocked': otherId});
    } else {
      await _db.from('chat_blocks').delete().eq('blocker', myId).eq('blocked', otherId);
    }
    for (final c in chats.where((c) => c.otherId == otherId)) {
      c.blocked = block;
    }
    _notify();
  }
}
