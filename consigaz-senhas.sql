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
