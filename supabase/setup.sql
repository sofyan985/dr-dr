-- =====================================================================
-- CHAOS DOCTOR  ·  run this ONCE in Supabase > SQL Editor > New query > Run
-- Takes about 30-60 seconds (it creates 1 million fake sticker purchases).
-- Then run vault.sql (2 lines) so the database can call the doctor by itself.
-- If it times out: change 1000000 below to 500000 and run again.
-- =====================================================================

create extension if not exists pg_stat_statements with schema extensions;
create extension if not exists pg_cron;                          -- scheduler (heartbeat + rogue job)
create extension if not exists pg_net with schema extensions;    -- database can call the Edge Function
create extension if not exists vector with schema extensions;    -- pgvector: the doctor's memory

-- Clean re-run support
select cron.unschedule(jobid) from cron.job where jobname in ('chaos-lock-job', 'chaos-heartbeat');
drop table if exists orders, products, artists, shows, stickers, sales_feed, customers, chaos_flags, health_metrics,
  incidents, incident_log, policy_snapshot, settings cascade;
drop sequence if exists sticker_ids;

-- =====================================================================
-- 1) THE PATIENT: "STICKR", a funny WhatsApp sticker shop.
--    Every sticker has a price and likes. People like and buy them.
-- =====================================================================
create table stickers (
  id int primary key, title text not null, emoji text not null,
  category text not null check (category in ('desi','office','mood','community')),
  price int not null,                                -- PKR
  likes int not null, seed_likes int not null,
  sold int not null, seed_sold int not null,
  stock int,                                         -- null = unlimited, number = limited edition
  color1 text not null, color2 text not null,
  image_path text,                                   -- image in Storage bucket "stickers"
  added_by text                                      -- attendee who uploaded it (community stickers)
);
create sequence sticker_ids start 100;
insert into stickers (id, title, emoji, category, price, likes, seed_likes, sold, seed_sold, stock, color1, color2) values
 (1,'Chai break? Abhi ke abhi','🫖','desi',49,8120,8120,1950,1950,2000,'#7a3e00','#ffcf70'),  -- LIMITED: sells out live
 (2,'Ammi ki chappal incoming','🩴','desi',79,6400,6400,3100,3100,null,'#5b0e2d','#ff7aa8'),
 (3,'Beta, shaadi kab?','💍','desi',59,7310,7310,2800,2800,null,'#3b1a6b','#c9a2ff'),
 (4,'Load shedding mode','🕯️','desi',39,5020,5020,2210,2210,null,'#1c1c1c','#ffd166'),
 (5,'Seen at 2:14 AM','👀','mood',29,9050,9050,4100,4100,null,'#0b3a53','#6be3ff'),
 (6,'Main toh bas chill kar raha','😎','mood',49,4380,4380,1650,1650,null,'#0f3d2e','#7dffb2'),
 (7,'Exam kal hai??','😱','mood',39,6890,6890,3300,3300,null,'#4a0f0f','#ff8a5c'),
 (8,'Bhai scene on hai','🔥','mood',59,5770,5770,2400,2400,null,'#4a2a00','#ffb020'),
 (9,'Monday ka mood','😩','office',49,6150,6150,2950,2950,null,'#20243a','#9fb3ff'),
 (10,'Meeting jo email ho sakti thi','📧','office',69,4820,4820,1900,1900,null,'#12313a','#8ef0d6'),
 (11,'Server down, main up','🧯','office',59,3990,3990,1400,1400,null,'#3a0b0b','#ff4d4f'),
 (12,'Lunch ho gaya?','🍛','office',39,5510,5510,2600,2600,null,'#3d2b00','#ffe08a');

-- 1 million sticker purchases (this is what makes a missing index hurt)
create table orders (
  id bigint generated always as identity primary key,
  user_id int not null,                              -- the buyer
  sticker_id int not null,
  amount int not null,
  status text not null,
  created_at timestamptz not null default now()
);
insert into orders (user_id, sticker_id, amount, status, created_at)
select 1 + floor(random() * 20000)::int,
       1 + floor(random() * 12)::int,
       (array[29,39,49,59,69,79])[1 + floor(random() * 6)::int],
       (array['paid','paid','paid','refunded'])[1 + floor(random() * 4)::int],
       now() - random() * interval '90 days'
from generate_series(1, 1000000);
create index orders_user_id_idx on orders (user_id);
analyze orders;

