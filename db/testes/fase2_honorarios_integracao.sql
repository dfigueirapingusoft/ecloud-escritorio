--------------------------------------------------------------------------------
-- testes/fase2_honorarios_integracao.sql
-- Integração REAL com o SANDBOX do Asaas e da Stone (honorários):
--   1. (opcional) grava as chaves de sandbox nas Web Credentials HON_<CONTA_ID>
--      pelo PKG_HONORARIO.SALVAR_CONTA (a chave é pedida com ACCEPT HIDE: não
--      aparece na tela, no histórico nem no script);
--   2. testa a conexão das contas SANDBOX do escritório;
--   3. em cada conta, emite uma cobrança avulsa de R$ 5,00 por Pix e outra por
--      boleto (Stone: Pix e boleto), relê no provedor e cancela.
--
-- Confere as pendências dos contratos (x-pendencias de openapi-asaas.json e o
-- que openapi-stone.json não diz, como telefone do cliente no Pix da Stone):
-- se o provedor recusar, a mensagem dele aparece em "mensagem_erro".
--
-- Pré-requisitos:
--   * RTC_CONFIG.APEX_WORKSPACE preenchido (Web Credential fora do APEX);
--   * ACL de rede para api-sandbox.asaas.com e api.pagar.me;
--   * um usuário ADMINISTRADOR do escritório e um cliente dele (CPF/CNPJ
--     válido, e-mail preenchido);
--   * para o webhook do Asaas, HONORARIO_AVISO_BASE_URL apontando para o ORDS
--     público (sem ela a conta fica com o aviso PENDENTE, o resto funciona).
--
-- Uso (as cobranças ficam no sandbox, canceladas; nada é apagado no banco):
--   SQL> @db/testes/fase2_honorarios_integracao.sql <USUARIO_ADMIN> <CLIENTE_ID>
--   As duas perguntas de chave aceitam Enter para usar a conta já cadastrada.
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
set verify off
set define on
define usuario = &1
define cliente = &2
accept chave_asaas char prompt 'Chave do Asaas SANDBOX ($aact_hmlg_..., Enter mantém a cadastrada): ' hide
accept chave_stone char prompt 'Chave secreta da Stone SANDBOX (sk_test_..., Enter mantém a cadastrada): ' hide

declare
    l_conta  number;
    l_cob    number;
    l_c      honorario_cobranca%rowtype;
    l_k      honorario_conta%rowtype;
    l_ok     boolean;
    l_falhas pls_integer := 0;
    l_chave_asaas varchar2(500) := q'~&chave_asaas~';
    l_chave_stone varchar2(500) := q'~&chave_stone~';

    procedure mostra(p in varchar2) is
    begin
        dbms_output.put_line(p);
    end mostra;

    procedure ciclo(p_provedor in varchar2, p_forma in varchar2) is
    begin
        l_cob := pkg_honorario.gerar_avulsa(&cliente, 'Teste de integração Ecloud (' || p_forma || ')', 5,
                                            trunc(sysdate) + 3, p_provedor, p_forma, l_conta);
        commit;
        pkg_honorario.emitir(l_cob);
        commit;
        select * into l_c from honorario_cobranca where cobranca_id = l_cob;
        mostra('  ' || p_provedor || ' ' || p_forma || ': cobrança ' || l_cob || ' ' || l_c.situacao
               || ' id=' || l_c.provedor_cobranca_id
               || case when l_c.mensagem_erro is not null then ' erro=' || l_c.mensagem_erro end);
        mostra('    copia e cola: ' || substr(l_c.pix_copia_cola, 1, 60)
               || ' | linha: ' || l_c.linha_digitavel || ' | url: ' || l_c.url_pagamento);
        if l_c.situacao <> 'PENDENTE' then
            l_falhas := l_falhas + 1;
            return;
        end if;
        pkg_honorario.atualizar(l_cob);
        commit;
        select * into l_c from honorario_cobranca where cobranca_id = l_cob;
        mostra('    releitura: ' || l_c.situacao || ' | copia e cola: ' || case when l_c.pix_copia_cola is not null then 'sim' else 'não' end
               || ' | linha: ' || case when l_c.linha_digitavel is not null then 'sim' else 'não' end);
        pkg_honorario.cancelar(l_cob, 'Teste de integração');
        commit;
        select * into l_c from honorario_cobranca where cobranca_id = l_cob;
        mostra('    cancelamento: ' || l_c.situacao);
        if l_c.situacao <> 'CANCELADO' then
            l_falhas := l_falhas + 1;
        end if;
    exception
        when others then
            rollback;
            l_falhas := l_falhas + 1;
            mostra('  ' || p_provedor || ' ' || p_forma || ': ERRO ' || sqlerrm);
    end ciclo;

    procedure conta_do(p_provedor in varchar2, p_chave in varchar2) is
    begin
        l_conta := null;
        if trim(p_chave) is not null then
            l_conta := pkg_honorario.salvar_conta(p_provedor, 'SANDBOX', trim(p_chave), 'Sandbox (teste de integração)');
            commit;
            mostra(p_provedor || ': chave gravada na Web Credential ' || pkg_honorario.credencial_static_id(l_conta));
        else
            select max(conta_id) into l_conta
              from honorario_conta
             where provedor = p_provedor and ambiente = 'SANDBOX' and situacao <> 'INATIVA' and credencial is not null;
        end if;
        if l_conta is null then
            mostra(p_provedor || ': sem conta SANDBOX cadastrada, pulando.');
            return;
        end if;
        select * into l_k from honorario_conta where conta_id = l_conta;
        mostra(p_provedor || ': conta ' || l_conta || ' (•••• ' || l_k.chave_final || '), aviso ' || l_k.aviso_situacao
               || case when l_k.aviso_mensagem is not null then ' - ' || l_k.aviso_mensagem end);
        l_ok := pkg_honorario.testar_conta(l_conta);
        commit;
        select * into l_k from honorario_conta where conta_id = l_conta;
        mostra('  teste de conexão: ' || case when l_ok then 'ok' else 'FALHOU - ' || l_k.ultimo_teste_msg end);
        if not l_ok then
            l_falhas := l_falhas + 1;
            l_conta := null;
        end if;
    end conta_do;
begin
    pkg_ecloud_ctx.definir_contexto('&usuario');
    if not pkg_ecloud_ctx.tem_perfil('ADMINISTRADOR') then
        raise_application_error(-20999, 'O usuário &usuario não é ADMINISTRADOR de um escritório.');
    end if;

    conta_do('ASAAS', l_chave_asaas);
    if l_conta is not null then
        ciclo('ASAAS', 'PIX');
        ciclo('ASAAS', 'BOLETO');
    end if;

    conta_do('STONE', l_chave_stone);
    if l_conta is not null then
        ciclo('STONE', 'PIX');
        ciclo('STONE', 'BOLETO');
    end if;

    pkg_ecloud_ctx.limpar_contexto;
    if l_falhas = 0 then
        mostra('fase2_honorarios_integracao: SUCESSO');
    else
        raise_application_error(-20999, 'fase2_honorarios_integracao: ' || l_falhas || ' falha(s); veja as mensagens acima.');
    end if;
end;
/

undefine chave_asaas
undefine chave_stone
set define off
