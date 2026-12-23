-- Psychiatry Ward app · database setup
-- Paste all of this into Supabase → SQL Editor → New query → Run. Safe to run once on a new project.

create table if not exists public.profiles (
  id uuid primary key references auth.users on delete cascade,
  name text not null,
  phone text not null unique,
  role text not null default 'resident' check (role in ('resident','staff')),
  title text default '',
  status text not null default 'pending' check (status in ('pending','active','rejected','inactive')),
  is_admin boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.cases (
  id text primary key,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

create table if not exists public.notes (
  case_id text not null references public.cases(id) on delete cascade,
  date text not null,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(),
  primary key (case_id, date)
);

create table if not exists public.drugs (
  id text primary key,
  data jsonb not null default '{}'::jsonb
);

-- who is an approved member / admin
create or replace function public.is_active() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and status = 'active')
$$;
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and status = 'active' and is_admin)
$$;

-- a join request creates a pending profile; the very first person becomes the active admin
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare first boolean;
begin
  if coalesce(new.raw_user_meta_data->>'app','') <> 'ward' then return new; end if;
  select not exists (select 1 from profiles where is_admin) into first;
  insert into profiles (id, name, phone, role, title, status, is_admin)
  values (
    new.id,
    coalesce(new.raw_user_meta_data->>'name', 'Doctor'),
    coalesce(new.raw_user_meta_data->>'phone', new.id::text),
    case when new.raw_user_meta_data->>'role' = 'staff' then 'staff' else 'resident' end,
    coalesce(new.raw_user_meta_data->>'title', ''),
    case when first then 'active' else 'pending' end,
    first
  );
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- members cannot promote themselves
create or replace function public.guard_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    if new.status is distinct from old.status or new.is_admin is distinct from old.is_admin or new.role is distinct from old.role then
      raise exception 'Only the admin can change status, role or admin rights';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists guard_profile on public.profiles;
create trigger guard_profile before update on public.profiles
  for each row execute function public.guard_profile();

-- shallow-merge helpers (top-level keys), run with the caller's rights
create or replace function public.merge_case(p_id text, p_patch jsonb) returns void
language sql security invoker as $$
  update cases set data = data || p_patch, updated_at = now() where id = p_id
$$;
create or replace function public.merge_note(p_case text, p_date text, p_patch jsonb) returns void
language sql security invoker as $$
  update notes set data = data || p_patch, updated_at = now() where case_id = p_case and date = p_date
$$;

-- row-level security: nothing is visible until the admin approves you
alter table public.profiles enable row level security;
alter table public.cases enable row level security;
alter table public.notes enable row level security;
alter table public.drugs enable row level security;

drop policy if exists p_sel on public.profiles;
drop policy if exists p_upd on public.profiles;
drop policy if exists p_del on public.profiles;
create policy p_sel on public.profiles for select using (id = auth.uid() or public.is_active());
create policy p_upd on public.profiles for update using (id = auth.uid() or public.is_admin());
create policy p_del on public.profiles for delete using (public.is_admin());

drop policy if exists c_sel on public.cases;
drop policy if exists c_ins on public.cases;
drop policy if exists c_upd on public.cases;
drop policy if exists c_del on public.cases;
create policy c_sel on public.cases for select using (public.is_active());
create policy c_ins on public.cases for insert with check (public.is_active());
create policy c_upd on public.cases for update using (public.is_active());
create policy c_del on public.cases for delete using (public.is_admin());

drop policy if exists n_sel on public.notes;
drop policy if exists n_ins on public.notes;
drop policy if exists n_upd on public.notes;
drop policy if exists n_del on public.notes;
create policy n_sel on public.notes for select using (public.is_active());
create policy n_ins on public.notes for insert with check (public.is_active());
create policy n_upd on public.notes for update using (public.is_active());
create policy n_del on public.notes for delete using (public.is_admin());

drop policy if exists d_sel on public.drugs;
drop policy if exists d_all on public.drugs;
create policy d_sel on public.drugs for select using (public.is_active());
create policy d_all on public.drugs for all using (public.is_admin()) with check (public.is_admin());

