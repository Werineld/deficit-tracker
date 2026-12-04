-- Дефицит: схема Supabase, версия 2.
-- Регистрироваться может кто угодно. У каждого свои профиль, продукты, дневник и вес.
-- Друзья видят друг друга только по подписке: запрос → подтверждение.
-- Запуск: Supabase → SQL Editor → вставить setup.sql → Run. Безопасно запускать повторно.

-- 0. Переход с версии 1 (общая таблица на двоих).
-- Старые записи уезжают в docs_legacy, и каждый забирает свои при первом входе (см. init_me).
create table if not exists public.members (
  email  text primary key,
  person text not null check (person in ('he', 'she'))
);
alter table public.members enable row level security;
drop policy if exists "members see members" on public.members;

do $$
begin
  if to_regclass('public.docs') is not null and not exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'docs' and column_name = 'owner'
  ) then
    drop policy if exists "members read"   on public.docs;
    drop policy if exists "members insert" on public.docs;
    drop policy if exists "members update" on public.docs;
    drop policy if exists "members delete" on public.docs;
    if exists (select 1 from pg_publication_tables
               where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'docs') then
      alter publication supabase_realtime drop table public.docs;
    end if;
    alter table public.docs rename to docs_legacy;
    alter index if exists public.docs_pkey rename to docs_legacy_pkey;
    alter index if exists public.docs_coll_date rename to docs_legacy_coll_date;
  end if;
  if to_regclass('public.docs_legacy') is not null then
    execute 'revoke all on public.docs_legacy from anon, authenticated';
  end if;
end $$;
drop function if exists public.is_member();
drop function if exists public.my_person();

-- 1. Таблицы
-- Все данные приложения. owner — чья запись, coll — коллекция, id — ключ внутри коллекции.
create table if not exists public.docs (
  owner      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  coll       text not null check (coll in ('profiles','products','log','days','weights','cheers')),
  id         text not null check (length(id) between 1 and 200),
  data       jsonb not null default '{}'::jsonb
             check (jsonb_typeof(data) = 'object' and octet_length(data::text) < 20000),
  updated_at timestamptz not null default now(),
  primary key (owner, coll, id)
);
create index if not exists docs_coll_date on public.docs (coll, (data ->> 'date'));
alter table public.docs enable row level security;

-- Подписки. Запрос идёт на почту: так можно позвать человека ещё до его регистрации,
-- и никто не узнает, есть ли такой адрес в базе. followee заполняется, когда запрос приняли.
create table if not exists public.follows (
  follower   uuid not null default auth.uid() references auth.users (id) on delete cascade,
  email      text not null check (email = lower(email) and length(email) between 3 and 320),
  followee   uuid references auth.users (id) on delete cascade,
  status     text not null default 'pending' check (status in ('pending', 'accepted')),
  created_at timestamptz not null default now(),
  primary key (follower, email)
);
create index if not exists follows_email on public.follows (email);
create index if not exists follows_followee on public.follows (followee);
alter table public.follows enable row level security;

-- Общий справочник продуктов. Каждый новый пользователь получает свою копию.
create table if not exists public.catalog (
  id   text primary key,
  data jsonb not null
);
alter table public.catalog enable row level security;

-- 2. Правила доступа
create or replace function public.my_email()
returns text language sql stable as $$
  select lower(coalesce(auth.jwt() ->> 'email', ''));
$$;

