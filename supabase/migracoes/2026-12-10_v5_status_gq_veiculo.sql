-- v5 (10/12/2026): perfil Qualidade (validação G.Q), cancelamento que guarda e limpa os dados, edição de retornos de paletes pelo Master
-- Aditiva: não muda o comportamento da versão publicada antes da v5.

-- 1. Perfil Qualidade
alter table public.perfis drop constraint if exists perfis_perfil_check;
alter table public.perfis add constraint perfis_perfil_check
  check (perfil in ('master','admin','operador','leitura','qualidade','personalizado'));

create or replace function public.sou_qualidade() returns boolean language sql stable security definer set search_path to '' as $$
  select coalesce((select p.perfil = 'qualidade' and not p.bloqueado from public.perfis p where p.id = auth.uid()), false) $$;
revoke execute on function public.sou_qualidade() from public, anon;
grant execute on function public.sou_qualidade() to authenticated;

create or replace function public.pode(p text) returns boolean language sql stable security definer set search_path to '' as $$
  select coalesce((
    select case
      when pf.bloqueado then false
      when pf.perfil = 'master' then true
      when pf.perfil = 'qualidade' then p = 'exportar'
      when pf.perfil = 'personalizado' then coalesce((pf.permissoes ->> p)::boolean, false)
      else coalesce((c.valor -> pf.perfil ->> p)::boolean,
        case pf.perfil when 'admin' then true
          when 'operador' then p in ('etapa','rf','comentar','motivo','exportar','ocorrencia','alertas')
          when 'leitura' then p = 'exportar' else false end)
    end
    from public.perfis pf left join public.cargas_config c on c.chave = 'permissoes'
    where pf.id = auth.uid()), false) $$;

create or replace function public.pode_de(perfil text, p text) returns boolean language sql stable security definer set search_path to '' as $$
  select case when perfil = 'qualidade' then p = 'exportar' else
    coalesce((select (c.valor -> perfil ->> p)::boolean from public.cargas_config c where c.chave = 'permissoes'),
    case perfil when 'admin' then true when 'operador' then p in ('etapa','rf','comentar','motivo','exportar','ocorrencia','alertas') when 'leitura' then p = 'exportar' else false end) end $$;

create or replace function public.definir_perfil(alvo uuid, novo text) returns void language plpgsql security definer set search_path to '' as $$
declare atual text; m jsonb;
begin
  if not public.sou_admin() then raise exception 'Só o Administrador Master pode mudar perfis'; end if;
  if novo not in ('admin','operador','leitura','qualidade','personalizado') then raise exception 'Perfil inválido'; end if;
  if alvo = auth.uid() then raise exception 'Você não pode mudar o seu próprio perfil'; end if;
  select p.perfil into atual from public.perfis p where p.id = alvo;
  if novo = 'personalizado' then
    select jsonb_object_agg(k, public.pode_de(atual, k)) into m from unnest(array['etapa','rf','editar','comentar','motivo','base','exportar','ocorrencia','alertas','paletes','regras']) k;
    update public.perfis set perfil = novo, permissoes = coalesce(permissoes, m) where id = alvo and perfil <> 'master';
  else
    update public.perfis set perfil = novo where id = alvo and perfil <> 'master';
  end if;
end $$;

-- 2. Validação G.Q na carga
alter table public.cargas add column if not exists validacao_gq jsonb
  check (validacao_gq is null or (jsonb_typeof(validacao_gq) = 'object' and pg_column_size(validacao_gq) < 4000));

drop policy if exists edicao_altera on public.cargas;
create policy edicao_altera on public.cargas for update to authenticated
  using ((select public.pode_editar()) or (select public.sou_qualidade()))
  with check ((select public.pode_editar()) or (select public.sou_qualidade()));