-- on-call rota (النبطشيات): everyone approved reads; admin and staff edit
create table if not exists public.roster (
  date text primary key,
  ids jsonb not null default '[]'::jsonb,
  note text default '',
  updated_at timestamptz not null default now()
);
create or replace function public.can_roster() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and status = 'active' and (is_admin or role = 'staff'))
$$;
alter table public.roster enable row level security;
drop policy if exists r_sel on public.roster;
drop policy if exists r_all on public.roster;
create policy r_sel on public.roster for select using (public.is_active());
create policy r_all on public.roster for all using (public.can_roster()) with check (public.can_roster());

-- ===== Nursing interface =====
-- 1) nurse role
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('resident','staff','nurse'));

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare first boolean;
begin
  if coalesce(new.raw_user_meta_data->>'app','') <> 'ward' then return new; end if;
  select not exists (select 1 from profiles where is_admin) into first;
  insert into profiles (id, name, phone, role, title, status, is_admin)
  values (
    new.id,
    coalesce(new.raw_user_meta_data->>'name', 'Doctor'),
    coalesce(new.raw_user_meta_data->>'phone', new.id::text),
    case new.raw_user_meta_data->>'role' when 'staff' then 'staff' when 'nurse' then 'nurse' else 'resident' end,
    coalesce(new.raw_user_meta_data->>'title', ''),
    case when first then 'active' else 'pending' end,
    first
  );
  return new;
end $$;

-- 2) doctors = approved members who are not nurses (the admin always counts)
create or replace function public.is_doctor() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and status = 'active' and (is_admin or role <> 'nurse'))
$$;

-- nurses can read cases but only doctors can create or change cases and doctors' notes
drop policy if exists c_ins on public.cases;
drop policy if exists c_upd on public.cases;
create policy c_ins on public.cases for insert with check (public.is_doctor());
create policy c_upd on public.cases for update using (public.is_doctor());
drop policy if exists n_ins on public.notes;
drop policy if exists n_upd on public.notes;
create policy n_ins on public.notes for insert with check (public.is_doctor());
create policy n_upd on public.notes for update using (public.is_doctor());

-- 3) nursing records: one row per patient per day (medication round, shift notes, PRN, nurse scores)
create table if not exists public.nursing (
  case_id text not null references public.cases(id) on delete cascade,
  date text not null,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(),
  primary key (case_id, date)
);
create or replace function public.merge_nursing(p_case text, p_date text, p_patch jsonb) returns void
language sql security invoker as $$
  insert into nursing (case_id, date, data) values (p_case, p_date, p_patch)
  on conflict (case_id, date) do update set data = nursing.data || excluded.data, updated_at = now()
$$;
alter table public.nursing enable row level security;
drop policy if exists nu_sel on public.nursing;
drop policy if exists nu_ins on public.nursing;
drop policy if exists nu_upd on public.nursing;
drop policy if exists nu_del on public.nursing;
create policy nu_sel on public.nursing for select using (public.is_active());
create policy nu_ins on public.nursing for insert with check (public.is_active());
create policy nu_upd on public.nursing for update using (public.is_active());
create policy nu_del on public.nursing for delete using (public.is_admin());

-- ===== Backup, safe multi-doctor saving, version history, nurse access =====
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
-- 2) حفظ آمن لأكتر من دكتور + سجل تعديلات + صلاحيات التمريض. آمن لو اتشغّل أكتر من مرة.

-- history: the previous version of anything that is changed or deleted
create table if not exists public.history (
  id bigserial primary key,
  at timestamptz not null default now(),
  by uuid,
  tbl text not null,
  row_key text not null,
  op text not null,
  old jsonb not null
);
create index if not exists history_row on public.history (tbl, row_key, id desc);
alter table public.history enable row level security;
revoke all on public.history from anon, authenticated;
grant select on public.history to authenticated;
drop policy if exists h_sel on public.history;
create policy h_sel on public.history for select using (public.is_doctor());

