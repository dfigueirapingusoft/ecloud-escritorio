--------------------------------------------------------------------------------
-- testes/fase2_protocolo.sql
-- Testes offline (sem HTTP e sem e-mail) do módulo Protocolo: convite do
-- portal, abertura pelos dois lados, respostas, nota interna, arquivos,
-- situação, responsável, encerramento, avaliação, reabertura (no prazo e
-- fora dele), cancelamento, link mágico (troca do token pelo contexto LINK),
-- fila de avisos (destinatários, canais, agrupamento, novas tentativas, ERRO,
-- reenvio), prazos e isolamento entre escritórios.
--
-- O Worker e os envios são simulados (PKG_ECLOUD_PROTOCOLO_ARQUIVO.
-- simular_worker e PKG_ECLOUD_PROTOCOLO_NOTIF.simular_envio): nada sai do
-- banco. A fila e os prazos fazem COMMIT, então o teste grava de verdade e
-- apaga no fim tudo o que criou (escritórios PROTOCOLOA0191 e PROTOCOLOB0192).
-- RTC_CONFIG PROTOCOLO_APP_URL é trocada durante o teste e volta ao valor de
-- antes.
--
--   SQL> @db/testes/fase2_protocolo.sql
-- Esperado: todas as linhas "OK" e "fase2_protocolo: SUCESSO".
-- O Worker real e a Z-API real ficam em fase2_protocolo_integracao.sql.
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
    c_cnpj_a   constant varchar2(14) := 'PROTOCOLOA0191';
    c_cnpj_b   constant varchar2(14) := 'PROTOCOLOB0192';
    c_url      constant varchar2(100) := 'https://app.exemplo.invalid/ords/r/ecloud/ecloud';
    c_ip       constant varchar2(20) := '198.51.100.23';
    c_maria    constant varchar2(60) := 'maria.portal@ecloud.invalid';

    l_falhas     number := 0;
    l_url_antes  rtc_config.valor%type;
    l_tinha_url  boolean := false;
    l_zapi       varchar2(1) := pkg_zapi_api.configurado;
    l_ano        number := extract(year from sysdate);

    l_esc        number;
    l_esc_b      number;
    l_cli        number;
    l_cli2       number;
    l_cli_b      number;
    l_admin      number;
    l_cont       number;
    l_assist     number;
    l_maria      number;
    l_ass_prazo  number;
    l_ass_livre  number;
    l_ass_oculto number;
    l_p1         number;
    l_p2         number;
    l_p3         number;
    l_p4         number;
    l_i          number;
    l_arq        number;
    l_arq_cli    number;
    l_lnk        number;
    l_notif      number;
    l_num        number;
    l_txt        varchar2(4000);
    l_clob       clob;
    l_url        varchar2(4000);
    l_token      varchar2(64);
    l_blob       blob;
    l_sha        varchar2(64);
    l_p          protocolo%rowtype;

    procedure confere(p_desc in varchar2, p_ok in boolean) is
    begin
        dbms_output.put_line(case when nvl(p_ok, false) then 'OK    ' else 'FALHA ' end || p_desc);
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

    procedure sistema is
    begin
        pkg_ecloud_ctx.definir_contexto_sistema;
    end sistema;

    procedure entrar(p_username in varchar2) is
    begin
        pkg_ecloud_ctx.definir_contexto(p_username);
    end entrar;

    -- Consultas de conferência no contexto de sistema, voltando ao contexto
    -- de antes (também exercita PKG_ECLOUD_CTX.guardar/restaurar).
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

    function valor(p_sql in varchar2) return varchar2 is
        l_ctx pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_v   varchar2(4000);
    begin
        pkg_ecloud_ctx.definir_contexto_sistema;
        execute immediate p_sql into l_v;
        pkg_ecloud_ctx.restaurar(l_ctx);
        return l_v;
    exception
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            return null;
    end valor;

    procedure gravar_config(p_valor in varchar2) is
    begin
        update rtc_config set valor = p_valor where chave = pkg_rtc_config.c_protocolo_app_url;
        if sql%rowcount = 0 then
            insert into rtc_config (chave, valor, tipo, descricao)
            values (pkg_rtc_config.c_protocolo_app_url, p_valor, 'URL', 'URL do app para os links dos avisos');
        end if;
        commit;
    end gravar_config;

    procedure limpar_falhas_link is
        pragma autonomous_transaction;
    begin
        delete from protocolo_link_falha where ip = c_ip;
        commit;
    end limpar_falhas_link;

    -- Apaga tudo o que o teste criou (dados com COMMIT).
    procedure limpar is
    begin
        commit;   -- ALTER SESSION exige não ter transação aberta
        execute immediate 'alter session disable parallel dml';
        pkg_ecloud_ctx.definir_contexto_sistema;
        for e in (select escritorio_id from escritorio where cnpj in (c_cnpj_a, c_cnpj_b)) loop
            delete from protocolo_notificacao where escritorio_id = e.escritorio_id;
            delete from protocolo_arquivo     where escritorio_id = e.escritorio_id;
            delete from protocolo_interacao   where escritorio_id = e.escritorio_id;
            delete from protocolo_link        where escritorio_id = e.escritorio_id;
            delete from protocolo             where escritorio_id = e.escritorio_id;
            delete from protocolo_numeracao   where escritorio_id = e.escritorio_id;
            delete from protocolo_assunto     where escritorio_id = e.escritorio_id;
            delete from usuario_senha_token   where escritorio_id = e.escritorio_id;
            delete from rtc_chamada_log       where escritorio_id = e.escritorio_id;
            delete from usuario               where escritorio_id = e.escritorio_id;
            delete from cliente               where escritorio_id = e.escritorio_id;
            delete from escritorio            where escritorio_id = e.escritorio_id;
        end loop;
        commit;
        limpar_falhas_link;
        pkg_ecloud_ctx.limpar_contexto;
    end limpar;

    -- Envia o que venceu (depois de adiantar o agrupamento).
    function rodar_fila return number is
        l_n number;
    begin
        pkg_ecloud_ctx.definir_contexto_sistema;
        update protocolo_notificacao
           set enviar_apos = systimestamp - interval '1' minute,
               proxima_tentativa_em = systimestamp - interval '1' minute
         where escritorio_id = l_esc
           and situacao = 'PENDENTE';
        commit;
        l_n := pkg_ecloud_protocolo_notif.processar_fila(500, l_esc);
        return l_n;
    end rodar_fila;
