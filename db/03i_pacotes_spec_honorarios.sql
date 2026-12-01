--------------------------------------------------------------------------------
-- 03i_pacotes_spec_honorarios.sql
-- Specs da cobrança de honorários do escritório aos clientes. Chamado por
-- 03_pacotes_spec.sql (depois do 03h). Bodies em
-- 06i_pacotes_body_honorarios.sql (fase 2).
-- Tabelas em 01i_tabelas_honorarios.sql; regras em docs/12-honorarios.md;
-- contratos em docs/contratos/openapi-asaas.json, openapi-stone.json e
-- pix-brcode-estatico.md.
--
-- Ordem: PKG_PIX_BRCODE, PKG_HON_ASAAS, PKG_HON_STONE, PKG_HONORARIO.
--
-- Credenciais: cada conta do escritório tem a Web Credential HON_<CONTA_ID>
-- (APEX_CREDENTIAL, tipo HTTP Header), criada e trocada só por
-- PKG_HONORARIO.SALVAR_CONTA. A chave nunca vai para tabela, log ou tela
-- (a tabela guarda os 4 últimos caracteres). Toda chamada passa por
-- PKG_RTC_HTTP.REQUISICAO_JSON com p_credencial_static_id => HON_<CONTA_ID>
-- e fica em RTC_CHAMADA_LOG com o escritório e a referência
-- HONORARIO_COBRANCA ou HONORARIO_CONTA. BTG e C6 ficam de fora até haver
-- contrato oficial em docs/contratos (os pacotes recusam com -20213).
--
-- Idempotente (CREATE OR REPLACE).
--
-- Convenção de erros (RAISE_APPLICATION_ERROR), mensagens em português
-- prontas para a página:
--   -20210 conta de outro meio de cobrança (trigger)
--   -20211 cobrança já emitida não muda valor/vencimento/meio (trigger)
--   -20212 linha do tempo não pode ser alterada (trigger)
--   -20213 meio de cobrança ainda não disponível (BTG, C6) ou sem conta
--   -20214 dados incompletos (chave Pix do escritório, CPF/CNPJ do cliente,
--          valor, vencimento no passado)
--   -20215 o provedor recusou (mensagem do provedor traduzida)
--   -20216 o provedor não respondeu (rede, tempo limite): tente de novo
--   -20217 situação não permite a operação (ex.: cancelar cobrança paga)
--   -20218 sem permissão (perfil, portal do cliente, link mágico)
--   -20219 aviso (webhook) inválido: rota desconhecida ou token não confere
--------------------------------------------------------------------------------
set define off

