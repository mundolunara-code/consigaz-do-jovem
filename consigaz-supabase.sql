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
    insert into gas_lojas(token, nome, rider_token) values (p_token, p_nome, p_rider_token) returning id into v_loja;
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
  p_acao text, p_lat double precision default null, p_lng double precision default null)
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
    update gas_entregas set status = 'Entregue', lat = null, lng = null, atualizado = now()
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
revoke all on function public.gas_rider_acao(text,text,text,text,text,double precision,double precision) from public;
revoke all on function public.gas_track(text) from public;
grant execute on function public.gas_sync(text,text,jsonb,jsonb,text) to anon, authenticated;
grant execute on function public.gas_rider_list(text,text,text) to anon, authenticated;
grant execute on function public.gas_rider_acao(text,text,text,text,text,double precision,double precision) to anon, authenticated;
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
    insert into gas_lojas(token, nome) values (p_token, p_nome) returning id into v_loja;
  end if;
  select versao into v_atual from gas_erp_dados where loja_id = v_loja for update;
  if v_atual is null then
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
