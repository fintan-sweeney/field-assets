-- =====================================================================
-- TESTING MODE: ON  -  Log On from anywhere (for creating test records)
-- Run in Supabase: SQL Editor > New query > paste > Run.
-- Turn it off again with 07_testing_mode_OFF.sql (or by re-running 06_work_logs.sql).
-- =====================================================================
create or replace function public.app_settings()
returns jsonb
language sql
stable
as $$
  select jsonb_build_object(
    'logon_max_distance_m',      20000000,  -- TESTING: no distance limit (production: 50)
    'logon_max_gps_accuracy_m',  100000,    -- TESTING: any GPS accuracy (production: 100)
    'closed_visible_days',       2,
    'logon_overdue_hours',       4,
    'logoff_prompt_distance_m',  20000000,  -- TESTING: no "Are you finished?" moved-away reminder (production: 30)
    'testing_mode',              true
  )
$$;
grant execute on function public.app_settings() to authenticated;
select public.app_settings();
