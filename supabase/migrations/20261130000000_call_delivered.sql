-- When the callee's phone picked up the incoming call (and started ringing), so the caller's
-- screen can say "Ringing…" only once it really is, and "Calling…" before that.
alter table calls add column if not exists delivered_at timestamptz;
