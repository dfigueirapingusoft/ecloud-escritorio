--------------------------------------------------------------------------------
-- 01i_tabelas_honorarios.sql
-- Cobrança de honorários: cada escritório cobra a mensalidade dos próprios
-- clientes. Chamado por 01_tabelas.sql (depois do 01h). Proposta e regras em
-- docs/12-honorarios.md.
--
-- Não confundir com a assinatura (01d): lá a PLATAFORMA cobra o escritório
-- pela conta Stone da plataforma (Web Credential STONE_API_KEY). Aqui o
-- ESCRITÓRIO cobra o cliente pela conta dele, com a credencial dele.
--
-- Meios de cobrança (HONORARIO_CONTRATO.MEIO / HONORARIO_COBRANCA.MEIO):
--   PIX_ESTATICO  chave Pix do cadastro do escritório; o Ecloud monta o
--                 copia e cola (BR Code estático, docs/contratos/
--                 pix-brcode-estatico.md) e a baixa é manual (sem API, o
--                 escritório confere o extrato).
--   STONE         conta Stone (Pagar.me v5) do escritório, Pix/boleto/link.
--   ASAAS         conta Asaas do escritório, Pix/boleto/link.
--   BTG, C6       reservados: entram quando houver contrato oficial em
--                 docs/contratos (pendência da fase 1). Os pacotes recusam
--                 esses meios até lá.
--
-- Conteúdo:
--   1. ESCRITORIO           chave Pix (tipo, chave, nome e cidade do
--                           recebedor, como vão no BR Code).
--   2. HONORARIO_CONTA      conta do escritório em cada provedor e ambiente.
--                           A chave/token NUNCA fica aqui: vai para a Web
--                           Credential HON_<CONTA_ID> (gravada pelo pacote,
--                           como FOCUS_<EMITENTE_ID>_H/_P). A tabela guarda só
--                           os 4 últimos caracteres para exibir.
--   3. HONORARIO_CONTRATO   honorário mensal de um cliente (valor, dia de
--                           vencimento, meio e forma).
--   4. HONORARIO_COBRANCA   a cobrança de uma competência (ou avulsa), com o
--                           que o provedor devolveu (Pix copia e cola, linha
--                           digitável, link) e a baixa.
--   5. HONORARIO_EVENTO     linha do tempo da cobrança. Só cresce.
--   6. HONORARIO_AVISO      webhooks recebidos (Stone, Asaas). Só disparam a
--                           releitura da cobrança no provedor com a
--                           credencial do escritório.
--   7. RTC_CHAMADA_LOG      serviços ASAAS_SBX/ASAAS_PROD e referências
--                           HONORARIO_CONTA e HONORARIO_COBRANCA. A Stone do
--                           escritório usa o serviço STONE (mesma URL) com a
--                           Web Credential da conta no lugar de STONE_API_KEY.
--   8. Triggers             normalização, meio x conta e travas.
--
-- VPD (02_vpd.sql): HONORARIO_CONTA, HONORARIO_CONTRATO, HONORARIO_COBRANCA e
-- HONORARIO_EVENTO usam FN_ESCRITORIO (fechada para o portal do cliente e o
-- link mágico). HONORARIO_AVISO usa FN_LOG: o webhook chega sem sessão e só
-- ganha escritório quando a rota (AVISO_TOKEN da conta) é achada.
--
-- Idempotente: só ignora erros de "já existe".
-- Compatível com 19c e 23ai (sem IF NOT EXISTS, JSON em CLOB IS JSON).
--------------------------------------------------------------------------------
set define off
set serveroutput on

declare
    -- Executa um DDL ignorando apenas os erros de "objeto já existe".
    procedure ddl(p_sql in varchar2) is
        e_ja_existe      exception; pragma exception_init(e_ja_existe,      -955);
        e_coluna_existe  exception; pragma exception_init(e_coluna_existe,  -1430);
        e_pk_existe      exception; pragma exception_init(e_pk_existe,      -2260);
        e_uk_existe      exception; pragma exception_init(e_uk_existe,      -2261);
        e_cons_nome      exception; pragma exception_init(e_cons_nome,      -2264);
        e_fk_existe      exception; pragma exception_init(e_fk_existe,      -2275);
        e_idx_existe     exception; pragma exception_init(e_idx_existe,     -1408);
    begin
        execute immediate p_sql;
    exception
        when e_ja_existe or e_coluna_existe or e_pk_existe or e_uk_existe
          or e_cons_nome or e_fk_existe or e_idx_existe then
            null;
    end ddl;

    -- ESCRITORIO e RTC_CHAMADA_LOG têm VPD e o Oracle avalia a política
    -- durante o DDL que valida linhas (ORA-28133). Como no 01g, as políticas
    -- dessas tabelas ficam desligadas só durante a migração; 02_vpd.sql as
    -- recria em seguida.
    procedure politicas(p_ligar in boolean) is
    begin
        for r in (select object_name, policy_name
                    from user_policies
                   where object_name in ('ESCRITORIO', 'RTC_CHAMADA_LOG'))
        loop
            dbms_rls.enable_policy(
                object_schema => sys_context('USERENV', 'CURRENT_SCHEMA'),
                object_name   => r.object_name,
                policy_name   => r.policy_name,
                enable        => p_ligar);
        end loop;
    end politicas;

    -- Troca o CHECK de uma coluna (remove e cria de novo com a lista nova).
    procedure trocar_check(p_tabela in varchar2, p_constraint in varchar2, p_condicao in varchar2) is
        e_nao_existe exception; pragma exception_init(e_nao_existe, -2443);
    begin
        begin
            execute immediate 'alter table ' || p_tabela || ' drop constraint ' || p_constraint;
        exception
            when e_nao_existe then null;
        end;
        execute immediate 'alter table ' || p_tabela || ' add constraint ' || p_constraint || ' check (' || p_condicao || ')';
    end trocar_check;
