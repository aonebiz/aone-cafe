-- 앱 안에서 담당자 추가: 이미 가입한 계정의 이메일을 담당자 목록에 등록합니다.
-- 호출자는 이미 등록된 담당자여야 합니다.
begin;

create or replace function public.cafe_add_manager(p_email text)
returns void language plpgsql security definer set search_path = '' as $$
declare v_id uuid;
begin
  perform cafe_private.require_manager();
  select id into v_id from auth.users where lower(email)=lower(btrim(p_email));
  if v_id is null then raise exception '먼저 가입한 계정의 이메일이어야 합니다.'; end if;
  insert into cafe_private.managers(user_id) values(v_id) on conflict do nothing;
end $$;

revoke execute on function public.cafe_add_manager(text) from public, anon, authenticated;
grant execute on function public.cafe_add_manager(text) to authenticated;

commit;
