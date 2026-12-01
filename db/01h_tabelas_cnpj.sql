--------------------------------------------------------------------------------
-- 01h_tabelas_cnpj.sql
-- Consulta automática de CNPJ no cadastro de clientes (BrasilAPI, escolha do
-- Daniel em 30/11/2026). Chamado por 01_tabelas.sql (depois do 01g).
-- Regras em docs/11-consulta-cnpj.md; contrato em
-- docs/contratos/openapi-brasilapi-cnpj.json.
--
-- Conteúdo:
--   1. CLIENTE          dados da Receita que o cadastro ainda não tinha:
--                       CNAE principal, situação cadastral, opção pelo
--                       Simples e pelo MEI e a data da última consulta.
--   2. CNPJ_CONSULTA    cache local das respostas da BrasilAPI, um registro
--                       por CNPJ, compartilhado por todos os escritórios
--                       (são dados públicos da Receita). Não tem
--                       ESCRITORIO_ID nem VPD: não guarda quem consultou
--                       (isso fica em RTC_CHAMADA_LOG, que tem VPD) e só é
--                       lido e gravado por PKG_ECLOUD_CNPJ.
--   3. RTC_CHAMADA_LOG  aceita o serviço BRASILAPI e a referência CLIENTE.
--
-- A BrasilAPI é pública e não tem chave: não existe Web Credential para ela.
--
-- Idempotente: só ignora erros de "já existe".
-- Compatível com 19c e 23ai (JSON em CLOB IS JSON).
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

    -- CLIENTE tem VPD que valida linhas: o DDL que cria CHECK dá ORA-28133
    -- sem o contexto de sistema (mesmo motivo do 01b). Na primeira instalação
    -- o pacote ainda não existe e não há linhas: ignora.
    procedure contexto_migracao(p_ligar in boolean) is
        e_nao_existe exception; pragma exception_init(e_nao_existe, -6550);
    begin
        execute immediate case when p_ligar
                               then 'begin pkg_ecloud_ctx.definir_contexto_sistema; end;'
                               else 'begin pkg_ecloud_ctx.limpar_contexto; end;' end;
    exception
        when e_nao_existe then null;
    end contexto_migracao;

    -- RTC_CHAMADA_LOG: desliga a política só durante a troca do CHECK
    -- (ORA-28133); 02_vpd.sql recria a política em seguida. Mesmo motivo do 01e.
    procedure politica_log(p_ligar in boolean) is
    begin
        for r in (select object_name, policy_name
                    from user_policies
                   where object_name = 'RTC_CHAMADA_LOG')
        loop
            dbms_rls.enable_policy(
                object_schema => sys_context('USERENV', 'CURRENT_SCHEMA'),
                object_name   => r.object_name,
                policy_name   => r.policy_name,
                enable        => p_ligar);
        end loop;
    end politica_log;

    -- Troca o CHECK de uma coluna (remove e cria de novo com a lista nova).
    procedure trocar_check(p_tabela in varchar2, p_constraint in varchar2, p_condicao in varchar2) is
        e_nao_existe exception; pragma exception_init(e_nao_existe, -2443);
    begin
        begin
            execute immediate 'alter table ' || p_tabela || ' drop constraint ' || p_constraint;
        exception
            when e_nao_existe then null;
        end;
        execute immediate 'alter table ' || p_tabela || ' add constraint ' || p_constraint
                       || ' check (' || p_condicao || ')';
    end trocar_check;
