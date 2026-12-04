--------------------------------------------------------------------------------
-- 06j_pacotes_body_chat.sql
-- Body do chat do escritório (spec em 03j_pacotes_spec_chat.sql): conversas
-- internas da equipe e a conversa de cada cliente com o escritório (tipo
-- CLIENTE). Chamado por 06_pacotes_body.sql. Regras em
-- docs/13-chat-interno.md (cliente: seção 12); tabelas e triggers em
-- 01j_tabelas_chat.sql.
--
-- Regras:
--   * Tudo passa pelo VPD (PKG_RTC_VPD.FN_CHAT): o pacote nunca lê conversa
--     interna de quem não participa, nem quando quem chama é o administrador.
--   * EXIGIR_EQUIPE: só a equipe (grupos, diretas, listas, abrir cliente,
--     excluir). EXIGIR_PESSOA: equipe ou pessoa do portal (mensagens,
--     leitura, presença, sincronização, download). Link mágico e admin da
--     plataforma fora do próprio escritório recebem -20220.
--   * Conversa CLIENTE: a equipe entra como participante na primeira vez que
--     abre, lê, envia ou anexa (GARANTIR_PARTICIPANTE); checks e não lidas
--     são por lado (CHAT_PARTICIPANTE.LADO): vale a marca mais adiantada do
--     outro lado (checks) ou do próprio lado (não lidas, caixa comum).
--   * Só SAIR_GRUPO, EXCLUIR_CONVERSA e EXPURGAR trocam por um instante para
--     o contexto de sistema do escritório, e voltam com
--     pkg_ecloud_ctx.guardar/restaurar (também em erro).
--   * Sem HTTP: nada vai para RTC_CHAMADA_LOG.
--   * JSON montado com JSON_OBJECT/JSON_ARRAYAGG e JSON_OBJECT_T.
--   * Pré-requisito: EXECUTE em DBMS_CRYPTO (SHA-256 dos anexos), o mesmo
--     grant de 00_pre_requisitos.sql que o login usa.
--
-- Idempotente (CREATE OR REPLACE).
--------------------------------------------------------------------------------
set define off

