-- 마감 후 10분이 지난 주문방과 그 주문 내역을 1분마다 삭제합니다. 삭제 후 복구할 수 없습니다.
-- 먼저 Supabase 대시보드 Database > Extensions에서 pg_cron을 켜 주세요.
-- 기준: 수동 마감 시각(closed_at), 없으면 자동 마감 시각(closes_at)

select cron.unschedule('cafe-purge-closed-rooms')
  where exists (select 1 from cron.job where jobname = 'cafe-purge-closed-rooms');

select cron.schedule(
  'cafe-purge-closed-rooms',
  '* * * * *',
  $$ delete from cafe_private.rooms
     where coalesce(closed_at, closes_at) < now() - interval '10 minutes' $$
);
