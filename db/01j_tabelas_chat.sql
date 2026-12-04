--------------------------------------------------------------------------------
-- 01j_tabelas_chat.sql
-- Chat do escritório: conversas internas da equipe (diretas e grupos) e,
-- desde 04/12/2026, a conversa de cada cliente com o escritório (tipo
-- CLIENTE); confirmação de entrega e leitura, anexos em BLOB e presença.
-- Chamado por 01_tabelas.sql (depois do 01i). Proposta e regras em
-- docs/13-chat-interno.md (conversa com cliente: seção 12).
--
-- Quem usa:
--   * DIRETA e GRUPO: só a equipe (ADMINISTRADOR, CONTADOR, ASSISTENTE) e só
--     quem participa (MEMBROS). O portal não enxerga nem entra (trigger).
--   * CLIENTE: uma conversa por cliente. Entram as pessoas do portal desse
--     cliente (perfil CLIENTE com o mesmo CLIENTE_ID) e a equipe; toda a
--     equipe do escritório vê e responde (caixa comum, decisão do Daniel em
--     04/12/2026). O link mágico não entra (não identifica a pessoa).
--
-- Conteúdo:
--   1. USUARIO            CARGO (texto livre exibido na lista do chat).
--   2. CHAT_CONVERSA      conversa DIRETA (duas pessoas), GRUPO ou CLIENTE
--                         (uma por cliente, CLIENTE_ID único). MEMBROS
--                         guarda ':id:id:' dos participantes ativos e é o que
--                         a política VPD consulta (sem ciclo de políticas).
--   3. CHAT_PARTICIPANTE  quem está em cada conversa e até onde recebeu e leu
--                         (marcas por número sequencial da conversa).
--   4. CHAT_MENSAGEM      mensagens, numeradas por conversa (SEQ) pelo
--                         trigger, que trava a conversa durante a inclusão.
--   5. CHAT_ANEXO         arquivos em BLOB (até 10 MiB cada, 5 por mensagem).
--                         Sobe antes da mensagem (pendente) e é vinculado no
--                         envio; pendente esquecido é apagado pelo job.
--   6. CHAT_PRESENCA      último sinal de cada usuário (online = menos de
--                         60 s). Fora de USUARIO para não disparar os
--                         triggers dela a cada poucos segundos.
--   7. Triggers           numeração, MEMBROS, marcas que não regridem e
--                         travas (só o autor edita, histórico não se apaga).
--
-- Checks na tela (docs/13-chat-interno.md):
--   um cinza     mensagem gravada
--   dois cinza   entregue: SEQ <= ULTIMA_ENTREGUE_SEQ de todos os outros
--   dois azuis   lida:     SEQ <= ULTIMA_LIDA_SEQ de todos os outros
--
-- VPD (02_vpd.sql, PKG_RTC_VPD.FN_CHAT): a equipe vê as conversas em que
-- está em MEMBROS e todas as do tipo CLIENTE do escritório; o portal vê só a
-- conversa CLIENTE do próprio cliente; CHAT_PARTICIPANTE, CHAT_MENSAGEM e
-- CHAT_ANEXO só das conversas visíveis. Nem o administrador do escritório lê
-- conversa interna alheia. Jobs com contexto de sistema veem o escritório
-- inteiro. CHAT_PRESENCA: a equipe vê o escritório; o portal, só a própria.
--
-- Idempotente: só ignora erros de "já existe".
-- Compatível com 19c e 23ai (sem IF NOT EXISTS, sem BOOLEAN em tabela).
--------------------------------------------------------------------------------
set define off
set serveroutput on

declare
    -- Executa um DDL ignorando apenas os erros de "objeto já existe".
    procedure ddl(p_sql in varchar2) is
        e_ja_existe      exception; pragma exception_init(e_ja_existe,      -955);
        e_coluna_existe  exception; pragma exception_init(e_coluna_existe,  -1430);
        e_pk_existe      exception; pragma exception_init(e_pk_existe,      -2260);
        e_uk_existe      exception; pragma exception_init(e_uk_existe,      -2261);
        e_cons_nome      exception; pragma exception_init(e_cons_nome,      -2264);
        e_fk_existe      exception; pragma exception_init(e_fk_existe,      -2275);
        e_idx_existe     exception; pragma exception_init(e_idx_existe,     -1408);
    begin
        execute immediate p_sql;
    exception
        when e_ja_existe or e_coluna_existe or e_pk_existe or e_uk_existe
          or e_cons_nome or e_fk_existe or e_idx_existe then
            null;
    end ddl;

    -- USUARIO, CLIENTE (FK da conversa do cliente) e as tabelas do chat têm
    -- VPD e o Oracle avalia a política durante o DDL que valida linhas
    -- (ORA-28133). Como no 01g e no 01i, as
    -- políticas ficam desligadas só durante a migração; 02_vpd.sql as recria.
    procedure politicas(p_ligar in boolean) is
    begin
        for r in (select object_name, policy_name
                    from user_policies
                   where object_name in ('USUARIO', 'CLIENTE', 'CHAT_CONVERSA', 'CHAT_PARTICIPANTE',
                                         'CHAT_MENSAGEM', 'CHAT_ANEXO', 'CHAT_PRESENCA'))
        loop
            dbms_rls.enable_policy(
                object_schema => sys_context('USERENV', 'CURRENT_SCHEMA'),
                object_name   => r.object_name,
                policy_name   => r.policy_name,
                enable        => p_ligar);
        end loop;
    end politicas;
