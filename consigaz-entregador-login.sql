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

-- Conferência: mostra se o link e o usuário entregador estão certos
select l.nome as deposito,
       (l.rider_token = d.dados#>>'{config,riderToken}') as link_ok,
       right(coalesce(d.dados#>>'{config,riderToken}',''), 6) as final_do_link,
       (select string_agg((u->>'nome') || ' / login: ' || (u->>'login') || ' / papel: ' || (u->>'papel'), ' | ')
          from jsonb_array_elements(d.dados->'usuarios') u where u->>'papel' = 'Entregador') as entregadores
from gas_erp_dados d join gas_lojas l on l.id = d.loja_id;
