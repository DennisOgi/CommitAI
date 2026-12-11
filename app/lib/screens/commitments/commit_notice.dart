import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/theme.dart';
import '../home/invite.dart';

/// The note under Calls / Chats / Meetings: what Commit Call keeps track of, and a way to
/// invite people. Quiet by design (small, muted, no box) so it never competes with the
/// commitments themselves; once read, ✕ shrinks it to a single line (remembered).
class CommitNotice extends StatefulWidget {
  const CommitNotice({super.key});

  @override
  State<CommitNotice> createState() => _CommitNoticeState();
}

class _CommitNoticeState extends State<CommitNotice> {
  static const _key = 'commit_notice_compact';
  bool _compact = false;
  late final TapGestureRecognizer _invite = TapGestureRecognizer()..onTap = _openInvite;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      if (mounted && (p.getBool(_key) ?? false)) setState(() => _compact = true);
    }).catchError((_) {});
  }

  @override
  void dispose() {
    _invite.dispose();
    super.dispose();
  }

  void _openInvite() => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const InviteScreen()));

  Future<void> _setCompact(bool v) async {
    setState(() => _compact = v);
    try {
      (await SharedPreferences.getInstance()).setBool(_key, v);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    const muted = TextStyle(fontSize: 12.5, height: 1.4, color: AppColors.textDim);
    final link = TextStyle(fontSize: 12.5, height: 1.4, color: accent, fontWeight: FontWeight.w700);
    return AnimatedSize(
      duration: const Duration(milliseconds: 200),
      alignment: Alignment.topCenter,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 0, 0, 0),
        child: _compact
            // One line: tap to read it again, or invite straight away.
            ? InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => _setCompact(false),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(children: [
                    Icon(Icons.verified_outlined, size: 15, color: accent),
                    const SizedBox(width: 6),
                    const Expanded(
                      child: Text('Calls, chats and meetings are tracked', maxLines: 1, overflow: TextOverflow.ellipsis, style: muted),
                    ),
                    GestureDetector(onTap: _openInvite, child: Text('Invite', style: link)),
                    const SizedBox(width: 6),
                  ]),
                ),
              )
            : Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(Icons.verified_outlined, size: 15, color: accent),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text.rich(
                    TextSpan(children: [
                      const TextSpan(text: commitNotice, style: muted),
                      const TextSpan(text: '  '),
                      TextSpan(text: 'Invite friends ›', style: link, recognizer: _invite),
                    ]),
                  ),
                ),
                // Shrink to one line once read.
                InkWell(
                  customBorder: const CircleBorder(),
                  onTap: () => _setCompact(true),
                  child: const Padding(
                    padding: EdgeInsets.fromLTRB(8, 0, 4, 6),
                    child: Icon(Icons.close_rounded, size: 16, color: AppColors.textFaint),
                  ),
                ),
              ]),
      ),
    );
  }
}
