# CLAUDE.md – Ecloud - Escritório Cloud

App Oracle APEX para escritórios de contabilidade, integrado às calculadoras
da Reforma Tributária do Consumo (RTC) da Receita Federal. Responda em
português do Brasil.

## Regras do projeto

1. **Fases com aprovação.** Fase 1 arquitetura + DDL + VPD + specs; fase 2
   bodies + testes; fase 3 app APEXlang; fase 4 deploy. Pare e peça aprovação
   ao fim de cada fase.
2. **Contratos.** Fontes da verdade: `docs/contratos/openapi-*.json` e
   `docs/contratos/exemplos-respostas.txt`. Nunca invente endpoint, campo ou
   tipo. Depois de mexer em caminhos/campos rode `python3 tools/validar_contratos.py`.
3. **HTTP só em pacote.** Todas as chamadas passam por `PKG_RTC_HTTP`
   (APEX_WEB_SERVICE, `p_credential_static_id => 'RTC_API_KEY'`). URLs base em
   `RTC_CONFIG`. A X-API-Key nunca aparece em código, script, log ou commit.
4. **JSON:** montar com `JSON_OBJECT/JSON_ARRAYAGG` ou `JSON_OBJECT_T`; ler com `JSON_TABLE`.
5. **Log** de toda chamada em `RTC_CHAMADA_LOG` via `PKG_RTC_LOG`.
6. **Multi-escritório:** `ESCRITORIO_ID` em toda tabela de negócio, VPD em
   `db/02_vpd.sql`. Tabela nova de negócio = coluna + política + teste em
   `db/testes/fase1_vpd.sql`.
7. **DANFSe:** só NFS-e do padrão nacional (raiz `NFSe`, namespace
   `http://www.sped.fazenda.gov.br/nfse`), validar com `XMLEXISTS`, limite 5 MiB, PDF em BLOB.
8. **Scripts** em `db/`, numerados, idempotentes, comentados em português.
   Compatíveis com 19c (sem `IF NOT EXISTS`, JSON em CLOB com `IS JSON`).
9. **APEX:** só APEXlang em `apex/` (sem passo a passo de Page Designer).
   Antes de qualquer trabalho de APEX leia as skills oficiais
   (`github.com/oracle/skills`, pasta `apex/`): `apexlang-router` →
   `apexlang-MAJOR-MINOR-inventory` e `-example-applications` da versão de
   `.apex/apexlang.json` (`mmdVersion`); nunca misture versões. Versão alvo:
   **APEX 26.2** (decisão do Daniel em 26/11/2026). Valide com
   `apexlang-compile` até "Validation successful". `apexlang-deploy` só com
   pedido explícito e ambiente informado. Se faltar skill, pare e avise.

## Decisões aprovadas (fase 1)

* Perfil extra `USUARIO.ADMIN_PLATAFORMA`: só ele edita a Configuração global (URLs) e os escritórios.
* Cache dos dados abertos sincronizado por `PKG_RTC_DADOS_ABERTOS` (com log) e `DBMS_SCHEDULER`;
  REST Data Sources do APEX apenas para consultas de detalhe.

## Estrutura

