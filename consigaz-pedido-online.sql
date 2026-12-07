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
