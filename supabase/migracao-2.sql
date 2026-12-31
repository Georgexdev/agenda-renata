-- Agenda Renata · migração 2 (31/12/2026)
-- Novas funções do painel: pausas, financeiro, fotos, ficha de cuidados, fidelidade,
-- aviso da véspera, site editável e controle de faltas.
-- Pode rodar mais de uma vez sem estragar nada.

-- ---------- colunas novas ----------
alter table public.agendamentos
  add column if not exists pagamento text check (pagamento in ('pix', 'dinheiro', 'cartao', 'misto')),
  add column if not exists valor_pago numeric(10,2),
  add column if not exists gorjeta numeric(10,2) not null default 0,
  add column if not exists lembrete boolean not null default false,
  add column if not exists sinal boolean not null default false,
  add column if not exists token text unique default encode(extensions.gen_random_bytes(9), 'hex');

alter table public.clientes
  add column if not exists nascimento date,
  add column if not exists premios int not null default 0,
  add column if not exists exigir_sinal boolean not null default false;

alter table public.config
  add column if not exists fid_on boolean not null default true,
  add column if not exists fid_meta int not null default 10,
  add column if not exists fid_premio text not null default 'Design com henna grátis',
  add column if not exists faltas_sinal int not null default 2,     -- 0 = desligado
  add column if not exists faltas_bloqueio int not null default 0,  -- 0 = desligado
  add column if not exists site jsonb not null default '{}';        -- {aviso, aviso_on, galeria:[url], capa, frase}

-- ---------- tabelas novas ----------
-- pedaços do dia bloqueados (almoço, médico). O motivo só a Renata vê.
create table if not exists public.pausas (
  id bigserial primary key,
  data date,                 -- um dia só
  dow int check (dow between 0 and 6),  -- ou toda semana neste dia
  desde date not null default (now() at time zone 'America/Bahia')::date,
  ate date,
  ini time not null,
  fim time not null,
  motivo text,
  check (data is not null or dow is not null),
  check (fim > ini)
);

create table if not exists public.despesas (
  id bigserial primary key,
  data date not null default (now() at time zone 'America/Bahia')::date,
  descricao text not null,
  valor numeric(10,2) not null check (valor >= 0),
  criado timestamptz not null default now()
);

create table if not exists public.fotos (
  id bigserial primary key,
  cliente_id bigint not null references public.clientes(id) on delete cascade,
  agendamento_id bigint references public.agendamentos(id) on delete set null,
  tipo text not null default 'depois' check (tipo in ('antes', 'depois')),
  path text not null,
  criado timestamptz not null default now()
);
create index if not exists fotos_cliente on public.fotos (cliente_id);

create table if not exists public.fichas (
  id bigserial primary key,
  agendamento_id bigint unique references public.agendamentos(id) on delete cascade,
  cliente_id bigint not null references public.clientes(id) on delete cascade,
  respostas jsonb not null,
  nome text not null,
  assinatura text not null,
  criado timestamptz not null default now()
);

alter table public.pausas enable row level security;
alter table public.despesas enable row level security;
alter table public.fotos enable row level security;
alter table public.fichas enable row level security;
drop policy if exists "pausas renata" on public.pausas;
create policy "pausas renata" on public.pausas for all to authenticated using (true) with check (true);
drop policy if exists "despesas renata" on public.despesas;
create policy "despesas renata" on public.despesas for all to authenticated using (true) with check (true);
drop policy if exists "fotos renata" on public.fotos;
create policy "fotos renata" on public.fotos for all to authenticated using (true) with check (true);
drop policy if exists "fichas renata" on public.fichas;
create policy "fichas renata" on public.fichas for all to authenticated using (true) with check (true);