-- Live ticker of buys and likes (pushed to the page through Realtime)
create table sales_feed (
  id bigint generated always as identity primary key, at timestamptz not null default now(),
  sticker_id int not null, buyer text not null, kind text not null   -- buy | like
);

-- Private buyer data, protected by Row Level Security (RLS)
create table customers (
  id bigint generated always as identity primary key,
  owner_id uuid not null default gen_random_uuid(),
  full_name text, email text, phone text, card_last4 text, last_purchase text
);
insert into customers (full_name, email, phone, card_last4, last_purchase)
select f || ' ' || l, lower(f) || '.' || lower(l) || g || '@example.com',
       '+92-300-' || lpad(g::text, 7, '0'), lpad(floor(random() * 10000)::int::text, 4, '0'),
       (array['Chai break? Abhi ke abhi','Ammi ki chappal incoming','Seen at 2:14 AM','Monday ka mood','Bhai scene on hai','Exam kal hai??'])[1 + g % 6]
from (select g,
        (array['Ayesha','Hamza','Sara','Bilal','Zara','Usman','Hira','Ali','Mehak','Omar','Noor','Fahad'])[1 + floor(random()*12)::int] f,
        (array['Khan','Ahmed','Malik','Raza','Sheikh','Butt','Qureshi','Siddiqui','Javed','Iqbal'])[1 + floor(random()*10)::int] l
      from generate_series(1, 2000) g) x;
alter table customers enable row level security;
create policy customers_owner_only on customers for select using (auth.uid() = owner_id);
grant select on customers to anon, authenticated;

-- Public catalog: anyone can browse stickers
alter table stickers enable row level security;
alter table sales_feed enable row level security;
create policy public_read on stickers for select using (true);
create policy shoppers_read on sales_feed for select to authenticated using (true);
grant select on stickers to anon, authenticated;
grant select on sales_feed to authenticated;

-- The "known good" security rules. The doctor compares against this.
create table policy_snapshot as
select policyname::text, cmd::text, qual::text from pg_policies
where schemaname = 'public' and tablename = 'customers';

-- =====================================================================
-- 2) MONITORING: health history, incidents, live notes
-- =====================================================================
create table chaos_flags (name text primary key, on_at timestamptz not null default now());
create table health_metrics (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(), avg_ms numeric, status text
);
create table incidents (
  id bigint generated always as identity primary key,
  started_at timestamptz not null default now(), ended_at timestamptz,
  status text not null default 'running',       -- running | healed | failed | nothing_wrong
  problem text, action text, decided_by text,   -- decided_by: gemini | rules
  before_ms numeric, after_ms numeric, summary text,
  symptoms text,                                 -- plain-text vital signs (what got embedded)
  embedding extensions.vector(768),              -- Gemini embedding: the doctor's memory
  heal_seconds numeric,
  report_path text,                              -- incident report file in Storage
  plan_before text, plan_after text,             -- proof: query plan before/after the fix
  undo_data jsonb, undone_at timestamptz          -- what we need to undo the fix
);
create table settings (id int primary key default 1 check (id = 1),
  auto_heal boolean not null default true, last_doctor_call timestamptz);
insert into settings default values;
create table incident_log (
  id bigint generated always as identity primary key,
  incident_id bigint, at timestamptz not null default now(),
  kind text not null default 'info',             -- info | say | ok | bad
  message text not null
);

alter table chaos_flags enable row level security;
alter table policy_snapshot enable row level security;
alter table health_metrics enable row level security;
alter table incidents enable row level security;
alter table incident_log enable row level security;
alter table settings enable row level security;
-- Only signed-in engineers (Supabase Auth) can see the hospital
create policy engineers_read on health_metrics for select to authenticated using (true);
create policy engineers_read on incidents for select to authenticated using (true);
create policy engineers_read on incident_log for select to authenticated using (true);
create policy engineers_read on settings for select to authenticated using (true);
grant select on health_metrics, incidents, incident_log, settings to authenticated;

-- Realtime: health numbers, incidents and live notes are pushed to the dashboard
alter publication supabase_realtime add table health_metrics, incidents, incident_log, settings, stickers, sales_feed;

