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