begin
    limpar;

    ----------------------------------------------------------------------------
    -- Preparação (contexto de sistema)
    ----------------------------------------------------------------------------
    sistema;
    begin
        select valor into l_url_antes from rtc_config where chave = pkg_rtc_config.c_protocolo_app_url;
        l_tinha_url := true;
    exception
        when no_data_found then null;
    end;
    gravar_config(c_url);

    insert into escritorio (cnpj, razao_social, nome_fantasia, uf, municipio_ibge)
    values (c_cnpj_a, 'Escritório Protocolo Teste Ltda', 'Escritório Silva', 'RS', 4314902)
    returning escritorio_id into l_esc;
    insert into escritorio (cnpj, razao_social, uf, municipio_ibge)
    values (c_cnpj_b, 'Escritório B Protocolo Teste', 'SP', 3550308)
    returning escritorio_id into l_esc_b;

    insert into usuario (escritorio_id, username, nome, email, perfil)
    values (l_esc, 'TESTE_PROT_ADMIN', 'Ana Admin', 'prot.admin@ecloud.invalid', 'ADMINISTRADOR')
    returning usuario_id into l_admin;
    insert into usuario (escritorio_id, username, nome, email, perfil, celular, notificar_whatsapp)
    values (l_esc, 'TESTE_PROT_CONTADOR', 'Carlos Contador', 'prot.contador@ecloud.invalid', 'CONTADOR',
            '(51) 99999-0001', 'S')
    returning usuario_id into l_cont;
    insert into usuario (escritorio_id, username, nome, email, perfil)
    values (l_esc, 'TESTE_PROT_ASSIST', 'Bia Assistente', 'prot.assist@ecloud.invalid', 'ASSISTENTE')
    returning usuario_id into l_assist;
    insert into usuario (escritorio_id, username, nome, email, perfil)
    values (l_esc_b, 'TESTE_PROT_B', 'Admin B', 'prot.b@ecloud.invalid', 'ADMINISTRADOR');

    insert into cliente (escritorio_id, cnpj, razao_social, nome_fantasia, uf, municipio_ibge, regime,
                         email, celular, notificar_whatsapp)
    values (l_esc, '11444777000161', 'Cliente Um Ltda', 'Cliente Um', 'RS', 4314902, 'REGULAR',
            'contato.cliente1@ecloud.invalid', '51999990003', 'S')
    returning cliente_id into l_cli;
    insert into cliente (escritorio_id, cnpj, razao_social, uf, municipio_ibge, regime, email, celular, notificar_whatsapp)
    values (l_esc, '11222333000181', 'Cliente Dois Ltda', 'RS', 4314902, 'REGULAR',
            'contato.cliente2@ecloud.invalid', '51999990004', 'S')
    returning cliente_id into l_cli2;
    insert into cliente (escritorio_id, cnpj, razao_social, uf, municipio_ibge, regime)
    values (l_esc_b, '11444777000161', 'Cliente do B', 'SP', 3550308, 'REGULAR')
    returning cliente_id into l_cli_b;

    insert into protocolo_assunto (escritorio_id, nome, prazo_dias, responsavel_padrao_id)
    values (l_esc, 'Documentos do mês', 3, l_admin) returning assunto_id into l_ass_prazo;
    insert into protocolo_assunto (escritorio_id, nome)
    values (l_esc, 'Dúvidas') returning assunto_id into l_ass_livre;
    insert into protocolo_assunto (escritorio_id, nome, visivel_cliente)
    values (l_esc, 'Interno', 'N') returning assunto_id into l_ass_oculto;
    commit;

    pkg_ecloud_protocolo_arquivo.simular_worker(true);
    pkg_ecloud_protocolo_notif.simular_envio(true);
    confere('simulação ligada no contexto de sistema', pkg_ecloud_protocolo_notif.simulando);

    ----------------------------------------------------------------------------
    -- Regras puras
    ----------------------------------------------------------------------------
    confere('content_type: xlsx', pkg_ecloud_protocolo_arquivo.content_type('XLSX')
            = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet');
    confere('content_type: ofx vira octet-stream', pkg_ecloud_protocolo_arquivo.content_type('ofx') = 'application/octet-stream');
    confere('extensão .exe recusada (ORA-20193)',
        espera_erro(q'[begin pkg_ecloud_protocolo_arquivo.validar('virus.exe', 10); end;]', -20193));
    confere('arquivo vazio recusado (ORA-20193)',
        espera_erro(q'[begin pkg_ecloud_protocolo_arquivo.validar('nota.pdf', 0); end;]', -20193));
    confere('arquivo acima do limite recusado (ORA-20193)',
        espera_erro('begin pkg_ecloud_protocolo_arquivo.validar(''nota.pdf'', '
                    || (pkg_ecloud_protocolo_arquivo.tamanho_maximo_bytes + 1) || '); end;', -20193));
    confere('nome com caminho do Windows é aceito pela extensão',
        not espera_erro(q'[begin pkg_ecloud_protocolo_arquivo.validar('C:\docs\Nota Fiscal.PDF', 10); end;]', -20193));
    confere('rótulos das telas: situação e prioridade',
        pkg_ecloud_protocolo.rotulo_situacao('AGUARDANDO_CLIENTE') = 'Aguardando o cliente'
        and pkg_ecloud_protocolo.rotulo_prioridade('URGENTE') = 'Urgente');

    ----------------------------------------------------------------------------
    -- Convite do portal
    ----------------------------------------------------------------------------
    entrar('TESTE_PROT_ASSIST');
    confere('assistente não convida (ORA-20190)',
        espera_erro('declare n number; begin n := pkg_ecloud_portal.convidar(' || l_cli
                    || q'[, 'X', 'x.portal@ecloud.invalid'); end;]', -20190));

    entrar('TESTE_PROT_CONTADOR');
    l_maria := pkg_ecloud_portal.convidar(l_cli, 'Maria Cliente', ' Maria.Portal@ecloud.invalid ',
                                          '(51) 99999-0002', 'S');
    confere('convite cria USUARIO perfil CLIENTE com e-mail como login',
        qtd('select count(*) from usuario where usuario_id = ' || l_maria
            || q'[ and username = 'MARIA.PORTAL@ECLOUD.INVALID' and perfil = 'CLIENTE' and cliente_id = ]' || l_cli
            || q'[ and celular = '51999990002' and notificar_whatsapp = 'S']') = 1);
    l_clob := pkg_ecloud_protocolo_notif.ultimo_envio_simulado;
    confere('convite vai por e-mail com o template e o link de primeira senha',
        l_clob like 'EMAIL maria.portal@ecloud.invalid ECLOUD_CONVITE_PORTAL %'
        -- fora de uma requisição do APEX: PROTOCOLO_APP_URL + alias; com sessão
        -- do APEX ligada (APP_SESSION) o link vem de APEX_PAGE.GET_URL
        and (instr(l_clob, c_url || '/redefinir-senha?p112_token=') > 0
             or (sys_context('APEX$SESSION', 'APP_SESSION') is not null and instr(lower(l_clob), 'p112_token') > 0)));
    confere('convite gera token de primeira senha',
        qtd('select count(*) from usuario_senha_token where usuario_id = ' || l_maria
            || q'[ and finalidade = 'DEFINIR' and usado_em is null]') = 1);
    confere('e-mail repetido é recusado (ORA-20195)',
        espera_erro('declare n number; begin n := pkg_ecloud_portal.convidar(' || l_cli
                    || q'[, 'Outra', 'maria.portal@ecloud.invalid'); end;]', -20195));
    confere('WhatsApp sem celular é recusado (ORA-20195)',
        espera_erro('declare n number; begin n := pkg_ecloud_portal.convidar(' || l_cli
                    || q'[, 'Outra', 'outra.portal@ecloud.invalid', null, 'S'); end;]', -20195));
    confere('cliente de outro escritório é recusado (ORA-20195)',
        espera_erro('declare n number; begin n := pkg_ecloud_portal.convidar(' || l_cli_b
                    || q'[, 'Outra', 'outra.portal@ecloud.invalid'); end;]', -20195));
    entrar('TESTE_PROT_ADMIN');
    pkg_ecloud_portal.reenviar_convite(l_maria);
    confere('reenviar convite troca o token (só um em aberto)',
        qtd('select count(*) from usuario_senha_token where usuario_id = ' || l_maria || ' and usado_em is null') = 1);
    commit;

    ----------------------------------------------------------------------------
    -- Abertura pelo escritório
    ----------------------------------------------------------------------------
    entrar('TESTE_PROT_CONTADOR');
    l_p1 := pkg_ecloud_protocolo.abrir(l_cli, l_ass_prazo, '  Documentos de novembro  ',
                                       'Envie as notas de entrada de novembro.', 'ALTA');
    select * into l_p from protocolo where protocolo_id = l_p1;
    confere('abertura: número ' || l_ano || '/000001', l_p.numero = to_char(l_ano) || '/000001');
    confere('abertura: ABERTO, ALTA, origem ESCRITORIO, título sem espaços',
        l_p.situacao = 'ABERTO' and l_p.prioridade = 'ALTA' and l_p.origem = 'ESCRITORIO'
        and l_p.titulo = 'Documentos de novembro');
    confere('abertura: responsável padrão do assunto e prazo de 3 dias',
        l_p.responsavel_id = l_admin and l_p.responsavel_nome = 'Ana Admin' and l_p.prazo_em = trunc(sysdate) + 3);
    confere('abertura: aberto por quem pediu', l_p.aberto_por_id = l_cont and l_p.aberto_por_nome = 'Carlos Contador');
    select interacao_id into l_i from protocolo_interacao where protocolo_id = l_p1 and tipo = 'ABERTURA';
    confere('abertura: interação ABERTURA visível',
        qtd('select count(*) from protocolo_interacao where interacao_id = ' || l_i
            || q'[ and autor_lado = 'ESCRITORIO' and visivel_cliente = 'S' and situacao_para = 'ABERTO']') = 1);
    confere('abertura pelo escritório avisa a pessoa do portal (e-mail)',
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p1
            || q'[ and evento = 'ABERTURA' and lado_destino = 'CLIENTE' and canal = 'EMAIL' and usuario_id = ]' || l_maria
            || q'[ and destino = 'maria.portal@ecloud.invalid' and situacao = 'PENDENTE']') = 1);
    confere('abertura pelo escritório: WhatsApp da pessoa ' || case when l_zapi = 'S' then 'PENDENTE' else 'IGNORADO (sem Z-API)' end,
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p1
            || q'[ and evento = 'ABERTURA' and canal = 'WHATSAPP' and destino = '5551999990002' and situacao = ']'
            || case when l_zapi = 'S' then 'PENDENTE' else 'IGNORADO' end || q'[']') = 1);
    confere('abertura pelo escritório não avisa o escritório',
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p1 || q'[ and lado_destino = 'ESCRITORIO']') = 0);
    confere('contato do CLIENTE não recebe quando há pessoa no portal',
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p1 || ' and usuario_id is null') = 0);

    -- arquivo do escritório
    select to_blob(utl_raw.cast_to_raw('conteudo da nota de teste')) into l_blob from dual;
    select lower(rawtohex(standard_hash(utl_raw.cast_to_raw('conteudo da nota de teste'), 'SHA256'))) into l_sha from dual;
    l_arq := pkg_ecloud_protocolo_arquivo.anexar(l_p1, l_i, 'Notas.PDF', l_blob);
    confere('anexo: chave no R2, Content-Type, SHA-256 e lado',
        qtd('select count(*) from protocolo_arquivo where arquivo_id = ' || l_arq
            || q'[ and chave_r2 like 'protocolos/]' || l_esc || '/' || l_p1 || q'[/%.pdf' and extensao = 'pdf']'
            || q'[ and content_type = 'application/pdf' and sha256 = ']' || l_sha
            || q'[' and lado = 'ESCRITORIO' and visivel_cliente = 'S' and enviado_por_id = ]' || l_cont
            || q'[ and bytes = 25 and situacao = 'ARMAZENADO']') = 1);
    l_url := pkg_ecloud_protocolo_arquivo.link_download(l_arq);
    confere('link de download (simulado) aponta para a chave', l_url like 'https://midia.exemplo.invalid/objetos/protocolos/%');
    confere('anexo de interação de outro protocolo é recusado (ORA-20190)',
        espera_erro('declare n number; b blob; begin select to_blob(hextoraw(''41'')) into b from dual; '
                    || 'n := pkg_ecloud_protocolo_arquivo.anexar(' || l_p1 || ', -1, ''a.pdf'', b); end;', -20190));

    -- nota interna
    l_num := pkg_ecloud_protocolo.nota_interna(l_p1, 'Cliente costuma atrasar.');
    l_arq := pkg_ecloud_protocolo_arquivo.anexar(l_p1, l_num, 'planilha.xlsx', l_blob);
    confere('nota interna: invisível ao cliente e sem aviso',
        qtd('select count(*) from protocolo_interacao where interacao_id = ' || l_num || q'[ and visivel_cliente = 'N']') = 1
        and qtd('select count(*) from protocolo_notificacao where interacao_id = ' || l_num) = 0);
    confere('arquivo da nota interna fica interno',
        qtd('select count(*) from protocolo_arquivo where arquivo_id = ' || l_arq || q'[ and visivel_cliente = 'N']') = 1);
    commit;
    l_clob := pkg_ecloud_protocolo.linha_do_tempo_html(l_p1, 122);
    confere('linha do tempo do escritório: nota interna marcada e arquivo com link',
        l_clob like '<ol class="ec-timeline">%</ol>'
        and instr(l_clob, 'ec-timeline__item--interna') > 0
        and instr(l_clob, 'Cliente costuma atrasar.') > 0
        and instr(l_clob, 'planilha.xlsx') > 0
        and instr(l_clob, '#arquivo-' || l_arq) > 0);

    ----------------------------------------------------------------------------
    -- Portal do cliente (perfil CLIENTE)
    ----------------------------------------------------------------------------
    entrar(c_maria);
    confere('portal: contexto CLIENTE com CLIENTE_ID',
        pkg_ecloud_ctx.is_portal and pkg_ecloud_ctx.cliente_id = l_cli);
    select count(*) into l_num from protocolo where protocolo_id = l_p1;
    confere('portal vê o protocolo do cliente', l_num = 1);
    select count(*) into l_num from protocolo_interacao where protocolo_id = l_p1 and tipo = 'NOTA_INTERNA';
    confere('portal não vê a nota interna', l_num = 0);
    select count(*) into l_num from protocolo_arquivo where protocolo_id = l_p1;
    confere('portal vê só o arquivo visível', l_num = 1);
    l_clob := pkg_ecloud_protocolo.linha_do_tempo_html(l_p1, 132);
    confere('linha do tempo do portal: sem a nota interna e o arquivo dela',
        instr(l_clob, 'ec-timeline__item--interna') = 0
        and instr(l_clob, 'Cliente costuma atrasar.') = 0
        and instr(l_clob, 'planilha.xlsx') = 0
        and instr(l_clob, 'ec-timeline__item') > 0);
    confere('portal: pode responder, não pode nota interna nem encerrar',
        pkg_ecloud_protocolo.pode(l_p1, 'RESPONDER') = 'S' and pkg_ecloud_protocolo.pode(l_p1, 'NOTA_INTERNA') = 'N'
        and pkg_ecloud_protocolo.pode(l_p1, 'ENCERRAR') = 'N');
    confere('portal: link de download do arquivo visível',
        pkg_ecloud_protocolo_arquivo.link_download(
            valor('select min(arquivo_id) from protocolo_arquivo where protocolo_id = ' || l_p1 || q'[ and visivel_cliente = 'S']'))
        like 'https://%');
    confere('portal: arquivo interno não tem link (ORA-20190)',
        espera_erro('declare u varchar2(4000); begin u := pkg_ecloud_protocolo_arquivo.link_download(' || l_arq || '); end;', -20190));

    l_i := pkg_ecloud_protocolo.responder(l_p1, 'Seguem as notas.');
    confere('resposta do cliente: ABERTO vira EM_ANDAMENTO',
        valor('select situacao from protocolo where protocolo_id = ' || l_p1) = 'EM_ANDAMENTO');
    confere('resposta do cliente: interação MENSAGEM do lado CLIENTE com autor',
        qtd('select count(*) from protocolo_interacao where interacao_id = ' || l_i
            || q'[ and tipo = 'MENSAGEM' and autor_lado = 'CLIENTE' and autor_id = ]' || l_maria
            || q'[ and autor_nome = 'Maria Cliente']') = 1);
    confere('resposta do cliente avisa só o responsável (agrupamento de 5 min)',
        qtd('select count(*) from protocolo_notificacao where interacao_id = ' || l_i
            || q'[ and lado_destino = 'ESCRITORIO' and usuario_id = ]' || l_admin
            || q'[ and canal = 'EMAIL' and enviar_apos > systimestamp + interval '4' minute]') = 1
        and qtd('select count(*) from protocolo_notificacao where interacao_id = ' || l_i) = 1);
    l_arq_cli := pkg_ecloud_protocolo_arquivo.anexar(l_p1, l_i, 'nota-entrada.xml', l_blob);
    confere('arquivo do cliente: lado CLIENTE, visível, enviado pela pessoa',
        qtd('select count(*) from protocolo_arquivo where arquivo_id = ' || l_arq_cli
            || q'[ and lado = 'CLIENTE' and visivel_cliente = 'S' and content_type = 'application/xml' and enviado_por_id = ]' || l_maria) = 1);
    confere('portal não faz nota interna (ORA-20190)',
        espera_erro('declare n number; begin n := pkg_ecloud_protocolo.nota_interna(' || l_p1 || ', ''x''); end;', -20190));
    confere('portal não encerra (ORA-20190)',
        espera_erro('begin pkg_ecloud_protocolo.encerrar(' || l_p1 || ', ''x''); end;', -20190));
    confere('portal não remove arquivo do escritório (ORA-20190)',
        espera_erro('begin pkg_ecloud_protocolo_arquivo.remover('
                    || valor('select min(arquivo_id) from protocolo_arquivo where protocolo_id = ' || l_p1
                             || q'[ and lado = 'ESCRITORIO']') || '); end;', -20190));
    pkg_ecloud_protocolo_arquivo.remover(l_arq_cli);
    confere('portal remove o próprio arquivo (REMOVIDO + interação)',
        qtd('select count(*) from protocolo_arquivo where arquivo_id = ' || l_arq_cli || q'[ and situacao = 'REMOVIDO' and removido_em is not null]') = 1
        and qtd('select count(*) from protocolo_interacao where protocolo_id = ' || l_p1 || q'[ and tipo = 'ARQUIVO_REMOVIDO' and autor_lado = 'CLIENTE']') = 1);

    l_p2 := pkg_ecloud_protocolo.abrir(null, l_ass_livre, 'Dúvida sobre o DAS', 'O valor veio diferente.', 'URGENTE');
    select * into l_p from protocolo where protocolo_id = l_p2;
    confere('abertura pelo portal: cliente do contexto, origem CLIENTE, prioridade NORMAL, número 2',
        l_p.cliente_id = l_cli and l_p.origem = 'CLIENTE' and l_p.prioridade = 'NORMAL'
        and l_p.numero = to_char(l_ano) || '/000002' and l_p.aberto_por_id = l_maria and l_p.responsavel_id is null);
    confere('abertura pelo portal: confirmação para a pessoa',
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p2
            || q'[ and lado_destino = 'CLIENTE' and canal = 'EMAIL' and usuario_id = ]' || l_maria) = 1);
    confere('abertura pelo portal sem responsável: ADMINISTRADOR e CONTADOR (não o ASSISTENTE)',
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p2
            || q'[ and lado_destino = 'ESCRITORIO' and canal = 'EMAIL' and usuario_id in (]' || l_admin || ',' || l_cont || ')') = 2
        and qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p2 || ' and usuario_id = ' || l_assist) = 0);
    confere('abertura pelo portal: WhatsApp do contador (aceite)',
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p2
            || q'[ and canal = 'WHATSAPP' and destino = '5551999990001' and lado_destino = 'ESCRITORIO']') = 1);
    confere('portal não abre com assunto interno (ORA-20192)',
        espera_erro('declare n number; begin n := pkg_ecloud_protocolo.abrir(null, ' || l_ass_oculto
                    || q'[, 'X', 'Y'); end;]', -20192));
    l_p3 := pkg_ecloud_protocolo.abrir(null, null, 'Pedido aberto por engano', null);
    pkg_ecloud_portal.minhas_notificacoes('', 'S', 'N');
    confere('minhas notificações: e-mail sim, WhatsApp não, sem celular',
        qtd('select count(*) from usuario where usuario_id = ' || l_maria
            || q'[ and celular is null and notificar_email = 'S' and notificar_whatsapp = 'N']') = 1);
    confere('minhas notificações: WhatsApp sem celular (ORA-20195)',
        espera_erro(q'[begin pkg_ecloud_portal.minhas_notificacoes(null, 'S', 'S'); end;]', -20195));
    pkg_ecloud_portal.minhas_notificacoes('51 99999-0002', 'S', 'S');
    confere('portal não muda o próprio perfil (trigger, ORA-20190)',
        espera_erro(q'[update usuario set perfil = 'ADMINISTRADOR' where usuario_id = ]' || l_maria, -20190));
    commit;

    ----------------------------------------------------------------------------
    -- Escritório: situação, responsável, encerramento
    ----------------------------------------------------------------------------
    entrar('TESTE_PROT_ADMIN');
    l_i := pkg_ecloud_protocolo.responder(l_p2, 'Vou conferir. Mande o extrato do Simples.', null, 'S');
    confere('resposta do escritório com "aguardar cliente": AGUARDANDO_CLIENTE',
        valor('select situacao from protocolo where protocolo_id = ' || l_p2) = 'AGUARDANDO_CLIENTE');
    confere('aguardando cliente avisa a pessoa sem esperar o agrupamento',
        qtd('select count(*) from protocolo_notificacao where interacao_id = ' || l_i
            || q'[ and evento = 'AGUARDANDO_CLIENTE' and lado_destino = 'CLIENTE' and enviar_apos <= systimestamp]') >= 1);
    confere('situação inválida (ORA-20192)',
        espera_erro('begin pkg_ecloud_protocolo.mudar_situacao(' || l_p1 || q'[, 'ENCERRADO'); end;]', -20192));
    pkg_ecloud_protocolo.atribuir(l_p1, l_cont);
    confere('atribuir: responsável novo, interação interna e aviso só para ele',
        valor('select responsavel_nome from protocolo where protocolo_id = ' || l_p1) = 'Carlos Contador'
        and qtd('select count(*) from protocolo_interacao where protocolo_id = ' || l_p1
                || q'[ and tipo = 'RESPONSAVEL' and visivel_cliente = 'N']') = 1
        and qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p1
                || q'[ and evento = 'RESPONSAVEL' and usuario_id <> ]' || l_cont) = 0
        and qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p1
                || q'[ and evento = 'RESPONSAVEL' and usuario_id = ]' || l_cont) = 2);
    confere('responsável do portal é recusado (ORA-20192)',
        espera_erro('begin pkg_ecloud_protocolo.atribuir(' || l_p1 || ', ' || l_maria || '); end;', -20192));
    pkg_ecloud_protocolo.alterar(l_p1, l_ass_prazo, 'URGENTE', trunc(sysdate) + 10);
    confere('alterar: prioridade e prazo, com registro interno',
        qtd('select count(*) from protocolo where protocolo_id = ' || l_p1
            || q'[ and prioridade = 'URGENTE' and prazo_em = trunc(sysdate) + 10]') = 1
        and qtd('select count(*) from protocolo_interacao where protocolo_id = ' || l_p1
                || q'[ and tipo = 'NOTA_INTERNA' and texto like '%Prioridade: URGENTE%']') = 1);

    entrar('TESTE_PROT_ASSIST');
    confere('assistente responde, mas não encerra',
        pkg_ecloud_protocolo.pode(l_p1, 'RESPONDER') = 'S' and pkg_ecloud_protocolo.pode(l_p1, 'ENCERRAR') = 'N');
    confere('assistente encerrando (ORA-20190)',
        espera_erro('begin pkg_ecloud_protocolo.encerrar(' || l_p1 || ', ''x''); end;', -20190));

    entrar('TESTE_PROT_ADMIN');
    confere('encerrar sem resumo (ORA-20192)',
        espera_erro('begin pkg_ecloud_protocolo.encerrar(' || l_p1 || ', ''  ''); end;', -20192));
    pkg_ecloud_protocolo.encerrar(l_p1, 'Notas recebidas e lançadas.');
    select * into l_p from protocolo where protocolo_id = l_p1;
    confere('encerrar: ENCERRADO com data, quem e resumo',
        l_p.situacao = 'ENCERRADO' and l_p.encerrado_em is not null and l_p.encerrado_por_id = l_admin
        and l_p.motivo_encerramento = 'Notas recebidas e lançadas.');
    confere('encerramento avisa o cliente',
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p1
            || q'[ and evento = 'ENCERRAMENTO' and lado_destino = 'CLIENTE']') >= 1);
    confere('responder encerrado (ORA-20191)',
        espera_erro('declare n number; begin n := pkg_ecloud_protocolo.responder(' || l_p1 || ', ''x''); end;', -20191));
    confere('anexar em encerrado (ORA-20191)',
        espera_erro('declare n number; b blob; begin select to_blob(hextoraw(''41'')) into b from dual; '
                    || 'n := pkg_ecloud_protocolo_arquivo.anexar(' || l_p1 || ', ' || l_i || ', ''a.pdf'', b); end;', -20191));
    commit;

    ----------------------------------------------------------------------------
    -- Avaliação e reabertura pelo cliente
    ----------------------------------------------------------------------------
    entrar(c_maria);
    confere('cliente cancelando depois da resposta do escritório (ORA-20190)',
        espera_erro('begin pkg_ecloud_protocolo.cancelar(' || l_p2 || ', ''x''); end;', -20190));
    confere('nota fora de 1 a 5 (ORA-20192)',
        espera_erro('begin pkg_ecloud_protocolo.avaliar(' || l_p1 || ', 6); end;', -20192));
    pkg_ecloud_protocolo.avaliar(l_p1, 5, 'Atendimento rápido.');
    confere('avaliação gravada com interação',
        qtd('select count(*) from protocolo where protocolo_id = ' || l_p1
            || q'[ and avaliacao = 5 and avaliacao_comentario = 'Atendimento rápido.' and avaliado_em is not null]') = 1
        and qtd('select count(*) from protocolo_interacao where protocolo_id = ' || l_p1 || q'[ and tipo = 'AVALIACAO']') = 1);
    confere('avaliar de novo (ORA-20191)',
        espera_erro('begin pkg_ecloud_protocolo.avaliar(' || l_p1 || ', 4); end;', -20191));
    pkg_ecloud_protocolo.reabrir(l_p1, 'Faltou a nota da filial.');
    select * into l_p from protocolo where protocolo_id = l_p1;
    confere('reabrir no prazo: EM_ANDAMENTO, sem encerramento e sem avaliação',
        l_p.situacao = 'EM_ANDAMENTO' and l_p.encerrado_em is null and l_p.avaliacao is null);
    confere('reabertura pelo cliente avisa o responsável',
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p1
            || q'[ and evento = 'REABERTURA' and lado_destino = 'ESCRITORIO' and usuario_id = ]' || l_cont) >= 1);
    commit;

    entrar('TESTE_PROT_ADMIN');
    pkg_ecloud_protocolo.encerrar(l_p1, 'Nota da filial lançada.');
    commit;
    sistema;
    update protocolo set encerrado_em = systimestamp - interval '10' day where protocolo_id = l_p1;
    commit;
    entrar(c_maria);
    confere('reabrir fora do prazo pelo portal (ORA-20191)',
        espera_erro('begin pkg_ecloud_protocolo.reabrir(' || l_p1 || ', ''x''); end;', -20191));
    confere('portal: pode(REABRIR) = N fora do prazo', pkg_ecloud_protocolo.pode(l_p1, 'REABRIR') = 'N');

    -- cancelamento pelo cliente (abriu e o escritório ainda não respondeu)
    confere('cliente pode cancelar o que abriu sem resposta', pkg_ecloud_protocolo.pode(l_p3, 'CANCELAR') = 'S');
    sistema;
    l_url := pkg_ecloud_portal.gerar_link(l_p3, l_maria, 'EMAIL', c_maria, 'Maria Cliente');
    l_lnk := pkg_ecloud_portal.ultimo_link_id;
    commit;
    entrar(c_maria);
    pkg_ecloud_protocolo.cancelar(l_p3, 'Abri por engano.');
    confere('cancelar: CANCELADO com data, motivo na interação',
        qtd('select count(*) from protocolo where protocolo_id = ' || l_p3
            || q'[ and situacao = 'CANCELADO' and encerrado_em is not null]') = 1
        and qtd('select count(*) from protocolo_interacao where protocolo_id = ' || l_p3
                || q'[ and tipo = 'CANCELAMENTO' and texto = 'Abri por engano.']') = 1);
    confere('cancelar revoga os links do protocolo',
        qtd('select count(*) from protocolo_link where link_id = ' || l_lnk || ' and revogado_em is not null') = 1);
    confere('cancelamento pelo cliente avisa o escritório',
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p3
            || q'[ and evento = 'CANCELAMENTO' and lado_destino = 'ESCRITORIO']') >= 1);
    commit;

    ----------------------------------------------------------------------------
    -- Cliente sem pessoa no portal: contato do cadastro
    ----------------------------------------------------------------------------
    entrar('TESTE_PROT_ADMIN');
    l_p4 := pkg_ecloud_protocolo.abrir(l_cli2, null, 'Contrato social atualizado', 'Precisamos da última alteração.');
    confere('sem portal: avisos para o contato do CLIENTE (e-mail)',
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p4
            || q'[ and usuario_id is null and canal = 'EMAIL' and destino = 'contato.cliente2@ecloud.invalid' and nome = 'Cliente Dois Ltda']') = 1);
    commit;

    ----------------------------------------------------------------------------
    -- Link mágico
    ----------------------------------------------------------------------------
    sistema;
    l_url   := pkg_ecloud_portal.gerar_link(l_p4, null, 'EMAIL', 'contato.cliente2@ecloud.invalid', 'Cliente Dois Ltda');
    l_lnk   := pkg_ecloud_portal.ultimo_link_id;
    l_token := regexp_substr(l_url, 'p133_token=([0-9a-f]{64})$', 1, 1, null, 1);
    confere('link mágico: URL com o alias da 133 e token de 64 hex',
        l_url like c_url || '/link?p133_token=%' and l_token is not null);
    confere('link mágico: só o SHA-256 no banco, validade de 7 dias',
        qtd('select count(*) from protocolo_link where link_id = ' || l_lnk
            || q'[ and token_hash = rawtohex(standard_hash(']' || l_token || q'[', 'SHA256'))]'
            || q'[ and expira_em between systimestamp + interval '6' day and systimestamp + interval '8' day]') = 1);
    commit;
    entrar('TESTE_PROT_ADMIN');
    confere('gerar link fora do contexto de sistema (ORA-20190)',
        espera_erro('declare u varchar2(4000); begin u := pkg_ecloud_portal.gerar_link(' || l_p4
                    || q'[, null, 'EMAIL', 'x@ecloud.invalid'); end;]', -20190));

    pkg_ecloud_ctx.limpar_contexto;
    l_num := pkg_ecloud_ctx.usar_link(l_token, c_ip);
    confere('usar_link devolve o protocolo e liga o modo LINK',
        l_num = l_p4 and pkg_ecloud_ctx.is_link and pkg_ecloud_ctx.link_id = l_lnk);
    select count(*) into l_num from protocolo;
    confere('link vê só o seu protocolo', l_num = 1);
    confere('link: autor é o destinatário do link', pkg_ecloud_protocolo.autor_nome_atual = 'Cliente Dois Ltda');
    confere('link: pode responder, não pode cancelar nem abrir',
        pkg_ecloud_protocolo.pode(l_p4, 'RESPONDER') = 'S' and pkg_ecloud_protocolo.pode(l_p4, 'CANCELAR') = 'N');
    l_i := pkg_ecloud_protocolo.responder(l_p4, 'Segue o contrato.');
    l_arq := pkg_ecloud_protocolo_arquivo.anexar(l_p4, l_i, 'contrato.pdf', l_blob);
    confere('link: contexto LINK continua igual depois das trocas para o sistema',
        pkg_ecloud_ctx.is_link and pkg_ecloud_ctx.link_id = l_lnk and pkg_ecloud_ctx.protocolo_id = l_p4
        and pkg_ecloud_ctx.cliente_id = l_cli2 and pkg_ecloud_ctx.escritorio_id = l_esc);
    confere('link: resposta e arquivo do lado CLIENTE com LINK_ID',
        qtd('select count(*) from protocolo_interacao where interacao_id = ' || l_i
            || q'[ and autor_lado = 'CLIENTE' and autor_id is null and link_id = ]' || l_lnk
            || q'[ and autor_nome = 'Cliente Dois Ltda']') = 1
        and qtd('select count(*) from protocolo_arquivo where arquivo_id = ' || l_arq
                || q'[ and lado = 'CLIENTE' and link_id = ]' || l_lnk || ' and enviado_por_id is null') = 1);
    confere('link: resposta avisa o escritório (sem responsável: ADMINISTRADOR e CONTADOR)',
        qtd('select count(*) from protocolo_notificacao where interacao_id = ' || l_i
            || q'[ and lado_destino = 'ESCRITORIO' and canal = 'EMAIL']') = 2);
    confere('link não abre protocolo (ORA-20190)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_protocolo.abrir(null, null, 'X', 'Y'); end;]', -20190));
    confere('link não cancela (ORA-20190)',
        espera_erro('begin pkg_ecloud_protocolo.cancelar(' || l_p4 || ', ''x''); end;', -20190));
    confere('link não muda avisos de conta (ORA-20190)',
        espera_erro(q'[begin pkg_ecloud_portal.minhas_notificacoes(null, 'S', 'N'); end;]', -20190));
    pkg_ecloud_protocolo_arquivo.remover(l_arq);
    confere('link remove o arquivo que ele mesmo enviou',
        qtd('select count(*) from protocolo_arquivo where arquivo_id = ' || l_arq || q'[ and situacao = 'REMOVIDO']') = 1);
    commit;

    ----------------------------------------------------------------------------
    -- Isolamento entre escritórios
    ----------------------------------------------------------------------------
    entrar('TESTE_PROT_B');
    confere('outro escritório: pode(RESPONDER) = N', pkg_ecloud_protocolo.pode(l_p2, 'RESPONDER') = 'N');
    confere('outro escritório não responde (ORA-20190)',
        espera_erro('declare n number; begin n := pkg_ecloud_protocolo.responder(' || l_p2 || ', ''x''); end;', -20190));
    confere('outro escritório não baixa arquivo (ORA-20190)',
        espera_erro('declare u varchar2(4000); begin u := pkg_ecloud_protocolo_arquivo.link_download('
                    || valor('select min(arquivo_id) from protocolo_arquivo where protocolo_id = ' || l_p1) || '); end;', -20190));
    confere('outro escritório não reenvia aviso (ORA-20190)',
        espera_erro('begin pkg_ecloud_protocolo_notif.reenviar('
                    || valor('select min(notificacao_id) from protocolo_notificacao where escritorio_id = ' || l_esc) || '); end;', -20190));
    select count(*) into l_num from protocolo_assunto;
    confere('outro escritório não vê os assuntos do A', l_num = 0);

    ----------------------------------------------------------------------------
    -- Fila de avisos
    ----------------------------------------------------------------------------
    entrar(c_maria);
    l_i   := pkg_ecloud_protocolo.responder(l_p2, 'Extrato enviado.');
    l_num := pkg_ecloud_protocolo.responder(l_p2, 'E o comprovante.');
    commit;
    confere('cliente respondendo AGUARDANDO_CLIENTE volta a EM_ANDAMENTO',
        valor('select situacao from protocolo where protocolo_id = ' || l_p2) = 'EM_ANDAMENTO');

    l_num := rodar_fila;
    confere('fila: enviou avisos (' || l_num || ')', l_num > 0);
    confere('fila: nenhum e-mail vencido ficou PENDENTE',
        qtd('select count(*) from protocolo_notificacao where escritorio_id = ' || l_esc
            || q'[ and canal = 'EMAIL' and situacao = 'PENDENTE']') = 0);
    confere('fila: duas mensagens do cliente viram um aviso (uma ENVIADO, uma AGRUPADO) por destinatário',
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p2
            || q'[ and evento = 'MENSAGEM' and canal = 'EMAIL' and situacao = 'AGRUPADO' and erro like 'Enviado junto%']') = 2
        and qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p2
                || q'[ and evento = 'MENSAGEM' and canal = 'EMAIL' and situacao = 'ENVIADO']') = 2);
    confere('fila: aviso ao cliente leva link mágico próprio',
        qtd('select count(*) from protocolo_notificacao n join protocolo_link l on l.link_id = n.link_id'
            || ' where n.protocolo_id = ' || l_p1
            || q'[ and n.lado_destino = 'CLIENTE' and n.canal = 'EMAIL' and n.situacao = 'ENVIADO' and l.usuario_id = ]' || l_maria) >= 1);
    confere('fila: aviso ao escritório sem link mágico',
        qtd('select count(*) from protocolo_notificacao where escritorio_id = ' || l_esc
            || q'[ and lado_destino = 'ESCRITORIO' and link_id is not null]') = 0);
    confere('fila: WhatsApp ' || case when l_zapi = 'S' then 'ENVIADO' else 'IGNORADO' end,
        qtd('select count(*) from protocolo_notificacao where escritorio_id = ' || l_esc
            || q'[ and canal = 'WHATSAPP' and situacao not in ('IGNORADO', 'ENVIADO', 'AGRUPADO')]') = 0);
    confere('fila: aviso ao cancelado sem link mágico para o contato',
        qtd('select count(*) from protocolo_link where protocolo_id = ' || l_p3 || ' and revogado_em is null') = 0);

    -- textos (sem o conteúdo da mensagem no WhatsApp)
    sistema;
    select min(notificacao_id) into l_notif
      from protocolo_notificacao
     where protocolo_id = l_p2 and evento = 'MENSAGEM' and lado_destino = 'ESCRITORIO';
    l_txt := pkg_ecloud_protocolo_notif.texto_whatsapp(l_notif, 'https://x.invalid/p');
    confere('WhatsApp: escritório, número, título, frase e link, sem o conteúdo',
        l_txt like 'Ecloud – Escritório Silva: o protocolo ' || l_ano || '/000002 (Dúvida sobre o DAS) recebeu uma mensagem do cliente. Veja em https://x.invalid/p'
        and instr(l_txt, 'Extrato') = 0);
    l_clob := pkg_ecloud_protocolo_notif.campos_email(l_notif, 'https://x.invalid/p');
    select count(*) into l_num
      from json_table(l_clob, '$' columns (
               numero     varchar2(20)   path '$.NUMERO',
               mensagem   varchar2(4000) path '$.MENSAGEM',
               link       varchar2(200)  path '$.LINK',
               escritorio varchar2(150)  path '$.ESCRITORIO')) j
     where j.numero = to_char(l_ano) || '/000002'
       and j.mensagem = 'Extrato enviado.'
       and j.link = 'https://x.invalid/p'
       and j.escritorio = 'Escritório Silva';
    confere('e-mail: campos do template com a mensagem', l_num = 1);

    -- falha: sem PROTOCOLO_APP_URL o aviso volta para a fila e depois vira ERRO
    entrar('TESTE_PROT_ADMIN');
    l_i := pkg_ecloud_protocolo.responder(l_p4, 'Recebido, obrigado.');
    commit;
    gravar_config(null);
    l_num := rodar_fila;
    sistema;
    select min(notificacao_id) into l_notif from protocolo_notificacao where interacao_id = l_i and canal = 'EMAIL';
    confere('falha: aviso continua PENDENTE com 1 tentativa, erro e nova tentativa em 1 minuto',
        qtd('select count(*) from protocolo_notificacao where notificacao_id = ' || l_notif
            || q'[ and situacao = 'PENDENTE' and tentativas = 1 and erro like '%PROTOCOLO_APP_URL%']'
            || q'[ and proxima_tentativa_em > systimestamp + interval '30' second]') = 1);
    confere('falha: nenhum link criado para o aviso que falhou',
        qtd('select count(*) from protocolo_notificacao where notificacao_id = ' || l_notif || ' and link_id is not null') = 0);
    update protocolo_notificacao set tentativas = pkg_ecloud_protocolo_notif.c_max_tentativas - 1
     where notificacao_id = l_notif;
    commit;
    l_num := rodar_fila;
    confere('falha: na última tentativa vira ERRO',
        qtd('select count(*) from protocolo_notificacao where notificacao_id = ' || l_notif
            || q'[ and situacao = 'ERRO' and tentativas = ]' || pkg_ecloud_protocolo_notif.c_max_tentativas) = 1);
    gravar_config(c_url);
    entrar(c_maria);
    confere('portal não reenvia aviso (ORA-20190)',
        espera_erro('begin pkg_ecloud_protocolo_notif.reenviar(' || l_notif || '); end;', -20190));
    entrar('TESTE_PROT_ADMIN');
    pkg_ecloud_protocolo_notif.reenviar(l_notif);
    confere('reenviar: volta a PENDENTE com tentativas zeradas',
        qtd('select count(*) from protocolo_notificacao where notificacao_id = ' || l_notif
            || q'[ and situacao = 'PENDENTE' and tentativas = 0 and erro is null]') = 1);
    commit;
    l_num := rodar_fila;
    confere('reenviar: sai na próxima rodada',
        qtd('select count(*) from protocolo_notificacao where notificacao_id = ' || l_notif || q'[ and situacao = 'ENVIADO']') = 1);

    ----------------------------------------------------------------------------
    -- Prazos (job diário) e desativação da pessoa do portal
    ----------------------------------------------------------------------------
    sistema;
    update protocolo set prazo_em = trunc(sysdate) + pkg_ecloud_protocolo.c_aviso_prazo_dias where protocolo_id = l_p2;
    l_url := pkg_ecloud_portal.gerar_link(l_p1, l_maria, 'EMAIL', c_maria, 'Maria Cliente');
    l_lnk := pkg_ecloud_portal.ultimo_link_id;
    commit;
    pkg_ecloud_protocolo.revisar_prazos(l_esc);
    pkg_ecloud_protocolo.revisar_prazos(l_esc);
    confere('prazos: um aviso PRAZO por dia para o escritório',
        qtd('select count(*) from protocolo_notificacao where protocolo_id = ' || l_p2
            || q'[ and evento = 'PRAZO' and lado_destino = 'ESCRITORIO' and canal = 'EMAIL']') = 2);
    confere('prazos: links do encerrado fora do prazo de reabertura são revogados',
        qtd('select count(*) from protocolo_link where link_id = ' || l_lnk || ' and revogado_em is not null') = 1);

    sistema;
    l_url := pkg_ecloud_portal.gerar_link(l_p2, l_maria, 'EMAIL', c_maria, 'Maria Cliente');
    l_lnk := pkg_ecloud_portal.ultimo_link_id;
    commit;
    entrar('TESTE_PROT_ADMIN');
    pkg_ecloud_portal.definir_ativo(l_maria, 'N');
    commit;
    confere('desativar pessoa do portal revoga os links dela',
        qtd('select count(*) from protocolo_link where link_id = ' || l_lnk || ' and revogado_em is not null') = 1);
    entrar(c_maria);
    select count(*) into l_num from protocolo;
    confere('pessoa desativada não vê nada', l_num = 0);

    ----------------------------------------------------------------------------
    -- Simulação só nos testes
    ----------------------------------------------------------------------------
    entrar('TESTE_PROT_ADMIN');
    confere('simular_worker fora do contexto de sistema (ORA-20190)',
        espera_erro('begin pkg_ecloud_protocolo_arquivo.simular_worker(true); end;', -20190));
    confere('simular_envio fora do contexto de sistema (ORA-20198)',
        espera_erro('begin pkg_ecloud_protocolo_notif.simular_envio(true); end;', -20198));

    ----------------------------------------------------------------------------
    -- Limpeza
    ----------------------------------------------------------------------------
    sistema;
    pkg_ecloud_protocolo_arquivo.simular_worker(false);
    pkg_ecloud_protocolo_notif.simular_envio(false);
    if l_tinha_url then gravar_config(l_url_antes);
    else delete from rtc_config where chave = pkg_rtc_config.c_protocolo_app_url; commit; end if;
    limpar;

    if l_falhas = 0 then
        dbms_output.put_line('fase2_protocolo: SUCESSO');
    else
        raise_application_error(-20999, 'fase2_protocolo: ' || l_falhas || ' falha(s)');
    end if;
exception
    when others then
        dbms_output.put_line('Erro: ' || sqlerrm || chr(10) || dbms_utility.format_error_backtrace);
        rollback;
        pkg_ecloud_ctx.definir_contexto_sistema;
        pkg_ecloud_protocolo_arquivo.simular_worker(false);
        pkg_ecloud_protocolo_notif.simular_envio(false);
        if l_tinha_url then gravar_config(l_url_antes);
        else delete from rtc_config where chave = pkg_rtc_config.c_protocolo_app_url; commit; end if;
        limpar;
        raise;
end;
/
