-- ============================================================================
-- 02_stores_food.sql   (RECONSTRUCTION - verify against the dashboard)
-- Restaurants / grocery: stores, store_items, orders, order_items and their
-- RPCs (store_*, place_order, cancel_order_customer, admin_*_store*).
-- NOTHING for these tables exists in git. Column names come from the select()
-- lists in food.html and store-dashboard.html; RPC argument names from their
-- rpc() calls; order statuses from the STATUS maps; error strings from the ERR
-- maps in store-dashboard.html. Everything else (checks, defaults, who may read
-- what, default commission, notification triggers) is a guess.
-- ============================================================================

create table if not exists public.stores (
  id                 uuid primary key default gen_random_uuid(),
  owner_id           uuid not null unique references public.profiles(id) on delete cascade,
  type               text not null check (type in ('restaurant','grocery')),
  name               text not null,
  description        text,
  phone              text not null,
  address            text not null,
  lat                double precision,
  lng                double precision,
  delivery_fee       numeric(10,2) not null default 0 check (delivery_fee >= 0),
  min_order          numeric(10,2) not null default 0 check (min_order >= 0),
  is_open            boolean not null default false,
  approval_status    text not null default 'pending'
                     check (approval_status in ('pending','approved','rejected','suspended')),
  commission_percent numeric(5,2) not null default 10 check (commission_percent between 0 and 100),
  created_at         timestamptz not null default now()
);

create table if not exists public.store_items (
  id            uuid primary key default gen_random_uuid(),
  store_id      uuid not null references public.stores(id) on delete cascade,
  name          text not null,
  description   text,
  section       text not null default 'وجبات',
  price         numeric(10,2) not null check (price >= 0),
  is_available  boolean not null default true,
  sort_order    integer not null default 0,
  created_at    timestamptz not null default now()
);
create index if not exists store_items_store_idx on public.store_items (store_id, sort_order);

create table if not exists public.orders (
  id             uuid primary key default gen_random_uuid(),
  customer_id    uuid not null references public.profiles(id),
  store_id       uuid not null references public.stores(id),
  status         text not null default 'placed'
                 check (status in ('placed','accepted','preparing','ready','out_for_delivery','delivered','rejected','cancelled')),
  subtotal       numeric(10,2) not null,
  delivery_fee   numeric(10,2) not null default 0,
  total          numeric(10,2) not null,
  customer_name  text not null,
  customer_phone text not null,
  address_text   text not null,
  lat            double precision,
  lng            double precision,
  notes          text,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);
create index if not exists orders_customer_idx on public.orders (customer_id, created_at desc);
create index if not exists orders_store_idx on public.orders (store_id, created_at desc);

create table if not exists public.order_items (
  id        uuid primary key default gen_random_uuid(),
  order_id  uuid not null references public.orders(id) on delete cascade,
  item_id   uuid references public.store_items(id) on delete set null,
  name      text not null,
  price     numeric(10,2) not null,
  quantity  integer not null check (quantity > 0),
  notes     text
);
create index if not exists order_items_order_idx on public.order_items (order_id);

alter table public.stores      enable row level security;
alter table public.store_items enable row level security;
alter table public.orders      enable row level security;
alter table public.order_items enable row level security;

-- Policies (CHECK each). Writes are RPC-only.
drop policy if exists stores_read on public.stores;
create policy stores_read on public.stores for select to authenticated
using (approval_status = 'approved' or owner_id = auth.uid() or public.is_admin());

drop policy if exists store_items_read on public.store_items;
create policy store_items_read on public.store_items for select to authenticated
using (exists (select 1 from public.stores s where s.id = store_id
               and (s.approval_status = 'approved' or s.owner_id = auth.uid() or public.is_admin())));

drop policy if exists orders_read on public.orders;
create policy orders_read on public.orders for select to authenticated
using (customer_id = auth.uid() or public.is_admin()
       or exists (select 1 from public.stores s where s.id = store_id and s.owner_id = auth.uid()));

drop policy if exists order_items_read on public.order_items;
create policy order_items_read on public.order_items for select to authenticated
using (exists (select 1 from public.orders o where o.id = order_id
               and (o.customer_id = auth.uid() or public.is_admin()
                    or exists (select 1 from public.stores s where s.id = o.store_id and s.owner_id = auth.uid()))));

revoke all on public.stores, public.store_items, public.orders, public.order_items from anon, authenticated;
grant select on public.stores, public.store_items, public.orders, public.order_items to authenticated;

-- ---------------------------------------------------------------- store ----
create or replace function public.store_apply_self(
  p_type text, p_name text, p_description text, p_phone text, p_address text,
  p_lat double precision, p_lng double precision, p_delivery_fee numeric, p_min_order numeric)