create or replace function public.log_history() returns trigger
language plpgsql security definer set search_path = public as $$
declare k text; o jsonb;
begin
  k := case tg_table_name when 'cases' then to_jsonb(old)->>'id' else (to_jsonb(old)->>'case_id') || '|' || (to_jsonb(old)->>'date') end;
  if tg_op = 'DELETE' then
    o := old.data;
  else
    if new.data is not distinct from old.data then return new; end if;
    if tg_table_name = 'cases' then   -- only the fields that changed
      select coalesce(jsonb_object_agg(e.key, e.value), '{}') into o
        from jsonb_each(old.data) e where new.data->e.key is distinct from e.value;
    else o := old.data; end if;
  end if;
  insert into history (by, tbl, row_key, op, old) values (auth.uid(), tg_table_name, k, tg_op, o);
  return coalesce(new, old);
end $$;
drop trigger if exists log_history on public.cases;
create trigger log_history after update or delete on public.cases for each row execute function public.log_history();
drop trigger if exists log_history on public.notes;
create trigger log_history after update or delete on public.notes for each row execute function public.log_history();
drop trigger if exists log_history on public.nursing;
create trigger log_history after update or delete on public.nursing for each row execute function public.log_history();

-- merge one list by item id: add (once), patch (only the changed keys), del
create or replace function public.merge_items(p_cur jsonb, p_ops jsonb) returns jsonb
language plpgsql immutable set search_path = public as $$
declare r jsonb := '[]'; e jsonb; p jsonb; cur jsonb := case when jsonb_typeof(p_cur) = 'array' then p_cur else '[]' end;
begin
  for e in select x from jsonb_array_elements(cur) with ordinality t(x, n) order by n loop
    if e->>'id' is not null and coalesce(p_ops->'del', '[]') ? (e->>'id') then continue; end if;
    select x into p from jsonb_array_elements(coalesce(p_ops->'patch', '[]')) x where x->>'id' = e->>'id' limit 1;
    r := r || jsonb_build_array(case when p is null then e else e || p end);
  end loop;
  for e in select x from jsonb_array_elements(coalesce(p_ops->'add', '[]')) with ordinality t(x, n) order by n loop
    if not exists (select 1 from jsonb_array_elements(r) x where x->>'id' = e->>'id') then r := r || jsonb_build_array(e); end if;
  end loop;
  return r;
end $$;

-- ops = { create:{…}, set:{…}, was:{…}, items:{meds:{add,patch:[{id,…,_was:{…}}],del},…}, sub:{hist:{set,was}, risk:{set,at,by}} }
-- "was" = the value the doctor saw; if someone changed that field meanwhile nothing is overwritten and it comes back as a conflict.
create or replace function public.js_same(a jsonb, b jsonb) returns boolean language sql immutable as $$
  select coalesce(nullif(a, 'null'), '""') = coalesce(nullif(b, 'null'), '""')
$$;

create or replace function public.apply_case(p_id text, p_ops jsonb) returns jsonb
language plpgsql security invoker set search_path = public as $$
declare cur jsonb; k text; v jsonb; s jsonb := coalesce(p_ops->'set', '{}'); w jsonb := coalesce(p_ops->'was', '{}');
  items jsonb := coalesce(p_ops->'items', '{}'); sv jsonb; conf jsonb := '[]'; o jsonb; f text; x jsonb; e jsonb; it jsonb; keep jsonb; bad jsonb := '[]'; at text; hit boolean;
