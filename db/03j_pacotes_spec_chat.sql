--------------------------------------------------------------------------------
-- 03j_pacotes_spec_chat.sql
-- Spec do chat do escritório: conversas internas da equipe e, desde
-- 04/12/2026, a conversa de cada cliente com o escritório (tipo CLIENTE,
-- docs/13-chat-interno.md seção 12). Chamado por 03_pacotes_spec.sql (depois do
-- 03i). Body em 06j_pacotes_body_chat.sql (fase 2). Tabelas em
-- 01j_tabelas_chat.sql; regras, JSON e tempo real em docs/13-chat-interno.md.
--
-- Sem HTTP: o chat não chama serviço externo (nada em RTC_CHAMADA_LOG).
--
-- Tempo real por polling AJAX (decisão do Daniel em 03/12/2026): a página
-- chama o Ajax Callback CHAT_SINCRONIZAR, que usa SINCRONIZAR e devolve num
-- só JSON as mensagens novas, as marcas de leitura, a lista de conversas e a
-- presença. Intervalos em C_POLL_CONVERSA_MS (conversa aberta e aba visível)
-- e C_POLL_FUNDO_MS (outras páginas, só o selo de não lidas); o JavaScript
-- para de chamar com a aba oculta.
--
-- Contexto: todas as rotinas usam o usuário do contexto (PKG_ECLOUD_CTX) e
-- passam pelo VPD (PKG_RTC_VPD.FN_CHAT). Só a saída de grupo, a exclusão da
-- conversa e o expurgo trocam por um instante para o contexto de sistema do
-- escritório (pkg_ecloud_ctx.guardar/restaurar).
--
-- Quem chama o quê:
--   * Equipe: tudo. Nas conversas CLIENTE do escritório entra como
--     participante na primeira vez que abre, envia ou lê (caixa comum).
--   * Portal (perfil CLIENTE): MINHA_CONVERSA, DEFINIR_PREFERENCIAS,
--     ENVIAR, EDITAR, APAGAR, RECEBER_ANEXO, DESCARTAR_ANEXO, MARCAR_*,
--     REGISTRAR_PRESENCA, NAO_LIDAS, SINCRONIZAR, MENSAGENS_JSON e
--     BAIXAR_ANEXO, sempre só na
--     conversa do próprio cliente. O resto (grupos, direta, listas da
--     equipe) devolve -20220.
--   * Link mágico: -20220 em tudo.
--
-- Checks na conversa CLIENTE (são dois lados, não pessoas): mensagem da
-- equipe fica "entregue"/"lida" quando alguém do cliente recebeu/leu; a do
-- cliente, quando alguém da equipe recebeu/leu. Nas internas continua
-- valendo "todos os outros participantes".
--
-- Idempotente (CREATE OR REPLACE).
--
-- Convenção de erros (RAISE_APPLICATION_ERROR), mensagens em português
-- prontas para a página:
--   -20220 sem permissão (não participa, não é o autor, não é admin do grupo,
--          portal fora da conversa do próprio cliente, link mágico, sem
--          usuário no contexto)
--   -20221 alteração não permitida (campo fixo, mensagem apagada, prazo de
--          edição vencido, conversa direta não muda participantes)
--   -20222 limite (texto, anexos por mensagem, tamanho do arquivo, pessoas
--          no grupo)
--   -20223 participante inválido (portal numa conversa interna, inativo,
--          outro escritório, a própria pessoa numa conversa direta, cliente
--          sem pessoa ativa no portal)
--   -20224 anexo recusado (tipo não permitido, vazio, de outra conversa, já
--          usado)
--   -20225 mensagem vazia (sem texto e sem anexo) ou grupo sem título
--------------------------------------------------------------------------------
set define off

