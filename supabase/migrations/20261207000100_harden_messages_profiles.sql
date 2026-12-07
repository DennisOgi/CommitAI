-- Hardening found in the production review.
--
-- * A message's time is the server's time. The app never sends created_at, but the column was
--   insertable, so a client could backdate a message: it would sort wrongly and could slip under
--   the chat-scan cursor (chat_scans.scanned_upto) and never be read for commitments.
-- * Phone numbers and emails link accounts to each other (who rings whom, invites, contact
--   matching). Only the API, after validating them, may change them. App users could update them
--   directly through PostgREST and claim someone else's number. The app never writes profiles
--   directly; profiles are created by the auth trigger.

create or replace function private.message_server_time() returns trigger
  language plpgsql set search_path = '' as $$
begin
  new.created_at := now();
  return new;
end $$;

drop trigger if exists messages_server_time on messages;
create trigger messages_server_time before insert on messages
  for each row execute function private.message_server_time();

--   Deleting one's own profile row (it cascades) is also the API's job, not the app's.
revoke insert, update, delete on profiles from authenticated, anon;
grant update (full_name, avatar_url, discoverable) on profiles to authenticated;

-- TRUNCATE skips row-level security. PostgREST can't issue it, but nobody but the server needs it.
do $$
declare t record;
begin
  for t in select tablename from pg_tables where schemaname = 'public' loop
    execute format('revoke truncate on public.%I from anon, authenticated', t.tablename);
  end loop;
end $$;
