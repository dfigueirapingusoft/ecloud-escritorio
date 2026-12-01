# Cobrança de honorários

Pedido do Daniel em 01/12/2026: todo escritório cobra os honorários dos
clientes todo mês. O Ecloud deixa o escritório cadastrar uma **chave Pix** no
cadastro do escritório para a cobrança convencional e também cobrar pela
**Stone**, pelo **Asaas** e pelos bancos **BTG** e **C6** via API. Stone e
Asaas já funcionam em produção no app Mecânico VIP (repositório
`mecanico-vip`, `db/21_mv_billing_api.sql`); BTG e C6 ainda não.

**Fase 1 (este documento):** modelo de dados, VPD, contratos e specs. Os
bodies, as páginas e o deploy ficam para as fases seguintes, com aprovação a
cada fase.

* DDL: `db/01i_tabelas_honorarios.sql`; VPD: `db/02_vpd.sql`; specs:
  `db/03i_pacotes_spec_honorarios.sql` (e constantes em `PKG_RTC_HTTP` e
  `PKG_RTC_CONFIG`, `db/03_pacotes_spec.sql`); configuração:
  `db/05_dados_iniciais.sql`; teste: `db/testes/fase1_vpd.sql` (bloco
  "Cobrança de honorários").
* Contratos: `docs/contratos/openapi-asaas.json` (novo),
  `docs/contratos/openapi-stone.json` (Pix, linha digitável e `GET /orders`
  acrescentados), `docs/contratos/pix-brcode-estatico.md` (novo).

## 1. Não confundir com a assinatura

| | Assinatura (`docs/07`) | Honorários (este módulo) |
|---|---|---|
| Quem cobra | a plataforma Ecloud | o escritório |
| Quem paga | o escritório | o cliente do escritório |
| Conta no provedor | da plataforma | do escritório |
| Credencial | Web Credential `STONE_API_KEY` (uma) | Web Credential `HON_<CONTA_ID>` (uma por conta do escritório) |
| Pacotes | `PKG_STONE_API`, `PKG_ECLOUD_ASSINATURA` | `PKG_HON_STONE`, `PKG_HON_ASAAS`, `PKG_PIX_BRCODE`, `PKG_HONORARIO` |

Os dois usam o mesmo contrato da Stone e o mesmo `PKG_RTC_HTTP`; muda só a
credencial (`p_credencial_static_id`), como já acontece na Focus.

## 2. Meios de cobrança

| Meio | Como funciona | Baixa | Situação na fase 1 |
|---|---|---|---|
| `PIX_ESTATICO` | chave Pix do cadastro do escritório; o Ecloud monta o copia e cola (BR Code estático, com valor e txid) e o QR Code | manual (o escritório confere o extrato; o txid `HON<id>` ajuda a achar o crédito) | contrato pronto (`pix-brcode-estatico.md`) |
| `STONE` | conta Stone (Pagar.me v5) do escritório; Pix, boleto ou link de pagamento | automática (webhook ou conferência periódica) | contrato pronto (mesmo da assinatura + Pix) |
| `ASAAS` | conta Asaas do escritório; Pix, boleto ou link (UNDEFINED) | automática (webhook criado pelo Ecloud) | contrato pronto (`openapi-asaas.json`) |
| `BTG` | API de cobrança do BTG Pactual Empresas | automática | documentação lida, contrato a montar: ver seção 7 |
| `C6` | API do C6 Bank | automática | **sem contrato**: ver seção 7 |

O modelo já aceita BTG e C6 (domínio das colunas), mas os pacotes recusam
esses meios (`ORA-20213`) até o contrato oficial estar em `docs/contratos`.

## 3. Modelo de dados