create or replace function public.cargas_confere() returns trigger language plpgsql security definer set search_path to '' as $$
declare canc boolean;
begin
  if auth.uid() is null then return new; end if;
  if new.status is distinct from old.status and not (public.pode('etapa') or public.pode('base')) then
    raise exception 'Seu perfil não permite mudar a etapa da carga.' using errcode = '42501'; end if;
  -- cancelar (ou desfazer o cancelamento) guarda/limpa envio, agenda, PBR, CHEP, R.F., motivo e validação
  canc := new.status is distinct from old.status and (new.status = 0 or old.status = 0);
  -- Qualidade: só valida (e só desfaz a própria validação)
  if public.sou_qualidade() and not public.pode_editar() then
    if (new.envio, new.carga, new.galpao, new.loja, new.rot, new.agenda, new.volume, new.pbr, new.chep, new.obs, new.status, new.rf_info, new.motivo_atraso, new.unidades, new.itens, new.arquivado_em)
       is distinct from (old.envio, old.carga, old.galpao, old.loja, old.rot, old.agenda, old.volume, old.pbr, old.chep, old.obs, old.status, old.rf_info, old.motivo_atraso, old.unidades, old.itens, old.arquivado_em) then
      raise exception 'O perfil Qualidade só registra a validação G.Q.' using errcode = '42501'; end if;
    if new.validacao_gq is not null and new.validacao_gq is distinct from old.validacao_gq and (new.validacao_gq ->> 'por') is distinct from auth.uid()::text then
      raise exception 'A validação fica no nome de quem valida.' using errcode = '42501'; end if;
    if new.validacao_gq is null and old.validacao_gq is not null and (old.validacao_gq ->> 'por') is distinct from auth.uid()::text then
      raise exception 'Só quem validou pode desfazer a validação.' using errcode = '42501'; end if;
    return new;
  end if;
  if new.validacao_gq is distinct from old.validacao_gq and not canc then
    raise exception 'Só o time da Qualidade valida a carga.' using errcode = '42501'; end if;
  if new.rf_info is distinct from old.rf_info and not canc and not (public.pode('rf') or public.pode('base')) then
    raise exception 'Seu perfil não permite marcar R.F.' using errcode = '42501'; end if;
  if new.motivo_atraso is distinct from old.motivo_atraso and not canc and not (public.pode('motivo') or public.pode('editar') or public.pode('base')) then
    raise exception 'Seu perfil não permite informar o motivo do atraso.' using errcode = '42501'; end if;
  if (new.unidades, new.itens) is distinct from (old.unidades, old.itens) and not public.pode('base') then
    raise exception 'Só quem carrega a base pode atualizar os detalhes da carga.' using errcode = '42501'; end if;
  if canc then
    if (new.carga, new.galpao, new.loja, new.rot, new.volume, new.obs) is distinct from (old.carga, old.galpao, old.loja, old.rot, old.volume, old.obs)
       and not (public.pode('editar') or public.pode('base')) then
      raise exception 'Seu perfil não permite editar os dados da carga.' using errcode = '42501'; end if;
  elsif (new.envio, new.carga, new.galpao, new.loja, new.rot, new.agenda, new.volume, new.pbr, new.chep, new.obs)
     is distinct from (old.envio, old.carga, old.galpao, old.loja, old.rot, old.agenda, old.volume, old.pbr, old.chep, old.obs)
     and not (public.pode('editar') or public.pode('base')) then
    raise exception 'Seu perfil não permite editar os dados da carga.' using errcode = '42501'; end if;
  return new;
end $$;

create or replace function public.hist_cargas() returns trigger language plpgsql security definer set search_path to '' as $$
declare mud jsonb := '[]'::jsonb; c text; o jsonb; n jsonb;
begin
  if tg_op = 'INSERT' then
    perform public.registrar('carga', new.id, new.carga, new.envio, 'criou', jsonb_build_array(jsonb_build_object('campo','status','de',null,'para',new.status)));
    return new;
  elsif tg_op = 'DELETE' then
    perform public.registrar('carga', old.id, old.carga, old.envio, 'excluiu', '[]'::jsonb);
    return old;
  end if;
  o := to_jsonb(old); n := to_jsonb(new);
  foreach c in array array['envio','carga','galpao','loja','rot','agenda','volume','pbr','chep','obs','status','rf_info','validacao_gq'] loop
    if (o->c) is distinct from (n->c) then
      mud := mud || jsonb_build_array(jsonb_build_object('campo',c,'de',o->c,'para',n->c));
    end if;
  end loop;
  if old.arquivado_em is null and new.arquivado_em is not null then
    perform public.registrar('carga', new.id, new.carga, new.envio, 'arquivou', mud);
  elsif old.arquivado_em is not null and new.arquivado_em is null then
    perform public.registrar('carga', new.id, new.carga, new.envio, 'reativou', mud);
  elsif jsonb_array_length(mud) > 0 then
    perform public.registrar('carga', new.id, new.carga, coalesce(nullif(new.envio,''), old.envio), 'alterou', mud);
  end if;
  return new;
