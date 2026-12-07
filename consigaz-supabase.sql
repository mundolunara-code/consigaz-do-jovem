-- ============================================================
-- APP DO ENTREGADOR + RASTREIO AO VIVO — Consigaz ERP
-- Rode UMA VEZ no Supabase: SQL Editor > New query > cole tudo > Run
-- ============================================================
create extension if not exists pgcrypto;

create table if not exists public.gas_lojas (
  id        uuid primary key default gen_random_uuid(),
  token     text unique not null,
  rider_token text unique,
  nome      text,
  criado_em timestamptz default now()
);

create table if not exists public.gas_entregadores (
  loja_id  uuid not null references public.gas_lojas(id) on delete cascade,
  login    text not null,
  nome     text not null,
  pin_hash text not null,
  primary key (loja_id, login)
);

create table if not exists public.gas_entregas (
  loja_id     uuid not null references public.gas_lojas(id) on delete cascade,
  id          text not null,
  numero      int,
  cliente     text,
  telefone    text,
  endereco    text,
  referencia  text,
  itens       text,
  total       numeric,
  pagamento   text,
  obs         text,
  dest_lat    double precision,
  dest_lng    double precision,
  status      text not null default 'Pedido recebido',
  entregador  text not null default '',
  track_token text unique,
  lat         double precision,
  lng         double precision,
  pos_ts      timestamptz,
  atualizado  timestamptz not null default now(),
  receb       jsonb,
  primary key (loja_id, id)
);

-- Ninguém lê/escreve direto nas tabelas: só pelas funções abaixo.
alter table public.gas_lojas add column if not exists rider_token text unique;
alter table public.gas_lojas        enable row level security;
alter table public.gas_entregadores enable row level security;
alter table public.gas_entregas     enable row level security;

create or replace function public.gas_rank(s text) returns int
language sql immutable set search_path = public as $$
  select case s when 'Pedido recebido' then 0 when 'Preparando' then 1
                when 'Saiu para entrega' then 2 when 'Entregue' then 3
                when 'Cancelado' then 4 else 0 end
$$;

-- Painel do depósito: envia entregas/entregadores e recebe status + posição.
drop function if exists public.gas_sync(text,text,jsonb,jsonb);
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

-- App do entregador: confere login + senha.
create or replace function public.gas_rider_auth(p_token text, p_login text, p_pin text)
returns table(loja_id uuid, nome text) language sql security definer set search_path = public, extensions as $$
  select d.loja_id, d.nome from gas_entregadores d join gas_lojas l on l.id = d.loja_id
  where l.rider_token = p_token and length(p_token) >= 20 and d.login = lower(p_login) and d.pin_hash = crypt(p_pin, d.pin_hash)
$$;

