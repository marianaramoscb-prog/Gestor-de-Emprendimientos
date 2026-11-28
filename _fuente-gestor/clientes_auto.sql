-- Clientes automáticos desde presupuestos y reservas (28/11/2026). Migración "clientes_automaticos".
-- 1) Al guardar un presupuesto o una reserva sin cliente vinculado, se busca un cliente del mismo
--    asesor en el mismo proyecto (por teléfono, después email, después nombre) y si no hay se crea.
--    El cliente queda a nombre del usuario que lo cargó (asesor_id / asesor).
-- 2) Cada usuario ve solo sus clientes; el admin (rol admin) y los perfiles con "clientes_ver_todos" ven todos.

create or replace function public.cliente_de_contacto(p_nombre text, p_contacto text, p_proyecto uuid, p_origen text)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_nombre text := btrim(coalesce(p_nombre, ''));
  v_email text := lower(coalesce(substring(coalesce(p_contacto, '') from '[^\s·,;]+@[^\s·,;]+'), ''));
  v_tel text := btrim(regexp_replace(regexp_replace(coalesce(p_contacto, ''), '[^\s·,;]+@[^\s·,;]+', '', 'g'), '\s*·\s*', ' ', 'g'));
  v_dig text; v_id uuid;
begin
  if v_nombre = '' or auth.uid() is null or not public.es_agente() then return null; end if;
  v_dig := right(regexp_replace(v_tel, '\D', '', 'g'), 8);
  if length(v_dig) < 8 then v_dig := ''; end if;
  select id into v_id from public.clientes c
   where c.asesor_id = auth.uid() and c.proyecto_id is not distinct from p_proyecto
     and ((v_dig <> '' and right(regexp_replace(c.telefono, '\D', '', 'g'), 8) = v_dig)
       or (v_email <> '' and lower(c.email) = v_email))
   order by c.actualizado desc limit 1;
  if v_id is null and v_dig = '' and v_email = '' then
    select id into v_id from public.clientes c
     where c.asesor_id = auth.uid() and c.proyecto_id is not distinct from p_proyecto and lower(btrim(c.nombre)) = lower(v_nombre)
     order by c.actualizado desc limit 1;
  end if;
  if v_id is null then
    insert into public.clientes(proyecto_id, nombre, telefono, email, origen, estado, asesor_id)
    values (p_proyecto, left(v_nombre, 200), v_tel, v_email, p_origen, 'contactado', auth.uid())
    returning id into v_id;
  else
    update public.clientes set telefono = case when telefono = '' then v_tel else telefono end,
                               email = case when email = '' then v_email else email end, actualizado = now()
     where id = v_id;
  end if;
  return v_id;
end $$;
revoke all on function public.cliente_de_contacto(text, text, uuid, text) from public, anon;
grant execute on function public.cliente_de_contacto(text, text, uuid, text) to authenticated;

create or replace function public.crear_presupuesto(p jsonb)
 returns presupuestos language plpgsql set search_path to 'public' as $function$
declare r public.presupuestos; yo public.perfiles; cli uuid := nullif(p->>'cliente_id','')::uuid;
begin
  perform public.exigir_agente();
  select * into yo from public.perfiles where id = auth.uid();
  if cli is null then cli := public.cliente_de_contacto(p->>'cliente', p->>'contacto', (p->>'proyecto_id')::uuid, 'Presupuesto'); end if;
  insert into public.presupuestos(proyecto_id, cliente_id, fecha, cliente, contacto, vigencia, estado, cond, items, notas, asesor_id, asesor)
  values ((p->>'proyecto_id')::uuid, cli, coalesce((p->>'fecha')::date, current_date), coalesce(p->>'cliente',''), coalesce(p->>'contacto',''), (p->>'vigencia')::date, 'abierto',
          coalesce(p->'cond','{}'::jsonb), coalesce(p->'items','[]'::jsonb), coalesce(p->>'notas',''), auth.uid(),
          jsonb_build_object('nombre', public.mi_nombre(), 'telefono', yo.telefono, 'email', yo.email))
  returning * into r;
  if r.cliente_id is not null then
    update public.clientes set estado = case when estado in ('nuevo','contactado','visita') then 'negociacion' else estado end, actualizado = now() where id = r.cliente_id;
    insert into public.seguimientos(cliente_id, tipo, texto) values (r.cliente_id, 'nota', 'Se le armó el presupuesto CB-' || lpad(r.nro::text,4,'0') || ': ' || (select string_agg(x->>'codigo', ', ') from jsonb_array_elements(r.items) x));
  end if;
  perform public.registrar('Presupuesto CB-' || lpad(r.nro::text,4,'0') || ' para ' || coalesce(nullif(r.cliente,''),'sin cliente') || ': ' ||
    (select string_agg(x->>'codigo', ', ') from jsonb_array_elements(r.items) x), null, r.proyecto_id);
  return r;
