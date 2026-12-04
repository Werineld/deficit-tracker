// Собирает supabase/setup.sql = schema.sql + стартовый список продуктов.
// Запуск: node scripts/build-setup.mjs
import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const schema = readFileSync(join(root, 'supabase/schema.sql'), 'utf8');
const products = JSON.parse(readFileSync(join(root, 'supabase/products.json'), 'utf8'));
const q = s => `'${String(s).replace(/'/g, "''")}'`;

const rows = products.map(({ id, ...data }) => `  ('products', ${q(id)}, ${q(JSON.stringify(data))}::jsonb)`);
const seed = `
-- Стартовые продукты (значения на 100 г). Уже существующие не перезаписываются.
insert into public.docs (coll, id, data) values
${rows.join(',\n')}
on conflict (coll, id) do nothing;
`;
writeFileSync(join(root, 'supabase/setup.sql'), schema + seed);
console.log(`setup.sql: ${products.length} products`);
