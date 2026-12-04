--------------------------------------------------------------------------------
-- testes/fase2_chat.sql
-- Testes do chat interno (PKG_ECLOUD_CHAT, sem HTTP): conversa direta,
-- envio com texto, emoji e anexo, reenvio idempotente, entrega e leitura
-- (checks), polling (SINCRONIZAR), lista com filtros e busca, edição,
-- mensagem apagada, grupos (criar, renomear, incluir, remover, sair com
-- passagem do papel de ADMIN), preferências, limpeza de anexos pendentes,
-- isolamento (outro escritório e portal do cliente), conversa com cliente
-- (abrir pela equipe e pelo portal, caixa comum, checks por lado, lista de
-- clientes) e exclusão de conversa para todos.
--
-- Nada faz COMMIT (SINCRONIZAR deixa para o APEX e EXPURGAR roda com
-- p_commit => false): tudo é desfeito no fim (rollback). Escritórios de teste
-- CHATTESTEA0193 e CHATTESTEB0194.
--
-- Pré-requisito: instalar.sql (com o EXECUTE em DBMS_CRYPTO).
--   SQL> @db/testes/fase2_chat.sql
-- Esperado: todas as linhas "OK" e "fase2_chat: SUCESSO".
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
    l_falhas  number := 0;
    l_qtd     number;
    l_n       number;
    l_txt     varchar2(4000);
    l_json    clob;
    l_obj     json_object_t;
    l_arr     json_array_t;
    l_blob    blob;
    l_vazio   blob;

    l_esc_a   number;
    l_esc_b   number;
    l_cli_a   number;
    l_ana     number;   -- administradora do escritório A
    l_bruno   number;   -- contador de A
    l_carla   number;   -- assistente de A
    l_inativo number;
    l_portal  number;   -- cliente de A no portal
    l_beto    number;   -- escritório B

    l_dir     number;
    l_dir2    number;
    l_grp     number;
    l_m1      number;
    l_m2      number;
    l_m3      number;
    l_anx     number;
    l_anx2    number;
    l_seq     number;
    l_cli_sem number;   -- cliente de A sem ninguém no portal
    l_cnv     number;   -- conversa do cliente A
    l_cnv2    number;
    l_dir3    number;
    l_cm1     number;
    l_cm2     number;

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

    function arquivo(p_texto in varchar2) return blob is
    begin
        return utl_raw.cast_to_raw(p_texto);   -- RAW vira BLOB na atribuição
    end arquivo;

    procedure como(p_username in varchar2) is
    begin
        pkg_ecloud_ctx.definir_contexto(p_username);
    end como;

    -- Elemento do array JSON cujo campo numérico p_campo vale p_id.
    function achar(p_arr in json_array_t, p_campo in varchar2, p_id in number) return json_object_t is
        l json_object_t;
    begin
        for i in 0 .. p_arr.get_size - 1 loop
            l := treat(p_arr.get(i) as json_object_t);
            if l.get_number(p_campo) = p_id then
                return l;
            end if;
        end loop;
        return json_object_t();
    end achar;
