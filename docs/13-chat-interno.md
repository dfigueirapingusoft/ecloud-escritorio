# Chat interno da equipe

Pedido do Daniel em 03/12/2026: um chat interno no Ecloud, com envio de
mensagens, confirmação de leitura, anexos e emoticons. Layout de referência:
lista de conversas à esquerda (busca, filtros, avatar com iniciais, status
online, cargo) e a conversa à direita (bolhas, horário, checks e separador de
data). Modelo e tempo real por polling AJAX aprovados pelo Daniel em
03/12/2026.

**Fase 1:** modelo de dados, VPD, specs e testes (aprovada em 04/12/2026).
**Fase 2:** body e testes (seção 9), aprovada em 04/12/2026.
**Fase 3:** página 150 em APEXlang (seção 10). O deploy (fase 4) só com
pedido e ambiente informados.

* DDL: `db/01j_tabelas_chat.sql`; VPD: `db/02_vpd.sql` (`PKG_RTC_VPD.FN_CHAT`);
  spec: `db/03j_pacotes_spec_chat.sql` (`PKG_ECLOUD_CHAT`); teste:
  `db/testes/fase1_vpd.sql` (bloco "Chat interno").
* Sem serviço externo: nada de HTTP, contrato ou Web Credential. Por isso o
  chat não grava em `RTC_CHAMADA_LOG`.

## 1. Escopo

| Entra | Fica de fora (por ora) |
|---|---|
| Conversa direta (duas pessoas) e grupo (até 100) | Link mágico do protocolo (não identifica a pessoa) |
| Conversa de cada cliente com o escritório (seção 12) | Aviso por e-mail/WhatsApp de mensagem nova ao cliente |
| Texto até 4000 caracteres, com emoji Unicode | Chamadas de voz e vídeo |
| Até 5 anexos de até 10 MiB cada por mensagem | Responder ou encaminhar mensagem específica |
| Checks de gravada, entregue e lida | "Digitando..." |
| Online pela presença (sinal há menos de 60 s) | Notificação por e-mail ou WhatsApp |
| Editar (15 min) e apagar a própria mensagem | Reações com emoji |
| Fixar e silenciar conversa | Busca dentro de anexos |

As conversas internas são só da equipe: perfis `ADMINISTRADOR`, `CONTADOR` e
`ASSISTENTE`. O perfil `CLIENTE` fala só na conversa do próprio cliente
(seção 12); o link mágico não enxerga nada (VPD).

O filtro "Projects" do layout virou **Grupos**, porque o Ecloud não tem
projetos. Filtros: **Todas**, **Não lidas** e **Grupos**.

## 2. Modelo de dados

```
USUARIO (+ CARGO)
   │
   ├── CHAT_PRESENCA          último sinal (online), uma linha por usuário
   │
   └── CHAT_PARTICIPANTE ──── CHAT_CONVERSA   DIRETA (CHAVE_DIRETA 'menor:maior')
          marcas de entrega       │            ou GRUPO (TITULO); MEMBROS ':id:id:'
          e leitura (SEQ)         │
                                  └── CHAT_MENSAGEM   SEQ 1, 2, 3... por conversa
                                          └── CHAT_ANEXO   BLOB até 10 MiB
```

Todas as tabelas têm `ESCRITORIO_ID` e FK composta para a conversa e para o
usuário (`USUARIO_ID, ESCRITORIO_ID`): ninguém entra numa conversa de outro
escritório nem por engano.

| Tabela | Pontos principais |
|---|---|
| `CHAT_CONVERSA` | `TIPO` DIRETA/GRUPO; `CHAVE_DIRETA` única evita duas conversas com a mesma pessoa; `MEMBROS` (participantes ativos) mantido pelo trigger; `ULTIMA_SEQ` e `ULTIMA_MENSAGEM_EM` para a lista |
| `CHAT_PARTICIPANTE` | `PAPEL` ADMIN/MEMBRO; `SAIU_EM`; `ULTIMA_ENTREGUE_SEQ` e `ULTIMA_LIDA_SEQ` (não regridem, lida ≤ entregue); `FIXADA`, `SILENCIADA` |
| `CHAT_MENSAGEM` | `SEQ` pelo trigger com a conversa travada; `TIPO` TEXTO/SISTEMA; `TEXTO` CLOB ≤ 4000; `REF_CLIENTE` (UUID do navegador) torna o reenvio idempotente; `EDITADA_EM`, `APAGADA_EM` |
| `CHAT_ANEXO` | sobe antes do envio (pendente, `MENSAGEM_ID` nulo) e é vinculado por `ENVIAR`; `TAMANHO` calculado pelo trigger; `SHA256`; BLOB SecureFile |
| `CHAT_PRESENCA` | `ULTIMO_SINAL_EM`; cada um grava só a própria linha |

