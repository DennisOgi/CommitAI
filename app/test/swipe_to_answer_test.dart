import 'package:commit_ai/screens/call/incoming_call_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<(List<String>, Finder)> pump(WidgetTester t) async {
    final calls = <String>[];
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(child: SwipeToAnswer(onAnswer: () => calls.add('answer'), onDecline: () => calls.add('decline'))),
      ),
    ));
    // The handle is the phone icon that isn't one of the two ends (the last one painted).
    return (calls, find.byIcon(Icons.call_rounded).last);
  }

  testWidgets('both ends are labelled', (t) async {
    await pump(t);
    expect(find.text('Answer'), findsOneWidget);
    expect(find.text('Decline'), findsOneWidget);
    expect(find.text('Slide to answer or decline'), findsOneWidget);
  });

  testWidgets('slide right answers', (t) async {
    final (calls, handle) = await pump(t);
    await t.drag(handle, const Offset(160, 0));
    await t.pump(const Duration(milliseconds: 300));
    expect(calls, ['answer']);
  });

  testWidgets('slide left declines', (t) async {
    final (calls, handle) = await pump(t);
    await t.drag(handle, const Offset(-160, 0));
    await t.pump(const Duration(milliseconds: 300));
    expect(calls, ['decline']);
  });

  testWidgets('a tap or a short nudge does nothing (no pocket answers)', (t) async {
    final (calls, handle) = await pump(t);
    await t.tap(handle);
    await t.pump(const Duration(milliseconds: 250));
    expect(find.text('Slide the button, don’t tap it'), findsOneWidget);
    await t.timedDrag(handle, const Offset(30, 0), const Duration(milliseconds: 600));
    await t.pump(const Duration(seconds: 4));
    expect(calls, isEmpty);
  });
}