```
db/        00_pre_requisitos.sql e 00b_acesso_proxy.sql (DBA), 01_tabelas.sql (+ 01b_tabelas_rural.sql,
           01c_tabelas_vitrine.sql, 01d_tabelas_assinatura.sql, 01e_tabelas_verificacao.sql, 01f_tabelas_nfsen.sql,
           01g_tabelas_protocolo.sql, 01h_tabelas_cnpj.sql, 01i_tabelas_honorarios.sql, 01j_tabelas_chat.sql), 02_vpd.sql,
           03_pacotes_spec.sql (+ 03b_pacotes_spec_rural.sql, 03c_pacotes_spec_vitrine.sql,
           03d_pacotes_spec_assinatura.sql, 03e_pacotes_spec_verificacao.sql, 03f_pacotes_spec_nfsen.sql,
           03g_pacotes_spec_protocolo.sql, 03h_pacotes_spec_cnpj.sql,
           03i_pacotes_spec_honorarios.sql, 03j_pacotes_spec_chat.sql),
           04_views.sql, 05_dados_iniciais.sql,
           06_pacotes_body.sql (+ 06b_pacotes_body_rural.sql, 06c_pacotes_body_vitrine.sql,
           06d_pacotes_body_assinatura.sql, 06e_pacotes_body_verificacao.sql, 06f_pacotes_body_nfsen.sql,
           06g_pacotes_body_protocolo.sql, 06h_pacotes_body_cnpj.sql,
           06i_pacotes_body_honorarios.sql, 06j_pacotes_body_chat.sql), 07_primeiro_admin.sql,
           08_ords_aviso_stone.sql (webhooks Stone, Focus e honorários),
           instalar.sql, manutencao_limpar_schema_errado.sql (objetos instalados no schema errado), testes/
apex/      fonte APEXlang 26.2 (fase 3): application.apx, shared-components/ (static-files/app.css com a
           paleta Ecloud, anuncios.js, depoimentos.js, cep.js, chat.js/chat.css/chat-selo.js, app-processes.apx), pages/
docs/      01-arquitetura.md, 02-app-apex.md, 03-deploy.md, 04-escopo-agro.md (roadmap Agro),
           05-modulo-a-rural.md, 06-vitrine-login.md (layout do Mecânico VIP, anúncios e depoimentos),
           07-autocadastro-assinatura.md (login próprio, planos e cobrança Stone; páginas 106-113 do app),
           08-verificacao-cadastro.md (código do cadastro por e-mail ou WhatsApp/Z-API),
           09-nfse-nacional-focus.md (emissão de NFS-e Nacional pela Focus NFe),
           10-protocolo.md (protocolo escritório x cliente: portal, link mágico, arquivos no R2, avisos),
           11-consulta-cnpj.md (consulta automática de CNPJ na página 21 pela BrasilAPI),
           12-honorarios.md (escritório cobra honorários dos clientes: Pix estático, Stone, Asaas; páginas 140-146; BTG/C6 pendentes),
           13-chat-interno.md (chat da equipe: conversas, checks de leitura, anexos em BLOB, polling AJAX; página 150),
           14-ajuda.md (página 160 Ajuda: manual das funcionalidades no menu, equipe e portal),
           contratos/ (OpenAPI, exemplos, lcdpr-leiaute-1.3.md, openapi-midia.json do Worker de mídia,
           openapi-stone.json = recorte da Pagar.me v5, openapi-zapi.json = recorte do send-text da Z-API,
           openapi-focus-nfsen.json = recorte dos 5 métodos da NFS-e Nacional da Focus NFe,
           openapi-brasilapi-cnpj.json = consulta de CNPJ da BrasilAPI, openapi-asaas.json = recorte do Asaas v3,
           pix-brcode-estatico.md = BR Code estático do BCB)
cloudflare/midia/  Worker de mídia (imagens dos anúncios no R2), com README de publicação
tools/     validar_contratos.py, verificar_sql_apex.py, verificar_convencoes_apex.py
```

## Testar

```bash
cd db && sql ECLOUD@base @instalar.sql && sql ECLOUD@base @testes/fase1_vpd.sql
sql ECLOUD@base @testes/fase2_offline.sql      # sem HTTP, usa respostas reais embutidas
sql ECLOUD@base @testes/fase2_rural.sql        # módulo A (livro caixa, OFX/CSV, conciliação, LCDPR)
sql ECLOUD@base @testes/fase2_vitrine.sql      # anúncios e depoimentos do login (sem HTTP)
sql ECLOUD@base @testes/fase2_vitrine_integracao.sql  # Worker de mídia real (MIDIA_BASE_URL + credencial)
sql ECLOUD@base @testes/fase2_assinatura.sql   # autocadastro, login próprio e ciclo da assinatura (sem HTTP)
sql ECLOUD@base @testes/fase2_assinatura_integracao.sql  # sandbox da Stone (STONE_API_KEY com sk_test_)
sql ECLOUD@base @testes/fase2_verificacao.sql  # código de verificação do cadastro (envio simulado)
sql ECLOUD@base @testes/fase2_verificacao_integracao.sql 51999990000  # Z-API real (manda WhatsApp ao celular)
sql ECLOUD@base @testes/fase2_nfsen.sql        # NFS-e Nacional/Focus sem HTTP (exemplos do contrato)
sql ECLOUD@base @testes/fase2_nfsen_integracao.sql <CNPJ_PRESTADOR> <IBGE> <COD_TRIB> <CNPJ_TOMADOR> S  # homologação real da Focus
sql ECLOUD@base @testes/fase2_protocolo.sql    # protocolo sem HTTP (Worker e envios simulados; grava e apaga)
sql ECLOUD@base @testes/fase2_protocolo_integracao.sql 51999990000  # Worker real + WhatsApp real ("-" pula)
sql ECLOUD@base @testes/fase2_cnpj.sql        # consulta de CNPJ sem HTTP (exemplo do contrato; grava e apaga)
sql ECLOUD@base @testes/fase2_cnpj_integracao.sql 19131243000197  # BrasilAPI real
sql ECLOUD@base @testes/fase2_honorarios.sql   # honorários sem HTTP (Pix, Asaas e Stone simulados; grava e apaga)
sql ECLOUD@base @testes/fase2_honorarios_integracao.sql <USUARIO_ADMIN> <CLIENTE_ID>  # sandbox real Asaas/Stone
sql ECLOUD@base @testes/fase2_chat.sql         # chat interno (conversas, checks, anexos, grupos; sem commit)
node cloudflare/midia/worker.test.mjs          # Worker de mídia com R2 simulado
sql ECLOUD@base @testes/fase2_integracao.sql   # HTTP real; precisa de APEX + credencial + RTC_CONFIG
python3 tools/validar_contratos.py
python3 tools/verificar_convencoes_apex.py
$SKILLS/apex/apexlang-compile/scripts/validate-apex-app.sh apex   # SQLCL_BIN definido
python3 tools/verificar_sql_apex.py /tmp/v.sql && sql ECLOUD@base @/tmp/v.sql
```

