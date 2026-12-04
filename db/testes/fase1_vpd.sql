--------------------------------------------------------------------------------
-- testes/fase1_vpd.sql
-- Teste do isolamento multi-escritório (VPD) e das constraints principais.
-- Cria dados de teste com prefixo de CNPJ fictício, verifica e APAGA tudo no
-- final (rollback). Não deixa resíduo (as falhas de link mágico, gravadas em
-- transação autônoma, são apagadas no fim).
--
-- Executar conectado como o schema da aplicação:
--   SQL> @db/testes/fase1_vpd.sql
-- Resultado esperado: todas as linhas "OK" e "fase1_vpd: SUCESSO".
--------------------------------------------------------------------------------
set serveroutput on
-- Outro script rodado antes na mesma sessão pode deixar a transação aberta
-- (ROLLBACK TO SAVEPOINT não a encerra) e o ALTER SESSION de DML paralelo
-- daria ORA-12841: encerra antes (desfaz só o que ficou pendente).
rollback;
-- ADB: sem paralelismo nesta sessão (nos serviços _high/_medium a sessão pode
-- ficar parada em "resmgr:pq queued"; o ideal é o serviço _tp).
alter session disable parallel query;
alter session disable parallel dml;
set define off

declare
    l_esc_a   number;
    l_esc_b   number;
    l_cli_a   number;
    l_cli_b   number;
    l_sim_a   number;
    -- módulo A (produtor rural)
    l_pf_a    number;
    l_pf_b    number;
    l_imo_a   number;
    l_cc_a    number;
    l_cta_a   number;
    l_cta_b   number;
    l_cat_a   number;
    l_lan_a   number;
    l_lay_a   number;
    l_imp_a   number;
    l_ite_a   number;
    l_reg_a   number;
    -- vitrine do login (anúncios e depoimentos)
    l_dep_a   number;
    l_dep_b   number;
    l_anu     number;
    -- autocadastro e assinatura (01d_tabelas_assinatura.sql)
    l_plano   number;
    l_ass_a   number;
    l_ass_b   number;
    l_fat_a   number;
    l_fat_b   number;
    l_aviso   number;
    l_tok_a   number;
    l_usu_a   number;
    l_ver     number;
    -- NFS-e Nacional pela Focus NFe (01f_tabelas_nfsen.sql)
    l_emi_a   number;
    l_emi_b   number;
    l_emc_a   number;
    l_nfs_a   number;
    l_nfs_b   number;
    l_avi     number;
    type t_nomes is table of varchar2(30);
    -- protocolo e portal do cliente (01g_tabelas_protocolo.sql)
    l_cli_a2  number;
    l_ast_a   number;
    l_ast_int number;
    l_por_a   number;
    l_pro_1   number;
    l_pro_4   number;
    l_pro_2   number;
    l_pro_b   number;
    l_int_1   number;
    l_lnk     number;
    -- cobrança de honorários (01i_tabelas_honorarios.sql)
    l_hct_a   number;
    l_hct_a2  number;
    l_hct_b   number;
    l_hctr_a  number;
    l_hctr_p  number;
    l_hctr_b  number;
    l_hcob_a  number;
    l_hcob_p  number;
    l_hcob_b  number;
    l_hcob_a2 number;
    l_hav     number;
    l_tabelas_honorario t_nomes := t_nomes(
        'HONORARIO_CONTA','HONORARIO_CONTRATO','HONORARIO_COBRANCA','HONORARIO_EVENTO','HONORARIO_AVISO');
    -- chat interno (01j_tabelas_chat.sql)
    l_cu_a    number;   -- teste_contador_a
    l_cu_a2   number;   -- TESTE_CHAT_A2 (assistente de A)
    l_cu_a3   number;   -- TESTE_CHAT_A3 (contador de A)
    l_cu_por  number;   -- teste_portal_a (cliente)
    l_cu_b    number;   -- TESTE_ADMIN_B
    l_cnv_d   number;   -- conversa direta A x A2
    l_cnv_g   number;   -- grupo A, A3 (A2 entra depois)
    l_cmsg_1  number;
    l_cmsg_2  number;
    l_canx    number;
    l_cseq    number;
    l_cmemb   varchar2(4000);
    -- conversa com cliente (tipo CLIENTE)
    l_cu_por2 number;   -- TESTE_CHAT_POR2 (portal do outro cliente de A)
    l_cnv_c   number;   -- conversa do cliente A com o escritório A
    l_cmsg_c  number;   -- mensagem do cliente
    l_cmsg_e  number;   -- resposta da equipe
    l_lnk2    number;
    c_token2  constant varchar2(64) := rpad('cd', 64, 'e1');
    l_tabelas_chat t_nomes := t_nomes(
        'CHAT_CONVERSA','CHAT_PARTICIPANTE','CHAT_MENSAGEM','CHAT_ANEXO','CHAT_PRESENCA');
    -- token fictício do link mágico (64 hex); a tabela só guarda o SHA-256
    c_token   constant varchar2(64) := rpad('ab', 64, 'c0');
    l_tabelas_protocolo t_nomes := t_nomes(
        'PROTOCOLO_ASSUNTO','PROTOCOLO_NUMERACAO','PROTOCOLO','PROTOCOLO_INTERACAO',
        'PROTOCOLO_ARQUIVO','PROTOCOLO_LINK','PROTOCOLO_NOTIFICACAO');
    -- tabelas de negócio que o portal do cliente nunca enxerga
    l_fechadas_portal t_nomes := t_nomes(
        'SIMULACAO','DANFSE','RTC_CHAMADA_LOG','ASSINATURA','ASSINATURA_FATURA','NFSEN_EMITENTE',
        'NFSEN_NOTA','USUARIO_SENHA_TOKEN','LIVRO_CAIXA','CONTA_BANCARIA','IMOVEL_RURAL');
    l_tabelas_rurais t_nomes := t_nomes(
        'IMOVEL_RURAL','IMOVEL_CONTRAPARTE','CENTRO_CUSTO','CONTA_BANCARIA',
        'CATEGORIA_CAIXA','LIVRO_CAIXA','EXTRATO_LAYOUT_CSV','EXTRATO_IMPORTACAO',
        'EXTRATO_ITEM','CONCILIACAO','REGRA_CONCILIACAO','LCDPR_ARQUIVO');
    l_tabelas_assinatura t_nomes := t_nomes(
        'ASSINATURA','ASSINATURA_FATURA','ASSINATURA_WEBHOOK','USUARIO_SENHA_TOKEN',
        'CADASTRO_VERIFICACAO');
    l_tabelas_nfsen t_nomes := t_nomes('NFSEN_EMITENTE','NFSEN_NOTA','NFSEN_AVISO');

    l_qtd     number;
    l_falhas  number := 0;

    function contar(p_tabela in varchar2) return number is
        l_n number;
    begin
        execute immediate 'select count(*) from ' || p_tabela into l_n;
        return l_n;
    end contar;

    procedure confere(p_desc in varchar2, p_ok in boolean) is
    begin
        dbms_output.put_line(case when p_ok then 'OK    ' else 'FALHA ' end || p_desc);
        if not p_ok then l_falhas := l_falhas + 1; end if;
    end confere;

    -- USAR_LINK conta as falhas em transação autônoma (sobrevivem ao
    -- rollback): apaga as dos IPs de teste, também de forma autônoma.
    procedure limpar_falhas_link is
        pragma autonomous_transaction;
    begin
        delete from protocolo_link_falha where ip in ('198.51.100.7', '203.0.113.9');
        commit;
    end limpar_falhas_link;

    function espera_erro(p_sql in varchar2, p_ora in number) return boolean is
    begin
        execute immediate p_sql;
        return false;
    exception
        when others then
            return sqlcode = p_ora;
    end espera_erro;
