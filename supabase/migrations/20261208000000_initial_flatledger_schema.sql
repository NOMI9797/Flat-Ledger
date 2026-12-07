create extension if not exists pgcrypto;

do $$
begin
  create type public.split_type_enum as enum ('equal', 'custom');
exception
  when duplicate_object then null;
end $$;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null default '',
  email text not null default '',
  created_at timestamptz not null default now()
);

create table if not exists public.personal_expenses (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  amount numeric(12, 2) not null check (amount > 0),
  description text,
  category text,
  expense_date date not null default current_date,
  created_at timestamptz not null default now()
);

create table if not exists public.group_expenses (
  id uuid primary key default gen_random_uuid(),
  created_by uuid not null references public.profiles(id) on delete restrict,
  amount numeric(12, 2) not null check (amount > 0),
  description text,
  split_type public.split_type_enum not null default 'equal',
  expense_date date not null default current_date,
  created_at timestamptz not null default now()
);

create table if not exists public.expense_participants (
  id uuid primary key default gen_random_uuid(),
  expense_id uuid not null references public.group_expenses(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  share_amount numeric(12, 2) not null check (share_amount > 0),
  unique (expense_id, user_id)
);

create table if not exists public.collections (
  id uuid primary key default gen_random_uuid(),
  paid_by uuid not null references public.profiles(id) on delete restrict,
  paid_to uuid not null references public.profiles(id) on delete restrict,
  amount numeric(12, 2) not null check (amount > 0),
  description text,
  collection_date date not null default current_date,
  created_by uuid not null references public.profiles(id) on delete restrict,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  created_at timestamptz not null default now(),
  check (paid_by <> paid_to)
);

create index if not exists personal_expenses_user_date_idx
  on public.personal_expenses (user_id, expense_date desc, created_at desc);
create index if not exists group_expenses_date_idx
  on public.group_expenses (expense_date desc, created_at desc);
create index if not exists expense_participants_expense_idx
  on public.expense_participants (expense_id);
create index if not exists collections_date_idx
  on public.collections (collection_date desc, created_at desc);

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer set search_path = public
as $$
begin
  insert into public.profiles (id, full_name, email)
  values (
    new.id,
    coalesce(new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'name', ''),
    coalesce(new.email, '')
  )
  on conflict (id) do update
    set email = excluded.email;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute procedure public.handle_new_user();

insert into public.profiles (id, full_name, email)
select
  id,
  coalesce(raw_user_meta_data->>'full_name', raw_user_meta_data->>'name', ''),
  coalesce(email, '')
from auth.users
on conflict (id) do update
  set email = excluded.email;

create or replace function public.create_group_expense(
  p_amount numeric,
  p_description text,
  p_split_type text,
  p_expense_date date,
  p_participants jsonb
)
returns uuid
language plpgsql
security definer set search_path = public
as $$
declare
  expense_id uuid;
  shares_total numeric;
  participant_count integer;
begin
  if auth.uid() is null then raise exception 'Not authenticated'; end if;
  if p_amount <= 0 then raise exception 'Amount must be positive'; end if;
  if p_split_type not in ('equal', 'custom') then raise exception 'Invalid split type'; end if;
  if jsonb_typeof(p_participants) <> 'array' then raise exception 'Participants must be an array'; end if;

  select count(*), coalesce(sum((item->>'share_amount')::numeric), 0)
    into participant_count, shares_total
  from jsonb_array_elements(p_participants) item;

  if participant_count = 0 then raise exception 'At least one participant is required'; end if;
  if abs(shares_total - p_amount) > 0.01 then raise exception 'Participant shares must equal the total amount'; end if;

  insert into public.group_expenses (created_by, amount, description, split_type, expense_date)
  values (auth.uid(), round(p_amount, 2), nullif(p_description, ''), p_split_type::public.split_type_enum, p_expense_date)
  returning id into expense_id;

  insert into public.expense_participants (expense_id, user_id, share_amount)
  select expense_id, (item->>'user_id')::uuid, round((item->>'share_amount')::numeric, 2)
  from jsonb_array_elements(p_participants) item;

  return expense_id;
end;
$$;

create or replace function public.update_group_expense(
  p_expense_id uuid,
  p_amount numeric,
  p_description text,
  p_split_type text,
  p_expense_date date,
  p_participants jsonb
)
returns void
language plpgsql
security definer set search_path = public
as $$
declare
  shares_total numeric;
  participant_count integer;
begin
  if auth.uid() is null then raise exception 'Not authenticated'; end if;
  if not exists (select 1 from public.group_expenses where id = p_expense_id and created_by = auth.uid()) then
    raise exception 'Only the creator can update this expense';
  end if;
  if p_amount <= 0 then raise exception 'Amount must be positive'; end if;
  if p_split_type not in ('equal', 'custom') then raise exception 'Invalid split type'; end if;

  select count(*), coalesce(sum((item->>'share_amount')::numeric), 0)
    into participant_count, shares_total
  from jsonb_array_elements(p_participants) item;
  if participant_count = 0 then raise exception 'At least one participant is required'; end if;
  if abs(shares_total - p_amount) > 0.01 then raise exception 'Participant shares must equal the total amount'; end if;

  update public.group_expenses
  set amount = round(p_amount, 2), description = nullif(p_description, ''),
      split_type = p_split_type::public.split_type_enum, expense_date = p_expense_date
  where id = p_expense_id;

  delete from public.expense_participants where expense_id = p_expense_id;
  insert into public.expense_participants (expense_id, user_id, share_amount)
  select p_expense_id, (item->>'user_id')::uuid, round((item->>'share_amount')::numeric, 2)
  from jsonb_array_elements(p_participants) item;
end;
$$;

alter table public.profiles enable row level security;
alter table public.personal_expenses enable row level security;
alter table public.group_expenses enable row level security;
alter table public.expense_participants enable row level security;
alter table public.collections enable row level security;

drop policy if exists profiles_select_authenticated on public.profiles;
create policy profiles_select_authenticated on public.profiles
  for select to authenticated using (true);

drop policy if exists personal_select_own on public.personal_expenses;
create policy personal_select_own on public.personal_expenses
  for select to authenticated using (user_id = auth.uid());
drop policy if exists personal_insert_own on public.personal_expenses;
create policy personal_insert_own on public.personal_expenses
  for insert to authenticated with check (user_id = auth.uid());
drop policy if exists personal_update_own on public.personal_expenses;
create policy personal_update_own on public.personal_expenses
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists personal_delete_own on public.personal_expenses;
create policy personal_delete_own on public.personal_expenses
  for delete to authenticated using (user_id = auth.uid());

drop policy if exists group_select_authenticated on public.group_expenses;
create policy group_select_authenticated on public.group_expenses
  for select to authenticated using (true);
drop policy if exists group_insert_creator on public.group_expenses;
create policy group_insert_creator on public.group_expenses
  for insert to authenticated with check (created_by = auth.uid());
drop policy if exists group_update_creator on public.group_expenses;
create policy group_update_creator on public.group_expenses
  for update to authenticated using (created_by = auth.uid()) with check (created_by = auth.uid());
drop policy if exists group_delete_creator on public.group_expenses;
create policy group_delete_creator on public.group_expenses
  for delete to authenticated using (created_by = auth.uid());

drop policy if exists participants_select_authenticated on public.expense_participants;
create policy participants_select_authenticated on public.expense_participants
  for select to authenticated using (true);

drop policy if exists collections_select_involved on public.collections;
create policy collections_select_involved on public.collections
  for select to authenticated using (paid_by = auth.uid() or paid_to = auth.uid() or created_by = auth.uid());
drop policy if exists collections_insert_own on public.collections;
create policy collections_insert_own on public.collections
  for insert to authenticated with check (paid_by = auth.uid() and created_by = auth.uid());
drop policy if exists collections_update_recipient on public.collections;
create policy collections_update_recipient on public.collections
  for update to authenticated using (paid_to = auth.uid()) with check (paid_to = auth.uid());
drop policy if exists collections_delete_creator on public.collections;
create policy collections_delete_creator on public.collections
  for delete to authenticated using (created_by = auth.uid() and status <> 'approved');

grant usage on schema public to anon, authenticated;
grant select on public.profiles, public.group_expenses, public.expense_participants, public.collections to authenticated;
grant select, insert, update, delete on public.personal_expenses to authenticated;
grant delete on public.group_expenses to authenticated;
grant insert, update, delete on public.collections to authenticated;
grant execute on function public.create_group_expense(numeric, text, text, date, jsonb) to authenticated;
grant execute on function public.update_group_expense(uuid, numeric, text, text, date, jsonb) to authenticated;
