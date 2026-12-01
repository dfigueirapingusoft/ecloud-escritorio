--------------------------------------------------------------------------------
-- 03h_pacotes_spec_cnpj.sql
-- Spec da consulta automática de CNPJ no cadastro de clientes (BrasilAPI).
-- Chamado por 03_pacotes_spec.sql (depois do 03g). O body entra na fase 2
-- (06h_pacotes_body_cnpj.sql).
-- Tabelas em 01h_tabelas_cnpj.sql; regras em docs/11-consulta-cnpj.md;
-- contrato em docs/contratos/openapi-brasilapi-cnpj.json.
--
-- Toda chamada vai por PKG_RTC_HTTP.get_json (serviço BRASILAPI, sem Web
-- Credential, tempo limite CNPJ_TIMEOUT_SEG) e fica em RTC_CHAMADA_LOG com o
-- escritório de quem consultou e a referência CLIENTE (quando o cliente já
-- existe). A resposta fica no cache CNPJ_CONSULTA, comum a todos os
-- escritórios.
--
-- Idempotente (CREATE OR REPLACE).
--
-- Convenção de erros (RAISE_APPLICATION_ERROR), mensagens em português
-- prontas para a página:
--   -20200 CNPJ inválido (tamanho, caracteres ou dígitos verificadores)
--   -20201 CNPJ não encontrado na base da Receita (404 da BrasilAPI)
--   -20202 a BrasilAPI não respondeu ou está indisponível (503, rede,
--          tempo limite): a pessoa pode digitar os dados à mão
--   -20203 resposta fora do contrato (JSON inválido ou sem razao_social)
--   -20204 sem permissão (portal do cliente, link mágico ou sem escritório)
--------------------------------------------------------------------------------
set define off