### Por que SEQ e não MENSAGEM_ID

No Autonomous Database (RAC) a identidade não garante ordem entre instâncias.
O trigger de `CHAT_MENSAGEM` incrementa `CHAT_CONVERSA.ULTIMA_SEQ` com a linha
travada, então cada conversa tem a sua numeração sem buracos. As marcas de
entrega e leitura são números dessa sequência, sem uma linha por mensagem e
por leitor.

### Por que MEMBROS

A política de `CHAT_PARTICIPANTE` não pode consultar a própria tabela (ciclo
de políticas). `CHAT_CONVERSA.MEMBROS` guarda `:12:34:` e é a única coisa que
a política da conversa olha; as outras três tabelas consultam a conversa.
O trigger composto de `CHAT_PARTICIPANTE` recalcula `MEMBROS` ao fim de cada
comando e aplica o limite de 100 pessoas.

Dois cuidados que o pacote segue:

* Na criação, o criador entra primeiro (ou todos num único `INSERT ... SELECT`);
  senão o recálculo tira o criador de `MEMBROS` e o VPD recusa o resto.
* Quem sai do grupo deixa de enxergar a conversa no meio do `UPDATE`; por isso
  `SAIR_GRUPO` troca para o contexto de sistema do escritório
  (`pkg_ecloud_ctx.guardar`/`restaurar`).

## 3. Checks de entrega e leitura

| Na tela | Regra (mensagens de quem está conectado) |
|---|---|
| um check cinza | gravada |
| dois checks cinza | entregue: `SEQ <=` menor `ULTIMA_ENTREGUE_SEQ` dos outros participantes ativos |
| dois checks azuis | lida: `SEQ <=` menor `ULTIMA_LIDA_SEQ` dos outros participantes ativos |

* **Entregue** = o navegador da pessoa recebeu. Qualquer página do app aberta
  faz o polling de fundo, e `SINCRONIZAR` chama `MARCAR_ENTREGUE` para todas
  as conversas dela.
* **Lida** = a conversa está aberta e a aba visível (`document.visibilityState`).
* No grupo, os checks ficam azuis só quando todos leram (como no WhatsApp).
* Quem escreve já conta como tendo lido a própria mensagem (trigger), então
  ela não aparece como não lida para o autor.

## 4. Tempo real: polling AJAX

Decisão do Daniel em 03/12/2026. Alternativas descartadas:

* **Long polling:** prende uma sessão do banco (pool do ORDS) por usuário
  enquanto espera.
* **WebSocket** (ex.: Durable Object da Cloudflare): mais uma peça para
  publicar e proteger; pode entrar depois só como "aviso de novidade", sem
  mudar o modelo.

Como funciona:

1. A página do chat chama o Ajax Callback `CHAT_SINCRONIZAR`
   (`PKG_ECLOUD_CHAT.SINCRONIZAR`) a cada **3 s** com a conversa aberta e a
   aba visível.
2. As outras páginas do app chamam a cada **20 s** com `p_lista = 'N'`, só
   para o selo de não lidas no menu (e para marcar como entregue).
3. Com a aba oculta o JavaScript para; ao voltar, sincroniza na hora.
4. Enviar uma mensagem já devolve o resultado e dispara uma sincronização
   imediata, sem esperar o próximo ciclo.

Custo estimado: 50 pessoas com o chat aberto dão cerca de 17 chamadas por
segundo, cada uma com consultas por índice (`CHAT_PARTICIPANTE` por usuário,
`CHAT_MENSAGEM` por conversa e SEQ).

## 5. JSON das rotinas

`SINCRONIZAR` (o `chat.js` usa só este formato):

