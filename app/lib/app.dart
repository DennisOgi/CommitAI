import 'package:flutter/material.dart';

import 'core/theme.dart';
import 'data/backend.dart';
import 'screens/auth/onboarding_screen.dart';
import 'screens/auth/welcome_screen.dart';
import 'agenda/agenda.dart';
import 'models/models.dart';
import 'screens/agenda/reminder_call_screen.dart';
import 'screens/agenda/agenda_screen.dart';
import 'screens/billing/billing_screen.dart';
import 'screens/call/in_call_screen.dart';
import 'screens/call/incoming_call_screen.dart';
import 'screens/commitments/commitment_detail_screen.dart';
import 'screens/chat/chat_screen.dart';
import 'screens/commitments/planned_call.dart';
import 'services/reminder_service.dart';
import 'screens/home/home_shell.dart';
import 'services/push_service.dart';
import 'state/app_state.dart';
import 'widgets/common.dart';

final navigatorKey = GlobalKey<NavigatorState>();

class CommitApp extends StatefulWidget {
  const CommitApp({super.key});

  @override
  State<CommitApp> createState() => _CommitAppState();
}

class _CommitAppState extends State<CommitApp> with WidgetsBindingObserver {
  final state = AppState();
  (Backend, bool)? _pushedFor;

  @override
  void initState() {
    super.initState();
    state.boot();
    WidgetsBinding.instance.addObserver(this);
    state.incoming.addListener(_onIncoming);
    // Tapping a message notification opens that chat.
    ReminderService.onTap = (payload, action) {
      if (payload.startsWith('review:')) {
        _openCommitments(); // they wait there, under "Needs your review"
        return;
      }
      if (payload.startsWith('remind:')) {
        _onReminder(payload, action);
        return;
      }
      if (payload.startsWith('agenda:') || payload.startsWith('billing:')) {
        _openPage(payload.startsWith('agenda:') ? const AgendaScreen() : const BillingScreen());
        return;
      }
      if (payload.startsWith('plan:')) {
        _openPlanned(payload.substring(5));
        return;
      }
      if (!payload.startsWith('chat:')) return;
      final parts = payload.substring(5).split('|');
      if (parts.length < 3) return;
      _openChat(parts[0], parts[1], parts.sublist(2).join('|'));
    };
    PushService.onNews = (type) {
      if (type == 'review_call') state.checkNewReviews();
      if (type == 'scheduled_call') state.syncPlannedCalls();
      if (type == 'appointment') {
        state.syncAppointments();
        state.syncPlannedCalls();
      }
    };
    state.addListener(_onState);
  }

