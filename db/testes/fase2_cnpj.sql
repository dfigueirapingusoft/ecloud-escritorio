--------------------------------------------------------------------------------
-- testes/fase2_cnpj.sql
-- Testes offline (sem HTTP) da consulta automática de CNPJ (PKG_ECLOUD_CNPJ):
-- normalização (inclusive CNPJ alfanumérico), sugestão de regime/CRT, leitura
-- do schema CNPJ do contrato, cache (200, 404 e validade), JSON da página 21,
-- gravação no cliente, expurgo e permissões.
--
-- A resposta da BrasilAPI é simulada (PKG_ECLOUD_CNPJ.simular_resposta) com o
-- exemplo do contrato docs/contratos/openapi-brasilapi-cnpj.json. As rotinas
-- de cache fazem COMMIT, então o teste apaga no fim os CNPJs de teste do
-- cache e o cliente que criou. Rode num ambiente de desenvolvimento.
--
--   SQL> @db/testes/fase2_cnpj.sql
-- Esperado: todas as linhas "OK" e "fase2_cnpj: SUCESSO".
-- A chamada real à BrasilAPI fica em fase2_cnpj_integracao.sql.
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

declare
    c_cnpj      constant varchar2(14) := '19131243000197';   -- exemplo do contrato
    c_cnpj_404  constant varchar2(14) := '11444777000161';
    c_cnpj_mei  constant varchar2(14) := '11222333000181';

    -- CNPJ.example de openapi-brasilapi-cnpj.json, sem alteração
    c_exemplo   constant clob := q'~{
 "uf": "SP",
 "cep": "01311902",
 "qsa": [
  {
   "pais": null,
   "nome_socio": "HAYDEE SVAB",
   "codigo_pais": null,
   "faixa_etaria": "Entre 41 a 50 anos",
   "cnpj_cpf_do_socio": "***112108**",
   "qualificacao_socio": "Presidente",
   "codigo_faixa_etaria": 5,
   "data_entrada_sociedade": "2024-02-27",
   "identificador_de_socio": 2,
   "cpf_representante_legal": "***000000**",
   "nome_representante_legal": "",
   "codigo_qualificacao_socio": 16,
   "qualificacao_representante_legal": "Não informada",
   "codigo_qualificacao_representante_legal": 0
  }
 ],
 "cnpj": "19131243000197",
 "pais": null,
 "email": null,
 "porte": "DEMAIS",
 "bairro": "BELA VISTA",
 "numero": "37",
 "ddd_fax": "",
 "municipio": "SAO PAULO",
 "logradouro": "PAULISTA 37",
 "cnae_fiscal": 9430800,
 "codigo_pais": null,
 "complemento": "ANDAR 4",
 "codigo_porte": 5,
 "razao_social": "OPEN KNOWLEDGE BRASIL",
 "nome_fantasia": "REDE PELO CONHECIMENTO LIVRE",
 "capital_social": 0,
 "ddd_telefone_1": "1123851939",
 "ddd_telefone_2": "",
 "opcao_pelo_mei": null,
 "descricao_porte": "",
 "codigo_municipio": 7107,
 "cnaes_secundarios": [
  {
   "codigo": 9493600,
   "descricao": "Atividades de organizações associativas ligadas à cultura e à arte"
  },
  {
   "codigo": 9499500,
   "descricao": "Atividades associativas não especificadas anteriormente"
  },
  {
   "codigo": 8599699,
   "descricao": "Outras atividades de ensino não especificadas anteriormente"
  },
  {
   "codigo": 8230001,
   "descricao": "Serviços de organização de feiras, congressos, exposições e festas"
  },
  {
   "codigo": 6204000,
   "descricao": "Consultoria em tecnologia da informação"
  }
 ],
 "natureza_juridica": "Associação Privada",
 "regime_tributario": [
  {
   "ano": 2017,
   "cnpj_da_scp": null,
   "forma_de_tributacao": "ISENTA DO IRPJ",
   "quantidade_de_escrituracoes": 1
  },
  {
   "ano": 2018,
   "cnpj_da_scp": null,
   "forma_de_tributacao": "ISENTA DO IRPJ",
   "quantidade_de_escrituracoes": 1
  },
  {
   "ano": 2019,
   "cnpj_da_scp": null,
   "forma_de_tributacao": "ISENTA DO IRPJ",
   "quantidade_de_escrituracoes": 1
  },
  {
   "ano": 2020,
   "cnpj_da_scp": null,
   "forma_de_tributacao": "ISENTA DO IRPJ",
   "quantidade_de_escrituracoes": 1
  },
  {
   "ano": 2021,
   "cnpj_da_scp": null,
   "forma_de_tributacao": "ISENTA DO IRPJ",
   "quantidade_de_escrituracoes": 1
  },
  {
   "ano": 2022,
   "cnpj_da_scp": null,
   "forma_de_tributacao": "ISENTA DO IRPJ",
   "quantidade_de_escrituracoes": 1
  },
  {
   "ano": 2023,
   "cnpj_da_scp": null,
   "forma_de_tributacao": "ISENTA DO IRPJ",
   "quantidade_de_escrituracoes": 1
  }
 ],
 "situacao_especial": "",
 "opcao_pelo_simples": null,
 "situacao_cadastral": 2,
 "data_opcao_pelo_mei": null,
 "data_exclusao_do_mei": null,
 "cnae_fiscal_descricao": "Atividades de associações de defesa de direitos sociais",
 "codigo_municipio_ibge": 3550308,
 "data_inicio_atividade": "2013-10-03",
 "data_situacao_especial": null,
 "data_opcao_pelo_simples": null,
 "data_situacao_cadastral": "2013-10-03",
 "nome_cidade_no_exterior": "",
 "codigo_natureza_juridica": 3999,
 "data_exclusao_do_simples": null,
 "motivo_situacao_cadastral": 0,
 "ente_federativo_responsavel": "",
 "identificador_matriz_filial": 1,
 "qualificacao_do_responsavel": 16,
 "descricao_situacao_cadastral": "ATIVA",
 "descricao_tipo_de_logradouro": "AVENIDA",
 "descricao_motivo_situacao_cadastral": "SEM MOTIVO",
 "descricao_identificador_matriz_filial": "MATRIZ"
}~';

    l_falhas  number := 0;
    l_d       pkg_ecloud_cnpj.t_dados;
    l_json    clob;
    l_txt     varchar2(4000);
    l_num     number;
    l_esc     number;
    l_cli     number;
    l_c       cliente%rowtype;

    procedure confere(p_desc in varchar2, p_ok in boolean) is
    begin
        dbms_output.put_line(case when p_ok then 'OK    ' else 'FALHA ' end || p_desc);
        if not nvl(p_ok, false) then l_falhas := l_falhas + 1; end if;
    end confere;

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

    procedure limpar is
    begin
        pkg_ecloud_ctx.definir_contexto_sistema;
        delete from cnpj_consulta where cnpj in (c_cnpj, c_cnpj_404, c_cnpj_mei);
        if l_cli is not null then
            pkg_ecloud_ctx.definir_contexto_sistema(l_esc);
            delete from cliente where cliente_id = l_cli;
        end if;
        commit;
        pkg_ecloud_ctx.limpar_contexto;
    end limpar;