begin
    savepoint inicio_teste;
    limpar_falhas_link;

    ----------------------------------------------------------------------------
    -- Preparação: contexto de sistema enxerga e grava em qualquer escritório
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto_sistema;

    insert into escritorio (cnpj, razao_social, uf, municipio_ibge)
    values ('11.222.333/0001-81', 'Escritório A Teste', 'rs', 4314902)
    returning escritorio_id into l_esc_a;

    insert into escritorio (cnpj, razao_social, uf, municipio_ibge)
    values ('12ABC34501DE35', 'Escritório B Teste', 'SP', 3550308)
    returning escritorio_id into l_esc_b;

    insert into usuario (escritorio_id, username, nome, email, perfil)
    values (l_esc_a, 'teste_contador_a', 'Contador A', 'A@TESTE.LOCAL', 'CONTADOR');
    insert into usuario (escritorio_id, username, nome, email, perfil)
    values (l_esc_b, 'TESTE_ADMIN_B', 'Admin B', 'b@teste.local', 'ADMINISTRADOR');
    insert into usuario (escritorio_id, username, nome, email, perfil, admin_plataforma)
    values (l_esc_a, 'TESTE_PLATAFORMA', 'Admin Plataforma', 'p@teste.local', 'ADMINISTRADOR', 'S');
    insert into usuario (escritorio_id, username, nome, email, perfil, ativo)
    values (l_esc_a, 'TESTE_INATIVO', 'Inativo', 'i@teste.local', 'ASSISTENTE', 'N');

    insert into cliente (escritorio_id, cnpj, razao_social, uf, municipio_ibge, regime)
    values (l_esc_a, '11444777000161', 'Cliente do A', 'RS', 4314902, 'REGULAR')
    returning cliente_id into l_cli_a;
    insert into cliente (escritorio_id, cnpj, razao_social, uf, municipio_ibge, regime, crt)
    values (l_esc_b, '11444777000161', 'Cliente do B (mesmo CNPJ, outro escritório)', 'SP', 3550308, 'SIMPLES', '1')
    returning cliente_id into l_cli_b;

    select count(*) into l_qtd from escritorio
     where escritorio_id = l_esc_a and cnpj = '11222333000181' and uf = 'RS';
    confere('trigger normaliza CNPJ e UF', l_qtd = 1);
    select count(*) into l_qtd from usuario
     where username = 'TESTE_CONTADOR_A' and email = 'a@teste.local';
    confere('trigger normaliza USERNAME e EMAIL', l_qtd = 1);

    ----------------------------------------------------------------------------
    -- Usuário do escritório A
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto('teste_contador_a');
    confere('contexto A: escritório = A', pkg_ecloud_ctx.escritorio_id = l_esc_a);
    confere('contexto A: perfil CONTADOR', pkg_ecloud_ctx.tem_perfil('ADMINISTRADOR, CONTADOR'));
    confere('contexto A: não é ASSISTENTE', not pkg_ecloud_ctx.tem_perfil('ASSISTENTE'));

    select count(*) into l_qtd from cliente;
    confere('A vê apenas 1 cliente', l_qtd = 1);
    select count(*) into l_qtd from cliente where cliente_id = l_cli_b;
    confere('A não vê cliente de B', l_qtd = 0);
    select count(*) into l_qtd from escritorio;
    confere('A vê apenas o próprio escritório', l_qtd = 1);
    select count(*) into l_qtd from usuario where username = 'TESTE_ADMIN_B';
    confere('A não vê usuários de B', l_qtd = 0);

    -- insert sem ESCRITORIO_ID: recebe o do contexto
    insert into simulacao (cliente_id, regime, versao_leiaute, dh_fato_gerador, uf, municipio_ibge)
    values (l_cli_a, 'REGULAR', '1.0.0', timestamp '2027-03-10 10:00:00 -03:00', 'RS', 4314902)
    returning simulacao_id into l_sim_a;
    select count(*) into l_qtd from simulacao where simulacao_id = l_sim_a and escritorio_id = l_esc_a;
    confere('simulação herdou ESCRITORIO_ID do contexto', l_qtd = 1);

    insert into simulacao_item (simulacao_id, numero, ncm, cst, cclasstrib, base_calculo, quantidade, unidade)
    values (l_sim_a, 1, '10063021', '200', '200003', 100, 20, 'kg');
    select count(*) into l_qtd from simulacao_item where simulacao_id = l_sim_a and unidade = 'KG';
    confere('item gravado e unidade normalizada', l_qtd = 1);

    -- tentativa de gravar no escritório B (update_check)
    confere('A não insere cliente em B (ORA-28115)',
        espera_erro('insert into cliente (escritorio_id, cnpj, razao_social, uf, municipio_ibge, regime) values ('
                    || l_esc_b || q'[, '11222333000181', 'Invasor', 'SP', 3550308, 'REGULAR')]', -28115));
    -- update em linha de B não acha nada
    update cliente set razao_social = 'alterado' where cliente_id = l_cli_b;
    confere('A não altera cliente de B (0 linhas)', sql%rowcount = 0);
    -- simulação apontando para cliente de B (FK composta cliente_id+escritorio_id)
    confere('A não cria simulação para cliente de B (ORA-02291)',
        espera_erro('insert into simulacao (cliente_id, regime, versao_leiaute, dh_fato_gerador, uf, municipio_ibge) values ('
                    || l_cli_b || q'[, 'REGULAR', '1.0.0', systimestamp, 'SP', 3550308)]', -2291));

    -- constraints de contrato
    confere('NCM e NBS juntos são rejeitados (ORA-02290)',
        espera_erro('insert into simulacao_item (simulacao_id, numero, ncm, nbs, cst, cclasstrib) values ('
                    || l_sim_a || q'[, 2, '10063021', '122011200', '200', '200003')]', -2290));
    confere('Simulação REGULAR sem município é rejeitada (ORA-02290)',
        espera_erro('insert into simulacao (cliente_id, regime, versao_leiaute, dh_fato_gerador, uf) values ('
                    || l_cli_a || q'[, 'REGULAR', '1.0.0', systimestamp, 'RS')]', -2290));
    confere('CNPJ com formato inválido é rejeitado (ORA-02290)',
        espera_erro(q'[insert into cliente (cnpj, razao_social, uf, municipio_ibge, regime) values ('123', 'X', 'RS', 4314902, 'REGULAR')]', -2290));

    ----------------------------------------------------------------------------
    -- Usuário do escritório B
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto('TESTE_ADMIN_B');
    select count(*) into l_qtd from simulacao;
    confere('B não vê simulações de A', l_qtd = 0);
    select count(*) into l_qtd from simulacao_item;
    confere('B não vê itens de A', l_qtd = 0);
    delete from cliente where cliente_id = l_cli_a;
    confere('B não apaga cliente de A (0 linhas)', sql%rowcount = 0);

    ----------------------------------------------------------------------------
    -- Sem contexto / usuário inativo: nada visível (falha fechada)
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.limpar_contexto;
    select count(*) into l_qtd from cliente;
    confere('sem contexto: 0 clientes', l_qtd = 0);
    pkg_ecloud_ctx.definir_contexto('TESTE_INATIVO');
    select count(*) into l_qtd from cliente;
    confere('usuário inativo: 0 clientes', l_qtd = 0);
    confere('usuário inativo: sem escritório no contexto', pkg_ecloud_ctx.escritorio_id is null);

    ----------------------------------------------------------------------------
    -- Administrador da plataforma
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto('TESTE_PLATAFORMA');
    select count(*) into l_qtd from escritorio where escritorio_id in (l_esc_a, l_esc_b);
    confere('admin plataforma vê todos os escritórios', l_qtd = 2);
    select count(*) into l_qtd from cliente where cliente_id in (l_cli_a, l_cli_b);
    confere('admin plataforma vê clientes só do escritório ativo', l_qtd = 1);
    pkg_ecloud_ctx.trocar_escritorio(l_esc_b);
    select count(*) into l_qtd from cliente where cliente_id = l_cli_b;
    confere('admin plataforma troca para B e vê cliente de B', l_qtd = 1);

    pkg_ecloud_ctx.definir_contexto('teste_contador_a');
    confere('contador não pode trocar de escritório (ORA-20001)',
        espera_erro('begin pkg_ecloud_ctx.trocar_escritorio(' || l_esc_b || '); end;', -20001));

    ----------------------------------------------------------------------------
    -- Módulo A – Produtor rural: cliente PF, constraints e VPD das 12 tabelas
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto_sistema;
    insert into cliente (escritorio_id, tipo_pessoa, cpf, razao_social, uf, municipio_ibge, regime)
    values (l_esc_b, 'F', '529.982.247-25', 'Produtor do B', 'MT', 5103403, 'NAO_CONTRIBUINTE')
    returning cliente_id into l_pf_b;
    insert into conta_bancaria (escritorio_id, cliente_id, cod_conta, apelido, banco_codigo, banco_nome,
                                agencia, conta_numero, data_saldo_inicial)
    values (l_esc_b, l_pf_b, 1, 'Conta do B', '001', 'BANCO DO BRASIL', '1234', '12345-6', date '2026-01-01')
    returning conta_id into l_cta_b;

    pkg_ecloud_ctx.definir_contexto('teste_contador_a');

    -- cliente PF herda o escritório, normaliza CPF/CEP e convive com outro PF
    insert into cliente (tipo_pessoa, cpf, caepf, razao_social, uf, municipio_ibge, regime,
                         endereco, numero, bairro, cep)
    values ('f', '529.982.247-25', '123.456.789/001-23', 'Produtor do A', 'MT', 5103403, 'NAO_CONTRIBUINTE',
            'Rodovia MT-130, km 12', 'SN', 'Zona Rural', '78.890-000')
    returning cliente_id into l_pf_a;
    select count(*) into l_qtd from cliente
     where cliente_id = l_pf_a and escritorio_id = l_esc_a and tipo_pessoa = 'F'
       and cpf = '52998224725' and cnpj is null and cep = '78890000';
    confere('cliente PF herdou escritório e normalizou CPF/CEP', l_qtd = 1);
    insert into cliente (tipo_pessoa, cpf, razao_social, uf, municipio_ibge, regime)
    values ('F', '11144477735', 'Outro produtor do A', 'MT', 5103403, 'REGULAR');
    confere('dois clientes PF no mesmo escritório (CNPJ nulo não colide)', sql%rowcount = 1);
    confere('CPF repetido no escritório é rejeitado (ORA-00001)',
        espera_erro(q'[insert into cliente (tipo_pessoa, cpf, razao_social, uf, municipio_ibge, regime) values ('F', '52998224725', 'Duplicado', 'MT', 5103403, 'REGULAR')]', -1));
    confere('PF com CNPJ é rejeitado (ORA-02290)',
        espera_erro(q'[insert into cliente (tipo_pessoa, cpf, cnpj, razao_social, uf, municipio_ibge, regime) values ('F', '39053344705', '11222333000181', 'X', 'MT', 5103403, 'REGULAR')]', -2290));
    confere('PJ sem CNPJ é rejeitado (ORA-02290)',
        espera_erro(q'[insert into cliente (tipo_pessoa, razao_social, uf, municipio_ibge, regime) values ('J', 'X', 'MT', 5103403, 'REGULAR')]', -2290));
    confere('PJ NAO_CONTRIBUINTE é rejeitado (ORA-02290)',
        espera_erro(q'[insert into cliente (cnpj, razao_social, uf, municipio_ibge, regime) values ('11222333000181', 'X', 'MT', 5103403, 'NAO_CONTRIBUINTE')]', -2290));

    insert into imovel_rural (cliente_id, cod_imovel, nome, cad_itr, endereco, bairro, uf, municipio_ibge, cep,
                              tipo_exploracao, participacao_pct)
    values (l_pf_a, 1, 'Fazenda Boa Vista', '1234567-8', 'Estrada Vicinal 4', 'Zona Rural', 'mt', 5103403, '78890000', '2', 50)
    returning imovel_id into l_imo_a;
    insert into imovel_contraparte (imovel_id, tipo_contraparte, tipo_pessoa, documento, nome, percentual)
    values (l_imo_a, '1', 'F', '111.444.777-35', 'Condômino', 50);
    insert into centro_custo (cliente_id, imovel_id, codigo, nome, tipo, cultura)
    values (l_pf_a, l_imo_a, 'soja-26/27', 'Soja 2026/27', 'SAFRA', 'Soja')
    returning centro_custo_id into l_cc_a;
    insert into extrato_layout_csv (nome, col_data, col_historico, col_valor)
    values ('Banco Teste', 1, 2, 3)
    returning layout_id into l_lay_a;
    insert into conta_bancaria (cliente_id, cod_conta, apelido, banco_codigo, banco_nome, agencia, conta_numero,
                                data_saldo_inicial, saldo_inicial, layout_csv_id)
    values (l_pf_a, 1, 'Conta movimento', '756', 'SICOOB', '3001', '00.123.456-7', date '2026-01-01', 1000, l_lay_a)
    returning conta_id into l_cta_a;
    insert into categoria_caixa (codigo, nome, natureza, tipo_lanc, grupo)
    values ('rec-graos', 'Venda de grãos', 'E', '1', 'RECEITA_RURAL')
    returning categoria_id into l_cat_a;
    insert into livro_caixa (cliente_id, conta_id, categoria_id, imovel_id, centro_custo_id, data_lancamento,
                             natureza, valor, tipo_doc, num_doc, historico, partic_tipo_pessoa, partic_documento, partic_nome)
    values (l_pf_a, l_cta_a, l_cat_a, l_imo_a, l_cc_a, date '2026-03-10',
            'E', 50000, '1', 'NF 123', 'Venda de soja', 'J', '11.444.777/0001-61', 'Cerealista')
    returning lancamento_id into l_lan_a;
    insert into extrato_importacao (conta_id, formato, nome_arquivo, arquivo, arquivo_bytes, hash_sha256)
    values (l_cta_a, 'OFX', 'extrato.ofx', to_blob(utl_raw.cast_to_raw('OFXHEADER:100')), 13, rpad('a', 64, 'a'))
    returning importacao_id into l_imp_a;
    insert into extrato_item (importacao_id, conta_id, data_movimento, valor, fitid, chave_dedup, historico)
    values (l_imp_a, l_cta_a, date '2026-03-11', 50000, 'F1', 'F1', 'TED RECEBIDA CEREALISTA')
    returning item_id into l_ite_a;
    insert into regra_conciliacao (cliente_id, nome, texto_contem, natureza, categoria_id)
    values (l_pf_a, 'TED de cerealista', 'CEREALISTA', 'E', l_cat_a)
    returning regra_id into l_reg_a;
    insert into conciliacao (item_id, lancamento_id, valor, tipo, regra_id)
    values (l_ite_a, l_lan_a, 50000, 'REGRA', l_reg_a);
    insert into lcdpr_arquivo (cliente_id, ano, pendencias, status)
    values (l_pf_a, 2026, '[]', 'GERADO');

    for i in 1 .. l_tabelas_rurais.count loop
        confere('A vê 1 linha própria em ' || l_tabelas_rurais(i), contar(l_tabelas_rurais(i)) = 1);
    end loop;
    select count(*) into l_qtd from livro_caixa where lancamento_id = l_lan_a and escritorio_id = l_esc_a;
    confere('lançamento herdou ESCRITORIO_ID do contexto', l_qtd = 1);
    select count(*) into l_qtd from imovel_rural where imovel_id = l_imo_a and cad_itr = '12345678' and uf = 'MT';
    confere('trigger normaliza CAD_ITR e UF do imóvel', l_qtd = 1);
    select count(*) into l_qtd from conta_bancaria where conta_id = l_cta_a and conta_numero = '001234567';
    confere('trigger normaliza número da conta', l_qtd = 1);
    select count(*) into l_qtd from vw_livro_caixa where lancamento_id = l_lan_a and valor_sinal = 50000;
    confere('vw_livro_caixa traz o lançamento com sinal', l_qtd = 1);
    select count(*) into l_qtd from vw_conta_conciliacao where conta_id = l_cta_a and saldo_livro = 51000;
    confere('vw_conta_conciliacao: saldo do livro = inicial + entradas', l_qtd = 1);

    -- referências cruzadas e regras das constraints
    confere('A não lança na conta de B (ORA-02291)',
        espera_erro('insert into livro_caixa (cliente_id, conta_id, categoria_id, data_lancamento, natureza, valor, historico) values ('
                    || l_pf_a || ', ' || l_cta_b || ', ' || l_cat_a || q'[, date '2026-03-10', 'E', 1, 'x')]', -2291));
    confere('A não importa extrato na conta de B (ORA-02291)',
        espera_erro('insert into extrato_importacao (conta_id, formato, nome_arquivo, arquivo, arquivo_bytes, hash_sha256) values ('
                    || l_cta_b || q'[, 'OFX', 'x.ofx', empty_blob(), 1, 'b')]', -2291));
    confere('A não cria conta para cliente de B (ORA-02291)',
        espera_erro('insert into conta_bancaria (cliente_id, cod_conta, apelido, tipo, data_saldo_inicial) values ('
                    || l_pf_b || q'[, 0, 'Caixa', 'CAIXA', date '2026-01-01')]', -2291));
    confere('categoria de receita com natureza S é rejeitada (ORA-02290)',
        espera_erro(q'[insert into categoria_caixa (codigo, nome, natureza, tipo_lanc, grupo) values ('X', 'X', 'S', '1', 'RECEITA_RURAL')]', -2290));
    confere('conta CAIXA com código diferente de 000 é rejeitada (ORA-02290)',
        espera_erro('insert into conta_bancaria (cliente_id, cod_conta, apelido, tipo, data_saldo_inicial) values ('
                    || l_pf_a || q'[, 5, 'Caixa', 'CAIXA', date '2026-01-01')]', -2290));
    confere('lançamento com valor negativo é rejeitado (ORA-02290)',
        espera_erro('insert into livro_caixa (cliente_id, conta_id, categoria_id, data_lancamento, natureza, valor, historico) values ('
                    || l_pf_a || ', ' || l_cta_a || ', ' || l_cat_a || q'[, date '2026-03-10', 'E', -1, 'x')]', -2290));
    confere('item de extrato repetido na conta é rejeitado (ORA-00001)',
        espera_erro('insert into extrato_item (importacao_id, conta_id, data_movimento, valor, chave_dedup) values ('
                    || l_imp_a || ', ' || l_cta_a || q'[, date '2026-03-11', 10, 'F1')]', -1));
    confere('mesmo arquivo de extrato duas vezes na conta é rejeitado (ORA-00001)',
        espera_erro('insert into extrato_importacao (conta_id, formato, nome_arquivo, arquivo, arquivo_bytes, hash_sha256) values ('
                    || l_cta_a || q'[, 'OFX', 'copia.ofx', empty_blob(), 1, rpad('a', 64, 'a'))]', -1));
    confere('LCDPR com pendências fora de JSON é rejeitado (ORA-02290)',
        espera_erro('insert into lcdpr_arquivo (cliente_id, ano, pendencias, status) values ('
                    || l_pf_a || q'[, 2026, 'nao e json', 'GERADO')]', -2290));

    pkg_ecloud_ctx.definir_contexto('TESTE_ADMIN_B');
    for i in 1 .. l_tabelas_rurais.count loop
        confere('B não vê linhas de A em ' || l_tabelas_rurais(i),
                contar(l_tabelas_rurais(i) || ' where escritorio_id = ' || l_esc_a) = 0);
    end loop;
    update livro_caixa set valor = 1 where lancamento_id = l_lan_a;
    confere('B não altera lançamento de A (0 linhas)', sql%rowcount = 0);
    delete from conciliacao where item_id = l_ite_a;
    confere('B não desfaz conciliação de A (0 linhas)', sql%rowcount = 0);

    pkg_ecloud_ctx.limpar_contexto;
    for i in 1 .. l_tabelas_rurais.count loop
        confere('sem contexto: 0 linhas em ' || l_tabelas_rurais(i), contar(l_tabelas_rurais(i)) = 0);
    end loop;

    ----------------------------------------------------------------------------
    -- Vitrine do login: DEPOIMENTO (VPD de leitura e gravação) e ANUNCIO
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto('teste_contador_a');
    insert into depoimento (autor_nome, escritorio_nome, cidade, texto, nota)
    values ('  Contador A ', 'Escritório A', 'Porto Alegre/RS',
            'O Ecloud   simplificou as simulações da Reforma para os nossos clientes.', 5)
    returning depoimento_id into l_dep_a;
    select count(*) into l_qtd from depoimento
     where depoimento_id = l_dep_a and escritorio_id = l_esc_a and autor_username = 'TESTE_CONTADOR_A'
       and status = 'PENDENTE' and autor_nome = 'Contador A' and texto not like '%  %';
    confere('depoimento herda escritório e autor, nasce PENDENTE e normaliza o texto', l_qtd = 1);
    confere('segundo depoimento do mesmo usuário é rejeitado (ORA-00001)',
        espera_erro(q'[insert into depoimento (autor_nome, escritorio_nome, texto) values ('X', 'X', 'Outro depoimento do mesmo usuário aqui.')]', -1));
    confere('depoimento com menos de 20 caracteres é rejeitado (ORA-02290)',
        espera_erro(q'[insert into depoimento (autor_username, autor_nome, escritorio_nome, texto) values ('OUTRO', 'X', 'X', 'Curto demais')]', -2290));
    update depoimento set status = 'APROVADO' where depoimento_id = l_dep_a;
    select count(*) into l_qtd from depoimento where depoimento_id = l_dep_a and status = 'PENDENTE';
    confere('usuário comum não aprova o próprio depoimento (status mantido)', l_qtd = 1);

    pkg_ecloud_ctx.definir_contexto('TESTE_ADMIN_B');
    insert into depoimento (autor_nome, escritorio_nome, texto, nota)
    values ('Admin B', 'Escritório B', 'Gerar o DANFSe pelo Ecloud poupa horas toda semana.', 4)
    returning depoimento_id into l_dep_b;
    select count(*) into l_qtd from depoimento where depoimento_id = l_dep_a;
    confere('B não vê depoimento PENDENTE de A', l_qtd = 0);
    update depoimento set texto = 'Tentativa de alterar o depoimento de outro escritório.' where depoimento_id = l_dep_a;
    confere('B não altera depoimento de A (0 linhas)', sql%rowcount = 0);

    -- O admin da plataforma está no escritório A: aprovar o de B prova que
    -- ele grava em outro escritório.
    pkg_ecloud_ctx.definir_contexto('TESTE_PLATAFORMA');
    select count(*) into l_qtd from depoimento where depoimento_id in (l_dep_a, l_dep_b);
    confere('admin plataforma vê os depoimentos de todos os escritórios', l_qtd = 2);
    update depoimento set status = 'APROVADO', revisado_em = systimestamp, revisado_por = 'TESTE_PLATAFORMA'
     where depoimento_id = l_dep_b;
    confere('admin plataforma aprova depoimento de outro escritório', sql%rowcount = 1);
    confere('reprovar sem motivo é rejeitado (ORA-02290)',
        espera_erro('update depoimento set status = ''REPROVADO'' where depoimento_id = ' || l_dep_a, -2290));

    pkg_ecloud_ctx.definir_contexto('teste_contador_a');
    select count(*) into l_qtd from depoimento where depoimento_id = l_dep_b;
    confere('A vê o depoimento APROVADO de B', l_qtd = 1);
    delete from depoimento where depoimento_id = l_dep_b;
    confere('A não apaga depoimento aprovado de B (0 linhas)', sql%rowcount = 0);
    update depoimento set nota = 1 where depoimento_id = l_dep_b;
    confere('A não altera depoimento aprovado de B (0 linhas)', sql%rowcount = 0);

    pkg_ecloud_ctx.limpar_contexto;
    select count(*) into l_qtd from depoimento where depoimento_id in (l_dep_a, l_dep_b);
    confere('sem contexto (tela de login): vê só o APROVADO', l_qtd = 1);
    confere('sem contexto: não grava depoimento (ORA-28115, falha fechada)',
        espera_erro('insert into depoimento (escritorio_id, autor_username, autor_nome, escritorio_nome, texto) values ('
                    || l_esc_a || q'[, 'ANONIMO', 'X', 'X', 'Depoimento gravado sem nenhum contexto.')]', -28115));

    pkg_ecloud_ctx.definir_contexto('TESTE_ADMIN_B');
    update depoimento set texto = texto || ' Recomendo!' where depoimento_id = l_dep_b;
    select count(*) into l_qtd from depoimento
     where depoimento_id = l_dep_b and status = 'PENDENTE' and revisado_em is null;
    confere('mudar o texto de um aprovado volta para PENDENTE', l_qtd = 1);

    -- ANUNCIO: global; só o admin da plataforma grava
    confere('administrador de escritório não cria anúncio (ORA-20121)',
        espera_erro(q'[insert into anuncio (patrocinador, titulo) values ('X', 'X')]', -20121));
    select count(*) into l_qtd from anuncio where patrocinador = 'Ecloud';
    confere('anúncios da casa visíveis para o escritório (tabela global)', l_qtd >= 2);
    pkg_ecloud_ctx.definir_contexto('TESTE_PLATAFORMA');
    insert into anuncio (patrocinador, titulo, cor_destaque, botao_url)
    values ('Parceiro Teste', 'Certificado digital', '#1a2b3c', 'https://parceiro.exemplo')
    returning anuncio_id into l_anu;
    select count(*) into l_qtd from anuncio where anuncio_id = l_anu and cor_destaque = '#1A2B3C';
    confere('admin plataforma cria anúncio (cor normalizada)', l_qtd = 1);
    confere('anúncio com link sem http(s) é rejeitado (ORA-02290)',
        espera_erro('update anuncio set botao_url = ''ftp://x'' where anuncio_id = ' || l_anu, -2290));
    confere('anúncio com fim antes do início é rejeitado (ORA-02290)',
        espera_erro('update anuncio set inicio_em = date ''2027-02-01'', fim_em = date ''2027-01-01'' where anuncio_id = ' || l_anu, -2290));
    pkg_ecloud_ctx.limpar_contexto;
    confere('página pública (sem usuário no APEX) não grava anúncio (ORA-20121)',
        espera_erro('begin pkg_ecloud_ctx.definir_contexto(''NOBODY''); update anuncio set titulo = ''X'' where anuncio_id = '
                    || l_anu || '; end;', -20121));

    ----------------------------------------------------------------------------
    -- Autocadastro e assinatura: PLANO (global), ASSINATURA, ASSINATURA_FATURA,
    -- ASSINATURA_WEBHOOK, USUARIO_SENHA_TOKEN e colunas novas de ESCRITORIO.
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto('TESTE_ADMIN_B');
    confere('administrador de escritório não cria plano (ORA-20160)',
        espera_erro(q'[insert into plano (codigo, nome, preco_mensal) values ('X', 'X', 10)]', -20160));
    confere('contexto guarda a situação do escritório (ATIVO para quem já existia)',
        pkg_ecloud_ctx.situacao_escritorio = 'ATIVO');

    pkg_ecloud_ctx.definir_contexto('TESTE_PLATAFORMA');
    insert into plano (codigo, nome, preco_mensal, meses_cobranca)
    values (' teste_fase1 ', 'Plano Teste', 10, 1)
    returning plano_id into l_plano;
    select count(*) into l_qtd from plano where plano_id = l_plano and codigo = 'TESTE_FASE1';
    confere('admin plataforma cria plano (código normalizado)', l_qtd = 1);
    confere('plano de 2 meses é rejeitado (ORA-02290)',
        espera_erro('update plano set meses_cobranca = 2 where plano_id = ' || l_plano, -2290));

    pkg_ecloud_ctx.definir_contexto_sistema;
    confere('escritório em TESTE sem fim do teste é rejeitado (ORA-02290)',
        espera_erro('update escritorio set situacao = ''TESTE'' where escritorio_id = ' || l_esc_a, -2290));
    confere('situação desconhecida é rejeitada (ORA-02290)',
        espera_erro('update escritorio set situacao = ''GRATIS'' where escritorio_id = ' || l_esc_a, -2290));
    update escritorio
       set situacao = 'TESTE', teste_ate = trunc(sysdate) + 14, plano_id = l_plano,
           origem_cadastro = 'AUTOCADASTRO', cep = '90.010-000'
     where escritorio_id = l_esc_a;
    select count(*) into l_qtd from escritorio where escritorio_id = l_esc_a and cep = '90010000';
    confere('trigger tira a máscara do CEP', l_qtd = 1);

    insert into assinatura (escritorio_id, plano_id, periodo_fim)
    values (l_esc_a, l_plano, trunc(sysdate) + 14)
    returning assinatura_id into l_ass_a;
    insert into assinatura (escritorio_id, plano_id, periodo_fim)
    values (l_esc_b, l_plano, trunc(sysdate) + 30)
    returning assinatura_id into l_ass_b;
    confere('segunda assinatura em vigor do mesmo escritório é rejeitada (ORA-00001)',
        espera_erro('insert into assinatura (escritorio_id, plano_id, periodo_fim) values ('
                    || l_esc_a || ', ' || l_plano || ', trunc(sysdate) + 1)', -1));
    insert into assinatura_fatura (escritorio_id, assinatura_id, periodo_inicio, periodo_fim, valor, vencimento)
    values (l_esc_a, l_ass_a, trunc(sysdate) + 14, add_months(trunc(sysdate) + 14, 1), 10, trunc(sysdate) + 14)
    returning fatura_id into l_fat_a;
    insert into assinatura_fatura (escritorio_id, assinatura_id, periodo_inicio, periodo_fim, valor, vencimento)
    values (l_esc_b, l_ass_b, trunc(sysdate) + 30, add_months(trunc(sysdate) + 30, 1), 10, trunc(sysdate) + 30)
    returning fatura_id into l_fat_b;
    confere('fatura apontando assinatura de outro escritório é rejeitada (ORA-02291)',
        espera_erro('insert into assinatura_fatura (escritorio_id, assinatura_id, periodo_inicio, periodo_fim, valor, vencimento) values ('
                    || l_esc_a || ', ' || l_ass_b || ', sysdate, sysdate + 30, 10, sysdate)', -2291));
    confere('fatura PAGA sem data de pagamento é rejeitada (ORA-02290)',
        espera_erro('update assinatura_fatura set situacao = ''PAGA'' where fatura_id = ' || l_fat_a, -2290));
    insert into assinatura_webhook (evento_id, tipo, stone_pedido_id, corpo)
    values ('hook_teste_fase1', 'order.paid', 'or_teste', '{"id":"hook_teste_fase1","type":"order.paid","data":{"id":"or_teste"}}')
    returning webhook_id into l_aviso;
    confere('aviso repetido (mesmo id) é descartado (ORA-00001)',
        espera_erro(q'[insert into assinatura_webhook (evento_id, corpo) values ('hook_teste_fase1', '{}')]', -1));
    confere('aviso com corpo que não é JSON é rejeitado (ORA-02290)',
        espera_erro(q'[insert into assinatura_webhook (corpo) values ('não é json')]', -2290));
    select usuario_id into l_usu_a from usuario where username = 'TESTE_CONTADOR_A';
    insert into usuario_senha_token (escritorio_id, usuario_id, token_hash, expira_em)
    values (l_esc_a, l_usu_a, rpad('a', 64, 'a'), systimestamp + interval '1' hour)
    returning token_id into l_tok_a;
    confere('senha fora do formato pbkdf2 é rejeitada (ORA-02290)',
        espera_erro('update usuario set senha_hash = ''texto-puro'' where usuario_id = ' || l_usu_a, -2290));

    -- Pré-cadastro do código de verificação (01e_tabelas_verificacao.sql)
    insert into cadastro_verificacao (chave, canal, destino, cnpj, email, dados, senha_hash, codigo_hash, expira_em)
    values (rpad('c', 64, 'c'), 'EMAIL', 'pre@ecloud.invalid', '11444777000161', 'pre@ecloud.invalid',
            '{"razaoSocial":"Pré-cadastro"}', 'pbkdf2$20000$00$00', rpad('d', 64, 'd'), systimestamp + interval '10' minute)
    returning verificacao_id into l_ver;
    confere('pré-cadastro com canal desconhecido é rejeitado (ORA-02290)',
        espera_erro('update cadastro_verificacao set canal = ''SMS'' where verificacao_id = ' || l_ver, -2290));
    confere('pré-cadastro com senha fora do formato pbkdf2 é rejeitado (ORA-02290)',
        espera_erro('update cadastro_verificacao set senha_hash = ''texto-puro'' where verificacao_id = ' || l_ver, -2290));
    confere('pré-cadastro CONFIRMADO sem escritório é rejeitado (ORA-02290)',
        espera_erro('update cadastro_verificacao set situacao = ''CONFIRMADO'', confirmado_em = systimestamp where verificacao_id = ' || l_ver, -2290));
    confere('pré-cadastro com dados que não são JSON é rejeitado (ORA-02290)',
        espera_erro('update cadastro_verificacao set dados = ''não é json'' where verificacao_id = ' || l_ver, -2290));
    confere('chave de verificação repetida é rejeitada (ORA-00001)',
        espera_erro(q'[insert into cadastro_verificacao (chave, canal, destino, cnpj, email, dados, senha_hash, codigo_hash, expira_em) values (rpad('c', 64, 'c'), 'EMAIL', 'x', 'x', 'x', '{}', 'pbkdf2$1$0$0', 'x', systimestamp)]', -1));

    pkg_ecloud_ctx.definir_contexto('teste_contador_a');
    confere('contexto A: situação TESTE', pkg_ecloud_ctx.situacao_escritorio = 'TESTE');
    select count(*) into l_qtd from assinatura;
    confere('A vê só a própria assinatura', l_qtd = 1);
    select count(*) into l_qtd from assinatura_fatura where fatura_id = l_fat_b;
    confere('A não vê fatura de B', l_qtd = 0);
    select count(*) into l_qtd from assinatura_fatura where fatura_id = l_fat_a;
    confere('A vê a própria fatura', l_qtd = 1);
    select count(*) into l_qtd from assinatura_webhook where webhook_id = l_aviso;
    confere('A não vê aviso sem escritório', l_qtd = 0);
    select count(*) into l_qtd from usuario_senha_token where token_id = l_tok_a;
    confere('A vê o token do próprio escritório', l_qtd = 1);
    select count(*) into l_qtd from cadastro_verificacao where verificacao_id = l_ver;
    confere('A não vê pré-cadastro (sem escritório)', l_qtd = 0);
    update cadastro_verificacao set tentativas = 9 where verificacao_id = l_ver;
    confere('A não altera pré-cadastro (0 linhas)', sql%rowcount = 0);
    confere('A não insere fatura em B (ORA-28115)',
        espera_erro('insert into assinatura_fatura (escritorio_id, assinatura_id, periodo_inicio, periodo_fim, valor, vencimento) values ('
                    || l_esc_b || ', ' || l_ass_b || ', sysdate + 60, sysdate + 90, 10, sysdate + 60)', -28115));
    update assinatura set situacao = 'ATIVA' where assinatura_id = l_ass_b;
    confere('A não altera assinatura de B (0 linhas)', sql%rowcount = 0);
    select count(*) into l_qtd from plano where plano_id = l_plano;
    confere('plano visível para o escritório (tabela global)', l_qtd = 1);

    pkg_ecloud_ctx.definir_contexto('TESTE_ADMIN_B');
    select count(*) into l_qtd from usuario_senha_token where token_id = l_tok_a;
    confere('B não vê token de A', l_qtd = 0);

    pkg_ecloud_ctx.definir_contexto('TESTE_PLATAFORMA');
    select count(*) into l_qtd from assinatura_fatura where fatura_id in (l_fat_a, l_fat_b);
    confere('admin plataforma vê as faturas de todos os escritórios', l_qtd = 2);
    select count(*) into l_qtd from assinatura_webhook where webhook_id = l_aviso;
    confere('admin plataforma vê aviso sem escritório', l_qtd = 1);
    select count(*) into l_qtd from cadastro_verificacao where verificacao_id = l_ver;
    confere('admin plataforma vê pré-cadastro', l_qtd = 1);

    pkg_ecloud_ctx.limpar_contexto;
    for i in 1 .. l_tabelas_assinatura.count loop
        confere('sem contexto: 0 linhas em ' || l_tabelas_assinatura(i), contar(l_tabelas_assinatura(i)) = 0);
    end loop;

    -- Cancelar o escritório B desliga o login (ATIVO = 'N' pelo trigger)
    pkg_ecloud_ctx.definir_contexto_sistema;
    update escritorio set situacao = 'CANCELADO' where escritorio_id = l_esc_b;
    select count(*) into l_qtd from escritorio where escritorio_id = l_esc_b and ativo = 'N';
    confere('escritório CANCELADO fica inativo', l_qtd = 1);
    pkg_ecloud_ctx.definir_contexto('TESTE_ADMIN_B');
    confere('usuário de escritório cancelado fica sem escritório no contexto',
        pkg_ecloud_ctx.escritorio_id is null);

    ----------------------------------------------------------------------------
    -- NFS-e Nacional pela Focus NFe (01f_tabelas_nfsen.sql)
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto_sistema;
    insert into nfsen_emitente (escritorio_id, tipo, cnpj, razao_social, regime_tributario, telefone, codigo_municipio_emissora, opcao_simples)
    values (l_esc_a, 'escritorio', '11.222.333/0001-81', 'Escritório A Teste', '3', '(51) 3333-4444', 4314902, '1')
    returning emitente_id into l_emi_a;
    insert into nfsen_emitente (escritorio_id, tipo, cliente_id, cnpj, razao_social, regime_tributario,
                                codigo_municipio_emissora, opcao_simples, regime_apuracao_sn)
    values (l_esc_a, 'CLIENTE', l_cli_a, '11444777000161', 'Cliente do A', '1', 4314902, '3', '1')
    returning emitente_id into l_emc_a;
    insert into nfsen_emitente (escritorio_id, tipo, cnpj, razao_social, regime_tributario, codigo_municipio_emissora, opcao_simples)
    values (l_esc_b, 'ESCRITORIO', '12ABC34501DE35', 'Escritório B Teste', '3', 3550308, '1')
    returning emitente_id into l_emi_b;
    select count(*) into l_qtd from nfsen_emitente
     where emitente_id = l_emi_a and tipo = 'ESCRITORIO' and cnpj = '11222333000181'
       and ambiente = 'HOMOLOGACAO' and token_hom = 'N' and serie_dps = 1 and proximo_numero_dps = 1
       and telefone = '5133334444' and focus_situacao = 'PENDENTE';
    confere('emitente: trigger normaliza tipo/CNPJ/telefone e padrões (homologação, sem token, série 1, PENDENTE)', l_qtd = 1);
    confere('emitente CADASTRADA sem id da empresa na Focus é rejeitado (ORA-02290)',
        espera_erro('update nfsen_emitente set focus_situacao = ''CADASTRADA'' where emitente_id = ' || l_emi_a, -2290));
    confere('regime tributário da Focus fora de 1..4 é rejeitado (ORA-02290)',
        espera_erro('update nfsen_emitente set regime_tributario = ''5'' where emitente_id = ' || l_emi_a, -2290));
    update nfsen_emitente set focus_situacao = 'CADASTRADA', focus_empresa_id = -1 where emitente_id = l_emi_a;
    confere('mesma empresa da Focus em dois emitentes é rejeitada (ORA-00001)',
        espera_erro('update nfsen_emitente set focus_situacao = ''CADASTRADA'', focus_empresa_id = -1 where emitente_id = ' || l_emi_b, -1));
    confere('segundo emitente ESCRITORIO no mesmo escritório é rejeitado (ORA-00001)',
        espera_erro(q'[insert into nfsen_emitente (escritorio_id, tipo, cnpj, razao_social, regime_tributario, codigo_municipio_emissora, opcao_simples) values (]'
                    || l_esc_a || q'[, 'ESCRITORIO', '11444777000161', 'x', '3', 4314902, '1')]', -1));
    confere('emitente CLIENTE sem cliente é rejeitado (ORA-02290)',
        espera_erro(q'[insert into nfsen_emitente (escritorio_id, tipo, cpf, razao_social, regime_tributario, codigo_municipio_emissora, opcao_simples) values (]'
                    || l_esc_a || q'[, 'CLIENTE', '12345678909', 'x', '3', 4314902, '1')]', -2290));
    confere('emitente apontando cliente de outro escritório é rejeitado (ORA-02291)',
        espera_erro(q'[insert into nfsen_emitente (escritorio_id, tipo, cliente_id, cpf, razao_social, regime_tributario, codigo_municipio_emissora, opcao_simples) values (]'
                    || l_esc_a || ', ''CLIENTE'', ' || l_cli_b || q'[, '12345678909', 'x', '3', 4314902, '1')]', -2291));
    confere('optante ME/EPP sem regime de apuração é rejeitado (ORA-02290)',
        espera_erro('update nfsen_emitente set opcao_simples = ''3'' where emitente_id = ' || l_emi_a, -2290));
    confere('série da DPS fora de 1..49999 é rejeitada (ORA-02290)',
        espera_erro('update nfsen_emitente set serie_dps = 50000 where emitente_id = ' || l_emi_a, -2290));
    -- a coluna é NUMBER(7): o valor de 9 dígitos nem chega ao CHECK (ORA-01438)
    confere('município emissor com 9 dígitos é rejeitado (ORA-01438)',
        espera_erro('update nfsen_emitente set codigo_municipio_emissora = 431490200 where emitente_id = ' || l_emi_a, -1438));

    insert into nfsen_nota (escritorio_id, emitente_id, cliente_id, tomador_tipo_doc, tomador_documento,
                            tomador_razao_social, tomador_cep, codigo_municipio_prestacao,
                            codigo_tributacao_iss, descricao_servico, valor_servico)
    values (l_esc_a, l_emi_a, l_cli_a, 'cnpj', '11.444.777/0001-61', 'Cliente do A', '90.010-000',
            4314902, '171901', 'Honorários contábeis', 1500)
    returning nota_id into l_nfs_a;
    insert into nfsen_nota (escritorio_id, emitente_id, cliente_id, tomador_tipo_doc, tomador_documento,
                            tomador_razao_social, codigo_municipio_prestacao, codigo_tributacao_iss,
                            descricao_servico, valor_servico)
    values (l_esc_b, l_emi_b, l_cli_b, 'CNPJ', '11444777000161', 'Cliente do B', 3550308, '171901',
            'Honorários contábeis', 900)
    returning nota_id into l_nfs_b;
    select count(*) into l_qtd from nfsen_nota
     where nota_id = l_nfs_a and status = 'RASCUNHO' and tomador_tipo_doc = 'CNPJ'
       and tomador_documento = '11444777000161' and tomador_cep = '90010000' and finalidade_emissao = '0';
    confere('nota: rascunho com tomador normalizado pelo trigger', l_qtd = 1);
    confere('nota de A com emitente de B é rejeitada (ORA-02291)',
        espera_erro('insert into nfsen_nota (escritorio_id, emitente_id, cliente_id, tomador_tipo_doc, tomador_documento, '
                    || 'tomador_razao_social, codigo_municipio_prestacao, codigo_tributacao_iss, descricao_servico, valor_servico) values ('
                    || l_esc_a || ', ' || l_emi_b || ', ' || l_cli_a
                    || q'[, 'CNPJ', '11444777000161', 'x', 4314902, '171901', 'x', 1)]', -2291));
    confere('nota enviada sem referência/numeração é rejeitada (ORA-02290)',
        espera_erro('update nfsen_nota set status = ''PROCESSANDO'' where nota_id = ' || l_nfs_a, -2290));
    confere('status da Focus desconhecido é rejeitado (ORA-02290)',
        espera_erro('update nfsen_nota set status_focus = ''autorizada'' where nota_id = ' || l_nfs_a, -2290));
    confere('tomador CPF com 14 dígitos é rejeitado (ORA-02290)',
        espera_erro('update nfsen_nota set tomador_tipo_doc = ''CPF'' where nota_id = ' || l_nfs_a, -2290));
    confere('valor do serviço zero é rejeitado (ORA-02290)',
        espera_erro('update nfsen_nota set valor_servico = 0 where nota_id = ' || l_nfs_a, -2290));
    update nfsen_nota
       set status = 'PROCESSANDO', status_focus = 'processando_autorizacao', referencia = 'EC' || l_esc_a || '-' || l_nfs_a,
           ambiente = 'HOMOLOGACAO', serie_dps = 1, numero_dps = 1, data_emissao = systimestamp, enviada_em = systimestamp
     where nota_id = l_nfs_a;
    confere('nota enviada com referência e numeração é aceita', sql%rowcount = 1);
    confere('autorizada sem número da NFS-e é rejeitada (ORA-02290)',
        espera_erro('update nfsen_nota set status = ''AUTORIZADA'' where nota_id = ' || l_nfs_a, -2290));
    confere('mesma DPS (série e número) do mesmo emitente é rejeitada (ORA-00001)',
        espera_erro('insert into nfsen_nota (escritorio_id, emitente_id, cliente_id, tomador_tipo_doc, tomador_documento, '
                    || 'tomador_razao_social, codigo_municipio_prestacao, codigo_tributacao_iss, descricao_servico, valor_servico, '
                    || 'status, referencia, ambiente, serie_dps, numero_dps, data_emissao, enviada_em) values ('
                    || l_esc_a || ', ' || l_emi_a || ', ' || l_cli_a
                    || q'[, 'CNPJ', '11444777000161', 'x', 4314902, '171901', 'x', 1, 'PROCESSANDO', 'REF-DUP', 'HOMOLOGACAO', 1, 1, systimestamp, systimestamp)]', -1));
    insert into nfsen_aviso (referencia, corpo)
    values ('desconhecida', '{"ref":"desconhecida","status":"autorizado"}')
    returning aviso_id into l_avi;
    confere('aviso com corpo que não é JSON é rejeitado (ORA-02290)',
        espera_erro(q'[insert into nfsen_aviso (corpo) values ('não é json')]', -2290));
    confere('aviso com nota e sem escritório é rejeitado (ORA-02290)',
        espera_erro('update nfsen_aviso set nota_id = ' || l_nfs_a || ' where aviso_id = ' || l_avi, -2290));

    pkg_ecloud_ctx.definir_contexto('teste_contador_a');
    select count(*) into l_qtd from nfsen_emitente;
    confere('A vê só os próprios emitentes (2)', l_qtd = 2);
    select count(*) into l_qtd from nfsen_nota where nota_id = l_nfs_b;
    confere('A não vê nota de B', l_qtd = 0);
    select count(*) into l_qtd from nfsen_nota where nota_id = l_nfs_a;
    confere('A vê a própria nota', l_qtd = 1);
    update nfsen_nota set descricao_servico = 'alterado' where nota_id = l_nfs_b;
    confere('A não altera nota de B (0 linhas)', sql%rowcount = 0);
    update nfsen_emitente set token_prod = 'S' where emitente_id = l_emi_b;
    confere('A não altera emitente de B (0 linhas)', sql%rowcount = 0);
    select count(*) into l_qtd from nfsen_aviso where aviso_id = l_avi;
    confere('A não vê aviso sem escritório', l_qtd = 0);
    confere('A não insere nota em B (ORA-28115)',
        espera_erro('insert into nfsen_nota (escritorio_id, emitente_id, cliente_id, tomador_tipo_doc, tomador_documento, '
                    || 'tomador_razao_social, codigo_municipio_prestacao, codigo_tributacao_iss, descricao_servico, valor_servico) values ('
                    || l_esc_b || ', ' || l_emi_b || ', ' || l_cli_b
                    || q'[, 'CNPJ', '11444777000161', 'x', 3550308, '171901', 'x', 1)]', -28115));

    pkg_ecloud_ctx.definir_contexto('TESTE_PLATAFORMA');
    select count(*) into l_qtd from nfsen_aviso where aviso_id = l_avi;
    confere('admin plataforma vê aviso sem escritório', l_qtd = 1);

    pkg_ecloud_ctx.limpar_contexto;
    for i in 1 .. l_tabelas_nfsen.count loop
        confere('sem contexto: 0 linhas em ' || l_tabelas_nfsen(i), contar(l_tabelas_nfsen(i)) = 0);
    end loop;

    ----------------------------------------------------------------------------
    -- Protocolo e portal do cliente (01g_tabelas_protocolo.sql)
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto_sistema;
    -- o bloco da assinatura cancelou o escritório B: volta a ativo para B entrar
    update escritorio set situacao = 'ATIVO', ativo = 'S' where escritorio_id = l_esc_b;
    insert into cliente (escritorio_id, cnpj, razao_social, uf, municipio_ibge, regime)
    values (l_esc_a, '11222333000181', 'Outro cliente do A', 'RS', 4314902, 'REGULAR')
    returning cliente_id into l_cli_a2;

    insert into usuario (escritorio_id, username, nome, email, perfil, cliente_id, celular, notificar_whatsapp)
    values (l_esc_a, 'teste_portal_a', 'Pessoa do Cliente A', 'portal@teste.local', 'CLIENTE', l_cli_a, '(51) 99999-0000', 'S')
    returning usuario_id into l_por_a;
    select count(*) into l_qtd from usuario where usuario_id = l_por_a and celular = '51999990000';
    confere('trigger deixa o celular só com dígitos', l_qtd = 1);
    confere('perfil CLIENTE sem cliente é rejeitado (ORA-02290)',
        espera_erro('insert into usuario (escritorio_id, username, nome, email, perfil) values ('
                    || l_esc_a || q'[, 'TESTE_SEM_CLI', 'x', 'x1@teste.local', 'CLIENTE')]', -2290));
    confere('perfil do escritório com cliente é rejeitado (ORA-02290)',
        espera_erro('insert into usuario (escritorio_id, username, nome, email, perfil, cliente_id) values ('
                    || l_esc_a || q'[, 'TESTE_CTD_CLI', 'x', 'x2@teste.local', 'CONTADOR', ]' || l_cli_a || ')', -2290));
    confere('pessoa do portal com cliente de outro escritório é rejeitada (ORA-02291)',
        espera_erro('insert into usuario (escritorio_id, username, nome, email, perfil, cliente_id) values ('
                    || l_esc_a || q'[, 'TESTE_CLI_B', 'x', 'x3@teste.local', 'CLIENTE', ]' || l_cli_b || ')', -2291));
    confere('WhatsApp sem celular é rejeitado (ORA-02290)',
        espera_erro('insert into usuario (escritorio_id, username, nome, email, perfil, cliente_id, notificar_whatsapp) values ('
                    || l_esc_a || q'[, 'TESTE_SEM_CEL', 'x', 'x4@teste.local', 'CLIENTE', ]' || l_cli_a || q'[, 'S')]', -2290));

    insert into protocolo_assunto (escritorio_id, nome, prazo_dias)
    values (l_esc_a, ' Documentos do mês ', 5)
    returning assunto_id into l_ast_a;
    insert into protocolo_assunto (escritorio_id, nome, visivel_cliente)
    values (l_esc_a, 'Interno', 'N')
    returning assunto_id into l_ast_int;
    confere('assunto com o mesmo nome no escritório é rejeitado (ORA-00001)',
        espera_erro('insert into protocolo_assunto (escritorio_id, nome) values (' || l_esc_a || q'[, 'DOCUMENTOS DO MÊS')]', -1));

    insert into protocolo (escritorio_id, ano, sequencial, cliente_id, assunto_id, titulo, origem)
    values (l_esc_a, 2026, 1, l_cli_a, l_ast_a, 'Documentos de novembro', 'ESCRITORIO')
    returning protocolo_id into l_pro_1;
    insert into protocolo (escritorio_id, ano, sequencial, cliente_id, titulo, origem, aberto_por_id)
    values (l_esc_a, 2026, 2, l_cli_a, 'Certidão negativa', 'CLIENTE', l_por_a)
    returning protocolo_id into l_pro_4;
    insert into protocolo (escritorio_id, ano, sequencial, cliente_id, titulo, origem)
    values (l_esc_a, 2026, 3, l_cli_a2, 'Admissão', 'ESCRITORIO')
    returning protocolo_id into l_pro_2;
    insert into protocolo (escritorio_id, ano, sequencial, cliente_id, titulo, origem)
    values (l_esc_b, 2026, 1, l_cli_b, 'Protocolo do B', 'ESCRITORIO')
    returning protocolo_id into l_pro_b;
    select count(*) into l_qtd from protocolo where protocolo_id = l_pro_1 and numero = '2026/000001';
    confere('número do protocolo no formato 2026/000001', l_qtd = 1);
    confere('número repetido no escritório e ano é rejeitado (ORA-00001)',
        espera_erro('insert into protocolo (escritorio_id, ano, sequencial, cliente_id, titulo, origem) values ('
                    || l_esc_a || ', 2026, 1, ' || l_cli_a || q'[, 'x', 'ESCRITORIO')]', -1));
    confere('protocolo para cliente de outro escritório é rejeitado (ORA-02291)',
        espera_erro('insert into protocolo (escritorio_id, ano, sequencial, cliente_id, titulo, origem) values ('
                    || l_esc_a || ', 2026, 9, ' || l_cli_b || q'[, 'x', 'ESCRITORIO')]', -2291));

    insert into protocolo_interacao (escritorio_id, protocolo_id, tipo, texto, autor_lado)
    values (l_esc_a, l_pro_1, 'ABERTURA', 'Envie os extratos de novembro.', 'ESCRITORIO')
    returning interacao_id into l_int_1;
    insert into protocolo_interacao (escritorio_id, protocolo_id, tipo, texto, visivel_cliente, autor_lado)
    values (l_esc_a, l_pro_1, 'NOTA_INTERNA', 'Cliente costuma atrasar.', 'N', 'ESCRITORIO');
    confere('nota interna visível ao cliente é rejeitada (ORA-02290)',
        espera_erro('insert into protocolo_interacao (escritorio_id, protocolo_id, tipo, texto, visivel_cliente, autor_lado) values ('
                    || l_esc_a || ', ' || l_pro_1 || q'[, 'NOTA_INTERNA', 'x', 'S', 'ESCRITORIO')]', -2290));

    insert into protocolo_arquivo (escritorio_id, protocolo_id, interacao_id, nome_original, extensao, content_type,
                                   bytes, sha256, chave_r2, lado)
    values (l_esc_a, l_pro_1, l_int_1, 'Relação de documentos.pdf', 'pdf', 'application/pdf', 1024, rpad('a', 64, 'b'),
            'protocolos/' || l_esc_a || '/' || l_pro_1 || '/' || rpad('0', 32, 'f') || '.pdf', 'ESCRITORIO');
    insert into protocolo_arquivo (escritorio_id, protocolo_id, interacao_id, nome_original, extensao, content_type,
                                   bytes, sha256, chave_r2, lado, visivel_cliente)
    values (l_esc_a, l_pro_1, l_int_1, 'planilha interna.xlsx', 'xlsx', 'application/octet-stream', 2048, rpad('c', 64, 'd'),
            'protocolos/' || l_esc_a || '/' || l_pro_1 || '/' || rpad('1', 32, 'e') || '.xlsx', 'ESCRITORIO', 'N');
    confere('chave do R2 com o nome original é rejeitada (ORA-02290)',
        espera_erro('insert into protocolo_arquivo (escritorio_id, protocolo_id, interacao_id, nome_original, extensao, content_type, '
                    || 'bytes, sha256, chave_r2, lado) values (' || l_esc_a || ', ' || l_pro_1 || ', ' || l_int_1
                    || q'[, 'a.pdf', 'pdf', 'application/pdf', 1, ']' || rpad('a', 64, 'b')
                    || q'[', 'protocolos/1/1/Relatório final.pdf', 'ESCRITORIO')]', -2290));

    insert into protocolo_notificacao (escritorio_id, protocolo_id, interacao_id, evento, canal, lado_destino, usuario_id, destino)
    values (l_esc_a, l_pro_1, l_int_1, 'ABERTURA', 'EMAIL', 'CLIENTE', l_por_a, 'portal@teste.local');

    insert into protocolo_link (escritorio_id, protocolo_id, usuario_id, canal, destino, token_hash, expira_em)
    values (l_esc_a, l_pro_1, l_por_a, 'EMAIL', 'portal@teste.local',
            rawtohex(standard_hash(lower(c_token), 'SHA256')), systimestamp + interval '7' day)
    returning link_id into l_lnk;

    -- escritório A
    pkg_ecloud_ctx.definir_contexto('teste_contador_a');
    select count(*) into l_qtd from protocolo;
    confere('A vê os próprios protocolos (3)', l_qtd = 3);
    select count(*) into l_qtd from protocolo_interacao where protocolo_id = l_pro_1;
    confere('A vê a nota interna (2 interações)', l_qtd = 2);
    select count(*) into l_qtd from protocolo_assunto;
    confere('A vê os 2 assuntos', l_qtd = 2);
    select count(*) into l_qtd from usuario where username = 'TESTE_PORTAL_A';
    confere('A vê a pessoa do portal do seu cliente', l_qtd = 1);
    confere('A não apaga a linha do tempo (ORA-20191)',
        espera_erro('delete from protocolo_interacao where interacao_id = ' || l_int_1, -20191));
    update protocolo set titulo = 'alterado' where protocolo_id = l_pro_b;
    confere('A não altera protocolo de B (0 linhas)', sql%rowcount = 0);

    -- escritório B
    pkg_ecloud_ctx.definir_contexto('TESTE_ADMIN_B');
    select count(*) into l_qtd from protocolo;
    confere('B vê só o próprio protocolo (1)', l_qtd = 1);
    select count(*) into l_qtd from protocolo_link;
    confere('B não vê links de A', l_qtd = 0);

    -- portal: pessoa do cliente A (perfil CLIENTE)
    pkg_ecloud_ctx.definir_contexto('teste_portal_a');
    confere('portal: contexto com o cliente', pkg_ecloud_ctx.cliente_id = l_cli_a);
    confere('portal: is_portal', pkg_ecloud_ctx.is_portal);
    select count(*) into l_qtd from protocolo;
    confere('portal vê só os protocolos do próprio cliente (2)', l_qtd = 2);
    select count(*) into l_qtd from protocolo where protocolo_id = l_pro_2;
    confere('portal não vê protocolo de outro cliente do escritório', l_qtd = 0);
    select count(*) into l_qtd from protocolo_interacao;
    confere('portal não vê nota interna (1 interação)', l_qtd = 1);
    select count(*) into l_qtd from protocolo_arquivo;
    confere('portal não vê arquivo interno (1 arquivo)', l_qtd = 1);
    select count(*) into l_qtd from protocolo_assunto;
    confere('portal vê só o assunto visível (1)', l_qtd = 1);
    select count(*) into l_qtd from protocolo_notificacao;
    confere('portal não lê a fila de avisos', l_qtd = 0);
    select count(*) into l_qtd from protocolo_link;
    confere('portal não vê links', l_qtd = 0);
    select count(*) into l_qtd from cliente;
    confere('portal vê só o próprio cadastro de cliente (1)', l_qtd = 1);
    select count(*) into l_qtd from usuario;
    confere('portal vê só a própria conta (1)', l_qtd = 1);
    select count(*) into l_qtd from escritorio;
    confere('portal vê o próprio escritório (1)', l_qtd = 1);
    for i in 1 .. l_fechadas_portal.count loop
        confere('portal: 0 linhas em ' || l_fechadas_portal(i), contar(l_fechadas_portal(i)) = 0);
    end loop;

    insert into protocolo_notificacao (protocolo_id, evento, canal, lado_destino, destino)
    values (l_pro_1, 'MENSAGEM', 'EMAIL', 'ESCRITORIO', 'a@teste.local');
    confere('portal enfileira aviso do próprio protocolo', sql%rowcount = 1);
    confere('portal não enfileira aviso de protocolo de outro cliente (ORA-28115)',
        espera_erro('insert into protocolo_notificacao (protocolo_id, evento, canal, lado_destino, destino) values ('
                    || l_pro_2 || q'[, 'MENSAGEM', 'EMAIL', 'ESCRITORIO', 'a@teste.local')]', -28115));
    confere('portal não abre protocolo para outro cliente (ORA-28115)',
        espera_erro('insert into protocolo (ano, sequencial, cliente_id, titulo, origem) values (2026, 8, '
                    || l_cli_a2 || q'[, 'x', 'CLIENTE')]', -28115));
    insert into protocolo_interacao (protocolo_id, tipo, texto, autor_id, autor_lado)
    values (l_pro_1, 'MENSAGEM', 'Segue o extrato.', l_por_a, 'CLIENTE');
    confere('portal responde o próprio protocolo', sql%rowcount = 1);
    -- a política do portal exige VISIVEL_CLIENTE = 'S' na gravação (update_check):
    -- o VPD barra antes do CHECK
    confere('portal não grava nota interna (ORA-28115)',
        espera_erro('insert into protocolo_interacao (protocolo_id, tipo, texto, visivel_cliente, autor_lado) values ('
                    || l_pro_1 || q'[, 'NOTA_INTERNA', 'x', 'N', 'CLIENTE')]', -28115));
    update protocolo set situacao = 'EM_ANDAMENTO' where protocolo_id = l_pro_1;
    confere('portal volta o protocolo para EM_ANDAMENTO', sql%rowcount = 1);
    confere('portal não troca o responsável (ORA-20190)',
        espera_erro('update protocolo set responsavel_id = ' || l_por_a || ' where protocolo_id = ' || l_pro_1, -20190));
    confere('portal não encerra o protocolo (ORA-20190)',
        espera_erro(q'[update protocolo set situacao = 'ENCERRADO', encerrado_em = systimestamp where protocolo_id = ]' || l_pro_1, -20190));
    confere('portal não altera a linha do tempo (ORA-20191)',
        espera_erro(q'[update protocolo_interacao set texto = 'x' where interacao_id = ]' || l_int_1, -20191));
    confere('portal não altera o cadastro do cliente (ORA-20190)',
        espera_erro(q'[update cliente set razao_social = 'x' where cliente_id = ]' || l_cli_a, -20190));
    confere('portal não troca o próprio perfil (ORA-20190)',
        espera_erro(q'[update usuario set perfil = 'ADMINISTRADOR', cliente_id = null where usuario_id = ]' || l_por_a, -20190));
    confere('portal não remove arquivo do escritório (ORA-20190)',
        espera_erro(q'[update protocolo_arquivo set situacao = 'REMOVIDO', removido_em = systimestamp where lado = 'ESCRITORIO']', -20190));
    confere('portal não cria assunto (ORA-20190)',
        espera_erro(q'[insert into protocolo_assunto (nome) values ('invasor')]', -20190));

    -- link mágico (no script não há sessão do APEX: USAR_LINK define o contexto direto)
    pkg_ecloud_ctx.limpar_contexto;
    confere('link: token mal formado é recusado (ORA-20196)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_ctx.usar_link('xyz', '198.51.100.7'); end;]', -20196));
    confere('link: token desconhecido é recusado (ORA-20196)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_ctx.usar_link(']' || rpad('f', 64, 'e')
                    || q'[', '198.51.100.7'); end;]', -20196));
    confere('link: falha recusada não deixa contexto de sistema', not pkg_ecloud_ctx.is_sistema);
    confere('link: token válido abre o protocolo certo', pkg_ecloud_ctx.usar_link(upper(c_token), '198.51.100.7') = l_pro_1);
    confere('link: contexto LINK', pkg_ecloud_ctx.is_link and pkg_ecloud_ctx.is_portal);
    select count(*) into l_qtd from protocolo;
    confere('link vê só o seu protocolo (1)', l_qtd = 1);
    select count(*) into l_qtd from protocolo_interacao where visivel_cliente = 'N';
    confere('link não vê nota interna', l_qtd = 0);
    select count(*) into l_qtd from usuario;
    confere('link não vê contas (0)', l_qtd = 0);
    select count(*) into l_qtd from cliente;
    confere('link vê só o próprio cadastro de cliente (1)', l_qtd = 1);
    confere('link: 0 linhas em SIMULACAO', contar('simulacao') = 0);
    pkg_ecloud_ctx.definir_contexto_sistema;
    select count(*) into l_qtd from protocolo_link where link_id = l_lnk and usos = 1 and ultimo_ip = '198.51.100.7';
    confere('link: uso registrado (usos e IP)', l_qtd = 1);
    update protocolo_link set revogado_em = systimestamp where link_id = l_lnk;
    pkg_ecloud_ctx.limpar_contexto;
    confere('link revogado é recusado (ORA-20196)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_ctx.usar_link(']' || c_token || q'[', '198.51.100.7'); end;]', -20196));
    pkg_ecloud_ctx.definir_contexto_sistema;
    insert into protocolo_link_falha (ip)
    select '203.0.113.9' from dual connect by level <= pkg_ecloud_ctx.c_link_falhas_ip_hora;
    pkg_ecloud_ctx.limpar_contexto;
    confere('link: IP com muitas falhas é barrado (ORA-20197)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_ctx.usar_link(']' || c_token || q'[', '203.0.113.9'); end;]', -20197));

    pkg_ecloud_ctx.limpar_contexto;
    for i in 1 .. l_tabelas_protocolo.count loop
        confere('sem contexto: 0 linhas em ' || l_tabelas_protocolo(i), contar(l_tabelas_protocolo(i)) = 0);
    end loop;

    ----------------------------------------------------------------------------
    -- Cobrança de honorários (01i_tabelas_honorarios.sql)
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto_sistema;

    -- chave Pix do escritório: normalização e regras
    update escritorio
       set pix_tipo_chave = 'telefone', pix_chave = '(51) 99999-0000',
           pix_recebedor = ' Escritorio A ', pix_cidade = 'PORTO ALEGRE'
     where escritorio_id = l_esc_a;
    select count(*) into l_qtd from escritorio
     where escritorio_id = l_esc_a and pix_tipo_chave = 'TELEFONE' and pix_chave = '+5551999990000'
       and pix_recebedor = 'Escritorio A';
    confere('chave Pix telefone ganha +55 e só dígitos', l_qtd = 1);
    update escritorio set pix_tipo_chave = 'CNPJ', pix_chave = '11.222.333/0001-81' where escritorio_id = l_esc_a;
    select count(*) into l_qtd from escritorio where escritorio_id = l_esc_a and pix_chave = '11222333000181';
    confere('chave Pix CNPJ sem máscara', l_qtd = 1);
    confere('chave Pix sem recebedor é rejeitada (ORA-02290)',
        espera_erro('update escritorio set pix_recebedor = null where escritorio_id = ' || l_esc_a, -2290));
    confere('chave Pix CPF com 10 dígitos é rejeitada (ORA-02290)',
        espera_erro(q'[update escritorio set pix_tipo_chave = 'CPF', pix_chave = '1234567890' where escritorio_id = ]' || l_esc_a, -2290));
    confere('chave aleatória fora do formato UUID é rejeitada (ORA-02290)',
        espera_erro(q'[update escritorio set pix_tipo_chave = 'ALEATORIA', pix_chave = 'abc' where escritorio_id = ]' || l_esc_a, -2290));
    confere('cidade do Pix com mais de 15 caracteres é rejeitada (ORA-12899)',
        espera_erro(q'[update escritorio set pix_cidade = 'SAO JOSE DOS CAMPOS' where escritorio_id = ]' || l_esc_a, -12899));

    -- contas
    insert into honorario_conta (escritorio_id, provedor, ambiente, credencial, chave_final, padrao)
    values (l_esc_a, 'asaas', 'sandbox', null, '1234', 'S')
    returning conta_id into l_hct_a;
    insert into honorario_conta (escritorio_id, provedor, ambiente)
    values (l_esc_a, 'STONE', 'PRODUCAO')
    returning conta_id into l_hct_a2;
    insert into honorario_conta (escritorio_id, provedor, ambiente)
    values (l_esc_b, 'STONE', 'PRODUCAO')
    returning conta_id into l_hct_b;
    select count(*) into l_qtd from honorario_conta
     where conta_id = l_hct_a and provedor = 'ASAAS' and ambiente = 'SANDBOX'
       and regexp_like(aviso_token, '^[0-9a-f]{64}$');
    confere('conta normalizada e token da rota do aviso sorteado', l_qtd = 1);
    confere('conta repetida (provedor + ambiente) é rejeitada (ORA-00001)',
        espera_erro('insert into honorario_conta (escritorio_id, provedor, ambiente) values (' || l_esc_a || q'[, 'ASAAS', 'SANDBOX')]', -1));
    confere('segunda conta padrão no escritório é rejeitada (ORA-00001)',
        espera_erro(q'[update honorario_conta set padrao = 'S' where conta_id = ]' || l_hct_a2, -1));
    confere('credencial fora do padrão HON_<id> é rejeitada (ORA-02290)',
        espera_erro(q'[update honorario_conta set credencial = 'STONE_API_KEY' where conta_id = ]' || l_hct_a, -2290));
    confere('provedor desconhecido é rejeitado (ORA-02290)',
        espera_erro('insert into honorario_conta (escritorio_id, provedor) values (' || l_esc_a || q'[, 'PAYPAL')]', -2290));
    update honorario_conta set credencial = 'HON_' || conta_id where conta_id = l_hct_a;

    -- contratos
    insert into honorario_contrato (escritorio_id, cliente_id, valor, dia_vencimento, meio, conta_id, forma, competencia_inicio)
    values (l_esc_a, l_cli_a, 850, 10, 'asaas', l_hct_a, 'boleto', date '2026-12-15')
    returning contrato_id into l_hctr_a;
    insert into honorario_contrato (escritorio_id, cliente_id, valor, dia_vencimento, meio, competencia_inicio)
    values (l_esc_a, l_cli_a2, 500, 5, 'PIX_ESTATICO', date '2026-12-01')
    returning contrato_id into l_hctr_p;
    insert into honorario_contrato (escritorio_id, cliente_id, valor, dia_vencimento, meio, conta_id, competencia_inicio)
    values (l_esc_b, l_cli_b, 300, 20, 'STONE', l_hct_b, date '2026-12-01')
    returning contrato_id into l_hctr_b;
    select count(*) into l_qtd from honorario_contrato
     where contrato_id = l_hctr_a and competencia_inicio = date '2026-12-01' and meio = 'ASAAS' and forma = 'BOLETO';
    confere('contrato: competência no dia 1 e meio/forma em maiúsculas', l_qtd = 1);
    confere('contrato com conta de outro meio é rejeitado (ORA-20210)',
        espera_erro('insert into honorario_contrato (escritorio_id, cliente_id, valor, dia_vencimento, meio, conta_id, competencia_inicio) values ('
                    || l_esc_a || ', ' || l_cli_a || q'[, 1, 1, 'ASAAS', ]' || l_hct_a2 || q'[, date '2026-12-01')]', -20210));
    confere('contrato com conta de outro escritório é rejeitado (ORA-02291)',
        espera_erro('insert into honorario_contrato (escritorio_id, cliente_id, valor, dia_vencimento, meio, conta_id, competencia_inicio) values ('
                    || l_esc_a || ', ' || l_cli_a || q'[, 1, 1, 'STONE', ]' || l_hct_b || q'[, date '2026-12-01')]', -2291));
    confere('contrato para cliente de outro escritório é rejeitado (ORA-02291)',
        espera_erro('insert into honorario_contrato (escritorio_id, cliente_id, valor, dia_vencimento, meio, competencia_inicio) values ('
                    || l_esc_a || ', ' || l_cli_b || q'[, 1, 1, 'PIX_ESTATICO', date '2026-12-01')]', -2291));
    confere('Pix estático com conta é rejeitado (ORA-02290)',
        espera_erro('update honorario_contrato set conta_id = ' || l_hct_a || ' where contrato_id = ' || l_hctr_p, -2290));
    confere('Pix estático por boleto é rejeitado (ORA-02290)',
        espera_erro(q'[update honorario_contrato set forma = 'BOLETO' where contrato_id = ]' || l_hctr_p, -2290));
    confere('vencimento no dia 31 é rejeitado (ORA-02290)',
        espera_erro('update honorario_contrato set dia_vencimento = 31 where contrato_id = ' || l_hctr_a, -2290));
    confere('valor zero é rejeitado (ORA-02290)',
        espera_erro('update honorario_contrato set valor = 0 where contrato_id = ' || l_hctr_a, -2290));

    -- cobranças
    insert into honorario_cobranca (escritorio_id, contrato_id, cliente_id, competencia, descricao, valor, vencimento, meio, conta_id, forma)
    values (l_esc_a, l_hctr_a, l_cli_a, date '2026-12-01', 'Honorários 12/2026', 850, date '2026-12-10', 'ASAAS', l_hct_a, 'BOLETO')
    returning cobranca_id into l_hcob_a;
    insert into honorario_cobranca (escritorio_id, contrato_id, cliente_id, competencia, descricao, valor, vencimento, meio, forma, situacao, pix_txid)
    values (l_esc_a, l_hctr_p, l_cli_a2, date '2026-12-01', 'Honorários 12/2026', 500, date '2026-12-05', 'PIX_ESTATICO', 'PIX', 'PENDENTE', 'HON1')
    returning cobranca_id into l_hcob_p;
    insert into honorario_cobranca (escritorio_id, contrato_id, cliente_id, competencia, descricao, valor, vencimento, meio, conta_id, forma)
    values (l_esc_b, l_hctr_b, l_cli_b, date '2026-12-01', 'Honorários 12/2026', 300, date '2026-12-20', 'STONE', l_hct_b, 'PIX')
    returning cobranca_id into l_hcob_b;
    confere('segunda cobrança viva da mesma competência é rejeitada (ORA-00001)',
        espera_erro('insert into honorario_cobranca (escritorio_id, contrato_id, cliente_id, competencia, descricao, valor, vencimento, meio, conta_id, forma) values ('
                    || l_esc_a || ', ' || l_hctr_a || ', ' || l_cli_a
                    || q'[, date '2026-12-01', 'x', 850, date '2026-12-10', 'ASAAS', ]' || l_hct_a || q'[, 'BOLETO')]', -1));
    confere('Pix estático A_EMITIR é rejeitado (ORA-02290)',
        espera_erro(q'[update honorario_cobranca set situacao = 'A_EMITIR' where cobranca_id = ]' || l_hcob_p, -2290));
    confere('txid com caractere inválido é rejeitado (ORA-02290)',
        espera_erro(q'[update honorario_cobranca set pix_txid = 'HON-1' where cobranca_id = ]' || l_hcob_p, -2290));
    confere('txid em cobrança de provedor é rejeitado (ORA-02290)',
        espera_erro(q'[update honorario_cobranca set pix_txid = 'HON9' where cobranca_id = ]' || l_hcob_a, -2290));
    confere('PAGO sem data e valor é rejeitado (ORA-02290)',
        espera_erro(q'[update honorario_cobranca set situacao = 'PAGO' where cobranca_id = ]' || l_hcob_p, -2290));
    confere('última resposta que não é JSON é rejeitada (ORA-02290)',
        espera_erro(q'[update honorario_cobranca set ultima_resposta = 'x' where cobranca_id = ]' || l_hcob_a, -2290));
    update honorario_cobranca
       set situacao = 'PENDENTE', provedor_cobranca_id = 'pay_teste_1', emitida_em = systimestamp
     where cobranca_id = l_hcob_a;
    confere('cobrança emitida não muda o valor (ORA-20211)',
        espera_erro('update honorario_cobranca set valor = 900 where cobranca_id = ' || l_hcob_a, -20211));
    update honorario_cobranca set situacao = 'CANCELADO', cancelada_em = systimestamp where cobranca_id = l_hcob_a;
    insert into honorario_cobranca (escritorio_id, contrato_id, cliente_id, competencia, descricao, valor, vencimento, meio, conta_id, forma)
    values (l_esc_a, l_hctr_a, l_cli_a, date '2026-12-01', 'Honorários 12/2026 (reemissão)', 850, date '2026-12-12', 'ASAAS', l_hct_a, 'BOLETO')
    returning cobranca_id into l_hcob_a2;
    confere('cancelada libera a competência para reemitir', l_hcob_a2 is not null);
    confere('id do provedor repetido no mesmo meio é rejeitado (ORA-00001)',
        espera_erro(q'[update honorario_cobranca set provedor_cobranca_id = 'pay_teste_1' where cobranca_id = ]' || l_hcob_a2, -1));
    update honorario_cobranca set provedor_cobranca_id = 'pay_teste_1' where cobranca_id = l_hcob_b;
    confere('mesmo id em outro meio é aceito', sql%rowcount = 1);
    update honorario_cobranca
       set situacao = 'PAGO', pago_em = date '2026-12-04', valor_pago = 500, baixa_manual = 'S', forma_pagamento = 'PIX'
     where cobranca_id = l_hcob_p;
    confere('baixa manual do Pix estático', sql%rowcount = 1);

    insert into honorario_evento (escritorio_id, cobranca_id, tipo, situacao_de, situacao_para)
    values (l_esc_a, l_hcob_p, 'BAIXA_MANUAL', 'PENDENTE', 'PAGO');
    insert into honorario_aviso (provedor, corpo)
    values ('ASAAS', '{"event":"PAYMENT_RECEIVED","payment":{"id":"pay_x"}}')
    returning aviso_id into l_hav;
    confere('aviso que não é JSON é rejeitado (ORA-02290)',
        espera_erro(q'[insert into honorario_aviso (provedor, corpo) values ('ASAAS', 'não é json')]', -2290));
    confere('aviso com cobrança e sem conta é rejeitado (ORA-02290)',
        espera_erro('update honorario_aviso set cobranca_id = ' || l_hcob_p || ' where aviso_id = ' || l_hav, -2290));

    -- escritório A
    pkg_ecloud_ctx.definir_contexto('teste_contador_a');
    select count(*) into l_qtd from honorario_conta;
    confere('A vê só as próprias contas (2)', l_qtd = 2);
    select count(*) into l_qtd from honorario_cobranca where cobranca_id = l_hcob_b;
    confere('A não vê cobrança de B', l_qtd = 0);
    select count(*) into l_qtd from honorario_contrato;
    confere('A vê só os próprios contratos (2)', l_qtd = 2);
    update honorario_cobranca set descricao = 'alterado' where cobranca_id = l_hcob_b;
    confere('A não altera cobrança de B (0 linhas)', sql%rowcount = 0);
    update honorario_conta set apelido = 'invasor' where conta_id = l_hct_b;
    confere('A não altera conta de B (0 linhas)', sql%rowcount = 0);
    select count(*) into l_qtd from honorario_aviso where aviso_id = l_hav;
    confere('A não vê aviso sem escritório', l_qtd = 0);
    confere('A não altera a linha do tempo (ORA-20212)',
        espera_erro('delete from honorario_evento where cobranca_id = ' || l_hcob_p, -20212));
    confere('A não insere contrato em B (ORA-28115)',
        espera_erro('insert into honorario_contrato (escritorio_id, cliente_id, valor, dia_vencimento, meio, competencia_inicio) values ('
                    || l_esc_b || ', ' || l_cli_b || q'[, 1, 1, 'PIX_ESTATICO', date '2026-12-01')]', -28115));

    -- escritório B
    pkg_ecloud_ctx.definir_contexto('TESTE_ADMIN_B');
    select count(*) into l_qtd from honorario_cobranca;
    confere('B vê só a própria cobrança (1)', l_qtd = 1);

    -- admin da plataforma vê o aviso sem escritório
    pkg_ecloud_ctx.definir_contexto('TESTE_PLATAFORMA');
    select count(*) into l_qtd from honorario_aviso where aviso_id = l_hav;
    confere('admin plataforma vê aviso sem escritório', l_qtd = 1);

    -- portal do cliente A: nada dos honorários (fase 1)
    pkg_ecloud_ctx.definir_contexto('teste_portal_a');
    for i in 1 .. l_tabelas_honorario.count loop
        confere('portal: 0 linhas em ' || l_tabelas_honorario(i), contar(l_tabelas_honorario(i)) = 0);
    end loop;

    pkg_ecloud_ctx.limpar_contexto;
    for i in 1 .. l_tabelas_honorario.count loop
        confere('sem contexto: 0 linhas em ' || l_tabelas_honorario(i), contar(l_tabelas_honorario(i)) = 0);
    end loop;

    ----------------------------------------------------------------------------
    -- Chat interno (01j_tabelas_chat.sql)
    -- Inclusões diretas nas tabelas (os pacotes são da fase 2): confere o
    -- isolamento entre escritórios, a privacidade entre colegas, a numeração,
    -- as marcas de leitura e as travas dos triggers.
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto_sistema;
    insert into usuario (escritorio_id, username, nome, email, perfil, cargo)
    values (l_esc_a, 'TESTE_CHAT_A2', 'Giovana Simas', 'chat.a2@teste.local', 'ASSISTENTE', 'Assistente fiscal')
    returning usuario_id into l_cu_a2;
    insert into usuario (escritorio_id, username, nome, email, perfil)
    values (l_esc_a, 'TESTE_CHAT_A3', 'Contador A3', 'chat.a3@teste.local', 'CONTADOR')
    returning usuario_id into l_cu_a3;
    select usuario_id into l_cu_a   from usuario where username = 'TESTE_CONTADOR_A';
    select usuario_id into l_cu_por from usuario where username = 'TESTE_PORTAL_A';
    select usuario_id into l_cu_b   from usuario where username = 'TESTE_ADMIN_B';
    select count(*) into l_qtd from usuario where usuario_id = l_cu_a2 and cargo = 'Assistente fiscal';
    confere('chat: USUARIO.CARGO gravado', l_qtd = 1);

    -- contador A abre a conversa direta com A2 (criador entra em MEMBROS)
    pkg_ecloud_ctx.definir_contexto('teste_contador_a');
    insert into chat_conversa (tipo, chave_direta)
    values ('DIRETA', least(l_cu_a, l_cu_a2) || ':' || greatest(l_cu_a, l_cu_a2))
    returning conversa_id into l_cnv_d;
    select membros into l_cmemb from chat_conversa where conversa_id = l_cnv_d;
    confere('chat: criador entra em MEMBROS', l_cmemb = ':' || l_cu_a || ':');
    insert into chat_participante (conversa_id, usuario_id) values (l_cnv_d, l_cu_a);
    insert into chat_participante (conversa_id, usuario_id) values (l_cnv_d, l_cu_a2);
    select membros into l_cmemb from chat_conversa where conversa_id = l_cnv_d;
    confere('chat: MEMBROS recalculado com os dois',
        l_cmemb = ':' || least(l_cu_a, l_cu_a2) || ':' || greatest(l_cu_a, l_cu_a2) || ':');
    confere('chat: segunda conversa direta com a mesma pessoa é rejeitada (ORA-00001)',
        espera_erro(q'[insert into chat_conversa (tipo, chave_direta) values ('DIRETA', ']'
                    || least(l_cu_a, l_cu_a2) || ':' || greatest(l_cu_a, l_cu_a2) || q'[')]', -1));
    confere('chat: terceira pessoa na conversa direta é rejeitada (ORA-20223)',
        espera_erro('insert into chat_participante (conversa_id, usuario_id) values ('
                    || l_cnv_d || ', ' || l_cu_a3 || ')', -20223));
    confere('chat: cliente do portal não participa (ORA-20223)',
        espera_erro('insert into chat_participante (conversa_id, usuario_id) values ('
                    || l_cnv_d || ', ' || l_cu_por || ')', -20223));
    confere('chat: usuário de outro escritório não participa (ORA-20223)',
        espera_erro('insert into chat_participante (conversa_id, usuario_id) values ('
                    || l_cnv_d || ', ' || l_cu_b || ')', -20223));
    confere('chat: grupo sem título é rejeitado (ORA-02290)',
        espera_erro(q'[insert into chat_conversa (tipo) values ('GRUPO')]', -2290));

    -- mensagens: numeração por conversa e autor = quem está conectado
    insert into chat_mensagem (conversa_id, texto) values (l_cnv_d, 'Olá! ' || unistr('\D83D\DC4B'))
    returning mensagem_id, seq into l_cmsg_1, l_cseq;
    confere('chat: primeira mensagem recebe SEQ 1', l_cseq = 1);
    insert into chat_mensagem (conversa_id, texto) values (l_cnv_d, 'Tudo certo com o fechamento?')
    returning mensagem_id, seq into l_cmsg_2, l_cseq;
    confere('chat: segunda mensagem recebe SEQ 2', l_cseq = 2);
    select ultima_seq into l_cseq from chat_conversa where conversa_id = l_cnv_d;
    confere('chat: conversa guarda a última SEQ', l_cseq = 2);
    select count(*) into l_qtd from chat_participante
     where conversa_id = l_cnv_d and usuario_id = l_cu_a and ultima_lida_seq = 2 and ultima_entregue_seq = 2;
    confere('chat: autor já leu as próprias mensagens', l_qtd = 1);
    select count(*) into l_qtd from chat_mensagem where mensagem_id = l_cmsg_1 and escritorio_id = l_esc_a and autor_usuario_id = l_cu_a;
    confere('chat: mensagem herdou escritório e autor', l_qtd = 1);
    confere('chat: mensagem em nome de outro é rejeitada (ORA-20220)',
        espera_erro(q'[insert into chat_mensagem (conversa_id, autor_usuario_id, texto) values (]'
                    || l_cnv_d || ', ' || l_cu_a2 || q'[, 'falsa')]', -20220));
    confere('chat: mensagem vazia é rejeitada (ORA-02290)',
        espera_erro('insert into chat_mensagem (conversa_id) values (' || l_cnv_d || ')', -2290));
    confere('chat: texto acima de 4000 caracteres é rejeitado (ORA-02290)',
        espera_erro(q'[declare l clob; begin l := rpad('x', 4000, 'x') || 'x'; insert into chat_mensagem (conversa_id, texto) values (]'
                    || l_cnv_d || ', l); end;', -2290));
    confere('chat: mensagem não é excluída pela tela (ORA-20221)',
        espera_erro('delete from chat_mensagem where mensagem_id = ' || l_cmsg_1, -20221));
    confere('chat: numeração da mensagem não muda (ORA-20221)',
        espera_erro('update chat_mensagem set seq = 9 where mensagem_id = ' || l_cmsg_1, -20221));
    confere('chat: tipo da conversa não muda (ORA-20221)',
        espera_erro(q'[update chat_conversa set tipo = 'GRUPO', titulo = 'x', chave_direta = null where conversa_id = ]' || l_cnv_d, -20221));
    confere('chat: A não marca leitura no lugar de A2 (ORA-20220)',
        espera_erro('update chat_participante set ultima_lida_seq = 2 where conversa_id = '
                    || l_cnv_d || ' and usuario_id = ' || l_cu_a2, -20220));

    -- anexo pendente: tamanho calculado, nome sem pasta, MIME conferido
    insert into chat_anexo (conversa_id, nome_arquivo, mime_type, conteudo)
    values (l_cnv_d, 'C:\Users\x\balancete.pdf', 'Application/PDF', utl_raw.cast_to_raw('%PDF-1.4 teste'))
    returning anexo_id into l_canx;
    select count(*) into l_qtd from chat_anexo
     where anexo_id = l_canx and tamanho = 14 and nome_arquivo = 'balancete.pdf'
       and mime_type = 'application/pdf' and mensagem_id is null and autor_usuario_id = l_cu_a;
    confere('chat: anexo pendente com tamanho, nome e MIME normalizados', l_qtd = 1);
    confere('chat: anexo com MIME inválido é rejeitado (ORA-02290)',
        espera_erro(q'[insert into chat_anexo (conversa_id, nome_arquivo, mime_type, conteudo) values (]'
                    || l_cnv_d || q'[, 'a.bin', 'nada', utl_raw.cast_to_raw('x'))]', -2290));
    update chat_anexo set mensagem_id = l_cmsg_2 where anexo_id = l_canx;
    update chat_mensagem set qtd_anexos = 1 where mensagem_id = l_cmsg_2;
    confere('chat: autor vincula o anexo à mensagem', sql%rowcount = 1);
    confere('chat: anexo vinculado não troca de mensagem (ORA-20221)',
        espera_erro('update chat_anexo set mensagem_id = ' || l_cmsg_1 || ' where anexo_id = ' || l_canx, -20221));

    -- grupo: A cria, entra primeiro e inclui A3
    insert into chat_conversa (tipo, titulo) values ('GRUPO', '  Fechamento mensal  ')
    returning conversa_id into l_cnv_g;
    insert into chat_participante (conversa_id, usuario_id, papel) values (l_cnv_g, l_cu_a, 'admin');
    insert into chat_participante (conversa_id, usuario_id) values (l_cnv_g, l_cu_a3);
    select count(*) into l_qtd from chat_conversa
     where conversa_id = l_cnv_g and titulo = 'Fechamento mensal' and criado_por_usuario_id = l_cu_a;
    confere('chat: grupo com título aparado e criador', l_qtd = 1);
    select count(*) into l_qtd from chat_participante where conversa_id = l_cnv_g and usuario_id = l_cu_a and papel = 'ADMIN';
    confere('chat: papel normalizado (ADMIN)', l_qtd = 1);
    insert into chat_mensagem (conversa_id, texto) values (l_cnv_g, 'Reunião às 15h')
    returning seq into l_cseq;
    confere('chat: numeração é por conversa (grupo começa em 1)', l_cseq = 1);
    insert into chat_presenca (usuario_id) values (l_cu_a);
    confere('chat: A registra a própria presença', sql%rowcount = 1);
    confere('chat: A não registra presença de A2 (ORA-20220)',
        espera_erro('insert into chat_presenca (usuario_id) values (' || l_cu_a2 || ')', -20220));

    -- A2: vê a conversa direta, não vê o grupo; marca leitura
    pkg_ecloud_ctx.definir_contexto('TESTE_CHAT_A2');
    select count(*) into l_qtd from chat_conversa;
    confere('chat: A2 vê só a conversa direta (1)', l_qtd = 1);
    select count(*) into l_qtd from chat_mensagem;
    confere('chat: A2 vê as 2 mensagens da direta', l_qtd = 2);
    select count(*) into l_qtd from chat_anexo;
    confere('chat: A2 vê o anexo da direta', l_qtd = 1);
    select count(*) into l_qtd from chat_participante where conversa_id = l_cnv_g;
    confere('chat: A2 não vê participantes do grupo', l_qtd = 0);
    update chat_participante set ultima_lida_seq = 1 where conversa_id = l_cnv_d and usuario_id = l_cu_a2;
    select count(*) into l_qtd from chat_participante
     where conversa_id = l_cnv_d and usuario_id = l_cu_a2 and ultima_lida_seq = 1 and ultima_entregue_seq = 1;
    confere('chat: ler marca também como entregue', l_qtd = 1);
    update chat_participante set ultima_entregue_seq = 2 where conversa_id = l_cnv_d and usuario_id = l_cu_a2;
    update chat_participante set ultima_lida_seq = 0, ultima_entregue_seq = 0 where conversa_id = l_cnv_d and usuario_id = l_cu_a2;
    select count(*) into l_qtd from chat_participante
     where conversa_id = l_cnv_d and usuario_id = l_cu_a2 and ultima_lida_seq = 1 and ultima_entregue_seq = 2;
    confere('chat: marcas de entrega e leitura não regridem', l_qtd = 1);
    confere('chat: A2 não edita mensagem de A (ORA-20220)',
        espera_erro(q'[update chat_mensagem set texto = 'alterado' where mensagem_id = ]' || l_cmsg_1, -20220));
    confere('chat: A2 não escreve no grupo de que não participa (ORA-20220)',
        espera_erro(q'[insert into chat_mensagem (conversa_id, texto) values (]' || l_cnv_g || q'[, 'intrusa')]', -20220));
    confere('chat: A2 não remove anexo de A (ORA-20220)',
        espera_erro('delete from chat_anexo where anexo_id = ' || l_canx, -20220));
    select count(*) into l_qtd from chat_presenca where usuario_id = l_cu_a;
    confere('chat: A2 vê a presença de A (mesmo escritório)', l_qtd = 1);

    -- A apaga a própria mensagem: texto some e não volta
    pkg_ecloud_ctx.definir_contexto('teste_contador_a');
    update chat_mensagem set texto = null, apagada_em = systimestamp where mensagem_id = l_cmsg_1;
    confere('chat: autor apaga a própria mensagem', sql%rowcount = 1);
    confere('chat: mensagem apagada não volta (ORA-20221)',
        espera_erro(q'[update chat_mensagem set texto = 'voltei', apagada_em = null where mensagem_id = ]' || l_cmsg_1, -20221));

    -- A3: vê só o grupo
    pkg_ecloud_ctx.definir_contexto('TESTE_CHAT_A3');
    select count(*) into l_qtd from chat_conversa;
    confere('chat: A3 vê só o grupo (1)', l_qtd = 1);
    select count(*) into l_qtd from chat_mensagem where conversa_id = l_cnv_d;
    confere('chat: A3 não lê a conversa direta de A com A2', l_qtd = 0);
    select count(*) into l_qtd from chat_anexo;
    confere('chat: A3 não vê o anexo da direta', l_qtd = 0);
    confere('chat: A3 não escreve na conversa direta alheia (ORA-20220)',
        espera_erro(q'[insert into chat_mensagem (conversa_id, texto) values (]' || l_cnv_d || q'[, 'intruso')]', -20220));

    -- saída do grupo (o pacote faz no contexto de sistema do escritório)
    pkg_ecloud_ctx.definir_contexto_sistema(l_esc_a);
    update chat_participante set saiu_em = systimestamp where conversa_id = l_cnv_g and usuario_id = l_cu_a3;
    select membros into l_cmemb from chat_conversa where conversa_id = l_cnv_g;
    confere('chat: quem sai deixa MEMBROS', l_cmemb = ':' || l_cu_a || ':');
    pkg_ecloud_ctx.definir_contexto('TESTE_CHAT_A3');
    select count(*) into l_qtd from chat_conversa;
    confere('chat: A3 não vê mais o grupo depois de sair', l_qtd = 0);

    -- admin da plataforma no escritório A: não lê conversas da equipe
    pkg_ecloud_ctx.definir_contexto('TESTE_PLATAFORMA');
    select count(*) into l_qtd from chat_conversa;
    confere('chat: admin da plataforma não vê conversas alheias', l_qtd = 0);
    select count(*) into l_qtd from chat_mensagem;
    confere('chat: admin da plataforma não lê mensagens alheias', l_qtd = 0);

    -- escritório B: nada do chat de A
    pkg_ecloud_ctx.definir_contexto('TESTE_ADMIN_B');
    for i in 1 .. l_tabelas_chat.count loop
        confere('chat: B vê 0 linhas em ' || l_tabelas_chat(i), contar(l_tabelas_chat(i)) = 0);
    end loop;
    confere('chat: B não cria conversa no escritório A (ORA-28115)',
        espera_erro(q'[insert into chat_conversa (escritorio_id, tipo, titulo) values (]' || l_esc_a || q'[, 'GRUPO', 'Invasor')]', -28115));

    -- sistema com escritório (jobs): vê o escritório inteiro
    pkg_ecloud_ctx.definir_contexto_sistema(l_esc_a);
    select count(*) into l_qtd from chat_conversa where conversa_id in (l_cnv_d, l_cnv_g);
    confere('chat: sistema do escritório vê todas as conversas (2)', l_qtd = 2);

    -- portal do cliente e sem contexto: nada
    pkg_ecloud_ctx.definir_contexto('teste_portal_a');
    for i in 1 .. l_tabelas_chat.count loop
        confere('chat: portal vê 0 linhas em ' || l_tabelas_chat(i), contar(l_tabelas_chat(i)) = 0);
    end loop;
    pkg_ecloud_ctx.limpar_contexto;
    for i in 1 .. l_tabelas_chat.count loop
        confere('chat: sem contexto, 0 linhas em ' || l_tabelas_chat(i), contar(l_tabelas_chat(i)) = 0);
    end loop;

    ----------------------------------------------------------------------------
    -- Chat com cliente (tipo CLIENTE, 04/12/2026): uma conversa por cliente;
    -- o portal vê só a do próprio cliente, a equipe inteira vê todas (caixa
    -- comum), o link mágico e o outro cliente não veem nada.
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto_sistema;
    insert into usuario (escritorio_id, username, nome, email, perfil, cliente_id)
    values (l_esc_a, 'TESTE_CHAT_POR2', 'Pessoa do Outro Cliente', 'chat.por2@teste.local', 'CLIENTE', l_cli_a2)
    returning usuario_id into l_cu_por2;

    -- portal do cliente A abre a conversa com o escritório
    pkg_ecloud_ctx.definir_contexto('teste_portal_a');
    confere('chat cliente: portal não cria conversa interna (ORA-20220)',
        espera_erro(q'[insert into chat_conversa (tipo, titulo) values ('GRUPO', 'Pelo portal')]', -20220));
    confere('chat cliente: portal não abre conversa de outro cliente (ORA-20220)',
        espera_erro(q'[insert into chat_conversa (tipo, cliente_id) values ('CLIENTE', ]' || l_cli_a2 || ')', -20220));
    insert into chat_conversa (tipo, cliente_id) values ('CLIENTE', l_cli_a)
    returning conversa_id into l_cnv_c;
    -- LADO informado pela tela é ignorado: o trigger grava pelo perfil
    insert into chat_participante (conversa_id, usuario_id, lado) values (l_cnv_c, l_cu_por, 'EQUIPE');
    insert into chat_mensagem (conversa_id, texto) values (l_cnv_c, 'Bom dia! Enviei a nota de novembro.')
    returning mensagem_id into l_cmsg_c;
    select count(*) into l_qtd from chat_mensagem
     where mensagem_id = l_cmsg_c and autor_usuario_id = l_cu_por and autor_nome = 'Pessoa do Cliente A';
    confere('chat cliente: mensagem do portal com autor e AUTOR_NOME', l_qtd = 1);
    confere('chat cliente: segunda conversa do mesmo cliente é rejeitada (ORA-00001)',
        espera_erro(q'[insert into chat_conversa (tipo, cliente_id) values ('CLIENTE', ]' || l_cli_a || ')', -1));
    select count(*) into l_qtd from chat_conversa;
    confere('chat cliente: portal vê só a conversa do próprio cliente (1)', l_qtd = 1);
    select count(*) into l_qtd from chat_mensagem where conversa_id in (l_cnv_d, l_cnv_g);
    confere('chat cliente: portal não lê conversas internas', l_qtd = 0);
    select count(*) into l_qtd from chat_anexo;
    confere('chat cliente: portal não vê anexos internos', l_qtd = 0);
    confere('chat cliente: portal não entra em conversa interna (ORA-20220)',
        espera_erro('insert into chat_participante (conversa_id, usuario_id) values ('
                    || l_cnv_d || ', ' || l_cu_por || ')', -20220));
    confere('chat cliente: portal não escreve em conversa interna (ORA-20220)',
        espera_erro(q'[insert into chat_mensagem (conversa_id, texto) values (]' || l_cnv_d || q'[, 'intruso')]', -20220));
    insert into chat_presenca (usuario_id) values (l_cu_por);
    select count(*) into l_qtd from chat_presenca;
    confere('chat cliente: portal grava e vê só a própria presença (1)', l_qtd = 1);

    -- equipe: A2 vê a conversa do cliente sem participar e responde
    pkg_ecloud_ctx.definir_contexto('TESTE_CHAT_A2');
    select count(*) into l_qtd from chat_conversa where conversa_id = l_cnv_c;
    confere('chat cliente: equipe vê a conversa do cliente sem participar (caixa comum)', l_qtd = 1);
    select count(*) into l_qtd from chat_mensagem where conversa_id = l_cnv_c;
    confere('chat cliente: equipe lê a mensagem do cliente', l_qtd = 1);
    select count(*) into l_qtd from chat_conversa where conversa_id = l_cnv_g;
    confere('chat cliente: equipe continua sem ver grupo alheio', l_qtd = 0);
    insert into chat_participante (conversa_id, usuario_id, papel) values (l_cnv_c, l_cu_a2, 'ADMIN');
    select count(*) into l_qtd from chat_participante where conversa_id = l_cnv_c and usuario_id = l_cu_a2 and papel = 'MEMBRO';
    confere('chat cliente: participante da conversa do cliente é sempre MEMBRO', l_qtd = 1);
    select count(*) into l_qtd from chat_participante
     where conversa_id = l_cnv_c
       and ((usuario_id = l_cu_a2 and lado = 'EQUIPE') or (usuario_id = l_cu_por and lado = 'CLIENTE'));
    confere('chat cliente: LADO pelo perfil (equipe e cliente)', l_qtd = 2);
    confere('chat cliente: LADO não muda (ORA-20221)',
        espera_erro(q'[update chat_participante set lado = 'CLIENTE' where conversa_id = ]' || l_cnv_c
                    || ' and usuario_id = ' || l_cu_a2, -20221));
    insert into chat_mensagem (conversa_id, texto) values (l_cnv_c, 'Recebida, obrigada!')
    returning mensagem_id into l_cmsg_e;
    select count(*) into l_qtd from chat_mensagem where mensagem_id = l_cmsg_e and autor_nome = 'Giovana Simas';
    confere('chat cliente: resposta da equipe com AUTOR_NOME', l_qtd = 1);
    confere('chat cliente: pessoa de outro cliente não entra (ORA-20223)',
        espera_erro('insert into chat_participante (conversa_id, usuario_id) values ('
                    || l_cnv_c || ', ' || l_cu_por2 || ')', -20223));
    confere('chat cliente: cliente da conversa não muda (ORA-20221)',
        espera_erro('update chat_conversa set cliente_id = ' || l_cli_a2 || ' where conversa_id = ' || l_cnv_c, -20221));
    confere('chat cliente: conversa CLIENTE sem cliente é rejeitada (ORA-02290)',
        espera_erro(q'[insert into chat_conversa (tipo) values ('CLIENTE')]', -2290));
    confere('chat cliente: conversa CLIENTE com título é rejeitada (ORA-02290)',
        espera_erro(q'[insert into chat_conversa (tipo, titulo, cliente_id) values ('CLIENTE', 'x', ]' || l_cli_a2 || ')', -2290));
    confere('chat cliente: AUTOR_NOME não muda (ORA-20221)',
        espera_erro(q'[update chat_mensagem set autor_nome = 'Outro' where mensagem_id = ]' || l_cmsg_e, -20221));

    -- portal A de novo: lê a resposta (nome vem da mensagem) e não mexe nela
    pkg_ecloud_ctx.definir_contexto('teste_portal_a');
    select count(*) into l_qtd from chat_mensagem where conversa_id = l_cnv_c and autor_nome = 'Giovana Simas';
    confere('chat cliente: portal vê o nome de quem respondeu', l_qtd = 1);
    select count(*) into l_qtd from usuario where usuario_id = l_cu_a2;
    confere('chat cliente: portal continua sem ler USUARIO da equipe', l_qtd = 0);
    confere('chat cliente: portal não edita mensagem da equipe (ORA-20220)',
        espera_erro(q'[update chat_mensagem set texto = 'alterado' where mensagem_id = ]' || l_cmsg_e, -20220));
    select count(*) into l_qtd from chat_presenca where usuario_id = l_cu_a;
    confere('chat cliente: portal não vê a presença da equipe', l_qtd = 0);
    update chat_participante set ultima_lida_seq = 2 where conversa_id = l_cnv_c and usuario_id = l_cu_por;
    confere('chat cliente: portal marca a própria leitura', sql%rowcount = 1);

    -- pessoa do portal de outro cliente do mesmo escritório: nada
    pkg_ecloud_ctx.definir_contexto('TESTE_CHAT_POR2');
    for i in 1 .. l_tabelas_chat.count loop
        confere('chat cliente: outro cliente vê 0 linhas em ' || l_tabelas_chat(i), contar(l_tabelas_chat(i)) = 0);
    end loop;

    -- escritório B: nada da conversa do cliente de A
    pkg_ecloud_ctx.definir_contexto('TESTE_ADMIN_B');
    select count(*) into l_qtd from chat_conversa where conversa_id = l_cnv_c;
    confere('chat cliente: B não vê a conversa do cliente de A', l_qtd = 0);

    -- link mágico do cliente A: nada do chat (não identifica a pessoa)
    pkg_ecloud_ctx.definir_contexto_sistema;
    insert into protocolo_link (escritorio_id, protocolo_id, usuario_id, canal, destino, token_hash, expira_em)
    values (l_esc_a, l_pro_1, l_por_a, 'EMAIL', 'portal@teste.local',
            rawtohex(standard_hash(lower(c_token2), 'SHA256')), systimestamp + interval '7' day)
    returning link_id into l_lnk2;
    pkg_ecloud_ctx.limpar_contexto;
    confere('chat cliente: link mágico abre o protocolo', pkg_ecloud_ctx.usar_link(c_token2, '198.51.100.7') = l_pro_1);
    for i in 1 .. l_tabelas_chat.count loop
        confere('chat cliente: link mágico vê 0 linhas em ' || l_tabelas_chat(i), contar(l_tabelas_chat(i)) = 0);
    end loop;
    confere('chat cliente: link mágico não escreve na conversa (ORA-20220)',
        espera_erro(q'[insert into chat_mensagem (conversa_id, texto) values (]' || l_cnv_c || q'[, 'pelo link')]', -20220));

    -- sistema do escritório (jobs): vê a conversa do cliente
    pkg_ecloud_ctx.definir_contexto_sistema(l_esc_a);
    select count(*) into l_qtd from chat_conversa where conversa_id = l_cnv_c and tipo = 'CLIENTE' and cliente_id = l_cli_a;
    confere('chat cliente: sistema do escritório vê a conversa do cliente', l_qtd = 1);

    ----------------------------------------------------------------------------
    -- Limpeza
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.limpar_contexto;
    rollback to inicio_teste;
    limpar_falhas_link;

    if l_falhas = 0 then
        dbms_output.put_line('fase1_vpd: SUCESSO');
    else
        raise_application_error(-20999, 'fase1_vpd: ' || l_falhas || ' falha(s)');
    end if;
exception
    when others then
        pkg_ecloud_ctx.limpar_contexto;
        rollback to inicio_teste;
        limpar_falhas_link;
        raise;
end;
/
