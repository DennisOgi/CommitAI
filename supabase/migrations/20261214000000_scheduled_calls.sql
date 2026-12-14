-- Calls Commit Call makes for the user, approved from a commitment ("I'll call you tomorrow at 2").
--
-- * At `at`, the caller's phone rings first; when they answer it, the app calls the other person.
-- * The other person (when they're on Commit Call) is told, and can accept, suggest another time
--   or decline. They never see the commitment itself, only who is calling and when.
-- * Only the API (service role) uses it.

create table if not exists scheduled_calls (
  id              uuid primary key default gen_random_uuid(),
  commitment_id   uuid not null references commitments (id) on delete cascade,
  from_user       uuid not null references profiles (id) on delete cascade,
  to_user         uuid references profiles (id) on delete cascade,   -- null: not on Commit Call, use `phone`
  to_name         text not null,
  phone           text,
  at              timestamptz not null,
  video           boolean not null default false,
  status          text not null default 'scheduled' check (status in ('scheduled', 'done', 'cancelled')),
  response        text not null default 'pending' check (response in ('pending', 'accepted', 'suggested', 'declined')),
  suggested_at    timestamptz,
  call_id         uuid references calls (id) on delete set null,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  check (to_user is not null or phone is not null),
  check (to_user is distinct from from_user)
);
-- One live call per commitment.
create unique index if not exists scheduled_calls_live_idx on scheduled_calls (commitment_id) where status = 'scheduled';
create index if not exists scheduled_calls_commitment_idx on scheduled_calls (commitment_id);
create index if not exists scheduled_calls_from_idx on scheduled_calls (from_user, updated_at desc);
create index if not exists scheduled_calls_to_idx on scheduled_calls (to_user, updated_at desc);
create index if not exists scheduled_calls_call_idx on scheduled_calls (call_id) where call_id is not null;

alter table scheduled_calls enable row level security;   -- no policies: the app never touches it directly
revoke all on scheduled_calls from anon, authenticated;
