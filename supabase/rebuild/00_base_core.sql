-- ============================================================================
-- 00_base_core.sql   (RECONSTRUCTION - verify against the Supabase dashboard)
-- Core ride-hailing schema of «خدماتنا»: profiles, vehicle types, settings,
-- rides, driver payments, push subscriptions, admin PIN, helper functions.
--
-- WHY THIS IS A RECONSTRUCTION: the repo never contained the original base
-- migration. Everything below is derived from (a) columns/RPCs the live pages
-- call, (b) names referenced by the real migrations in supabase/migrations/,
-- (c) the change log preview/202611220001_*.sql. Column types, defaults,
-- check constraints and index choices are best guesses. Anything marked
-- "CHECK:" is a specific thing to compare with the dashboard.
-- Apply order: see supabase/rebuild/README.md (this file goes FIRST).
-- ============================================================================

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;
create extension if not exists btree_gist;
-- pg_net is used by notify triggers (net.http_post). On Supabase enable it in
-- Dashboard > Database > Extensions. Guarded so a plain Postgres still loads.
do $$ begin
  begin create extension if not exists pg_net with schema extensions;
  exception when others then raise notice 'pg_net not available: push triggers will no-op'; end;
end $$;

-- ---------------------------------------------------------------- tables ---

create table if not exists public.vehicle_types (
  code        text primary key,                       -- e.g. 'tuktuk'
  name_ar     text not null,
  base_fare   numeric(10,2) not null default 0 check (base_fare >= 0),
  per_km      numeric(10,2) not null default 0 check (per_km >= 0),
  enabled     boolean not null default true,
  sort_order  integer not null default 0
);
-- CHECK: the live rows (codes, Arabic names, fares). Only 'tuktuk' is known
-- from code (driver page defaults to it). Other seeds are NOT invented here.
insert into public.vehicle_types (code, name_ar, base_fare, per_km, enabled, sort_order)
values ('tuktuk', 'توكتوك', 0, 0, true, 1)
on conflict (code) do nothing;

create table if not exists public.settings (
  id                  integer primary key default 1 check (id = 1),
  commission_percent  numeric(5,2)  not null default 10 check (commission_percent between 0 and 100),
  search_radius_km    numeric(6,2)  not null default 3  check (search_radius_km >= 0.5),
  detour_factor       numeric(4,2)  not null default 1.3 check (detour_factor >= 1),
  max_debt            numeric(10,2) not null default 100 check (max_debt >= 0),
  request_timeout_min numeric(5,2)  not null default 5,
  support_phone       text
);
-- CHECK: live values of every settings column.
insert into public.settings (id) values (1) on conflict (id) do nothing;

create table if not exists public.profiles (
  id             uuid primary key references auth.users(id) on delete cascade,
  role           text not null default 'customer' check (role in ('customer','driver','admin')),
  name           text,
  phone          text,
  is_driver      boolean not null default false,
  is_approved    boolean not null default false,
  is_blocked     boolean not null default false,
  is_available   boolean not null default false,
  vehicle_type   text references public.vehicle_types(code),
  plate_number   text,
  lat            double precision,
  lng            double precision,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);
-- CHECK: whether 'driver' is still an allowed role value (legacy phone accounts).

create table if not exists public.rides (
  id               uuid primary key default gen_random_uuid(),
  customer_id      uuid not null references public.profiles(id),
  driver_id        uuid references public.profiles(id),
  status           text not null default 'requested'
                   check (status in ('requested','accepted','arrived','started','completed','cancelled')),
  vehicle_type     text references public.vehicle_types(code),
  pickup_lat       double precision not null,
  pickup_lng       double precision not null,
  pickup_text      text,
  drop_lat         double precision not null,
  drop_lng         double precision not null,
  drop_text        text,
  distance_km      numeric(8,2),
  price            numeric(10,2),
  commission       numeric(10,2),
  rejected_drivers uuid[] not null default '{}',
  cancel_reason    text,                              -- seen: 'timeout', 'customer'
  notified_at      timestamptz,                       -- set by notify-drivers edge function
  created_at       timestamptz not null default now(),
  accepted_at      timestamptz,
  arrived_at       timestamptz,
  started_at       timestamptz,
  completed_at     timestamptz
);
create index if not exists rides_customer_idx on public.rides (customer_id, created_at desc);
create index if not exists rides_driver_idx   on public.rides (driver_id, status);
create index if not exists rides_open_idx     on public.rides (created_at) where status = 'requested';

-- Driver prepaid/commission ledger. balance = commission owed - payments.
create table if not exists public.driver_payments (
  id          uuid primary key default gen_random_uuid(),
  driver_id   uuid not null references public.profiles(id),
  amount      numeric(10,2) not null,
  note        text,
  created_by  uuid references public.profiles(id),
  created_at  timestamptz not null default now()
);
-- CHECK: real table name/columns for payments (admin_record_payment p_driver,p_amount,p_note).