begin
  if p_ops ? 'create' then
    insert into cases (id, data) values (p_id, p_ops->'create') on conflict (id) do nothing;
    return jsonb_build_object('conflicts', conf);
  end if;
  select data into cur from cases where id = p_id for update;
  if not found then raise exception 'This case was deleted or is not available'; end if;

  -- an older change that syncs late must not replace a newer status, summary or last note
  if s ? 'statusAt' and coalesce(cur->>'statusAt', '') > (s->>'statusAt') then s := s - 'status' - 'statusAt' - 'dischargedOn'; end if;
  if s ? 'summaryAt' and not w ? 'summary' and coalesce(cur->>'summaryAt', '') > (s->>'summaryAt') then s := s - 'summary' - 'summaryAt' - 'summaryBy'; end if;
  if w ? 'summary' and not js_same(cur->'summary', w->'summary') and not js_same(cur->'summary', s->'summary') then s := s - 'summaryAt' - 'summaryBy'; end if;
  if s ? 'lastNote' and (coalesce(cur->'lastNote'->>'date', '') || coalesce(cur->'lastNote'->>'at', '')) > (coalesce(s->'lastNote'->>'date', '') || coalesce(s->'lastNote'->>'at', '')) then s := s - 'lastNote'; end if;
  if s ? 'updatedAt' and coalesce(cur->>'updatedAt', '') > (s->>'updatedAt') then s := s - 'updatedAt'; end if;

  for k, v in select key, value from jsonb_each(s) loop
    if w ? k and not js_same(cur->k, w->k) and not js_same(cur->k, v) then
      conf := conf || jsonb_build_array(jsonb_build_object('f', k, 'theirs', cur->k, 'mine', v));
    else cur := jsonb_set(cur, array[k], v, true); end if;
  end loop;

  -- items (drugs, consults…): a patch whose fields were changed by someone else is held back as a whole, with its log line
  for k, o in select key, value from jsonb_each(items) loop
    keep := '[]';
    for e in select y from jsonb_array_elements(coalesce(o->'patch', '[]')) y loop
      hit := false; it := null;
      select y into it from jsonb_array_elements(case when jsonb_typeof(cur->k) = 'array' then cur->k else '[]' end) y where y->>'id' = e->>'id' limit 1;
      if it is not null then
        for f, x in select key, value from jsonb_each(coalesce(e->'_was', '{}')) loop
          if not js_same(it->f, x) and not js_same(it->f, e->f) then hit := true; end if;
        end loop;
      end if;
      if hit then
        bad := bad || jsonb_build_array(e->>'id');
        conf := conf || jsonb_build_array(jsonb_build_object('i', k, 'id', e->>'id', 'theirs', it, 'mine', e - '_was',
          'log', (select coalesce(jsonb_agg(l), '[]') from jsonb_array_elements(coalesce(items->'medLog'->'add', '[]')) l where l->>'m' = e->>'id')));
      else keep := keep || jsonb_build_array(e - '_was'); end if;
    end loop;
    items := jsonb_set(items, array[k, 'patch'], keep, true);
  end loop;
  if jsonb_array_length(bad) > 0 and items ? 'medLog' then
    items := jsonb_set(items, '{medLog,add}', (select coalesce(jsonb_agg(l), '[]') from jsonb_array_elements(coalesce(items->'medLog'->'add', '[]')) l where not bad ? coalesce(l->>'m', '')));
  end if;
  for k, v in select key, value from jsonb_each(items) loop
    cur := jsonb_set(cur, array[k], merge_items(cur->k, v), true);
  end loop;

  for k, o in select key, value from jsonb_each(coalesce(p_ops->'sub', '{}')) loop
    sv := case when jsonb_typeof(cur->k) = 'object' then cur->k else '{}' end;
    at := o->>'at';
    for f, x in select key, value from jsonb_each(coalesce(o->'set', '{}')) loop
      if k = 'risk' then   -- each risk keeps when and by whom it was assessed; the newest assessment wins
        if coalesce(sv->>(f || 'At'), '') > coalesce(at, '') then continue; end if;
        sv := sv || jsonb_build_object(f, x, f || 'At', o->'at', f || 'By', o->'by');
      elsif coalesce(o->'was', '{}') ? f and not js_same(sv->f, o->'was'->f) and not js_same(sv->f, x) then
        conf := conf || jsonb_build_array(jsonb_build_object('s', k, 'f', f, 'theirs', sv->f, 'mine', x));
      else sv := jsonb_set(sv, array[f], x, true); end if;
    end loop;
    cur := jsonb_set(cur, array[k], sv, true);
  end loop;

  update cases set data = cur, updated_at = now() where id = p_id;
  return jsonb_build_object('conflicts', conf);
