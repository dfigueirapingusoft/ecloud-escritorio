--------------------------------------------------------------------------------
-- 01g_tabelas_protocolo.sql
-- Módulo Protocolo: atendimento entre o escritório e o cliente, com troca de
-- arquivos (Cloudflare R2, pelo Worker de mídia) e avisos por e-mail e
-- WhatsApp (Z-API) da abertura ao encerramento. Chamado por 01_tabelas.sql
-- (depois do 01f). Proposta e regras em docs/10-protocolo.md.
--
-- Conteúdo:
--   1. USUARIO               perfil CLIENTE (portal do cliente), CLIENTE_ID,
--                            CELULAR e preferências de aviso.
--   2. CLIENTE               CELULAR e preferências de aviso para o cliente
--                            sem pessoa no portal (recebe por link mágico).
--   3. PROTOCOLO_ASSUNTO     assuntos do escritório, com prazo (SLA).
--   4. PROTOCOLO_NUMERACAO   último número por escritório e ano.
--   5. PROTOCOLO             o protocolo (número 2026/000123).
--   6. PROTOCOLO_INTERACAO   linha do tempo (mensagens, notas internas,
--                            mudanças de situação). Só cresce.
--   7. PROTOCOLO_ARQUIVO     arquivos trocados; o conteúdo fica no R2, aqui
--                            só a chave, o nome original e o SHA-256.
--   8. PROTOCOLO_LINK        link mágico (protocolo + pessoa), só o hash do
--                            token; liga-se à sessão do APEX no primeiro uso.
--   9. PROTOCOLO_LINK_FALHA  tentativas com token inválido, por IP (limite).
--  10. PROTOCOLO_NOTIFICACAO fila de e-mail e WhatsApp (job a cada minuto).
--  11. RTC_CHAMADA_LOG       referências PROTOCOLO_ARQUIVO (Worker) e
--                            PROTOCOLO_NOTIF (Z-API).
--  12. Triggers              normalização e travas do portal (perfil CLIENTE
--                            e link mágico só mexem no que o pacote permite).
--
-- VPD (02_vpd.sql): as tabelas do protocolo usam PKG_RTC_VPD.FN_PROTOCOLO
-- (o cliente só vê os protocolos dele e nunca as notas internas; o link
-- mágico só vê um protocolo). PROTOCOLO_NOTIFICACAO tem duas políticas (o
-- portal enfileira avisos, mas não lê a fila). PROTOCOLO_LINK usa
-- FN_ESCRITORIO (fechada para o portal). PROTOCOLO_LINK_FALHA é global, sem
-- escritório e sem VPD (como ANUNCIO_ESTATISTICA): só guarda IP e hora.
--
-- Nenhum segredo aqui: o R2 fica atrás do Worker (Web Credential
-- MIDIA_UPLOAD_TOKEN) e a Z-API usa ZAPI_CLIENT_TOKEN. O token do link
-- mágico só existe na mensagem enviada; a tabela guarda o SHA-256.
--
-- Idempotente: só ignora erros de "já existe".
-- Compatível com 19c e 23ai (sem IF NOT EXISTS).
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

    -- USUARIO, CLIENTE e RTC_CHAMADA_LOG têm VPD e o Oracle avalia a política
    -- durante o DDL que valida linhas (ORA-28133). Como no 01d, não dá para
    -- usar o contexto de sistema (PKG_ECLOUD_CTX lê USUARIO e o ALTER o
    -- invalida no meio do comando): as políticas dessas tabelas ficam
    -- desligadas só durante a migração; 02_vpd.sql as recria em seguida.
    -- PROTOCOLO_INTERACAO e PROTOCOLO_ARQUIVO entram na lista porque recebem
    -- FK por ALTER (para PROTOCOLO_LINK) numa reinstalação.
    procedure politicas(p_ligar in boolean) is
    begin
        for r in (select object_name, policy_name
                    from user_policies
                   where object_name in ('USUARIO', 'CLIENTE', 'RTC_CHAMADA_LOG',
                                         'PROTOCOLO_INTERACAO', 'PROTOCOLO_ARQUIVO'))
        loop
            dbms_rls.enable_policy(
                object_schema => sys_context('USERENV', 'CURRENT_SCHEMA'),
                object_name   => r.object_name,
                policy_name   => r.policy_name,
                enable        => p_ligar);
        end loop;
    end politicas;

    -- Troca o CHECK de uma coluna (remove e cria de novo com a lista nova).
    procedure trocar_check(p_tabela in varchar2, p_constraint in varchar2, p_condicao in varchar2) is
        e_nao_existe exception; pragma exception_init(e_nao_existe, -2443);
    begin
        begin
            execute immediate 'alter table ' || p_tabela || ' drop constraint ' || p_constraint;
        exception
            when e_nao_existe then null;
        end;
        execute immediate 'alter table ' || p_tabela || ' add constraint ' || p_constraint
                       || ' check (' || p_condicao || ')';
    end trocar_check;
