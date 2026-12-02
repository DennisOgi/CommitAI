-- Commit Call chat: one-to-one messaging between people on Commit Call.
--
-- * The app reads and writes these tables directly with the user's own login; row-level security
--   makes sure only the two people in a conversation can ever see it.
-- * Supabase Realtime pushes new messages and read receipts to the phones instantly.
-- * Conversations are created only through start_chat() (validated, no duplicates); the chat
--   list comes from my_chats() (names + unread counts without exposing other profiles).
-- * Anyone can block someone; a blocked person can't send them messages.

create table if not exists conversations (
  id                    uuid primary key default gen_random_uuid(),
  user_a                uuid not null references profiles (id) on delete cascade,
  user_b                uuid not null references profiles (id) on delete cascade,
  created_at            timestamptz not null default now(),
  last_message_at       timestamptz,
  last_message_preview  text,
  last_sender_id        uuid,
  check (user_a < user_b),
  unique (user_a, user_b)
);
create index if not exists conversations_user_b on conversations (user_b);

create table if not exists messages (
  id               uuid primary key default gen_random_uuid(),
  conversation_id  uuid not null references conversations (id) on delete cascade,
  sender_id        uuid not null default auth.uid() references profiles (id) on delete cascade,
  client_id        uuid not null,                 -- set by the phone: a resend never duplicates
  body             text not null check (char_length(btrim(body)) between 1 and 4000),
  created_at       timestamptz not null default now(),
  unique (sender_id, client_id)
);
create index if not exists messages_conversation_time on messages (conversation_id, created_at desc);

create table if not exists conversation_reads (
  conversation_id  uuid not null references conversations (id) on delete cascade,
  user_id          uuid not null references profiles (id) on delete cascade,
  last_read_at     timestamptz not null default now(),
  primary key (conversation_id, user_id)
);

create table if not exists chat_blocks (
  blocker     uuid not null references profiles (id) on delete cascade,
  blocked     uuid not null references profiles (id) on delete cascade,
  created_at  timestamptz not null default now(),
  primary key (blocker, blocked)
);

-- ---------------------------------------------------------------- helpers --
create or replace function private.in_conversation(conv uuid) returns boolean
  language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.conversations c
                 where c.id = conv and (select auth.uid()) in (c.user_a, c.user_b));
$$;

create or replace function private.other_party(conv uuid) returns uuid
  language sql stable security definer set search_path = '' as $$
  select case when c.user_a = (select auth.uid()) then c.user_b else c.user_a end
  from public.conversations c where c.id = conv;
$$;

-- ---------------------------------------------------------------- RLS --
alter table conversations enable row level security;
alter table messages enable row level security;
alter table conversation_reads enable row level security;
alter table chat_blocks enable row level security;

create policy conversations_read on conversations for select to authenticated
  using ((select auth.uid()) in (user_a, user_b));

create policy messages_read on messages for select to authenticated
  using (private.in_conversation(conversation_id));

-- (A security-definer check: the sender can't see the other person's block list under RLS.)
create or replace function private.blocked_by_other(conv uuid) returns boolean
  language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.chat_blocks b
                 where b.blocker = private.other_party(conv) and b.blocked = (select auth.uid()));
$$;

create policy messages_send on messages for insert to authenticated
  with check (
    sender_id = (select auth.uid())
    and private.in_conversation(conversation_id)
    and not private.blocked_by_other(conversation_id)
  );

create policy reads_read on conversation_reads for select to authenticated
  using (private.in_conversation(conversation_id));
create policy reads_write on conversation_reads for insert to authenticated
  with check (user_id = (select auth.uid()) and private.in_conversation(conversation_id));
create policy reads_update on conversation_reads for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

create policy blocks_own on chat_blocks for all to authenticated
  using (blocker = (select auth.uid())) with check (blocker = (select auth.uid()));

revoke all on conversations, messages, conversation_reads, chat_blocks from anon;
revoke insert, update, delete on conversations from authenticated;   -- only via start_chat()
revoke update, delete on messages from authenticated;

-- ---------------------------------------------------------------- triggers --
-- Light spam guard: at most 40 messages a minute per person.
create or replace function private.message_rate_limit() returns trigger
  language plpgsql security definer set search_path = '' as $$