* APEXlang 26.2: templates do tema assinado como `@/nome` (`@/standard`, `@/modal-dialog`);
  todo processo leva `advanced.executionMappingIdentifier` único **no app inteiro** (o import
  recusa repetido entre páginas; vale também para `savedReportMappingIdentifier`); coluna de IR
  só aceita dataType varchar2/number/date/clob (converta timestamp com `cast(... as date)`);
  switch com valores próprios exige `useDefaults: false`. `serverSideCondition` com lista de páginas usa
  array (`pages: [ 106 ... ]`); SQL de condição é `type: rowsReturned` + `sqlQuery`; origem de item por SQL é
  `source.type: sqlQuerySingleValue`; LOV estática inline é `staticValues: STATIC:A;1,B;2`.
* ID do app fixo em `apex/deployments/default.json` (`"app": {"id": 102, ...}`, ID do workspace ECLOUD); sem ele cada import cria app novo.
  No APEX local de teste use `apex import -input apex -id 100`.
* Item de data em SQL de gráfico chega como texto: use `to_date(:ITEM, 'DD/MM/YYYY')`. Padrão de item
  data/hora: devolva texto na máscara (`to_char(current_timestamp, 'DD/MM/YYYY HH24:MI')`).
* Processo de aplicação (`app-processes.apx`), authentication e emailTemplate não aceitam `advanced.staticId`:
  o identificador é o Static ID (templates de e-mail: `emailTemplate ECLOUD_BOAS_VINDAS (`);
  Ajax Callback é `execution.point: ajaxCallback`. Item `hidden` e
  `starRating` não aceitam `layout.alignment`.
* Radio group nunca exibe opção nula: todo `type: radioGroup` leva `displayNullValue: false` em `lov { }`
  (o padrão do 26.2 é `Y`). Confira com `python3 tools/verificar_convencoes_apex.py`.
* Campos esticados no app inteiro: todo `pageItem` visível (menos `hidden`) leva
  `templateOptions: [ #DEFAULT# t-Form-fieldContainer--stretchInputs ]` em `appearance`
  (Stretch Form Item do Universal Theme); a largura vem só do `columnSpan`. Mesmo verificador.
* Página 110 (cadastro) tem dois passos: formulário -> código (`P110_CHAVE` escondido e protegido); a senha
  fica só no pedido (`storage: request`), então depois do código a pessoa entra pelo login.
* UF aparece só pela sigla ("SP") em todo o app: LOV compartilhada `ufs` (27 UFs fixas, sem depender do cache).
* Teste local do app: `db/testes/dados_demo.sql <workspace> <usuario> <senha>` cria usuário e dados fictícios.
* No PL/SQL, `JSON_VALUE` nativo ignora item methods (`type()`, `size()`): use SQL.
* Função privada de pacote não pode ser usada dentro de SQL (PLS-00231): torne-a
  pública (ex.: `PKG_ECLOUD_UTIL`) ou calcule antes em variável.
* `SQLERRM` também não entra em SQL (ORA-00904): guarde em variável antes do `UPDATE`/`INSERT`.
  Método de coleção (`l.count`) idem (ORA-00984). Não dê a função de pacote nome de palavra reservada do
  23ai/26ai (ex.: `ONLINE`): chamada em SQL dá ORA-01747.
* Teste de erro com `EXECUTE IMMEDIATE`: use bloco PL/SQL (`declare x ...; begin x := f(...); end;`); um `SELECT`
  sem `INTO` só é analisado e não chama a função. `APEX_ESCAPE.HTML` também escapa `/` (`&#x2F;`).
