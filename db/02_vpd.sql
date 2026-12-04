--------------------------------------------------------------------------------
-- 02_vpd.sql
-- Isolamento multi-escritório com VPD (DBMS_RLS) e contexto de aplicação.
--
-- Como funciona:
--   1. O contexto CTX_ECLOUD (local à sessão) guarda USERNAME, USUARIO_ID,
--      ESCRITORIO_ID, PERFIL, ADMIN_PLATAFORMA, SITUACAO (situação da
--      assinatura do escritório) e MODO. Só PKG_ECLOUD_CTX pode gravá-lo.
--   2. No APEX, "Initialization PL/SQL Code" chama
--      PKG_ECLOUD_CTX.definir_contexto a cada requisição e "Cleanup PL/SQL
--      Code" chama PKG_ECLOUD_CTX.limpar_contexto (a sessão de banco é
--      reaproveitada entre usuários pelo pool do ORDS).
--   3. As políticas (PKG_RTC_VPD) acrescentam
--      ESCRITORIO_ID = SYS_CONTEXT('CTX_ECLOUD','ESCRITORIO_ID')
--      a SELECT/INSERT/UPDATE/DELETE, com update_check (não deixa gravar linha
--      de outro escritório). Sem contexto o predicado é 1=0 (falha fechada).
--   4. Jobs do DBMS_SCHEDULER usam PKG_ECLOUD_CTX.definir_contexto_sistema.
--   5. Portal do cliente (módulo Protocolo, docs/10-protocolo.md): o perfil
--      CLIENTE (USUARIO.CLIENTE_ID) e o link mágico (MODO = LINK, ligado à
--      sessão do APEX por USAR_LINK) só enxergam as tabelas do protocolo,
--      e só as linhas do próprio cliente; todas as outras tabelas de
--      negócio devolvem 1=0 para eles (falha fechada).
--   6. Chat (docs/13-chat-interno.md): FN_CHAT restringe também por pessoa.
--      Conversa interna (DIRETA/GRUPO): só quem participa (MEMBROS) vê a
--      conversa, as mensagens e os anexos, nem o administrador do escritório.
--      Conversa CLIENTE: toda a equipe do escritório (caixa comum) e as
--      pessoas do portal do próprio cliente; o link mágico, nada. É a única
--      exceção à regra 5 fora do protocolo.
--
-- Pré-requisito: 00_pre_requisitos.sql (EXECUTE em DBMS_RLS e CREATE ANY CONTEXT).
-- Idempotente: recria o contexto/pacotes e substitui as políticas.
--------------------------------------------------------------------------------
set define off
set serveroutput on

create or replace context ctx_ecloud using pkg_ecloud_ctx;

--------------------------------------------------------------------------------
-- PKG_ECLOUD_CTX: grava e lê o contexto de segurança da sessão.
--------------------------------------------------------------------------------
create or replace package pkg_ecloud_ctx
authid definer
as
    c_namespace           constant varchar2(30) := 'CTX_ECLOUD';

    -- Valores de MODO
    c_modo_apex           constant varchar2(10) := 'APEX';     -- requisição do APEX
    c_modo_script         constant varchar2(10) := 'SCRIPT';   -- SQLcl/SQL*Plus/testes
    c_modo_sistema        constant varchar2(10) := 'SISTEMA';  -- jobs do scheduler
    c_modo_link           constant varchar2(10) := 'LINK';     -- link mágico do protocolo

    -- Perfis (USUARIO.PERFIL)
    c_perfil_admin        constant varchar2(20) := 'ADMINISTRADOR';
    c_perfil_contador     constant varchar2(20) := 'CONTADOR';
    c_perfil_assistente   constant varchar2(20) := 'ASSISTENTE';
    c_perfil_cliente      constant varchar2(20) := 'CLIENTE';     -- portal do cliente

    -- Link mágico (USAR_LINK)
    c_err_link            constant number      := -20196;  -- inválido, vencido ou revogado
    c_err_link_limite     constant number      := -20197;  -- muitas tentativas do mesmo IP
    c_link_falhas_ip_hora constant pls_integer := 10;

    ----------------------------------------------------------------------------
    -- Define o contexto do usuário logado.
    -- Dentro do APEX usa sempre SYS_CONTEXT('APEX$SESSION','APP_USER') e ignora
    -- p_username. Fora do APEX (testes) usa p_username.
    -- Usuário inexistente ou inativo: o contexto fica sem ESCRITORIO_ID e as
    -- políticas não devolvem nenhuma linha.
    -- Também atualiza USUARIO.ULTIMO_ACESSO_EM quando p_registrar_acesso = true.
    ----------------------------------------------------------------------------
    procedure definir_contexto(
        p_username          in varchar2 default null,
        p_registrar_acesso  in boolean  default false);

    ----------------------------------------------------------------------------
    -- Contexto de sistema para jobs: sem usuário; enxerga todos os escritórios
    -- (p_escritorio_id nulo) ou apenas um.
    ----------------------------------------------------------------------------
    procedure definir_contexto_sistema(p_escritorio_id in number default null);

    ----------------------------------------------------------------------------
    -- Administrador da plataforma passa a operar dentro de outro escritório
    -- (suporte). Gera ORA-20001 para quem não é ADMIN_PLATAFORMA.
    ----------------------------------------------------------------------------
    procedure trocar_escritorio(p_escritorio_id in number);

    ----------------------------------------------------------------------------
    -- Link mágico do protocolo (página pública). Confere o token (SHA-256 em
    -- PROTOCOLO_LINK.TOKEN_HASH), que precisa estar dentro da validade, sem
    -- revogação, e o protocolo não pode estar CANCELADO. Liga o link à sessão
    -- do APEX atual (APEX$SESSION.APP_SESSION) e define o contexto LINK:
    -- ESCRITORIO_ID, CLIENTE_ID, PROTOCOLO_ID e LINK_ID. Nas requisições
    -- seguintes DEFINIR_CONTEXTO acha a ligação sozinho, então a página tira
    -- o token da URL. Devolve o PROTOCOLO_ID.
    -- Erros: -20196 token inválido/vencido/revogado (a falha é contada por
    -- IP); -20197 mais de C_LINK_FALHAS_IP_HORA falhas do IP na última hora.
    -- Grava (USOS, ULTIMO_USO_EM, ULTIMO_IP); não faz commit.
    ----------------------------------------------------------------------------
    function usar_link(p_token in varchar2, p_ip in varchar2 default null) return number;

    -- Remove todos os atributos (Cleanup PL/SQL Code do APEX).
    procedure limpar_contexto;

    -- Leitura do contexto
    function username          return varchar2;
    function usuario_id        return number;
    function escritorio_id     return number;
    function perfil            return varchar2;
    function modo              return varchar2;
    function is_admin_plataforma return boolean;
    function is_sistema        return boolean;
    function cliente_id        return number;   -- perfil CLIENTE e modo LINK
    function protocolo_id      return number;   -- só no modo LINK
    function link_id           return number;   -- só no modo LINK
    function is_link           return boolean;
    -- true para o portal do cliente: perfil CLIENTE ou modo LINK.
    function is_portal         return boolean;

    -- Situação da assinatura do escritório do contexto (ESCRITORIO.SITUACAO:
    -- TESTE, ATIVO, SUSPENSO ou CANCELADO). Nula sem escritório.
    function situacao_escritorio return varchar2;

    -- true se o perfil do usuário está na lista separada por vírgulas
    -- (ex.: 'ADMINISTRADOR,CONTADOR'). Usado nos Authorization Schemes do APEX.
    function tem_perfil(p_perfis in varchar2) return boolean;

    ----------------------------------------------------------------------------
    -- Cópia de todos os atributos do contexto. Os pacotes do protocolo trocam
    -- por um instante para o contexto de sistema do escritório (log das
    -- chamadas HTTP, leitura dos destinatários) e voltam exatamente ao de
    -- antes, inclusive ao do link mágico, que DEFINIR_CONTEXTO não refaz:
    --     l_ctx pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
    --     pkg_ecloud_ctx.definir_contexto_sistema(l_esc); ...
    --     pkg_ecloud_ctx.restaurar(l_ctx);   (também no tratamento de erro)
    -- RESTAURAR só aceita o que GUARDAR devolveu nesta mesma sessão; não abre
    -- nada além do que DEFINIR_CONTEXTO_SISTEMA (já pública) abriria.
    ----------------------------------------------------------------------------
    type t_contexto is record (
        modo              varchar2(10),
        username          varchar2(255),
        usuario_id        varchar2(40),
        perfil            varchar2(20),
        admin_plataforma  varchar2(1),
        escritorio_id     varchar2(40),
        situacao          varchar2(20),
        cliente_id        varchar2(40),
        protocolo_id      varchar2(40),
        link_id           varchar2(40));
    function guardar return t_contexto;
    procedure restaurar(p_contexto in t_contexto);
