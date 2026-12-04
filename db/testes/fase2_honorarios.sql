--------------------------------------------------------------------------------
-- testes/fase2_honorarios.sql
-- Testes offline (sem HTTP) da cobrança de honorários: BR Code do Pix
-- estático (exemplo oficial do BCB), contas Stone/Asaas (validação da chave,
-- webhook do Asaas, teste de conexão), geração por contrato e avulsa, emissão
-- no Asaas (cliente, cobrança, Pix e linha digitável) e na Stone (Pix, boleto,
-- link, recusa e reemissão com chave de idempotência nova), consulta, avisos
-- (token da rota, asaas-access-token, cobrança desconhecida, novas
-- tentativas), cancelamento, baixa manual (que o provedor não desfaz), rotina
-- diária, conferência das pendentes, permissões e isolamento.
--
-- Os provedores são simulados (PKG_HONORARIO.simular_http): cada chamada
-- pega a próxima resposta da fila montada pelo teste, com os exemplos dos
-- contratos (openapi-asaas.json, openapi-stone.json). Nada sai do banco e
-- nenhuma Web Credential é gravada. As rotinas de job fazem COMMIT, então o
-- teste grava de verdade e apaga no fim tudo o que criou (escritórios
-- HONORARIOA0121 e HONORARIOB0122). RTC_CONFIG HONORARIO_AVISO_BASE_URL é
-- trocada durante o teste e volta ao valor de antes.
--
--   SQL> @db/testes/fase2_honorarios.sql
-- Esperado: todas as linhas "OK" e "fase2_honorarios: SUCESSO".
-- O sandbox real do Asaas e da Stone fica em fase2_honorarios_integracao.sql.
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
set define off

-- No Autonomous Database o DML paralelo vem ligado: o DELETE da limpeza em
-- tabela já alterada na transação dá ORA-12839. Os testes rodam sem ele.
-- O ALTER SESSION exige não ter transação aberta (ORA-12841): fecha antes.
commit;
alter session disable parallel dml;