begin
    politicas(false);

    ----------------------------------------------------------------------------
    -- 1. USUARIO: cargo exibido no chat ("Contador sênior", "Fiscal").
    --    Opcional; a tela mostra o perfil quando estiver vazio.
    ----------------------------------------------------------------------------
    ddl('alter table usuario add (cargo varchar2(80 char))');

    ----------------------------------------------------------------------------
    -- 2. CHAT_CONVERSA
    --    TIPO           DIRETA (duas pessoas, sem título) ou GRUPO (título
    --                   obrigatório, até C_MAX_MEMBROS pessoas).
    --    CHAVE_DIRETA   '<menor USUARIO_ID>:<maior USUARIO_ID>' da conversa
    --                   direta; única, para não abrir duas conversas com a
    --                   mesma pessoa. Nula no grupo.
    --    MEMBROS        ':12:34:' = USUARIO_ID dos participantes ativos (sem
    --                   SAIU_EM), em ordem. Mantido pelo trigger de
    --                   CHAT_PARTICIPANTE; na inclusão o trigger da conversa
    --                   põe o próprio criador. A política VPD da conversa usa
    --                   esta coluna (as outras tabelas consultam a conversa),
    --                   o que evita uma política que lê a própria tabela.
    --    ULTIMA_SEQ     último número de mensagem; o trigger de
    --                   CHAT_MENSAGEM incrementa com a linha travada.
    --    ULTIMA_MENSAGEM_EM  ordena a lista de conversas.
    ----------------------------------------------------------------------------
    ddl(q'[
        create table chat_conversa (
            conversa_id          number generated by default on null as identity,
            escritorio_id        number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            tipo                 varchar2(10 char)   not null,
            titulo               varchar2(80 char),
            chave_direta         varchar2(40 char),
            membros              varchar2(4000 byte) default on null ':' not null,
            ultima_seq           number              default on null 0 not null,
            ultima_mensagem_em   timestamp with local time zone,
            cliente_id           number,
            criado_por_usuario_id number,
            criado_em            timestamp with local time zone default on null systimestamp not null,
            criado_por           varchar2(255 char)  default on null coalesce(sys_context('APEX$SESSION','APP_USER'), user) not null,
            atualizado_em        timestamp with local time zone,
            atualizado_por       varchar2(255 char),
            constraint chat_conversa_pk primary key (conversa_id),
            constraint chat_conversa_id_esc_uk unique (conversa_id, escritorio_id),
            constraint chat_conversa_chave_uk unique (chave_direta),
            constraint chat_conversa_cliente_uk unique (cliente_id),
            constraint chat_conversa_tipo_ck check (tipo in ('DIRETA','GRUPO','CLIENTE')),
            constraint chat_conversa_titulo_ck check (
                (tipo = 'DIRETA' and titulo is null and chave_direta is not null and cliente_id is null)
                or (tipo = 'GRUPO' and titulo is not null and chave_direta is null and cliente_id is null)
                or (tipo = 'CLIENTE' and titulo is null and chave_direta is null and cliente_id is not null)),
            constraint chat_conversa_cliente_fk foreign key (cliente_id, escritorio_id) references cliente (cliente_id, escritorio_id),
            constraint chat_conversa_chave_ck check (chave_direta is null or regexp_like(chave_direta, '^[0-9]+:[0-9]+$')),
            constraint chat_conversa_membros_ck check (regexp_like(membros, '^:([0-9]+:)*$')),
            constraint chat_conversa_seq_ck check (ultima_seq >= 0),
            constraint chat_conversa_esc_fk foreign key (escritorio_id) references escritorio (escritorio_id),
            constraint chat_conversa_criador_fk foreign key (criado_por_usuario_id) references usuario (usuario_id)
        )]');
    -- MEMBROS em BYTE (só dígitos e ':'): com MAX_STRING_SIZE = EXTENDED (padrão
    -- do ADB), VARCHAR2(4000 CHAR) em AL32UTF8 vira 16000 bytes, guardado como
    -- LOB, e o INSERT ... RETURNING com o trigger dava ORA-22275 (03/12/2026).
    -- Instalação anterior com CHAR: troca a coluna (a constraint cai junto e é
    -- recriada abaixo; o trigger composto recalcula o conteúdo).
    for r in (select 1
                from user_tab_columns
               where table_name = 'CHAT_CONVERSA'
                 and column_name = 'MEMBROS'
                 and (char_used = 'C' or data_length > 4000))
    loop
        execute immediate 'alter table chat_conversa drop column membros cascade constraints';
        execute immediate q'[alter table chat_conversa add (membros varchar2(4000 byte) default on null ':' not null)]';
    end loop;
    ddl(q'[alter table chat_conversa add constraint chat_conversa_membros_ck check (regexp_like(membros, '^:([0-9]+:)*$'))]');
    -- Conversa com cliente (04/12/2026): CLIENTE_ID, tipo CLIENTE e as regras
    -- de título/chave por tipo. Em instalação anterior as duas constraints
    -- de tipo são trocadas (drop + add; numa instalação nova já nascem assim).
    ddl('alter table chat_conversa add (cliente_id number)');
    for r in (select constraint_name
                from user_constraints
               where table_name = 'CHAT_CONVERSA'
                 and constraint_name in ('CHAT_CONVERSA_TIPO_CK', 'CHAT_CONVERSA_TITULO_CK')
                 and search_condition_vc not like '%CLIENTE%')
    loop
        execute immediate 'alter table chat_conversa drop constraint ' || r.constraint_name;
    end loop;
    ddl(q'[alter table chat_conversa add constraint chat_conversa_tipo_ck check (tipo in ('DIRETA','GRUPO','CLIENTE'))]');
    ddl(q'[alter table chat_conversa add constraint chat_conversa_titulo_ck check (
               (tipo = 'DIRETA' and titulo is null and chave_direta is not null and cliente_id is null)
               or (tipo = 'GRUPO' and titulo is not null and chave_direta is null and cliente_id is null)
               or (tipo = 'CLIENTE' and titulo is null and chave_direta is null and cliente_id is not null))]');
    ddl('alter table chat_conversa add constraint chat_conversa_cliente_uk unique (cliente_id)');
    ddl('alter table chat_conversa add constraint chat_conversa_cliente_fk foreign key (cliente_id, escritorio_id) references cliente (cliente_id, escritorio_id)');
    ddl('create index chat_conversa_esc_ix on chat_conversa (escritorio_id, ultima_mensagem_em)');
    ddl('create index chat_conversa_criador_ix on chat_conversa (criado_por_usuario_id)');
    ddl(q'[comment on table chat_conversa is 'Conversa do chat (direta, grupo ou do cliente com o escritório). MEMBROS é mantido pelo trigger de CHAT_PARTICIPANTE e usado pelo VPD (docs/13-chat-interno.md).']');
    ddl(q'[comment on column chat_conversa.cliente_id is 'Cliente da conversa do tipo CLIENTE (uma por cliente); nulo nas internas.']');

    ----------------------------------------------------------------------------
    -- 3. CHAT_PARTICIPANTE
    --    PAPEL               ADMIN (criou o grupo ou foi promovido: renomeia,
    --                        inclui e remove) ou MEMBRO. Na direta os dois
    --                        são MEMBRO.
    --    SAIU_EM             preenchido quando sai ou é removido do grupo; a
    --                        pessoa deixa de ver a conversa (MEMBROS).
    --    ULTIMA_ENTREGUE_SEQ até onde o navegador da pessoa já recebeu.
    --    ULTIMA_LIDA_SEQ     até onde a pessoa leu (conversa aberta e aba
    --                        visível). Nunca maior que a entregue; nenhuma
    --                        das duas regride (trigger).
    --    FIXADA, SILENCIADA  preferências da pessoa na lista.
    --    LADO                EQUIPE ou CLIENTE (pessoa do portal), pelo
    --                        trigger; os checks da conversa CLIENTE são por
    --                        lado.
    --    Sem ON DELETE CASCADE da conversa: o trigger que recalcula MEMBROS
    --    atualizaria a conversa no meio da exclusão dela (ORA-04091). O
    --    expurgo apaga os participantes antes da conversa.
    ----------------------------------------------------------------------------
    ddl(q'[
        create table chat_participante (
            conversa_id          number              not null,
            usuario_id           number              not null,
            escritorio_id        number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            papel                varchar2(10 char)   default on null 'MEMBRO' not null,
            entrou_em            timestamp with local time zone default on null systimestamp not null,
            saiu_em              timestamp with local time zone,
            ultima_entregue_seq  number              default on null 0 not null,
            ultima_lida_seq      number              default on null 0 not null,
            entregue_em          timestamp with local time zone,
            lida_em              timestamp with local time zone,
            fixada               varchar2(1 char)    default on null 'N' not null,
            silenciada           varchar2(1 char)    default on null 'N' not null,
            lado                 varchar2(10 char)   default on null 'EQUIPE' not null,
            constraint chat_participante_pk primary key (conversa_id, usuario_id),
            constraint chat_participante_papel_ck check (papel in ('ADMIN','MEMBRO')),
            constraint chat_participante_seq_ck check (ultima_lida_seq >= 0 and ultima_lida_seq <= ultima_entregue_seq),
            constraint chat_participante_fix_ck check (fixada in ('S','N')),
            constraint chat_participante_sil_ck check (silenciada in ('S','N')),
            constraint chat_participante_lado_ck check (lado in ('EQUIPE','CLIENTE')),
            constraint chat_participante_conv_fk foreign key (conversa_id, escritorio_id) references chat_conversa (conversa_id, escritorio_id),
            constraint chat_participante_usu_fk foreign key (usuario_id, escritorio_id) references usuario (usuario_id, escritorio_id)
        )]');
    -- LADO (04/12/2026): EQUIPE ou CLIENTE (pessoa do portal), gravado pelo
    -- trigger a partir do perfil. Os checks da conversa CLIENTE são por lado
    -- e o portal não lê USUARIO da equipe (VPD), então o lado fica na linha.
    -- Instalação anterior: as linhas de quem tem perfil CLIENTE viram CLIENTE
    -- (trigger desligado só aqui; ele recusa mudar o lado).
    ddl(q'[alter table chat_participante add (lado varchar2(10 char) default on null 'EQUIPE' not null)]');
    ddl(q'[alter table chat_participante add constraint chat_participante_lado_ck check (lado in ('EQUIPE','CLIENTE'))]');
    declare
        e_sem_trigger exception; pragma exception_init(e_sem_trigger, -4080);
    begin
        begin
            execute immediate 'alter trigger chat_participante_biud disable';
        exception
            when e_sem_trigger then null;
        end;
        execute immediate q'[
            update chat_participante p
               set lado = 'CLIENTE'
             where lado <> 'CLIENTE'
               and exists (select 1 from usuario u where u.usuario_id = p.usuario_id and u.perfil = 'CLIENTE')]';
        begin
            execute immediate 'alter trigger chat_participante_biud enable';
        exception
            when e_sem_trigger then null;
        end;
    end;
    ddl('create index chat_participante_usu_ix on chat_participante (usuario_id, escritorio_id, saiu_em)');
    ddl(q'[comment on table chat_participante is 'Participante de uma conversa do chat e as marcas de entrega e leitura (números de CHAT_MENSAGEM.SEQ).']');

    ----------------------------------------------------------------------------
    -- 4. CHAT_MENSAGEM
    --    SEQ           1, 2, 3... por conversa, dado pelo trigger (não use o
    --                  MENSAGEM_ID para ordenar: identidade no RAC/ADB não
    --                  garante ordem entre instâncias).
    --    TIPO          TEXTO (da pessoa, com ou sem anexos) ou SISTEMA ("Ana
    --                  entrou no grupo"), gravada pelo pacote.
    --    TEXTO         até 4000 caracteres (CLOB porque emoji ocupa 4 bytes
    --                  em AL32UTF8 e VARCHAR2 padrão para em 4000 bytes).
    --    QTD_ANEXOS    mantido pelo pacote no envio (lista sem JOIN).
    --    REF_CLIENTE   identificador gerado pelo navegador (UUID) para que o
    --                  reenvio depois de falha de rede não duplique a mensagem.
    --    APAGADA_EM    "mensagem apagada": o texto some e os anexos são
    --                  removidos; a linha fica para não furar a sequência.
    --    AUTOR_NOME    nome de quem escreveu, gravado pelo trigger na
    --                  inclusão: o portal não lê USUARIO da equipe (VPD) e
    --                  precisa mostrar quem respondeu.
    ----------------------------------------------------------------------------
    ddl(q'[
        create table chat_mensagem (
            mensagem_id          number generated by default on null as identity,
            escritorio_id        number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            conversa_id          number              not null,
            seq                  number              not null,
            autor_usuario_id     number,
            autor_nome           varchar2(150 char),
            tipo                 varchar2(10 char)   default on null 'TEXTO' not null,
            texto                clob,
            qtd_anexos           number(2)           default on null 0 not null,
            ref_cliente          varchar2(36 char),
            editada_em           timestamp with local time zone,
            apagada_em           timestamp with local time zone,
            criado_em            timestamp with local time zone default on null systimestamp not null,
            constraint chat_mensagem_pk primary key (mensagem_id),
            constraint chat_mensagem_seq_uk unique (conversa_id, seq),
            constraint chat_mensagem_conv_uk unique (mensagem_id, conversa_id),
            constraint chat_mensagem_tipo_ck check (tipo in ('TEXTO','SISTEMA')),
            constraint chat_mensagem_autor_ck check (tipo = 'SISTEMA' or autor_usuario_id is not null),
            constraint chat_mensagem_texto_ck check (texto is null or length(texto) <= 4000),
            constraint chat_mensagem_vazia_ck check (apagada_em is not null or texto is not null or qtd_anexos > 0),
            constraint chat_mensagem_anexos_ck check (qtd_anexos between 0 and 5),
            constraint chat_mensagem_ref_ck check (ref_cliente is null or regexp_like(ref_cliente, '^[0-9A-Za-z-]{8,36}$')),
            constraint chat_mensagem_conv_fk foreign key (conversa_id, escritorio_id) references chat_conversa (conversa_id, escritorio_id) on delete cascade,
            constraint chat_mensagem_autor_fk foreign key (autor_usuario_id, escritorio_id) references usuario (usuario_id, escritorio_id)
        )]');
    ddl('alter table chat_mensagem add (autor_nome varchar2(150 char))');
    -- mensagens de antes da coluna: nome atual do autor (trigger de alteração
    -- desligado só aqui; ele recusa mudança feita por quem não é o autor)
    declare
        e_sem_trigger exception; pragma exception_init(e_sem_trigger, -4080);
    begin
        begin
            execute immediate 'alter trigger chat_mensagem_bud disable';
        exception
            when e_sem_trigger then null;
        end;
        execute immediate q'[
            update chat_mensagem m
               set autor_nome = (select u.nome from usuario u where u.usuario_id = m.autor_usuario_id)
             where autor_nome is null
               and autor_usuario_id is not null]';
        begin
            execute immediate 'alter trigger chat_mensagem_bud enable';
        exception
            when e_sem_trigger then null;
        end;
    end;
    ddl('create index chat_mensagem_autor_ix on chat_mensagem (autor_usuario_id, escritorio_id)');
    ddl('create index chat_mensagem_esc_ix on chat_mensagem (escritorio_id, criado_em)');
    -- reenvio com o mesmo REF_CLIENTE do mesmo autor: ORA-00001 (o pacote
    -- devolve a mensagem que já existe)
    ddl(q'[create unique index chat_mensagem_ref_uk on chat_mensagem (
               case when ref_cliente is not null then autor_usuario_id end,
               case when ref_cliente is not null then ref_cliente end)]');
    ddl(q'[comment on table chat_mensagem is 'Mensagem do chat interno. SEQ por conversa (trigger); checks de entrega/leitura comparam SEQ com as marcas de CHAT_PARTICIPANTE.']');

    ----------------------------------------------------------------------------
    -- 5. CHAT_ANEXO
    --    Sobe pelo AJAX da página antes do envio, com MENSAGEM_ID nulo
    --    (pendente). PKG_ECLOUD_CHAT.ENVIAR vincula até 5 à mensagem. O job
    --    apaga pendentes com mais de C_PENDENTE_HORAS.
    --    TAMANHO       calculado pelo trigger (DBMS_LOB.GETLENGTH); 1 byte a
    --                  10 MiB (10485760).
    --    MIME_TYPE     o pacote confere extensão e tipo contra a lista
    --                  permitida (PKG_ECLOUD_CHAT.C_EXTENSOES).
    --    SHA256        hex maiúsculo, para conferência e deduplicação futura.
    --    Download só por PKG_ECLOUD_CHAT.BAIXAR_ANEXO (passa pelo VPD).
    ----------------------------------------------------------------------------
    ddl(q'[
        create table chat_anexo (
            anexo_id             number generated by default on null as identity,
            escritorio_id        number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            conversa_id          number              not null,
            mensagem_id          number,
            autor_usuario_id     number              not null,
            nome_arquivo         varchar2(255 char)  not null,
            mime_type            varchar2(255 char)  not null,
            tamanho              number              not null,
            sha256               varchar2(64 char),
            conteudo             blob                not null,
            criado_em            timestamp with local time zone default on null systimestamp not null,
            constraint chat_anexo_pk primary key (anexo_id),
            constraint chat_anexo_tam_ck check (tamanho between 1 and 10485760),
            constraint chat_anexo_mime_ck check (regexp_like(mime_type, '^[a-z]+/[a-z0-9.+-]+$')),
            constraint chat_anexo_sha_ck check (sha256 is null or regexp_like(sha256, '^[0-9A-F]{64}$')),
            constraint chat_anexo_conv_fk foreign key (conversa_id, escritorio_id) references chat_conversa (conversa_id, escritorio_id) on delete cascade,
            constraint chat_anexo_msg_fk foreign key (mensagem_id, conversa_id) references chat_mensagem (mensagem_id, conversa_id) on delete cascade,
            constraint chat_anexo_autor_fk foreign key (autor_usuario_id, escritorio_id) references usuario (usuario_id, escritorio_id)
        ) lob (conteudo) store as securefile]');
    ddl('create index chat_anexo_msg_ix on chat_anexo (mensagem_id, conversa_id)');
    ddl('create index chat_anexo_conv_ix on chat_anexo (conversa_id, escritorio_id)');
    ddl('create index chat_anexo_autor_ix on chat_anexo (autor_usuario_id, escritorio_id)');
    ddl('create index chat_anexo_pend_ix on chat_anexo (escritorio_id, criado_em, mensagem_id)');
    ddl(q'[comment on table chat_anexo is 'Arquivo anexado a uma mensagem do chat (BLOB, até 10 MiB). MENSAGEM_ID nulo = enviado e ainda não usado.']');

    ----------------------------------------------------------------------------
    -- 6. CHAT_PRESENCA
    --    Uma linha por usuário, gravada a cada sincronização do chat
    --    (MERGE em PKG_ECLOUD_CHAT.REGISTRAR_PRESENCA). Online = sinal há
    --    menos de C_ONLINE_SEGUNDOS. Cada um só grava a própria linha.
    ----------------------------------------------------------------------------
    ddl(q'[
        create table chat_presenca (
            usuario_id           number              not null,
            escritorio_id        number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            ultimo_sinal_em      timestamp with local time zone default on null systimestamp not null,
            constraint chat_presenca_pk primary key (usuario_id),
            constraint chat_presenca_usu_fk foreign key (usuario_id, escritorio_id) references usuario (usuario_id, escritorio_id) on delete cascade
        )]');
    ddl('create index chat_presenca_esc_ix on chat_presenca (escritorio_id, ultimo_sinal_em)');
    ddl(q'[comment on table chat_presenca is 'Último sinal de cada usuário no chat interno (online = menos de 60 s).']');

    politicas(true);
    dbms_output.put_line('01j_tabelas_chat.sql: tabelas do chat interno verificadas.');
