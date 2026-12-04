--------------------------------------------------------------------------------
-- testes/fase2_chat.sql
-- Testes do chat interno (PKG_ECLOUD_CHAT, sem HTTP): conversa direta,
-- envio com texto, emoji e anexo, reenvio idempotente, entrega e leitura
-- (checks), polling (SINCRONIZAR), lista com filtros e busca, edição,
-- mensagem apagada, grupos (criar, renomear, incluir, remover, sair com
-- passagem do papel de ADMIN), preferências, limpeza de anexos pendentes e
-- isolamento (outro escritório e portal do cliente).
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
    confere('portal do cliente não usa o chat (ORA-20220)',
        espera_erro('declare c clob; begin c := pkg_ecloud_chat.sincronizar; end;', -20220));

    pkg_ecloud_ctx.limpar_contexto;
    confere('sem contexto não usa o chat (ORA-20220)',
        espera_erro('declare n number; begin n := pkg_ecloud_chat.nao_lidas; end;', -20220));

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