end $$;

-- one note per doctor per day (key = date~doctor). p_was = updatedAt of the version the doctor opened (null = new note)
create or replace function public.apply_note(p_case text, p_key text, p_note jsonb, p_was text) returns jsonb
language plpgsql security invoker set search_path = public as $$
declare cur jsonb;
begin
  insert into notes (case_id, date, data) values (p_case, p_key, p_note) on conflict (case_id, date) do nothing;
  if found then return jsonb_build_object('conflicts', '[]'::jsonb); end if;
  select data into cur from notes where case_id = p_case and date = p_key for update;
  if cur->>'updatedAt' is not distinct from p_note->>'updatedAt' then return jsonb_build_object('conflicts', '[]'::jsonb); end if;
  if cur->>'updatedAt' is distinct from p_was then
    return jsonb_build_object('conflicts', jsonb_build_array(jsonb_build_object('f', 'note', 'theirs', cur, 'mine', p_note)));
  end if;
  update notes set data = p_note || jsonb_build_object('comments', coalesce(cur->'comments', '[]')), updated_at = now() where case_id = p_case and date = p_key;
  return jsonb_build_object('conflicts', '[]'::jsonb);
end $$;

create or replace function public.add_comment(p_case text, p_key text, p_comment jsonb) returns void
language plpgsql security invoker set search_path = public as $$
begin
  update notes set data = jsonb_set(data, '{comments}', merge_items(data->'comments', jsonb_build_object('add', jsonb_build_array(p_comment))), true), updated_at = now()
   where case_id = p_case and date = p_key;
  if not found then raise exception 'This note is not available'; end if;
end $$;

-- nurses: no diagnosis, history, summary or doctors' notes, enforced in the database
create or replace function public.nurse_cases() returns table (id text, data jsonb)
language sql stable security definer set search_path = public as $$
  select c.id, (select coalesce(jsonb_object_agg(e.key, e.value), '{}') from jsonb_each(c.data) e
      where e.key in ('name','fileNo','bed','unit','age','sex','status','admitted','allergies','meds','residentId','risk'))
    || jsonb_build_object('wd', (coalesce(c.data->>'dx','') ~* 'depend|withdraw|alcohol|opioid|heroin|tramadol|substance|use disorder' or coalesce(c.data->>'unit','') ~* 'addiction'))
  from cases c where public.is_active() and coalesce(c.data->>'status','') <> 'discharged'
$$;
revoke all on function public.nurse_cases() from public, anon;
grant execute on function public.nurse_cases() to authenticated;
drop policy if exists c_sel on public.cases;
create policy c_sel on public.cases for select using (public.is_doctor());
drop policy if exists n_sel on public.notes;
create policy n_sel on public.notes for select using (public.is_doctor());

revoke all on function public.apply_case(text, jsonb), public.apply_note(text, text, jsonb, text), public.add_comment(text, text, jsonb) from public, anon;
grant execute on function public.apply_case(text, jsonb), public.apply_note(text, text, jsonb, text), public.add_comment(text, text, jsonb) to authenticated;
revoke all on function public.log_history() from public, anon, authenticated;

-- admin sees whether the daily snapshot is running
create or replace function public.backup_status() returns jsonb
language sql stable security definer set search_path = public, backup as $$
  select case when public.is_admin() then (select jsonb_build_object('at', max(at), 'n', count(*)) from backup.snapshots) end
$$;
revoke all on function public.backup_status() from public, anon;
grant execute on function public.backup_status() to authenticated;
-- 3) تشغيل النسخة اليومية الساعة 3 الفجر بتوقيت القاهرة تقريبًا (01:00 UTC)
create extension if not exists pg_cron;
select cron.schedule('ward-daily-backup', '0 1 * * *', $$select backup.take('daily')$$);
select jobname, schedule, active from cron.job;
