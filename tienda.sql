-- Tienda en línea: ejecutar en Supabase → SQL Editor → New query → Run (después de supabase.sql).
-- Se puede ejecutar otra vez sin perder datos.
-- El público solo puede llamar a las funciones tienda_*: nunca lee la tabla docs, así que no ve costos, ventas, proveedores ni empleados.

create table if not exists public.web_pedidos (
  id uuid primary key default gen_random_uuid(),
  folio text not null unique,
  tipo text not null check (tipo in ('apartado','encargo')),
  estado text not null default 'nuevo' check (estado in ('nuevo','contactado','entregado','cancelado','vencido')),
  nombre text not null,
  tel text not null,
  comentario text not null default '',
  pieza_id text,
  modo text,                       -- 'lay': se apartó la única pieza; 'qty': se restó una de varias
  datos jsonb not null default '{}',
  hasta timestamptz,
  origen text,
  creado timestamptz not null default now(),
  cambio timestamptz not null default now()
);
create index if not exists web_pedidos_estado on public.web_pedidos (tipo, estado);
alter table public.web_pedidos enable row level security;
drop policy if exists "tienda lee pedidos" on public.web_pedidos;
create policy "tienda lee pedidos" on public.web_pedidos for select to authenticated using (true);
revoke all on public.web_pedidos from anon, authenticated;
grant select on public.web_pedidos to authenticated;

create or replace function public.web_num(t text) returns float8 language sql immutable as $$
  select case when t ~ '^\s*-?\d+(\.\d+)?([eE][-+]?\d+)?\s*$' then t::float8 end
$$;

-- Precio de menudeo: la misma cuenta que hace la app de empleados.
create or replace function public.web_precio(d jsonb, m jsonb) returns float8 language plpgsql immutable set search_path = public as $$
declare s jsonb := m->'settings'; st jsonb; fino float8; g float8; r float8; v float8;
begin
  if d->>'mode' = 'fixed' then return coalesce(web_num(d->>'priceMen'), 0); end if;
  select x into st from jsonb_array_elements(m->'stores') x where x->>'id' = d->>'storeId' limit 1;
  st := coalesce(st, m->'stores'->0);
  fino := coalesce(web_num(s->'fine'->'MXN'->>(case when d->>'karat' = '.925' then 'silver' else 'gold' end)), 0);
  g := fino * coalesce(web_num(s->'factor'->>(d->>'karat')), 0)
     + coalesce(web_num(d->>'linea'), web_num(s->'linea'->'MXN'->>(d->>'karat')), 0);
  v := g * (1 + coalesce(web_num(d->>'mkMen'), web_num(st->>'mkMen'), 0) / 100) * coalesce(web_num(d->>'weight'), 0)
     + coalesce(web_num(d->>'laborFixed'), 0) + coalesce(web_num(d->>'stoneValue'), 0);
  r := coalesce(web_num(s->>'roundMXN'), 0);
  if r > 0 then return floor(v / r + 0.5) * r; end if;
  return floor(v * 100 + 0.5) / 100;
end $$;

-- Una pieza se publica si no la ocultaron, no es de ejemplo y tiene foto en línea.
create or replace function public.web_publica(d jsonb) returns boolean language sql immutable as $$
  select coalesce(d->>'web','') <> 'no' and coalesce(d->>'demo','') <> 'true'
     and coalesce(d->>'photo','') like 'https://%' and d->>'status' in ('in','lay')
$$;

create or replace function public.web_origen() returns text language plpgsql stable as $$
declare h json;
begin
  h := nullif(current_setting('request.headers', true), '')::json;
  return md5(coalesce(h->>'cf-connecting-ip', split_part(h->>'x-forwarded-for', ',', 1), 'x'));
exception when others then return 'x';
end $$;

create or replace function public.web_folio(pre text) returns text language plpgsql volatile set search_path = public as $$
declare f text;
begin
  loop
    f := pre || '-' || lpad(floor(random() * 100000)::text, 5, '0');
    exit when not exists (select 1 from web_pedidos where folio = f);
  end loop;
  return f;
end $$;

