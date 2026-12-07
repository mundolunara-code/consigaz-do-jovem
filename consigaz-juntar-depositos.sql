-- ============================================================
-- CORREÇÃO: juntar os 2 depósitos em 1 + impedir duplicar de novo
-- Rode UMA VEZ no Supabase: SQL Editor > New query > cole tudo > Run
-- ============================================================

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
           'lat', lat, 'lng', lng, 'pos_ts', pos_ts, 'track_token', track_token)), '[]'::jsonb)
    into r from gas_entregas where loja_id = v_loja and atualizado > now() - interval '2 days';
  return r;
end $$;

create or replace function public.gas_erp_put(p_token text, p_nome text, p_dados jsonb, p_base int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_loja uuid; v_atual int; v_novo int;
begin
  if p_token is null or length(p_token) < 20 then raise exception 'token invalido'; end if;
  select id into v_loja from gas_lojas where token = p_token;
  if v_loja is null then
    if p_base is not null then raise exception 'deposito_removido'; end if;
    insert into gas_lojas(token, nome) values (p_token, p_nome) returning id into v_loja;
  end if;
  select versao into v_atual from gas_erp_dados where loja_id = v_loja for update;
  if v_atual is null then
    if p_base is not null then raise exception 'deposito_removido'; end if;
    insert into gas_erp_dados(loja_id, versao, dados) values (v_loja, 1, p_dados);
    return jsonb_build_object('ok', true, 'versao', 1);
  end if;
  if coalesce(p_base, -1) <> v_atual then
    return jsonb_build_object('ok', false, 'versao', v_atual,
      'dados', (select dados from gas_erp_dados where loja_id = v_loja));
  end if;
  v_novo := v_atual + 1;
  if v_novo % 20 = 0 then
    insert into gas_erp_backup(loja_id, versao, dados) select loja_id, versao, dados from gas_erp_dados where loja_id = v_loja;
    delete from gas_erp_backup where loja_id = v_loja and id not in
      (select id from gas_erp_backup where loja_id = v_loja order by id desc limit 30);
  end if;
  update gas_erp_dados set versao = v_novo, dados = p_dados, atualizado = now() where loja_id = v_loja;
  return jsonb_build_object('ok', true, 'versao', v_novo);
end $$;

-- Junta: o depósito com mais clientes+vendas fica; do outro, traz o que falta
do $$
declare principal uuid; extra uuid; dp jsonb; de jsonb; it jsonb; col text;
begin
  select loja_id into principal from gas_erp_dados
    order by jsonb_array_length(coalesce(dados->'vendas','[]'::jsonb)) + jsonb_array_length(coalesce(dados->'clientes','[]'::jsonb)) desc, versao desc limit 1;
  for extra in select loja_id from gas_erp_dados where loja_id <> principal loop
    select dados into dp from gas_erp_dados where loja_id = principal;
    select dados into de from gas_erp_dados where loja_id = extra;
    -- usuários: traz quem não existe (pelo login)
    for it in select * from jsonb_array_elements(coalesce(de->'usuarios','[]'::jsonb)) loop
      if not exists (select 1 from jsonb_array_elements(coalesce(dp->'usuarios','[]'::jsonb)) x where lower(x->>'login') = lower(it->>'login')) then
        dp := jsonb_set(dp, '{usuarios}', coalesce(dp->'usuarios','[]'::jsonb) || jsonb_build_array(it));
      end if;
    end loop;
    -- clientes, vendas, contas, fornecedores: traz o que não existe (pelo id)
    foreach col in array array['clientes','vendas','contas','fornecedores'] loop
      for it in select * from jsonb_array_elements(coalesce(de->col,'[]'::jsonb)) loop
        if not exists (select 1 from jsonb_array_elements(coalesce(dp->col,'[]'::jsonb)) x where x->>'id' = it->>'id') then
          dp := jsonb_set(dp, array[col], coalesce(dp->col,'[]'::jsonb) || jsonb_build_array(it));
        end if;
      end loop;
    end loop;
    update gas_erp_dados set dados = dp, versao = versao + 1, atualizado = now() where loja_id = principal;
    delete from gas_lojas where id = extra;
  end loop;
end $$;

-- Confere: tem que sobrar 1 linha só
select l.nome, d.versao,
  (select string_agg(u->>'nome' || ' (' || (u->>'login') || ')', ', ') from jsonb_array_elements(d.dados->'usuarios') u) as usuarios,
  (select string_agg(c->>'nome', ', ') from jsonb_array_elements(d.dados->'clientes') c) as clientes,
  jsonb_array_length(d.dados->'vendas') as vendas
from gas_erp_dados d join gas_lojas l on l.id = d.loja_id;