end pkg_ecloud_ctx;
/

create or replace package body pkg_ecloud_ctx
as
    procedure set_attr(p_attr in varchar2, p_valor in varchar2) is
    begin
        dbms_session.set_context(c_namespace, p_attr, p_valor);
    end set_attr;

    procedure limpar_contexto is
    begin
        dbms_session.clear_all_context(c_namespace);
    end limpar_contexto;

    -- Contexto LINK a partir de um link já validado. Escritório inativo:
    -- fica sem contexto (as políticas devolvem 1=0).
    procedure aplicar_link(p_link_id in number, p_escritorio_id in number,
                           p_protocolo_id in number, p_cliente_id in number) is
    begin
        limpar_contexto;
        set_attr('MODO',          c_modo_link);
        set_attr('ESCRITORIO_ID', to_char(p_escritorio_id));
        set_attr('CLIENTE_ID',    to_char(p_cliente_id));
        set_attr('PROTOCOLO_ID',  to_char(p_protocolo_id));
        set_attr('LINK_ID',       to_char(p_link_id));
    end aplicar_link;

    -- Procura o link ligado à sessão do APEX atual. As tabelas têm VPD e a
    -- página é pública: a leitura roda num contexto de sistema provisório,
    -- desfeito antes de sair (inclusive em erro).
    procedure contexto_link_da_sessao is
        l_sessao  number := to_number(sys_context('APEX$SESSION', 'APP_SESSION'));
        l_link    protocolo_link.link_id%type;
        l_esc     protocolo_link.escritorio_id%type;
        l_prot    protocolo_link.protocolo_id%type;
        l_cli     protocolo.cliente_id%type;
    begin
        if l_sessao is null then
            return;
        end if;
        set_attr('MODO', c_modo_sistema);
        begin
            select l.link_id, l.escritorio_id, l.protocolo_id, p.cliente_id
              into l_link, l_esc, l_prot, l_cli
              from protocolo_link l
              join protocolo p   on p.protocolo_id = l.protocolo_id
              join escritorio e  on e.escritorio_id = l.escritorio_id
             where l.apex_session_id = l_sessao
               and l.revogado_em is null
               and l.expira_em > systimestamp
               and p.situacao <> 'CANCELADO'
               and e.ativo = 'S'
             order by l.ultimo_uso_em desc
             fetch first 1 row only;
        exception
            when no_data_found then
                limpar_contexto;
                set_attr('MODO', c_modo_apex);
                return;
        end;
        aplicar_link(l_link, l_esc, l_prot, l_cli);
    exception
        when others then
            limpar_contexto;
            set_attr('MODO', c_modo_apex);
            raise;
    end contexto_link_da_sessao;

    procedure definir_contexto(
        p_username          in varchar2 default null,
        p_registrar_acesso  in boolean  default false)
    is
        l_apex_user  varchar2(255) := sys_context('APEX$SESSION', 'APP_USER');
        l_username   varchar2(255);
        l_modo       varchar2(10);
        l_usuario    usuario%rowtype;
    begin
        limpar_contexto;

        if l_apex_user is not null then
            l_username := upper(l_apex_user);
            l_modo     := c_modo_apex;
        else
            l_username := upper(trim(p_username));
            l_modo     := c_modo_script;
        end if;

        set_attr('MODO', l_modo);
        if l_username is null or l_username = 'NOBODY' then
            -- página pública: pode haver um link mágico ligado a esta sessão
            if l_modo = c_modo_apex then
                contexto_link_da_sessao;
            end if;
            return;
        end if;

        -- A política de USUARIO libera a própria linha via atributo USERNAME,
        -- então ele é gravado antes da consulta.
        set_attr('USERNAME', l_username);

        begin
            select u.*
              into l_usuario
              from usuario u
             where u.username = l_username
               and u.ativo    = 'S';
        exception
            when no_data_found then
                return;
        end;

        -- escritório precisa estar ativo (consulta liberada pela própria linha
        -- do usuário: ver fn_escritorio)
        set_attr('USUARIO_ID',       to_char(l_usuario.usuario_id));
        set_attr('PERFIL',           l_usuario.perfil);
        set_attr('ADMIN_PLATAFORMA', l_usuario.admin_plataforma);
        set_attr('ESCRITORIO_ID',    to_char(l_usuario.escritorio_id));

        -- Portal do cliente: o cliente precisa estar ativo (a política de
        -- CLIENTE libera só a linha de CLIENTE_ID para esse perfil).
        if l_usuario.perfil = c_perfil_cliente then
            set_attr('CLIENTE_ID', to_char(l_usuario.cliente_id));
            declare
                l_cli_ativo cliente.ativo%type;
            begin
                select c.ativo into l_cli_ativo
                  from cliente c
                 where c.cliente_id = l_usuario.cliente_id;
                if l_cli_ativo <> 'S' then
                    raise no_data_found;
                end if;
            exception
                when no_data_found then
                    limpar_contexto;
                    set_attr('MODO', l_modo);
                    return;
            end;
        end if;

        declare
            l_ativo    escritorio.ativo%type;
            l_situacao escritorio.situacao%type;
        begin
            select e.ativo, e.situacao into l_ativo, l_situacao
              from escritorio e
             where e.escritorio_id = l_usuario.escritorio_id;
            if l_ativo <> 'S' and l_usuario.admin_plataforma <> 'S' then
                limpar_contexto;
                set_attr('MODO', l_modo);
                return;
            end if;
            -- Lida pelo processo do APEX que leva o escritório SUSPENSO para
            -- Minha assinatura (01d_tabelas_assinatura.sql).
            set_attr('SITUACAO', l_situacao);
        end;

        if p_registrar_acesso then
            update usuario
               set ultimo_acesso_em = systimestamp
             where usuario_id = l_usuario.usuario_id;
        end if;
    end definir_contexto;

    procedure definir_contexto_sistema(p_escritorio_id in number default null) is
    begin
        limpar_contexto;
        set_attr('MODO', c_modo_sistema);
        set_attr('USERNAME', 'SISTEMA');
        if p_escritorio_id is not null then
            set_attr('ESCRITORIO_ID', to_char(p_escritorio_id));
        end if;
    end definir_contexto_sistema;

    function usar_link(p_token in varchar2, p_ip in varchar2 default null) return number is
        l_modo_antes varchar2(10) := nvl(modo, c_modo_apex);
        l_hash       varchar2(64);
        l_falhas     number;
        l_link       protocolo_link.link_id%type;
        l_esc        protocolo_link.escritorio_id%type;
        l_prot       protocolo_link.protocolo_id%type;
        l_cli        protocolo.cliente_id%type;

        -- falha contada em transação autônoma: vale mesmo se a página desfizer
        procedure registrar_falha is
            pragma autonomous_transaction;
        begin
            insert into protocolo_link_falha (ip) values (substr(p_ip, 1, 45));
            commit;
        end registrar_falha;
    begin
        select count(*) into l_falhas
          from protocolo_link_falha
         where ip = substr(p_ip, 1, 45)
           and criado_em > systimestamp - interval '1' hour;
        if l_falhas >= c_link_falhas_ip_hora then
            raise_application_error(c_err_link_limite,
                'Muitas tentativas com links inválidos. Aguarde uma hora ou peça um link novo ao escritório.');
        end if;

        -- token: 64 caracteres hexadecimais; STANDARD_HASH não depende de DBMS_CRYPTO
        if p_token is null or not regexp_like(p_token, '^[0-9A-Fa-f]{64}$') then
            registrar_falha;
            raise_application_error(c_err_link, 'Este link não é válido. Peça um link novo ao escritório.');
        end if;
        select rawtohex(standard_hash(lower(p_token), 'SHA256')) into l_hash from dual;

        set_attr('MODO', c_modo_sistema);
        begin
            select l.link_id, l.escritorio_id, l.protocolo_id, p.cliente_id
              into l_link, l_esc, l_prot, l_cli
              from protocolo_link l
              join protocolo p   on p.protocolo_id = l.protocolo_id
              join escritorio e  on e.escritorio_id = l.escritorio_id
             where l.token_hash = l_hash
               and l.revogado_em is null
               and l.expira_em > systimestamp
               and p.situacao <> 'CANCELADO'
               and e.ativo = 'S';
        exception
            when no_data_found then
                limpar_contexto;
                set_attr('MODO', l_modo_antes);
                registrar_falha;
                raise_application_error(c_err_link,
                    'Este link venceu ou não vale mais. Entre no portal ou peça um link novo ao escritório.');
        end;

        update protocolo_link
           set usos            = usos + 1,
               ultimo_uso_em   = systimestamp,
               ultimo_ip       = substr(p_ip, 1, 45),
               apex_session_id = to_number(sys_context('APEX$SESSION', 'APP_SESSION'))
         where link_id = l_link;

        aplicar_link(l_link, l_esc, l_prot, l_cli);
        return l_prot;
    exception
        when others then
            if modo = c_modo_sistema then
                limpar_contexto;
                set_attr('MODO', l_modo_antes);
            end if;
            raise;
    end usar_link;

    procedure trocar_escritorio(p_escritorio_id in number) is
        l_existe number;
    begin
        if not is_admin_plataforma then
            raise_application_error(-20001, 'Somente o administrador da plataforma pode trocar de escritório.');
        end if;
        select count(*) into l_existe from escritorio where escritorio_id = p_escritorio_id;
        if l_existe = 0 then
            raise_application_error(-20002, 'Escritório ' || p_escritorio_id || ' não encontrado.');
        end if;
        set_attr('ESCRITORIO_ID', to_char(p_escritorio_id));
    end trocar_escritorio;

    function username return varchar2 is
    begin
        return sys_context(c_namespace, 'USERNAME');
    end username;

    function usuario_id return number is
    begin
        return to_number(sys_context(c_namespace, 'USUARIO_ID'));
    end usuario_id;

    function escritorio_id return number is
    begin
        return to_number(sys_context(c_namespace, 'ESCRITORIO_ID'));
    end escritorio_id;

    function perfil return varchar2 is
    begin
        return sys_context(c_namespace, 'PERFIL');
    end perfil;

    function modo return varchar2 is
    begin
        return sys_context(c_namespace, 'MODO');
    end modo;

    function is_admin_plataforma return boolean is
    begin
        return sys_context(c_namespace, 'ADMIN_PLATAFORMA') = 'S';
    end is_admin_plataforma;

    function is_sistema return boolean is
    begin
        return sys_context(c_namespace, 'MODO') = c_modo_sistema;
    end is_sistema;

    function cliente_id return number is
    begin
        return to_number(sys_context(c_namespace, 'CLIENTE_ID'));
    end cliente_id;

    function protocolo_id return number is
    begin
        return to_number(sys_context(c_namespace, 'PROTOCOLO_ID'));
    end protocolo_id;

    function link_id return number is
    begin
        return to_number(sys_context(c_namespace, 'LINK_ID'));
    end link_id;

    function is_link return boolean is
    begin
        return sys_context(c_namespace, 'MODO') = c_modo_link;
    end is_link;

    function is_portal return boolean is
    begin
        return sys_context(c_namespace, 'PERFIL') = c_perfil_cliente
            or sys_context(c_namespace, 'MODO') = c_modo_link;
    end is_portal;

    function situacao_escritorio return varchar2 is
    begin
        return sys_context(c_namespace, 'SITUACAO');
    end situacao_escritorio;

    function tem_perfil(p_perfis in varchar2) return boolean is
        l_perfil varchar2(20) := perfil;
    begin
        return l_perfil is not null
           and instr(',' || upper(replace(p_perfis, ' ')) || ',', ',' || l_perfil || ',') > 0;
    end tem_perfil;

    function guardar return t_contexto is
        l t_contexto;
    begin
        l.modo             := sys_context(c_namespace, 'MODO');
        l.username         := sys_context(c_namespace, 'USERNAME');
        l.usuario_id       := sys_context(c_namespace, 'USUARIO_ID');
        l.perfil           := sys_context(c_namespace, 'PERFIL');
        l.admin_plataforma := sys_context(c_namespace, 'ADMIN_PLATAFORMA');
        l.escritorio_id    := sys_context(c_namespace, 'ESCRITORIO_ID');
        l.situacao         := sys_context(c_namespace, 'SITUACAO');
        l.cliente_id       := sys_context(c_namespace, 'CLIENTE_ID');
        l.protocolo_id     := sys_context(c_namespace, 'PROTOCOLO_ID');
        l.link_id          := sys_context(c_namespace, 'LINK_ID');
        return l;
    end guardar;

    procedure restaurar(p_contexto in t_contexto) is
        procedure se_tem(p_attr in varchar2, p_valor in varchar2) is
        begin
            if p_valor is not null then
                set_attr(p_attr, p_valor);
            end if;
        end se_tem;
    begin
        limpar_contexto;
        se_tem('MODO',             p_contexto.modo);
        se_tem('USERNAME',         p_contexto.username);
        se_tem('USUARIO_ID',       p_contexto.usuario_id);
        se_tem('PERFIL',           p_contexto.perfil);
        se_tem('ADMIN_PLATAFORMA', p_contexto.admin_plataforma);
        se_tem('ESCRITORIO_ID',    p_contexto.escritorio_id);
        se_tem('SITUACAO',         p_contexto.situacao);
        se_tem('CLIENTE_ID',       p_contexto.cliente_id);
        se_tem('PROTOCOLO_ID',     p_contexto.protocolo_id);
        se_tem('LINK_ID',          p_contexto.link_id);
    end restaurar;
