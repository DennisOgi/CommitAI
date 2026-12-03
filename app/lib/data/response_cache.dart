import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// The last server answer for each screen's data, kept in memory and in a file on the phone,
/// so screens show instantly (even right after the app opens) and refresh in the background.
///
/// Scoped per signed-in user and per mode (Personal / Work), and wiped on sign-out.
class ResponseCache {
  final Map<String, Object?> _memory = {};
  String? _scope; // "<user id>/<mode>"
  Directory? _dir;

  static const _persist = ['/v1/me', '/v1/calls', '/v1/commitments', '/v1/contacts', '/v1/dashboard', '/v1/org', '/v1/me/invites'];
  static const _never = ['/v1/calls/incoming'];

  /// Which user and mode the cache belongs to now.
  void scope(String userId, String mode) => _scope = '$userId/$mode';

  bool _cacheable(String path) =>
      _scope != null && !_never.any(path.startsWith) && _persist.any((p) => path == p || path.startsWith('$p/') || path.startsWith('$p?'));

  String _key(String path) => '$_scope|$path';

  Future<File?> _file(String key) async {
    if (kIsWeb) return null;
    try {
      _dir ??= Directory('${(await getApplicationSupportDirectory()).path}/api_cache');
      final name = base64Url.encode(utf8.encode(key)).replaceAll('=', '');
      return File('${_dir!.path}/${name.length > 200 ? name.substring(0, 200) + name.hashCode.toString() : name}.json');
    } catch (_) {
      return null;
    }
  }

  /// The cached answer for a GET, or null.
  Future<Object?> read(String path) async {
    if (!_cacheable(path)) return null;
    final key = _key(path);
    if (_memory.containsKey(key)) return _memory[key];
    try {
      final f = await _file(key);
      if (f == null || !await f.exists()) return null;
      final v = jsonDecode(await f.readAsString());
      _memory[key] = v;
      return v;
    } catch (_) {
      return null;
    }
  }

  /// Remember a fresh answer (memory now, file in the background).
  void write(String path, Object? value) {
    if (!_cacheable(path)) return;
    final key = _key(path);
    _memory[key] = value;
    unawaited(() async {
      try {
        final f = await _file(key);
        if (f == null) return;
        await f.parent.create(recursive: true);
        await f.writeAsString(jsonEncode(value), flush: false);
      } catch (_) {}
    }());
  }

  /// Sign-out: forget everything, on the phone too.
  Future<void> clear() async {
    _memory.clear();
    _scope = null;
    try {
      _dir ??= kIsWeb ? null : Directory('${(await getApplicationSupportDirectory()).path}/api_cache');
      if (_dir != null && await _dir!.exists()) await _dir!.delete(recursive: true);
    } catch (_) {}
  }
}