```
ESCRITORIO (+ PIX_TIPO_CHAVE, PIX_CHAVE, PIX_RECEBEDOR, PIX_CIDADE)
   │
   ├── HONORARIO_CONTA        conta do escritório num provedor + ambiente
   │        │                  (chave na Web Credential HON_<CONTA_ID>)
   ├── HONORARIO_CONTRATO ────┤ honorário mensal do cliente (valor, dia, meio, forma)
   │        │
   └── HONORARIO_COBRANCA ────┘ uma por contrato e competência (ou avulsa)
            ├── HONORARIO_EVENTO   linha do tempo (só cresce)
            └── HONORARIO_AVISO    webhooks recebidos (FN_LOG)
```

Pontos de desenho:

* **Chave Pix no cadastro do escritório** (pedido do Daniel). Quatro colunas
  em `ESCRITORIO`, todas ou nenhuma; o trigger deixa a chave no formato do
  campo 26-01 do BR Code (CPF/CNPJ sem máscara, telefone `+55...`, e-mail em
  minúsculas, aleatória em UUID). Recebedor até 25 e cidade até 15
  caracteres.
* **Uma conta por provedor e ambiente** (`SANDBOX`/`PRODUCAO`) e uma conta
  padrão por escritório. O contrato aponta para a conta; o trigger confere
  que o provedor da conta é o meio do contrato. FKs compostas
  (`conta_id, escritorio_id`) impedem usar conta ou cliente de outro
  escritório, como no resto do app.
* **Contrato x cobrança.** O contrato é a regra (R$ 850 todo dia 10 por
  boleto Asaas); a cobrança é o fato do mês e copia meio, conta, forma e
  valor na geração. Mudar o contrato não mexe em cobrança já emitida, e o
  trigger não deixa mudar valor, vencimento ou meio de cobrança já emitida no
  provedor (cancela e gera outra).
* **Uma cobrança viva por contrato e competência** (índice único que ignora
  as canceladas): o job pode rodar de novo sem duplicar, e dá para reemitir
  depois de cancelar.
* **Situações:** `A_EMITIR` → `PENDENTE` → `PAGO`; `PENDENTE` → `VENCIDO` →
  `PAGO`; `CANCELADO`; `ESTORNADO` (pago e devolvido); `ERRO_EMISSAO` (o
  provedor recusou; dá para corrigir e reemitir). O Pix estático nasce
  `PENDENTE` e só sai por baixa manual ou cancelamento.
* **Baixa manual em todos os meios** (`BAIXA_MANUAL = 'S'`): o cliente pode
  pagar em dinheiro ou transferência mesmo com boleto emitido. A releitura do
  provedor nunca desfaz uma baixa manual.

## 4. Credenciais (nunca em código, tabela ou log)

* `PKG_HONORARIO.SALVAR_CONTA` recebe a chave da tela uma vez e grava a Web
  Credential `HON_<CONTA_ID>` com `APEX_CREDENTIAL` (tipo HTTP Header), como
  `PKG_FOCUS_API.DEFINIR_TOKEN` já faz com `FOCUS_<EMITENTE_ID>_H/_P`:
  * Stone: `Authorization = Basic base64("<chave secreta>:")` (mesmo formato
    de `STONE_API_KEY`);
  * Asaas: `access_token = <chave da API>`.
* A tabela guarda só os 4 últimos caracteres (`CHAVE_FINAL`) para a tela
  mostrar "•••• 1a2b". A chave nunca volta para a página.
* O VPD isola as contas por escritório; a Web Credential só é usada pelo
  pacote que lê `HONORARIO_CONTA` (passando pelo VPD) e chama
  `PKG_RTC_HTTP` com `p_credencial_static_id`. Um escritório não tem como
  apontar para a credencial de outro.
* Só o perfil ADMINISTRADOR do escritório cadastra conta e chave Pix.
* O `authToken` do webhook do Asaas é sorteado pelo Ecloud, enviado uma vez e
  guardado só como SHA-256 (`AVISO_SEGREDO_HASH`); sai mascarado no log.

## 5. Fluxos