```json
{
  "agora": "2026-12-03T13:50:12-03:00",
  "naoLidas": 3,
  "conversas": [
    {
      "id": 41, "tipo": "DIRETA", "titulo": "Giovana Simas",
      "iniciais": "GS", "cargo": "Admin, Team Leader", "online": "S",
      "usuarioId": 7, "fixada": "N", "silenciada": "N", "naoLidas": 0,
      "ultima": { "seq": 6, "texto": "Ta funfando", "autor": "Você",
                  "em": "2026-12-03T13:50:00-03:00", "anexos": 0 }
    }
  ],
  "mensagens": [
    {
      "id": 1201, "seq": 6, "tipo": "TEXTO", "autorId": 3, "autor": "Daniel",
      "meu": "S", "texto": "Ta funfando", "em": "2026-12-03T13:50:00-03:00",
      "editada": "N", "apagada": "N",
      "anexos": [ { "id": 88, "nome": "balancete.pdf", "mime": "application/pdf", "tamanho": 183422 } ]
    }
  ],
  "leitura": { "entregueAte": 6, "lidaAte": 5 },
  "participantes": [ { "usuarioId": 7, "nome": "Giovana Simas", "iniciais": "GS", "online": "S" } ]
}
```

* `conversas` some com `p_lista = 'N'`; `mensagens`, `leitura` e
  `participantes` só vêm com conversa aberta.
* Datas em ISO 8601 com fuso; a página formata (`13:50`, separador "Hoje",
  "Ontem", `02/12/2026`).
* O texto vai cru no JSON; o JavaScript insere com `textContent` (nunca
  `innerHTML`), o que impede injeção de HTML.

`CONVERSAS_JSON`, `MENSAGENS_JSON` e `USUARIOS_JSON` devolvem os arrays com os
mesmos campos (`USUARIOS_JSON`: `usuarioId`, `nome`, `iniciais`, `cargo`,
`perfil`, `online`).

## 6. Anexos

* Até **10 MiB** por arquivo e **5** por mensagem (constraints e constantes de
  `PKG_ECLOUD_CHAT`).
* Extensões aceitas: pdf, png, jpg, jpeg, gif, webp, txt, csv, xml, json,
  doc, docx, xls, xlsx, ppt, pptx, odt, ods, zip. O pacote confere o MIME
  contra a extensão (`ORA-20224`).
* Upload por AJAX: o `chat.js` lê o arquivo em base64 e manda em `p_clob_01`
  para o callback `CHAT_ANEXO`, que monta o BLOB
  (`apex_web_service.clobbase642blob`) e chama `RECEBER_ANEXO`. O anexo fica pendente até o
  envio; o job `EXPURGAR` apaga os esquecidos depois de 24 h.
* Download só por `BAIXAR_ANEXO`, que passa pelo VPD (anexo de conversa
  alheia dá 404). Imagem e PDF abrem no navegador (`inline`); o resto baixa.
* Ficam no banco (BLOB SecureFile), não no R2: o protocolo usa o Worker de
  mídia porque o cliente baixa por link assinado de fora do app, e aqui todo
  acesso é de dentro do app.

## 7. Emoticons

Emoji é Unicode puro: o texto é CLOB e o banco é AL32UTF8, então
`'Olá 👋'` grava e volta igual. O seletor de emoji fica no `chat.js`, com uma
lista própria por categorias (sem biblioteca externa nem CDN), e insere o
caractere na posição do cursor.

## 8. Segurança

| Regra | Onde |
|---|---|
| Só participantes enxergam conversa, mensagens e anexos; nem o administrador do escritório nem o da plataforma leem conversa alheia | VPD `FN_CHAT` |
| Portal do cliente e link mágico: nada | VPD (`1=0`) e trigger de participante |
| Outro escritório: nada | VPD e FKs compostas |
| Mensagem e anexo sempre em nome de quem está conectado | triggers (`ORA-20220`) |
| Só o autor edita ou apaga; apagada não volta; mensagem não é excluída | trigger (`ORA-20220`, `ORA-20221`) |
| Só a própria pessoa move as marcas de leitura; elas não regridem | trigger de participante |
| Cada um grava só a própria presença | trigger (`ORA-20220`) |
| Jobs (expurgo) | contexto de sistema do escritório |

Erros do chat: `-20220` sem permissão, `-20221` alteração não permitida,
`-20222` limite, `-20223` participante inválido, `-20224` anexo recusado,
`-20225` mensagem vazia ou grupo sem título.

## 9. Fase 2: pacote e testes

* Body: `db/06j_pacotes_body_chat.sql` (`PKG_ECLOUD_CHAT`). Todas as rotinas
  conferem a equipe (`EXIGIR_EQUIPE`: portal, link mágico, sem contexto e
  admin da plataforma fora do próprio escritório recebem `-20220`) e passam
  pelo VPD.
* `SINCRONIZAR` não faz commit: o APEX grava presença e marcas ao fim da
  chamada AJAX. `EXPURGAR` faz commit (job), com `p_commit => false` nos
  testes.
