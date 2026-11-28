-- =====================================================================
-- Finance · 034 · Parcelas com o texto cortado pelo banco (regra 5)
--
-- O Mercado Pago manda "MERCADOLIVRE*MERCADOLI" na 1ª parcela e
-- "MERCADOLIVRE*MERC" nas seguintes. Comparando o texto inteiro, viravam
-- duas compras e as parcelas seguintes eram previstas de novo (em dobro).
-- private.grupo_parcela: a chave do agrupamento num lugar só, com as
--   17 primeiras letras do texto (igual a grupoParcela da sincronização).
-- v_itens e classificar() passam a usar ela.
-- =====================================================================

create function private.grupo_parcela(p_cartao int, p_descricao text, p_total int, p_compra date)
returns text language sql stable as $$
  select case when p_total is not null then
    p_cartao || '|' || left(upper(regexp_replace(p_descricao, '\s+', ' ', 'g')), 17) || '|' ||
    p_total || '|' || coalesce(to_char(date_trunc('month', p_compra), 'YYYY-MM'), '')
  end
$$;

revoke all on function private.grupo_parcela(int, text, int, date) from public, anon;
grant execute on function private.grupo_parcela(int, text, int, date) to authenticated;


create or replace view v_itens with (security_invoker = true) as
with
tx as (
  select t.*, c.nome as cartao, cat.nome as categoria, n.nome as nome_escolhido,
         -- grupo de parcelas da mesma compra (regra 5)
         private.grupo_parcela(t.cartao_id, t.descricao, t.parcela_total, t.compra_original) as grupo
  from transacoes t
  join cartoes c on c.id = t.cartao_id
  left join categorias cat on cat.id = t.categoria_id
  left join nomes_compra n on n.texto = t.descricao   -- regra 24
  where t.tipo = 'gasto'
),
-- conta fixa cobrada no cartão → qual conta da lista ela é (texto + valor mais próximo)
tx_fixa as (
  select tx.id, f.id as fixa_id, f.valor as esperado
  from tx
  cross join lateral (
    select f.id, f.valor from contas_fixas f
    where f.forma = 'credito' and f.texto_fatura is not null
      and upper(tx.descricao) like '%' || upper(f.texto_fatura) || '%'
      and tx.competencia >= f.inicio and (f.fim is null or tx.competencia <= f.fim)
    order by abs(f.valor - tx.valor) limit 1
  ) f
  where tx.categoria = 'Conta fixa'
),
reais as (
  select tx.*,
         lag(tx.valor) over (partition by tx.grupo order by tx.parcela_num) as valor_parcela_anterior
  from tx
),
ultima_parcela as (
  select distinct on (grupo) * from tx
  where grupo is not null
  order by grupo, parcela_num desc
),
meses_futuros as (
  select date_trunc('month', current_date)::date + interval '12 months' as ate
)

-- 1) compras, parcelas e contas fixas cobradas no cartão (reais)
select 'tx:' || r.id as ref, r.competencia,
       case when r.categoria = 'Conta fixa' then 'Conta fixa'
            when r.parcela_total is not null then 'Parcela' else 'Cartão' end as tipo,
       coalesce(r.nome_escolhido, r.descricao) || coalesce(' ' || r.parcela_num || '/' || r.parcela_total, '') as descricao,
       r.valor, r.categoria, 'Real' as status,
       case
         when tf.esperado is not null and abs(tf.esperado - r.valor) >= 0.01
           then 'Esperado ' || to_char(tf.esperado, 'FM999G990D00')
         when r.grupo is not null and r.valor_parcela_anterior is not null
              and abs(r.valor_parcela_anterior - r.valor) > 0.05
           then 'Parcela anterior ' || to_char(r.valor_parcela_anterior, 'FM999G990D00')
       end as divergencia,
       r.cartao as origem, r.data,
       r.id as src_transacao, null::int as src_debito, null::int as src_abastecimento
from reais r
left join tx_fixa tf on tf.id = r.id

union all
-- 2) parcelas futuras previstas, a partir da última parcela conhecida (herdam os rateios dela)
select 'prev:' || u.id || ':' || k, (u.competencia + (k - u.parcela_num) * interval '1 month')::date,
       'Parcela', coalesce(u.nome_escolhido, u.descricao) || ' ' || k || '/' || u.parcela_total,
       u.valor, u.categoria, 'Previsto', null,
       u.cartao, (u.data + (k - u.parcela_num) * interval '1 month')::date,
       u.id, null, null
from ultima_parcela u
cross join lateral generate_series(u.parcela_num + 1, u.parcela_total) as k

union all
-- 3) contas fixas: previstas (crédito ainda não cobrado) ou esperadas (débito)
select 'fixa:' || f.id || ':' || to_char(m, 'YYYY-MM'), m::date,
       'Conta fixa', f.nome, f.valor, 'Conta fixa',
       case f.forma when 'credito' then 'Previsto' else 'Esperado' end, null,
       'Contas fixas', null, null, null, null
from contas_fixas f
cross join meses_futuros mf
cross join lateral generate_series(f.inicio, coalesce(f.fim, mf.ate), interval '1 month') as m
where f.forma = 'debito'
   or not exists (select 1 from tx_fixa tf join transacoes t on t.id = tf.id
                  where tf.fixa_id = f.id and t.competencia = m::date)

