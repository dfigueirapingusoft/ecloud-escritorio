--------------------------------------------------------------------------------
-- 03g_pacotes_spec_protocolo.sql
-- Specs do módulo Protocolo. Chamado por 03_pacotes_spec.sql (depois do 03f).
-- Bodies em 06g_pacotes_body_protocolo.sql (fase 2).
-- Tabelas em 01g_tabelas_protocolo.sql; VPD e link mágico (USAR_LINK) em
-- 02_vpd.sql; regras em docs/10-protocolo.md.
--
-- Ordem: PKG_ECLOUD_PORTAL, PKG_ECLOUD_PROTOCOLO_ARQUIVO,
--        PKG_ECLOUD_PROTOCOLO_NOTIF, PKG_ECLOUD_PROTOCOLO.
-- Idempotente (CREATE OR REPLACE).
--
-- Quem chama: as páginas do escritório (120 a 123, 21) e do portal (130 a
-- 134) chamam só estes pacotes; nenhuma página grava direto nas tabelas.
-- O mesmo pacote atende o escritório, o perfil CLIENTE e o link mágico: o
-- lado vem do contexto (PKG_ECLOUD_CTX.is_portal) e o VPD já limita as
-- linhas visíveis; o pacote confere as regras de cada ação.
--
-- Convenção de erros (RAISE_APPLICATION_ERROR), mensagens em português
-- prontas para a página:
--   -20190 protocolo/arquivo/pessoa não encontrado ou ação não permitida
--          para quem está pedindo (inclui as travas dos triggers do portal)
--   -20191 a situação do protocolo não permite a ação (ex.: responder um
--          ENCERRADO; reabrir depois do prazo); linha do tempo imutável
--   -20192 dados inválidos (título, assunto, cliente inativo, prioridade,
--          nota da avaliação, texto vazio)
--   -20193 arquivo recusado (extensão, tamanho, arquivos demais por envio)
--   -20194 o Worker de mídia recusou ou não respondeu (o detalhe fica em
--          RTC_CHAMADA_LOG, referência PROTOCOLO_ARQUIVO)
--   -20195 pessoa do portal inválida (e-mail já usado, cliente de outro
--          escritório ou inativo, celular inválido para WhatsApp)
--   -20196 link mágico inválido, vencido ou revogado (PKG_ECLOUD_CTX)
--   -20197 muitas tentativas de link inválido do mesmo IP (PKG_ECLOUD_CTX)
--   -20198 canal de aviso indisponível (reenvio pedido sem Z-API)
-- A Z-API continua com os seus códigos (-20180 a -20182, PKG_ZAPI_API).
--------------------------------------------------------------------------------
set define off