begin
    politicas(false);

    ----------------------------------------------------------------------------
    -- 1. ESCRITORIO: chave Pix da cobrança convencional
    --    PIX_TIPO_CHAVE  CPF, CNPJ, EMAIL, TELEFONE ou ALEATORIA (EVP).
    --    PIX_CHAVE       como vai no BR Code (campo 26.01): CPF/CNPJ só
    --                    dígitos, e-mail em minúsculas, telefone +55DDD...,
    --                    aleatória em UUID minúsculo. O trigger normaliza.
    --    PIX_RECEBEDOR   nome do recebedor (campo 59, até 25 caracteres).
    --    PIX_CIDADE      cidade do recebedor (campo 60, até 15 caracteres).
    --    Os três campos andam juntos (CHECK): ou tudo preenchido ou nada.
    ----------------------------------------------------------------------------
    ddl('alter table escritorio add (pix_tipo_chave varchar2(10 char))');
    ddl('alter table escritorio add (pix_chave varchar2(77 char))');
    ddl('alter table escritorio add (pix_recebedor varchar2(25 char))');
    ddl('alter table escritorio add (pix_cidade varchar2(15 char))');
    trocar_check('escritorio', 'escritorio_pix_tipo_ck',
                 q'[pix_tipo_chave in ('CPF','CNPJ','EMAIL','TELEFONE','ALEATORIA')]');
    trocar_check('escritorio', 'escritorio_pix_ck',
                 q'[(pix_chave is null and pix_tipo_chave is null and pix_recebedor is null and pix_cidade is null)
                    or (pix_chave is not null and pix_tipo_chave is not null and pix_recebedor is not null and pix_cidade is not null)]');
    trocar_check('escritorio', 'escritorio_pix_chave_ck',
                 q'[pix_chave is null
                    or (pix_tipo_chave = 'CPF'       and regexp_like(pix_chave, '^[0-9]{11}$'))
                    or (pix_tipo_chave = 'CNPJ'      and regexp_like(pix_chave, '^[0-9A-Z]{12}[0-9]{2}$'))
                    or (pix_tipo_chave = 'EMAIL'     and regexp_like(pix_chave, '^[^@ ]+@[^@ ]+\.[^@ ]+$') and length(pix_chave) <= 77)
                    or (pix_tipo_chave = 'TELEFONE'  and regexp_like(pix_chave, '^\+55[0-9]{10,11}$'))
                    or (pix_tipo_chave = 'ALEATORIA' and regexp_like(pix_chave, '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'))]');

    ----------------------------------------------------------------------------
    -- 2. HONORARIO_CONTA
    --    PROVEDOR        STONE, ASAAS, BTG, C6 (BTG e C6 reservados).
    --    AMBIENTE        SANDBOX ou PRODUCAO (Asaas: URLs diferentes; Stone:
    --                    mesma URL, a chave sk_test_/sk_ decide).
    --    CREDENCIAL      Static ID da Web Credential com a chave da conta
    --                    (HON_<CONTA_ID>), criada por PKG_HONORARIO.SALVAR_CONTA.
    --                    Stone: HTTP Header Authorization = Basic base64("sk_...:").
    --                    Asaas: HTTP Header access_token = chave da API.
    --    CHAVE_FINAL     4 últimos caracteres da chave, só para a tela.
    --    DADOS_EXTRAS    JSON com dados NÃO secretos do provedor (reservado
    --                    para BTG/C6: identificador de conta etc.).
    --    AVISO_TOKEN     64 hex na URL do webhook desta conta
    --                    (/honorarios/aviso/<provedor>/<token>): identifica a
    --                    conta e o escritório. Não é segredo do provedor: um
    --                    aviso forjado só faz o Ecloud reler a cobrança.
    --    AVISO_SEGREDO_HASH  SHA-256 (hex maiúsculo) do authToken que o Asaas
    --                    devolve no cabeçalho asaas-access-token. O valor em
    --                    claro só existe na chamada que cria o webhook.
    --    AVISO_SITUACAO  ATIVO (criado pela API), MANUAL (Stone: cadastrar no
    --                    painel; o job confere as pendentes), ERRO, PENDENTE.
    --    PADRAO          uma conta padrão por escritório (índice único).
    ----------------------------------------------------------------------------
    ddl(q'[
        create table honorario_conta (
            conta_id             number generated by default on null as identity,
            escritorio_id        number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            provedor             varchar2(10 char)   not null,
            ambiente             varchar2(10 char)   default on null 'PRODUCAO' not null,
            apelido              varchar2(60 char),
            credencial           varchar2(30 char),
            chave_final          varchar2(4 char),
            dados_extras         clob,
            aviso_token          varchar2(64 char)   default on null lower(rawtohex(sys_guid()) || rawtohex(sys_guid())) not null,
            aviso_segredo_hash   varchar2(64 char),
            aviso_id_provedor    varchar2(100 char),
            aviso_situacao       varchar2(10 char)   default on null 'PENDENTE' not null,
            aviso_mensagem       varchar2(1000 char),
            aviso_em             timestamp with local time zone,
            padrao               varchar2(1 char)    default on null 'N' not null,
            situacao             varchar2(10 char)   default on null 'ATIVA' not null,
            ultimo_teste_em      timestamp with local time zone,
            ultimo_teste_ok      varchar2(1 char),
            ultimo_teste_msg     varchar2(1000 char),
            criado_em            timestamp with local time zone default on null systimestamp not null,
            criado_por           varchar2(255 char)  default on null coalesce(sys_context('APEX$SESSION','APP_USER'), user) not null,
            atualizado_em        timestamp with local time zone,
            atualizado_por       varchar2(255 char),
            constraint honorario_conta_pk primary key (conta_id),
            constraint honorario_conta_id_esc_uk unique (conta_id, escritorio_id),
            constraint honorario_conta_prov_uk unique (escritorio_id, provedor, ambiente),
            constraint honorario_conta_token_uk unique (aviso_token),
            constraint honorario_conta_prov_ck check (provedor in ('STONE','ASAAS','BTG','C6')),
            constraint honorario_conta_amb_ck check (ambiente in ('SANDBOX','PRODUCAO')),
            constraint honorario_conta_cred_ck check (credencial is null or regexp_like(credencial, '^HON_[0-9]+$')),
            constraint honorario_conta_extra_ck check (dados_extras is json),
            constraint honorario_conta_token_ck check (regexp_like(aviso_token, '^[0-9a-f]{64}$')),
            constraint honorario_conta_hash_ck check (aviso_segredo_hash is null or regexp_like(aviso_segredo_hash, '^[0-9A-F]{64}$')),
            constraint honorario_conta_avsit_ck check (aviso_situacao in ('PENDENTE','ATIVO','MANUAL','ERRO')),
            constraint honorario_conta_padrao_ck check (padrao in ('S','N')),
            constraint honorario_conta_sit_ck check (situacao in ('ATIVA','ERRO','INATIVA')),
            constraint honorario_conta_teste_ck check (ultimo_teste_ok in ('S','N')),
            constraint honorario_conta_esc_fk foreign key (escritorio_id) references escritorio (escritorio_id)
        )]');
    ddl(q'[create unique index honorario_conta_padrao_uk on honorario_conta (case when padrao = 'S' then escritorio_id end)]');
    ddl(q'[comment on table honorario_conta is 'Conta do escritório num provedor de cobrança (Stone, Asaas). A chave fica na Web Credential HON_<CONTA_ID>, nunca aqui (docs/12-honorarios.md).']');

    ----------------------------------------------------------------------------
    -- 3. HONORARIO_CONTRATO
    --    MEIO            PIX_ESTATICO (sem conta), STONE, ASAAS, BTG, C6.
    --    CONTA_ID        conta do escritório no provedor do MEIO (o trigger
    --                    confere que o provedor da conta é o MEIO).
    --    FORMA           PIX, BOLETO ou LINK (link de pagamento com Pix,
    --                    boleto e cartão). PIX_ESTATICO só aceita PIX.
    --    DIA_VENCIMENTO  1 a 28 (todo mês tem o dia).
    --    COMPETENCIA_*   primeiro dia do mês; o fim é opcional.
    --    GERAR_DIAS_ANTES  quantos dias antes do vencimento a cobrança é
    --                    gerada e enviada (nulo = RTC_CONFIG HONORARIO_GERAR_DIAS).
    ----------------------------------------------------------------------------
    ddl(q'[
        create table honorario_contrato (
            contrato_id          number generated by default on null as identity,
            escritorio_id        number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            cliente_id           number              not null,
            descricao            varchar2(200 char)  default on null 'Honorários contábeis' not null,
            valor                number(14,2)        not null,
            dia_vencimento       number(2)           not null,
            meio                 varchar2(15 char)   not null,
            conta_id             number,
            forma                varchar2(10 char)   default on null 'PIX' not null,
            competencia_inicio   date                not null,
            competencia_fim      date,
            gerar_dias_antes     number(2),
            situacao             varchar2(10 char)   default on null 'ATIVO' not null,
            observacao           varchar2(1000 char),
            criado_em            timestamp with local time zone default on null systimestamp not null,
            criado_por           varchar2(255 char)  default on null coalesce(sys_context('APEX$SESSION','APP_USER'), user) not null,
            atualizado_em        timestamp with local time zone,
            atualizado_por       varchar2(255 char),
            constraint honorario_contrato_pk primary key (contrato_id),
            constraint honorario_contrato_id_esc_uk unique (contrato_id, escritorio_id),
            constraint honorario_contrato_valor_ck check (valor > 0),
            constraint honorario_contrato_dia_ck check (dia_vencimento between 1 and 28),
            constraint honorario_contrato_meio_ck check (meio in ('PIX_ESTATICO','STONE','ASAAS','BTG','C6')),
            constraint honorario_contrato_forma_ck check (forma in ('PIX','BOLETO','LINK')),
            constraint honorario_contrato_conta_ck check (
                   (meio = 'PIX_ESTATICO' and conta_id is null and forma = 'PIX')
                or (meio <> 'PIX_ESTATICO' and conta_id is not null)),
            constraint honorario_contrato_ini_ck check (competencia_inicio = trunc(competencia_inicio, 'MM')),
            constraint honorario_contrato_fim_ck check (competencia_fim is null
                or (competencia_fim = trunc(competencia_fim, 'MM') and competencia_fim >= competencia_inicio)),
            constraint honorario_contrato_dias_ck check (gerar_dias_antes between 0 and 30),
            constraint honorario_contrato_sit_ck check (situacao in ('ATIVO','SUSPENSO','ENCERRADO')),
            constraint honorario_contrato_esc_fk foreign key (escritorio_id) references escritorio (escritorio_id),
            constraint honorario_contrato_cli_fk foreign key (cliente_id, escritorio_id) references cliente (cliente_id, escritorio_id),
            constraint honorario_contrato_conta_fk foreign key (conta_id, escritorio_id) references honorario_conta (conta_id, escritorio_id)
        )]');
    ddl('create index honorario_contrato_cli_ix on honorario_contrato (cliente_id, escritorio_id)');
    ddl('create index honorario_contrato_conta_ix on honorario_contrato (conta_id, escritorio_id)');
    ddl('create index honorario_contrato_esc_ix on honorario_contrato (escritorio_id, situacao)');
    ddl(q'[comment on table honorario_contrato is 'Honorário mensal de um cliente do escritório: valor, dia de vencimento, meio e forma de cobrança.']');

    ----------------------------------------------------------------------------
    -- 4. HONORARIO_COBRANCA
    --    CONTRATO_ID     nulo na cobrança avulsa.
    --    COMPETENCIA     primeiro dia do mês cobrado. Uma cobrança viva por
    --                    contrato e competência (índice único que ignora as
    --                    canceladas, para poder reemitir).
    --    MEIO/CONTA_ID/FORMA  copiados do contrato na geração (o contrato
    --                    pode mudar depois sem mexer na cobrança emitida).
    --    SITUACAO        A_EMITIR (gerada, ainda não foi ao provedor)
    --                    -> PENDENTE -> PAGO | VENCIDO -> PAGO
    --                    | CANCELADO | ESTORNADO (pago e devolvido)
    --                    ERRO_EMISSAO (o provedor recusou; dá para reemitir).
    --                    PIX_ESTATICO nasce PENDENTE (copia e cola local).
    --    PROVEDOR_COBRANCA_ID  Stone: id do pedido (or_...); Asaas: id do
    --                    pagamento (pay_...). Único por meio.
    --    PIX_TXID        só PIX_ESTATICO: identificador no campo 62.05 do
    --                    BR Code (até 25 alfanuméricos) para o escritório
    --                    achar o crédito no extrato.
    --    PIX_COPIA_COLA  Stone last_transaction.qr_code; Asaas pixQrCode.payload;
    --                    PIX_ESTATICO: BR Code montado pelo Ecloud.
    --    PIX_QRCODE_URL  Stone last_transaction.qr_code_url.
    --    PIX_QRCODE_BASE64  Asaas pixQrCode.encodedImage (PNG em base64).
    --    LINHA_DIGITAVEL Stone last_transaction.line; Asaas identificationField.
    --    URL_PAGAMENTO   Stone checkouts[].payment_url ou boleto pdf/url;
    --                    Asaas invoiceUrl/bankSlipUrl.
    --    BAIXA_MANUAL    'S' quando o escritório deu a baixa à mão (sempre no
    --                    PIX_ESTATICO; nos provedores, pagamento fora deles).
    --    CHAVE_IDEMPOTENCIA  cabeçalho Idempotency-key do POST /orders da Stone.
    --    ULTIMA_RESPOSTA última resposta do provedor (sem segredos).
    ----------------------------------------------------------------------------
    ddl(q'[
        create table honorario_cobranca (
            cobranca_id          number generated by default on null as identity,
            escritorio_id        number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            contrato_id          number,
            cliente_id           number              not null,
            competencia          date,
            descricao            varchar2(200 char)  not null,
            valor                number(14,2)        not null,
            vencimento           date                not null,
            meio                 varchar2(15 char)   not null,
            conta_id             number,
            forma                varchar2(10 char)   not null,
            situacao             varchar2(15 char)   default on null 'A_EMITIR' not null,
            mensagem_erro        varchar2(1000 char),
            provedor_cobranca_id varchar2(100 char),
            provedor_cliente_id  varchar2(100 char),
            pix_txid             varchar2(25 char),
            pix_copia_cola       varchar2(4000 char),
            pix_qrcode_url       varchar2(1000 char),
            pix_qrcode_base64    clob,
            linha_digitavel      varchar2(60 char),
            url_pagamento        varchar2(1000 char),
            emitida_em           timestamp with local time zone,
            pago_em              date,
            valor_pago           number(14,2),
            taxa                 number(14,2),
            valor_liquido        number(14,2),
            forma_pagamento      varchar2(15 char),
            baixa_manual         varchar2(1 char)    default on null 'N' not null,
            baixa_por            varchar2(255 char),
            baixa_observacao     varchar2(1000 char),
            cancelada_em         timestamp with local time zone,
            motivo_cancelamento  varchar2(1000 char),
            cliente_avisado_em   timestamp with local time zone,
            consultada_em        timestamp with local time zone,
            chave_idempotencia   varchar2(64 char)   default on null lower(rawtohex(sys_guid())) not null,
            ultima_resposta      clob,
            chamada_id           number,
            criado_em            timestamp with local time zone default on null systimestamp not null,
            criado_por           varchar2(255 char)  default on null coalesce(sys_context('APEX$SESSION','APP_USER'), user) not null,
            atualizado_em        timestamp with local time zone,
            atualizado_por       varchar2(255 char),
            constraint honorario_cobranca_pk primary key (cobranca_id),
            constraint honorario_cobranca_id_esc_uk unique (cobranca_id, escritorio_id),
            constraint honorario_cobranca_idem_uk unique (chave_idempotencia),
            constraint honorario_cobranca_valor_ck check (valor > 0),
            constraint honorario_cobranca_comp_ck check (competencia is null or competencia = trunc(competencia, 'MM')),
            constraint honorario_cobranca_ctr_ck check (contrato_id is null or competencia is not null),
            constraint honorario_cobranca_meio_ck check (meio in ('PIX_ESTATICO','STONE','ASAAS','BTG','C6')),
            constraint honorario_cobranca_forma_ck check (forma in ('PIX','BOLETO','LINK')),
            constraint honorario_cobranca_conta_ck check (
                   (meio = 'PIX_ESTATICO' and conta_id is null and forma = 'PIX')
                or (meio <> 'PIX_ESTATICO' and conta_id is not null)),
            constraint honorario_cobranca_sit_ck check (situacao in ('A_EMITIR','PENDENTE','PAGO','VENCIDO','CANCELADO','ESTORNADO','ERRO_EMISSAO')),
            constraint honorario_cobranca_estat_ck check (meio <> 'PIX_ESTATICO' or situacao not in ('A_EMITIR','ERRO_EMISSAO','ESTORNADO')),
            constraint honorario_cobranca_txid_ck check (pix_txid is null or regexp_like(pix_txid, '^[A-Za-z0-9]{1,25}$')),
            constraint honorario_cobranca_txmeio_ck check (pix_txid is null or meio = 'PIX_ESTATICO'),
            constraint honorario_cobranca_pago_ck check (situacao not in ('PAGO','ESTORNADO') or (pago_em is not null and valor_pago is not null)),
            constraint honorario_cobranca_fpag_ck check (forma_pagamento in ('PIX','BOLETO','CARTAO_CREDITO','CARTAO_DEBITO','DINHEIRO','TRANSFERENCIA','OUTRO')),
            constraint honorario_cobranca_baixa_ck check (baixa_manual in ('S','N')),
            constraint honorario_cobranca_canc_ck check (situacao <> 'CANCELADO' or cancelada_em is not null),
            constraint honorario_cobranca_resp_ck check (ultima_resposta is json),
            constraint honorario_cobranca_esc_fk foreign key (escritorio_id) references escritorio (escritorio_id),
            constraint honorario_cobranca_ctr_fk foreign key (contrato_id, escritorio_id) references honorario_contrato (contrato_id, escritorio_id),
            constraint honorario_cobranca_cli_fk foreign key (cliente_id, escritorio_id) references cliente (cliente_id, escritorio_id),
            constraint honorario_cobranca_conta_fk foreign key (conta_id, escritorio_id) references honorario_conta (conta_id, escritorio_id),
            constraint honorario_cobranca_ch_fk foreign key (chamada_id) references rtc_chamada_log (chamada_id) on delete set null
        )]');
    -- uma cobrança viva por contrato e competência (as canceladas não contam)
    ddl(q'[create unique index honorario_cobranca_comp_uk on honorario_cobranca (
               case when contrato_id is not null and situacao <> 'CANCELADO' then contrato_id end,
               case when contrato_id is not null and situacao <> 'CANCELADO' then competencia end)]');
    -- o id do provedor é único dentro do meio (o aviso acha a cobrança por ele)
    ddl(q'[create unique index honorario_cobranca_prov_uk on honorario_cobranca (
               case when provedor_cobranca_id is not null then meio end, provedor_cobranca_id)]');
    ddl(q'[create unique index honorario_cobranca_txid_uk on honorario_cobranca (
               case when pix_txid is not null then escritorio_id end, pix_txid)]');
    ddl('create index honorario_cobranca_ctr_ix on honorario_cobranca (contrato_id, escritorio_id)');
    ddl('create index honorario_cobranca_cli_ix on honorario_cobranca (cliente_id, escritorio_id, vencimento)');
    ddl('create index honorario_cobranca_conta_ix on honorario_cobranca (conta_id, escritorio_id)');
    ddl('create index honorario_cobranca_sit_ix on honorario_cobranca (escritorio_id, situacao, vencimento)');
    ddl('create index honorario_cobranca_ch_ix on honorario_cobranca (chamada_id)');
    ddl(q'[comment on table honorario_cobranca is 'Cobrança de honorários de uma competência (ou avulsa) ao cliente do escritório, igual para qualquer meio.']');

    ----------------------------------------------------------------------------
    -- 5. HONORARIO_EVENTO (linha do tempo; UPDATE e DELETE só pelo sistema)
    --    TIPO   GERADA, EMITIDA, ERRO_EMISSAO, AVISO, CONSULTA, SITUACAO,
    --           BAIXA_MANUAL, BAIXA_DESFEITA, CANCELADA, CLIENTE_AVISADO.
    ----------------------------------------------------------------------------
    ddl(q'[
        create table honorario_evento (
            evento_id        number generated by default on null as identity,
            escritorio_id    number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            cobranca_id      number              not null,
            tipo             varchar2(20 char)   not null,
            situacao_de      varchar2(15 char),
            situacao_para    varchar2(15 char),
            texto            varchar2(4000 char),
            aviso_id         number,
            chamada_id       number,
            autor            varchar2(255 char)  default on null coalesce(sys_context('APEX$SESSION','APP_USER'), user) not null,
            criado_em        timestamp with local time zone default on null systimestamp not null,
            constraint honorario_evento_pk primary key (evento_id),
            constraint honorario_evento_tipo_ck check (tipo in ('GERADA','EMITIDA','ERRO_EMISSAO','AVISO','CONSULTA','SITUACAO',
                                                              'BAIXA_MANUAL','BAIXA_DESFEITA','CANCELADA','CLIENTE_AVISADO')),
            constraint honorario_evento_de_ck check (situacao_de in ('A_EMITIR','PENDENTE','PAGO','VENCIDO','CANCELADO','ESTORNADO','ERRO_EMISSAO')),
            constraint honorario_evento_para_ck check (situacao_para in ('A_EMITIR','PENDENTE','PAGO','VENCIDO','CANCELADO','ESTORNADO','ERRO_EMISSAO')),
            constraint honorario_evento_cob_fk foreign key (cobranca_id, escritorio_id) references honorario_cobranca (cobranca_id, escritorio_id) on delete cascade,
            constraint honorario_evento_ch_fk foreign key (chamada_id) references rtc_chamada_log (chamada_id) on delete set null
        )]');
    ddl('create index honorario_evento_cob_ix on honorario_evento (cobranca_id, escritorio_id, criado_em)');
    ddl('create index honorario_evento_aviso_ix on honorario_evento (aviso_id)');
    ddl('create index honorario_evento_ch_ix on honorario_evento (chamada_id)');

    ----------------------------------------------------------------------------
    -- 6. HONORARIO_AVISO (webhooks)
    --    Gravado pelo handler ORDS em contexto de sistema. CONTA_ID e
    --    ESCRITORIO_ID vêm da rota (AVISO_TOKEN); nulos quando a rota não
    --    existe (fica para o admin da plataforma ver). COBRANCA_ID é achado
    --    pela REFERENCIA (id do pedido/pagamento no provedor).
    --    SITUACAO  RECEBIDO -> PROCESSADO | IGNORADO | ERRO.
    --    As FKs não usam ON DELETE SET NULL: na FK composta o Oracle anularia
    --    também ESCRITORIO_ID. Conta e cobrança não são apagadas (inativa/cancela).
    ----------------------------------------------------------------------------
    ddl(q'[
        create table honorario_aviso (
            aviso_id         number generated by default on null as identity,
            escritorio_id    number,
            conta_id         number,
            provedor         varchar2(10 char)   not null,
            evento           varchar2(100 char),
            referencia       varchar2(100 char),
            cobranca_id      number,
            corpo            clob                not null,
            situacao         varchar2(10 char)   default on null 'RECEBIDO' not null,
            mensagem         varchar2(4000 char),
            tentativas       number(4)           default on null 0 not null,
            recebido_em      timestamp with local time zone default on null systimestamp not null,
            processado_em    timestamp with local time zone,
            constraint honorario_aviso_pk primary key (aviso_id),
            constraint honorario_aviso_prov_ck check (provedor in ('STONE','ASAAS','BTG','C6')),
            constraint honorario_aviso_corpo_ck check (corpo is json),
            constraint honorario_aviso_sit_ck check (situacao in ('RECEBIDO','PROCESSADO','IGNORADO','ERRO')),
            constraint honorario_aviso_conta_ck check (
                   (conta_id is null and escritorio_id is null and cobranca_id is null)
                or (conta_id is not null and escritorio_id is not null)),
            constraint honorario_aviso_esc_fk foreign key (escritorio_id) references escritorio (escritorio_id),
            constraint honorario_aviso_conta_fk foreign key (conta_id, escritorio_id) references honorario_conta (conta_id, escritorio_id),
            constraint honorario_aviso_cob_fk foreign key (cobranca_id, escritorio_id) references honorario_cobranca (cobranca_id, escritorio_id)
        )]');
    ddl('create index honorario_aviso_esc_ix on honorario_aviso (escritorio_id, recebido_em)');
    ddl('create index honorario_aviso_conta_ix on honorario_aviso (conta_id, escritorio_id)');
    ddl('create index honorario_aviso_cob_ix on honorario_aviso (cobranca_id, escritorio_id)');
    ddl('create index honorario_aviso_sit_ix on honorario_aviso (situacao, recebido_em)');
    ddl(q'[comment on table honorario_aviso is 'Webhooks da Stone e do Asaas para as cobranças de honorários. Só disparam a releitura no provedor.']');
    ddl('alter table honorario_evento add constraint honorario_evento_aviso_fk foreign key (aviso_id) references honorario_aviso (aviso_id) on delete set null');

    ----------------------------------------------------------------------------
    -- 7. RTC_CHAMADA_LOG: serviços do Asaas e referências dos honorários.
    --    (01_tabelas.sql e os scripts 01c a 01h usam as mesmas listas.)
    ----------------------------------------------------------------------------
    trocar_check('rtc_chamada_log', 'rtc_chamada_log_serv_ck',
                 q'[servico in ('REGIME','SIMPLES','DANFSE','MIDIA','STONE','ZAPI','FOCUS_HOM','FOCUS_PROD','BRASILAPI','ASAAS_SBX','ASAAS_PROD')]');
    trocar_check('rtc_chamada_log', 'rtc_chamada_log_ref_ck',
                 q'[referencia_tipo in ('SIMULACAO','DANFSE','CACHE','ERRO_CATALOGO','TESTE_CONEXAO','ANUNCIO','ASSINATURA_FATURA','CADASTRO_VERIFICACAO','NFSEN_NOTA','NFSEN_EMITENTE','PROTOCOLO_ARQUIVO','PROTOCOLO_NOTIF','CLIENTE','HONORARIO_CONTA','HONORARIO_COBRANCA')]');

    politicas(true);
    dbms_output.put_line('01i_tabelas_honorarios.sql: chave Pix, contas, contratos, cobranças, eventos e avisos dos honorários verificados.');