create or replace package pkg_ecloud_chat
authid definer
as
    -- Limites (os mesmos das constraints de 01j_tabelas_chat.sql)
    c_max_texto          constant pls_integer := 4000;      -- caracteres
    c_max_anexo_bytes    constant pls_integer := 10485760;  -- 10 MiB por arquivo
    c_max_anexos_msg     constant pls_integer := 5;
    c_max_membros        constant pls_integer := 100;
    c_max_titulo         constant pls_integer := 80;

    -- Presença e prazos
    c_online_segundos    constant pls_integer := 60;    -- sinal mais novo que isto = online
    c_editar_minutos     constant pls_integer := 15;    -- autor edita o texto até 15 min depois
    c_pendente_horas     constant pls_integer := 24;    -- anexo enviado e não usado é apagado

    -- Polling (lidos pela página para montar o chat.js)
    c_poll_conversa_ms   constant pls_integer := 3000;
    c_poll_fundo_ms      constant pls_integer := 20000;
    c_pagina_mensagens   constant pls_integer := 50;    -- mensagens por carga (rolar para cima busca mais)

    -- Extensões aceitas nos anexos (o MIME é conferido contra a extensão)
    c_extensoes          constant varchar2(200) :=
        'pdf,png,jpg,jpeg,gif,webp,txt,csv,xml,json,doc,docx,xls,xlsx,ppt,pptx,odt,ods,zip';

    -- Filtros da lista de conversas
    c_filtro_todas       constant varchar2(10) := 'TODAS';
    c_filtro_nao_lidas   constant varchar2(10) := 'NAO_LIDAS';
    c_filtro_grupos      constant varchar2(10) := 'GRUPOS';
    c_filtro_clientes    constant varchar2(10) := 'CLIENTES';

    c_err_permissao      constant number := -20220;
    c_err_alteracao      constant number := -20221;
    c_err_limite         constant number := -20222;
    c_err_participante   constant number := -20223;
    c_err_anexo          constant number := -20224;
    c_err_vazia          constant number := -20225;

    c_job_expurgo        constant varchar2(30) := 'ECLOUD_CHAT_EXPURGO';

    ----------------------------------------------------------------------------
    -- Conversas
    ----------------------------------------------------------------------------

    -- Abre (ou devolve a que já existe) a conversa direta com p_usuario_id,
    -- da equipe do mesmo escritório e ativo. Cria a conversa e os dois
    -- participantes num só comando. -20223 para a própria pessoa, cliente do
    -- portal, inativo ou usuário que o VPD não mostra. Não faz commit.
    function abrir_direta(p_usuario_id in number) return number;

    -- Cria um grupo com quem está conectado (ADMIN) e p_usuarios (MEMBRO).
    -- Título obrigatório (-20225), até C_MAX_TITULO caracteres; até
    -- C_MAX_MEMBROS pessoas (-20222). Grava a mensagem SISTEMA "criou o
    -- grupo". Não faz commit.
    function criar_grupo(p_titulo in varchar2, p_usuarios in apex_t_number) return number;

    -- Só ADMIN do grupo (-20220). Grava mensagem SISTEMA. Não fazem commit.
    procedure renomear_grupo(p_conversa_id in number, p_titulo in varchar2);
    procedure adicionar_participantes(p_conversa_id in number, p_usuarios in apex_t_number);
    procedure remover_participante(p_conversa_id in number, p_usuario_id in number);
    procedure promover_admin(p_conversa_id in number, p_usuario_id in number);

    -- Sai do grupo (SAIU_EM). O último ADMIN que sai passa o papel para o
    -- membro mais antigo. Conversa direta não tem saída (-20221). Não faz
    -- commit.
    procedure sair_grupo(p_conversa_id in number);

    -- Equipe: abre (ou devolve a que já existe) a conversa do cliente
    -- p_cliente_id com o escritório e põe quem está conectado como
    -- participante. O cliente precisa ter ao menos uma pessoa ativa no portal
    -- (-20223); as pessoas do portal entram como participantes. -20220 para o
    -- portal e o link. Não faz commit.
    function abrir_cliente(p_cliente_id in number) return number;

    -- Portal (perfil CLIENTE): devolve a conversa do próprio cliente, criando
    -- se ainda não existe, e põe a pessoa como participante. -20220 para a
    -- equipe e o link mágico. Não faz commit.
    function minha_conversa return number;

    -- Exclui a conversa para todos: mensagens, anexos e participantes somem
    -- (não volta). Só a equipe: GRUPO pelo ADMIN do grupo, DIRETA por
    -- qualquer uma das duas pessoas, CLIENTE só pelo perfil ADMINISTRADOR do
    -- escritório (-20220). Apaga no contexto de sistema do escritório
    -- (guardar/restaurar). Não faz commit.
    procedure excluir_conversa(p_conversa_id in number);

    -- Preferências de quem está conectado na conversa ('S'/'N'; nulo mantém).
    procedure definir_preferencias(
        p_conversa_id in number,
        p_fixada      in varchar2 default null,
        p_silenciada  in varchar2 default null);

    ----------------------------------------------------------------------------
    -- Mensagens e anexos
    ----------------------------------------------------------------------------

    -- Recebe um arquivo antes do envio da mensagem (fica pendente, sem
    -- MENSAGEM_ID). Confere extensão e MIME (-20224), tamanho (-20222) e se a
    -- pessoa participa da conversa (-20220). Calcula o SHA-256. Devolve o
    -- ANEXO_ID que vai para ENVIAR. Não faz commit.
    function receber_anexo(
        p_conversa_id  in number,
        p_nome_arquivo in varchar2,
        p_mime_type    in varchar2,
        p_conteudo     in blob) return number;

    -- Remove um anexo pendente de quem está conectado (desistiu do envio).
    procedure descartar_anexo(p_anexo_id in number);

    -- Envia uma mensagem com texto (até C_MAX_TEXTO, sem espaços nas pontas)
    -- e/ou até C_MAX_ANEXOS_MSG anexos pendentes da mesma conversa e do mesmo
    -- autor. -20225 sem texto e sem anexo. p_ref_cliente (UUID do navegador)
    -- torna o reenvio idempotente: a mesma referência devolve a mensagem que
    -- já existe. Devolve o MENSAGEM_ID. Não faz commit.
    function enviar(
        p_conversa_id in number,
        p_texto       in clob,
        p_anexos      in apex_t_number default null,
        p_ref_cliente in varchar2      default null) return number;

    -- Só o autor, até C_EDITAR_MINUTOS depois do envio (-20221). Texto vazio
    -- é recusado (-20225; para tirar a mensagem use APAGAR).
    procedure editar(p_mensagem_id in number, p_texto in clob);

    -- Só o autor: texto some, anexos são apagados e a mensagem vira
    -- "mensagem apagada" para todos. Sem prazo.
    procedure apagar(p_mensagem_id in number);

    ----------------------------------------------------------------------------
    -- Entrega, leitura e presença
    ----------------------------------------------------------------------------

    -- Marca como entregue tudo o que já existe nas conversas de quem está
    -- conectado (o navegador recebeu). Chamado por SINCRONIZAR.
    procedure marcar_entregue;

    -- Marca como lida a conversa até p_ate_seq (nulo = até a última).
    procedure marcar_lida(p_conversa_id in number, p_ate_seq in number default null);

    -- Grava o sinal de presença de quem está conectado (MERGE em
    -- CHAT_PRESENCA).
    procedure registrar_presenca;

    -- 'S' se o usuário deu sinal há menos de C_ONLINE_SEGUNDOS.
    -- (Não se chama ONLINE: no 23ai/26ai é palavra reservada e quebra o SQL, ORA-01747.)
    function esta_online(p_usuario_id in number) return varchar2;

    -- Total de mensagens não lidas de quem está conectado (selo do menu).
    -- Conversas silenciadas não entram.
    function nao_lidas return number;

    ----------------------------------------------------------------------------
    -- JSON para a página (formato em docs/13-chat-interno.md)
    ----------------------------------------------------------------------------

    -- Uma rodada do polling: registra presença, marca entregue, marca lida a
    -- conversa aberta se p_visivel = 'S' e devolve
    --   { agora, naoLidas, conversas: [...], mensagens: [...], leitura: {...},
    --     participantes: [...] }
    -- p_conversa_id nulo: só presença, entrega, selo e lista (outras páginas
    -- e lista sem conversa aberta). p_desde_seq: maior SEQ que o navegador já
    -- tem (0 = carga inicial com as últimas C_PAGINA_MENSAGENS).
    -- p_lista = 'N' omite a lista de conversas (rodada só do selo). Não faz
    -- commit: o APEX grava a presença e as marcas ao fim da chamada AJAX.
    -- Portal: nunca devolve a lista; com a conversa aberta devolve também
    -- titulo (nome do escritório) e participantes vazio. Na conversa CLIENTE
    -- a leitura é a do outro lado e a equipe entra como participante.
    function sincronizar(
        p_conversa_id in number   default null,
        p_desde_seq   in number   default 0,
        p_visivel     in varchar2 default 'S',
        p_lista       in varchar2 default 'S') return clob;

    -- Lista de conversas de quem está conectado (equipe), ordenada por
    -- fixada e última mensagem. Inclui as conversas CLIENTE do escritório
    -- (título = razão social do cliente, tipo CLIENTE, clienteId).
    -- p_filtro: C_FILTRO_TODAS, C_FILTRO_NAO_LIDAS, C_FILTRO_GRUPOS ou
    -- C_FILTRO_CLIENTES; p_busca procura no título, no nome da outra pessoa e
    -- no texto das mensagens (sem diferenciar acento e maiúscula).
    function conversas_json(
        p_filtro in varchar2 default c_filtro_todas,
        p_busca  in varchar2 default null) return clob;

    -- Mensagens da conversa com SEQ > p_desde_seq, ou as C_PAGINA_MENSAGENS
    -- anteriores a p_antes_seq (rolar para cima). Com anexos (sem conteúdo),
    -- autor (AUTOR_NOME gravado na mensagem) e lado (EQUIPE/CLIENTE).
    function mensagens_json(
        p_conversa_id in number,
        p_desde_seq   in number default 0,
        p_antes_seq   in number default null) return clob;

    -- Equipe do escritório para "nova conversa" (ativos, sem o perfil
    -- CLIENTE e sem quem está conectado), com cargo, iniciais e online.
    function usuarios_json(p_busca in varchar2 default null) return clob;

    -- Clientes ativos do escritório para "nova conversa > cliente" (equipe):
    -- [{clienteId, nome, fantasia, iniciais, cnpj, conversaId (se já existe),
    -- pessoas, online}]. pessoas = pessoas ativas no portal; com 0 a tela
    -- mostra o cliente desabilitado (ABRIR_CLIENTE recusa com -20223). Busca
    -- na razão social, no nome fantasia e no CNPJ (3+ caracteres); até 200.
    function clientes_json(p_busca in varchar2 default null) return clob;

    -- Iniciais para o avatar ("Giovana Simas" -> "GS", "Ana" -> "AN").
    -- Na conversa CLIENTE do portal o título é o nome do escritório.
    function iniciais(p_nome in varchar2) return varchar2 deterministic;

    -- Data e hora em ISO 8601 com fuso ("2026-12-03T13:50:00-03:00"), no fuso
    -- da sessão; o JavaScript formata para a pessoa.
    function iso(p_momento in timestamp with local time zone) return varchar2;

    -- Texto para busca: minúsculas e sem acentos ("Fechamento" e "fechámento"
    -- batem). Pública porque é usada dentro de SQL.
    function normalizar(p_texto in varchar2) return varchar2 deterministic;

    ----------------------------------------------------------------------------
    -- Download e manutenção
    ----------------------------------------------------------------------------

    -- Escreve o anexo na resposta HTTP (Content-Type, Content-Disposition
    -- attachment ou inline para imagem/PDF, nome em RFC 5987) e encerra a
    -- página (apex_application.stop_apex_engine). Passa pelo VPD: anexo de
    -- conversa alheia dá 404.
    procedure baixar_anexo(p_anexo_id in number, p_inline in varchar2 default 'N');

    -- Job diário (DBMS_SCHEDULER, contexto de sistema): apaga anexos
    -- pendentes com mais de C_PENDENTE_HORAS e presenças com mais de 30
    -- dias. Só o job, o admin da plataforma ou um script (sem contexto).
    -- p_escritorio_id limita a um escritório e p_commit => false deixa a
    -- transação aberta (testes). Devolve quantos anexos apagou.
    function expurgar(
        p_escritorio_id in number  default null,
        p_commit        in boolean default true) return number;

    -- (Re)cria o job C_JOB_EXPURGO (diário, 3h). Rodar uma vez no deploy:
    --   exec pkg_ecloud_chat.criar_jobs
    procedure criar_jobs;
end pkg_ecloud_chat;
/
