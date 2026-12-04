// Собирает supabase/setup.sql = schema.sql + справочник продуктов
// (supabase/products.json и supabase/serbian-products.json).
// Запуск: node scripts/build-setup.mjs
import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = f => JSON.parse(readFileSync(join(root, f), 'utf8'));
const schema = readFileSync(join(root, 'supabase/schema.sql'), 'utf8');
const q = s => `'${String(s).replace(/'/g, "''")}'`;

const base = read('supabase/products.json').map(({ id, ...data }) => ({ id, data }));
const rsRaw = read('supabase/serbian-products.json');
const rs = (Array.isArray(rsRaw) ? rsRaw : rsRaw.products)
  .map(({ source, ...data }, i) => ({ id: 'rs_' + String(i + 1).padStart(3, '0'), data }));
const all = [...base, ...rs];
if (new Set(all.map(p => p.id)).size !== all.length) throw new Error('duplicate product ids');

const rows = all.map(({ id, data }) => `  (${q(id)}, ${q(JSON.stringify(data))}::jsonb)`);
const seed = `
-- 6. Справочник продуктов (значения на 100 г): ${base.length} базовых и ${rs.length} из сербских магазинов.
-- Новый пользователь при первом входе получает свою копию и дальше правит её как хочет.
insert into public.catalog (id, data) values
${rows.join(',\n')}
on conflict (id) do update set data = excluded.data;
`;
writeFileSync(join(root, 'supabase/setup.sql'), schema + seed);
console.log(`setup.sql: ${base.length} + ${rs.length} products`);