--------------------------------------------------------------------------------
-- PKG_PIX_BRCODE: copia e cola do Pix estático (sem HTTP).
-- Regras em docs/contratos/pix-brcode-estatico.md (Manual de Padrões para
-- Iniciação do Pix, BCB, v2.10.0). Funções puras: podem ser usadas em SQL.
--------------------------------------------------------------------------------
create or replace package pkg_pix_brcode
authid definer
as
    c_gui           constant varchar2(14) := 'br.gov.bcb.pix';  -- campo 26-00
    c_mcc           constant varchar2(4)  := '0000';            -- campo 52 ("não informado")
    c_moeda         constant varchar2(3)  := '986';             -- campo 53 (R$)
    c_pais          constant varchar2(2)  := 'BR';              -- campo 58
    c_txid_ausente  constant varchar2(3)  := '***';             -- campo 62-05 sem txid
    c_max_recebedor constant pls_integer  := 25;                -- campo 59 (ver pendências do contrato)
    c_max_cidade    constant pls_integer  := 15;                -- campo 60 (ver pendências do contrato)
    c_max_txid      constant pls_integer  := 25;                -- campo 62-05: a-z A-Z 0-9

    -- CRC16 (polinômio 0x1021, início 0xFFFF, sem reflexão e sem XOR final)
    -- de p_texto, em 4 hex maiúsculos. p_texto já termina em '6304'.
    -- Caso de teste: o exemplo oficial da p. 15 do manual dá '1D3D'.
    function crc16(p_texto in varchar2) return varchar2 deterministic;

    -- Um campo EMV: ID (2) + tamanho (2, decimal) + valor.
    function campo(p_id in varchar2, p_valor in varchar2) return varchar2 deterministic;

    -- Nome/cidade no formato do BR Code: sem acentos, maiúsculas, só
    -- caracteres imprimíveis, cortado em p_max.
    function texto_emv(p_texto in varchar2, p_max in pls_integer) return varchar2 deterministic;

    -- txid da cobrança de honorários: 'HON' || COBRANCA_ID em base 10, até
    -- 25 alfanuméricos (o escritório procura no extrato).
    function txid_cobranca(p_cobranca_id in number) return varchar2 deterministic;

    -- Copia e cola completo (campos 00, 26, 52, 53, 54, 58, 59, 60, 62, 63).
    -- p_valor nulo omite o campo 54 (o pagador digita); com valor, ponto
    -- decimal e 2 casas. p_txid nulo vira '***'. ORA-20214 se a chave, o
    -- recebedor ou a cidade faltarem, se a chave passar de 77 caracteres ou
    -- se o txid tiver caractere fora de a-z A-Z 0-9.
    function copia_e_cola(
        p_chave      in varchar2,
        p_recebedor  in varchar2,
        p_cidade     in varchar2,
        p_valor      in number   default null,
        p_txid       in varchar2 default null) return varchar2 deterministic;
end pkg_pix_brcode;
/

--------------------------------------------------------------------------------
-- PKG_HON_ASAAS: cobrança pela conta Asaas do escritório (openapi-asaas.json).
-- Serviço ASAAS_SBX ou ASAAS_PROD conforme HONORARIO_CONTA.AMBIENTE; cabeçalho
-- access_token pela Web Credential HON_<CONTA_ID>; User-Agent 'Ecloud'.
-- Nenhuma rotina faz commit.
--------------------------------------------------------------------------------
create or replace package pkg_hon_asaas
authid definer
as
    -- Serviço de PKG_RTC_HTTP para o ambiente da conta.
    function servico(p_ambiente in varchar2) return varchar2;

    -- Cliente no Asaas: o da última cobrança do mesmo cliente e conta
    -- (HONORARIO_COBRANCA.PROVEDOR_CLIENTE_ID), senão GET /customers?cpfCnpj=,
    -- senão POST /customers (name, cpfCnpj, email, mobilePhone,
    -- externalReference = CLIENTE_ID, notificationDisabled = true: quem avisa
    -- o cliente é o escritório). Devolve o id cus_...
    function cliente_ref(p_cobranca_id in number) return varchar2;

    -- POST /payments (customer, billingType PIX | BOLETO | UNDEFINED para
    -- LINK, value em reais, dueDate, description, externalReference =
    -- COBRANCA_ID). Grava PROVEDOR_COBRANCA_ID, PROVEDOR_CLIENTE_ID,
    -- URL_PAGAMENTO (invoiceUrl/bankSlipUrl), ULTIMA_RESPOSTA, CHAMADA_ID e
    -- busca o Pix (GET /payments/{id}/pixQrCode: payload, encodedImage) ou a
    -- linha digitável (GET /payments/{id}/identificationField). Falha nesses
    -- dois GETs não desfaz a emissão (o Atualizar tenta de novo).
    procedure emitir(p_cobranca_id in number);

    -- GET /payments/{id}: aplica status, paymentDate/clientPaymentDate,
    -- value/netValue e billingType na cobrança via PKG_HONORARIO.APLICAR_SITUACAO.
    -- Mapeamento: RECEIVED, CONFIRMED, RECEIVED_IN_CASH, DUNNING_RECEIVED ->
    -- PAGO; OVERDUE -> VENCIDO; REFUNDED, REFUND_REQUESTED, REFUND_IN_PROGRESS,
    -- CHARGEBACK_* e AWAITING_CHARGEBACK_REVERSAL -> ESTORNADO; deleted = true
    -- -> CANCELADO; qualquer outro -> PENDENTE.
    procedure consultar(p_cobranca_id in number, p_aviso_id in number default null);

    -- DELETE /payments/{id} (não é estorno de valor pago).
    procedure cancelar(p_cobranca_id in number);

    -- GET /finance/balance só para conferir a chave (Testar conexão).
    procedure testar(p_conta_id in number);

    -- Cria ou atualiza o webhook da conta: GET /webhooks (acha a mesma URL),
    -- POST /webhooks ou PUT /webhooks/{id} com url = PKG_HONORARIO.URL_AVISO,
    -- eventos PAYMENT_*, sendType SEQUENTIALLY e um authToken novo de 64 hex
    -- (só o SHA-256 fica em HONORARIO_CONTA.AVISO_SEGREDO_HASH; o valor sai
    -- mascarado no log). Grava AVISO_SITUACAO/AVISO_MENSAGEM. Devolve true se
    -- ficou ATIVO.
    function configurar_aviso(p_conta_id in number) return boolean;

    -- payment.id do corpo do webhook (Aviso). Nulo se não houver.
    function cobranca_do_aviso(p_corpo in clob) return varchar2;
