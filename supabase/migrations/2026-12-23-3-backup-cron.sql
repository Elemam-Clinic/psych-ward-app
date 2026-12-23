-- 3) تشغيل النسخة اليومية الساعة 3 الفجر بتوقيت القاهرة تقريبًا (01:00 UTC)
create extension if not exists pg_cron;
select cron.schedule('ward-daily-backup', '0 1 * * *', $$select backup.take('daily')$$);
select jobname, schedule, active from cron.job;