returns uuid language plpgsql security definer set search_path to 'public' as $$
declare v_uid uuid := auth.uid(); v_id uuid;
begin
  if v_uid is null then raise exception 'not authenticated'; end if;
  if not exists (select 1 from public.profiles where id = v_uid and role <> 'admin' and not is_blocked) then
    raise exception 'account not allowed'; end if;
  if exists (select 1 from public.stores where owner_id = v_uid) then raise exception 'store already exists'; end if;
  if p_type not in ('restaurant','grocery') then raise exception 'invalid type'; end if;
  if coalesce(trim(p_name),'') = '' then raise exception 'invalid name'; end if;
  if coalesce(trim(p_phone),'') !~ '^01[0125][0-9]{8}$' then raise exception 'invalid phone'; end if;
  if length(coalesce(trim(p_address),'')) < 5 then raise exception 'invalid address'; end if;
  insert into public.stores (owner_id, type, name, description, phone, address, lat, lng, delivery_fee, min_order)
  values (v_uid, p_type, trim(p_name), nullif(trim(coalesce(p_description,'')),''), trim(p_phone), trim(p_address),
          p_lat, p_lng, greatest(coalesce(p_delivery_fee,0),0), greatest(coalesce(p_min_order,0),0))
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.store_update_self(
  p_description text, p_phone text, p_address text, p_lat double precision, p_lng double precision,
  p_delivery_fee numeric, p_min_order numeric)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if coalesce(trim(p_phone),'') !~ '^01[0125][0-9]{8}$' then raise exception 'invalid phone'; end if;
  if length(coalesce(trim(p_address),'')) < 5 then raise exception 'invalid address'; end if;
  update public.stores set description = nullif(trim(coalesce(p_description,'')),''), phone = trim(p_phone),
    address = trim(p_address), lat = p_lat, lng = p_lng,
    delivery_fee = greatest(coalesce(p_delivery_fee,0),0), min_order = greatest(coalesce(p_min_order,0),0)
  where owner_id = auth.uid();
  if not found then raise exception 'no store'; end if;
end $$;

create or replace function public.store_set_open(p_open boolean)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  update public.stores set is_open = coalesce(p_open,false)
  where owner_id = auth.uid() and approval_status = 'approved';
  if not found then raise exception 'no store'; end if;
end $$;

create or replace function public.store_item_save(
  p_id uuid, p_name text, p_description text, p_section text, p_price numeric,
  p_is_available boolean, p_sort_order integer)
returns uuid language plpgsql security definer set search_path to 'public' as $$
declare v_store uuid; v_id uuid;
begin
  select id into v_store from public.stores where owner_id = auth.uid();
  if v_store is null then raise exception 'no store'; end if;
  if coalesce(trim(p_name),'') = '' then raise exception 'invalid name'; end if;
  if p_price is null or p_price < 0 then raise exception 'invalid price'; end if;
  if p_id is null then
    insert into public.store_items (store_id, name, description, section, price, is_available, sort_order)
    values (v_store, trim(p_name), nullif(trim(coalesce(p_description,'')),''),
            coalesce(nullif(trim(p_section),''),'وجبات'), p_price, coalesce(p_is_available,true), coalesce(p_sort_order,0))
    returning id into v_id;
  else
    update public.store_items set name = trim(p_name), description = nullif(trim(coalesce(p_description,'')),''),
      section = coalesce(nullif(trim(p_section),''),'وجبات'), price = p_price,
      is_available = coalesce(p_is_available,true), sort_order = coalesce(p_sort_order,0)
    where id = p_id and store_id = v_store returning id into v_id;
    if v_id is null then raise exception 'item not found'; end if;
  end if;
  return v_id;
end $$;

