begin;

create schema if not exists cafe_private;
revoke all on schema cafe_private from public, anon, authenticated;

create table if not exists cafe_private.managers (
  user_id uuid primary key references auth.users(id) on delete cascade
);
create table if not exists cafe_private.rooms (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references auth.users(id) on delete cascade,
  shop_id integer not null check (shop_id between 0 and 24),
  shop_name text not null check (char_length(shop_name) between 1 and 120),
  menu jsonb not null,
  options jsonb not null,
  created_at timestamptz not null default now(),
  closes_at timestamptz not null,
  closed_at timestamptz
);
create index if not exists cafe_rooms_owner_recent on cafe_private.rooms(owner, created_at desc);
create table if not exists cafe_private.orders (
  room_id uuid not null references cafe_private.rooms(id) on delete cascade,
  participant_hash bytea not null,
  display_name text not null check (char_length(display_name) between 1 and 40),
  items jsonb not null,
  is_manual boolean not null,
  revision integer not null default 1,
  updated_at timestamptz not null default now(),
  primary key (room_id, participant_hash)
);
alter table cafe_private.managers enable row level security;
alter table cafe_private.rooms enable row level security;
alter table cafe_private.orders enable row level security;

create or replace function cafe_private.check_items(p_items jsonb, p_menu boolean)
returns void language plpgsql set search_path = '' as $$
declare item jsonb; opt jsonb; count_limit int;
begin
  count_limit := case when p_menu then 30 else 60 end;
  if jsonb_typeof(p_items) is distinct from 'array' then raise exception '목록 형식이 올바르지 않습니다.'; end if;
  if jsonb_array_length(p_items)>count_limit or octet_length(p_items::text)>26000 then raise exception '등록 가능한 품목 수를 초과했습니다.'; end if;
  for item in select value from jsonb_array_elements(p_items) loop
    if jsonb_typeof(item) is distinct from 'object'
      or jsonb_typeof(item->'name') is distinct from 'string'
      or char_length(btrim(item->>'name')) not between 1 and 70
      or coalesce(item->>'category','') not in ('coffee','tea','juice','other')
    then raise exception '메뉴 항목이 올바르지 않습니다.'; end if;
    if p_menu then
      if item->>'category'='other' then raise exception '기타 메뉴는 주문에서 직접 입력하세요.'; end if;
      continue;
    end if;
    if jsonb_typeof(item->'qty') is distinct from 'number'
      or coalesce(item->>'qty','') !~ '^[1-9][0-9]{0,3}$'
      or jsonb_typeof(item->'options') is distinct from 'array'
    then raise exception '수량이나 옵션이 올바르지 않습니다.'; end if;
    if jsonb_array_length(item->'options')>6 then raise exception '옵션은 6개까지 가능합니다.'; end if;
    for opt in select value from jsonb_array_elements(item->'options') loop
      if jsonb_typeof(opt) is distinct from 'string' or char_length(btrim(opt #>> '{}')) not between 1 and 70
      then raise exception '옵션이 올바르지 않습니다.'; end if;
    end loop;
  end loop;
end $$;

create or replace function cafe_private.require_manager()
returns uuid language plpgsql stable set search_path = '' as $$
declare v_user uuid := auth.uid();
begin
  if v_user is null or not exists(select 1 from cafe_private.managers where user_id=v_user) then
    raise exception '등록된 담당자 계정으로 로그인하세요.' using errcode='42501';
  end if;
  return v_user;
end $$;

create or replace function public.cafe_create_room(p_shop_id integer, p_shop_name text, p_menu jsonb, p_options jsonb, p_minutes integer)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v_user uuid := cafe_private.require_manager(); v_id uuid;
begin
  if p_minutes is null or p_minutes not between 5 and 1440 then raise exception '마감 시간은 5분부터 24시간까지 설정할 수 있습니다.'; end if;
  perform cafe_private.check_items(p_menu,true);
  if jsonb_typeof(p_options) is distinct from 'object' or octet_length(p_options::text)>1000 then raise exception '매장 옵션이 올바르지 않습니다.'; end if;
  insert into cafe_private.rooms(owner,shop_id,shop_name,menu,options,closes_at)
    values(v_user,p_shop_id,btrim(p_shop_name),p_menu,p_options,now()+make_interval(mins=>p_minutes))
    returning id into v_id;
  return v_id;
end $$;

create or replace function public.cafe_room(p_room uuid, p_participant uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r cafe_private.rooms; own_order jsonb;
begin
  select * into r from cafe_private.rooms where id=p_room;
  if not found then raise exception '주문방을 찾을 수 없습니다.'; end if;
  select jsonb_build_object('name',display_name,'items',items,'revision',revision) into own_order
    from cafe_private.orders where room_id=p_room and not is_manual
      and participant_hash=sha256(convert_to(p_participant::text,'UTF8'));
  return jsonb_build_object('id',r.id,'shop_id',r.shop_id,'shop_name',r.shop_name,'menu',r.menu,
    'options',r.options,'closes_at',r.closes_at,'closed',r.closed_at is not null or now()>=r.closes_at,
    'own_order',own_order);
end $$;

create or replace function public.cafe_manager_rooms()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_user uuid := cafe_private.require_manager();
begin
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc) from
    (select id,shop_name,created_at,closes_at,(closed_at is not null or now()>=closes_at) as closed
     from cafe_private.rooms where owner=v_user order by created_at desc limit 15) x),'[]'::jsonb);
