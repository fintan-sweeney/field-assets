-- =====================================================================
-- FibreconX Field App - work logs and incidents
--
--   * work_logs        - one record per job (Log On -> Log Off)
--   * work_log_photos  - photos attached to jobs (from earlier versions)
--   * incidents        - faults / network issues and joint issues reported from the field
--   * incident_photos  - photos for incidents
--   * 'work-photos' storage bucket for photo files
--   * app_settings()   - Log On distance limit etc. (one place to change them)
--   * functions the app calls and functions the push script calls
--
-- Run in Supabase: SQL Editor > New query > paste the whole file > Run.
-- Safe to run again; it upgrades tables created by earlier versions.
-- =====================================================================

set search_path = public, extensions;

-- Dates and times are stored in Sydney local time, to the second
-- (shown in Supabase as 2026-10-22 16:55:57; the *_report views show 22/10/2026 16:55:57).
create or replace function public._sydney_now()
returns timestamp(0)
language sql
stable
as $$ select date_trunc('second', now() at time zone 'Australia/Sydney')::timestamp(0) $$;

-- ---------------------------------------------------------------------
-- 0. Settings - change values here, then re-run this file
-- ---------------------------------------------------------------------
create or replace function public.app_settings()
returns jsonb
language sql
stable
as $$
  select jsonb_build_object(
    'logon_max_distance_m',      50,    -- must be within this distance of an asset to Log On
    'logon_max_gps_accuracy_m',  100,   -- refuse Log On if the phone's GPS is less accurate than this
    'closed_visible_days',       2,     -- closed jobs show the green outline on the map for this many days
    'logon_overdue_hours',       4,     -- remind people to Log Off after this many hours logged on
    'logoff_prompt_distance_m',  30     -- remind people to Log Off when they move this far from the asset
  )
$$;
grant execute on function public.app_settings() to authenticated;

-- ---------------------------------------------------------------------
-- 0. Assets: the column filled from your ArcGIS layer's owner field is called "owner"
--    (it was called "status" in earlier versions - renamed here, data kept)
-- ---------------------------------------------------------------------
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'assets' and column_name = 'status')
     and not exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'assets' and column_name = 'owner') then
    alter table public.assets rename column status to owner;
  end if;
end $$;

drop function if exists public.nearest_assets(double precision, double precision, integer, double precision);
create or replace function public.nearest_assets(
  p_lat            double precision,
  p_lon            double precision,
  p_limit          integer default 30,
  p_max_distance_m double precision default 5000
)
returns table (
  layer       text,
  asset_id    text,
  name        text,
  asset_type  text,
  owner       text,
  attributes  jsonb,
  distance_m  double precision,
  lat         double precision,
  lon         double precision
)
language sql
stable
security invoker          -- row level security applies
set search_path = public, extensions
as $$
  with pt as (
    select st_setsrid(st_makepoint(p_lon, p_lat), 4326) as g
  ),
  candidates as (            -- fast index-based pre-selection
    select a.*
    from public.assets a
    order by a.geom <-> st_setsrid(st_makepoint(p_lon, p_lat), 4326)
    limit greatest(least(coalesce(p_limit, 30), 200) * 5, 100)
  ),
  measured as (              -- accurate distance in metres
    select c.*,
           st_distance(c.geom::geography, pt.g::geography) as d,
           st_closestpoint(c.geom, pt.g) as cp
    from candidates c, pt
  )
  select m.layer, m.asset_id, m.name, m.asset_type, m.owner, m.attributes,
         round(m.d::numeric, 1)::double precision,
         st_y(m.cp), st_x(m.cp)
  from measured m
  where m.d <= coalesce(p_max_distance_m, 5000)
  order by m.d
  limit least(coalesce(p_limit, 30), 200);
$$;
revoke all on function public.nearest_assets(double precision, double precision, integer, double precision) from public, anon;
grant execute on function public.nearest_assets(double precision, double precision, integer, double precision) to authenticated;

-- Sync script: insert/update a batch of assets ("owner" in the batch; older scripts send "status")
create or replace function public.sync_upsert_assets(
  p_layer    text,
  p_run      uuid,
  p_features jsonb
)
returns integer
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  n integer;
begin
  insert into public.sync_runs (id, layer) values (p_run, p_layer)
  on conflict (id) do nothing;

  insert into public.assets as a
    (layer, asset_id, name, asset_type, owner, attributes, geom, last_sync_run, synced_at)
  select distinct on (f->>'asset_id')      -- if an ID repeats in a batch, keep the last one
         p_layer,
         f->>'asset_id',
         f->>'name',
         f->>'asset_type',
         coalesce(f->>'owner', f->>'status'),
         coalesce(f->'attributes', '{}'::jsonb),
         st_setsrid(st_force2d(st_geomfromgeojson(f->>'geometry')), 4326),
         p_run,
         now()
  from jsonb_array_elements(p_features) with ordinality as t(f, ord)
  where f->>'asset_id' is not null
    and f->'geometry' is not null
    and jsonb_typeof(f->'geometry') = 'object'
  order by f->>'asset_id', ord desc
  on conflict (layer, asset_id) do update
    set name          = excluded.name,
        asset_type    = excluded.asset_type,
        owner         = excluded.owner,
        attributes    = excluded.attributes,
        geom          = excluded.geom,
        last_sync_run = excluded.last_sync_run,
        synced_at     = excluded.synced_at;

  get diagnostics n = row_count;
  return n;
end;
$$;
revoke all on function public.sync_upsert_assets(text, uuid, jsonb) from public, anon, authenticated;
grant execute on function public.sync_upsert_assets(text, uuid, jsonb) to service_role;

-- ---------------------------------------------------------------------
-- 1. Worker details come from each person's profile
-- ---------------------------------------------------------------------
alter table public.profiles add column if not exists mobile_number text;

