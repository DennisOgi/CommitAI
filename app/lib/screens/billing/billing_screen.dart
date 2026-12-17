import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../state/app_state.dart';
import '../../widgets/common.dart';

String naira(int n) {
  final s = n.toString();
  final b = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) b.write(',');
    b.write(s[i]);
  }
  return '₦$b';
}

/// Free minutes this month, prepaid minutes, buying more by card (Paystack), auto top-up.
class BillingScreen extends StatefulWidget {
  const BillingScreen({super.key, this.reason});

  /// Why it opened, e.g. "You've used your free minutes for this month."
  final String? reason;

  @override
  State<BillingScreen> createState() => _BillingScreenState();
}

class _BillingScreenState extends State<BillingScreen> with WidgetsBindingObserver {
  BillingSummary? _b;
  String? _error, _pendingRef, _busy;
  bool _saveCard = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed && _pendingRef != null) _confirm();
  }

  Future<void> _load() async {
    try {
      final b = await AppScope.read(context).backend!.billing();
      if (mounted) setState(() => _b = b);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _buy(Bundle bundle) async {
    final backend = AppScope.read(context).backend!;
    setState(() => _busy = bundle.id);
    try {
      final (ref, url) = await backend.startTopUp(bundle.id, saveCard: _saveCard);
      _pendingRef = ref;
      final opened = await launchUrl(Uri.parse(url), mode: LaunchMode.inAppBrowserView);
      if (!opened && mounted) toast(context, 'Couldn’t open the payment page.', icon: Icons.error_outline_rounded);
    } catch (e) {
      if (mounted) toast(context, '$e', icon: Icons.error_outline_rounded);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  /// Back from the payment page: check (for up to a minute) whether it went through.
  Future<void> _confirm() async {
    final ref = _pendingRef;
    if (ref == null || _busy == 'confirm') return;
    final backend = AppScope.read(context).backend!;
    setState(() => _busy = 'confirm');
    var status = 'pending';
    for (var i = 0; i < 12 && status == 'pending' && mounted; i++) {
      try {
        status = await backend.paymentStatus(ref);
      } catch (_) {}
      if (status == 'pending') await Future<void>.delayed(const Duration(seconds: 5));
    }
    if (!mounted) return;
    setState(() => _busy = null);
    if (status != 'pending') _pendingRef = null;
    toast(
      context,
      switch (status) {
        'success' => 'Payment received. Your minutes are ready.',
        'failed' => 'The payment didn’t go through. Nothing was charged.',
        _ => 'Still waiting for the bank. Your minutes appear here once it’s confirmed.',
      },
      icon: status == 'success' ? Icons.check_circle_rounded : Icons.hourglass_bottom_rounded,
    );
    await _load();
  }

  Future<void> _set(Future<BillingSummary?> Function(Backend) f) async {
    try {
      final b = await f(AppScope.read(context).backend!);
      if (mounted && b != null) setState(() => _b = b);
    } on ApiException catch (e) {
      if (mounted) toast(context, e.message, icon: Icons.error_outline_rounded);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = AppScope.of(context).palette;
    final b = _b;
    return Scaffold(
      appBar: AppBar(title: const Text('Minutes')),
      body: b == null
          ? Center(child: _error == null ? const CircularProgressIndicator() : Text(_error!, textAlign: TextAlign.center))
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
                if (widget.reason != null)
                  Card(
                    color: AppColors.warning.withValues(alpha: .12),
                    child: ListTile(leading: const Icon(Icons.info_outline_rounded, color: AppColors.warning), title: Text(widget.reason!)),
                  ),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(18),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('${b.total}', style: AppType.display(44, color: p.accent)),
                      const Text('minutes left', style: TextStyle(color: AppColors.textDim)),
                      const SizedBox(height: 14),
                      _Line('Free this month', b.freePaused ? 'Used up for everyone' : '${b.freeLeft} of ${b.freeAllowance} min'),
                      _Line('Bought', '${b.paid} min'),
                      if (b.resetsOn != null) _Line('Free minutes renew', shortDate(b.resetsOn!)),
                      const SizedBox(height: 6),
                      const Text('You pay for calls you make, per minute (each person in a meeting you host counts). '
                          'Calls you receive are free.', style: TextStyle(color: AppColors.textFaint, fontSize: 12.5)),
                    ]),
                  ),
                ),
                if (!b.enforced)
                  const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: Text('Calls are free for now. Your minutes are counted so you can see your use.',
                        style: TextStyle(color: AppColors.textDim)),
                  ),
                if (b.enforced) ...[
                  const SectionLabel('Buy minutes', padding: EdgeInsets.fromLTRB(0, 18, 0, 8)),
                  for (final x in b.bundles)
                    Card(
                      child: ListTile(
                        title: Text('${x.minutes} minutes', style: const TextStyle(fontWeight: FontWeight.w700)),
                        subtitle: Text('${x.name} · ${naira((x.naira / x.minutes).round())} a minute'),
                        trailing: FilledButton(
                          style: FilledButton.styleFrom(minimumSize: const Size(0, 40)),
                          onPressed: _busy != null ? null : () => _buy(x),
                          child: _busy == x.id
                              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                              : Text(naira(x.naira)),
                        ),
                      ),
                    ),
                  if (b.card == null)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      value: _saveCard,
                      onChanged: (v) => setState(() => _saveCard = v ?? true),
                      title: const Text('Keep my card for next time'),
                      subtitle: const Text('Paystack keeps it, not Commit Call. Needed for automatic top-up.'),
                    ),
                  if (_busy == 'confirm')
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 8),
                      child: Row(children: [
                        SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                        SizedBox(width: 10),
                        Text('Confirming your payment…'),
                      ]),
                    ),
                  if (b.card != null) ...[
                    const SectionLabel('Card', padding: EdgeInsets.fromLTRB(0, 18, 0, 8)),
                    Card(
                      child: Column(children: [
                        ListTile(
                          leading: const Icon(Icons.credit_card_rounded),
                          title: Text('${b.card!['brand']} •••• ${b.card!['last4']}'),
                          subtitle: b.card!['exp'] == null ? null : Text('Expires ${b.card!['exp']}'),
                          trailing: TextButton(
                            onPressed: () => _set((x) => x.forgetCard()),
                            child: const Text('Remove'),
                          ),
                        ),
                        SwitchListTile(
                          title: const Text('Top up automatically'),
                          subtitle: Text('When fewer than ${b.lowBalance} minutes are left, buy '
                              '${b.bundles.where((x) => x.id == b.autoBundle).map((x) => '${x.minutes} min for ${naira(x.naira)}').firstOrNull ?? 'a bundle'}.'),
                          value: b.autoTopUp,
                          onChanged: (v) => _set((x) => x.setAutoTopUp(v, bundle: b.autoBundle)),
                        ),
                        if (b.autoTopUp)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                            child: Wrap(spacing: 8, children: [
                              for (final x in b.bundles)
                                ChoiceChip(
                                  label: Text(naira(x.naira)),
                                  selected: x.id == b.autoBundle,
                                  onSelected: (_) => _set((y) => y.setAutoTopUp(true, bundle: x.id)),
                                ),
                            ]),
                          ),
                      ]),
                    ),
                  ],
                ],
                if (b.history.isNotEmpty) ...[
                  const SectionLabel('Recent', padding: EdgeInsets.fromLTRB(0, 18, 0, 4)),
                  for (final h in b.history)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: Icon(h['kind'] == 'topup' ? Icons.add_card_rounded : Icons.call_made_rounded,
                          color: h['kind'] == 'topup' ? AppColors.success : AppColors.textDim),
                      title: Text(h['kind'] == 'topup'
                          ? 'Bought ${h['note'] ?? 'minutes'} · ${naira((h['naira'] as num).toInt())}'
                          : 'Call with ${h['note'] ?? 'someone'}${h['free'] == true ? ' (free)' : ''}'),
                      subtitle: Text(whenLabel(DateTime.parse(h['at'] as String))),
                      trailing: Text('${(h['minutes'] as num) > 0 ? '+' : ''}${h['minutes']} min',
                          style: AppType.mono(13, color: (h['minutes'] as num) > 0 ? AppColors.success : AppColors.textDim)),
                    ),
                ],
              ]),
            ),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line(this.label, this.value);
  final String label, value;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(children: [
          Text(label, style: const TextStyle(color: AppColors.textDim)),
          const Spacer(),
          Text(value, style: const TextStyle(fontWeight: FontWeight.w600)),
        ]),
      );
}