exception
    when others then
        politicas(true);
        raise;
end;
/

--------------------------------------------------------------------------------
-- 7. TRIGGERS
--    Usam SYS_CONTEXT direto (PKG_ECLOUD_CTX é criado depois, em 02_vpd.sql).
--    "Sistema" = MODO SISTEMA (jobs, expurgo, testes). A regra de negócio
--    fica em PKG_ECLOUD_CHAT; os triggers garantem o que nenhuma tela pode
--    furar (defesa em profundidade, além do VPD).
--    Erros:
--      -20220 sem permissão (não participa, não é o autor, linha de outro)
--      -20221 alteração não permitida (campo fixo, histórico)
--      -20222 limite do chat (pessoas no grupo)
--      -20223 participante inválido (portal fora da conversa do próprio
--             cliente, inativo, fora do escritório, terceira pessoa numa
--             conversa direta)
--------------------------------------------------------------------------------

-- Conversa: criador entra em MEMBROS na inclusão; tipo e chave não mudam;
-- só o sistema apaga (expurgo).
create or replace trigger chat_conversa_biud
before insert or update or delete on chat_conversa
for each row
declare
    l_sistema boolean := sys_context('CTX_ECLOUD','MODO') = 'SISTEMA';
    l_usuario varchar2(40) := sys_context('CTX_ECLOUD','USUARIO_ID');