-- ---------------------------------------------------------------------
-- 2. Work log tables
-- ---------------------------------------------------------------------
create table if not exists public.work_logs (
  id                        uuid primary key,
  user_id                   uuid references auth.users (id) on delete set null,
  asset_layer               text not null,
  asset_id                  text not null,
  asset_name                text,
  asset_lat                 double precision,
  asset_lon                 double precision,

  field_worker_name         text,
  email_address             text,
  mobile_number             text,
  company                   text,
  circuit_id                text,
  project_id                text,
  fault_id                  text,
  work_started_at           timestamp(0) not null default public._sydney_now(),
  status                    text not null default 'Open' check (status in ('Open', 'Closed')),
  work_completed_at         timestamp(0),
  closed_by_name            text,
  work_comments             text,
  duration_mins             numeric(12, 2),          -- minutes, 2 decimal places
  asset_integrity_issue     text check (asset_integrity_issue in ('Yes', 'No')),   -- Log Joint Incident
  integrity_issue_comments  text,                                                  -- Log Joint Incident
  edit_seq                  integer not null default 0,   -- bumped when a joint incident is added

  -- bookkeeping for the push to ArcGIS
  arcgis_objectid           bigint,
  arcgis_pushed_status      text,
  arcgis_pushed_at          timestamp(0),
  arcgis_error              text,
  arcgis_pushed_seq         integer
);

create table if not exists public.work_log_photos (
  id                    bigint generated always as identity primary key,
  work_log_id           uuid not null references public.work_logs (id) on delete cascade,
  tag                   text not null check (tag in ('before', 'after', 'integrity')),
  storage_path          text not null unique,
  file_name             text not null,
  created_at            timestamp(0) not null default public._sydney_now(),
  arcgis_attachment_id  bigint,
  arcgis_error          text
);

-- Upgrade tables created by earlier versions of this script
do $$
declare
  t text;
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'work_logs' and column_name = 'duration_of_work') then
    alter table public.work_logs rename column duration_of_work to duration_mins;
  end if;

  select data_type into t from information_schema.columns
  where table_schema = 'public' and table_name = 'work_logs' and column_name = 'work_started_at';
  if t = 'timestamp with time zone' then
    drop view if exists public.work_logs_report;
    alter table public.work_logs
      alter column work_started_at drop default,
      alter column work_started_at   type timestamp(0) using date_trunc('second', work_started_at   at time zone 'Australia/Sydney'),
      alter column work_completed_at type timestamp(0) using date_trunc('second', work_completed_at at time zone 'Australia/Sydney'),
      alter column arcgis_pushed_at  type timestamp(0) using date_trunc('second', arcgis_pushed_at  at time zone 'Australia/Sydney'),
      alter column work_started_at set default public._sydney_now();
  end if;

  select data_type into t from information_schema.columns
  where table_schema = 'public' and table_name = 'work_log_photos' and column_name = 'created_at';
  if t = 'timestamp with time zone' then
    alter table public.work_log_photos
      alter column created_at drop default,
      alter column created_at type timestamp(0) using date_trunc('second', created_at at time zone 'Australia/Sydney'),
      alter column created_at set default public._sydney_now();
  end if;
end $$;

alter table public.work_logs add column if not exists circuit_id     text;
alter table public.work_logs add column if not exists project_id     text;
alter table public.work_logs add column if not exists fault_id       text;
alter table public.work_logs add column if not exists closed_by_name text;
alter table public.work_logs add column if not exists asset_integrity_issue    text;
alter table public.work_logs add column if not exists integrity_issue_comments text;
alter table public.work_logs add column if not exists edit_seq          integer not null default 0;
alter table public.work_logs add column if not exists arcgis_pushed_seq integer;
-- Yes/no only: the logged-on person's phone says they've moved away from the joint.
-- No location is stored. Other users just see the joint's list item outlined in red.
alter table public.work_logs add column if not exists away_flag boolean not null default false;

-- Joint incident photos are stored with tag 'integrity'
alter table public.work_log_photos drop constraint if exists work_log_photos_tag_check;
alter table public.work_log_photos add constraint work_log_photos_tag_check
  check (tag in ('before', 'after', 'integrity'));

-- More than one person can be logged on to a joint (e.g. someone forgot to log off);
-- each person can only have one open job on a joint at a time.
drop index if exists public.work_logs_one_open_per_asset;
create unique index if not exists work_logs_one_open_per_asset_user
  on public.work_logs (asset_layer, asset_id, user_id) where status = 'Open';
create index if not exists work_logs_asset_idx on public.work_logs (asset_layer, asset_id, work_started_at desc);
create index if not exists work_logs_user_idx  on public.work_logs (user_id, status);
create index if not exists work_logs_push_idx  on public.work_logs (arcgis_objectid, arcgis_pushed_status);
create index if not exists work_log_photos_log_idx  on public.work_log_photos (work_log_id);
create index if not exists work_log_photos_push_idx on public.work_log_photos (arcgis_attachment_id) where arcgis_attachment_id is null;