-- Storage: private bucket for incident reports + chart snapshots,
-- public bucket for sticker images (the page makes placeholders on first login;
-- swap in real images with the upload button)
insert into storage.buckets (id, name, public) values ('reports', 'reports', false)
on conflict (id) do nothing;
insert into storage.buckets (id, name, public) values ('stickers', 'stickers', true)
on conflict (id) do nothing;
drop policy if exists "anyone reads stickers" on storage.objects;
drop policy if exists "shoppers upload stickers" on storage.objects;
drop policy if exists "shoppers update stickers" on storage.objects;
create policy "anyone reads stickers" on storage.objects for select using (bucket_id = 'stickers');
create policy "shoppers upload stickers" on storage.objects for insert to authenticated with check (bucket_id = 'stickers');
create policy "shoppers update stickers" on storage.objects for update to authenticated using (bucket_id = 'stickers');
drop policy if exists "engineers read reports" on storage.objects;
drop policy if exists "engineers upload charts" on storage.objects;
drop policy if exists "engineers update charts" on storage.objects;
create policy "engineers read reports" on storage.objects for select to authenticated
  using (bucket_id = 'reports');
create policy "engineers upload charts" on storage.objects for insert to authenticated
  with check (bucket_id = 'reports' and name like 'charts/%');
create policy "engineers update charts" on storage.objects for update to authenticated
  using (bucket_id = 'reports' and name like 'charts/%');

-- =====================================================================
-- 3) PROBE: measures health. The heartbeat calls it every 2 s.
-- Runs the shop's most common query 3 times and times it.
-- =====================================================================
create or replace function probe() returns jsonb
language plpgsql security definer set search_path = public set lock_timeout = '1000ms'
as $$
declare
  t0 timestamptz; total numeric := 0; uid int; v numeric; ms numeric; st text := 'ok';
  drift boolean;
begin
  begin
    for i in 1..3 loop
      uid := 1 + floor(random() * 20000)::int;
      t0 := clock_timestamp();
      select coalesce(sum(amount), 0) into v from orders where user_id = uid;
      total := total + extract(epoch from clock_timestamp() - t0) * 1000;
    end loop;
    ms := round(total / 3, 2);
    if ms > 15 then st := 'slow'; end if;
  exception when lock_not_available then
    ms := 1000; st := 'frozen';
  end;

  select exists (
    (select policyname::text, cmd::text, qual::text from pg_policies
       where schemaname = 'public' and tablename = 'customers'
     except select * from policy_snapshot)
    union all
    (select * from policy_snapshot
     except select policyname::text, cmd::text, qual::text from pg_policies
       where schemaname = 'public' and tablename = 'customers')
  ) into drift;

  insert into health_metrics (avg_ms, status) values (ms, st);
  delete from health_metrics where at < now() - interval '15 minutes';
  return jsonb_build_object('avg_ms', ms, 'status', st, 'policy_drift', drift);
end $$;

-- =====================================================================
-- 4) SABOTAGE (the judge presses this)
-- =====================================================================
create or replace function sabotage(kind text) returns text
language plpgsql security definer set search_path = public set lock_timeout = '2000ms'
as $$
begin
  if kind = 'index' then
    drop index if exists orders_user_id_idx;
    return 'Deleted the index on orders.user_id. Every order lookup now scans 1M rows.';
  elsif kind = 'lock' then
    insert into chaos_flags (name) values ('lock') on conflict (name) do update set on_at = now();
    return 'A rogue job will lock the orders and stickers tables within 5 seconds.';
  elsif kind = 'leak' then
    drop policy if exists customers_owner_only on customers;
    drop policy if exists debug_open on customers;
    create policy debug_open on customers for select using (true);
    return 'Replaced the privacy rule with USING (true). Anyone can read customer data.';
  end if;
  raise exception 'unknown sabotage: %', kind;
end $$;

-- The rogue job. pg_cron checks every 5 s; if the lock flag is on it
-- grabs an exclusive lock on orders and holds it for 90 s.
create or replace function chaos_lock_job() returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not exists (select 1 from chaos_flags where name = 'lock') then return; end if;
  lock table orders, stickers in access exclusive mode;   -- the whole shop freezes
  perform pg_sleep(90);
end $$;
select cron.schedule('chaos-lock-job', '5 seconds', 'select public.chaos_lock_job()');

-- =====================================================================
-- 5) SAFE FIX LIST: the ONLY fixes the AI is allowed to use.
-- The AI never writes SQL. It can only pick one of these by name.
-- =====================================================================
create or replace function fix_create_index() returns text
language plpgsql security definer set search_path = public set lock_timeout = '3000ms'
as $$
begin
  create index if not exists orders_user_id_idx on orders (user_id);
  return 'Rebuilt index orders_user_id_idx on orders(user_id).';
