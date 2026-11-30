--------------------------------------------------------------------------------
-- 06g_pacotes_body_protocolo.sql
-- Bodies do módulo Protocolo (specs em 03g_pacotes_spec_protocolo.sql).
-- Chamado por 06_pacotes_body.sql (depois do 06f). Regras em
-- docs/10-protocolo.md; contrato do Worker de mídia em
-- docs/contratos/openapi-midia.json; Z-API em docs/contratos/openapi-zapi.json.
--
-- Contexto: o mesmo código atende o escritório, o perfil CLIENTE e o link
-- mágico. As gravações de negócio rodam no contexto de quem chamou (VPD e
-- triggers do 01g conferem). Três coisas rodam por um instante no contexto de
-- sistema do escritório e voltam ao de antes com PKG_ECLOUD_CTX.guardar/
-- restaurar (inclusive em erro):
--   * as chamadas HTTP (o log RTC_CHAMADA_LOG é fechado para o portal);
--   * a leitura dos destinatários e a gravação da fila de avisos;
--   * a leitura de contas do escritório pedida pelo portal (responsável).
--
-- Nenhuma rotina de ação faz commit (o APEX faz no fim do processo); só os
-- jobs (PROCESSAR_FILA e REVISAR_PRAZOS) fazem.
--
-- Ordem: PKG_ECLOUD_PORTAL, PKG_ECLOUD_PROTOCOLO_ARQUIVO,
--        PKG_ECLOUD_PROTOCOLO_NOTIF, PKG_ECLOUD_PROTOCOLO.
-- Idempotente (CREATE OR REPLACE).
--------------------------------------------------------------------------------
set define off

--------------------------------------------------------------------------------
-- PKG_ECLOUD_PORTAL
--------------------------------------------------------------------------------
create or replace package body pkg_ecloud_portal
as
    g_ultimo_link_id number;

    function sistema return boolean is
    begin
        return nvl(pkg_ecloud_ctx.is_sistema, false);
    end sistema;

    function portal return boolean is
    begin
        return nvl(pkg_ecloud_ctx.is_portal, false);
    end portal;

    -- RTC_CONFIG PROTOCOLO_APP_URL sem a barra final (nula se não configurada).
    function url_base return varchar2 is
    begin
        return rtrim(trim(pkg_rtc_config.valor(pkg_rtc_config.c_protocolo_app_url, false)), '/');
    end url_base;

    function link_dias return number is
        l_dias number;
    begin
        l_dias := pkg_rtc_config.valor_numero(pkg_rtc_config.c_protocolo_link_dias, false);
        return case when l_dias between 1 and 90 then l_dias else c_link_dias_padrao end;
    exception
        when others then
            return c_link_dias_padrao;
    end link_dias;

    -- Só o escritório (ADMINISTRADOR ou CONTADOR), o admin da plataforma e o
    -- sistema cuidam das pessoas do portal.
    procedure exigir_gestor is
    begin
        if portal
           or not (sistema
                   or nvl(pkg_ecloud_ctx.is_admin_plataforma, false)
                   or pkg_ecloud_ctx.tem_perfil(pkg_ecloud_ctx.c_perfil_admin || ',' || pkg_ecloud_ctx.c_perfil_contador)) then
            raise_application_error(c_err_nao_permitido,
                'Só o administrador ou o contador do escritório cuida do acesso ao portal.');
        end if;
    end exigir_gestor;

    procedure exigir_sim_nao(p_valor in varchar2, p_campo in varchar2) is
    begin
        if p_valor is null or p_valor not in ('S', 'N') then
            raise_application_error(c_err_pessoa, 'Valor inválido para ' || p_campo || ' (use S ou N).');
        end if;
    end exigir_sim_nao;

    -- Celular só com dígitos. WhatsApp exige celular brasileiro válido.
    function celular_valido(p_celular in varchar2, p_whatsapp in varchar2) return varchar2 is
        l_dig varchar2(40) := regexp_replace(p_celular, '[^0-9]', '');
    begin
        if l_dig is null then
            if p_whatsapp = 'S' then
                raise_application_error(c_err_pessoa, 'Informe o celular com DDD para receber os avisos pelo WhatsApp.');
            end if;
            return null;
        end if;
        if pkg_zapi_api.telefone_whatsapp(l_dig) is null then
            raise_application_error(c_err_pessoa, 'Celular inválido. Informe o DDD e os 9 dígitos (ex.: 11 99999-0000).');
        end if;
        return substr(l_dig, 1, 20);
    end celular_valido;

    -- Link da primeira senha (página 112). Numa requisição do APEX usa
    -- APEX_PAGE.GET_URL; fora dela (testes, scripts) PROTOCOLO_APP_URL + alias.
    -- A sessão (APP_SESSION) decide, não G_FLOW_ID: uma sessão do SQLcl pode
    -- ter G_FLOW_ID preenchido sem requisição, e o GET_URL sai sem o host.
    function url_senha(p_token in varchar2) return varchar2 is
        l_base varchar2(1000);
    begin
        if sys_context('APEX$SESSION', 'APP_SESSION') is not null then
            return apex_page.get_url(
                p_page         => 112,
                p_session      => 0,
                p_clear_cache  => '112',
                p_items        => 'P112_TOKEN',
                p_values       => p_token,
                p_absolute_url => true);
        end if;
        l_base := url_base;
        if l_base is null then
            raise_application_error(c_err_pessoa,
                'Configure RTC_CONFIG PROTOCOLO_APP_URL para mandar convites fora do APEX.');
        end if;
        return l_base || '/' || c_alias_senha || '?p112_token=' || p_token;
    end url_senha;

    -- Gera o token da primeira senha e manda o convite. Quem chama já
    -- conferiu a permissão (o token é gerado no contexto de sistema porque o
    -- CONTADOR não gera token pelas regras de PKG_ECLOUD_AUTH).
    procedure enviar_convite(p_usuario_id in number) is
        l_ctx        pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_nome       usuario.nome%type;
        l_email      usuario.email%type;
        l_perfil     usuario.perfil%type;
        l_ativo      usuario.ativo%type;
        l_escritorio varchar2(150);
        l_cliente    varchar2(150);
        l_token      varchar2(64);
        l_url        varchar2(4000);
        l_campos     clob;
        l_mail       number;
    begin
        pkg_ecloud_ctx.definir_contexto_sistema;
        select u.nome, u.email, u.perfil, u.ativo,
               coalesce(e.nome_fantasia, e.razao_social),
               coalesce(c.nome_fantasia, c.razao_social)
          into l_nome, l_email, l_perfil, l_ativo, l_escritorio, l_cliente
          from usuario u
          join escritorio e on e.escritorio_id = u.escritorio_id
          left join cliente c on c.cliente_id = u.cliente_id
         where u.usuario_id = p_usuario_id;
        if l_perfil <> pkg_ecloud_ctx.c_perfil_cliente or l_ativo <> 'S' then
            raise_application_error(c_err_pessoa, 'Só pessoas ativas do portal recebem o convite.');
        end if;
        l_token := pkg_ecloud_auth.gerar_token_definicao(p_usuario_id);
        pkg_ecloud_ctx.restaurar(l_ctx);

        l_url := url_senha(l_token);   -- função privada: fora do SQL (PLS-00231)
        select json_object('NOME'       value l_nome,
                           'ESCRITORIO' value l_escritorio,
                           'CLIENTE'    value l_cliente,
                           'USUARIO'    value lower(l_email),
                           'VALIDADE'   value to_char(pkg_ecloud_auth.c_definir_dias),
                           'URL'        value l_url
                           returning clob)
          into l_campos
          from dual;
        l_mail := pkg_ecloud_protocolo_notif.enviar_email(c_template_convite, l_email, l_campos);
        if l_mail is not null then
            begin
                apex_mail.push_queue;
            exception
                when others then
                    -- fica na fila do APEX_MAIL, que tenta de novo sozinha
                    apex_debug.error('Fila do APEX_MAIL não enviada agora: %s', sqlerrm);
            end;
        end if;
    exception
        when no_data_found then
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise_application_error(c_err_nao_permitido, 'Pessoa do portal não encontrada.');
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end enviar_convite;

    function convidar(
        p_cliente_id          in number,
        p_nome                in varchar2,
        p_email               in varchar2,
        p_celular             in varchar2 default null,
        p_notificar_whatsapp  in varchar2 default 'N') return number
    is
        l_ctx     pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_email   varchar2(255) := lower(trim(p_email));
        l_whats   varchar2(1)   := nvl(upper(trim(p_notificar_whatsapp)), 'N');
        l_celular varchar2(20);
        l_esc     cliente.escritorio_id%type;
        l_ativo   cliente.ativo%type;
        l_existe  number;
        l_id      number;
    begin
        exigir_gestor;
        if trim(p_nome) is null then
            raise_application_error(c_err_pessoa, 'Informe o nome da pessoa.');
        end if;
        if l_email is null or length(l_email) > 255
           or not regexp_like(l_email, '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$') then
            raise_application_error(c_err_pessoa, 'Informe um e-mail válido.');
        end if;
        exigir_sim_nao(l_whats, 'avisos pelo WhatsApp');
        l_celular := celular_valido(p_celular, l_whats);

        -- VPD: o escritório só enxerga os seus clientes
        begin
            select escritorio_id, ativo into l_esc, l_ativo
              from cliente
             where cliente_id = p_cliente_id;
        exception
            when no_data_found then
                raise_application_error(c_err_pessoa, 'Cliente não encontrado neste escritório.');
        end;
        if l_ativo <> 'S' then
            raise_application_error(c_err_pessoa, 'O cliente está inativo. Reative o cadastro antes de convidar.');
        end if;

        -- o e-mail é o login: único na plataforma inteira
        pkg_ecloud_ctx.definir_contexto_sistema;
        select count(*) into l_existe from usuario where username = upper(l_email);
        pkg_ecloud_ctx.restaurar(l_ctx);
        if l_existe > 0 then
            raise_application_error(c_err_pessoa, 'Este e-mail já tem acesso ao Ecloud. Use outro e-mail.');
        end if;

        insert into usuario (escritorio_id, username, nome, email, perfil, cliente_id,
                             celular, notificar_email, notificar_whatsapp)
        values (l_esc, upper(l_email), substr(trim(p_nome), 1, 150), l_email,
                pkg_ecloud_ctx.c_perfil_cliente, p_cliente_id, l_celular, 'S', l_whats)
        returning usuario_id into l_id;

        enviar_convite(l_id);
        return l_id;
    exception
        when dup_val_on_index then
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise_application_error(c_err_pessoa, 'Este e-mail já tem acesso ao Ecloud. Use outro e-mail.');
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end convidar;

    procedure reenviar_convite(p_usuario_id in number) is
        l_perfil usuario.perfil%type;
    begin
        exigir_gestor;
        begin
            -- VPD: só as pessoas do próprio escritório
            select perfil into l_perfil from usuario where usuario_id = p_usuario_id;
        exception
            when no_data_found then
                raise_application_error(c_err_nao_permitido, 'Pessoa do portal não encontrada.');
        end;
        if l_perfil <> pkg_ecloud_ctx.c_perfil_cliente then
            raise_application_error(c_err_nao_permitido, 'O convite do portal é só para pessoas do cliente.');
        end if;
        enviar_convite(p_usuario_id);
    end reenviar_convite;

    procedure definir_ativo(p_usuario_id in number, p_ativo in varchar2) is
        l_ativo varchar2(1) := upper(trim(p_ativo));
    begin
        exigir_gestor;
        exigir_sim_nao(l_ativo, 'ativo');
        update usuario
           set ativo = l_ativo
         where usuario_id = p_usuario_id
           and perfil = pkg_ecloud_ctx.c_perfil_cliente;
        if sql%rowcount = 0 then
            raise_application_error(c_err_nao_permitido, 'Pessoa do portal não encontrada.');
        end if;
        if l_ativo = 'N' then
            revogar_links(p_usuario_id => p_usuario_id, p_motivo => 'Acesso ao portal desativado');
        end if;
    end definir_ativo;

    procedure minhas_notificacoes(
        p_celular             in varchar2,
        p_notificar_email     in varchar2,
        p_notificar_whatsapp  in varchar2)
    is
        l_email   varchar2(1) := upper(trim(p_notificar_email));
        l_whats   varchar2(1) := upper(trim(p_notificar_whatsapp));
        l_celular varchar2(20);
    begin
        if pkg_ecloud_ctx.usuario_id is null or nvl(pkg_ecloud_ctx.is_link, false) then
            raise_application_error(c_err_nao_permitido, 'Entre no Ecloud para mudar os seus avisos.');
        end if;
        exigir_sim_nao(l_email, 'avisos por e-mail');
        exigir_sim_nao(l_whats, 'avisos pelo WhatsApp');
        l_celular := celular_valido(p_celular, l_whats);
        update usuario
           set celular            = l_celular,
               notificar_email    = l_email,
               notificar_whatsapp = l_whats
         where usuario_id = pkg_ecloud_ctx.usuario_id;
        if sql%rowcount = 0 then
            raise_application_error(c_err_nao_permitido, 'Conta não encontrada.');
        end if;
    end minhas_notificacoes;

    function gerar_link(
        p_protocolo_id  in number,
        p_usuario_id    in number,
        p_canal         in varchar2,
        p_destino       in varchar2,
        p_nome          in varchar2 default null) return varchar2
    is
        l_base  varchar2(1000) := url_base;
        l_esc   protocolo.escritorio_id%type;
        l_token varchar2(64);
        l_hash  varchar2(64);
        l_dias  number := link_dias;   -- função privada: fora do SQL (PLS-00231)
    begin
        if not sistema then
            raise_application_error(c_err_nao_permitido, 'Links de acesso só são gerados pelo sistema.');
        end if;
        if p_canal not in ('EMAIL', 'WHATSAPP') or trim(p_destino) is null then
            raise_application_error(c_err_pessoa, 'Canal ou destino do link inválido.');
        end if;
        if l_base is null then
            raise_application_error(pkg_ecloud_protocolo_notif.c_err_canal,
                'Configure RTC_CONFIG PROTOCOLO_APP_URL: os avisos levam o link do protocolo.');
        end if;
        begin
            select escritorio_id into l_esc from protocolo where protocolo_id = p_protocolo_id;
        exception
            when no_data_found then
                raise_application_error(c_err_nao_permitido, 'Protocolo não encontrado.');
        end;

        -- só o SHA-256 do token fica no banco (mesma conta de PKG_ECLOUD_CTX.usar_link)
        l_token := lower(rawtohex(dbms_crypto.randombytes(32)));
        select rawtohex(standard_hash(l_token, 'SHA256')) into l_hash from dual;
        insert into protocolo_link (escritorio_id, protocolo_id, usuario_id, canal, destino, nome,
                                    token_hash, expira_em)
        values (l_esc, p_protocolo_id, p_usuario_id, p_canal, substr(p_destino, 1, 320), substr(p_nome, 1, 150),
                l_hash, systimestamp + numtodsinterval(l_dias, 'DAY'))
        returning link_id into g_ultimo_link_id;

        return l_base || '/' || c_alias_link || '?' || lower(c_item_token) || '=' || l_token;
    end gerar_link;

    function ultimo_link_id return number is
    begin
        return g_ultimo_link_id;
    end ultimo_link_id;

    procedure revogar_links(
        p_protocolo_id  in number   default null,
        p_usuario_id    in number   default null,
        p_motivo        in varchar2 default null)
    is
    begin
        if portal then
            raise_application_error(c_err_nao_permitido, 'O portal do cliente não revoga links.');
        end if;
        if p_protocolo_id is null and p_usuario_id is null then
            return;
        end if;
        -- VPD (FN_ESCRITORIO): o escritório só alcança os links dele
        update protocolo_link
           set revogado_em      = systimestamp,
               motivo_revogacao = substr(nvl(p_motivo, 'Revogado pelo escritório'), 1, 200)
         where revogado_em is null
           and (p_protocolo_id is null or protocolo_id = p_protocolo_id)
           and (p_usuario_id   is null or usuario_id   = p_usuario_id);
    end revogar_links;