* Anexos: a extensão decide o MIME gravado; o MIME do navegador só é
  conferido (aceita o padrão, variações conhecidas como `text/xml` e
  `application/x-zip-compressed`, e o genérico `application/octet-stream`).
* Job: `exec pkg_ecloud_chat.criar_jobs` cria `ECLOUD_CHAT_EXPURGO` (3h).
* Teste: `db/testes/fase2_chat.sql` (sem commit; tudo desfeito no fim).

## 10. Fase 3: página 150

| Peça | Onde | O que faz |
|---|---|---|
| Página 150 "Chat" | `apex/pages/p00150-chat.apx` | Região com o contêiner `#ecChat` (limites e links de anexo em `data-*`, tirados das constantes do pacote); `chat.js` e `chat.css` só nesta página |
| Página 151 | `apex/pages/p00151-baixar-anexo-chat.apx` | Download e visualização (`P151_INLINE = S`) pelo `BAIXAR_ANEXO` |
| `CHAT_SINCRONIZAR` | `app-processes.apx` | `x01` conversa, `x02` maior SEQ na tela, `x03` aba visível, `x04` lista |
| `CHAT_ENVIAR` | idem | `x01` conversa, `x02` UUID, `p_clob_01` texto, `f01` anexos |
| `CHAT_ANEXO` | idem | `x01` conversa, `x02` nome, `x03` MIME, `p_clob_01` base64 |
| `CHAT_ACAO` | idem | `x01` ação: USUARIOS, ABRIR_DIRETA, CRIAR_GRUPO, RENOMEAR, ADICIONAR, REMOVER, PROMOVER, SAIR, PREFERENCIAS, ANTERIORES, EDITAR, APAGAR, DESCARTAR_ANEXO |
| Selo no menu | `p00000-global-page.apx` + `chat-selo.js` (app inteiro) | Polling de 20 s fora da página 150; selo no item **Chat** e "(3)" no título da aba |
| Cargo | página 13 | Campo `P13_CARGO` |

* Os quatro callbacks levam a autorização `chat` (até 04/12/2026 era
  `equipe-escritorio`; o portal entrou na fase 3 da seção 12) e respondem
  `{"erro": "..."}` em vez de levantar erro: os `-20220` a `-20225` vão com a
  mensagem do pacote; o resto vai só para o debug do APEX.
* O `chat.js` reaproveita o nó de cada mensagem já desenhada (imagem não é
  baixada de novo) e só redesenha a lista e o cabeçalho quando algo mudou.
* Edição e exclusão feitas por outra pessoa: o polling traz só SEQ novas, então
  a cada 10 ciclos (30 s) relê as últimas 50 mensagens; depois da própria edição
  ou exclusão, relê na hora.
* Enter envia, Shift+Enter quebra linha, Esc cancela a edição. Arrastar ou
  colar arquivos (inclusive imagem copiada) anexa. A conversa aberta fica na
  URL (`#conversa=41`).
* No celular (até 768 px) aparece uma coluna de cada vez, com botão de voltar.

## 11. Próxima fase

* **Fase 4:** deploy, com pedido explícito e ambiente informado. Depois do
  import, `exec pkg_ecloud_chat.criar_jobs` se o job de expurgo ainda não existe.

## 12. Conversa com cliente

Pedido do Daniel em 04/12/2026 ("vamos abrir para os clientes"). Decisão no
mesmo dia: **toda a equipe vê e responde** as conversas dos clientes (caixa
comum, como o protocolo).

| Regra | Onde |
|---|---|
| Uma conversa por cliente (`CHAT_CONVERSA.TIPO = 'CLIENTE'`, `CLIENTE_ID` único, FK composta com o escritório) | `01j_tabelas_chat.sql` |
| Portal (perfil `CLIENTE`) vê só a conversa do próprio cliente e só a própria presença; não cria nem entra em conversa interna | `FN_CHAT`, triggers da conversa e do participante (`-20220`, `-20223`) |
| Toda a equipe do escritório vê todas as conversas `CLIENTE` (sem precisar estar em `MEMBROS`); as internas continuam só para os participantes | `FN_CHAT` |
| Pessoa de outro cliente não entra; link mágico não vê nada; outro escritório não vê nada | `FN_CHAT`, trigger do participante |
| Participante da conversa do cliente é sempre `MEMBRO` (não há administrador) | trigger do participante |
| `CHAT_MENSAGEM.AUTOR_NOME`: nome de quem escreveu, gravado na inclusão, porque o portal não lê `USUARIO` da equipe | trigger `chat_mensagem_bi` |