--------------------------------------------------------------------------------
-- PKG_ECLOUD_PORTAL: pessoas do cliente com acesso ao portal e links mágicos.
--
-- Portal: a pessoa é um USUARIO com PERFIL = 'CLIENTE' e CLIENTE_ID; entra
-- pelo mesmo login próprio (PKG_ECLOUD_AUTH) e só vê os protocolos do
-- cliente dela. O convite manda por e-mail o link de definição da primeira
-- senha (PKG_ECLOUD_AUTH.gerar_token_definicao), template
-- ECLOUD_CONVITE_PORTAL. Não conta no limite de usuários do plano.
--
-- Link mágico: preso a um protocolo e a um destinatário (pessoa do portal ou
-- o contato do CLIENTE), validade de RTC_CONFIG PROTOCOLO_LINK_DIAS (7). Só
-- o SHA-256 do token fica em PROTOCOLO_LINK; o token vai na mensagem. A
-- página pública 133 chama PKG_ECLOUD_CTX.usar_link, que liga o link à
-- sessão do APEX, e redireciona para a 134 sem o token na URL.
--------------------------------------------------------------------------------
create or replace package pkg_ecloud_portal
authid definer
as
    c_err_nao_permitido   constant number := -20190;
    c_err_pessoa          constant number := -20195;

    c_template_convite    constant varchar2(60) := 'ECLOUD_CONVITE_PORTAL';
    c_pagina_link         constant pls_integer  := 133;     -- pública, troca o token pela sessão
    c_item_token          constant varchar2(30) := 'P133_TOKEN';
    c_alias_link          constant varchar2(30) := 'link';   -- alias da página 133 (URL amigável)
    c_alias_senha         constant varchar2(30) := 'redefinir-senha';   -- alias da 112
    c_link_dias_padrao    constant pls_integer  := 7;       -- sem PROTOCOLO_LINK_DIAS

    -- Convida uma pessoa do cliente (ADMINISTRADOR ou CONTADOR do escritório).
    -- Cria o USUARIO (USERNAME = e-mail), manda o convite e devolve o
    -- USUARIO_ID. p_notificar_whatsapp = 'S' exige celular válido (o aceite
    -- é da pessoa; o escritório só registra o que ela autorizou).
    -- Erros: -20190 (perfil sem permissão), -20195.
    function convidar(
        p_cliente_id          in number,
        p_nome                in varchar2,
        p_email               in varchar2,
        p_celular             in varchar2 default null,
        p_notificar_whatsapp  in varchar2 default 'N') return number;

    -- Gera outro link de primeira senha e manda o convite de novo.
    procedure reenviar_convite(p_usuario_id in number);

    -- Desativa (ATIVO = 'N') ou reativa a pessoa do portal. Desativar revoga
    -- os links mágicos dela.
    procedure definir_ativo(p_usuario_id in number, p_ativo in varchar2);

    -- Preferências de aviso da pessoa logada (qualquer perfil): celular,
    -- e-mail e WhatsApp ('S'/'N'). WhatsApp exige celular válido (-20195).
    procedure minhas_notificacoes(
        p_celular             in varchar2,
        p_notificar_email     in varchar2,
        p_notificar_whatsapp  in varchar2);

    -- Gera um link mágico e devolve a URL absoluta (RTC_CONFIG
    -- PROTOCOLO_APP_URL + alias da página 133 + token). Só para o sistema
    -- (fila de avisos); p_usuario_id nulo = contato do CLIENTE. Não faz commit.
    function gerar_link(
        p_protocolo_id  in number,
        p_usuario_id    in number,
        p_canal         in varchar2,
        p_destino       in varchar2,
        p_nome          in varchar2 default null) return varchar2;

    -- LINK_ID do último GERAR_LINK desta sessão (a fila grava no aviso).
    function ultimo_link_id return number;

    -- Revoga os links ativos do protocolo (cancelamento, fim do prazo de
    -- reabertura) ou de uma pessoa (p_usuario_id).
    procedure revogar_links(
        p_protocolo_id  in number   default null,
        p_usuario_id    in number   default null,
        p_motivo        in varchar2 default null);
end pkg_ecloud_portal;
/