create or replace function public.gas_rider_list(p_token text, p_login text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare a record; r jsonb;
begin
  select * into a from gas_rider_auth(p_token, p_login, p_pin);
  if a.loja_id is null then raise exception 'login invalido'; end if;
  select coalesce(jsonb_agg(to_jsonb(t) - 'loja_id' order by t.numero), '[]'::jsonb) into r
  from gas_entregas t where t.loja_id = a.loja_id
    and t.status in ('Pedido recebido','Preparando','Saiu para entrega')
    and (t.entregador = '' or t.entregador = a.nome);
  return jsonb_build_object('nome', a.nome, 'loja', (select nome from gas_lojas where id = a.loja_id), 'entregas', r);
end $$;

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

-- Link de rastreio do cliente: só devolve a entrega daquele link.
create or replace function public.gas_track(p_track text)
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object('numero', t.numero, 'status', t.status, 'endereco', t.endereco,
    'entregador', t.entregador, 'lat', t.lat, 'lng', t.lng, 'pos_ts', t.pos_ts,
    'dest_lat', t.dest_lat, 'dest_lng', t.dest_lng, 'loja', l.nome)
  from gas_entregas t join gas_lojas l on l.id = t.loja_id
  where p_track is not null and length(p_track) >= 8 and t.track_token = p_track
$$;

revoke all on function public.gas_sync(text,text,jsonb,jsonb,text) from public;
revoke all on function public.gas_rider_auth(text,text,text) from public, anon, authenticated;
revoke all on function public.gas_rider_list(text,text,text) from public;
revoke all on function public.gas_rider_acao(text,text,text,text,text,double precision,double precision,jsonb) from public;
revoke all on function public.gas_track(text) from public;
grant execute on function public.gas_sync(text,text,jsonb,jsonb,text) to anon, authenticated;
grant execute on function public.gas_rider_list(text,text,text) to anon, authenticated;
grant execute on function public.gas_rider_acao(text,text,text,text,text,double precision,double precision,jsonb) to anon, authenticated;
grant execute on function public.gas_track(text) to anon, authenticated;

-- ============================================================
-- ERP NA NUVEM — os dados do depósito ficam salvos online
-- (todos os aparelhos do depósito veem os mesmos dados)
-- ============================================================
create table if not exists public.gas_erp_dados (
  loja_id    uuid primary key references public.gas_lojas(id) on delete cascade,
  versao     int not null default 0,
  dados      jsonb not null,
  atualizado timestamptz not null default now()
);
alter table public.gas_erp_dados enable row level security;

-- Histórico automático (últimas 30 versões) para recuperar se algo der errado.
create table if not exists public.gas_erp_backup (
  id         bigserial primary key,
  loja_id    uuid not null references public.gas_lojas(id) on delete cascade,
  versao     int,
  dados      jsonb,
  criado_em  timestamptz default now()
);
alter table public.gas_erp_backup enable row level security;

create or replace function public.gas_erp_get(p_token text)
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object('versao', d.versao, 'dados', d.dados, 'atualizado', d.atualizado)
  from gas_erp_dados d join gas_lojas l on l.id = d.loja_id
  where p_token is not null and length(p_token) >= 20 and l.token = p_token
$$;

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

revoke all on function public.gas_erp_get(text) from public;
revoke all on function public.gas_erp_put(text,text,jsonb,int) from public;
grant execute on function public.gas_erp_get(text) to anon, authenticated;
grant execute on function public.gas_erp_put(text,text,jsonb,int) to anon, authenticated;
-- ============================================================
-- PEDIDO ONLINE DIRETO NO SISTEMA — Consigaz ERP
-- Rode no Supabase: SQL Editor > New query > cole tudo > Run
-- (pode rodar mais de uma vez sem problema)
-- ============================================================

alter table public.gas_lojas add column if not exists pedido_token text unique;
drop function if exists public.gas_pedido_info();
drop function if exists public.gas_pedido_criar(jsonb);

-- O depósito registra o código público do link de pedidos
create or replace function public.gas_set_pedido_token(p_token text, p_pedido_token text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if p_pedido_token is null or length(p_pedido_token) < 12 then return false; end if;
  update gas_lojas set pedido_token = p_pedido_token where token = p_token and length(p_token) >= 20;
  return found;
end $$;

-- Catálogo público (preços, áreas, WhatsApp) para a página /pedir
create or replace function public.gas_pedido_info(p_loja text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare d jsonb;
begin
  select e.dados into d from gas_erp_dados e join gas_lojas l on l.id = e.loja_id
    where l.pedido_token = p_loja and length(p_loja) >= 12;
  if d is null then return null; end if;
  return jsonb_build_object(
    'e', d#>>'{config,empresa}',
    's', d#>>'{config,slogan}',
    'w', regexp_replace(coalesce(nullif(d#>>'{config,whatsappPedidos}',''), d#>>'{config,telefone}', ''), '\D', '', 'g'),
    'pg', coalesce(d#>'{config,pagamentosOnline}', '["PIX","Dinheiro","Cartão na entrega","Gás do Povo"]'::jsonb),
    'p', (select coalesce(jsonb_agg(jsonb_build_array(x->>'id', x->>'nome', (x->>'preco')::numeric)), '[]'::jsonb)
          from jsonb_array_elements(coalesce(d->'produtos','[]'::jsonb)) x
          where coalesce((x->>'preco')::numeric,0) > 0),
    'a', (select coalesce(jsonb_agg(jsonb_build_array(x->>'nome', x->>'status', coalesce((x->>'taxa')::numeric,0),
                 coalesce((x->>'pedidoMin')::numeric,0), coalesce(x->'bairros','[]'::jsonb))), '[]'::jsonb)
          from jsonb_array_elements(coalesce(d->'areas','[]'::jsonb)) x),
    'pr', jsonb_build_object(
      'frete', coalesce((d#>>'{config,promocoes,freteGratisAcima}')::numeric, 0),
      'combos', (select coalesce(jsonb_agg(jsonb_build_array(c->>'id', c->>'nome', (c->>'preco')::numeric,
                   (select string_agg((i->>'qtd') || 'x ' || coalesce((select p->>'nome' from jsonb_array_elements(d->'produtos') p where p->>'id' = i->>'produtoId'), '?'), ' + ')
                      from jsonb_array_elements(coalesce(c->'itens','[]'::jsonb)) i))), '[]'::jsonb)
                 from jsonb_array_elements(coalesce(d#>'{config,promocoes,combos}','[]'::jsonb)) c
                 where coalesce((c->>'ativo')::boolean, true) and coalesce((c->>'preco')::numeric,0) > 0))
  );
end $$;

-- Cliente final cria o pedido; o preço é sempre o do sistema (não confia no navegador)
create or replace function public.gas_pedido_criar(p_loja text, p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_loja uuid; d jsonb; fone text; nome text; cli jsonb; cli_id text;
  itens jsonb := '[]'::jsonb; it jsonb; prod jsonb; qtd int; subtotal numeric := 0; taxa numeric := 0;
  num int; venda jsonb; area jsonb; bairro text; pag text; pgs jsonb; agora timestamp; ende text; venc text := '';
  combo jsonb; ci jsonb; cheio numeric; cp numeric; frete_gratis numeric; acum numeric; ncomp int; k int; cq int; un numeric;
  plat jsonb; plng jsonb;
begin
  select e.loja_id, e.dados into v_loja, d from gas_erp_dados e join gas_lojas l on l.id = e.loja_id
    where l.pedido_token = p_loja and length(p_loja) >= 12 for update of e;
  if v_loja is null then raise exception 'Link de pedido inválido'; end if;
  agora := now() at time zone 'America/Sao_Paulo';
  fone := regexp_replace(coalesce(p->>'fone',''), '\D', '', 'g');
  nome := left(trim(coalesce(p->>'nome','')), 80);
  if length(fone) < 10 or nome = '' then raise exception 'Informe nome e WhatsApp'; end if;

  for it in select * from jsonb_array_elements(coalesce(p->'itens','[]'::jsonb)) loop
    qtd := least(greatest(coalesce((it->>'qtd')::int, 0), 0), 50);
    if qtd = 0 then continue; end if;
    -- combo da promoção: vira os produtos dele com o desconto distribuído
    combo := null;
    select c into combo from jsonb_array_elements(coalesce(d#>'{config,promocoes,combos}','[]'::jsonb)) c
      where c->>'id' = it->>'produtoId' and coalesce((c->>'ativo')::boolean, true) and coalesce((c->>'preco')::numeric,0) > 0 limit 1;
    if combo is not null then
      cheio := 0;
      for ci in select * from jsonb_array_elements(coalesce(combo->'itens','[]'::jsonb)) loop
        select coalesce((pp->>'preco')::numeric,0) into cp from jsonb_array_elements(d->'produtos') pp where pp->>'id' = ci->>'produtoId';
        cheio := cheio + coalesce(cp,0) * coalesce((ci->>'qtd')::int,1);
      end loop;
      if cheio <= 0 then continue; end if;
      acum := 0; ncomp := jsonb_array_length(coalesce(combo->'itens','[]'::jsonb)); k := 0;
      for ci in select * from jsonb_array_elements(coalesce(combo->'itens','[]'::jsonb)) loop
        k := k + 1;
        prod := null;
        select pp into prod from jsonb_array_elements(d->'produtos') pp where pp->>'id' = ci->>'produtoId';
        if prod is null then continue; end if;
        cq := coalesce((ci->>'qtd')::int,1);
        if k = ncomp then un := round(((combo->>'preco')::numeric - acum) / cq, 2);
        else un := round((prod->>'preco')::numeric * (combo->>'preco')::numeric / cheio, 2); end if;
        acum := acum + un * cq;
        itens := itens || jsonb_build_array(jsonb_build_object('produtoId', prod->>'id', 'nome', prod->>'nome',
                   'qtd', qtd * cq, 'unit', un, 'combo', combo->>'nome'));
      end loop;
      subtotal := subtotal + qtd * (combo->>'preco')::numeric;
      continue;
    end if;
    prod := null;
    select x into prod from jsonb_array_elements(coalesce(d->'produtos','[]'::jsonb)) x
      where x->>'id' = it->>'produtoId' and coalesce((x->>'preco')::numeric,0) > 0 limit 1;
    if prod is null then continue; end if;
    itens := itens || jsonb_build_array(jsonb_build_object('produtoId', prod->>'id', 'nome', prod->>'nome',
               'qtd', qtd, 'unit', (prod->>'preco')::numeric));
    subtotal := subtotal + qtd * (prod->>'preco')::numeric;
  end loop;
  if jsonb_array_length(itens) = 0 then raise exception 'Escolha ao menos um produto'; end if;

  bairro := lower(trim(coalesce(p->>'bairro','')));
  select x into area from jsonb_array_elements(coalesce(d->'areas','[]'::jsonb)) x
    where bairro <> '' and exists (select 1 from jsonb_array_elements_text(coalesce(x->'bairros','[]'::jsonb)) b
                                   where lower(trim(b)) = bairro) limit 1;
  taxa := coalesce((area->>'taxa')::numeric, 0);
  frete_gratis := coalesce((d#>>'{config,promocoes,freteGratisAcima}')::numeric, 0);
  if frete_gratis > 0 and subtotal >= frete_gratis then taxa := 0; end if;

  plat := case when jsonb_typeof(p->'lat') = 'number' then p->'lat' else 'null'::jsonb end;
  plng := case when jsonb_typeof(p->'lng') = 'number' then p->'lng' else 'null'::jsonb end;

  select x into cli from jsonb_array_elements(coalesce(d->'clientes','[]'::jsonb)) x
    where regexp_replace(coalesce(x->>'whatsapp',''), '\D', '', 'g') = fone
       or regexp_replace(coalesce(x->>'telefone',''), '\D', '', 'g') = fone limit 1;
  if cli is null then
    cli_id := 'on' || substr(md5(random()::text || clock_timestamp()::text), 1, 10);
    cli := jsonb_build_object('id', cli_id, 'nome', nome, 'telefone', fone, 'whatsapp', fone,
      'cep', left(coalesce(p->>'cep',''),10), 'endereco', left(coalesce(p->>'endereco',''),120),
      'numero', left(coalesce(p->>'numero',''),20), 'complemento', '', 'bairro', left(coalesce(p->>'bairro',''),60),
      'cidade', left(coalesce(p->>'cidade',''),60), 'referencia', left(coalesce(p->>'referencia',''),120),
      'lat', plat, 'lng', plng, 'origem', 'Pedido online', 'cpf', '', 'nascimento', '', 'estado', '', 'obs', '',
      'dataCadastro', to_char(agora, 'YYYY-MM-DD'));
    d := jsonb_set(d, '{clientes}', coalesce(d->'clientes','[]'::jsonb) || jsonb_build_array(cli));
  else
    cli_id := cli->>'id';
    if (cli->'lat' is null or cli->'lat' = 'null'::jsonb) and plat <> 'null'::jsonb then
      d := jsonb_set(d, '{clientes}', (select jsonb_agg(case when x->>'id' = cli_id
             then x || jsonb_build_object('lat', plat, 'lng', plng) else x end)
           from jsonb_array_elements(d->'clientes') x));
    end if;
  end if;

  pag := coalesce(p->>'pagamento', 'PIX');
  if pag = 'Fiado' and coalesce((cli->>'fiadoAutorizado')::boolean, false) is not true then pag := 'PIX'; end if;
  if pag = 'Fiado' then venc := to_char(agora + interval '7 days', 'YYYY-MM-DD'); end if;
  pgs := jsonb_build_array(jsonb_build_object('forma', pag, 'valor', subtotal + taxa));

  num := coalesce((select max((x->>'numero')::int) from jsonb_array_elements(coalesce(d->'vendas','[]'::jsonb)) x), 1000) + 1;
  ende := concat_ws(' - ', nullif(concat_ws(', ', nullif(p->>'endereco',''), nullif(p->>'numero','')), ''), nullif(p->>'bairro',''));
  venda := jsonb_build_object(
    'id', 'on' || substr(md5(random()::text || clock_timestamp()::text), 1, 12),
    'numero', num, 'clienteId', cli_id, 'itens', itens, 'subtotal', subtotal, 'desconto', 0,
    'taxaEntrega', taxa, 'total', subtotal + taxa, 'pagamentos', pgs, 'recebimentos', '[]'::jsonb,
    'vencimento', venc, 'status', 'Pedido recebido', 'entregador', '', 'entregadorId', null, 'token', null,
    'coordEntregador', null,
    'timeline', jsonb_build_array(jsonb_build_object('status', 'Pedido recebido', 'ts', to_char(agora, 'YYYY-MM-DD"T"HH24:MI'))),
    'data', to_char(agora, 'YYYY-MM-DD'), 'hora', to_char(agora, 'HH24:MI'),
    'endereco', coalesce(ende, ''), 'telefone', fone,
    'obs', left(concat_ws(' | ', nullif(p->>'obs',''), case when coalesce(p->>'troco','') <> '' then 'Troco p/ ' || (p->>'troco') end), 300),
    'origem', 'Pedido online', 'novo', true,
    'foraArea', (area is null or area->>'status' = 'nao'));
  d := jsonb_set(d, '{vendas}', coalesce(d->'vendas','[]'::jsonb) || jsonb_build_array(venda));
  update gas_erp_dados set dados = d, versao = versao + 1, atualizado = now() where loja_id = v_loja;
  return jsonb_build_object('ok', true, 'numero', num, 'total', subtotal + taxa, 'taxa', taxa);
end $$;

revoke all on function public.gas_set_pedido_token(text,text) from public;
revoke all on function public.gas_pedido_info(text) from public;
revoke all on function public.gas_pedido_criar(text,jsonb) from public;
grant execute on function public.gas_set_pedido_token(text,text) to anon, authenticated;
grant execute on function public.gas_pedido_info(text) to anon, authenticated;
grant execute on function public.gas_pedido_criar(text,jsonb) to anon, authenticated;
-- ============================================================
-- ENTRAR DE QUALQUER APARELHO SÓ COM USUÁRIO E SENHA
-- Rode no Supabase: SQL Editor > New query > cole tudo > Run
-- ============================================================
create or replace function public.gas_entrar(p_login text, p_senha text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; achados int := 0; res jsonb;
begin
  if coalesce(p_login,'') = '' or coalesce(p_senha,'') = '' then return null; end if;
  for r in
    select l.token, d.versao, d.dados from gas_erp_dados d join gas_lojas l on l.id = d.loja_id
    where exists (select 1 from jsonb_array_elements(coalesce(d.dados->'usuarios','[]'::jsonb)) u
                  where lower(u->>'login') = lower(trim(p_login)) and u->>'senha' = p_senha
                    and not (lower(u->>'login') = 'admin' and u->>'senha' = 'admin'))
  loop
    achados := achados + 1;
    res := jsonb_build_object('token', r.token, 'versao', r.versao, 'dados', r.dados);
  end loop;
  if achados = 1 then return res; end if;
  perform pg_sleep(1);  -- freia quem tenta adivinhar senha
  return null;
end $$;
revoke all on function public.gas_entrar(text,text) from public;
grant execute on function public.gas_entrar(text,text) to anon, authenticated;
-- ============================================================
-- CORREÇÃO: login do app do entregador confere direto nos Usuários do sistema
-- Rode no Supabase: SQL Editor > New query > cole tudo > Run
-- ============================================================
create or replace function public.gas_rider_auth(p_token text, p_login text, p_pin text)
returns table(loja_id uuid, nome text) language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_token is null or length(p_token) < 20 or coalesce(p_login,'') = '' or coalesce(p_pin,'') = '' then return; end if;
  return query
    select l.id, (u->>'nome')::text
    from gas_lojas l join gas_erp_dados d on d.loja_id = l.id,
         jsonb_array_elements(coalesce(d.dados->'usuarios','[]'::jsonb)) u
    where (l.rider_token = p_token or d.dados#>>'{config,riderToken}' = p_token)
      and lower(u->>'login') = lower(trim(p_login)) and u->>'senha' = p_pin
      and u->>'papel' in ('Entregador','Administrador')
    limit 1;
  if found then return; end if;
  return query
    select e.loja_id, e.nome from gas_entregadores e join gas_lojas l on l.id = e.loja_id
    where l.rider_token = p_token and e.login = lower(trim(p_login)) and e.pin_hash = crypt(p_pin, e.pin_hash)
    limit 1;
end $$;
revoke all on function public.gas_rider_auth(text,text,text) from public, anon, authenticated;

-- ============================================================
-- RADAR DOS ENTREGADORES (posição ao vivo com o app aberto)
-- Rode no Supabase: SQL Editor > New query > cole tudo > Run
-- ============================================================
create table if not exists public.gas_entregador_pos (
  loja_id  uuid not null references public.gas_lojas(id) on delete cascade,
  nome     text not null,
  lat      double precision,
  lng      double precision,
  precisao double precision,
  bateria  int,
  ts       timestamptz not null default now(),
  online   boolean not null default true,
  primary key (loja_id, nome)
);
alter table public.gas_entregador_pos enable row level security;

-- App do entregador manda a posição
create or replace function public.gas_rider_pos(p_token text, p_login text, p_pin text,
  p_lat double precision, p_lng double precision, p_precisao double precision default null,
  p_bateria int default null, p_online boolean default true)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare a record;
begin
  select * into a from gas_rider_auth(p_token, p_login, p_pin);
  if a.loja_id is null then raise exception 'login invalido'; end if;
  insert into gas_entregador_pos(loja_id, nome, lat, lng, precisao, bateria, ts, online)
    values (a.loja_id, a.nome, p_lat, p_lng, p_precisao, p_bateria, now(), coalesce(p_online, true))
  on conflict (loja_id, nome) do update set
    lat = coalesce(excluded.lat, gas_entregador_pos.lat), lng = coalesce(excluded.lng, gas_entregador_pos.lng),
    precisao = excluded.precisao, bateria = coalesce(excluded.bateria, gas_entregador_pos.bateria),
    ts = now(), online = excluded.online;
  -- se está em entrega, atualiza a posição da entrega também (rastreio do cliente)
  if p_lat is not null then
    update gas_entregas set lat = p_lat, lng = p_lng, pos_ts = now()
      where loja_id = a.loja_id and entregador = a.nome and status = 'Saiu para entrega';
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- Painel do depósito lê o radar
create or replace function public.gas_radar(p_token text)
returns jsonb language sql security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('nome', p.nome, 'lat', p.lat, 'lng', p.lng, 'precisao', p.precisao,
           'bateria', p.bateria, 'ts', p.ts, 'online', p.online,
           'seg', extract(epoch from (now() - p.ts))::int,
           'entregas', (select count(*) from gas_entregas e where e.loja_id = p.loja_id and e.entregador = p.nome and e.status = 'Saiu para entrega'))
         order by p.nome), '[]'::jsonb)
  from gas_entregador_pos p join gas_lojas l on l.id = p.loja_id
  where l.token = p_token and length(p_token) >= 20 and p.ts > now() - interval '12 hours'
$$;

revoke all on function public.gas_rider_pos(text,text,text,double precision,double precision,double precision,int,boolean) from public;
revoke all on function public.gas_radar(text) from public;
grant execute on function public.gas_rider_pos(text,text,text,double precision,double precision,double precision,int,boolean) to anon, authenticated;
grant execute on function public.gas_radar(text) to anon, authenticated;
-- ============================================================
-- SENHAS PROTEGIDAS (guardadas embaralhadas, nunca em texto aberto)
-- Rode no Supabase: SQL Editor > New query > cole tudo > Run
-- ============================================================
create extension if not exists pgcrypto with schema extensions;

create or replace function public.gas_senha_ok(u jsonb, p_senha text)
returns boolean language sql immutable set search_path = public, extensions as $$
  select coalesce(p_senha,'') <> '' and (
    (u ? 'senhaHash' and u->>'senhaHash' = encode(digest('cgz1|' || coalesce(u->>'salt','') || '|' || p_senha, 'sha256'), 'hex'))
    or (u ? 'senha' and u->>'senha' = p_senha))
$$;

create or replace function public.gas_versao() returns int language sql immutable as $$ select 2 $$;

create or replace function public.gas_entrar(p_login text, p_senha text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r record; achados int := 0; res jsonb;
begin
  if coalesce(p_login,'') = '' or coalesce(p_senha,'') = '' or p_senha in ('admin','123') then
    perform pg_sleep(1); return null;
  end if;
  for r in
    select l.token, d.versao, d.dados from gas_erp_dados d join gas_lojas l on l.id = d.loja_id
    where exists (select 1 from jsonb_array_elements(coalesce(d.dados->'usuarios','[]'::jsonb)) u
                  where lower(u->>'login') = lower(trim(p_login)) and gas_senha_ok(u, p_senha))
  loop
    achados := achados + 1;
    res := jsonb_build_object('token', r.token, 'versao', r.versao, 'dados', r.dados);
  end loop;
  if achados = 1 then return res; end if;
  perform pg_sleep(1);
  return null;
end $$;

create or replace function public.gas_rider_auth(p_token text, p_login text, p_pin text)
returns table(loja_id uuid, nome text) language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_token is null or length(p_token) < 20 or coalesce(p_login,'') = '' or coalesce(p_pin,'') = '' then return; end if;
  return query
    select l.id, (u->>'nome')::text
    from gas_lojas l join gas_erp_dados d on d.loja_id = l.id,
         jsonb_array_elements(coalesce(d.dados->'usuarios','[]'::jsonb)) u
    where (l.rider_token = p_token or d.dados#>>'{config,riderToken}' = p_token)
      and lower(u->>'login') = lower(trim(p_login)) and gas_senha_ok(u, p_pin)
      and u->>'papel' in ('Entregador','Administrador')
    limit 1;
  if found then return; end if;
  return query
    select e.loja_id, e.nome from gas_entregadores e join gas_lojas l on l.id = e.loja_id
    where l.rider_token = p_token and e.login = lower(trim(p_login)) and e.pin_hash = crypt(p_pin, e.pin_hash)
    limit 1;
end $$;

revoke all on function public.gas_senha_ok(jsonb,text) from public, anon, authenticated;
revoke all on function public.gas_rider_auth(text,text,text) from public, anon, authenticated;
grant execute on function public.gas_versao() to anon, authenticated;
grant execute on function public.gas_entrar(text,text) to anon, authenticated;
