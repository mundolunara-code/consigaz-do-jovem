-- ============================================================
-- RESTAURAR usuários apagados a partir dos backups automáticos
-- Rode no Supabase: SQL Editor > New query > cole tudo > Run
-- ============================================================
do $$
declare d jsonb; b record; u jsonb; achou int := 0;
begin
  select dados into d from gas_erp_dados limit 1;
  for b in select dados from gas_erp_backup order by id desc loop
    for u in select * from jsonb_array_elements(coalesce(b.dados->'usuarios','[]'::jsonb)) loop
      if lower(u->>'login') <> 'admin'
         and not exists (select 1 from jsonb_array_elements(coalesce(d->'usuarios','[]'::jsonb)) x where lower(x->>'login') = lower(u->>'login')) then
        d := jsonb_set(d, '{usuarios}', coalesce(d->'usuarios','[]'::jsonb) || jsonb_build_array(u));
        achou := achou + 1;
      end if;
    end loop;
  end loop;
  if achou > 0 then
    update gas_erp_dados set dados = d, versao = versao + 1, atualizado = now();
  end if;
  raise notice 'usuarios restaurados: %', achou;
end $$;

-- Resultado: como está agora + histórico dos backups (pra ver se algo mais sumiu)
select 'AGORA' as quando, d.versao,
  (select string_agg((u->>'nome')||' ('||(u->>'login')||' - '||(u->>'papel')||')', ', ') from jsonb_array_elements(d.dados->'usuarios') u) as usuarios,
  jsonb_array_length(d.dados->'clientes') as clientes, jsonb_array_length(d.dados->'vendas') as vendas,
  to_char(d.atualizado at time zone 'America/Sao_Paulo','DD/MM HH24:MI') as hora
from gas_erp_dados d
union all
select 'backup', b.versao,
  (select string_agg(u->>'nome', ', ') from jsonb_array_elements(b.dados->'usuarios') u),
  jsonb_array_length(b.dados->'clientes'), jsonb_array_length(b.dados->'vendas'),
  to_char(b.criado_em at time zone 'America/Sao_Paulo','DD/MM HH24:MI')
from gas_erp_backup b
order by 1 desc, 2 desc;
