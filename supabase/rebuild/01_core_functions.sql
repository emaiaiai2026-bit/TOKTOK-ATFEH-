-- ============================================================================
-- 01_core_functions.sql   (RECONSTRUCTION - verify against the dashboard)
-- Ride, driver-money, admin and push RPCs that the live pages call but that
-- were never committed. Signatures (names, argument names, argument order,
-- return column names) come from the page code and are reliable. The BODIES
-- are written to match the behaviour visible in the UI and in later migrations;
-- fares, rounding, lockout rules and timeout handling are guesses.
-- Functions that ARE in git (accept_ride, nearby_requests, update_driver_location,
-- is_driver, admin_set_blocked, request_driver_activation, doctor_*, ...) are
-- NOT repeated here; they come from supabase/migrations/.
-- ============================================================================

create or replace function public.request_ride(
  p_pickup_lat double precision, p_pickup_lng double precision, p_pickup_text text,
  p_drop_lat double precision,   p_drop_lng double precision,   p_drop_text text,
  p_vehicle_type text)
returns public.rides
language plpgsql security definer set search_path to 'public' as $$
declare
  v_uid uuid := auth.uid();
  s public.settings; vt public.vehicle_types; v_km numeric; v_price numeric; r public.rides;
begin
  if v_uid is null then raise exception 'not authenticated'; end if;
  if exists (select 1 from public.profiles where id = v_uid and is_blocked) then
    raise exception 'account blocked'; end if;
  if exists (select 1 from public.rides where customer_id = v_uid
             and status in ('requested','accepted','arrived','started')) then
    raise exception 'you already have an active ride'; end if;
  select * into vt from public.vehicle_types where code = p_vehicle_type and enabled;
  if not found then raise exception 'vehicle type not available'; end if;
  select * into s from public.settings where id = 1;
  v_km := round((public.haversine_km(p_pickup_lat,p_pickup_lng,p_drop_lat,p_drop_lng) * s.detour_factor)::numeric, 2);
  v_price := round(vt.base_fare + vt.per_km * v_km, 2);   -- CHECK: live rounding rule
  insert into public.rides (customer_id, status, vehicle_type, pickup_lat, pickup_lng, pickup_text,
                            drop_lat, drop_lng, drop_text, distance_km, price, commission)
  values (v_uid, 'requested', p_vehicle_type, p_pickup_lat, p_pickup_lng, p_pickup_text,
          p_drop_lat, p_drop_lng, p_drop_text, v_km, v_price,
          round(v_price * s.commission_percent / 100, 2))
  returning * into r;
  return r;
end $$;

-- Returns true when the transition happened, false when the ride changed under you.
create or replace function public.set_ride_status(p_ride_id uuid, p_status text)
returns boolean
language plpgsql security definer set search_path to 'public' as $$
declare v_uid uuid := auth.uid(); r public.rides;
begin
  if v_uid is null then raise exception 'not authenticated'; end if;
  select * into r from public.rides where id = p_ride_id for update;
  if not found then raise exception 'ride not found'; end if;

  if r.driver_id = v_uid then
    if p_status = 'arrived'   and r.status = 'accepted' then
      update public.rides set status='arrived', arrived_at=now() where id=r.id;
    elsif p_status = 'started'   and r.status = 'arrived' then
      update public.rides set status='started', started_at=now() where id=r.id;
    elsif p_status = 'completed' and r.status = 'started' then
      update public.rides set status='completed', completed_at=now() where id=r.id;
    elsif p_status = 'cancelled' and r.status in ('accepted','arrived','started') then
      -- driver cancel: ride goes back to the pool and this driver is excluded
      update public.rides set status='requested', driver_id=null, accepted_at=null, arrived_at=null,
             started_at=null, rejected_drivers = array_append(rejected_drivers, v_uid) where id=r.id;
    else return false; end if;
    return true;
  elsif r.customer_id = v_uid then
    if p_status = 'cancelled' and r.status in ('requested','accepted','arrived') then
      update public.rides set status='cancelled', cancel_reason='customer' where id=r.id;
      return true;
    end if;
    return false;
  end if;
  raise exception 'not your ride' using errcode = '42501';
end $$;

-- UNKNOWN: how production flips stale requests to cancelled/'timeout' (pg_cron job,
-- lazy check, or edge function). This function + a cron entry is a reasonable stand-in.
-- CHECK: Dashboard > Database > Cron / Extensions.
create or replace function public.expire_stale_rides()
returns integer language plpgsql security definer set search_path to 'public' as $$
declare n integer;
begin
  update public.rides set status='cancelled', cancel_reason='timeout'
  where status='requested'
    and created_at < now() - make_interval(mins => (select request_timeout_min::int from public.settings where id=1));
  get diagnostics n = row_count; return n;
