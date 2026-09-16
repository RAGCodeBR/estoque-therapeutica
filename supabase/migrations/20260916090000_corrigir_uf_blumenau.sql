-- Corrige exclusivamente a UF exibida da filial Blumenau.
-- A execução repetida mantém o mesmo resultado e não altera estoque, pedidos ou estrutura.
update public.filiais
set cidade = 'Blumenau, MT'
where id = 'blumenau'
  and cidade is distinct from 'Blumenau, MT';
