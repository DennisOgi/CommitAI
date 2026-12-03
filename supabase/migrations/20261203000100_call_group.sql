-- Conference meetings: one leg per person in the same room; leaving or declining affects only that person.
alter table calls add column if not exists group_call boolean not null default false;
