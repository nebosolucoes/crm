-- 0293 — Transferir para uma pessoa de outro setor leva a conversa para o setor dela
--
-- Pedido do dono em 02/12/2026: o atendente não conseguia transferir para um
-- colega de outro setor. A recusa era regra (spec 20 §3.4, na rota): `agent` só
-- transferia para quem dividia um setor com ele. A regra saiu da rota; o que
-- faltava era o banco acompanhar, porque a spec mandava a conversa MANTER o
-- setor de origem — quem recebia via a conversa por estar atribuída a ele, mas
-- ao devolvê-la para a fila ela caía na fila do setor antigo, que ele não vê.
--
-- `fn_conversation_assign`, só quando `p_reason = 'transfer'` e há destino:
--
--   1. o destino já atende no setor da conversa  → o setor não muda;
--   2. senão, o destino atende em algum setor ATIVO → a conversa vai para ele.
--      Em mais de um: o setor em que a pessoa entrou PRIMEIRO
--      (`sector_members.created_at`, depois o id — só para ser determinístico);
--   3. o destino não atende em setor nenhum        → o setor não muda.
--
-- Claim, rodízio, handoff e release não tocam no setor, como antes. O evento em
-- `conversation_assignment_events` ganha `from_sector_id`/`to_sector_id` quando
-- o setor mudou (as colunas existem desde a 0278), para a troca ficar visível.
--
-- Mesma assinatura, mesmo corpo da versão anterior fora o bloco acima:
-- `create or replace` preserva os grants. Idempotente.

create or replace function public.fn_conversation_assign(p_organization_id uuid, p_conversation_id uuid, p_to_user_id uuid, p_reason text, p_expected_assignee uuid default null::uuid, p_enforce_expected boolean default false)
 returns setof conversations
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_from       uuid;
  v_sector     uuid;
  v_new_sector uuid;
  v_handover   uuid;
  v_conv       public.conversations%rowtype;
begin
  if not public.fn_support_write_allowed(p_organization_id) then raise exception 'support_readonly' using errcode='42501'; end if;
  if auth.uid() is not null
     and not public.fn_role_at_least(p_organization_id, 'agent') then
    raise exception 'caller_not_authorized_for_org'
      using hint = 'caller must be an active agent+ member of the organization';
  end if;

  if p_to_user_id is not null then
    if coalesce(public.fn_member_role_in_org(p_to_user_id, p_organization_id), 'none')
         not in ('agent','manager','admin') then
      raise exception 'assignee_not_eligible_member'
        using hint = 'target must be an active agent+ member of the organization';
    end if;
  end if;

  select assigned_to_user_id, sector_id, handover_from_user_id
    into v_from, v_sector, v_handover
    from public.conversations
   where id = p_conversation_id
     and organization_id = p_organization_id
     for no key update;

  if not found then
    return;
  end if;

  if p_enforce_expected and v_from is distinct from p_expected_assignee then
    return;
  end if;

  -- Depois do optimistic lock, de propósito: claim perdido segue devolvendo 0 linhas
  -- (a rota responde 409), nunca erro. Setores (migration 0278): quem chama com a sessão só mexe no que VÊ. A RLS
  -- esconde a conversa de outro setor da lista, mas a RPC recebe o id — sem
  -- esta linha, um agent de fora do setor pegaria a conversa adivinhando o uuid.
  if auth.uid() is not null
     and not public.fn_can_view_conversation(p_organization_id, v_from, v_sector, v_handover) then
    raise exception 'conversation_not_visible' using errcode = '42501';
  end if;

  -- Transferência para uma pessoa (migration 0293): a conversa acompanha o
  -- setor de quem recebe, a não ser que ela já atenda no setor em que a
  -- conversa está. Devolvida para a fila, cai na fila que o novo dono vê.
  v_new_sector := v_sector;
  if p_reason = 'transfer' and p_to_user_id is not null
     and not exists (
       select 1 from public.sector_members m
        where m.organization_id = p_organization_id
          and m.sector_id = v_sector
          and m.user_id = p_to_user_id
     ) then
    select m.sector_id into v_new_sector
      from public.sector_members m
      join public.sectors s
        on s.organization_id = m.organization_id and s.id = m.sector_id
     where m.organization_id = p_organization_id
       and m.user_id = p_to_user_id
       and s.is_active
     order by m.created_at, m.sector_id
     limit 1;
    v_new_sector := coalesce(v_new_sector, v_sector);
  end if;

  update public.conversations
     set assigned_to_user_id = p_to_user_id,
         sector_id = v_new_sector,
         -- Desnormalizado JUNTO com o dono, na mesma transação: nunca existe
         -- uma janela em que id e nome discordam. NULL junto com o id quando
         -- a atribuição é removida (release) — nunca sobra um nome órfão de
         -- dono nenhum. Lido de auth.users porque quem chama esta função
         -- (RPC) não necessariamente tem acesso ao Admin API — a definer
         -- resolve por dentro.
         assigned_to_user_name = case
           when p_to_user_id is null then null
           else (select raw_user_meta_data ->> 'full_name' from auth.users where id = p_to_user_id)
         end,
         assigned_at = case when p_to_user_id is null then null else now() end,
         assignee_kind = case when p_to_user_id is null then null else 'user' end,
         status = case when p_to_user_id is null then 'open' else 'claimed' end,
         status_changed_at = now(),
         unread_count_for_assignee = 0,
         bot_silenced_until = case
           when p_reason = 'routing'  then bot_silenced_until
           when p_to_user_id is null  then (case when last_handoff_at is null
                                                 then null
                                                 else bot_silenced_until end)
           else 'infinity'::timestamptz
         end,
         -- Passagem de bastão (migration 0278): numa transferência pessoa →
         -- pessoa, quem transferiu continua vendo até o novo dono responder.
         -- Release não tem a quem passar; a conversa voltar para quem passava
         -- encerra a passagem; claim/routing/handoff preservam a que existir.
         handover_from_user_id = case
           when p_to_user_id is null then null
           when p_to_user_id = v_handover then null
           when p_reason = 'transfer' and v_from is not null and v_from is distinct from p_to_user_id then v_from
           else handover_from_user_id
         end,
         handover_started_at = case
           when p_to_user_id is null then null
           when p_to_user_id = v_handover then null
           when p_reason = 'transfer' and v_from is not null and v_from is distinct from p_to_user_id then now()
           else handover_started_at
         end,
         updated_at = now()
   where id = p_conversation_id
   returning * into v_conv;

  insert into public.conversation_assignment_events
    (organization_id, conversation_id, from_user_id, to_user_id, changed_by, reason, from_sector_id, to_sector_id)
  values
    (p_organization_id, p_conversation_id, v_from, p_to_user_id, auth.uid(), p_reason,
     case when v_new_sector is distinct from v_sector then v_sector end,
     case when v_new_sector is distinct from v_sector then v_new_sector end);

  return next v_conv;
end;
$function$;