end pkg_ecloud_ctx;
/

--------------------------------------------------------------------------------
-- PKG_RTC_VPD: funções de política. Devolvem o predicado WHERE.
--------------------------------------------------------------------------------
create or replace package pkg_rtc_vpd
authid definer
as
    -- CLIENTE, SIMULACAO, SIMULACAO_ITEM, SIMULACAO_ITEM_ERRO, DANFSE e as
    -- tabelas do módulo A (IMOVEL_RURAL ... LCDPR_ARQUIVO), NFSEN_EMITENTE,
    -- NFSEN_NOTA, USUARIO_SENHA_TOKEN e PROTOCOLO_LINK.
    -- Portal do cliente (perfil CLIENTE ou link mágico): 1=0, exceto em
    -- CLIENTE, onde vê só a própria linha.
    function fn_escritorio(p_schema in varchar2, p_objeto in varchar2) return varchar2;

    -- ESCRITORIO, ASSINATURA e ASSINATURA_FATURA: admin da plataforma vê
    -- todos; usuário vê só o seu. Portal do cliente: só a linha do próprio
    -- ESCRITORIO (nome no cabeçalho); assinatura e faturas, nada.
    function fn_tabela_escritorio(p_schema in varchar2, p_objeto in varchar2) return varchar2;

    -- USUARIO: admin da plataforma vê todos; demais veem o próprio escritório
    -- e sempre a própria linha (necessário para montar o contexto). Perfil
    -- CLIENTE: só a própria linha; link mágico: nada.
    function fn_usuario(p_schema in varchar2, p_objeto in varchar2) return varchar2;

    -- RTC_CHAMADA_LOG, ASSINATURA_WEBHOOK, CADASTRO_VERIFICACAO e NFSEN_AVISO: escritório vê
    -- o seu; linhas sem escritório (jobs, teste de conexão, aviso ainda não
    -- processado, pré-cadastro) só
    -- para o admin da plataforma e o sistema. Portal do cliente: nada.
    function fn_log(p_schema in varchar2, p_objeto in varchar2) return varchar2;

    -- DEPOIMENTO, leitura (SELECT): o APROVADO é público, porque a tela de
    -- login roda sem escritório no contexto; o escritório vê também os seus
    -- (pendentes e reprovados); admin da plataforma e sistema veem todos.
    function fn_depoimento_leitura(p_schema in varchar2, p_objeto in varchar2) return varchar2;

    -- DEPOIMENTO, gravação (INSERT/UPDATE/DELETE): só o escritório dono; o
    -- admin da plataforma grava em qualquer um (aprovar/reprovar/remover).
    -- Sem contexto: nada (falha fechada).
    function fn_depoimento_escrita(p_schema in varchar2, p_objeto in varchar2) return varchar2;

    -- Tabelas do protocolo (01g_tabelas_protocolo.sql). Escritório: as suas
    -- linhas. Portal do cliente:
    --   PROTOCOLO            cliente_id do contexto (link: só o PROTOCOLO_ID)
    --   PROTOCOLO_INTERACAO  visivel_cliente = 'S' dos protocolos que ele vê
    --   PROTOCOLO_ARQUIVO    idem
    --   PROTOCOLO_ASSUNTO    ativos e visíveis ao cliente
    --   PROTOCOLO_NUMERACAO  as linhas do escritório (abrir protocolo)
    function fn_protocolo(p_schema in varchar2, p_objeto in varchar2) return varchar2;

    -- PROTOCOLO_NOTIFICACAO: leitura, alteração e exclusão (fila). Portal do
    -- cliente: nada.
    function fn_protocolo_notif(p_schema in varchar2, p_objeto in varchar2) return varchar2;

    -- PROTOCOLO_NOTIFICACAO: inclusão. O portal do cliente enfileira os avisos
    -- da própria ação (dos protocolos que ele vê), sem poder ler a fila.
    function fn_protocolo_notif_inclusao(p_schema in varchar2, p_objeto in varchar2) return varchar2;

    -- Chat (01j_tabelas_chat.sql). Conversa interna só para quem participa
    -- (nem o administrador do escritório lê conversa alheia); conversa
    -- CLIENTE para toda a equipe e para o portal do próprio cliente:
    --   CHAT_CONVERSA      equipe: escritório e (USUARIO_ID em MEMBROS ou
    --                      TIPO = CLIENTE); portal: escritório, TIPO = CLIENTE
    --                      e CLIENTE_ID do contexto
    --   CHAT_PARTICIPANTE, CHAT_MENSAGEM, CHAT_ANEXO
    --                      escritório do contexto e conversa visível (a
    --                      subconsulta passa pela política de CHAT_CONVERSA,
    --                      que não lê nenhuma tabela: sem ciclo de políticas)
    --   CHAT_PRESENCA      equipe: o escritório; portal: só a própria linha
    -- Sistema (jobs, expurgo): o escritório inteiro (ou tudo, sem escritório).
    -- Link mágico: nada.
    function fn_chat(p_schema in varchar2, p_objeto in varchar2) return varchar2;
