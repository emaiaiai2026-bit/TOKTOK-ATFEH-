\set ON_ERROR_STOP 0
-- 1. every public table has RLS on
select 'RLS-OFF: '||relname from pg_class c join pg_namespace n on n.oid=c.relnamespace
 where n.nspname='public' and c.relkind='r' and not c.relrowsecurity;
-- 2. guard trigger present
select 'trigger '||tgname||' on '||tgrelid::regclass from pg_trigger where tgname='guard_profile_privileges';
select 'tables='||count(*) from pg_tables where schemaname='public';
select 'functions='||count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public';
select 'policies='||count(*) from pg_policies where schemaname='public';
-- 3. behaviour
insert into auth.users(id) values ('00000000-0000-0000-0000-0000000000a1'),('00000000-0000-0000-0000-0000000000b2'),('00000000-0000-0000-0000-0000000000c3');
update public.profiles set role='admin' where id='00000000-0000-0000-0000-0000000000c3';
update public.profiles set is_driver=true,is_approved=true,vehicle_type='tuktuk',lat=30,lng=31,is_available=true where id='00000000-0000-0000-0000-0000000000b2';
update public.vehicle_types set base_fare=5, per_km=3;
set role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-0000000000a1',false);
-- customer cannot self-promote (expect ERROR privileged profile fields)
update public.profiles set role='admin' where id='00000000-0000-0000-0000-0000000000a1';
-- customer cannot call admin rpc (expect admins only)
select * from public.admin_stats();
select 'ride '||(r).status||' price '||(r).price from (select public.request_ride(30.0,31.0,'a',30.02,31.02,'b','tuktuk') r) x;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-0000000000b2',false);
select 'nearby='||count(*) from public.nearby_requests();
select 'accepted='||public.accept_ride((select ride_id from public.nearby_requests() union all select id from public.rides limit 1));
select 'arrived='||public.set_ride_status((select ride_id from public.nearby_requests() union all select id from public.rides limit 1),'arrived');
select 'started='||public.set_ride_status((select ride_id from public.nearby_requests() union all select id from public.rides limit 1),'started');
select 'completed='||public.set_ride_status((select ride_id from public.nearby_requests() union all select id from public.rides limit 1),'completed');
select * from public.my_dues();
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-0000000000c3',false);
select * from public.admin_stats();
select count(*) as notifications from public.notifications;
-- anon cannot execute
reset role; set role anon;
select public.my_dues();