-- Cierra un apartado y, si toca, regresa la pieza al inventario.
create or replace function public.web_regresa(p web_pedidos, nuevo text, quien text) returns void
language plpgsql security definer set search_path = public as $$
declare d jsonb; c jsonb := '{}'; q float8; ahora timestamptz := clock_timestamp();
begin
  update web_pedidos set estado = nuevo, cambio = ahora where id = p.id;
  if p.pieza_id is null then return; end if;
  select data into d from docs where id = 'i:' || p.pieza_id for update;
  if d is null then return; end if;
  q := coalesce(web_num(d->>'qty'), 1);
  if p.modo = 'lay' then
    if d->>'status' <> 'lay' then return; end if;
    c := jsonb_build_object('status', 'in');
  elsif d->>'status' = 'sold' then
    c := jsonb_build_object('status', 'in', 'qty', 1);
  else
    c := jsonb_build_object('qty', q + 1);
  end if;
  update docs set updated_at = ahora, data = d || c || jsonb_build_object(
    'updatedAt', floor(extract(epoch from ahora) * 1000),
    'history', jsonb_build_array(jsonb_build_object('t', to_char(ahora at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'), 'u', quien,
      'what', 'Apartado ' || p.folio || ' ' || nuevo || ': regresó al inventario')) || coalesce(d->'history', '[]'))
  where id = 'i:' || p.pieza_id;
end $$;

create or replace function public.web_vencer() returns void language plpgsql security definer set search_path = public as $$
declare p web_pedidos;
begin
  for p in select * from web_pedidos where tipo = 'apartado' and estado in ('nuevo','contactado') and hasta < now() for update skip locked loop
    perform web_regresa(p, 'vencido', 'Tienda en línea');
  end loop;
end $$;

create or replace function public.web_horas(m jsonb) returns float8 language sql immutable set search_path = public as $$
  select least(greatest(coalesce(web_num(m->'settings'->'web'->>'horas'), 48), 1), 720)
$$;

-- ===== Lo único que puede usar el público =====

create or replace function public.tienda_catalogo() returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare m jsonb; r jsonb;
begin
  perform web_vencer();
  select data into m from docs where id = 'meta';
  if m is null then return jsonb_build_object('horas', 48, 'whatsapp', '', 'piezas', '[]'::jsonb); end if;
  select coalesce(jsonb_agg(x.j order by x.creada desc), '[]') into r from (
    select d.data->>'created' as creada, jsonb_build_object(
      'id', d.data->>'id', 'n', d.data->>'name', 'c', d.data->>'category', 'k', d.data->>'karat', 'm', d.data->>'metal',
      'g', web_num(d.data->>'weight'), 'x', coalesce(d.data->>'size',''), 'foto', d.data->>'photo', 'p', web_precio(d.data, m),
      'e', case when d.data->>'status' = 'in' then least(greatest(coalesce(web_num(d.data->>'qty'), 1), 0), 5) else 0 end,
      'd', case when coalesce(d.data->>'stoneType','') in ('','Ninguna') then '' else
        concat_ws(', ', d.data->>'stoneType', nullif(d.data->>'stoneCarat','') || ' ct', nullif(d.data->>'stoneColor',''), nullif(d.data->>'stoneShape','')) end,
      'cert', concat_ws(' ', nullif(d.data->>'stoneLab',''), nullif(d.data->>'stoneCert',''))) as j
    from docs d where d.kind = 'item' and web_publica(d.data)) x
  where (x.j->>'p')::float8 > 0;
  return jsonb_build_object('horas', web_horas(m), 'whatsapp', coalesce(m->'settings'->'web'->>'whatsapp', ''), 'piezas', r);
end $$;

create or replace function public.tienda_apartar(pieza text, nombre text, tel text, comentario text default '') returns jsonb
language plpgsql volatile security definer set search_path = public as $$
#variable_conflict use_variable
declare d jsonb; m jsonb; q float8; md text; t text := regexp_replace(coalesce(tel,''), '\D', '', 'g'); o text := web_origen(); n web_pedidos; ahora timestamptz := clock_timestamp(); pr float8;
begin
  nombre := trim(coalesce(nombre,''));
  if length(nombre) not between 2 and 80 or length(t) not between 10 and 15 or length(coalesce(comentario,'')) > 600 then raise exception 'DATOS'; end if;
  t := right(t, case when length(t) in (12,13) and t like '52%' then 10 else 15 end);
  perform web_vencer();
  perform pg_advisory_xact_lock(hashtext('apartar' || t));
  if (select count(*) from web_pedidos w where w.tipo = 'apartado' and w.estado in ('nuevo','contactado') and w.tel = t) >= 3
     or (select count(*) from web_pedidos w where w.tipo = 'apartado' and w.origen = o and w.creado > now() - interval '1 day') >= 8 then raise exception 'LIMITE'; end if;
  select data into m from docs where id = 'meta';
  select data into d from docs where id = 'i:' || pieza and kind = 'item' for update;
  if d is null or not web_publica(d) or d->>'status' <> 'in' then raise exception 'NO_DISPONIBLE'; end if;
  pr := web_precio(d, m);
  if pr <= 0 then raise exception 'NO_DISPONIBLE'; end if;
  q := coalesce(web_num(d->>'qty'), 1);
  if q < 1 then raise exception 'NO_DISPONIBLE'; end if;
  md := case when q > 1 then 'qty' else 'lay' end;
  insert into web_pedidos (folio, tipo, nombre, tel, comentario, pieza_id, modo, hasta, origen, datos)
  values (web_folio('JJ'), 'apartado', nombre, t, coalesce(comentario,''), pieza, md, ahora + web_horas(m) * interval '1 hour', o,
    jsonb_build_object('pieza', d->>'name', 'codigo', d->>'code', 'foto', d->>'photo', 'tienda', d->>'storeId', 'precio', pr))
  returning * into n;
  update docs set updated_at = ahora, data = d
    || case when md = 'qty' then jsonb_build_object('qty', q - 1) else jsonb_build_object('status', 'lay') end
    || jsonb_build_object('updatedAt', floor(extract(epoch from ahora) * 1000),
      'history', jsonb_build_array(jsonb_build_object('t', to_char(ahora at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'), 'u', 'Tienda en línea',
        'what', 'Apartada en línea, folio ' || n.folio)) || coalesce(d->'history', '[]'))
  where id = 'i:' || pieza;
  return jsonb_build_object('id', n.id, 'folio', n.folio, 'hasta', n.hasta, 'precio', pr);
end $$;

create or replace function public.tienda_cancelar(pedido uuid) returns void language plpgsql volatile security definer set search_path = public as $$
declare p web_pedidos;
begin
  select * into p from web_pedidos where id = pedido and tipo = 'apartado' and estado in ('nuevo','contactado') for update;
  if found then perform web_regresa(p, 'cancelado', 'Cliente en línea'); end if;
end $$;

create or replace function public.tienda_encargo(nombre text, tel text, comentario text, datos jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
#variable_conflict use_variable
declare t text := regexp_replace(coalesce(tel,''), '\D', '', 'g'); o text := web_origen(); n web_pedidos;
begin
  nombre := trim(coalesce(nombre,''));
  if length(nombre) not between 2 and 80 or length(t) not between 10 and 15 or length(coalesce(comentario,'')) > 2000
     or jsonb_typeof(datos) is distinct from 'object' or length(datos::text) > 3000 then raise exception 'DATOS'; end if;
  t := right(t, case when length(t) in (12,13) and t like '52%' then 10 else 15 end);
  if (select count(*) from web_pedidos w where w.tipo = 'encargo' and w.creado > now() - interval '1 day' and (w.origen = o or w.tel = t)) >= 5 then raise exception 'LIMITE'; end if;
  insert into web_pedidos (folio, tipo, nombre, tel, comentario, datos, origen)
  values (web_folio('EN'), 'encargo', nombre, t, coalesce(comentario,''), datos, o) returning * into n;
  return jsonb_build_object('id', n.id, 'folio', n.folio);
end $$;

-- ===== Para la app de empleados =====

create or replace function public.web_cerrar(pedido uuid, nuevo text, quien text) returns void language plpgsql volatile security definer set search_path = public as $$
declare p web_pedidos;
begin
  if auth.role() is distinct from 'authenticated' then raise exception 'no autorizado'; end if;
  select * into p from web_pedidos where id = pedido for update;
  if not found or p.estado not in ('nuevo','contactado') then raise exception 'YA_CERRADO'; end if;
  if nuevo = 'contactado' then update web_pedidos set estado = nuevo, cambio = now() where id = p.id;
  elsif nuevo in ('entregado','cancelado') then perform web_regresa(p, nuevo, left(coalesce(quien,''), 60));
  else raise exception 'DATOS'; end if;
end $$;

-- ===== Imágenes de los encargos: privadas; el cliente solo puede subirlas a su encargo recién creado =====

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('encargos', 'encargos', false, 5242880, array['image/jpeg']) on conflict (id) do nothing;

create or replace function public.web_puede_subir(ruta text) returns boolean language plpgsql stable security definer set search_path = public as $$
begin
  return ruta ~ '^[0-9a-f-]{36}/[1-6]\.jpg$' and exists (select 1 from web_pedidos
    where id::text = split_part(ruta, '/', 1) and tipo = 'encargo' and creado > now() - interval '20 minutes');
end $$;
drop policy if exists "cliente sube a su encargo" on storage.objects;
create policy "cliente sube a su encargo" on storage.objects for insert to anon
  with check (bucket_id = 'encargos' and public.web_puede_subir(name));
drop policy if exists "tienda ve encargos" on storage.objects;
create policy "tienda ve encargos" on storage.objects for select to authenticated using (bucket_id = 'encargos');

-- ===== Permisos =====

do $$ declare f text; begin
  foreach f in array array['web_num(text)','web_precio(jsonb,jsonb)','web_publica(jsonb)','web_origen()','web_folio(text)','web_regresa(web_pedidos,text,text)',
    'web_vencer()','web_horas(jsonb)','web_cerrar(uuid,text,text)','web_puede_subir(text)','tienda_catalogo()','tienda_apartar(text,text,text,text)',
    'tienda_cancelar(uuid)','tienda_encargo(text,text,text,jsonb)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon, authenticated';
  end loop;
  foreach f in array array['tienda_catalogo()','tienda_apartar(text,text,text,text)','tienda_cancelar(uuid)','tienda_encargo(text,text,text,jsonb)'] loop
    execute 'grant execute on function public.' || f || ' to anon, authenticated';
  end loop;
end $$;
grant execute on function public.web_cerrar(uuid, text, text) to authenticated;
grant execute on function public.web_puede_subir(text) to anon;

do $$ begin alter publication supabase_realtime add table public.web_pedidos;
exception when duplicate_object then null; end $$;
notify pgrst, 'reload schema';
