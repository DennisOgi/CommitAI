import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../data/demo_backend.dart';
import '../../models/models.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';
import '../../widgets/phone_sheet.dart';
import '../auth/corporate_login_sheet.dart';
import '../billing/billing_screen.dart';
import '../booking/availability_screen.dart';
import '../../data/backend.dart';
import '../commitments/commitments_screen.dart';
import '../chat/chats_screen.dart';
import '../team/company_screens.dart';
import '../team/dashboard_screen.dart';
import 'contacts_screen.dart';
import '../../services/phone_link.dart';
import '../call/call_actions.dart';
import '../commitments/quick_commitment_sheet.dart';
import 'person_sheet.dart';
import 'recents_screen.dart';

class HomeShell extends StatefulWidget {
  const HomeShell({super.key});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _Tab {
  const _Tab(this.label, this.icon, this.selectedIcon, this.build, {this.action});
  final String label;
  final IconData icon;
  final IconData selectedIcon;
  final Widget Function() build;

  /// A button rather than a page (e.g. Meeting opens the new-meeting sheet).
  final void Function(BuildContext)? action;
}

class _HomeShellState extends State<HomeShell> {
  static final _noChat = ValueNotifier(0);
  int _index = 0;

  AppState? _app;

  /// App-wide short messages (e.g. commitments found in a chat just left).
  void _showNotice() {
    final msg = _app?.notice.value;
    if (msg == null || !mounted) return;
    _app!.notice.value = null;
    toast(context, msg, icon: Icons.handshake_rounded);
  }

  @override
  void dispose() {
    _app?.notice.removeListener(_showNotice);
    _app?.openTab.removeListener(_openTab);
    _app?.removeListener(_modeChanged);
    PhoneLink.instance.actions.removeListener(_phoneAction);
    super.dispose();
  }

  // ---- The phone's own phone app (caller ID, after-call notes, Contacts rows) ----
  AppMode? _linkedMode;

  /// The phone's directory follows the mode: Work mode shows clients, Personal shows contacts.
  void _modeChanged() {
    final app = _app;
    if (app == null || app.backend == null || app.isDemo || app.mode == _linkedMode) return;
    _linkedMode = app.mode;
    PhoneLink.instance.refresh(app.backend!, work: app.corporate);
  }

  void _phoneAction() {
    final a = PhoneLink.instance.actions.value;
    if (a == null) return;
    PhoneLink.instance.actions.value = null;
    _handlePhoneAction(a);
  }

  Future<void> _handlePhoneAction(PhoneLinkAction a) async {
    if (!mounted) return;
    switch (a.kind) {
      case 'call' when a.userId != null:
        await placeCall(context, name: a.name, calleeUserId: a.userId, video: a.video);
      case 'after_call':
        final saved = await showQuickCommitmentSheet(context, withName: a.name.isEmpty ? 'your contact' : a.name);
        if (saved == true && mounted) {
          toast(context, 'Saved. You’ll be reminded before it’s due.', icon: Icons.check_rounded);
          _app?.refresh();
        }
      case 'person':
        await showPersonSheet(context, name: a.name, phone: a.phone.isEmpty ? null : a.phone);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final app = AppScope.read(context);
      _app = app
        ..notice.addListener(_showNotice)
        ..openTab.addListener(_openTab);
      _openTab();
      app.addListener(_modeChanged);
      _modeChanged();
      PhoneLink.instance
        ..listen()
        ..actions.addListener(_phoneAction);
      PhoneLink.instance.takePending().then((a) {
        if (a != null) _handlePhoneAction(a);
      });
      if (app.pendingWorkSetup) {
        app.pendingWorkSetup = false;
        _switch(AppMode.corporate);
      }
    });
  }

  void _openTab() {
    final app = _app, label = app?.openTab.value;
    if (app == null || label == null || !mounted) return;
    app.openTab.value = null;
    final i = _tabs(app).indexWhere((t) => t.label == label);
    if (i >= 0) setState(() => _index = i);
  }

  List<_Tab> _tabs(AppState app) => [
        _Tab('Calls', Icons.call_outlined, Icons.call_rounded, () => const RecentsScreen()),
        if (app.chat != null) _Tab('Chats', Icons.chat_bubble_outline_rounded, Icons.chat_bubble_rounded, () => const ChatsScreen()),
        _Tab(app.corporate ? 'Clients' : 'Contacts', Icons.contacts_outlined, Icons.contacts_rounded, () => const ContactsScreen()),
        _Tab('Meeting', Icons.groups_outlined, Icons.groups_rounded, () => const SizedBox.shrink(),
            action: (context) => showMeetingSheet(context)),
        // Personal mode has commitments too (from recorded personal calls, private to the user).
        _Tab('Commitments', Icons.handshake_outlined, Icons.handshake_rounded, () => const CommitmentsScreen()),
        if (app.isManager) _Tab('Team', Icons.insights_outlined, Icons.insights_rounded, () => const DashboardScreen()),
      ];

