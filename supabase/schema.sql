-- Дефицит на двоих: схема Supabase.
-- Запускается один раз в SQL Editor. Безопасно запускать повторно.

-- Кто допущен к данным. Адреса сюда добавляются вручную (см. README),
-- в репозиторий они не попадают.
create table if not exists public.members (
  email  text primary key,
  person text not null check (person in ('he', 'she'))
);
alter table public.members enable row level security;

create or replace function public.is_member()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.members
    where lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))
  );
$$;

create or replace function public.my_person()
returns text language sql stable security definer set search_path = public as $$
  select person from public.members
  where lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))
  limit 1;
$$;

revoke all on function public.is_member() from public, anon;
revoke all on function public.my_person() from public, anon;
grant execute on function public.is_member() to authenticated;
grant execute on function public.my_person() to authenticated;

drop policy if exists "members see members" on public.members;
create policy "members see members" on public.members
  for select to authenticated using (public.is_member());

-- Все данные приложения: профили, продукты, дневник, вода, вес, «подбодрить».
-- coll — коллекция (profiles, products, log, days, weights, cheers), id — ключ записи.
create table if not exists public.docs (
  coll       text not null check (coll in ('profiles','products','log','days','weights','cheers')),
  id         text not null check (length(id) between 1 and 200),
  data       jsonb not null default '{}'::jsonb check (jsonb_typeof(data) = 'object'),
  updated_at timestamptz not null default now(),
  primary key (coll, id)
);
create index if not exists docs_coll_date on public.docs (coll, (data ->> 'date'));
alter table public.docs enable row level security;

drop policy if exists "members read"   on public.docs;
drop policy if exists "members insert" on public.docs;
drop policy if exists "members update" on public.docs;
drop policy if exists "members delete" on public.docs;
create policy "members read"   on public.docs for select to authenticated using (public.is_member());
create policy "members insert" on public.docs for insert to authenticated with check (public.is_member());
create policy "members update" on public.docs for update to authenticated using (public.is_member()) with check (public.is_member());
create policy "members delete" on public.docs for delete to authenticated using (public.is_member());

revoke all on public.docs, public.members from anon;
grant select, insert, update, delete on public.docs to authenticated;
grant select on public.members to authenticated;

-- Живая синхронизация между телефонами.
alter table public.docs replica identity full;
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'docs'
  ) then
    alter publication supabase_realtime add table public.docs;
  end if;
end $$;
