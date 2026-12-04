--------------------------------------------------------------------------------
-- testes/fase2_cnpj_integracao.sql
-- Teste HTTP real da BrasilAPI pelo PKG_RTC_HTTP: consulta um CNPJ
-- (GET /cnpj/v1/{cnpj}), sem cache, e confere o resultado, o cache
-- CNPJ_CONSULTA e o log em RTC_CHAMADA_LOG (serviço BRASILAPI, sem Web
-- Credential). Mostra a resposta para registrar em
-- docs/contratos/exemplos-respostas.txt.
--
-- Pré-requisitos (ver docs/11-consulta-cnpj.md):
--   * RTC_CONFIG BRASILAPI_BASE_URL e APEX_WORKSPACE;
--   * on-premises: ACL de rede para brasilapi.com.br (00_pre_requisitos.sql).
--
--   SQL> @db/testes/fase2_cnpj_integracao.sql 19131243000197
-- (qualquer CNPJ; o do exemplo do contrato é o da Open Knowledge Brasil)
-- Esperado: todas as linhas "OK" e "fase2_cnpj_integracao: SUCESSO".
--------------------------------------------------------------------------------
set serveroutput on size unlimited
-- Outro script rodado antes na mesma sessão pode deixar a transação aberta
-- (ROLLBACK TO SAVEPOINT não a encerra) e o ALTER SESSION de DML paralelo
-- daria ORA-12841: encerra antes (desfaz só o que ficou pendente).
rollback;
-- ADB: sem paralelismo nesta sessão (nos serviços _high/_medium a sessão pode
-- ficar parada em "resmgr:pq queued"; o ideal é o serviço _tp).
alter session disable parallel query;
alter session disable parallel dml;
set define on
set verify off

define cnpj = '&1'

declare
    l_falhas number := 0;
    l_d      pkg_ecloud_cnpj.t_dados;
    l_log    rtc_chamada_log%rowtype;
    l_cache  cnpj_consulta%rowtype;
    l_d2     pkg_ecloud_cnpj.t_dados;

    procedure confere(p_desc in varchar2, p_ok in boolean) is
    begin
        dbms_output.put_line(case when p_ok then 'OK    ' else 'FALHA ' end || p_desc);
        if not nvl(p_ok, false) then l_falhas := l_falhas + 1; end if;
    end confere;
begin
    pkg_ecloud_ctx.definir_contexto_sistema;

    l_d := pkg_ecloud_cnpj.consultar('&cnpj', p_forcar => true);
    dbms_output.put_line('      ' || l_d.razao_social || ' | ' || l_d.endereco || ', ' || l_d.numero
        || ' | ' || l_d.cep || ' | ' || l_d.uf || ' ' || l_d.municipio_ibge || ' (' || l_d.municipio_nome || ')'
        || ' | CNAE ' || l_d.cnae_principal || ' | ' || l_d.situacao_cadastral
        || ' | Simples ' || nvl(l_d.opcao_simples, '-') || ' MEI ' || nvl(l_d.opcao_mei, '-')
        || ' | sugere ' || nvl(l_d.regime_sugerido, '-') || '/' || nvl(l_d.crt_sugerido, '-'));
    confere('consulta veio da BrasilAPI', l_d.origem = pkg_ecloud_cnpj.c_origem_api);
    confere('razão social, UF e CNAE preenchidos', l_d.razao_social is not null and l_d.uf is not null
            and regexp_like(l_d.cnae_principal, '^[0-9]{7}$'));

    select * into l_log from rtc_chamada_log where chamada_id = l_d.chamada_id;
    confere('log BRASILAPI GET 200', l_log.servico = 'BRASILAPI' and l_log.metodo = 'GET' and l_log.http_status = 200);
    confere('URL do log é a do contrato', l_log.url like '%/cnpj/v1/' || pkg_ecloud_cnpj.normalizar('&cnpj'));
    confere('tempo de resposta registrado', l_log.tempo_ms is not null);

    select * into l_cache from cnpj_consulta where cnpj = pkg_ecloud_cnpj.normalizar('&cnpj');
    confere('cache 200 ligado à chamada', l_cache.http_status = 200 and l_cache.chamada_id = l_d.chamada_id
            and l_cache.expira_em > systimestamp + interval '1' day);

    l_d2 := pkg_ecloud_cnpj.consultar('&cnpj');
    confere('segunda consulta vem do cache (sem HTTP)', l_d2.origem = pkg_ecloud_cnpj.c_origem_cache
            and l_d2.chamada_id = l_d.chamada_id);

    dbms_output.put_line('--- resposta (para exemplos-respostas.txt) ---');
    dbms_output.put_line('HTTP ' || l_log.http_status || chr(10) || l_log.response_headers);
    dbms_output.put_line(dbms_lob.substr(l_log.response_body, 30000, 1));
    dbms_output.put_line('---');

    pkg_ecloud_ctx.limpar_contexto;
    if l_falhas = 0 then
        dbms_output.put_line('fase2_cnpj_integracao: SUCESSO');
    else
        raise_application_error(-20999, 'fase2_cnpj_integracao: ' || l_falhas || ' falha(s)');
    end if;
exception
    when others then
        pkg_ecloud_ctx.limpar_contexto;
        raise;
end;
/
