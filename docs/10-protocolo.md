# Módulo Protocolo

Pedido do Daniel em 30/11/2026: protocolo aberto **pelo escritório ou pelo cliente**,
com **envio e recebimento de arquivos** (Cloudflare R2) e **mensageria por e-mail e
WhatsApp (Z-API)** em cada evento, da abertura ao encerramento.

> Situação: **fase 1 entregue** (tabelas, VPD, link mágico no contexto, specs e contrato
> do Worker), aguardando aprovação para a fase 2. Decisões do Daniel em 30/11/2026: acesso
> do cliente por **portal com login e link mágico juntos**; os demais pontos seguem os
> valores propostos (25 MiB, sem expurgo automático, reabertura em 7 dias, WhatsApp só
> com aceite).

## 1. Visão geral

```
Cliente (portal)  ─┐                       ┌─> e-mail (APEX_MAIL, template ECLOUD_PROTOCOLO_EVENTO)
                   ├─> PKG_ECLOUD_PROTOCOLO ┤   (fila PROTOCOLO_NOTIFICACAO + job a cada minuto)
Escritório (app) ──┘     │                  └─> WhatsApp (PKG_ZAPI_API.send-text, log em RTC_CHAMADA_LOG)
                         │
                         └─> PKG_ECLOUD_PROTOCOLO_ARQUIVO ──PUT/DELETE/POST /links──> Worker de mídia ──> R2
                                 (Web Credential MIDIA_UPLOAD_TOKEN, via PKG_RTC_HTTP + PKG_RTC_LOG)
Navegador  ──GET /objetos/protocolos/...?exp=..&sig=..──> Worker (link assinado de 5 min, só download)
```

* Toda regra fica em pacote; a página só chama o pacote.
* As notificações vão para uma **fila** (outbox) e um job do `DBMS_SCHEDULER` envia.
  Assim uma Z-API fora do ar não trava a resposta do contador nem do cliente, e há
  reenvio com espera crescente.
* Nenhuma credencial nova no banco: o R2 continua atrás do Worker (binding), o upload usa
  a Web Credential `MIDIA_UPLOAD_TOKEN` que já existe e o WhatsApp usa a Z-API do cadastro
  (`ZAPI_INSTANCIA`, `ZAPI_TOKEN_INSTANCIA` em `RTC_CONFIG`, `ZAPI_CLIENT_TOKEN` na Web Credential).

## 2. Acesso do cliente (portal e link mágico)

Hoje `CLIENTE` é só um cadastro, sem login. Decisão: **os dois acessos juntos**.

### 2.1 Portal com login

* **Usuário de portal** na própria tabela `USUARIO`: perfil novo `CLIENTE` e coluna
  `CLIENTE_ID` (FK composta com `ESCRITORIO_ID`, obrigatória só para esse perfil).
  Usa o mesmo login próprio (`PKG_ECLOUD_AUTH`), a mesma tela 9999, o "esqueci a senha" e o
  convite por e-mail que já existem (`gerar_token_definicao` + template `ECLOUD_DEFINIR_SENHA`).
* O escritório convida o cliente na página do cliente (21), região "Acesso ao portal":
  nome, e-mail, celular e se aceita WhatsApp. Um cliente pode ter várias pessoas.
* O contexto `CTX_ECLOUD` ganha o atributo `CLIENTE_ID`.
* **VPD fecha tudo para o perfil CLIENTE** (falha fechada): as políticas das tabelas que já
  existem (clientes, simulações, DANFSe, NFS-e, rural, usuários, log...) devolvem `1=0` para
  esse perfil. Só as tabelas do protocolo abrem, e apenas as linhas do próprio cliente
  (`cliente_id = ctx.cliente_id`) e sem as notas internas.
* No app, a autorização `usuario-cadastrado` passa a excluir o perfil CLIENTE (todas as
  páginas atuais continuam só para o escritório) e o portal tem uma autorização própria
  `cliente-portal`. Depois do login o cliente cai direto em "Meus protocolos"; o menu dele só
  tem o portal, "Trocar senha" e "Sair".
* Usuário de portal **não conta** no limite de usuários do plano da assinatura.

### 2.2 Link mágico