* `APEX_CREDENTIAL` é de direitos do invocador: rode como o schema da aplicação, não como SYS.
* `DBMS_CRYPTO` exige o grant de `00_pre_requisitos.sql` (como ADMIN); sem ele os bodies do login não
  compilam. Use-o por SQL dinâmico em scripts de dados para não abortar a instalação.

## Fatos do contrato que já causaram dúvida

* Stone (Pagar.me v5): chave só na Web Credential `STONE_API_KEY` (HTTP Header `Authorization` =
  `Basic base64("sk_...:")`); valores em centavos; `Idempotency-key` no POST /orders; o webhook
  só dispara a releitura do pedido (`GET /orders/{id}`). Login é próprio (`PKG_ECLOUD_AUTH`),
  não conta APEX (decisão do Daniel em 27/11/2026).
* Z-API (WhatsApp do código do cadastro): `POST /instances/{id}/token/{token}/send-text` com
  `{phone, message}` (phone só dígitos com 55). ID e token da instância em `RTC_CONFIG` (token mascarado
  no log); o token de segurança da conta só na Web Credential `ZAPI_CLIENT_TOKEN` (HTTP Header
  `Client-Token`), decisão do Daniel em 28/11/2026.
* Números da resposta vêm como string (`"100.00"`).
* Simples: `baseCalculo`/`valorImpostoSeletivo` são strings 13v2 na entrada.
* `pointer` é base 0 (`#/itens/3` = item 4); `#/itens/-1` = erro da operação.
* Município IBGE pode ter 9 dígitos (na Focus/NFS-e Nacional é sempre 7).
* DANFSe não tem endpoint de versão; use `/health/ready`.
* LCDPR: fonte da verdade é `docs/contratos/lcdpr-leiaute-1.3.md`; valores sem vírgula com 2 casas
  implícitas, datas `ddmmaaaa`, `COD_CONTA` 000 = dinheiro e `COD_IMOVEL` 000 = custo comum.
* Vitrine do login: imagens dos anúncios no R2 via Worker de mídia (`openapi-midia.json`, Web
  Credential `MIDIA_UPLOAD_TOKEN`, HTTP Header `X-Upload-Token`); o banco não guarda chave do R2.
  `DEPOIMENTO` tem duas políticas (leitura pública do APROVADO, gravação só do escritório).
* Focus NFe (NFS-e Nacional): conta da plataforma (revenda), decisão do Daniel em 28/11/2026. Token
  Master na Web Credential `FOCUS_MASTER_TOKEN` (só API de empresas, servidor de produção); o escritório
  cadastra cada emitente (escritório ou cliente) como empresa e o token da empresa vai para a Web
  Credential `FOCUS_<EMITENTE_ID>_H/_P` (nunca em tabela). Basic com token como usuário e senha vazia.
  Certificado A1 e senha só passam para a Focus; certificado, senha e tokens mascarados no log.
  Emissão assíncrona (202); o webhook (cadastrado à mão no painel, uma URL para a conta) só dispara a
  releitura (GET), roteada pelo `ref` da nota.
* Protocolo: o cliente acessa por **portal com login e por link mágico** (decisão do Daniel em
  30/11/2026). Portal = `USUARIO.PERFIL = 'CLIENTE'` com `CLIENTE_ID`; link = `PROTOCOLO_LINK` (só o
  SHA-256 do token), trocado pela sessão do APEX em `PKG_ECLOUD_CTX.usar_link` (`MODO = LINK`). Para os
  dois o VPD devolve 1=0 em toda tabela de negócio que não seja do protocolo (tabela nova com
  `FN_ESCRITORIO` já nasce fechada; função de política nova precisa tratar `pkg_ecloud_ctx.is_portal`). Arquivos na pasta privada
  `protocolos/` do Worker de mídia, download só por link assinado (`POST /links`).
  Telas: 120-124 (escritório), 130-132 e 135 (portal), 133/134 públicas (link); a autorização
  `usuario-cadastrado` só deixa o perfil CLIENTE nas páginas 1, 113, 130-132, 135, 136, 151 e 160 (página nova
  do portal entra nessa lista) e `equipe-escritorio` fecha o resto. Linha do tempo pronta do banco
  (`pkg_ecloud_protocolo.linha_do_tempo_html`); botões pela função `pode()`.
  Pacotes que trocam para o contexto de sistema (HTTP, fila) voltam com `pkg_ecloud_ctx.guardar`/
  `restaurar` (refaz também o contexto LINK); simulação de testes só com `p_escritorio_id` na fila.
