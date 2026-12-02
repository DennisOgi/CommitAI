-- Video calls (app-to-app): the camera is on for both sides.
alter table calls add column if not exists video boolean not null default false;
