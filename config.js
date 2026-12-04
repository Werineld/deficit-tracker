// Адрес проекта Supabase и его публичный ключ (anon / publishable).
// Это не секрет: такой ключ всегда виден в браузере, данные защищают правила доступа в базе
// (см. supabase/schema.sql). Секретный ключ (service_role / secret) сюда класть НЕЛЬЗЯ.
window.TRACKER_CONFIG = {
  supabaseUrl: 'https://YOUR_PROJECT.supabase.co',
  supabaseAnonKey: 'YOUR_ANON_KEY'
};
