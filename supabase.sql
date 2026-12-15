-- Joyería: ejecutar una sola vez en Supabase → SQL Editor → New query → Run.

create table if not exists public.docs (
  id text primary key,          -- 'meta', 'i:<pieza>', 's:<venta>', 'e:<empleado>'
  kind text not null,           -- meta | item | sale | emp
  data jsonb not null,
  updated_at timestamptz not null default now()
);
alter table public.docs enable row level security;
drop policy if exists "dispositivos de la tienda" on public.docs;
create policy "dispositivos de la tienda" on public.docs
  for all to authenticated using (true) with check (true);
grant select, insert, update, delete on public.docs to authenticated;
revoke all on public.docs from anon;

create table if not exists public.counters (key text primary key, n bigint not null default 0);
alter table public.counters enable row level security;

-- Números consecutivos de piezas y recibos, sin repetirse entre dispositivos.
create or replace function public.next_number(k text, floor_n bigint default 0)
returns bigint language plpgsql security definer set search_path = public as $$
declare v bigint;
begin
  if auth.role() <> 'authenticated' then raise exception 'no autorizado'; end if;
  insert into counters(key, n) values (k, greatest(floor_n, 0) + 1)
  on conflict (key) do update set n = greatest(counters.n, floor_n) + 1
  returning n into v;
  return v;
end $$;

-- Registra una venta solo si todas las piezas siguen disponibles (evita vender dos veces).
create or replace function public.commit_sale(sale jsonb, items jsonb)
returns void language plpgsql security invoker set search_path = public as $$
declare it jsonb; cur jsonb;
begin
  for it in select * from jsonb_array_elements(items) loop
    select data into cur from docs where id = 'i:' || (it->>'id') for update;
    if cur is null or cur->>'status' <> 'in'
       or coalesce(nullif(cur->>'qty','')::numeric, 1) < (it->>'take')::numeric then
      raise exception 'NO_DISPONIBLE %', it->>'code';
    end if;
  end loop;
  for it in select * from jsonb_array_elements(items) loop
    update docs set data = it->'data', updated_at = now() where id = 'i:' || (it->>'id');
  end loop;
  insert into docs(id, kind, data) values ('s:' || (sale->>'id'), 'sale', sale);
end $$;

grant execute on function public.next_number(text, bigint) to authenticated;
grant execute on function public.commit_sale(jsonb, jsonb) to authenticated;
revoke execute on function public.next_number(text, bigint) from anon;
revoke execute on function public.commit_sale(jsonb, jsonb) from anon;

-- Cambios en vivo entre dispositivos.
do $$ begin
  alter publication supabase_realtime add table public.docs;
exception when duplicate_object then null; end $$;

-- Fotos de las piezas.
insert into storage.buckets (id, name, public) values ('fotos', 'fotos', true)
on conflict (id) do nothing;
drop policy if exists "subir fotos" on storage.objects;
create policy "subir fotos" on storage.objects
  for insert to authenticated with check (bucket_id = 'fotos');
