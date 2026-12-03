-- Commitment history records priority changes (low / medium / high decides how hard the app reminds).
alter table commitment_events drop constraint if exists commitment_events_kind_check;
alter table commitment_events add constraint commitment_events_kind_check check (kind in (
  'created', 'confirmed', 'status_changed', 'due_changed', 'comment', 'nudge', 'reminder', 'escalated', 'priority_changed'));
