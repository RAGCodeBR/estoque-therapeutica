-- Confere os dados existentes antes e depois da mudança de esquema, na mesma transação.
do $$
declare
  v_lock_timeout text := current_setting('lock_timeout');
  v_antes jsonb;
  v_atual jsonb;
  v_etapa integer;
begin
  perform set_config('lock_timeout', '3s', true);
  lock table public.produtos in access exclusive mode;
  lock table public.estoque_filiais, public.movimentacoes, public.pedidos, public.pedido_itens in share mode nowait;
  perform set_config('lock_timeout', v_lock_timeout, true);

  for v_etapa in 1..2 loop
    with registros as (
      select 'produtos' as tabela, to_jsonb(p) - 'monitorar_estoque_minimo' as registro from public.produtos p
      union all select 'estoque_filiais', to_jsonb(e) from public.estoque_filiais e
      union all select 'movimentacoes', to_jsonb(m) from public.movimentacoes m
      union all select 'pedidos', to_jsonb(p) from public.pedidos p
      union all select 'pedido_itens', to_jsonb(i) from public.pedido_itens i
    ), resumos as (
      select tabela, count(*) as total, md5(string_agg(assinatura, '' order by assinatura)) as assinatura
      from (select tabela, md5(registro::text) as assinatura from registros) registros_assinados
      group by tabela
    )
    select coalesce(jsonb_object_agg(tabela, to_jsonb(resumos) - 'tabela'), '{}'::jsonb) into v_atual
    from resumos;

    if v_etapa = 1 then
      v_antes := v_atual;
      alter table public.produtos
        add column if not exists monitorar_estoque_minimo boolean not null default true;
    elsif v_atual is distinct from v_antes then
      raise exception 'A verificação de integridade do estoque e dos históricos falhou.';
    end if;
  end loop;

  raise notice 'Integridade confirmada: % produtos, % registros de estoque das filiais, % movimentações, % pedidos e % itens de pedido.',
    coalesce(v_atual -> 'produtos' ->> 'total', '0'),
    coalesce(v_atual -> 'estoque_filiais' ->> 'total', '0'),
    coalesce(v_atual -> 'movimentacoes' ->> 'total', '0'),
    coalesce(v_atual -> 'pedidos' ->> 'total', '0'),
    coalesce(v_atual -> 'pedido_itens' ->> 'total', '0');
end;
$$;

create or replace function public.atualizar_monitoramento_estoque_minimo(
  p_produtos text[],
  p_monitorar boolean
)
returns void
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_atualizados integer;
begin
  if public.meu_papel() is distinct from 'cd_admin' then
    raise exception 'Apenas administradores do CD podem alterar o monitoramento.' using errcode = '42501';
  end if;

  if coalesce(cardinality(p_produtos), 0) = 0 or p_monitorar is null then
    raise exception 'Selecione os produtos e a configuração de monitoramento.';
  end if;

  update public.produtos
  set monitorar_estoque_minimo = p_monitorar,
      atualizado_em = now()
  where id = any(p_produtos) and ativo;

  get diagnostics v_atualizados = row_count;
  if v_atualizados <> cardinality(p_produtos) then
    raise exception 'A seleção mudou. Atualize a lista de produtos e tente novamente.';
  end if;
end;
$$;

revoke execute on function public.atualizar_monitoramento_estoque_minimo(text[], boolean) from public, anon;
grant execute on function public.atualizar_monitoramento_estoque_minimo(text[], boolean) to authenticated;