end $$;

-- 3. Master edita retornos de paletes (com registro de quem, quando e o que era antes)
alter table public.paletes_mov add column if not exists edicoes jsonb not null default '[]'::jsonb
  check (jsonb_typeof(edicoes) = 'array');

create or replace function public.paletes_edita() returns trigger language plpgsql security definer set search_path to '' as $$
declare nome text;
begin
  if auth.uid() is null then return new; end if;
  if old.tipo <> 'retorno' or new.tipo <> 'retorno' then
    raise exception 'Só retornos podem ser editados.' using errcode = '42501'; end if;
  select p.usuario into nome from public.perfis p where p.id = auth.uid();
  new.id := old.id; new.por := old.por; new.por_nome := old.por_nome; new.origem := old.origem; new.criado_em := old.criado_em;
  new.carga := old.carga; new.envio := old.envio;
  if (new.dia, new.pbr, new.chep, new.obs) is distinct from (old.dia, old.pbr, old.chep, old.obs) then
    new.edicoes := coalesce(old.edicoes, '[]'::jsonb) || jsonb_build_array(jsonb_build_object('em', now(), 'por', auth.uid(), 'por_nome', nome,
      'antes', jsonb_build_object('dia', old.dia, 'pbr', old.pbr, 'chep', old.chep, 'obs', old.obs)));
  else
    new.edicoes := old.edicoes;
  end if;
  return new;
end $$;
drop trigger if exists paletes_mov_edita on public.paletes_mov;
create trigger paletes_mov_edita before update on public.paletes_mov for each row execute function public.paletes_edita();

create or replace function public.hist_paletes() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if auth.uid() is null then return coalesce(new, old); end if;
  if tg_op = 'INSERT' then
    perform public.registrar('paletes', new.id::text, nullif(new.carga,''), nullif(new.envio,''), 'registrou ' || new.tipo || ' de paletes',
      jsonb_build_array(jsonb_build_object('campo','dia','de',null,'para',new.dia), jsonb_build_object('campo','pbr','de',null,'para',new.pbr), jsonb_build_object('campo','chep','de',null,'para',new.chep)));
    return new;
  elsif tg_op = 'UPDATE' then
    perform public.registrar('paletes', new.id::text, nullif(new.carga,''), nullif(new.envio,''), 'editou ' || new.tipo || ' de paletes',
      jsonb_build_array(jsonb_build_object('campo','dia','de',old.dia,'para',new.dia), jsonb_build_object('campo','pbr','de',old.pbr,'para',new.pbr),
        jsonb_build_object('campo','chep','de',old.chep,'para',new.chep), jsonb_build_object('campo','obs','de',old.obs,'para',new.obs)));
    return new;
  end if;
  perform public.registrar('paletes', old.id::text, nullif(old.carga,''), nullif(old.envio,''), 'excluiu ' || old.tipo || ' de paletes',
    jsonb_build_array(jsonb_build_object('campo','dia','de',old.dia,'para',null), jsonb_build_object('campo','pbr','de',old.pbr,'para',null)));
  return old;
end $$;
drop trigger if exists paletes_mov_historico on public.paletes_mov;
create trigger paletes_mov_historico after insert or update or delete on public.paletes_mov for each row execute function public.hist_paletes();

drop policy if exists master_edita_retorno on public.paletes_mov;
create policy master_edita_retorno on public.paletes_mov for update to authenticated
  using ((select public.sou_admin()) and tipo = 'retorno')
  with check ((select public.sou_admin()) and tipo = 'retorno');

revoke execute on function public.paletes_edita() from public, anon;

-- (aplicado em seguida) a função do gatilho não precisa ser chamada pela API
revoke execute on function public.paletes_edita() from authenticated;
