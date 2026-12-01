--------------------------------------------------------------------------------
-- 06i_pacotes_body_honorarios.sql
-- Bodies da cobrança de honorários do escritório aos clientes (specs em
-- 03i_pacotes_spec_honorarios.sql). Chamado por 06_pacotes_body.sql.
-- Regras em docs/12-honorarios.md; contratos em docs/contratos/openapi-asaas.json,
-- openapi-stone.json e pix-brcode-estatico.md.
--
-- Regras de segurança:
--   * A chave de cada conta só existe na Web Credential HON_<CONTA_ID>
--     (APEX_CREDENTIAL). A tabela guarda os 4 últimos caracteres. Toda
--     chamada passa por PKG_RTC_HTTP.REQUISICAO_JSON com essa credencial e fica
--     em RTC_CHAMADA_LOG; o authToken do webhook do Asaas sai mascarado.
--   * O webhook só dispara a releitura no provedor com a credencial da conta:
--     um aviso forjado não marca nada como pago.
--   * Jobs e webhook rodam em contexto de sistema; cada cobrança é tratada no
--     contexto do escritório dela (o log leva o escritório).
--
-- Ordem: PKG_PIX_BRCODE, PKG_HON_ASAAS, PKG_HON_STONE, PKG_HONORARIO.
-- Idempotente (CREATE OR REPLACE).
--------------------------------------------------------------------------------
set define off

--------------------------------------------------------------------------------
-- PKG_PIX_BRCODE
--------------------------------------------------------------------------------
create or replace package body pkg_pix_brcode
as
    c_err_dados constant number := -20214;

    function xor16(p_a in pls_integer, p_b in pls_integer) return pls_integer is
    begin
        return p_a + p_b - 2 * bitand(p_a, p_b);
    end xor16;

    function crc16(p_texto in varchar2) return varchar2 deterministic is
        l_raw  raw(32767);
        l_crc  pls_integer := 65535;   -- 0xFFFF
        l_byte pls_integer;
    begin
        if p_texto is null then
            return null;
        end if;
        l_raw := utl_i18n.string_to_raw(p_texto, 'AL32UTF8');
        for i in 1 .. utl_raw.length(l_raw) loop
            l_byte := to_number(rawtohex(utl_raw.substr(l_raw, i, 1)), 'XX');
            l_crc  := xor16(l_crc, l_byte * 256);
            for j in 1 .. 8 loop
                if bitand(l_crc, 32768) <> 0 then
                    l_crc := xor16(mod(l_crc * 2, 65536), 4129);   -- polinômio 0x1021
                else
                    l_crc := mod(l_crc * 2, 65536);
                end if;
            end loop;
        end loop;
        return lpad(to_char(l_crc, 'FMXXXX'), 4, '0');
    end crc16;

    function campo(p_id in varchar2, p_valor in varchar2) return varchar2 deterministic is
        l_tam pls_integer := nvl(length(p_valor), 0);
    begin
        if l_tam = 0 or l_tam > 99 then
            raise_application_error(c_err_dados,
                'Campo ' || p_id || ' do Pix com tamanho inválido (' || l_tam || ' caracteres; máximo 99).');
        end if;
        return p_id || lpad(l_tam, 2, '0') || p_valor;
    end campo;

    function texto_emv(p_texto in varchar2, p_max in pls_integer) return varchar2 deterministic is
        l     varchar2(4000);
        l_asc varchar2(4000);
        l_c   varchar2(4 char);
    begin
        l := translate(p_texto,
                 'ÁÀÂÃÄÅáàâãäåÉÈÊËéèêëÍÌÎÏíìîïÓÒÔÕÖóòôõöÚÙÛÜúùûüÇçÑñÝýÿ',
                 'AAAAAAaaaaaaEEEEeeeeIIIIiiiiOOOOOoooooUUUUuuuuCcNnYyy');
        l := upper(l);
        -- só ASCII imprimível (0x20 a 0x7E), sem depender do NLS_SORT
        for i in 1 .. nvl(length(l), 0) loop
            l_c := substr(l, i, 1);
            if ascii(l_c) between 32 and 126 then
                l_asc := l_asc || l_c;
            end if;
        end loop;
        l := trim(regexp_replace(l_asc, ' {2,}', ' '));
        return trim(substr(l, 1, p_max));
    end texto_emv;

    function txid_cobranca(p_cobranca_id in number) return varchar2 deterministic is
    begin
        return case when p_cobranca_id is not null then substr('HON' || to_char(trunc(p_cobranca_id)), 1, c_max_txid) end;
    end txid_cobranca;

    function copia_e_cola(
        p_chave      in varchar2,
        p_recebedor  in varchar2,
        p_cidade     in varchar2,
        p_valor      in number   default null,
        p_txid       in varchar2 default null) return varchar2 deterministic
    is
        l_chave varchar2(100) := trim(p_chave);
        l_nome  varchar2(100) := texto_emv(p_recebedor, c_max_recebedor);
        l_cid   varchar2(100) := texto_emv(p_cidade, c_max_cidade);
        l_txid  varchar2(100) := nvl(trim(p_txid), c_txid_ausente);
        l_texto varchar2(4000);
    begin
        if l_chave is null or l_nome is null or l_cid is null then
            raise_application_error(c_err_dados,
                'Cadastre a chave Pix, o nome e a cidade do recebedor no cadastro do escritório.');
        end if;
        if length(l_chave) > 77 then
            raise_application_error(c_err_dados, 'A chave Pix passa de 77 caracteres.');
        end if;
        if l_txid <> c_txid_ausente and not regexp_like(l_txid, '^[A-Za-z0-9]{1,25}$') then
            raise_application_error(c_err_dados, 'Identificador (txid) do Pix inválido: use até 25 letras e números.');
        end if;
        if p_valor is not null and p_valor <= 0 then
            raise_application_error(c_err_dados, 'O valor do Pix precisa ser maior que zero.');
        end if;

        l_texto := campo('00', '01')
                || campo('26', campo('00', c_gui) || campo('01', l_chave))
                || campo('52', c_mcc)
                || campo('53', c_moeda)
                || case when p_valor is not null
                        then campo('54', to_char(round(p_valor, 2), 'FM9999999990.00', 'NLS_NUMERIC_CHARACTERS=''.,'''))
                   end
                || campo('58', c_pais)
                || campo('59', l_nome)
                || campo('60', l_cid)
                || campo('62', campo('05', l_txid))
                || '6304';
        return l_texto || crc16(l_texto);
    end copia_e_cola;
end pkg_pix_brcode;
/