  Future<void> _switch(AppMode target) async {
    final app = AppScope.read(context);
    final result = await app.switchTo(target);
    if (!mounted) return;
    switch (result) {
      case NeedsCorporateLogin():
        if (await showCorporateLogin(context) && mounted) {
          setState(() => _index = 0);
          toast(context, 'Work mode on. Calls are recorded and personal calls are held.', icon: Icons.business_center_rounded);
        }
      case Switched(:final held):
        setState(() => _index = 0);
        if (target == AppMode.personal && held.isNotEmpty) {
          _showHeld(held);
        } else {
          toast(context, target == AppMode.corporate ? 'Back in Work mode.' : 'Personal mode. Nothing is recorded.',
              icon: target == AppMode.corporate ? Icons.business_center_rounded : Icons.person_rounded);
        }
      case SwitchFailed(:final message):
        toast(context, message, icon: Icons.error_outline_rounded);
    }
  }

  void _showHeld(List<HeldCall> held) {
    showModalBottomSheet<void>(
      context: context,
      builder: (context) => Padding(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 28),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('While you were at work', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 4),
          Text('${held.length} personal call${held.length == 1 ? '' : 's'} held so you could focus.',
              style: Theme.of(context).textTheme.bodyMedium),
          const SizedBox(height: 14),
          for (final h in held)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Avatar(name: h.from, size: 40),
              title: Text(h.from),
              subtitle: Text('Tried to call at ${clock(h.at)}'),
              trailing: const Icon(Icons.call_rounded),
            ),
          const SizedBox(height: 8),
          FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Got it')),
        ]),
      ),
    );
  }

  void _menu(AppState app) {
    final demo = app.backend;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(
              leading: Avatar(name: app.session!.profile.fullName, size: 40),
              title: Text(app.session!.profile.fullName),
              subtitle: Text(app.corporate
                  ? '${app.session!.membership?.title ?? ''} · ${app.session!.organization?.name ?? ''} · ${app.session!.membership?.employeeId ?? ''}'
                  : 'Personal profile'),
            ),
            if (!app.isDemo)
              ListTile(
                leading: const Icon(Icons.timelapse_rounded),
                title: const Text('Minutes'),
                subtitle: FutureBuilder<BillingSummary?>(
                  future: app.backend!.billing(),
                  builder: (_, s) => Text(s.data == null
                      ? 'Free minutes each month, then top up by card'
                      : '${s.data!.total} min left${s.data!.enforced ? '' : ' · calls are free for now'}'),
                ),
                onTap: () {
                  Navigator.pop(sheet);
                  Navigator.of(context).push(MaterialPageRoute(builder: (_) => const BillingScreen()));
                },
              ),
            if (!app.isDemo)
              ListTile(
                leading: const Icon(Icons.event_available_rounded),
                title: const Text('My free hours'),
                subtitle: const Text('When people can book a call with you'),
                onTap: () {
                  Navigator.pop(sheet);
                  Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AvailabilityScreen()));
                },
              ),
            ListTile(
            leading: const Icon(Icons.phone_iphone_rounded),
            title: const Text('Your phone number'),
            subtitle: Text(app.myPhone ?? 'Add it so friends who have your number find you'),
            onTap: () {
              Navigator.pop(sheet);
              showPhoneNumberSheet(context);
            },
          ),
          if (app.corporate && (app.session!.membership?.isAdmin ?? false))
              ListTile(
                leading: const Icon(Icons.groups_rounded),
                title: const Text('Team & company'),
                subtitle: const Text('Add people, roles, who reports to whom'),
                onTap: () {
                  Navigator.pop(sheet);
                  Navigator.of(context).push(MaterialPageRoute(builder: (_) => const TeamAdminScreen()));
                },
              ),
            if (app.corporate)
              ListTile(
                leading: const Icon(Icons.lock_reset_rounded),
                title: const Text('Change Work PIN'),
                onTap: () {
                  Navigator.pop(sheet);
                  showChangePin(context);
                },
              ),
            if (!app.corporate && !app.isDemo)
              ListTile(
                leading: const Icon(Icons.domain_add_rounded),
                title: const Text('Register your company'),
                subtitle: const Text('Bring your team onto Commit Call'),
                onTap: () async {
                  Navigator.pop(sheet);
                  if (await showRegisterCompany(context) && mounted) {
                    Navigator.of(context).push(MaterialPageRoute(builder: (_) => const TeamAdminScreen(welcome: true)));
                  }
                },
              ),
            if (app.corporate && app.session!.membership?.corporateDid != null)
              ListTile(
                leading: const Icon(Icons.phone_in_talk_rounded),
                title: const Text('Your work number'),
                subtitle: Text(prettyPhone(app.session!.membership!.corporateDid)),
              ),
            if (demo is DemoBackend) ...[
              const Divider(),
              const SectionLabel('Demo tools', padding: EdgeInsets.fromLTRB(20, 12, 20, 4)),
              ListTile(
                leading: const Icon(Icons.business_rounded),
                title: const Text('Simulate a call from a client'),
                subtitle: const Text('Bello Foods calls your work line'),
                onTap: () {
                  Navigator.pop(sheet);
                  final msg = demo.simulateIncoming(fromClient: true);
                  if (msg != null) {
                    toast(context, msg, icon: Icons.voicemail_rounded);
                    app.refresh();
                  }
                },
              ),
              ListTile(
                leading: const Icon(Icons.emoji_people_rounded),
                title: const Text('Simulate a call from a friend'),
                subtitle: const Text('Chidi calls you app-to-app'),
                onTap: () {
                  Navigator.pop(sheet);
                  final msg = demo.simulateIncoming(fromClient: false);
                  if (msg != null) {
                    toast(context, msg, icon: Icons.do_not_disturb_on_rounded);
                    app.refresh();
                  }
                },
              ),
            ],
            const Divider(),
            StatefulBuilder(
              builder: (context, setSheet) => SwitchListTile(
                secondary: const Icon(Icons.fiber_manual_record_rounded),
                title: const Text('Record my personal calls'),
                subtitle: const Text('Kept only to find your commitments, then deleted.'),
                value: app.recordsPersonalCalls,
                onChanged: (v) async {
                  final err = await app.setRecordPersonalCalls(v);
                  setSheet(() {});
                  if (err != null && context.mounted) toast(context, err, icon: Icons.error_outline_rounded);
                },
              ),
            ),
            StatefulBuilder(
              builder: (context, setSheet) => SwitchListTile(
                secondary: const Icon(Icons.travel_explore_rounded),
                title: const Text('Let people find me'),
                subtitle: const Text('Anyone on Commit Call can search your name and call you. '
                    'Off: only people who know your email can.'),
                value: app.discoverable,
                onChanged: (v) async {
                  final err = await app.setDiscoverable(v);
                  setSheet(() {});
                  if (err != null && context.mounted) toast(context, err, icon: Icons.error_outline_rounded);
                },
              ),
            ),
            if (PhoneLink.instance.supported && !app.isDemo) const _PhoneLinkTile(),
            if (defaultTargetPlatform == TargetPlatform.android && !app.isDemo)
              StatefulBuilder(
                builder: (context, setSheet) => SwitchListTile(
                  secondary: const Icon(Icons.ring_volume_rounded),
                  title: const Text('Ring when the app is closed'),
                  subtitle: const Text('Calls reach you while you’re in other apps.'),
                  value: app.ringInBackground,
                  onChanged: (v) async {
                    await app.setRingInBackground(v);
                    setSheet(() {});
                  },
                ),
              ),
            if (defaultTargetPlatform == TargetPlatform.android && !app.isDemo)
              StatefulBuilder(
                builder: (context, setSheet) => SwitchListTile(
                  secondary: const Icon(Icons.record_voice_over_rounded),
                  title: const Text('Speak reminders'),
                  subtitle: const Text('A voice tells you what the reminder is about.'),
                  value: app.speakReminders,
                  onChanged: (v) async {
                    await app.setSpeakReminders(v);
                    setSheet(() {});
                  },
                ),
              ),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.logout_rounded, color: AppColors.danger),
              title: const Text('Sign out', style: TextStyle(color: AppColors.danger)),
              onTap: () {
                Navigator.pop(sheet);
                app.signOut();
              },
            ),
          ]),
        ),
      ),
    );
  }

  static const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  static const _days = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];

  String _greeting(DateTime now) => now.hour < 12
      ? 'Good morning'
      : now.hour < 17
          ? 'Good afternoon'
          : 'Good evening';

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final tabs = _tabs(app);
    if (_index >= tabs.length || tabs[_index].action != null) _index = 0;
    final p = app.palette;
    final now = DateTime.now();
    return Backdrop(
      palette: p,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          bottom: false,
          // Phone-proportioned column on tablets and desktop instead of stretched content.
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: Column(children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 16, 4),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text('${_days[now.weekday - 1]} · ${now.day} ${_months[now.month - 1]}'.toUpperCase(),
                            style: Theme.of(context).textTheme.labelSmall),
                        const SizedBox(height: 4),
                        Text('${_greeting(now)}, ${app.firstName}',
                            maxLines: 1, overflow: TextOverflow.ellipsis, style: AppType.display(22, weight: FontWeight.w500)),
                      ]),
                    ),
                    const SizedBox(width: 12),
                    Tooltip(
                      message: 'Account',
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () => _menu(app),
                        child: Avatar(name: app.session?.profile.fullName ?? '?', size: 42),
                      ),
                    ),
                  ]),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 20, 2),
                  child: Row(children: [
                    ModeSwitch(mode: app.mode, busy: app.switching, onChanged: _switch),
                    const SizedBox(width: 12),
                    Expanded(
                      child: AnimatedSwitcher(
                        duration: const Duration(milliseconds: 300),
                        layoutBuilder: (current, previous) =>
                            Stack(alignment: Alignment.centerLeft, children: [...previous, if (current != null) current]),
                        child: app.corporate
                            ? Row(key: const ValueKey('work'), children: [
                                const RecordingDot(),
                                const SizedBox(width: 7),
                                Flexible(
                                  child: Text(app.session?.organization?.name ?? 'On the record',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 12.5, color: AppColors.textDim, fontWeight: FontWeight.w600)),
                                ),
                              ])
                            : Text(app.recordsPersonalCalls ? '' : 'Not recorded',
                                key: const ValueKey('personal'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12.5, color: AppColors.textDim, fontWeight: FontWeight.w600)),
                      ),
                    ),
                  ]),
                ),
                AnimatedSize(
                  duration: const Duration(milliseconds: 250),
                  child: app.online ? const SizedBox(width: double.infinity) : const _OfflineBanner(),
                ),
                Expanded(
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 280),
                    switchInCurve: Curves.easeOutCubic,
                    transitionBuilder: (child, a) => FadeTransition(
                      opacity: a,
                      child: SlideTransition(position: Tween(begin: const Offset(0, .02), end: Offset.zero).animate(a), child: child),
                    ),
                    child: KeyedSubtree(key: ValueKey('${app.mode}-$_index-${tabs[_index].label}'), child: tabs[_index].build()),
                  ),
                ),
              ]),
            ),
          ),
        ),
        bottomNavigationBar: ListenableBuilder(
          listenable: app.chat ?? _noChat,
          builder: (context, _) => Dock(
            index: _index,
            onSelect: (i) {
              final action = tabs[i].action;
              if (action != null) return action(context);
              setState(() => _index = i);
            },
            items: [
              for (final t in tabs) DockItem(t.label, t.icon, t.selectedIcon, badge: t.label == 'Chats' ? app.chat?.unreadTotal ?? 0 : 0),
            ],
          ),
        ),
      ),
    );
  }
}