end pkg_ecloud_portal;
/

--------------------------------------------------------------------------------
-- PKG_ECLOUD_PROTOCOLO_ARQUIVO
--------------------------------------------------------------------------------
create or replace package body pkg_ecloud_protocolo_arquivo
as
    c_referencia constant varchar2(20) := 'PROTOCOLO_ARQUIVO';

    g_simular boolean := false;

    function numero_config(p_chave in varchar2, p_padrao in number) return number is
        l_valor number;
    begin
        l_valor := pkg_rtc_config.valor_numero(p_chave, false);
        return case when l_valor > 0 then l_valor else p_padrao end;
    exception
        when others then
            return p_padrao;
    end numero_config;

    function arquivos_por_envio return pls_integer is
    begin
        return numero_config(pkg_rtc_config.c_protocolo_arquivos_envio, c_arquivos_por_envio);
    end arquivos_por_envio;

    -- Nome sem caminho (alguns navegadores mandam C:\...\arquivo.pdf) e sem
    -- caracteres de controle.
    function nome_limpo(p_nome in varchar2) return varchar2 is
    begin
        return substr(trim(regexp_replace(regexp_substr(p_nome, '[^/\\]+$'), '[[:cntrl:]]', '')), 1, 255);
    end nome_limpo;

    function extensao(p_nome in varchar2) return varchar2 is
    begin
        return lower(regexp_substr(p_nome, '\.([A-Za-z0-9]{1,10})$', 1, 1, null, 1));
    end extensao;

    function extensoes_aceitas return varchar2 is
    begin
        return lower(replace(coalesce(trim(pkg_rtc_config.valor(pkg_rtc_config.c_protocolo_extensoes, false)),
                                      c_extensoes_padrao), ' ', ''));
    end extensoes_aceitas;

    function tamanho_maximo_bytes return number is
    begin
        return numero_config(pkg_rtc_config.c_protocolo_tamanho_max_mb, c_tamanho_max_mb) * 1048576;
    end tamanho_maximo_bytes;

    function content_type(p_extensao in varchar2) return varchar2 deterministic is
    begin
        return case lower(p_extensao)
                   when 'pdf'  then 'application/pdf'
                   when 'xml'  then 'application/xml'
                   when 'jpg'  then 'image/jpeg'
                   when 'jpeg' then 'image/jpeg'
                   when 'png'  then 'image/png'
                   when 'xlsx' then 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
                   when 'docx' then 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
                   when 'xls'  then 'application/vnd.ms-excel'
                   when 'doc'  then 'application/msword'
                   when 'csv'  then 'text/csv'
                   when 'txt'  then 'text/plain'
                   when 'zip'  then 'application/zip'
                   else 'application/octet-stream'
               end;
    end content_type;

    procedure validar(p_nome in varchar2, p_bytes in number) is
        l_nome varchar2(255) := nome_limpo(p_nome);
        l_ext  varchar2(10)  := extensao(l_nome);
        l_max  number        := tamanho_maximo_bytes;
    begin
        if l_nome is null or l_ext is null
           or instr(',' || extensoes_aceitas || ',', ',' || l_ext || ',') = 0 then
            raise_application_error(c_err_arquivo,
                'O arquivo "' || nvl(l_nome, '?') || '" não é aceito. Envie: '
                || replace(extensoes_aceitas, ',', ', ') || '.');
        end if;
        if nvl(p_bytes, 0) <= 0 then
            raise_application_error(c_err_arquivo, 'O arquivo "' || l_nome || '" está vazio.');
        end if;
        if p_bytes > l_max then
            raise_application_error(c_err_arquivo,
                'O arquivo "' || l_nome || '" passa de ' || round(l_max / 1048576) || ' MB.');
        end if;
    end validar;

    function mensagem_worker(p_resp in pkg_rtc_http.t_resposta, p_acao in varchar2) return varchar2 is
    begin
        return 'O armazenamento de arquivos não ' || p_acao || ' ('
            || case when p_resp.http_status is not null then 'HTTP ' || p_resp.http_status
                    else 'sem conexão' end
            || '). Tente de novo; os detalhes ficam no log de chamadas.';
    end mensagem_worker;

    function anexar(
        p_protocolo_id  in number,
        p_interacao_id  in number,
        p_nome          in varchar2,
        p_conteudo      in blob) return number
    is
        l_ctx    pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_nome   varchar2(255) := nome_limpo(p_nome);
        l_bytes  number := case when p_conteudo is not null then dbms_lob.getlength(p_conteudo) end;
        l_lado   varchar2(10) := case when nvl(pkg_ecloud_ctx.is_portal, false)
                                      then pkg_ecloud_protocolo.c_lado_cliente
                                      else pkg_ecloud_protocolo.c_lado_escritorio end;
        l_ext    varchar2(10);
        l_esc    protocolo.escritorio_id%type;
        l_sit    protocolo.situacao%type;
        l_vis    protocolo_interacao.visivel_cliente%type;
        l_chave  protocolo_arquivo.chave_r2%type;
        l_sha    varchar2(64);
        l_autor  varchar2(150);
        l_autor_id number;
        l_id     number;
        l_resp   pkg_rtc_http.t_resposta;
    begin
        savepoint antes_do_arquivo;
        validar(l_nome, l_bytes);
        l_ext := extensao(l_nome);

        -- VPD: só chega aqui quem enxerga o protocolo e a interação
        begin
            select escritorio_id, situacao into l_esc, l_sit
              from protocolo
             where protocolo_id = p_protocolo_id;
        exception
            when no_data_found then
                raise_application_error(c_err_nao_permitido, 'Protocolo não encontrado.');
        end;
        if l_sit in (pkg_ecloud_protocolo.c_sit_encerrado, pkg_ecloud_protocolo.c_sit_cancelado) then
            raise_application_error(c_err_situacao, 'O protocolo está encerrado: não recebe mais arquivos.');
        end if;
        begin
            select visivel_cliente into l_vis
              from protocolo_interacao
             where interacao_id = p_interacao_id
               and protocolo_id = p_protocolo_id;
        exception
            when no_data_found then
                raise_application_error(c_err_nao_permitido, 'Mensagem não encontrada neste protocolo.');
        end;

        l_chave    := c_pasta || '/' || l_esc || '/' || p_protocolo_id || '/'
                   || lower(rawtohex(sys_guid())) || '.' || l_ext;
        l_sha      := lower(rawtohex(dbms_crypto.hash(p_conteudo, dbms_crypto.hash_sh256)));
        l_autor    := pkg_ecloud_protocolo.autor_nome_atual;
        l_autor_id := pkg_ecloud_protocolo.autor_id_atual(l_esc);

        insert into protocolo_arquivo (escritorio_id, protocolo_id, interacao_id, nome_original, extensao,
                                       content_type, bytes, sha256, chave_r2, lado, visivel_cliente,
                                       enviado_por_id, enviado_por_nome, link_id)
        values (l_esc, p_protocolo_id, p_interacao_id, l_nome, l_ext,
                content_type(l_ext), l_bytes, l_sha, l_chave, l_lado,
                case when l_lado = pkg_ecloud_protocolo.c_lado_cliente then 'S' else l_vis end,
                l_autor_id, l_autor, pkg_ecloud_ctx.link_id)
        returning arquivo_id into l_id;

        if not g_simular then
            pkg_ecloud_ctx.definir_contexto_sistema(l_esc);
            l_resp := pkg_rtc_http.put_blob(
                p_servico         => pkg_rtc_http.c_servico_midia,
                p_caminho         => pkg_rtc_http.c_path_midia_objetos || '/' || l_chave,
                p_corpo           => p_conteudo,
                p_content_type    => content_type(l_ext),
                p_operacao        => 'ENVIAR_ARQUIVO_PROTOCOLO',
                p_referencia_tipo => c_referencia,
                p_referencia_id   => l_id);
            if l_resp.chamada_id is not null then
                update protocolo_arquivo set chamada_id = l_resp.chamada_id where arquivo_id = l_id;
            end if;
            pkg_ecloud_ctx.restaurar(l_ctx);
            if l_resp.erro is null and l_resp.http_status in (413, 415) then
                raise_application_error(c_err_arquivo,
                    'O armazenamento recusou o arquivo "' || l_nome || '" ('
                    || case l_resp.http_status when 413 then 'grande demais' else 'tipo não aceito' end || ').');
            elsif l_resp.erro is not null or nvl(l_resp.http_status, 0) not in (200, 201) then
                raise_application_error(c_err_worker, mensagem_worker(l_resp, 'recebeu o arquivo "' || l_nome || '"'));
            end if;
        end if;
        return l_id;
    exception
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            rollback to antes_do_arquivo;
            raise;
    end anexar;

    procedure anexar_temporarios(
        p_protocolo_id  in number,
        p_interacao_id  in number,
        p_arquivos      in varchar2)
    is
        l_nomes apex_t_varchar2 := apex_t_varchar2();
        l_achou boolean;
        l_id    number;
    begin
        if trim(p_arquivos) is null then
            return;
        end if;
        for r in (select trim(column_value) nome
                    from table(apex_string.split(p_arquivos, ':'))
                   where trim(column_value) is not null)
        loop
            l_nomes.extend;
            l_nomes(l_nomes.count) := r.nome;
        end loop;
        if l_nomes.count > arquivos_por_envio then
            raise_application_error(c_err_arquivo,
                'Envie no máximo ' || arquivos_por_envio || ' arquivos de cada vez.');
        end if;

        -- confere todos antes de mandar o primeiro
        for i in 1 .. l_nomes.count loop
            l_achou := false;
            for f in (select filename, dbms_lob.getlength(blob_content) bytes
                        from apex_application_temp_files
                       where name = l_nomes(i))
            loop
                l_achou := true;
                validar(f.filename, f.bytes);
            end loop;
            if not l_achou then
                raise_application_error(c_err_arquivo,
                    'Um dos arquivos não chegou ao servidor. Selecione os arquivos de novo.');
            end if;
        end loop;

        for i in 1 .. l_nomes.count loop
            for f in (select filename, blob_content
                        from apex_application_temp_files
                       where name = l_nomes(i))
            loop
                l_id := anexar(p_protocolo_id, p_interacao_id, f.filename, f.blob_content);
            end loop;
        end loop;

        delete from apex_application_temp_files
         where name in (select column_value from table(l_nomes));
    end anexar_temporarios;

    function link_download(p_arquivo_id in number) return varchar2 is
        l_ctx   pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_esc   protocolo_arquivo.escritorio_id%type;
        l_chave protocolo_arquivo.chave_r2%type;
        l_nome  protocolo_arquivo.nome_original%type;
        l_corpo clob;
        l_resp  pkg_rtc_http.t_resposta;
        l_url   varchar2(4000);
    begin
        -- VPD: o portal só vê os arquivos visíveis dos protocolos dele
        begin
            select escritorio_id, chave_r2, nome_original
              into l_esc, l_chave, l_nome
              from protocolo_arquivo
             where arquivo_id = p_arquivo_id
               and situacao   = 'ARMAZENADO';
        exception
            when no_data_found then
                raise_application_error(c_err_nao_permitido, 'Arquivo não encontrado ou removido.');
        end;
        if g_simular then
            return 'https://midia.exemplo.invalid' || pkg_rtc_http.c_path_midia_objetos || '/' || l_chave || '?simulado=1';
        end if;

        -- LinkInput (openapi-midia.json)
        select json_object('chave'            value l_chave,
                           'nomeArquivo'      value l_nome,
                           'validadeSegundos' value c_link_validade_seg
                           returning clob)
          into l_corpo
          from dual;
        pkg_ecloud_ctx.definir_contexto_sistema(l_esc);
        l_resp := pkg_rtc_http.requisicao_json(
            p_servico         => pkg_rtc_http.c_servico_midia,
            p_metodo          => 'POST',
            p_caminho         => pkg_rtc_http.c_path_midia_links,
            p_corpo           => l_corpo,
            p_operacao        => 'LINK_ARQUIVO_PROTOCOLO',
            p_referencia_tipo => c_referencia,
            p_referencia_id   => p_arquivo_id,
            p_mascarar        => 'url');   -- a URL assinada não fica no log
        pkg_ecloud_ctx.restaurar(l_ctx);

        if l_resp.erro is null and l_resp.http_status = 404 then
            raise_application_error(c_err_nao_permitido, 'O arquivo não está mais no armazenamento.');
        elsif l_resp.erro is not null or nvl(l_resp.http_status, 0) <> 200 then
            raise_application_error(c_err_worker, mensagem_worker(l_resp, 'gerou o link de download'));
        end if;
        -- LinkGerado
        begin
            select j.url into l_url
              from json_table(l_resp.corpo, '$' columns (url varchar2(4000) path '$.url')) j;
        exception
            when others then
                l_url := null;
        end;
        if l_url is null then
            raise_application_error(c_err_worker, 'O armazenamento respondeu sem o link de download.');
        end if;
        return l_url;
    exception
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end link_download;

    procedure remover(p_arquivo_id in number) is
        l_ctx    pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_arq    protocolo_arquivo%rowtype;
        l_sit    protocolo.situacao%type;
        l_lado   varchar2(10) := pkg_ecloud_protocolo.lado_atual;
        l_autor  varchar2(150);
        l_autor_id number;
        l_resp   pkg_rtc_http.t_resposta;
    begin
        savepoint antes_de_remover;
        begin
            select * into l_arq
              from protocolo_arquivo
             where arquivo_id = p_arquivo_id
               and situacao   = 'ARMAZENADO'
               for update;
        exception
            when no_data_found then
                raise_application_error(c_err_nao_permitido, 'Arquivo não encontrado ou já removido.');
        end;
        select situacao into l_sit from protocolo where protocolo_id = l_arq.protocolo_id;
        if l_sit in (pkg_ecloud_protocolo.c_sit_encerrado, pkg_ecloud_protocolo.c_sit_cancelado) then
            raise_application_error(c_err_situacao, 'O protocolo está encerrado: os arquivos não podem mais ser removidos.');
        end if;

        -- cada lado remove só os seus; no portal, só quem enviou
        if l_lado = pkg_ecloud_protocolo.c_lado_cliente then
            if l_arq.lado <> pkg_ecloud_protocolo.c_lado_cliente
               or not (nvl(l_arq.enviado_por_id, -1) = nvl(pkg_ecloud_ctx.usuario_id, -2)
                       or nvl(l_arq.link_id, -1) = nvl(pkg_ecloud_ctx.link_id, -2)) then
                raise_application_error(c_err_nao_permitido, 'Você só pode remover os arquivos que enviou.');
            end if;
        elsif l_arq.lado <> pkg_ecloud_protocolo.c_lado_escritorio then
            raise_application_error(c_err_nao_permitido, 'O escritório não remove arquivos enviados pelo cliente.');
        end if;

        l_autor    := pkg_ecloud_protocolo.autor_nome_atual;
        l_autor_id := pkg_ecloud_protocolo.autor_id_atual(l_arq.escritorio_id);
        insert into protocolo_interacao (escritorio_id, protocolo_id, tipo, texto, visivel_cliente,
                                         autor_id, autor_nome, autor_lado, link_id)
        values (l_arq.escritorio_id, l_arq.protocolo_id, 'ARQUIVO_REMOVIDO',
                substr('Arquivo removido: ' || l_arq.nome_original, 1, 4000), l_arq.visivel_cliente,
                l_autor_id, l_autor, l_lado,
                pkg_ecloud_ctx.link_id);
        update protocolo_arquivo
           set situacao     = 'REMOVIDO',
               removido_em  = systimestamp,
               removido_por = substr(coalesce(pkg_ecloud_ctx.username, l_autor, 'LINK'), 1, 255)
         where arquivo_id = p_arquivo_id;

        -- DELETE por último: se o Worker falhar, a linha volta como estava
        if not g_simular then
            pkg_ecloud_ctx.definir_contexto_sistema(l_arq.escritorio_id);
            l_resp := pkg_rtc_http.delete_recurso(
                p_servico         => pkg_rtc_http.c_servico_midia,
                p_caminho         => pkg_rtc_http.c_path_midia_objetos || '/' || l_arq.chave_r2,
                p_operacao        => 'REMOVER_ARQUIVO_PROTOCOLO',
                p_referencia_tipo => c_referencia,
                p_referencia_id   => p_arquivo_id);
            pkg_ecloud_ctx.restaurar(l_ctx);
            -- 404: o objeto já não existia; a remoção vale do mesmo jeito
            if l_resp.erro is not null or nvl(l_resp.http_status, 0) not in (200, 204, 404) then
                raise_application_error(c_err_worker, mensagem_worker(l_resp, 'removeu o arquivo'));
            end if;
        end if;
    exception
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            rollback to antes_de_remover;
            raise;
    end remover;

    procedure simular_worker(p_ligar in boolean default true) is
    begin
        -- IS_SISTEMA é nulo sem contexto: NVL para a regra falhar fechada
        if p_ligar and not (nvl(pkg_ecloud_ctx.is_sistema, false)
                            and sys_context('APEX$SESSION', 'APP_SESSION') is null) then
            raise_application_error(c_err_nao_permitido, 'Simulação do Worker só nos testes, em contexto de sistema.');
        end if;
        g_simular := p_ligar;
    end simular_worker;