-- ---------------------------------------------------------------------
-- 3. Incident tables
-- ---------------------------------------------------------------------
create table if not exists public.incidents (
  id                 uuid primary key,
  user_id            uuid references auth.users (id) on delete set null,
  reporter_name      text,
  email_address      text,
  mobile_number      text,
  company            text,
  incident_type      text not null,
  incident_comments  text not null,
  reported_at        timestamp(0) not null default public._sydney_now(),
  lat                double precision not null,
  lon                double precision not null,
  gps_accuracy_m     real,

  arcgis_objectid    bigint,
  arcgis_pushed_at   timestamp(0),
  arcgis_error       text
);
-- Joint issues (logged from a joint you're logged on to) say which joint and job they're for
alter table public.incidents add column if not exists asset_layer  text;
alter table public.incidents add column if not exists asset_id     text;
alter table public.incidents add column if not exists asset_name   text;
alter table public.incidents add column if not exists work_log_id  uuid references public.work_logs (id) on delete set null;
create index if not exists incidents_time_idx on public.incidents (reported_at desc);
create index if not exists incidents_asset_idx on public.incidents (asset_layer, asset_id);
create index if not exists incidents_push_idx on public.incidents (arcgis_objectid);

create table if not exists public.incident_photos (
  id                    bigint generated always as identity primary key,
  incident_id           uuid not null references public.incidents (id) on delete cascade,
  storage_path          text not null unique,
  file_name             text not null,
  created_at            timestamp(0) not null default public._sydney_now(),
  arcgis_attachment_id  bigint,
  arcgis_error          text
);
create index if not exists incident_photos_inc_idx on public.incident_photos (incident_id);

-- ---------------------------------------------------------------------
-- 4. Who can see what (reading only; changes go through the functions)
-- ---------------------------------------------------------------------
alter table public.work_logs       enable row level security;
alter table public.work_log_photos enable row level security;
alter table public.incidents       enable row level security;
alter table public.incident_photos enable row level security;

drop policy if exists "read own work logs" on public.work_logs;
create policy "read own work logs" on public.work_logs
  for select to authenticated
  using (user_id = (select auth.uid()) or (select public.is_admin()));

drop policy if exists "read own work photos" on public.work_log_photos;
create policy "read own work photos" on public.work_log_photos
  for select to authenticated
  using (exists (select 1 from public.work_logs w
                 where w.id = work_log_id
                   and (w.user_id = (select auth.uid()) or (select public.is_admin()))));

drop policy if exists "read own incidents" on public.incidents;
create policy "read own incidents" on public.incidents
  for select to authenticated
  using (user_id = (select auth.uid()) or (select public.is_admin()));

drop policy if exists "read own incident photos" on public.incident_photos;
create policy "read own incident photos" on public.incident_photos
  for select to authenticated
  using (exists (select 1 from public.incidents i
                 where i.id = incident_id
                   and (i.user_id = (select auth.uid()) or (select public.is_admin()))));

grant select on public.work_logs, public.work_log_photos, public.incidents, public.incident_photos to authenticated;
revoke insert, update, delete on public.work_logs, public.work_log_photos, public.incidents, public.incident_photos from anon, authenticated;
revoke all on public.work_logs, public.work_log_photos, public.incidents, public.incident_photos from anon;

-- ---------------------------------------------------------------------
-- 5. Photo storage bucket (private). Files go in <user id>/<record id>/<file>
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('work-photos', 'work-photos', false, 10485760,
        array['image/jpeg', 'image/png', 'image/heic', 'image/heif', 'image/webp'])
on conflict (id) do nothing;

drop policy if exists "field assets: upload own work photos" on storage.objects;
create policy "field assets: upload own work photos" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'work-photos'
              and (storage.foldername(name))[1] = (select auth.uid())::text
              and (select public.is_authorised()));

drop policy if exists "field assets: read own work photos" on storage.objects;
create policy "field assets: read own work photos" on storage.objects
  for select to authenticated
  using (bucket_id = 'work-photos'
         and ((storage.foldername(name))[1] = (select auth.uid())::text
              or (select public.is_admin())));

-- Helper: check uploaded photos belong to this record and exist
create or replace function public._work_check_photos(p_work_id uuid, p_photos jsonb, p_min integer)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  n       integer;
  prefix  text := auth.uid()::text || '/' || p_work_id::text || '/';
  bad     text;
begin
  if p_photos is null or jsonb_typeof(p_photos) <> 'array' then
    p_photos := '[]'::jsonb;
  end if;
  n := jsonb_array_length(p_photos);
  if n < p_min then
    raise exception 'At least % photo(s) required', p_min using errcode = 'P0001';
  end if;
  if n > 10 then
    raise exception 'No more than 10 photos' using errcode = 'P0001';
  end if;

  select p->>'path' into bad
  from jsonb_array_elements(p_photos) p
  where coalesce(p->>'path', '') not like prefix || '%'
     or coalesce(p->>'file_name', '') = ''
     or not exists (select 1 from storage.objects o
                    where o.bucket_id = 'work-photos' and o.name = p->>'path')
  limit 1;
  if found then
    raise exception 'Photo upload missing or invalid: %', bad using errcode = 'P0001';
  end if;
  return n;
end;
$$;
revoke all on function public._work_check_photos(uuid, jsonb, integer) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 6. Functions the app calls
-- ---------------------------------------------------------------------

-- Remove earlier versions whose parameters have changed
drop function if exists public.log_on(uuid, text, text, double precision, double precision, text, text, jsonb);
drop function if exists public.log_on(uuid, text, text, double precision, double precision, text, text, jsonb, double precision, double precision, double precision);
drop function if exists public.log_off(uuid, text, jsonb);
drop function if exists public.asset_work_status(jsonb, integer);