/// "Waiting for network", as messaging apps show it: everything saved stays usable;
/// calls, sending and changes need a connection.
class _OfflineBanner extends StatelessWidget {
  const _OfflineBanner();

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 2),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            color: AppColors.outline.withValues(alpha: .55),
            borderRadius: BorderRadius.circular(12),
          ),
          child: const Row(children: [
            Icon(Icons.cloud_off_rounded, size: 16, color: AppColors.textDim),
            SizedBox(width: 9),
            Expanded(
              child: Text('Waiting for network · showing saved data. Calls need internet.',
                  style: TextStyle(fontSize: 12.5, color: AppColors.textDim, fontWeight: FontWeight.w600)),
            ),
            SizedBox(width: 8),
            SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.6, color: AppColors.textDim)),
          ]),
        ),
      );
}


/// Settings: "Work with my phone app": caller ID, after-call notes, Commit Call in Contacts.
class _PhoneLinkTile extends StatefulWidget {
  const _PhoneLinkTile();

  @override
  State<_PhoneLinkTile> createState() => _PhoneLinkTileState();
}

class _PhoneLinkTileState extends State<_PhoneLinkTile> {
  bool? _on;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    PhoneLink.instance.enabled.then((v) {
      if (mounted) setState(() => _on = v);
    });
  }

  Future<void> _set(bool v) async {
    final app = AppScope.read(context);
    setState(() => _busy = true);
    String? msg;
    if (v) {
      msg = await PhoneLink.instance.enable(app.backend!, work: app.corporate);
    } else {
      await PhoneLink.instance.disable();
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _on = v;
    });
    toast(context, msg ?? (v ? 'Commit Call now works with your phone app.' : 'Turned off.'),
        icon: msg == null ? Icons.check_rounded : Icons.info_outline_rounded);
  }

  @override
  Widget build(BuildContext context) => SwitchListTile(
        secondary: const Icon(Icons.phone_forwarded_rounded),
        title: const Text('Work with my phone app'),
        subtitle: const Text('See who’s calling your number and what’s open with them, note commitments after a call, '
            'and start Commit Call calls from your phone’s contacts. Phone calls aren’t recorded.'),
        value: _on ?? false,
        onChanged: _on == null || _busy ? null : _set,
      );
}
