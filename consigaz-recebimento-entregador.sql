-- ============================================================
-- RECEBIMENTO NO APP DO ENTREGADOR
-- Rode no Supabase: SQL Editor > New query > cole tudo > Run
-- ============================================================
alter table public.gas_entregas add column if not exists receb jsonb;
drop function if exists public.gas_rider_acao(text,text,text,text,text,double precision,double precision);

create or replace function public.gas_rider_acao(p_token text, p_login text, p_pin text, p_id text,
  p_acao text, p_lat double precision default null, p_lng double precision default null, p_info jsonb default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare a record; t gas_entregas;
begin
  select * into a from gas_rider_auth(p_token, p_login, p_pin);
  if a.loja_id is null then raise exception 'login invalido'; end if;
  select * into t from gas_entregas where loja_id = a.loja_id and id = p_id;
  if t.id is null then raise exception 'entrega nao encontrada'; end if;
  if t.entregador <> '' and t.entregador <> a.nome then raise exception 'entrega de outro entregador'; end if;
  if p_acao = 'aceitar' then
    update gas_entregas set entregador = a.nome,
      status = case when status = 'Pedido recebido' then 'Preparando' else status end, atualizado = now()
      where loja_id = a.loja_id and id = p_id;
  elsif p_acao = 'iniciar' then
    update gas_entregas set entregador = a.nome, status = 'Saiu para entrega',
      lat = coalesce(p_lat, lat), lng = coalesce(p_lng, lng),
      pos_ts = case when p_lat is not null then now() else pos_ts end, atualizado = now()
      where loja_id = a.loja_id and id = p_id and status in ('Pedido recebido','Preparando','Saiu para entrega');
  elsif p_acao = 'posicao' then
    update gas_entregas set lat = p_lat, lng = p_lng, pos_ts = now()
      where loja_id = a.loja_id and id = p_id and status = 'Saiu para entrega';
  elsif p_acao = 'finalizar' then
    update gas_entregas set status = 'Entregue', lat = null, lng = null, atualizado = now(),
      receb = case when p_info is not null then p_info || jsonb_build_object('por', a.nome, 'ts', to_char(now() at time zone 'America/Sao_Paulo','YYYY-MM-DD"T"HH24:MI')) else receb end
      where loja_id = a.loja_id and id = p_id and status <> 'Cancelado';
  else raise exception 'acao invalida'; end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.gas_sync(p_token text, p_nome text, p_entregas jsonb, p_entregadores jsonb, p_rider_token text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_loja uuid; e jsonb; r jsonb;
begin
  if p_token is null or length(p_token) < 20 then raise exception 'token invalido'; end if;
  select id into v_loja from gas_lojas where token = p_token;
  if v_loja is null then
    return '[]'::jsonb;  -- depósito só é criado pelo envio dos dados (gas_erp_put)
  else
    update gas_lojas set nome = coalesce(p_nome, nome),
      rider_token = case when p_rider_token is not null and length(p_rider_token) >= 20 then p_rider_token else rider_token end
      where id = v_loja;
  end if;

  if p_entregadores is not null then
    delete from gas_entregadores where loja_id = v_loja
      and login not in (select lower(x->>'login') from jsonb_array_elements(p_entregadores) x);
    for e in select * from jsonb_array_elements(p_entregadores) loop
      insert into gas_entregadores(loja_id, login, nome, pin_hash)
        values (v_loja, lower(e->>'login'), e->>'nome', crypt(e->>'pin', gen_salt('bf', 6)))
      on conflict (loja_id, login) do update
        set nome = excluded.nome,
            pin_hash = case when gas_entregadores.pin_hash = crypt(e->>'pin', gas_entregadores.pin_hash)
                            then gas_entregadores.pin_hash else excluded.pin_hash end;
    end loop;
  end if;

  for e in select * from jsonb_array_elements(coalesce(p_entregas, '[]'::jsonb)) loop
    insert into gas_entregas(loja_id, id, numero, cliente, telefone, endereco, referencia, itens, total,
                             pagamento, obs, dest_lat, dest_lng, status, entregador, track_token, atualizado)
    values (v_loja, e->>'id', (e->>'numero')::int, e->>'cliente', e->>'telefone', e->>'endereco', e->>'referencia',
            e->>'itens', (e->>'total')::numeric, e->>'pagamento', e->>'obs',
            nullif(e->>'dest_lat','')::double precision, nullif(e->>'dest_lng','')::double precision,
            coalesce(e->>'status','Pedido recebido'), coalesce(e->>'entregador',''), e->>'track_token', now())
    on conflict (loja_id, id) do update set
      numero = excluded.numero, cliente = excluded.cliente, telefone = excluded.telefone,
      endereco = excluded.endereco, referencia = excluded.referencia, itens = excluded.itens,
      total = excluded.total, pagamento = excluded.pagamento, obs = excluded.obs,
      dest_lat = excluded.dest_lat, dest_lng = excluded.dest_lng,
      track_token = coalesce(gas_entregas.track_token, excluded.track_token),
      status = case when gas_rank(excluded.status) >= gas_rank(gas_entregas.status)
                    then excluded.status else gas_entregas.status end,
      entregador = case when excluded.entregador <> '' then excluded.entregador else gas_entregas.entregador end,
      lat = case when excluded.status in ('Entregue','Cancelado') then null else gas_entregas.lat end,
      lng = case when excluded.status in ('Entregue','Cancelado') then null else gas_entregas.lng end,
      atualizado = case when gas_entregas.status is distinct from excluded.status
                         or gas_entregas.entregador is distinct from excluded.entregador
                    then now() else gas_entregas.atualizado end;
  end loop;

  delete from gas_entregas where loja_id = v_loja and status in ('Entregue','Cancelado')
    and atualizado < now() - interval '3 days';

  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'status', status, 'entregador', entregador,
           'lat', lat, 'lng', lng, 'pos_ts', pos_ts, 'track_token', track_token, 'receb', receb)), '[]'::jsonb)
    into r from gas_entregas where loja_id = v_loja and atualizado > now() - interval '2 days';
  return r;
end $$;

revoke all on function public.gas_rider_acao(text,text,text,text,text,double precision,double precision,jsonb) from public;
grant execute on function public.gas_rider_acao(text,text,text,text,text,double precision,double precision,jsonb) to anon, authenticated;