declare
    c_cnpj_a    constant varchar2(14)  := 'HONORARIOA0121';
    c_cnpj_b    constant varchar2(14)  := 'HONORARIOB0122';
    c_base      constant varchar2(100) := 'https://ords.exemplo.invalid/ords/ecloud';
    c_segredo   constant varchar2(40)  := 'segredo-teste-asaas';
    -- exemplo oficial (Manual de Padrões para Iniciação do Pix, p. 15)
    c_exemplo   constant varchar2(200) := '00020126580014br.gov.bcb.pix0136123e4567-e12b-12d1-a456-4266554400005204000053039865802BR5913Fulano de Tal6008BRASILIA62070503***6304';

    l_falhas     number := 0;
    l_base_antes rtc_config.valor%type;
    l_tinha_base boolean := false;

    l_esc        number;
    l_esc_b      number;
    l_cli1       number;
    l_cli2       number;
    l_cli3       number;
    l_ct_asaas   number;
    l_ct_stone   number;
    l_ctr_pix    number;
    l_ctr_asaas  number;
    l_ctr_stone  number;
    l_comp0      date := add_months(trunc(sysdate, 'MM'), 1);
    l_comp3      date := add_months(trunc(sysdate, 'MM'), 3);
    l_cob_pix    number;
    l_cob_as     number;
    l_cob_st     number;
    l_av         number;
    l_av2        number;
    l_av3        number;
    l_st2        number;
    l_st3        number;
    l_aviso      number;
    l_aviso2     number;
    l_id         number;
    l_ok         boolean;
    l_txt        varchar2(4000);
    l_txt2       varchar2(4000);
    l_token_as   varchar2(64);
    l_token_st   varchar2(64);
    l_clob       clob;
    l_c          honorario_cobranca%rowtype;
    l_k          honorario_conta%rowtype;
    l_a          honorario_aviso%rowtype;

    procedure confere(p_desc in varchar2, p_ok in boolean) is
    begin
        dbms_output.put_line(case when nvl(p_ok, false) then 'OK    ' else 'FALHA ' end || p_desc);
        if not nvl(p_ok, false) then l_falhas := l_falhas + 1; end if;
    end confere;

    -- p_sql é um bloco PL/SQL: SELECT em EXECUTE IMMEDIATE sem INTO nem
    -- chega a chamar a função (só é analisado), então não levanta o erro.
    function espera_erro(p_sql in varchar2, p_ora in number) return boolean is
    begin
        execute immediate p_sql;
        return false;
    exception
        when others then
            if sqlcode <> p_ora then
                dbms_output.put_line('      (veio ' || sqlerrm || ')');
            end if;
            return sqlcode = p_ora;
    end espera_erro;

    procedure sistema is
    begin
        pkg_ecloud_ctx.definir_contexto_sistema;
    end sistema;

    procedure entrar(p_username in varchar2) is
    begin
        pkg_ecloud_ctx.definir_contexto(p_username);
    end entrar;

    -- Lê a linha no contexto de sistema e volta ao contexto de antes.
    function cob(p_id in number) return honorario_cobranca%rowtype is
        l_ctx pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l     honorario_cobranca%rowtype;
    begin
        pkg_ecloud_ctx.definir_contexto_sistema;
        select * into l from honorario_cobranca where cobranca_id = p_id;
        pkg_ecloud_ctx.restaurar(l_ctx);
        return l;
    exception
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            return l;
    end cob;

    function conta(p_id in number) return honorario_conta%rowtype is
        l_ctx pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l     honorario_conta%rowtype;
    begin
        pkg_ecloud_ctx.definir_contexto_sistema;
        select * into l from honorario_conta where conta_id = p_id;
        pkg_ecloud_ctx.restaurar(l_ctx);
        return l;
    exception
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            return l;
    end conta;

    function aviso(p_id in number) return honorario_aviso%rowtype is
        l_ctx pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l     honorario_aviso%rowtype;
    begin
        pkg_ecloud_ctx.definir_contexto_sistema;
        select * into l from honorario_aviso where aviso_id = p_id;
        pkg_ecloud_ctx.restaurar(l_ctx);
        return l;
    exception
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            return l;
    end aviso;

    function qtd(p_sql in varchar2) return number is
        l_ctx pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_n   number;
    begin
        pkg_ecloud_ctx.definir_contexto_sistema;
        execute immediate p_sql into l_n;
        pkg_ecloud_ctx.restaurar(l_ctx);
        return l_n;
    exception
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            dbms_output.put_line('      (consulta: ' || sqlerrm || ')');
            return -1;
    end qtd;

    function eventos(p_cob in number, p_tipo in varchar2) return number is
    begin
        return qtd('select count(*) from honorario_evento where cobranca_id = ' || p_cob
                   || ' and tipo = ''' || p_tipo || '''');
    end eventos;

    -- Campo das requisições simuladas (caminho JSON, ex.: '$[0].caminho').
    function req(p_caminho in varchar2) return varchar2 is
        l_v varchar2(4000);
        l_r clob := pkg_honorario.requisicoes_simuladas;
    begin
        execute immediate 'select json_value(:r, ''' || p_caminho || ''' returning varchar2(4000) null on error) from dual'
            into l_v using l_r;
        return l_v;
    end req;

    function qtd_req return number is
        l_n number;
        l_r clob := pkg_honorario.requisicoes_simuladas;
    begin
        select count(*) into l_n from json_table(l_r, '$[*]' columns (m varchar2(10) path '$.metodo'));
        return l_n;
    end qtd_req;

    -- Liga a simulação de novo: fila e requisições zeradas.
    procedure nova_fila is
        l_ctx pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
    begin
        pkg_ecloud_ctx.definir_contexto_sistema;
        pkg_honorario.simular_http(true);
        pkg_ecloud_ctx.restaurar(l_ctx);
    end nova_fila;

    procedure resposta(p_status in number, p_corpo in varchar2 default null) is
    begin
        pkg_honorario.simular_resposta(p_status, p_corpo);
    end resposta;

    procedure gravar_base(p_valor in varchar2) is
    begin
        update rtc_config set valor = p_valor where chave = pkg_rtc_config.c_honorario_aviso_base_url;
        if sql%rowcount = 0 then
            insert into rtc_config (chave, valor, tipo, descricao)
            values (pkg_rtc_config.c_honorario_aviso_base_url, p_valor, 'URL', 'Endereço público do ORDS para os webhooks dos honorários');
        end if;
        commit;
    end gravar_base;

    -- Apaga tudo o que o teste criou (dados com COMMIT).
    procedure limpar is
    begin
        commit;   -- ALTER SESSION exige não ter transação aberta
        execute immediate 'alter session disable parallel dml';
        pkg_ecloud_ctx.definir_contexto_sistema;
        for e in (select escritorio_id from escritorio where cnpj in (c_cnpj_a, c_cnpj_b)) loop
            delete from honorario_evento   where escritorio_id = e.escritorio_id;
            delete from honorario_aviso    where escritorio_id = e.escritorio_id;
            delete from honorario_cobranca where escritorio_id = e.escritorio_id;
            delete from honorario_contrato where escritorio_id = e.escritorio_id;
            delete from honorario_conta    where escritorio_id = e.escritorio_id;
            delete from rtc_chamada_log    where escritorio_id = e.escritorio_id;
            delete from usuario            where escritorio_id = e.escritorio_id;
            delete from cliente            where escritorio_id = e.escritorio_id;
            delete from escritorio         where escritorio_id = e.escritorio_id;
        end loop;
        -- avisos de rota desconhecida que o teste mandou
        delete from honorario_aviso
         where escritorio_id is null
           and json_value(corpo, '$.id' returning varchar2(100) null on error) like 'evt\_honteste\_%' escape '\';
        commit;
        pkg_ecloud_ctx.limpar_contexto;
    end limpar;
begin
    limpar;

    ----------------------------------------------------------------------------
    -- Preparação (contexto de sistema)
    ----------------------------------------------------------------------------
    sistema;
    begin
        select valor into l_base_antes from rtc_config where chave = pkg_rtc_config.c_honorario_aviso_base_url;
        l_tinha_base := true;
    exception
        when no_data_found then null;
    end;
    gravar_base(c_base);

    insert into escritorio (cnpj, razao_social, nome_fantasia, uf, municipio_ibge, email)
    values (c_cnpj_a, 'Escritório Honorários Teste Ltda', 'Escritório Silva', 'RS', 4314902, 'hon.a@ecloud.invalid')
    returning escritorio_id into l_esc;
    insert into escritorio (cnpj, razao_social, uf, municipio_ibge)
    values (c_cnpj_b, 'Escritório B Honorários Teste', 'SP', 3550308)
    returning escritorio_id into l_esc_b;

    insert into usuario (escritorio_id, username, nome, email, perfil)
    values (l_esc, 'TESTE_HON_ADMIN', 'Ana Admin', 'hon.admin@ecloud.invalid', 'ADMINISTRADOR');
    insert into usuario (escritorio_id, username, nome, email, perfil)
    values (l_esc, 'TESTE_HON_CONT', 'Carlos Contador', 'hon.contador@ecloud.invalid', 'CONTADOR');
    insert into usuario (escritorio_id, username, nome, email, perfil)
    values (l_esc, 'TESTE_HON_ASSIST', 'Bia Assistente', 'hon.assist@ecloud.invalid', 'ASSISTENTE');
    insert into usuario (escritorio_id, username, nome, email, perfil)
    values (l_esc_b, 'TESTE_HON_B', 'Admin B', 'hon.b@ecloud.invalid', 'ADMINISTRADOR');

    insert into cliente (escritorio_id, cnpj, razao_social, uf, municipio_ibge, regime, email, celular)
    values (l_esc, '11444777000161', 'Cliente Um Ltda', 'RS', 4314902, 'REGULAR', 'um@ecloud.invalid', '(51) 99999-0003')
    returning cliente_id into l_cli1;
    insert into cliente (escritorio_id, tipo_pessoa, cpf, razao_social, uf, municipio_ibge, regime, email, celular)
    values (l_esc, 'F', '529.982.247-25', 'Maria Produtora', 'RS', 4314902, 'NAO_CONTRIBUINTE',
            'maria@ecloud.invalid', '+55 51 99999-0004')
    returning cliente_id into l_cli2;
    insert into cliente (escritorio_id, cnpj, razao_social, uf, municipio_ibge, regime, email)
    values (l_esc, '11222333000181', 'Cliente Três Ltda', 'RS', 4314902, 'REGULAR', 'tres@ecloud.invalid')
    returning cliente_id into l_cli3;
    insert into cliente (escritorio_id, cnpj, razao_social, uf, municipio_ibge, regime)
    values (l_esc_b, '11444777000161', 'Cliente do B', 'SP', 3550308, 'REGULAR');
    commit;

    pkg_honorario.simular_http(true);
    confere('simulação ligada no contexto de sistema', pkg_honorario.simulando_http);

    ----------------------------------------------------------------------------
    -- 1. BR Code do Pix estático (sem banco)
    ----------------------------------------------------------------------------
    confere('CRC16 do exemplo oficial do BCB = 1D3D', pkg_pix_brcode.crc16(c_exemplo) = '1D3D');
    confere('campo EMV: ID + tamanho + valor', pkg_pix_brcode.campo('05', '***') = '0503***');
    confere('texto EMV sem acento, maiúsculo e sem espaço sobrando',
            pkg_pix_brcode.texto_emv('  São   João  ', 15) = 'SAO JOAO');
    confere('texto EMV cortado no máximo', pkg_pix_brcode.texto_emv('Porto Alegre do Sul', 15) = 'PORTO ALEGRE DO');
    confere('txid da cobrança', pkg_pix_brcode.txid_cobranca(42) = 'HON42');
    confere('copia e cola do exemplo (chave aleatória, sem valor, sem txid)',
            pkg_pix_brcode.copia_e_cola('123e4567-e12b-12d1-a456-426655440000', 'Fulano de Tal', 'Brasília')
            = '00020126580014br.gov.bcb.pix0136123e4567-e12b-12d1-a456-4266554400005204000053039865802BR5913FULANO DE TAL6008BRASILIA62070503***6304F012');
    confere('copia e cola com CNPJ, valor e txid',
            pkg_pix_brcode.copia_e_cola('12345678000195', 'Escritório Silva', 'Porto Alegre', 1500, 'HON123')
            = '00020126360014br.gov.bcb.pix01141234567800019552040000530398654071500.005802BR5916ESCRITORIO SILVA6012PORTO ALEGRE62100506HON12363049739');
    confere('copia e cola sem chave é recusado (ORA-20214)',
        espera_erro(q'[declare x varchar2(4000); begin x := pkg_pix_brcode.copia_e_cola(null, 'A', 'B'); end;]', -20214));
    confere('txid com hífen é recusado (ORA-20214)',
        espera_erro(q'[declare x varchar2(4000); begin x := pkg_pix_brcode.copia_e_cola('12345678000195', 'A', 'B', 1, 'HON-1'); end;]', -20214));
    confere('valor zero é recusado (ORA-20214)',
        espera_erro(q'[declare x varchar2(4000); begin x := pkg_pix_brcode.copia_e_cola('12345678000195', 'A', 'B', 0); end;]', -20214));

    ----------------------------------------------------------------------------
    -- 2. Contas de cobrança
    ----------------------------------------------------------------------------
    entrar('TESTE_HON_ADMIN');
    confere('simulação não liga fora do contexto de sistema (ORA-20218)',
        espera_erro('begin pkg_honorario.simular_http(true); end;', -20218));
    sistema;
    pkg_honorario.simular_http(true);

    entrar('TESTE_HON_CONT');
    confere('contador não cadastra conta (ORA-20218)',
        espera_erro(q'[declare n number; begin n := pkg_honorario.salvar_conta('ASAAS', 'SANDBOX', '$aact_hmlg_x'); end;]', -20218));
    entrar('TESTE_HON_ADMIN');
    confere('BTG ainda não disponível (ORA-20213)',
        espera_erro(q'[declare n number; begin n := pkg_honorario.salvar_conta('BTG', 'PRODUCAO', 'x'); end;]', -20213));
    confere('chave sk_ de produção no sandbox da Stone é recusada (ORA-20214)',
        espera_erro(q'[declare n number; begin n := pkg_honorario.salvar_conta('STONE', 'SANDBOX', 'sk_abc123'); end;]', -20214));
    confere('chave $aact_prod_ no sandbox do Asaas é recusada (ORA-20214)',
        espera_erro(q'[declare n number; begin n := pkg_honorario.salvar_conta('ASAAS', 'SANDBOX', '$aact_prod_abc'); end;]', -20214));
    confere('conta nova sem chave é recusada (ORA-20214)',
        espera_erro(q'[declare n number; begin n := pkg_honorario.salvar_conta('ASAAS', 'SANDBOX'); end;]', -20214));

    nova_fila;
    resposta(200, '{"data":[]}');
    resposta(200, '{"id":"wh_000001","url":"' || c_base || '/honorarios/aviso/asaas/x"}');
    l_ct_asaas := pkg_honorario.salvar_conta('ASAAS', 'SANDBOX', '$aact_hmlg_000teste1a2b', 'Asaas teste');
    l_k := conta(l_ct_asaas);
    confere('Asaas: credencial HON_<id>, 4 últimos caracteres e conta padrão',
            l_k.credencial = 'HON_' || l_ct_asaas and l_k.chave_final = '1a2b' and l_k.padrao = 'S'
            and l_k.situacao = 'ATIVA' and l_k.escritorio_id = l_esc);
    confere('Asaas: webhook criado (ATIVO, id do provedor, só o hash do segredo)',
            l_k.aviso_situacao = 'ATIVO' and l_k.aviso_id_provedor = 'wh_000001'
            and regexp_like(l_k.aviso_segredo_hash, '^[0-9A-F]{64}$'));
    l_token_as := l_k.aviso_token;
    confere('URL do aviso da conta', pkg_honorario.url_aviso(l_ct_asaas) = c_base || '/honorarios/aviso/asaas/' || l_token_as);
    confere('webhook: GET /webhooks e depois POST /webhooks no sandbox',
            req('$[0].metodo') = 'GET' and req('$[0].caminho') = '/webhooks'
            and req('$[1].metodo') = 'POST' and req('$[1].caminho') = '/webhooks' and req('$[1].servico') = 'ASAAS_SBX');
    confere('webhook: URL da conta, eventos de pagamento, envio em fila e authToken de 64 hex',
            req('$[1].corpo.url') = c_base || '/honorarios/aviso/asaas/' || l_token_as
            and req('$[1].corpo.events[1]') = 'PAYMENT_RECEIVED' and req('$[1].corpo.sendType') = 'SEQUENTIALLY'
            and regexp_like(req('$[1].corpo.authToken'), '^[0-9a-f]{64}$'));
    confere('a chave da conta não vai em nenhuma requisição', instr(pkg_honorario.requisicoes_simuladas, 'aact_hmlg') = 0);

    nova_fila;
    l_ct_stone := pkg_honorario.salvar_conta('STONE', 'SANDBOX', 'sk_test_000teste9z9z');
    l_k := conta(l_ct_stone);
    confere('Stone: aviso cadastrado à mão no painel, conta não padrão, sem chamada',
            l_k.aviso_situacao = 'MANUAL' and l_k.padrao = 'N' and l_k.chave_final = '9z9z' and qtd_req = 0);
    l_token_st := l_k.aviso_token;

    l_id := pkg_honorario.salvar_conta('ASAAS', 'SANDBOX', null, 'Asaas principal');
    confere('salvar sem chave só troca o apelido (mesma conta, sem chamada)',
            l_id = l_ct_asaas and conta(l_ct_asaas).apelido = 'Asaas principal' and qtd_req = 0);

    l_clob := pkg_honorario.contas_html;
    confere('card das contas mostra só os 4 últimos caracteres',
            instr(l_clob, '•••• 1a2b') > 0 and instr(l_clob, 'aact_hmlg') = 0 and instr(l_clob, 'sk_test') = 0);
    -- o card escapa o texto (no modo estendido do APEX a barra vira &#x2F;)
    confere('card mostra a URL do aviso da Stone (cadastro manual)', instr(l_clob, apex_escape.html('/honorarios/aviso/stone/' || l_token_st)) > 0);

    nova_fila;
    resposta(200, '{"balance":10.5}');
    confere('testar conta Asaas (GET /finance/balance)',
            pkg_honorario.testar_conta(l_ct_asaas) and conta(l_ct_asaas).ultimo_teste_ok = 'S'
            and req('$[0].caminho') = '/finance/balance');
    resposta(401);
    l_ok := pkg_honorario.testar_conta(l_ct_stone);
    l_k := conta(l_ct_stone);
    confere('testar conta Stone com chave recusada: conta com ERRO e mensagem',
            not l_ok and l_k.situacao = 'ERRO' and l_k.ultimo_teste_ok = 'N' and l_k.ultimo_teste_msg like '%401%');
    resposta(200, '{"data":[]}');
    confere('testar conta Stone de novo (GET /orders?size=1): volta a ATIVA',
            pkg_honorario.testar_conta(l_ct_stone) and conta(l_ct_stone).situacao = 'ATIVA'
            and req('$[2].caminho') = '/orders' and req('$[2].query') = 'size=1');

    -- chave Pix do escritório (página do escritório; aqui direto na tabela)
    sistema;
    update escritorio
       set pix_tipo_chave = 'CNPJ', pix_chave = '12.345.678/0001-95',
           pix_recebedor = 'Escritório Silva', pix_cidade = 'Porto Alegre'
     where escritorio_id = l_esc;
    commit;

    ----------------------------------------------------------------------------
    -- 3. Contratos e geração
    ----------------------------------------------------------------------------
    entrar('TESTE_HON_ADMIN');
    insert into honorario_contrato (cliente_id, valor, dia_vencimento, meio, competencia_inicio)
    values (l_cli1, 1500, 10, 'PIX_ESTATICO', l_comp0) returning contrato_id into l_ctr_pix;
    insert into honorario_contrato (cliente_id, valor, dia_vencimento, meio, conta_id, forma, competencia_inicio)
    values (l_cli2, 850, 10, 'ASAAS', l_ct_asaas, 'BOLETO', l_comp0) returning contrato_id into l_ctr_asaas;
    insert into honorario_contrato (cliente_id, valor, dia_vencimento, meio, conta_id, forma, competencia_inicio)
    values (l_cli3, 300, 10, 'STONE', l_ct_stone, 'PIX', l_comp0) returning contrato_id into l_ctr_stone;
    commit;

    confere('vencimento da competência = dia do contrato', pkg_honorario.vencimento(l_ctr_pix, l_comp0) = l_comp0 + 9);

    entrar('TESTE_HON_ASSIST');
    confere('assistente não gera cobrança (ORA-20218)',
        espera_erro('declare n number; begin n := pkg_honorario.gerar(' || l_ctr_pix || ', sysdate); end;', -20218));

    entrar('TESTE_HON_CONT');
    l_cob_pix := pkg_honorario.gerar(l_ctr_pix, l_comp0);
    l_c := cob(l_cob_pix);
    confere('Pix estático nasce em aberto com txid HON<id>',
            l_c.situacao = 'PENDENTE' and l_c.pix_txid = 'HON' || l_cob_pix and l_c.vencimento = l_comp0 + 9
            and l_c.valor = 1500 and l_c.conta_id is null and l_c.emitida_em is not null);
    confere('copia e cola do Pix estático com a chave do escritório',
            l_c.pix_copia_cola = pkg_pix_brcode.copia_e_cola('12345678000195', 'Escritório Silva', 'Porto Alegre', 1500, 'HON' || l_cob_pix)
            and pkg_honorario.pix_copia_cola(l_cob_pix) = l_c.pix_copia_cola);
    confere('evento GERADA', eventos(l_cob_pix, 'GERADA') = 1);
    confere('gerar de novo devolve a mesma cobrança', pkg_honorario.gerar(l_ctr_pix, l_comp0 + 5) = l_cob_pix);
    confere('competência antes do contrato é recusada (ORA-20214)',
        espera_erro('declare n number; begin n := pkg_honorario.gerar(' || l_ctr_pix
                    || ', add_months(trunc(sysdate, ''MM''), 0)); end;', -20214));

    ----------------------------------------------------------------------------
    -- 4. Asaas: emissão, cliente reaproveitado, recusa, sem resposta
    ----------------------------------------------------------------------------
    l_cob_as := pkg_honorario.gerar(l_ctr_asaas, l_comp0);
    confere('cobrança de provedor nasce A_EMITIR', cob(l_cob_as).situacao = 'A_EMITIR');

    nova_fila;
    resposta(200, '{"data":[]}');
    resposta(200, '{"id":"cus_000001","name":"Maria Produtora","cpfCnpj":"52998224725"}');
    resposta(200, '{"id":"pay_000001","customer":"cus_000001","status":"PENDING","billingType":"BOLETO","value":850,'
               || '"invoiceUrl":"https://sandbox.asaas.com/i/000001","bankSlipUrl":"https://sandbox.asaas.com/b/pdf/000001"}');
    resposta(200, '{"identificationField":"23793381286000000000000000000000000000000000000","nossoNumero":"1","barCode":"2379"}');
    pkg_honorario.emitir(l_cob_as);
    l_c := cob(l_cob_as);
    confere('Asaas: emitida (PENDENTE, pay_, cus_, boleto e linha digitável)',
            l_c.situacao = 'PENDENTE' and l_c.provedor_cobranca_id = 'pay_000001' and l_c.provedor_cliente_id = 'cus_000001'
            and l_c.url_pagamento = 'https://sandbox.asaas.com/b/pdf/000001'
            and l_c.linha_digitavel = '23793381286000000000000000000000000000000000000' and eventos(l_cob_as, 'EMITIDA') = 1);
    confere('Asaas: procura o cliente pelo CPF antes de criar',
            req('$[0].metodo') = 'GET' and req('$[0].caminho') = '/customers'
            and req('$[0].query') = 'cpfCnpj=52998224725&limit=1');
    confere('Asaas: cliente criado sem aviso do Asaas e com celular sem DDI',
            req('$[1].metodo') = 'POST' and req('$[1].corpo.cpfCnpj') = '52998224725'
            and req('$[1].corpo.notificationDisabled') = 'true' and req('$[1].corpo.mobilePhone') = '51999990004'
            and req('$[1].corpo.externalReference') = to_char(l_cli2));
    confere('Asaas: POST /payments com boleto, valor em reais, vencimento e referência',
            req('$[2].caminho') = '/payments' and req('$[2].corpo.billingType') = 'BOLETO'
            and to_number(req('$[2].corpo.value')) = 850 and req('$[2].corpo.dueDate') = to_char(l_comp0 + 9, 'YYYY-MM-DD')
            and req('$[2].corpo.externalReference') = to_char(l_cob_as));
    confere('Asaas: linha digitável em /payments/{id}/identificationField',
            req('$[3].caminho') = '/payments/pay_000001/identificationField');

    nova_fila;
    resposta(200, '{"id":"pay_000002","customer":"cus_000001","status":"PENDING","billingType":"PIX","value":50,'
               || '"invoiceUrl":"https://sandbox.asaas.com/i/000002"}');
    resposta(200, '{"encodedImage":"iVBORw0KGgo=","payload":"00020101021226820014br.gov.bcb.pix2560qrpix.example/qr/v2/000002520400005303986540550.005802BR5905TESTE6009SAO PAULO62070503***6304ABCD","expirationDate":"2027-12-31 23:59:59"}');
    l_av := pkg_honorario.gerar_avulsa(l_cli2, 'Consultoria avulsa', 50, trunc(sysdate) + 5, 'ASAAS', 'PIX');
    confere('avulsa usa a conta ativa do provedor', cob(l_av).conta_id = l_ct_asaas and cob(l_av).competencia is null);
    pkg_honorario.emitir(l_av);
    l_c := cob(l_av);
    confere('Asaas Pix: copia e cola e QR Code do Asaas',
            l_c.situacao = 'PENDENTE' and l_c.pix_copia_cola like '000201%' and dbms_lob.substr(l_c.pix_qrcode_base64, 100, 1) = 'iVBORw0KGgo='
            and l_c.url_pagamento = 'https://sandbox.asaas.com/i/000002');
    confere('Asaas: cliente da última cobrança reaproveitado (sem /customers)',
            qtd_req = 2 and req('$[0].caminho') = '/payments' and req('$[0].corpo.customer') = 'cus_000001'
            and req('$[1].caminho') = '/payments/pay_000002/pixQrCode');

    confere('avulsa com vencimento no passado é recusada (ORA-20214)',
        espera_erro('declare n number; begin n := pkg_honorario.gerar_avulsa(' || l_cli1
                    || q'[, 'X', 10, trunc(sysdate) - 1, 'ASAAS'); end;]', -20214));
    confere('avulsa pelo C6 ainda não disponível (ORA-20213)',
        espera_erro('declare n number; begin n := pkg_honorario.gerar_avulsa(' || l_cli1
                    || q'[, 'X', 10, trunc(sysdate) + 1, 'C6'); end;]', -20213));

    l_av2 := pkg_honorario.gerar_avulsa(l_cli1, 'Taxa extra', 100, trunc(sysdate) + 3, 'ASAAS', 'BOLETO');
    nova_fila;
    resposta(200, '{"data":[{"id":"cus_000009","name":"Cliente Um Ltda","cpfCnpj":"11444777000161"}]}');
    resposta(400, '{"errors":[{"code":"invalid_dueDate","description":"Data de vencimento inválida."}]}');
    pkg_honorario.emitir(l_av2);
    l_c := cob(l_av2);
    confere('Asaas recusou: ERRO_EMISSAO com a mensagem do Asaas (sem exceção)',
            l_c.situacao = 'ERRO_EMISSAO' and l_c.mensagem_erro like '%Data de vencimento inválida%'
            and eventos(l_av2, 'ERRO_EMISSAO') = 1 and req('$[1].caminho') = '/payments');

    nova_fila;
    pkg_honorario.emitir(l_av2);
    l_c := cob(l_av2);
    confere('Asaas sem resposta: ERRO_EMISSAO pedindo para conferir no painel',
            l_c.situacao = 'ERRO_EMISSAO' and l_c.mensagem_erro like '%não respondeu%' and l_c.mensagem_erro like '%painel do Asaas%');

    nova_fila;
    resposta(200, '{"data":[{"id":"cus_000009"}]}');
    resposta(200, '{"id":"pay_000003","customer":"cus_000009","status":"PENDING","billingType":"BOLETO","value":100,'
               || '"bankSlipUrl":"https://sandbox.asaas.com/b/pdf/000003"}');
    resposta(404);
    pkg_honorario.emitir(l_av2);
    l_c := cob(l_av2);
    confere('falha ao buscar a linha digitável não desfaz a emissão',
            l_c.situacao = 'PENDENTE' and l_c.provedor_cobranca_id = 'pay_000003' and l_c.linha_digitavel is null
            and l_c.mensagem_erro is null);
    nova_fila;
    resposta(200, '{"id":"pay_000003","status":"PENDING","billingType":"BOLETO","value":100,"bankSlipUrl":"https://sandbox.asaas.com/b/pdf/000003"}');
    resposta(200, '{"identificationField":"23790000000000000000000000000000000000000000003"}');
    entrar('TESTE_HON_ASSIST');
    pkg_honorario.atualizar(l_av2);
    l_c := cob(l_av2);
    confere('Atualizar (assistente pode) busca de novo a linha digitável',
            l_c.situacao = 'PENDENTE' and l_c.linha_digitavel = '23790000000000000000000000000000000000000000003'
            and l_c.consultada_em is not null and req('$[0].caminho') = '/payments/pay_000003');
    entrar('TESTE_HON_CONT');

    l_av3 := pkg_honorario.gerar_avulsa(l_cli1, 'Vencimento teste', 10, trunc(sysdate), 'ASAAS', 'PIX');
    update honorario_cobranca set vencimento = trunc(sysdate) - 1 where cobranca_id = l_av3;
    nova_fila;
    pkg_honorario.emitir(l_av3);
    l_c := cob(l_av3);
    confere('vencimento que já passou não vai ao provedor (ERRO_EMISSAO, sem chamada)',
            l_c.situacao = 'ERRO_EMISSAO' and l_c.mensagem_erro like '%já passou%' and qtd_req = 0);
    pkg_honorario.cancelar(l_av3, 'Gerada por engano');
    l_c := cob(l_av3);
    confere('cancelar cobrança que nunca foi ao provedor (sem chamada)',
            l_c.situacao = 'CANCELADO' and l_c.cancelada_em is not null and l_c.motivo_cancelamento = 'Gerada por engano'
            and qtd_req = 0 and eventos(l_av3, 'CANCELADA') = 1);
    commit;

    ----------------------------------------------------------------------------
    -- 5. Avisos do Asaas
    ----------------------------------------------------------------------------
    sistema;
    update honorario_conta
       set aviso_segredo_hash = (select rawtohex(standard_hash(c_segredo, 'SHA256')) from dual)
     where conta_id = l_ct_asaas;
    commit;

    l_txt := '{"id":"evt_honteste_000001","event":"PAYMENT_RECEIVED","dateCreated":"2026-12-01 10:00:00",'
          || '"payment":{"id":"pay_000002","status":"RECEIVED","value":50}}';
    begin
        l_aviso := pkg_honorario.receber_aviso('asaas', l_token_as, l_txt, 'outro-segredo');
        confere('aviso do Asaas com asaas-access-token errado é recusado (ORA-20219)', false);
    exception
        when others then
            confere('aviso do Asaas com asaas-access-token errado é recusado (ORA-20219)', sqlcode = -20219);
    end;
    l_aviso := pkg_honorario.receber_aviso('asaas', l_token_as, l_txt, c_segredo);
    l_a := aviso(l_aviso);
    confere('aviso gravado: conta, escritório, evento, referência e cobrança',
            l_a.situacao = 'RECEBIDO' and l_a.conta_id = l_ct_asaas and l_a.escritorio_id = l_esc
            and l_a.evento = 'PAYMENT_RECEIVED' and l_a.referencia = 'pay_000002' and l_a.cobranca_id = l_av);
    confere('o aviso sozinho não marca nada como pago', cob(l_av).situacao = 'PENDENTE');

    nova_fila;
    resposta(200, '{"id":"pay_000002","status":"RECEIVED","value":50,"netValue":49.01,"billingType":"PIX",'
               || '"paymentDate":"2026-12-01","clientPaymentDate":"2026-12-01"}');
    pkg_honorario.processar_avisos(l_aviso);
    l_c := cob(l_av);
    confere('releitura do Asaas: PAGO com data, valor, taxa, líquido e forma',
            l_c.situacao = 'PAGO' and l_c.pago_em = date '2026-12-01' and l_c.valor_pago = 50 and l_c.taxa = 0.99
            and l_c.valor_liquido = 49.01 and l_c.forma_pagamento = 'PIX' and l_c.baixa_manual = 'N');
    l_a := aviso(l_aviso);
    confere('aviso PROCESSADO e evento AVISO na linha do tempo',
            l_a.situacao = 'PROCESSADO' and l_a.tentativas = 1
            and qtd('select count(*) from honorario_evento where cobranca_id = ' || l_av
                    || ' and tipo = ''AVISO'' and aviso_id = ' || l_aviso || ' and situacao_para = ''PAGO''') = 1);

    l_id := pkg_honorario.receber_aviso('asaas', rpad('0', 64, '0'), l_txt, c_segredo);
    confere('rota desconhecida: nulo e aviso IGNORADO sem escritório',
            l_id is null and qtd(q'[select count(*) from honorario_aviso where escritorio_id is null and situacao = 'IGNORADO'
                                     and json_value(corpo, '$.id') = 'evt_honteste_000001']') = 1);
    l_id := pkg_honorario.receber_aviso('asaas', l_token_as,
                '{"id":"evt_honteste_000002","event":"PAYMENT_RECEIVED","payment":{"id":"pay_999999"}}', c_segredo);
    confere('cobrança desconhecida: aviso IGNORADO no escritório', aviso(l_id).situacao = 'IGNORADO' and aviso(l_id).escritorio_id = l_esc);
    begin
        l_id := pkg_honorario.receber_aviso('asaas', l_token_as, 'não é json', c_segredo);
        confere('aviso que não é JSON é recusado (ORA-20214)', false);
    exception
        when others then
            confere('aviso que não é JSON é recusado (ORA-20214)', sqlcode = -20214);
    end;
    confere('provedor desconhecido na rota: nulo, nada gravado',
            pkg_honorario.receber_aviso('paypal', l_token_as, l_txt) is null);

    l_aviso2 := pkg_honorario.receber_aviso('asaas', l_token_as,
                    '{"id":"evt_honteste_000003","event":"PAYMENT_OVERDUE","payment":{"id":"pay_000001"}}', c_segredo);
    nova_fila;
    pkg_honorario.processar_avisos(l_aviso2);
    l_a := aviso(l_aviso2);
    confere('releitura sem resposta: aviso continua RECEBIDO para nova tentativa',
            l_a.situacao = 'RECEBIDO' and l_a.tentativas = 1 and l_a.mensagem like '%não respondeu%');
    resposta(200, '{"id":"pay_000001","status":"OVERDUE","value":850,"billingType":"BOLETO"}');
    pkg_honorario.processar_avisos(l_aviso2);
    confere('segunda tentativa: aviso PROCESSADO e cobrança VENCIDO',
            aviso(l_aviso2).situacao = 'PROCESSADO' and aviso(l_aviso2).tentativas = 2 and cob(l_cob_as).situacao = 'VENCIDO');
    confere('processar todos os avisos com a simulação ligada exige o aviso (ORA-20218)',
        espera_erro('begin pkg_honorario.processar_avisos; end;', -20218));

    ----------------------------------------------------------------------------
    -- 6. Stone: Pix, consulta, recusa e reemissão, boleto, link, cancelamento
    ----------------------------------------------------------------------------
    entrar('TESTE_HON_CONT');
    l_cob_st := pkg_honorario.gerar(l_ctr_stone, l_comp0);
    nova_fila;
    resposta(200, '{"id":"or_000001","code":"HON-1","amount":30000,"status":"pending","closed":true,'
               || '"charges":[{"id":"ch_000001","amount":30000,"status":"pending","payment_method":"pix",'
               || '"last_transaction":{"status":"waiting_payment","transaction_type":"pix",'
               || '"qr_code":"00020101021226850014br.gov.bcb.pix2563pix.stone.example/qr/000001520400005303986540530000.005802BR5905STONE6009SAO PAULO62070503***6304ABCD",'
               || '"qr_code_url":"https://api.pagar.me/core/v5/transactions/tran_000001/qrcode?payment_method=pix"}}]}');
    pkg_honorario.emitir(l_cob_st);
    l_c := cob(l_cob_st);
    confere('Stone Pix: emitida com or_, copia e cola e URL do QR Code',
            l_c.situacao = 'PENDENTE' and l_c.provedor_cobranca_id = 'or_000001' and l_c.pix_copia_cola like '000201%'
            and l_c.pix_qrcode_url like 'https://api.pagar.me/%');
    confere('Stone: POST /orders com Idempotency-key da cobrança',
            req('$[0].servico') = 'STONE' and req('$[0].metodo') = 'POST' and req('$[0].caminho') = '/orders'
            and req('$[0].idempotencia') = l_c.chave_idempotencia);
    confere('Stone: pedido fechado, Pix, valor em centavos e CNPJ do cliente',
            req('$[0].corpo.payments[0].payment_method') = 'pix' and to_number(req('$[0].corpo.items[0].amount')) = 30000
            and req('$[0].corpo.customer.document') = '11222333000181' and req('$[0].corpo.customer.type') = 'company'
            and req('$[0].corpo.closed') = 'true' and to_number(req('$[0].corpo.payments[0].pix.expires_in')) >= 3600);

    nova_fila;
    resposta(200, '{"id":"or_000001","status":"paid","charges":[{"id":"ch_000001","status":"paid","payment_method":"pix",'
               || '"paid_at":"2027-01-09T13:00:00Z","paid_amount":30000,"last_transaction":{"status":"paid","transaction_type":"pix"}}]}');
    pkg_honorario.atualizar(l_cob_st);
    l_c := cob(l_cob_st);
    confere('Stone consulta: PAGO com data (fuso de São Paulo), valor em reais e forma',
            l_c.situacao = 'PAGO' and l_c.pago_em = date '2027-01-09' and l_c.valor_pago = 300 and l_c.forma_pagamento = 'PIX'
            and req('$[0].caminho') = '/orders/or_000001' and eventos(l_cob_st, 'CONSULTA') = 1);
    confere('cancelar cobrança paga é recusado (ORA-20217)',
        espera_erro('begin pkg_honorario.cancelar(' || l_cob_st || ', ''x''); end;', -20217));

    l_st2 := pkg_honorario.gerar_avulsa(l_cli3, 'Stone avulsa', 120, trunc(sysdate) + 7, 'STONE', 'BOLETO');
    nova_fila;
    resposta(200, '{"id":"or_000002","status":"failed","charges":[{"id":"ch_000002","status":"failed","payment_method":"boleto",'
               || '"last_transaction":{"status":"failed"}}]}');
    pkg_honorario.emitir(l_st2);
    l_c := cob(l_st2);
    confere('Stone failed: ERRO_EMISSAO guardando o pedido recusado',
            l_c.situacao = 'ERRO_EMISSAO' and l_c.provedor_cobranca_id = 'or_000002' and l_c.mensagem_erro like '%failed%');
    l_txt2 := l_c.chave_idempotencia;
    nova_fila;
    resposta(200, '{"id":"or_000003","status":"pending","charges":[{"id":"ch_000003","status":"pending","payment_method":"boleto",'
               || '"last_transaction":{"status":"generated","line":"34191090080000000000000000000000000000000000000",'
               || '"pdf":"https://api.pagar.me/core/v5/transactions/tran_000003/pdf"}}]}');
    pkg_honorario.emitir(l_st2);
    l_c := cob(l_st2);
    confere('reemissão: pedido novo com outra chave de idempotência, boleto e linha',
            l_c.situacao = 'PENDENTE' and l_c.provedor_cobranca_id = 'or_000003' and l_c.chave_idempotencia <> l_txt2
            and req('$[0].idempotencia') = l_c.chave_idempotencia and req('$[0].corpo.payments[0].payment_method') = 'boleto'
            and req('$[0].corpo.payments[0].boleto.type') = 'DM'
            and l_c.linha_digitavel = '34191090080000000000000000000000000000000000000'
            and l_c.url_pagamento = 'https://api.pagar.me/core/v5/transactions/tran_000003/pdf');
    nova_fila;
    resposta(200, '{"id":"or_000003","status":"pending","charges":[{"id":"ch_000003","status":"pending","payment_method":"boleto"}]}');
    resposta(200, '{"id":"ch_000003","status":"canceled"}');
    pkg_honorario.cancelar(l_st2, 'Cliente pagou em dinheiro');
    confere('Stone cancelar: relê o pedido e cancela a cobrança aberta',
            cob(l_st2).situacao = 'CANCELADO' and req('$[1].metodo') = 'DELETE' and req('$[1].caminho') = '/charges/ch_000003');

    l_st3 := pkg_honorario.gerar_avulsa(l_cli3, 'Stone link', 80, trunc(sysdate) + 7, 'STONE', 'LINK');
    nova_fila;
    resposta(200, '{"id":"or_000004","status":"pending","charges":[],'
               || '"checkouts":[{"id":"chk_000004","payment_url":"https://payment-link.stone.example/chk_000004"}]}');
    pkg_honorario.emitir(l_st3);
    confere('Stone link: checkout com Pix, boleto e cartão e URL de pagamento',
            cob(l_st3).situacao = 'PENDENTE' and cob(l_st3).url_pagamento = 'https://payment-link.stone.example/chk_000004'
            and req('$[0].corpo.payments[0].payment_method') = 'checkout'
            and to_number(req('$[0].corpo.payments[0].amount')) = 8000);
    nova_fila;
    resposta(200, '{"id":"or_000004","status":"pending","charges":[]}');
    pkg_honorario.atualizar(l_st3);
    confere('link sem pagamento continua em aberto (sem evento)',
            cob(l_st3).situacao = 'PENDENTE' and eventos(l_st3, 'CONSULTA') = 0);
    resposta(200, '{"id":"or_000004","status":"paid","charges":[{"id":"ch_000004","status":"paid"}]}');
    confere('cancelar quando a Stone já recebeu é recusado (ORA-20217)',
        espera_erro('begin pkg_honorario.cancelar(' || l_st3 || ', ''x''); end;', -20217));
    commit;

    -- aviso da Stone: rota pelo token, sem cabeçalho
    sistema;
    l_aviso := pkg_honorario.receber_aviso('stone', l_token_st,
                   '{"id":"evt_honteste_000004","type":"order.paid","created_at":"2026-12-01T12:00:00Z","data":{"id":"or_000004","status":"paid"}}');
    confere('aviso da Stone acha o pedido (order.*)', aviso(l_aviso).cobranca_id = l_st3 and aviso(l_aviso).evento = 'order.paid');
    nova_fila;
    resposta(200, '{"id":"or_000004","status":"paid","charges":[{"id":"ch_000004","status":"paid","payment_method":"credit_card",'
               || '"paid_at":"2026-12-01T02:30:00Z","paid_amount":8000}]}');
    pkg_honorario.processar_avisos(l_aviso);
    l_c := cob(l_st3);
    confere('releitura da Stone pelo aviso: PAGO no cartão, data no fuso de São Paulo',
            l_c.situacao = 'PAGO' and l_c.forma_pagamento = 'CARTAO_CREDITO' and l_c.valor_pago = 80
            and l_c.pago_em = date '2026-11-30' and aviso(l_aviso).situacao = 'PROCESSADO');

    ----------------------------------------------------------------------------
    -- 7. Baixa manual
    ----------------------------------------------------------------------------
    entrar('TESTE_HON_ASSIST');
    confere('assistente não dá baixa (ORA-20218)',
        espera_erro('begin pkg_honorario.dar_baixa(' || l_cob_pix || ', trunc(sysdate), 1500); end;', -20218));
    entrar('TESTE_HON_CONT');
    confere('baixa com data futura é recusada (ORA-20214)',
        espera_erro('begin pkg_honorario.dar_baixa(' || l_cob_pix || ', trunc(sysdate) + 1, 1500); end;', -20214));
    pkg_honorario.dar_baixa(l_cob_pix, trunc(sysdate), 1500, 'PIX', 'Conferido no extrato');
    l_c := cob(l_cob_pix);
    confere('baixa manual do Pix estático',
            l_c.situacao = 'PAGO' and l_c.baixa_manual = 'S' and l_c.baixa_por = 'TESTE_HON_CONT' and l_c.valor_liquido = 1500
            and l_c.baixa_observacao = 'Conferido no extrato' and eventos(l_cob_pix, 'BAIXA_MANUAL') = 1);
    confere('segunda baixa é recusada (ORA-20217)',
        espera_erro('begin pkg_honorario.dar_baixa(' || l_cob_pix || ', trunc(sysdate), 1500); end;', -20217));
    confere('cancelar sem motivo é recusado (ORA-20214)',
        espera_erro('begin pkg_honorario.cancelar(' || l_cob_pix || ', null); end;', -20214));
    pkg_honorario.desfazer_baixa(l_cob_pix, 'Lançado no cliente errado');
    l_c := cob(l_cob_pix);
    confere('desfazer a baixa volta para em aberto e limpa o pagamento',
            l_c.situacao = 'PENDENTE' and l_c.baixa_manual = 'N' and l_c.pago_em is null and l_c.valor_pago is null
            and eventos(l_cob_pix, 'BAIXA_DESFEITA') = 1);

    pkg_honorario.dar_baixa(l_cob_as, trunc(sysdate), 850, 'DINHEIRO');
    nova_fila;
    resposta(200, '{"id":"pay_000001","status":"OVERDUE","value":850,"billingType":"BOLETO"}');
    pkg_honorario.atualizar(l_cob_as);
    l_c := cob(l_cob_as);
    confere('a releitura do provedor não desfaz a baixa manual',
            l_c.situacao = 'PAGO' and l_c.baixa_manual = 'S' and l_c.forma_pagamento = 'DINHEIRO' and l_c.valor_pago = 850);
    commit;

    ----------------------------------------------------------------------------
    -- 8. Isolamento
    ----------------------------------------------------------------------------
    entrar('TESTE_HON_B');
    select count(*) into l_id from honorario_cobranca;
    confere('B não vê as cobranças de A', l_id = 0);
    confere('B não emite cobrança de A (ORA-20214, não encontrada)',
        espera_erro('begin pkg_honorario.emitir(' || l_cob_st || '); end;', -20214));
    confere('B não gera cobrança do contrato de A (ORA-20214)',
        espera_erro('declare n number; begin n := pkg_honorario.gerar(' || l_ctr_pix || ', sysdate); end;', -20214));
    confere('B não testa a conta de A (ORA-20214)',
        espera_erro('declare b boolean; begin b := pkg_honorario.testar_conta(' || l_ct_asaas || '); end;', -20214));
    confere('B não vê a URL do aviso da conta de A (ORA-20214)',
        espera_erro('declare x varchar2(4000); begin x := pkg_honorario.url_aviso(' || l_ct_asaas || '); end;', -20214));

    ----------------------------------------------------------------------------
    -- 9. Rotina diária e conferência das pendentes
    ----------------------------------------------------------------------------
    sistema;
    confere('rotina com a simulação ligada exige o escritório (ORA-20218)',
        espera_erro('begin pkg_honorario.rotina_diaria; end;', -20218));
    nova_fila;
    -- dia 5 da competência +3: os 3 contratos (dia 10) entram na janela de 10 dias
    resposta(200, '{"id":"pay_000010","customer":"cus_000001","status":"PENDING","billingType":"BOLETO","value":850,'
               || '"bankSlipUrl":"https://sandbox.asaas.com/b/pdf/000010"}');
    resposta(200, '{"identificationField":"23790000000000000000000000000000000000000000010"}');
    resposta(200, '{"id":"or_000010","status":"pending","charges":[{"id":"ch_000010","status":"pending","payment_method":"pix",'
               || '"last_transaction":{"qr_code":"000201010212stone10","qr_code_url":"https://api.pagar.me/qr/10"}}]}');
    pkg_honorario.rotina_diaria(l_comp3 + 4, l_esc);
    confere('rotina gerou as 3 cobranças da competência',
            qtd('select count(*) from honorario_cobranca where escritorio_id = ' || l_esc
                || ' and competencia = date ''' || to_char(l_comp3, 'YYYY-MM-DD') || '''') = 3);
    confere('rotina emitiu no Asaas (cliente reaproveitado) e na Stone',
            qtd('select count(*) from honorario_cobranca where escritorio_id = ' || l_esc
                || q'[ and provedor_cobranca_id in ('pay_000010', 'or_000010') and situacao = 'PENDENTE']') = 2
            and qtd_req = 3 and req('$[0].caminho') = '/payments' and req('$[2].caminho') = '/orders');
    confere('rotina marcou VENCIDO o Pix estático sem baixa',
            cob(l_cob_pix).situacao = 'VENCIDO' and eventos(l_cob_pix, 'SITUACAO') = 1);
    nova_fila;
    pkg_honorario.rotina_diaria(l_comp3 + 4, l_esc);
    confere('rodar de novo não duplica nem chama o provedor',
            qtd('select count(*) from honorario_cobranca where escritorio_id = ' || l_esc
                || ' and competencia = date ''' || to_char(l_comp3, 'YYYY-MM-DD') || '''') = 3 and qtd_req = 0);
    select cobranca_id into l_id
      from honorario_cobranca where contrato_id = l_ctr_pix and competencia = l_comp3;
    pkg_honorario.cancelar(l_id, 'Cliente encerrou em dinheiro');
    commit;
    pkg_honorario.rotina_diaria(l_comp3 + 4, l_esc);
    confere('competência cancelada não é recriada pela rotina',
            qtd('select count(*) from honorario_cobranca where contrato_id = ' || l_ctr_pix
                || ' and competencia = date ''' || to_char(l_comp3, 'YYYY-MM-DD') || '''') = 1);

    update honorario_cobranca set consultada_em = systimestamp where escritorio_id = l_esc;
    update honorario_cobranca set consultada_em = systimestamp - interval '1' day
     where escritorio_id = l_esc and provedor_cobranca_id = 'pay_000010';
    commit;
    nova_fila;
    resposta(200, '{"id":"pay_000010","status":"CONFIRMED","value":850,"netValue":845.5,"billingType":"BOLETO","confirmedDate":"'
               || to_char(sysdate, 'YYYY-MM-DD') || '"}');
    pkg_honorario.consultar_pendentes(l_esc);
    confere('conferência relê só a pendente sem consulta recente (PAGO)',
            qtd_req = 1 and qtd(q'[select count(*) from honorario_cobranca where provedor_cobranca_id = 'pay_000010'
                                    and situacao = 'PAGO' and taxa = 4.5]') = 1);

    ----------------------------------------------------------------------------
    -- 10. Regras pequenas, inativação da conta
    ----------------------------------------------------------------------------
    confere('rótulo da situação', pkg_honorario.situacao_label('A_EMITIR') = 'A emitir'
            and pkg_honorario.situacao_label('ERRO_EMISSAO') = 'Erro na emissão');
    confere('static ID da credencial', pkg_honorario.credencial_static_id(7) = 'HON_7');

    entrar('TESTE_HON_ADMIN');
    confere('apagar a chave de conta ativa é recusado (ORA-20217)',
        espera_erro('begin pkg_honorario.apagar_credencial(' || l_ct_asaas || '); end;', -20217));
    pkg_honorario.inativar_conta(l_ct_asaas);
    pkg_honorario.apagar_credencial(l_ct_asaas);
    l_k := conta(l_ct_asaas);
    confere('conta inativada e sem chave', l_k.situacao = 'INATIVA' and l_k.padrao = 'N' and l_k.credencial is null
            and l_k.chave_final is null and l_k.aviso_segredo_hash is null);
    confere('avulsa no Asaas sem conta ativa é recusada (ORA-20213)',
        espera_erro('declare n number; begin n := pkg_honorario.gerar_avulsa(' || l_cli1
                    || q'[, 'X', 10, trunc(sysdate) + 1, 'ASAAS'); end;]', -20213));
    commit;

    ----------------------------------------------------------------------------
    -- Limpeza
    ----------------------------------------------------------------------------
    sistema;
    pkg_honorario.simular_http(false);
    if l_tinha_base then gravar_base(l_base_antes);
    else delete from rtc_config where chave = pkg_rtc_config.c_honorario_aviso_base_url; commit; end if;
    limpar;

    if l_falhas = 0 then
        dbms_output.put_line('fase2_honorarios: SUCESSO');
    else
        raise_application_error(-20999, 'fase2_honorarios: ' || l_falhas || ' falha(s)');
    end if;
exception
    when others then
        dbms_output.put_line('Erro: ' || sqlerrm || chr(10) || dbms_utility.format_error_backtrace);
        rollback;
        pkg_ecloud_ctx.definir_contexto_sistema;
        pkg_honorario.simular_http(false);
        if l_tinha_base then gravar_base(l_base_antes);
        else delete from rtc_config where chave = pkg_rtc_config.c_honorario_aviso_base_url; commit; end if;
        limpar;
        raise;
end;
/