end pkg_hon_asaas;
/

--------------------------------------------------------------------------------
-- PKG_HON_STONE: cobrança pela conta Stone (Pagar.me v5) do escritório
-- (openapi-stone.json). Serviço STONE (mesma URL da mensalidade) com
-- p_credencial_static_id => HON_<CONTA_ID> no lugar de STONE_API_KEY.
-- Nenhuma rotina faz commit.
--------------------------------------------------------------------------------
create or replace package pkg_hon_stone
authid definer
as
    -- POST C_PATH_STONE_PEDIDOS fechado (closed = true) com um item (a
    -- competência), o cliente (CNPJ, type company) e o pagamento:
    --   PIX    payment_method pix, pix.expires_in até o fim do vencimento;
    --   BOLETO payment_method boleto, boleto.due_at, type DM;
    --   LINK   payment_method checkout (Pix, boleto e cartão à vista).
    -- Cabeçalho Idempotency-key = HONORARIO_COBRANCA.CHAVE_IDEMPOTENCIA.
    -- Pedido com status failed vira ERRO_EMISSAO com a mensagem do gateway.
    -- Grava PROVEDOR_COBRANCA_ID (or_...), PROVEDOR_CLIENTE_ID e, de
    -- last_transaction, PIX_COPIA_COLA (qr_code), PIX_QRCODE_URL
    -- (qr_code_url), LINHA_DIGITAVEL (line), URL_PAGAMENTO (checkouts[].payment_url,
    -- pdf ou url).
    procedure emitir(p_cobranca_id in number);

    -- GET C_PATH_STONE_PEDIDOS/{order_id}: aplica charges[0].status, paid_at e
    -- paid_amount (centavos / 100). paid, overpaid -> PAGO; canceled ->
    -- CANCELADO; refunded, chargedback -> ESTORNADO; failed -> ERRO_EMISSAO
    -- (antes de pago); pendente com vencimento passado -> VENCIDO.
    procedure consultar(p_cobranca_id in number, p_aviso_id in number default null);

    -- DELETE C_PATH_STONE_COBRANCAS/{charge_id} das cobranças em aberto do
    -- pedido. ORA-20217 se a Stone já recebeu.
    procedure cancelar(p_cobranca_id in number);

    -- GET C_PATH_STONE_PEDIDOS?size=1 só para conferir a chave (Testar conexão).
    procedure testar(p_conta_id in number);

    -- Pedido citado pelo aviso: reaproveita PKG_STONE_API.PEDIDO_DO_AVISO.
    function cobranca_do_aviso(p_corpo in clob) return varchar2;
end pkg_hon_stone;
/