| `CHAT_PARTICIPANTE.LADO` (`EQUIPE`/`CLIENTE`), gravado pelo trigger a partir do perfil e fixo depois; o portal não lê `USUARIO` da equipe, então o lado fica na linha | trigger `chat_participante_biud` |

Checks na conversa do cliente: são dois lados. A mensagem da equipe fica
entregue/lida quando alguém do cliente recebeu/leu; a do cliente, quando
alguém da equipe recebeu/leu (no `SINCRONIZAR`, a marca mais adiantada de
quem está do outro lado).

Não lidas na conversa do cliente (caixa comum): contam a partir da leitura
mais adiantada do **próprio lado**. Se um colega da equipe leu, a conversa
deixa de aparecer como não lida para a equipe toda; aparece para todos mesmo
antes de a pessoa entrar como participante.

Como cada um entra:

* **Equipe**: `ABRIR_CLIENTE(cliente)` cria a conversa (se não existe) e põe
  quem abriu e as pessoas ativas do portal do cliente como participantes.
  Recusa (`-20223`) cliente inativo ou sem ninguém ativo no portal. Quem só
  abre, lê, envia ou anexa numa conversa de cliente que já existe também vira
  participante (`GARANTIR_PARTICIPANTE`, interno do pacote).
* **Portal**: `MINHA_CONVERSA` devolve a conversa do próprio cliente, criando
  se ainda não existe. O `SINCRONIZAR` do portal nunca traz a lista de
  conversas; com a conversa aberta traz `titulo` (nome do escritório) e
  `participantes` vazio.
* `CLIENTES_JSON` (equipe, "Nova conversa > Cliente"): clientes ativos do
  escritório com `pessoas` no portal (0 = a tela mostra desabilitado e
  explica), `conversaId` quando já existe e `online`. Busca por razão social,
  nome fantasia e CNPJ.
* `MENSAGENS_JSON` traz `autor` de `AUTOR_NOME` e `lado` de cada mensagem.
  `CONVERSAS_JSON` traz as conversas `CLIENTE` com `titulo` = razão social,
  `cargo` = "Cliente", `clienteId` e `online` (alguém do cliente deu sinal);
  filtro `CLIENTES`.

Excluir conversa para todos (`EXCLUIR_CONVERSA`, decisão do Daniel em
04/12/2026): mensagens, anexos e participantes somem e não voltam. Grupo:
administrador do grupo. Direta: qualquer uma das duas pessoas. Cliente: só o
perfil `ADMINISTRADOR` do escritório. O portal não exclui. A exclusão roda no
contexto de sistema do escritório (os triggers só deixam o sistema apagar) e
volta ao contexto de quem pediu.

Fases:

1. **Modelo, VPD, specs e testes** (`fase1_vpd.sql`, bloco "Chat com
   cliente"). A spec ganhou `ABRIR_CLIENTE`, `MINHA_CONVERSA`,
   `CLIENTES_JSON` e o filtro `C_FILTRO_CLIENTES`. No body ficam só stubs
   que respondem `-20221` até a fase 2, para o pacote continuar compilando.
2. **Pacote e testes** (`fase2_chat.sql`, seções "Conversa com cliente" e
   "Excluir conversa para todos"; `fase1_vpd.sql` confere o `LADO`): portal
   nas rotinas de mensagem, participação automática da equipe, checks e não
   lidas por lado, lista com o nome do cliente, `CLIENTES_JSON`,
   `ABRIR_CLIENTE`, `MINHA_CONVERSA` e `EXCLUIR_CONVERSA`.
3. **Telas** (feita): filtro **Clientes**, "Nova conversa > Cliente" (cliente
   sem ninguém no portal aparece desabilitado) e "Excluir conversa" na página
   150 (o item só aparece para quem pode: admin do grupo, as duas pessoas da
   direta, perfil Administrador na conversa do cliente); página 136
   **Mensagens** no portal (`data-modo="portal"`: sem lista, título = nome do
   escritório, abre pelo `MINHA_CONVERSA`); selo no item **Mensagens** do menu
   do portal. Os callbacks `CHAT_*`, a página 151 e o marcador do selo passam a
   usar a autorização `chat` (equipe ou portal com login, nunca o link
   mágico); `usuario-cadastrado` inclui 136 e 151. `CHAT_ACAO` ganhou
   CLIENTES, ABRIR_CLIENTE, EXCLUIR e MINHA_CONVERSA.
4. Deploy, com pedido e ambiente informados.