-- Может ли текущий пользователь видеть данные target: это он сам или принятая подписка.
create or replace function public.can_view(target uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select target = auth.uid() or exists (
    select 1 from public.follows f
    where f.follower = auth.uid() and f.followee = target and f.status = 'accepted'
  );
$$;

-- Записи пишутся только от своего имени и в правильной форме.
create or replace function public.doc_ok(c text, i text, d jsonb)
returns boolean language sql stable security definer set search_path = public as $$
  select case c
    when 'profiles' then i = auth.uid()::text
    when 'log'      then d ->> 'who' = auth.uid()::text
    when 'days'     then d ->> 'who' = auth.uid()::text and i = auth.uid()::text || '_' || (d ->> 'date')
    when 'weights'  then d ->> 'who' = auth.uid()::text and i = auth.uid()::text || '_' || (d ->> 'date')
    when 'cheers'   then d ->> 'from' = auth.uid()::text and case
                      when (d ->> 'to') ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                      then public.can_view((d ->> 'to')::uuid) else false end
    else true
  end;
$$;

drop policy if exists "docs read"   on public.docs;
drop policy if exists "docs insert" on public.docs;
drop policy if exists "docs update" on public.docs;
drop policy if exists "docs delete" on public.docs;
create policy "docs read" on public.docs for select to authenticated using (
  owner = auth.uid()
  or (coll in ('profiles', 'log', 'days', 'weights') and public.can_view(owner))
  or (coll = 'cheers' and data ->> 'to' = auth.uid()::text)
);
create policy "docs insert" on public.docs for insert to authenticated
  with check (owner = auth.uid() and public.doc_ok(coll, id, data));
create policy "docs update" on public.docs for update to authenticated
  using (owner = auth.uid()) with check (owner = auth.uid() and public.doc_ok(coll, id, data));
create policy "docs delete" on public.docs for delete to authenticated using (owner = auth.uid());

-- Подписки читаются напрямую (для живых обновлений), а меняются только функциями ниже.
drop policy if exists "follows read" on public.follows;
create policy "follows read" on public.follows for select to authenticated using (
  follower = auth.uid() or followee = auth.uid() or email = public.my_email()
);

-- 3. Функции для сайта
-- Первый вход: забрать свои записи из версии 1 и получить справочник продуктов.
create or replace function public.init_me()
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  person text;
  claimed int := 0;
  seeded int := 0;
begin
  if me is null then raise exception 'not_signed_in'; end if;
  if to_regclass('public.docs_legacy') is not null then
    select m.person into person from public.members m where lower(m.email) = public.my_email();
    if person is not null then
      insert into public.docs (owner, coll, id, data)
      select me, l.coll,
             case when l.coll = 'profiles' then me::text
                  when l.coll in ('days', 'weights') then me::text || '_' || (l.data ->> 'date')
                  else l.id end,
             case when l.coll = 'profiles' then l.data
                  else l.data || jsonb_build_object('who', me::text) end
      from public.docs_legacy l
      where (l.coll = 'profiles' and l.id = person)
         or (l.coll in ('log', 'days', 'weights') and l.data ->> 'who' = person)
      on conflict (owner, coll, id) do nothing;
      get diagnostics claimed = row_count;
      insert into public.docs (owner, coll, id, data)
      select me, 'products', l.id, l.data from public.docs_legacy l where l.coll = 'products'
      on conflict (owner, coll, id) do nothing;
      delete from public.docs_legacy l
      where (l.coll = 'profiles' and l.id = person)
         or (l.coll in ('log', 'days', 'weights') and l.data ->> 'who' = person);
      delete from public.members where lower(email) = public.my_email();
    end if;
  end if;
  if not exists (select 1 from public.docs where owner = me and coll = 'products') then
    insert into public.docs (owner, coll, id, data)
    select me, 'products', c.id, c.data from public.catalog c
    on conflict (owner, coll, id) do nothing;
    get diagnostics seeded = row_count;
  end if;
  return jsonb_build_object('claimed', claimed, 'seeded', seeded);
end $$;

-- Отправить запрос на подписку по почте.
create or replace function public.request_follow(target text)
returns void language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  e text := lower(trim(coalesce(target, '')));
begin
  if me is null then raise exception 'not_signed_in'; end if;
  if e !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then raise exception 'bad_email'; end if;
  if e = public.my_email() then raise exception 'self'; end if;
  if (select count(*) from public.follows where follower = me and status = 'pending') >= 30 then
    raise exception 'too_many';
  end if;
  insert into public.follows (follower, email) values (me, e) on conflict do nothing;
end $$;

-- Ответить на запрос. follow_back — сразу попроситься в ответ.
create or replace function public.respond_follow(from_user uuid, accept boolean, follow_back boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  mine text := public.my_email();
  theirs text;
begin
  if me is null then raise exception 'not_signed_in'; end if;
  if accept then
    update public.follows set followee = me, status = 'accepted'
    where follower = from_user and email = mine and status = 'pending';
    if follow_back then
      select lower(u.email) into theirs from auth.users u where u.id = from_user;
      if theirs is not null and theirs <> mine then
        insert into public.follows (follower, email) values (me, theirs) on conflict do nothing;
      end if;
    end if;
  else
    delete from public.follows where follower = from_user and email = mine and status = 'pending';
  end if;
end $$;

-- Отписаться или отменить свой запрос.
create or replace function public.unfollow(target_email text)
returns void language sql security definer set search_path = public as $$
  delete from public.follows where follower = auth.uid() and email = lower(target_email);
$$;

-- Убрать подписчика.
create or replace function public.remove_follower(from_user uuid)
returns void language sql security definer set search_path = public as $$
  delete from public.follows
  where follower = from_user and (followee = auth.uid() or email = public.my_email());
$$;

-- Всё про подписки одним запросом: на кого я подписан, кто подписан на меня, входящие запросы.
create or replace function public.friends_state()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'following', coalesce((
      select jsonb_agg(jsonb_build_object('email', f.email, 'status', f.status, 'id', f.followee,
                                          'name', p.data ->> 'name') order by f.created_at)
      from public.follows f
      left join public.docs p on f.status = 'accepted' and p.owner = f.followee
                             and p.coll = 'profiles' and p.id = f.followee::text
      where f.follower = auth.uid()), '[]'::jsonb),
    'followers', coalesce((
      select jsonb_agg(jsonb_build_object('id', f.follower, 'email', u.email,
                                          'name', p.data ->> 'name') order by f.created_at)
      from public.follows f
      join auth.users u on u.id = f.follower
      left join public.docs p on p.owner = f.follower and p.coll = 'profiles' and p.id = f.follower::text
      where f.followee = auth.uid() and f.status = 'accepted'), '[]'::jsonb),
    'requests', coalesce((
      select jsonb_agg(jsonb_build_object('id', f.follower, 'email', u.email,
                                          'name', p.data ->> 'name') order by f.created_at desc)
      from public.follows f
      join auth.users u on u.id = f.follower
      left join public.docs p on p.owner = f.follower and p.coll = 'profiles' and p.id = f.follower::text
      where f.email = public.my_email() and f.status = 'pending' and auth.uid() is not null), '[]'::jsonb)
  );
$$;

-- 4. Права
revoke all on public.docs, public.follows, public.catalog, public.members from anon, authenticated;
grant select, insert, update, delete on public.docs to authenticated;
grant select on public.follows to authenticated;

do $$
declare f text;
begin
  foreach f in array array[
    'my_email()', 'can_view(uuid)', 'doc_ok(text, text, jsonb)', 'init_me()', 'request_follow(text)',
    'respond_follow(uuid, boolean, boolean)', 'unfollow(text)', 'remove_follower(uuid)', 'friends_state()'
  ] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- 5. Живая синхронизация
alter table public.docs replica identity full;
alter table public.follows replica identity full;
do $$
declare t text;
begin
  foreach t in array array['docs', 'follows'] loop
    if not exists (select 1 from pg_publication_tables
                   where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;
