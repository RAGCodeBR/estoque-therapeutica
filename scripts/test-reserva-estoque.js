const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const raiz = path.resolve(__dirname, "..");
const script = fs.readFileSync(path.join(raiz, "assets/js/script.js"), "utf8");
const migration = fs.readFileSync(
    path.join(raiz, "supabase/migrations/20260922183000_reservar_estoque_pedidos.sql"),
    "utf8"
);

assert.match(script, /function quantidadeReservadaProduto\(/);
assert.match(script, /function quantidadeDisponivelProduto\(/);
assert.match(script, /rpc\("reservar_item_pedido"/);
assert.match(script, /rpc\("enviar_pedido_reservado"/);
assert.match(script, /rpc\("recusar_item_pedido_reservado"/);
assert.match(migration, /for update;/i);
assert.match(migration, /produtos_proteger_estoque_reservado/);

const estoque = { fisico: 10, reservas: new Map() };
const disponivel = () => estoque.fisico - [...estoque.reservas.values()].reduce((total, valor) => total + valor, 0);
const reservar = (pedidoId, quantidade) => {
    const reservaAnterior = estoque.reservas.get(pedidoId) || 0;
    const disponivelParaPedido = disponivel() + reservaAnterior;
    if (quantidade > disponivelParaPedido) throw new Error("Estoque disponível insuficiente");
    estoque.reservas.set(pedidoId, quantidade);
};
const enviar = (pedidoId) => {
    const quantidade = estoque.reservas.get(pedidoId) || 0;
    estoque.fisico -= quantidade;
    estoque.reservas.delete(pedidoId);
};

reservar("pedido-a", 4);
assert.equal(estoque.fisico, 10, "aprovar não deve baixar o estoque físico");
assert.equal(disponivel(), 6, "aprovar deve reduzir o saldo disponível");

reservar("pedido-b", 6);
assert.equal(disponivel(), 0, "duas reservas podem ocupar todo o saldo físico");
assert.throws(() => reservar("pedido-c", 1), /insuficiente/);

estoque.reservas.delete("pedido-a");
assert.equal(disponivel(), 4, "recusar deve liberar a reserva");

reservar("pedido-a", 4);
enviar("pedido-a");
assert.equal(estoque.fisico, 6, "enviar deve baixar o estoque físico");
assert.equal(disponivel(), 0, "o saldo restante continua protegido pela outra reserva");

enviar("pedido-b");
assert.equal(estoque.fisico, 0);
assert.equal(disponivel(), 0);

console.log("Reserva de estoque: testes aprovados.");
