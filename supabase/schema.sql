-- Agenda Renata Reis Beauty · estrutura do banco (Supabase / Postgres)
-- Rodar uma vez no SQL Editor do projeto.

create extension if not exists pg_net;
create extension if not exists pg_cron;

-- ---------- tabelas ----------
create table if not exists public.servicos (
  id text primary key,
  cat text not null,
  nome text not null,
  dur int not null check (dur between 5 and 600),
  preco numeric(10,2) not null default 0,
  prazo int,            -- dias para a manutenção (cílios)
  man text,             -- id da manutenção desta técnica
  tec text,             -- para manutenções: id da técnica
  ordem int not null default 0,
  ativo boolean not null default true
);

create table if not exists public.config (
  id int primary key default 1 check (id = 1),
  padrao jsonb not null default '{}',     -- {"1":[["19:00","22:00"]], ...} por dia da semana (0 = domingo)
  bloqueios jsonb not null default '{}',  -- {"2027-01-05": true}
  extras jsonb not null default '{}',     -- {"2027-01-10": [["09:00","18:00"]]}
  buffer int not null default 10,
  passo int not null default 20,
  antecedencia int not null default 2,
  sinal boolean not null default false,
  valor_sinal numeric(10,2) not null default 20,
  chave_pix text,
  meta numeric(10,2) not null default 1500,
  retorno_sob int not null default 25
);

create table if not exists public.clientes (
  id bigserial primary key,
  nome text not null,
  tel text not null unique,
  notas text not null default '',
  criado timestamptz not null default now()
);

create table if not exists public.agendamentos (
  id bigserial primary key,
  cliente_id bigint not null references public.clientes(id) on delete cascade,
  data date not null,
  hora time not null,
  dur int not null,
  svcs text[] not null,
  valor numeric(10,2) not null default 0,
  status text not null default 'novo' check (status in ('novo','confirmado','feito','faltou','cancelado')),
  obs text,
  origem text not null default 'site' check (origem in ('site','painel')),
  criado timestamptz not null default now()
);
create index if not exists agendamentos_data on public.agendamentos (data);
create index if not exists agendamentos_cliente on public.agendamentos (cliente_id);

create table if not exists public.espera (
  id bigserial primary key,
  nome text not null,
  tel text not null,
  svc text,
  data date not null,
  atendido boolean not null default false,
  criado timestamptz not null default now()
);

create table if not exists public.push_subs (
  id bigserial primary key,
  endpoint text not null unique,
  sub jsonb not null,
  aparelho text,
  criado timestamptz not null default now()
);

-- guarda o endereço da função de notificação e o segredo do gatilho (ninguém lê pelo site)
create table if not exists public.segredos (chave text primary key, valor text not null);

-- ---------- segurança (RLS) ----------
-- Só existe uma conta: a da Renata. Cadastros novos ficam desligados no Supabase.
alter table public.servicos enable row level security;
alter table public.config enable row level security;
alter table public.clientes enable row level security;
alter table public.agendamentos enable row level security;
alter table public.espera enable row level security;
alter table public.push_subs enable row level security;
alter table public.segredos enable row level security;

drop policy if exists "servicos leitura" on public.servicos;
create policy "servicos leitura" on public.servicos for select to anon, authenticated using (true);
drop policy if exists "servicos renata" on public.servicos;
create policy "servicos renata" on public.servicos for all to authenticated using (true) with check (true);

drop policy if exists "config leitura" on public.config;
create policy "config leitura" on public.config for select to anon, authenticated using (true);
drop policy if exists "config renata" on public.config;
create policy "config renata" on public.config for update to authenticated using (true) with check (true);

drop policy if exists "clientes renata" on public.clientes;
create policy "clientes renata" on public.clientes for all to authenticated using (true) with check (true);
drop policy if exists "agendamentos renata" on public.agendamentos;
create policy "agendamentos renata" on public.agendamentos for all to authenticated using (true) with check (true);
drop policy if exists "espera renata" on public.espera;
create policy "espera renata" on public.espera for all to authenticated using (true) with check (true);
drop policy if exists "push renata" on public.push_subs;
create policy "push renata" on public.push_subs for all to authenticated using (true) with check (true);
-- segredos: sem política nenhuma = ninguém lê pela API

-- ---------- funções públicas (o site da cliente só usa estas) ----------
create or replace function public.hora_min(t time) returns int language sql immutable as $$
  select (extract(hour from t) * 60 + extract(minute from t))::int $$;
create or replace function public.txt_min(t text) returns int language sql immutable as $$
  select split_part(t, ':', 1)::int * 60 + split_part(t, ':', 2)::int $$;

