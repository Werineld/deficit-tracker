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

-- Стартовые продукты (значения на 100 г). Уже существующие не перезаписываются.
insert into public.docs (coll, id, data) values
  ('products', 'chicken', '{"name":"Куриная грудка (сырая)","cat":"Мясо и рыба","kcal":113,"p":23.6,"f":1.9,"c":0.4}'::jsonb),
  ('products', 'chicken-b', '{"name":"Куриная грудка (варёная)","cat":"Мясо и рыба","kcal":137,"p":29.8,"f":1.8,"c":0.5}'::jsonb),
  ('products', 'turkey', '{"name":"Индейка, филе (сырое)","cat":"Мясо и рыба","kcal":114,"p":24,"f":1.6,"c":0}'::jsonb),
  ('products', 'beef', '{"name":"Говядина постная (сырая)","cat":"Мясо и рыба","kcal":158,"p":22.2,"f":7.1,"c":0}'::jsonb),
  ('products', 'pork', '{"name":"Свинина, вырезка (сырая)","cat":"Мясо и рыба","kcal":142,"p":19.4,"f":7.1,"c":0}'::jsonb),
  ('products', 'pollock', '{"name":"Минтай (сырой)","cat":"Мясо и рыба","kcal":72,"p":15.9,"f":0.9,"c":0}'::jsonb),
  ('products', 'salmon', '{"name":"Лосось (сырой)","cat":"Мясо и рыба","kcal":208,"p":20.4,"f":13.4,"c":0}'::jsonb),
  ('products', 'tuna', '{"name":"Тунец в собственном соку","cat":"Мясо и рыба","kcal":96,"p":22,"f":1,"c":0}'::jsonb),
  ('products', 'shrimp', '{"name":"Креветки варёные","cat":"Мясо и рыба","kcal":95,"p":18.9,"f":2.2,"c":0}'::jsonb),
  ('products', 'doctor', '{"name":"Колбаса варёная «Докторская»","cat":"Мясо и рыба","kcal":257,"p":12.8,"f":22.2,"c":1.5}'::jsonb),
  ('products', 'egg', '{"name":"Яйцо куриное","cat":"Молочное и яйца","kcal":157,"p":12.7,"f":11.5,"c":0.7,"u":"шт","ug":55}'::jsonb),
  ('products', 'eggwhite', '{"name":"Яичный белок","cat":"Молочное и яйца","kcal":44,"p":11.1,"f":0,"c":0,"u":"белок","ug":33}'::jsonb),
  ('products', 'cottage5', '{"name":"Творог 5%","cat":"Молочное и яйца","kcal":121,"p":17.2,"f":5,"c":1.8}'::jsonb),
  ('products', 'cottage0', '{"name":"Творог 0%","cat":"Молочное и яйца","kcal":71,"p":16.5,"f":0,"c":1.3}'::jsonb),
  ('products', 'greek', '{"name":"Греческий йогурт 2%","cat":"Молочное и яйца","kcal":66,"p":9,"f":2,"c":3.5}'::jsonb),
  ('products', 'milk', '{"name":"Молоко 2,5%","cat":"Молочное и яйца","kcal":52,"p":2.8,"f":2.5,"c":4.7,"u":"стакан","ug":250}'::jsonb),
  ('products', 'kefir', '{"name":"Кефир 1%","cat":"Молочное и яйца","kcal":40,"p":2.8,"f":1,"c":4,"u":"стакан","ug":250}'::jsonb),
  ('products', 'cheese', '{"name":"Сыр твёрдый «Российский»","cat":"Молочное и яйца","kcal":363,"p":24.1,"f":29.5,"c":0.3,"u":"ломтик","ug":20}'::jsonb),
  ('products', 'mozz', '{"name":"Моцарелла","cat":"Молочное и яйца","kcal":280,"p":22,"f":22,"c":2,"u":"шарик","ug":125}'::jsonb),
  ('products', 'sourcream', '{"name":"Сметана 15%","cat":"Молочное и яйца","kcal":162,"p":2.6,"f":15,"c":3,"u":"ст. л.","ug":20}'::jsonb),
  ('products', 'buckwheat', '{"name":"Гречка (сухая)","cat":"Крупы и хлеб","kcal":313,"p":12.6,"f":3.3,"c":62.1}'::jsonb),
  ('products', 'buckwheat-b', '{"name":"Гречка (варёная)","cat":"Крупы и хлеб","kcal":110,"p":4.2,"f":1.1,"c":21.3}'::jsonb),
  ('products', 'rice', '{"name":"Рис белый (сухой)","cat":"Крупы и хлеб","kcal":344,"p":6.7,"f":0.7,"c":78.9}'::jsonb),
  ('products', 'rice-b', '{"name":"Рис белый (варёный)","cat":"Крупы и хлеб","kcal":116,"p":2.2,"f":0.5,"c":24.9}'::jsonb),
  ('products', 'oats', '{"name":"Овсяные хлопья (сухие)","cat":"Крупы и хлеб","kcal":352,"p":12.3,"f":6.2,"c":61.8}'::jsonb),
  ('products', 'pasta', '{"name":"Макароны из твёрдых сортов (сухие)","cat":"Крупы и хлеб","kcal":344,"p":12,"f":1.5,"c":70}'::jsonb),
  ('products', 'bulgur', '{"name":"Булгур (сухой)","cat":"Крупы и хлеб","kcal":342,"p":12.3,"f":1.3,"c":75.9}'::jsonb),
  ('products', 'lentils', '{"name":"Чечевица (сухая)","cat":"Крупы и хлеб","kcal":295,"p":24,"f":1.5,"c":46.3}'::jsonb),
  ('products', 'bread-w', '{"name":"Хлеб цельнозерновой","cat":"Крупы и хлеб","kcal":247,"p":13,"f":3.4,"c":41,"u":"ломтик","ug":35}'::jsonb),
  ('products', 'bread', '{"name":"Хлеб белый","cat":"Крупы и хлеб","kcal":265,"p":7.6,"f":3.2,"c":49,"u":"ломтик","ug":30}'::jsonb),
  ('products', 'crisp', '{"name":"Хлебцы цельнозерновые","cat":"Крупы и хлеб","kcal":300,"p":11,"f":3,"c":57,"u":"шт","ug":10}'::jsonb),
  ('products', 'potato', '{"name":"Картофель","cat":"Овощи и фрукты","kcal":77,"p":2,"f":0.4,"c":16.3,"u":"шт","ug":100}'::jsonb),
  ('products', 'beans', '{"name":"Фасоль красная консервированная","cat":"Овощи и фрукты","kcal":95,"p":6.7,"f":0.3,"c":17}'::jsonb),
  ('products', 'broccoli', '{"name":"Брокколи","cat":"Овощи и фрукты","kcal":34,"p":2.8,"f":0.4,"c":6.6}'::jsonb),
  ('products', 'cabbage', '{"name":"Капуста белокочанная","cat":"Овощи и фрукты","kcal":27,"p":1.8,"f":0.1,"c":4.7}'::jsonb),
  ('products', 'cucumber', '{"name":"Огурец","cat":"Овощи и фрукты","kcal":15,"p":0.8,"f":0.1,"c":2.8,"u":"шт","ug":100}'::jsonb),
  ('products', 'tomato', '{"name":"Помидор","cat":"Овощи и фрукты","kcal":20,"p":1.1,"f":0.2,"c":3.7,"u":"шт","ug":120}'::jsonb),
  ('products', 'carrot', '{"name":"Морковь","cat":"Овощи и фрукты","kcal":35,"p":1.3,"f":0.1,"c":6.9}'::jsonb),
  ('products', 'banana', '{"name":"Банан (без кожуры)","cat":"Овощи и фрукты","kcal":96,"p":1.5,"f":0.5,"c":21,"u":"шт","ug":120}'::jsonb),
  ('products', 'apple', '{"name":"Яблоко","cat":"Овощи и фрукты","kcal":47,"p":0.4,"f":0.4,"c":9.8,"u":"шт","ug":160}'::jsonb),
  ('products', 'orange', '{"name":"Апельсин","cat":"Овощи и фрукты","kcal":43,"p":0.9,"f":0.2,"c":8.1,"u":"шт","ug":150}'::jsonb),
  ('products', 'avocado', '{"name":"Авокадо","cat":"Овощи и фрукты","kcal":160,"p":2,"f":14.7,"c":8.5,"u":"шт","ug":150}'::jsonb),
  ('products', 'olive', '{"name":"Оливковое масло","cat":"Жиры и орехи","kcal":898,"p":0,"f":99.8,"c":0,"u":"ст. л.","ug":10}'::jsonb),
  ('products', 'butter', '{"name":"Масло сливочное 82,5%","cat":"Жиры и орехи","kcal":748,"p":0.5,"f":82.5,"c":0.8,"u":"ч. л.","ug":5}'::jsonb),
  ('products', 'pb', '{"name":"Арахисовая паста","cat":"Жиры и орехи","kcal":588,"p":25,"f":50,"c":20,"u":"ст. л.","ug":20}'::jsonb),
  ('products', 'walnut', '{"name":"Грецкий орех","cat":"Жиры и орехи","kcal":654,"p":15.2,"f":65.2,"c":7}'::jsonb),
  ('products', 'almond', '{"name":"Миндаль","cat":"Жиры и орехи","kcal":609,"p":18.6,"f":53.7,"c":13}'::jsonb),
  ('products', 'whey', '{"name":"Протеин сывороточный (порошок)","cat":"Другое","kcal":380,"p":75,"f":5,"c":8,"u":"скуп","ug":30}'::jsonb),
  ('products', 'honey', '{"name":"Мёд","cat":"Другое","kcal":329,"p":0.8,"f":0,"c":80.3,"u":"ч. л.","ug":8}'::jsonb),
  ('products', 'sugar', '{"name":"Сахар","cat":"Другое","kcal":399,"p":0,"f":0,"c":99.7,"u":"ч. л.","ug":5}'::jsonb),
  ('products', 'choc', '{"name":"Шоколад горький 70%","cat":"Другое","kcal":539,"p":6.2,"f":35.4,"c":48.2,"u":"долька","ug":5}'::jsonb),
  ('products', 'mayo', '{"name":"Майонез 67%","cat":"Другое","kcal":627,"p":1,"f":67,"c":3,"u":"ст. л.","ug":15}'::jsonb),
  ('products', 'ketchup', '{"name":"Кетчуп","cat":"Другое","kcal":93,"p":1.8,"f":1,"c":22,"u":"ст. л.","ug":15}'::jsonb)
on conflict (coll, id) do nothing;
