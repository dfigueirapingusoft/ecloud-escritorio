--------------------------------------------------------------------------------
-- testes/fase2_protocolo_integracao.sql
-- Teste HTTP real do módulo Protocolo:
--   * Worker de mídia: envio de um arquivo para a pasta privada protocolos/
--     (PUT), link assinado (POST /links), download pelo link sem token,
--     recusa sem assinatura (403), remoção (DELETE) e link depois da remoção;
--     o log em RTC_CHAMADA_LOG não guarda o arquivo nem a URL assinada.
--   * Z-API (opcional): um aviso real do protocolo pelo WhatsApp para o
--     celular informado, pela fila (PROCESSAR_FILA), com o link mágico.
--
-- Pré-requisitos (ver docs/10-protocolo.md, "Como testar"):
--   * Worker 1.1.0 publicado com PASTAS_PERMITIDAS contendo protocolos,
--     PASTAS_PRIVADAS = protocolos e o segredo LINK_SECRET;
--   * RTC_CONFIG MIDIA_BASE_URL, APEX_WORKSPACE e PROTOCOLO_APP_URL;
--   * Web Credential MIDIA_UPLOAD_TOKEN (e ZAPI_CLIENT_TOKEN para o WhatsApp);
--   * ACL de rede para o host do Worker (e api.z-api.io).
--
--   SQL> @db/testes/fase2_protocolo_integracao.sql 51999990000
--   SQL> @db/testes/fase2_protocolo_integracao.sql -        (sem WhatsApp)
-- Esperado: todas as linhas "OK" e "fase2_protocolo_integracao: SUCESSO".
-- Cria e apaga um escritório de teste (PROTOCOLOI0193) e o objeto no bucket.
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

define celular = '&1'

-- No Autonomous Database o DML paralelo vem ligado: o DELETE da limpeza em
-- tabela já alterada na transação dá ORA-12839. Os testes rodam sem ele.
-- O ALTER SESSION exige não ter transação aberta (ORA-12841): fecha antes.
commit;
alter session disable parallel dml;

declare
    c_cnpj   constant varchar2(14) := 'PROTOCOLOI0193';
    l_falhas number := 0;
    l_tel    varchar2(20) := pkg_zapi_api.telefone_whatsapp(nullif('&celular', '-'));
    l_esc    number;
    l_cli    number;
    l_prot   number;
    l_inter  number;
    l_arq    number;
    l_notif  number;
    l_chave  protocolo_arquivo.chave_r2%type;
    l_url    varchar2(4000);
    l_pdf    blob := to_blob(utl_raw.cast_to_raw('%PDF-1.4' || chr(10) || '% Ecloud teste de integração do protocolo' || chr(10) || '%%EOF'));
    l_get    blob;
    l_log    rtc_chamada_log%rowtype;
    l_qtd    number;

    procedure confere(p_desc in varchar2, p_ok in boolean) is
    begin
        dbms_output.put_line(case when nvl(p_ok, false) then 'OK    ' else 'FALHA ' end || p_desc);
        if not nvl(p_ok, false) then l_falhas := l_falhas + 1; end if;
    end confere;

    procedure limpar is
    begin
        commit;   -- ALTER SESSION exige não ter transação aberta
        execute immediate 'alter session disable parallel dml';
        pkg_ecloud_ctx.definir_contexto_sistema;
        for e in (select escritorio_id from escritorio where cnpj = c_cnpj) loop
            delete from protocolo_notificacao where escritorio_id = e.escritorio_id;
            delete from protocolo_arquivo     where escritorio_id = e.escritorio_id;
            delete from protocolo_interacao   where escritorio_id = e.escritorio_id;
            delete from protocolo_link        where escritorio_id = e.escritorio_id;
            delete from protocolo             where escritorio_id = e.escritorio_id;
            delete from protocolo_numeracao   where escritorio_id = e.escritorio_id;
            delete from rtc_chamada_log       where escritorio_id = e.escritorio_id;
            delete from cliente               where escritorio_id = e.escritorio_id;
            delete from escritorio            where escritorio_id = e.escritorio_id;
        end loop;
        commit;
    end limpar;