Cada aviso para o cliente leva um link que abre **só aquele protocolo**, sem senha. Serve
para o cliente que ainda não tem conta no portal e para responder rápido do celular.

* **Preso a um protocolo e a um destinatário** (pessoa do portal ou o contato do
  `CLIENTE`), em `PROTOCOLO_LINK`. Validade de `PROTOCOLO_LINK_DIAS` (7 dias); revogado no
  cancelamento, no fim do prazo de reabertura e quando a pessoa do portal é desativada.
* **Só o hash no banco**: o token (64 hex, `DBMS_CRYPTO.RANDOMBYTES(32)`) existe só na
  mensagem; a tabela guarda o SHA-256 (`STANDARD_HASH`, sem depender de `DBMS_CRYPTO` no
  contexto).
* **Token sai da URL no primeiro clique**: a página pública 133 chama
  `PKG_ECLOUD_CTX.usar_link`, que confere o token, liga o link à sessão do APEX
  (`PROTOCOLO_LINK.APEX_SESSION_ID`) e define o contexto `MODO = LINK`
  (`ESCRITORIO_ID`, `CLIENTE_ID`, `PROTOCOLO_ID`, `LINK_ID`). A página redireciona para a
  134 sem o token; daí em diante `definir_contexto` acha a ligação pela sessão.
* **Pode pouco**: ver a linha do tempo (sem notas internas), responder, anexar, baixar os
  arquivos daquele protocolo, reabrir no prazo e avaliar. Não abre protocolo novo, não vê
  outros protocolos nem contas. O VPD prende tudo ao `PROTOCOLO_ID` do contexto.
* **Limite de tentativas**: token inválido, vencido ou revogado é contado por IP em
  `PROTOCOLO_LINK_FALHA`; 10 falhas numa hora barram o IP por uma hora (-20197).
* Para quem tem portal, a mensagem também diz "ou entre no portal".

## 3. Modelo de dados (novo script `db/01g_tabelas_protocolo.sql`)

Todas com `ESCRITORIO_ID` (default do contexto) e VPD em `db/02_vpd.sql`, com teste em
`db/testes/fase1_vpd.sql`.

| Tabela | Para quê | Colunas principais |
|---|---|---|
| `PROTOCOLO_ASSUNTO` | assuntos do escritório (ex.: "Admissão", "Documentos fiscais do mês", "Certidão") | `nome`, `prazo_dias` (SLA), `visivel_cliente` (o cliente pode abrir com este assunto), `responsavel_padrao_id`, `ativo` |
| `PROTOCOLO` | o protocolo | `numero` (sequencial por escritório e ano: `2026/000123`), `cliente_id` (FK composta), `assunto_id`, `titulo`, `descricao`, `origem` (`ESCRITORIO`/`CLIENTE`), `aberto_por_id`, `responsavel_id`, `prioridade` (`BAIXA`/`NORMAL`/`ALTA`/`URGENTE`), `situacao`, `prazo_em`, `encerrado_em`, `encerrado_por_id`, `motivo_encerramento`, `avaliacao` (1 a 5, do cliente, opcional), `ultima_interacao_em` |
| `PROTOCOLO_INTERACAO` | linha do tempo (tudo o que acontece) | `protocolo_id`, `tipo` (`ABERTURA`, `MENSAGEM`, `NOTA_INTERNA`, `ARQUIVO`, `SITUACAO`, `RESPONSAVEL`, `ENCERRAMENTO`, `REABERTURA`, `CANCELAMENTO`), `texto`, `situacao_de`/`situacao_para`, `visivel_cliente` (`S`/`N`), `autor_id`, `autor_lado` (`ESCRITORIO`/`CLIENTE`/`SISTEMA`), `criado_em` |
| `PROTOCOLO_ARQUIVO` | arquivos trocados | `protocolo_id`, `interacao_id`, `nome_original`, `content_type`, `bytes`, `sha256`, `chave_r2` (`protocolos/<esc>/<protocolo>/<uuid>`, nunca o nome original), `lado` (quem enviou), `situacao` (`ARMAZENADO`, `REMOVIDO`), `removido_em`, `removido_por` |
| `PROTOCOLO_NUMERACAO` | último número por escritório e ano (sem buracos) | `escritorio_id`, `ano`, `ultimo` |
| `PROTOCOLO_LINK` | link mágico | `protocolo_id`, `usuario_id` (nulo = contato do cliente), `canal`, `destino`, `token_hash` (SHA-256), `expira_em`, `usos`, `ultimo_ip`, `apex_session_id`, `revogado_em` |
| `PROTOCOLO_LINK_FALHA` | tentativas com link inválido (global, sem VPD) | `ip`, `criado_em` |
| `PROTOCOLO_NOTIFICACAO` | fila de e-mail e WhatsApp | `protocolo_id`, `interacao_id`, `evento`, `canal` (`EMAIL`/`WHATSAPP`), `usuario_id` ou `destino` (e-mail em minúsculas / celular com 55), `situacao` (`PENDENTE`, `ENVIADO`, `ERRO`, `IGNORADO`), `tentativas`, `proxima_tentativa_em`, `erro`, `enviado_em`, `chamada_log_id` (Z-API) ou `mail_id` (APEX_MAIL) |