**Geração mensal (job `ECLOUD_HONORARIOS`, diário).** Para cada contrato
`ATIVO` cuja próxima competência vence dentro de `GERAR_DIAS_ANTES` (ou
`RTC_CONFIG.HONORARIO_GERAR_DIAS`, 10 dias), cria a cobrança e emite:

* `PIX_ESTATICO`: monta o copia e cola com `PKG_PIX_BRCODE` (sem HTTP);
* `STONE`: `POST /orders` com `Idempotency-key` (Pix, boleto ou checkout);
* `ASAAS`: cliente (`GET/POST /customers`), `POST /payments` e depois
  `pixQrCode` ou `identificationField`.

O escritório também gera à mão (uma competência para todos, ou um contrato)
e cria cobrança avulsa.

**Pagamento.** O webhook só diz "algo mudou"; o Ecloud sempre relê no
provedor com a credencial da conta (aviso forjado não marca nada como pago),
como na assinatura e na Focus:

* URL por conta: `HONORARIO_AVISO_BASE_URL/honorarios/aviso/<provedor>/<AVISO_TOKEN>`
  (módulo ORDS `ecloud.honorarios` em `08_ords_aviso_stone.sql`; o handler grava
  o aviso e já relê a cobrança);
* Asaas: o Ecloud cria o webhook pela API ao salvar a chave (eventos
  `PAYMENT_*`) e confere o cabeçalho `asaas-access-token`;
* Stone: o escritório cadastra a URL no painel da Pagar.me (a tela mostra a
  URL pronta). Sem ele, o job `ECLOUD_HONORARIOS_CONSULTA` confere as
  pendentes a cada `HONORARIO_CONSULTA_HORAS` (6 h).

**Aviso ao cliente.** Fica para a fase 3: e-mail e WhatsApp (Z-API) com o
link de pagamento ou o copia e cola, reaproveitando a fila de avisos que o
protocolo já usa. Os provedores não avisam o cliente (`notificationDisabled`
no Asaas), para o cliente receber tudo com a cara do escritório.

## 6. Isolamento (VPD)

* `HONORARIO_CONTA`, `HONORARIO_CONTRATO`, `HONORARIO_COBRANCA`,
  `HONORARIO_EVENTO`: `FN_ESCRITORIO` (cada escritório só vê o seu; portal do
  cliente e link mágico veem nada).
* `HONORARIO_AVISO`: `FN_LOG` (chega sem sessão; o admin da plataforma vê os
  avisos de rota desconhecida).
* Teste: bloco "Cobrança de honorários" de `db/testes/fase1_vpd.sql`
  (normalização da chave Pix, regras de conta x meio, duplicidade de
  competência, reemissão, baixa, isolamento entre A e B, portal e sem
  contexto).

## 7. BTG e C6

### BTG Pactual Empresas

Lido na documentação oficial (`developers.empresas.btgpactual.com`) em
01/12/2026; cópia das páginas e das operações em
`/mnt/project-files/honorarios/btg-docs/` (vira `openapi-btg-cobranca.json`
antes da implementação):

* **Autenticação:** OAuth2 pelo BTG Id. As APIs de banking (cobranças) só
  aceitam **Authorization Code**: o client credentials não serve para elas.
  Access token de 24 h; refresh token de 10 dias, renovado a cada uso. DPoP
  é opcional; **não há mTLS**, então o risco das carteiras por escritório
  não se aplica ao BTG.
* **Cobranças:** `/{companyId}/banking/collections` (criar, buscar, listar,
  atualizar, cancelar) e cobranças instantâneas (Pix); webhooks em
  `/{companyId}/apps/{appId}/webhooks`.
* **Decisão do Daniel (01/12/2026): um app do Ecloud (plataforma).** O
  Ecloud cadastra um único aplicativo no BTG; `client_id`/`client_secret`
  ficam numa Web Credential da plataforma. Cada escritório clica em
  **Conectar BTG**, autoriza no BTG Id com o próprio login e o Ecloud guarda
  o refresh token na Web Credential da conta (`HON_<CONTA_ID>`), nunca em
  tabela. Um job diário renova o token para ele não vencer nos 10 dias; se
  vencer, a conta fica com aviso "Reconectar BTG".

