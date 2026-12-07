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