end pkg_ecloud_protocolo_arquivo;
/

--------------------------------------------------------------------------------
-- PKG_ECLOUD_PROTOCOLO_NOTIF
--------------------------------------------------------------------------------
create or replace package body pkg_ecloud_protocolo_notif
as
    c_referencia constant varchar2(20) := 'PROTOCOLO_NOTIF';

    g_simular boolean := false;
    g_ultimo  clob;

    type t_dados is record (
        escritorio  varchar2(150),
        numero      varchar2(16),
        titulo      varchar2(150),
        origem      varchar2(10),
        situacao    varchar2(20),
        prazo_em    date);

    function url_base return varchar2 is
    begin
        return rtrim(trim(pkg_rtc_config.valor(pkg_rtc_config.c_protocolo_app_url, false)), '/');
    end url_base;

    -- Workspace exigido pelo APEX_MAIL fora de uma sessão do APEX (job).
    procedure garantir_workspace is
        l_ws varchar2(255);
    begin
        if apex_application.g_flow_id is null
           and coalesce(apex_application.get_security_group_id, 0) = 0 then
            l_ws := pkg_rtc_config.valor(pkg_rtc_config.c_apex_workspace, false);
            if l_ws is not null then
                apex_util.set_workspace(p_workspace => l_ws);
            end if;
        end if;
    end garantir_workspace;

    -- Espera depois da tentativa N (1, 5, 15 e 60 minutos).
    function espera_minutos(p_tentativas in pls_integer) return pls_integer is
    begin
        return case p_tentativas when 1 then 1 when 2 then 5 when 3 then 15 else 60 end;
    end espera_minutos;

    function dados(p_protocolo_id in number) return t_dados is
        l t_dados;
    begin
        select coalesce(e.nome_fantasia, e.razao_social), p.numero, p.titulo, p.origem, p.situacao, p.prazo_em
          into l.escritorio, l.numero, l.titulo, l.origem, l.situacao, l.prazo_em
          from protocolo p
          join escritorio e on e.escritorio_id = p.escritorio_id
         where p.protocolo_id = p_protocolo_id;
        return l;
    end dados;

    -- Frase do evento, sem o conteúdo: "o protocolo 2026/000123 (título) <frase>".
    function frase(p_evento in varchar2, p_lado in varchar2, p_origem in varchar2, p_qtd in pls_integer) return varchar2 is
    begin
        if p_evento in (c_ev_mensagem, c_ev_arquivo) and p_qtd > 1 then
            return 'recebeu ' || p_qtd || ' novidades';
        end if;
        return case p_evento
                   when c_ev_abertura then
                       case when p_lado = 'ESCRITORIO' then 'foi aberto pelo cliente'
                            when p_origem = 'CLIENTE' then 'foi aberto. Guarde o número para acompanhar'
                            else 'foi aberto pelo escritório' end
                   when c_ev_mensagem then
                       case when p_lado = 'ESCRITORIO' then 'recebeu uma mensagem do cliente'
                            else 'recebeu uma resposta' end
                   when c_ev_arquivo      then 'recebeu arquivos'
                   when c_ev_aguardando   then 'aguarda uma resposta sua'
                   when c_ev_responsavel  then 'foi atribuído a você'
                   when c_ev_prazo        then 'vence amanhã'
                   when c_ev_encerramento then 'foi encerrado. Conte como foi o atendimento'
                   when c_ev_reabertura   then 'foi reaberto'
                   when c_ev_cancelamento then 'foi cancelado'
               end;
    end frase;

    function montar_texto(p_n in protocolo_notificacao%rowtype, p_link in varchar2, p_qtd in pls_integer) return varchar2 is
        l t_dados := dados(p_n.protocolo_id);
    begin
        return substr('Ecloud – ' || l.escritorio || ': o protocolo ' || l.numero
                      || ' (' || case when length(l.titulo) > 60 then substr(l.titulo, 1, 57) || '...' else l.titulo end
                      || ') ' || frase(p_n.evento, p_n.lado_destino, l.origem, p_qtd) || '.'
                      || case when p_link is not null then ' Veja em ' || p_link end, 1, 1000);
    end montar_texto;

    -- MENSAGEM do e-mail: textos das interações do aviso (e das agrupadas),
    -- só os visíveis ao destinatário.
    function montar_campos(p_n in protocolo_notificacao%rowtype, p_link in varchar2,
                           p_interacoes in sys.odcinumberlist) return clob is
        l       t_dados := dados(p_n.protocolo_id);
        l_msg   varchar2(32767);
        l_campos clob;
        l_frase varchar2(200) := frase(p_n.evento, p_n.lado_destino, l.origem, p_interacoes.count);
    begin
        for r in (select coalesce(i.texto, case when i.tipo = 'ARQUIVO' then '(arquivos anexados)' end) texto
                    from protocolo_interacao i
                   where i.interacao_id in (select column_value from table(p_interacoes))
                     and (p_n.lado_destino = 'ESCRITORIO' or i.visivel_cliente = 'S')
                   order by i.criado_em, i.interacao_id)
        loop
            if r.texto is not null and nvl(length(l_msg), 0) < 4000 then
                l_msg := l_msg || case when l_msg is not null then chr(10) || chr(10) end || r.texto;
            end if;
        end loop;
        if p_n.evento = c_ev_prazo and l.prazo_em is not null then
            l_msg := 'Prazo: ' || to_char(l.prazo_em, 'DD/MM/YYYY');
        end if;
        l_msg := substr(l_msg, 1, 4000);
        select json_object('NOME'       value p_n.nome,
                           'ESCRITORIO' value l.escritorio,
                           'NUMERO'     value l.numero,
                           'TITULO'     value l.titulo,
                           'EVENTO'     value l_frase,
                           'MENSAGEM'   value l_msg,
                           'LINK'       value p_link
                           returning clob)
          into l_campos
          from dual;
        return l_campos;
    end montar_campos;

    function carregar(p_notificacao_id in number) return protocolo_notificacao%rowtype is
        l protocolo_notificacao%rowtype;
    begin
        select * into l from protocolo_notificacao where notificacao_id = p_notificacao_id;
        return l;
    exception
        when no_data_found then
            raise_application_error(pkg_ecloud_protocolo.c_err_nao_permitido, 'Aviso não encontrado.');
    end carregar;

    ----------------------------------------------------------------------------
    -- API
    ----------------------------------------------------------------------------
    function enviar_email(p_template in varchar2, p_para in varchar2, p_campos in clob) return number is
    begin
        if g_simular then
            g_ultimo := 'EMAIL ' || p_para || ' ' || p_template || ' ' || p_campos;
            return null;
        end if;
        garantir_workspace;
        return apex_mail.send(
            p_template_static_id => p_template,
            p_placeholders       => p_campos,
            p_to                 => p_para,
            p_from               => pkg_rtc_config.valor(pkg_rtc_config.c_email_remetente));
    end enviar_email;

    function enfileirar(
        p_protocolo_id  in number,
        p_interacao_id  in number,
        p_evento        in varchar2) return number
    is
        l_ctx        pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_lado       varchar2(10) := pkg_ecloud_protocolo.lado_atual;
        l_autor      number       := nvl(pkg_ecloud_ctx.usuario_id, -1);
        l_zapi       varchar2(1)  := pkg_zapi_api.configurado;
        l_p          protocolo%rowtype;
        l_vis        varchar2(1)  := 'S';
        l_apos       timestamp with local time zone;
        l_resp       number;
        l_portal     number;
        l_cliente    boolean;
        l_escritorio boolean;
        l_qtd        number := 0;

        procedure inserir(p_lado in varchar2, p_usuario_id in number, p_nome in varchar2,
                          p_email in varchar2, p_celular in varchar2,
                          p_notif_email in varchar2, p_notif_whats in varchar2) is
            l_tel varchar2(20);
        begin
            if p_notif_email = 'S' and trim(p_email) is not null then
                insert into protocolo_notificacao (escritorio_id, protocolo_id, interacao_id, evento, canal,
                                                   lado_destino, usuario_id, destino, nome,
                                                   enviar_apos, proxima_tentativa_em)
                values (l_p.escritorio_id, l_p.protocolo_id, p_interacao_id, p_evento, 'EMAIL',
                        p_lado, p_usuario_id, lower(trim(p_email)), substr(p_nome, 1, 150), l_apos, l_apos);
                l_qtd := l_qtd + 1;
            end if;
            if p_notif_whats = 'S' then
                l_tel := pkg_zapi_api.telefone_whatsapp(p_celular);
                if l_tel is not null then
                    insert into protocolo_notificacao (escritorio_id, protocolo_id, interacao_id, evento, canal,
                                                       lado_destino, usuario_id, destino, nome, situacao, erro,
                                                       enviar_apos, proxima_tentativa_em)
                    values (l_p.escritorio_id, l_p.protocolo_id, p_interacao_id, p_evento, 'WHATSAPP',
                            p_lado, p_usuario_id, l_tel, substr(p_nome, 1, 150),
                            case when l_zapi = 'S' then 'PENDENTE' else 'IGNORADO' end,
                            case when l_zapi = 'N' then 'Z-API não configurada' end,
                            l_apos, l_apos);
                    l_qtd := l_qtd + 1;
                end if;
            end if;
        end inserir;
    begin
        if p_evento is null or p_evento not in (c_ev_abertura, c_ev_mensagem, c_ev_arquivo, c_ev_aguardando,
                                                c_ev_responsavel, c_ev_prazo, c_ev_encerramento,
                                                c_ev_reabertura, c_ev_cancelamento) then
            raise_application_error(pkg_ecloud_protocolo.c_err_dados, 'Evento de aviso inválido: ' || p_evento || '.');
        end if;
        -- VPD de quem chamou: só enfileira para protocolo que ele enxerga
        begin
            select * into l_p from protocolo where protocolo_id = p_protocolo_id;
        exception
            when no_data_found then
                raise_application_error(pkg_ecloud_protocolo.c_err_nao_permitido, 'Protocolo não encontrado.');
        end;
        if p_interacao_id is not null then
            select visivel_cliente into l_vis
              from protocolo_interacao
             where interacao_id = p_interacao_id
               and protocolo_id = p_protocolo_id;
        end if;

        -- sempre o outro lado de quem agiu (o cliente recebe a confirmação da
        -- abertura); nota interna e responsável nunca vão ao cliente
        l_cliente := l_vis = 'S' and (
                        p_evento in (c_ev_abertura, c_ev_aguardando, c_ev_encerramento)
                     or (p_evento in (c_ev_mensagem, c_ev_arquivo, c_ev_reabertura, c_ev_cancelamento)
                         and l_lado <> pkg_ecloud_protocolo.c_lado_cliente));
        l_escritorio := (p_evento = c_ev_abertura and l_p.origem = pkg_ecloud_protocolo.c_lado_cliente)
                     or (p_evento in (c_ev_mensagem, c_ev_arquivo, c_ev_reabertura, c_ev_cancelamento)
                         and l_lado = pkg_ecloud_protocolo.c_lado_cliente)
                     or p_evento in (c_ev_responsavel, c_ev_prazo);
        l_apos := case when p_evento in (c_ev_mensagem, c_ev_arquivo)
                       then systimestamp + numtodsinterval(c_agrupar_minutos, 'MINUTE')
                       else systimestamp end;

        pkg_ecloud_ctx.definir_contexto_sistema(l_p.escritorio_id);

        if l_escritorio then
            -- responsável ativo; sem ele, ADMINISTRADOR e CONTADOR (troca de
            -- responsável avisa só o novo)
            select count(*) into l_resp
              from usuario
             where usuario_id = l_p.responsavel_id
               and escritorio_id = l_p.escritorio_id
               and ativo = 'S';
            for u in (select usuario_id, nome, email, celular, notificar_email, notificar_whatsapp
                        from usuario
                       where escritorio_id = l_p.escritorio_id
                         and ativo  = 'S'
                         and perfil <> pkg_ecloud_ctx.c_perfil_cliente
                         and ((l_resp > 0 and usuario_id = l_p.responsavel_id)
                              or (l_resp = 0 and p_evento <> c_ev_responsavel
                                  and perfil in (pkg_ecloud_ctx.c_perfil_admin, pkg_ecloud_ctx.c_perfil_contador)))
                         and not (l_lado <> pkg_ecloud_protocolo.c_lado_cliente and usuario_id = l_autor)
                       order by usuario_id)
            loop
                inserir('ESCRITORIO', u.usuario_id, u.nome, u.email, u.celular, u.notificar_email, u.notificar_whatsapp);
            end loop;
        end if;

        if l_cliente then
            -- pessoas ativas do portal; sem nenhuma, o contato do cadastro
            select count(*) into l_portal
              from usuario
             where escritorio_id = l_p.escritorio_id
               and cliente_id = l_p.cliente_id
               and perfil = pkg_ecloud_ctx.c_perfil_cliente
               and ativo = 'S';
            if l_portal > 0 then
                for u in (select usuario_id, nome, email, celular, notificar_email, notificar_whatsapp
                            from usuario
                           where escritorio_id = l_p.escritorio_id
                             and cliente_id = l_p.cliente_id
                             and perfil = pkg_ecloud_ctx.c_perfil_cliente
                             and ativo = 'S'
                           order by usuario_id)
                loop
                    inserir('CLIENTE', u.usuario_id, u.nome, u.email, u.celular, u.notificar_email, u.notificar_whatsapp);
                end loop;
            else
                for c in (select coalesce(nome_fantasia, razao_social) nome, email, celular,
                                 notificar_email, notificar_whatsapp
                            from cliente
                           where cliente_id = l_p.cliente_id
                             and ativo = 'S')
                loop
                    inserir('CLIENTE', null, c.nome, c.email, c.celular, c.notificar_email, c.notificar_whatsapp);
                end loop;
            end if;
        end if;

        pkg_ecloud_ctx.restaurar(l_ctx);
        return l_qtd;
    exception
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end enfileirar;

    -- Envia um aviso (contexto de sistema já ligado). Devolve true se saiu.
    function processar_um(p_notificacao_id in number) return boolean is
        l_n        protocolo_notificacao%rowtype;
        l_grupo    sys.odcinumberlist := sys.odcinumberlist();
        l_inter    sys.odcinumberlist := sys.odcinumberlist();
        l_sit      protocolo.situacao%type;
        l_base     varchar2(1000);
        l_link     varchar2(4000);
        l_link_id  number;
        l_mail     number;
        l_chamada  number;
        l_msg_id   varchar2(200);
        l_texto    varchar2(1000);
        l_erro     varchar2(4000);
        l_tent     pls_integer;
        l_espera   pls_integer;
    begin
        begin
            select * into l_n
              from protocolo_notificacao
             where notificacao_id = p_notificacao_id
               and situacao = 'PENDENTE'
               for update skip locked;
        exception
            when no_data_found then
                return false;   -- já tratado (agrupado) ou preso por outra sessão
        end;
        savepoint antes_do_aviso;

        begin
            if l_n.canal = 'WHATSAPP' and pkg_zapi_api.configurado = 'N' then
                update protocolo_notificacao
                   set situacao = 'IGNORADO', erro = 'Z-API não configurada'
                 where notificacao_id = l_n.notificacao_id;
                return false;
            end if;

            -- agrupamento: mensagens e arquivos pendentes do mesmo protocolo
            -- para o mesmo destino viram um aviso só
            if l_n.evento in (c_ev_mensagem, c_ev_arquivo) then
                select notificacao_id bulk collect into l_grupo
                  from protocolo_notificacao
                 where protocolo_id   = l_n.protocolo_id
                   and canal          = l_n.canal
                   and destino        = l_n.destino
                   and lado_destino   = l_n.lado_destino
                   and situacao       = 'PENDENTE'
                   and evento in (c_ev_mensagem, c_ev_arquivo)
                   and notificacao_id <> l_n.notificacao_id
                   for update skip locked;
                if l_grupo.count > 0 then
                    update protocolo_notificacao
                       set situacao = 'AGRUPADO',
                           erro     = 'Enviado junto com o aviso ' || l_n.notificacao_id
                     where notificacao_id in (select column_value from table(l_grupo));
                end if;
            end if;
            select interacao_id bulk collect into l_inter
              from protocolo_notificacao
             where (notificacao_id = l_n.notificacao_id
                    or notificacao_id in (select column_value from table(l_grupo)))
               and interacao_id is not null
             order by notificacao_id;

            -- link: escritório vai à página 122; cliente recebe link mágico
            -- (protocolo cancelado: só quem tem conta, pelo portal)
            l_base := url_base;
            if l_base is null then
                raise_application_error(c_err_canal,
                    'Configure RTC_CONFIG PROTOCOLO_APP_URL: os avisos levam o link do protocolo.');
            end if;
            select situacao into l_sit from protocolo where protocolo_id = l_n.protocolo_id;
            if l_n.lado_destino = 'ESCRITORIO' then
                l_link := l_base || '/' || c_alias_protocolo || '?p122_protocolo_id=' || l_n.protocolo_id;
            elsif l_sit = pkg_ecloud_protocolo.c_sit_cancelado then
                if l_n.usuario_id is not null then
                    l_link := l_base || '/' || c_alias_portal || '?p132_protocolo_id=' || l_n.protocolo_id;
                end if;
            else
                l_link    := pkg_ecloud_portal.gerar_link(l_n.protocolo_id, l_n.usuario_id, l_n.canal,
                                                          l_n.destino, l_n.nome);
                l_link_id := pkg_ecloud_portal.ultimo_link_id;
            end if;

            if l_n.canal = 'EMAIL' then
                l_mail := enviar_email(c_template_evento, l_n.destino,
                                       montar_campos(l_n, l_link, l_inter));
            else
                l_texto := montar_texto(l_n, l_link, greatest(l_inter.count, 1));
                if g_simular then
                    g_ultimo := 'WHATSAPP ' || l_n.destino || ' ' || l_texto;
                else
                    l_msg_id := pkg_zapi_api.enviar_texto(
                        p_telefone        => l_n.destino,
                        p_texto           => l_texto,
                        p_operacao        => 'AVISO_PROTOCOLO',
                        p_referencia_tipo => c_referencia,
                        p_referencia_id   => l_n.notificacao_id);
                    select max(chamada_id) into l_chamada
                      from rtc_chamada_log
                     where referencia_tipo = c_referencia
                       and referencia_id   = l_n.notificacao_id;
                end if;
            end if;

            update protocolo_notificacao
               set situacao    = 'ENVIADO',
                   enviado_em  = systimestamp,
                   tentativas  = tentativas + 1,
                   erro        = null,
                   mail_id     = l_mail,
                   chamada_id  = l_chamada,
                   link_id     = l_link_id
             where notificacao_id = l_n.notificacao_id;
            return true;
        exception
            when others then
                l_erro := substr(sqlerrm, 1, 4000);
                rollback to antes_do_aviso;   -- desfaz o link e o agrupamento
                l_tent   := l_n.tentativas + 1;
                l_espera := espera_minutos(l_tent);   -- função privada: fora do SQL (PLS-00231)
                if l_n.canal = 'WHATSAPP' then
                    select max(chamada_id) into l_chamada
                      from rtc_chamada_log
                     where referencia_tipo = c_referencia
                       and referencia_id   = l_n.notificacao_id;
                end if;
                update protocolo_notificacao
                   set situacao             = case when l_tent >= c_max_tentativas then 'ERRO' else 'PENDENTE' end,
                       tentativas           = l_tent,
                       proxima_tentativa_em = systimestamp + numtodsinterval(l_espera, 'MINUTE'),
                       erro                 = l_erro,
                       chamada_id           = nvl(l_chamada, chamada_id)
                 where notificacao_id = l_n.notificacao_id;
                return false;
        end;
    end processar_um;

    function processar_fila(
        p_limite         in pls_integer default c_lote,
        p_escritorio_id  in number      default null) return number
    is
        l_ctx      pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_ids      sys.odcinumberlist;
        l_enviados number := 0;
        l_algum    boolean := false;
    begin
        if g_simular and p_escritorio_id is null then
            raise_application_error(c_err_canal, 'Com a simulação ligada, informe o escritório da fila.');
        end if;
        pkg_ecloud_ctx.definir_contexto_sistema;
        select notificacao_id bulk collect into l_ids
          from protocolo_notificacao
         where situacao = 'PENDENTE'
           and (p_escritorio_id is null or escritorio_id = p_escritorio_id)
           and enviar_apos          <= systimestamp
           and proxima_tentativa_em <= systimestamp
         order by notificacao_id
         fetch first nvl(p_limite, c_lote) rows only;

        for i in 1 .. l_ids.count loop
            begin
                if processar_um(l_ids(i)) then
                    l_enviados := l_enviados + 1;
                    l_algum := true;
                end if;
                commit;
            exception
                when others then
                    rollback;
                    apex_debug.error('Aviso %s do protocolo não processado: %s', l_ids(i), sqlerrm);
            end;
        end loop;

        if l_algum and not g_simular then
            begin
                apex_mail.push_queue;
            exception
                when others then
                    apex_debug.error('Fila do APEX_MAIL não enviada agora: %s', sqlerrm);
            end;
        end if;
        pkg_ecloud_ctx.restaurar(l_ctx);
        return l_enviados;
    exception
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end processar_fila;

    procedure reenviar(p_notificacao_id in number) is
        l_canal protocolo_notificacao.canal%type;
    begin
        if nvl(pkg_ecloud_ctx.is_portal, false) then
            raise_application_error(pkg_ecloud_protocolo.c_err_nao_permitido, 'Só o escritório reenvia avisos.');
        end if;
        -- VPD: o escritório só alcança a própria fila
        begin
            select canal into l_canal
              from protocolo_notificacao
             where notificacao_id = p_notificacao_id
               and situacao in ('ERRO', 'IGNORADO')
               for update;
        exception
            when no_data_found then
                raise_application_error(pkg_ecloud_protocolo.c_err_nao_permitido,
                    'Aviso não encontrado ou não está com falha.');
        end;
        if l_canal = 'WHATSAPP' and pkg_zapi_api.configurado = 'N' then
            raise_application_error(c_err_canal, 'WhatsApp indisponível: a Z-API não está configurada.');
        end if;
        update protocolo_notificacao
           set situacao             = 'PENDENTE',
               tentativas           = 0,
               enviar_apos          = systimestamp,
               proxima_tentativa_em = systimestamp,
               erro                 = null
         where notificacao_id = p_notificacao_id;
    end reenviar;

    function texto_whatsapp(p_notificacao_id in number, p_link in varchar2) return varchar2 is
    begin
        return montar_texto(carregar(p_notificacao_id), p_link, 1);
    end texto_whatsapp;

    function campos_email(p_notificacao_id in number, p_link in varchar2) return clob is
        l_n protocolo_notificacao%rowtype := carregar(p_notificacao_id);
    begin
        return montar_campos(l_n, p_link,
                             case when l_n.interacao_id is not null
                                  then sys.odcinumberlist(l_n.interacao_id)
                                  else sys.odcinumberlist() end);
    end campos_email;

    procedure criar_jobs is
        e_nao_existe exception;
        pragma exception_init(e_nao_existe, -27475);
    begin
        for j in (select column_value nome from table(sys.odcivarchar2list(c_job_fila, c_job_prazos))) loop
            begin
                dbms_scheduler.drop_job(job_name => j.nome, force => true);
            exception
                when e_nao_existe then null;
            end;
        end loop;
        dbms_scheduler.create_job(
            job_name        => c_job_fila,
            job_type        => 'PLSQL_BLOCK',
            job_action      => 'declare n number; begin n := pkg_ecloud_protocolo_notif.processar_fila; end;',
            repeat_interval => 'FREQ=MINUTELY;INTERVAL=1',
            enabled         => true,
            comments        => 'Ecloud: envia os avisos do protocolo (e-mail e WhatsApp)');
        dbms_scheduler.create_job(
            job_name        => c_job_prazos,
            job_type        => 'PLSQL_BLOCK',
            job_action      => 'begin pkg_ecloud_protocolo.revisar_prazos; end;',
            repeat_interval => 'FREQ=DAILY;BYHOUR=7;BYMINUTE=0',
            enabled         => true,
            comments        => 'Ecloud: avisa prazos do protocolo e revoga links vencidos');
    end criar_jobs;

    procedure simular_envio(p_ligar in boolean default true) is
    begin
        -- IS_SISTEMA é nulo sem contexto: NVL para a regra falhar fechada
        if p_ligar and not (nvl(pkg_ecloud_ctx.is_sistema, false)
                            and sys_context('APEX$SESSION', 'APP_SESSION') is null) then
            raise_application_error(c_err_canal, 'Simulação de envio só nos testes, em contexto de sistema.');
        end if;
        g_simular := p_ligar;
        g_ultimo  := null;
    end simular_envio;

    function simulando return boolean is
    begin
        return g_simular;
    end simulando;

    function ultimo_envio_simulado return clob is
    begin
        return case when g_simular then g_ultimo end;
    end ultimo_envio_simulado;
