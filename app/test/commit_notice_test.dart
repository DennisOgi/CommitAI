import 'package:commit_ai/screens/commitments/commit_notice.dart';
import 'package:commit_ai/screens/home/invite.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The note under Calls / Chats / Meetings must stay small at phone width.
void main() {
  Future<void> pump(WidgetTester t) async {
    t.view.physicalSize = const Size(360, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: Padding(
          padding: EdgeInsets.symmetric(horizontal: 16), // the Commitments page's own margins
          child: Align(alignment: Alignment.topLeft, child: CommitNotice()),
        ),
      ),
    ));
    await t.pumpAndSettle();
  }

  testWidgets('full note is a few small lines; ✕ shrinks it to one, tap brings it back', (t) async {
    SharedPreferences.setMockInitialValues({});
    await pump(t);
    expect(find.textContaining('keep track of all that we agree', findRichText: true), findsOneWidget);
    final full = t.getSize(find.byType(CommitNotice)).height;
    // The test font draws every character as a full square (about twice as wide as the app's
    // font), so 160 here is roughly 4 short lines on a phone. It guards against the note growing.
    expect(full, lessThan(160), reason: 'the full note should not take over the screen (was $full)');

    await t.tap(find.byIcon(Icons.close_rounded));
    await t.pumpAndSettle();
    final compact = t.getSize(find.byType(CommitNotice)).height;
    expect(compact, lessThan(32), reason: 'compact note is one line (was $compact)');
    expect(find.text('Calls, chats and meetings are tracked'), findsOneWidget);
    expect((await SharedPreferences.getInstance()).getBool('commit_notice_compact'), isTrue);

    await t.tap(find.text('Calls, chats and meetings are tracked'));
    await t.pumpAndSettle();
    expect(find.textContaining('keep track of all that we agree', findRichText: true), findsOneWidget);
    // ignore: avoid_print
    print('note height at 360px: full ${full.toStringAsFixed(0)}px, compact ${compact.toStringAsFixed(0)}px');
  });

  testWidgets('remembers the compact choice', (t) async {
    SharedPreferences.setMockInitialValues({'commit_notice_compact': true});
    await pump(t);
    expect(find.text('Calls, chats and meetings are tracked'), findsOneWidget);
  });

  test('the invite carries the same words', () {
    expect(commitNotice, contains('keep track of all that we agree'));
  });
}
