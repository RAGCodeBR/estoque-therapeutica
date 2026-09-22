-- Reserva o estoque ao aprovar um item e converte a reserva em baixa somente no envio.
-- A coluna quantidade_enviada já guarda a quantidade aprovada; enquanto o item
-- permanece pendente, ela representa uma reserva ativa.

alter table public.pedido_itens
  add column if not exists quantidade_enviada integer;

alter table public.pedido_itens
  drop constraint if exists pedido_itens_quantidade_enviada_check;

alter table public.pedido_itens
  add constraint pedido_itens_quantidade_enviada_check
  check (quantidade_enviada is null or (quantidade_enviada > 0 and quantidade_enviada <= quantidade_solicitada));

create or replace function public.reservar_item_pedido(
  p_pedido_id text,
  p_produto_id text,
  p_quantidade integer
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_solicitada integer;
  v_situacao text;
  v_estoque_fisico integer;
  v_reservado_outros integer;
  v_disponivel integer;
  v_agora timestamptz := now();
begin
  if public.meu_papel() <> 'cd_admin' then
    raise exception 'Apenas administradores do CD podem reservar estoque.';
  end if;

  select quantidade_solicitada, situacao
    into v_solicitada, v_situacao
  from public.pedido_itens
  where pedido_id = p_pedido_id and produto_id = p_produto_id
  for update;

  if not found then
    raise exception 'Item do pedido não encontrado.';
  end if;

  if v_situacao <> 'pendente' then
    raise exception 'Este item já foi analisado.';
  end if;

  if p_quantidade is null or p_quantidade < 1 or p_quantidade > v_solicitada then
    raise exception 'A quantidade reservada deve estar entre 1 e a quantidade solicitada.';
  end if;

  select quantidade
    into v_estoque_fisico
  from public.produtos
  where id = p_produto_id and ativo = true
  for update;

  if not found then
    raise exception 'Produto ativo não encontrado no estoque do CD.';
  end if;

  select coalesce(sum(quantidade_enviada), 0)::integer
    into v_reservado_outros
  from public.pedido_itens
  where produto_id = p_produto_id
    and situacao = 'pendente'
    and quantidade_enviada is not null
    and pedido_id <> p_pedido_id;

  v_disponivel := v_estoque_fisico - v_reservado_outros;

  if p_quantidade > v_disponivel then
    raise exception 'Estoque disponível insuficiente. Disponível: %, solicitado para reserva: %.',
      greatest(v_disponivel, 0), p_quantidade;
  end if;

  update public.pedido_itens
  set quantidade_enviada = p_quantidade
  where pedido_id = p_pedido_id and produto_id = p_produto_id;

  update public.pedidos
  set analisado_em = v_agora,
      atualizado_em = v_agora
  where id = p_pedido_id;

  return v_disponivel - p_quantidade;
end;
$$;

create or replace function public.enviar_pedido_reservado(
  p_pedido_id text,
  p_data_envio date
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_filial_id text;
  v_observacao text;
  v_agora timestamptz := now();
  v_item record;
  v_saldo_antes integer;
  v_total_enviado integer := 0;
begin
  if public.meu_papel() <> 'cd_admin' then
    raise exception 'Apenas administradores do CD podem enviar pedidos.';
  end if;

  if p_data_envio is null then
    raise exception 'Informe a data de envio.';
  end if;

  select filial_id, observacao
    into v_filial_id, v_observacao
  from public.pedidos
  where id = p_pedido_id
  for update;

  if not found then
    raise exception 'Pedido não encontrado.';
  end if;

  perform 1
  from public.pedido_itens
  where pedido_id = p_pedido_id
  order by produto_id
  for update;

  if exists (
    select 1
    from public.pedido_itens
    where pedido_id = p_pedido_id
      and situacao = 'pendente'
      and quantidade_enviada is null
  ) then
    raise exception 'Analise todos os itens antes de enviar o pedido.';
  end if;

  for v_item in
    select produto_id, quantidade_enviada
    from public.pedido_itens
    where pedido_id = p_pedido_id
      and situacao = 'pendente'
      and quantidade_enviada is not null
    order by produto_id
  loop
    select quantidade
      into v_saldo_antes
    from public.produtos
    where id = v_item.produto_id and ativo = true
    for update;

    if not found or v_saldo_antes < v_item.quantidade_enviada then
      raise exception 'O estoque físico do produto % não atende à reserva de % unidade(s).',
        v_item.produto_id, v_item.quantidade_enviada;
    end if;

    -- Libera a reserva antes da baixa. A transação garante que nenhuma outra
    -- sessão observe um estado intermediário.
    update public.pedido_itens
    set situacao = 'em_transito'
    where pedido_id = p_pedido_id and produto_id = v_item.produto_id;

    update public.produtos
    set quantidade = quantidade - v_item.quantidade_enviada,
        atualizado_em = v_agora
    where id = v_item.produto_id;

    insert into public.movimentacoes (
      id, produto_id, tipo, quantidade, saldo_antes, saldo_depois,
      observacao, filial_id, pedido_id, criado_em
    ) values (
      gen_random_uuid()::text,
      v_item.produto_id,
      'transferencia',
      v_item.quantidade_enviada,
      v_saldo_antes,
      v_saldo_antes - v_item.quantidade_enviada,
      coalesce(nullif(v_observacao, ''), 'Pedido enviado pelo CD em ' || to_char(p_data_envio, 'DD/MM/YYYY') || '.'),
      v_filial_id,
      p_pedido_id,
      v_agora
    );

    v_total_enviado := v_total_enviado + 1;
  end loop;

  update public.pedidos
  set situacao = case when v_total_enviado > 0 then 'em_transito' else 'recusado' end,
      entrega_prevista = case when v_total_enviado > 0 then p_data_envio else entrega_prevista end,
      recebido_em = null,
      analisado_em = v_agora,
      atualizado_em = v_agora,
      observacao_matriz = case
        when v_total_enviado > 0 then 'Pedido enviado pelo CD em ' || to_char(p_data_envio, 'DD/MM/YYYY') || '.'
        else observacao_matriz
      end
  where id = p_pedido_id;
end;
$$;

create or replace function public.recusar_item_pedido_reservado(
  p_pedido_id text,
  p_produto_id text,
  p_motivo text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_situacao text;
  v_situacao_pedido text;
  v_agora timestamptz := now();
begin
  if public.meu_papel() <> 'cd_admin' then
    raise exception 'Apenas administradores do CD podem recusar itens.';
  end if;

  perform 1 from public.pedidos where id = p_pedido_id for update;
  if not found then
    raise exception 'Pedido não encontrado.';
  end if;

  select situacao into v_situacao
  from public.pedido_itens
  where pedido_id = p_pedido_id and produto_id = p_produto_id
  for update;

  if not found then
    raise exception 'Item do pedido não encontrado.';
  end if;

  if v_situacao not in ('pendente', 'aguardando_compra') then
    raise exception 'Este item já foi enviado ou recebido e não pode ser recusado.';
  end if;

  update public.pedido_itens
  set situacao = 'recusado',
      quantidade_enviada = null,
      observacao_matriz = coalesce(nullif(btrim(p_motivo), ''), 'Item recusado pelo CD.')
  where pedido_id = p_pedido_id and produto_id = p_produto_id;

  select case
    when every(situacao = 'recusado') then 'recusado'
    when bool_or(situacao = 'em_transito') then 'em_transito'
    when bool_or(situacao = 'aguardando_compra') then 'aguardando_compra'
    else 'pendente'
  end into v_situacao_pedido
  from public.pedido_itens
  where pedido_id = p_pedido_id;

  update public.pedidos
  set situacao = v_situacao_pedido,
      analisado_em = v_agora,
      atualizado_em = v_agora
  where id = p_pedido_id;
end;
$$;

create or replace function public.proteger_estoque_reservado()
returns trigger
language plpgsql
set search_path = public
as $$
declare
  v_reservado integer;
begin
  select coalesce(sum(quantidade_enviada), 0)::integer
    into v_reservado
  from public.pedido_itens
  where produto_id = new.id
    and situacao = 'pendente'
    and quantidade_enviada is not null;

  if new.quantidade < v_reservado then
    raise exception 'A operação deixaria o estoque abaixo das % unidade(s) reservadas.', v_reservado;
  end if;

  return new;
end;
$$;

drop trigger if exists produtos_proteger_estoque_reservado on public.produtos;
create trigger produtos_proteger_estoque_reservado
before update of quantidade on public.produtos
for each row execute function public.proteger_estoque_reservado();

revoke execute on function public.reservar_item_pedido(text, text, integer) from public, anon;
revoke execute on function public.enviar_pedido_reservado(text, date) from public, anon;
revoke execute on function public.recusar_item_pedido_reservado(text, text, text) from public, anon;
grant execute on function public.reservar_item_pedido(text, text, integer) to authenticated;
grant execute on function public.enviar_pedido_reservado(text, date) to authenticated;
grant execute on function public.recusar_item_pedido_reservado(text, text, text) to authenticated;
