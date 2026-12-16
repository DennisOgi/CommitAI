import 'package:commit_ai/screens/agenda/reminder_call_screen.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2026, 12, 16, 10, 0);
  test('what the voice says', () {
    expect(spokenReminder('c', 'Call Stella back', DateTime(2026, 12, 16, 10, 15), 'Dr Chimaroke Udeichi', now: now),
        'Hi Dr. Your commitment to call Stella back is due at 10:15 A M.');
    expect(spokenReminder('c', 'Send the draft.', DateTime(2026, 12, 16, 9, 0), 'Ada Okafor', now: now),
        'Hi Ada. Your commitment to send the draft was due at 9 A M.');
    expect(spokenReminder('p', 'Stella', DateTime(2026, 12, 16, 14, 30), 'Ada Okafor', now: now),
        "Hi Ada. It's time for your call with Stella. Answer, and I'll ring them for you.");
    expect(spokenReminder('e', 'Board meeting', DateTime(2026, 12, 16, 14, 30), '', now: now),
        'Hi. Board meeting starts at 2:30 P M.');
  });
}