begin
    politicas(false);

    ----------------------------------------------------------------------------
    -- 1. USUARIO
    --    PERFIL CLIENTE       pessoa do cliente no portal: vê só os protocolos
    --                         do CLIENTE_ID dela (VPD). Nunca é admin da
    --                         plataforma e não conta no limite de usuários
    --                         do plano.
    --    CELULAR              só dígitos com DDD (o 55 entra no envio).
    --    NOTIFICAR_EMAIL      'S' recebe os avisos do protocolo por e-mail.
    --    NOTIFICAR_WHATSAPP   'S' só com o aceite da pessoa (padrão 'N').
    ----------------------------------------------------------------------------
    ddl(q'[alter table usuario add (
            cliente_id          number,
            celular             varchar2(20 char),
            notificar_email     varchar2(1 char) default on null 'S' not null,
            notificar_whatsapp  varchar2(1 char) default on null 'N' not null
        )]');
    trocar_check('usuario', 'usuario_perfil_ck',
                 q'[perfil in ('ADMINISTRADOR','CONTADOR','ASSISTENTE','CLIENTE')]');
    ddl(q'[alter table usuario add constraint usuario_cliente_ck check (
            (perfil = 'CLIENTE' and cliente_id is not null and admin_plataforma = 'N')
            or (perfil <> 'CLIENTE' and cliente_id is null))]');
    ddl(q'[alter table usuario add constraint usuario_notif_email_ck check (notificar_email in ('S','N'))]');
    ddl(q'[alter table usuario add constraint usuario_notif_whats_ck check (notificar_whatsapp in ('S','N'))]');
    ddl(q'[alter table usuario add constraint usuario_whats_cel_ck check (notificar_whatsapp = 'N' or celular is not null)]');
    ddl('alter table usuario add constraint usuario_cliente_fk foreign key (cliente_id, escritorio_id) references cliente (cliente_id, escritorio_id)');
    -- alvo das FKs compostas do protocolo (responsável e autor do mesmo escritório)
    ddl('alter table usuario add constraint usuario_id_esc_uk unique (usuario_id, escritorio_id)');
    ddl('create index usuario_cliente_ix on usuario (cliente_id, escritorio_id)');

    ----------------------------------------------------------------------------
    -- 2. CLIENTE
    --    Contato do cliente que ainda não tem pessoa no portal: os avisos vão
    --    para CLIENTE.EMAIL e (com aceite) para CELULAR, sempre com link mágico.
    ----------------------------------------------------------------------------
    ddl(q'[alter table cliente add (
            celular             varchar2(20 char),
            notificar_email     varchar2(1 char) default on null 'S' not null,
            notificar_whatsapp  varchar2(1 char) default on null 'N' not null
        )]');
    ddl(q'[alter table cliente add constraint cliente_notif_email_ck check (notificar_email in ('S','N'))]');
    ddl(q'[alter table cliente add constraint cliente_notif_whats_ck check (notificar_whatsapp in ('S','N'))]');
    ddl(q'[alter table cliente add constraint cliente_whats_cel_ck check (notificar_whatsapp = 'N' or celular is not null)]');

    ----------------------------------------------------------------------------
    -- 3. PROTOCOLO_ASSUNTO
    --    PRAZO_DIAS            dias corridos da abertura até o prazo (nulo =
    --                          sem prazo).
    --    VISIVEL_CLIENTE       'S' o cliente pode abrir protocolo com este
    --                          assunto pelo portal.
    --    RESPONSAVEL_PADRAO_ID usuário do escritório que recebe os protocolos
    --                          novos do assunto (nulo = sem responsável).
    ----------------------------------------------------------------------------
    ddl(q'[
        create table protocolo_assunto (
            assunto_id             number generated by default on null as identity,
            escritorio_id          number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            nome                   varchar2(100 char)  not null,
            descricao              varchar2(1000 char),
            prazo_dias             number(3),
            visivel_cliente        varchar2(1 char)    default on null 'S' not null,
            responsavel_padrao_id  number,
            ordem                  number(4)           default on null 0 not null,
            ativo                  varchar2(1 char)    default on null 'S' not null,
            criado_em              timestamp with local time zone default on null systimestamp not null,
            criado_por             varchar2(255 char)  default on null coalesce(sys_context('APEX$SESSION','APP_USER'), user) not null,
            atualizado_em          timestamp with local time zone,
            atualizado_por         varchar2(255 char),
            constraint protocolo_assunto_pk primary key (assunto_id),
            constraint protocolo_assunto_id_esc_uk unique (assunto_id, escritorio_id),
            constraint protocolo_assunto_prazo_ck check (prazo_dias between 1 and 365),
            constraint protocolo_assunto_vis_ck check (visivel_cliente in ('S','N')),
            constraint protocolo_assunto_ativo_ck check (ativo in ('S','N')),
            constraint protocolo_assunto_esc_fk foreign key (escritorio_id) references escritorio (escritorio_id),
            constraint protocolo_assunto_resp_fk foreign key (responsavel_padrao_id, escritorio_id) references usuario (usuario_id, escritorio_id)
        )]');
    ddl('create unique index protocolo_assunto_nome_uk on protocolo_assunto (escritorio_id, upper(nome))');
    ddl(q'[comment on table protocolo_assunto is 'Assuntos de protocolo do escritório, com prazo e responsável padrão.']');

    ----------------------------------------------------------------------------
    -- 4. PROTOCOLO_NUMERACAO
    --    Um número por escritório e ano, sem buracos de sequence: o pacote
    --    trava a linha (SELECT ... FOR UPDATE) e soma 1.
    ----------------------------------------------------------------------------
    ddl(q'[
        create table protocolo_numeracao (
            escritorio_id  number     default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            ano            number(4)  not null,
            ultimo         number(9)  default on null 0 not null,
            constraint protocolo_numeracao_pk primary key (escritorio_id, ano),
            constraint protocolo_numeracao_esc_fk foreign key (escritorio_id) references escritorio (escritorio_id)
        )]');

    ----------------------------------------------------------------------------
    -- 5. PROTOCOLO
    --    NUMERO               ano/sequencial ("2026/000123"), coluna virtual.
    --    ORIGEM               ESCRITORIO ou CLIENTE (quem abriu).
    --    SITUACAO             ABERTO -> EM_ANDAMENTO <-> AGUARDANDO_CLIENTE
    --                         -> ENCERRADO (reabre em até 7 dias) | CANCELADO.
    --    RESPONSAVEL_NOME     cópia do nome do responsável: o portal não lê
    --                         USUARIO (VPD fechado para o cliente).
    --    ULTIMA_INTERACAO_*   quando e de que lado veio a última mensagem
    --                         (ordena a lista e mostra "aguardando você").
    --    AVALIACAO            nota de 1 a 5 dada pelo cliente no encerramento.
    ----------------------------------------------------------------------------
    ddl(q'[
        create table protocolo (
            protocolo_id             number generated by default on null as identity,
            escritorio_id            number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            ano                      number(4)           not null,
            sequencial               number(9)           not null,
            numero                   varchar2(16 char)   generated always as (to_char(ano, 'FM0000') || '/' || to_char(sequencial, 'FM000000')) virtual,
            cliente_id               number              not null,
            assunto_id               number,
            titulo                   varchar2(150 char)  not null,
            descricao                varchar2(4000 char),
            origem                   varchar2(10 char)   not null,
            aberto_por_id            number,
            aberto_por_nome          varchar2(150 char),
            responsavel_id           number,
            responsavel_nome         varchar2(150 char),
            prioridade               varchar2(10 char)   default on null 'NORMAL' not null,
            situacao                 varchar2(20 char)   default on null 'ABERTO' not null,
            prazo_em                 date,
            encerrado_em             timestamp with local time zone,
            encerrado_por_id         number,
            motivo_encerramento      varchar2(4000 char),
            avaliacao                number(1),
            avaliacao_comentario     varchar2(1000 char),
            avaliado_em              timestamp with local time zone,
            ultima_interacao_em      timestamp with local time zone default on null systimestamp not null,
            ultima_interacao_lado    varchar2(10 char),
            criado_em                timestamp with local time zone default on null systimestamp not null,
            criado_por               varchar2(255 char)  default on null coalesce(sys_context('APEX$SESSION','APP_USER'), user) not null,
            atualizado_em            timestamp with local time zone,
            atualizado_por           varchar2(255 char),
            constraint protocolo_pk primary key (protocolo_id),
            constraint protocolo_id_esc_uk unique (protocolo_id, escritorio_id),
            constraint protocolo_numero_uk unique (escritorio_id, ano, sequencial),
            constraint protocolo_origem_ck check (origem in ('ESCRITORIO','CLIENTE')),
            constraint protocolo_prior_ck check (prioridade in ('BAIXA','NORMAL','ALTA','URGENTE')),
            constraint protocolo_sit_ck check (situacao in ('ABERTO','EM_ANDAMENTO','AGUARDANDO_CLIENTE','ENCERRADO','CANCELADO')),
            constraint protocolo_lado_ck check (ultima_interacao_lado in ('ESCRITORIO','CLIENTE','SISTEMA')),
            constraint protocolo_aval_ck check (avaliacao between 1 and 5),
            constraint protocolo_aval_sit_ck check (avaliacao is null or encerrado_em is not null),
            constraint protocolo_enc_ck check (situacao not in ('ENCERRADO','CANCELADO') or encerrado_em is not null),
            constraint protocolo_esc_fk foreign key (escritorio_id) references escritorio (escritorio_id),
            constraint protocolo_cliente_fk foreign key (cliente_id, escritorio_id) references cliente (cliente_id, escritorio_id),
            constraint protocolo_assunto_fk foreign key (assunto_id, escritorio_id) references protocolo_assunto (assunto_id, escritorio_id),
            constraint protocolo_aberto_fk foreign key (aberto_por_id, escritorio_id) references usuario (usuario_id, escritorio_id),
            constraint protocolo_resp_fk foreign key (responsavel_id, escritorio_id) references usuario (usuario_id, escritorio_id),
            constraint protocolo_enc_por_fk foreign key (encerrado_por_id, escritorio_id) references usuario (usuario_id, escritorio_id)
        )]');
    ddl('create index protocolo_cliente_ix on protocolo (cliente_id, escritorio_id, situacao)');
    ddl('create index protocolo_esc_sit_ix on protocolo (escritorio_id, situacao, ultima_interacao_em)');
    ddl('create index protocolo_resp_ix on protocolo (responsavel_id, escritorio_id, situacao)');
    ddl('create index protocolo_assunto_ix on protocolo (assunto_id, escritorio_id)');
    ddl('create index protocolo_aberto_ix on protocolo (aberto_por_id, escritorio_id)');
    ddl('create index protocolo_enc_por_ix on protocolo (encerrado_por_id, escritorio_id)');
    ddl('create index protocolo_prazo_ix on protocolo (prazo_em, situacao)');
    ddl(q'[comment on table protocolo is 'Protocolo de atendimento entre o escritório e o cliente (docs/10-protocolo.md).']');

    ----------------------------------------------------------------------------
    -- 6. PROTOCOLO_INTERACAO
    --    TIPO           ABERTURA, MENSAGEM, NOTA_INTERNA, ARQUIVO (arquivo sem
    --                   texto), SITUACAO, RESPONSAVEL, ENCERRAMENTO,
    --                   REABERTURA, CANCELAMENTO, AVALIACAO, ARQUIVO_REMOVIDO.
    --    VISIVEL_CLIENTE 'N' só em NOTA_INTERNA e RESPONSAVEL (o cliente nunca
    --                   vê, nem pelo portal nem pelo link mágico).
    --    AUTOR_LADO     ESCRITORIO, CLIENTE ou SISTEMA (job do prazo).
    --    AUTOR_NOME     cópia do nome (o portal não lê USUARIO).
    --    LINK_ID        preenchido quando o cliente respondeu pelo link mágico.
    -- A linha do tempo só cresce: UPDATE e DELETE só pelo sistema (trigger).
    ----------------------------------------------------------------------------
    ddl(q'[
        create table protocolo_interacao (
            interacao_id     number generated by default on null as identity,
            escritorio_id    number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            protocolo_id     number              not null,
            tipo             varchar2(20 char)   not null,
            texto            varchar2(4000 char),
            situacao_de      varchar2(20 char),
            situacao_para    varchar2(20 char),
            visivel_cliente  varchar2(1 char)    default on null 'S' not null,
            autor_id         number,
            autor_nome       varchar2(150 char),
            autor_lado       varchar2(10 char)   not null,
            link_id          number,
            criado_em        timestamp with local time zone default on null systimestamp not null,
            constraint protocolo_interacao_pk primary key (interacao_id),
            constraint protocolo_interacao_id_esc_uk unique (interacao_id, escritorio_id),
            constraint protocolo_interacao_tipo_ck check (tipo in ('ABERTURA','MENSAGEM','NOTA_INTERNA','ARQUIVO','SITUACAO','RESPONSAVEL',
                                                                   'ENCERRAMENTO','REABERTURA','CANCELAMENTO','AVALIACAO','ARQUIVO_REMOVIDO')),
            constraint protocolo_interacao_vis_ck check (visivel_cliente in ('S','N')),
            constraint protocolo_interacao_int_ck check (tipo not in ('NOTA_INTERNA','RESPONSAVEL') or visivel_cliente = 'N'),
            constraint protocolo_interacao_lado_ck check (autor_lado in ('ESCRITORIO','CLIENTE','SISTEMA')),
            constraint protocolo_interacao_cli_ck check (autor_lado <> 'CLIENTE' or visivel_cliente = 'S'),
            constraint protocolo_interacao_sitde_ck check (situacao_de in ('ABERTO','EM_ANDAMENTO','AGUARDANDO_CLIENTE','ENCERRADO','CANCELADO')),
            constraint protocolo_interacao_sitpa_ck check (situacao_para in ('ABERTO','EM_ANDAMENTO','AGUARDANDO_CLIENTE','ENCERRADO','CANCELADO')),
            constraint protocolo_interacao_prot_fk foreign key (protocolo_id, escritorio_id) references protocolo (protocolo_id, escritorio_id) on delete cascade,
            constraint protocolo_interacao_autor_fk foreign key (autor_id, escritorio_id) references usuario (usuario_id, escritorio_id)
        )]');
    ddl('create index protocolo_interacao_prot_ix on protocolo_interacao (protocolo_id, escritorio_id, criado_em)');
    ddl('create index protocolo_interacao_autor_ix on protocolo_interacao (autor_id, escritorio_id)');
    ddl('create index protocolo_interacao_link_ix on protocolo_interacao (link_id)');

    ----------------------------------------------------------------------------
    -- 7. PROTOCOLO_ARQUIVO
    --    CHAVE_R2        protocolos/<escritorio>/<protocolo>/<32 hex>.<ext>;
    --                    o nome original nunca entra na chave.
    --    SHA256          do conteúdo enviado (conferência e duplicidade).
    --    LADO            quem enviou: ESCRITORIO ou CLIENTE.
    --    VISIVEL_CLIENTE 'N' para arquivo anexado a nota interna.
    --    SITUACAO        ARMAZENADO ou REMOVIDO (DELETE no Worker; a linha
    --                    fica para a linha do tempo).
    --    CHAMADA_ID      PUT no Worker (RTC_CHAMADA_LOG, sem o conteúdo).
    ----------------------------------------------------------------------------
    ddl(q'[
        create table protocolo_arquivo (
            arquivo_id        number generated by default on null as identity,
            escritorio_id     number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            protocolo_id      number              not null,
            interacao_id      number              not null,
            nome_original     varchar2(255 char)  not null,
            extensao          varchar2(10 char)   not null,
            content_type      varchar2(150 char)  not null,
            bytes             number(12)          not null,
            sha256            varchar2(64 char)   not null,
            chave_r2          varchar2(500 char)  not null,
            lado              varchar2(10 char)   not null,
            visivel_cliente   varchar2(1 char)    default on null 'S' not null,
            situacao          varchar2(10 char)   default on null 'ARMAZENADO' not null,
            enviado_por_id    number,
            enviado_por_nome  varchar2(150 char),
            link_id           number,
            chamada_id        number,
            criado_em         timestamp with local time zone default on null systimestamp not null,
            removido_em       timestamp with local time zone,
            removido_por      varchar2(255 char),
            constraint protocolo_arquivo_pk primary key (arquivo_id),
            constraint protocolo_arquivo_chave_uk unique (chave_r2),
            constraint protocolo_arquivo_chave_ck check (regexp_like(chave_r2, '^protocolos/[0-9]+/[0-9]+/[0-9a-f]{32}\.[a-z0-9]{1,10}$')),
            constraint protocolo_arquivo_ext_ck check (regexp_like(extensao, '^[a-z0-9]{1,10}$')),
            constraint protocolo_arquivo_bytes_ck check (bytes > 0),
            constraint protocolo_arquivo_sha_ck check (regexp_like(sha256, '^[0-9a-f]{64}$')),
            constraint protocolo_arquivo_lado_ck check (lado in ('ESCRITORIO','CLIENTE')),
            constraint protocolo_arquivo_vis_ck check (visivel_cliente in ('S','N')),
            constraint protocolo_arquivo_cli_ck check (lado <> 'CLIENTE' or visivel_cliente = 'S'),
            constraint protocolo_arquivo_sit_ck check (situacao in ('ARMAZENADO','REMOVIDO')),
            constraint protocolo_arquivo_rem_ck check (situacao <> 'REMOVIDO' or removido_em is not null),
            constraint protocolo_arquivo_prot_fk foreign key (protocolo_id, escritorio_id) references protocolo (protocolo_id, escritorio_id) on delete cascade,
            constraint protocolo_arquivo_int_fk foreign key (interacao_id, escritorio_id) references protocolo_interacao (interacao_id, escritorio_id) on delete cascade,
            constraint protocolo_arquivo_usu_fk foreign key (enviado_por_id, escritorio_id) references usuario (usuario_id, escritorio_id),
            constraint protocolo_arquivo_ch_fk foreign key (chamada_id) references rtc_chamada_log (chamada_id)
        )]');
    ddl('create index protocolo_arquivo_prot_ix on protocolo_arquivo (protocolo_id, escritorio_id, situacao)');
    ddl('create index protocolo_arquivo_int_ix on protocolo_arquivo (interacao_id, escritorio_id)');
    ddl('create index protocolo_arquivo_usu_ix on protocolo_arquivo (enviado_por_id, escritorio_id)');
    ddl('create index protocolo_arquivo_ch_ix on protocolo_arquivo (chamada_id)');
    ddl('create index protocolo_arquivo_esc_ix on protocolo_arquivo (escritorio_id, criado_em)');

    ----------------------------------------------------------------------------
    -- 8. PROTOCOLO_LINK (link mágico)
    --    Um link por protocolo e pessoa (USUARIO_ID do portal, ou o contato do
    --    CLIENTE quando USUARIO_ID é nulo). TOKEN_HASH = SHA-256 (hex) do
    --    token de 64 hex que só existe na mensagem enviada.
    --    APEX_SESSION_ID  sessão do APEX ligada no último uso: a página pública
    --                     troca o token pela sessão e tira o token da URL;
    --                     daí em diante o contexto vem dessa ligação.
    --    EXPIRA_EM        7 dias (RTC_CONFIG PROTOCOLO_LINK_DIAS); revogado
    --                     no cancelamento e no fim do prazo de reabertura.
    ----------------------------------------------------------------------------
    ddl(q'[
        create table protocolo_link (
            link_id           number generated by default on null as identity,
            escritorio_id     number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            protocolo_id      number              not null,
            usuario_id        number,
            canal             varchar2(10 char)   not null,
            destino           varchar2(320 char)  not null,
            nome              varchar2(150 char),
            token_hash        varchar2(64 char)   not null,
            expira_em         timestamp with local time zone not null,
            usos              number(6)           default on null 0 not null,
            ultimo_uso_em     timestamp with local time zone,
            ultimo_ip         varchar2(45 char),
            apex_session_id   number,
            revogado_em       timestamp with local time zone,
            motivo_revogacao  varchar2(200 char),
            criado_em         timestamp with local time zone default on null systimestamp not null,
            constraint protocolo_link_pk primary key (link_id),
            constraint protocolo_link_token_uk unique (token_hash),
            constraint protocolo_link_token_ck check (regexp_like(token_hash, '^[0-9A-F]{64}$')),
            constraint protocolo_link_canal_ck check (canal in ('EMAIL','WHATSAPP')),
            constraint protocolo_link_prot_fk foreign key (protocolo_id, escritorio_id) references protocolo (protocolo_id, escritorio_id) on delete cascade,
            constraint protocolo_link_usu_fk foreign key (usuario_id, escritorio_id) references usuario (usuario_id, escritorio_id)
        )]');
    ddl('create index protocolo_link_prot_ix on protocolo_link (protocolo_id, escritorio_id)');
    ddl('create index protocolo_link_usu_ix on protocolo_link (usuario_id, escritorio_id)');
    ddl('create index protocolo_link_sessao_ix on protocolo_link (apex_session_id)');
    ddl(q'[comment on table protocolo_link is 'Link mágico do protocolo: só o SHA-256 do token; liga-se à sessão do APEX no uso.']');

    ----------------------------------------------------------------------------
    -- 9. PROTOCOLO_LINK_FALHA
    --    Token inválido, vencido ou revogado, por IP. Global, sem VPD (a
    --    página pública não tem escritório). Limite em PKG_ECLOUD_CTX.
    ----------------------------------------------------------------------------
    ddl(q'[
        create table protocolo_link_falha (
            falha_id   number generated by default on null as identity,
            ip         varchar2(45 char),
            criado_em  timestamp with local time zone default on null systimestamp not null,
            constraint protocolo_link_falha_pk primary key (falha_id)
        )]');
    ddl('create index protocolo_link_falha_ip_ix on protocolo_link_falha (ip, criado_em)');

    ----------------------------------------------------------------------------
    -- 10. PROTOCOLO_NOTIFICACAO (fila)
    --    EVENTO        ABERTURA, MENSAGEM, ARQUIVO, AGUARDANDO_CLIENTE,
    --                  RESPONSAVEL, PRAZO, ENCERRAMENTO, REABERTURA,
    --                  CANCELAMENTO.
    --    LADO_DESTINO  quem recebe: ESCRITORIO ou CLIENTE.
    --    USUARIO_ID    pessoa (escritório ou portal); nulo = contato do
    --                  CLIENTE (CLIENTE.EMAIL / CLIENTE.CELULAR).
    --    DESTINO       e-mail em minúsculas ou celular com 55 (Z-API).
    --    ENVIAR_APOS   agrupamento: avisos do mesmo protocolo para a mesma
    --                  pessoa e canal em 5 minutos saem numa mensagem só (os
    --                  outros ficam AGRUPADO).
    --    SITUACAO      PENDENTE -> ENVIADO | ERRO (tentativas esgotadas) |
    --                  IGNORADO (canal sem configuração ou sem aceite) |
    --                  AGRUPADO.
    --    CHAMADA_ID    envio pela Z-API (RTC_CHAMADA_LOG); MAIL_ID = id do
    --                  APEX_MAIL.
    ----------------------------------------------------------------------------
    ddl(q'[
        create table protocolo_notificacao (
            notificacao_id        number generated by default on null as identity,
            escritorio_id         number              default on null to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID')) not null,
            protocolo_id          number              not null,
            interacao_id          number,
            evento                varchar2(20 char)   not null,
            canal                 varchar2(10 char)   not null,
            lado_destino          varchar2(10 char)   not null,
            usuario_id            number,
            destino               varchar2(320 char)  not null,
            nome                  varchar2(150 char),
            situacao              varchar2(10 char)   default on null 'PENDENTE' not null,
            tentativas            number(2)           default on null 0 not null,
            enviar_apos           timestamp with local time zone default on null systimestamp not null,
            proxima_tentativa_em  timestamp with local time zone default on null systimestamp not null,
            erro                  varchar2(4000 char),
            enviado_em            timestamp with local time zone,
            chamada_id            number,
            mail_id               number,
            link_id               number,
            criado_em             timestamp with local time zone default on null systimestamp not null,
            constraint protocolo_notificacao_pk primary key (notificacao_id),
            constraint protocolo_notif_evento_ck check (evento in ('ABERTURA','MENSAGEM','ARQUIVO','AGUARDANDO_CLIENTE','RESPONSAVEL','PRAZO',
                                                                   'ENCERRAMENTO','REABERTURA','CANCELAMENTO')),
            constraint protocolo_notif_canal_ck check (canal in ('EMAIL','WHATSAPP')),
            constraint protocolo_notif_lado_ck check (lado_destino in ('ESCRITORIO','CLIENTE')),
            constraint protocolo_notif_sit_ck check (situacao in ('PENDENTE','ENVIADO','ERRO','IGNORADO','AGRUPADO')),
            constraint protocolo_notif_env_ck check (situacao <> 'ENVIADO' or enviado_em is not null),
            constraint protocolo_notif_prot_fk foreign key (protocolo_id, escritorio_id) references protocolo (protocolo_id, escritorio_id) on delete cascade,
            constraint protocolo_notif_int_fk foreign key (interacao_id, escritorio_id) references protocolo_interacao (interacao_id, escritorio_id) on delete cascade,
            constraint protocolo_notif_usu_fk foreign key (usuario_id, escritorio_id) references usuario (usuario_id, escritorio_id),
            constraint protocolo_notif_ch_fk foreign key (chamada_id) references rtc_chamada_log (chamada_id),
            constraint protocolo_notif_link_fk foreign key (link_id) references protocolo_link (link_id) on delete set null
        )]');
    ddl('create index protocolo_notif_fila_ix on protocolo_notificacao (situacao, proxima_tentativa_em)');
    ddl('create index protocolo_notif_prot_ix on protocolo_notificacao (protocolo_id, escritorio_id, criado_em)');
    ddl('create index protocolo_notif_int_ix on protocolo_notificacao (interacao_id, escritorio_id)');
    ddl('create index protocolo_notif_usu_ix on protocolo_notificacao (usuario_id, escritorio_id)');
    ddl('create index protocolo_notif_ch_ix on protocolo_notificacao (chamada_id)');
    ddl('create index protocolo_notif_link_ix on protocolo_notificacao (link_id)');

    -- FKs para o link (criadas depois dele)
    ddl('alter table protocolo_interacao add constraint protocolo_interacao_link_fk foreign key (link_id) references protocolo_link (link_id) on delete set null');
    ddl('alter table protocolo_arquivo add constraint protocolo_arquivo_link_fk foreign key (link_id) references protocolo_link (link_id) on delete set null');
    ddl('create index protocolo_arquivo_link_ix on protocolo_arquivo (link_id)');

    ----------------------------------------------------------------------------
    -- 11. RTC_CHAMADA_LOG: referências do protocolo (PUT/DELETE/POST /links no
    --     Worker e envio pela Z-API). 01_tabelas.sql, 01c, 01d e 01e usam a
    --     mesma lista.
    ----------------------------------------------------------------------------
    trocar_check('rtc_chamada_log', 'rtc_chamada_log_ref_ck',
                 q'[referencia_tipo in ('SIMULACAO','DANFSE','CACHE','ERRO_CATALOGO','TESTE_CONEXAO','ANUNCIO','ASSINATURA_FATURA','CADASTRO_VERIFICACAO','NFSEN_NOTA','NFSEN_EMITENTE','PROTOCOLO_ARQUIVO','PROTOCOLO_NOTIF','CLIENTE','HONORARIO_CONTA','HONORARIO_COBRANCA')]');

    politicas(true);
    dbms_output.put_line('01g_tabelas_protocolo.sql: tabelas do protocolo verificadas.');