-- horários ocupados (sem nomes) para o site calcular as vagas
create or replace function public.ocupados(d1 date, d2 date)
returns table (data date, hora time, dur int)
language sql stable security definer set search_path = public as $$
  select a.data, a.hora, a.dur from agendamentos a
  where a.data between d1 and least(d2, d1 + 120) and a.status in ('novo', 'confirmado', 'feito')
$$;

-- reconhece a cliente pelo WhatsApp: devolve só o primeiro nome e o que ela já fez
create or replace function public.cliente_por_tel(p_tel text)
returns json language plpgsql stable security definer set search_path = public as $$
declare v_c clientes; v_hoje date := (now() at time zone 'America/Bahia')::date;
begin
  select * into v_c from clientes where tel = regexp_replace(p_tel, '\D', '', 'g');
  if not found then return null; end if;
  return json_build_object(
    'nome', split_part(trim(v_c.nome), ' ', 1),
    'visitas', coalesce((select json_agg(json_build_object('data', x.data, 'svcs', x.svcs)) from (
        select data, svcs from agendamentos where cliente_id = v_c.id and status = 'feito' order by data desc limit 6) x), '[]'),
    'futuros', coalesce((select json_agg(json_build_object('data', data, 'hora', hora, 'svcs', svcs)) from agendamentos
        where cliente_id = v_c.id and status in ('novo', 'confirmado') and data >= v_hoje), '[]'));
end $$;