### C6 Bank

O portal (`developers.c6bank.com.br`) bloqueia acesso automatizado, então
não li a documentação. Para seguir preciso do arquivo OpenAPI/Swagger da API
de cobrança (Pix e boleto) ou do texto das páginas de referência
(autenticação, criar/consultar/cancelar cobrança, webhooks). Se o C6 exigir
mTLS, a opção mais segura é um intermediário que guarda os certificados em
vez de carteiras por escritório no banco.

## 8. Plano das fases

| Fase | Entrega | Testes |
|---|---|---|
| 1 (esta) | DDL, VPD, contratos Asaas/Stone/Pix, specs, plano | `fase1_vpd.sql`, `validar_contratos.py` |
| 2 (feita) | bodies `06i_pacotes_body_honorarios.sql` (`PKG_PIX_BRCODE`, `PKG_HON_ASAAS`, `PKG_HON_STONE`, `PKG_HONORARIO`), handler ORDS dos avisos, jobs | `fase2_honorarios.sql` sem HTTP (respostas do contrato, BR Code do exemplo oficial com CRC `1D3D`) e `fase2_honorarios_integracao.sql` no sandbox do Asaas e com chave `sk_test_` da Stone |
| 3 (feita) | páginas APEXlang 26.2: chave Pix na página do escritório; Contas de cobrança (só ADMINISTRADOR); Contratos de honorários (relatório + formulário modal); Cobranças (painel do mês com filtros, Gerar competência, Emitir, Atualizar, Cancelar, Dar baixa, copiar Pix, abrir boleto/link); faixa de honorários na página do cliente. Páginas 140 a 146 | `apexlang-compile` até "Validation successful", verificadores do repositório |
| 4 | deploy (só com pedido e ambiente informados) | roteiro em `docs/03-deploy.md` |
| depois | BTG (`PKG_HON_BTG`, app da plataforma + Conectar BTG, contrato a partir da documentação já lida) e C6 (`PKG_HON_C6`) quando houver documentação | |

## 9. Decisões tomadas nesta fase (podem ser revistas)

* Credencial por conta em Web Credential (`HON_<CONTA_ID>`), seguindo a
  regra do projeto e o padrão da Focus. O Mecânico VIP guarda a chave
  cifrada em tabela; não trouxe isso para cá.
* A Stone do escritório usa o serviço `STONE` (mesma URL) com a credencial da
  conta; o Asaas ganhou os serviços `ASAAS_SBX` e `ASAAS_PROD` (URLs
  diferentes), como a Focus.
* O portal do cliente não vê os honorários nesta fase. Mostrar as cobranças
  em aberto no portal (com o Pix e o boleto) é uma boa melhoria para a fase
  3, mas abre a política: fica para você decidir.
* Multa e juros não entram na fase 2: o Asaas aplica a configuração da conta
  e os subcampos `fine`/`interest` não foram confirmados na documentação.

## 10. Fase 2: como ficou

* **Bodies** em `db/06i_pacotes_body_honorarios.sql`. Specs ajustadas em
  `03i`: `PROCESSAR_AVISOS(p_aviso_id)`, `ROTINA_DIARIA(p_hoje, p_escritorio_id)`,
  `CONSULTAR_PENDENTES(p_escritorio_id)`, `CRIAR_JOBS`/`REMOVER_JOBS` e a
  simulação dos testes (`SIMULAR_HTTP`, `SIMULAR_RESPOSTA`).
* `PKG_RTC_HTTP`/`PKG_RTC_CONFIG` passaram a conhecer `ASAAS_SBX`/`ASAAS_PROD`
  (URL base e cabeçalho `User-Agent: Ecloud`, exigido pelo Asaas); sem Web
  Credential padrão: a chamada sempre leva `HON_<CONTA_ID>`.