create or replace package body pkg_ecloud_chat
as
    c_tipo_direta  constant varchar2(10) := 'DIRETA';
    c_tipo_grupo   constant varchar2(10) := 'GRUPO';
    c_tipo_cliente constant varchar2(10) := 'CLIENTE';
    c_lado_equipe  constant varchar2(10) := 'EQUIPE';
    c_lado_cliente constant varchar2(10) := 'CLIENTE';
    c_papel_admin  constant varchar2(10) := 'ADMIN';
    c_papel_membro constant varchar2(10) := 'MEMBRO';
    c_max_busca    constant pls_integer  := 1000;   -- caracteres do texto usados na busca

    ----------------------------------------------------------------------------
    -- Apoio
    ----------------------------------------------------------------------------

    function sistema return boolean is
    begin
        return nvl(pkg_ecloud_ctx.is_sistema, false);
    end sistema;

    -- Quem está conectado, se for da equipe do escritório do contexto.
    function exigir_equipe return number is
        l_usuario number := pkg_ecloud_ctx.usuario_id;
        l_esc     number;
    begin
        if nvl(pkg_ecloud_ctx.is_portal, false)
           or l_usuario is null
           or pkg_ecloud_ctx.escritorio_id is null then
            raise_application_error(c_err_permissao,
                'O chat é da equipe do escritório; entre com o seu usuário.');
        end if;
        select max(escritorio_id) into l_esc from usuario where usuario_id = l_usuario;
        if l_esc is null or l_esc <> pkg_ecloud_ctx.escritorio_id then
            raise_application_error(c_err_permissao,
                'O chat só funciona no seu próprio escritório.');
        end if;
        return l_usuario;
    end exigir_equipe;

    -- Pessoa do portal do cliente (perfil CLIENTE), não o link mágico.
    function eh_portal return boolean is
    begin
        return nvl(pkg_ecloud_ctx.is_portal, false) and not nvl(pkg_ecloud_ctx.is_link, false);
    end eh_portal;

    -- Equipe ou pessoa do portal (só na conversa do próprio cliente, o VPD
    -- garante). Link mágico não identifica a pessoa: -20220.
    function exigir_pessoa return number is
    begin
        if nvl(pkg_ecloud_ctx.is_link, false) then
            raise_application_error(c_err_permissao,
                'O link do protocolo não abre o chat; entre no portal com o seu usuário.');
        end if;
        if eh_portal then
            if pkg_ecloud_ctx.usuario_id is null
               or pkg_ecloud_ctx.cliente_id is null
               or pkg_ecloud_ctx.escritorio_id is null then
                raise_application_error(c_err_permissao, 'Entre no portal com o seu usuário para conversar.');
            end if;
            return pkg_ecloud_ctx.usuario_id;
        end if;
        return exigir_equipe;
    end exigir_pessoa;

    -- Lado de quem está conectado (checks e não lidas da conversa CLIENTE).
    function meu_lado return varchar2 is
    begin
        return case when eh_portal then c_lado_cliente else c_lado_equipe end;
    end meu_lado;

    -- Conversa visível para quem está conectado (o VPD já filtra).
    function conversa(p_conversa_id in number) return chat_conversa%rowtype is
        l chat_conversa%rowtype;
    begin
        select * into l from chat_conversa where conversa_id = p_conversa_id;
        return l;
    exception
        when no_data_found then
            raise_application_error(c_err_permissao, 'Você não participa desta conversa.');
    end conversa;

    -- Linha ativa de quem está conectado na conversa.
    function meu_papel(p_conversa_id in number, p_usuario_id in number) return varchar2 is
        l_papel chat_participante.papel%type;
    begin
        select papel into l_papel
          from chat_participante
         where conversa_id = p_conversa_id
           and usuario_id  = p_usuario_id
           and saiu_em is null;
        return l_papel;
    exception
        when no_data_found then
            raise_application_error(c_err_permissao, 'Você não participa desta conversa.');
    end meu_papel;

    -- Conversa CLIENTE: quem abre, lê, envia ou anexa entra como participante
    -- (equipe na primeira vez, caixa comum; pessoa nova do cliente idem). Nas
    -- internas não faz nada (quem não participa nem enxerga).
    procedure garantir_participante(p_c in chat_conversa%rowtype, p_eu in number) is
        l_qtd number;
    begin
        if p_c.tipo <> c_tipo_cliente then
            return;
        end if;
        select count(*) into l_qtd
          from chat_participante
         where conversa_id = p_c.conversa_id
           and usuario_id  = p_eu;
        if l_qtd = 0 then
            insert into chat_participante (conversa_id, usuario_id, papel)
            values (p_c.conversa_id, p_eu, c_papel_membro);
        end if;
    exception
        when dup_val_on_index then
            null;   -- outra aba da mesma pessoa entrou ao mesmo tempo
    end garantir_participante;

    -- Grupo em que quem está conectado é ADMIN.
    function exigir_admin_grupo(p_conversa_id in number) return number is
        l_eu number := exigir_equipe;
        l_c  chat_conversa%rowtype := conversa(p_conversa_id);
    begin
        if l_c.tipo <> c_tipo_grupo then
            raise_application_error(c_err_alteracao, 'Só grupos mudam de nome e de participantes.');
        end if;
        if meu_papel(p_conversa_id, l_eu) <> c_papel_admin then
            raise_application_error(c_err_permissao, 'Só um administrador do grupo pode fazer isso.');
        end if;
        return l_eu;
    end exigir_admin_grupo;

    function nome_usuario(p_usuario_id in number) return varchar2 is
        l_nome usuario.nome%type;
    begin
        select nome into l_nome from usuario where usuario_id = p_usuario_id;
        return l_nome;
    exception
        when no_data_found then
            return null;
    end nome_usuario;

    -- Pessoa da equipe que pode entrar numa conversa: mesmo escritório, ativa,
    -- sem o perfil CLIENTE e diferente de quem está conectado.
    procedure validar_usuario(p_usuario_id in number, p_eu in number) is
        l_qtd number;
    begin
        if p_usuario_id is null or p_usuario_id = p_eu then
            raise_application_error(c_err_participante, 'Escolha outra pessoa da equipe.');
        end if;
        select count(*) into l_qtd
          from usuario
         where usuario_id    = p_usuario_id
           and escritorio_id = pkg_ecloud_ctx.escritorio_id
           and ativo         = 'S'
           and perfil       <> 'CLIENTE';
        if l_qtd = 0 then
            raise_application_error(c_err_participante,
                'Só pessoas ativas da equipe deste escritório entram no chat.');
        end if;
    end validar_usuario;

    -- Lista sem repetição, sem nulos e sem p_eu (nulo: não tira ninguém).
    function lista_limpa(p_usuarios in apex_t_number, p_eu in number) return apex_t_number is
        l apex_t_number;
    begin
        if p_usuarios is null then
            return apex_t_number();
        end if;
        select distinct column_value
          bulk collect into l
          from table(p_usuarios)
         where column_value is not null
           and (p_eu is null or column_value <> p_eu);
        return l;
    end lista_limpa;

    -- Nomes separados por vírgula ("Ana, Bruno e Carla").
    function nomes(p_usuarios in apex_t_number) return varchar2 is
        l_txt varchar2(4000);
        l_n   pls_integer := p_usuarios.count;
    begin
        for i in 1 .. l_n loop
            l_txt := l_txt
                  || case when i = 1 then null when i = l_n then ' e ' else ', ' end
                  || nome_usuario(p_usuarios(i));
        end loop;
        return substr(l_txt, 1, 1000);
    end nomes;

    -- Mensagem SISTEMA ("Ana criou o grupo"), em nome de quem fez.
    procedure msg_sistema(p_conversa_id in number, p_autor in number, p_texto in varchar2) is
    begin
        insert into chat_mensagem (conversa_id, autor_usuario_id, tipo, texto)
        values (p_conversa_id, p_autor, 'SISTEMA', substr(p_texto, 1, c_max_texto));
    end msg_sistema;

    -- Texto da mensagem sem espaços nas pontas; vazio vira nulo.
    function texto_limpo(p_texto in clob) return clob is
        l clob;
    begin
        if p_texto is null then
            return null;
        end if;
        l := trim(p_texto);
        if l is null or dbms_lob.getlength(l) = 0 then
            return null;
        end if;
        if dbms_lob.getlength(l) > c_max_texto then
            raise_application_error(c_err_limite,
                'A mensagem passou de ' || c_max_texto || ' caracteres; divida em partes.');
        end if;
        return l;
    end texto_limpo;

    function titulo_limpo(p_titulo in varchar2) return varchar2 is
        l varchar2(4000) := trim(p_titulo);
    begin
        if l is null then
            raise_application_error(c_err_vazia, 'Dê um nome ao grupo.');
        elsif length(l) > c_max_titulo then
            raise_application_error(c_err_limite, 'O nome do grupo tem no máximo ' || c_max_titulo || ' caracteres.');
        end if;
        return l;
    end titulo_limpo;

    ----------------------------------------------------------------------------
    -- Funções usadas em SQL
    ----------------------------------------------------------------------------

    function iniciais(p_nome in varchar2) return varchar2 deterministic is
        l_nome     varchar2(4000) := trim(regexp_replace(p_nome, '\s+', ' '));
        l_primeiro varchar2(4000);
        l_ultimo   varchar2(4000);
    begin
        if l_nome is null then
            return '?';
        end if;
        l_primeiro := regexp_substr(l_nome, '^\S+');
        l_ultimo   := regexp_substr(l_nome, '\S+$');
        if instr(l_nome, ' ') = 0 then
            return upper(substr(l_primeiro, 1, 2));
        end if;
        return upper(substr(l_primeiro, 1, 1) || substr(l_ultimo, 1, 1));
    end iniciais;

    function iso(p_momento in timestamp with local time zone) return varchar2 is
    begin
        if p_momento is null then
            return null;
        end if;
        return to_char(cast(p_momento as timestamp with time zone), 'YYYY-MM-DD"T"HH24:MI:SSTZH:TZM');
    end iso;

    function normalizar(p_texto in varchar2) return varchar2 deterministic is
    begin
        return lower(translate(p_texto,
            'ÁÀÂÃÄáàâãäÉÈÊËéèêëÍÌÎÏíìîïÓÒÔÕÖóòôõöÚÙÛÜúùûüÇçÑñ',
            'AAAAAaaaaaEEEEeeeeIIIIiiiiOOOOOoooooUUUUuuuuCcNn'));
    end normalizar;

    function esta_online(p_usuario_id in number) return varchar2 is
        l_qtd number;
    begin
        select count(*) into l_qtd
          from chat_presenca
         where usuario_id = p_usuario_id
           and ultimo_sinal_em > systimestamp - numtodsinterval(c_online_segundos, 'SECOND');
        return case when l_qtd > 0 then 'S' else 'N' end;
    end esta_online;

    ----------------------------------------------------------------------------
    -- Conversas
    ----------------------------------------------------------------------------

    function abrir_direta(p_usuario_id in number) return number is
        l_eu    number := exigir_equipe;
        l_chave chat_conversa.chave_direta%type;
        l_id    number;
    begin
        validar_usuario(p_usuario_id, l_eu);
        l_chave := least(l_eu, p_usuario_id) || ':' || greatest(l_eu, p_usuario_id);

        select max(conversa_id) into l_id from chat_conversa where chave_direta = l_chave;
        if l_id is not null then
            return l_id;
        end if;

        begin
            insert into chat_conversa (tipo, chave_direta)
            values (c_tipo_direta, l_chave)
            returning conversa_id into l_id;
        exception
            when dup_val_on_index then
                -- a outra pessoa abriu ao mesmo tempo
                select max(conversa_id) into l_id from chat_conversa where chave_direta = l_chave;
                if l_id is null then
                    raise_application_error(c_err_permissao, 'Não foi possível abrir a conversa; tente de novo.');
                end if;
                return l_id;
        end;

        -- os dois num só comando: MEMBROS é recalculado ao fim dele
        insert into chat_participante (conversa_id, usuario_id, papel)
        select l_id, column_value, c_papel_membro
          from table(apex_t_number(l_eu, p_usuario_id));
        return l_id;
    end abrir_direta;

    function criar_grupo(p_titulo in varchar2, p_usuarios in apex_t_number) return number is
        l_eu     number := exigir_equipe;
        l_titulo chat_conversa.titulo%type := titulo_limpo(p_titulo);
        l_lista  apex_t_number := lista_limpa(p_usuarios, l_eu);
        l_id     number;
    begin
        if l_lista.count = 0 then
            raise_application_error(c_err_participante, 'Escolha pelo menos uma pessoa para o grupo.');
        elsif l_lista.count + 1 > c_max_membros then
            raise_application_error(c_err_limite, 'Um grupo tem no máximo ' || c_max_membros || ' pessoas.');
        end if;
        for i in 1 .. l_lista.count loop
            validar_usuario(l_lista(i), l_eu);
        end loop;

        insert into chat_conversa (tipo, titulo)
        values (c_tipo_grupo, l_titulo)
        returning conversa_id into l_id;

        -- criador (ADMIN) e convidados num só comando
        insert into chat_participante (conversa_id, usuario_id, papel)
        select l_id, l_eu, c_papel_admin from dual
        union all
        select l_id, column_value, c_papel_membro from table(l_lista);

        msg_sistema(l_id, l_eu, nome_usuario(l_eu) || ' criou o grupo "' || l_titulo || '".');
        return l_id;
    end criar_grupo;

    procedure renomear_grupo(p_conversa_id in number, p_titulo in varchar2) is
        l_eu     number := exigir_admin_grupo(p_conversa_id);
        l_titulo chat_conversa.titulo%type := titulo_limpo(p_titulo);
    begin
        update chat_conversa set titulo = l_titulo where conversa_id = p_conversa_id;
        msg_sistema(p_conversa_id, l_eu, nome_usuario(l_eu) || ' mudou o nome do grupo para "' || l_titulo || '".');
    end renomear_grupo;

    procedure adicionar_participantes(p_conversa_id in number, p_usuarios in apex_t_number) is
        l_eu    number := exigir_admin_grupo(p_conversa_id);
        l_lista apex_t_number := lista_limpa(p_usuarios, l_eu);
        l_novos apex_t_number := apex_t_number();
        l_saiu  chat_participante.saiu_em%type;
        l_tem   boolean;
    begin
        for i in 1 .. l_lista.count loop
            validar_usuario(l_lista(i), l_eu);
            begin
                select saiu_em into l_saiu
                  from chat_participante
                 where conversa_id = p_conversa_id
                   and usuario_id  = l_lista(i);
                l_tem := true;
            exception
                when no_data_found then
                    l_tem := false;
            end;
            if not l_tem then
                insert into chat_participante (conversa_id, usuario_id, papel)
                values (p_conversa_id, l_lista(i), c_papel_membro);
            elsif l_saiu is not null then
                update chat_participante
                   set saiu_em = null, entrou_em = systimestamp, papel = c_papel_membro
                 where conversa_id = p_conversa_id
                   and usuario_id  = l_lista(i);
            else
                continue;   -- já está no grupo
            end if;
            l_novos.extend;
            l_novos(l_novos.count) := l_lista(i);
        end loop;
        if l_novos.count > 0 then
            msg_sistema(p_conversa_id, l_eu, nome_usuario(l_eu) || ' adicionou ' || nomes(l_novos) || '.');
        end if;
    end adicionar_participantes;

    procedure remover_participante(p_conversa_id in number, p_usuario_id in number) is
        l_eu number := exigir_admin_grupo(p_conversa_id);
    begin
        if p_usuario_id = l_eu then
            raise_application_error(c_err_alteracao, 'Para sair do grupo use "Sair do grupo".');
        end if;
        update chat_participante
           set saiu_em = systimestamp
         where conversa_id = p_conversa_id
           and usuario_id  = p_usuario_id
           and saiu_em is null;
        if sql%rowcount = 0 then
            raise_application_error(c_err_participante, 'Essa pessoa não está no grupo.');
        end if;
        msg_sistema(p_conversa_id, l_eu, nome_usuario(l_eu) || ' removeu ' || nome_usuario(p_usuario_id) || '.');
    end remover_participante;

    procedure promover_admin(p_conversa_id in number, p_usuario_id in number) is
        l_eu number := exigir_admin_grupo(p_conversa_id);
    begin
        update chat_participante
           set papel = c_papel_admin
         where conversa_id = p_conversa_id
           and usuario_id  = p_usuario_id
           and saiu_em is null
           and papel      <> c_papel_admin;
        if sql%rowcount > 0 then
            msg_sistema(p_conversa_id, l_eu,
                nome_usuario(l_eu) || ' tornou ' || nome_usuario(p_usuario_id) || ' administrador do grupo.');
        end if;
    end promover_admin;

    procedure sair_grupo(p_conversa_id in number) is
        l_eu     number := exigir_equipe;
        l_c      chat_conversa%rowtype := conversa(p_conversa_id);
        l_papel  chat_participante.papel%type;
        l_admins number;
        l_ctx    pkg_ecloud_ctx.t_contexto;
    begin
        if l_c.tipo <> c_tipo_grupo then
            raise_application_error(c_err_alteracao, 'Só se sai de grupo; esta conversa não tem saída.');
        end if;
        l_papel := meu_papel(p_conversa_id, l_eu);

        -- enquanto ainda enxerga a conversa: aviso e, se for o último ADMIN,
        -- passa o papel para quem está há mais tempo
        msg_sistema(p_conversa_id, l_eu, nome_usuario(l_eu) || ' saiu do grupo.');
        if l_papel = c_papel_admin then
            select count(*) into l_admins
              from chat_participante
             where conversa_id = p_conversa_id
               and saiu_em is null
               and papel = c_papel_admin
               and usuario_id <> l_eu;
            if l_admins = 0 then
                update chat_participante
                   set papel = c_papel_admin
                 where (conversa_id, usuario_id) in (
                        select conversa_id, usuario_id
                          from chat_participante
                         where conversa_id = p_conversa_id
                           and saiu_em is null
                           and usuario_id <> l_eu
                         order by entrou_em, usuario_id
                         fetch first 1 row only);
            end if;
        end if;

        -- a saída tira a pessoa de MEMBROS no meio do UPDATE (VPD com
        -- update_check): faz no contexto de sistema do escritório
        l_ctx := pkg_ecloud_ctx.guardar;
        pkg_ecloud_ctx.definir_contexto_sistema(l_c.escritorio_id);
        update chat_participante
           set saiu_em = systimestamp
         where conversa_id = p_conversa_id
           and usuario_id  = l_eu
           and saiu_em is null;
        pkg_ecloud_ctx.restaurar(l_ctx);
    exception
        when others then
            if l_ctx.modo is not null then
                pkg_ecloud_ctx.restaurar(l_ctx);
            end if;
            raise;
    end sair_grupo;

    function abrir_cliente(p_cliente_id in number) return number is
        l_eu      number := exigir_equipe;
        l_ativo   cliente.ativo%type;
        l_pessoas number;
        l_id      number;
    begin
        begin
            select ativo into l_ativo from cliente where cliente_id = p_cliente_id;   -- VPD: só do escritório
        exception
            when no_data_found then
                raise_application_error(c_err_participante, 'Cliente não encontrado neste escritório.');
        end;

        select max(conversa_id) into l_id from chat_conversa where cliente_id = p_cliente_id;
        if l_id is null then
            if l_ativo <> 'S' then
                raise_application_error(c_err_participante, 'Cliente inativo não recebe mensagens.');
            end if;
            select count(*) into l_pessoas
              from usuario
             where cliente_id = p_cliente_id
               and escritorio_id = pkg_ecloud_ctx.escritorio_id
               and perfil = 'CLIENTE'
               and ativo = 'S';
            if l_pessoas = 0 then
                raise_application_error(c_err_participante,
                    'Este cliente ainda não tem ninguém com acesso ao portal. '
                    || 'Cadastre uma pessoa do cliente (perfil Cliente) para conversar.');
            end if;
            begin
                insert into chat_conversa (tipo, cliente_id)
                values (c_tipo_cliente, p_cliente_id)
                returning conversa_id into l_id;
            exception
                when dup_val_on_index then
                    -- outra pessoa abriu ao mesmo tempo (o cliente ou um colega)
                    select max(conversa_id) into l_id from chat_conversa where cliente_id = p_cliente_id;
                    if l_id is null then
                        raise_application_error(c_err_permissao, 'Não foi possível abrir a conversa; tente de novo.');
                    end if;
            end;
        end if;

        -- quem abriu e as pessoas ativas do portal que ainda não estão (um só
        -- comando: MEMBROS é recalculado ao fim dele)
        insert into chat_participante (conversa_id, usuario_id, papel)
        select l_id, u.usuario_id, c_papel_membro
          from usuario u
         where u.escritorio_id = pkg_ecloud_ctx.escritorio_id
           and u.ativo = 'S'
           and (u.usuario_id = l_eu or (u.perfil = 'CLIENTE' and u.cliente_id = p_cliente_id))
           and not exists (select 1
                             from chat_participante p
                            where p.conversa_id = l_id
                              and p.usuario_id  = u.usuario_id);
        return l_id;
    end abrir_cliente;

    function minha_conversa return number is
        l_eu  number;
        l_cli number := pkg_ecloud_ctx.cliente_id;
        l_id  number;
    begin
        if not eh_portal then
            raise_application_error(c_err_permissao,
                'Esta é a conversa do portal; a equipe abre a do cliente pela lista de clientes do chat.');
        end if;
        l_eu := exigir_pessoa;

        select max(conversa_id) into l_id from chat_conversa where cliente_id = l_cli;   -- VPD: só a própria
        if l_id is null then
            begin
                insert into chat_conversa (tipo, cliente_id)
                values (c_tipo_cliente, l_cli)
                returning conversa_id into l_id;
            exception
                when dup_val_on_index then
                    select max(conversa_id) into l_id from chat_conversa where cliente_id = l_cli;
                    if l_id is null then
                        raise_application_error(c_err_permissao, 'Não foi possível abrir a conversa; tente de novo.');
                    end if;
            end;
        end if;
        garantir_participante(conversa(l_id), l_eu);
        return l_id;
    end minha_conversa;

    -- "Excluir para todos" (decisão do Daniel em 04/12/2026). A conversa
    -- some com mensagens e anexos (cascata) e participantes; não volta.
    procedure excluir_conversa(p_conversa_id in number) is
        l_eu    number := exigir_equipe;
        l_c     chat_conversa%rowtype := conversa(p_conversa_id);
        l_papel chat_participante.papel%type;
        l_ctx   pkg_ecloud_ctx.t_contexto;
    begin
        if l_c.tipo = c_tipo_grupo then
            if meu_papel(p_conversa_id, l_eu) <> c_papel_admin then
                raise_application_error(c_err_permissao, 'Só um administrador do grupo pode excluir o grupo.');
            end if;
        elsif l_c.tipo = c_tipo_direta then
            l_papel := meu_papel(p_conversa_id, l_eu);   -- uma das duas pessoas
        elsif not nvl(pkg_ecloud_ctx.tem_perfil('ADMINISTRADOR'), false) then
            raise_application_error(c_err_permissao,
                'Só o administrador do escritório pode excluir a conversa de um cliente.');
        end if;

        -- participantes e conversa só se apagam no contexto de sistema
        -- (triggers); mensagens e anexos vão em cascata com a conversa
        l_ctx := pkg_ecloud_ctx.guardar;
        pkg_ecloud_ctx.definir_contexto_sistema(l_c.escritorio_id);
        delete from chat_anexo where conversa_id = p_conversa_id and mensagem_id is null;
        delete from chat_participante where conversa_id = p_conversa_id;
        delete from chat_conversa where conversa_id = p_conversa_id;
        pkg_ecloud_ctx.restaurar(l_ctx);
    exception
        when others then
            if l_ctx.modo is not null then
                pkg_ecloud_ctx.restaurar(l_ctx);
            end if;
            raise;
    end excluir_conversa;

    procedure definir_preferencias(
        p_conversa_id in number,
        p_fixada      in varchar2 default null,
        p_silenciada  in varchar2 default null)
    is
        l_eu number := exigir_pessoa;
    begin
        if nvl(p_fixada, 'S') not in ('S', 'N') or nvl(p_silenciada, 'S') not in ('S', 'N') then
            raise_application_error(c_err_alteracao, 'Use S ou N para fixar e silenciar.');
        end if;
        garantir_participante(conversa(p_conversa_id), l_eu);
        update chat_participante
           set fixada     = nvl(p_fixada, fixada),
               silenciada = nvl(p_silenciada, silenciada)
         where conversa_id = p_conversa_id
           and usuario_id  = l_eu
           and saiu_em is null;
        if sql%rowcount = 0 then
            raise_application_error(c_err_permissao, 'Você não participa desta conversa.');
        end if;
    end definir_preferencias;

    ----------------------------------------------------------------------------
    -- Mensagens e anexos
    ----------------------------------------------------------------------------

    -- MIME padrão de cada extensão aceita.
    function mime_da_extensao(p_ext in varchar2) return varchar2 is
    begin
        return case p_ext
            when 'pdf'  then 'application/pdf'
            when 'png'  then 'image/png'
            when 'jpg'  then 'image/jpeg'
            when 'jpeg' then 'image/jpeg'
            when 'gif'  then 'image/gif'
            when 'webp' then 'image/webp'
            when 'txt'  then 'text/plain'
            when 'csv'  then 'text/csv'
            when 'xml'  then 'application/xml'
            when 'json' then 'application/json'
            when 'doc'  then 'application/msword'
            when 'docx' then 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
            when 'xls'  then 'application/vnd.ms-excel'
            when 'xlsx' then 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
            when 'ppt'  then 'application/vnd.ms-powerpoint'
            when 'pptx' then 'application/vnd.openxmlformats-officedocument.presentationml.presentation'
            when 'odt'  then 'application/vnd.oasis.opendocument.text'
            when 'ods'  then 'application/vnd.oasis.opendocument.spreadsheet'
            when 'zip'  then 'application/zip'
        end;
    end mime_da_extensao;

    -- O navegador manda variações (text/xml, application/x-zip-compressed,
    -- application/octet-stream...). Aceita a padrão, as variações conhecidas
    -- e o genérico; recusa o que contradiz a extensão (ex.: .pdf como
    -- text/html).
    function mime_aceito(p_ext in varchar2, p_mime in varchar2) return boolean is
        l_mime varchar2(255) := lower(trim(regexp_substr(p_mime, '^[^;]+')));
    begin
        return l_mime is null
            or l_mime = 'application/octet-stream'
            or l_mime = mime_da_extensao(p_ext)
            or (p_ext = 'xml'  and l_mime = 'text/xml')
            or (p_ext = 'csv'  and l_mime in ('application/vnd.ms-excel', 'text/plain', 'application/csv'))
            or (p_ext = 'zip'  and l_mime in ('application/x-zip-compressed', 'application/x-zip'))
            or (p_ext in ('jpg', 'jpeg') and l_mime = 'image/pjpeg')
            or (p_ext = 'json' and l_mime = 'text/json');
    end mime_aceito;

    function receber_anexo(
        p_conversa_id  in number,
        p_nome_arquivo in varchar2,
        p_mime_type    in varchar2,
        p_conteudo     in blob) return number
    is
        l_eu   number := exigir_pessoa;
        l_c    chat_conversa%rowtype := conversa(p_conversa_id);
        l_nome varchar2(4000) := trim(regexp_substr(p_nome_arquivo, '[^\\/]+$'));
        l_ext  varchar2(100);
        l_tam  number;
        l_id   number;
        l_mime chat_anexo.mime_type%type;
        l_sha  chat_anexo.sha256%type;
    begin
        if l_nome is null then
            raise_application_error(c_err_anexo, 'Arquivo sem nome.');
        end if;
        l_ext := lower(regexp_substr(l_nome, '\.([^.]+)$', 1, 1, null, 1));
        if l_ext is null
           or instr(',' || c_extensoes || ',', ',' || l_ext || ',') = 0 then
            raise_application_error(c_err_anexo,
                'Tipo de arquivo não aceito no chat. Aceitos: ' || replace(c_extensoes, ',', ', ') || '.');
        end if;
        if not mime_aceito(l_ext, p_mime_type) then
            raise_application_error(c_err_anexo, 'O conteúdo do arquivo não confere com a extensão .' || l_ext || '.');
        end if;

        l_tam := nvl(dbms_lob.getlength(p_conteudo), 0);
        if l_tam = 0 then
            raise_application_error(c_err_anexo, 'O arquivo está vazio.');
        elsif l_tam > c_max_anexo_bytes then
            raise_application_error(c_err_limite,
                'O arquivo tem ' || round(l_tam / 1048576, 1) || ' MiB; o limite do chat é '
                || round(c_max_anexo_bytes / 1048576) || ' MiB.');
        end if;
        if length(l_nome) > 255 then
            l_nome := substr(l_nome, 1, 250 - length(l_ext)) || '.' || l_ext;
        end if;
        garantir_participante(l_c, l_eu);

        -- função privada não entra em SQL (PLS-00231): calcula antes
        l_mime := mime_da_extensao(l_ext);
        l_sha  := rawtohex(dbms_crypto.hash(p_conteudo, dbms_crypto.hash_sh256));
        insert into chat_anexo (conversa_id, autor_usuario_id, nome_arquivo, mime_type, sha256, conteudo)
        values (l_c.conversa_id, l_eu, l_nome, l_mime, l_sha, p_conteudo)
        returning anexo_id into l_id;
        return l_id;
    end receber_anexo;

    procedure descartar_anexo(p_anexo_id in number) is
        l_eu number := exigir_pessoa;
    begin
        delete from chat_anexo
         where anexo_id = p_anexo_id
           and autor_usuario_id = l_eu
           and mensagem_id is null;
        if sql%rowcount = 0 then
            raise_application_error(c_err_anexo, 'Anexo não encontrado ou já enviado.');
        end if;
    end descartar_anexo;

    function enviar(
        p_conversa_id in number,
        p_texto       in clob,
        p_anexos      in apex_t_number default null,
        p_ref_cliente in varchar2      default null) return number
    is
        l_eu     number := exigir_pessoa;
        l_texto  clob := texto_limpo(p_texto);
        l_anexos apex_t_number;
        l_qtd    pls_integer;
        l_ok     number;
        l_id     number;
    begin
        -- reenvio do navegador (mesma referência): devolve a que já existe
        if p_ref_cliente is not null then
            select max(mensagem_id) into l_id
              from chat_mensagem
             where autor_usuario_id = l_eu
               and ref_cliente = p_ref_cliente;
            if l_id is not null then
                return l_id;
            end if;
        end if;

        -- conversa visível (o VPD tira a alheia) e, na CLIENTE, a equipe entra
        garantir_participante(conversa(p_conversa_id), l_eu);

        l_anexos := lista_limpa(p_anexos, null);
        l_qtd    := l_anexos.count;   -- método de coleção não entra em SQL (ORA-00984)
        if l_anexos.count > c_max_anexos_msg then
            raise_application_error(c_err_limite, 'Mande no máximo ' || c_max_anexos_msg || ' arquivos por mensagem.');
        end if;
        if l_texto is null and l_anexos.count = 0 then
            raise_application_error(c_err_vazia, 'Escreva uma mensagem ou anexe um arquivo.');
        end if;
        if l_anexos.count > 0 then
            select count(*) into l_ok
              from chat_anexo
             where anexo_id in (select column_value from table(l_anexos))
               and conversa_id = p_conversa_id
               and autor_usuario_id = l_eu
               and mensagem_id is null;
            if l_ok <> l_qtd then
                raise_application_error(c_err_anexo, 'Algum anexo não é seu, é de outra conversa ou já foi enviado.');
            end if;
        end if;

        begin
            insert into chat_mensagem (conversa_id, tipo, texto, qtd_anexos, ref_cliente)
            values (p_conversa_id, 'TEXTO', l_texto, l_qtd, p_ref_cliente)
            returning mensagem_id into l_id;
        exception
            when dup_val_on_index then
                select max(mensagem_id) into l_id
                  from chat_mensagem
                 where autor_usuario_id = l_eu
                   and ref_cliente = p_ref_cliente;
                return l_id;
        end;

        if l_anexos.count > 0 then
            update chat_anexo
               set mensagem_id = l_id
             where anexo_id in (select column_value from table(l_anexos));
        end if;
        return l_id;
    end enviar;

    -- Mensagem de quem está conectado, ainda não apagada.
    function minha_mensagem(p_mensagem_id in number, p_eu in number) return chat_mensagem%rowtype is
        l chat_mensagem%rowtype;
    begin
        begin
            select * into l from chat_mensagem where mensagem_id = p_mensagem_id;
        exception
            when no_data_found then
                raise_application_error(c_err_permissao, 'Mensagem não encontrada.');
        end;
        if l.tipo <> 'TEXTO' or nvl(l.autor_usuario_id, -1) <> p_eu then
            raise_application_error(c_err_permissao, 'Só quem escreveu pode mudar a mensagem.');
        end if;
        return l;
    end minha_mensagem;

    procedure editar(p_mensagem_id in number, p_texto in clob) is
        l_eu    number := exigir_pessoa;
        l_m     chat_mensagem%rowtype := minha_mensagem(p_mensagem_id, l_eu);
        l_texto clob;
    begin
        if l_m.apagada_em is not null then
            raise_application_error(c_err_alteracao, 'Mensagem apagada não pode ser editada.');
        elsif l_m.criado_em < systimestamp - numtodsinterval(c_editar_minutos, 'MINUTE') then
            raise_application_error(c_err_alteracao,
                'A mensagem só pode ser editada até ' || c_editar_minutos || ' minutos depois do envio.');
        end if;
        l_texto := texto_limpo(p_texto);
        if l_texto is null then
            raise_application_error(c_err_vazia, 'Para tirar a mensagem use "Apagar".');
        end if;
        update chat_mensagem
           set texto = l_texto, editada_em = systimestamp
         where mensagem_id = p_mensagem_id;
    end editar;

    procedure apagar(p_mensagem_id in number) is
        l_eu number := exigir_pessoa;
        l_m  chat_mensagem%rowtype := minha_mensagem(p_mensagem_id, l_eu);
    begin
        if l_m.apagada_em is not null then
            return;
        end if;
        delete from chat_anexo where mensagem_id = p_mensagem_id;
        update chat_mensagem
           set texto = null, qtd_anexos = 0, apagada_em = systimestamp
         where mensagem_id = p_mensagem_id;
    end apagar;

    ----------------------------------------------------------------------------
    -- Entrega, leitura e presença
    ----------------------------------------------------------------------------

    procedure marcar_entregue is
        l_eu number := exigir_pessoa;
    begin
        update chat_participante p
           set p.ultima_entregue_seq = (select c.ultima_seq from chat_conversa c where c.conversa_id = p.conversa_id)
         where p.usuario_id = l_eu
           and p.saiu_em is null
           and p.ultima_entregue_seq < (select c.ultima_seq from chat_conversa c where c.conversa_id = p.conversa_id);
    end marcar_entregue;

    procedure marcar_lida(p_conversa_id in number, p_ate_seq in number default null) is
        l_eu  number := exigir_pessoa;
        l_c   chat_conversa%rowtype := conversa(p_conversa_id);
        l_ate number := least(nvl(p_ate_seq, l_c.ultima_seq), l_c.ultima_seq);
    begin
        garantir_participante(l_c, l_eu);
        update chat_participante
           set ultima_lida_seq = l_ate
         where conversa_id = p_conversa_id
           and usuario_id  = l_eu
           and saiu_em is null
           and ultima_lida_seq < l_ate;
    end marcar_lida;

    procedure registrar_presenca is
        l_eu number := exigir_pessoa;
    begin
        merge into chat_presenca d
        using (select l_eu usuario_id from dual) o
           on (d.usuario_id = o.usuario_id)
         when matched then
            update set d.ultimo_sinal_em = systimestamp
         when not matched then
            insert (usuario_id) values (o.usuario_id);
    end registrar_presenca;

    -- Internas: o que passou da leitura da própria pessoa. CLIENTE (caixa
    -- comum): o que passou da leitura mais adiantada do próprio lado, mesmo
    -- sem participar ainda (a equipe toda vê a conversa do cliente).
    function nao_lidas return number is
        l_eu   number := exigir_pessoa;
        l_lado varchar2(10) := meu_lado;
        l_qtd  number;
    begin
        select nvl(sum(greatest(c.ultima_seq
                                - case when c.tipo = c_tipo_cliente then
                                           (select nvl(max(px.ultima_lida_seq), 0)
                                              from chat_participante px
                                             where px.conversa_id = c.conversa_id
                                               and px.lado = l_lado
                                               and px.saiu_em is null)
                                       else p.ultima_lida_seq end, 0)), 0)
          into l_qtd
          from chat_conversa c
          left join chat_participante p
            on p.conversa_id = c.conversa_id
           and p.usuario_id  = l_eu
           and p.saiu_em is null
         where (p.usuario_id is not null or c.tipo = c_tipo_cliente)
           and nvl(p.silenciada, 'N') = 'N';
        return l_qtd;
    end nao_lidas;

    ----------------------------------------------------------------------------
    -- JSON
    ----------------------------------------------------------------------------

    function conversas_json(
        p_filtro in varchar2 default c_filtro_todas,
        p_busca  in varchar2 default null) return clob
    is
        l_eu     number := exigir_equipe;
        l_filtro varchar2(10) := upper(nvl(p_filtro, c_filtro_todas));
        l_busca  varchar2(400) := normalizar(substr(trim(p_busca), 1, 100));
        l_json   clob;
    begin
        if l_filtro not in (c_filtro_todas, c_filtro_nao_lidas, c_filtro_grupos, c_filtro_clientes) then
            raise_application_error(c_err_alteracao, 'Filtro desconhecido: ' || p_filtro);
        end if;

        -- internas em que participa + todas as CLIENTE do escritório (caixa
        -- comum: aparecem mesmo antes de a pessoa entrar como participante)
        with base as (
            select c.conversa_id, c.tipo, c.titulo, c.ultima_seq, c.criado_em, c.cliente_id,
                   coalesce(c.ultima_mensagem_em, c.criado_em) as ordem_em,
                   nvl(p.fixada, 'N') as fixada, nvl(p.silenciada, 'N') as silenciada, p.papel,
                   greatest(c.ultima_seq
                            - case when c.tipo = c_tipo_cliente then
                                       (select nvl(max(px.ultima_lida_seq), 0)
                                          from chat_participante px
                                         where px.conversa_id = c.conversa_id
                                           and px.lado = c_lado_equipe
                                           and px.saiu_em is null)
                                   else p.ultima_lida_seq end, 0) as nao_lidas,
                   (select p2.usuario_id
                      from chat_participante p2
                     where p2.conversa_id = c.conversa_id
                       and p2.usuario_id <> l_eu
                       and c.tipo = c_tipo_direta
                     fetch first 1 row only) as outro_id,
                   (select count(*)
                      from chat_participante p3
                     where p3.conversa_id = c.conversa_id
                       and p3.saiu_em is null) as qtd_membros
              from chat_conversa c
              left join chat_participante p
                on p.conversa_id = c.conversa_id
               and p.usuario_id  = l_eu
               and p.saiu_em is null
             where p.usuario_id is not null
                or c.tipo = c_tipo_cliente
        ),
        com_nome as (
            select b.*,
                   case b.tipo when c_tipo_grupo   then b.titulo
                               when c_tipo_cliente then cl.razao_social
                               else u.nome end as nome_exibido,
                   case b.tipo when c_tipo_grupo   then b.qtd_membros || ' pessoas'
                               when c_tipo_cliente then 'Cliente'
                               else nvl(u.cargo, initcap(u.perfil)) end as cargo,
                   -- conversa CLIENTE: online se alguém do cliente deu sinal
                   case when b.tipo = c_tipo_cliente then
                            (select case when count(*) > 0 then 'S' else 'N' end
                               from chat_participante pc
                               join chat_presenca pr on pr.usuario_id = pc.usuario_id
                              where pc.conversa_id = b.conversa_id
                                and pc.lado = c_lado_cliente
                                and pc.saiu_em is null
                                and pr.ultimo_sinal_em > systimestamp - numtodsinterval(c_online_segundos, 'SECOND'))
                   end as online_cliente,
                   m.mensagem_id, m.seq as m_seq, m.tipo as m_tipo, m.autor_usuario_id as m_autor,
                   m.apagada_em as m_apagada, m.qtd_anexos as m_anexos, m.criado_em as m_em,
                   coalesce(m.autor_nome, ua.nome) as m_autor_nome,
                   case when m.apagada_em is null then dbms_lob.substr(m.texto, 120, 1) end as m_texto
              from base b
              left join usuario u on u.usuario_id = b.outro_id
              left join cliente cl on cl.cliente_id = b.cliente_id
              left join chat_mensagem m
                on m.conversa_id = b.conversa_id
               and m.seq = b.ultima_seq
              left join usuario ua on ua.usuario_id = m.autor_usuario_id
        )
        select json_arrayagg(
                   json_object(
                       'id'         value conversa_id,
                       'tipo'       value tipo,
                       'titulo'     value nome_exibido,
                       'iniciais'   value pkg_ecloud_chat.iniciais(nome_exibido),
                       'cargo'      value cargo,
                       'online'     value case when outro_id is not null then pkg_ecloud_chat.esta_online(outro_id)
                                                else online_cliente end,
                       'usuarioId'  value outro_id,
                       'clienteId'  value cliente_id,
                       'papel'      value papel,
                       'fixada'     value fixada,
                       'silenciada' value silenciada,
                       'naoLidas'   value nao_lidas,
                       'ultima'     value case when mensagem_id is not null then
                                          json_object(
                                              'seq'     value m_seq,
                                              'tipo'    value m_tipo,
                                              'texto'   value m_texto,
                                              'autor'   value case when m_autor = l_eu then 'Você'
                                                                   else regexp_substr(m_autor_nome, '^\S+') end,
                                              'autorId' value m_autor,
                                              'apagada' value case when m_apagada is not null then 'S' else 'N' end,
                                              'anexos'  value m_anexos,
                                              'em'      value pkg_ecloud_chat.iso(m_em))
                                          end format json
                       absent on null returning clob)
                   order by case fixada when 'S' then 0 else 1 end, ordem_em desc, conversa_id desc
                   returning clob)
          into l_json
          from com_nome
         where (l_filtro <> c_filtro_nao_lidas or nao_lidas > 0)
           and (l_filtro <> c_filtro_grupos or tipo = c_tipo_grupo)
           and (l_filtro <> c_filtro_clientes or tipo = c_tipo_cliente)
           and (l_busca is null
                or instr(pkg_ecloud_chat.normalizar(nome_exibido), l_busca) > 0
                or exists (select 1
                             from chat_mensagem mb
                            where mb.conversa_id = com_nome.conversa_id
                              and mb.apagada_em is null
                              and mb.tipo = 'TEXTO'
                              and instr(pkg_ecloud_chat.normalizar(dbms_lob.substr(mb.texto, c_max_busca, 1)), l_busca) > 0));

        return nvl(l_json, to_clob('[]'));
    end conversas_json;

    function mensagens_json(
        p_conversa_id in number,
        p_desde_seq   in number default 0,
        p_antes_seq   in number default null) return clob
    is
        l_eu   number := exigir_pessoa;
        l_c    chat_conversa%rowtype := conversa(p_conversa_id);
        l_de   number;
        l_ate  number;
        l_json clob;
    begin
        -- faixa de SEQ: rolar para cima, carga inicial ou só as novas
        if p_antes_seq is not null then
            l_ate := p_antes_seq - 1;
            l_de  := greatest(l_ate - c_pagina_mensagens + 1, 1);
        elsif nvl(p_desde_seq, 0) <= 0 then
            l_ate := l_c.ultima_seq;
            l_de  := greatest(l_ate - c_pagina_mensagens + 1, 1);
        else
            l_de  := p_desde_seq + 1;
            l_ate := least(l_c.ultima_seq, p_desde_seq + 500);
        end if;

        select json_arrayagg(
                   json_object(
                       'id'       value m.mensagem_id,
                       'seq'      value m.seq,
                       'tipo'     value m.tipo,
                       'autorId'  value m.autor_usuario_id,
                       -- AUTOR_NOME: o portal não lê USUARIO da equipe (VPD)
                       'autor'    value coalesce(m.autor_nome, u.nome),
                       'iniciais' value pkg_ecloud_chat.iniciais(coalesce(m.autor_nome, u.nome)),
                       'lado'     value (select px.lado
                                           from chat_participante px
                                          where px.conversa_id = m.conversa_id
                                            and px.usuario_id  = m.autor_usuario_id),
                       'meu'      value case when m.autor_usuario_id = l_eu then 'S' else 'N' end,
                       'texto'    value case when m.apagada_em is null then m.texto end,
                       'em'       value pkg_ecloud_chat.iso(m.criado_em),
                       'editada'  value case when m.editada_em is not null then 'S' else 'N' end,
                       'apagada'  value case when m.apagada_em is not null then 'S' else 'N' end,
                       'anexos'   value (select json_arrayagg(
                                                    json_object(
                                                        'id'      value a.anexo_id,
                                                        'nome'    value a.nome_arquivo,
                                                        'mime'    value a.mime_type,
                                                        'tamanho' value a.tamanho)
                                                    order by a.anexo_id
                                                    returning clob)
                                           from chat_anexo a
                                          where a.mensagem_id = m.mensagem_id
                                            and a.conversa_id = m.conversa_id) format json
                       absent on null returning clob)
                   order by m.seq
                   returning clob)
          into l_json
          from chat_mensagem m
          left join usuario u on u.usuario_id = m.autor_usuario_id
         where m.conversa_id = p_conversa_id
           and m.seq between l_de and l_ate;

        return nvl(l_json, to_clob('[]'));
    end mensagens_json;

    function usuarios_json(p_busca in varchar2 default null) return clob is
        l_eu    number := exigir_equipe;
        l_busca varchar2(400) := normalizar(substr(trim(p_busca), 1, 100));
        l_json  clob;
    begin
        select json_arrayagg(
                   json_object(
                       'usuarioId' value u.usuario_id,
                       'nome'      value u.nome,
                       'iniciais'  value pkg_ecloud_chat.iniciais(u.nome),
                       'cargo'     value u.cargo,
                       'perfil'    value u.perfil,
                       'online'    value pkg_ecloud_chat.esta_online(u.usuario_id)
                       absent on null returning clob)
                   order by u.nome
                   returning clob)
          into l_json
          from usuario u
         where u.escritorio_id = pkg_ecloud_ctx.escritorio_id
           and u.ativo = 'S'
           and u.perfil <> 'CLIENTE'
           and u.usuario_id <> l_eu
           and (l_busca is null
                or instr(pkg_ecloud_chat.normalizar(u.nome), l_busca) > 0
                or instr(pkg_ecloud_chat.normalizar(u.cargo), l_busca) > 0);
        return nvl(l_json, to_clob('[]'));
    end usuarios_json;

    -- Clientes ativos do escritório para "nova conversa > cliente". Quem
    -- ainda não tem pessoa ativa no portal vem com pessoas = 0 (a tela mostra
    -- o cliente desabilitado e explica; ABRIR_CLIENTE recusa com -20223).
    function clientes_json(p_busca in varchar2 default null) return clob is
        l_eu    number := exigir_equipe;
        l_busca varchar2(400) := normalizar(substr(trim(p_busca), 1, 100));
        l_cnpj  varchar2(100) := upper(regexp_replace(substr(p_busca, 1, 100), '[^0-9A-Za-z]'));
        l_json  clob;
    begin
        select json_arrayagg(
                   json_object(
                       'clienteId'  value cliente_id,
                       'nome'       value razao_social,
                       'fantasia'   value nome_fantasia,
                       'iniciais'   value pkg_ecloud_chat.iniciais(razao_social),
                       'cnpj'       value cnpj,
                       'conversaId' value conversa_id,
                       'pessoas'    value pessoas,
                       'online'     value cliente_online
                       absent on null returning clob)
                   order by razao_social, cliente_id
                   returning clob)
          into l_json
          from (select cl.cliente_id, cl.razao_social, cl.nome_fantasia, cl.cnpj, c.conversa_id,
                       (select count(*)
                          from usuario u
                         where u.cliente_id = cl.cliente_id
                           and u.perfil = 'CLIENTE'
                           and u.ativo = 'S') as pessoas,
                       -- alias não pode ser ONLINE: palavra reservada no 23ai/26ai (ORA-00936)
                       (select case when count(*) > 0 then 'S' else 'N' end
                          from usuario u
                          join chat_presenca pr on pr.usuario_id = u.usuario_id
                         where u.cliente_id = cl.cliente_id
                           and u.perfil = 'CLIENTE'
                           and u.ativo = 'S'
                           and pr.ultimo_sinal_em > systimestamp - numtodsinterval(c_online_segundos, 'SECOND')) as cliente_online
                  from cliente cl
                  left join chat_conversa c on c.cliente_id = cl.cliente_id
                 where cl.escritorio_id = pkg_ecloud_ctx.escritorio_id
                   and cl.ativo = 'S'
                   and (l_busca is null
                        or instr(pkg_ecloud_chat.normalizar(cl.razao_social), l_busca) > 0
                        or instr(pkg_ecloud_chat.normalizar(cl.nome_fantasia), l_busca) > 0
                        or (length(l_cnpj) >= 3 and instr(cl.cnpj, l_cnpj) > 0))
                 order by cl.razao_social, cl.cliente_id
                 fetch first 200 rows only);
        return nvl(l_json, to_clob('[]'));
    end clientes_json;

    function sincronizar(
        p_conversa_id in number   default null,
        p_desde_seq   in number   default 0,
        p_visivel     in varchar2 default 'S',
        p_lista       in varchar2 default 'S') return clob
    is
        l_eu       number := exigir_pessoa;
        l_portal   boolean := eh_portal;
        l_lado     varchar2(10) := meu_lado;
        l_c        chat_conversa%rowtype;
        l_json     json_object_t := json_object_t();
        l_leitura  json_object_t := json_object_t();
        l_entregue number;
        l_lida     number;
        l_part     clob;
        l_titulo   varchar2(200);
    begin
        registrar_presenca;

        if p_conversa_id is not null then
            l_c := conversa(p_conversa_id);
            garantir_participante(l_c, l_eu);   -- antes da entrega: a equipe entra na CLIENTE
        end if;
        marcar_entregue;
        if p_conversa_id is not null and p_visivel = 'S' then
            marcar_lida(p_conversa_id);
        end if;

        l_json.put('agora', iso(systimestamp));
        l_json.put('naoLidas', nao_lidas);

        -- lista de conversas: só a equipe (o portal tem uma conversa só)
        if nvl(p_lista, 'S') = 'S' and not l_portal then
            l_json.put('conversas', json_array_t(conversas_json));
        end if;

        if p_conversa_id is not null then
            l_json.put('mensagens', json_array_t(mensagens_json(p_conversa_id, p_desde_seq)));

            if l_c.tipo = c_tipo_cliente then
                -- dois lados: a marca mais adiantada de quem está do outro lado
                select nvl(max(ultima_entregue_seq), 0), nvl(max(ultima_lida_seq), 0)
                  into l_entregue, l_lida
                  from chat_participante
                 where conversa_id = p_conversa_id
                   and lado <> l_lado
                   and saiu_em is null;
            else
                -- internas: o menor ponto de entrega e de leitura dos outros
                select nvl(min(ultima_entregue_seq), 0), nvl(min(ultima_lida_seq), 0)
                  into l_entregue, l_lida
                  from chat_participante
                 where conversa_id = p_conversa_id
                   and usuario_id <> l_eu
                   and saiu_em is null;
            end if;
            l_leitura.put('entregueAte', l_entregue);
            l_leitura.put('lidaAte', l_lida);
            l_json.put('leitura', l_leitura);

            if l_portal then
                -- o portal não lê USUARIO da equipe: título = nome do escritório
                select nvl(nome_fantasia, razao_social) into l_titulo
                  from escritorio
                 where escritorio_id = l_c.escritorio_id;
                l_json.put('titulo', l_titulo);
                l_json.put('participantes', json_array_t('[]'));
            else
                select json_arrayagg(
                           json_object(
                               'usuarioId' value u.usuario_id,
                               'nome'      value u.nome,
                               'iniciais'  value pkg_ecloud_chat.iniciais(u.nome),
                               'cargo'     value case when p.lado = c_lado_cliente then 'Cliente'
                                                      else nvl(u.cargo, initcap(u.perfil)) end,
                               'papel'     value p.papel,
                               'lado'      value p.lado,
                               'online'    value pkg_ecloud_chat.esta_online(u.usuario_id)
                               absent on null returning clob)
                           order by p.lado desc, u.nome
                           returning clob)
                  into l_part
                  from chat_participante p
                  join usuario u on u.usuario_id = p.usuario_id
                 where p.conversa_id = p_conversa_id
                   and p.usuario_id <> l_eu
                   and p.saiu_em is null;
                l_json.put('participantes', json_array_t(nvl(l_part, to_clob('[]'))));
            end if;
        end if;

        return l_json.to_clob;
    end sincronizar;

    ----------------------------------------------------------------------------
    -- Download e manutenção
    ----------------------------------------------------------------------------

    -- filename* do Content-Disposition (RFC 5987): UTF-8 com %XX.
    function rfc5987(p_nome in varchar2) return varchar2 is
        l_raw raw(2000) := utl_i18n.string_to_raw(substr(p_nome, 1, 255), 'AL32UTF8');
        l_hex varchar2(2);
        l_out varchar2(4000);
        l_b   pls_integer;
    begin
        for i in 1 .. nvl(utl_raw.length(l_raw), 0) loop
            l_hex := rawtohex(utl_raw.substr(l_raw, i, 1));
            l_b   := to_number(l_hex, 'XX');
            if (l_b between 48 and 57) or (l_b between 65 and 90) or (l_b between 97 and 122)
               or l_b in (45, 46, 95, 126) then        -- 0-9 A-Z a-z - . _ ~
                l_out := l_out || chr(l_b);
            else
                l_out := l_out || '%' || l_hex;
            end if;
        end loop;
        return l_out;
    end rfc5987;

    procedure baixar_anexo(p_anexo_id in number, p_inline in varchar2 default 'N') is
        l_eu     number := exigir_pessoa;
        l_nome   chat_anexo.nome_arquivo%type;
        l_mime   chat_anexo.mime_type%type;
        l_tam    chat_anexo.tamanho%type;
        l_blob   blob;
        l_inline boolean;
        l_ascii  varchar2(300);
    begin
        begin
            -- só anexo já enviado, ou pendente do próprio autor (VPD faz o resto)
            select nome_arquivo, mime_type, tamanho, conteudo
              into l_nome, l_mime, l_tam, l_blob
              from chat_anexo
             where anexo_id = p_anexo_id
               and (mensagem_id is not null or autor_usuario_id = l_eu);
        exception
            when no_data_found then
                owa_util.status_line(404, 'Not Found', true);
                apex_application.stop_apex_engine;
        end;

        l_inline := p_inline = 'S'
                and l_mime in ('application/pdf', 'image/png', 'image/jpeg', 'image/gif', 'image/webp');
        l_ascii  := regexp_replace(convert(l_nome, 'US7ASCII'), '["\\;?]', '_');

        sys.htp.init;
        owa_util.mime_header(l_mime, false);
        sys.htp.p('Content-Length: ' || l_tam);
        sys.htp.p('Content-Disposition: ' || case when l_inline then 'inline' else 'attachment' end
                  || '; filename="' || l_ascii || '"; filename*=UTF-8''''' || rfc5987(l_nome));
        sys.htp.p('Cache-Control: private, no-store');
        sys.htp.p('X-Content-Type-Options: nosniff');
        owa_util.http_header_close;
        wpg_docload.download_file(l_blob);
        apex_application.stop_apex_engine;
    end baixar_anexo;

    function expurgar(
        p_escritorio_id in number  default null,
        p_commit        in boolean default true) return number
    is
        l_ctx pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_qtd number;
    begin
        if not sistema and not nvl(pkg_ecloud_ctx.is_admin_plataforma, false)
           and pkg_ecloud_ctx.modo is not null then
            raise_application_error(c_err_permissao, 'Só o job limpa o chat.');
        end if;
        pkg_ecloud_ctx.definir_contexto_sistema(p_escritorio_id);

        delete from chat_anexo
         where mensagem_id is null
           and criado_em < systimestamp - numtodsinterval(c_pendente_horas, 'HOUR')
           and (p_escritorio_id is null or escritorio_id = p_escritorio_id);
        l_qtd := sql%rowcount;

        delete from chat_presenca
         where ultimo_sinal_em < systimestamp - numtodsinterval(30, 'DAY')
           and (p_escritorio_id is null or escritorio_id = p_escritorio_id);

        pkg_ecloud_ctx.restaurar(l_ctx);
        if p_commit then
            commit;
        end if;
        return l_qtd;
    exception
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end expurgar;

    procedure criar_jobs is
        e_nao_existe exception;
        pragma exception_init(e_nao_existe, -27475);
    begin
        begin
            dbms_scheduler.drop_job(job_name => c_job_expurgo, force => true);
        exception
            when e_nao_existe then null;
        end;
        dbms_scheduler.create_job(
            job_name        => c_job_expurgo,
            job_type        => 'PLSQL_BLOCK',
            job_action      => 'declare n number; begin n := pkg_ecloud_chat.expurgar; end;',
            repeat_interval => 'FREQ=DAILY;BYHOUR=3;BYMINUTE=0',
            enabled         => true,
            comments        => 'Ecloud: apaga anexos do chat enviados e não usados (24 h) e presenças antigas');
    end criar_jobs;
end pkg_ecloud_chat;
/
