-- v6 (30/12/2026): conferência G.Q por item (turno, PLU, fabricação, validade, lote, quantidade, não conformidades)
-- 1. coluna nova
alter table public.cargas add column if not exists conferencia_gq jsonb;

-- 2. regras: só a Qualidade preenche a conferência; conferir, validar e desfazer só com a carga em Em produção (3) ou Produzida (4)
create or replace function public.cargas_confere() returns trigger language plpgsql security definer set search_path to '' as $$
declare canc boolean;
begin
  if auth.uid() is null then return new; end if;
  if new.status is distinct from old.status and not (public.pode('etapa') or public.pode('base')) then
    raise exception 'Seu perfil não permite mudar a etapa da carga.' using errcode = '42501'; end if;
  canc := new.status is distinct from old.status and (new.status = 0 or old.status = 0);
  if public.sou_qualidade() and not public.pode_editar() then
    if (new.envio, new.carga, new.galpao, new.loja, new.rot, new.agenda, new.volume, new.pbr, new.chep, new.obs, new.status, new.rf_info, new.motivo_atraso, new.unidades, new.itens, new.arquivado_em)
       is distinct from (old.envio, old.carga, old.galpao, old.loja, old.rot, old.agenda, old.volume, old.pbr, old.chep, old.obs, old.status, old.rf_info, old.motivo_atraso, old.unidades, old.itens, old.arquivado_em) then
      raise exception 'O perfil Qualidade só registra a validação G.Q.' using errcode = '42501'; end if;
    if (new.validacao_gq is distinct from old.validacao_gq or new.conferencia_gq is distinct from old.conferencia_gq) and old.status not in (3, 4) then
      raise exception 'A conferência G.Q só pode ser feita ou desfeita com a carga em produção ou produzida.' using errcode = '42501'; end if;
    if old.validacao_gq is not null and new.validacao_gq is not null and new.conferencia_gq is distinct from old.conferencia_gq then
      raise exception 'Desfaça a validação antes de mudar a conferência.' using errcode = '42501'; end if;
    if new.conferencia_gq is not null and new.conferencia_gq is distinct from old.conferencia_gq and (new.conferencia_gq ->> 'por') is distinct from auth.uid()::text then
      raise exception 'A conferência fica no nome de quem confere.' using errcode = '42501'; end if;
    if new.validacao_gq is not null and new.validacao_gq is distinct from old.validacao_gq and (new.validacao_gq ->> 'por') is distinct from auth.uid()::text then
      raise exception 'A validação fica no nome de quem valida.' using errcode = '42501'; end if;
    if new.validacao_gq is null and old.validacao_gq is not null and (old.validacao_gq ->> 'por') is distinct from auth.uid()::text then
      raise exception 'Só quem validou pode desfazer a validação.' using errcode = '42501'; end if;
    return new;
  end if;
  if new.validacao_gq is distinct from old.validacao_gq and not canc then
    raise exception 'Só o time da Qualidade valida a carga.' using errcode = '42501'; end if;
  if new.conferencia_gq is distinct from old.conferencia_gq then
    raise exception 'Só o time da Qualidade faz a conferência G.Q.' using errcode = '42501'; end if;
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

-- 3. histórico: registra a conferência de forma resumida (quantidade de itens), sem copiar a conferência inteira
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
  if (o->'conferencia_gq') is distinct from (n->'conferencia_gq') then
    mud := mud || jsonb_build_array(jsonb_build_object('campo','conferencia_gq',
      'de',  case when jsonb_typeof(o->'conferencia_gq') = 'object' then to_jsonb(coalesce(jsonb_array_length(o->'conferencia_gq'->'itens'),0)::text || ' itens') else null end,
      'para',case when jsonb_typeof(n->'conferencia_gq') = 'object' then to_jsonb(coalesce(jsonb_array_length(n->'conferencia_gq'->'itens'),0)::text || ' itens') else null end));
  end if;
  if old.arquivado_em is null and new.arquivado_em is not null then
    perform public.registrar('carga', new.id, new.carga, new.envio, 'arquivou', mud);
  elsif old.arquivado_em is not null and new.arquivado_em is null then
    perform public.registrar('carga', new.id, new.carga, new.envio, 'reativou', mud);
  elsif jsonb_array_length(mud) > 0 then
    perform public.registrar('carga', new.id, new.carga, coalesce(nullif(new.envio,''), old.envio), 'alterou', mud);
  end if;
  return new;
end $$;
