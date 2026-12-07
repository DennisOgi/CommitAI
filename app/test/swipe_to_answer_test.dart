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
    return (calls, find.byIcon(Icons.call_rounded).last);
  }

  testWidgets('the hints are always shown', (t) async {
    await pump(t);
    expect(find.text('Swipe up to answer'), findsOneWidget);
    expect(find.text('Swipe down to decline'), findsOneWidget);
  });

  testWidgets('swipe up answers', (t) async {
    final (calls, handle) = await pump(t);
    await t.drag(handle, const Offset(0, -110));
    await t.pump(const Duration(milliseconds: 300));
    expect(calls, ['answer']);
  });

  testWidgets('swipe down declines', (t) async {
    final (calls, handle) = await pump(t);
    await t.drag(handle, const Offset(0, 110));
    await t.pump(const Duration(milliseconds: 300));
    expect(calls, ['decline']);
  });

  testWidgets('a tap or a short nudge does nothing (no pocket answers)', (t) async {
    final (calls, handle) = await pump(t);
    await t.tap(handle);
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text('Swipe the phone, don’t tap it'), findsOneWidget);
    await t.timedDrag(handle, const Offset(0, -30), const Duration(milliseconds: 600));
    await t.pump(const Duration(seconds: 4));
    expect(calls, isEmpty);
  });
}
