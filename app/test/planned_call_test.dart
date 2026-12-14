import 'package:commit_ai/models/models.dart';
import 'package:commit_ai/screens/commitments/planned_call.dart';
import 'package:commit_ai/state/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Commitment promise({DateTime? at, String? name = 'Stella Obi', String status = 'open', Map<String, dynamic>? scheduled}) =>
    Commitment.fromJson({
      'id': 'c1',
      'title': 'Call Stella',
      'status': status,
      'created_at': DateTime.now().toUtc().toIso8601String(),
      if (name != null)
        'action': {'type': 'call', 'name': name, 'user_id': 'u1', 'at': at?.toUtc().toIso8601String(), 'scheduled': scheduled},
    });

Map<String, dynamic> planned(String response, DateTime at, {DateTime? suggested}) => {
      'id': 'p1', 'outgoing': true, 'name': 'Stella Obi', 'user_id': 'u1', 'commitment_id': 'c1', //
      'at': at.toUtc().toIso8601String(), 'status': 'scheduled', 'response': response,
      'suggested_at': suggested?.toUtc().toIso8601String(),
    };

Future<void> show(WidgetTester t, Commitment c) => t.pumpWidget(AppScope(
      state: AppState(),
      child: MaterialApp(home: Scaffold(body: SizedBox(width: 300, child: CallActionChip(c: c)))),
    ));

void main() {
  final now = DateTime.now();
  final tomorrow2pm = DateTime(now.year, now.month, now.day + 1, 14);

  test('times read the way people say them', () {
    expect(callTimeLabel(tomorrow2pm), startsWith('Tomorrow '));
    expect(callTimeLabel(now), startsWith('Today '));
  });

  testWidgets('a promise to call offers the call, and needs approval', (t) async {
    await show(t, promise(at: tomorrow2pm));
    expect(find.textContaining('Call Stella · Tomorrow'), findsOneWidget);
    await t.tap(find.text('Approve'));
    await t.pumpAndSettle();
    expect(find.text('Call Stella Obi'), findsOneWidget); // the approval sheet: nothing planned yet
    expect(t.widget<ButtonStyleButton>(find.ancestor(of: find.text('Approve').last, matching: find.bySubtype<FilledButton>())).enabled, isTrue);
    await t.tap(find.text('Not now'));
    await t.pumpAndSettle();
    expect(find.textContaining('Call Stella · Tomorrow'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('no time said: asks for one before it can be approved', (t) async {
    await show(t, promise());
    expect(find.text('Call Stella · pick a time'), findsOneWidget);
    await t.tap(find.text('Approve'));
    await t.pumpAndSettle();
    expect(find.text('Pick a day and time'), findsOneWidget);
    expect(t.widget<ButtonStyleButton>(find.ancestor(of: find.text('Approve').last, matching: find.bySubtype<FilledButton>())).enabled, isFalse);
  });

  testWidgets('shows what the other person said', (t) async {
    await show(t, promise(scheduled: planned('accepted', tomorrow2pm)));
    expect(find.text('Accepted'), findsOneWidget);
    await show(t, promise(scheduled: planned('suggested', tomorrow2pm, suggested: tomorrow2pm.add(const Duration(hours: 2)))));
    expect(find.textContaining('Stella suggests Tomorrow'), findsOneWidget);
    await t.tap(find.text('Answer'));
    await t.pumpAndSettle();
    expect(find.textContaining('Agree to Tomorrow'), findsOneWidget);
    expect(find.text('Cancel this call'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('nothing on other commitments, or once it is kept', (t) async {
    await show(t, promise(name: null));
    expect(find.byType(InkWell), findsNothing);
    await show(t, promise(at: tomorrow2pm, status: 'fulfilled'));
    expect(find.byType(InkWell), findsNothing);
  });
}