end $$;

create or replace function public.cafe_manager_room(p_room uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_user uuid := cafe_private.require_manager(); r cafe_private.rooms; all_orders jsonb;
begin
  select * into r from cafe_private.rooms where id=p_room and owner=v_user;
  if not found then raise exception '이 주문방을 열 수 없습니다.' using errcode='42501'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('name',display_name,'items',items,
    'revision',revision,'manual',is_manual,'updated_at',updated_at) order by updated_at,participant_hash),'[]'::jsonb)
    into all_orders from cafe_private.orders where room_id=p_room;
  return public.cafe_room(p_room,null) || jsonb_build_object('orders',all_orders);
end $$;

create or replace function public.cafe_save_order(p_room uuid,p_participant uuid,p_name text,
  p_items jsonb,p_revision integer,p_manual boolean)
returns integer language plpgsql security definer set search_path = '' as $$
declare r cafe_private.rooms; v_id bytea; v_version int; v_manual boolean := coalesce(p_manual,false); v_user uuid;
begin
  if p_revision is null or p_revision<0 then raise exception '주문 버전이 올바르지 않습니다.'; end if;
  if v_manual then
    v_user := cafe_private.require_manager();
    v_id := sha256(convert_to('manual:'||v_user::text,'UTF8'));
  else
    if p_participant is null then raise exception '주문 확인 값이 없습니다.'; end if;
    v_id := sha256(convert_to(p_participant::text,'UTF8'));
  end if;
  perform cafe_private.check_items(p_items,false);
  if p_name is null or char_length(btrim(p_name)) not between 1 and 40 then raise exception '이름을 40자 이내로 입력하세요.'; end if;
  select * into r from cafe_private.rooms where id=p_room for update;
  if not found then raise exception '주문방을 찾을 수 없습니다.'; end if;
  if v_manual and r.owner<>v_user then raise exception '담당자 권한이 없습니다.' using errcode='42501'; end if;
  if r.closed_at is not null or clock_timestamp()>=r.closes_at then raise exception '마감된 주문방입니다.'; end if;
  select revision into v_version from cafe_private.orders where room_id=p_room and participant_hash=v_id;
  if coalesce(v_version,0)<>p_revision then
    raise exception '다른 화면에서 주문이 변경됐습니다. 새로고침 후 다시 확인하세요.' using errcode='40001';
  end if;
  if v_version is null then
    if jsonb_array_length(p_items)=0 then raise exception '주문할 메뉴를 선택하세요.'; end if;
    if (select count(*) from cafe_private.orders where room_id=p_room)>=500 then raise exception '이 주문방의 참여 한도에 도달했습니다.'; end if;
    insert into cafe_private.orders(room_id,participant_hash,display_name,items,is_manual)
      values(p_room,v_id,btrim(p_name),p_items,v_manual) returning revision into v_version;
  else
    update cafe_private.orders set display_name=btrim(p_name),items=p_items,revision=revision+1,updated_at=now()
      where room_id=p_room and participant_hash=v_id returning revision into v_version;
  end if;
  return v_version;
end $$;

create or replace function public.cafe_close_room(p_room uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare v_user uuid := cafe_private.require_manager();
begin
  update cafe_private.rooms set closed_at=coalesce(closed_at,now()) where id=p_room and owner=v_user;
  if not found then raise exception '담당자 권한이 없습니다.' using errcode='42501'; end if;
end $$;

revoke execute on function public.cafe_create_room(integer,text,jsonb,jsonb,integer) from public,anon,authenticated;
revoke execute on function public.cafe_room(uuid,uuid) from public,anon,authenticated;
revoke execute on function public.cafe_manager_rooms() from public,anon,authenticated;
revoke execute on function public.cafe_manager_room(uuid) from public,anon,authenticated;
revoke execute on function public.cafe_save_order(uuid,uuid,text,jsonb,integer,boolean) from public,anon,authenticated;
revoke execute on function public.cafe_close_room(uuid) from public,anon,authenticated;
grant execute on function public.cafe_room(uuid,uuid), public.cafe_save_order(uuid,uuid,text,jsonb,integer,boolean) to anon,authenticated;
grant execute on function public.cafe_create_room(integer,text,jsonb,jsonb,integer),
  public.cafe_manager_rooms(), public.cafe_manager_room(uuid), public.cafe_close_room(uuid) to authenticated;

commit;