--------------------------------------------------------------------------------
-- PKG_HONORARIO: regras do módulo (contas, geração mensal, emissão, baixa,
-- avisos). Chamado pelas páginas do APEX, pelo handler ORDS dos webhooks e
-- pelo job ECLOUD_HONORARIOS (diário, 05:30) e ECLOUD_HONORARIOS_CONSULTA
-- (a cada HONORARIO_CONSULTA_HORAS).
--
-- Permissões: contas e chave Pix só ADMINISTRADOR do escritório; contratos,
-- geração, emissão, cancelamento e baixa ADMINISTRADOR e CONTADOR;
-- ASSISTENTE só consulta. Portal do cliente e link mágico não entram
-- (VPD fechado e ORA-20218).
--
-- Commit: as rotinas chamadas pela página não fazem commit (o APEX faz); as
-- de job e webhook (GERAR_COMPETENCIA em lote, ROTINA_DIARIA,
-- CONSULTAR_PENDENTES, RECEBER_AVISO, PROCESSAR_AVISOS) fazem commit por
-- cobrança/aviso.
--------------------------------------------------------------------------------
create or replace package pkg_honorario
authid definer
as
    c_err_conta_meio     constant number := -20210;
    c_err_emitida        constant number := -20211;
    c_err_linha_tempo    constant number := -20212;
    c_err_meio           constant number := -20213;
    c_err_dados          constant number := -20214;
    c_err_recusou        constant number := -20215;
    c_err_sem_resposta   constant number := -20216;
    c_err_situacao       constant number := -20217;
    c_err_permissao      constant number := -20218;
    c_err_aviso          constant number := -20219;

    -- Meios
    c_meio_pix_estatico  constant varchar2(15) := 'PIX_ESTATICO';
    c_meio_stone         constant varchar2(15) := 'STONE';
    c_meio_asaas         constant varchar2(15) := 'ASAAS';

    -- Situações da cobrança
    c_sit_a_emitir       constant varchar2(15) := 'A_EMITIR';
    c_sit_pendente       constant varchar2(15) := 'PENDENTE';
    c_sit_pago           constant varchar2(15) := 'PAGO';
    c_sit_vencido        constant varchar2(15) := 'VENCIDO';
    c_sit_cancelado      constant varchar2(15) := 'CANCELADO';
    c_sit_estornado      constant varchar2(15) := 'ESTORNADO';
    c_sit_erro_emissao   constant varchar2(15) := 'ERRO_EMISSAO';

    ----------------------------------------------------------------------------
    -- Contas do escritório nos provedores
    ----------------------------------------------------------------------------
    -- Static ID da Web Credential da conta: 'HON_' || p_conta_id.
    function credencial_static_id(p_conta_id in number) return varchar2;

    -- Cria ou atualiza a conta (provedor + ambiente) do escritório do
    -- contexto. Com p_chave, grava a Web Credential HON_<CONTA_ID> com
    -- APEX_CREDENTIAL (Stone: Authorization = 'Basic ' || base64(chave || ':');
    -- Asaas: access_token = chave), guarda os 4 últimos caracteres, limpa o
    -- último teste e, no Asaas, chama PKG_HON_ASAAS.CONFIGURAR_AVISO. Sem
    -- p_chave, só troca apelido/padrão. A primeira conta nasce padrão.
    -- ORA-20213 para BTG/C6; ORA-20218 se não for ADMINISTRADOR.
    function salvar_conta(
        p_provedor  in varchar2,
        p_ambiente  in varchar2,
        p_chave     in varchar2 default null,
        p_apelido   in varchar2 default null,
        p_padrao    in boolean  default false) return number;

    -- Chama o TESTAR do provedor e grava ULTIMO_TESTE_* e SITUACAO.
    function testar_conta(p_conta_id in number) return boolean;

    -- Inativa a conta (contratos que a usam continuam, mas não emitem: a
    -- cobrança fica A_EMITIR com aviso na tela). Não apaga a Web Credential
    -- (o histórico de consultas depende dela); APAGAR_CREDENCIAL faz isso.
    procedure inativar_conta(p_conta_id in number);
    procedure apagar_credencial(p_conta_id in number);

    -- URL pública do webhook da conta:
    -- HONORARIO_AVISO_BASE_URL || '/honorarios/aviso/' || lower(provedor) || '/' || AVISO_TOKEN.
    -- Nula se HONORARIO_AVISO_BASE_URL estiver vazia.
    function url_aviso(p_conta_id in number) return varchar2;

    -- Card das contas para a página de configuração (HTML pronto, escapado).
    function contas_html return clob;

    ----------------------------------------------------------------------------
    -- Geração e emissão
    ----------------------------------------------------------------------------
    -- Vencimento da competência: dia DIA_VENCIMENTO do mês da competência.
    function vencimento(p_contrato_id in number, p_competencia in date) return date;

    -- Gera a cobrança da competência de um contrato (A_EMITIR; PIX_ESTATICO
    -- já nasce PENDENTE com PIX_TXID e PIX_COPIA_COLA). Não duplica: devolve
    -- a cobrança viva que já existir. Não faz commit.
    function gerar(p_contrato_id in number, p_competencia in date) return number;

    -- Gera as cobranças da competência para todos os contratos ATIVOS do
    -- escritório do contexto (ou de todos, no job). Devolve quantas criou.
    -- p_emitir = true emite em seguida. Commit por cobrança.
    function gerar_competencia(p_competencia in date, p_emitir in boolean default true) return number;

    -- Cobrança avulsa (sem contrato). Não faz commit.
    function gerar_avulsa(
        p_cliente_id  in number,
        p_descricao   in varchar2,
        p_valor       in number,
        p_vencimento  in date,
        p_meio        in varchar2,
        p_forma       in varchar2 default 'PIX',
        p_conta_id    in number   default null) return number;

    -- Manda a cobrança ao provedor (A_EMITIR ou ERRO_EMISSAO -> PENDENTE ou
    -- ERRO_EMISSAO). PIX_ESTATICO: só (re)monta o copia e cola. Não faz commit.
    procedure emitir(p_cobranca_id in number);

    -- Relê no provedor (botão Atualizar, job, aviso). Não faz commit.
    procedure atualizar(p_cobranca_id in number, p_aviso_id in number default null);

    -- Cancela no provedor e marca CANCELADO. ORA-20217 se paga. Não faz commit.
    procedure cancelar(p_cobranca_id in number, p_motivo in varchar2);

    -- Baixa manual (PIX_ESTATICO, ou pagamento fora do provedor): PAGO com
    -- BAIXA_MANUAL = 'S'. Não faz commit.
    procedure dar_baixa(
        p_cobranca_id  in number,
        p_pago_em      in date,
        p_valor_pago   in number,
        p_forma        in varchar2 default 'PIX',
        p_observacao   in varchar2 default null);

    -- Desfaz a baixa manual (volta a PENDENTE ou VENCIDO). Não faz commit.
    procedure desfazer_baixa(p_cobranca_id in number, p_motivo in varchar2);

    -- Usada pelos pacotes dos provedores: grava a situação nova, os dados do
    -- pagamento e o evento (SITUACAO/AVISO/CONSULTA) só quando algo mudou.
    -- Nunca desfaz uma baixa manual.
    procedure aplicar_situacao(
        p_cobranca_id     in number,
        p_situacao        in varchar2,
        p_tipo_evento     in varchar2,
        p_pago_em         in date     default null,
        p_valor_pago      in number   default null,
        p_taxa            in number   default null,
        p_forma_pagamento in varchar2 default null,
        p_texto           in varchar2 default null,
        p_aviso_id        in number   default null,
        p_chamada_id      in number   default null);

    -- Texto do copia e cola da cobrança (PIX_ESTATICO monta com a chave do
    -- escritório; nos provedores, o que veio deles).
    function pix_copia_cola(p_cobranca_id in number) return varchar2;

    -- Rótulo da situação para as telas (A_EMITIR -> 'A emitir').
    function situacao_label(p_situacao in varchar2) return varchar2 deterministic;

    ----------------------------------------------------------------------------
    -- Webhooks (handler ORDS) e jobs
    ----------------------------------------------------------------------------
    -- Grava o aviso em contexto de sistema e devolve o AVISO_ID. Acha a conta
    -- pela rota (p_provedor + p_token = AVISO_TOKEN). No Asaas confere o
    -- cabeçalho asaas-access-token contra AVISO_SEGREDO_HASH (ORA-20219 se não
    -- conferir). Rota desconhecida grava o aviso sem escritório (IGNORADO) e
    -- devolve nulo: o handler responde 200 do mesmo jeito, para o provedor
    -- não insistir. Faz commit.
    function receber_aviso(
        p_provedor      in varchar2,
        p_token         in varchar2,
        p_corpo         in clob,
        p_token_header  in varchar2 default null) return number;

    -- Processa os avisos RECEBIDO (relê a cobrança citada com a credencial da
    -- conta). p_aviso_id nulo = todos (job ECLOUD_HONORARIOS_AVISOS, a cada 2
    -- minutos); o handler ORDS chama com o aviso que acabou de gravar. Erro
    -- conta uma tentativa; na 8ª o aviso vira ERRO. Commit por aviso.
    procedure processar_avisos(p_aviso_id in number default null);

    -- Job diário: gera as cobranças das competências cujo vencimento cai
    -- entre p_hoje e p_hoje + GERAR_DIAS_ANTES/HONORARIO_GERAR_DIAS (não
    -- recria competência cancelada nem gera competência já vencida: essas o
    -- escritório gera à mão), emite as A_EMITIR de conta ativa com vencimento
    -- a partir de p_hoje e marca VENCIDO as PIX_ESTATICO vencidas. Commit por
    -- cobrança. p_hoje e p_escritorio_id (só um escritório) existem para os
    -- testes; com a simulação ligada, p_escritorio_id é obrigatório.
    procedure rotina_diaria(p_hoje in date default trunc(sysdate), p_escritorio_id in number default null);

    -- Job de conferência: relê no provedor as PENDENTE/VENCIDO sem consulta
    -- há HONORARIO_CONSULTA_HORAS (Stone sem webhook, aviso perdido).
    -- p_escritorio_id como em ROTINA_DIARIA.
    procedure consultar_pendentes(p_escritorio_id in number default null);

    -- Jobs ECLOUD_HONORARIOS (diário, 05:30), ECLOUD_HONORARIOS_CONSULTA (a
    -- cada HONORARIO_CONSULTA_HORAS) e ECLOUD_HONORARIOS_AVISOS (a cada 2
    -- minutos). Idempotente.
    procedure criar_jobs;
    procedure remover_jobs;

    ----------------------------------------------------------------------------
    -- Testes offline (fase2_honorarios.sql). Com a simulação ligada, nenhuma
    -- chamada sai do banco: PKG_HON_ASAAS e PKG_HON_STONE pegam a resposta da
    -- fila montada por SIMULAR_RESPOSTA (a primeira que entrou) e a fila vazia
    -- vale como "provedor não respondeu"; SALVAR_CONTA não grava a Web
    -- Credential. Só liga em contexto de sistema e fora de uma sessão do APEX.
    ----------------------------------------------------------------------------
    procedure simular_http(p_ligar in boolean default true);
    function simulando_http return boolean;
    procedure simular_resposta(p_http_status in number, p_corpo in clob default null);
    -- Usada pelos pacotes dos provedores no lugar de PKG_RTC_HTTP.
    function resposta_simulada(
        p_servico      in varchar2,
        p_metodo       in varchar2,
        p_caminho      in varchar2,
        p_query        in varchar2 default null,
        p_corpo        in clob     default null,
        p_idempotencia in varchar2 default null) return pkg_rtc_http.t_resposta;
    -- Requisições simuladas desde que a simulação ligou, em JSON:
    -- [{"servico","metodo","caminho","query","idempotencia","corpo"}].
    function requisicoes_simuladas return clob;
end pkg_honorario;
/