exception
    when others then
        politicas(true);
        raise;
end;
/

--------------------------------------------------------------------------------
-- Triggers
--------------------------------------------------------------------------------

-- Chave Pix do escritório no formato do BR Code (campo 26.01).
create or replace trigger escritorio_pix_biu
before insert or update of pix_tipo_chave, pix_chave, pix_recebedor, pix_cidade on escritorio
for each row
begin
    :new.pix_tipo_chave := upper(trim(:new.pix_tipo_chave));
    :new.pix_chave := case when trim(:new.pix_chave) is null then null
                      else case :new.pix_tipo_chave
                          when 'CPF'       then regexp_replace(:new.pix_chave, '[^0-9]', '')
                          when 'CNPJ'      then upper(regexp_replace(:new.pix_chave, '[^0-9A-Za-z]', ''))
                          when 'EMAIL'     then lower(trim(:new.pix_chave))
                          -- telefone: só dígitos; com 12 ou 13 dígitos começando
                          -- por 55 já tem o DDI, senão ganha +55 (DDD 55 tem
                          -- 10 ou 11 dígitos e também ganha o DDI)
                          when 'TELEFONE'  then case when regexp_like(regexp_replace(:new.pix_chave, '[^0-9]', ''), '^55[0-9]{10,11}$')
                                                     then '+' || regexp_replace(:new.pix_chave, '[^0-9]', '')
                                                     else '+55' || regexp_replace(:new.pix_chave, '[^0-9]', '') end
                          when 'ALEATORIA' then lower(trim(:new.pix_chave))
                          else trim(:new.pix_chave)
                      end end;
    :new.pix_recebedor := trim(:new.pix_recebedor);
    :new.pix_cidade    := trim(:new.pix_cidade);
    if :new.pix_chave is null then
        :new.pix_tipo_chave := null;
    end if;