create or replace function public.store_item_delete(p_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  delete from public.store_items where id = p_id and store_id = (select id from public.stores where owner_id = auth.uid());
  if not found then raise exception 'item not found'; end if;
end $$;

-- p_items: [{"item_id": "<uuid>", "qty": n}, ...]; returns the new order id.
create or replace function public.place_order(
  p_store_id uuid, p_items jsonb, p_name text, p_phone text, p_address text,
  p_lat double precision, p_lng double precision, p_notes text)
returns uuid language plpgsql security definer set search_path to 'public' as $$
declare v_uid uuid := auth.uid(); st public.stores; v_sub numeric := 0; v_order uuid; r record;
begin
  if v_uid is null then raise exception 'not authenticated'; end if;
  if exists (select 1 from public.profiles where id = v_uid and is_blocked) then raise exception 'account blocked'; end if;
  select * into st from public.stores where id = p_store_id and approval_status = 'approved';
  if not found then raise exception 'store not found'; end if;
  if not st.is_open then raise exception 'store closed'; end if;
  if coalesce(trim(p_name),'') = '' then raise exception 'invalid name'; end if;
  if coalesce(trim(p_phone),'') !~ '^01[0125][0-9]{8}$' then raise exception 'invalid phone'; end if;
  if length(coalesce(trim(p_address),'')) < 5 then raise exception 'invalid address'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'empty cart'; end if;

  select coalesce(sum(i.price * x.qty), 0) into v_sub
  from jsonb_to_recordset(p_items) as x(item_id uuid, qty integer)
  join public.store_items i on i.id = x.item_id and i.store_id = p_store_id and i.is_available
  where x.qty between 1 and 50;
  if v_sub <= 0 then raise exception 'empty cart'; end if;
  if st.min_order > 0 and v_sub < st.min_order then raise exception 'below minimum order'; end if;

  insert into public.orders (customer_id, store_id, subtotal, delivery_fee, total, customer_name, customer_phone,
                             address_text, lat, lng, notes)
  values (v_uid, p_store_id, v_sub, st.delivery_fee, v_sub + st.delivery_fee, trim(p_name), trim(p_phone),
          trim(p_address), p_lat, p_lng, nullif(trim(coalesce(p_notes,'')),''))
  returning id into v_order;

  insert into public.order_items (order_id, item_id, name, price, quantity)
  select v_order, i.id, i.name, i.price, x.qty
  from jsonb_to_recordset(p_items) as x(item_id uuid, qty integer)
  join public.store_items i on i.id = x.item_id and i.store_id = p_store_id and i.is_available
  where x.qty between 1 and 50;
  return v_order;
end $$;

create or replace function public.cancel_order_customer(p_order_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  update public.orders set status = 'cancelled', updated_at = now()
  where id = p_order_id and customer_id = auth.uid() and status = 'placed';
  if not found then raise exception 'invalid transition'; end if;
end $$;

-- p_action: accept | reject | preparing | out | delivered
create or replace function public.store_order_action(p_order_id uuid, p_action text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare o public.orders; v_new text;
begin
  select o2.* into o from public.orders o2 join public.stores s on s.id = o2.store_id
  where o2.id = p_order_id and s.owner_id = auth.uid() for update of o2;
  if not found then raise exception 'order not found'; end if;
  v_new := case
    when p_action = 'accept'    and o.status = 'placed' then 'accepted'
    when p_action = 'reject'    and o.status = 'placed' then 'rejected'
    when p_action = 'preparing' and o.status = 'accepted' then 'preparing'
    when p_action = 'out'       and o.status in ('preparing','ready') then 'out_for_delivery'
    when p_action = 'delivered' and o.status = 'out_for_delivery' then 'delivered'
  end;
  if v_new is null then raise exception 'invalid transition'; end if;
  update public.orders set status = v_new, updated_at = now() where id = p_order_id;
end $$;

-- ---------------------------------------------------------------- admin ----
create or replace function public.admin_list_stores()
returns table (id uuid, type text, name text, phone text, address text, is_open boolean,
               approval_status text, commission_percent numeric, owner_name text, orders_count bigint)
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  return query
  select s.id, s.type, s.name, s.phone, s.address, s.is_open, s.approval_status, s.commission_percent,
         p.name, (select count(*) from public.orders o where o.store_id = s.id)
  from public.stores s left join public.profiles p on p.id = s.owner_id
  order by case s.approval_status when 'pending' then 0 else 1 end, s.created_at desc;
end $$;

create or replace function public.admin_set_store_status(p_store_id uuid, p_status text)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  if p_status not in ('approved','rejected','suspended','pending') then raise exception 'invalid status'; end if;
  update public.stores set approval_status = p_status,
         is_open = case when p_status = 'approved' then is_open else false end
  where id = p_store_id;
  if not found then raise exception 'store not found'; end if;
end $$;

create or replace function public.admin_set_store_commission(p_store_id uuid, p_percent numeric)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  if p_percent is null or p_percent < 0 or p_percent > 100 then raise exception 'invalid percent'; end if;
  update public.stores set commission_percent = p_percent where id = p_store_id;
  if not found then raise exception 'store not found'; end if;
end $$;

do $$
declare f text;
begin
  foreach f in array array[
    'store_apply_self(text,text,text,text,text,double precision,double precision,numeric,numeric)',
    'store_update_self(text,text,text,double precision,double precision,numeric,numeric)',
    'store_set_open(boolean)','store_item_save(uuid,text,text,text,numeric,boolean,integer)',
    'store_item_delete(uuid)',
    'place_order(uuid,jsonb,text,text,text,double precision,double precision,text)',
    'cancel_order_customer(uuid)','store_order_action(uuid,text)','admin_list_stores()',
    'admin_set_store_status(uuid,text)','admin_set_store_commission(uuid,numeric)']
  loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
