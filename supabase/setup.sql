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