--------------------------------------------------------------------------------
-- PKG_ECLOUD_PROTOCOLO_ARQUIVO: arquivos do protocolo no Cloudflare R2.
--
-- Contrato: docs/contratos/openapi-midia.json (Worker de mídia). Toda
-- chamada vai por PKG_RTC_HTTP (serviço MIDIA, Web Credential
-- MIDIA_UPLOAD_TOKEN) e fica em RTC_CHAMADA_LOG com referência
-- PROTOCOLO_ARQUIVO, sem o conteúdo do arquivo e com a URL assinada como
-- "***" (o link vale 5 minutos, mas não deve ficar no log).
--
--   envio     PUT    C_PATH_MIDIA_OBJETOS/protocolos/<esc>/<prot>/<32 hex>.<ext>
--   download  POST   C_PATH_MIDIA_LINKS {chave, nomeArquivo, validadeSegundos}
--                    -> {url, expiraEm}; a página redireciona para a URL e o
--                    arquivo vai do R2 direto para o navegador.
--   remoção   DELETE C_PATH_MIDIA_OBJETOS/<chave>
--
-- O Content-Type gravado vem da extensão (lista fixa abaixo), nunca do que
-- o navegador mandou. O nome original não entra na chave do R2.
--------------------------------------------------------------------------------
create or replace package pkg_ecloud_protocolo_arquivo
authid definer
as
    c_err_nao_permitido   constant number := -20190;
    c_err_situacao        constant number := -20191;
    c_err_arquivo         constant number := -20193;
    c_err_worker          constant number := -20194;

    c_pasta               constant varchar2(20) := 'protocolos';
    c_link_validade_seg   constant pls_integer  := 300;
    -- padrões quando a chave não existe em RTC_CONFIG
    c_tamanho_max_mb      constant pls_integer  := 25;
    c_arquivos_por_envio  constant pls_integer  := 10;
    c_extensoes_padrao    constant varchar2(200) :=
        'pdf,xml,jpg,jpeg,png,xlsx,xls,docx,doc,csv,txt,ofx,zip';

    -- Extensões aceitas (RTC_CONFIG PROTOCOLO_EXTENSOES, minúsculas, por vírgula).
    function extensoes_aceitas return varchar2;

    -- Tamanho máximo por arquivo em bytes (PROTOCOLO_TAMANHO_MAX_MB).
    function tamanho_maximo_bytes return number;

    -- Content-Type pela extensão: pdf application/pdf; xml application/xml;
    -- jpg/jpeg image/jpeg; png image/png; xlsx e docx os tipos OOXML; xls
    -- application/vnd.ms-excel; doc application/msword; csv text/csv; txt
    -- text/plain; zip application/zip; ofx e demais application/octet-stream.
    function content_type(p_extensao in varchar2) return varchar2 deterministic;

    -- -20193 se a extensão não for aceita, o arquivo estiver vazio ou passar
    -- do tamanho máximo.
    procedure validar(p_nome in varchar2, p_bytes in number);

    -- Envia um arquivo e grava PROTOCOLO_ARQUIVO (LADO e quem enviou vêm do
    -- contexto; arquivo de nota interna fica com VISIVEL_CLIENTE = 'N').
    -- Calcula o SHA-256. Devolve o ARQUIVO_ID. -20190, -20191 (protocolo
    -- encerrado/cancelado), -20193, -20194.
    function anexar(
        p_protocolo_id  in number,
        p_interacao_id  in number,
        p_nome          in varchar2,
        p_conteudo      in blob) return number;

    -- Envia os arquivos de um item File Browse (vários, separados por ':'),
    -- lidos de APEX_APPLICATION_TEMP_FILES, e apaga os temporários. Confere
    -- todos antes de enviar o primeiro (no máximo PROTOCOLO_ARQUIVOS_POR_ENVIO).
    procedure anexar_temporarios(
        p_protocolo_id  in number,
        p_interacao_id  in number,
        p_arquivos      in varchar2);

    -- URL assinada de download (POST /links), válida por C_LINK_VALIDADE_SEG.
    -- O VPD garante que só quem vê o arquivo chega aqui. -20190 se o arquivo
    -- não existe, foi removido ou não é visível; -20194.
    function link_download(p_arquivo_id in number) return varchar2;

    -- Remove do R2 (DELETE) e marca REMOVIDO, com uma interação
    -- ARQUIVO_REMOVIDO. Só quem enviou (ou o escritório para os seus) e com
    -- o protocolo não encerrado. -20190, -20191, -20194.
    procedure remover(p_arquivo_id in number);

    -- Testes sem HTTP: ANEXAR não manda o PUT (CHAMADA_ID nulo), REMOVER não
    -- manda o DELETE e LINK_DOWNLOAD devolve uma URL fictícia. Só liga em
    -- contexto de sistema e fora de uma sessão do APEX.
    procedure simular_worker(p_ligar in boolean default true);
end pkg_ecloud_protocolo_arquivo;
/

