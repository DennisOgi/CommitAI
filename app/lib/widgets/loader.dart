import 'package:flutter/material.dart';

import '../data/backend.dart';
import '../state/app_state.dart';
import 'common.dart';

/// Loads a screen's data, "show what you have, refresh quietly":
/// * shows the last data straight away, from memory or the copy saved on the phone,
///   then refreshes from the server in the background (no spinner when switching tabs);
/// * a spinner only appears the very first time, when nothing is saved yet;
/// * reloads when the app's data changes (dataVersion) or the mode switches; pull-to-refresh
///   uses the reload callback.
class Loader<T> extends StatefulWidget {
  const Loader({super.key, required this.load, required this.builder, this.empty});
  final Future<T> Function(Backend backend) load;
  final Widget Function(BuildContext context, T data, Future<void> Function() reload) builder;
  final Widget? empty;

  @override
  State<Loader<T>> createState() => _LoaderState<T>();
}

class _LoaderState<T> extends State<Loader<T>> {
  T? _data;
  bool _has = false;
  Object? _error;
  bool _checkedCache = false;
  int _version = -1;
  Object? _mode;
  int _generation = 0;

  Future<void> _fetch({bool useCache = false}) async {
    final app = AppScope.read(context);
    final b = app.backend;
    if (b == null) return;
    final id = app.session?.profile.id;
    if (id != null) b.cacheScope(id, app.mode.name);
    final gen = ++_generation;
    if (useCache && !_has) {
      final saved = await b.cachedOnly(widget.load);
      if (!mounted || gen != _generation) return;
      setState(() {
        _checkedCache = true;
        if (saved != null) {
          _data = saved;
          _has = true;
        }
      });
    }
    try {
      final fresh = await widget.load(b);
      if (!mounted || gen != _generation) return;
      setState(() {
        _data = fresh;
        _has = true;
        _error = null;
        _checkedCache = true;
      });
    } catch (e) {
      if (!mounted || gen != _generation) return;
      // With data on screen, a failed refresh keeps it (offline): only show the error otherwise.
      setState(() {
        _checkedCache = true;
        if (!_has) _error = e;
      });
    }
  }

  Future<void> _reload() => _fetch();

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    if (app.dataVersion != _version || app.mode != _mode) {
      final modeChanged = _mode != null && app.mode != _mode;
      _version = app.dataVersion;
      _mode = app.mode;
      if (modeChanged) {
        _has = false; // the other mode's data must not show
        _data = null;
        _checkedCache = false;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _fetch(useCache: true);
      });
    }
    if (_has) return widget.builder(context, _data as T, _reload);
    if (_error != null) {
      return Center(
        child: EmptyState(
          icon: Icons.cloud_off_rounded,
          title: 'Couldn’t load this',
          body: '$_error',
          action: OutlinedButton(
              onPressed: () {
                setState(() => _error = null);
                _fetch();
              },
              child: const Text('Try again')),
        ),
      );
    }
    // Checking the phone's saved copy takes a moment: blank, not a spinner flash.
    return _checkedCache ? const Center(child: CircularProgressIndicator()) : const SizedBox.shrink();
  }
}