end pkg_rtc_vpd;
/

create or replace package body pkg_rtc_vpd
as
    c_pred_escritorio constant varchar2(100) :=
        q'[escritorio_id = to_number(sys_context('CTX_ECLOUD','ESCRITORIO_ID'))]';
    c_pred_nada       constant varchar2(10)  := '1=0';

    c_pred_cliente    constant varchar2(100) :=
        q'[cliente_id = to_number(sys_context('CTX_ECLOUD','CLIENTE_ID'))]';
    c_pred_prot_link  constant varchar2(100) :=
        q'[protocolo_id = to_number(sys_context('CTX_ECLOUD','PROTOCOLO_ID'))]';
    -- a subconsulta passa pela política de PROTOCOLO (só os do cliente)
    c_pred_do_prot    constant varchar2(100) :=
        'protocolo_id in (select p.protocolo_id from protocolo p)';

    function tem_escritorio return boolean is
    begin
        return sys_context('CTX_ECLOUD', 'ESCRITORIO_ID') is not null;
    end tem_escritorio;

    -- portal do cliente: perfil CLIENTE ou link mágico (falha fechada se o
    -- contexto do portal vier sem cliente)
    function portal return boolean is
    begin
        return nvl(pkg_ecloud_ctx.is_portal, false);
    end portal;

    function fn_escritorio(p_schema in varchar2, p_objeto in varchar2) return varchar2 is
    begin
        if portal then
            if p_objeto = 'CLIENTE' and tem_escritorio
               and sys_context('CTX_ECLOUD', 'CLIENTE_ID') is not null then
                return c_pred_escritorio || ' and ' || c_pred_cliente;
            end if;
            return c_pred_nada;
        elsif pkg_ecloud_ctx.is_sistema and not tem_escritorio then
            return null;                      -- job sem escritório: todas as linhas
        elsif tem_escritorio then
            return c_pred_escritorio;
        end if;
        return c_pred_nada;
    end fn_escritorio;

    function fn_tabela_escritorio(p_schema in varchar2, p_objeto in varchar2) return varchar2 is
    begin
        if portal then
            return case when p_objeto = 'ESCRITORIO' and tem_escritorio
                        then c_pred_escritorio else c_pred_nada end;
        elsif pkg_ecloud_ctx.is_admin_plataforma
           or (pkg_ecloud_ctx.is_sistema and not tem_escritorio) then
            return null;
        elsif tem_escritorio then
            return c_pred_escritorio;
        end if;
        return c_pred_nada;
    end fn_tabela_escritorio;

    function fn_usuario(p_schema in varchar2, p_objeto in varchar2) return varchar2 is
    begin
        if portal then
            return case when pkg_ecloud_ctx.is_link then c_pred_nada
                        else q'[username = sys_context('CTX_ECLOUD','USERNAME')]' end;
        elsif pkg_ecloud_ctx.is_admin_plataforma
           or (pkg_ecloud_ctx.is_sistema and not tem_escritorio) then
            return null;
        elsif tem_escritorio then
            return c_pred_escritorio
                || q'[ or username = sys_context('CTX_ECLOUD','USERNAME')]';
        elsif sys_context('CTX_ECLOUD', 'USERNAME') is not null then
            return q'[username = sys_context('CTX_ECLOUD','USERNAME')]';
        end if;
        return c_pred_nada;
    end fn_usuario;

    function fn_log(p_schema in varchar2, p_objeto in varchar2) return varchar2 is
    begin
        if portal then
            return c_pred_nada;
        elsif pkg_ecloud_ctx.is_admin_plataforma then
            return c_pred_escritorio || ' or escritorio_id is null';
        elsif pkg_ecloud_ctx.is_sistema then
            return case when tem_escritorio then c_pred_escritorio end;
        elsif tem_escritorio then
            return c_pred_escritorio;
        end if;
        return c_pred_nada;
    end fn_log;

    function fn_depoimento_leitura(p_schema in varchar2, p_objeto in varchar2) return varchar2 is
        c_aprovado constant varchar2(30) := q'[status = 'APROVADO']';
    begin
        if portal then
            return c_aprovado;
        elsif pkg_ecloud_ctx.is_admin_plataforma
           or (pkg_ecloud_ctx.is_sistema and not tem_escritorio) then
            return null;
        elsif tem_escritorio then
            return c_aprovado || ' or ' || c_pred_escritorio;
        end if;
        return c_aprovado;
    end fn_depoimento_leitura;

    function fn_depoimento_escrita(p_schema in varchar2, p_objeto in varchar2) return varchar2 is
    begin
        if portal then
            return c_pred_nada;
        elsif pkg_ecloud_ctx.is_admin_plataforma
           or (pkg_ecloud_ctx.is_sistema and not tem_escritorio) then
            return null;
        elsif tem_escritorio then
            return c_pred_escritorio;
        end if;
        return c_pred_nada;
    end fn_depoimento_escrita;

    function fn_protocolo(p_schema in varchar2, p_objeto in varchar2) return varchar2 is
    begin
        if portal then
            if not tem_escritorio or sys_context('CTX_ECLOUD', 'CLIENTE_ID') is null then
                return c_pred_nada;
            end if;
            case p_objeto
                when 'PROTOCOLO' then
                    return c_pred_escritorio || ' and ' || c_pred_cliente
                        || case when pkg_ecloud_ctx.is_link then ' and ' || c_pred_prot_link end;
                when 'PROTOCOLO_INTERACAO' then
                    return c_pred_escritorio || q'[ and visivel_cliente = 'S' and ]' || c_pred_do_prot;
                when 'PROTOCOLO_ARQUIVO' then
                    return c_pred_escritorio || q'[ and visivel_cliente = 'S' and ]' || c_pred_do_prot;
                when 'PROTOCOLO_ASSUNTO' then
                    return c_pred_escritorio || q'[ and visivel_cliente = 'S' and ativo = 'S']';
                when 'PROTOCOLO_NUMERACAO' then
                    return c_pred_escritorio;
                else
                    return c_pred_nada;
            end case;
        elsif pkg_ecloud_ctx.is_sistema and not tem_escritorio then
            return null;
        elsif tem_escritorio then
            return c_pred_escritorio;
        end if;
        return c_pred_nada;
    end fn_protocolo;

    function fn_protocolo_notif(p_schema in varchar2, p_objeto in varchar2) return varchar2 is
    begin
        if portal then
            return c_pred_nada;
        end if;
        return fn_protocolo(p_schema, p_objeto);
    end fn_protocolo_notif;

    function fn_protocolo_notif_inclusao(p_schema in varchar2, p_objeto in varchar2) return varchar2 is
    begin
        if portal then
            if not tem_escritorio or sys_context('CTX_ECLOUD', 'CLIENTE_ID') is null then
                return c_pred_nada;
            end if;
            return c_pred_escritorio || ' and ' || c_pred_do_prot;
        end if;
        return fn_protocolo(p_schema, p_objeto);
    end fn_protocolo_notif_inclusao;

    function fn_chat(p_schema in varchar2, p_objeto in varchar2) return varchar2 is
        c_pred_usuario constant varchar2(80) :=
            q'[usuario_id = to_number(sys_context('CTX_ECLOUD','USUARIO_ID'))]';
        c_pred_da_conversa constant varchar2(80) :=
            'conversa_id in (select c.conversa_id from chat_conversa c)';
    begin
        if portal then
            -- pessoa do portal (perfil CLIENTE): só a conversa CLIENTE do
            -- próprio cliente e a própria presença; link mágico: nada
            if pkg_ecloud_ctx.is_link or not tem_escritorio
               or sys_context('CTX_ECLOUD', 'CLIENTE_ID') is null
               or sys_context('CTX_ECLOUD', 'USUARIO_ID') is null then
                return c_pred_nada;
            end if;
            case p_objeto
                when 'CHAT_CONVERSA' then
                    return c_pred_escritorio || q'[ and tipo = 'CLIENTE' and ]' || c_pred_cliente;
                when 'CHAT_PRESENCA' then
                    return c_pred_escritorio || ' and ' || c_pred_usuario;
                else
                    return c_pred_escritorio || ' and ' || c_pred_da_conversa;
            end case;
        elsif pkg_ecloud_ctx.is_sistema then
            return case when tem_escritorio then c_pred_escritorio end;
        elsif tem_escritorio and sys_context('CTX_ECLOUD', 'USUARIO_ID') is not null then
            case p_objeto
                when 'CHAT_CONVERSA' then
                    -- internas em que participa + todas as de clientes
                    return c_pred_escritorio
                        || q'[ and (instr(membros, ':' || sys_context('CTX_ECLOUD','USUARIO_ID') || ':') > 0]'
                        || q'[ or tipo = 'CLIENTE')]';
                when 'CHAT_PRESENCA' then
                    return c_pred_escritorio;
                else
                    return c_pred_escritorio || ' and ' || c_pred_da_conversa;
            end case;
        end if;
        return c_pred_nada;
    end fn_chat;