--------------------------------------------------------------------------------
-- PKG_HON_ASAAS
--------------------------------------------------------------------------------
create or replace package body pkg_hon_asaas
as
    c_ref_cobranca constant varchar2(30) := 'HONORARIO_COBRANCA';
    c_ref_conta    constant varchar2(30) := 'HONORARIO_CONTA';

    function servico(p_ambiente in varchar2) return varchar2 is
    begin
        return case upper(p_ambiente)
                   when 'SANDBOX'  then pkg_rtc_http.c_servico_asaas_sbx
                   when 'PRODUCAO' then pkg_rtc_http.c_servico_asaas_prod
               end;
    end servico;

    function conta(p_conta_id in number) return honorario_conta%rowtype is
        l honorario_conta%rowtype;
    begin
        select * into l from honorario_conta where conta_id = p_conta_id;
        if l.provedor <> 'ASAAS' then
            raise_application_error(pkg_honorario.c_err_conta_meio, 'A conta ' || p_conta_id || ' não é do Asaas.');
        end if;
        if l.credencial is null then
            raise_application_error(pkg_honorario.c_err_meio, 'A conta do Asaas está sem chave: cadastre a chave da API.');
        end if;
        return l;
    exception
        when no_data_found then
            raise_application_error(pkg_honorario.c_err_meio, 'Conta do Asaas ' || p_conta_id || ' não encontrada.');
    end conta;

    -- ErroAsaas: errors[].description
    function mensagem_erro(p_resp in pkg_rtc_http.t_resposta) return varchar2 is
        l_msg varchar2(4000);
    begin
        begin
            select substr(listagg(coalesce(descricao, codigo), '; ') within group (order by n), 1, 900)
              into l_msg
              from json_table(p_resp.corpo, '$.errors[*]' columns (
                       n         for ordinality,
                       codigo    varchar2(200)  path '$.code',
                       descricao varchar2(1000) path '$.description'));
        exception
            when others then l_msg := null;
        end;
        return coalesce(l_msg, 'HTTP ' || p_resp.http_status
                        || case when p_resp.corpo is not null then ': ' || dbms_lob.substr(p_resp.corpo, 300, 1) end);
    end mensagem_erro;

    function chamar(
        p_conta     in honorario_conta%rowtype,
        p_metodo    in varchar2,
        p_caminho   in varchar2,
        p_operacao  in varchar2,
        p_ref_tipo  in varchar2,
        p_ref_id    in number,
        p_corpo     in clob     default null,
        p_query     in varchar2 default null,
        p_mascarar  in varchar2 default null,
        p_aceita404 in boolean  default false) return pkg_rtc_http.t_resposta
    is
        l_resp pkg_rtc_http.t_resposta;
    begin
        if pkg_honorario.simulando_http then
            l_resp := pkg_honorario.resposta_simulada(servico(p_conta.ambiente), p_metodo, p_caminho, p_query, p_corpo);
        else
            l_resp := pkg_rtc_http.requisicao_json(
                p_servico              => servico(p_conta.ambiente),
                p_metodo               => p_metodo,
                p_caminho              => p_caminho,
                p_corpo                => p_corpo,
                p_operacao             => p_operacao,
                p_referencia_tipo      => p_ref_tipo,
                p_referencia_id        => p_ref_id,
                p_credencial_static_id => p_conta.credencial,
                p_query                => p_query,
                p_mascarar             => p_mascarar);
        end if;
        if l_resp.erro is not null or l_resp.http_status is null then
            raise_application_error(pkg_honorario.c_err_sem_resposta, 'O Asaas não respondeu. Tente de novo em instantes.');
        elsif l_resp.http_status >= 500 then
            raise_application_error(pkg_honorario.c_err_sem_resposta,
                'O Asaas está com problema (HTTP ' || l_resp.http_status || '). Tente de novo em instantes.');
        elsif l_resp.http_status = 401 then
            raise_application_error(pkg_honorario.c_err_recusou,
                'O Asaas recusou a chave da conta (HTTP 401): confira a chave e o ambiente (sandbox ou produção).');
        elsif l_resp.http_status = 404 and p_aceita404 then
            return l_resp;
        elsif l_resp.http_status not between 200 and 299 then
            raise_application_error(pkg_honorario.c_err_recusou, 'O Asaas recusou: ' || mensagem_erro(l_resp));
        end if;
        return l_resp;
    end chamar;

    function caminho_pagamento(p_id in varchar2, p_sufixo in varchar2 default null) return varchar2 is
    begin
        return pkg_rtc_http.c_path_asaas_cobrancas || '/' || utl_url.escape(p_id, true) || p_sufixo;
    end caminho_pagamento;

    function cliente_ref(p_cobranca_id in number) return varchar2 is
        l_cob    honorario_cobranca%rowtype;
        l_cli    cliente%rowtype;
        l_conta  honorario_conta%rowtype;
        l_id     varchar2(100);
        l_doc    varchar2(20);
        l_fone   varchar2(20);
        l_corpo  clob;
        l_resp   pkg_rtc_http.t_resposta;
    begin
        select * into l_cob from honorario_cobranca where cobranca_id = p_cobranca_id;
        select * into l_cli from cliente where cliente_id = l_cob.cliente_id;
        l_conta := conta(l_cob.conta_id);

        -- 1. o cliente da última cobrança do mesmo cliente nesta conta
        select max(provedor_cliente_id) keep (dense_rank last order by cobranca_id)
          into l_id
          from honorario_cobranca
         where cliente_id = l_cob.cliente_id
           and conta_id = l_cob.conta_id
           and provedor_cliente_id is not null;
        if l_id is not null then
            return l_id;
        end if;

        l_doc := case when l_cli.tipo_pessoa = 'F' then l_cli.cpf else l_cli.cnpj end;
        if l_doc is null then
            raise_application_error(pkg_honorario.c_err_dados, 'O cliente está sem CPF/CNPJ no cadastro.');
        end if;

        -- 2. GET /customers?cpfCnpj=
        l_resp := chamar(l_conta, 'GET', pkg_rtc_http.c_path_asaas_clientes, 'asaas.cliente.buscar',
                         c_ref_cobranca, p_cobranca_id,
                         p_query => 'cpfCnpj=' || utl_url.escape(l_doc, true) || '&limit=1');
        select max(id) keep (dense_rank first order by n)
          into l_id
          from json_table(l_resp.corpo, '$.data[*]' columns (
                   n  for ordinality,
                   id varchar2(100) path '$.id'));
        if l_id is not null then
            return l_id;
        end if;

        -- 3. POST /customers (quem avisa o cliente é o escritório)
        l_fone := regexp_replace(l_cli.celular, '[^0-9]', '');
        if l_fone like '55%' and length(l_fone) in (12, 13) then
            l_fone := substr(l_fone, 3);
        end if;
        if nvl(length(l_fone), 0) not in (10, 11) then
            l_fone := null;
        end if;
        select json_object(
                   'name'                 value substr(l_cli.razao_social, 1, 100),
                   'cpfCnpj'              value l_doc,
                   'email'                value l_cli.email,
                   'mobilePhone'          value l_fone,
                   'externalReference'    value to_char(l_cli.cliente_id),
                   'notificationDisabled' value 'true' format json
                   absent on null returning clob)
          into l_corpo
          from dual;
        l_resp := chamar(l_conta, 'POST', pkg_rtc_http.c_path_asaas_clientes, 'asaas.cliente.criar',
                         c_ref_cobranca, p_cobranca_id, p_corpo => l_corpo);
        select json_value(l_resp.corpo, '$.id' returning varchar2(100) null on error) into l_id from dual;
        if l_id is null then
            raise_application_error(pkg_honorario.c_err_recusou, 'O Asaas não devolveu o id do cliente.');
        end if;
        return l_id;
    end cliente_ref;

    -- Pix (payload, encodedImage) ou linha digitável. Falha aqui não desfaz a
    -- emissão: o Atualizar tenta de novo.
    procedure complementar(p_cobranca_id in number) is
        l_cob   honorario_cobranca%rowtype;
        l_conta honorario_conta%rowtype;
        l_resp  pkg_rtc_http.t_resposta;
        l_txt   varchar2(4000);
        l_img   clob;
    begin
        select * into l_cob from honorario_cobranca where cobranca_id = p_cobranca_id;
        if l_cob.provedor_cobranca_id is null then
            return;
        end if;
        l_conta := conta(l_cob.conta_id);
        if l_cob.forma = 'PIX' and l_cob.pix_copia_cola is null then
            l_resp := chamar(l_conta, 'GET', caminho_pagamento(l_cob.provedor_cobranca_id, pkg_rtc_http.c_asaas_sufixo_pix),
                             'asaas.cobranca.pix', c_ref_cobranca, p_cobranca_id);
            select json_value(l_resp.corpo, '$.payload' returning varchar2(4000) null on error),
                   json_value(l_resp.corpo, '$.encodedImage' returning clob null on error)
              into l_txt, l_img
              from dual;
            update honorario_cobranca
               set pix_copia_cola = l_txt, pix_qrcode_base64 = l_img
             where cobranca_id = p_cobranca_id;
        elsif l_cob.forma = 'BOLETO' and l_cob.linha_digitavel is null then
            l_resp := chamar(l_conta, 'GET', caminho_pagamento(l_cob.provedor_cobranca_id, pkg_rtc_http.c_asaas_sufixo_linha),
                             'asaas.cobranca.linha', c_ref_cobranca, p_cobranca_id);
            select json_value(l_resp.corpo, '$.identificationField' returning varchar2(60) null on error)
              into l_txt
              from dual;
            update honorario_cobranca set linha_digitavel = l_txt where cobranca_id = p_cobranca_id;
        end if;
    exception
        when others then
            if sqlcode in (pkg_honorario.c_err_recusou, pkg_honorario.c_err_sem_resposta) then
                null;   -- a cobrança já existe no Asaas; o Atualizar busca de novo
            else
                raise;
            end if;
    end complementar;

    procedure emitir(p_cobranca_id in number) is
        l_cob    honorario_cobranca%rowtype;
        l_conta  honorario_conta%rowtype;
        l_cus    varchar2(100);
        l_corpo  clob;
        l_resp   pkg_rtc_http.t_resposta;
        l_id     varchar2(100);
        l_fatura varchar2(1000);
        l_boleto varchar2(1000);
    begin
        select * into l_cob from honorario_cobranca where cobranca_id = p_cobranca_id for update;
        l_conta := conta(l_cob.conta_id);
        l_cus := cliente_ref(p_cobranca_id);

        select json_object(
                   'customer'          value l_cus,
                   'billingType'       value case l_cob.forma when 'PIX' then 'PIX' when 'BOLETO' then 'BOLETO' else 'UNDEFINED' end,
                   'value'             value l_cob.valor,
                   'dueDate'           value to_char(l_cob.vencimento, 'YYYY-MM-DD'),
                   'description'       value substr(l_cob.descricao, 1, 500),
                   'externalReference' value to_char(l_cob.cobranca_id)
                   returning clob)
          into l_corpo
          from dual;
        l_resp := chamar(l_conta, 'POST', pkg_rtc_http.c_path_asaas_cobrancas, 'asaas.cobranca.criar',
                         c_ref_cobranca, p_cobranca_id, p_corpo => l_corpo);
        select json_value(l_resp.corpo, '$.id' returning varchar2(100) null on error),
               json_value(l_resp.corpo, '$.invoiceUrl' returning varchar2(1000) null on error),
               json_value(l_resp.corpo, '$.bankSlipUrl' returning varchar2(1000) null on error)
          into l_id, l_fatura, l_boleto
          from dual;
        if l_id is null then
            raise_application_error(pkg_honorario.c_err_recusou, 'O Asaas não devolveu o id da cobrança.');
        end if;
        update honorario_cobranca
           set provedor_cobranca_id = l_id,
               provedor_cliente_id  = l_cus,
               url_pagamento        = case when forma = 'BOLETO' then coalesce(l_boleto, l_fatura) else coalesce(l_fatura, l_boleto) end,
               ultima_resposta      = l_resp.corpo,
               chamada_id           = l_resp.chamada_id,
               pix_copia_cola       = null,
               pix_qrcode_base64    = null,
               linha_digitavel      = null
         where cobranca_id = p_cobranca_id;
        complementar(p_cobranca_id);
    end emitir;

    procedure consultar(p_cobranca_id in number, p_aviso_id in number default null) is
        l_cob     honorario_cobranca%rowtype;
        l_conta   honorario_conta%rowtype;
        l_resp    pkg_rtc_http.t_resposta;
        l_status  varchar2(60);
        l_apagada varchar2(10);
        l_pago    varchar2(30);
        l_valor   number;
        l_liquido number;
        l_tipo    varchar2(30);
        l_fatura  varchar2(1000);
        l_boleto  varchar2(1000);
        l_sit     varchar2(15);
        l_forma   varchar2(15);
        l_data    date;
    begin
        select * into l_cob from honorario_cobranca where cobranca_id = p_cobranca_id;
        if l_cob.provedor_cobranca_id is null then
            raise_application_error(pkg_honorario.c_err_situacao, 'A cobrança ainda não foi emitida no Asaas.');
        end if;
        l_conta := conta(l_cob.conta_id);
        l_resp := chamar(l_conta, 'GET', caminho_pagamento(l_cob.provedor_cobranca_id), 'asaas.cobranca.obter',
                         c_ref_cobranca, p_cobranca_id);
        select json_value(l_resp.corpo, '$.status' returning varchar2(60) null on error),
               json_value(l_resp.corpo, '$.deleted' returning varchar2(10) null on error),
               coalesce(json_value(l_resp.corpo, '$.clientPaymentDate' returning varchar2(30) null on error),
                        json_value(l_resp.corpo, '$.paymentDate' returning varchar2(30) null on error),
                        json_value(l_resp.corpo, '$.confirmedDate' returning varchar2(30) null on error)),
               json_value(l_resp.corpo, '$.value' returning number null on error),
               json_value(l_resp.corpo, '$.netValue' returning number null on error),
               json_value(l_resp.corpo, '$.billingType' returning varchar2(30) null on error),
               json_value(l_resp.corpo, '$.invoiceUrl' returning varchar2(1000) null on error),
               json_value(l_resp.corpo, '$.bankSlipUrl' returning varchar2(1000) null on error)
          into l_status, l_apagada, l_pago, l_valor, l_liquido, l_tipo, l_fatura, l_boleto
          from dual;

        l_sit := case
                     when l_apagada = 'true' then pkg_honorario.c_sit_cancelado
                     when l_status in ('RECEIVED', 'CONFIRMED', 'RECEIVED_IN_CASH', 'DUNNING_RECEIVED') then pkg_honorario.c_sit_pago
                     when l_status = 'OVERDUE' then pkg_honorario.c_sit_vencido
                     when l_status in ('REFUNDED', 'REFUND_REQUESTED', 'REFUND_IN_PROGRESS', 'CHARGEBACK_REQUESTED',
                                       'CHARGEBACK_DISPUTE', 'AWAITING_CHARGEBACK_REVERSAL') then pkg_honorario.c_sit_estornado
                     else pkg_honorario.c_sit_pendente
                 end;
        l_forma := case
                       when l_status = 'RECEIVED_IN_CASH' then 'DINHEIRO'
                       when l_tipo = 'PIX' then 'PIX'
                       when l_tipo = 'BOLETO' then 'BOLETO'
                       when l_tipo = 'CREDIT_CARD' then 'CARTAO_CREDITO'
                       when l_tipo = 'DEBIT_CARD' then 'CARTAO_DEBITO'
                   end;
        begin
            l_data := to_date(substr(l_pago, 1, 10), 'YYYY-MM-DD');
        exception
            when others then l_data := null;
        end;

        update honorario_cobranca
           set ultima_resposta = l_resp.corpo,
               chamada_id      = coalesce(l_resp.chamada_id, chamada_id),
               url_pagamento   = coalesce(case when forma = 'BOLETO' then coalesce(l_boleto, l_fatura) else coalesce(l_fatura, l_boleto) end,
                                          url_pagamento)
         where cobranca_id = p_cobranca_id;

        pkg_honorario.aplicar_situacao(
            p_cobranca_id     => p_cobranca_id,
            p_situacao        => l_sit,
            p_tipo_evento     => case when p_aviso_id is not null then 'AVISO' else 'CONSULTA' end,
            p_pago_em         => case when l_sit in (pkg_honorario.c_sit_pago, pkg_honorario.c_sit_estornado) then l_data end,
            p_valor_pago      => case when l_sit in (pkg_honorario.c_sit_pago, pkg_honorario.c_sit_estornado) then l_valor end,
            p_taxa            => case when l_sit = pkg_honorario.c_sit_pago and l_valor is not null and l_liquido is not null
                                      then l_valor - l_liquido end,
            p_forma_pagamento => case when l_sit in (pkg_honorario.c_sit_pago, pkg_honorario.c_sit_estornado) then l_forma end,
            p_texto           => 'Asaas: ' || coalesce(case when l_apagada = 'true' then 'removida' end, l_status, 'sem status'),
            p_aviso_id        => p_aviso_id,
            p_chamada_id      => l_resp.chamada_id);

        if l_sit = pkg_honorario.c_sit_pendente then
            complementar(p_cobranca_id);
        end if;
    end consultar;

    procedure cancelar(p_cobranca_id in number) is
        l_cob   honorario_cobranca%rowtype;
        l_resp  pkg_rtc_http.t_resposta;
    begin
        select * into l_cob from honorario_cobranca where cobranca_id = p_cobranca_id;
        if l_cob.provedor_cobranca_id is null then
            return;
        end if;
        -- 404: já não existe no Asaas (removida pelo painel)
        l_resp := chamar(conta(l_cob.conta_id), 'DELETE', caminho_pagamento(l_cob.provedor_cobranca_id),
                         'asaas.cobranca.excluir', c_ref_cobranca, p_cobranca_id, p_aceita404 => true);
    end cancelar;

    procedure testar(p_conta_id in number) is
        l_resp pkg_rtc_http.t_resposta;
    begin
        l_resp := chamar(conta(p_conta_id), 'GET', pkg_rtc_http.c_path_asaas_saldo, 'asaas.conta.testar',
                         c_ref_conta, p_conta_id);
    end testar;

    function configurar_aviso(p_conta_id in number) return boolean is
        l_conta  honorario_conta%rowtype;
        l_url    varchar2(1000);
        l_token  varchar2(64);
        l_hash   varchar2(64);
        l_email  varchar2(255);
        l_id     varchar2(100);
        l_corpo  clob;
        l_resp   pkg_rtc_http.t_resposta;
        l_msg    varchar2(1000);
    begin
        l_conta := conta(p_conta_id);
        l_url := pkg_honorario.url_aviso(p_conta_id);
        if l_url is null then
            update honorario_conta
               set aviso_situacao = 'PENDENTE',
                   aviso_mensagem = 'Falta o endereço público dos avisos (RTC_CONFIG HONORARIO_AVISO_BASE_URL): '
                                    || 'o admin da plataforma configura e a conta é salva de novo.',
                   aviso_em = systimestamp
             where conta_id = p_conta_id;
            return false;
        end if;

        begin
            -- o webhook já criado (pelo id guardado ou pela mesma URL)
            l_resp := chamar(l_conta, 'GET', pkg_rtc_http.c_path_asaas_webhooks, 'asaas.webhook.listar',
                             c_ref_conta, p_conta_id, p_query => 'limit=100', p_mascarar => 'authToken');
            select max(id) keep (dense_rank first order by case when id = l_conta.aviso_id_provedor then 0 else 1 end, n)
              into l_id
              from json_table(l_resp.corpo, '$.data[*]' columns (
                       n   for ordinality,
                       id  varchar2(100)  path '$.id',
                       url varchar2(1000) path '$.url'))
             where id = l_conta.aviso_id_provedor or url = l_url;

            l_token := lower(rawtohex(dbms_crypto.randombytes(32)));
            l_hash  := upper(rawtohex(dbms_crypto.hash(utl_i18n.string_to_raw(l_token, 'AL32UTF8'), dbms_crypto.hash_sh256)));
            select max(email) into l_email from escritorio where escritorio_id = l_conta.escritorio_id;

            select json_object(
                       'name'        value 'Ecloud - honorários',
                       'url'         value l_url,
                       'email'       value l_email,
                       'enabled'     value 'true' format json,
                       'interrupted' value 'false' format json,
                       'apiVersion'  value 3,
                       'authToken'   value l_token,
                       'sendType'    value 'SEQUENTIALLY',
                       'events'      value json_array(
                           'PAYMENT_CONFIRMED', 'PAYMENT_RECEIVED', 'PAYMENT_OVERDUE', 'PAYMENT_UPDATED',
                           'PAYMENT_DELETED', 'PAYMENT_RESTORED', 'PAYMENT_REFUNDED', 'PAYMENT_PARTIALLY_REFUNDED',
                           'PAYMENT_REFUND_IN_PROGRESS', 'PAYMENT_RECEIVED_IN_CASH_UNDONE',
                           'PAYMENT_CHARGEBACK_REQUESTED', 'PAYMENT_CHARGEBACK_DISPUTE',
                           'PAYMENT_AWAITING_CHARGEBACK_REVERSAL', 'PAYMENT_DUNNING_RECEIVED')
                       absent on null returning clob)
              into l_corpo
              from dual;
            if l_id is null then
                l_resp := chamar(l_conta, 'POST', pkg_rtc_http.c_path_asaas_webhooks, 'asaas.webhook.criar',
                                 c_ref_conta, p_conta_id, p_corpo => l_corpo, p_mascarar => 'authToken');
            else
                l_resp := chamar(l_conta, 'PUT', pkg_rtc_http.c_path_asaas_webhooks || '/' || utl_url.escape(l_id, true),
                                 'asaas.webhook.atualizar', c_ref_conta, p_conta_id, p_corpo => l_corpo,
                                 p_mascarar => 'authToken');
            end if;
            select coalesce(json_value(l_resp.corpo, '$.id' returning varchar2(100) null on error), l_id)
              into l_id
              from dual;
            update honorario_conta
               set aviso_segredo_hash = l_hash,
                   aviso_id_provedor  = l_id,
                   aviso_situacao     = 'ATIVO',
                   aviso_mensagem     = null,
                   aviso_em           = systimestamp
             where conta_id = p_conta_id;
            return true;
        exception
            when others then
                if sqlcode not in (pkg_honorario.c_err_recusou, pkg_honorario.c_err_sem_resposta) then
                    raise;
                end if;
                l_msg := substr(regexp_replace(sqlerrm, '^ORA-[0-9]+: '), 1, 1000);
                update honorario_conta
                   set aviso_situacao = 'ERRO', aviso_mensagem = l_msg, aviso_em = systimestamp
                 where conta_id = p_conta_id;
                return false;
        end;
    end configurar_aviso;

    function cobranca_do_aviso(p_corpo in clob) return varchar2 is
        l_id varchar2(100);
    begin
        select json_value(p_corpo, '$.payment.id' returning varchar2(100) null on error) into l_id from dual;
        return l_id;
    end cobranca_do_aviso;