begin
    savepoint inicio_chat;

    ----------------------------------------------------------------------------
    -- Funções puras
    ----------------------------------------------------------------------------
    confere('iniciais de nome e sobrenome', pkg_ecloud_chat.iniciais('Giovana Simas') = 'GS');
    confere('iniciais de nome único', pkg_ecloud_chat.iniciais('Ana') = 'AN');
    confere('iniciais ignoram espaços e nomes do meio', pkg_ecloud_chat.iniciais('  maria  da   silva ') = 'MS');
    confere('iniciais sem nome', pkg_ecloud_chat.iniciais(null) = '?');
    confere('normalizar tira acento e maiúscula', pkg_ecloud_chat.normalizar('Fechámento AÇÃO') = 'fechamento acao');
    confere('iso com fuso', regexp_like(pkg_ecloud_chat.iso(systimestamp), '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$'));

    ----------------------------------------------------------------------------
    -- Preparação (contexto de sistema)
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto_sistema;
    insert into escritorio (cnpj, razao_social, uf, municipio_ibge)
    values ('CHATTESTEA0193', 'Escritório Chat A', 'RS', 4314902)
    returning escritorio_id into l_esc_a;
    insert into escritorio (cnpj, razao_social, uf, municipio_ibge)
    values ('CHATTESTEB0194', 'Escritório Chat B', 'SP', 3550308)
    returning escritorio_id into l_esc_b;
    insert into cliente (escritorio_id, cnpj, razao_social, uf, municipio_ibge, regime)
    values (l_esc_a, '11444777000161', 'Cliente do Chat A', 'RS', 4314902, 'REGULAR')
    returning cliente_id into l_cli_a;

    insert into usuario (escritorio_id, username, nome, email, perfil, cargo)
    values (l_esc_a, 'TESTE_CHAT2_ANA', 'Ana Souza', 'ana.chat@teste.local', 'ADMINISTRADOR', 'Sócia')
    returning usuario_id into l_ana;
    insert into usuario (escritorio_id, username, nome, email, perfil)
    values (l_esc_a, 'TESTE_CHAT2_BRUNO', 'Bruno Lima', 'bruno.chat@teste.local', 'CONTADOR')
    returning usuario_id into l_bruno;
    insert into usuario (escritorio_id, username, nome, email, perfil, cargo)
    values (l_esc_a, 'TESTE_CHAT2_CARLA', 'Carla Dias', 'carla.chat@teste.local', 'ASSISTENTE', 'Fiscal')
    returning usuario_id into l_carla;
    insert into usuario (escritorio_id, username, nome, email, perfil, ativo)
    values (l_esc_a, 'TESTE_CHAT2_INATIVO', 'Ex Funcionário', 'ex.chat@teste.local', 'ASSISTENTE', 'N')
    returning usuario_id into l_inativo;
    insert into usuario (escritorio_id, username, nome, email, perfil, cliente_id)
    values (l_esc_a, 'TESTE_CHAT2_PORTAL', 'Pessoa do Cliente', 'portal.chat@teste.local', 'CLIENTE', l_cli_a)
    returning usuario_id into l_portal;
    insert into usuario (escritorio_id, username, nome, email, perfil)
    values (l_esc_b, 'TESTE_CHAT2_BETO', 'Beto do B', 'beto.chat@teste.local', 'ADMINISTRADOR')
    returning usuario_id into l_beto;

    ----------------------------------------------------------------------------
    -- Conversa direta Ana x Bruno
    ----------------------------------------------------------------------------
    como('TESTE_CHAT2_ANA');
    l_dir  := pkg_ecloud_chat.abrir_direta(l_bruno);
    l_dir2 := pkg_ecloud_chat.abrir_direta(l_bruno);
    confere('abrir a direta de novo devolve a mesma conversa', l_dir = l_dir2);
    select count(*) into l_qtd from chat_participante where conversa_id = l_dir and saiu_em is null;
    confere('direta com os dois participantes', l_qtd = 2);
    confere('direta consigo mesma é recusada (ORA-20223)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.abrir_direta(' || l_ana || '); end;', -20223));
    confere('direta com usuário inativo é recusada (ORA-20223)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.abrir_direta(' || l_inativo || '); end;', -20223));
    confere('direta com cliente do portal é recusada (ORA-20223)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.abrir_direta(' || l_portal || '); end;', -20223));
    confere('direta com usuário de outro escritório é recusada (ORA-20223)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.abrir_direta(' || l_beto || '); end;', -20223));

    -- envio: texto aparado, emoji preservado, reenvio idempotente
    l_m1 := pkg_ecloud_chat.enviar(l_dir, '   Oi Bruno ' || unistr('\D83D\DC4B') || '   ');
    select count(*) into l_qtd from chat_mensagem
     where mensagem_id = l_m1 and dbms_lob.compare(texto, to_clob('Oi Bruno ' || unistr('\D83D\DC4B'))) = 0;
    confere('texto sem espaços nas pontas e com emoji', l_qtd = 1);
    l_m2 := pkg_ecloud_chat.enviar(l_dir, 'Mandei o balancete', p_ref_cliente => 'b3b2c1d4-0000-4000-8000-000000000001');
    l_n  := pkg_ecloud_chat.enviar(l_dir, 'Mandei o balancete', p_ref_cliente => 'b3b2c1d4-0000-4000-8000-000000000001');
    confere('reenvio com a mesma referência devolve a mesma mensagem', l_n = l_m2);
    select count(*) into l_qtd from chat_mensagem where conversa_id = l_dir;
    confere('reenvio não duplica (2 mensagens)', l_qtd = 2);
    confere('mensagem vazia é recusada (ORA-20225)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_chat.enviar(]' || l_dir || q'[, '   '); end;]', -20225));
    confere('texto acima de 4000 caracteres é recusado (ORA-20222)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_chat.enviar(]' || l_dir || q'[, rpad('x', 4001, 'x')); end;]', -20222));

    -- anexos
    l_anx := pkg_ecloud_chat.receber_anexo(l_dir, 'C:\Docs\balancete 2026.pdf', 'application/pdf', arquivo('%PDF-1.4 balancete'));
    select count(*) into l_qtd from chat_anexo
     where anexo_id = l_anx and nome_arquivo = 'balancete 2026.pdf' and mime_type = 'application/pdf'
       and regexp_like(sha256, '^[0-9A-F]{64}$') and mensagem_id is null;
    confere('anexo pendente com nome, MIME e SHA-256', l_qtd = 1);
    confere('extensão não aceita é recusada (ORA-20224)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_chat.receber_anexo(]' || l_dir
                    || q'[, 'virus.exe', 'application/octet-stream', utl_raw.cast_to_raw('MZ')); end;]', -20224));
    confere('MIME que contradiz a extensão é recusado (ORA-20224)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_chat.receber_anexo(]' || l_dir
                    || q'[, 'nota.pdf', 'text/html', utl_raw.cast_to_raw('<html>')); end;]', -20224));
    dbms_lob.createtemporary(l_vazio, true);
    begin
        l_n := pkg_ecloud_chat.receber_anexo(l_dir, 'vazio.txt', 'text/plain', l_vazio);
        confere('arquivo vazio é recusado (ORA-20224)', false);
    exception
        when others then
            confere('arquivo vazio é recusado (ORA-20224)', sqlcode = -20224);
    end;
    l_anx2 := pkg_ecloud_chat.receber_anexo(l_dir, 'dados.xml', 'text/xml', arquivo('<a/>'));
    select count(*) into l_qtd from chat_anexo where anexo_id = l_anx2 and mime_type = 'application/xml';
    confere('variação conhecida do MIME é aceita e gravada no padrão', l_qtd = 1);
    pkg_ecloud_chat.descartar_anexo(l_anx2);
    select count(*) into l_qtd from chat_anexo where anexo_id = l_anx2;
    confere('anexo pendente descartado', l_qtd = 0);
    confere('mais de 5 anexos é recusado (ORA-20222)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.enviar(' || l_dir
                    || ', null, apex_t_number(1,2,3,4,5,6)); end;', -20222));
    confere('anexo de outra pessoa ou inexistente é recusado (ORA-20224)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.enviar(' || l_dir
                    || ', null, apex_t_number(-1)); end;', -20224));
    l_m3 := pkg_ecloud_chat.enviar(l_dir, null, apex_t_number(l_anx));
    select count(*) into l_qtd from chat_mensagem m join chat_anexo a on a.mensagem_id = m.mensagem_id
     where m.mensagem_id = l_m3 and m.qtd_anexos = 1 and a.anexo_id = l_anx;
    confere('mensagem só com anexo, vinculado', l_qtd = 1);
    confere('anexo já enviado não é descartado (ORA-20224)',
        espera_erro('begin pkg_ecloud_chat.descartar_anexo(' || l_anx || '); end;', -20224));
    select ultima_seq into l_seq from chat_conversa where conversa_id = l_dir;
    confere('três mensagens na direta (SEQ 3)', l_seq = 3);

    ----------------------------------------------------------------------------
    -- Entrega e leitura (checks) pelo polling
    ----------------------------------------------------------------------------
    como('TESTE_CHAT2_BRUNO');
    confere('Bruno tem 3 não lidas', pkg_ecloud_chat.nao_lidas = 3);
    l_obj := json_object_t(pkg_ecloud_chat.sincronizar(p_conversa_id => null, p_lista => 'N'));
    confere('rodada de fundo: selo com 3', l_obj.get_number('naoLidas') = 3);
    confere('rodada de fundo: sem lista e sem mensagens', not l_obj.has('conversas') and not l_obj.has('mensagens'));
    select count(*) into l_qtd from chat_participante
     where conversa_id = l_dir and usuario_id = l_bruno and ultima_entregue_seq = 3 and ultima_lida_seq = 0;
    confere('rodada de fundo marca entregue, não lida', l_qtd = 1);

    como('TESTE_CHAT2_ANA');
    l_obj := json_object_t(pkg_ecloud_chat.sincronizar(l_dir, 3));
    confere('Ana vê entregue até 3 (dois checks cinza)', l_obj.get_object('leitura').get_number('entregueAte') = 3);
    confere('Ana vê lida até 0', l_obj.get_object('leitura').get_number('lidaAte') = 0);
    confere('sem mensagens novas para Ana', l_obj.get_array('mensagens').get_size = 0);
    confere('participantes: só o Bruno', l_obj.get_array('participantes').get_size = 1);

    como('TESTE_CHAT2_BRUNO');
    l_obj := json_object_t(pkg_ecloud_chat.sincronizar(l_dir, 0, 'S'));
    l_arr := l_obj.get_array('mensagens');
    confere('carga inicial traz as 3 mensagens', l_arr.get_size = 3);
    confere('primeira mensagem com texto e autora', treat(l_arr.get(0) as json_object_t).get_string('autor') = 'Ana Souza'
                                               and treat(l_arr.get(0) as json_object_t).get_string('meu') = 'N');
    confere('terceira mensagem com o anexo',
        treat(l_arr.get(2) as json_object_t).get_array('anexos').get_size = 1);
    confere('conversa aberta e visível zera as não lidas', pkg_ecloud_chat.nao_lidas = 0);

    como('TESTE_CHAT2_ANA');
    l_obj := json_object_t(pkg_ecloud_chat.sincronizar(l_dir, 3));
    confere('Ana vê lida até 3 (dois checks azuis)', l_obj.get_object('leitura').get_number('lidaAte') = 3);
    l_n := pkg_ecloud_chat.enviar(l_dir, 'Confere o fechamento?');

    como('TESTE_CHAT2_BRUNO');
    l_obj := json_object_t(pkg_ecloud_chat.sincronizar(l_dir, 3, 'N'));
    confere('aba oculta: recebe a nova mensagem', l_obj.get_array('mensagens').get_size = 1);
    confere('aba oculta: não marca como lida', pkg_ecloud_chat.nao_lidas = 1);

    -- lista de conversas, filtros e busca
    l_arr := json_array_t(pkg_ecloud_chat.conversas_json);
    l_obj := treat(l_arr.get(0) as json_object_t);
    confere('lista: 1 conversa', l_arr.get_size = 1);
    confere('lista: título é o nome da outra pessoa', l_obj.get_string('titulo') = 'Ana Souza');
    confere('lista: iniciais e cargo', l_obj.get_string('iniciais') = 'AS' and l_obj.get_string('cargo') = 'Sócia');
    confere('lista: Ana online (deu sinal agora)', l_obj.get_string('online') = 'S');
    confere('lista: 1 não lida', l_obj.get_number('naoLidas') = 1);
    confere('lista: última mensagem com o primeiro nome da autora',
        l_obj.get_object('ultima').get_string('autor') = 'Ana'
        and l_obj.get_object('ultima').get_string('texto') = 'Confere o fechamento?');
    confere('filtro Não lidas: 1', json_array_t(pkg_ecloud_chat.conversas_json('NAO_LIDAS')).get_size = 1);
    confere('filtro Grupos: nenhum', json_array_t(pkg_ecloud_chat.conversas_json('GRUPOS')).get_size = 0);
    confere('busca pelo nome sem acento', json_array_t(pkg_ecloud_chat.conversas_json(p_busca => 'SOUZA')).get_size = 1);
    confere('busca no texto das mensagens', json_array_t(pkg_ecloud_chat.conversas_json(p_busca => 'balancete')).get_size = 1);
    confere('busca sem resultado', json_array_t(pkg_ecloud_chat.conversas_json(p_busca => 'xyzzy')).get_size = 0);
    confere('filtro desconhecido é recusado (ORA-20221)',
        espera_erro(q'[declare c clob; begin c := pkg_ecloud_chat.conversas_json('TUDO'); end;]', -20221));
    pkg_ecloud_chat.marcar_lida(l_dir);
    confere('marcar como lida zera o selo', pkg_ecloud_chat.nao_lidas = 0);
    pkg_ecloud_chat.definir_preferencias(l_dir, p_fixada => 'S');
    select count(*) into l_qtd from chat_participante where conversa_id = l_dir and usuario_id = l_bruno and fixada = 'S';
    confere('Bruno fixa a conversa', l_qtd = 1);
    confere('preferência fora de S/N é recusada (ORA-20221)',
        espera_erro('begin pkg_ecloud_chat.definir_preferencias(' || l_dir || q'[, 'X'); end;]', -20221));
    confere('Bruno não edita mensagem da Ana (ORA-20220)',
        espera_erro('begin pkg_ecloud_chat.editar(' || l_m1 || q'[, 'alterado'); end;]', -20220));
    l_arr := json_array_t(pkg_ecloud_chat.usuarios_json);
    confere('nova conversa: Bruno vê Ana e Carla (sem inativo, portal e outro escritório)', l_arr.get_size = 2);
    confere('nova conversa: busca pelo cargo', json_array_t(pkg_ecloud_chat.usuarios_json('fiscal')).get_size = 1);

    -- edição e mensagem apagada
    como('TESTE_CHAT2_ANA');
    pkg_ecloud_chat.editar(l_m2, 'Mandei o balancete de novembro');
    select count(*) into l_qtd from chat_mensagem where mensagem_id = l_m2 and editada_em is not null;
    confere('autora edita dentro do prazo', l_qtd = 1);
    pkg_ecloud_chat.apagar(l_m3);
    select count(*) into l_qtd from chat_mensagem where mensagem_id = l_m3 and apagada_em is not null and texto is null and qtd_anexos = 0;
    confere('mensagem apagada sem texto', l_qtd = 1);
    select count(*) into l_qtd from chat_anexo where anexo_id = l_anx;
    confere('anexos da mensagem apagada são removidos', l_qtd = 0);
    confere('mensagem apagada não é editada (ORA-20221)',
        espera_erro('begin pkg_ecloud_chat.editar(' || l_m3 || q'[, 'voltei'); end;]', -20221));
    l_arr := json_array_t(pkg_ecloud_chat.mensagens_json(l_dir, 2));
    confere('JSON marca a apagada e omite texto e anexos',
        treat(l_arr.get(0) as json_object_t).get_string('apagada') = 'S'
        and not treat(l_arr.get(0) as json_object_t).has('texto')
        and not treat(l_arr.get(0) as json_object_t).has('anexos'));
    l_arr := json_array_t(pkg_ecloud_chat.mensagens_json(l_dir, p_antes_seq => 3));
    confere('rolar para cima traz as anteriores (SEQ 1 e 2)', l_arr.get_size = 2);
    confere('conversa direta não tem saída (ORA-20221)',
        espera_erro('begin pkg_ecloud_chat.sair_grupo(' || l_dir || '); end;', -20221));

    ----------------------------------------------------------------------------
    -- Grupo
    ----------------------------------------------------------------------------
    confere('grupo sem nome é recusado (ORA-20225)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_chat.criar_grupo('  ', apex_t_number(]' || l_bruno || ')); end;', -20225));
    confere('grupo sem convidados é recusado (ORA-20223)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_chat.criar_grupo('Só eu', apex_t_number()); end;]', -20223));
    confere('grupo com cliente do portal é recusado (ORA-20223)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_chat.criar_grupo('Com cliente', apex_t_number(]' || l_portal || ')); end;', -20223));
    l_grp := pkg_ecloud_chat.criar_grupo('Fechamento', apex_t_number(l_bruno, l_bruno, l_ana));
    select count(*) into l_qtd from chat_participante where conversa_id = l_grp and saiu_em is null;
    confere('grupo sem repetidos (Ana e Bruno)', l_qtd = 2);
    select count(*) into l_qtd from chat_participante where conversa_id = l_grp and usuario_id = l_ana and papel = 'ADMIN';
    confere('criadora é ADMIN', l_qtd = 1);
    select count(*) into l_qtd from chat_mensagem where conversa_id = l_grp and seq = 1 and tipo = 'SISTEMA';
    confere('mensagem de sistema "criou o grupo"', l_qtd = 1);
    pkg_ecloud_chat.renomear_grupo(l_grp, 'Fechamento mensal');
    select count(*) into l_qtd from chat_conversa where conversa_id = l_grp and titulo = 'Fechamento mensal';
    confere('ADMIN renomeia o grupo', l_qtd = 1);
    pkg_ecloud_chat.adicionar_participantes(l_grp, apex_t_number(l_carla));

    como('TESTE_CHAT2_BRUNO');
    confere('membro não renomeia (ORA-20220)',
        espera_erro('begin pkg_ecloud_chat.renomear_grupo(' || l_grp || q'[, 'Meu'); end;]', -20220));

    como('TESTE_CHAT2_CARLA');
    confere('Carla vê o grupo em Grupos', json_array_t(pkg_ecloud_chat.conversas_json('GRUPOS')).get_size = 1);
    confere('Carla não lê a direta de Ana e Bruno (ORA-20220)',
        espera_erro('declare c clob; begin c := pkg_ecloud_chat.mensagens_json(' || l_dir || '); end;', -20220));
    confere('Carla não escreve na direta alheia (ORA-20220)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.enviar(' || l_dir || q'[, 'oi'); end;]', -20220));

    como('TESTE_CHAT2_ANA');
    pkg_ecloud_chat.remover_participante(l_grp, l_carla);
    como('TESTE_CHAT2_CARLA');
    confere('removida deixa de ver o grupo', json_array_t(pkg_ecloud_chat.conversas_json).get_size = 0);
    como('TESTE_CHAT2_ANA');
    pkg_ecloud_chat.adicionar_participantes(l_grp, apex_t_number(l_carla));
    como('TESTE_CHAT2_CARLA');
    confere('incluída de novo volta a ver o grupo', json_array_t(pkg_ecloud_chat.conversas_json).get_size = 1);

    como('TESTE_CHAT2_ANA');
    confere('ADMIN não se remove (ORA-20221)',
        espera_erro('begin pkg_ecloud_chat.remover_participante(' || l_grp || ', ' || l_ana || '); end;', -20221));
    pkg_ecloud_chat.sair_grupo(l_grp);
    confere('depois de sair, o contexto volta a ser o da Ana',
        pkg_ecloud_ctx.usuario_id = l_ana and not nvl(pkg_ecloud_ctx.is_sistema, false));
    select count(*) into l_qtd from chat_conversa where conversa_id = l_grp;
    confere('quem saiu não vê mais o grupo', l_qtd = 0);
    pkg_ecloud_ctx.definir_contexto_sistema(l_esc_a);
    select count(*) into l_qtd from chat_participante where conversa_id = l_grp and usuario_id = l_bruno and papel = 'ADMIN';
    confere('último ADMIN saiu: o membro mais antigo (Bruno) vira ADMIN', l_qtd = 1);
    select count(*) into l_qtd from chat_mensagem where conversa_id = l_grp and tipo = 'SISTEMA';
    confere('mensagens de sistema do grupo (criou, renomeou, adicionou, removeu, adicionou, saiu)', l_qtd = 6);

    ----------------------------------------------------------------------------
    -- Isolamento
    ----------------------------------------------------------------------------
    como('TESTE_CHAT2_BETO');
    confere('outro escritório: lista vazia', json_array_t(pkg_ecloud_chat.conversas_json).get_size = 0);
    confere('outro escritório: selo zero', pkg_ecloud_chat.nao_lidas = 0);
    confere('outro escritório não lê a conversa (ORA-20220)',
        espera_erro('declare c clob; begin c := pkg_ecloud_chat.mensagens_json(' || l_dir || '); end;', -20220));
    confere('outro escritório não escreve (ORA-20220)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.enviar(' || l_dir || q'[, 'oi'); end;]', -20220));

    como('TESTE_CHAT2_PORTAL');
    confere('portal não lê conversa interna (ORA-20220)',
        espera_erro('declare c clob; begin c := pkg_ecloud_chat.mensagens_json(' || l_dir || '); end;', -20220));
    confere('portal não escreve em conversa interna (ORA-20220)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.enviar(' || l_dir || q'[, 'oi'); end;]', -20220));

    pkg_ecloud_ctx.limpar_contexto;
    confere('sem contexto não usa o chat (ORA-20220)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.nao_lidas; end;', -20220));

    ----------------------------------------------------------------------------
    -- Conversa com cliente (tipo CLIENTE, docs/13-chat-interno.md seção 12)
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.definir_contexto_sistema;
    insert into cliente (escritorio_id, cnpj, razao_social, uf, municipio_ibge, regime)
    values (l_esc_a, '11222333000181', 'Cliente Sem Portal', 'RS', 4314902, 'REGULAR')
    returning cliente_id into l_cli_sem;

    -- equipe: lista de clientes para "nova conversa"
    como('TESTE_CHAT2_BRUNO');
    l_arr := json_array_t(pkg_ecloud_chat.clientes_json);
    confere('clientes: lista os 2 clientes ativos', l_arr.get_size = 2);
    l_obj := achar(l_arr, 'clienteId', l_cli_a);
    confere('clientes: cliente A com 1 pessoa no portal e sem conversa ainda',
        l_obj.get_number('pessoas') = 1 and not l_obj.has('conversaId') and l_obj.get_string('nome') = 'Cliente do Chat A');
    confere('clientes: cliente sem portal vem com 0 pessoas',
        achar(l_arr, 'clienteId', l_cli_sem).get_number('pessoas') = 0);
    confere('clientes: busca pelo nome sem acento', json_array_t(pkg_ecloud_chat.clientes_json('CHAT A')).get_size = 1);
    confere('clientes: busca pelo CNPJ com máscara', json_array_t(pkg_ecloud_chat.clientes_json('11.444.777')).get_size = 1);
    confere('cliente sem pessoa no portal não abre conversa (ORA-20223)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.abrir_cliente(' || l_cli_sem || '); end;', -20223));
    confere('cliente inexistente não abre conversa (ORA-20223)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.abrir_cliente(-1); end;', -20223));
    confere('equipe não usa minha_conversa (ORA-20220)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.minha_conversa; end;', -20220));

    -- Bruno abre a conversa do cliente A e escreve
    l_cnv := pkg_ecloud_chat.abrir_cliente(l_cli_a);
    confere('abrir o cliente de novo devolve a mesma conversa', pkg_ecloud_chat.abrir_cliente(l_cli_a) = l_cnv);
    select count(*) into l_qtd from chat_participante
     where conversa_id = l_cnv
       and ((usuario_id = l_bruno and lado = 'EQUIPE') or (usuario_id = l_portal and lado = 'CLIENTE'));
    confere('conversa do cliente com Bruno (EQUIPE) e a pessoa do portal (CLIENTE)', l_qtd = 2);
    confere('clientes: cliente A agora com a conversa',
        achar(json_array_t(pkg_ecloud_chat.clientes_json), 'clienteId', l_cli_a).get_number('conversaId') = l_cnv);
    l_cm1 := pkg_ecloud_chat.enviar(l_cnv, 'Olá! Precisamos da nota de novembro.');

    -- portal: selo e sincronização sem lista de conversas
    como('TESTE_CHAT2_PORTAL');
    l_obj := json_object_t(pkg_ecloud_chat.sincronizar(p_conversa_id => null));
    confere('portal: rodada sem conversa funciona, selo com 1', l_obj.get_number('naoLidas') = 1);
    confere('portal: nunca recebe a lista de conversas', not l_obj.has('conversas'));

    como('TESTE_CHAT2_BRUNO');
    l_obj := json_object_t(pkg_ecloud_chat.sincronizar(l_cnv, 1));
    confere('Bruno: entregue ao cliente (dois checks cinza)',
        l_obj.get_object('leitura').get_number('entregueAte') = 1 and l_obj.get_object('leitura').get_number('lidaAte') = 0);
    l_arr := l_obj.get_array('participantes');
    confere('Bruno: participante é a pessoa do cliente (lado e cargo)',
        l_arr.get_size = 1
        and treat(l_arr.get(0) as json_object_t).get_string('lado') = 'CLIENTE'
        and treat(l_arr.get(0) as json_object_t).get_string('cargo') = 'Cliente');

    como('TESTE_CHAT2_PORTAL');
    confere('portal: minha_conversa devolve a conversa do cliente', pkg_ecloud_chat.minha_conversa = l_cnv);
    l_obj := json_object_t(pkg_ecloud_chat.sincronizar(l_cnv, 0, 'S'));
    l_arr := l_obj.get_array('mensagens');
    confere('portal: lê a mensagem com o nome de quem escreveu (AUTOR_NOME)',
        l_arr.get_size = 1
        and treat(l_arr.get(0) as json_object_t).get_string('autor') = 'Bruno Lima'
        and treat(l_arr.get(0) as json_object_t).get_string('lado') = 'EQUIPE'
        and treat(l_arr.get(0) as json_object_t).get_string('meu') = 'N');
    confere('portal: título é o nome do escritório', l_obj.get_string('titulo') = 'Escritório Chat A');
    confere('portal: sem lista de participantes da equipe', l_obj.get_array('participantes').get_size = 0);
    confere('portal: conversa aberta zera o selo', l_obj.get_number('naoLidas') = 0);
    confere('portal: lida pela equipe até 1 (quem escreveu já leu)', l_obj.get_object('leitura').get_number('lidaAte') = 1);
    l_anx := pkg_ecloud_chat.receber_anexo(l_cnv, 'nota novembro.pdf', 'application/pdf', arquivo('%PDF-1.4 nota'));
    l_cm2 := pkg_ecloud_chat.enviar(l_cnv, 'Segue a nota', apex_t_number(l_anx));
    pkg_ecloud_chat.editar(l_cm2, 'Segue a nota de novembro');
    select count(*) into l_qtd from chat_mensagem where mensagem_id = l_cm2 and editada_em is not null and qtd_anexos = 1;
    confere('portal: envia com anexo e edita a própria mensagem', l_qtd = 1);
    confere('portal: não edita mensagem da equipe (ORA-20220)',
        espera_erro('begin pkg_ecloud_chat.editar(' || l_cm1 || q'[, 'alterado'); end;]', -20220));
    pkg_ecloud_chat.definir_preferencias(l_cnv, p_silenciada => 'S');
    pkg_ecloud_chat.definir_preferencias(l_cnv, p_silenciada => 'N');
    confere('portal: não lista conversas da equipe (ORA-20220)',
        espera_erro('declare c clob; begin c := pkg_ecloud_chat.conversas_json; end;', -20220));
    confere('portal: não lista a equipe (ORA-20220)',
        espera_erro('declare c clob; begin c := pkg_ecloud_chat.usuarios_json; end;', -20220));
    confere('portal: não lista clientes (ORA-20220)',
        espera_erro('declare c clob; begin c := pkg_ecloud_chat.clientes_json; end;', -20220));
    confere('portal: não abre direta (ORA-20220)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.abrir_direta(' || l_bruno || '); end;', -20220));
    confere('portal: não cria grupo (ORA-20220)',
        espera_erro(q'[declare n number; begin n := pkg_ecloud_chat.criar_grupo('G', apex_t_number(]' || l_bruno || ')); end;', -20220));
    confere('portal: não usa abrir_cliente (ORA-20220)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.abrir_cliente(' || l_cli_a || '); end;', -20220));
    confere('portal: não exclui a conversa (ORA-20220)',
        espera_erro('begin pkg_ecloud_chat.excluir_conversa(' || l_cnv || '); end;', -20220));

    -- caixa comum: Carla vê a conversa sem participar, com a não lida
    como('TESTE_CHAT2_CARLA');
    l_arr := json_array_t(pkg_ecloud_chat.conversas_json('CLIENTES'));
    l_obj := achar(l_arr, 'id', l_cnv);
    confere('Carla vê a conversa do cliente em Clientes', l_arr.get_size = 1);
    confere('lista: título é a razão social do cliente, tipo CLIENTE',
        l_obj.get_string('titulo') = 'Cliente do Chat A' and l_obj.get_string('tipo') = 'CLIENTE'
        and l_obj.get_string('cargo') = 'Cliente' and l_obj.get_number('clienteId') = l_cli_a);
    confere('lista: 1 não lida para a equipe (a do cliente)', l_obj.get_number('naoLidas') = 1);
    confere('lista: cliente online (deu sinal agora)', l_obj.get_string('online') = 'S');
    confere('lista: última mensagem com o primeiro nome do cliente',
        l_obj.get_object('ultima').get_string('autor') = 'Pessoa');
    select count(*) into l_qtd from chat_participante where conversa_id = l_cnv and usuario_id = l_carla;
    confere('Carla ainda não é participante', l_qtd = 0);

    como('TESTE_CHAT2_BRUNO');
    confere('filtro Clientes do Bruno: 1', json_array_t(pkg_ecloud_chat.conversas_json('CLIENTES')).get_size = 1);
    confere('filtro Grupos não traz a do cliente',
        achar(json_array_t(pkg_ecloud_chat.conversas_json('GRUPOS')), 'id', l_cnv).get_size = 0);
    l_obj := json_object_t(pkg_ecloud_chat.sincronizar(l_cnv, 1, 'S'));
    l_arr := l_obj.get_array('mensagens');
    confere('Bruno: recebe a mensagem do cliente com anexo',
        l_arr.get_size = 1
        and treat(l_arr.get(0) as json_object_t).get_string('lado') = 'CLIENTE'
        and treat(l_arr.get(0) as json_object_t).get_string('autor') = 'Pessoa do Cliente'
        and treat(l_arr.get(0) as json_object_t).get_array('anexos').get_size = 1);
    confere('Bruno: lida pelo cliente até 1 (dois checks azuis)', l_obj.get_object('leitura').get_number('lidaAte') >= 1);

    como('TESTE_CHAT2_CARLA');
    confere('caixa comum: Bruno leu, a não lida some para Carla',
        achar(json_array_t(pkg_ecloud_chat.conversas_json('CLIENTES')), 'id', l_cnv).get_number('naoLidas') = 0);
    l_obj := json_object_t(pkg_ecloud_chat.sincronizar(l_cnv, 0, 'S'));
    select count(*) into l_qtd from chat_participante where conversa_id = l_cnv and usuario_id = l_carla and lado = 'EQUIPE';
    confere('Carla abre a conversa e entra como participante', l_qtd = 1);
    l_n := pkg_ecloud_chat.enviar(l_cnv, 'Recebemos, obrigada!');

    como('TESTE_CHAT2_PORTAL');
    confere('portal: 1 não lida (resposta da Carla)', pkg_ecloud_chat.nao_lidas = 1);
    l_obj := json_object_t(pkg_ecloud_chat.sincronizar(l_cnv, 2, 'S'));
    confere('portal: recebe a resposta da Carla',
        treat(l_obj.get_array('mensagens').get(0) as json_object_t).get_string('autor') = 'Carla Dias');
    confere('portal: mensagem dele lida pela equipe (até 3)', l_obj.get_object('leitura').get_number('lidaAte') = 3);

    como('TESTE_CHAT2_BETO');
    confere('outro escritório não abre o cliente de A (ORA-20223)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.abrir_cliente(' || l_cli_a || '); end;', -20223));
    confere('outro escritório não lê a conversa do cliente (ORA-20220)',
        espera_erro('declare c clob; begin c := pkg_ecloud_chat.mensagens_json(' || l_cnv || '); end;', -20220));
    confere('outro escritório não vê clientes de A', json_array_t(pkg_ecloud_chat.clientes_json).get_size = 0);

    ----------------------------------------------------------------------------
    -- Excluir conversa para todos
    ----------------------------------------------------------------------------
    como('TESTE_CHAT2_BRUNO');
    confere('contador não exclui a conversa do cliente (ORA-20220)',
        espera_erro('begin pkg_ecloud_chat.excluir_conversa(' || l_cnv || '); end;', -20220));
    l_dir3 := pkg_ecloud_chat.abrir_direta(l_carla);
    l_n    := pkg_ecloud_chat.enviar(l_dir3, 'Oi Carla');

    como('TESTE_CHAT2_CARLA');
    confere('membro não exclui o grupo (ORA-20220)',
        espera_erro('begin pkg_ecloud_chat.excluir_conversa(' || l_grp || '); end;', -20220));
    confere('quem não participa não exclui a direta alheia (ORA-20220)',
        espera_erro('begin pkg_ecloud_chat.excluir_conversa(' || l_dir || '); end;', -20220));
    pkg_ecloud_chat.excluir_conversa(l_dir3);
    confere('depois de excluir, o contexto volta a ser o da Carla',
        pkg_ecloud_ctx.usuario_id = l_carla and not nvl(pkg_ecloud_ctx.is_sistema, false));

    como('TESTE_CHAT2_BRUNO');
    pkg_ecloud_chat.excluir_conversa(l_grp);   -- Bruno virou ADMIN quando a Ana saiu

    como('TESTE_CHAT2_ANA');
    pkg_ecloud_chat.excluir_conversa(l_cnv);   -- administradora do escritório

    pkg_ecloud_ctx.definir_contexto_sistema(l_esc_a);
    select count(*) into l_qtd from chat_conversa where conversa_id in (l_dir3, l_grp, l_cnv);
    confere('direta, grupo e conversa do cliente excluídos', l_qtd = 0);
    select count(*) into l_qtd from chat_mensagem where conversa_id in (l_dir3, l_grp, l_cnv);
    confere('mensagens das conversas excluídas somem', l_qtd = 0);
    select count(*) into l_qtd from chat_participante where conversa_id in (l_dir3, l_grp, l_cnv);
    confere('participantes das conversas excluídas somem', l_qtd = 0);
    select count(*) into l_qtd from chat_anexo where conversa_id = l_cnv;
    confere('anexos da conversa do cliente somem', l_qtd = 0);
    select count(*) into l_qtd from chat_conversa where conversa_id = l_dir;
    confere('a outra direta continua lá', l_qtd = 1);

    -- portal: sem conversa, minha_conversa cria uma nova
    como('TESTE_CHAT2_PORTAL');
    l_cnv2 := pkg_ecloud_chat.minha_conversa;
    select count(*) into l_qtd from chat_conversa where conversa_id = l_cnv2 and tipo = 'CLIENTE' and cliente_id = l_cli_a;
    confere('portal cria a conversa do cliente', l_cnv2 <> l_cnv and l_qtd = 1);
    select count(*) into l_qtd from chat_participante where conversa_id = l_cnv2 and usuario_id = l_portal and lado = 'CLIENTE';
    confere('portal entra como participante da conversa nova', l_qtd = 1);
    confere('portal chama minha_conversa de novo e recebe a mesma', pkg_ecloud_chat.minha_conversa = l_cnv2);

    ----------------------------------------------------------------------------
    -- Limpeza de anexos pendentes (job)
    ----------------------------------------------------------------------------
    como('TESTE_CHAT2_ANA');
    l_anx2 := pkg_ecloud_chat.receber_anexo(l_dir, 'esquecido.txt', 'text/plain', arquivo('rascunho'));
    confere('usuário não roda a limpeza (ORA-20220)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.expurgar(' || l_esc_a || ', false); end;', -20220));
    pkg_ecloud_ctx.definir_contexto_sistema(l_esc_a);
    update chat_anexo set criado_em = systimestamp - interval '2' day where anexo_id = l_anx2;
    l_n := pkg_ecloud_chat.expurgar(l_esc_a, false);
    select count(*) into l_qtd from chat_anexo where anexo_id = l_anx2;
    confere('limpeza apaga o pendente com mais de 24 h', l_n = 1 and l_qtd = 0);
    select count(*) into l_qtd from chat_mensagem where conversa_id = l_dir;
    confere('limpeza não toca nas mensagens', l_qtd = 4);

    ----------------------------------------------------------------------------
    -- Fim
    ----------------------------------------------------------------------------
    pkg_ecloud_ctx.limpar_contexto;
    rollback to inicio_chat;
    if l_falhas = 0 then
        dbms_output.put_line('fase2_chat: SUCESSO');
    else
        raise_application_error(-20999, 'fase2_chat: ' || l_falhas || ' falha(s)');
    end if;
exception
    when others then
        pkg_ecloud_ctx.limpar_contexto;
        rollback to inicio_chat;
        raise;
end;
/