-- ---------- arquivos (Storage) ----------
-- fotos: privado (antes e depois). site: público (galeria e capa).
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values
  ('fotos', 'fotos', false, 5242880, array['image/jpeg', 'image/png', 'image/webp']),
  ('site', 'site', true, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;
drop policy if exists "renata arquivos" on storage.objects;
create policy "renata arquivos" on storage.objects for all to authenticated
  using (bucket_id in ('fotos', 'site')) with check (bucket_id in ('fotos', 'site'));

-- ---------- horários ocupados agora incluem as pausas ----------
create or replace function public.ocupados(d1 date, d2 date)
returns table (data date, hora time, dur int)
language sql stable security definer set search_path = public as $$
  select a.data, a.hora, a.dur from agendamentos a
  where a.data between d1 and least(d2, d1 + 120) and a.status in ('novo', 'confirmado', 'feito')
  union all
  select g::date, p.ini, public.hora_min(p.fim) - public.hora_min(p.ini)
  from pausas p, generate_series(d1, least(d2, d1 + 120), interval '1 day') g
  where p.data = g::date
     or (p.dow = extract(dow from g)::int and g::date >= p.desde and (p.ate is null or g::date <= p.ate))
$$;

-- ---------- agendar: confere pausas e faltas, devolve o link da ficha ----------
drop function if exists public.agendar(text, text, date, time, text[], text);
create function public.agendar(p_nome text, p_tel text, p_data date, p_hora time, p_svcs text[], p_obs text default null)
returns json language plpgsql security definer set search_path = public as $$
declare
  v_tel text := regexp_replace(coalesce(p_tel, ''), '\D', '', 'g');
  v_n int; v_dur int; v_val numeric; v_conf config; v_fx jsonb; f jsonb; v_ok boolean := false;
  v_ini int; v_fim int; v_cli bigint; v_ag agendamentos; v_faltas int := 0; v_exigir boolean := false; v_sinal boolean;
  v_hoje date := (now() at time zone 'America/Bahia')::date;
  v_agora int := public.hora_min((now() at time zone 'America/Bahia')::time);
begin
  if length(trim(coalesce(p_nome, ''))) < 2 or length(trim(p_nome)) > 80 or length(v_tel) not between 10 and 13 then raise exception 'dados invalidos'; end if;
  if p_svcs is null or coalesce(array_length(p_svcs, 1), 0) not between 1 and 4 then raise exception 'servicos invalidos'; end if;
  select count(*), sum(dur), sum(preco) into v_n, v_dur, v_val from servicos where id = any(p_svcs) and ativo;
  if v_n <> array_length(p_svcs, 1) then raise exception 'servicos invalidos'; end if;
  if p_data < v_hoje or p_data > v_hoje + 90 then raise exception 'indisponivel'; end if;
  select * into v_conf from config where id = 1;

  select c.exigir_sinal, (select count(*) from agendamentos a where a.cliente_id = c.id and a.status = 'faltou')
    into v_exigir, v_faltas from clientes c where c.tel = v_tel;
  v_faltas := coalesce(v_faltas, 0); v_exigir := coalesce(v_exigir, false);
  if v_conf.faltas_bloqueio > 0 and v_faltas >= v_conf.faltas_bloqueio then raise exception 'bloqueada'; end if;
  v_sinal := v_conf.sinal or v_exigir or (v_conf.faltas_sinal > 0 and v_faltas >= v_conf.faltas_sinal);

  v_ini := public.hora_min(p_hora); v_fim := v_ini + v_dur;
  if p_data = v_hoje and v_ini < v_agora + v_conf.antecedencia * 60 then raise exception 'indisponivel'; end if;
  v_fx := coalesce(v_conf.extras -> p_data::text,
            case when v_conf.bloqueios ? p_data::text then '[]'::jsonb else v_conf.padrao -> extract(dow from p_data)::int::text end,
            '[]'::jsonb);
  for f in select * from jsonb_array_elements(v_fx) loop
    if v_ini >= public.txt_min(f ->> 0) and v_fim <= public.txt_min(f ->> 1) then v_ok := true; end if;
  end loop;
  if not v_ok then raise exception 'indisponivel'; end if;
  perform pg_advisory_xact_lock(hashtext('agenda' || p_data::text));
  if exists (select 1 from public.ocupados(p_data, p_data) o
             where v_ini < public.hora_min(o.hora) + o.dur + v_conf.buffer
               and v_fim + v_conf.buffer > public.hora_min(o.hora)) then
    raise exception 'ocupado';
  end if;
  insert into clientes (nome, tel) values (trim(p_nome), v_tel)
    on conflict (tel) do update set nome = clientes.nome returning id into v_cli;
  if (select count(*) from agendamentos where cliente_id = v_cli and status = 'novo' and data >= v_hoje) >= 3 then raise exception 'limite'; end if;
  insert into agendamentos (cliente_id, data, hora, dur, svcs, valor, status, obs, origem, sinal)
    values (v_cli, p_data, p_hora, v_dur, p_svcs, v_val, 'novo', nullif(left(trim(coalesce(p_obs, '')), 300), ''), 'site', v_sinal)
    returning * into v_ag;
  return json_build_object('id', v_ag.id, 'token', v_ag.token, 'sinal', v_sinal,
    'valor_sinal', v_conf.valor_sinal, 'chave_pix', v_conf.chave_pix);
end $$;

-- ---------- ficha de cuidados (a cliente abre pelo link) ----------
create or replace function public.ficha_info(p_token text)
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'nome', split_part(trim(c.nome), ' ', 1),
    'data', a.data, 'hora', a.hora,
    'servicos', (select string_agg(s.nome, ' + ') from servicos s where s.id = any(a.svcs)),
    'feita', exists (select 1 from fichas f where f.agendamento_id = a.id))
  from agendamentos a join clientes c on c.id = a.cliente_id
  where a.token = p_token and length(p_token) >= 12 and a.status <> 'cancelado'