  /// Opened from a message notification: wait (briefly) for sign-in and chat to be ready.
  Future<void> _openChat(String conv, String otherId, String name) async {
    for (var i = 0; i < 30 && (state.chat == null || navigatorKey.currentState == null); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    if (state.chat == null) return;
    navigatorKey.currentState?.push(MaterialPageRoute(builder: (_) => ChatScreen(conversationId: conv, otherId: otherId, otherName: name)));
  }

  void _onState() {
    if (state.status == AuthStatus.ready) _checkRingingReminder();
    final b = state.backend;
    final push = state.session?.push ?? false;
    // Once per sign-in, and again if the server switches push on later.
    if (b != null && state.session != null && _pushedFor != (b, push)) {
      _pushedFor = (b, push);
      state.startPush().catchError((_) {});
    }
  }

  /// Opened from a notification: wait (briefly) for sign-in and the first screen.
  Future<BuildContext?> _ready() async {
    for (var i = 0; i < 40 && (state.status != AuthStatus.ready || navigatorKey.currentState == null); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    if (state.status != AuthStatus.ready) return null;
    return navigatorKey.currentState?.overlay?.context;
  }

  Future<void> _openPage(Widget page) async {
    if (await _ready() == null) return;
    await state.syncAppointments();
    navigatorKey.currentState?.push(MaterialPageRoute(builder: (_) => page));
  }

  /// News about a planned call was tapped: show it, with what can be done.
  Future<void> _openPlanned(String id) async {
    if (await _ready() == null) return;
    await state.syncPlannedCalls();
    final p = state.plannedCalls.value.where((x) => x.id == id && x.active).firstOrNull;
    final ctx = navigatorKey.currentState?.overlay?.context;
    if (p != null && ctx != null && ctx.mounted) await showPlannedCall(ctx, p);
  }

  bool _reminderOnScreen = false;

  /// A reminder notification was tapped, or its Done / Snooze button pressed.
  Future<void> _onReminder(String payload, String? action) async {
    final parts = payload.split(':');
    if (parts.length > 2 && parts[1] == 'p' && (action == 'callnow' || action == 'snooze')) {
      final ctx = await _ready();
      if (action == 'callnow') {
        if (ctx != null && ctx.mounted) await makePlannedCall(ctx, parts[2]);
      } else {
        await snoozePlannedCall(state, payload);
      }
      return;
    }
    if (action == 'snooze') {
      await ReminderService.instance.snooze(payload);
      return;
    }
    if (action == 'done' && parts.length > 2) {
      final kind = parts[1], id = parts[2];
      try {
        if (kind == 'c') {
          await state.backend?.updateCommitment(id, status: CommitmentStatus.fulfilled);
          state.refresh();
          await state.syncReminders();
        } else if (kind == 'r') {
          final all = await AgendaStore.instance.reminders();
          final r = all.where((x) => x.id == id).firstOrNull;
          if (r != null) {
            r.done = true;
            await AgendaStore.instance.update(r);
          }
        }
      } catch (_) {}
      return;
    }
    if (parts.length > 4 && parts[4] == 'call') {
      _showReminderCall(payload);
    } else if (parts.length > 2 && parts[1] == 'c') {
      await _openCommitments(commitmentId: parts[2]);
    }
  }

  /// A notification about commitments was tapped: the Commitments page, and the one it was about.
  Future<void> _openCommitments({String? commitmentId}) async {
    if (await _ready() == null) return;
    final nav = navigatorKey.currentState;
    if (nav == null) return;
    if (!(state.calls?.busy ?? false)) nav.popUntil((r) => r.isFirst); // never closes a call
    state.openTab.value = 'Commitments';
    if (commitmentId == null) return;
    try {
      final c = (await state.backend!.commitments()).where((x) => x.id == commitmentId).firstOrNull;
      if (c != null) await nav.push(MaterialPageRoute(builder: (_) => CommitmentDetailScreen(commitment: c)));
    } catch (_) {}
  }

  void _showReminderCall(String payload) {
    if (_reminderOnScreen || navigatorKey.currentState == null) return;
    _reminderOnScreen = true;
    navigatorKey.currentState!
        .push(MaterialPageRoute(fullscreenDialog: true, builder: (_) => ReminderCallScreen(payload: payload)))
        .whenComplete(() => _reminderOnScreen = false);
  }

  /// Opened from the full-screen alert (or brought back) while a high-priority reminder rings.
  Future<void> _checkRingingReminder() async {
    if (state.status != AuthStatus.ready) return;
    final p = await ReminderService.instance.ringingReminder();
    if (p != null) _showReminderCall(p);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) {
      _checkRingingReminder();
      state.resumed();
    }
  }

  void _onIncoming() {
    final call = state.incoming.value;
    if (call == null) return;
    state.incoming.value = null;
    final ctx = navigatorKey.currentContext;
    if (ctx != null) ScaffoldMessenger.maybeOf(ctx)?.clearSnackBars(); // nothing may cover the call
    if (call.autoAccept) {
      final calls = state.calls;
      if (calls == null || calls.busy) return;
      navigatorKey.currentState?.push(MaterialPageRoute(fullscreenDialog: true, builder: (_) => const InCallScreen()));
      calls.accept(call);
      return;
    }
    navigatorKey.currentState?.push(PageRouteBuilder(
      opaque: true,
      transitionDuration: const Duration(milliseconds: 350),
      pageBuilder: (_, __, ___) => IncomingCallScreen(call: call),
      transitionsBuilder: (_, a, __, child) => FadeTransition(opacity: a, child: child),
    ));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    state.incoming.removeListener(_onIncoming);
    state.removeListener(_onState);
    state.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AppScope(
      state: state,
      child: ListenableBuilder(
        listenable: state,
        builder: (context, _) => MaterialApp(
          title: 'Commit Call',
          debugShowCheckedModeBanner: false,
          navigatorKey: navigatorKey,
          theme: buildTheme(state.palette),
          themeAnimationDuration: const Duration(milliseconds: 450),
          home: AnimatedSwitcher(
            duration: const Duration(milliseconds: 400),
            child: KeyedSubtree(
              key: ValueKey(state.status),
              child: switch (state.status) {
                AuthStatus.loading => const SplashScreen(),
                AuthStatus.signedOut => const WelcomeScreen(),
                AuthStatus.offline => const OfflineScreen(),
                AuthStatus.onboarding => const OnboardingScreen(),
                AuthStatus.ready => const HomeShell(),
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// Shown while the app restores the session. Matches the native launch screen
/// (ink background, the mark centred) so there is no visible jump.
class SplashScreen extends StatelessWidget {
  const SplashScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const CommitLogo(size: 96),
            const SizedBox(height: 20),
            // Same lettering as the native launch screen, so there's no visible jump.
            const Text('Commit Call',
                style: TextStyle(color: Colors.white, fontSize: 26, fontWeight: FontWeight.w800, letterSpacing: -.3)),
            const SizedBox(height: 32),
            SizedBox(
              width: 120,
              child: LinearProgressIndicator(
                minHeight: 2,
                borderRadius: BorderRadius.circular(2),
                backgroundColor: AppColors.outline,
              ),
            ),
          ]),
        ),
      );
}

/// The server can't be reached while restoring a signed-in session. The user stays
/// signed in; they just retry.
class OfflineScreen extends StatelessWidget {
  const OfflineScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: EmptyState(
            icon: Icons.wifi_off_rounded,
            title: 'Can’t reach Commit Call',
            body: 'Check your internet connection. You’re still signed in; we’ll pick up where you left off.',
            action: Column(mainAxisSize: MainAxisSize.min, children: [
              FilledButton.icon(
                onPressed: app.retryBoot,
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('Try again'),
              ),
              TextButton(onPressed: app.signOut, child: const Text('Sign out')),
            ]),
          ),
        ),
      ),
    );
  }
}

//// The Commit mark: the blue rounded square with the phone, as on the app icon.
class CommitLogo extends StatelessWidget {
  const CommitLogo({super.key, this.size = 48});
  final double size;

  @override
  Widget build(BuildContext context) => Semantics(
        label: 'Commit Call',
        image: true,
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(size * .22),
            boxShadow: [BoxShadow(color: const Color(0xFF0046DC).withValues(alpha: .35), blurRadius: size * .35, offset: Offset(0, size * .08))],
          ),
          child: Image.asset('assets/branding/logo_mark.png', width: size, height: size, filterQuality: FilterQuality.medium),
        ),
      );
}

/// The horizontal "phone | Commit" logo.
class CommitWordmark extends StatelessWidget {
  const CommitWordmark({super.key, this.height = 40});
  final double height;

  @override
  Widget build(BuildContext context) => Semantics(
        label: 'Commit Call',
        image: true,
        child: Image.asset('assets/branding/logo_wordmark.png', height: height, filterQuality: FilterQuality.medium),
      );
}