Alterações em tabelas que existem:

* `USUARIO`: perfil `CLIENTE`, colunas `CLIENTE_ID`, `CELULAR`, `NOTIFICAR_EMAIL` (`S`/`N`,
  padrão `S`), `NOTIFICAR_WHATSAPP` (`S`/`N`, padrão `N`: o WhatsApp exige o aceite da pessoa).
* `CLIENTE`: `CELULAR`, `NOTIFICAR_EMAIL` e `NOTIFICAR_WHATSAPP`, para o cliente sem pessoa no
  portal (recebe pelo contato do cadastro, com link mágico).
* `RTC_CHAMADA_LOG`: referência `PROTOCOLO_ARQUIVO` (Worker) e `PROTOCOLO_NOTIFICACAO` (Z-API).
* `RTC_CONFIG` (só o admin da plataforma edita): `PROTOCOLO_TAMANHO_MAX_MB` (25),
  `PROTOCOLO_EXTENSOES` (`pdf,xml,jpg,jpeg,png,xlsx,xls,docx,doc,csv,txt,ofx,zip`),
  `PROTOCOLO_ARQUIVOS_POR_ENVIO` (10), `PROTOCOLO_LINK_DIAS` (7), `PROTOCOLO_REABERTURA_DIAS` (7)
  e `PROTOCOLO_APP_URL` (base dos links nas mensagens: o job da fila roda fora do APEX e não
  tem `APEX_PAGE.GET_URL`).

### VPD

| Quem | Tabelas atuais (clientes, simulações, NFS-e, rural, log...) | Tabelas do protocolo |
|---|---|---|
| Escritório | as do escritório (como hoje) | as do escritório, inclusive notas internas |
| Perfil `CLIENTE` | `1=0`; exceções: a própria linha de `CLIENTE`, de `USUARIO` e de `ESCRITORIO`, e os depoimentos aprovados | protocolos do `CLIENTE_ID`; interações e arquivos com `VISIVEL_CLIENTE = 'S'`; assuntos visíveis e ativos |
| Link mágico | `1=0`; exceções: a própria linha de `CLIENTE` e de `ESCRITORIO` | só o `PROTOCOLO_ID` do link, sem notas internas |
| Sem contexto | `1=0` | `1=0` |

`PROTOCOLO_NOTIFICACAO` tem duas políticas: o portal **insere** os avisos da própria ação
(só de protocolo que ele vê), mas não lê nem altera a fila. Os triggers do 01g reforçam o
VPD: o portal não muda perfil, cliente nem escritório da conta, não altera o cadastro do
cliente nem os assuntos, só muda no protocolo a situação (para `EM_ANDAMENTO` ou
`CANCELADO`), a avaliação e a última interação, e só remove os arquivos que ele mesmo
enviou. A linha do tempo só cresce (UPDATE/DELETE só pelo sistema).

### Situações

```
              ┌──────────────────────────────┐
ABERTO ──> EM_ANDAMENTO <──> AGUARDANDO_CLIENTE
  │            │                    │
  └────────────┴──────> ENCERRADO <─┘ ──(reabrir em até N dias)──> EM_ANDAMENTO
  └──> CANCELADO (só quem abriu, antes de alguém do escritório responder, ou o escritório)
```