end pkg_hon_asaas;
/

--------------------------------------------------------------------------------
-- PKG_HON_STONE
--------------------------------------------------------------------------------
create or replace package body pkg_hon_stone
as
    c_ref_cobranca constant varchar2(30) := 'HONORARIO_COBRANCA';
    c_ref_conta    constant varchar2(30) := 'HONORARIO_CONTA';

    function conta(p_conta_id in number) return honorario_conta%rowtype is
        l honorario_conta%rowtype;
    begin
        select * into l from honorario_conta where conta_id = p_conta_id;
        if l.provedor <> 'STONE' then
            raise_application_error(pkg_honorario.c_err_conta_meio, 'A conta ' || p_conta_id || ' não é da Stone.');
        end if;
        if l.credencial is null then
            raise_application_error(pkg_honorario.c_err_meio, 'A conta da Stone está sem chave: cadastre a chave secreta.');
        end if;
        return l;
    exception
        when no_data_found then
            raise_application_error(pkg_honorario.c_err_meio, 'Conta da Stone ' || p_conta_id || ' não encontrada.');
    end conta;

    -- ErroStone: message + errors
    function mensagem_erro(p_corpo in clob) return varchar2 is
        l_msg varchar2(4000);
    begin
        if p_corpo is null or dbms_lob.getlength(p_corpo) = 0 then
            return 'sem detalhes';
        end if;
        select substr(trim(json_value(p_corpo, '$.message' returning varchar2(1000) null on error)
                           || ' ' || json_query(p_corpo, '$.errors' returning varchar2(2000) null on error)), 1, 900)
          into l_msg
          from dual;
        return coalesce(l_msg, substr(dbms_lob.substr(p_corpo, 300, 1), 1, 300));
    end mensagem_erro;

    function chamar(
        p_conta     in honorario_conta%rowtype,
        p_metodo    in varchar2,
        p_caminho   in varchar2,
        p_operacao  in varchar2,
        p_ref_tipo  in varchar2,
        p_ref_id    in number,
        p_corpo     in clob     default null,
        p_query     in varchar2 default null,
        p_idem      in varchar2 default null) return pkg_rtc_http.t_resposta
    is
        l_resp pkg_rtc_http.t_resposta;
    begin
        if pkg_honorario.simulando_http then
            l_resp := pkg_honorario.resposta_simulada(pkg_rtc_http.c_servico_stone, p_metodo, p_caminho, p_query,
                                                      p_corpo, p_idem);
        else
            l_resp := pkg_rtc_http.requisicao_json(
                p_servico              => pkg_rtc_http.c_servico_stone,
                p_metodo               => p_metodo,
                p_caminho              => p_caminho,
                p_corpo                => p_corpo,
                p_operacao             => p_operacao,
                p_idempotencia         => p_idem,
                p_referencia_tipo      => p_ref_tipo,
                p_referencia_id        => p_ref_id,
                p_credencial_static_id => p_conta.credencial,
                p_query                => p_query);
        end if;
        if l_resp.erro is not null or l_resp.http_status is null then
            raise_application_error(pkg_honorario.c_err_sem_resposta, 'A Stone não respondeu. Tente de novo em instantes.');
        elsif l_resp.http_status >= 500 then
            raise_application_error(pkg_honorario.c_err_sem_resposta,
                'A Stone está com problema (HTTP ' || l_resp.http_status || '). Tente de novo em instantes.');
        elsif l_resp.http_status = 401 then
            raise_application_error(pkg_honorario.c_err_recusou,
                'A Stone recusou a chave da conta (HTTP 401): confira a chave secreta (sk_test_ no sandbox).');
        elsif l_resp.http_status not between 200 and 299 then
            raise_application_error(pkg_honorario.c_err_recusou,
                'A Stone recusou (' || l_resp.http_status || '): ' || mensagem_erro(l_resp.corpo));
        end if;
        return l_resp;
    end chamar;

    -- Último instante do dia em São Paulo, em UTC, no formato da API.
    function due_at(p_data in date) return varchar2 is
    begin
        return to_char(sys_extract_utc(from_tz(cast(trunc(p_data) + 1 - 1/86400 as timestamp), 'America/Sao_Paulo')),
                       'YYYY-MM-DD"T"HH24:MI:SS"Z"');
    end due_at;

    -- Segundos daqui até o fim do dia p_data em São Paulo (mínimo 1 hora).
    function segundos_ate(p_data in date) return number is
        l_dif interval day(9) to second;
    begin
        l_dif := from_tz(cast(trunc(p_data) + 1 as timestamp), 'America/Sao_Paulo') - systimestamp;
        return greatest(3600, round(extract(day from l_dif) * 86400 + extract(hour from l_dif) * 3600
                                  + extract(minute from l_dif) * 60 + extract(second from l_dif)));
    end segundos_ate;

    function pedido_caminho(p_id in varchar2) return varchar2 is
    begin
        return pkg_rtc_http.c_path_stone_pedidos || '/' || utl_url.escape(p_id, true);
    end pedido_caminho;

    -- Grava, da resposta (Pedido), o que serve para pagar: Pix, linha, link.
    procedure gravar_pagamento(p_cobranca_id in number, p_corpo in clob, p_chamada_id in number) is
        l_qr     varchar2(4000);
        l_qr_url varchar2(1000);
        l_linha  varchar2(60);
        l_boleto varchar2(1000);
        l_link   varchar2(1000);
    begin
        select max(qr)     keep (dense_rank last order by ord),
               max(qr_url) keep (dense_rank last order by ord),
               max(linha)  keep (dense_rank last order by ord),
               max(coalesce(pdf, url)) keep (dense_rank last order by ord)
          into l_qr, l_qr_url, l_linha, l_boleto
          from json_table(p_corpo, '$.charges[*]' columns (
                   ord    for ordinality,
                   qr     varchar2(4000) path '$.last_transaction.qr_code',
                   qr_url varchar2(1000) path '$.last_transaction.qr_code_url',
                   linha  varchar2(60)   path '$.last_transaction.line',
                   pdf    varchar2(1000) path '$.last_transaction.pdf',
                   url    varchar2(1000) path '$.last_transaction.url'));
        select max(payment_url) keep (dense_rank last order by ord)
          into l_link
          from json_table(p_corpo, '$.checkouts[*]' columns (
                   ord         for ordinality,
                   payment_url varchar2(1000) path '$.payment_url'));
        update honorario_cobranca
           set pix_copia_cola  = coalesce(l_qr, pix_copia_cola),
               pix_qrcode_url  = coalesce(l_qr_url, pix_qrcode_url),
               linha_digitavel = coalesce(l_linha, linha_digitavel),
               url_pagamento   = coalesce(l_link, l_boleto, url_pagamento),
               ultima_resposta = p_corpo,
               chamada_id      = coalesce(p_chamada_id, chamada_id)
         where cobranca_id = p_cobranca_id;
    end gravar_pagamento;

    procedure emitir(p_cobranca_id in number) is
        l_cob      honorario_cobranca%rowtype;
        l_cli      cliente%rowtype;
        l_conta    honorario_conta%rowtype;
        l_centavos number;
        l_corpo    json_object_t := json_object_t();
        l_cliente  json_object_t := json_object_t();
        l_item     json_object_t := json_object_t();
        l_pag      json_object_t := json_object_t();
        l_det      json_object_t := json_object_t();
        l_meta     json_object_t := json_object_t();
        l_lista    json_array_t;
        l_resp     pkg_rtc_http.t_resposta;
        l_id       varchar2(100);
        l_status   varchar2(30);
    begin
        select * into l_cob from honorario_cobranca where cobranca_id = p_cobranca_id for update;
        select * into l_cli from cliente where cliente_id = l_cob.cliente_id;
        l_conta := conta(l_cob.conta_id);
        l_centavos := round(l_cob.valor * 100);

        l_cliente.put('name', substr(l_cli.razao_social, 1, 64));
        if l_cli.email is not null then
            l_cliente.put('email', l_cli.email);
        end if;
        l_cliente.put('code', 'C' || l_cli.cliente_id);
        if l_cli.tipo_pessoa = 'F' then
            l_cliente.put('document', l_cli.cpf);
            l_cliente.put('document_type', 'CPF');
            l_cliente.put('type', 'individual');
        else
            l_cliente.put('document', l_cli.cnpj);
            l_cliente.put('document_type', 'CNPJ');
            l_cliente.put('type', 'company');
        end if;

        l_item.put('amount', l_centavos);
        l_item.put('description', substr(l_cob.descricao, 1, 256));
        l_item.put('quantity', 1);
        l_item.put('code', 'HON' || l_cob.cobranca_id);

        if l_cob.forma = 'PIX' then
            l_det.put('expires_in', segundos_ate(l_cob.vencimento));
            l_pag.put('payment_method', 'pix');
            l_pag.put('pix', l_det);
        elsif l_cob.forma = 'BOLETO' then
            l_det.put('due_at', due_at(l_cob.vencimento));
            l_det.put('instructions', substr(l_cob.descricao, 1, 256));
            l_det.put('type', 'DM');
            l_pag.put('payment_method', 'boleto');
            l_pag.put('boleto', l_det);
        else
            -- link (checkout) com Pix, boleto e cartão à vista até o vencimento
            l_det.put('expires_in', round(segundos_ate(l_cob.vencimento) / 60));
            l_det.put('customer_editable', false);
            l_det.put('billing_address_editable', true);
            l_det.put('skip_checkout_success_page', false);
            l_det.put('accepted_payment_methods', json_array_t('["pix","boleto","credit_card"]'));
            l_det.put('pix', json_object_t('{"expires_in":' || segundos_ate(l_cob.vencimento) || '}'));
            l_det.put('boleto', json_object_t('{"due_at":"' || due_at(l_cob.vencimento) || '"}'));
            l_det.put('credit_card', json_object_t('{"installments":[{"number":1,"total":' || l_centavos || '}]}'));
            l_pag.put('payment_method', 'checkout');
            l_pag.put('amount', l_centavos);
            l_pag.put('checkout', l_det);
        end if;
        l_meta.put('ecloud_cobranca_id', to_char(l_cob.cobranca_id));
        l_meta.put('ecloud_escritorio_id', to_char(l_cob.escritorio_id));

        l_corpo.put('code', 'HON-' || l_cob.cobranca_id);
        l_corpo.put('customer', l_cliente);
        l_lista := json_array_t();
        l_lista.append(l_item);
        l_corpo.put('items', l_lista);
        l_lista := json_array_t();
        l_lista.append(l_pag);
        l_corpo.put('payments', l_lista);
        l_corpo.put('closed', true);
        l_corpo.put('metadata', l_meta);

        l_resp := chamar(l_conta, 'POST', pkg_rtc_http.c_path_stone_pedidos, 'stone.honorario.criar',
                         c_ref_cobranca, p_cobranca_id, p_corpo => l_corpo.to_clob,
                         p_idem => l_cob.chave_idempotencia);
        select json_value(l_resp.corpo, '$.id' returning varchar2(100) null on error),
               json_value(l_resp.corpo, '$.status' returning varchar2(30) null on error)
          into l_id, l_status
          from dual;
        if l_id is null then
            raise_application_error(pkg_honorario.c_err_recusou, 'A Stone não devolveu o id do pedido.');
        end if;
        update honorario_cobranca set provedor_cobranca_id = l_id where cobranca_id = p_cobranca_id;
        gravar_pagamento(p_cobranca_id, l_resp.corpo, l_resp.chamada_id);
        if l_status = 'failed' then
            raise_application_error(pkg_honorario.c_err_recusou,
                'A Stone recusou a cobrança (pedido ' || l_id || ' com status failed). Confira os dados do cliente e emita de novo.');
        end if;
    end emitir;

    procedure consultar(p_cobranca_id in number, p_aviso_id in number default null) is
        l_cob      honorario_cobranca%rowtype;
        l_resp     pkg_rtc_http.t_resposta;
        l_pedido   varchar2(30);
        l_status   varchar2(30);
        l_metodo   varchar2(30);
        l_pago_em  varchar2(40);
        l_pago     number;
        l_qtd      number;
        l_sit      varchar2(15);
        l_data     date;
        l_texto    varchar2(200);
    begin
        select * into l_cob from honorario_cobranca where cobranca_id = p_cobranca_id;
        if l_cob.provedor_cobranca_id is null then
            raise_application_error(pkg_honorario.c_err_situacao, 'A cobrança ainda não foi emitida na Stone.');
        end if;
        l_resp := chamar(conta(l_cob.conta_id), 'GET', pedido_caminho(l_cob.provedor_cobranca_id),
                         'stone.honorario.obter', c_ref_cobranca, p_cobranca_id);
        select json_value(l_resp.corpo, '$.status' returning varchar2(30) null on error) into l_pedido from dual;
        select count(*),
               max(status)   keep (dense_rank last order by ord),
               max(metodo)   keep (dense_rank last order by ord),
               max(paid_at)  keep (dense_rank last order by ord),
               max(paid_amt) keep (dense_rank last order by ord)
          into l_qtd, l_status, l_metodo, l_pago_em, l_pago
          from json_table(l_resp.corpo, '$.charges[*]' columns (
                   ord      for ordinality,
                   status   varchar2(30) path '$.status',
                   metodo   varchar2(30) path '$.payment_method',
                   paid_at  varchar2(40) path '$.paid_at',
                   paid_amt number       path '$.paid_amount'));
        -- link (checkout) ainda sem pagamento: o pedido não tem cobrança
        if l_qtd = 0 then
            l_status := l_pedido;
        end if;

        l_sit := case
                     when l_status in ('paid', 'overpaid') then pkg_honorario.c_sit_pago
                     when l_status = 'canceled' then pkg_honorario.c_sit_cancelado
                     when l_status in ('refunded', 'chargedback') then pkg_honorario.c_sit_estornado
                     when l_status = 'failed' and l_cob.situacao not in (pkg_honorario.c_sit_pago, pkg_honorario.c_sit_estornado)
                         then pkg_honorario.c_sit_erro_emissao
                     when l_cob.vencimento < trunc(sysdate) then pkg_honorario.c_sit_vencido
                     else pkg_honorario.c_sit_pendente
                 end;
        -- paid_at vem em UTC; a data do pagamento é a de São Paulo. A conversão
        -- fica em SQL (em expressão PL/SQL dava PLS-00382).
        begin
            select trunc(cast(from_tz(to_timestamp(substr(l_pago_em, 1, 19), 'YYYY-MM-DD"T"HH24:MI:SS'), 'UTC')
                              at time zone 'America/Sao_Paulo' as date))
              into l_data
              from dual
             where l_pago_em is not null;
        exception
            when others then l_data := null;
        end;
        l_texto := 'Stone: pedido ' || nvl(l_pedido, '?') || ', cobrança ' || nvl(l_status, '?');

        gravar_pagamento(p_cobranca_id, l_resp.corpo, l_resp.chamada_id);
        pkg_honorario.aplicar_situacao(
            p_cobranca_id     => p_cobranca_id,
            p_situacao        => l_sit,
            p_tipo_evento     => case when p_aviso_id is not null then 'AVISO' else 'CONSULTA' end,
            p_pago_em         => case when l_sit in (pkg_honorario.c_sit_pago, pkg_honorario.c_sit_estornado) then l_data end,
            p_valor_pago      => case when l_sit in (pkg_honorario.c_sit_pago, pkg_honorario.c_sit_estornado) and l_pago is not null
                                      then l_pago / 100 end,
            p_forma_pagamento => case when l_sit in (pkg_honorario.c_sit_pago, pkg_honorario.c_sit_estornado) then
                                     case l_metodo when 'pix' then 'PIX' when 'boleto' then 'BOLETO'
                                                   when 'credit_card' then 'CARTAO_CREDITO' when 'debit_card' then 'CARTAO_DEBITO'
                                                   else 'OUTRO' end end,
            p_texto           => l_texto,
            p_aviso_id        => p_aviso_id,
            p_chamada_id      => l_resp.chamada_id);
    end consultar;

    procedure cancelar(p_cobranca_id in number) is
        l_cob    honorario_cobranca%rowtype;
        l_conta  honorario_conta%rowtype;
        l_resp   pkg_rtc_http.t_resposta;
        l_pedido clob;
    begin
        select * into l_cob from honorario_cobranca where cobranca_id = p_cobranca_id;
        if l_cob.provedor_cobranca_id is null then
            return;
        end if;
        l_conta := conta(l_cob.conta_id);
        l_resp := chamar(l_conta, 'GET', pedido_caminho(l_cob.provedor_cobranca_id), 'stone.honorario.obter',
                         c_ref_cobranca, p_cobranca_id);
        l_pedido := l_resp.corpo;
        for c in (select id, status
                    from json_table(l_pedido, '$.charges[*]' columns (
                             id     varchar2(100) path '$.id',
                             status varchar2(30)  path '$.status')))
        loop
            if c.status in ('paid', 'overpaid') then
                raise_application_error(pkg_honorario.c_err_situacao,
                    'A Stone já recebeu esta cobrança: atualize a situação em vez de cancelar.');
            end if;
        end loop;
        for c in (select id
                    from json_table(l_pedido, '$.charges[*]' columns (
                             id     varchar2(100) path '$.id',
                             status varchar2(30)  path '$.status'))
                   where status not in ('canceled', 'failed', 'refunded', 'chargedback'))
        loop
            l_resp := chamar(l_conta, 'DELETE', pkg_rtc_http.c_path_stone_cobrancas || '/' || utl_url.escape(c.id, true),
                             'stone.honorario.cancelar', c_ref_cobranca, p_cobranca_id);
        end loop;
    end cancelar;

    procedure testar(p_conta_id in number) is
        l_resp pkg_rtc_http.t_resposta;
    begin
        l_resp := chamar(conta(p_conta_id), 'GET', pkg_rtc_http.c_path_stone_pedidos, 'stone.conta.testar',
                         c_ref_conta, p_conta_id, p_query => 'size=1');
    end testar;

    function cobranca_do_aviso(p_corpo in clob) return varchar2 is
    begin
        return pkg_stone_api.pedido_do_aviso(p_corpo);
    end cobranca_do_aviso;
