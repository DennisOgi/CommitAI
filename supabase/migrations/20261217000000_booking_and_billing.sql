-- 1. Booking calls on someone's calendar (like Calendly).
--    A user marks the hours they're free; other Commit Call users see only the free slots (never
--    what fills the rest) and ask for an audio call, video call or meeting in one. The host
--    approves; at that time the booker's phone rings and Commit Call connects them.
-- 2. Minutes and billing. Everyone gets a free allowance each month, funded from Daily's free
--    minutes; after that, prepaid minutes bought with a card through Paystack.
-- Only the API (service role) uses these tables.

create table if not exists availability (
  user_id          uuid primary key references profiles (id) on delete cascade,
  timezone         text not null default 'Africa/Lagos',
  weekly           jsonb not null default '{}'::jsonb,   -- {"mon": [9, 10, 14], ...}: hours that are free
  overrides        jsonb not null default '{}'::jsonb,   -- {"2026-12-24": []}: that day only (empty = away)
  busy             jsonb not null default '[]'::jsonb,   -- [[start, end], ...] from the phone's calendar, no titles
  days_ahead       integer not null default 30 check (days_ahead between 1 and 90),
  min_notice_hours integer not null default 2 check (min_notice_hours between 0 and 72),
  open             boolean not null default true,
  updated_at       timestamptz not null default now()
);

create table if not exists appointments (
  id                uuid primary key default gen_random_uuid(),
  host_id           uuid not null references profiles (id) on delete cascade,   -- whose calendar
  guest_id          uuid not null references profiles (id) on delete cascade,   -- who booked
  start_at          timestamptz not null,
  end_at            timestamptz not null,
  kind              text not null check (kind in ('audio', 'video', 'meeting')),
  note              text check (char_length(note) <= 500),
  status            text not null default 'pending'
                    check (status in ('pending', 'confirmed', 'declined', 'cancelled')),
  scheduled_call_id uuid references scheduled_calls (id) on delete set null,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  check (host_id <> guest_id),
  check (end_at > start_at)
);
create index if not exists appointments_host_idx on appointments (host_id, start_at);
create index if not exists appointments_guest_idx on appointments (guest_id, start_at);

-- A booked call is made the same way as a call promised in a commitment.
alter table scheduled_calls alter column commitment_id drop not null;
alter table scheduled_calls add column if not exists appointment_id uuid references appointments (id) on delete cascade;
alter table scheduled_calls add column if not exists meeting boolean not null default false;
alter table scheduled_calls drop constraint if exists scheduled_calls_source_check;
alter table scheduled_calls add constraint scheduled_calls_source_check
  check (commitment_id is not null or appointment_id is not null);
create index if not exists scheduled_calls_appointment_idx on scheduled_calls (appointment_id) where appointment_id is not null;

-- Billing settings and the saved card. The card itself stays with Paystack: only its reusable
-- authorization code (useless without our secret key) and what's needed to show it.
create table if not exists wallets (
  user_id     uuid primary key references profiles (id) on delete cascade,
  auto_topup  boolean not null default false,
  auto_bundle text,
  card_auth   text,
  card_brand  text,
  card_last4  text,
  card_exp    text,
  card_email  text,
  updated_at  timestamptz not null default now()
);

-- Every minute given or used. Balances are sums of this, so two calls ending at once can't
-- overwrite each other, and the unique indexes make charging twice impossible.
create table if not exists billing_ledger (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null references profiles (id) on delete cascade,
  kind         text not null check (kind in ('call', 'topup', 'adjust', 'refund')),
  free_seconds integer not null default 0,     -- from the monthly free allowance (calls: negative)
  paid_seconds integer not null default 0,     -- prepaid minutes (top-ups: positive, calls: negative)
  pool_seconds integer not null default 0,     -- Daily participant-seconds the free part used
  amount_kobo  integer not null default 0,
  call_id      uuid references calls (id) on delete set null,
  reference    text,
  note         text,
  month        text not null,                 -- 'YYYY-MM' (UTC): free allowances reset monthly
  created_at   timestamptz not null default now()
);
create unique index if not exists billing_ledger_call_idx on billing_ledger (call_id) where kind = 'call';
create unique index if not exists billing_ledger_ref_idx on billing_ledger (reference) where reference is not null;
create index if not exists billing_ledger_user_idx on billing_ledger (user_id, created_at desc);
create index if not exists billing_ledger_month_idx on billing_ledger (month) where kind = 'call';

create table if not exists payments (
  reference   text primary key,
  user_id     uuid not null references profiles (id) on delete cascade,
  bundle      text not null,
  amount_kobo integer not null check (amount_kobo > 0),
  seconds     integer not null check (seconds > 0),
  status      text not null default 'pending' check (status in ('pending', 'success', 'failed')),
  auto        boolean not null default false,
  created_at  timestamptz not null default now(),
  paid_at     timestamptz
);
create index if not exists payments_user_idx on payments (user_id, created_at desc);

alter table availability   enable row level security;
alter table appointments   enable row level security;
alter table wallets        enable row level security;
alter table billing_ledger enable row level security;
alter table payments       enable row level security;
revoke all on availability, appointments, wallets, billing_ledger, payments from anon, authenticated;
