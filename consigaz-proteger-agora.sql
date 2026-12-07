-- Protege agora as senhas que ainda estão abertas (rode uma vez)
update gas_erp_dados d set
  dados = jsonb_set(d.dados, '{usuarios}', (
    select jsonb_agg(case when u ? 'senha' and coalesce(u->>'senha','') <> '' then
        (u - 'senha') || jsonb_build_object('salt', s.salt,
          'senhaHash', encode(digest('cgz1|' || s.salt || '|' || (u->>'senha'), 'sha256'), 'hex'),
          'senhaPadrao', (u->>'senha') in ('admin','123'))
      else u end)
    from jsonb_array_elements(d.dados->'usuarios') u
    cross join lateral (select substr(md5(random()::text || clock_timestamp()::text), 1, 16) as salt) s)),
  versao = versao + 1, atualizado = now()
where exists (select 1 from jsonb_array_elements(d.dados->'usuarios') u where u ? 'senha');

select u->>'login' as login, (u ? 'senha') as senha_aberta, (u ? 'senhaHash') as protegida
from gas_erp_dados d, jsonb_array_elements(d.dados->'usuarios') u;