end pkg_rtc_vpd;
/

--------------------------------------------------------------------------------
-- Políticas. Remove e recria para manter o script idempotente.
--------------------------------------------------------------------------------
declare
    type t_pol is record (tabela varchar2(30), funcao varchar2(60));
    type t_pols is table of t_pol;
    l_pols t_pols := t_pols(
        t_pol('ESCRITORIO',          'PKG_RTC_VPD.FN_TABELA_ESCRITORIO'),
        t_pol('USUARIO',             'PKG_RTC_VPD.FN_USUARIO'),
        t_pol('CLIENTE',             'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('SIMULACAO',           'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('SIMULACAO_ITEM',      'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('SIMULACAO_ITEM_ERRO', 'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('DANFSE',              'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('RTC_CHAMADA_LOG',     'PKG_RTC_VPD.FN_LOG'),
        -- Módulo A – Produtor rural (01b_tabelas_rural.sql)
        t_pol('IMOVEL_RURAL',        'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('IMOVEL_CONTRAPARTE',  'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('CENTRO_CUSTO',        'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('CONTA_BANCARIA',      'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('CATEGORIA_CAIXA',     'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('LIVRO_CAIXA',         'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('EXTRATO_LAYOUT_CSV',  'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('EXTRATO_IMPORTACAO',  'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('EXTRATO_ITEM',        'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('CONCILIACAO',         'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('REGRA_CONCILIACAO',   'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('LCDPR_ARQUIVO',       'PKG_RTC_VPD.FN_ESCRITORIO'),
        -- Autocadastro e assinatura (01d_tabelas_assinatura.sql). PLANO é
        -- global (sem ESCRITORIO_ID): o trigger PLANO_BIU controla a gravação.
        t_pol('ASSINATURA',          'PKG_RTC_VPD.FN_TABELA_ESCRITORIO'),
        t_pol('ASSINATURA_FATURA',   'PKG_RTC_VPD.FN_TABELA_ESCRITORIO'),
        t_pol('ASSINATURA_WEBHOOK',  'PKG_RTC_VPD.FN_LOG'),
        t_pol('USUARIO_SENHA_TOKEN', 'PKG_RTC_VPD.FN_ESCRITORIO'),
        -- Pré-cadastro (01e_tabelas_verificacao.sql): sem escritório até o
        -- código ser confirmado, então só o sistema e o admin da plataforma veem.
        t_pol('CADASTRO_VERIFICACAO', 'PKG_RTC_VPD.FN_LOG'),
        -- NFS-e Nacional pela Focus NFe (01f_tabelas_nfsen.sql). O aviso chega
        -- sem escritório (webhook) e só ganha um quando a referência é achada.
        t_pol('NFSEN_EMITENTE',      'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('NFSEN_NOTA',          'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('NFSEN_AVISO',         'PKG_RTC_VPD.FN_LOG'),
        -- Protocolo (01g_tabelas_protocolo.sql). PROTOCOLO_NOTIFICACAO tem
        -- duas políticas (bloco mais abaixo); PROTOCOLO_LINK_FALHA é global.
        t_pol('PROTOCOLO_ASSUNTO',   'PKG_RTC_VPD.FN_PROTOCOLO'),
        t_pol('PROTOCOLO_NUMERACAO', 'PKG_RTC_VPD.FN_PROTOCOLO'),
        t_pol('PROTOCOLO',           'PKG_RTC_VPD.FN_PROTOCOLO'),
        t_pol('PROTOCOLO_INTERACAO', 'PKG_RTC_VPD.FN_PROTOCOLO'),
        t_pol('PROTOCOLO_ARQUIVO',   'PKG_RTC_VPD.FN_PROTOCOLO'),
        t_pol('PROTOCOLO_LINK',      'PKG_RTC_VPD.FN_ESCRITORIO'),
        -- Cobrança de honorários (01i_tabelas_honorarios.sql). Fechadas para
        -- o portal do cliente e o link mágico (FN_ESCRITORIO devolve 1=0).
        -- O aviso (webhook) chega sem sessão: FN_LOG, como NFSEN_AVISO.
        -- As colunas da chave Pix de ESCRITORIO seguem a política VPD_ESCRITORIO.
        t_pol('HONORARIO_CONTA',     'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('HONORARIO_CONTRATO',  'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('HONORARIO_COBRANCA',  'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('HONORARIO_EVENTO',    'PKG_RTC_VPD.FN_ESCRITORIO'),
        t_pol('HONORARIO_AVISO',     'PKG_RTC_VPD.FN_LOG'),
        -- Chat (01j_tabelas_chat.sql): conversa interna só para os
        -- participantes; conversa CLIENTE para a equipe e o portal do próprio
        -- cliente. Presença: a equipe vê o escritório; o portal, só a própria.
        t_pol('CHAT_CONVERSA',       'PKG_RTC_VPD.FN_CHAT'),
        t_pol('CHAT_PARTICIPANTE',   'PKG_RTC_VPD.FN_CHAT'),
        t_pol('CHAT_MENSAGEM',       'PKG_RTC_VPD.FN_CHAT'),
        t_pol('CHAT_ANEXO',          'PKG_RTC_VPD.FN_CHAT'),
        t_pol('CHAT_PRESENCA',       'PKG_RTC_VPD.FN_CHAT'));
        -- Consulta de CNPJ (01h_tabelas_cnpj.sql): CNPJ_CONSULTA não tem
        -- política de propósito. É cache de dado público da Receita, comum a
        -- todos os escritórios, sem ESCRITORIO_ID e sem registro de quem
        -- consultou (isso fica em RTC_CHAMADA_LOG, que tem VPD); só
        -- PKG_ECLOUD_CNPJ lê e grava. As colunas novas de CLIENTE seguem a
        -- política VPD_CLIENTE.
    l_existe number;
begin
    for i in 1 .. l_pols.count loop
        select count(*)
          into l_existe
          from user_policies
         where object_name = l_pols(i).tabela
           and policy_name = 'VPD_' || l_pols(i).tabela;

        if l_existe > 0 then
            dbms_rls.drop_policy(
                object_schema => sys_context('USERENV', 'CURRENT_SCHEMA'),
                object_name   => l_pols(i).tabela,
                policy_name   => 'VPD_' || l_pols(i).tabela);
        end if;

        dbms_rls.add_policy(
            object_schema   => sys_context('USERENV', 'CURRENT_SCHEMA'),
            object_name     => l_pols(i).tabela,
            policy_name     => 'VPD_' || l_pols(i).tabela,
            function_schema => sys_context('USERENV', 'CURRENT_SCHEMA'),
            policy_function => l_pols(i).funcao,
            statement_types => 'SELECT,INSERT,UPDATE,DELETE',
            update_check    => true,
            enable          => true,
            -- reavalia o predicado quando o contexto muda (sessões do pool do ORDS)
            policy_type     => dbms_rls.context_sensitive);
    end loop;
    dbms_output.put_line('02_vpd.sql: ' || l_pols.count || ' políticas VPD aplicadas.');
end;
/

--------------------------------------------------------------------------------
-- DEPOIMENTO (01c_tabelas_vitrine.sql): duas políticas, porque a leitura e a
-- gravação têm regras diferentes (o aprovado é público só para leitura).
-- ANUNCIO e ANUNCIO_ESTATISTICA são globais (sem ESCRITORIO_ID, como
-- RTC_CONFIG): não têm VPD; quem grava ANUNCIO é controlado pelo trigger
-- ANUNCIO_BIU (só ADMIN_PLATAFORMA).
--------------------------------------------------------------------------------
declare
    c_schema constant varchar2(128) := sys_context('USERENV', 'CURRENT_SCHEMA');

    procedure recriar(p_politica in varchar2, p_funcao in varchar2, p_comandos in varchar2) is
        l_existe number;
    begin
        select count(*) into l_existe
          from user_policies
         where object_name = 'DEPOIMENTO'
           and policy_name = p_politica;
        if l_existe > 0 then
            dbms_rls.drop_policy(c_schema, 'DEPOIMENTO', p_politica);
        end if;
        dbms_rls.add_policy(
            object_schema   => c_schema,
            object_name     => 'DEPOIMENTO',
            policy_name     => p_politica,
            function_schema => c_schema,
            policy_function => p_funcao,
            statement_types => p_comandos,
            update_check    => true,
            enable          => true,
            policy_type     => dbms_rls.context_sensitive);
    end recriar;
begin
    recriar('VPD_DEPOIMENTO_LEITURA', 'PKG_RTC_VPD.FN_DEPOIMENTO_LEITURA', 'SELECT');
    recriar('VPD_DEPOIMENTO',         'PKG_RTC_VPD.FN_DEPOIMENTO_ESCRITA', 'INSERT,UPDATE,DELETE');
    dbms_output.put_line('02_vpd.sql: 2 políticas VPD aplicadas em DEPOIMENTO.');
end;
/

--------------------------------------------------------------------------------
-- PROTOCOLO_NOTIFICACAO (01g_tabelas_protocolo.sql): o portal do cliente
-- enfileira os avisos da própria ação, mas não lê nem mexe na fila.
--------------------------------------------------------------------------------
declare
    c_schema constant varchar2(128) := sys_context('USERENV', 'CURRENT_SCHEMA');

    procedure recriar(p_politica in varchar2, p_funcao in varchar2, p_comandos in varchar2) is
        l_existe number;
    begin
        select count(*) into l_existe
          from user_policies
         where object_name = 'PROTOCOLO_NOTIFICACAO'
           and policy_name = p_politica;
        if l_existe > 0 then
            dbms_rls.drop_policy(c_schema, 'PROTOCOLO_NOTIFICACAO', p_politica);
        end if;
        dbms_rls.add_policy(
            object_schema   => c_schema,
            object_name     => 'PROTOCOLO_NOTIFICACAO',
            policy_name     => p_politica,
            function_schema => c_schema,
            policy_function => p_funcao,
            statement_types => p_comandos,
            update_check    => true,
            enable          => true,
            policy_type     => dbms_rls.context_sensitive);
    end recriar;
begin
    recriar('VPD_PROTOCOLO_NOTIFICACAO',     'PKG_RTC_VPD.FN_PROTOCOLO_NOTIF',          'SELECT,UPDATE,DELETE');
    recriar('VPD_PROTOCOLO_NOTIFICACAO_INC', 'PKG_RTC_VPD.FN_PROTOCOLO_NOTIF_INCLUSAO', 'INSERT');
    dbms_output.put_line('02_vpd.sql: 2 políticas VPD aplicadas em PROTOCOLO_NOTIFICACAO.');
end;
/