begin
    if deleting then
        if not l_sistema then
            raise_application_error(-20221, 'Conversas não são apagadas pela tela.');
        end if;
        return;
    end if;

    :new.tipo   := upper(trim(:new.tipo));
    :new.titulo := trim(:new.titulo);

    if inserting then
        if not l_sistema then
            if l_usuario is null then
                raise_application_error(-20220, 'Entre no Ecloud para usar o chat.');
            end if;
            :new.criado_por_usuario_id := to_number(l_usuario);
            -- portal: só abre a conversa do próprio cliente e nada interno
            if sys_context('CTX_ECLOUD','PERFIL') = 'CLIENTE'
               and (:new.tipo <> 'CLIENTE'
                    or nvl(:new.cliente_id, -1) <> nvl(to_number(sys_context('CTX_ECLOUD','CLIENTE_ID')), -2)) then
                raise_application_error(-20220, 'Pelo portal só existe a conversa com o seu escritório.');
            end if;
        end if;
        -- o criador precisa enxergar a conversa (VPD) até os participantes
        -- entrarem; depois o trigger de CHAT_PARTICIPANTE recalcula
        if nvl(:new.membros, ':') = ':' and :new.criado_por_usuario_id is not null then
            :new.membros := ':' || :new.criado_por_usuario_id || ':';
        end if;
    else
        if :new.tipo <> :old.tipo
           or :new.escritorio_id <> :old.escritorio_id
           or nvl(:new.chave_direta, '-') <> nvl(:old.chave_direta, '-')
           or nvl(:new.cliente_id, -1) <> nvl(:old.cliente_id, -1)
           or nvl(:new.criado_por_usuario_id, -1) <> nvl(:old.criado_por_usuario_id, -1) then
            raise_application_error(-20221, 'O tipo, o escritório, o cliente e os donos de uma conversa não mudam.');
        end if;
        if :new.ultima_seq < :old.ultima_seq then
            raise_application_error(-20221, 'A numeração das mensagens não volta.');
        end if;
        :new.atualizado_em  := systimestamp;
        :new.atualizado_por := coalesce(sys_context('APEX$SESSION','APP_USER'), user);
    end if;
