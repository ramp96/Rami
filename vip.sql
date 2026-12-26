-- شقلب الصور: اشتراك VIP (VIP أسبوعي: 7 أيام).
-- شغّله مرة واحدة في Supabase > SQL Editor (آمن للتكرار).
-- لا يغيّر جدول scores ولا الدالة submit_score.

create table if not exists public.vip_plans(
  product text primary key,
  sar     numeric(10,2) not null check (sar > 0),
  days    int not null check (days > 0),
  hours   int
);

-- قبل الإدراج، حتى ينجح الملف على جدول قديم بلا عمود hours.
alter table public.vip_plans add column if not exists hours int;

insert into public.vip_plans(product,sar,days,hours) values
  ('vip_week',39,7,168),
  ('vip_month',69,30,24)
on conflict (product) do nothing;

update public.vip_plans set days = 7, sar = 39, hours = 168 where product = 'vip_week';
update public.vip_plans set hours = 24 where product = 'vip_month';

create table if not exists public.vip_members(
  player_id  uuid primary key,
  expires_at timestamptz not null
);

create table if not exists public.vip_orders(
  order_id   text primary key,
  player_id  uuid not null,
  product    text not null references public.vip_plans(product),
  sar        numeric(10,2) not null,   -- السعر والمدة وقت الطلب
  days       int not null,
  hours      int,
  created_at timestamptz not null default now(),
  paid_at    timestamptz
);

alter table public.vip_orders add column if not exists hours int;

-- لا وصول مباشر للجداول من المتصفح (RLS بدون سياسات).
alter table public.vip_plans   enable row level security;
alter table public.vip_members enable row level security;
alter table public.vip_orders  enable row level security;
revoke all on public.vip_plans, public.vip_members, public.vip_orders from anon, authenticated;

-- ===== للمتصفح (قراءة فقط) =====
create or replace function public.vip_status(p_player uuid) returns json
language sql stable security definer set search_path = '' as $$
  select json_build_object(
    'expires_at', (select m.expires_at from public.vip_members m where m.player_id = p_player and m.expires_at > now()),
    'server_now', now());
$$;

drop function if exists public.vip_plan_list();
create or replace function public.vip_plan_list()
returns table(product text, sar numeric, days int, hours int)
language sql stable security definer set search_path = '' as $$
  select p.product, p.sar, p.days, coalesce(p.hours, p.days * 24) as hours
  from public.vip_plans p;
$$;

-- أسماء المشتركين الفعّالين فقط (بدون معرّفاتهم). يكتشف اسم عمود اللاعب في جدول scores.
do $do$
declare col text;
begin
  select column_name into col from information_schema.columns
   where table_schema='public' and table_name='scores'
     and column_name in ('player_id','player','id') and data_type in ('uuid','text')
   order by array_position(array['player_id','player','id'], column_name::text)
   limit 1;
  if col is null then
    raise exception 'لم أجد عمود معرّف اللاعب في public.scores. أرسل أسماء أعمدة الجدول.';
  end if;
  execute format($f$
    create or replace function public.vip_names() returns table(name text)
    language sql stable security definer set search_path = '' as $q$
      select s.name::text from public.scores s
      join public.vip_members m on m.player_id::text = s.%I::text
      where m.expires_at > now();
    $q$;
  $f$, col);
end $do$;

-- ===== لخادم الدفع فقط (service_role) =====
create or replace function public.vip_new_order(p_order text, p_player uuid, p_product text) returns json
language plpgsql security definer set search_path = '' as $$
declare
  pl public.vip_plans;
  v_hours int;
begin
  if p_product is distinct from 'vip_week' then raise exception 'unknown_product'; end if;
  select * into pl from public.vip_plans where product = p_product;
  if not found then raise exception 'unknown_product'; end if;
  v_hours := coalesce(pl.hours, pl.days * 24);
  insert into public.vip_orders(order_id,player_id,product,sar,days,hours)
  values (p_order,p_player,p_product,pl.sar,pl.days,v_hours);
  return json_build_object(
    'order_id',p_order,
    'product',pl.product,
    'sar',pl.sar,
    'days',pl.days,
    'hours',v_hours
  );
end $$;

-- استدعها فقط بعد أن يتأكد الخادم من مزود الدفع. تكرارها لا يمدد الاشتراك مرتين.
create or replace function public.vip_confirm(p_order text, p_paid_sar numeric, p_currency text) returns timestamptz
language plpgsql security definer set search_path = '' as $$
declare
  o public.vip_orders;
  till timestamptz;
  v_hours int;
begin
  select * into o from public.vip_orders where order_id = p_order for update;
  if not found then raise exception 'unknown_order'; end if;
  if o.paid_at is not null then
    select expires_at into till from public.vip_members where player_id = o.player_id;
    return till;
  end if;
  if p_currency is distinct from 'SAR' or p_paid_sar is distinct from o.sar then
    raise exception 'amount_mismatch';
  end if;

  v_hours := coalesce(
    o.hours,
    case o.product
      when 'vip_week'  then 168
      when 'vip_month' then 24
      else o.days * 24
    end
  );

  update public.vip_orders set paid_at = now(), hours = v_hours where order_id = p_order;

  insert into public.vip_members as m(player_id,expires_at)
  values (o.player_id, now() + make_interval(hours => v_hours))
  on conflict (player_id) do update
    set expires_at = greatest(m.expires_at, now()) + make_interval(hours => v_hours)
  returning m.expires_at into till;
  return till;
end $$;

revoke all on function public.vip_status(uuid), public.vip_plan_list(), public.vip_names(),
  public.vip_new_order(text,uuid,text), public.vip_confirm(text,numeric,text) from public, anon, authenticated;
grant execute on function public.vip_status(uuid), public.vip_plan_list(), public.vip_names() to anon, authenticated;
grant execute on function public.vip_new_order(text,uuid,text), public.vip_confirm(text,numeric,text) to service_role;

-- ===== رقم فاتورة Paylink (يستخدمه خادم الدفع) =====
alter table public.vip_orders add column if not exists transaction_no text;
create unique index if not exists vip_orders_tx on public.vip_orders(transaction_no);
grant select, update on public.vip_orders to service_role;

-- VIP شكلي فقط: الموقع لا يمنح مفاتيح ولا إعادة محاولة. البنية باقية كما هي.
-- ===== المزايا اليومية: مرة واحدة لكل يوم بتوقيت الرياض =====
create table if not exists public.vip_daily(
  player_id uuid not null,
  day       date not null,
  kind      text not null check (kind in ('keys','retry')),
  primary key (player_id, day, kind)
);
alter table public.vip_daily enable row level security;
revoke all on public.vip_daily from anon, authenticated;

create or replace function public.vip_claim(p_player uuid, p_kind text) returns json
language plpgsql security definer set search_path = '' as $$
declare
  d date := (now() at time zone 'Asia/Riyadh')::date;
  n int := 0;
begin
  if exists (select 1 from public.vip_members m where m.player_id = p_player and m.expires_at > now()) then
    insert into public.vip_daily(player_id, day, kind) values (p_player, d, p_kind)
    on conflict do nothing;
    get diagnostics n = row_count;
  end if;
  return json_build_object('granted', n = 1, 'day', d);
end $$;
revoke all on function public.vip_claim(uuid,text) from public;
grant execute on function public.vip_claim(uuid,text) to anon, authenticated;

notify pgrst, 'reload schema';