-- cria o pedido de agendamento conferindo horário de atendimento e conflito
create or replace function public.agendar(p_nome text, p_tel text, p_data date, p_hora time, p_svcs text[], p_obs text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare
  v_tel text := regexp_replace(coalesce(p_tel, ''), '\D', '', 'g');
  v_n int; v_dur int; v_val numeric; v_conf config; v_fx jsonb; f jsonb; v_ok boolean := false;
  v_ini int; v_fim int; v_cli bigint; v_id bigint;
  v_hoje date := (now() at time zone 'America/Bahia')::date;
  v_agora int := public.hora_min((now() at time zone 'America/Bahia')::time);
begin
  if length(trim(coalesce(p_nome, ''))) < 2 or length(trim(p_nome)) > 80 or length(v_tel) not between 10 and 13 then raise exception 'dados invalidos'; end if;
  if p_svcs is null or coalesce(array_length(p_svcs, 1), 0) not between 1 and 4 then raise exception 'servicos invalidos'; end if;
  select count(*), sum(dur), sum(preco) into v_n, v_dur, v_val from servicos where id = any(p_svcs) and ativo;
  if v_n <> array_length(p_svcs, 1) then raise exception 'servicos invalidos'; end if;
  if p_data < v_hoje or p_data > v_hoje + 90 then raise exception 'indisponivel'; end if;
  select * into v_conf from config where id = 1;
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
  if exists (select 1 from agendamentos a where a.data = p_data and a.status in ('novo', 'confirmado', 'feito')
             and v_ini < public.hora_min(a.hora) + a.dur + v_conf.buffer
             and v_fim + v_conf.buffer > public.hora_min(a.hora)) then
    raise exception 'ocupado';
  end if;
  insert into clientes (nome, tel) values (trim(p_nome), v_tel)
    on conflict (tel) do update set nome = clientes.nome returning id into v_cli;
  if (select count(*) from agendamentos where cliente_id = v_cli and status = 'novo' and data >= v_hoje) >= 3 then raise exception 'limite'; end if;
  insert into agendamentos (cliente_id, data, hora, dur, svcs, valor, status, obs, origem)
    values (v_cli, p_data, p_hora, v_dur, p_svcs, v_val, 'novo', nullif(left(trim(coalesce(p_obs, '')), 300), ''), 'site')
    returning id into v_id;
  return v_id;
end $$;

create or replace function public.entrar_espera(p_nome text, p_tel text, p_svc text, p_data date)
returns void language plpgsql security definer set search_path = public as $$
declare v_tel text := regexp_replace(coalesce(p_tel, ''), '\D', '', 'g');
begin
  if length(trim(coalesce(p_nome, ''))) < 2 or length(v_tel) not between 10 and 13 then raise exception 'dados invalidos'; end if;
  if p_data < (now() at time zone 'America/Bahia')::date then raise exception 'data invalida'; end if;
  if exists (select 1 from espera where tel = v_tel and data = p_data and not atendido) then return; end if;
  if (select count(*) from espera where tel = v_tel and not atendido) >= 3 then raise exception 'limite'; end if;
  insert into espera (nome, tel, svc, data) values (left(trim(p_nome), 80), v_tel, left(p_svc, 20), p_data);
end $$;

revoke execute on function public.ocupados(date, date), public.cliente_por_tel(text), public.agendar(text, text, date, time, text[], text), public.entrar_espera(text, text, text, date) from public;
grant execute on function public.ocupados(date, date), public.cliente_por_tel(text), public.agendar(text, text, date, time, text[], text), public.entrar_espera(text, text, text, date) to anon, authenticated;

-- ---------- notificações ----------
create or replace function public.chamar_notify(p_body jsonb) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare v_url text; v_sec text;
begin
  select valor into v_url from segredos where chave = 'notify_url';
  select valor into v_sec from segredos where chave = 'hook_secret';
  if v_url is null then return; end if;
  perform net.http_post(url := v_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-hook-secret', v_sec),
    body := p_body);
end $$;
revoke execute on function public.chamar_notify(jsonb) from public, anon, authenticated;

create or replace function public.avisar_push() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.chamar_notify(jsonb_build_object('tipo', tg_argv[0], 'id', new.id));
  return new;
end $$;

drop trigger if exists ag_push on public.agendamentos;
create trigger ag_push after insert on public.agendamentos for each row when (new.origem = 'site') execute function public.avisar_push('agendamento');
drop trigger if exists esp_push on public.espera;
create trigger esp_push after insert on public.espera for each row execute function public.avisar_push('espera');

-- chave pública das notificações (a privada nunca sai do servidor)
create or replace function public.vapid_publica() returns text
language sql stable security definer set search_path = public as $$ select valor from segredos where chave = 'vapid_public' $$;
revoke execute on function public.vapid_publica() from public, anon;
grant execute on function public.vapid_publica() to authenticated;

-- endereço da função e segredo do gatilho gerado no próprio banco
insert into public.segredos (chave, valor) values
  ('notify_url', 'https://SEU-PROJETO.supabase.co/functions/v1/notify'),
  ('hook_secret', encode(extensions.gen_random_bytes(24), 'hex'))
on conflict (chave) do nothing;

-- resumo do dia às 7h de Salvador (10h UTC)
select cron.unschedule('resumo-diario') where exists (select 1 from cron.job where jobname = 'resumo-diario');
select cron.schedule('resumo-diario', '0 10 * * *', $$ select public.chamar_notify('{"tipo":"resumo"}'::jsonb) $$);

-- painel atualiza sozinho quando chega agendamento
do $$ begin
  begin alter publication supabase_realtime add table public.agendamentos; exception when others then null; end;
  begin alter publication supabase_realtime add table public.espera; exception when others then null; end;
end $$;

-- ---------- dados iniciais ----------
insert into public.servicos (id, cat, nome, dur, preco, prazo, man, tec, ordem) values
  ('dp',  'Sobrancelhas', 'Design personalizado', 30, 20, null, null, null, 1),
  ('dph', 'Sobrancelhas', 'Design personalizado com henna', 45, 30, null, null, null, 2),
  ('vb',  'Cílios', 'Volume Brasileiro', 120, 95, 21, 'mvb', null, 3),
  ('ve',  'Cílios', 'Volume Egípcio', 120, 100, 20, 'mve', null, 4),
  ('v4',  'Cílios', 'Volume Glamour (4D)', 150, 120, 21, 'm4d', null, 5),
  ('v6',  'Cílios', 'Volume Luxo (6D)', 150, 125, 25, 'm6d', null, 6),
  ('mvb', 'Manutenção', 'Manutenção Volume Brasileiro', 90, 55, 21, null, 'vb', 7),
  ('mve', 'Manutenção', 'Manutenção Volume Egípcio', 90, 55, 20, null, 've', 8),
  ('m4d', 'Manutenção', 'Manutenção Volume Glamour', 90, 60, 21, null, 'v4', 9),
  ('m6d', 'Manutenção', 'Manutenção Volume Luxo', 105, 65, 25, null, 'v6', 10),
  ('be',  'Buço', 'Buço com linha (epilação egípcia)', 15, 20, null, null, null, 11),
  ('bc',  'Buço', 'Buço com cera fria', 15, 20, null, null, null, 12),
  ('rem', 'Outros', 'Remoção de cílios', 40, 20, null, null, null, 13)
on conflict (id) do nothing;

insert into public.config (id, padrao) values (1,
  '{"1":[["19:00","22:00"]],"2":[["19:00","22:00"]],"3":[["19:00","22:00"]],"4":[["19:00","22:00"]],"5":[["19:00","22:00"]],"6":[["10:00","12:00"],["15:00","17:00"]]}')
on conflict (id) do nothing;