end $$;

create or replace function fix_kill_blocker() returns text
language plpgsql security definer set search_path = public
as $$
declare n int := 0; r record;
begin
  delete from chaos_flags where name = 'lock';
  for r in
    select distinct l.pid from pg_locks l
    where l.relation in ('public.orders'::regclass, 'public.stickers'::regclass)
      and l.mode = 'AccessExclusiveLock' and l.granted and l.pid <> pg_backend_pid()
  loop
    if pg_terminate_backend(r.pid) then n := n + 1; end if;
  end loop;
  return 'Stopped ' || n || ' session(s) that were locking the shop tables.';
end $$;

create or replace function fix_restore_policy() returns text
language plpgsql security definer set search_path = public
as $$
declare r record;
begin
  for r in select policyname from pg_policies where schemaname = 'public' and tablename = 'customers' loop
    execute format('drop policy if exists %I on public.customers', r.policyname);
  end loop;
  create policy customers_owner_only on customers for select using (auth.uid() = owner_id);
  return 'Removed the open rule and restored customers_owner_only.';
end $$;

-- =====================================================================
-- 6) VITALS for the doctor: everything Gemini looks at
-- =====================================================================
create or replace function doctor_snapshot() returns jsonb
language plpgsql security definer set search_path = public, extensions set lock_timeout = '500ms'
as $$
declare
  res jsonb := '{}'; plan text := ''; r record; tq jsonb := '[]';
begin
  res := res || jsonb_build_object(
    -- (read straight from the catalog: no table lock needed, works even when frozen)
    'index_on_orders_user_id', exists (select 1 from pg_index i
        join pg_attribute a on a.attrelid = i.indrelid and a.attnum = i.indkey[0]
        where i.indrelid = 'public.orders'::regclass and a.attname = 'user_id'),
    'orders_indexes', (select coalesce(jsonb_agg(c.relname || ' on (' || a.attname || ')'), '[]')
        from pg_index i join pg_class c on c.oid = i.indexrelid
        join pg_attribute a on a.attrelid = i.indrelid and a.attnum = i.indkey[0]
        where i.indrelid = 'public.orders'::regclass),
    'recent_health', (select coalesce(jsonb_agg(jsonb_build_object('avg_ms', avg_ms, 'status', status)), '[]')
        from (select avg_ms, status from health_metrics order by id desc limit 5) h),
    'lock_holders_on_orders', (select coalesce(jsonb_agg(jsonb_build_object(
          'pid', a.pid, 'mode', l.mode, 'state', a.state,
          'running_seconds', round(extract(epoch from now() - a.xact_start)),
          'query', left(a.query, 120))), '[]')
        from pg_locks l join pg_stat_activity a on a.pid = l.pid
        where l.relation = 'public.orders'::regclass and l.mode = 'AccessExclusiveLock'
          and l.granted and l.pid <> pg_backend_pid()),
    'sessions_waiting_on_locks', (select count(*) from pg_stat_activity where wait_event_type = 'Lock'),
    'customers_policies_now', (select coalesce(jsonb_agg(jsonb_build_object('name', policyname, 'cmd', cmd, 'using', qual)), '[]')
        from pg_policies where schemaname = 'public' and tablename = 'customers'),
    'customers_policies_expected', (select coalesce(jsonb_agg(jsonb_build_object('name', policyname, 'using', qual)), '[]')
        from policy_snapshot)
  );

  begin
    for r in execute 'explain select sum(amount) from orders where user_id = 4242' loop
      plan := plan || r."QUERY PLAN" || E'\n';
    end loop;
  exception when lock_not_available then plan := 'EXPLAIN blocked: orders table is locked';
  end;
  res := res || jsonb_build_object('explain_top_query', plan);

  begin
    select coalesce(jsonb_agg(jsonb_build_object('query', left(query, 100), 'calls', calls,
             'mean_ms', round(mean_exec_time::numeric, 2))), '[]') into tq
    from (select query, calls, mean_exec_time from extensions.pg_stat_statements
          where query ilike '%orders%' order by total_exec_time desc limit 5) s;
  exception when others then tq := '[]';
  end;
  return res || jsonb_build_object('top_queries', tq);
end $$;

