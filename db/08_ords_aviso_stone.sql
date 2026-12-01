--------------------------------------------------------------------------------
-- 08_ords_aviso_stone.sql
-- Endpoints REST (ORDS) que recebem os avisos (webhooks) da Stone e da
-- Focus NFe (NFS-e Nacional), no mesmo módulo ecloud.avisos:
--
--   POST <WEBHOOK_BASE_URL>/ecloud/stone/<STONE_WEBHOOK_TOKEN>
--   POST <WEBHOOK_BASE_URL>/ecloud/focus/<FOCUS_WEBHOOK_TOKEN>
--
-- Focus: o gatilho nfsen é cadastrado à mão no painel da Focus para cada
-- empresa, sempre com a mesma URL (PKG_NFSEN.url_webhook). O handler repassa
-- o corpo para PKG_NFSEN.RECEBER_AVISO, que acha a nota pelo ref e relê a nota
-- na Focus (o aviso também não vale como resultado).
--
-- O token no caminho é o segredo do endpoint (RTC_CONFIG.STONE_WEBHOOK_TOKEN,
-- sorteado em 05_dados_iniciais.sql). O handler só repassa o corpo para
-- PKG_ECLOUD_ASSINATURA.RECEBER_AVISO, que responde 404 (token errado),
-- 400 (corpo inválido), 200 (guardado) ou 500. O aviso nunca vale como prova
-- de pagamento: ele só dispara a releitura do pedido na Stone.
--
-- Honorários (docs/12-honorarios.md), módulo ecloud.honorarios:
--
--   POST <HONORARIO_AVISO_BASE_URL>/honorarios/aviso/<stone|asaas>/<AVISO_TOKEN>
--
-- Uma URL por conta do escritório (PKG_HONORARIO.url_aviso). O token da URL
-- acha a conta e o escritório; no Asaas o cabeçalho asaas-access-token ainda
-- precisa conferir com o SHA-256 guardado (401 se não conferir). O handler
-- grava o aviso (PKG_HONORARIO.RECEBER_AVISO) e já processa (releitura no
-- provedor com a credencial da conta). Responde 200 também para rota ou
-- cobrança desconhecida (o provedor não insiste), 400 para corpo que não é
-- JSON e 500 para erro interno.
--
-- Idempotente (redefine os módulos inteiros). Sem ORDS no banco, só avisa.
-- Executar conectado como o schema da aplicação (chamado por instalar.sql).
--------------------------------------------------------------------------------
declare
    l_ords   number;
    l_schema number;
begin
    select count(*) into l_ords
      from all_objects
     where object_name = 'ORDS'
       and object_type in ('PACKAGE', 'SYNONYM');
    if l_ords = 0 then
        dbms_output.put_line('AVISO: ORDS não encontrado; o endpoint dos avisos da Stone não foi criado.');
        return;
    end if;

    -- schema habilitado para REST (no Autonomous costuma já estar, pelo APEX)
    execute immediate 'select count(*) from user_ords_schemas' into l_schema;
    if l_schema = 0 then
        execute immediate q'[
            begin
                ords.enable_schema(p_enabled             => true,
                                   p_schema              => user,
                                   p_url_mapping_type    => 'BASE_PATH',
                                   p_url_mapping_pattern => lower(user),
                                   p_auto_rest_auth      => true);
            end;]';
    end if;

    execute immediate q'[
        begin
            ords.define_module(
                p_module_name    => 'ecloud.avisos',
                p_base_path      => '/ecloud/',
                p_items_per_page => 0,
                p_status         => 'PUBLISHED',
                p_comments       => 'Ecloud: avisos (webhooks) da Stone e da Focus NFe');
            ords.define_template(
                p_module_name    => 'ecloud.avisos',
                p_pattern        => 'stone/:token',
                p_comments       => 'Token secreto no caminho (RTC_CONFIG.STONE_WEBHOOK_TOKEN)');
            ords.define_handler(
                p_module_name    => 'ecloud.avisos',
                p_pattern        => 'stone/:token',
                p_method         => 'POST',
                p_source_type    => ords.source_type_plsql,
                p_mimes_allowed  => null,
                p_comments       => 'Guarda o aviso e relê o pedido na Stone',
                p_source         => q'~
declare
    l_status number;
begin
    l_status := pkg_ecloud_assinatura.receber_aviso(:token, :body_text);
    :status_code := l_status;
end;~');
            ords.define_template(
                p_module_name    => 'ecloud.avisos',
                p_pattern        => 'focus/:token',
                p_comments       => 'Token secreto no caminho (RTC_CONFIG.FOCUS_WEBHOOK_TOKEN)');
            ords.define_handler(
                p_module_name    => 'ecloud.avisos',
                p_pattern        => 'focus/:token',
                p_method         => 'POST',
                p_source_type    => ords.source_type_plsql,
                p_mimes_allowed  => null,
                p_comments       => 'Guarda o aviso nfsen e relê a NFS-e na Focus',
                p_source         => q'~
declare
    l_status number;
begin
    l_status := pkg_nfsen.receber_aviso(:token, :body_text);
    :status_code := l_status;
end;~');
            ords.define_module(
                p_module_name    => 'ecloud.honorarios',
                p_base_path      => '/honorarios/',
                p_items_per_page => 0,
                p_status         => 'PUBLISHED',
                p_comments       => 'Ecloud: avisos (webhooks) das cobranças de honorários (Stone e Asaas do escritório)');
            ords.define_template(
                p_module_name    => 'ecloud.honorarios',
                p_pattern        => 'aviso/:provedor/:token',
                p_comments       => 'Provedor (stone|asaas) e AVISO_TOKEN da conta do escritório');
            ords.define_handler(
                p_module_name    => 'ecloud.honorarios',
                p_pattern        => 'aviso/:provedor/:token',
                p_method         => 'POST',
                p_source_type    => ords.source_type_plsql,
                p_mimes_allowed  => null,
                p_comments       => 'Guarda o aviso e relê a cobrança no provedor',
                p_source         => q'~
declare
    l_aviso number;
begin
    l_aviso := pkg_honorario.receber_aviso(:provedor, :token, :body_text, :asaas_token);
    if l_aviso is not null then
        pkg_honorario.processar_avisos(l_aviso);
    end if;
    :status_code := 200;
exception
    when others then
        :status_code := case sqlcode when -20219 then 401 when -20214 then 400 else 500 end;
end;~');
            ords.define_parameter(
                p_module_name        => 'ecloud.honorarios',
                p_pattern            => 'aviso/:provedor/:token',
                p_method             => 'POST',
                p_name               => 'asaas-access-token',
                p_bind_variable_name => 'asaas_token',
                p_source_type        => 'HEADER',
                p_param_type         => 'STRING',
                p_access_method      => 'IN',
                p_comments           => 'authToken do webhook do Asaas (conferido pelo SHA-256)');
            commit;
        end;]';
    dbms_output.put_line('OK: endpoints POST .../ecloud/stone/:token, .../ecloud/focus/:token e '
                         || '.../honorarios/aviso/:provedor/:token publicados no ORDS.');
end;
/