-- LOG ON: needs at least one of Circuit ID / Project ID / Fault ID, and the
-- person must be within the distance set in app_settings() of the asset.
create or replace function public.log_on(
  p_work_id        uuid,
  p_layer          text,
  p_asset_id       text,
  p_lat            double precision,   -- asset location (for the ArcGIS point)
  p_lon            double precision,
  p_circuit_id     text,
  p_project_id     text,
  p_fault_id       text,
  p_user_lat       double precision,   -- where the person is now (phone GPS)
  p_user_lon       double precision,
  p_user_accuracy  double precision default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  cfg       jsonb := public.app_settings();
  v_max     double precision := (cfg->>'logon_max_distance_m')::double precision;
  v_acc     double precision := (cfg->>'logon_max_gps_accuracy_m')::double precision;
  me        public.profiles;
  v_name    text;
  v_dist    double precision;
  v_open    public.work_logs;
  rec       public.work_logs;
begin
  if auth.uid() is null or not public.is_authorised() then
    raise exception 'Not authorised' using errcode = '42501';
  end if;
  select * into me from public.profiles where id = auth.uid();

  p_circuit_id := nullif(btrim(p_circuit_id), '');
  p_project_id := nullif(btrim(p_project_id), '');
  p_fault_id   := nullif(btrim(p_fault_id), '');
  if p_circuit_id is null and p_project_id is null and p_fault_id is null then
    raise exception 'Enter a Circuit ID, Project ID or Fault ID to log on' using errcode = 'P0001';
  end if;

  if p_user_lat is null or p_user_lon is null
     or p_user_lat not between -90 and 90 or p_user_lon not between -180 and 180 then
    raise exception 'Your location is needed to log on. Allow location access and try again.' using errcode = 'P0001';
  end if;
  if p_user_accuracy is not null and p_user_accuracy > v_acc then
    raise exception 'GPS signal too weak to confirm you are at the asset (accuracy ±% m). Move outside or wait for a better signal.',
      round(p_user_accuracy)::int using errcode = 'P0001';
  end if;

  select a.name,
         st_distance(a.geom::geography, st_setsrid(st_makepoint(p_user_lon, p_user_lat), 4326)::geography)
    into v_name, v_dist
  from public.assets a
  where a.layer = p_layer and a.asset_id = p_asset_id;
  if not found then
    raise exception 'Asset % not found', p_asset_id using errcode = 'P0001';
  end if;
  if v_dist > v_max then
    raise exception 'You are % m from this asset. You must be within % m to log on.',
      round(v_dist)::int, v_max::int using errcode = 'P0001';
  end if;

  -- Someone else being logged on doesn't stop you; you just can't log on twice yourself
  select * into v_open from public.work_logs
  where asset_layer = p_layer and asset_id = p_asset_id and status = 'Open' and user_id = auth.uid();
  if found then
    raise exception 'You are already logged on to this joint (since %)',
      to_char(v_open.work_started_at, 'HH24:MI DD/MM/YYYY') using errcode = 'P0001';
  end if;

  insert into public.work_logs
    (id, user_id, asset_layer, asset_id, asset_name, asset_lat, asset_lon,
     field_worker_name, email_address, mobile_number, company,
     circuit_id, project_id, fault_id, work_started_at, status)
  values
    (p_work_id, auth.uid(), p_layer, p_asset_id, coalesce(v_name, p_asset_id),
     case when p_lat between -90 and 90 then p_lat end,
     case when p_lon between -180 and 180 then p_lon end,
     coalesce(nullif(btrim(me.full_name), ''), me.email), me.email, me.mobile_number, me.company,
     p_circuit_id, p_project_id, p_fault_id, public._sydney_now(), 'Open')
  returning * into rec;

  return jsonb_build_object(
    'work_id', rec.id, 'status', rec.status, 'asset_name', rec.asset_name,
    'work_started_at', rec.work_started_at at time zone 'Australia/Sydney',
    'field_worker_name', rec.field_worker_name);
end;
$$;

-- LOG OFF: a comment describing the work is required; photos are optional.
-- p_completed_at: optional finish time chosen by the person (used when they Log Off from
-- a reminder, hours later). Must be after Log On and not in the future. Null = now.
create or replace function public.log_off(
  p_work_id       uuid,
  p_comments      text,
  p_photos        jsonb default null,
  p_completed_at  timestamptz default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  rec    public.work_logs;
  me     public.profiles;
  v_now  timestamp(0) := public._sydney_now();
begin
  if auth.uid() is null or not public.is_authorised() then
    raise exception 'Not authorised' using errcode = '42501';
  end if;
  select * into me from public.profiles where id = auth.uid();

  select * into rec from public.work_logs where id = p_work_id for update;
  if found and p_completed_at is not null then
    v_now := date_trunc('second', p_completed_at at time zone 'Australia/Sydney');
    if v_now > public._sydney_now() + interval '2 minutes' then
      raise exception 'The Log Off time can''t be in the future' using errcode = 'P0001';
    end if;
    if v_now < rec.work_started_at then
      raise exception 'The Log Off time must be after you logged on (%)', to_char(rec.work_started_at, 'HH24:MI DD/MM/YYYY')
        using errcode = 'P0001';
    end if;
    v_now := least(v_now, public._sydney_now());
  end if;
  if not found then
    raise exception 'Job not found' using errcode = 'P0001';
  end if;
  if rec.user_id is distinct from auth.uid() and not public.is_admin() then
    raise exception 'Only the person who logged on can log off this job' using errcode = '42501';
  end if;
  if rec.status <> 'Open' then
    raise exception 'This job is already closed' using errcode = 'P0001';
  end if;
  if coalesce(btrim(p_comments), '') = '' then
    raise exception 'Enter a comment describing the work carried out' using errcode = 'P0001';
  end if;
  perform public._work_check_photos(p_work_id, p_photos, 0);

  update public.work_logs
  set work_completed_at = v_now,
      closed_by_name    = coalesce(nullif(btrim(me.full_name), ''), me.email),
      duration_mins     = round((extract(epoch from ((v_now at time zone 'Australia/Sydney')
                                                     - (work_started_at at time zone 'Australia/Sydney'))) / 60.0)::numeric, 2),
      work_comments     = btrim(p_comments),
      away_flag         = false,
      status            = 'Closed'
  where id = p_work_id
  returning * into rec;

  insert into public.work_log_photos (work_log_id, tag, storage_path, file_name)
  select rec.id, 'after', p->>'path', p->>'file_name'
  from jsonb_array_elements(coalesce(p_photos, '[]'::jsonb)) p;

  return jsonb_build_object(
    'work_id', rec.id, 'status', rec.status,
    'work_completed_at', rec.work_completed_at at time zone 'Australia/Sydney',
    'closed_by_name', rec.closed_by_name, 'duration_mins', rec.duration_mins);
end;
$$;

-- Current work status for a list of assets (latest job per asset).
-- p_assets: [{"layer": "Joints", "asset_id": "J-001"}, ...]
create or replace function public.asset_work_status(p_assets jsonb, p_closed_days integer default null)
returns table (
  asset_layer            text,
  asset_id               text,
  work_id                uuid,
  status                 text,
  field_worker_name      text,
  work_started_at        timestamptz,
  work_completed_at      timestamptz,
  closed_by_name         text,
  is_mine                boolean,
  asset_integrity_issue  text,
  away                   boolean,
  open_count             integer,       -- how many people are logged on now
  oldest_open_started    timestamptz,   -- earliest Log On of those open jobs (for the time-limit outline)
  any_away               boolean        -- any of them has moved away (yes/no only)
)
language sql
stable
security definer
set search_path = public
as $$
  -- Latest job per asset; shown if it's Open or closed recently.
  -- p_assets: list of assets, or null for the whole network ("Show all").
  select l.asset_layer, l.asset_id, l.id, l.status, l.field_worker_name,
         l.work_started_at at time zone 'Australia/Sydney',
         l.work_completed_at at time zone 'Australia/Sydney',
         coalesce(l.closed_by_name, l.field_worker_name),
         (l.user_id = auth.uid()),
         l.asset_integrity_issue,
         (l.status = 'Open' and l.away_flag),
         o.n::int, o.oldest at time zone 'Australia/Sydney', coalesce(o.away, false)
  from (
    select distinct on (w.asset_layer, w.asset_id) w.*
    from public.work_logs w
    where public.is_authorised()
      and (p_assets is null
           or exists (select 1
                      from jsonb_array_elements(case when jsonb_typeof(p_assets) = 'array' then p_assets else '[]'::jsonb end) k
                      where w.asset_layer = k->>'layer' and w.asset_id = k->>'asset_id'))
    order by w.asset_layer, w.asset_id, (w.status = 'Open') desc, (w.user_id = auth.uid()) desc, w.work_started_at desc
  ) l
  left join lateral (
    select count(*) as n, min(x.work_started_at) as oldest, bool_or(x.away_flag) as away
    from public.work_logs x
    where x.asset_layer = l.asset_layer and x.asset_id = l.asset_id and x.status = 'Open'
  ) o on true
  where l.status = 'Open'
     or l.work_completed_at > public._sydney_now() - make_interval(days =>
          greatest(coalesce(p_closed_days, (public.app_settings()->>'closed_visible_days')::int), 0));
$$;

-- The signed-in person's open jobs (so they can find them again to Log Off)
create or replace function public.my_open_work()
returns table (
  work_id          uuid,
  asset_layer      text,
  asset_id         text,
  asset_name       text,
  asset_lat        double precision,
  asset_lon        double precision,
  work_started_at  timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select w.id, w.asset_layer, w.asset_id, w.asset_name, w.asset_lat, w.asset_lon,
         w.work_started_at at time zone 'Australia/Sydney'
  from public.work_logs w
  where w.user_id = auth.uid() and w.status = 'Open' and public.is_authorised()
  order by w.work_started_at;
$$;

-- MOVED AWAY flag (yes/no, no location): set by the logged-on person's phone
create or replace function public.set_job_away(p_work_id uuid, p_away boolean)
returns void
language sql
security definer
set search_path = public
as $$
  update public.work_logs
  set away_flag = coalesce(p_away, false)
  where id = p_work_id and user_id = auth.uid() and status = 'Open' and public.is_authorised();
$$;
revoke all on function public.set_job_away(uuid, boolean) from public, anon;
grant execute on function public.set_job_away(uuid, boolean) to authenticated;

-- LOG JOINT INCIDENT: an issue with the joint someone is logged on to.
-- Saved in the incidents table with incident_type 'Joint issue', linked to the
-- joint (asset_layer / asset_id / asset_name) and the job (work_log_id).
-- Location = the joint's location (falls back to the phone's GPS). Photos go in incident_photos.
drop function if exists public.log_joint_incident(uuid, text, jsonb);
create or replace function public.log_joint_incident(
  p_id        uuid,
  p_work_id   uuid,
  p_comments  text,
  p_lat       double precision default null,
  p_lon       double precision default null,
  p_accuracy  double precision default null,
  p_photos    jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me   public.profiles;
  job  public.work_logs;
  rec  public.incidents;
  use_asset boolean;
begin
  if auth.uid() is null or not public.is_authorised() then
    raise exception 'Not authorised' using errcode = '42501';
  end if;
  select * into me from public.profiles where id = auth.uid();

  select * into job from public.work_logs where id = p_work_id;
  if not found then
    raise exception 'Job not found' using errcode = 'P0001';
  end if;
  if job.user_id is distinct from auth.uid() and not public.is_admin() then
    raise exception 'You can only log a joint incident on a job you are logged on to' using errcode = '42501';
  end if;
  if job.status <> 'Open' then
    raise exception 'This job is closed. Log On again to report an incident on it.' using errcode = 'P0001';
  end if;
  if coalesce(btrim(p_comments), '') = '' then
    raise exception 'Describe the incident' using errcode = 'P0001';
  end if;
  use_asset := job.asset_lat is not null and job.asset_lon is not null;
  if not use_asset and (p_lat is null or p_lon is null) then
    raise exception 'Your location is needed to log this incident. Allow location access and try again.' using errcode = 'P0001';
  end if;
  perform public._work_check_photos(p_id, p_photos, 1);   -- at least one photo

  insert into public.incidents
    (id, user_id, reporter_name, email_address, mobile_number, company,
     incident_type, incident_comments, reported_at, lat, lon, gps_accuracy_m,
     asset_layer, asset_id, asset_name, work_log_id)
  values
    (p_id, auth.uid(), coalesce(nullif(btrim(me.full_name), ''), me.email), me.email, me.mobile_number, me.company,
     'Joint issue', btrim(p_comments), public._sydney_now(),
     case when use_asset then job.asset_lat else p_lat end,
     case when use_asset then job.asset_lon else p_lon end,
     case when use_asset then null else p_accuracy end,
     job.asset_layer, job.asset_id, job.asset_name, job.id)
  returning * into rec;

  insert into public.incident_photos (incident_id, storage_path, file_name)
  select rec.id, p->>'path', p->>'file_name'
  from jsonb_array_elements(coalesce(p_photos, '[]'::jsonb)) p;

  return jsonb_build_object('incident_id', rec.id, 'incident_type', rec.incident_type,
                            'reported_at', rec.reported_at at time zone 'Australia/Sydney');
end;
$$;

-- LOG INCIDENT: a fault or network issue reported in the field (photo required)
create or replace function public.log_incident(
  p_id        uuid,
  p_type      text,
  p_comments  text,
  p_lat       double precision,
  p_lon       double precision,
  p_accuracy  double precision,
  p_photos    jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me   public.profiles;
  rec  public.incidents;
begin
  if auth.uid() is null or not public.is_authorised() then
    raise exception 'Not authorised' using errcode = '42501';
  end if;
  select * into me from public.profiles where id = auth.uid();

  if coalesce(btrim(p_type), '') = '' then
    raise exception 'Choose the type of incident' using errcode = 'P0001';
  end if;
  if coalesce(btrim(p_comments), '') = '' then
    raise exception 'Describe the incident' using errcode = 'P0001';
  end if;
  if p_lat is null or p_lon is null or p_lat not between -90 and 90 or p_lon not between -180 and 180 then
    raise exception 'Your location is needed to log an incident. Allow location access and try again.' using errcode = 'P0001';
  end if;
  perform public._work_check_photos(p_id, p_photos, 1);   -- at least one photo

  insert into public.incidents
    (id, user_id, reporter_name, email_address, mobile_number, company,
     incident_type, incident_comments, reported_at, lat, lon, gps_accuracy_m)
  values
    (p_id, auth.uid(), coalesce(nullif(btrim(me.full_name), ''), me.email), me.email, me.mobile_number, me.company,
     btrim(p_type), btrim(p_comments), public._sydney_now(), p_lat, p_lon, p_accuracy)
  returning * into rec;

  insert into public.incident_photos (incident_id, storage_path, file_name)
  select rec.id, p->>'path', p->>'file_name'
  from jsonb_array_elements(coalesce(p_photos, '[]'::jsonb)) p;

  return jsonb_build_object('incident_id', rec.id,
                            'reported_at', rec.reported_at at time zone 'Australia/Sydney');
end;
$$;

revoke all on function public.log_on(uuid, text, text, double precision, double precision, text, text, text, double precision, double precision, double precision) from public, anon;
revoke all on function public.log_off(uuid, text, jsonb, timestamptz) from public, anon;
revoke all on function public.asset_work_status(jsonb, integer) from public, anon;
revoke all on function public.my_open_work() from public, anon;
revoke all on function public.log_incident(uuid, text, text, double precision, double precision, double precision, jsonb) from public, anon;
revoke all on function public.log_joint_incident(uuid, uuid, text, double precision, double precision, double precision, jsonb) from public, anon;
grant execute on function public.log_joint_incident(uuid, uuid, text, double precision, double precision, double precision, jsonb) to authenticated;
grant execute on function public.log_on(uuid, text, text, double precision, double precision, text, text, text, double precision, double precision, double precision) to authenticated;
grant execute on function public.log_off(uuid, text, jsonb, timestamptz) to authenticated;
grant execute on function public.asset_work_status(jsonb, integer) to authenticated;
grant execute on function public.my_open_work() to authenticated;
grant execute on function public.log_incident(uuid, text, text, double precision, double precision, double precision, jsonb) to authenticated;

-- MAP: general incidents (from the home-page Log Incident button) for everyone's map.
-- Read-only - incidents are still created exactly as before. Joint issues aren't included.
-- p_radius_m null = anywhere (Distance > Show all). p_days = how far back to show.
drop function if exists public.map_incidents(double precision, double precision, double precision, integer);
create or replace function public.map_incidents(
  p_lat double precision, p_lon double precision,
  p_radius_m double precision default null, p_days integer default 30)
returns table (
  id                 uuid,
  incident_type      text,
  incident_comments  text,
  reported_at        timestamptz,
  reporter_name      text,
  lat                double precision,
  lon                double precision,
  arcgis_objectid    bigint            -- ArcGIS OBJECTID once the push script has sent it (null before)
)
language sql
stable
security definer
set search_path = public, extensions
as $$
  select i.id, i.incident_type, i.incident_comments,
         i.reported_at at time zone 'Australia/Sydney', i.reporter_name, i.lat, i.lon, i.arcgis_objectid
  from public.incidents i
  where public.is_authorised()
    and i.incident_type is distinct from 'Joint issue'
    and i.reported_at > public._sydney_now() - make_interval(days => greatest(coalesce(p_days, 30), 1))
    and (p_radius_m is null or p_lat is null or p_lon is null
         or 2 * 6371008.8 * asin(sqrt(                                   -- great-circle distance in metres
              power(sin(radians(i.lat - p_lat) / 2), 2)
              + cos(radians(p_lat)) * cos(radians(i.lat)) * power(sin(radians(i.lon - p_lon) / 2), 2))) <= p_radius_m)
  order by i.reported_at desc
  limit 500;
$$;
revoke all on function public.map_incidents(double precision, double precision, double precision, integer) from public, anon;
grant execute on function public.map_incidents(double precision, double precision, double precision, integer) to authenticated;

-- MAP: which joints have had a joint issue reported recently (black point, red outline).
-- Read-only. p_assets: [{"layer": "...", "asset_id": "..."}] or null for the whole network.
drop function if exists public.asset_joint_issues(jsonb, integer);
create or replace function public.asset_joint_issues(p_assets jsonb, p_days integer default 30)
returns table (asset_layer text, asset_id text, last_reported timestamptz, arcgis_objectid bigint)
language sql
stable
security definer
set search_path = public
as $$
  -- latest joint issue per joint (its ArcGIS OBJECTID is null until the push script sends it)
  select distinct on (i.asset_layer, i.asset_id)
         i.asset_layer, i.asset_id, i.reported_at at time zone 'Australia/Sydney', i.arcgis_objectid
  from public.incidents i
  where public.is_authorised()
    and i.incident_type = 'Joint issue'
    and i.asset_id is not null
    and i.reported_at > public._sydney_now() - make_interval(days => greatest(coalesce(p_days, 30), 1))
    and (p_assets is null
         or exists (select 1
                    from jsonb_array_elements(case when jsonb_typeof(p_assets) = 'array' then p_assets else '[]'::jsonb end) k
                    where i.asset_layer = k->>'layer' and i.asset_id = k->>'asset_id'))
  order by i.asset_layer, i.asset_id, i.reported_at desc;
$$;
revoke all on function public.asset_joint_issues(jsonb, integer) from public, anon;
grant execute on function public.asset_joint_issues(jsonb, integer) to authenticated;

-- SEARCH: find joints by asset ID or name anywhere in the network (no distance limit).
-- Best matches first: exact ID, then IDs/names starting with the text, then containing it.
create extension if not exists pg_trgm with schema extensions;
create index if not exists assets_asset_id_trgm on public.assets using gin (asset_id extensions.gin_trgm_ops);
create index if not exists assets_name_trgm     on public.assets using gin (name extensions.gin_trgm_ops);

drop function if exists public.search_assets(text, integer);
create or replace function public.search_assets(p_query text, p_limit integer default 10)
returns table (
  layer       text,
  asset_id    text,
  name        text,
  asset_type  text,
  owner       text,
  attributes  jsonb,
  lat         double precision,
  lon         double precision
)
language sql
stable
security invoker          -- row level security applies
set search_path = public, extensions
as $$
  with q as (select btrim(coalesce(p_query, '')) as t)
  select a.layer, a.asset_id, a.name, a.asset_type, a.owner, a.attributes,
         st_y(st_pointonsurface(a.geom)), st_x(st_pointonsurface(a.geom))
  from public.assets a, q
  where length(q.t) >= 2
    and (a.asset_id ilike '%' || q.t || '%' or a.name ilike '%' || q.t || '%')
  order by
    case when lower(a.asset_id) = lower(q.t) then 0
         when a.asset_id ilike q.t || '%' then 1
         when a.name ilike q.t || '%' then 2
         else 3 end,
    length(a.asset_id), a.asset_id
  limit least(greatest(coalesce(p_limit, 10), 1), 50);
$$;
revoke all on function public.search_assets(text, integer) from public, anon;
grant execute on function public.search_assets(text, integer) to authenticated;

-- Whole network for the map's "Show all" option (the app fetches it 1000 rows at a time)
drop function if exists public.all_assets();
create or replace function public.all_assets()
returns table (
  layer       text,
  asset_id    text,
  name        text,
  asset_type  text,
  owner       text,
  attributes  jsonb,
  lat         double precision,
  lon         double precision
)
language sql
stable
security invoker          -- row level security applies
set search_path = public, extensions
as $$
  select a.layer, a.asset_id, a.name, a.asset_type, a.owner, a.attributes,
         st_y(st_pointonsurface(a.geom)), st_x(st_pointonsurface(a.geom))
  from public.assets a
  order by a.layer, a.asset_id;
$$;
revoke all on function public.all_assets() from public, anon;
grant execute on function public.all_assets() to authenticated;

-- ---------------------------------------------------------------------
-- 7. Easy-to-read reports (dates as dd/mm/yyyy hh:mm:ss, Sydney time)
-- ---------------------------------------------------------------------
drop view if exists public.work_logs_report;
create view public.work_logs_report with (security_invoker = true) as
select w.asset_layer,
       w.asset_id,
       w.asset_name,
       w.status,
       w.circuit_id,
       w.project_id,
       w.fault_id,
       w.field_worker_name                                  as opened_by,
       to_char(w.work_started_at,   'DD/MM/YYYY HH24:MI:SS') as work_started_at,
       w.closed_by_name                                     as closed_by,
       to_char(w.work_completed_at, 'DD/MM/YYYY HH24:MI:SS') as work_completed_at,
       w.duration_mins,
       w.work_comments,
       (select count(*) from public.incidents i where i.work_log_id = w.id) as joint_issues,
       w.email_address,
       w.mobile_number,
       w.company,
       w.id as work_log_id
from public.work_logs w
order by w.work_started_at desc;

drop view if exists public.incidents_report;
create view public.incidents_report with (security_invoker = true) as
select to_char(i.reported_at, 'DD/MM/YYYY HH24:MI:SS') as reported_at,
       i.incident_type,
       i.incident_comments,
       i.reporter_name,
       i.email_address,
       i.mobile_number,
       i.company,
       i.lat,
       i.lon,
       i.gps_accuracy_m,
       i.asset_id,
       i.asset_name,
       i.asset_layer,
       (select count(*) from public.incident_photos p where p.incident_id = i.id) as photos,
       i.work_log_id,
       i.id as incident_id
from public.incidents i
order by i.reported_at desc;

revoke all on public.work_logs_report, public.incidents_report from anon;
grant select on public.work_logs_report, public.incidents_report to authenticated;

-- ---------------------------------------------------------------------
-- 8. Functions only the push script can call (secret key)
-- ---------------------------------------------------------------------
create or replace function public.sync_pending_work_logs(p_limit integer default 50)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(j order by j->>'work_started_at'), '[]'::jsonb)
  from (
    select to_jsonb(w) - 'user_id' || jsonb_build_object(
             'work_started_at',   w.work_started_at   at time zone 'Australia/Sydney',
             'work_completed_at', w.work_completed_at at time zone 'Australia/Sydney',
             'photos', coalesce((
               select jsonb_agg(jsonb_build_object(
                        'id', p.id, 'tag', p.tag, 'storage_path', p.storage_path,
                        'file_name', p.file_name, 'arcgis_attachment_id', p.arcgis_attachment_id)
                      order by p.id)
               from public.work_log_photos p where p.work_log_id = w.id), '[]'::jsonb)) as j
    from public.work_logs w
    where w.arcgis_objectid is null
       or w.arcgis_pushed_status is distinct from w.status
       or w.edit_seq <> coalesce(w.arcgis_pushed_seq, 0)
       or exists (select 1 from public.work_log_photos p
                  where p.work_log_id = w.id and p.arcgis_attachment_id is null)
    order by w.work_started_at
    limit greatest(coalesce(p_limit, 50), 1)
  ) s;
$$;

drop function if exists public.sync_mark_work_log(uuid, bigint, text, text);
create or replace function public.sync_mark_work_log(
  p_id uuid, p_objectid bigint, p_pushed_status text, p_error text default null, p_seq integer default null)
returns void
language sql
security definer
set search_path = public
as $$
  update public.work_logs
  set arcgis_objectid      = coalesce(p_objectid, arcgis_objectid),
      arcgis_pushed_status = coalesce(p_pushed_status, arcgis_pushed_status),
      arcgis_pushed_seq    = coalesce(p_seq, arcgis_pushed_seq),
      arcgis_pushed_at     = case when p_error is null then public._sydney_now() else arcgis_pushed_at end,
      arcgis_error         = p_error
  where id = p_id;
$$;

create or replace function public.sync_mark_photo(
  p_id bigint, p_attachment_id bigint, p_error text default null)
returns void
language sql
security definer
set search_path = public
as $$
  update public.work_log_photos
  set arcgis_attachment_id = coalesce(p_attachment_id, arcgis_attachment_id),
      arcgis_error         = p_error
  where id = p_id;
$$;

create or replace function public.sync_pending_incidents(p_limit integer default 50)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(j order by j->>'reported_at'), '[]'::jsonb)
  from (
    select to_jsonb(i) - 'user_id' || jsonb_build_object(
             'reported_at', i.reported_at at time zone 'Australia/Sydney',
             'photos', coalesce((
               select jsonb_agg(jsonb_build_object(
                        'id', p.id, 'tag', 'incident', 'storage_path', p.storage_path,
                        'file_name', p.file_name, 'arcgis_attachment_id', p.arcgis_attachment_id)
                      order by p.id)
               from public.incident_photos p where p.incident_id = i.id), '[]'::jsonb)) as j
    from public.incidents i
    where i.arcgis_objectid is null
       or exists (select 1 from public.incident_photos p
                  where p.incident_id = i.id and p.arcgis_attachment_id is null)
    order by i.reported_at
    limit greatest(coalesce(p_limit, 50), 1)
  ) s;
$$;

create or replace function public.sync_mark_incident(p_id uuid, p_objectid bigint, p_error text default null)
returns void
language sql
security definer
set search_path = public
as $$
  update public.incidents
  set arcgis_objectid  = coalesce(p_objectid, arcgis_objectid),
      arcgis_pushed_at = case when p_error is null then public._sydney_now() else arcgis_pushed_at end,
      arcgis_error     = p_error
  where id = p_id;
$$;

create or replace function public.sync_mark_incident_photo(p_id bigint, p_attachment_id bigint, p_error text default null)
returns void
language sql
security definer
set search_path = public
as $$
  update public.incident_photos
  set arcgis_attachment_id = coalesce(p_attachment_id, arcgis_attachment_id),
      arcgis_error         = p_error
  where id = p_id;
$$;

revoke all on function public.sync_pending_work_logs(integer) from public, anon, authenticated;
revoke all on function public.sync_mark_work_log(uuid, bigint, text, text, integer) from public, anon, authenticated;
revoke all on function public.sync_mark_photo(bigint, bigint, text) from public, anon, authenticated;
revoke all on function public.sync_pending_incidents(integer) from public, anon, authenticated;
revoke all on function public.sync_mark_incident(uuid, bigint, text) from public, anon, authenticated;
revoke all on function public.sync_mark_incident_photo(bigint, bigint, text) from public, anon, authenticated;
grant execute on function public.sync_pending_work_logs(integer) to service_role;
grant execute on function public.sync_mark_work_log(uuid, bigint, text, text, integer) to service_role;
grant execute on function public.sync_mark_photo(bigint, bigint, text) to service_role;
grant execute on function public.sync_pending_incidents(integer) to service_role;
grant execute on function public.sync_mark_incident(uuid, bigint, text) to service_role;
grant execute on function public.sync_mark_incident_photo(bigint, bigint, text) to service_role;

notify pgrst, 'reload schema';