-- =====================================================================
-- 6b) HEARTBEAT: the database checks itself every 2 seconds (pg_cron).
-- If it's sick, it calls the doctor Edge Function itself (pg_net), using
-- the project URL + secret kept in Supabase Vault. No browser needed.
-- =====================================================================
create or replace function heartbeat() returns void
language plpgsql security definer set search_path = public, extensions set lock_timeout = '700ms'
as $$
declare h jsonb; prev text; v_auto boolean; v_last timestamptz; url text; secret text; sid int; n int;
  names text[] := array['Ayesha','Hamza','Sara','Bilal','Zara','Usman','Hira','Ali','Mehak','Omar','Noor','Fahad'];
begin
  h := probe();

  -- Shop traffic: a few people buy and like stickers every beat.
  -- If the shop is frozen this simply fails, so the live ticker stops.
  begin
    for n in 1..(2 + floor(random() * 3)::int) loop
      select id into sid from stickers
        where stock is null or sold < stock
        order by (case when stock is not null then random() * 0.4 else random() end) limit 1;
      exit when sid is null;
      insert into orders (user_id, sticker_id, amount, status)
        select 1 + floor(random() * 20000)::int, sid, price, 'paid' from stickers where id = sid;
      update stickers set sold = sold + 1, likes = likes + 1 + floor(random() * 3)::int where id = sid;
    end loop;
    if sid is not null then insert into sales_feed (sticker_id, buyer, kind)
      values (sid, names[1 + floor(random() * 12)::int] || ' ' || chr(65 + floor(random() * 26)::int) || '.',
              case when random() < 0.6 then 'buy' else 'like' end); end if;
    delete from sales_feed where id < (select max(id) - 200 from sales_feed);
  exception when lock_not_available then null;
  end;
  select status into prev from health_metrics order by id desc offset 1 limit 1;
  select auto_heal, last_doctor_call into v_auto, v_last from settings where id = 1;

  if v_auto
     and ((h->>'status' <> 'ok' and coalesce(prev, 'ok') <> 'ok') or (h->>'policy_drift')::boolean)
     and coalesce(v_last, 'epoch') < now() - interval '8 seconds'
     and not exists (select 1 from incidents where status = 'running' and started_at > now() - interval '45 seconds')
  then
    select decrypted_secret into url from vault.decrypted_secrets where name = 'project_url';
    select decrypted_secret into secret from vault.decrypted_secrets where name = 'cron_secret';
    if url is not null then
      update settings set last_doctor_call = now() where id = 1;
      perform net.http_post(
        url := rtrim(url, '/') || '/functions/v1/doctor',
        headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', coalesce(secret, '')),
        body := jsonb_build_object('source', 'database heartbeat'),
        timeout_milliseconds := 60000);
    end if;
  end if;

  -- keep the cron log small (runs every 2 s)
  begin
    delete from cron.job_run_details where end_time < now() - interval '10 minutes';
  exception when others then null;
  end;
end $$;
select cron.schedule('chaos-heartbeat', '2 seconds', 'select public.heartbeat()');

-- =====================================================================
-- 6c) SHOP FEATURES (called by signed-in shoppers from the left side)
-- =====================================================================
-- Each signed-in user gets a stable "buyer number" from their Auth id.
create or replace function my_buyer_id() returns int language sql stable as $$
  select 1 + abs(hashtext(coalesce(auth.uid()::text, 'guest'))) % 20000;
$$;

-- "Friends' picks": checks what 25 of your friends bought. Fast with the
-- index, painfully slow without it.
create or replace function shop_friends_picks() returns jsonb
language plpgsql security definer set search_path = public set lock_timeout = '1500ms'
as $$
declare t0 timestamptz := clock_timestamp(); uid int; picks jsonb := '[]'; sid int;
begin
  for i in 1..25 loop
    uid := 1 + floor(random() * 20000)::int;
    select sticker_id into sid from orders where user_id = uid order by created_at desc limit 1;
  end loop;
  select coalesce(jsonb_agg(id), '[]') into picks from (select id from stickers order by random() limit 3) x;
  return jsonb_build_object('ms', round(extract(epoch from clock_timestamp() - t0) * 1000), 'ids', picks);
exception when lock_not_available then
  return jsonb_build_object('ms', null, 'frozen', true);
end $$;