* Mensagem do cliente num protocolo `AGUARDANDO_CLIENTE` volta para `EM_ANDAMENTO` sozinho.
* Só o escritório encerra; o cliente pode **reabrir** em até `C_REABERTURA_DIAS` (7) dias.
* Encerrado não aceita mensagem nem arquivo (precisa reabrir).
* Prazo: `prazo_em = abertura + assunto.prazo_dias` (dias corridos), editável pelo escritório.

## 4. Arquivos no R2 (extensão do Worker de mídia)

O Worker de hoje só aceita imagens até 2 MiB e entrega tudo em GET público com cache de 1 ano.
Arquivo de protocolo é **privado**, então o Worker ganha (contrato em `openapi-midia.json`):

| Mudança | Detalhe |
|---|---|
| Pasta `protocolos/` privada | `GET /objetos/protocolos/...` só com `?exp=<epoch>&sig=<HMAC-SHA256>` válidos; sem isso, 403. `Content-Disposition: attachment; filename="<nome original>"`, `Cache-Control: private, no-store`, `nosniff` |
| `POST /links` (com `X-Upload-Token`) | recebe `{chave, nomeArquivo, validadeSegundos}` e devolve `{url, expiraEm}`. A assinatura usa o secret `LINK_SECRET` do Worker: o banco nunca vê esse segredo |
| PUT em `protocolos/` | aceita qualquer Content-Type da lista do Worker (PDF, XML, Office, imagens, CSV, TXT, OFX, ZIP) até `TAMANHO_MAXIMO_PROTOCOLO` (padrão 25 MiB); `anuncios/` continua só imagem até 2 MiB |

Fluxo:

* **Envio**: item `File Browse` do APEX (tabela temporária `APEX_APPLICATION_TEMP_FILES`) ->
  `PKG_ECLOUD_PROTOCOLO_ARQUIVO.anexar` confere extensão, tamanho e cota, calcula o SHA-256, faz
  o `PUT` pelo `PKG_RTC_HTTP` (log em `RTC_CHAMADA_LOG`, sem o conteúdo) e grava a linha. O BLOB
  não fica no banco.
* **Download**: o botão chama `link_download` (confere VPD, que já garante escritório e
  cliente), que pede `POST /links` ao Worker e redireciona. O arquivo vai direto do R2 para o
  navegador, sem passar pelo banco.
* **Remoção**: quem enviou pode remover enquanto o protocolo está aberto (`DELETE` no Worker);
  a linha fica como `REMOVIDO` na linha do tempo.

## 5. Mensageria

Cada evento gera linhas na fila para **o outro lado** (quem fez a ação não é avisado, exceto o
cliente na abertura, que recebe a confirmação com o número).

| Evento | Cliente recebe | Escritório recebe |
|---|---|---|
| Abertura pelo cliente | confirmação com o número | responsável (ou todos os ADMINISTRADOR/CONTADOR se não houver) |
| Abertura pelo escritório | aviso com o número e o pedido | — |
| Nova mensagem / arquivo | sim (se `visivel_cliente`) | responsável |
| Aguardando cliente | sim, com o que falta | — |
| Responsável trocado | — | o novo responsável |
| Prazo vence amanhã (job diário) | — | responsável |
| Encerramento | sim, com o motivo e o pedido de avaliação | — |
| Reabertura | — | responsável |
| Cancelamento | o outro lado | o outro lado |

Regras:

* Nota interna **nunca** notifica o cliente.
* E-mail: template único `ECLOUD_PROTOCOLO_EVENTO` (`#NOME#`, `#NUMERO#`, `#TITULO#`, `#EVENTO#`,
  `#MENSAGEM#`, `#LINK#`, `#ESCRITORIO#`), remetente `RTC_CONFIG.EMAIL_REMETENTE`.
* WhatsApp: texto curto **sem anexo e sem o conteúdo da mensagem**, só o evento, o número e o
  link. Ex.: "Ecloud – Escritório Silva: o protocolo 2026/000123 (Documentos de novembro) recebeu
  uma resposta. Veja em https://.../protocolo/123". Só para quem marcou `NOTIFICAR_WHATSAPP = 'S'`
  e tem celular.
* Agrupamento: várias mensagens do mesmo protocolo para a mesma pessoa em 5 minutos viram um
  aviso só (evita encher o WhatsApp do cliente quando o contador manda 10 arquivos).