end;
/

-- Participante: equipe do escritório; na direta, só as duas pessoas da
-- chave; pessoa do portal (perfil CLIENTE) só na conversa CLIENTE do próprio
-- cliente; marcas de entrega e leitura não regridem e só a própria pessoa as
-- move; saída é por SAIU_EM (exclusão só pelo sistema).
create or replace trigger chat_participante_biud
before insert or update or delete on chat_participante
for each row
declare
    l_sistema  boolean := sys_context('CTX_ECLOUD','MODO') = 'SISTEMA';
    l_usuario  number  := to_number(sys_context('CTX_ECLOUD','USUARIO_ID'));
    l_perfil   usuario.perfil%type;
    l_ativo    usuario.ativo%type;
    l_cli_usu  usuario.cliente_id%type;
    l_tipo     chat_conversa.tipo%type;
    l_chave    chat_conversa.chave_direta%type;
    l_cli_cnv  chat_conversa.cliente_id%type;
begin
    if deleting then
        if not l_sistema then
            raise_application_error(-20221, 'Para tirar alguém da conversa use a saída do grupo.');
        end if;
        return;
    end if;

    :new.papel := upper(trim(:new.papel));

    if inserting then
        begin
            select perfil, ativo, cliente_id into l_perfil, l_ativo, l_cli_usu
              from usuario
             where usuario_id = :new.usuario_id;
        exception
            when no_data_found then
                raise_application_error(-20223, 'Usuário não encontrado neste escritório.');
        end;
        if l_ativo <> 'S' then
            raise_application_error(-20223, 'Usuário inativo não entra em conversas.');
        end if;

        begin
            select tipo, chave_direta, cliente_id into l_tipo, l_chave, l_cli_cnv
              from chat_conversa
             where conversa_id = :new.conversa_id;
        exception
            when no_data_found then
                raise_application_error(-20220, 'Você não participa desta conversa.');
        end;
        if l_perfil = 'CLIENTE'
           and (l_tipo <> 'CLIENTE' or nvl(l_cli_usu, -1) <> nvl(l_cli_cnv, -2)) then
            raise_application_error(-20223, 'O chat interno é só da equipe; o cliente fala só na conversa do próprio cliente.');
        end if;
        -- lado da pessoa (checks da conversa CLIENTE); nunca vem da tela
        :new.lado := case when l_perfil = 'CLIENTE' then 'CLIENTE' else 'EQUIPE' end;
        if l_tipo = 'CLIENTE' then
            :new.papel := 'MEMBRO';
        elsif l_tipo = 'DIRETA' then
            if ':' || l_chave || ':' not like '%:' || :new.usuario_id || ':%' then
                raise_application_error(-20223, 'Conversa direta é só entre as duas pessoas; crie um grupo.');
            end if;
            :new.papel := 'MEMBRO';
        end if;
    else
        if :new.conversa_id <> :old.conversa_id
           or :new.usuario_id <> :old.usuario_id
           or :new.escritorio_id <> :old.escritorio_id
           or :new.lado <> :old.lado then
            raise_application_error(-20221, 'Participante não muda de conversa, de pessoa nem de lado.');
        end if;

        -- marcas nunca voltam; lida implica entregue
        :new.ultima_entregue_seq := greatest(:old.ultima_entregue_seq, nvl(:new.ultima_entregue_seq, 0));
        :new.ultima_lida_seq     := greatest(:old.ultima_lida_seq,     nvl(:new.ultima_lida_seq, 0));
        :new.ultima_entregue_seq := greatest(:new.ultima_entregue_seq, :new.ultima_lida_seq);

        if (:new.ultima_entregue_seq <> :old.ultima_entregue_seq
            or :new.ultima_lida_seq <> :old.ultima_lida_seq
            or :new.fixada <> :old.fixada
            or :new.silenciada <> :old.silenciada)
           and not l_sistema
           and :new.usuario_id <> nvl(l_usuario, -1) then
            raise_application_error(-20220, 'Só a própria pessoa marca a leitura e as preferências dela.');
        end if;

        if :new.ultima_entregue_seq <> :old.ultima_entregue_seq then
            :new.entregue_em := systimestamp;
        end if;
        if :new.ultima_lida_seq <> :old.ultima_lida_seq then
            :new.lida_em := systimestamp;
        end if;
    end if;