-- "My stickers": everything you've bought
create or replace function shop_my_stickers() returns jsonb
language plpgsql security definer set search_path = public set lock_timeout = '1500ms'
as $$
declare t0 timestamptz := clock_timestamp(); res jsonb; uid int := my_buyer_id();
begin
  select coalesce(jsonb_agg(jsonb_build_object('title', s.title, 'emoji', s.emoji, 'at', o.created_at)), '[]') into res
  from (select sticker_id, created_at from orders where user_id = uid order by created_at desc limit 8) o
  join stickers s on s.id = o.sticker_id;
  return jsonb_build_object('ms', round(extract(epoch from clock_timestamp() - t0) * 1000), 'items', res);
exception when lock_not_available then
  return jsonb_build_object('frozen', true);
end $$;

create or replace function shop_buy(p_sticker int) returns jsonb
language plpgsql security definer set search_path = public set lock_timeout = '2000ms'
as $$
declare v_stock int; v_sold int; v_price int;
begin
  select stock, sold, price into v_stock, v_sold, v_price from stickers where id = p_sticker for update;
  if v_stock is not null and v_sold >= v_stock then
    return jsonb_build_object('ok', false, 'msg', 'SOLD OUT');
  end if;
  insert into orders (user_id, sticker_id, amount, status) values (my_buyer_id(), p_sticker, v_price, 'paid');
  update stickers set sold = sold + 1 where id = p_sticker;
  insert into sales_feed (sticker_id, buyer, kind) values (p_sticker, 'You', 'buy');
  return jsonb_build_object('ok', true, 'msg', 'Bought! Sent to your WhatsApp');
exception when lock_not_available then
  return jsonb_build_object('ok', false, 'msg', 'Checkout frozen. Try again in a moment.');
end $$;

create or replace function shop_like(p_sticker int) returns jsonb
language plpgsql security definer set search_path = public set lock_timeout = '1500ms'
as $$
declare n int;
begin
  update stickers set likes = likes + 1 where id = p_sticker returning likes into n;
  insert into sales_feed (sticker_id, buyer, kind) values (p_sticker, 'You', 'like');
  return jsonb_build_object('ok', true, 'likes', n);
exception when lock_not_available then
  return jsonb_build_object('ok', false, 'msg', 'Likes frozen');
end $$;

-- Attendees add their own sticker (image already uploaded to Storage)
create or replace function add_sticker(p_title text, p_price int, p_image text, p_by text) returns int
language plpgsql security definer set search_path = public set lock_timeout = '2000ms'
as $$
declare new_id int := nextval('sticker_ids');
begin
  insert into stickers (id, title, emoji, category, price, likes, seed_likes, sold, seed_sold, color1, color2, image_path, added_by)
  values (new_id, left(coalesce(nullif(trim(p_title), ''), 'Untitled sticker'), 60), '✨', 'community',
          greatest(9, least(coalesce(p_price, 49), 999)), 0, 0, 0, 0, '#222', '#7aa2ff', p_image, left(p_by, 40));
  return new_id;
end $$;

-- Swap the picture of an existing sticker
create or replace function set_sticker_image(p_sticker int, p_image text) returns void
language sql security definer set search_path = public
as $$ update stickers set image_path = p_image where id = p_sticker; $$;

-- Doctor's memory: find the most similar past incidents (pgvector cosine search)
create or replace function match_incidents(q extensions.vector(768), n int default 3)
returns table (id bigint, problem text, action text, summary text, heal_seconds numeric,
               started_at timestamptz, similarity float)
language sql stable security definer set search_path = public, extensions
as $$
  select i.id, i.problem, i.action, i.summary, i.heal_seconds, i.started_at,
         1 - (i.embedding <=> q) as similarity
  from incidents i
  where i.embedding is not null and i.status = 'healed'
  order by i.embedding <=> q
  limit n;
$$;

create or replace function set_auto_heal(on_off boolean) returns boolean
language sql security definer set search_path = public
as $$ update settings set auto_heal = on_off where id = 1 returning auto_heal; $$;

-- PROOF: run the shop's top query for real (EXPLAIN ANALYZE) and report
-- which plan Postgres used and how long it took. e.g. "Seq Scan 45 ms".
create or replace function plan_proof() returns text
language plpgsql security definer set search_path = public set lock_timeout = '500ms'
as $$
declare r record; node text; ms text;
begin
  for r in execute 'explain analyze select sum(amount) from orders where user_id = 4242' loop
    if node is null then
      node := substring(r."QUERY PLAN" from '((?:Parallel |Bitmap Heap |Bitmap Index |Index Only |Index |Seq )+Scan)');
    end if;
    if r."QUERY PLAN" like 'Execution Time:%' then
      ms := substring(r."QUERY PLAN" from '([0-9.]+) ms');
    end if;
  end loop;
  return coalesce(node, 'Scan') || ' ' || coalesce(ms, '?') || ' ms';
