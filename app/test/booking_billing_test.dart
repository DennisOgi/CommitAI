import 'package:commit_ai/data/backend.dart';
import 'package:commit_ai/screens/billing/billing_screen.dart';
import 'package:commit_ai/screens/booking/availability_screen.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('free hours read as ranges', () {
    expect(hoursSummary({}), 'Not available');
    expect(hoursSummary({9, 10, 11, 14}), '9 AM – 12 PM, 2 PM – 3 PM');
    expect(hoursSummary({11, 12}), '11 AM – 1 PM');
  });

  test('availability goes to the server by the hour', () {
    final a = Availability(weekly: {'mon': {10, 9}, 'tue': {}}, overrides: {'2026-12-24': {}});
    final j = a.toJson();
    expect(j['weekly'], {'mon': [9, 10]});
    expect(j['overrides'], {'2026-12-24': <int>[]});
    expect(Availability.fromJson(j).weekly['mon'], {9, 10});
  });

  test('free slots are grouped by day, in local time', () {
    final cal = FreeCalendar.fromJson({
      'name': 'Chidi',
      'minutes': 30,
      'days': [
        {'date': '2026-12-21', 'slots': ['2026-12-21T09:00:00+01:00', '2026-12-21T09:30:00+01:00']},
      ],
    });
    expect(cal.days.values.single, hasLength(2));
  });

  test('money and minutes', () {
    expect(naira(2500), '₦2,500');
    expect(naira(1000000), '₦1,000,000');
    final b = BillingSummary({'free_left_minutes': 20, 'paid_minutes': 50, 'free_paused': true, 'enforced': true});
    expect(b.total, 50);
  });
}
