-- =====================================================================
-- Fix: "ON CONFLICT DO UPDATE command cannot affect row a second time"
-- Happens when the same asset ID appears twice in one sync batch.
-- Run once in Supabase: SQL Editor > New query > paste > Run.
-- (Already included in 01_schema.sql for new setups.)
-- =====================================================================

set search_path = public, extensions;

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