* **Emitir não levanta erro do provedor:** recusa, falta de resposta ou
  vencimento passado viram `ERRO_EMISSAO` com `MENSAGEM_ERRO` (a página
  mostra). Na Stone, reemitir troca a chave de idempotência (a mesma chave
  devolveria o pedido recusado).
* **Webhook:** `POST <HONORARIO_AVISO_BASE_URL>/honorarios/aviso/<stone|asaas>/<AVISO_TOKEN>`.
  401 se o `asaas-access-token` não conferir, 400 se o corpo não for JSON,
  200 nos demais (rota ou cobrança desconhecida ficam `IGNORADO`).
* **Jobs** (`exec pkg_honorario.criar_jobs`): `ECLOUD_HONORARIOS` (5h30),
  `ECLOUD_HONORARIOS_CONSULTA` (a cada `HONORARIO_CONSULTA_HORAS`) e
  `ECLOUD_HONORARIOS_AVISOS` (a cada 2 min). A rotina só gera competência
  que vence na janela (não recria cancelada nem gera vencida).
* **Testes:** `db/testes/fase2_honorarios.sql` (sem HTTP, respostas dos
  contratos; grava e apaga) e `db/testes/fase2_honorarios_integracao.sql`
  (sandbox real; chave pedida com `ACCEPT HIDE`).

Limites conhecidos (para a página da fase 3 avisar):

* Baixa manual não fecha a cobrança no provedor: o boleto ou Pix continua
  pagável lá. Cancele no provedor quando o cliente pagou por fora.
* Stone, link (checkout) ainda sem pagamento: o contrato não tem como
  fechar o checkout; o cancelamento é local e o link expira no vencimento.
* Asaas sem resposta na emissão pode ter criado a cobrança: o Ecloud avisa
  para conferir no painel antes de emitir de novo (o contrato não traz busca
  por `externalReference`).

## 11. Fase 3: como ficou

* Páginas 140 a 146 no grupo **Honorários** do menu (Cobranças, Contratos,
  Contas de cobrança) e faixa de honorários na página 21 (cliente). Lista
  completa em `docs/02-app-apex.md`.
* **Chave Pix na página 140, não na 11:** a página 11 (Escritórios) é só do
  administrador da plataforma; quem cadastra a chave é o administrador do
  escritório, que já cuida das contas. O UPDATE em `ESCRITORIO` passa pelo
  VPD (só o próprio escritório) e pelo trigger que normaliza a chave.
* QR Code do Pix pelo item nativo `qrCode` do APEX a partir do copia e cola
  (vale para o Pix estático, a Stone e o Asaas).
* Perfis: Assistente vê contratos e cobranças e pode **Atualizar situação**;
  gerar, emitir, cancelar, dar e desfazer baixa e gravar contrato são do
  Contador ou Administrador; contas e chave Pix só do Administrador (os
  pacotes conferem de novo com `exigir`).
* Ficou de fora: aviso ao cliente por e-mail/WhatsApp com o Pix ou o link
  (precisa de modelo de mensagem e da fila de avisos) e as cobranças no
  portal do cliente (seção 9).

## 12. Pendências dos contratos

* Asaas: schema da resposta de `GET /payments/{id}` e enum completo de
  status vêm do Mecânico VIP (em produção), não da página oficial; conferir
  no teste de integração da fase 2 (`x-pendencias` do contrato).
* Pix: tamanhos máximos de nome (59) e cidade (60) e o formato do valor (54)
  remetem ao Manual do BR Code, não lido; o Ecloud usa limites menores ou
  iguais aos da especificação, que são sempre válidos.
* Stone Pix: o recorte do contrato não traz telefone do cliente; se o
  sandbox exigir `customer.phones` no Pix, o teste de integração mostra e o
  contrato é ampliado.
* BTG: montar `openapi-btg-cobranca.json` a partir da documentação lida. C6: sem documentação (seção 7).