union all
-- 4) débitos (avulsos ou parcelados: um lançamento por mês)
select 'deb:' || d.id || ':' || k, (d.competencia_inicio + k * interval '1 month')::date,
       'Débito', d.descricao || case when d.parcelas > 1 then ' (' || (k + 1) || ' de ' || d.parcelas || ')' else '' end,
       d.valor, cat.nome, 'Manual', null, 'Débito', null,
       null, d.id, null
from debitos d
left join categorias cat on cat.id = d.categoria_id
cross join lateral generate_series(0, d.parcelas - 1) as k

union all
-- 5) gasolina: conta no mês anterior ao vencimento do cartão
select 'gas:' || a.id,
       (date_trunc('month', a.data)
         + ((case when extract(day from a.data) <= c.dia_fechamento then 0 else 1 end)
            + c.meses_ate_vencer - 1) * interval '1 month')::date,
       'Gasolina', 'Gasolina ' || c.nome, a.valor, 'Gasolina', 'Manual', null,
       c.nome, a.data, null, null, a.id
from abastecimentos a
join cartoes c on c.id = a.cartao_id

union all
-- 6) renda
select 'renda:' || r.id, r.competencia, 'Renda', r.fonte, r.valor, 'Renda', 'Manual', null,
       'Renda', null, null, null, null
from renda r

union all
-- 7) compras importadas de outra pessoa (regra 23): sem parcela = Cartão, com parcela = Parcela;
--    a origem é a pessoa de quem veio (vira "Pagar <pessoa>" no fechamento)
select 'imp:' || m.id, m.competencia,
       case when m.parcela_total is not null then 'Parcela' else 'Cartão' end,
       m.descricao || coalesce(' ' || m.parcela_num || '/' || m.parcela_total, ''),
       m.valor, cat.nome, 'Real', null, m.origem, m.data,
       null, null, null
from importados m
left join categorias cat on cat.id = m.categoria_id

union all
-- 8) parcelas seguintes das importadas, previstas a partir da última importada de cada compra,
--    só nos meses que ainda não foram importados daquela pessoa
select 'imp:' || u.id || ':' || k, (u.competencia + (k - u.parcela_num) * interval '1 month')::date,
       'Parcela', u.descricao || ' ' || k || '/' || u.parcela_total,
       u.valor, cat.nome, 'Previsto', null, u.origem, null,
       null, null, null
from (
  select distinct on (m.origem, m.descricao, m.parcela_total) m.*
  from importados m
  where m.parcela_total is not null
  order by m.origem, m.descricao, m.parcela_total, m.competencia desc
) u
left join categorias cat on cat.id = u.categoria_id
cross join lateral generate_series(u.parcela_num + 1, u.parcela_total) as k
where (u.competencia + (k - u.parcela_num) * interval '1 month')::date
      > (select max(x.competencia) from importados x where x.origem = u.origem);


create or replace function public.classificar(p_transacao text, p_categoria smallint, p_rateios jsonb default '[]')
returns int
language plpgsql
security invoker
set search_path = public
as $$
declare
  t      transacoes%rowtype;
  alvos  text[];
  partes numeric;
begin
  select * into t from transacoes where id = p_transacao;
  if not found then
    raise exception 'Compra não encontrada';
  end if;

  if p_categoria is null then
    raise exception 'Escolha uma categoria';
  end if;

  if jsonb_typeof(p_rateios) <> 'array' then
    raise exception 'Divisão inválida';
  end if;

  if (select count(*) <> count(distinct r->>'pessoa_id') from jsonb_array_elements(p_rateios) r) then
    raise exception 'A mesma pessoa aparece duas vezes na divisão';
  end if;

  -- parte dos outros (valor fixo + %) não pode passar do valor da compra
  select coalesce(sum(coalesce((r->>'valor')::numeric, abs(t.valor) * (r->>'percentual')::numeric / 100)), 0)
    into partes
  from jsonb_array_elements(p_rateios) r;
  if partes > abs(t.valor) + 0.005 then
    raise exception 'A divisão passa do valor da compra';
  end if;

  alvos := array[t.id];
  if t.parcela_total is not null then
    select array_agg(x.id) into alvos
    from transacoes x
    where x.tipo = 'gasto'
      and x.cartao_id = t.cartao_id
      and private.grupo_parcela(x.cartao_id, x.descricao, x.parcela_total, x.compra_original)
        = private.grupo_parcela(t.cartao_id, t.descricao, t.parcela_total, t.compra_original)
      and x.parcela_num >= t.parcela_num;
  end if;

  update transacoes
     set categoria_id = p_categoria, revisado = true, atualizado_em = now()
   where id = any(alvos);

  delete from rateios where transacao_id = any(alvos);

  insert into rateios (transacao_id, pessoa_id, valor, percentual)
  select a, (r->>'pessoa_id')::smallint, (r->>'valor')::numeric, (r->>'percentual')::numeric
  from unnest(alvos) a
  cross join jsonb_array_elements(p_rateios) r;

  return array_length(alvos, 1);
end;
$$;