end $$;
revoke all on function public.expire_stale_rides() from public, anon, authenticated;

create or replace function public.my_dues()
returns table (balance numeric, can_work boolean)
language sql stable security definer set search_path to 'public' as $$
  select public.driver_balance(auth.uid()), public.can_driver_work(auth.uid())
$$;

-- ---------------------------------------------------------------- admin ----
create or replace function public.admin_set_driver_approved(p_driver uuid, p_approved boolean)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  update public.profiles set is_approved = p_approved,
         is_available = case when p_approved then is_available else false end
  where id = p_driver and is_driver = true and role <> 'admin';
end $$;

create or replace function public.admin_record_payment(p_driver uuid, p_amount numeric, p_note text default null)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  if p_amount is null or p_amount = 0 then raise exception 'invalid amount'; end if;
  insert into public.driver_payments (driver_id, amount, note, created_by)
  values (p_driver, p_amount, p_note, auth.uid());
end $$;

create or replace function public.admin_driver_overview()
returns table (id uuid, name text, phone text, plate_number text, is_approved boolean,
               is_available boolean, lat double precision, lng double precision,
               updated_at timestamptz, balance numeric, rides_completed bigint, commission_total numeric)
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  return query
  select p.id, p.name, p.phone, p.plate_number, p.is_approved, p.is_available, p.lat, p.lng, p.updated_at,
         public.driver_balance(p.id),
         (select count(*) from public.rides r where r.driver_id = p.id and r.status = 'completed'),
         coalesce((select sum(r.commission) from public.rides r where r.driver_id = p.id and r.status = 'completed'), 0)
  from public.profiles p where p.is_driver = true and p.role <> 'admin' order by p.created_at desc;
end $$;

create or replace function public.admin_stats()
returns table (rides_today bigint, completed_today bigint, cancelled_today bigint, timeouts_today bigint,
               commission_today numeric, commission_total numeric, collected_total numeric,
               customers bigint, drivers bigint)
language plpgsql stable security definer set search_path to 'public' as $$
declare d0 timestamptz := date_trunc('day', now() at time zone 'Africa/Cairo') at time zone 'Africa/Cairo';
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  return query select
    (select count(*) from public.rides where created_at >= d0),
    (select count(*) from public.rides where status='completed' and created_at >= d0),
    (select count(*) from public.rides where status='cancelled' and created_at >= d0),
    (select count(*) from public.rides where status='cancelled' and cancel_reason='timeout' and created_at >= d0),
    coalesce((select sum(commission) from public.rides where status='completed' and completed_at >= d0), 0),
    coalesce((select sum(commission) from public.rides where status='completed'), 0),
    coalesce((select sum(amount) from public.driver_payments), 0),
    (select count(*) from public.profiles where role <> 'admin' and not is_driver),
    (select count(*) from public.profiles where is_driver);
end $$;

create or replace function public.admin_recent_rides(p_limit integer default 50)
returns table (id uuid, status text, cancel_reason text, created_at timestamptz, customer_name text,
               customer_phone text, driver_name text, pickup_text text, drop_text text,
               price numeric, commission numeric)
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  return query
  select r.id, r.status, r.cancel_reason, r.created_at, c.name, c.phone, d.name,
         r.pickup_text, r.drop_text, r.price, r.commission
  from public.rides r join public.profiles c on c.id = r.customer_id
  left join public.profiles d on d.id = r.driver_id
  order by r.created_at desc limit least(coalesce(p_limit, 50), 200);
end $$;

create or replace function public.admin_customers(p_search text default null)
returns table (id uuid, name text, phone text, is_blocked boolean, rides_total bigint, cancelled_total bigint)
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  return query
  select p.id, p.name, p.phone, p.is_blocked,
         (select count(*) from public.rides r where r.customer_id = p.id),
         (select count(*) from public.rides r where r.customer_id = p.id and r.status = 'cancelled')
  from public.profiles p
  where p.role <> 'admin'
    and (p_search is null or p.name ilike '%'||p_search||'%' or p.phone ilike '%'||p_search||'%')
  order by p.created_at desc limit 100;
end $$;

-- Admin PIN (second factor on top of Google/email login). CHECK: lockout policy.
create or replace function public.admin_pin_status()
returns table (pin_is_set boolean, locked_until timestamptz, attempts_remaining integer)
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  return query
  select exists (select 1 from public.admin_pins where user_id = auth.uid()),
         (select a.locked_until from public.admin_pins a where a.user_id = auth.uid()),
         greatest(0, 5 - coalesce((select a.failed_attempts from public.admin_pins a where a.user_id = auth.uid()), 0));