exception
    when others then
        politicas(true);
        raise;
end;
/

--------------------------------------------------------------------------------
-- 12. TRIGGERS
--     As travas do portal usam SYS_CONTEXT direto (sem depender de
--     PKG_ECLOUD_CTX, que é criado depois, em 02_vpd.sql). "Portal" = perfil
--     CLIENTE ou modo LINK (link mágico). A regra de negócio fica em
--     PKG_ECLOUD_PROTOCOLO; os triggers só impedem que o portal mexa no que o
--     pacote nunca deixaria (defesa em profundidade, além do VPD).
--------------------------------------------------------------------------------

-- Pessoa do portal: celular só com dígitos; o próprio cliente não troca
-- perfil, cliente, escritório nem a situação da conta.
create or replace trigger usuario_portal_biu
before insert or update on usuario
for each row
declare
    l_portal boolean := sys_context('CTX_ECLOUD','PERFIL') = 'CLIENTE'
                     or sys_context('CTX_ECLOUD','MODO') = 'LINK';
begin
    :new.celular := regexp_replace(:new.celular, '[^0-9]', '');
    if l_portal and (inserting
                     or :new.perfil <> :old.perfil
                     or :new.escritorio_id <> :old.escritorio_id
                     or :new.admin_plataforma <> :old.admin_plataforma
                     or :new.ativo <> :old.ativo
                     or nvl(:new.cliente_id, -1) <> nvl(:old.cliente_id, -1)) then
        raise_application_error(-20190, 'O portal do cliente não pode alterar contas de acesso.');
    end if;