* Job `ECLOUD_PROTOCOLO_NOTIFICAR` a cada minuto: até 5 tentativas (1, 5, 15, 60 min); depois
  `ERRO`, visível na tela do protocolo para o escritório. Log da Z-API em `RTC_CHAMADA_LOG`
  (token mascarado, como no cadastro).
* Sem Z-API configurada, o canal WhatsApp vira `IGNORADO` e o e-mail segue normal.

## 6. Pacotes (specs na fase 1, bodies na fase 2)

| Pacote | Responsabilidade |
|---|---|
| `PKG_ECLOUD_PROTOCOLO` | abrir, responder, nota interna, mudar situação, atribuir, encerrar, reabrir, cancelar, avaliar; numeração; regras de quem pode o quê |
| `PKG_ECLOUD_PROTOCOLO_ARQUIVO` | anexar (PUT), link de download (POST /links), remover (DELETE), cota e extensões |
| `PKG_ECLOUD_PROTOCOLO_NOTIF` | enfileirar por evento, processar a fila (job), montar e-mail e texto do WhatsApp, agrupamento, aviso de prazo |
| `PKG_ECLOUD_PORTAL` | convidar pessoa do cliente, desativar, reenviar convite, preferências de aviso, gerar e revogar links mágicos |
| `PKG_ECLOUD_CTX` (02_vpd) | `usar_link` (troca o token pela sessão), `cliente_id`, `protocolo_id`, `link_id`, `is_link`, `is_portal` |

Erros: -20190 não encontrado/não permitido, -20191 situação não permite, -20192 dados
inválidos, -20193 arquivo recusado, -20194 Worker de mídia, -20195 pessoa do portal,
-20196 link inválido/vencido/revogado, -20197 IP com muitas falhas de link, -20198 canal
de aviso indisponível.

## 7. Telas (fase 3, APEXlang)

| Página | Quem | Para quê |
|---|---|---|
| 120 Protocolos | escritório | relatório interativo com filtro rápido (em aberto, comigo, cliente respondeu, vencidos, encerrados e cancelados, todos), prazo e atraso |
| 121 Abrir protocolo | escritório | página comum (não modal, por causa do envio de arquivos): cliente, assunto, prioridade, responsável, título, descrição, arquivos |
| 122 Protocolo (alias `protocolo`) | escritório | resumo, linha do tempo, responder (com arquivos e "aguardar o cliente"), nota interna, situação, responsável, encerrar/reabrir/cancelar, assunto/prioridade/prazo, remover arquivo, avisos enviados e **Mandar de novo** |
| 123/124 Assuntos | administrador | lista e modal dos assuntos e prazos |
| 130 Meus protocolos | cliente | lista dos protocolos do cliente ("aguardando você") |
| 131 Abrir protocolo | cliente | assunto (só os visíveis), título, descrição, arquivos |
| 132 Meu protocolo (alias `meu-protocolo`) | cliente | linha do tempo (sem notas internas), responder, arquivos, reabrir, cancelar, avaliar |
| 133 Link (alias `link`, pública) | link mágico | troca o token pela sessão, faz commit e redireciona para a 134 |
| 134 Protocolo pelo link (pública) | link mágico | igual à 132, sem menu (template *Minimal*) e sem cancelar, com "Entre no portal" |
| 21 Cliente (alteração) | administrador/contador | celular e canais dos avisos do contato; região "Acesso ao portal" com as pessoas, o convite, reenviar, ativar e desativar |
| 135 Minhas notificações | todos | celular e canais (e-mail, WhatsApp), no menu do usuário |

Painel (página 1): quadro "Protocolos" (em aberto, aguardando o cliente, cliente respondeu,
vencidos, comigo); a pessoa do portal que cai no painel vai para a 130.

Como as telas foram montadas:

* **Linha do tempo** vem pronta do banco: `pkg_ecloud_protocolo.linha_do_tempo_html(protocolo, página)`
  (texto escapado, notas internas tracejadas; o VPD já esconde do cliente o que é interno). Estilo
  em `app.css` (`.ec-timeline`). Rótulos: `rotulo_situacao` e `rotulo_prioridade`.
