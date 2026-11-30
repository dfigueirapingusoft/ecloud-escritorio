--------------------------------------------------------------------------------
-- 06h_pacotes_body_cnpj.sql
-- Body da consulta automática de CNPJ no cadastro de clientes (BrasilAPI).
-- Chamado por 06_pacotes_body.sql (depois do 06g). Spec em
-- 03h_pacotes_spec_cnpj.sql; regras em docs/11-consulta-cnpj.md; contrato em
-- docs/contratos/openapi-brasilapi-cnpj.json (schema CNPJ e ErrorMessage).
--
-- Idempotente (CREATE OR REPLACE).
--------------------------------------------------------------------------------
set define off

create or replace package body pkg_ecloud_cnpj
as
    -- Operação gravada em RTC_CHAMADA_LOG.OPERACAO.
    c_operacao  constant varchar2(30) := 'CONSULTAR_CNPJ';

    type t_cache is record (
        http_status    cnpj_consulta.http_status%type,
        resposta       cnpj_consulta.resposta%type,
        consultado_em  cnpj_consulta.consultado_em%type,
        expira_em      cnpj_consulta.expira_em%type,
        chamada_id     cnpj_consulta.chamada_id%type
    );

    ----------------------------------------------------------------------------
    -- Auxiliares
    ----------------------------------------------------------------------------

    -- Só a equipe do escritório (ou o sistema, nos jobs e testes) consulta.
    -- O portal do cliente e o link mágico não.
    procedure exigir_permissao is
    begin
        if nvl(pkg_ecloud_ctx.is_sistema, false) then
            return;
        end if;
        if pkg_ecloud_ctx.escritorio_id is null
           or nvl(pkg_ecloud_ctx.is_portal, false)
           or nvl(pkg_ecloud_ctx.is_link, false) then
            raise_application_error(c_err_permissao, 'A consulta de CNPJ é só para a equipe do escritório.');
        end if;
    end exigir_permissao;

    -- Mensagem do RAISE_APPLICATION_ERROR sem o prefixo "ORA-20xxx: " e sem
    -- a pilha de erros.
    function mensagem_limpa(p_sqlerrm in varchar2) return varchar2 is
    begin
        return regexp_substr(regexp_replace(p_sqlerrm, '^ORA-[0-9]+: '), '^[^' || chr(10) || ']*');
    end mensagem_limpa;

    function para_sn(p_bool in varchar2) return varchar2 is
    begin
        return case lower(p_bool) when 'true' then 'S' when 'false' then 'N' end;
    end para_sn;

    function data_iso(p_texto in varchar2) return date is
    begin
        if regexp_like(p_texto, '^[0-9]{4}-[0-9]{2}-[0-9]{2}$') then
            return to_date(p_texto, 'YYYY-MM-DD');
        end if;
        return null;
    exception
        when others then return null;   -- data inválida: não derruba a consulta
    end data_iso;

    -- Validade do cache para a resposta (200 em dias, 404 em horas).
    function expira_para(p_http_status in number) return timestamp with local time zone is
    begin
        if p_http_status = 200 then
            return systimestamp + numtodsinterval(
                coalesce(pkg_rtc_config.valor_numero(pkg_rtc_config.c_cnpj_cache_dias, false), 30), 'DAY');
        end if;
        return systimestamp + numtodsinterval(
            coalesce(pkg_rtc_config.valor_numero(pkg_rtc_config.c_cnpj_cache_404_horas, false), 24), 'HOUR');
    end expira_para;

    -- Lê o cache. P_SO_VALIDO = true ignora o que já expirou.
    function ler_cache(p_cnpj in varchar2, p_so_valido in boolean) return t_cache is
        l_cache t_cache;
        l_vazio t_cache;
        l_todos varchar2(1) := case when p_so_valido then 'N' else 'S' end;  -- SQL do 19c não tem BOOLEAN
    begin
        select http_status, resposta, consultado_em, expira_em, chamada_id
          into l_cache
          from cnpj_consulta
         where cnpj = p_cnpj
           and (l_todos = 'S' or expira_em > systimestamp);
        return l_cache;
    exception
        when no_data_found then
            return l_vazio;
    end ler_cache;

    -- Grava (MERGE) no cache em transação autônoma: a página chama a consulta
    -- antes do Salvar e o cache não pode depender do commit dela.
    procedure gravar_cache(
        p_cnpj         in varchar2,
        p_http_status  in number,
        p_resposta     in clob,
        p_chamada_id   in number)
    is
        pragma autonomous_transaction;
        -- função privada não entra em SQL (PLS-00231): calcula antes
        l_expira cnpj_consulta.expira_em%type := expira_para(p_http_status);
    begin
        merge into cnpj_consulta d
        using (select p_cnpj cnpj from dual) o
        on (d.cnpj = o.cnpj)
        when matched then
            update set d.http_status   = p_http_status,
                       d.resposta      = case when p_http_status = 200 then p_resposta end,
                       d.consultado_em = systimestamp,
                       d.expira_em     = l_expira,
                       d.chamada_id    = p_chamada_id
        when not matched then
            insert (cnpj, http_status, resposta, consultado_em, expira_em, chamada_id)
            values (p_cnpj, p_http_status, case when p_http_status = 200 then p_resposta end,
                    systimestamp, l_expira, p_chamada_id);
        commit;
    exception
        when others then
            rollback;
            raise;
    end gravar_cache;

    -- 'S' quando o texto é JSON (IS JSON só existe em SQL).
    function e_json(p_texto in clob) return boolean is
        l_ok number;
    begin
        select count(*) into l_ok from dual where p_texto is json;
        return l_ok = 1;
    end e_json;

    -- Converte o corpo do 200 (schema CNPJ) para t_dados, já no tamanho e no
    -- formato das colunas de CLIENTE. -20203 se faltar razao_social.
    function interpretar(p_json in clob) return t_dados is
        l_d     t_dados;
        l_tipo  varchar2(200);
        l_logr  varchar2(400);
        l_cep   varchar2(40);
        l_uf    varchar2(10);
        l_ibge  number;
        l_tel   varchar2(60);
        l_cnae  number;
        l_sit   varchar2(40);
        l_dsit  varchar2(20);
        l_simp  varchar2(10);
        l_mei   varchar2(10);
        l_existe number;
    begin
        if p_json is null or not e_json(p_json) then
            raise_application_error(c_err_contrato, 'A consulta de CNPJ devolveu uma resposta inválida.');
        end if;

        select substr(j.cnpj, 1, 14), substr(j.razao_social, 1, 150), substr(j.nome_fantasia, 1, 150),
               j.cep, j.tipo_logradouro, j.logradouro,
               substr(trim(j.numero), 1, 6), substr(trim(j.complemento), 1, 50), substr(trim(j.bairro), 1, 50),
               j.uf, j.codigo_municipio_ibge, substr(j.municipio, 1, 150),
               j.ddd_telefone_1, substr(lower(trim(j.email)), 1, 255),
               j.cnae_fiscal, substr(j.cnae_fiscal_descricao, 1, 300),
               j.situacao, j.data_situacao, j.opcao_simples, j.opcao_mei,
               substr(j.matriz_filial, 1, 6)
          into l_d.cnpj, l_d.razao_social, l_d.nome_fantasia,
               l_cep, l_tipo, l_logr,
               l_d.numero, l_d.complemento, l_d.bairro,
               l_uf, l_ibge, l_d.municipio_nome,
               l_tel, l_d.email,
               l_cnae, l_d.cnae_descricao,
               l_sit, l_dsit, l_simp, l_mei,
               l_d.matriz_filial
          from json_table(p_json, '$'
                   columns (
                       cnpj                   varchar2(40)   path '$.cnpj',
                       razao_social           varchar2(400)  path '$.razao_social',
                       nome_fantasia          varchar2(400)  path '$.nome_fantasia',
                       cep                    varchar2(40)   path '$.cep',
                       tipo_logradouro        varchar2(200)  path '$.descricao_tipo_de_logradouro',
                       logradouro             varchar2(400)  path '$.logradouro',
                       numero                 varchar2(100)  path '$.numero',
                       complemento            varchar2(400)  path '$.complemento',
                       bairro                 varchar2(400)  path '$.bairro',
                       uf                     varchar2(10)   path '$.uf',
                       codigo_municipio_ibge  number         path '$.codigo_municipio_ibge',
                       municipio              varchar2(400)  path '$.municipio',
                       ddd_telefone_1         varchar2(60)   path '$.ddd_telefone_1',
                       email                  varchar2(400)  path '$.email',
                       cnae_fiscal            number         path '$.cnae_fiscal',
                       cnae_fiscal_descricao  varchar2(1000) path '$.cnae_fiscal_descricao',
                       situacao               varchar2(40)   path '$.descricao_situacao_cadastral',
                       data_situacao          varchar2(20)   path '$.data_situacao_cadastral',
                       opcao_simples          varchar2(10)   path '$.opcao_pelo_simples',
                       opcao_mei              varchar2(10)   path '$.opcao_pelo_mei',
                       matriz_filial          varchar2(20)   path '$.descricao_identificador_matriz_filial'
                   )) j;

        if trim(l_d.razao_social) is null then
            raise_application_error(c_err_contrato, 'A consulta de CNPJ não trouxe a razão social.');
        end if;
        l_d.razao_social  := trim(l_d.razao_social);
        l_d.nome_fantasia := trim(l_d.nome_fantasia);

        -- Endereço: tipo + logradouro, sem repetir o tipo quando o logradouro já o traz.
        l_tipo := trim(l_tipo);
        l_logr := trim(l_logr);
        l_d.endereco := substr(case
                                   when l_tipo is null then l_logr
                                   when upper(l_logr) like upper(l_tipo) || ' %' then l_logr
                                   else trim(l_tipo || ' ' || l_logr)
                               end, 1, 150);

        l_cep := regexp_replace(l_cep, '[^0-9]');
        l_d.cep := case when length(l_cep) = 8 then l_cep end;

        -- 'EX' = exterior: o cadastro só aceita as 27 UFs.
        l_uf := upper(trim(l_uf));
        l_d.uf := case when regexp_like(l_uf, '^[A-Z]{2}$') and l_uf <> 'EX' then l_uf end;

        -- Município só se existir no cache de municípios (o mesmo da lista da
        -- página); senão a pessoa escolhe e a página avisa.
        if l_ibge is not null then
            select count(*) into l_existe from rtc_da_municipio where codigo = l_ibge;
            l_d.municipio_ibge := case when l_existe > 0 then l_ibge end;
        end if;

        l_tel := regexp_replace(l_tel, '[^0-9]');
        l_d.telefone := substr(l_tel, 1, 20);
        l_d.email    := case when l_d.email like '%_@_%' then l_d.email end;

        l_d.cnae_principal := case when l_cnae between 1 and 9999999 then lpad(to_char(l_cnae), 7, '0') end;
        l_d.cnae_descricao := trim(l_d.cnae_descricao);

        l_sit := upper(trim(l_sit));
        l_d.situacao_cadastral := case when l_sit in ('NULA','ATIVA','SUSPENSA','INAPTA','BAIXADA') then l_sit end;
        l_d.data_situacao      := data_iso(l_dsit);

        l_d.opcao_simples   := para_sn(l_simp);
        l_d.opcao_mei       := para_sn(l_mei);
        l_d.regime_sugerido := sugerir_regime(l_d.opcao_simples, l_d.opcao_mei);
        l_d.crt_sugerido    := sugerir_crt(l_d.opcao_simples, l_d.opcao_mei);
        l_d.matriz_filial   := upper(trim(l_d.matriz_filial));
        return l_d;
    end interpretar;

    function dados_do_cache(p_cache in t_cache, p_cnpj in varchar2) return t_dados is
        l_d t_dados := interpretar(p_cache.resposta);
    begin
        l_d.cnpj          := p_cnpj;
        l_d.origem        := c_origem_cache;
        l_d.consultado_em := p_cache.consultado_em;
        l_d.chamada_id    := p_cache.chamada_id;
        return l_d;
    end dados_do_cache;

    ----------------------------------------------------------------------------
    -- Públicas
    ----------------------------------------------------------------------------
    function normalizar(p_cnpj in varchar2) return varchar2 is
        l_cnpj varchar2(100) := regexp_replace(upper(p_cnpj), '[^0-9A-Z]');
    begin
        return case when regexp_like(l_cnpj, '^[0-9A-Z]{12}[0-9]{2}$') then l_cnpj end;
    end normalizar;

    function sugerir_regime(p_opcao_simples in varchar2, p_opcao_mei in varchar2) return varchar2 is
    begin
        return case
                   when p_opcao_mei = 'S' or p_opcao_simples = 'S' then 'SIMPLES'
                   when p_opcao_simples = 'N' then 'REGULAR'
               end;
    end sugerir_regime;

    function sugerir_crt(p_opcao_simples in varchar2, p_opcao_mei in varchar2) return varchar2 is
    begin
        return case
                   when p_opcao_mei = 'S' then '4'
                   when p_opcao_simples = 'S' then '1'
                   when p_opcao_simples = 'N' then '3'
               end;
    end sugerir_crt;

    function consultar(
        p_cnpj         in varchar2,
        p_forcar       in boolean default false,
        p_cliente_id   in number  default null) return t_dados
    is
        l_cnpj    varchar2(14) := normalizar(p_cnpj);
        l_cache   t_cache;
        l_resp    pkg_rtc_http.t_resposta;
        l_d       t_dados;
        l_msg     varchar2(4000);

        -- BrasilAPI fora: usa a última resposta boa, mesmo vencida, se houver.
        function reserva_ou_erro(p_motivo in varchar2) return t_dados is
            l_velho t_cache := ler_cache(l_cnpj, false);
        begin
            if l_velho.http_status = 200 then
                return dados_do_cache(l_velho, l_cnpj);
            end if;
            raise_application_error(c_err_indisponivel,
                'A consulta de CNPJ está fora do ar agora (' || p_motivo || '); preencha os dados à mão.');
        end reserva_ou_erro;
    begin
        exigir_permissao;
        if l_cnpj is null or not pkg_ecloud_util.cnpj_valido(l_cnpj) then
            raise_application_error(c_err_invalido, 'CNPJ inválido: confira os 14 caracteres e os dígitos verificadores.');
        end if;

        if not nvl(p_forcar, false) then
            l_cache := ler_cache(l_cnpj, true);
            if l_cache.http_status = 404 then
                raise_application_error(c_err_nao_encontrado,
                    'CNPJ não encontrado na base da Receita (empresas abertas há menos de um mês ainda podem não aparecer).');
            elsif l_cache.http_status = 200 then
                return dados_do_cache(l_cache, l_cnpj);
            end if;
        end if;

        l_resp := pkg_rtc_http.get_json(
            p_servico         => pkg_rtc_http.c_servico_brasilapi,
            p_caminho         => pkg_rtc_http.c_path_brasilapi_cnpj || '/' || l_cnpj,
            p_operacao        => c_operacao,
            p_referencia_tipo => case when p_cliente_id is not null then 'CLIENTE' end,
            p_referencia_id   => p_cliente_id,
            p_sem_escritorio  => false,
            p_timeout_seg     => coalesce(pkg_rtc_config.valor_numero(pkg_rtc_config.c_cnpj_timeout_seg, false), 10));

        if l_resp.http_status is null then
            return reserva_ou_erro('sem resposta');
        elsif l_resp.http_status = 200 then
            l_d := interpretar(l_resp.corpo);           -- -20203 antes de guardar lixo no cache
            gravar_cache(l_cnpj, 200, l_resp.corpo, l_resp.chamada_id);
            l_d.cnpj          := l_cnpj;
            l_d.origem        := c_origem_api;
            l_d.consultado_em := systimestamp;
            l_d.chamada_id    := l_resp.chamada_id;
            return l_d;
        elsif l_resp.http_status = 404 then
            gravar_cache(l_cnpj, 404, null, l_resp.chamada_id);
            raise_application_error(c_err_nao_encontrado,
                'CNPJ não encontrado na base da Receita (empresas abertas há menos de um mês ainda podem não aparecer).');
        elsif l_resp.http_status = 400 then
            -- ErrorMessage.message (ex.: "CNPJ deve conter exatamente 14 caracteres.")
            if e_json(l_resp.corpo) then
                select substr(message, 1, 400) into l_msg
                  from json_table(l_resp.corpo, '$' columns (message varchar2(4000) path '$.message'));
            end if;
            raise_application_error(c_err_invalido, 'CNPJ recusado pela consulta'
                || case when l_msg is not null then ': ' || l_msg else '.' end);
        end if;
        -- 503 (falha ou tempo limite na Minha Receita), 429, 5xx: nunca vão para o cache.
        return reserva_ou_erro('HTTP ' || l_resp.http_status);
    end consultar;

    function consultar_json(
        p_cnpj         in varchar2,
        p_forcar       in varchar2 default 'N',
        p_cliente_id   in number   default null) return clob
    is
        l_d       t_dados;
        l_obj     json_object_t := json_object_t();
        l_dados   json_object_t := json_object_t();
        l_avisos  json_array_t  := json_array_t();
        l_regime  cliente.regime%type;
        l_crt     cliente.crt%type;
        l_codigo  number;
        l_msg     varchar2(4000);
    begin
        l_d := consultar(p_cnpj, upper(p_forcar) in ('S', 'Y', 'TRUE'), p_cliente_id);

        l_dados.put('cnpj',              l_d.cnpj);
        l_dados.put('razaoSocial',       l_d.razao_social);
        l_dados.put('nomeFantasia',      l_d.nome_fantasia);
        l_dados.put('cep',               l_d.cep);
        l_dados.put('endereco',          l_d.endereco);
        l_dados.put('numero',            l_d.numero);
        l_dados.put('complemento',       l_d.complemento);
        l_dados.put('bairro',            l_d.bairro);
        l_dados.put('uf',                l_d.uf);
        l_dados.put('municipioIbge',     l_d.municipio_ibge);
        l_dados.put('municipioNome',     l_d.municipio_nome);
        l_dados.put('telefone',          l_d.telefone);
        l_dados.put('email',             l_d.email);
        l_dados.put('cnaePrincipal',     l_d.cnae_principal);
        l_dados.put('cnaeDescricao',     l_d.cnae_descricao);
        l_dados.put('situacaoCadastral', l_d.situacao_cadastral);
        l_dados.put('dataSituacao',      to_char(l_d.data_situacao, 'DD/MM/YYYY'));
        l_dados.put('opcaoSimples',      l_d.opcao_simples);
        l_dados.put('opcaoMei',          l_d.opcao_mei);
        l_dados.put('matrizFilial',      l_d.matriz_filial);
        l_dados.put('regimeSugerido',    l_d.regime_sugerido);
        l_dados.put('crtSugerido',       l_d.crt_sugerido);
        l_dados.put('origem',            l_d.origem);
        l_dados.put('consultadoEm',      to_char(l_d.consultado_em, 'DD/MM/YYYY HH24:MI'));

        if l_d.situacao_cadastral is not null and l_d.situacao_cadastral <> 'ATIVA' then
            l_avisos.append('Situação na Receita: ' || l_d.situacao_cadastral
                || case when l_d.data_situacao is not null
                        then ' desde ' || to_char(l_d.data_situacao, 'DD/MM/YYYY') end || '.');
        end if;
        if l_d.matriz_filial = 'FILIAL' then
            l_avisos.append('Este CNPJ é de uma filial.');
        end if;
        if l_d.municipio_ibge is null and l_d.municipio_nome is not null then
            l_avisos.append('Município ' || l_d.municipio_nome || ' não está na lista do app: escolha à mão.');
        end if;
        -- Cliente já gravado: não troca regime/CRT, só avisa a diferença.
        if p_cliente_id is not null and l_d.regime_sugerido is not null then
            begin
                select regime, crt into l_regime, l_crt from cliente where cliente_id = p_cliente_id;
                if l_regime <> l_d.regime_sugerido or nvl(l_crt, '-') <> l_d.crt_sugerido then
                    l_avisos.append('Na Receita este CNPJ consta como '
                        || case l_d.crt_sugerido when '4' then 'MEI (CRT 4)'
                                                 when '1' then 'optante pelo Simples (CRT 1)'
                                                 else 'não optante pelo Simples (CRT 3)' end
                        || '; no cadastro está '
                        || case l_regime when 'SIMPLES' then 'Simples Nacional' when 'REGULAR' then 'Regime Regular'
                                         else l_regime end
                        || case when l_crt is not null then ' (CRT ' || l_crt || ')' end || '.');
                end if;
            exception
                when no_data_found then null;   -- outro escritório (VPD) ou cliente apagado
            end;
        end if;
        if l_d.origem = c_origem_cache then
            l_avisos.append('Dados da Receita consultados em ' || to_char(l_d.consultado_em, 'DD/MM/YYYY HH24:MI') || '.');
        end if;

        l_obj.put('ok', true);
        l_obj.put('dados', l_dados);
        l_obj.put('avisos', l_avisos);
        return l_obj.to_clob;
    exception
        when others then
            l_codigo := sqlcode;
            l_msg    := sqlerrm;
            l_obj := json_object_t();
            l_obj.put('ok', false);
            if l_codigo between c_err_permissao and c_err_invalido then
                l_obj.put('codigo', l_codigo);
                l_obj.put('mensagem', mensagem_limpa(l_msg));
            else
                -- erro inesperado: a pessoa segue à mão; o detalhe vai para o debug do APEX
                apex_debug.error('pkg_ecloud_cnpj.consultar_json: %s', l_msg);
                l_obj.put('codigo', c_err_indisponivel);
                l_obj.put('mensagem', 'Não foi possível consultar o CNPJ agora; preencha os dados à mão.');
            end if;
            return l_obj.to_clob;
    end consultar_json;

    procedure gravar_no_cliente(p_cliente_id in number, p_cnpj in varchar2) is
        l_cnpj  varchar2(14) := normalizar(p_cnpj);
        l_cache t_cache;
        l_d     t_dados;
    begin
        exigir_permissao;
        if l_cnpj is null or p_cliente_id is null then
            return;
        end if;
        l_cache := ler_cache(l_cnpj, false);
        if l_cache.http_status is null or l_cache.http_status <> 200 then
            return;                                     -- consulta não usada (ou não encontrou)
        end if;
        l_d := interpretar(l_cache.resposta);
        -- VPD: só atualiza cliente do próprio escritório, e só se o CNPJ é o consultado.
        update cliente
           set cnae_principal      = l_d.cnae_principal,
               cnae_descricao      = l_d.cnae_descricao,
               situacao_cadastral  = l_d.situacao_cadastral,
               opcao_simples       = l_d.opcao_simples,
               opcao_mei           = l_d.opcao_mei,
               receita_consulta_em = l_cache.consultado_em
         where cliente_id  = p_cliente_id
           and tipo_pessoa = 'J'
           and cnpj        = l_cnpj;
    end gravar_no_cliente;

    function expurgar_cache return number is
        l_dias number := coalesce(pkg_rtc_config.valor_numero(pkg_rtc_config.c_cnpj_cache_dias, false), 30);
        l_qtd  number;
    begin
        delete from cnpj_consulta
         where expira_em < systimestamp - numtodsinterval(l_dias, 'DAY');
        l_qtd := sql%rowcount;
        commit;
        return l_qtd;
    end expurgar_cache;

    procedure simular_resposta(p_cnpj in varchar2, p_http_status in number, p_corpo in clob default null) is
        l_cnpj  varchar2(14) := normalizar(p_cnpj);
        l_dados t_dados;
    begin
        -- IS_SISTEMA é nulo sem contexto: NVL para a regra falhar fechada
        if not (nvl(pkg_ecloud_ctx.is_sistema, false) and sys_context('APEX$SESSION', 'APP_SESSION') is null) then
            raise_application_error(c_err_invalido, 'Simulação da consulta de CNPJ só nos testes, em contexto de sistema.');
        end if;
        if l_cnpj is null or p_http_status not in (200, 404) then
            raise_application_error(c_err_invalido, 'Simulação: CNPJ de 14 posições e status 200 ou 404.');
        end if;
        if p_http_status = 200 then
            l_dados := interpretar(p_corpo);            -- -20203 se o corpo estiver fora do contrato
        end if;
        gravar_cache(l_cnpj, p_http_status, p_corpo, null);
    end simular_resposta;
end pkg_ecloud_cnpj;
/