end;
/

-- Conta: provedor e ambiente em maiúsculas, auditoria.
create or replace trigger honorario_conta_biu
before insert or update on honorario_conta
for each row
begin
    :new.provedor := upper(trim(:new.provedor));
    :new.ambiente := upper(trim(:new.ambiente));
    if updating then
        :new.atualizado_em  := systimestamp;
        :new.atualizado_por := coalesce(sys_context('APEX$SESSION','APP_USER'), user);
    end if;
end;
/

-- Contrato: competências no primeiro dia do mês e conta do provedor do meio.
create or replace trigger honorario_contrato_biu
before insert or update on honorario_contrato
for each row
declare
    l_provedor honorario_conta.provedor%type;
begin
    :new.meio  := upper(trim(:new.meio));
    :new.forma := upper(trim(:new.forma));
    :new.competencia_inicio := trunc(:new.competencia_inicio, 'MM');
    :new.competencia_fim    := trunc(:new.competencia_fim, 'MM');
    -- PIX_ESTATICO com conta fica para o CHECK honorario_contrato_conta_ck
    -- (ORA-02290); aqui só se compara o provedor da conta com o meio.
    if :new.conta_id is not null and :new.meio <> 'PIX_ESTATICO' then
        begin
            select provedor into l_provedor
              from honorario_conta
             where conta_id = :new.conta_id;
        exception
            when no_data_found then
                l_provedor := null;   -- a FK recusa em seguida
        end;
        if l_provedor <> :new.meio then
            raise_application_error(-20210, 'A conta escolhida é de outro meio de cobrança (' || l_provedor || ').');
        end if;
    end if;
    if updating then
        :new.atualizado_em  := systimestamp;
        :new.atualizado_por := coalesce(sys_context('APEX$SESSION','APP_USER'), user);
    end if;
