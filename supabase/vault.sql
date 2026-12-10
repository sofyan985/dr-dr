-- Run AFTER setup.sql. Change the 2 values first.
-- This lets the database call the doctor by itself (pg_cron + pg_net),
-- with the URL and secret stored encrypted in Supabase Vault.

-- 1) Your Project URL (Project Settings > API / Data API)
select vault.create_secret('https://YOUR-PROJECT-REF.supabase.co', 'project_url');

-- 2) Any long random password you invent. Put the SAME value in
--    Edge Functions > Secrets as CRON_SECRET.
select vault.create_secret('CHANGE-ME-to-a-long-random-string', 'cron_secret');

-- Made a typo? Fix it with:
-- select vault.update_secret((select id from vault.secrets where name = 'project_url'), 'https://correct.supabase.co');