$$;

create or replace function public.enviar_ficha(p_token text, p_respostas jsonb, p_nome text, p_assinatura text)
returns void language plpgsql security definer set search_path = public as $$
declare v_a agendamentos;
begin
  select * into v_a from agendamentos where token = p_token and length(p_token) >= 12 and status <> 'cancelado';
  if not found then raise exception 'link invalido'; end if;
  if jsonb_typeof(p_respostas) <> 'object' or length(p_respostas::text) > 4000 then raise exception 'respostas invalidas'; end if;
  if length(trim(coalesce(p_nome, ''))) < 2 or length(p_nome) > 80 then raise exception 'nome invalido'; end if;
  if p_assinatura not like 'data:image/png;base64,%' or length(p_assinatura) > 300000 then raise exception 'assinatura invalida'; end if;
  insert into fichas (agendamento_id, cliente_id, respostas, nome, assinatura)
    values (v_a.id, v_a.cliente_id, p_respostas, trim(p_nome), p_assinatura)
    on conflict (agendamento_id) do update set respostas = excluded.respostas, nome = excluded.nome, assinatura = excluded.assinatura, criado = now();
end $$;

revoke execute on function public.agendar(text, text, date, time, text[], text), public.ficha_info(text), public.enviar_ficha(text, jsonb, text, text) from public;
grant execute on function public.agendar(text, text, date, time, text[], text), public.ficha_info(text), public.enviar_ficha(text, jsonb, text, text) to anon, authenticated;

-- ---------- aviso da véspera às 18h de Salvador (21h UTC) ----------
select cron.unschedule('aviso-vespera') where exists (select 1 from cron.job where jobname = 'aviso-vespera');
select cron.schedule('aviso-vespera', '0 21 * * *', $$ select public.chamar_notify('{"tipo":"vespera"}'::jsonb) $$);

-- o painel fica sabendo na hora quando a cliente envia a ficha
do $$ begin
  begin alter publication supabase_realtime add table public.fichas; exception when others then null; end;
end $$;