end;
/

-- Cobrança: mesma regra de conta x meio; a cobrança emitida não troca de
-- meio, valor nem vencimento por UPDATE direto (o pacote cancela e reemite).
create or replace trigger honorario_cobranca_biu
before insert or update on honorario_cobranca
for each row
declare
    l_provedor honorario_conta.provedor%type;
begin
    :new.meio  := upper(trim(:new.meio));
    :new.forma := upper(trim(:new.forma));
    :new.competencia := trunc(:new.competencia, 'MM');
    if :new.conta_id is not null and :new.meio <> 'PIX_ESTATICO'
       and (inserting or :new.conta_id <> :old.conta_id) then
        begin
            select provedor into l_provedor
              from honorario_conta
             where conta_id = :new.conta_id;
        exception
            when no_data_found then
                l_provedor := null;
        end;
        if l_provedor <> :new.meio then
            raise_application_error(-20210, 'A conta escolhida é de outro meio de cobrança (' || l_provedor || ').');
        end if;
    end if;
    if updating then
        if :old.provedor_cobranca_id is not null
           and (:new.meio <> :old.meio or :new.valor <> :old.valor or :new.vencimento <> :old.vencimento
                or nvl(:new.conta_id, -1) <> nvl(:old.conta_id, -1) or :new.forma <> :old.forma) then
            raise_application_error(-20211, 'A cobrança já foi emitida no provedor: cancele e gere outra para mudar valor, vencimento ou meio.');
        end if;
        :new.atualizado_em  := systimestamp;
        :new.atualizado_por := coalesce(sys_context('APEX$SESSION','APP_USER'), user);
    end if;
end;
/

-- Linha do tempo só cresce: UPDATE e DELETE só pelo sistema (expurgo). O
-- DELETE em cascata da cobrança também passa por aqui, por isso cobrança com
-- evento só é apagada pelo sistema (o pacote cancela em vez de apagar).
create or replace trigger honorario_evento_bud
before update or delete on honorario_evento
for each row
begin
    if nvl(sys_context('CTX_ECLOUD','MODO'), '~') <> 'SISTEMA' then
        raise_application_error(-20212, 'A linha do tempo da cobrança não pode ser alterada.');
    end if;
end;
/