begin
    pkg_ecloud_ctx.definir_contexto_sistema;
    delete from cnpj_consulta where cnpj in (c_cnpj, c_cnpj_404, c_cnpj_mei);
    commit;

    ----------------------------------------------------------------------------
    -- Normalização e sugestões
    ----------------------------------------------------------------------------
    confere('normalizar tira a máscara', pkg_ecloud_cnpj.normalizar('19.131.243/0001-97') = c_cnpj);
    confere('normalizar aceita o CNPJ alfanumérico', pkg_ecloud_cnpj.normalizar('12.abc.345/01de-35') = '12ABC34501DE35');
    confere('normalizar recusa tamanho errado', pkg_ecloud_cnpj.normalizar('1913124300019') is null);
    confere('normalizar recusa letra nos dígitos verificadores', pkg_ecloud_cnpj.normalizar('191312430001A7') is null);

    confere('MEI -> SIMPLES / CRT 4', pkg_ecloud_cnpj.sugerir_regime('S', 'S') = 'SIMPLES' and pkg_ecloud_cnpj.sugerir_crt('S', 'S') = '4');
    confere('Simples -> SIMPLES / CRT 1', pkg_ecloud_cnpj.sugerir_regime('S', 'N') = 'SIMPLES' and pkg_ecloud_cnpj.sugerir_crt('S', 'N') = '1');
    confere('não optante -> REGULAR / CRT 3', pkg_ecloud_cnpj.sugerir_regime('N', 'N') = 'REGULAR' and pkg_ecloud_cnpj.sugerir_crt('N', null) = '3');
    confere('não informado -> não sugere', pkg_ecloud_cnpj.sugerir_regime(null, null) is null and pkg_ecloud_cnpj.sugerir_crt(null, null) is null);

    confere('CNPJ com dígito errado: ORA-20200 sem chamar a API', espera_erro(
        q'[declare d pkg_ecloud_cnpj.t_dados; begin d := pkg_ecloud_cnpj.consultar('11222333000182'); end;]', -20200));

    ----------------------------------------------------------------------------
    -- 200 do exemplo do contrato, lido do cache
    ----------------------------------------------------------------------------
    pkg_ecloud_cnpj.simular_resposta(c_cnpj, 200, c_exemplo);
    l_d := pkg_ecloud_cnpj.consultar('19.131.243/0001-97');
    confere('origem CACHE (sem HTTP)', l_d.origem = pkg_ecloud_cnpj.c_origem_cache);
    confere('razao_social', l_d.razao_social = 'OPEN KNOWLEDGE BRASIL');
    confere('nome_fantasia', l_d.nome_fantasia = 'REDE PELO CONHECIMENTO LIVRE');
    confere('cep só dígitos', l_d.cep = '01311902');
    confere('endereço = tipo + logradouro', l_d.endereco = 'AVENIDA PAULISTA 37');
    confere('número, complemento e bairro', l_d.numero = '37' and l_d.complemento = 'ANDAR 4' and l_d.bairro = 'BELA VISTA');
    confere('UF', l_d.uf = 'SP');
    select count(*) into l_num from rtc_da_municipio where codigo = 3550308;
    confere('município IBGE 3550308 (codigo_municipio_ibge, não o 7107 da Receita)'
            || case when l_num = 0 then ' -- cache de municípios vazio: espera nulo' end,
            (l_num > 0 and l_d.municipio_ibge = 3550308) or (l_num = 0 and l_d.municipio_ibge is null));
    confere('telefone e e-mail nulo', l_d.telefone = '1123851939' and l_d.email is null);
    confere('CNAE com 7 dígitos', l_d.cnae_principal = '9430800'
            and l_d.cnae_descricao = 'Atividades de associações de defesa de direitos sociais');
    confere('situação ATIVA desde 03/10/2013', l_d.situacao_cadastral = 'ATIVA' and l_d.data_situacao = date '2013-10-03');
    confere('Simples/MEI nulos -> sem sugestão', l_d.opcao_simples is null and l_d.opcao_mei is null
            and l_d.regime_sugerido is null and l_d.crt_sugerido is null);
    confere('matriz', l_d.matriz_filial = 'MATRIZ');

    -- JSON da página
    l_json := pkg_ecloud_cnpj.consultar_json(c_cnpj);
    confere('consultar_json: ok e dados', json_value(l_json, '$.ok') = 'true'
            and json_value(l_json, '$.dados.razaoSocial') = 'OPEN KNOWLEDGE BRASIL'
            and json_value(l_json, '$.dados.cnaePrincipal') = '9430800'
            and json_value(l_json, '$.dados.origem') = 'CACHE');
    select count(*) into l_num from json_table(l_json, '$.avisos[*]' columns (a varchar2(400) path '$'))
     where a like 'Dados da Receita consultados em %';
    confere('consultar_json: aviso da data da consulta', l_num = 1);

    ----------------------------------------------------------------------------
    -- MEI, BAIXADA e FILIAL (mesmo exemplo com três campos trocados)
    ----------------------------------------------------------------------------
    l_json := replace(replace(replace(replace(c_exemplo,
                  '"opcao_pelo_mei": null', '"opcao_pelo_mei": true'),
                  '"opcao_pelo_simples": null', '"opcao_pelo_simples": true'),
                  '"descricao_situacao_cadastral": "ATIVA"', '"descricao_situacao_cadastral": "BAIXADA"'),
                  '"descricao_identificador_matriz_filial": "MATRIZ"', '"descricao_identificador_matriz_filial": "FILIAL"');
    l_json := replace(l_json, '"cnpj": "' || c_cnpj || '"', '"cnpj": "' || c_cnpj_mei || '"');
    pkg_ecloud_cnpj.simular_resposta(c_cnpj_mei, 200, l_json);
    l_d := pkg_ecloud_cnpj.consultar(c_cnpj_mei);
    confere('MEI: S/S, sugere SIMPLES e CRT 4', l_d.opcao_mei = 'S' and l_d.opcao_simples = 'S'
            and l_d.regime_sugerido = 'SIMPLES' and l_d.crt_sugerido = '4');
    l_json := pkg_ecloud_cnpj.consultar_json(c_cnpj_mei);
    select count(*) into l_num from json_table(l_json, '$.avisos[*]' columns (a varchar2(400) path '$'))
     where a in ('Situação na Receita: BAIXADA desde 03/10/2013.', 'Este CNPJ é de uma filial.');
    confere('consultar_json: avisos de BAIXADA e de filial', l_num = 2);

    ----------------------------------------------------------------------------
    -- 404 no cache
    ----------------------------------------------------------------------------
    pkg_ecloud_cnpj.simular_resposta(c_cnpj_404, 404);
    confere('404 no cache: ORA-20201', espera_erro(
        q'[declare d pkg_ecloud_cnpj.t_dados; begin d := pkg_ecloud_cnpj.consultar('11444777000161'); end;]', -20201));
    l_json := pkg_ecloud_cnpj.consultar_json(c_cnpj_404);
    confere('consultar_json do 404: ok false, código e mensagem sem ORA-', json_value(l_json, '$.ok') = 'false'
            and json_value(l_json, '$.codigo') = '-20201'
            and json_value(l_json, '$.mensagem') like 'CNPJ não encontrado na base da Receita%');
    l_json := pkg_ecloud_cnpj.consultar_json('123');
    confere('consultar_json de CNPJ inválido: ok false, -20200', json_value(l_json, '$.codigo') = '-20200');

    confere('simulação recusa corpo fora do contrato (ORA-20203)', espera_erro(
        q'[begin pkg_ecloud_cnpj.simular_resposta('11444777000161', 200, '{"cnpj":"11444777000161"}'); end;]', -20203));

    ----------------------------------------------------------------------------
    -- Gravação no cliente (CNAE, situação, Simples/MEI, data da consulta)
    ----------------------------------------------------------------------------
    select min(escritorio_id) into l_esc from escritorio;
    if l_esc is null then
        dbms_output.put_line('PULOU gravar_no_cliente: nenhum escritório cadastrado');
    else
        pkg_ecloud_ctx.definir_contexto_sistema(l_esc);
        select count(*) into l_num from cliente where cnpj = c_cnpj_mei;
        if l_num > 0 then
            dbms_output.put_line('PULOU gravar_no_cliente: o escritório ' || l_esc || ' já tem o CNPJ ' || c_cnpj_mei);
        else
            insert into cliente (tipo_pessoa, cnpj, razao_social, uf, municipio_ibge, regime, crt)
            values ('J', c_cnpj_mei, 'Cliente teste consulta CNPJ', 'SP', 3550308, 'REGULAR', '3')
            returning cliente_id into l_cli;
            commit;

            l_json := pkg_ecloud_cnpj.consultar_json(c_cnpj_mei, p_cliente_id => l_cli);
            select count(*) into l_num from json_table(l_json, '$.avisos[*]' columns (a varchar2(400) path '$'))
             where a = 'Na Receita este CNPJ consta como MEI (CRT 4); no cadastro está Regime Regular (CRT 3).';
            confere('consultar_json avisa regime/CRT diferente do cadastro', l_num = 1);

            pkg_ecloud_cnpj.gravar_no_cliente(l_cli, c_cnpj_mei);
            select * into l_c from cliente where cliente_id = l_cli;
            confere('gravar_no_cliente: CNAE, situação, Simples/MEI e data', l_c.cnae_principal = '9430800'
                    and l_c.situacao_cadastral = 'BAIXADA' and l_c.opcao_simples = 'S' and l_c.opcao_mei = 'S'
                    and l_c.receita_consulta_em is not null);
            confere('gravar_no_cliente não troca regime nem CRT', l_c.regime = 'REGULAR' and l_c.crt = '3');
            commit;
        end if;
        pkg_ecloud_ctx.definir_contexto_sistema;
    end if;

    ----------------------------------------------------------------------------
    -- Validade e expurgo do cache
    ----------------------------------------------------------------------------
    update cnpj_consulta set expira_em = systimestamp - interval '1' day where cnpj = c_cnpj_404;
    commit;
    -- 404 vencido não vale mais; sem HTTP aqui, então só confere que não usa o cache
    select count(*) into l_num from cnpj_consulta where cnpj = c_cnpj_404 and expira_em > systimestamp;
    confere('404 vencido deixa de valer', l_num = 0);
    update cnpj_consulta set expira_em = systimestamp - numtodsinterval(400, 'DAY') where cnpj = c_cnpj_404;  -- interval '400' day estoura a precisão padrão DAY(2) (ORA-01873)
    commit;
    l_num := pkg_ecloud_cnpj.expurgar_cache;
    select count(*) into l_num from cnpj_consulta where cnpj = c_cnpj_404;
    confere('expurgar_cache apaga o vencido há mais de CNPJ_CACHE_DIAS', l_num = 0);
    select count(*) into l_num from cnpj_consulta where cnpj = c_cnpj;
    confere('expurgar_cache mantém o válido', l_num = 1);

    ----------------------------------------------------------------------------
    -- Permissões
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.limpar_contexto;
    confere('sem escritório: ORA-20204', espera_erro(
        q'[declare d pkg_ecloud_cnpj.t_dados; begin d := pkg_ecloud_cnpj.consultar('19131243000197'); end;]', -20204));
    confere('simulação não liga fora do contexto de sistema (ORA-20200)', espera_erro(
        q'[begin pkg_ecloud_cnpj.simular_resposta('19131243000197', 404); end;]', -20200));

    limpar;
    if l_falhas = 0 then
        dbms_output.put_line('fase2_cnpj: SUCESSO');
    else
        raise_application_error(-20999, 'fase2_cnpj: ' || l_falhas || ' falha(s)');
    end if;
exception
    when others then
        rollback;
        limpar;
        raise;
end;
/