end $$;

create or replace function public.admin_pin_set(p_pin text)
returns void language plpgsql security definer set search_path to 'public', 'extensions' as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  if p_pin !~ '^\d{6}$' then raise exception 'pin must be 6 digits'; end if;
  if exists (select 1 from public.admin_pins where user_id = auth.uid()) then
    raise exception 'pin already set'; end if;
  insert into public.admin_pins (user_id, pin_hash) values (auth.uid(), crypt(p_pin, gen_salt('bf')));
end $$;

create or replace function public.admin_pin_verify(p_pin text)
returns boolean language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare a public.admin_pins; ok boolean;
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  select * into a from public.admin_pins where user_id = auth.uid() for update;
  if not found then raise exception 'pin not set'; end if;
  if a.locked_until is not null and a.locked_until > now() then return false; end if;
  ok := a.pin_hash = crypt(p_pin, a.pin_hash);
  if ok then
    update public.admin_pins set failed_attempts = 0, locked_until = null where user_id = auth.uid();
  else
    update public.admin_pins set failed_attempts = case when failed_attempts + 1 >= 5 then 0 else failed_attempts + 1 end,
           locked_until = case when failed_attempts + 1 >= 5 then now() + interval '15 minutes' else null end
    where user_id = auth.uid();
  end if;
  return ok;
end $$;

-- ----------------------------------------------------------------- push ----
create or replace function public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_page_url text default null)
returns void language plpgsql security definer set search_path to '' as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  insert into public.push_subscriptions (user_id, endpoint, p256dh, auth_key, page_url)
  values (auth.uid(), p_endpoint, p_p256dh, p_auth, p_page_url)
  on conflict (endpoint) do update set user_id = excluded.user_id, p256dh = excluded.p256dh,
    auth_key = excluded.auth_key, page_url = excluded.page_url, updated_at = now();
end $$;

-- Ride webhooks to the notify-drivers edge function (uses app_secrets.webhook_secret).
create or replace function public.notify_new_ride()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare s text;
begin
  select value into s from public.app_secrets where key = 'webhook_secret';
  if s is null then return new; end if;
  begin
    perform net.http_post(
      url := 'https://nhxenquczoaxytxskdsa.supabase.co/functions/v1/notify-drivers',
      headers := jsonb_build_object('Content-Type','application/json','x-webhook-secret', s),
      body := jsonb_build_object('record', to_jsonb(new)));
  exception when others then null;
  end;
  return new;
end $$;
create or replace function public.notify_ride_requeued() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin
  if new.status = 'requested' and old.status in ('accepted','arrived','started') then
    return public.notify_new_ride_from(new);
  end if;
  return new;
end $$;
create or replace function public.notify_new_ride_from(r public.rides) returns public.rides
language plpgsql security definer set search_path to 'public' as $$
declare s text;
begin
  select value into s from public.app_secrets where key = 'webhook_secret';
  if s is null then return r; end if;
  begin
    perform net.http_post(
      url := 'https://nhxenquczoaxytxskdsa.supabase.co/functions/v1/notify-drivers',
      headers := jsonb_build_object('Content-Type','application/json','x-webhook-secret', s),
      body := jsonb_build_object('record', to_jsonb(r)));
  exception when others then null;
  end;
  return r;
end $$;
-- Legacy direct status notifier: its trigger is dropped by 202611220001; function kept (that file revokes it).
create or replace function public.notify_ride_status() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin return new; end $$;

drop trigger if exists rides_notify_new on public.rides;
create trigger rides_notify_new after insert on public.rides for each row execute function public.notify_new_ride();
drop trigger if exists rides_notify_requeued on public.rides;
create trigger rides_notify_requeued after update of status on public.rides for each row execute function public.notify_ride_requeued();
drop trigger if exists rides_status_notify on public.rides;
create trigger rides_status_notify after update of status on public.rides for each row execute function public.notify_ride_status();

-- Grants: signed-in only for everything callable from the browser.
do $$
declare f text;
begin
  foreach f in array array[
    'request_ride(double precision,double precision,text,double precision,double precision,text,text)',
    'set_ride_status(uuid,text)','my_dues()','admin_set_driver_approved(uuid,boolean)',
    'admin_record_payment(uuid,numeric,text)','admin_driver_overview()','admin_stats()',
    'admin_recent_rides(integer)','admin_customers(text)','admin_pin_status()','admin_pin_set(text)',
    'admin_pin_verify(text)','save_push_subscription(text,text,text,text)']
  loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on function public.notify_new_ride(), public.notify_ride_requeued(),
  public.notify_new_ride_from(public.rides), public.driver_balance(uuid), public.can_driver_work(uuid)
  from public, anon, authenticated;
