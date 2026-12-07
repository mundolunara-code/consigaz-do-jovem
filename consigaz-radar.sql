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
