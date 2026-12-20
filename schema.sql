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