* Consulta de CNPJ: BrasilAPI (decisão do Daniel em 30/11/2026), pública e sem chave (serviço `BRASILAPI`
  sem Web Credential). Município é `codigo_municipio_ibge` (não `codigo_municipio`, que é o da Receita); base
  mensal, sem IE e sem tempo real. Cache `CNPJ_CONSULTA` comum aos escritórios, sem VPD de propósito; regime/CRT
  só sugeridos (MEI -> SIMPLES/4, Simples -> SIMPLES/1, não optante -> REGULAR/3).
* Honorários (`docs/12-honorarios.md`): credencial de cada conta de cobrança do escritório na Web Credential
  `HON_<CONTA_ID>`. Webhook por conta: `<HONORARIO_AVISO_BASE_URL>/honorarios/aviso/<stone|asaas>/<AVISO_TOKEN>`
  (Asaas confere `asaas-access-token` pelo SHA-256); emitir grava `ERRO_EMISSAO` em vez de levantar erro do
  provedor; testes offline com `pkg_honorario.simular_http` (jobs só com `p_escritorio_id`). BTG: APIs de
  banking só com Authorization Code (sem client credentials, sem mTLS); **um app do Ecloud (plataforma)**, cada
  escritório autoriza pelo "Conectar BTG" (decisão do Daniel em 01/12/2026). C6: portal bloqueia acesso
  automatizado, falta documentação.
* Chat (`docs/13-chat-interno.md`): equipe nas internas; o portal só na conversa do próprio cliente (link mágico fora); tempo real
  por polling AJAX (3 s com a conversa aberta, 20 s nas outras páginas), decisão do Daniel em 03/12/2026. VPD
  `FN_CHAT`: conversa só para quem está em `CHAT_CONVERSA.MEMBROS` (`:id:id:`, mantido pelo trigger composto de
  `CHAT_PARTICIPANTE`; as outras tabelas consultam a conversa, sem ciclo de políticas); nem admin lê conversa alheia.
  Ordem por `SEQ` por conversa (trigger trava a conversa), nunca por identidade. Na criação o criador entra primeiro;
  sair do grupo é no contexto de sistema do escritório. Anexos em BLOB (10 MiB, 5 por mensagem). `SINCRONIZAR` não
  faz commit (o APEX grava ao fim da chamada AJAX). `MEMBROS` é `VARCHAR2(4000 BYTE)`: com `MAX_STRING_SIZE = EXTENDED`
  (ADB) coluna `4000 CHAR` vira LOB e `RETURNING` com trigger deu ORA-22275. App: página 150 (`chat.js`), 136 (portal,
  `data-modo="portal"`), 151 (download; autorização `chat` = equipe ou portal, sem link mágico), callbacks `CHAT_SINCRONIZAR`/`CHAT_ENVIAR`/`CHAT_ANEXO`/`CHAT_ACAO` (respondem `{"erro"}`), selo pelo
  `chat-selo.js` (app inteiro) com o marcador `#ecChatSelo` da página 0. Conversa com cliente (tipo `CLIENTE`, uma por
  cliente, seção 12 do doc): toda a equipe vê e responde (caixa comum, decisão do Daniel em 04/12/2026), o portal vê só a
  do próprio cliente, o link mágico nada; `AUTOR_NOME` na mensagem e `CHAT_PARTICIPANTE.LADO` porque o portal não lê
  `USUARIO` da equipe. Checks da CLIENTE pela marca mais adiantada do outro lado; não lidas pela do próprio lado (colega
  leu = lida para a equipe). Equipe vira participante ao abrir/ler/enviar. Excluir conversa = para todos (grupo: admin do
  grupo; direta: os dois; cliente: perfil ADMINISTRADOR), no contexto de sistema.
* Ajuda (`docs/14-ajuda.md`): página 160, item **Ajuda** do menu (equipe e portal), HTML estático em duas regiões
  (`equipe-escritorio` e `cliente-portal`) com `ajuda.css`/`ajuda.js`. Funcionalidade nova ou alterada = atualizar o
  texto da página 160 no mesmo PR.
* ADB: rode instalar e testes pelo serviço `_tp`; em `_high`/`_medium` a sessão pode parar em `resmgr:pq queued`
  (os scripts desligam o paralelismo da própria sessão).
* Módulo A (produtor rural): DDL em tabela com VPD que valida linhas dá ORA-28133; ligue
  `pkg_ecloud_ctx.definir_contexto_sistema` durante a migração (ver `01b_tabelas_rural.sql`).