end pkg_ecloud_protocolo_notif;
/

--------------------------------------------------------------------------------
-- PKG_ECLOUD_PROTOCOLO
--------------------------------------------------------------------------------
create or replace package body pkg_ecloud_protocolo
as
    function sistema return boolean is
    begin
        return nvl(pkg_ecloud_ctx.is_sistema, false);
    end sistema;

    function portal return boolean is
    begin
        return nvl(pkg_ecloud_ctx.is_portal, false);
    end portal;

    function por_link return boolean is
    begin
        return nvl(pkg_ecloud_ctx.is_link, false);
    end por_link;

    -- ADMINISTRADOR, CONTADOR, admin da plataforma ou sistema
    function gestor return boolean is
    begin
        return sistema
            or nvl(pkg_ecloud_ctx.is_admin_plataforma, false)
            or pkg_ecloud_ctx.tem_perfil(pkg_ecloud_ctx.c_perfil_admin || ',' || pkg_ecloud_ctx.c_perfil_contador);
    end gestor;

    function do_escritorio return boolean is
    begin
        return not portal
           and (gestor or pkg_ecloud_ctx.tem_perfil(pkg_ecloud_ctx.c_perfil_assistente));
    end do_escritorio;

    function reabertura_dias return number is
        l_dias number;
    begin
        l_dias := pkg_rtc_config.valor_numero(pkg_rtc_config.c_protocolo_reabertura_dias, false);
        return case when l_dias between 0 and 365 then l_dias else c_reabertura_dias end;
    exception
        when others then
            return c_reabertura_dias;
    end reabertura_dias;

    procedure exigir_prioridade(p_prioridade in varchar2) is
    begin
        if p_prioridade is null or p_prioridade not in ('BAIXA', 'NORMAL', 'ALTA', 'URGENTE') then
            raise_application_error(c_err_dados, 'Prioridade inválida (BAIXA, NORMAL, ALTA ou URGENTE).');
        end if;
    end exigir_prioridade;

    procedure exigir_texto(p_texto in varchar2, p_campo in varchar2, p_max in pls_integer) is
    begin
        if length(p_texto) > p_max then
            raise_application_error(c_err_dados, p_campo || ' passa de ' || p_max || ' caracteres.');
        end if;
    end exigir_texto;

    -- Responsável: conta ativa do escritório (não do portal). A leitura roda
    -- no contexto de sistema porque o portal não enxerga as contas.
    function nome_responsavel(p_escritorio_id in number, p_usuario_id in number) return varchar2 is
        l_ctx  pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_nome usuario.nome%type;
    begin
        if p_usuario_id is null then
            return null;
        end if;
        pkg_ecloud_ctx.definir_contexto_sistema(p_escritorio_id);
        select nome into l_nome
          from usuario
         where usuario_id    = p_usuario_id
           and escritorio_id = p_escritorio_id
           and ativo         = 'S'
           and perfil       <> pkg_ecloud_ctx.c_perfil_cliente;
        pkg_ecloud_ctx.restaurar(l_ctx);
        return l_nome;
    exception
        when no_data_found then
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise_application_error(c_err_dados, 'Responsável inválido: escolha uma pessoa ativa do escritório.');
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end nome_responsavel;

    function carregar(p_protocolo_id in number, p_travar in boolean default false) return protocolo%rowtype is
        l protocolo%rowtype;
    begin
        if p_travar then
            select * into l from protocolo where protocolo_id = p_protocolo_id for update;
        else
            select * into l from protocolo where protocolo_id = p_protocolo_id;
        end if;
        return l;
    exception
        when no_data_found then
            raise_application_error(c_err_nao_permitido, 'Protocolo não encontrado.');
    end carregar;

    -- O escritório já mandou alguma mensagem visível ao cliente?
    function escritorio_respondeu(p_protocolo_id in number) return boolean is
        l_qtd number;
    begin
        select count(*) into l_qtd
          from protocolo_interacao
         where protocolo_id    = p_protocolo_id
           and autor_lado     <> c_lado_cliente
           and visivel_cliente = 'S'
           and tipo in ('MENSAGEM', 'ARQUIVO', 'SITUACAO');
        return l_qtd > 0;
    end escritorio_respondeu;

    function pode_acao(p in protocolo%rowtype, p_acao in varchar2) return boolean is
        l_aberto boolean := p.situacao not in (c_sit_encerrado, c_sit_cancelado);
    begin
        return case upper(p_acao)
            when 'RESPONDER'    then l_aberto and (portal or do_escritorio)
            when 'ANEXAR'       then l_aberto and (portal or do_escritorio)
            when 'NOTA_INTERNA' then l_aberto and do_escritorio
            when 'SITUACAO'     then l_aberto and do_escritorio
            when 'ATRIBUIR'     then l_aberto and do_escritorio
            when 'ALTERAR'      then l_aberto and do_escritorio
            when 'ENCERRAR'     then l_aberto and do_escritorio and gestor
            when 'REABRIR'      then p.situacao = c_sit_encerrado
                                     and (do_escritorio
                                          or (portal and p.encerrado_em >= systimestamp - numtodsinterval(reabertura_dias, 'DAY')))
            when 'CANCELAR'     then l_aberto
                                     and ((do_escritorio and gestor)
                                          or (portal and not por_link
                                              and p.origem = c_lado_cliente
                                              and p.aberto_por_id = pkg_ecloud_ctx.usuario_id
                                              and not escritorio_respondeu(p.protocolo_id)))
            when 'AVALIAR'      then portal and p.situacao = c_sit_encerrado and p.avaliacao is null
            else false
        end;
    end pode_acao;

    -- Carrega (travado) e confere a ação, com a mensagem certa para a página.
    function exigir(p_protocolo_id in number, p_acao in varchar2) return protocolo%rowtype is
        l protocolo%rowtype := carregar(p_protocolo_id, true);
    begin
        if pode_acao(l, p_acao) then
            return l;
        end if;
        if p_acao = 'REABRIR' and l.situacao <> c_sit_encerrado then
            raise_application_error(c_err_situacao, 'Só um protocolo encerrado pode ser reaberto.');
        elsif p_acao = 'REABRIR' and portal then
            raise_application_error(c_err_situacao,
                'O prazo para reabrir passou (' || reabertura_dias || ' dias). Abra um novo protocolo.');
        elsif p_acao = 'AVALIAR' and l.situacao <> c_sit_encerrado then
            raise_application_error(c_err_situacao, 'A avaliação fica disponível depois do encerramento.');
        elsif p_acao = 'AVALIAR' and l.avaliacao is not null then
            raise_application_error(c_err_situacao, 'Este protocolo já foi avaliado.');
        elsif p_acao not in ('REABRIR', 'AVALIAR') and l.situacao = c_sit_encerrado then
            raise_application_error(c_err_situacao, 'O protocolo está encerrado. Reabra para continuar.');
        elsif p_acao not in ('REABRIR', 'AVALIAR') and l.situacao = c_sit_cancelado then
            raise_application_error(c_err_situacao, 'O protocolo foi cancelado.');
        end if;
        raise_application_error(c_err_nao_permitido, 'Você não pode fazer esta ação neste protocolo.');
    end exigir;

    -- Grava a interação e a última interação do protocolo (só as visíveis).
    function registrar(
        p           in protocolo%rowtype,
        p_tipo      in varchar2,
        p_texto     in varchar2,
        p_de        in varchar2 default null,
        p_para      in varchar2 default null,
        p_visivel   in varchar2 default 'S') return number
    is
        l_lado  varchar2(10)  := lado_atual;
        l_nome  varchar2(150) := autor_nome_atual;
        l_autor number        := autor_id_atual(p.escritorio_id);
        l_id    number;
    begin
        insert into protocolo_interacao (escritorio_id, protocolo_id, tipo, texto, situacao_de, situacao_para,
                                         visivel_cliente, autor_id, autor_nome, autor_lado, link_id)
        values (p.escritorio_id, p.protocolo_id, p_tipo, substr(p_texto, 1, 4000), p_de, p_para,
                p_visivel, l_autor, l_nome, l_lado, pkg_ecloud_ctx.link_id)
        returning interacao_id into l_id;
        if p_visivel = 'S' then
            update protocolo
               set ultima_interacao_em   = systimestamp,
                   ultima_interacao_lado = l_lado
             where protocolo_id = p.protocolo_id;
        end if;
        return l_id;
    end registrar;

    ----------------------------------------------------------------------------
    -- API
    ----------------------------------------------------------------------------
    function lado_atual return varchar2 is
    begin
        return case when sistema then c_lado_sistema
                    when portal  then c_lado_cliente
                    else c_lado_escritorio end;
    end lado_atual;

    function autor_nome_atual return varchar2 is
        l_ctx  pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_link number := pkg_ecloud_ctx.link_id;   -- lido antes: o contexto de sistema não tem LINK_ID
        l_nome varchar2(150);
    begin
        if por_link then
            pkg_ecloud_ctx.definir_contexto_sistema(pkg_ecloud_ctx.escritorio_id);
            select coalesce(l.nome, c.nome_fantasia, c.razao_social)
              into l_nome
              from protocolo_link l
              join protocolo p on p.protocolo_id = l.protocolo_id
              join cliente c   on c.cliente_id   = p.cliente_id
             where l.link_id = l_link;
            pkg_ecloud_ctx.restaurar(l_ctx);
        elsif pkg_ecloud_ctx.usuario_id is not null then
            select nome into l_nome from usuario where usuario_id = pkg_ecloud_ctx.usuario_id;
        elsif sistema then
            l_nome := 'Ecloud';
        end if;
        return l_nome;
    exception
        when no_data_found then
            pkg_ecloud_ctx.restaurar(l_ctx);
            return null;
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end autor_nome_atual;

    function autor_id_atual(p_escritorio_id in number) return number is
        l_id  number := pkg_ecloud_ctx.usuario_id;
        l_qtd number;
    begin
        if l_id is null or por_link then
            return null;
        end if;
        select count(*) into l_qtd
          from usuario
         where usuario_id = l_id
           and escritorio_id = p_escritorio_id;
        return case when l_qtd > 0 then l_id end;
    end autor_id_atual;

    function abrir(
        p_cliente_id      in number,
        p_assunto_id      in number,
        p_titulo          in varchar2,
        p_descricao       in varchar2,
        p_prioridade      in varchar2 default 'NORMAL',
        p_responsavel_id  in number   default null,
        p_arquivos        in varchar2 default null) return number
    is
        l_titulo    varchar2(4000) := trim(p_titulo);
        l_prior     varchar2(10);
        l_cli       number;
        l_esc       number;
        l_ativo     varchar2(1);
        l_ass       protocolo_assunto%rowtype;
        l_resp_id   number;
        l_resp_nome varchar2(150);
        l_ano       number := extract(year from sysdate);
        l_seq       number;
        l_lado      varchar2(10) := lado_atual;
        l_nome      varchar2(150);
        l_p         protocolo%rowtype;
        l_inter     number;
        l_qtd       number;
        l_autor     number;
    begin
        savepoint antes_de_abrir;
        if por_link then
            raise_application_error(c_err_nao_permitido,
                'Pelo link só dá para acompanhar este protocolo. Entre no portal para abrir outro.');
        end if;
        if not (portal or do_escritorio) then
            raise_application_error(c_err_nao_permitido, 'Você não pode abrir protocolos.');
        end if;
        if l_titulo is null then
            raise_application_error(c_err_dados, 'Informe o título do protocolo.');
        end if;
        exigir_texto(l_titulo, 'O título', 150);
        exigir_texto(p_descricao, 'A descrição', 4000);
        -- o cliente não escolhe a prioridade (o escritório ajusta depois)
        l_prior := case when portal then 'NORMAL' else upper(nvl(trim(p_prioridade), 'NORMAL')) end;
        exigir_prioridade(l_prior);

        -- VPD: o escritório vê os seus clientes; o portal, só o próprio
        l_cli := case when portal then pkg_ecloud_ctx.cliente_id else p_cliente_id end;
        begin
            select escritorio_id, ativo into l_esc, l_ativo from cliente where cliente_id = l_cli;
        exception
            when no_data_found then
                raise_application_error(c_err_dados, 'Cliente não encontrado.');
        end;
        if l_ativo <> 'S' then
            raise_application_error(c_err_dados, 'O cliente está inativo.');
        end if;

        -- VPD: o portal só vê os assuntos ativos e visíveis ao cliente
        if p_assunto_id is not null then
            begin
                select * into l_ass
                  from protocolo_assunto
                 where assunto_id = p_assunto_id
                   and escritorio_id = l_esc;
            exception
                when no_data_found then
                    raise_application_error(c_err_dados, 'Assunto não encontrado.');
            end;
            if l_ass.ativo <> 'S' then
                raise_application_error(c_err_dados, 'O assunto está inativo.');
            end if;
        end if;

        l_resp_id := case when portal then l_ass.responsavel_padrao_id
                          else coalesce(p_responsavel_id, l_ass.responsavel_padrao_id) end;
        if l_resp_id is not null then
            begin
                l_resp_nome := nome_responsavel(l_esc, l_resp_id);
            exception
                when others then
                    -- responsável padrão inativo: abre sem responsável
                    if sqlcode = c_err_dados and (portal or p_responsavel_id is null) then
                        l_resp_id := null;
                    else
                        raise;
                    end if;
            end;
        end if;

        -- numeração: ano/sequencial do escritório (a linha travada serializa)
        update protocolo_numeracao
           set ultimo = ultimo + 1
         where escritorio_id = l_esc
           and ano = l_ano
        returning ultimo into l_seq;
        if sql%rowcount = 0 then
            begin
                insert into protocolo_numeracao (escritorio_id, ano, ultimo) values (l_esc, l_ano, 1);
                l_seq := 1;
            exception
                when dup_val_on_index then
                    update protocolo_numeracao
                       set ultimo = ultimo + 1
                     where escritorio_id = l_esc
                       and ano = l_ano
                    returning ultimo into l_seq;
            end;
        end if;

        l_nome  := autor_nome_atual;
        l_autor := autor_id_atual(l_esc);
        insert into protocolo (escritorio_id, ano, sequencial, cliente_id, assunto_id, titulo, descricao,
                               origem, aberto_por_id, aberto_por_nome, responsavel_id, responsavel_nome,
                               prioridade, situacao, prazo_em, ultima_interacao_lado)
        values (l_esc, l_ano, l_seq, l_cli, p_assunto_id, l_titulo, p_descricao,
                case when l_lado = c_lado_cliente then c_lado_cliente else c_lado_escritorio end,
                l_autor, l_nome, l_resp_id, l_resp_nome,
                l_prior, c_sit_aberto,
                case when l_ass.prazo_dias is not null then trunc(sysdate) + l_ass.prazo_dias end,
                l_lado)
        returning protocolo_id into l_p.protocolo_id;

        l_p := carregar(l_p.protocolo_id);
        l_inter := registrar(l_p, 'ABERTURA', nvl(p_descricao, l_titulo), null, c_sit_aberto, 'S');
        pkg_ecloud_protocolo_arquivo.anexar_temporarios(l_p.protocolo_id, l_inter, p_arquivos);
        l_qtd := pkg_ecloud_protocolo_notif.enfileirar(l_p.protocolo_id, l_inter, pkg_ecloud_protocolo_notif.c_ev_abertura);
        return l_p.protocolo_id;
    exception
        when others then
            rollback to antes_de_abrir;
            raise;
    end abrir;

    function responder(
        p_protocolo_id      in number,
        p_texto             in varchar2,
        p_arquivos          in varchar2 default null,
        p_aguardar_cliente  in varchar2 default 'N') return number
    is
        l_p        protocolo%rowtype;
        l_texto    varchar2(32767) := trim(p_texto);
        l_lado     varchar2(10) := lado_atual;
        l_aguardar boolean;
        l_nova     varchar2(20);
        l_tipo     varchar2(20);
        l_inter    number;
        l_qtd      number;
    begin
        savepoint antes_de_responder;
        l_p := exigir(p_protocolo_id, 'RESPONDER');
        if l_texto is null and trim(p_arquivos) is null then
            raise_application_error(c_err_dados, 'Escreva a mensagem ou anexe um arquivo.');
        end if;
        exigir_texto(l_texto, 'A mensagem', 4000);
        l_aguardar := l_lado <> c_lado_cliente and nvl(upper(trim(p_aguardar_cliente)), 'N') = 'S';
        l_nova := case
                      when l_aguardar then c_sit_aguardando
                      when l_p.situacao in (c_sit_aberto, c_sit_aguardando) then c_sit_andamento
                      else l_p.situacao
                  end;
        l_tipo := case when l_texto is null then 'ARQUIVO' else 'MENSAGEM' end;

        l_inter := registrar(l_p, l_tipo, l_texto,
                             case when l_nova <> l_p.situacao then l_p.situacao end,
                             case when l_nova <> l_p.situacao then l_nova end, 'S');
        if l_nova <> l_p.situacao then
            update protocolo set situacao = l_nova where protocolo_id = p_protocolo_id;
        end if;
        pkg_ecloud_protocolo_arquivo.anexar_temporarios(p_protocolo_id, l_inter, p_arquivos);
        l_qtd := pkg_ecloud_protocolo_notif.enfileirar(p_protocolo_id, l_inter,
                     case when l_aguardar then pkg_ecloud_protocolo_notif.c_ev_aguardando
                          when l_tipo = 'ARQUIVO' then pkg_ecloud_protocolo_notif.c_ev_arquivo
                          else pkg_ecloud_protocolo_notif.c_ev_mensagem end);
        return l_inter;
    exception
        when others then
            rollback to antes_de_responder;
            raise;
    end responder;

    function nota_interna(
        p_protocolo_id  in number,
        p_texto         in varchar2,
        p_arquivos      in varchar2 default null) return number
    is
        l_p     protocolo%rowtype;
        l_texto varchar2(32767) := trim(p_texto);
        l_inter number;
    begin
        savepoint antes_da_nota;
        l_p := exigir(p_protocolo_id, 'NOTA_INTERNA');
        if l_texto is null and trim(p_arquivos) is null then
            raise_application_error(c_err_dados, 'Escreva a nota ou anexe um arquivo.');
        end if;
        exigir_texto(l_texto, 'A nota', 4000);
        l_inter := registrar(l_p, 'NOTA_INTERNA', l_texto, null, null, 'N');
        pkg_ecloud_protocolo_arquivo.anexar_temporarios(p_protocolo_id, l_inter, p_arquivos);
        return l_inter;
    exception
        when others then
            rollback to antes_da_nota;
            raise;
    end nota_interna;

    procedure mudar_situacao(
        p_protocolo_id  in number,
        p_situacao      in varchar2,
        p_texto         in varchar2 default null)
    is
        l_p     protocolo%rowtype;
        l_sit   varchar2(20) := upper(trim(p_situacao));
        l_inter number;
        l_qtd   number;
    begin
        l_p := exigir(p_protocolo_id, 'SITUACAO');
        if l_sit is null or l_sit not in (c_sit_andamento, c_sit_aguardando) then
            raise_application_error(c_err_dados,
                'Situação inválida: use EM_ANDAMENTO ou AGUARDANDO_CLIENTE (encerrar e cancelar têm botão próprio).');
        end if;
        exigir_texto(trim(p_texto), 'O texto', 4000);
        if l_sit = l_p.situacao then
            return;
        end if;
        l_inter := registrar(l_p, 'SITUACAO', trim(p_texto), l_p.situacao, l_sit, 'S');
        update protocolo set situacao = l_sit where protocolo_id = p_protocolo_id;
        if l_sit = c_sit_aguardando then
            l_qtd := pkg_ecloud_protocolo_notif.enfileirar(p_protocolo_id, l_inter,
                                                           pkg_ecloud_protocolo_notif.c_ev_aguardando);
        end if;
    end mudar_situacao;

    procedure atribuir(p_protocolo_id in number, p_responsavel_id in number) is
        l_p     protocolo%rowtype;
        l_nome  varchar2(150);
        l_inter number;
        l_qtd   number;
    begin
        l_p := exigir(p_protocolo_id, 'ATRIBUIR');
        if nvl(p_responsavel_id, -1) = nvl(l_p.responsavel_id, -1) then
            return;
        end if;
        l_nome := nome_responsavel(l_p.escritorio_id, p_responsavel_id);
        update protocolo
           set responsavel_id   = p_responsavel_id,
               responsavel_nome = l_nome
         where protocolo_id = p_protocolo_id;
        l_inter := registrar(l_p, 'RESPONSAVEL',
                             case when l_nome is null then 'Protocolo sem responsável.'
                                  else 'Responsável: ' || l_nome || '.' end,
                             null, null, 'N');
        if p_responsavel_id is not null then
            l_qtd := pkg_ecloud_protocolo_notif.enfileirar(p_protocolo_id, l_inter,
                                                           pkg_ecloud_protocolo_notif.c_ev_responsavel);
        end if;
    end atribuir;

    procedure alterar(
        p_protocolo_id  in number,
        p_assunto_id    in number,
        p_prioridade    in varchar2,
        p_prazo_em      in date)
    is
        l_p      protocolo%rowtype;
        l_prior  varchar2(10) := upper(trim(p_prioridade));
        l_existe number;
        l_texto  varchar2(4000);
        l_inter  number;
    begin
        l_p := exigir(p_protocolo_id, 'ALTERAR');
        exigir_prioridade(l_prior);
        if p_assunto_id is not null then
            select count(*) into l_existe
              from protocolo_assunto
             where assunto_id = p_assunto_id
               and escritorio_id = l_p.escritorio_id;
            if l_existe = 0 then
                raise_application_error(c_err_dados, 'Assunto não encontrado.');
            end if;
        end if;
        if nvl(p_assunto_id, -1) <> nvl(l_p.assunto_id, -1) then
            l_texto := l_texto || 'Assunto alterado. ';
        end if;
        if l_prior <> l_p.prioridade then
            l_texto := l_texto || 'Prioridade: ' || l_prior || '. ';
        end if;
        if nvl(p_prazo_em, date '1900-01-01') <> nvl(l_p.prazo_em, date '1900-01-01') then
            l_texto := l_texto || 'Prazo: ' || nvl(to_char(p_prazo_em, 'DD/MM/YYYY'), 'sem prazo') || '. ';
        end if;
        if l_texto is null then
            return;
        end if;
        update protocolo
           set assunto_id = p_assunto_id,
               prioridade = l_prior,
               prazo_em   = trunc(p_prazo_em)
         where protocolo_id = p_protocolo_id;
        -- registro interno das alterações (não avisa ninguém)
        l_inter := registrar(l_p, 'NOTA_INTERNA', trim(l_texto), null, null, 'N');
    end alterar;

    procedure encerrar(p_protocolo_id in number, p_motivo in varchar2) is
        l_p      protocolo%rowtype;
        l_motivo varchar2(32767) := trim(p_motivo);
        l_inter  number;
        l_qtd    number;
        l_autor  number;
    begin
        l_p := exigir(p_protocolo_id, 'ENCERRAR');
        if l_motivo is null then
            raise_application_error(c_err_dados, 'Escreva o resumo do encerramento (o cliente recebe este texto).');
        end if;
        exigir_texto(l_motivo, 'O resumo', 4000);
        l_autor := autor_id_atual(l_p.escritorio_id);
        update protocolo
           set situacao            = c_sit_encerrado,
               encerrado_em        = systimestamp,
               encerrado_por_id    = l_autor,
               motivo_encerramento = l_motivo
         where protocolo_id = p_protocolo_id;
        l_inter := registrar(l_p, 'ENCERRAMENTO', l_motivo, l_p.situacao, c_sit_encerrado, 'S');
        l_qtd := pkg_ecloud_protocolo_notif.enfileirar(p_protocolo_id, l_inter,
                                                       pkg_ecloud_protocolo_notif.c_ev_encerramento);
    end encerrar;

    procedure reabrir(p_protocolo_id in number, p_motivo in varchar2) is
        l_p     protocolo%rowtype;
        l_inter number;
        l_qtd   number;
    begin
        l_p := exigir(p_protocolo_id, 'REABRIR');
        exigir_texto(trim(p_motivo), 'O motivo', 4000);
        -- a avaliação depende do encerramento (PROTOCOLO_AVAL_SIT_CK): o
        -- registro dela fica na linha do tempo (interação AVALIACAO)
        update protocolo
           set situacao             = c_sit_andamento,
               encerrado_em         = null,
               encerrado_por_id     = null,
               avaliacao            = null,
               avaliacao_comentario = null,
               avaliado_em          = null
         where protocolo_id = p_protocolo_id;
        l_inter := registrar(l_p, 'REABERTURA', nvl(trim(p_motivo), 'Protocolo reaberto.'),
                             c_sit_encerrado, c_sit_andamento, 'S');
        l_qtd := pkg_ecloud_protocolo_notif.enfileirar(p_protocolo_id, l_inter,
                                                       pkg_ecloud_protocolo_notif.c_ev_reabertura);
    end reabrir;

    procedure cancelar(p_protocolo_id in number, p_motivo in varchar2) is
        l_ctx   pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_p     protocolo%rowtype;
        l_inter number;
        l_qtd   number;
        l_autor number;
        l_motivo varchar2(4000);
    begin
        l_p := exigir(p_protocolo_id, 'CANCELAR');
        exigir_texto(trim(p_motivo), 'O motivo', 4000);
        l_autor  := autor_id_atual(l_p.escritorio_id);
        l_motivo := case when portal then l_p.motivo_encerramento else trim(p_motivo) end;
        -- o portal não grava MOTIVO_ENCERRAMENTO (trigger): o motivo dele fica
        -- só na interação
        update protocolo
           set situacao            = c_sit_cancelado,
               encerrado_em        = systimestamp,
               encerrado_por_id    = l_autor,
               motivo_encerramento = l_motivo
         where protocolo_id = p_protocolo_id;
        l_inter := registrar(l_p, 'CANCELAMENTO', nvl(trim(p_motivo), 'Protocolo cancelado.'),
                             l_p.situacao, c_sit_cancelado, 'S');
        l_qtd := pkg_ecloud_protocolo_notif.enfileirar(p_protocolo_id, l_inter,
                                                       pkg_ecloud_protocolo_notif.c_ev_cancelamento);
        -- os links deixam de valer (o portal não revoga: roda como sistema)
        pkg_ecloud_ctx.definir_contexto_sistema(l_p.escritorio_id);
        pkg_ecloud_portal.revogar_links(p_protocolo_id => p_protocolo_id, p_motivo => 'Protocolo cancelado');
        pkg_ecloud_ctx.restaurar(l_ctx);
    exception
        when others then
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end cancelar;

    procedure avaliar(p_protocolo_id in number, p_nota in number, p_comentario in varchar2 default null) is
        l_p     protocolo%rowtype;
        l_inter number;
    begin
        l_p := exigir(p_protocolo_id, 'AVALIAR');
        if p_nota is null or p_nota not in (1, 2, 3, 4, 5) then
            raise_application_error(c_err_dados, 'A nota vai de 1 a 5.');
        end if;
        exigir_texto(trim(p_comentario), 'O comentário', 1000);
        update protocolo
           set avaliacao            = p_nota,
               avaliacao_comentario = trim(p_comentario),
               avaliado_em          = systimestamp
         where protocolo_id = p_protocolo_id;
        l_inter := registrar(l_p, 'AVALIACAO',
                             'Nota ' || p_nota || ' de 5.'
                             || case when trim(p_comentario) is not null then ' ' || trim(p_comentario) end,
                             null, null, 'S');
    end avaliar;

    function pode(p_protocolo_id in number, p_acao in varchar2) return varchar2 is
        l protocolo%rowtype;
    begin
        l := carregar(p_protocolo_id);
        return case when pode_acao(l, p_acao) then 'S' else 'N' end;
    exception
        when others then
            return 'N';
    end pode;

    procedure revisar_prazos(p_escritorio_id in number default null) is
        l_ctx  pkg_ecloud_ctx.t_contexto := pkg_ecloud_ctx.guardar;
        l_dias number;
        l_qtd  number;
    begin
        if not sistema and not nvl(pkg_ecloud_ctx.is_admin_plataforma, false)
           and pkg_ecloud_ctx.modo is not null then
            raise_application_error(c_err_nao_permitido, 'Só o job revisa os prazos dos protocolos.');
        end if;
        pkg_ecloud_ctx.definir_contexto_sistema;
        l_dias := reabertura_dias;

        -- vence em C_AVISO_PRAZO_DIAS: um aviso por protocolo por dia
        for p in (select p.protocolo_id
                    from protocolo p
                   where p.situacao not in (c_sit_encerrado, c_sit_cancelado)
                     and (p_escritorio_id is null or p.escritorio_id = p_escritorio_id)
                     and p.prazo_em = trunc(sysdate) + c_aviso_prazo_dias
                     and not exists (select 1
                                       from protocolo_notificacao n
                                      where n.protocolo_id = p.protocolo_id
                                        and n.evento = pkg_ecloud_protocolo_notif.c_ev_prazo
                                        and n.criado_em >= trunc(systimestamp)))
        loop
            l_qtd := pkg_ecloud_protocolo_notif.enfileirar(p.protocolo_id, null, pkg_ecloud_protocolo_notif.c_ev_prazo);
        end loop;

        -- links dos encerrados há mais que o prazo de reabertura
        update protocolo_link l
           set revogado_em      = systimestamp,
               motivo_revogacao = 'Prazo de reabertura encerrado'
         where l.revogado_em is null
           and (p_escritorio_id is null or l.escritorio_id = p_escritorio_id)
           and exists (select 1
                         from protocolo p
                        where p.protocolo_id = l.protocolo_id
                          and p.situacao = c_sit_encerrado
                          and p.encerrado_em < systimestamp - numtodsinterval(l_dias, 'DAY'));
        commit;
        pkg_ecloud_ctx.restaurar(l_ctx);
    exception
        when others then
            rollback;
            pkg_ecloud_ctx.restaurar(l_ctx);
            raise;
    end revisar_prazos;

    ----------------------------------------------------------------------------
    -- Apoio às telas
    ----------------------------------------------------------------------------
    function rotulo_situacao(p_situacao in varchar2) return varchar2 deterministic is
    begin
        return case p_situacao
                   when c_sit_aberto     then 'Aberto'
                   when c_sit_andamento  then 'Em andamento'
                   when c_sit_aguardando then 'Aguardando o cliente'
                   when c_sit_encerrado  then 'Encerrado'
                   when c_sit_cancelado  then 'Cancelado'
                   else p_situacao
               end;
    end rotulo_situacao;

    function rotulo_prioridade(p_prioridade in varchar2) return varchar2 deterministic is
    begin
        return case p_prioridade
                   when 'BAIXA'   then 'Baixa'
                   when 'NORMAL'  then 'Normal'
                   when 'ALTA'    then 'Alta'
                   when 'URGENTE' then 'Urgente'
                   else p_prioridade
               end;
    end rotulo_prioridade;

    function linha_do_tempo_html(p_protocolo_id in number, p_pagina in pls_integer) return clob is
        l_html  clob;
        l_item  varchar2(30) := 'P' || p_pagina || '_ARQUIVO_ID';
        l_apex  boolean := sys_context('APEX$SESSION', 'APP_SESSION') is not null;
        l_url   varchar2(4000);
        l_arqs  varchar2(32767);

        function esc(p_texto in varchar2) return varchar2 is
        begin
            -- quebras de linha do texto viram <br> depois de escapar
            return replace(apex_escape.html(p_texto), chr(10), '<br>');
        end esc;

        function tamanho(p_bytes in number) return varchar2 is
        begin
            return case
                       when p_bytes >= 1048576 then to_char(round(p_bytes / 1048576, 1), 'FM9990D0', 'nls_numeric_characters='',.''') || ' MB'
                       when p_bytes >= 1024    then to_char(ceil(p_bytes / 1024)) || ' KB'
                       else to_char(p_bytes) || ' bytes'
                   end;
        end tamanho;

        function acao(p_tipo in varchar2, p_de in varchar2, p_para in varchar2) return varchar2 is
        begin
            return case p_tipo
                       when 'ABERTURA'         then 'abriu o protocolo'
                       when 'MENSAGEM'         then 'escreveu'
                       when 'NOTA_INTERNA'     then 'nota interna (o cliente não vê)'
                       when 'ARQUIVO'          then 'enviou arquivos'
                       when 'SITUACAO'         then 'mudou a situação: ' || rotulo_situacao(p_de) || ' → ' || rotulo_situacao(p_para)
                       when 'RESPONSAVEL'      then 'mudou o responsável (o cliente não vê)'
                       when 'ENCERRAMENTO'     then 'encerrou o protocolo'
                       when 'REABERTURA'       then 'reabriu o protocolo'
                       when 'CANCELAMENTO'     then 'cancelou o protocolo'
                       when 'AVALIACAO'        then 'avaliou o atendimento'
                       when 'ARQUIVO_REMOVIDO' then 'removeu um arquivo'
                       else lower(p_tipo)
                   end;
        end acao;
    begin
        l_html := '<ol class="ec-timeline">';
        -- o VPD limita as linhas ao escritório, ao cliente do portal ou ao link
        for i in (select interacao_id, tipo, texto, situacao_de, situacao_para, visivel_cliente,
                         autor_nome, autor_lado, criado_em
                    from protocolo_interacao
                   where protocolo_id = p_protocolo_id
                   order by criado_em, interacao_id)
        loop
            l_arqs := null;
            for a in (select arquivo_id, nome_original, bytes, situacao
                        from protocolo_arquivo
                       where interacao_id = i.interacao_id
                         and protocolo_id = p_protocolo_id
                       order by arquivo_id)
            loop
                if a.situacao = 'ARMAZENADO' then
                    l_url := case when l_apex then
                                 apex_page.get_url(p_page    => p_pagina,
                                                   p_request => 'ARQUIVO',
                                                   p_items   => l_item,
                                                   p_values  => to_char(a.arquivo_id))
                             else '#arquivo-' || a.arquivo_id end;
                    -- HTML (e não HTML_ATTRIBUTE, que troca até '#', '/' e '?' por entidades)
                    l_arqs := l_arqs || '<li><span class="fa fa-paperclip" aria-hidden="true"></span> <a href="'
                           || apex_escape.html(l_url) || '" target="_blank" rel="noopener">'
                           || esc(a.nome_original) || '</a> <span class="ec-timeline__size">('
                           || tamanho(a.bytes) || ')</span></li>';
                else
                    l_arqs := l_arqs || '<li class="is-removed"><span class="fa fa-ban" aria-hidden="true"></span> '
                           || esc(a.nome_original) || ' (removido)</li>';
                end if;
            end loop;

            l_html := l_html
                || '<li class="ec-timeline__item ec-timeline__item--' || lower(i.autor_lado)
                || case when i.visivel_cliente = 'N' then ' ec-timeline__item--interna' end || '">'
                || '<div class="ec-timeline__head"><strong>'
                || esc(coalesce(i.autor_nome, case i.autor_lado when c_lado_sistema then 'Ecloud'
                                                                when c_lado_cliente then 'Cliente'
                                                                else 'Escritório' end))
                || '</strong> <span class="ec-timeline__acao">' || esc(acao(i.tipo, i.situacao_de, i.situacao_para))
                || '</span> <time>' || to_char(i.criado_em, 'DD/MM/YYYY HH24:MI') || '</time></div>'
                || case when i.texto is not null then '<div class="ec-timeline__texto">' || esc(i.texto) || '</div>' end
                || case when l_arqs is not null then '<ul class="ec-timeline__arquivos">' || l_arqs || '</ul>' end
                || '</li>';
        end loop;
        return l_html || '</ol>';
    end linha_do_tempo_html;
end pkg_ecloud_protocolo;
/
