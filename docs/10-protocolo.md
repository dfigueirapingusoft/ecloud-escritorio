# Módulo Protocolo (proposta da fase 1)

Pedido do Daniel em 30/11/2026: protocolo aberto **pelo escritório ou pelo cliente**,
com **envio e recebimento de arquivos** (Cloudflare R2) e **mensageria por e-mail e
WhatsApp (Z-API)** em cada evento, da abertura ao encerramento.

> Situação: **proposta para aprovação**. Nada de DDL foi escrito ainda. As decisões
> marcadas com **[decidir]** estão no fim do documento.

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

## 2. Acesso do cliente (portal)

Hoje `CLIENTE` é só um cadastro, sem login. Para o cliente abrir protocolo e mandar
arquivos ele precisa entrar no app. Proposta **[decidir]**:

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

Alternativa mais leve (sem login): **link mágico** por protocolo enviado no e-mail/WhatsApp.
Não recomendo como único acesso: o link vaza em encaminhamento e o cliente não consegue
abrir protocolo novo nem ver o histórico.

## 3. Modelo de dados (novo script `db/01g_tabelas_protocolo.sql`)

Todas com `ESCRITORIO_ID` (default do contexto) e VPD em `db/02_vpd.sql`, com teste em
`db/testes/fase1_vpd.sql`.

| Tabela | Para quê | Colunas principais |
|---|---|---|
| `PROTOCOLO_ASSUNTO` | assuntos do escritório (ex.: "Admissão", "Documentos fiscais do mês", "Certidão") | `nome`, `prazo_dias` (SLA), `visivel_cliente` (o cliente pode abrir com este assunto), `responsavel_padrao_id`, `ativo` |
| `PROTOCOLO` | o protocolo | `numero` (sequencial por escritório e ano: `2026/000123`), `cliente_id` (FK composta), `assunto_id`, `titulo`, `descricao`, `origem` (`ESCRITORIO`/`CLIENTE`), `aberto_por_id`, `responsavel_id`, `prioridade` (`BAIXA`/`NORMAL`/`ALTA`/`URGENTE`), `situacao`, `prazo_em`, `encerrado_em`, `encerrado_por_id`, `motivo_encerramento`, `avaliacao` (1 a 5, do cliente, opcional), `ultima_interacao_em` |
| `PROTOCOLO_INTERACAO` | linha do tempo (tudo o que acontece) | `protocolo_id`, `tipo` (`ABERTURA`, `MENSAGEM`, `NOTA_INTERNA`, `ARQUIVO`, `SITUACAO`, `RESPONSAVEL`, `ENCERRAMENTO`, `REABERTURA`, `CANCELAMENTO`), `texto`, `situacao_de`/`situacao_para`, `visivel_cliente` (`S`/`N`), `autor_id`, `autor_lado` (`ESCRITORIO`/`CLIENTE`/`SISTEMA`), `criado_em` |
| `PROTOCOLO_ARQUIVO` | arquivos trocados | `protocolo_id`, `interacao_id`, `nome_original`, `content_type`, `bytes`, `sha256`, `chave_r2` (`protocolos/<esc>/<protocolo>/<uuid>`, nunca o nome original), `lado` (quem enviou), `situacao` (`ARMAZENADO`, `REMOVIDO`), `removido_em`, `removido_por` |
| `PROTOCOLO_NOTIFICACAO` | fila de e-mail e WhatsApp | `protocolo_id`, `interacao_id`, `evento`, `canal` (`EMAIL`/`WHATSAPP`), `usuario_id` ou `destino` (e-mail em minúsculas / celular com 55), `situacao` (`PENDENTE`, `ENVIADO`, `ERRO`, `IGNORADO`), `tentativas`, `proxima_tentativa_em`, `erro`, `enviado_em`, `chamada_log_id` (Z-API) ou `mail_id` (APEX_MAIL) |

Alterações em tabelas que existem:

* `USUARIO`: perfil `CLIENTE`, colunas `CLIENTE_ID`, `CELULAR`, `NOTIFICAR_EMAIL` (`S`/`N`,
  padrão `S`), `NOTIFICAR_WHATSAPP` (`S`/`N`, padrão `N`: o WhatsApp exige o aceite da pessoa).
* `RTC_CHAMADA_LOG`: referência `PROTOCOLO_ARQUIVO` (Worker) e `PROTOCOLO_NOTIFICACAO` (Z-API).
* `RTC_CONFIG` (só o admin da plataforma edita): `PROTOCOLO_TAMANHO_MAX_MB` (padrão 25),
  `PROTOCOLO_EXTENSOES` (padrão `pdf,xml,jpg,jpeg,png,xlsx,xls,docx,doc,csv,txt,ofx,zip`),
  `PROTOCOLO_ARQUIVOS_POR_ENVIO` (padrão 10), `APP_URL` (base dos links nas mensagens).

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
| `PKG_ECLOUD_PORTAL` | convidar pessoa do cliente, desativar, reenviar convite |

Faixa de erros sugerida: -20190 a -20199.

## 7. Telas (fase 3, APEXlang)

| Página | Quem | Para quê |
|---|---|---|
| 120 Protocolos | escritório | lista com filtros (situação, cliente, responsável, assunto, vencidos) e contadores |
| 121 Abrir protocolo | escritório | modal: cliente, assunto, título, descrição, arquivos |
| 122 Protocolo | escritório | linha do tempo, responder (com arquivos), nota interna, situação, responsável, encerrar, falhas de envio |
| 123 Assuntos | administrador | cadastro dos assuntos e prazos |
| 130 Meus protocolos | cliente | lista dos protocolos do cliente |
| 131 Abrir protocolo | cliente | modal: assunto (só os visíveis), título, descrição, arquivos |
| 132 Protocolo | cliente | linha do tempo (sem notas internas), responder, arquivos, reabrir, avaliar |
| 21 Cliente (alteração) | administrador/contador | região "Acesso ao portal" com as pessoas do cliente e o convite |
| 113/novo "Minhas notificações" | todos | celular e canais (e-mail, WhatsApp) |

Painel (página 1) ganha o cartão "Protocolos abertos / vencidos".

## 8. Fases

| Fase | Entrega |
|---|---|
| 1 | `01g_tabelas_protocolo.sql`, VPD (+ perfil CLIENTE fechado nas tabelas atuais), `03g_pacotes_spec_protocolo.sql`, `openapi-midia.json` com `/links` e a pasta privada, `fase1_vpd.sql` |
| 2 | `06g_pacotes_body_protocolo.sql`, Worker (`/links`, assinatura, pasta privada) e `worker.test.mjs`, job da fila, `fase2_protocolo.sql` (sem HTTP) e `fase2_protocolo_integracao.sql` (Worker + Z-API reais) |
| 3 | páginas 120-123 e 130-132, alteração da 21 e do menu, template `ECLOUD_PROTOCOLO_EVENTO`, validação com `apexlang-compile` |
| 4 | publicar o Worker (secret `LINK_SECRET`, `PASTAS_PERMITIDAS=anuncios,protocolos`), criar o job, `RTC_CONFIG` |

## 9. Decisões para o Daniel

1. **Acesso do cliente** [decidir]: portal com login (usuário perfil `CLIENTE` na mesma tabela e
   no mesmo app, VPD fechado nas outras tabelas) — recomendado — ou só link mágico por protocolo.
2. Tamanho máximo por arquivo: 25 MiB e lista de extensões acima. Ok?
3. Retenção: arquivos ficam no R2 enquanto o protocolo existir; expurgo automático X dias depois
   do encerramento? (proposta: sem expurgo automático agora, só o campo de configuração).
4. Cliente pode reabrir em até 7 dias depois do encerramento. Ok?
5. WhatsApp só com aceite (`NOTIFICAR_WHATSAPP = 'S'`), mensagem sem conteúdo, com link. Ok?