end;
/

-- Cadastro do cliente: celular só com dígitos; o portal só lê.
create or replace trigger cliente_portal_biu
before insert or update or delete on cliente
for each row
begin
    if sys_context('CTX_ECLOUD','PERFIL') = 'CLIENTE' or sys_context('CTX_ECLOUD','MODO') = 'LINK' then
        raise_application_error(-20190, 'O portal do cliente não pode alterar o cadastro do cliente.');
    end if;
    if not deleting then
        :new.celular := regexp_replace(:new.celular, '[^0-9]', '');
    end if;
end;
/

-- Assuntos: o portal só lê; nome sem espaços nas pontas.
create or replace trigger protocolo_assunto_biu
before insert or update or delete on protocolo_assunto
for each row
begin
    if sys_context('CTX_ECLOUD','PERFIL') = 'CLIENTE' or sys_context('CTX_ECLOUD','MODO') = 'LINK' then
        raise_application_error(-20190, 'O portal do cliente não pode alterar os assuntos.');
    end if;
    if not deleting then
        :new.nome := trim(:new.nome);
        if updating then
            :new.atualizado_em  := systimestamp;
            :new.atualizado_por := coalesce(sys_context('APEX$SESSION','APP_USER'), user);
        end if;
    end if;
end;
/

-- Protocolo: auditoria e, no portal, só as colunas que o cliente pode mudar
-- pelo pacote (situação por mensagem/reabertura/cancelamento, avaliação e a
-- última interação). Ninguém do portal apaga protocolo.
create or replace trigger protocolo_biu
before insert or update or delete on protocolo
for each row
declare
    l_portal boolean := sys_context('CTX_ECLOUD','PERFIL') = 'CLIENTE'
                     or sys_context('CTX_ECLOUD','MODO') = 'LINK';