end pkg_hon_stone;
/

--------------------------------------------------------------------------------
-- PKG_HONORARIO
--------------------------------------------------------------------------------
create or replace package body pkg_honorario
as
    c_job_diario    constant varchar2(30) := 'ECLOUD_HONORARIOS';
    c_job_consulta  constant varchar2(30) := 'ECLOUD_HONORARIOS_CONSULTA';
    c_job_avisos    constant varchar2(30) := 'ECLOUD_HONORARIOS_AVISOS';
    c_max_tentativas constant pls_integer := 8;
    c_perfis_equipe constant varchar2(60) := 'ADMINISTRADOR,CONTADOR,ASSISTENTE';
    c_perfis_cobrar constant varchar2(60) := 'ADMINISTRADOR,CONTADOR';
    c_perfil_admin  constant varchar2(60) := 'ADMINISTRADOR';

    -- simulação dos testes offline
    type t_respostas is table of pkg_rtc_http.t_resposta index by pls_integer;
    g_simular      boolean := false;
    g_respostas    t_respostas;
    g_primeira     pls_integer := 1;
    g_ultima       pls_integer := 0;
    g_requisicoes  clob;

    ----------------------------------------------------------------------------
    -- Utilitários
    ----------------------------------------------------------------------------
    procedure exigir(p_perfis in varchar2) is
    begin
        if nvl(pkg_ecloud_ctx.is_portal, false) then
            raise_application_error(c_err_permissao, 'O portal do cliente não acessa os honorários do escritório.');
        end if;
        if nvl(pkg_ecloud_ctx.is_sistema, false) or nvl(pkg_ecloud_ctx.is_admin_plataforma, false) then
            return;
        end if;
        if not nvl(pkg_ecloud_ctx.tem_perfil(p_perfis), false) then
            raise_application_error(c_err_permissao,
                case p_perfis
                    when c_perfil_admin  then 'Só o administrador do escritório cuida das contas de cobrança.'
                    when c_perfis_cobrar then 'Seu perfil só consulta as cobranças de honorários.'
                    else 'Sem permissão para os honorários do escritório.'
                end);
        end if;
    end exigir;

    -- Mensagem do erro sem o prefixo ORA-nnnnn (para gravar e mostrar).
    function mensagem(p_sqlerrm in varchar2) return varchar2 is
    begin
        return substr(regexp_replace(regexp_substr(p_sqlerrm, '^[^' || chr(10) || ']*'), '^ORA-[0-9]+: '), 1, 1000);
    end mensagem;

    function cobranca(p_cobranca_id in number, p_bloquear in boolean default false) return honorario_cobranca%rowtype is
        l honorario_cobranca%rowtype;
    begin
        if p_bloquear then
            select * into l from honorario_cobranca where cobranca_id = p_cobranca_id for update;
        else
            select * into l from honorario_cobranca where cobranca_id = p_cobranca_id;
        end if;
        return l;
    exception
        when no_data_found then
            raise_application_error(c_err_dados, 'Cobrança ' || p_cobranca_id || ' não encontrada.');
    end cobranca;

    function conta_row(p_conta_id in number) return honorario_conta%rowtype is
        l honorario_conta%rowtype;
    begin
        select * into l from honorario_conta where conta_id = p_conta_id;
        return l;
    exception
        when no_data_found then
            raise_application_error(c_err_dados, 'Conta de cobrança ' || p_conta_id || ' não encontrada.');
    end conta_row;

    procedure evento(
        p_cob      in honorario_cobranca%rowtype,
        p_tipo     in varchar2,
        p_de       in varchar2 default null,
        p_para     in varchar2 default null,
        p_texto    in varchar2 default null,
        p_aviso_id in number   default null,
        p_chamada  in number   default null) is
    begin
        insert into honorario_evento (escritorio_id, cobranca_id, tipo, situacao_de, situacao_para, texto, aviso_id, chamada_id)
        values (p_cob.escritorio_id, p_cob.cobranca_id, p_tipo, p_de, p_para, substr(p_texto, 1, 4000), p_aviso_id, p_chamada);
    end evento;

    procedure garantir_workspace is
        l_ws varchar2(255);
    begin
        if apex_application.g_flow_id is null
           and coalesce(apex_application.get_security_group_id, 0) = 0 then
            l_ws := pkg_rtc_config.valor(pkg_rtc_config.c_apex_workspace, false);
            if l_ws is not null then
                apex_util.set_workspace(p_workspace => l_ws);
            end if;
        end if;
    end garantir_workspace;

    function sha256(p_texto in varchar2) return varchar2 is
    begin
        return upper(rawtohex(dbms_crypto.hash(utl_i18n.string_to_raw(p_texto, 'AL32UTF8'), dbms_crypto.hash_sh256)));
    end sha256;

    function provedor_disponivel(p_meio in varchar2) return boolean is
    begin
        return p_meio in (c_meio_stone, c_meio_asaas);
    end provedor_disponivel;

    procedure exigir_meio(p_meio in varchar2) is
    begin
        if p_meio in ('BTG', 'C6') then
            raise_application_error(c_err_meio,
                'A cobrança pelo ' || p_meio || ' ainda não está disponível no Ecloud (falta a documentação oficial da API).');
        elsif p_meio not in (c_meio_pix_estatico, c_meio_stone, c_meio_asaas) or p_meio is null then
            raise_application_error(c_err_dados, 'Meio de cobrança desconhecido: ' || p_meio || '.');
        end if;
    end exigir_meio;

    -- Copia e cola do Pix estático com a chave atual do escritório.
    function montar_pix(p_cob in honorario_cobranca%rowtype) return varchar2 is
        l_esc escritorio%rowtype;
    begin
        select * into l_esc from escritorio where escritorio_id = p_cob.escritorio_id;
        if l_esc.pix_chave is null then
            raise_application_error(c_err_dados, 'Cadastre a chave Pix no cadastro do escritório para cobrar por Pix.');
        end if;
        return pkg_pix_brcode.copia_e_cola(
                   p_chave     => l_esc.pix_chave,
                   p_recebedor => l_esc.pix_recebedor,
                   p_cidade    => l_esc.pix_cidade,
                   p_valor     => p_cob.valor,
                   p_txid      => coalesce(p_cob.pix_txid, pkg_pix_brcode.txid_cobranca(p_cob.cobranca_id)));
    end montar_pix;

    procedure exigir_pix_escritorio(p_escritorio_id in number) is
        l_chave escritorio.pix_chave%type;
    begin
        select max(pix_chave) into l_chave from escritorio where escritorio_id = p_escritorio_id;
        if l_chave is null then
            raise_application_error(c_err_dados, 'Cadastre a chave Pix no cadastro do escritório para cobrar por Pix.');
        end if;
    end exigir_pix_escritorio;

    -- Insere a cobrança (PIX_ESTATICO já PENDENTE com txid e copia e cola).
    function inserir_cobranca(
        p_escritorio_id in number,
        p_contrato_id   in number,
        p_cliente_id    in number,
        p_competencia   in date,
        p_descricao     in varchar2,
        p_valor         in number,
        p_vencimento    in date,
        p_meio          in varchar2,
        p_conta_id      in number,
        p_forma         in varchar2) return number
    is
        l_id  number;
        l_cob honorario_cobranca%rowtype;
        l_pix honorario_cobranca.pix_copia_cola%type;
    begin
        if p_meio = c_meio_pix_estatico then
            exigir_pix_escritorio(p_escritorio_id);
        end if;
        insert into honorario_cobranca (escritorio_id, contrato_id, cliente_id, competencia, descricao, valor,
                                        vencimento, meio, conta_id, forma, situacao, emitida_em)
        values (p_escritorio_id, p_contrato_id, p_cliente_id, p_competencia, substr(p_descricao, 1, 200), p_valor,
                p_vencimento, p_meio, case when p_meio <> c_meio_pix_estatico then p_conta_id end,
                case when p_meio = c_meio_pix_estatico then 'PIX' else p_forma end,
                case when p_meio = c_meio_pix_estatico then c_sit_pendente else c_sit_a_emitir end,
                case when p_meio = c_meio_pix_estatico then systimestamp end)
        returning cobranca_id into l_id;
        l_cob := cobranca(l_id);
        if p_meio = c_meio_pix_estatico then
            l_cob.pix_txid := pkg_pix_brcode.txid_cobranca(l_id);
            -- função privada não entra em SQL (PLS-00231): calcula antes
            l_pix := montar_pix(l_cob);
            update honorario_cobranca
               set pix_txid = l_cob.pix_txid, pix_copia_cola = l_pix
             where cobranca_id = l_id;
        end if;
        evento(l_cob, 'GERADA', null, l_cob.situacao,
               case when p_contrato_id is not null then 'Competência ' || to_char(p_competencia, 'MM/YYYY')
                    else 'Cobrança avulsa' end);
        return l_id;
    end inserir_cobranca;

    ----------------------------------------------------------------------------
    -- Contas
    ----------------------------------------------------------------------------
    function credencial_static_id(p_conta_id in number) return varchar2 is
    begin
        if p_conta_id is null then
            raise_application_error(c_err_dados, 'Conta de cobrança não informada.');
        end if;
        return 'HON_' || trunc(p_conta_id);
    end credencial_static_id;

    procedure gravar_credencial(p_conta in honorario_conta%rowtype, p_chave in varchar2) is
        l_static varchar2(30) := credencial_static_id(p_conta.conta_id);
        l_servico varchar2(10);
        l_nome   varchar2(30);
        l_valor  varchar2(4000);
    begin
        if p_conta.provedor = c_meio_stone then
            l_servico := pkg_rtc_http.c_servico_stone;
            l_nome    := 'Authorization';
            l_valor   := 'Basic ' || replace(replace(utl_raw.cast_to_varchar2(
                             utl_encode.base64_encode(utl_raw.cast_to_raw(p_chave || ':'))), chr(13)), chr(10));
        else
            l_servico := pkg_hon_asaas.servico(p_conta.ambiente);
            l_nome    := 'access_token';
            l_valor   := p_chave;
        end if;
        if g_simular then
            return;   -- testes offline: não toca no APEX
        end if;
        garantir_workspace;
        begin
            apex_credential.create_credential(
                p_credential_name      => l_static,
                p_credential_static_id => l_static,
                p_authentication_type  => apex_credential.c_type_http_header,
                p_allowed_urls         => apex_t_varchar2(pkg_rtc_config.url_base(l_servico)),
                p_prompt_on_install    => false,
                p_credential_comment   => 'Ecloud: chave da conta ' || p_conta.provedor || ' (' || p_conta.ambiente
                                          || ') do escritório ' || p_conta.escritorio_id || ' para honorários. Gravada por PKG_HONORARIO.');
        exception
            when others then
                null;   -- já existe: só troca o valor abaixo
        end;
        apex_credential.set_persistent_credentials(
            p_credential_static_id => l_static,
            p_client_id            => l_nome,
            p_client_secret        => l_valor);
    end gravar_credencial;

    function salvar_conta(
        p_provedor  in varchar2,
        p_ambiente  in varchar2,
        p_chave     in varchar2 default null,
        p_apelido   in varchar2 default null,
        p_padrao    in boolean  default false) return number
    is
        l_prov   varchar2(10) := upper(trim(p_provedor));
        l_amb    varchar2(10) := upper(trim(nvl(p_ambiente, 'PRODUCAO')));
        l_chave  varchar2(4000) := trim(p_chave);
        l_esc    number := pkg_ecloud_ctx.escritorio_id;
        l_conta  honorario_conta%rowtype;
        l_outras number;
        l_ok     boolean;
    begin
        exigir(c_perfil_admin);
        exigir_meio(l_prov);
        if l_prov = c_meio_pix_estatico then
            raise_application_error(c_err_dados, 'O Pix estático usa a chave Pix do cadastro do escritório, sem conta.');
        end if;
        if l_esc is null then
            raise_application_error(c_err_dados, 'Escolha o escritório antes de cadastrar a conta.');
        end if;
        if l_amb not in ('SANDBOX', 'PRODUCAO') then
            raise_application_error(c_err_dados, 'Ambiente inválido: use SANDBOX ou PRODUCAO.');
        end if;
        if l_chave is not null then
            if length(l_chave) > 500 or regexp_like(l_chave, '[[:space:]]') then
                raise_application_error(c_err_dados, 'Chave da API inválida (vazia, com espaços ou longa demais).');
            end if;
            -- Stone: sk_test_ no sandbox, sk_ (sem test) em produção
            if l_prov = c_meio_stone and not (
                   (l_amb = 'SANDBOX'  and l_chave like 'sk\_test\_%' escape '\')
                or (l_amb = 'PRODUCAO' and l_chave like 'sk\_%' escape '\' and l_chave not like 'sk\_test\_%' escape '\')) then
                raise_application_error(c_err_dados,
                    'Chave da Stone não confere com o ambiente: use a chave secreta sk_test_ no sandbox e sk_ em produção.');
            end if;
            -- Asaas: $aact_prod_ é de produção e $aact_hmlg_ de sandbox
            if l_prov = c_meio_asaas and (
                   (l_amb = 'SANDBOX'  and l_chave like '$aact\_prod\_%' escape '\')
                or (l_amb = 'PRODUCAO' and l_chave like '$aact\_hmlg\_%' escape '\')) then
                raise_application_error(c_err_dados,
                    'Chave do Asaas não confere com o ambiente: $aact_hmlg_ é do sandbox e $aact_prod_ de produção.');
            end if;
        end if;

        begin
            select * into l_conta
              from honorario_conta
             where escritorio_id = l_esc and provedor = l_prov and ambiente = l_amb
               for update;
        exception
            when no_data_found then
                if l_chave is null then
                    raise_application_error(c_err_dados, 'Informe a chave da API para cadastrar a conta.');
                end if;
                select count(*) into l_outras from honorario_conta where escritorio_id = l_esc and padrao = 'S';
                insert into honorario_conta (escritorio_id, provedor, ambiente, apelido, padrao,
                                             aviso_situacao)
                values (l_esc, l_prov, l_amb, substr(trim(p_apelido), 1, 60),
                        case when l_outras = 0 then 'S' else 'N' end,
                        'PENDENTE')
                returning conta_id into l_conta.conta_id;
                select * into l_conta from honorario_conta where conta_id = l_conta.conta_id for update;
        end;

        if p_apelido is not null then
            update honorario_conta set apelido = substr(trim(p_apelido), 1, 60) where conta_id = l_conta.conta_id;
        end if;
        if p_padrao then
            update honorario_conta set padrao = 'N' where escritorio_id = l_esc and padrao = 'S' and conta_id <> l_conta.conta_id;
            update honorario_conta set padrao = 'S' where conta_id = l_conta.conta_id;
        end if;

        if l_chave is not null then
            gravar_credencial(l_conta, l_chave);
            update honorario_conta
               set credencial       = credencial_static_id(conta_id),
                   chave_final      = substr(l_chave, -4),
                   situacao         = 'ATIVA',
                   ultimo_teste_em  = null,
                   ultimo_teste_ok  = null,
                   ultimo_teste_msg = null
             where conta_id = l_conta.conta_id;
            if l_prov = c_meio_asaas then
                l_ok := pkg_hon_asaas.configurar_aviso(l_conta.conta_id);
            else
                update honorario_conta
                   set aviso_situacao = 'MANUAL',
                       aviso_mensagem = 'Cadastre no painel da Stone o webhook com a URL desta conta (eventos de pedido e cobrança).',
                       aviso_em       = systimestamp
                 where conta_id = l_conta.conta_id;
            end if;
        end if;
        return l_conta.conta_id;
    end salvar_conta;

    function testar_conta(p_conta_id in number) return boolean is
        l_conta honorario_conta%rowtype;
        l_msg   varchar2(1000);
    begin
        exigir(c_perfil_admin);
        l_conta := conta_row(p_conta_id);
        begin
            if l_conta.provedor = c_meio_asaas then
                pkg_hon_asaas.testar(p_conta_id);
            elsif l_conta.provedor = c_meio_stone then
                pkg_hon_stone.testar(p_conta_id);
            else
                exigir_meio(l_conta.provedor);
            end if;
        exception
            when others then
                if sqlcode not in (c_err_recusou, c_err_sem_resposta, c_err_meio, c_err_conta_meio) then
                    raise;
                end if;
                l_msg := mensagem(sqlerrm);
        end;
        update honorario_conta
           set ultimo_teste_em  = systimestamp,
               ultimo_teste_ok  = case when l_msg is null then 'S' else 'N' end,
               ultimo_teste_msg = coalesce(l_msg, 'Conexão conferida.'),
               situacao         = case when situacao = 'INATIVA' then situacao
                                       when l_msg is null then 'ATIVA' else 'ERRO' end
         where conta_id = p_conta_id;
        return l_msg is null;
    end testar_conta;

    procedure inativar_conta(p_conta_id in number) is
        l_conta honorario_conta%rowtype;
    begin
        exigir(c_perfil_admin);
        l_conta := conta_row(p_conta_id);
        update honorario_conta set situacao = 'INATIVA', padrao = 'N' where conta_id = l_conta.conta_id;
    end inativar_conta;

    procedure apagar_credencial(p_conta_id in number) is
        l_conta honorario_conta%rowtype;
    begin
        exigir(c_perfil_admin);
        l_conta := conta_row(p_conta_id);
        if l_conta.situacao <> 'INATIVA' then
            raise_application_error(c_err_situacao, 'Inative a conta antes de apagar a chave.');
        end if;
        if l_conta.credencial is not null and not g_simular then
            garantir_workspace;
            -- apaga a Web Credential inteira (o APEX não tem "limpar só o segredo");
            -- salvar a conta de novo com chave recria a credencial
            apex_credential.drop_credential(p_credential_static_id => l_conta.credencial);
        end if;
        update honorario_conta
           set credencial = null, chave_final = null, aviso_segredo_hash = null, aviso_situacao = 'PENDENTE'
         where conta_id = p_conta_id;
    end apagar_credencial;

    function url_aviso(p_conta_id in number) return varchar2 is
        l_base  varchar2(1000) := pkg_rtc_config.valor(pkg_rtc_config.c_honorario_aviso_base_url, false);
        l_conta honorario_conta%rowtype;
    begin
        if l_base is null then
            return null;
        end if;
        l_conta := conta_row(p_conta_id);
        return rtrim(l_base, '/') || '/honorarios/aviso/' || lower(l_conta.provedor) || '/' || l_conta.aviso_token;
    end url_aviso;

    function contas_html return clob is
        l_html clob;
        l_qtd  pls_integer := 0;
        function e(p in varchar2) return varchar2 is begin return apex_escape.html(p); end;
    begin
        l_html := '<ul class="ecl-honorario-contas">';
        for c in (select conta_id, provedor, ambiente, apelido, chave_final, situacao, padrao, aviso_situacao,
                         aviso_mensagem, ultimo_teste_ok, ultimo_teste_msg,
                         to_char(cast(ultimo_teste_em as date), 'DD/MM/YYYY HH24:MI') teste_em
                    from honorario_conta
                   order by case situacao when 'INATIVA' then 1 else 0 end, provedor, ambiente)
        loop
            l_qtd := l_qtd + 1;
            l_html := l_html || '<li class="ecl-honorario-conta ecl-honorario-conta--' || lower(c.situacao) || '">'
                || '<strong>' || e(case c.provedor when 'STONE' then 'Stone' when 'ASAAS' then 'Asaas' else c.provedor end)
                || case when c.ambiente = 'SANDBOX' then ' (sandbox)' end || '</strong>'
                || case when c.apelido is not null then ' · ' || e(c.apelido) end
                || case when c.padrao = 'S' then ' · <span class="ecl-honorario-padrao">padrão</span>' end
                || '<br>Chave: ' || case when c.chave_final is not null then '•••• ' || e(c.chave_final) else 'não cadastrada' end
                || '<br>Situação: ' || e(case c.situacao when 'ATIVA' then 'ativa' when 'ERRO' then 'com erro' else 'inativa' end)
                || case when c.teste_em is not null then
                        '<br>Último teste: ' || e(c.teste_em) || ' · '
                        || e(case when c.ultimo_teste_ok = 'S' then 'ok' else c.ultimo_teste_msg end) end
                || '<br>Aviso de pagamento: ' || e(case c.aviso_situacao when 'ATIVO' then 'ligado'
                                                   when 'MANUAL' then 'cadastrar no painel'
                                                   when 'ERRO' then 'com erro' else 'pendente' end)
                || case when c.aviso_mensagem is not null then ' (' || e(c.aviso_mensagem) || ')' end
                || case when c.aviso_situacao in ('MANUAL', 'ERRO', 'PENDENTE') and url_aviso(c.conta_id) is not null then
                        '<br>URL do aviso: <code>' || e(url_aviso(c.conta_id)) || '</code>' end
                || '</li>';
        end loop;
        if l_qtd = 0 then
            l_html := l_html || '<li class="ecl-honorario-conta">Nenhuma conta de cobrança cadastrada.</li>';
        end if;
        return l_html || '</ul>';
    end contas_html;

    ----------------------------------------------------------------------------
    -- Geração e emissão
    ----------------------------------------------------------------------------
    function vencimento(p_contrato_id in number, p_competencia in date) return date is
        l_dia number;
    begin
        select dia_vencimento into l_dia from honorario_contrato where contrato_id = p_contrato_id;
        return trunc(p_competencia, 'MM') + l_dia - 1;
    exception
        when no_data_found then
            raise_application_error(c_err_dados, 'Contrato ' || p_contrato_id || ' não encontrado.');
    end vencimento;

    function gerar(p_contrato_id in number, p_competencia in date) return number is
        l_ctr  honorario_contrato%rowtype;
        l_comp date := trunc(p_competencia, 'MM');
        l_id   number;
    begin
        exigir(c_perfis_cobrar);
        if l_comp is null then
            raise_application_error(c_err_dados, 'Informe a competência.');
        end if;
        begin
            select * into l_ctr from honorario_contrato where contrato_id = p_contrato_id for update;
        exception
            when no_data_found then
                raise_application_error(c_err_dados, 'Contrato ' || p_contrato_id || ' não encontrado.');
        end;
        select max(cobranca_id) into l_id
          from honorario_cobranca
         where contrato_id = p_contrato_id and competencia = l_comp and situacao <> c_sit_cancelado;
        if l_id is not null then
            return l_id;
        end if;
        if l_ctr.situacao <> 'ATIVO' then
            raise_application_error(c_err_situacao, 'O contrato está ' || lower(l_ctr.situacao) || ': não gera cobrança.');
        end if;
        if l_comp < l_ctr.competencia_inicio or l_comp > nvl(l_ctr.competencia_fim, l_comp) then
            raise_application_error(c_err_dados, 'A competência ' || to_char(l_comp, 'MM/YYYY') || ' está fora do contrato.');
        end if;
        exigir_meio(l_ctr.meio);
        begin
            l_id := inserir_cobranca(l_ctr.escritorio_id, l_ctr.contrato_id, l_ctr.cliente_id, l_comp,
                                     l_ctr.descricao || ' - ' || to_char(l_comp, 'MM/YYYY'), l_ctr.valor,
                                     l_comp + l_ctr.dia_vencimento - 1, l_ctr.meio, l_ctr.conta_id, l_ctr.forma);
        exception
            when dup_val_on_index then
                select max(cobranca_id) into l_id
                  from honorario_cobranca
                 where contrato_id = p_contrato_id and competencia = l_comp and situacao <> c_sit_cancelado;
        end;
        return l_id;
    end gerar;

    procedure emitir(p_cobranca_id in number) is
        l_cob   honorario_cobranca%rowtype;
        l_conta honorario_conta%rowtype;
        l_msg   varchar2(1000);
        l_de    varchar2(15);
        l_pix   honorario_cobranca.pix_copia_cola%type;
    begin
        exigir(c_perfis_cobrar);
        l_cob := cobranca(p_cobranca_id, true);
        l_de := l_cob.situacao;

        if l_cob.meio = c_meio_pix_estatico then
            if l_cob.situacao not in (c_sit_pendente, c_sit_vencido) then
                raise_application_error(c_err_situacao, 'Só a cobrança Pix em aberto tem o copia e cola refeito.');
            end if;
            l_pix := montar_pix(l_cob);   -- função privada não entra em SQL (PLS-00231)
            update honorario_cobranca set pix_copia_cola = l_pix where cobranca_id = p_cobranca_id;
            return;
        end if;

        exigir_meio(l_cob.meio);
        if l_cob.situacao not in (c_sit_a_emitir, c_sit_erro_emissao) then
            raise_application_error(c_err_situacao, 'A cobrança já foi emitida (' || situacao_label(l_cob.situacao) || ').');
        end if;
        l_conta := conta_row(l_cob.conta_id);
        if l_conta.situacao = 'INATIVA' or l_conta.credencial is null then
            raise_application_error(c_err_meio,
                'A conta ' || initcap(l_conta.provedor) || ' desta cobrança está inativa ou sem chave: reative a conta ou troque o meio.');
        end if;

        -- reemissão depois de recusa: pedido novo (a Stone devolveria o
        -- mesmo pedido recusado para a mesma chave de idempotência)
        if l_cob.situacao = c_sit_erro_emissao and l_cob.provedor_cobranca_id is not null then
            update honorario_cobranca
               set provedor_cobranca_id = null, chave_idempotencia = lower(rawtohex(sys_guid())),
                   pix_copia_cola = null, pix_qrcode_url = null, pix_qrcode_base64 = null,
                   linha_digitavel = null, url_pagamento = null
             where cobranca_id = p_cobranca_id;
        end if;

        if l_cob.vencimento < trunc(sysdate) then
            l_msg := 'O vencimento (' || to_char(l_cob.vencimento, 'DD/MM/YYYY')
                  || ') já passou: ajuste o vencimento e emita de novo.';
        else
            begin
                if l_cob.meio = c_meio_asaas then
                    pkg_hon_asaas.emitir(p_cobranca_id);
                else
                    pkg_hon_stone.emitir(p_cobranca_id);
                end if;
            exception
                when others then
                    if sqlcode not in (c_err_recusou, c_err_sem_resposta, c_err_dados) then
                        raise;
                    end if;
                    l_msg := mensagem(sqlerrm);
                    if sqlcode = c_err_sem_resposta and l_cob.meio = c_meio_asaas then
                        l_msg := substr(l_msg || ' Antes de emitir de novo, confira no painel do Asaas se a cobrança foi criada.', 1, 1000);
                    end if;
            end;
        end if;

        l_cob := cobranca(p_cobranca_id);
        if l_msg is null then
            update honorario_cobranca
               set situacao = c_sit_pendente, emitida_em = systimestamp, mensagem_erro = null
             where cobranca_id = p_cobranca_id;
            evento(l_cob, 'EMITIDA', l_de, c_sit_pendente,
                   initcap(l_cob.meio) || ': ' || l_cob.provedor_cobranca_id, null, l_cob.chamada_id);
        else
            update honorario_cobranca
               set situacao = c_sit_erro_emissao, mensagem_erro = l_msg
             where cobranca_id = p_cobranca_id;
            evento(l_cob, 'ERRO_EMISSAO', l_de, c_sit_erro_emissao, l_msg, null, l_cob.chamada_id);
        end if;
    end emitir;

    function gerar_competencia(p_competencia in date, p_emitir in boolean default true) return number is
        l_comp  date := trunc(p_competencia, 'MM');
        l_qtd   number := 0;
        l_id    number;
        l_existe number;
        l_ctx   pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_sis   boolean := nvl(pkg_ecloud_ctx.is_sistema, false);
    begin
        exigir(c_perfis_cobrar);
        if l_comp is null then
            raise_application_error(c_err_dados, 'Informe a competência.');
        end if;
        for r in (select contrato_id, escritorio_id
                    from honorario_contrato
                   where situacao = 'ATIVO'
                     and competencia_inicio <= l_comp
                     and nvl(competencia_fim, l_comp) >= l_comp
                     and meio in (c_meio_pix_estatico, c_meio_stone, c_meio_asaas)
                   order by escritorio_id, contrato_id)
        loop
            if l_sis then
                pkg_ecloud_ctx.definir_contexto_sistema(r.escritorio_id);
            end if;
            begin
                select count(*) into l_existe
                  from honorario_cobranca
                 where contrato_id = r.contrato_id and competencia = l_comp and situacao <> c_sit_cancelado;
                l_id := gerar(r.contrato_id, l_comp);
                if l_existe = 0 then
                    l_qtd := l_qtd + 1;
                end if;
                commit;
                if p_emitir and cobranca(l_id).situacao = c_sit_a_emitir
                   and conta_row(cobranca(l_id).conta_id).situacao <> 'INATIVA' then
                    emitir(l_id);
                    commit;
                end if;
            exception
                when others then
                    rollback;   -- segue para o próximo contrato
            end;
        end loop;
        if l_sis then
            pkg_ecloud_ctx.restaurar(l_ctx);
        end if;
        return l_qtd;
    exception
        when others then
            if l_sis then
                pkg_ecloud_ctx.restaurar(l_ctx);
            end if;
            raise;
    end gerar_competencia;

    function gerar_avulsa(
        p_cliente_id  in number,
        p_descricao   in varchar2,
        p_valor       in number,
        p_vencimento  in date,
        p_meio        in varchar2,
        p_forma       in varchar2 default 'PIX',
        p_conta_id    in number   default null) return number
    is
        l_meio   varchar2(15) := upper(trim(p_meio));
        l_forma  varchar2(10) := upper(trim(nvl(p_forma, 'PIX')));
        l_conta  number := p_conta_id;
        l_esc    number;
    begin
        exigir(c_perfis_cobrar);
        exigir_meio(l_meio);
        begin
            select escritorio_id into l_esc from cliente where cliente_id = p_cliente_id;
        exception
            when no_data_found then
                raise_application_error(c_err_dados, 'Cliente ' || p_cliente_id || ' não encontrado.');
        end;
        if trim(p_descricao) is null then
            raise_application_error(c_err_dados, 'Informe a descrição da cobrança.');
        end if;
        if p_valor is null or p_valor <= 0 then
            raise_application_error(c_err_dados, 'O valor precisa ser maior que zero.');
        end if;
        if p_vencimento is null or trunc(p_vencimento) < trunc(sysdate) then
            raise_application_error(c_err_dados, 'O vencimento não pode estar no passado.');
        end if;
        if l_forma not in ('PIX', 'BOLETO', 'LINK') then
            raise_application_error(c_err_dados, 'Forma de cobrança inválida: use PIX, BOLETO ou LINK.');
        end if;
        if l_meio <> c_meio_pix_estatico and l_conta is null then
            -- a conta ativa do provedor (a padrão primeiro, produção antes do sandbox)
            select max(conta_id) keep (dense_rank first order by case padrao when 'S' then 0 else 1 end,
                                                                 case ambiente when 'PRODUCAO' then 0 else 1 end)
              into l_conta
              from honorario_conta
             where escritorio_id = l_esc and provedor = l_meio and situacao <> 'INATIVA' and credencial is not null;
            if l_conta is null then
                raise_application_error(c_err_meio, 'Cadastre a conta ' || initcap(l_meio) || ' do escritório antes de cobrar por ela.');
            end if;
        end if;
        return inserir_cobranca(l_esc, null, p_cliente_id, null, trim(p_descricao), round(p_valor, 2),
                                trunc(p_vencimento), l_meio, l_conta, l_forma);
    end gerar_avulsa;

    procedure atualizar(p_cobranca_id in number, p_aviso_id in number default null) is
        l_cob honorario_cobranca%rowtype;
    begin
        exigir(c_perfis_equipe);
        l_cob := cobranca(p_cobranca_id);
        if l_cob.meio = c_meio_pix_estatico then
            -- sem API: só a regra do vencimento
            if l_cob.situacao = c_sit_pendente and l_cob.vencimento < trunc(sysdate) then
                aplicar_situacao(p_cobranca_id, c_sit_vencido, 'SITUACAO', p_texto => 'Vencimento passou sem baixa.');
            end if;
            return;
        end if;
        exigir_meio(l_cob.meio);
        if l_cob.provedor_cobranca_id is null then
            raise_application_error(c_err_situacao, 'A cobrança ainda não foi emitida no provedor.');
        end if;
        if l_cob.meio = c_meio_asaas then
            pkg_hon_asaas.consultar(p_cobranca_id, p_aviso_id);
        else
            pkg_hon_stone.consultar(p_cobranca_id, p_aviso_id);
        end if;
    end atualizar;

    procedure cancelar(p_cobranca_id in number, p_motivo in varchar2) is
        l_cob honorario_cobranca%rowtype;
    begin
        exigir(c_perfis_cobrar);
        if trim(p_motivo) is null then
            raise_application_error(c_err_dados, 'Informe o motivo do cancelamento.');
        end if;
        l_cob := cobranca(p_cobranca_id, true);
        if l_cob.situacao in (c_sit_pago, c_sit_estornado) then
            raise_application_error(c_err_situacao, 'Cobrança paga não é cancelada (desfaça a baixa ou estorne no provedor).');
        elsif l_cob.situacao = c_sit_cancelado then
            raise_application_error(c_err_situacao, 'A cobrança já está cancelada.');
        end if;
        if l_cob.provedor_cobranca_id is not null and l_cob.situacao <> c_sit_erro_emissao then
            if l_cob.meio = c_meio_asaas then
                pkg_hon_asaas.cancelar(p_cobranca_id);
            elsif l_cob.meio = c_meio_stone then
                pkg_hon_stone.cancelar(p_cobranca_id);
            end if;
        end if;
        update honorario_cobranca
           set situacao = c_sit_cancelado, cancelada_em = systimestamp,
               motivo_cancelamento = substr(trim(p_motivo), 1, 1000)
         where cobranca_id = p_cobranca_id;
        evento(l_cob, 'CANCELADA', l_cob.situacao, c_sit_cancelado, trim(p_motivo));
    end cancelar;

    procedure dar_baixa(
        p_cobranca_id  in number,
        p_pago_em      in date,
        p_valor_pago   in number,
        p_forma        in varchar2 default 'PIX',
        p_observacao   in varchar2 default null)
    is
        l_cob   honorario_cobranca%rowtype;
        l_forma varchar2(15) := upper(trim(nvl(p_forma, 'PIX')));
    begin
        exigir(c_perfis_cobrar);
        l_cob := cobranca(p_cobranca_id, true);
        if l_cob.situacao in (c_sit_pago, c_sit_estornado, c_sit_cancelado) then
            raise_application_error(c_err_situacao, 'A cobrança está ' || lower(situacao_label(l_cob.situacao)) || ': não cabe baixa.');
        end if;
        if p_pago_em is null or trunc(p_pago_em) > trunc(sysdate) then
            raise_application_error(c_err_dados, 'Informe a data do pagamento (não pode ser futura).');
        end if;
        if p_valor_pago is null or p_valor_pago <= 0 then
            raise_application_error(c_err_dados, 'Informe o valor recebido.');
        end if;
        if l_forma not in ('PIX', 'BOLETO', 'CARTAO_CREDITO', 'CARTAO_DEBITO', 'DINHEIRO', 'TRANSFERENCIA', 'OUTRO') then
            raise_application_error(c_err_dados, 'Forma de pagamento inválida.');
        end if;
        update honorario_cobranca
           set situacao = c_sit_pago, pago_em = trunc(p_pago_em), valor_pago = round(p_valor_pago, 2),
               taxa = null, valor_liquido = round(p_valor_pago, 2), forma_pagamento = l_forma,
               baixa_manual = 'S', baixa_por = coalesce(pkg_ecloud_ctx.username, user),
               baixa_observacao = substr(trim(p_observacao), 1, 1000), mensagem_erro = null
         where cobranca_id = p_cobranca_id;
        evento(l_cob, 'BAIXA_MANUAL', l_cob.situacao, c_sit_pago,
               'R$ ' || to_char(p_valor_pago, 'FM999G999G990D00', 'NLS_NUMERIC_CHARACTERS='',.''')
               || ' em ' || to_char(p_pago_em, 'DD/MM/YYYY') || ' (' || l_forma || ')'
               || case when trim(p_observacao) is not null then ': ' || trim(p_observacao) end);
    end dar_baixa;

    procedure desfazer_baixa(p_cobranca_id in number, p_motivo in varchar2) is
        l_cob  honorario_cobranca%rowtype;
        l_nova varchar2(15);
    begin
        exigir(c_perfis_cobrar);
        if trim(p_motivo) is null then
            raise_application_error(c_err_dados, 'Informe o motivo.');
        end if;
        l_cob := cobranca(p_cobranca_id, true);
        if l_cob.situacao <> c_sit_pago or l_cob.baixa_manual <> 'S' then
            raise_application_error(c_err_situacao, 'Só a baixa manual pode ser desfeita.');
        end if;
        l_nova := case
                      when l_cob.meio <> c_meio_pix_estatico and l_cob.provedor_cobranca_id is null then c_sit_a_emitir
                      when l_cob.vencimento < trunc(sysdate) then c_sit_vencido
                      else c_sit_pendente
                  end;
        update honorario_cobranca
           set situacao = l_nova, pago_em = null, valor_pago = null, taxa = null, valor_liquido = null,
               forma_pagamento = null, baixa_manual = 'N', baixa_por = null, baixa_observacao = null
         where cobranca_id = p_cobranca_id;
        evento(l_cob, 'BAIXA_DESFEITA', c_sit_pago, l_nova, trim(p_motivo));
    end desfazer_baixa;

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
        p_chamada_id      in number   default null)
    is
        l_cob    honorario_cobranca%rowtype;
        l_nova   varchar2(15) := p_situacao;
        l_pago   varchar2(1);
        l_valor  number;
        l_data   date;
        l_mudou  boolean;
        l_texto  varchar2(4000) := p_texto;
    begin
        exigir(c_perfis_equipe);
        l_cob := cobranca(p_cobranca_id, true);
        if l_nova not in (c_sit_a_emitir, c_sit_pendente, c_sit_pago, c_sit_vencido, c_sit_cancelado,
                          c_sit_estornado, c_sit_erro_emissao) or l_nova is null then
            raise_application_error(c_err_dados, 'Situação desconhecida: ' || p_situacao || '.');
        end if;
        -- a baixa manual vale mais que o provedor
        if l_cob.baixa_manual = 'S' and l_cob.situacao = c_sit_pago and l_nova <> c_sit_pago then
            l_texto := substr(nvl(l_texto, '') || ' (baixa manual mantida; o provedor informa '
                              || situacao_label(l_nova) || ')', 1, 4000);
            l_nova := c_sit_pago;
        end if;

        l_pago := case when l_nova in (c_sit_pago, c_sit_estornado) then 'S' else 'N' end;
        if l_pago = 'S' and l_cob.baixa_manual = 'N' then
            l_data  := coalesce(p_pago_em, l_cob.pago_em, trunc(sysdate));
            l_valor := coalesce(p_valor_pago, l_cob.valor_pago, l_cob.valor);
        elsif l_pago = 'S' then
            l_data  := l_cob.pago_em;
            l_valor := l_cob.valor_pago;
        end if;

        l_mudou := l_nova <> l_cob.situacao
                or (l_pago = 'S' and l_cob.baixa_manual = 'N'
                    and (nvl(l_cob.pago_em, date '1900-01-01') <> l_data or nvl(l_cob.valor_pago, -1) <> l_valor));

        update honorario_cobranca
           set situacao        = l_nova,
               consultada_em   = systimestamp,
               pago_em         = case when l_pago = 'S' then l_data end,
               valor_pago      = case when l_pago = 'S' then l_valor end,
               taxa            = case when l_pago = 'N' then null
                                      when baixa_manual = 'S' then taxa
                                      else coalesce(p_taxa, taxa) end,
               valor_liquido   = case when l_pago = 'N' then null
                                      when baixa_manual = 'S' then valor_liquido
                                      else l_valor - nvl(coalesce(p_taxa, taxa), 0) end,
               forma_pagamento = case when l_pago = 'N' then null
                                      when baixa_manual = 'S' then forma_pagamento
                                      else coalesce(p_forma_pagamento, forma_pagamento) end,
               cancelada_em    = case when l_nova = c_sit_cancelado then coalesce(cancelada_em, systimestamp) end,
               motivo_cancelamento = case when l_nova = c_sit_cancelado
                                          then coalesce(motivo_cancelamento, 'Cancelada no provedor.') end,
               mensagem_erro   = case when l_nova = c_sit_erro_emissao then coalesce(mensagem_erro, substr(l_texto, 1, 1000)) end
         where cobranca_id = p_cobranca_id;

        if l_mudou then
            evento(l_cob, p_tipo_evento, l_cob.situacao, l_nova, l_texto, p_aviso_id, p_chamada_id);
        end if;
    end aplicar_situacao;

    function pix_copia_cola(p_cobranca_id in number) return varchar2 is
        l_cob honorario_cobranca%rowtype;
    begin
        l_cob := cobranca(p_cobranca_id);
        if l_cob.meio = c_meio_pix_estatico then
            return montar_pix(l_cob);
        end if;
        return l_cob.pix_copia_cola;
    end pix_copia_cola;

    function situacao_label(p_situacao in varchar2) return varchar2 deterministic is
    begin
        return case p_situacao
                   when c_sit_a_emitir     then 'A emitir'
                   when c_sit_pendente     then 'Em aberto'
                   when c_sit_pago         then 'Pago'
                   when c_sit_vencido      then 'Vencido'
                   when c_sit_cancelado    then 'Cancelado'
                   when c_sit_estornado    then 'Estornado'
                   when c_sit_erro_emissao then 'Erro na emissão'
                   else p_situacao
               end;
    end situacao_label;

    ----------------------------------------------------------------------------
    -- Webhooks e jobs
    ----------------------------------------------------------------------------
    function receber_aviso(
        p_provedor      in varchar2,
        p_token         in varchar2,
        p_corpo         in clob,
        p_token_header  in varchar2 default null) return number
    is
        l_ctx    pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_prov   varchar2(10) := upper(trim(p_provedor));
        l_conta  honorario_conta%rowtype;
        l_json   number;
        l_evento varchar2(100);
        l_ref    varchar2(100);
        l_cob    number;
        l_id     number;
    begin
        pkg_ecloud_ctx.definir_contexto_sistema;
        if l_prov not in (c_meio_stone, c_meio_asaas) or l_prov is null then
            pkg_ecloud_ctx.restaurar(l_ctx);
            return null;
        end if;
        select count(*) into l_json from dual where p_corpo is json;
        if p_corpo is null or l_json = 0 then
            raise_application_error(c_err_dados, 'Aviso com corpo que não é JSON.');
        end if;
        select substr(coalesce(json_value(p_corpo, '$.event' returning varchar2(200) null on error),
                               json_value(p_corpo, '$.type' returning varchar2(200) null on error)), 1, 100)
          into l_evento
          from dual;
        l_ref := substr(case l_prov when c_meio_asaas then pkg_hon_asaas.cobranca_do_aviso(p_corpo)
                                    else pkg_hon_stone.cobranca_do_aviso(p_corpo) end, 1, 100);

        begin
            select * into l_conta
              from honorario_conta
             where provedor = l_prov and aviso_token = lower(trim(p_token));
        exception
            when no_data_found then
                insert into honorario_aviso (provedor, evento, referencia, corpo, situacao, mensagem, processado_em)
                values (l_prov, l_evento, l_ref, p_corpo, 'IGNORADO', 'Rota desconhecida (token da URL não é de nenhuma conta).', systimestamp);
                commit;
                pkg_ecloud_ctx.restaurar(l_ctx);
                return null;
        end;

        if l_prov = c_meio_asaas and (l_conta.aviso_segredo_hash is null or p_token_header is null
                                      or sha256(p_token_header) <> l_conta.aviso_segredo_hash) then
            raise_application_error(c_err_aviso, 'Aviso do Asaas com token (asaas-access-token) que não confere.');
        end if;

        select max(cobranca_id) into l_cob
          from honorario_cobranca
         where meio = l_prov and provedor_cobranca_id = l_ref and escritorio_id = l_conta.escritorio_id;

        insert into honorario_aviso (escritorio_id, conta_id, provedor, evento, referencia, cobranca_id, corpo,
                                     situacao, mensagem, processado_em)
        values (l_conta.escritorio_id, l_conta.conta_id, l_prov, l_evento, l_ref, l_cob, p_corpo,
                case when l_cob is null then 'IGNORADO' else 'RECEBIDO' end,
                case when l_cob is null then 'Cobrança desconhecida no Ecloud (criada fora dele ou de outro sistema).' end,
                case when l_cob is null then systimestamp end)
        returning aviso_id into l_id;
        commit;
        pkg_ecloud_ctx.restaurar(l_ctx);
        return l_id;
    exception
        when others then
            rollback;
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end receber_aviso;

    procedure processar_avisos(p_aviso_id in number default null) is
        l_ctx pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_msg varchar2(4000);
        type t_ids is table of number;
        l_avisos t_ids;
        l_escs   t_ids;
        l_cobs   t_ids;
    begin
        if g_simular and p_aviso_id is null then
            raise_application_error(c_err_permissao, 'Com a simulação ligada, informe o aviso do teste.');
        end if;
        pkg_ecloud_ctx.definir_contexto_sistema;
        select aviso_id, escritorio_id, cobranca_id
          bulk collect into l_avisos, l_escs, l_cobs
          from honorario_aviso
         where situacao = 'RECEBIDO'
           and cobranca_id is not null
           and (p_aviso_id is null or aviso_id = p_aviso_id)
         order by aviso_id;
        for i in 1 .. l_avisos.count loop
            pkg_ecloud_ctx.definir_contexto_sistema(l_escs(i));
            l_msg := null;
            begin
                atualizar(l_cobs(i), l_avisos(i));
            exception
                when others then
                    l_msg := mensagem(sqlerrm);
                    rollback;
            end;
            update honorario_aviso
               set tentativas    = tentativas + 1,
                   situacao      = case when l_msg is null then 'PROCESSADO'
                                        when tentativas + 1 >= c_max_tentativas then 'ERRO'
                                        else 'RECEBIDO' end,
                   mensagem      = l_msg,
                   processado_em = case when l_msg is null or tentativas + 1 >= c_max_tentativas then systimestamp end
             where aviso_id = l_avisos(i);
            commit;
        end loop;
        pkg_ecloud_ctx.restaurar(l_ctx);
    exception
        when others then
            rollback;
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end processar_avisos;

    -- Com a simulação ligada, os jobs só rodam para um escritório (o do teste).
    procedure exigir_escritorio_teste(p_escritorio_id in number) is
    begin
        if g_simular and p_escritorio_id is null then
            raise_application_error(c_err_permissao, 'Com a simulação ligada, informe o escritório do teste.');
        end if;
    end exigir_escritorio_teste;

    procedure rotina_diaria(p_hoje in date default trunc(sysdate), p_escritorio_id in number default null) is
        l_ctx    pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_hoje   date := trunc(p_hoje);
        l_dias   number := coalesce(pkg_rtc_config.valor_numero(pkg_rtc_config.c_honorario_gerar_dias, false), 10);
        l_id     number;
        type t_ids is table of number;
        l_ids    t_ids;
        l_escs   t_ids;
    begin
        exigir_escritorio_teste(p_escritorio_id);
        pkg_ecloud_ctx.definir_contexto_sistema;

        -- 1. gera as competências deste mês e do próximo que vencem na janela
        for r in (select c.contrato_id, c.escritorio_id, m.comp
                    from honorario_contrato c
                   cross join (select trunc(l_hoje, 'MM') comp from dual
                               union all
                               select add_months(trunc(l_hoje, 'MM'), 1) from dual) m
                   where c.situacao = 'ATIVO'
                     and (p_escritorio_id is null or c.escritorio_id = p_escritorio_id)
                     and c.meio in (c_meio_pix_estatico, c_meio_stone, c_meio_asaas)
                     and m.comp between c.competencia_inicio and nvl(c.competencia_fim, m.comp)
                     and m.comp + c.dia_vencimento - 1 between l_hoje and l_hoje + nvl(c.gerar_dias_antes, l_dias)
                     and not exists (select 1 from honorario_cobranca b
                                      where b.contrato_id = c.contrato_id and b.competencia = m.comp)
                   order by c.escritorio_id, c.contrato_id, m.comp)
        loop
            pkg_ecloud_ctx.definir_contexto_sistema(r.escritorio_id);
            begin
                l_id := gerar(r.contrato_id, r.comp);
                commit;
            exception
                when others then
                    rollback;   -- ex.: Pix sem chave no escritório; tenta de novo amanhã
            end;
        end loop;

        -- 2. emite as que estão esperando (conta ativa, vencimento na frente)
        pkg_ecloud_ctx.definir_contexto_sistema;
        select b.cobranca_id, b.escritorio_id
          bulk collect into l_ids, l_escs
          from honorario_cobranca b
          join honorario_conta k on k.conta_id = b.conta_id and k.escritorio_id = b.escritorio_id
         where b.situacao = c_sit_a_emitir
           and (p_escritorio_id is null or b.escritorio_id = p_escritorio_id)
           and b.meio in (c_meio_stone, c_meio_asaas)
           and b.vencimento >= l_hoje
           and k.situacao <> 'INATIVA'
           and k.credencial is not null
         order by b.escritorio_id, b.cobranca_id;
        for i in 1 .. l_ids.count loop
            pkg_ecloud_ctx.definir_contexto_sistema(l_escs(i));
            begin
                emitir(l_ids(i));
                commit;
            exception
                when others then
                    rollback;
            end;
        end loop;

        -- 3. Pix estático vencido sem baixa
        pkg_ecloud_ctx.definir_contexto_sistema;
        select cobranca_id, escritorio_id
          bulk collect into l_ids, l_escs
          from honorario_cobranca
         where meio = c_meio_pix_estatico
           and situacao = c_sit_pendente
           and vencimento < l_hoje
           and (p_escritorio_id is null or escritorio_id = p_escritorio_id)
         order by escritorio_id, cobranca_id;
        for i in 1 .. l_ids.count loop
            pkg_ecloud_ctx.definir_contexto_sistema(l_escs(i));
            begin
                aplicar_situacao(l_ids(i), c_sit_vencido, 'SITUACAO', p_texto => 'Vencimento passou sem baixa.');
                commit;
            exception
                when others then
                    rollback;
            end;
        end loop;
        pkg_ecloud_ctx.restaurar(l_ctx);
    exception
        when others then
            rollback;
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end rotina_diaria;

    procedure consultar_pendentes(p_escritorio_id in number default null) is
        l_ctx   pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_horas number := coalesce(pkg_rtc_config.valor_numero(pkg_rtc_config.c_honorario_consulta_horas, false), 6);
        type t_ids is table of number;
        l_ids   t_ids;
        l_escs  t_ids;
    begin
        exigir_escritorio_teste(p_escritorio_id);
        pkg_ecloud_ctx.definir_contexto_sistema;
        select b.cobranca_id, b.escritorio_id
          bulk collect into l_ids, l_escs
          from honorario_cobranca b
          join honorario_conta k on k.conta_id = b.conta_id and k.escritorio_id = b.escritorio_id
         where b.situacao in (c_sit_pendente, c_sit_vencido)
           and (p_escritorio_id is null or b.escritorio_id = p_escritorio_id)
           and b.meio in (c_meio_stone, c_meio_asaas)
           and b.provedor_cobranca_id is not null
           and k.credencial is not null
           and (b.consultada_em is null or b.consultada_em < systimestamp - numtodsinterval(l_horas, 'HOUR'))
         order by b.escritorio_id, b.cobranca_id;
        for i in 1 .. l_ids.count loop
            pkg_ecloud_ctx.definir_contexto_sistema(l_escs(i));
            begin
                atualizar(l_ids(i));
                commit;
            exception
                when others then
                    rollback;   -- segue; a próxima rodada tenta de novo
            end;
        end loop;
        pkg_ecloud_ctx.restaurar(l_ctx);
    exception
        when others then
            rollback;
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end consultar_pendentes;

    procedure remover_jobs is
        e_nao_existe exception;
        pragma exception_init(e_nao_existe, -27475);
    begin
        for j in (select column_value nome
                    from table(sys.odcivarchar2list(c_job_diario, c_job_consulta, c_job_avisos))) loop
            begin
                dbms_scheduler.drop_job(job_name => j.nome, force => true);
            exception
                when e_nao_existe then null;
            end;
        end loop;
    end remover_jobs;

    procedure criar_jobs is
        l_horas number := coalesce(pkg_rtc_config.valor_numero(pkg_rtc_config.c_honorario_consulta_horas, false), 6);
    begin
        remover_jobs;
        dbms_scheduler.create_job(
            job_name        => c_job_diario,
            job_type        => 'PLSQL_BLOCK',
            job_action      => 'begin pkg_honorario.rotina_diaria; end;',
            repeat_interval => 'FREQ=DAILY;BYHOUR=5;BYMINUTE=30',
            enabled         => true,
            comments        => 'Ecloud: gera e emite as cobranças de honorários e marca o Pix estático vencido');
        dbms_scheduler.create_job(
            job_name        => c_job_consulta,
            job_type        => 'PLSQL_BLOCK',
            job_action      => 'begin pkg_honorario.consultar_pendentes; end;',
            repeat_interval => 'FREQ=HOURLY;INTERVAL=' || greatest(1, trunc(l_horas)),
            enabled         => true,
            comments        => 'Ecloud: relê no provedor as cobranças de honorários em aberto (reserva do webhook)');
        dbms_scheduler.create_job(
            job_name        => c_job_avisos,
            job_type        => 'PLSQL_BLOCK',
            job_action      => 'begin pkg_honorario.processar_avisos; end;',
            repeat_interval => 'FREQ=MINUTELY;INTERVAL=2',
            enabled         => true,
            comments        => 'Ecloud: processa os avisos (webhooks) de honorários que ficaram pendentes');
    end criar_jobs;

    ----------------------------------------------------------------------------
    -- Simulação (testes offline)
    ----------------------------------------------------------------------------
    procedure simular_http(p_ligar in boolean default true) is
    begin
        if nvl(p_ligar, false) and not (nvl(pkg_ecloud_ctx.is_sistema, false)
                                         and sys_context('APEX$SESSION', 'APP_SESSION') is null) then
            raise_application_error(c_err_permissao, 'Simulação dos provedores só nos testes, em contexto de sistema.');
        end if;
        g_simular := nvl(p_ligar, false);
        g_respostas.delete;
        g_primeira := 1;
        g_ultima := 0;
        g_requisicoes := null;
    end simular_http;

    function simulando_http return boolean is
    begin
        return g_simular;
    end simulando_http;

    procedure simular_resposta(p_http_status in number, p_corpo in clob default null) is
        l pkg_rtc_http.t_resposta;
    begin
        if not g_simular then
            raise_application_error(c_err_permissao, 'Ligue a simulação antes (SIMULAR_HTTP).');
        end if;
        l.http_status  := p_http_status;
        l.content_type := 'application/json';
        l.corpo        := p_corpo;
        g_ultima := g_ultima + 1;
        g_respostas(g_ultima) := l;
    end simular_resposta;

    function resposta_simulada(
        p_servico      in varchar2,
        p_metodo       in varchar2,
        p_caminho      in varchar2,
        p_query        in varchar2 default null,
        p_corpo        in clob     default null,
        p_idempotencia in varchar2 default null) return pkg_rtc_http.t_resposta
    is
        l     pkg_rtc_http.t_resposta;
        l_req clob;
    begin
        if not g_simular then
            raise_application_error(c_err_permissao, 'Simulação desligada.');
        end if;
        select json_object(
                   'servico'      value p_servico,
                   'metodo'       value upper(p_metodo),
                   'caminho'      value p_caminho,
                   'query'        value p_query,
                   'idempotencia' value p_idempotencia,
                   'corpo'        value p_corpo format json
                   returning clob)
          into l_req
          from dual;
        g_requisicoes := case when g_requisicoes is null then l_req else g_requisicoes || ',' || l_req end;
        if g_primeira > g_ultima then
            l.erro := 'Sem resposta simulada na fila.';
            return l;
        end if;
        l := g_respostas(g_primeira);
        g_respostas.delete(g_primeira);
        g_primeira := g_primeira + 1;
        return l;
    end resposta_simulada;

    function requisicoes_simuladas return clob is
    begin
        return '[' || g_requisicoes || ']';
    end requisicoes_simuladas;
end pkg_honorario;
/
