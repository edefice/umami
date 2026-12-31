-- Deletes visit statistics after 24 months. Run once a week by
-- workflows/umami-retention.yml with
--   psql "$DIRECT_DATABASE_URL" -v mode=dry_run -f umami-retention.sql
--
-- mode=dry_run (also when no mode is given) only counts, in a transaction
-- that Postgres itself keeps from writing. mode=write deletes, all or nothing.
-- Safe to run again: what is gone is not found a second time.
--
-- It prints how many rows are due and nothing else: this fork is public, and
-- so are the logs of its workflows.
--
-- Kept in the splitshape repo (infra/umami/fork-overlay) and tested there
-- against Umami's own schema: change it there, then copy it here.

\set ON_ERROR_STOP on
\if :{?mode}
\else
  \set mode dry_run
\endif
select :'mode' = 'write' as writes \gset

begin;
\if :writes
\else
  set transaction read only;
\endif
select set_config('umami_retention.mode', :'mode', true) \g /dev/null
set local client_min_messages = notice;

do $$
declare
  mode constant text := current_setting('umami_retention.mode');
  cutoff constant timestamptz := now() - interval '24 months';
  -- Everything a visit leaves behind besides its session, each row with its own date.
  dated constant text[] := array['event_data', 'heatmap_event', 'revenue', 'session_data', 'session_link', 'session_replay', 'session_replay_saved', 'website_event'];
  -- A quarter of all visits at once is no ordinary week, not even after a few missed ones.
  most_at_once constant numeric := 0.25;
  name text;
  due bigint;
  gone bigint;
  every bigint;
begin
  if mode not in ('dry_run', 'write') then
    raise exception 'unknown mode %: dry_run or write', mode;
  end if;
  -- The role that owns Umami's tables and can read nothing of the app's.
  if current_user <> 'umami_app' then
    raise exception 'run this as umami_app, not as %', current_user;
  end if;
  -- An update of Umami may bring a table with more about a visit. It has to be added above, not forgotten.
  -- (From the catalog: information_schema hides what this role may not read.)
  select string_agg(distinct t.relname, ', ') into name
  from pg_class t join pg_attribute c on c.attrelid = t.oid
  where t.relnamespace = 'umami'::regnamespace and t.relkind in ('r', 'p') and c.attname in ('session_id', 'visit_id', 'website_event_id') and t.relname <> all (dated || 'session'::text);
  if name is not null then
    raise exception 'tables with visits this script does not know: %', name;
  end if;

  select count(*), count(*) filter (where created_at < cutoff) into every, due from umami.website_event;
  if mode = 'write' and due > every * most_at_once then
    raise exception 'too many visits at once are due, nothing deleted: look at the dates first';
  end if;

  -- A visit that goes on across the cutoff keeps its session until its last page is due too.
  select count(*) into due from umami.session s
  where s.created_at < cutoff and not exists (select from umami.website_event e where e.session_id = s.session_id and e.created_at >= cutoff);
  if mode = 'write' then
    delete from umami.session s
    where s.created_at < cutoff and not exists (select from umami.website_event e where e.session_id = s.session_id and e.created_at >= cutoff);
    get diagnostics gone = row_count;
    if gone <> due then raise exception 'session: % due but % deleted', due, gone; end if;
  end if;
  raise notice '%: session: %', mode, due;

  foreach name in array dated loop
    execute format('select count(*) from umami.%I where created_at < $1', name) into due using cutoff;
    if mode = 'write' then
      execute format('delete from umami.%I where created_at < $1', name) using cutoff;
      get diagnostics gone = row_count;
      if gone <> due then raise exception '%: % due but % deleted', name, due, gone; end if;
    end if;
    raise notice '%: %: %', mode, name, due;
  end loop;
end $$;

commit;