end $function$;

create or replace function public.reservar(p_ids text[], d jsonb, p_presu uuid default null)
 returns void language plpgsql set search_path to 'public' as $function$
declare u public.unidades; pr public.presupuestos; nro text := ''; cli uuid := nullif(d->>'cliente_id','')::uuid; pid uuid;
begin
  perform public.exigir_agente();
  if p_presu is not null then select * into pr from public.presupuestos where id = p_presu; if found then nro := 'CB-' || lpad(pr.nro::text,4,'0'); cli := coalesce(cli, pr.cliente_id); end if; end if;
  if (select count(*) from public.unidades where id = any(p_ids)) <> coalesce(array_length(p_ids,1),0) then raise exception 'Alguna unidad no existe'; end if;
  if (select count(distinct proyecto_id) from public.unidades where id = any(p_ids)) > 1 then raise exception 'Las unidades tienen que ser del mismo proyecto'; end if;
  for u in select * from public.unidades where id = any(p_ids) order by id for update loop
    if u.estado <> 'disponible' then raise exception 'La unidad % ya no está disponible', u.codigo; end if;
    pid := u.proyecto_id;
  end loop;
  if cli is null then cli := public.cliente_de_contacto(d->>'cliente', d->>'contacto', pid, 'Reserva'); end if;
  for u in select * from public.unidades where id = any(p_ids) order by orden loop
    insert into public.reservas(proyecto_id, cliente_id, fecha, unidad_id, codigo, cliente, contacto, precio, sena, vence, estado, presupuesto_id, presupuesto_nro, notas, documento, asesor_id, asesor)
    values (u.proyecto_id, cli, coalesce((d->>'fecha')::date, current_date), u.id, u.codigo, coalesce(d->>'cliente',''), coalesce(d->>'contacto',''), u.precio,
            coalesce(nullif(d->>'sena','')::numeric,0), (d->>'vence')::date, 'activa', p_presu, nro, coalesce(d->>'notas',''), d->'documento', auth.uid(), public.mi_nombre());
    update public.unidades set estado = 'reservado', cliente = coalesce(d->>'cliente',''), actualizado = now(), actualizado_por = auth.uid() where id = u.id;
    perform public.registrar('Reserva de ' || u.codigo || ' para ' || coalesce(d->>'cliente','') || case when nro <> '' then ' (presupuesto ' || nro || ')' else '' end, u.id, u.proyecto_id);
  end loop;
  if p_presu is not null then update public.presupuestos set estado = 'aceptado' where id = p_presu; end if;
  if cli is not null then
    update public.clientes set estado = 'reservo', actualizado = now() where id = cli and estado <> 'compro';
    insert into public.seguimientos(cliente_id, tipo, texto) values (cli, 'nota', 'Reservó ' || (select string_agg(codigo, ', ') from public.unidades where id = any(p_ids)));
  end if;
end $function$;

-- Visibilidad: propios, o todos si es admin o tiene "clientes_ver_todos"
drop policy if exists cli_ver on public.clientes;
create policy cli_ver on public.clientes for select to authenticated
  using (public.es_agente() and public.ve_proyecto(proyecto_id) and (public.es_admin() or public.mi_permiso('clientes_ver_todos') or asesor_id = auth.uid()));
drop policy if exists cli_editar on public.clientes;
create policy cli_editar on public.clientes for update to authenticated
  using (public.es_agente() and public.ve_proyecto(proyecto_id) and public.mi_permiso('clientes_cargar') and (public.es_admin() or public.mi_permiso('clientes_ver_todos') or asesor_id = auth.uid()))
  with check (public.es_agente() and public.ve_proyecto(proyecto_id) and public.mi_permiso('clientes_cargar'));