--------------------------------------------------------------------------------
-- PKG_ECLOUD_PROTOCOLO_NOTIF: avisos por e-mail e WhatsApp (fila).
--
-- ENFILEIRAR roda na mesma transação da ação (o aviso só existe se a ação
-- gravar) e decide os destinatários: sempre o OUTRO lado de quem agiu (o
-- cliente também recebe a confirmação da abertura que ele mesmo fez); nota
-- interna e troca de responsável nunca vão ao cliente.
--   Escritório: o responsável; sem responsável, os ADMINISTRADOR e CONTADOR
--               ativos do escritório.
--   Cliente:    as pessoas ativas do portal do cliente; sem nenhuma, o
--               contato do CLIENTE (EMAIL e, com aceite, CELULAR).
--   Canais:     e-mail com NOTIFICAR_EMAIL = 'S'; WhatsApp com
--               NOTIFICAR_WHATSAPP = 'S', celular válido e Z-API configurada
--               (sem ela, IGNORADO).
-- Mensagens para o cliente levam um link mágico; para o escritório, o link
-- da página 122. O WhatsApp nunca leva o conteúdo da mensagem nem arquivos.
--
-- PROCESSAR_FILA é o job ECLOUD_PROTOCOLO_NOTIFICAR (a cada minuto, contexto
-- de sistema): pega o que venceu ENVIAR_APOS/PROXIMA_TENTATIVA_EM, junta os
-- avisos do mesmo protocolo, pessoa e canal (AGRUPADO), envia (APEX_MAIL com
-- o template ECLOUD_PROTOCOLO_EVENTO; PKG_ZAPI_API.enviar_texto com
-- referência PROTOCOLO_NOTIF) e reagenda as falhas (1, 5, 15 e 60 minutos;
-- depois ERRO). Faz commit por aviso.
--------------------------------------------------------------------------------
create or replace package pkg_ecloud_protocolo_notif
authid definer
as
    c_err_canal           constant number := -20198;

    c_job_fila            constant varchar2(30) := 'ECLOUD_PROTOCOLO_NOTIFICAR';
    c_job_prazos          constant varchar2(30) := 'ECLOUD_PROTOCOLO_PRAZOS';
    c_template_evento     constant varchar2(60) := 'ECLOUD_PROTOCOLO_EVENTO';
    c_agrupar_minutos     constant pls_integer  := 5;
    c_max_tentativas      constant pls_integer  := 5;
    c_lote                constant pls_integer  := 50;
    c_pagina_protocolo    constant pls_integer  := 122;     -- escritório
    c_pagina_portal       constant pls_integer  := 132;     -- portal (login)
    -- Os links das mensagens são PROTOCOLO_APP_URL || '/' || alias (URL amigável
    -- do APEX), porque o job roda fora do APEX (sem APEX_PAGE.GET_URL).
    c_alias_protocolo     constant varchar2(30) := 'protocolo';      -- página 122
    c_alias_portal        constant varchar2(30) := 'meu-protocolo';  -- página 132

    -- Eventos (PROTOCOLO_NOTIFICACAO.EVENTO)
    c_ev_abertura         constant varchar2(20) := 'ABERTURA';
    c_ev_mensagem         constant varchar2(20) := 'MENSAGEM';
    c_ev_arquivo          constant varchar2(20) := 'ARQUIVO';
    c_ev_aguardando       constant varchar2(20) := 'AGUARDANDO_CLIENTE';
    c_ev_responsavel      constant varchar2(20) := 'RESPONSAVEL';
    c_ev_prazo            constant varchar2(20) := 'PRAZO';
    c_ev_encerramento     constant varchar2(20) := 'ENCERRAMENTO';
    c_ev_reabertura       constant varchar2(20) := 'REABERTURA';
    c_ev_cancelamento     constant varchar2(20) := 'CANCELAMENTO';

    -- Enfileira os avisos de um evento (chamado por PKG_ECLOUD_PROTOCOLO).
    -- Devolve quantas linhas entraram na fila. Não faz commit.
    function enfileirar(
        p_protocolo_id  in number,
        p_interacao_id  in number,
        p_evento        in varchar2) return number;

    -- Job da fila. Devolve quantos avisos foram enviados. p_escritorio_id
    -- limita a um escritório (obrigatório com a simulação ligada, para um
    -- teste nunca marcar como enviado um aviso real de outro escritório).
    function processar_fila(
        p_limite         in pls_integer default c_lote,
        p_escritorio_id  in number      default null) return number;

    -- Volta um aviso em ERRO para PENDENTE (botão "Reenviar" da página 122).
    -- -20198 se o canal for WhatsApp e a Z-API não estiver configurada.
    procedure reenviar(p_notificacao_id in number);

    -- Texto do WhatsApp do aviso (até 1000 caracteres, sem o conteúdo da
    -- mensagem): "Ecloud – <escritório>: o protocolo 2026/000123 (<título>)
    -- recebeu uma resposta. Veja em <link>".
    function texto_whatsapp(p_notificacao_id in number, p_link in varchar2) return varchar2;

    -- Campos do template ECLOUD_PROTOCOLO_EVENTO em JSON: NOME, ESCRITORIO,
    -- NUMERO, TITULO, EVENTO, MENSAGEM (texto da interação visível ao
    -- destinatário), LINK.
    function campos_email(p_notificacao_id in number, p_link in varchar2) return clob;

    -- Cria (ou recria) os jobs da fila (a cada minuto) e dos prazos (diário,
    -- 7h). Idempotente.
    procedure criar_jobs;

    -- Manda um e-mail por template do APEX (APEX_MAIL, remetente
    -- EMAIL_REMETENTE). Fora do APEX liga o workspace de RTC_CONFIG
    -- APEX_WORKSPACE. Devolve o ID do APEX_MAIL_QUEUE (nulo na simulação).
    -- Usado também pelo convite do portal.
    function enviar_email(p_template in varchar2, p_para in varchar2, p_campos in clob) return number;

    -- Testes sem HTTP e sem e-mail: nada sai; o último envio fica em
    -- ULTIMO_ENVIO_SIMULADO ("EMAIL <para> <template> <campos JSON>" ou
    -- "WHATSAPP <telefone> <texto>"). Só liga em contexto de sistema e fora de
    -- uma sessão do APEX.
    procedure simular_envio(p_ligar in boolean default true);
    function simulando return boolean;
    function ultimo_envio_simulado return clob;