end;
/

-- MEMBROS da conversa = participantes ativos, recalculado ao fim do comando
-- (lê CHAT_PARTICIPANTE sem ORA-04091). Também aplica o limite de pessoas.
-- Quem sai do grupo deixa de enxergar a conversa no meio do UPDATE (VPD com
-- update_check): PKG_ECLOUD_CHAT faz a saída no contexto de sistema do
-- escritório (pkg_ecloud_ctx.guardar/restaurar). Na criação o criador entra
-- primeiro (ou todos num único INSERT ... SELECT).
create or replace trigger chat_participante_membros
for insert or delete or update of saiu_em on chat_participante
compound trigger
    type t_ids is table of boolean index by varchar2(40);
    g_ids t_ids;

    after each row is
    begin
        g_ids(to_char(coalesce(:new.conversa_id, :old.conversa_id))) := true;
    end after each row;

    after statement is
        l_id      varchar2(40) := g_ids.first;
        l_membros chat_conversa.membros%type;
        l_qtd     pls_integer;
    begin
        while l_id is not null loop
            select ':' || listagg(to_char(usuario_id), ':') within group (order by usuario_id)
                       || case when count(*) > 0 then ':' end,
                   count(*)
              into l_membros, l_qtd
              from chat_participante
             where conversa_id = to_number(l_id)
               and saiu_em is null;
            if l_qtd > 100 then
                g_ids.delete;
                raise_application_error(-20222, 'Um grupo tem no máximo 100 pessoas.');
            end if;
            update chat_conversa
               set membros = l_membros
             where conversa_id = to_number(l_id)
               and membros <> l_membros;
            l_id := g_ids.next(l_id);
        end loop;
        g_ids.delete;
    end after statement;