exception when lock_not_available then
  return 'Blocked (table locked)';
end $$;

-- UNDO: one click puts back what the AI changed (and pauses auto-heal so it stays put).
create or replace function undo_fix(p_id bigint) returns text
language plpgsql security definer set search_path = public set lock_timeout = '3000ms'
as $$
declare i incidents; p jsonb; r record; msg text;
begin
  select * into i from incidents where id = p_id;
  if i.id is null or i.status <> 'healed' or i.undone_at is not null then
    return 'Nothing to undo for incident #' || p_id;
  end if;
  update settings set auto_heal = false where id = 1;

  if i.action = 'create_index' then
    drop index if exists orders_user_id_idx;
    msg := 'Undo #' || p_id || ': removed the index the AI created.';
  elsif i.action = 'restore_policy' then
    for r in select policyname from pg_policies where schemaname = 'public' and tablename = 'customers' loop
      execute format('drop policy if exists %I on public.customers', r.policyname);
    end loop;
    for p in select * from jsonb_array_elements(coalesce(i.undo_data, '[]')) loop
      execute format('create policy %I on public.customers for %s using (%s)',
        p->>'name', coalesce(p->>'cmd', 'SELECT'), coalesce(p->>'using', 'false'));
    end loop;
    msg := 'Undo #' || p_id || ': put the old security rules back.';
  else
    return 'Incident #' || p_id || ' cannot be undone: a stopped session cannot be restarted.';
  end if;

  update incidents set undone_at = now(), status = 'undone' where id = p_id;
  insert into incident_log (incident_id, kind, message) values (p_id, 'bad', msg || ' Auto-heal paused.');
  return msg;
end $$;

-- =====================================================================
-- 7) RESET: put everything back to healthy (for rehearsals)
-- =====================================================================
create or replace function reset_demo() returns text
language plpgsql security definer set search_path = public, extensions
as $$
begin
  perform fix_kill_blocker();
  perform fix_create_index();
  perform fix_restore_policy();
  -- keep incidents: they are the doctor's memory. Just clear the live screen.
  update incidents set status = 'failed', ended_at = now() where status = 'running';
  truncate incident_log, health_metrics, sales_feed;
  update stickers set likes = seed_likes, sold = seed_sold;   -- limited sticker can sell out again
  update settings set auto_heal = true, last_doctor_call = null where id = 1;
  begin perform extensions.pg_stat_statements_reset(); exception when others then null; end;
  return 'All healthy again.';
end $$;

-- =====================================================================
-- 8) WHO MAY CALL WHAT
-- Signed-in engineers (authenticated): sabotage, reset, auto-heal switch.
-- Doctor only (service_role): vitals, memory search, the fixes.
-- Strangers (anon): nothing. (Except reading customers if RLS is broken!)
-- =====================================================================
revoke execute on function fix_create_index(), fix_kill_blocker(), fix_restore_policy(),
  doctor_snapshot(), chaos_lock_job(), heartbeat(), probe(), match_incidents(extensions.vector, int),
  sabotage(text), reset_demo(), set_auto_heal(boolean), plan_proof(), undo_fix(bigint)
  from public, anon, authenticated;
grant execute on function fix_create_index(), fix_kill_blocker(), fix_restore_policy(),
  doctor_snapshot(), probe(), match_incidents(extensions.vector, int), plan_proof() to service_role;
grant execute on function sabotage(text), reset_demo(), set_auto_heal(boolean), undo_fix(bigint) to authenticated, service_role;
revoke execute on function shop_friends_picks(), shop_my_stickers(), shop_buy(int), shop_like(int),
  add_sticker(text, int, text, text), set_sticker_image(int, text) from public, anon;
grant execute on function shop_friends_picks(), shop_my_stickers(), shop_buy(int), shop_like(int),
  add_sticker(text, int, text, text), set_sticker_image(int, text), my_buyer_id() to authenticated, service_role;

notify pgrst, 'reload schema';

-- Quick check: should show ~1,000,000
select count(*) as orders_created from orders;