begin
  if (select count(*) from public.messages m
      where m.sender_id = new.sender_id and m.created_at > now() - interval '1 minute') >= 40 then
    raise exception 'You''re sending messages too fast. Wait a moment.' using errcode = 'P0001';
  end if;
  return new;
end $$;
create trigger messages_rate_limit before insert on messages
  for each row execute function private.message_rate_limit();

-- Keep the chat list's last message up to date; the sender has read their own message.
create or replace function private.message_inserted() returns trigger
  language plpgsql security definer set search_path = '' as $$
begin
  update public.conversations
     set last_message_at = new.created_at,
         last_message_preview = left(new.body, 140),
         last_sender_id = new.sender_id
   where id = new.conversation_id;
  insert into public.conversation_reads (conversation_id, user_id, last_read_at)
  values (new.conversation_id, new.sender_id, new.created_at)
  on conflict (conversation_id, user_id) do update set last_read_at = greatest(public.conversation_reads.last_read_at, excluded.last_read_at);
  return new;
end $$;
create trigger messages_after_insert after insert on messages
  for each row execute function private.message_inserted();

-- ---------------------------------------------------------------- RPCs --
-- Open (or create) the one conversation between me and someone else on Commit Call.
create or replace function public.start_chat(other uuid) returns uuid
  language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); a uuid; b uuid; cid uuid;
begin
  if me is null then raise exception 'not signed in' using errcode = '28000'; end if;
  if other is null or other = me then raise exception 'You can''t message yourself.' using errcode = '22023'; end if;
  if not exists (select 1 from public.profiles p where p.id = other) then
    raise exception 'That person isn''t on Commit Call.' using errcode = 'P0002';
  end if;
  a := least(me, other); b := greatest(me, other);
  insert into public.conversations (user_a, user_b) values (a, b) on conflict (user_a, user_b) do nothing;
  select id into cid from public.conversations where user_a = a and user_b = b;
  return cid;
end $$;

-- My chats: the other person's name, last message, unread count, and how far they've read.
create or replace function public.my_chats()
returns table (id uuid, other_id uuid, other_name text, last_message_at timestamptz, last_message_preview text,
               last_sender_id uuid, unread int, other_read_at timestamptz, blocked boolean)
  language sql stable security definer set search_path = '' as $$
  select c.id,
         o.id,
         coalesce(o.full_name, 'Commit Call user'),
         c.last_message_at,
         c.last_message_preview,
         c.last_sender_id,
         (select count(*)::int from public.messages m
           where m.conversation_id = c.id and m.sender_id <> (select auth.uid())
             and m.created_at > coalesce((select r.last_read_at from public.conversation_reads r
                                          where r.conversation_id = c.id and r.user_id = (select auth.uid())), 'epoch')),
         (select r.last_read_at from public.conversation_reads r where r.conversation_id = c.id and r.user_id = o.id),
         exists (select 1 from public.chat_blocks k where k.blocker = (select auth.uid()) and k.blocked = o.id)
  from public.conversations c
  join public.profiles o on o.id = case when c.user_a = (select auth.uid()) then c.user_b else c.user_a end
  where (select auth.uid()) in (c.user_a, c.user_b) and c.last_message_at is not null
  order by c.last_message_at desc;
$$;

revoke execute on function public.start_chat(uuid), public.my_chats() from anon, public;
grant execute on function public.start_chat(uuid), public.my_chats() to authenticated;

-- ---------------------------------------------------------------- realtime --
alter publication supabase_realtime add table messages, conversation_reads;

-- Read receipts: "I've read up to this message" (the message's own server time, so phone clocks
-- don't matter). Never moves backwards. Runs as the user (RLS applies).
create or replace function public.mark_chat_read(conv uuid, upto timestamptz) returns void
  language sql security invoker set search_path = '' as $$
  insert into public.conversation_reads (conversation_id, user_id, last_read_at)
  values (conv, (select auth.uid()), least(upto, now()))
  on conflict (conversation_id, user_id)
  do update set last_read_at = greatest(public.conversation_reads.last_read_at, excluded.last_read_at);
$$;
revoke execute on function public.mark_chat_read(uuid, timestamptz) from anon, public;
grant execute on function public.mark_chat_read(uuid, timestamptz) to authenticated;