end;
/

-- Mensagem, inclusão: numera (trava a conversa) e confere o autor. Só quem
-- enxerga a conversa (VPD) consegue a numeração.
create or replace trigger chat_mensagem_bi
before insert on chat_mensagem
for each row
declare
    l_sistema boolean := sys_context('CTX_ECLOUD','MODO') = 'SISTEMA';
    l_usuario number  := to_number(sys_context('CTX_ECLOUD','USUARIO_ID'));
    l_seq     chat_conversa.ultima_seq%type;
    l_esc     chat_conversa.escritorio_id%type;
begin
    :new.tipo := upper(trim(:new.tipo));
    if not l_sistema then
        :new.autor_usuario_id := nvl(:new.autor_usuario_id, l_usuario);
        if l_usuario is null or :new.autor_usuario_id <> l_usuario then
            raise_application_error(-20220, 'A mensagem sai sempre em nome de quem está conectado.');
        end if;
    end if;
    :new.editada_em := null;
    :new.apagada_em := null;
    :new.criado_em  := systimestamp;
    -- nome de quem escreveu, para o portal (que não lê USUARIO da equipe)
    :new.autor_nome := null;
    if :new.autor_usuario_id is not null then
        begin
            select nome into :new.autor_nome from usuario where usuario_id = :new.autor_usuario_id;
        exception
            when no_data_found then null;
        end;
    end if;

    update chat_conversa
       set ultima_seq         = ultima_seq + 1,
           ultima_mensagem_em = systimestamp
     where conversa_id = :new.conversa_id
    returning ultima_seq, escritorio_id into l_seq, l_esc;
    if sql%rowcount = 0 then
        raise_application_error(-20220, 'Você não participa desta conversa.');
    end if;
    :new.seq           := l_seq;
    :new.escritorio_id := l_esc;
