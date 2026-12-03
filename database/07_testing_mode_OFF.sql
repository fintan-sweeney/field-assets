-- =====================================================================
-- TESTING MODE: OFF  -  back to the production rules
-- Must be within 50 m of a joint (GPS within 100 m) to Log On; moved-away reminder at 30 m.
-- =====================================================================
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
select public.app_settings();
