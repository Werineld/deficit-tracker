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

-- 6. Справочник продуктов (значения на 100 г): 53 базовых и 191 из сербских магазинов.
-- Новый пользователь при первом входе получает свою копию и дальше правит её как хочет.
insert into public.catalog (id, data) values
  ('chicken', '{"name":"Куриная грудка (сырая)","cat":"Мясо и рыба","kcal":113,"p":23.6,"f":1.9,"c":0.4}'::jsonb),
  ('chicken-b', '{"name":"Куриная грудка (варёная)","cat":"Мясо и рыба","kcal":137,"p":29.8,"f":1.8,"c":0.5}'::jsonb),
  ('turkey', '{"name":"Индейка, филе (сырое)","cat":"Мясо и рыба","kcal":114,"p":24,"f":1.6,"c":0}'::jsonb),
  ('beef', '{"name":"Говядина постная (сырая)","cat":"Мясо и рыба","kcal":158,"p":22.2,"f":7.1,"c":0}'::jsonb),
  ('pork', '{"name":"Свинина, вырезка (сырая)","cat":"Мясо и рыба","kcal":142,"p":19.4,"f":7.1,"c":0}'::jsonb),
  ('pollock', '{"name":"Минтай (сырой)","cat":"Мясо и рыба","kcal":72,"p":15.9,"f":0.9,"c":0}'::jsonb),
  ('salmon', '{"name":"Лосось (сырой)","cat":"Мясо и рыба","kcal":208,"p":20.4,"f":13.4,"c":0}'::jsonb),
  ('tuna', '{"name":"Тунец в собственном соку","cat":"Мясо и рыба","kcal":96,"p":22,"f":1,"c":0}'::jsonb),
  ('shrimp', '{"name":"Креветки варёные","cat":"Мясо и рыба","kcal":95,"p":18.9,"f":2.2,"c":0}'::jsonb),
  ('doctor', '{"name":"Колбаса варёная «Докторская»","cat":"Мясо и рыба","kcal":257,"p":12.8,"f":22.2,"c":1.5}'::jsonb),
  ('egg', '{"name":"Яйцо куриное","cat":"Молочное и яйца","kcal":157,"p":12.7,"f":11.5,"c":0.7,"u":"шт","ug":55}'::jsonb),
  ('eggwhite', '{"name":"Яичный белок","cat":"Молочное и яйца","kcal":44,"p":11.1,"f":0,"c":0,"u":"белок","ug":33}'::jsonb),
  ('cottage5', '{"name":"Творог 5%","cat":"Молочное и яйца","kcal":121,"p":17.2,"f":5,"c":1.8}'::jsonb),
  ('cottage0', '{"name":"Творог 0%","cat":"Молочное и яйца","kcal":71,"p":16.5,"f":0,"c":1.3}'::jsonb),
  ('greek', '{"name":"Греческий йогурт 2%","cat":"Молочное и яйца","kcal":66,"p":9,"f":2,"c":3.5}'::jsonb),
  ('milk', '{"name":"Молоко 2,5%","cat":"Молочное и яйца","kcal":52,"p":2.8,"f":2.5,"c":4.7,"u":"стакан","ug":250}'::jsonb),
  ('kefir', '{"name":"Кефир 1%","cat":"Молочное и яйца","kcal":40,"p":2.8,"f":1,"c":4,"u":"стакан","ug":250}'::jsonb),
  ('cheese', '{"name":"Сыр твёрдый «Российский»","cat":"Молочное и яйца","kcal":363,"p":24.1,"f":29.5,"c":0.3,"u":"ломтик","ug":20}'::jsonb),
  ('mozz', '{"name":"Моцарелла","cat":"Молочное и яйца","kcal":280,"p":22,"f":22,"c":2,"u":"шарик","ug":125}'::jsonb),
  ('sourcream', '{"name":"Сметана 15%","cat":"Молочное и яйца","kcal":162,"p":2.6,"f":15,"c":3,"u":"ст. л.","ug":20}'::jsonb),
  ('buckwheat', '{"name":"Гречка (сухая)","cat":"Крупы и хлеб","kcal":313,"p":12.6,"f":3.3,"c":62.1}'::jsonb),
  ('buckwheat-b', '{"name":"Гречка (варёная)","cat":"Крупы и хлеб","kcal":110,"p":4.2,"f":1.1,"c":21.3}'::jsonb),
  ('rice', '{"name":"Рис белый (сухой)","cat":"Крупы и хлеб","kcal":344,"p":6.7,"f":0.7,"c":78.9}'::jsonb),
  ('rice-b', '{"name":"Рис белый (варёный)","cat":"Крупы и хлеб","kcal":116,"p":2.2,"f":0.5,"c":24.9}'::jsonb),
  ('oats', '{"name":"Овсяные хлопья (сухие)","cat":"Крупы и хлеб","kcal":352,"p":12.3,"f":6.2,"c":61.8}'::jsonb),
  ('pasta', '{"name":"Макароны из твёрдых сортов (сухие)","cat":"Крупы и хлеб","kcal":344,"p":12,"f":1.5,"c":70}'::jsonb),
  ('bulgur', '{"name":"Булгур (сухой)","cat":"Крупы и хлеб","kcal":342,"p":12.3,"f":1.3,"c":75.9}'::jsonb),
  ('lentils', '{"name":"Чечевица (сухая)","cat":"Крупы и хлеб","kcal":295,"p":24,"f":1.5,"c":46.3}'::jsonb),
  ('bread-w', '{"name":"Хлеб цельнозерновой","cat":"Крупы и хлеб","kcal":247,"p":13,"f":3.4,"c":41,"u":"ломтик","ug":35}'::jsonb),
  ('bread', '{"name":"Хлеб белый","cat":"Крупы и хлеб","kcal":265,"p":7.6,"f":3.2,"c":49,"u":"ломтик","ug":30}'::jsonb),
  ('crisp', '{"name":"Хлебцы цельнозерновые","cat":"Крупы и хлеб","kcal":300,"p":11,"f":3,"c":57,"u":"шт","ug":10}'::jsonb),
  ('potato', '{"name":"Картофель","cat":"Овощи и фрукты","kcal":77,"p":2,"f":0.4,"c":16.3,"u":"шт","ug":100}'::jsonb),
  ('beans', '{"name":"Фасоль красная консервированная","cat":"Овощи и фрукты","kcal":95,"p":6.7,"f":0.3,"c":17}'::jsonb),
  ('broccoli', '{"name":"Брокколи","cat":"Овощи и фрукты","kcal":34,"p":2.8,"f":0.4,"c":6.6}'::jsonb),
  ('cabbage', '{"name":"Капуста белокочанная","cat":"Овощи и фрукты","kcal":27,"p":1.8,"f":0.1,"c":4.7}'::jsonb),
  ('cucumber', '{"name":"Огурец","cat":"Овощи и фрукты","kcal":15,"p":0.8,"f":0.1,"c":2.8,"u":"шт","ug":100}'::jsonb),
  ('tomato', '{"name":"Помидор","cat":"Овощи и фрукты","kcal":20,"p":1.1,"f":0.2,"c":3.7,"u":"шт","ug":120}'::jsonb),
  ('carrot', '{"name":"Морковь","cat":"Овощи и фрукты","kcal":35,"p":1.3,"f":0.1,"c":6.9}'::jsonb),
  ('banana', '{"name":"Банан (без кожуры)","cat":"Овощи и фрукты","kcal":96,"p":1.5,"f":0.5,"c":21,"u":"шт","ug":120}'::jsonb),
  ('apple', '{"name":"Яблоко","cat":"Овощи и фрукты","kcal":47,"p":0.4,"f":0.4,"c":9.8,"u":"шт","ug":160}'::jsonb),
  ('orange', '{"name":"Апельсин","cat":"Овощи и фрукты","kcal":43,"p":0.9,"f":0.2,"c":8.1,"u":"шт","ug":150}'::jsonb),
  ('avocado', '{"name":"Авокадо","cat":"Овощи и фрукты","kcal":160,"p":2,"f":14.7,"c":8.5,"u":"шт","ug":150}'::jsonb),
  ('olive', '{"name":"Оливковое масло","cat":"Жиры и орехи","kcal":898,"p":0,"f":99.8,"c":0,"u":"ст. л.","ug":10}'::jsonb),
  ('butter', '{"name":"Масло сливочное 82,5%","cat":"Жиры и орехи","kcal":748,"p":0.5,"f":82.5,"c":0.8,"u":"ч. л.","ug":5}'::jsonb),
  ('pb', '{"name":"Арахисовая паста","cat":"Жиры и орехи","kcal":588,"p":25,"f":50,"c":20,"u":"ст. л.","ug":20}'::jsonb),
  ('walnut', '{"name":"Грецкий орех","cat":"Жиры и орехи","kcal":654,"p":15.2,"f":65.2,"c":7}'::jsonb),
  ('almond', '{"name":"Миндаль","cat":"Жиры и орехи","kcal":609,"p":18.6,"f":53.7,"c":13}'::jsonb),
  ('whey', '{"name":"Протеин сывороточный (порошок)","cat":"Другое","kcal":380,"p":75,"f":5,"c":8,"u":"скуп","ug":30}'::jsonb),
  ('honey', '{"name":"Мёд","cat":"Другое","kcal":329,"p":0.8,"f":0,"c":80.3,"u":"ч. л.","ug":8}'::jsonb),
  ('sugar', '{"name":"Сахар","cat":"Другое","kcal":399,"p":0,"f":0,"c":99.7,"u":"ч. л.","ug":5}'::jsonb),
  ('choc', '{"name":"Шоколад горький 70%","cat":"Другое","kcal":539,"p":6.2,"f":35.4,"c":48.2,"u":"долька","ug":5}'::jsonb),
  ('mayo', '{"name":"Майонез 67%","cat":"Другое","kcal":627,"p":1,"f":67,"c":3,"u":"ст. л.","ug":15}'::jsonb),
  ('ketchup', '{"name":"Кетчуп","cat":"Другое","kcal":93,"p":1.8,"f":1,"c":22,"u":"ст. л.","ug":15}'::jsonb),
  ('rs_001', '{"name":"Куриное филе, сырое (Nature''s Promise)","cat":"Мясо и рыба","kcal":96,"p":23.2,"f":0.3,"c":0.2,"sr":"Pileći file","brand":"Nature''s Promise","store":"Maxi"}'::jsonb),
  ('rs_002', '{"name":"Куриное мини-филе (Natur)","cat":"Мясо и рыба","kcal":99,"p":22,"f":1.1,"c":0,"sr":"Pileći mini file","brand":"Natur","store":"Maxi, Idea"}'::jsonb),
  ('rs_003', '{"name":"Куриное филе копчёное (Maxi)","cat":"Мясо и рыба","kcal":100,"p":22.7,"f":0.9,"c":0.2,"sr":"Dimljeni pileći file","brand":"Maxi","store":"Maxi"}'::jsonb),
  ('rs_004', '{"name":"Куриная грудка копчёная, нарезка (Slim & Fit)","cat":"Мясо и рыба","kcal":98,"p":18,"f":2,"c":2,"sr":"Dimljena pileća prsa","brand":"Podravka Slim & Fit","store":"Maxi, Idea"}'::jsonb),
  ('rs_005', '{"name":"Куриная грудка, нарезка (Poli)","cat":"Мясо и рыба","kcal":106,"p":20,"f":2,"c":2,"sr":"Pileća prsa","brand":"Poli (Perutnina Ptuj)","store":"Maxi, Idea"}'::jsonb),
  ('rs_006', '{"name":"Индюшиное филе, нарезка (Neoplanta)","cat":"Мясо и рыба","kcal":81,"p":15,"f":1,"c":2.9,"sr":"Ćureći file","brand":"Neoplanta","store":"Maxi, Idea"}'::jsonb),
  ('rs_007', '{"name":"Индюшиная грудка, нарезка (Aequilibrium)","cat":"Мясо и рыба","kcal":96,"p":18,"f":1.5,"c":2.5,"sr":"Ćureća prsa","brand":"Aequilibrium","store":"Maxi, Idea"}'::jsonb),
  ('rs_008', '{"name":"Индюшиная колбаса-нарезка (Contimont)","cat":"Мясо и рыба","kcal":149,"p":13,"f":8.2,"c":5.9,"sr":"Ćureći narezak","brand":"Contimont","store":"Maxi, Idea"}'::jsonb),
  ('rs_009', '{"name":"Говяжий фарш 7% жира (Lidl)","cat":"Мясо и рыба","kcal":135,"p":18,"f":7,"c":0,"sr":"Mleveno juneće meso 7%","brand":"Lidl","store":"Lidl"}'::jsonb),
  ('rs_010', '{"name":"Фарш смешанный (Maxi Mesara)","cat":"Мясо и рыба","kcal":238,"p":16.2,"f":18.9,"c":1.3,"sr":"Mešano mleveno meso","brand":"Maxi Mesara","store":"Maxi"}'::jsonb),
  ('rs_011', '{"name":"Плескавица сырая (Maxi, ЗЗ Трлић)","cat":"Мясо и рыба","kcal":233,"p":16.9,"f":18.4,"c":0.5,"u":"шт","ug":250,"sr":"Pljeskavica 250g","brand":"Zemljoradnička zadruga Trlić","store":"Maxi"}'::jsonb),
  ('rs_012', '{"name":"Плескавица куриная (Lidl)","cat":"Мясо и рыба","kcal":232,"p":14.5,"f":19.2,"c":0.2,"sr":"Pileće pljeskavice","brand":"Lidl","store":"Lidl"}'::jsonb),
  ('rs_013', '{"name":"Чевапи сараевские (Grill Majstor)","cat":"Мясо и рыба","kcal":292,"p":16.9,"f":24.8,"c":0.5,"sr":"Sarajevski ćevapi","brand":"Grill Majstor","store":"Lidl"}'::jsonb),
  ('rs_014', '{"name":"Чевапи баня-лукские (Grill Majstor)","cat":"Мясо и рыба","kcal":285,"p":15.2,"f":24.8,"c":0.3,"sr":"Banjalučki ćevapi","brand":"Grill Majstor","store":"Lidl"}'::jsonb),
  ('rs_015', '{"name":"Чевапи (Agropapuk)","cat":"Мясо и рыба","kcal":248,"p":17.1,"f":18.7,"c":0.2,"sr":"Ćevapi","brand":"Agropapuk","store":"Maxi, Idea"}'::jsonb),
  ('rs_016', '{"name":"Чевапи куриные (Maxi)","cat":"Мясо и рыба","kcal":112,"p":14.3,"f":6.3,"c":1.1,"sr":"Pileći ćevapi","brand":"Maxi","store":"Maxi"}'::jsonb),
  ('rs_017', '{"name":"Сосиски куриные (Zlatiborac)","cat":"Мясо и рыба","kcal":229,"p":14.4,"f":17.8,"c":2.9,"sr":"Pileća viršla","brand":"Zlatiborac","store":"Maxi, Idea"}'::jsonb),
  ('rs_018', '{"name":"Сосиски куриные Extra без оболочки (Perutnina Ptuj)","cat":"Мясо и рыба","kcal":245,"p":13,"f":21,"c":0.4,"sr":"Extra pileća viršla","brand":"Perutnina Ptuj","store":"Maxi, Idea"}'::jsonb),
  ('rs_019', '{"name":"Ветчина (Carnex)","cat":"Мясо и рыба","kcal":67,"p":13,"f":1.2,"c":1.3,"sr":"Šunka","brand":"Carnex","store":"Maxi, Idea"}'::jsonb),
  ('rs_020', '{"name":"Ветчина (Maxi)","cat":"Мясо и рыба","kcal":82,"p":14,"f":1.4,"c":3.5,"sr":"Šunka","brand":"Maxi","store":"Maxi"}'::jsonb),
  ('rs_021', '{"name":"Шея копчёная (Zlatiborac)","cat":"Мясо и рыба","kcal":158,"p":15,"f":10,"c":0.9,"sr":"Dimljeni vrat","brand":"Zlatiborac","store":"Maxi, Idea"}'::jsonb),
  ('rs_022', '{"name":"Сыровяленая свинина «печеница» (Suvo Zlato)","cat":"Мясо и рыба","kcal":176,"p":32.1,"f":5.1,"c":0.1,"sr":"Suva pečenica","brand":"Suvo Zlato","store":"Maxi, Idea"}'::jsonb),
  ('rs_023', '{"name":"Тунец в собственном соку, хлопья (Nixe)","cat":"Мясо и рыба","kcal":91,"p":16,"f":3,"c":0,"sr":"Tunjevina u salamuri","brand":"Nixe","store":"Lidl"}'::jsonb),
  ('rs_024', '{"name":"Тунец кусочками в собственном соку (Compass)","cat":"Мясо и рыба","kcal":91,"p":22,"f":0.6,"c":0,"sr":"Tuna komadi u sopstvenom sosu","brand":"Compass","store":"Idea"}'::jsonb),
  ('rs_025', '{"name":"Тунец кусочками в подсолнечном масле (Compass)","cat":"Мясо и рыба","kcal":244,"p":20,"f":18,"c":0,"sr":"Tuna komadi u suncokretovom ulju","brand":"Compass","store":"Idea"}'::jsonb),
  ('rs_026', '{"name":"Тунец (Maxi)","cat":"Мясо и рыба","kcal":111,"p":24.8,"f":0.5,"c":1.8,"sr":"Tunjevina","brand":"Maxi","store":"Maxi"}'::jsonb),
  ('rs_027', '{"name":"Тунец light (Il Capitano)","cat":"Мясо и рыба","kcal":91,"p":21.2,"f":0.4,"c":0,"sr":"Tuna komadi light","brand":"Il Capitano","store":"Maxi, Idea"}'::jsonb),
  ('rs_028', '{"name":"Тунец натуральный (Ocean)","cat":"Мясо и рыба","kcal":102,"p":24,"f":0.7,"c":0,"sr":"Tuna natur","brand":"Ocean","store":"Maxi, Idea"}'::jsonb),
  ('rs_029', '{"name":"Тунец в растительном масле (Stari Beograd)","cat":"Мясо и рыба","kcal":244,"p":20,"f":18,"c":0,"sr":"Tuna komadi u biljnom ulju","brand":"Stari Beograd","store":"Maxi, Idea"}'::jsonb),
  ('rs_030', '{"name":"Тунец в томатном соусе (Rio Mare)","cat":"Мясо и рыба","kcal":95,"p":9,"f":3,"c":8,"sr":"Tunjevina u sosu od paradajza","brand":"Rio Mare","store":"Maxi, Idea"}'::jsonb),
  ('rs_031', '{"name":"Салат с тунцом и нутом (Nixe)","cat":"Мясо и рыба","kcal":175,"p":17.3,"f":8.2,"c":6.6,"sr":"Salata od tune sa leblebijom","brand":"Nixe","store":"Lidl"}'::jsonb),
  ('rs_032', '{"name":"Сардины в масле (Eva)","cat":"Мясо и рыба","kcal":364,"p":17,"f":31,"c":0,"sr":"Sardine u ulju","brand":"Eva (Podravka)","store":"Maxi"}'::jsonb),
  ('rs_033', '{"name":"Сардины в подсолнечном масле (La Perla)","cat":"Мясо и рыба","kcal":208,"p":22,"f":12,"c":3,"sr":"Sardine u suncokretovom ulju","brand":"La Perla","store":"Maxi, Idea"}'::jsonb),
  ('rs_034', '{"name":"Сардины с овощами (Eva)","cat":"Мясо и рыба","kcal":113,"p":13,"f":4.9,"c":4.3,"sr":"Jadranske sardine s povrćem","brand":"Eva (Podravka)","store":"Maxi, Idea"}'::jsonb),
  ('rs_035', '{"name":"Скумбрия-гриль в оливковом масле (Rio Mare)","cat":"Мясо и рыба","kcal":311,"p":17,"f":27,"c":0,"sr":"Fileti skuše","brand":"Rio Mare","store":"Maxi, Idea"}'::jsonb),
  ('rs_036', '{"name":"Филе сельди (Lidl)","cat":"Мясо и рыба","kcal":199,"p":11,"f":15,"c":4.6,"sr":"Fileti atlantske haringe","brand":"Lidl","store":"Lidl"}'::jsonb),
  ('rs_037', '{"name":"Лосось копчёный (Excellent)","cat":"Мясо и рыба","kcal":196,"p":20.2,"f":12.6,"c":0.5,"sr":"Dimljeni losos","brand":"Excellent (Maxi)","store":"Maxi"}'::jsonb),
  ('rs_038', '{"name":"Тунец копчёный, слайсы (Excellent)","cat":"Мясо и рыба","kcal":105,"p":24.2,"f":0.2,"c":1.5,"sr":"Dimljena tuna slajs","brand":"Excellent (Maxi)","store":"Maxi"}'::jsonb),
  ('rs_039', '{"name":"Яйца класс A (Premia)","cat":"Молочное и яйца","kcal":136,"p":12.6,"f":9.3,"c":0.4,"u":"шт","ug":60,"sr":"Jaja A klase","brand":"Premia (Maxi)","store":"Maxi"}'::jsonb),
  ('rs_040', '{"name":"Яйца L (Lidl)","cat":"Молочное и яйца","kcal":133,"p":12.1,"f":8.1,"c":2.8,"u":"шт","ug":60,"sr":"Jaja L","brand":"Lidl","store":"Lidl"}'::jsonb),
  ('rs_041', '{"name":"Яйца M (K Plus)","cat":"Молочное и яйца","kcal":136,"p":12.1,"f":9.3,"c":0.8,"u":"шт","ug":55,"sr":"Jaja M","brand":"K Plus","store":"Idea"}'::jsonb),
  ('rs_042', '{"name":"Младой сир (President)","cat":"Молочное и яйца","kcal":116,"p":12.5,"f":5.5,"c":4,"sr":"Sir domaći mladi","brand":"President","store":"Maxi, Idea"}'::jsonb),
  ('rs_043', '{"name":"Младой сир (Mlekara Šabac)","cat":"Молочное и яйца","kcal":128,"p":12.3,"f":6.5,"c":5.3,"sr":"Sir mladi","brand":"Mlekara Šabac","store":"Maxi, Idea"}'::jsonb),
  ('rs_044', '{"name":"Сельский младой сир, жирный (Maxi)","cat":"Молочное и яйца","kcal":301,"p":13.5,"f":28,"c":0,"sr":"Seoski mladi sir","brand":"Maxi","store":"Maxi"}'::jsonb),
  ('rs_045', '{"name":"Обезжиренный творожный сыр (Mlekara Šabac)","cat":"Молочное и яйца","kcal":72,"p":13,"f":0.5,"c":3.7,"sr":"Bezmasni sir","brand":"Mlekara Šabac","store":"Maxi, Idea"}'::jsonb),
  ('rs_046', '{"name":"Зернёный творог (Stado Moje)","cat":"Молочное и яйца","kcal":74,"p":13,"f":0.2,"c":4.2,"sr":"Cottage cheese","brand":"Stado Moje","store":"Maxi, Idea"}'::jsonb),
  ('rs_047', '{"name":"Белый сыр ProViact (Pilos)","cat":"Молочное и яйца","kcal":138,"p":16.9,"f":7.2,"c":1.3,"sr":"ProViact beli sir","brand":"Pilos","store":"Lidl"}'::jsonb),
  ('rs_048', '{"name":"Сыр «Сомборска» (President)","cat":"Молочное и яйца","kcal":220,"p":13.5,"f":17.5,"c":2.2,"sr":"Somborska","brand":"President","store":"Maxi, Idea"}'::jsonb),
  ('rs_049', '{"name":"Белый сыр (K Plus)","cat":"Молочное и яйца","kcal":197,"p":11.8,"f":15.8,"c":2.6,"sr":"Beli sir","brand":"K Plus","store":"Idea"}'::jsonb),
  ('rs_050', '{"name":"Кисело млеко 2,8% (Moja Kravica)","cat":"Молочное и яйца","kcal":54,"p":3.1,"f":2.8,"c":4.2,"sr":"Kiselo mleko 2,8%","brand":"Moja Kravica (Imlek)","store":"Maxi, Idea"}'::jsonb),
  ('rs_051', '{"name":"Кисело млеко light 0,5% (Pilos)","cat":"Молочное и яйца","kcal":32,"p":3.2,"f":0.5,"c":3.6,"sr":"Kiselo mleko light","brand":"Pilos","store":"Lidl"}'::jsonb),
  ('rs_052', '{"name":"Йогурт питьевой 2,8% (Moja Kravica)","cat":"Молочное и яйца","kcal":54,"p":3.1,"f":2.8,"c":4.2,"sr":"Jogurt","brand":"Moja Kravica (Imlek)","store":"Maxi, Idea"}'::jsonb),
  ('rs_053', '{"name":"Йогурт Balans 0,9% (Imlek)","cat":"Молочное и яйца","kcal":41,"p":3.3,"f":0.9,"c":4,"sr":"Balans jogurt","brand":"Imlek","store":"Maxi, Idea"}'::jsonb),
  ('rs_054', '{"name":"Йогурт 2,8% (Dukat)","cat":"Молочное и яйца","kcal":56,"p":3.2,"f":2.8,"c":4.6,"sr":"Jogurt 2,8%","brand":"Dukat","store":"Maxi, Idea"}'::jsonb),
  ('rs_055', '{"name":"Кефир Balans+ (Imlek)","cat":"Молочное и яйца","kcal":56,"p":3.4,"f":2.8,"c":4.3,"sr":"Balans+ kefir","brand":"Imlek","store":"Maxi, Idea"}'::jsonb),
  ('rs_056', '{"name":"Кефир 2,8% (Meggle)","cat":"Молочное и яйца","kcal":54,"p":3,"f":2.8,"c":3.6,"sr":"Kefir","brand":"Meggle","store":"Maxi, Idea"}'::jsonb),
  ('rs_057', '{"name":"Кефир light 0,5% (Meggle)","cat":"Молочное и яйца","kcal":32,"p":3,"f":0.5,"c":3.6,"sr":"Kefir light","brand":"Meggle","store":"Maxi, Idea"}'::jsonb),
  ('rs_058', '{"name":"Кефир 2,8% (Pilos)","cat":"Молочное и яйца","kcal":52,"p":3.2,"f":2.8,"c":3.5,"sr":"Kefir 2,8%","brand":"Pilos","store":"Lidl"}'::jsonb),
  ('rs_059', '{"name":"Йогурт по-гречески 9% (Grekos)","cat":"Молочное и яйца","kcal":112,"p":3.7,"f":9,"c":4,"sr":"Grekos grčki jogurt","brand":"Grekos (Imlek)","store":"Maxi, Idea"}'::jsonb),
  ('rs_060', '{"name":"Греческий йогурт High Protein (Grekos)","cat":"Молочное и яйца","kcal":50,"p":6,"f":1.5,"c":3.2,"sr":"Grekos High Protein","brand":"Grekos (Imlek)","store":"Maxi, Idea"}'::jsonb),
  ('rs_061', '{"name":"Греческий йогурт 0% (Olympus)","cat":"Молочное и яйца","kcal":54,"p":9.5,"f":0,"c":4,"sr":"Grčki jogurt 0%","brand":"Olympus","store":"Maxi, Idea"}'::jsonb),
  ('rs_062', '{"name":"Греческий йогурт 2% (Olympus)","cat":"Молочное и яйца","kcal":70,"p":9,"f":2,"c":4,"sr":"Grčki jogurt 2%","brand":"Olympus","store":"Maxi, Idea"}'::jsonb),
  ('rs_063', '{"name":"Йогурт греческого типа (Pilos)","cat":"Молочное и яйца","kcal":115,"p":4,"f":9.9,"c":3.5,"sr":"Jogurt grčkog tipa","brand":"Pilos","store":"Lidl"}'::jsonb),
  ('rs_064', '{"name":"Йогурт греческого типа Dukatos (Dukat)","cat":"Молочное и яйца","kcal":125,"p":3.8,"f":9.7,"c":5.7,"sr":"Dukatos","brand":"Dukat","store":"Maxi, Idea"}'::jsonb),
  ('rs_065', '{"name":"Скир натуральный (Milbona)","cat":"Молочное и яйца","kcal":62,"p":11,"f":0.2,"c":4,"sr":"Skyr","brand":"Milbona","store":"Lidl"}'::jsonb),
  ('rs_066', '{"name":"Скир натуральный (''z Bregov)","cat":"Молочное и яйца","kcal":62,"p":11,"f":0.2,"c":4,"sr":"Skyr natur","brand":"''z Bregov","store":"Maxi, Idea"}'::jsonb),
  ('rs_067', '{"name":"Дзадзики на греческом йогурте (Grekos)","cat":"Молочное и яйца","kcal":91,"p":3.5,"f":6.8,"c":4.1,"sr":"Tzatziki","brand":"Grekos (Imlek)","store":"Maxi, Idea"}'::jsonb),
  ('rs_068', '{"name":"Протеиновый пудинг ваниль (Imlek)","cat":"Молочное и яйца","kcal":79,"p":10,"f":1.5,"c":6.3,"u":"стакан","ug":200,"sr":"Protein puding vanila","brand":"Imlek Protein","store":"Maxi, Idea"}'::jsonb),
  ('rs_069', '{"name":"Протеиновый пудинг шоколад (Imlek)","cat":"Молочное и яйца","kcal":81,"p":10,"f":1.6,"c":6.4,"u":"стакан","ug":200,"sr":"Protein čoko puding","brand":"Imlek Protein","store":"Maxi, Idea"}'::jsonb),
  ('rs_070', '{"name":"Протеиновый пудинг солёная карамель (Imlek)","cat":"Молочное и яйца","kcal":80,"p":10,"f":1.4,"c":6.6,"sr":"Protein puding slana karamela","brand":"Imlek Protein","store":"Maxi, Idea"}'::jsonb),
  ('rs_071', '{"name":"Протеиновый шоколадный мусс (Imlek)","cat":"Молочное и яйца","kcal":92,"p":10,"f":1.9,"c":5.1,"sr":"Protein čoko mus","brand":"Imlek Protein","store":"Maxi, Idea"}'::jsonb),
  ('rs_072', '{"name":"Протеиновый шейк с кофеином (Imlek)","cat":"Молочное и яйца","kcal":59,"p":10,"f":0.1,"c":4.7,"sr":"Protein shake","brand":"Imlek Protein","store":"Maxi, Idea"}'::jsonb),
  ('rs_073', '{"name":"Протеиновый напиток белый шоколад-малина (Imlek)","cat":"Молочное и яйца","kcal":55,"p":10,"f":0.1,"c":3.7,"u":"бутылка","ug":300,"sr":"Protein bela čokolada i malina","brand":"Imlek Protein","store":"Maxi, Idea"}'::jsonb),
  ('rs_074', '{"name":"Протеиновый пудинг шоколад (''z Bregov)","cat":"Молочное и яйца","kcal":81,"p":10,"f":1.6,"c":6.4,"u":"стакан","ug":180,"sr":"Protein čokolada puding","brand":"''z Bregov","store":"Maxi, Idea"}'::jsonb),
  ('rs_075', '{"name":"Протеиновый молочный напиток фисташка (''z Bregov)","cat":"Молочное и яйца","kcal":61,"p":10,"f":0.2,"c":4.8,"sr":"Proteinski mlečni napitak","brand":"''z Bregov","store":"Maxi, Idea"}'::jsonb),
  ('rs_076', '{"name":"Протеиновый рисовый пудинг шоко-банан (Milbona)","cat":"Молочное и яйца","kcal":93,"p":7.7,"f":2.4,"c":10,"u":"стакан","ug":200,"sr":"High Protein puding od pirinča","brand":"Milbona","store":"Lidl"}'::jsonb),
  ('rs_077', '{"name":"Протеиновый напиток (Zott)","cat":"Молочное и яйца","kcal":77,"p":10.9,"f":1.2,"c":5.1,"sr":"Protein drink","brand":"Zott","store":"Maxi, Idea"}'::jsonb),
  ('rs_078', '{"name":"Молоко 2,8% (Imlek)","cat":"Молочное и яйца","kcal":55,"p":3,"f":2.8,"c":4.5,"sr":"Mleko 2,8%","brand":"Imlek","store":"Maxi, Idea"}'::jsonb),
  ('rs_079', '{"name":"Молоко 0,5% (Moja Kravica)","cat":"Молочное и яйца","kcal":35,"p":3,"f":0.5,"c":4.5,"sr":"Mleko 0,5%","brand":"Moja Kravica (Imlek)","store":"Maxi, Idea"}'::jsonb),
  ('rs_080', '{"name":"Молоко 0,9% (Meggle)","cat":"Молочное и яйца","kcal":38,"p":2.9,"f":0.9,"c":4.5,"sr":"Mleko 0,9%","brand":"Meggle","store":"Maxi, Idea"}'::jsonb),
  ('rs_081', '{"name":"Молоко свежее 1,5% (Dukat)","cat":"Молочное и яйца","kcal":45,"p":3.2,"f":1.5,"c":4.7,"sr":"Sveže mleko 1,5%","brand":"Dukat","store":"Maxi, Idea"}'::jsonb),
  ('rs_082', '{"name":"Молоко безлактозное 1,5% (Moja Kravica)","cat":"Молочное и яйца","kcal":44,"p":3,"f":1.5,"c":4.7,"sr":"Mleko bez laktoze","brand":"Moja Kravica (Imlek)","store":"Maxi"}'::jsonb),
  ('rs_083', '{"name":"Молоко для кофе 3,8% (Imlek)","cat":"Молочное и яйца","kcal":64,"p":3,"f":3.8,"c":4.5,"sr":"Mleko za kafu","brand":"Imlek","store":"Maxi, Idea"}'::jsonb),
  ('rs_084', '{"name":"Сметана 20% (Moja Kravica)","cat":"Молочное и яйца","kcal":204,"p":2.5,"f":20,"c":3.5,"sr":"Kisela pavlaka 20%","brand":"Moja Kravica (Imlek)","store":"Maxi, Idea"}'::jsonb),
  ('rs_085', '{"name":"Сметана 12% (Pilos)","cat":"Молочное и яйца","kcal":132,"p":2.5,"f":12,"c":3.5,"sr":"Kisela pavlaka 12%","brand":"Pilos","store":"Lidl"}'::jsonb),
  ('rs_086', '{"name":"Сливки для готовки 10% (Imlek)","cat":"Молочное и яйца","kcal":118,"p":2.9,"f":10,"c":4.1,"sr":"Pavlaka za kuvanje 10%","brand":"Imlek","store":"Maxi, Idea"}'::jsonb),
  ('rs_087', '{"name":"Каймак молодой (Lidl)","cat":"Молочное и яйца","kcal":524,"p":4.2,"f":55,"c":3,"sr":"Mladi kajmak","brand":"Pilos (Lidl)","store":"Lidl"}'::jsonb),
  ('rs_088', '{"name":"Сливочный сыр натуральный (Arla)","cat":"Молочное и яйца","kcal":252,"p":4.5,"f":25,"c":3,"sr":"Krem sir natur","brand":"Arla","store":"Maxi, Idea"}'::jsonb),
  ('rs_089', '{"name":"Свежий крем-сыр (Belje/MLEK)","cat":"Молочное и яйца","kcal":234,"p":6.1,"f":22,"c":3,"sr":"Svježi krem sir","brand":"Belje","store":"Maxi"}'::jsonb),
  ('rs_090', '{"name":"Сырный намаз (Meggle)","cat":"Молочное и яйца","kcal":139,"p":8.7,"f":10,"c":3.8,"sr":"Sirni namaz","brand":"Meggle","store":"Maxi, Idea"}'::jsonb),
  ('rs_091', '{"name":"Сырный намаз (Sirko)","cat":"Молочное и яйца","kcal":199,"p":4.8,"f":19,"c":2.2,"sr":"Sirni namaz","brand":"Sirko","store":"Maxi, Idea"}'::jsonb),
  ('rs_092', '{"name":"Моцарелла тёртая (Milbona)","cat":"Молочное и яйца","kcal":330,"p":25,"f":24.5,"c":2,"sr":"Rendana mozzarella","brand":"Milbona","store":"Lidl"}'::jsonb),
  ('rs_093', '{"name":"Мини-моцарелла (Pilos)","cat":"Молочное и яйца","kcal":220,"p":17,"f":16,"c":2,"sr":"Mini mozzarella","brand":"Pilos","store":"Lidl"}'::jsonb),
  ('rs_094', '{"name":"Моцарелла для пиццы (Maxi)","cat":"Молочное и яйца","kcal":329,"p":25,"f":25,"c":1.3,"sr":"Mozzarella","brand":"Maxi","store":"Maxi"}'::jsonb),
  ('rs_095', '{"name":"Гауда (Milbona)","cat":"Молочное и яйца","kcal":361,"p":25,"f":29,"c":0.1,"sr":"Gauda","brand":"Milbona","store":"Lidl"}'::jsonb),
  ('rs_096', '{"name":"Гауда, ломтики (Maxi)","cat":"Молочное и яйца","kcal":348,"p":24,"f":28,"c":0.1,"u":"ломтик","ug":25,"sr":"Gauda","brand":"Maxi","store":"Maxi"}'::jsonb),
  ('rs_097', '{"name":"Эдам (Pilos)","cat":"Молочное и яйца","kcal":341,"p":25,"f":26.5,"c":0.4,"sr":"Edamer","brand":"Pilos","store":"Lidl"}'::jsonb),
  ('rs_098', '{"name":"Трапист (K Plus)","cat":"Молочное и яйца","kcal":343,"p":25,"f":27,"c":0,"sr":"Trapist","brand":"K Plus","store":"Idea"}'::jsonb),
  ('rs_099', '{"name":"Трапист (Biser)","cat":"Молочное и яйца","kcal":341,"p":25,"f":27,"c":0.4,"sr":"Sir trapist","brand":"Biser","store":"Maxi, Idea"}'::jsonb),
  ('rs_100', '{"name":"Овсяные хлопья мелкие (Crownfield)","cat":"Крупы и хлеб","kcal":372,"p":14,"f":5.7,"c":62,"sr":"Ovsene pahuljice sitne","brand":"Crownfield","store":"Lidl"}'::jsonb),
  ('rs_101', '{"name":"Овсяные хлопья крупные (Crownfield)","cat":"Крупы и хлеб","kcal":372,"p":14,"f":5.7,"c":62,"sr":"Ovsene pahuljice krupne","brand":"Crownfield","store":"Lidl"}'::jsonb),
  ('rs_102', '{"name":"Протеиновая овсянка (Dr. Oetker)","cat":"Крупы и хлеб","kcal":361,"p":23.4,"f":7.2,"c":51.6,"u":"пакетик","ug":64,"sr":"High Protein ovsena kaša","brand":"Dr. Oetker","store":"Maxi, Idea"}'::jsonb),
  ('rs_103', '{"name":"Рис кочанский (Golden Sun)","cat":"Крупы и хлеб","kcal":348,"p":6,"f":0.8,"c":79,"sr":"Kočanski pirinač","brand":"Golden Sun","store":"Lidl"}'::jsonb),
  ('rs_104', '{"name":"Рис кочанский (19. Decembar)","cat":"Крупы и хлеб","kcal":351,"p":7.2,"f":1.5,"c":78.2,"sr":"Pirinač kočanski","brand":"19. Decembar","store":"Maxi, Idea"}'::jsonb),
  ('rs_105', '{"name":"Рис басмати (Golden Sun)","cat":"Крупы и хлеб","kcal":350,"p":8.9,"f":1.1,"c":75,"sr":"Basmati pirinač","brand":"Golden Sun","store":"Lidl"}'::jsonb),
  ('rs_106', '{"name":"Рис басмати (Delhaize)","cat":"Крупы и хлеб","kcal":350,"p":7.4,"f":0.6,"c":78,"sr":"Basmati pirinač","brand":"Delhaize","store":"Maxi"}'::jsonb),
  ('rs_107', '{"name":"Рис длиннозёрный (Fun&Fit)","cat":"Крупы и хлеб","kcal":348,"p":7.1,"f":0.7,"c":78,"sr":"Pirinač dugo zrno","brand":"Fun&Fit","store":"Maxi, Idea"}'::jsonb),
  ('rs_108', '{"name":"Гречка ядрица (Nature''s Promise)","cat":"Крупы и хлеб","kcal":340,"p":15,"f":3,"c":62,"sr":"Heljda zrno","brand":"Nature''s Promise","store":"Maxi"}'::jsonb),
  ('rs_109', '{"name":"Гречневые хлопья (Slavuj)","cat":"Крупы и хлеб","kcal":369,"p":11.5,"f":2.4,"c":74,"sr":"Heljdine pahuljice","brand":"Slavuj","store":"Maxi, Idea"}'::jsonb),
  ('rs_110', '{"name":"Киноа белая био (Nature''s Promise)","cat":"Крупы и хлеб","kcal":369,"p":15.8,"f":6.1,"c":60.1,"sr":"Kinoa bela","brand":"Nature''s Promise","store":"Maxi"}'::jsonb),
  ('rs_111', '{"name":"Полента быстрая (Dr. Oetker)","cat":"Крупы и хлеб","kcal":355,"p":5.2,"f":1.5,"c":78,"sr":"Palenta instant","brand":"Dr. Oetker","store":"Maxi, Idea"}'::jsonb),
  ('rs_112', '{"name":"Макароны пенне ригате (Barilla)","cat":"Крупы и хлеб","kcal":359,"p":13,"f":2,"c":71,"sr":"Penne rigate","brand":"Barilla","store":"Maxi, Idea"}'::jsonb),
  ('rs_113', '{"name":"Макароны фузилли (Barilla)","cat":"Крупы и хлеб","kcal":359,"p":13,"f":2,"c":71,"sr":"Fusilli","brand":"Barilla","store":"Maxi, Idea"}'::jsonb),
  ('rs_114', '{"name":"Спагетти (Divella)","cat":"Крупы и хлеб","kcal":358,"p":13,"f":1.7,"c":72,"sr":"Špagete","brand":"Divella","store":"Maxi, Idea"}'::jsonb),
  ('rs_115', '{"name":"Спагетти (Combino)","cat":"Крупы и хлеб","kcal":350,"p":12.5,"f":1.2,"c":70.5,"sr":"Špagete","brand":"Combino","store":"Lidl"}'::jsonb),
  ('rs_116', '{"name":"Ньокки картофельные (Mazza)","cat":"Крупы и хлеб","kcal":152,"p":4.2,"f":0.5,"c":32,"sr":"Njoke","brand":"Mazza","store":"Maxi, Idea"}'::jsonb),
  ('rs_117', '{"name":"Протеиновые тортильи (Lidl)","cat":"Крупы и хлеб","kcal":293,"p":18,"f":7,"c":37,"sr":"High Protein tortilje","brand":"Lidl","store":"Lidl"}'::jsonb),
  ('rs_118', '{"name":"Тортильи пшеничные (Grafschafter)","cat":"Крупы и хлеб","kcal":301,"p":9.3,"f":6.3,"c":48,"sr":"Tortilje","brand":"Grafschafter","store":"Lidl"}'::jsonb),
  ('rs_119', '{"name":"Тортильи цельнозерновые (Grafschafter)","cat":"Крупы и хлеб","kcal":301,"p":9.3,"f":7.6,"c":48,"sr":"Integralne tortilje","brand":"Grafschafter","store":"Lidl"}'::jsonb),
  ('rs_120', '{"name":"Протеиновые тортильи (World''s Market)","cat":"Крупы и хлеб","kcal":304,"p":18,"f":7.8,"c":38,"sr":"High Protein tortilje","brand":"World''s Market","store":"Maxi"}'::jsonb),
  ('rs_121', '{"name":"Протеиновая тортилья (Tortilla Millstream)","cat":"Крупы и хлеб","kcal":315,"p":17.9,"f":6.5,"c":43.4,"sr":"Protein tortilja","brand":"Tortilla Millstream","store":"Maxi, Idea"}'::jsonb),
  ('rs_122', '{"name":"Хлеб «7 злаков» нарезной (Don Don)","cat":"Крупы и хлеб","kcal":287,"p":9.3,"f":5.7,"c":47,"sr":"7 zrna rezani hleb","brand":"Don Don","store":"Maxi, Idea"}'::jsonb),
  ('rs_123', '{"name":"Тостовый хлеб Tonus (Trivit)","cat":"Крупы и хлеб","kcal":257,"p":9.7,"f":6.5,"c":35.2,"sr":"Tonus tost","brand":"Trivit","store":"Maxi, Idea"}'::jsonb),
  ('rs_124', '{"name":"Тостовый хлеб с семенами (Tvojih 5 minuta)","cat":"Крупы и хлеб","kcal":298,"p":8.4,"f":4.2,"c":53.3,"sr":"Tost semenke","brand":"Tvojih 5 minuta","store":"Maxi, Idea"}'::jsonb),
  ('rs_125', '{"name":"Кифла белая (Maxi)","cat":"Крупы и хлеб","kcal":285,"p":7.5,"f":3.2,"c":55.1,"u":"шт","ug":70,"sr":"Kifla bela","brand":"Maxi","store":"Maxi"}'::jsonb),
  ('rs_126', '{"name":"Булочка «земичка» (Pons)","cat":"Крупы и хлеб","kcal":268,"p":9,"f":3.4,"c":50.4,"sr":"Zemička","brand":"Pons","store":"Maxi, Idea"}'::jsonb),
  ('rs_127', '{"name":"Хлебцы ржаные Original (Wasa)","cat":"Крупы и хлеб","kcal":334,"p":9,"f":1.5,"c":62,"sr":"Wasa Original","brand":"Wasa","store":"Maxi, Idea"}'::jsonb),
  ('rs_128', '{"name":"Сухари цельнозерновые (Certossa)","cat":"Крупы и хлеб","kcal":389,"p":11.7,"f":4.9,"c":70.8,"sr":"Integralni dvopek","brand":"Certossa","store":"Lidl"}'::jsonb),
  ('rs_129', '{"name":"Рисовые хлебцы (Benlian)","cat":"Крупы и хлеб","kcal":392,"p":8.3,"f":3.2,"c":81.2,"sr":"Pirinčani krekeri","brand":"Benlian","store":"Maxi, Idea"}'::jsonb),
  ('rs_130', '{"name":"Мюсли хрустящие с шоколадом (Crownfield)","cat":"Крупы и хлеб","kcal":447,"p":10.9,"f":16.2,"c":59.8,"sr":"Hrskavi musli čokolada","brand":"Crownfield","store":"Lidl"}'::jsonb),
  ('rs_131', '{"name":"Мюсли премиум (Crownfield)","cat":"Крупы и хлеб","kcal":382,"p":8.5,"f":7.1,"c":66.7,"sr":"Premium musli","brand":"Crownfield","store":"Lidl"}'::jsonb),
  ('rs_132', '{"name":"Протеиновая гранола кокос-миндаль (Vitalia)","cat":"Крупы и хлеб","kcal":427,"p":23.3,"f":18,"c":38.3,"sr":"Protein granola","brand":"Vitalia","store":"Maxi, Idea"}'::jsonb),
  ('rs_133', '{"name":"Бурек замороженный Burek plus (Jami)","cat":"Другое","kcal":280,"p":6,"f":14,"c":31.1,"sr":"Smrznuta pita Burek plus","brand":"Jami","store":"Maxi"}'::jsonb),
  ('rs_134', '{"name":"Пита с сыром (Mere)","cat":"Другое","kcal":298,"p":5.5,"f":11.3,"c":45.9,"sr":"Pita sa sirom","brand":"Mere","store":"Maxi, Idea"}'::jsonb),
  ('rs_135', '{"name":"Мини-пита с сыром (Bella)","cat":"Другое","kcal":303,"p":6.7,"f":16,"c":32,"sr":"Mini pita sa sirom","brand":"Bella","store":"Maxi, Idea"}'::jsonb),
  ('rs_136', '{"name":"Штрудель (савияча) с мясом (Lidl)","cat":"Другое","kcal":291,"p":9.2,"f":15.9,"c":26.9,"sr":"Savijača sa mesom","brand":"Lidl","store":"Lidl"}'::jsonb),
  ('rs_137', '{"name":"Тесто фило для питы (365)","cat":"Крупы и хлеб","kcal":282,"p":7.5,"f":1.1,"c":60.5,"sr":"Kore za pitu i gibanicu","brand":"365 (Maxi)","store":"Maxi"}'::jsonb),
  ('rs_138', '{"name":"Фасоль красная консерв. (Bonduelle)","cat":"Овощи и фрукты","kcal":110,"p":7.6,"f":0.6,"c":15,"sr":"Crveni pasulj","brand":"Bonduelle","store":"Maxi, Idea"}'::jsonb),
  ('rs_139', '{"name":"Кукуруза сладкая консерв. (Bonduelle)","cat":"Овощи и фрукты","kcal":73,"p":2.7,"f":1.4,"c":11,"sr":"Kukuruz šećerac","brand":"Bonduelle","store":"Maxi, Idea"}'::jsonb),
  ('rs_140', '{"name":"Брокколи замороженная (Frikom)","cat":"Овощи и фрукты","kcal":28,"p":3.3,"f":0.5,"c":2.8,"sr":"Brokoli","brand":"Frikom","store":"Maxi, Idea"}'::jsonb),
  ('rs_141', '{"name":"Овощная смесь «Прованс» замор. (Frikom)","cat":"Овощи и фрукты","kcal":73,"p":1.4,"f":5,"c":4.3,"sr":"Provansa mešavina povrća","brand":"Frikom","store":"Maxi, Idea"}'::jsonb),
  ('rs_142', '{"name":"Фасоль стручковая замор. (Freshona)","cat":"Овощи и фрукты","kcal":26,"p":1.7,"f":0.2,"c":3.1,"sr":"Boranija","brand":"Freshona","store":"Lidl"}'::jsonb),
  ('rs_143', '{"name":"Шпинат беби (Lidl)","cat":"Овощи и фрукты","kcal":21,"p":3.5,"f":0.1,"c":0.9,"sr":"Baby spanać","brand":"Lidl","store":"Lidl"}'::jsonb),
  ('rs_144', '{"name":"Томаты протёртые (Nectar)","cat":"Овощи и фрукты","kcal":25,"p":1.4,"f":0,"c":3.6,"sr":"Pasirani paradajz","brand":"Nectar","store":"Maxi, Idea"}'::jsonb),
  ('rs_145', '{"name":"Айвар острый (Granny''s Secret)","cat":"Другое","kcal":119,"p":1.7,"f":8.6,"c":7,"sr":"Domaći ajvar ljuti","brand":"Granny''s Secret","store":"Maxi, Idea"}'::jsonb),
  ('rs_146', '{"name":"Айвар домашний мягкий (Premia)","cat":"Другое","kcal":150,"p":2,"f":10.3,"c":12.4,"sr":"Ajvar domaći blagi","brand":"Premia (Maxi)","store":"Maxi"}'::jsonb),
  ('rs_147', '{"name":"Айвар мягкий (Baš Baš)","cat":"Другое","kcal":72,"p":1.3,"f":3.3,"c":7.7,"sr":"Ajvar blagi","brand":"Baš Baš","store":"Maxi, Idea"}'::jsonb),
  ('rs_148', '{"name":"Кетчуп (Polimark)","cat":"Другое","kcal":77,"p":1.1,"f":0.1,"c":18,"u":"ст. л.","ug":15,"sr":"Kečap","brand":"Polimark","store":"Maxi, Idea"}'::jsonb),
  ('rs_149', '{"name":"Кетчуп острый (Polimark)","cat":"Другое","kcal":68,"p":1.2,"f":0.2,"c":15,"sr":"Kečap ljuti","brand":"Polimark","store":"Maxi, Idea"}'::jsonb),
  ('rs_150', '{"name":"Майонез классический (Dijamant)","cat":"Жиры и орехи","kcal":728,"p":1,"f":80,"c":0.9,"sr":"Majonez classic","brand":"Dijamant","store":"Maxi, Idea"}'::jsonb),
  ('rs_151', '{"name":"Майонез «Деликатес» (Polimark)","cat":"Жиры и орехи","kcal":705,"p":1.1,"f":77,"c":2.6,"sr":"Majonez delikates","brand":"Polimark","store":"Maxi, Idea"}'::jsonb),
  ('rs_152', '{"name":"Горчица «Деликатес» (C)","cat":"Другое","kcal":108,"p":4.7,"f":5.5,"c":7.4,"sr":"Senf delikates","brand":"C (Nestlé)","store":"Maxi, Idea"}'::jsonb),
  ('rs_153', '{"name":"Горчица (Polimark)","cat":"Другое","kcal":138,"p":5.2,"f":7.2,"c":13,"sr":"Senf","brand":"Polimark","store":"Maxi, Idea"}'::jsonb),
  ('rs_154', '{"name":"Соевый соус (Polimark)","cat":"Другое","kcal":100,"p":4.3,"f":0.2,"c":19,"sr":"Soja sos","brand":"Polimark","store":"Maxi, Idea"}'::jsonb),
  ('rs_155', '{"name":"Хумус био (Chef Select)","cat":"Другое","kcal":253,"p":7.8,"f":18.9,"c":9.4,"sr":"Bio humus","brand":"Chef Select","store":"Lidl"}'::jsonb),
  ('rs_156', '{"name":"Паштет куриный (Argeta)","cat":"Другое","kcal":309,"p":10,"f":29,"c":2.1,"sr":"Kokošja pašteta","brand":"Argeta","store":"Maxi"}'::jsonb),
  ('rs_157', '{"name":"Паштет из тунца (Argeta)","cat":"Другое","kcal":319,"p":13,"f":28,"c":3.8,"sr":"Pašteta tuna","brand":"Argeta","store":"Maxi, Idea"}'::jsonb),
  ('rs_158', '{"name":"Паштет (Patelina)","cat":"Другое","kcal":290,"p":9.8,"f":27,"c":1.9,"sr":"Patelina pašteta","brand":"Neoplanta Patelina","store":"Maxi, Idea"}'::jsonb),
  ('rs_159', '{"name":"Шоколадная паста Duo (Lino Lada)","cat":"Другое","kcal":540,"p":7,"f":31,"c":57,"sr":"Lino Lada Duo","brand":"Podravka Lino Lada","store":"Idea"}'::jsonb),
  ('rs_160', '{"name":"Нутелла (Ferrero)","cat":"Другое","kcal":533,"p":6,"f":30.7,"c":57.3,"sr":"Nutella","brand":"Ferrero","store":"Maxi, Idea"}'::jsonb),
  ('rs_161', '{"name":"Арахисовая паста (Lucar)","cat":"Жиры и орехи","kcal":647,"p":20.4,"f":58.9,"c":15.7,"sr":"Kikiriki puter","brand":"Lucar","store":"Maxi, Idea"}'::jsonb),
  ('rs_162', '{"name":"Арахисовая паста (Nature''s Promise)","cat":"Жиры и орехи","kcal":632,"p":27,"f":50,"c":13,"sr":"Puter od kikirikija","brand":"Nature''s Promise","store":"Maxi"}'::jsonb),
  ('rs_163', '{"name":"Миндальная паста (Lucar)","cat":"Жиры и орехи","kcal":588,"p":20.3,"f":49,"c":25.2,"sr":"Puter od badema","brand":"Lucar","store":"Maxi, Idea"}'::jsonb),
  ('rs_164', '{"name":"Льняное семя молотое (Lucar)","cat":"Жиры и орехи","kcal":449,"p":21.7,"f":29.2,"c":12.1,"sr":"Mleveni lan","brand":"Lucar","store":"Maxi, Idea"}'::jsonb),
  ('rs_165', '{"name":"Масло подсолнечное (Victoria)","cat":"Жиры и орехи","kcal":900,"p":0,"f":100,"c":0,"sr":"Suncokretovo ulje","brand":"Victoriaoil","store":"Maxi, Idea"}'::jsonb),
  ('rs_166', '{"name":"Смоки (Štark)","cat":"Другое","kcal":521,"p":13,"f":29,"c":50,"u":"пачка 50 г","ug":50,"sr":"Smoki","brand":"Štark","store":"Maxi, Idea"}'::jsonb),
  ('rs_167', '{"name":"Смоки протеиновые (Štark)","cat":"Другое","kcal":512,"p":20,"f":30,"c":37,"sr":"Protein Smoki","brand":"Štark","store":"Maxi, Idea"}'::jsonb),
  ('rs_168', '{"name":"Чипсы классические (Chipsy)","cat":"Другое","kcal":540,"p":7.1,"f":34.6,"c":47.7,"sr":"Chipsy classic","brand":"Chipsy","store":"Maxi, Idea"}'::jsonb),
  ('rs_169', '{"name":"Крекер-соломка Prima (Štark)","cat":"Другое","kcal":412,"p":12,"f":8,"c":73,"sr":"Prima classic","brand":"Štark","store":"Maxi, Idea"}'::jsonb),
  ('rs_170', '{"name":"Печенье Плазма (Bambi)","cat":"Другое","kcal":430,"p":11,"f":12,"c":68,"sr":"Plazma keks","brand":"Bambi","store":"Maxi, Idea"}'::jsonb),
  ('rs_171', '{"name":"Плазма молотая (Bambi)","cat":"Другое","kcal":430,"p":11,"f":12,"c":68,"sr":"Plazma mlevena","brand":"Bambi","store":"Maxi, Idea"}'::jsonb),
  ('rs_172', '{"name":"Бананица (Štark)","cat":"Другое","kcal":370,"p":1.5,"f":7.4,"c":74,"u":"шт","ug":25,"sr":"Bananica","brand":"Štark","store":"Maxi, Idea"}'::jsonb),
  ('rs_173', '{"name":"Шоколад «Najlepše želje» молочный (Štark)","cat":"Другое","kcal":531,"p":9,"f":31,"c":54,"sr":"Najlepše želje","brand":"Štark","store":"Maxi, Idea"}'::jsonb),
  ('rs_174', '{"name":"Шоколад тёмный (Štark)","cat":"Другое","kcal":544,"p":10,"f":40,"c":30,"sr":"Crna čokolada","brand":"Štark","store":"Maxi, Idea"}'::jsonb),
  ('rs_175', '{"name":"Вафли «Наполитанке» какао (Štark)","cat":"Другое","kcal":546,"p":4,"f":31,"c":61,"sr":"Napolitanke kakao krem","brand":"Štark","store":"Maxi, Idea"}'::jsonb),
  ('rs_176', '{"name":"Печенье Jaffa (Crvenka)","cat":"Другое","kcal":378,"p":4.1,"f":9,"c":69,"sr":"Jaffa keks","brand":"Jaffa Crvenka","store":"Maxi, Idea"}'::jsonb),
  ('rs_177', '{"name":"Munchmallow (Jaffa)","cat":"Другое","kcal":416,"p":4.3,"f":16.9,"c":60.5,"sr":"Munchmallow","brand":"Jaffa Crvenka","store":"Maxi, Idea"}'::jsonb),
  ('rs_178', '{"name":"Круассан с шоколадом (Milka)","cat":"Другое","kcal":475,"p":6.3,"f":28,"c":48,"u":"шт","ug":50,"sr":"Choco kroasan","brand":"Milka","store":"Idea"}'::jsonb),
  ('rs_179', '{"name":"Круассан 7 Days Max какао","cat":"Другое","kcal":456,"p":6,"f":28,"c":44,"u":"шт","ug":80,"sr":"7 Days kroasan","brand":"7 Days","store":"Maxi, Idea"}'::jsonb),
  ('rs_180', '{"name":"Протеиновый молочный крем (Imlek)","cat":"Другое","kcal":498,"p":17,"f":36.6,"c":42.5,"sr":"Protein mlečni krem","brand":"Imlek Protein","store":"Maxi, Idea"}'::jsonb),
  ('rs_181', '{"name":"Мороженое-сэндвич Plazma (Frikom)","cat":"Другое","kcal":222,"p":3.4,"f":11,"c":28,"sr":"Plazma sendvič sladoled","brand":"Frikom","store":"Maxi, Idea"}'::jsonb),
  ('rs_182', '{"name":"Кока-кола","cat":"Другое","kcal":42,"p":0,"f":0,"c":10.6,"sr":"Coca-Cola","brand":"Coca-Cola","store":"Maxi, Idea"}'::jsonb),
  ('rs_183', '{"name":"Энергетик Guarana","cat":"Другое","kcal":47,"p":0,"f":0,"c":11.5,"sr":"Guarana","brand":"Guarana","store":"Maxi, Idea"}'::jsonb),
  ('rs_184', '{"name":"Сок апельсиновый (Fruvita)","cat":"Другое","kcal":44,"p":0,"f":0,"c":11,"sr":"Fruvita narandža","brand":"Fruvita","store":"Maxi, Idea"}'::jsonb),
  ('rs_185', '{"name":"Сок яблочный (Nectar Family)","cat":"Другое","kcal":43,"p":0.2,"f":0,"c":10.5,"sr":"Jabuka sok","brand":"Nectar","store":"Maxi, Idea"}'::jsonb),
  ('rs_186', '{"name":"Сок яблочный прямого отжима (Solevita)","cat":"Другое","kcal":45,"p":0.1,"f":0.1,"c":10.4,"sr":"Sok od jabuke","brand":"Solevita","store":"Lidl"}'::jsonb),
  ('rs_187', '{"name":"Айс-латте (Imlek)","cat":"Другое","kcal":60,"p":3.3,"f":1.2,"c":8.9,"sr":"Ice Latte","brand":"Imlek","store":"Maxi, Idea"}'::jsonb),
  ('rs_188', '{"name":"Овсяное молоко Barista (Oaza)","cat":"Другое","kcal":52,"p":0.8,"f":2.9,"c":5.9,"sr":"Oaza Barista ovas","brand":"Imlek Oaza","store":"Maxi, Idea"}'::jsonb),
  ('rs_189', '{"name":"Овсяное молоко для кофе (Nature''s Promise)","cat":"Другое","kcal":60,"p":0.7,"f":3.2,"c":6.9,"sr":"Ovseno mleko za kafu","brand":"Nature''s Promise","store":"Maxi"}'::jsonb),
  ('rs_190', '{"name":"Кофе растворимый 3в1 (Maxi)","cat":"Другое","kcal":420,"p":2.7,"f":7.7,"c":83.7,"u":"пакетик","ug":18,"sr":"Instant kafa 3u1","brand":"Maxi","store":"Maxi"}'::jsonb),
  ('rs_191', '{"name":"Cedevita (порошок)","cat":"Другое","kcal":366,"p":0,"f":0,"c":84,"sr":"Cedevita","brand":"Cedevita","store":"Maxi, Idea"}'::jsonb)
on conflict (id) do update set data = excluded.data;
