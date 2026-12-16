import 'package:commit_ai/screens/commitments/commit_notice.dart';
import 'package:commit_ai/screens/home/invite.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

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

  testWidgets('starts as one short line; tap shows the full note, ✕ folds it again', (t) async {
    await pump(t);
    const line = 'What’s agreed is tracked';
    expect(find.text(line), findsOneWidget);
    expect(find.textContaining('keep track of all that we agree', findRichText: true), findsNothing);
    final compact = t.getSize(find.byType(CommitNotice)).height;
    expect(compact, lessThan(32), reason: 'compact note is one line (was $compact)');

    await t.tap(find.text(line));
    await t.pumpAndSettle();
    expect(find.textContaining('keep track of all that we agree', findRichText: true), findsOneWidget);
    final full = t.getSize(find.byType(CommitNotice)).height;
    // The test font draws every character as a full square (about twice as wide as the app's
    // font), so 160 here is roughly 4 short lines on a phone.
    expect(full, lessThan(160), reason: 'the full note should not take over the screen (was $full)');

    await t.tap(find.byIcon(Icons.close_rounded));
    await t.pumpAndSettle();
    expect(find.text(line), findsOneWidget);
  });

  test('the invite carries the same words', () {
    expect(commitNotice, contains('keep track of all that we agree'));
  });
}