* **Download**: cada arquivo aponta para a própria página com o request `ARQUIVO` e o item
  `P<página>_ARQUIVO_ID` (com checksum); um processo antes do cabeçalho chama `link_download` e
  redireciona para o link assinado de 5 minutos.
* **Links dos e-mails**: `P122_PROTOCOLO_ID` e `P132_PROTOCOLO_ID` sem checksum e páginas com
  *deep linking* (quem não está logado passa pelo login e volta). O VPD e `pode()` protegem o resto.
  A 112 também ficou com acesso à página sem checksum, porque o convite e a redefinição chegam
  por e-mail com `?p112_token=`.
* **Condições dos botões**: `pkg_ecloud_protocolo.pode(protocolo, ação) = 'S'`.
* Campos de ação (mensagem, motivo, arquivos) guardam o valor só na requisição: depois de
  responder, o formulário volta vazio.
* Templates de e-mail `ECLOUD_PROTOCOLO_EVENTO` (NOME, ESCRITORIO, NUMERO, TITULO, EVENTO,
  MENSAGEM, LINK) e `ECLOUD_CONVITE_PORTAL` (NOME, ESCRITORIO, CLIENTE, USUARIO, VALIDADE, URL).

## 8. Fases

| Fase | Entrega |
|---|---|
| 1 (entregue) | `01g_tabelas_protocolo.sql`; `02_vpd.sql` (perfil CLIENTE e link mágico fechados nas tabelas atuais, `FN_PROTOCOLO`, `USAR_LINK`); `03g_pacotes_spec_protocolo.sql`; `03_pacotes_spec.sql` (`C_PATH_MIDIA_LINKS` e chaves `PROTOCOLO_*`); `05_dados_iniciais.sql`; `openapi-midia.json` 1.1.0 com `/links` e a pasta privada; `fase1_vpd.sql` |
| 2 (entregue) | `06g_pacotes_body_protocolo.sql` (4 pacotes), `PKG_ECLOUD_CTX.guardar/restaurar`, Worker 1.1.0 (`/links`, assinatura, pasta privada) e `worker.test.mjs`, jobs da fila e dos prazos, `fase2_protocolo.sql` (sem HTTP) e `fase2_protocolo_integracao.sql` (Worker + Z-API reais). Os planos não têm limite de usuários, então o perfil CLIENTE não pesa em nada |
| 3 (em revisão) | páginas 120-124 e 130-135, alteração da 1, da 21, da 112 e do menu, templates `ECLOUD_PROTOCOLO_EVENTO` e `ECLOUD_CONVITE_PORTAL`, autorizações `usuario-cadastrado` (perfil CLIENTE só no portal), `equipe-escritorio` e `cliente-portal`, `linha_do_tempo_html` e rótulos no banco, validação com `apexlang-compile` |
| 4 | publicar o Worker (secret `LINK_SECRET`, `PASTAS_PERMITIDAS=anuncios,protocolos`), criar o job, `RTC_CONFIG` |

## 9. Decisões (30/11/2026)

1. Acesso do cliente: **portal com login e link mágico juntos** (Daniel).
2. Arquivos: até 25 MiB, extensões `pdf,xml,jpg,jpeg,png,xlsx,xls,docx,doc,csv,txt,ofx,zip`
   (configuráveis em `RTC_CONFIG`).
3. Retenção: sem expurgo automático por enquanto.
4. Reabertura pelo cliente em até 7 dias (`PROTOCOLO_REABERTURA_DIAS`).
5. WhatsApp só com aceite, sem o conteúdo da mensagem, com link.

## 10. Regras de implementação (fase 2)

Detalhes que os bodies fixaram e que as telas da fase 3 seguem:

* **Contexto.** Cada ação grava no contexto de quem pediu (VPD e triggers conferem). As
  chamadas HTTP, a leitura dos destinatários e a gravação da fila rodam por um instante no
  contexto de sistema do escritório e voltam ao de antes com `PKG_ECLOUD_CTX.guardar` e
  `restaurar` (que refazem também o contexto do link mágico).
* **Abertura.** O portal abre sempre com prioridade `NORMAL` (o escritório ajusta depois) e o
  responsável é o padrão do assunto; responsável padrão inativo abre sem responsável. Abertura
  pelo escritório avisa só o cliente.
