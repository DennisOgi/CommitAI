import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../core/theme.dart';
import '../home/invite.dart';

/// The note under Calls / Chats / Meetings: what Commit Call keeps track of, and a way to
/// invite people. One short line; the full text only when tapped, and ✕ folds it again.
class CommitNotice extends StatefulWidget {
  const CommitNotice({super.key});

  @override
  State<CommitNotice> createState() => _CommitNoticeState();
}

class _CommitNoticeState extends State<CommitNotice> {
  bool _compact = true;
  late final TapGestureRecognizer _invite = TapGestureRecognizer()..onTap = _openInvite;

  @override
  void dispose() {
    _invite.dispose();
    super.dispose();
  }

  void _openInvite() => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const InviteScreen()));

  void _setCompact(bool v) => setState(() => _compact = v);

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
                      child: Text('What’s agreed is tracked', maxLines: 1, overflow: TextOverflow.ellipsis, style: muted),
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