begin
    if deleting then
        if l_portal then
            raise_application_error(-20190, 'O portal do cliente não pode apagar protocolos.');
        end if;
        return;
    end if;
    :new.titulo := trim(:new.titulo);
    if updating then
        if l_portal and (:new.cliente_id <> :old.cliente_id
                         or :new.escritorio_id <> :old.escritorio_id
                         or :new.ano <> :old.ano
                         or :new.sequencial <> :old.sequencial
                         or :new.titulo <> :old.titulo
                         or nvl(:new.assunto_id, -1) <> nvl(:old.assunto_id, -1)
                         or nvl(:new.responsavel_id, -1) <> nvl(:old.responsavel_id, -1)
                         or :new.prioridade <> :old.prioridade
                         or nvl(:new.prazo_em, date '1900-01-01') <> nvl(:old.prazo_em, date '1900-01-01')
                         or nvl(:new.motivo_encerramento, '~') <> nvl(:old.motivo_encerramento, '~')
                         or (:new.situacao <> :old.situacao
                             and :new.situacao not in ('EM_ANDAMENTO', 'CANCELADO'))) then
            raise_application_error(-20190, 'O portal do cliente não pode fazer esta alteração no protocolo.');
        end if;
        :new.atualizado_em  := systimestamp;
        :new.atualizado_por := coalesce(sys_context('APEX$SESSION','APP_USER'), user);
    end if;
end;
/

-- Linha do tempo só cresce: UPDATE e DELETE só pelo sistema (expurgo).
create or replace trigger protocolo_interacao_bud
before update or delete on protocolo_interacao
for each row
begin
    if nvl(sys_context('CTX_ECLOUD','MODO'), '~') <> 'SISTEMA' then
        raise_application_error(-20191, 'A linha do tempo do protocolo não pode ser alterada.');
    end if;
end;
/

-- Arquivo: o portal nunca apaga a linha (remoção é SITUACAO = REMOVIDO) e
-- só marca como removido o que o próprio cliente enviou.
create or replace trigger protocolo_arquivo_bud
before update or delete on protocolo_arquivo
for each row
begin
    if sys_context('CTX_ECLOUD','PERFIL') = 'CLIENTE' or sys_context('CTX_ECLOUD','MODO') = 'LINK' then
        if deleting or :old.lado <> 'CLIENTE'
           or :new.chave_r2 <> :old.chave_r2 or :new.bytes <> :old.bytes
           or :new.sha256 <> :old.sha256 or :new.visivel_cliente <> :old.visivel_cliente then
            raise_application_error(-20190, 'O portal do cliente só pode remover os arquivos que enviou.');
        end if;
    end if;
end;
/
