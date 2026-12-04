// Собирает supabase/serbian-products.sql из supabase/serbian-products.json
// (продукты из сербских магазинов: Maxi, Idea, Lidl и др.; КБЖУ на 100 г).
// Запуск: node scripts/build-serbian.mjs
import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const raw = JSON.parse(readFileSync(join(root, 'supabase/serbian-products.json'), 'utf8'));
const list = Array.isArray(raw) ? raw : raw.products;
const q = s => `'${String(s).replace(/'/g, "''")}'`;

const rows = list.map(({ source, ...data }, i) => {
  const id = 'rs_' + String(i + 1).padStart(3, '0');
  return `  ('products', ${q(id)}, ${q(JSON.stringify(data))}::jsonb)`;
});
writeFileSync(join(root, 'supabase/serbian-products.sql'), `-- Продукты из сербских магазинов (значения на 100 г). Запуск: Supabase → SQL Editor.
-- Можно запускать повторно: уже добавленные продукты не перезаписываются.
insert into public.docs (coll, id, data) values
${rows.join(',\n')}
on conflict (coll, id) do nothing;
`);
console.log(`serbian-products.sql: ${list.length} products`);