create table if not exists public.push_subscriptions (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references public.profiles(id) on delete cascade,
  endpoint    text not null unique,
  p256dh      text not null,
  auth_key    text not null,
  page_url    text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists push_subscriptions_user_idx on public.push_subscriptions (user_id);

-- Shared secrets read only by SECURITY DEFINER triggers (key 'webhook_secret').
-- Values are NOT in git. Insert after creating the project:
--   insert into public.app_secrets(key,value) values ('webhook_secret','<same as edge function WEBHOOK_SECRET>');
create table if not exists public.app_secrets (
  key   text primary key,
  value text not null
);

-- Admin PIN second factor (hash only). CHECK: real table/columns; the lockout
-- numbers (5 tries / 15 min) are inferred from the UI text.
create table if not exists public.admin_pins (
  user_id        uuid primary key references public.profiles(id) on delete cascade,
  pin_hash       text not null,
  failed_attempts integer not null default 0,
  locked_until   timestamptz,
  updated_at     timestamptz not null default now()
);

-- ------------------------------------------------------ helper functions ---

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'admin')
$$;

create or replace function public.haversine_km(lat1 double precision, lng1 double precision,
                                               lat2 double precision, lng2 double precision)
returns double precision language sql immutable as $$
  select 2 * 6371 * asin(sqrt(
    power(sin(radians(lat2 - lat1) / 2), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)))
$$;

-- balance = commission accrued on completed rides - payments recorded by admin
create or replace function public.driver_balance(p_driver uuid)
returns numeric language sql stable security definer set search_path to 'public' as $$
  select coalesce((select sum(commission) from public.rides
                    where driver_id = p_driver and status = 'completed'), 0)
       - coalesce((select sum(amount) from public.driver_payments where driver_id = p_driver), 0)
$$;

create or replace function public.can_driver_work(p_driver uuid)
returns boolean language sql stable security definer set search_path to 'public' as $$
  select public.driver_balance(p_driver) < (select max_debt from public.settings where id = 1)
$$;

-- New auth user -> profile (replaced later by 202611080001 with the final body)
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  insert into public.profiles (id, role, name, phone)
  values (new.id, 'customer', new.raw_user_meta_data->>'name', new.raw_user_meta_data->>'phone');
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
for each row execute function public.handle_new_user();
-- CHECK: trigger name on auth.users in the live project.

-- Legacy RPC (revoked from all clients by 202611090001). Kept so that revoke works.
create or replace function public.become_driver(p_vehicle_type text, p_plate text)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  update public.profiles set is_driver = true, vehicle_type = p_vehicle_type,
         plate_number = p_plate where id = auth.uid() and role <> 'admin';
end $$;

-- Supabase's own event trigger that turns RLS on for new tables. Referenced by
-- 202611220001 (revoke). CHECK: exists by default on Supabase; harmless otherwise.
create or replace function public.rls_auto_enable()
returns event_trigger language plpgsql security definer set search_path = pg_catalog as $$
declare cmd record;
begin
  for cmd in select * from pg_event_trigger_ddl_commands()
             where command_tag in ('CREATE TABLE','CREATE TABLE AS','SELECT INTO')
               and object_type in ('table','partitioned table') loop
    if cmd.schema_name = 'public' then
      execute format('alter table if exists %s enable row level security', cmd.object_identity);
    end if;
  end loop;
end $$;

-- ------------------------------------------------------------------ RLS ----

alter table public.vehicle_types     enable row level security;
alter table public.settings          enable row level security;
alter table public.profiles          enable row level security;
alter table public.rides             enable row level security;
alter table public.driver_payments   enable row level security;
alter table public.push_subscriptions enable row level security;
alter table public.app_secrets       enable row level security;
alter table public.admin_pins        enable row level security;

-- Policy names for profiles are known ("read profiles" is altered by 202611220001).
-- The others are reconstructions. CHECK each against Dashboard > Auth > Policies.
drop policy if exists "read vehicle types" on public.vehicle_types;
create policy "read vehicle types" on public.vehicle_types for select to anon, authenticated using (true);
drop policy if exists "admin update vehicle types" on public.vehicle_types;
create policy "admin update vehicle types" on public.vehicle_types for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists "read settings" on public.settings;
create policy "read settings" on public.settings for select to authenticated using (true);
drop policy if exists "admin update settings" on public.settings;
create policy "admin update settings" on public.settings for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists "read profiles" on public.profiles;
create policy "read profiles" on public.profiles for select to authenticated
using (id = auth.uid() or public.is_admin());   -- tightened by 202611220001 (applied later)
drop policy if exists "update own profile" on public.profiles;
create policy "update own profile" on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());
-- Privileged columns (role / is_approved / is_blocked) are protected by the
-- guard_profile_privileges trigger (202611100001), not by this policy.
drop policy if exists "insert own profile" on public.profiles;
create policy "insert own profile" on public.profiles for insert to authenticated
  with check (id = auth.uid());

drop policy if exists "read own or related rides" on public.rides;
create policy "read own or related rides" on public.rides for select to authenticated
using (customer_id = auth.uid() or driver_id = auth.uid() or public.is_admin());
-- No client INSERT/UPDATE on rides: writes go through request_ride / accept_ride / set_ride_status.

-- driver_payments, push_subscriptions, app_secrets, admin_pins: RLS on, no client policies
-- (RPC-only). CHECK: live project may allow drivers to read their own payments.

revoke all on public.app_secrets, public.admin_pins, public.driver_payments from anon, authenticated;
revoke all on public.push_subscriptions from anon, authenticated;
revoke insert, delete, truncate on public.rides from anon, authenticated;
