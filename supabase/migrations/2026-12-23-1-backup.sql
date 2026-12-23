-- 1) نسخة احتياطية داخلية يومية (جوه نفس قاعدة البيانات، مش بديل عن نسخة بره)
create schema if not exists backup;
revoke all on schema backup from public, anon, authenticated;
create table if not exists backup.snapshots (
  id bigserial primary key,
  at timestamptz not null default now(),
  kind text not null default 'daily',
  counts jsonb not null,
  data jsonb not null
);
revoke all on all tables in schema backup from public, anon, authenticated;
alter table backup.snapshots enable row level security;

create or replace function backup.take(p_kind text default 'daily') returns bigint
language plpgsql security definer set search_path = public, backup as $$
declare d jsonb; r bigint;
begin
  select jsonb_build_object(
    'profiles', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.profiles x),
    'cases',    (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.cases x),
    'notes',    (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.notes x),
    'nursing',  (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.nursing x),
    'roster',   (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.roster x),
    'drugs',    (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.drugs x)) into d;
  insert into backup.snapshots (kind, counts, data)
  values (p_kind, (select jsonb_object_agg(k, jsonb_array_length(v)) from jsonb_each(d) e(k, v)), d)
  returning id into r;
  delete from backup.snapshots where kind = 'daily' and at < now() - interval '14 days';
  return r;
end $$;
revoke all on function backup.take(text) from public, anon, authenticated;

select backup.take('before-2026-12-23');
select id, at, kind, counts from backup.snapshots order by id desc limit 3;