end pkg_ecloud_protocolo_notif;
/

--------------------------------------------------------------------------------
-- PKG_ECLOUD_PROTOCOLO: regras do protocolo.
--
-- Situações: ABERTO -> EM_ANDAMENTO <-> AGUARDANDO_CLIENTE -> ENCERRADO
-- (reabre em até RTC_CONFIG PROTOCOLO_REABERTURA_DIAS = 7 dias, voltando a
-- EM_ANDAMENTO) | CANCELADO.
--
-- Quem pode o quê (o lado vem do contexto; o VPD limita as linhas):
--   ação                escritório           perfil CLIENTE      link mágico
--   abrir               sim                  sim (assunto        não
--                                            visível)
--   responder/anexar    sim (até encerrar)   sim (até encerrar)  sim
--   nota interna        sim                  não                 não
--   mudar situação      EM_ANDAMENTO /       não (a resposta     não
--                       AGUARDANDO_CLIENTE   volta a
--                                            EM_ANDAMENTO)
--   atribuir/alterar    sim                  não                 não
--   encerrar            sim                  não                 não
--   reabrir             sim                  até N dias          até N dias
--   cancelar            sim                  se abriu e o        não
--                                            escritório ainda
--                                            não respondeu
--   avaliar             não                  depois de encerrar  depois de encerrar
-- ASSISTENTE do escritório responde e anexa, mas não encerra nem cancela.
--
-- Toda ação grava uma PROTOCOLO_INTERACAO, atualiza ULTIMA_INTERACAO_* e
-- chama PKG_ECLOUD_PROTOCOLO_NOTIF.enfileirar. Os arquivos (nomes do File
-- Browse, separados por ':') vão por PKG_ECLOUD_PROTOCOLO_ARQUIVO depois da
-- interação. Nenhuma rotina faz commit (o APEX faz no fim do processo).
--------------------------------------------------------------------------------
create or replace package pkg_ecloud_protocolo
authid definer
as
    c_err_nao_permitido   constant number := -20190;
    c_err_situacao        constant number := -20191;
    c_err_dados           constant number := -20192;

    -- Situações
    c_sit_aberto          constant varchar2(20) := 'ABERTO';
    c_sit_andamento       constant varchar2(20) := 'EM_ANDAMENTO';
    c_sit_aguardando      constant varchar2(20) := 'AGUARDANDO_CLIENTE';
    c_sit_encerrado       constant varchar2(20) := 'ENCERRADO';
    c_sit_cancelado       constant varchar2(20) := 'CANCELADO';

    -- Lados (ORIGEM, AUTOR_LADO, LADO)
    c_lado_escritorio     constant varchar2(10) := 'ESCRITORIO';
    c_lado_cliente        constant varchar2(10) := 'CLIENTE';
    c_lado_sistema        constant varchar2(10) := 'SISTEMA';

    c_reabertura_dias     constant pls_integer  := 7;      -- sem PROTOCOLO_REABERTURA_DIAS
    c_aviso_prazo_dias    constant pls_integer  := 1;      -- aviso "vence amanhã"

    -- Abre um protocolo. Escritório informa o cliente; no portal o cliente
    -- vem do contexto (p_cliente_id é ignorado) e o assunto precisa ser
    -- visível ao cliente. Numera (ano/sequencial do escritório), calcula o
    -- prazo pelo assunto, define o responsável (p_responsavel_id, senão o
    -- padrão do assunto), grava a ABERTURA, anexa os arquivos e enfileira os
    -- avisos. Devolve o PROTOCOLO_ID. -20190, -20192, -20193, -20194.
    function abrir(
        p_cliente_id      in number,
        p_assunto_id      in number,
        p_titulo          in varchar2,
        p_descricao       in varchar2,
        p_prioridade      in varchar2 default 'NORMAL',
        p_responsavel_id  in number   default null,
        p_arquivos        in varchar2 default null) return number;

    -- Mensagem visível ao cliente (com arquivos opcionais). Do escritório,
    -- p_aguardar_cliente = 'S' leva a AGUARDANDO_CLIENTE; do cliente, um
    -- protocolo ABERTO/AGUARDANDO_CLIENTE volta a EM_ANDAMENTO. Texto vazio
    -- só com arquivo (interação ARQUIVO). Devolve o INTERACAO_ID.
    function responder(
        p_protocolo_id      in number,
        p_texto             in varchar2,
        p_arquivos          in varchar2 default null,
        p_aguardar_cliente  in varchar2 default 'N') return number;

    -- Nota interna do escritório (nunca vai ao cliente nem gera aviso para
    -- ele). Arquivos anexados ficam internos.
    function nota_interna(
        p_protocolo_id  in number,
        p_texto         in varchar2,
        p_arquivos      in varchar2 default null) return number;

    -- Escritório: EM_ANDAMENTO ou AGUARDANDO_CLIENTE (com texto opcional).
    procedure mudar_situacao(
        p_protocolo_id  in number,
        p_situacao      in varchar2,
        p_texto         in varchar2 default null);

    -- Escritório: troca o responsável (interação RESPONSAVEL, interna) e
    -- avisa o novo responsável.
    procedure atribuir(p_protocolo_id in number, p_responsavel_id in number);

    -- Escritório: assunto, prioridade e prazo.
    procedure alterar(
        p_protocolo_id  in number,
        p_assunto_id    in number,
        p_prioridade    in varchar2,
        p_prazo_em      in date);

    -- Escritório (ADMINISTRADOR/CONTADOR): encerra com o motivo e pede a
    -- avaliação ao cliente.
    procedure encerrar(p_protocolo_id in number, p_motivo in varchar2);

    -- Reabre um ENCERRADO dentro do prazo de reabertura (o escritório pode a
    -- qualquer tempo). Volta a EM_ANDAMENTO.
    procedure reabrir(p_protocolo_id in number, p_motivo in varchar2);

    -- Cancela (ver tabela acima). Revoga os links mágicos.
    procedure cancelar(p_protocolo_id in number, p_motivo in varchar2);

    -- Cliente (portal ou link): nota de 1 a 5 e comentário, uma vez, depois
    -- do encerramento.
    procedure avaliar(p_protocolo_id in number, p_nota in number, p_comentario in varchar2 default null);

    -- 'S'/'N': a pessoa do contexto pode fazer a ação no protocolo (usado nas
    -- condições dos botões). Ações: RESPONDER, NOTA_INTERNA, SITUACAO,
    -- ATRIBUIR, ALTERAR, ENCERRAR, REABRIR, CANCELAR, AVALIAR, ANEXAR.
    function pode(p_protocolo_id in number, p_acao in varchar2) return varchar2;

    -- Job diário ECLOUD_PROTOCOLO_PRAZOS (contexto de sistema): avisa o
    -- responsável dos protocolos que vencem em C_AVISO_PRAZO_DIAS e revoga os
    -- links dos encerrados há mais que o prazo de reabertura. Faz commit.
    -- p_escritorio_id limita a um escritório (testes).
    procedure revisar_prazos(p_escritorio_id in number default null);

    -- Lado de quem está agindo: CLIENTE (portal ou link), SISTEMA (jobs) ou
    -- ESCRITORIO.
    function lado_atual return varchar2;

    -- Nome de quem está agindo, para a linha do tempo: o USUARIO logado, o
    -- destinatário do link mágico ou 'Ecloud' no contexto de sistema.
    function autor_nome_atual return varchar2;

    -- USUARIO_ID de quem está agindo, se a conta for do escritório informado
    -- (admin da plataforma em suporte a outro escritório e link mágico: nulo).
    function autor_id_atual(p_escritorio_id in number) return number;

    ----------------------------------------------------------------------------
    -- Apoio às telas (fase 3). Públicas porque entram em SQL.
    ----------------------------------------------------------------------------
    -- Rótulos em português das situações e prioridades ("Em andamento").
    function rotulo_situacao(p_situacao in varchar2) return varchar2 deterministic;
    function rotulo_prioridade(p_prioridade in varchar2) return varchar2 deterministic;

    -- HTML da linha do tempo (páginas 122, 132 e 134), da mais antiga para a
    -- mais nova, com os arquivos de cada interação. Todo texto é escapado; o
    -- VPD já esconde do cliente as notas internas e os arquivos delas. O link
    -- de cada arquivo volta para a própria página com o request ARQUIVO e o
    -- item P<p_pagina>_ARQUIVO_ID (com checksum); a página chama
    -- PKG_ECLOUD_PROTOCOLO_ARQUIVO.link_download e redireciona.
    function linha_do_tempo_html(p_protocolo_id in number, p_pagina in pls_integer) return clob;
end pkg_ecloud_protocolo;
/
