import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/format.dart';
import '../data/backend.dart';
import '../models/models.dart';

/// What the phone asked the app to do: start a Commit Call call from the Contacts app, show who
/// rang, or note commitments after an ordinary phone call.
class PhoneLinkAction {
  PhoneLinkAction(this.kind, {this.userId, this.name = '', this.phone = '', this.video = false});
  final String kind; // call | person | after_call
  final String? userId;
  final String name;
  final String phone;
  final bool video;

  static PhoneLinkAction? from(Object? raw) {
    if (raw is! Map) return null;
    final kind = raw['action'] as String?;
    if (kind == null) return null;
    return PhoneLinkAction(kind,
        userId: raw['user_id'] as String?,
        name: (raw['name'] as String?) ?? '',
        phone: (raw['phone'] as String?) ?? '',
        video: raw['video'] == true);
  }
}

/// Commit Call working with the phone's own phone app (Android), Truecaller-style:
/// * **Caller ID**: when a client or contact rings your normal number, a card shows who it is
///   and what's still open with them;
/// * **After the call**: "Call with Bello Foods ended: add a commitment?";
/// * **Contacts app**: "Commit Call voice / video call" on people who are on Commit Call, so a
///   call can start straight from the phone's contacts.
///
/// Ordinary phone calls are never recorded (Android doesn't let apps capture their audio); the
/// app only recognises the number.
class PhoneLink {
  PhoneLink._();
  static final instance = PhoneLink._();
  static const _ch = MethodChannel('commitai/phone_link');
  static const _key = 'phone_link_on';

  bool get supported => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Taps that arrive while the app is open.
  final actions = ValueNotifier<PhoneLinkAction?>(null);
  bool _listening = false;

  void listen() {
    if (!supported || _listening) return;
    _listening = true;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'open') actions.value = PhoneLinkAction.from(call.arguments);
    });
  }

  /// What the app was opened for (from Contacts or a notification), once.
  Future<PhoneLinkAction?> takePending() async {
    if (!supported) return null;
    try {
      return PhoneLinkAction.from(await _ch.invokeMethod('takePending'));
    } catch (_) {
      return null;
    }
  }

  Future<bool> get enabled async => supported && ((await SharedPreferences.getInstance()).getBool(_key) ?? false);

  /// Caller ID is held by Commit Call (Android 10+).
  Future<bool> callerIdOn() async {
    if (!supported) return false;
    try {
      final s = await _ch.invokeMapMethod<String, Object?>('status');
      return s?['callerId'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Turns it on: asks for caller ID, phone state (to know when a call ends) and contacts.
  /// Returns a message for anything the user didn't allow, or null when all is on.
  Future<String?> enable(Backend b, {required bool work}) async {
    if (!supported) return 'This works on Android phones.';
    final missing = <String>[];
    var callerId = false;
    try {
      callerId = await _ch.invokeMethod<bool>('requestCallerId') ?? false;
    } catch (_) {}
    if (!callerId) missing.add('caller ID');
    if (!(await Permission.phone.request()).isGranted) missing.add('call status');
    if (!(await Permission.contacts.request()).isGranted) missing.add('contacts');
    await Permission.notification.request();
    await (await SharedPreferences.getInstance()).setBool(_key, true);
    await refresh(b, work: work);
    if (missing.isEmpty) return null;
    return 'Turned on, but without ${missing.join(' and ')}. You can allow ${missing.length == 1 ? 'it' : 'them'} in the phone’s settings.';
  }

  Future<void> disable() async {
    await (await SharedPreferences.getInstance()).setBool(_key, false);
    await clear();
  }

  /// Signing out: nothing of this account stays on the phone.
  Future<void> clear() async {
    if (!supported) return;
    try {
      await _ch.invokeMethod('clear');
    } catch (_) {}
  }

  /// Rebuilds what the phone knows: who's who, and what's open with them. Cheap; call it after
  /// the app loads or the mode changes.
  Future<void> refresh(Backend b, {required bool work}) async {
    if (!await enabled) return;
    try {
      final r = await Future.wait<Object>([b.contacts(), b.commitments()]);
      final contacts = r[0] as List<Contact>;
      final commitments = r[1] as List<Commitment>;
      final people = [
        for (final c in contacts)
          if ((c.phone ?? '').isNotEmpty)
            {
              'phone': c.phone,
              'name': c.company != null && c.company!.isNotEmpty && c.company != c.name ? '${c.name} · ${c.company}' : c.name,
              'note': _note(c, commitments),
              'work': work && c.isClient,
              if (c.appUserId != null) 'user_id': c.appUserId,
            },
      ];
      await _ch.invokeMethod('writeDirectory', {'json': jsonEncode({'caller_id': true, 'people': people})});
      if (await Permission.contacts.isGranted) {
        final onApp = [
          for (final c in contacts)
            if (c.appUserId != null && (c.phone ?? '').isNotEmpty) {'user_id': c.appUserId, 'phone': c.phone, 'name': c.name},
        ];
        await _ch.invokeMethod('syncContacts', {'json': jsonEncode(onApp)});
      }
    } catch (_) {
      // Best effort: the last directory written stays in place.
    }
  }

  /// "2 open · Send the revised quote, due Fri" for the caller-ID card.
  static String _note(Contact c, List<Commitment> all) {
    final name = c.name.toLowerCase();
    final company = (c.company ?? '').toLowerCase();
    final open = all.where((x) {
      final who = (x.clientName ?? '').toLowerCase();
      return x.isLive && who.isNotEmpty && (who == name || (company.isNotEmpty && who == company));
    }).toList()
      ..sort((a, b) => (a.dueAt ?? DateTime(9999)).compareTo(b.dueAt ?? DateTime(9999)));
    if (open.isEmpty) return '';
    final first = open.first;
    final due = first.dueAt == null ? '' : ' · ${dueLabel(first.dueAt)}';
    return '${open.length} open · ${first.byClient ? 'They: ' : ''}${first.title}$due';
  }
}
