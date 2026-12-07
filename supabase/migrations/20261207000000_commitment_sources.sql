-- Commitments from meetings and chats, not only from calls.
--
-- * `source` says where a commitment came from: a call, a meeting (a group call), a chat, or
--   added by hand. Meeting commitments keep their call_id (each person's leg of the meeting).
-- * Chat commitments point at the conversation and, when known, the message they were made in,
--   so the app can jump back to the exact words.
-- * chat_scans remembers, per user and conversation, up to which message the chat has been
--   scanned, so each message is read by the AI at most once. Only the API (service role) uses it.

alter table commitments add column if not exists source text not null default 'call';
alter table commitments drop constraint if exists commitments_source_check;
alter table commitments add constraint commitments_source_check
  check (source in ('call', 'meeting', 'chat', 'manual'));
alter table commitments add column if not exists conversation_id uuid references conversations (id) on delete set null;
alter table commitments add column if not exists message_id uuid references messages (id) on delete set null;
create index if not exists commitments_conversation_idx on commitments (conversation_id) where conversation_id is not null;

-- Existing meeting findings (none yet, as meetings weren't recorded) and hand-added ones.
update commitments c set source = 'meeting'
  from calls k where c.call_id = k.id and k.group_call and c.source = 'call';
update commitments set source = 'manual' where call_id is null and source = 'call';

create table if not exists chat_scans (
  user_id          uuid not null references profiles (id) on delete cascade,
  conversation_id  uuid not null references conversations (id) on delete cascade,
  scanned_upto     timestamptz not null,
  primary key (user_id, conversation_id)
);
alter table chat_scans enable row level security;   -- no policies: the app never touches it
revoke all on chat_scans from anon, authenticated;