end;
/

-- Quem escreve já leu a própria mensagem (não conta como não lida para ele).
create or replace trigger chat_mensagem_ai
after insert on chat_mensagem
for each row
begin
    if :new.autor_usuario_id is not null then
        update chat_participante
           set ultima_entregue_seq = greatest(ultima_entregue_seq, :new.seq),
               ultima_lida_seq     = greatest(ultima_lida_seq, :new.seq)
         where conversa_id = :new.conversa_id
           and usuario_id  = :new.autor_usuario_id;
    end if;
end;
/

-- Mensagem, alteração e exclusão: só o autor edita ou apaga (APAGADA_EM),
-- a apagada não volta e a numeração não muda. Exclusão física só pelo
-- sistema (expurgo ou exclusão da conversa).
create or replace trigger chat_mensagem_bud
before update or delete on chat_mensagem
for each row
declare
    l_sistema boolean := sys_context('CTX_ECLOUD','MODO') = 'SISTEMA';
    l_usuario number  := to_number(sys_context('CTX_ECLOUD','USUARIO_ID'));
begin
    if deleting then
        if not l_sistema then
            raise_application_error(-20221, 'Mensagens não são excluídas; use "apagar mensagem".');
        end if;
        return;
    end if;

    if :new.conversa_id <> :old.conversa_id
       or :new.seq <> :old.seq
       or :new.escritorio_id <> :old.escritorio_id
       or nvl(:new.autor_usuario_id, -1) <> nvl(:old.autor_usuario_id, -1)
       or nvl(:new.autor_nome, '-') <> nvl(:old.autor_nome, '-')
       or :new.tipo <> :old.tipo
       or :new.criado_em <> :old.criado_em
       or nvl(:new.ref_cliente, '-') <> nvl(:old.ref_cliente, '-') then
        raise_application_error(-20221, 'Só o texto e os anexos de uma mensagem podem mudar.');
    end if;
    if :old.apagada_em is not null and (:new.apagada_em is null or :new.texto is not null) then
        raise_application_error(-20221, 'Mensagem apagada não volta.');
    end if;
    if not l_sistema and nvl(:old.autor_usuario_id, -1) <> nvl(l_usuario, -2) then
        raise_application_error(-20220, 'Só quem escreveu pode editar ou apagar a mensagem.');
    end if;
end;
/

-- Anexo: tamanho calculado, nome sem caminho, autor = quem está conectado;
-- depois de vinculado não troca de mensagem; só o autor apaga.
create or replace trigger chat_anexo_biud
before insert or update or delete on chat_anexo
for each row
declare
    l_sistema boolean := sys_context('CTX_ECLOUD','MODO') = 'SISTEMA';
    l_usuario number  := to_number(sys_context('CTX_ECLOUD','USUARIO_ID'));
begin
    if deleting then
        if not l_sistema and :old.autor_usuario_id <> nvl(l_usuario, -1) then
            raise_application_error(-20220, 'Só quem enviou pode remover o anexo.');
        end if;
        return;
    end if;

    if inserting then
        if not l_sistema then
            :new.autor_usuario_id := nvl(:new.autor_usuario_id, l_usuario);
            if l_usuario is null or :new.autor_usuario_id <> l_usuario then
                raise_application_error(-20220, 'O anexo sai sempre em nome de quem está conectado.');
            end if;
        end if;
        :new.criado_em := systimestamp;
    else
        if :new.conversa_id <> :old.conversa_id
           or :new.escritorio_id <> :old.escritorio_id
           or :new.autor_usuario_id <> :old.autor_usuario_id
           or (:old.mensagem_id is not null and nvl(:new.mensagem_id, -1) <> :old.mensagem_id)
           or updating('CONTEUDO') then
            raise_application_error(-20221, 'Anexo enviado não muda; envie outro arquivo.');
        end if;
        if not l_sistema and :old.autor_usuario_id <> nvl(l_usuario, -1) then
            raise_application_error(-20220, 'Só quem enviou pode usar o anexo.');
        end if;
    end if;

    -- nome sem pasta (C:\...\a.pdf, /tmp/a.pdf) e tamanho real do conteúdo
    :new.nome_arquivo := trim(regexp_substr(:new.nome_arquivo, '[^\\/]+$'));
    :new.mime_type    := lower(trim(:new.mime_type));
    :new.tamanho      := dbms_lob.getlength(:new.conteudo);
end;
/

-- Presença: cada um grava só a própria linha.
create or replace trigger chat_presenca_biu
before insert or update on chat_presenca
for each row
declare
    l_usuario number := to_number(sys_context('CTX_ECLOUD','USUARIO_ID'));
begin
    if sys_context('CTX_ECLOUD','MODO') = 'SISTEMA' then
        return;
    end if;
    :new.usuario_id := nvl(:new.usuario_id, l_usuario);
    if l_usuario is null or :new.usuario_id <> l_usuario then
        raise_application_error(-20220, 'Cada pessoa registra só a própria presença.');
    end if;
    :new.ultimo_sinal_em := systimestamp;
end;
/