* **Respostas.** A primeira resposta de qualquer lado tira o protocolo de `ABERTO`; resposta do
  escritório sem "aguardar cliente" volta `AGUARDANDO_CLIENTE` para `EM_ANDAMENTO`. Texto vazio
  só com arquivo (interação `ARQUIVO`).
* **Alterar** (assunto, prioridade, prazo) grava uma nota interna com o que mudou e não avisa
  ninguém. **Reabrir** limpa a avaliação (a coluna depende do encerramento); a nota continua na
  linha do tempo (interação `AVALIACAO`). O cancelamento pelo portal guarda o motivo só na
  interação.
* **Arquivos.** A linha de `PROTOCOLO_ARQUIVO` entra antes do PUT (a referência do log é o
  `ARQUIVO_ID`); se o Worker recusar, tudo volta ao savepoint. A remoção grava primeiro e manda
  o DELETE por último; 404 do Worker conta como removido.
* **Links das mensagens.** `PROTOCOLO_APP_URL` + alias da página (URL amigável do APEX): 122
  `protocolo?p122_protocolo_id=`, 132 `meu-protocolo?p132_protocolo_id=`, 133 `link?p133_token=`
  e 112 `redefinir-senha?p112_token=` (convite fora do APEX). Os aliases entram nas páginas da
  fase 3. Sem `PROTOCOLO_APP_URL` o aviso falha e segue as novas tentativas até `ERRO`.
  Protocolo cancelado: o cliente com conta recebe o link do portal; o contato sem conta, aviso
  sem link.
* **Fila.** O agrupamento acontece no envio: o primeiro aviso vencido de mensagem/arquivo leva os
  outros pendentes do mesmo protocolo, canal e destino (ficam `AGRUPADO`, com o número do aviso
  que os levou). O link mágico nasce no envio (um por aviso) e é desfeito se o envio falhar.
  `PROCESSAR_FILA` e `REVISAR_PRAZOS` aceitam `p_escritorio_id` (os testes usam; com a simulação
  ligada ele é obrigatório).

## 11. Como testar

```bash
cd db && sql ECLOUD@base @instalar.sql
sql ECLOUD@base @testes/fase1_vpd.sql                    # bloco "Protocolo e portal do cliente"
sql ECLOUD@base @testes/fase2_protocolo.sql              # sem HTTP: Worker e envios simulados
sql ECLOUD@base @testes/fase2_protocolo_integracao.sql 51999990000   # Worker e Z-API reais ("-" pula o WhatsApp)
node cloudflare/midia/worker.test.mjs                    # Worker com R2 simulado
python3 tools/validar_contratos.py
```

`fase2_protocolo.sql` grava de verdade (a fila e os prazos fazem commit), mexe só nos
escritórios de teste `PROTOCOLOA0191`/`PROTOCOLOB0192`, troca `PROTOCOLO_APP_URL` durante o
teste e apaga tudo no fim. Para os avisos saírem em produção, crie os jobs uma vez:

```sql
exec pkg_ecloud_protocolo_notif.criar_jobs   -- ECLOUD_PROTOCOLO_NOTIFICAR (1 min) e ECLOUD_PROTOCOLO_PRAZOS (7h)
```

Ninguém tem perfil CLIENTE até alguém usar o convite, e a autorização que tira o perfil
CLIENTE das páginas do escritório entra com o app da fase 3: não convide ninguém em produção
antes de importá-lo.

Telas (fase 3), depois de reinstalar `03g_pacotes_spec_protocolo.sql` e
`06g_pacotes_body_protocolo.sql` (linha do tempo e rótulos):

```bash
$SKILLS/apex/apexlang-compile/scripts/validate-apex-app.sh apex   # "Validation successful"
python3 tools/verificar_convencoes_apex.py
python3 tools/verificar_sql_apex.py /tmp/v.sql && sql ECLOUD@base @/tmp/v.sql   # SQL das páginas no schema
```

Roteiro manual no APEX de teste: cadastre um assunto (123), abra um protocolo com um PDF (121),
responda com "aguardar o cliente" e uma nota interna (122); no cliente (21) convide uma pessoa,
crie a senha pelo e-mail e confira no portal (130/132) que a nota interna não aparece, responda e
avalie depois do encerramento; por fim abra o link de um aviso numa janela anônima (133/134).