begin
    limpar;
    pkg_ecloud_ctx.definir_contexto_sistema;
    insert into escritorio (cnpj, razao_social, nome_fantasia, uf, municipio_ibge)
    values (c_cnpj, 'Escritório Integração Protocolo', 'Ecloud Teste', 'RS', 4314902)
    returning escritorio_id into l_esc;
    insert into cliente (escritorio_id, cnpj, razao_social, uf, municipio_ibge, regime,
                         notificar_email, celular, notificar_whatsapp)
    values (l_esc, '11444777000161', 'Cliente Integração', 'RS', 4314902, 'REGULAR',
            'N', nullif('&celular', '-'), case when l_tel is not null then 'S' else 'N' end)
    returning cliente_id into l_cli;
    commit;

    -- escritório do teste, sem usuário: o sistema age como escritório
    pkg_ecloud_ctx.definir_contexto_sistema(l_esc);
    l_prot := pkg_ecloud_protocolo.abrir(l_cli, null, 'Teste de integração', 'Arquivo de teste.');
    select interacao_id into l_inter from protocolo_interacao where protocolo_id = l_prot and tipo = 'ABERTURA';

    ----------------------------------------------------------------------------
    -- Worker de mídia
    ----------------------------------------------------------------------------
    l_arq := pkg_ecloud_protocolo_arquivo.anexar(l_prot, l_inter, 'teste-integração.pdf', l_pdf);
    select chave_r2 into l_chave from protocolo_arquivo where arquivo_id = l_arq;
    select l.* into l_log
      from rtc_chamada_log l
      join protocolo_arquivo a on a.chamada_id = l.chamada_id
     where a.arquivo_id = l_arq;
    confere('PUT na pasta privada: HTTP ' || l_log.http_status, l_log.http_status = 201 and l_log.sucesso = 'S');
    confere('log do PUT: referência PROTOCOLO_ARQUIVO, sem o arquivo',
        l_log.referencia_tipo = 'PROTOCOLO_ARQUIVO' and l_log.referencia_id = l_arq and l_log.request_body is null);
    commit;

    l_url := pkg_ecloud_protocolo_arquivo.link_download(l_arq);
    confere('link assinado com exp e sig', l_url like '%/objetos/' || l_chave || '?%exp=%sig=%');
    select count(*) into l_qtd
      from rtc_chamada_log
     where referencia_tipo = 'PROTOCOLO_ARQUIVO' and referencia_id = l_arq
       and operacao = 'LINK_ARQUIVO_PROTOCOLO' and http_status = 200
       and instr(nvl(dbms_lob.substr(response_body, 4000, 1), '-'), 'sig=') = 0;
    confere('log do POST /links sem a URL assinada', l_qtd = 1);

    apex_web_service.g_request_headers.delete;
    l_get := apex_web_service.make_rest_request_b(p_url => l_url, p_http_method => 'GET');
    confere('download pelo link sem token: HTTP ' || apex_web_service.g_status_code || ' e mesmo conteúdo',
        apex_web_service.g_status_code = 200 and dbms_lob.compare(l_get, l_pdf) = 0);

    apex_web_service.g_request_headers.delete;
    l_get := apex_web_service.make_rest_request_b(
        p_url         => pkg_rtc_config.url_base('MIDIA') || pkg_rtc_http.c_path_midia_objetos || '/' || l_chave,
        p_http_method => 'GET');
    confere('pasta privada sem assinatura: HTTP 403', apex_web_service.g_status_code = 403);

    pkg_ecloud_protocolo_arquivo.remover(l_arq);
    commit;
    select count(*) into l_qtd
      from rtc_chamada_log
     where referencia_tipo = 'PROTOCOLO_ARQUIVO' and referencia_id = l_arq
       and operacao = 'REMOVER_ARQUIVO_PROTOCOLO' and http_status = 204;
    confere('DELETE: HTTP 204 e arquivo REMOVIDO', l_qtd = 1);

    apex_web_service.g_request_headers.delete;
    l_get := apex_web_service.make_rest_request_b(p_url => l_url, p_http_method => 'GET');
    confere('link antigo depois da remoção: HTTP 404', apex_web_service.g_status_code = 404);

    begin
        l_url := pkg_ecloud_protocolo_arquivo.link_download(l_arq);
        confere('link de arquivo removido é recusado', false);
    exception
        when others then
            confere('link de arquivo removido é recusado (ORA-20190)', sqlcode = -20190);
    end;

    ----------------------------------------------------------------------------
    -- Z-API (opcional)
    ----------------------------------------------------------------------------
    if l_tel is null then
        dbms_output.put_line('--    WhatsApp não testado (sem celular)');
    else
        confere('Z-API configurada', pkg_zapi_api.configurado = 'S');
        confere('PROTOCOLO_APP_URL configurada',
            pkg_rtc_config.valor(pkg_rtc_config.c_protocolo_app_url, false) is not null);
        pkg_ecloud_ctx.definir_contexto_sistema;
        select max(notificacao_id) into l_notif
          from protocolo_notificacao
         where protocolo_id = l_prot and canal = 'WHATSAPP' and evento = 'ABERTURA';
        confere('abertura enfileirou o WhatsApp do contato do cliente', l_notif is not null);
        l_qtd := pkg_ecloud_protocolo_notif.processar_fila(10, l_esc);
        select count(*) into l_qtd
          from protocolo_notificacao
         where notificacao_id = l_notif and situacao = 'ENVIADO' and chamada_id is not null and link_id is not null;
        confere('aviso ENVIADO pela Z-API com link mágico (confira o celular)', l_qtd = 1);
        select l.* into l_log
          from rtc_chamada_log l
          join protocolo_notificacao n on n.chamada_id = l.chamada_id
         where n.notificacao_id = l_notif;
        confere('log da Z-API: referência PROTOCOLO_NOTIF e token da instância mascarado',
            l_log.referencia_tipo = 'PROTOCOLO_NOTIF' and l_log.url like '%/token/***/%');
    end if;

    limpar;
    pkg_ecloud_ctx.limpar_contexto;
    if l_falhas = 0 then
        dbms_output.put_line('fase2_protocolo_integracao: SUCESSO');
    else
        raise_application_error(-20999, 'fase2_protocolo_integracao: ' || l_falhas || ' falha(s)');
    end if;
exception
    when others then
        dbms_output.put_line('Erro: ' || sqlerrm || chr(10) || dbms_utility.format_error_backtrace);
        rollback;
        limpar;
        pkg_ecloud_ctx.limpar_contexto;
        raise;
end;
/

undefine celular
undefine 1