create or replace package pkg_ecloud_cnpj
authid definer
as
    c_err_invalido        constant number := -20200;
    c_err_nao_encontrado  constant number := -20201;
    c_err_indisponivel    constant number := -20202;
    c_err_contrato        constant number := -20203;
    c_err_permissao       constant number := -20204;

    -- Origem do resultado devolvido por CONSULTAR.
    c_origem_cache        constant varchar2(10) := 'CACHE';
    c_origem_api          constant varchar2(10) := 'BRASILAPI';

    -- Dados de um CNPJ já no formato das colunas de CLIENTE. Cada campo diz
    -- de qual campo do schema CNPJ (openapi-brasilapi-cnpj.json) vem.
    type t_dados is record (
        cnpj                varchar2(14 char),    -- cnpj (14 posições, sem máscara)
        razao_social        varchar2(150 char),   -- razao_social
        nome_fantasia       varchar2(150 char),   -- nome_fantasia (vazio -> nulo)
        cep                 varchar2(8 char),     -- cep (só dígitos)
        endereco            varchar2(150 char),   -- descricao_tipo_de_logradouro + ' ' + logradouro
        numero              varchar2(6 char),     -- numero ('S/N' quando não há; cortado em 6)
        complemento         varchar2(50 char),    -- complemento (cortado em 50)
        bairro              varchar2(50 char),    -- bairro (cortado em 50)
        uf                  varchar2(2 char),     -- uf (nulo quando 'EX', exterior)
        municipio_ibge      number(9),       -- codigo_municipio_ibge (nulo quando o
                                             --   município não está no cache de UF/municípios)
        municipio_nome      varchar2(150 char),   -- municipio (só para exibir)
        telefone            varchar2(20 char),    -- ddd_telefone_1 (só dígitos)
        email               varchar2(255 char),   -- email (minúsculas)
        cnae_principal      varchar2(7 char),     -- cnae_fiscal (7 dígitos, com zeros à esquerda)
        cnae_descricao      varchar2(300 char),   -- cnae_fiscal_descricao
        situacao_cadastral  varchar2(10 char),    -- descricao_situacao_cadastral
        data_situacao       date,            -- data_situacao_cadastral
        opcao_simples       varchar2(1 char),     -- opcao_pelo_simples: S | N | nulo
        opcao_mei           varchar2(1 char),     -- opcao_pelo_mei: S | N | nulo
        matriz_filial       varchar2(6 char),     -- descricao_identificador_matriz_filial
        regime_sugerido     varchar2(20 char),    -- sugerir_regime(opcao_simples, opcao_mei)
        crt_sugerido        varchar2(1 char),     -- sugerir_crt(opcao_simples, opcao_mei)
        origem              varchar2(10 char),    -- C_ORIGEM_CACHE | C_ORIGEM_API
        consultado_em       timestamp with local time zone,  -- quando a BrasilAPI respondeu
        chamada_id          number           -- RTC_CHAMADA_LOG da resposta usada
    );

    -- CNPJ sem máscara e em maiúsculas (aceita '12.ABC.345/01DE-35').
    -- Devolve nulo se não tiver 14 posições válidas (não confere os dígitos:
    -- isso é PKG_ECLOUD_UTIL.cnpj_valido).
    function normalizar(p_cnpj in varchar2) return varchar2;

    -- Regime do cliente sugerido pela Receita (CLIENTE.REGIME):
    --   MEI = S ou Simples = S -> 'SIMPLES'; Simples = N -> 'REGULAR';
    --   nulo (a Receita não informou) -> nulo (não sugere).
    function sugerir_regime(p_opcao_simples in varchar2, p_opcao_mei in varchar2) return varchar2;

    -- CRT sugerido (CLIENTE.CRT): MEI = S -> '4'; Simples = S -> '1'
    -- (o '2', excesso de sublimite, a Receita não informa: o escritório
    -- ajusta); Simples = N -> '3'; nulo -> nulo.
    function sugerir_crt(p_opcao_simples in varchar2, p_opcao_mei in varchar2) return varchar2;

    -- Consulta o CNPJ: usa o cache enquanto EXPIRA_EM não passou; senão chama
    -- GET C_PATH_BRASILAPI_CNPJ/{cnpj} e guarda a resposta (200 e 404; 400,
    -- 503 e falhas nunca entram no cache). P_FORCAR = true ignora o cache
    -- (botão "Consultar de novo"). P_CLIENTE_ID vai como referência do log.
    -- Se a BrasilAPI falhar (-20202) e houver resposta 200 vencida no cache,
    -- devolve a do cache (ORIGEM = CACHE, CONSULTADO_EM antigo) em vez do erro.
    -- Erros: -20200 a -20204. Não faz commit do chamador: o
    -- cache é gravado em transação autônoma (o log já é).
    function consultar(
        p_cnpj         in varchar2,
        p_forcar       in boolean default false,
        p_cliente_id   in number  default null) return t_dados;

    -- Mesma consulta, no formato que a página 21 usa (Ajax Callback
    -- CONSULTAR_CNPJ e static file cnpj.js). Nunca levanta exceção: devolve
    --   {"ok":true,  "dados":{...campos de t_dados em camelCase...},
    --    "avisos":["Situação na Receita: BAIXADA", ...]}
    --   {"ok":false, "codigo":-20201, "mensagem":"..."}
    -- Montado com JSON_OBJECT.
    function consultar_json(
        p_cnpj         in varchar2,
        p_forcar       in varchar2 default 'N',
        p_cliente_id   in number   default null) return clob;

    -- Grava no cliente os campos da Receita que o cadastro não tinha
    -- (CNAE_PRINCIPAL, CNAE_DESCRICAO, SITUACAO_CADASTRAL, OPCAO_SIMPLES,
    -- OPCAO_MEI, RECEITA_CONSULTA_EM) a partir do cache, sem chamar a API.
    -- A página chama depois do Salvar quando a consulta foi usada. Respeita o
    -- VPD (só cliente do próprio escritório). Não faz commit.
    procedure gravar_no_cliente(p_cliente_id in number, p_cnpj in varchar2);

    -- Apaga do cache o que expirou há mais de CNPJ_CACHE_DIAS (rotina diária
    -- de PKG_RTC_LOG.expurgar). Faz commit. Devolve as linhas apagadas.
    function expurgar_cache return number;

    -- Só para os testes sem HTTP (testes/fase2_cnpj.sql): grava no cache a
    -- resposta de um CNPJ como se a BrasilAPI tivesse respondido (200 com o
    -- corpo do exemplo do contrato, ou 404). Só em contexto de sistema e fora
    -- de uma sessão do APEX (-20200 no app).
    procedure simular_resposta(p_cnpj in varchar2, p_http_status in number, p_corpo in clob default null);
end pkg_ecloud_cnpj;
/