begin
    contexto_migracao(true);

    ----------------------------------------------------------------------------
    -- 1. CLIENTE: dados da Receita (só pessoa jurídica; ficam nulos para PF)
    --    CNAE_PRINCIPAL       CNPJ.cnae_fiscal (7 dígitos, sem máscara)
    --    CNAE_DESCRICAO       CNPJ.cnae_fiscal_descricao
    --    SITUACAO_CADASTRAL   CNPJ.descricao_situacao_cadastral (enum do contrato)
    --    OPCAO_SIMPLES        CNPJ.opcao_pelo_simples: S | N | nulo (a Receita
    --                         não informou)
    --    OPCAO_MEI            CNPJ.opcao_pelo_mei: S | N | nulo
    --    RECEITA_CONSULTA_EM  quando estes campos vieram da BrasilAPI; nulo =
    --                         digitados à mão
    --    REGIME e CRT continuam sendo escolha do escritório: a consulta só
    --    sugere (PKG_ECLOUD_CNPJ.sugerir_regime / sugerir_crt).
    ----------------------------------------------------------------------------
    ddl('alter table cliente add (cnae_principal varchar2(7 char))');
    ddl('alter table cliente add (cnae_descricao varchar2(300 char))');
    ddl('alter table cliente add (situacao_cadastral varchar2(10 char))');
    ddl('alter table cliente add (opcao_simples varchar2(1 char))');
    ddl('alter table cliente add (opcao_mei varchar2(1 char))');
    ddl('alter table cliente add (receita_consulta_em timestamp with local time zone)');
    ddl(q'[alter table cliente add constraint cliente_cnae_ck check (regexp_like(cnae_principal, '^[0-9]{7}$'))]');
    ddl(q'[alter table cliente add constraint cliente_situacao_cad_ck
           check (situacao_cadastral in ('NULA','ATIVA','SUSPENSA','INAPTA','BAIXADA'))]');
    ddl(q'[alter table cliente add constraint cliente_opcao_simples_ck check (opcao_simples in ('S','N'))]');
    ddl(q'[alter table cliente add constraint cliente_opcao_mei_ck check (opcao_mei in ('S','N'))]');
    ddl(q'[comment on column cliente.situacao_cadastral is 'Situação cadastral na Receita (BrasilAPI descricao_situacao_cadastral), na data de RECEITA_CONSULTA_EM']');
    ddl(q'[comment on column cliente.receita_consulta_em is 'Quando os dados da Receita foram trazidos pela consulta de CNPJ (nulo = digitados)']');

    ----------------------------------------------------------------------------
    -- 2. CNPJ_CONSULTA: cache das respostas da BrasilAPI
    --    CNPJ          14 posições sem máscara (aceita o alfanumérico)
    --    HTTP_STATUS   200 (achado) ou 404 (não existe na base). 400 e 503 e
    --                  falhas de rede nunca entram no cache.
    --    RESPOSTA      corpo do 200 (schema CNPJ do contrato); nulo no 404
    --    EXPIRA_EM     200: agora + CNPJ_CACHE_DIAS; 404: agora +
    --                  CNPJ_CACHE_404_HORAS (um CNPJ recém-aberto aparece na
    --                  base do mês seguinte)
    --    CHAMADA_ID    a chamada de RTC_CHAMADA_LOG que trouxe a resposta
    ----------------------------------------------------------------------------
    ddl(q'[
        create table cnpj_consulta (
            cnpj           varchar2(14 char)   not null,
            http_status    number(3)           not null,
            resposta       clob,
            consultado_em  timestamp with local time zone default on null systimestamp not null,
            expira_em      timestamp with local time zone not null,
            chamada_id     number,
            constraint cnpj_consulta_pk primary key (cnpj),
            constraint cnpj_consulta_cnpj_ck check (regexp_like(cnpj, '^[0-9A-Z]{12}[0-9]{2}$')),
            constraint cnpj_consulta_status_ck check (http_status in (200, 404)),
            constraint cnpj_consulta_resp_ck check (resposta is json),
            constraint cnpj_consulta_resp200_ck check (http_status <> 200 or resposta is not null),
            constraint cnpj_consulta_chamada_fk foreign key (chamada_id) references rtc_chamada_log (chamada_id) on delete set null
        )]');
    ddl('create index cnpj_consulta_expira_ix on cnpj_consulta (expira_em)');
    ddl('create index cnpj_consulta_chamada_ix on cnpj_consulta (chamada_id)');
    ddl(q'[comment on table cnpj_consulta is 'Cache das consultas de CNPJ na BrasilAPI (dados públicos da Receita), comum a todos os escritórios. Só PKG_ECLOUD_CNPJ lê e grava.']');

    ----------------------------------------------------------------------------
    -- 3. RTC_CHAMADA_LOG: serviço BRASILAPI e referência CLIENTE.
    --    (01_tabelas.sql e os scripts 01c a 01g usam as mesmas listas.)
    ----------------------------------------------------------------------------
    politica_log(false);
    trocar_check('rtc_chamada_log', 'rtc_chamada_log_serv_ck',
                 q'[servico in ('REGIME','SIMPLES','DANFSE','MIDIA','STONE','ZAPI','FOCUS_HOM','FOCUS_PROD','BRASILAPI','ASAAS_SBX','ASAAS_PROD')]');
    trocar_check('rtc_chamada_log', 'rtc_chamada_log_ref_ck',
                 q'[referencia_tipo in ('SIMULACAO','DANFSE','CACHE','ERRO_CATALOGO','TESTE_CONEXAO','ANUNCIO','ASSINATURA_FATURA','CADASTRO_VERIFICACAO','NFSEN_NOTA','NFSEN_EMITENTE','PROTOCOLO_ARQUIVO','PROTOCOLO_NOTIF','CLIENTE','HONORARIO_CONTA','HONORARIO_COBRANCA')]');
    politica_log(true);

    contexto_migracao(false);
    dbms_output.put_line('01h_tabelas_cnpj.sql: consulta de CNPJ (colunas do cliente e cache) verificada.');
exception
    when others then
        politica_log(true);
        contexto_migracao(false);
        raise;
end;
/
