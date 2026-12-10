-- 공용 담당자 모드: 등록된 담당자는 모든 주문방을 보고, 주문을 추가하고, 마감할 수 있습니다.
-- 실행 후에도 방 생성자(owner)는 그대로 기록됩니다.
begin;

create or replace function public.cafe_manager_rooms()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_user uuid := cafe_private.require_manager();
begin
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc) from
    (select id,shop_name,created_at,closes_at,(closed_at is not null or now()>=closes_at) as closed
     from cafe_private.rooms order by created_at desc limit 15) x),'[]'::jsonb);
end $$;

create or replace function public.cafe_manager_room(p_room uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_user uuid := cafe_private.require_manager(); r cafe_private.rooms; all_orders jsonb;
  v_mine_id bytea := sha256(convert_to('manual:'||v_user::text,'UTF8'));
begin
  select * into r from cafe_private.rooms where id=p_room;
  if not found then raise exception '이 주문방을 열 수 없습니다.' using errcode='42501'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('name',display_name,'items',items,
    'revision',revision,'manual',is_manual,'mine',(participant_hash=v_mine_id),
    'updated_at',updated_at) order by updated_at,participant_hash),'[]'::jsonb)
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
  update cafe_private.rooms set closed_at=coalesce(closed_at,now()) where id=p_room;
  if not found then raise exception '주문방을 찾을 수 없습니다.' using errcode='42501'; end if;
end $$;

commit;
