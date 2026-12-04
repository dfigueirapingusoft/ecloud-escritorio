# App APEX – Fase 3

Fonte em APEXlang na pasta `apex/`, criada a partir do `example-0` da skill
`apexlang-26-2-example-applications` (APEX **26.2**, `mmdVersion` 26.2.0+3479 em
`apex/.apex/apexlang.json`). Sintaxe e propriedades conferidas no
`apexlang-26-2-inventory`; padrões de relatório + formulário modal, grade
editável e gráficos seguem o `example-1`.

## 1. Segurança e sessão

| Item | Como foi feito |
|---|---|
| Autenticação | Login próprio (esquema `ecloud-login`, tipo Custom): `pkg_ecloud_auth.autenticar` confere o hash PBKDF2 de `USUARIO.SENHA_HASH` e bloqueia por 15 min após 5 erros. O pós-login `pos_autenticacao` chama `pkg_ecloud_ctx.definir_contexto(p_registrar_acesso => true)`. O esquema `oracle-apex-accounts` ficou só como reserva. |
| Contexto VPD | *Initialization PL/SQL Code* do app: `pkg_ecloud_ctx.definir_contexto` em toda requisição; *Cleanup*: `limpar_contexto`. |
| Suporte multi-escritório | O administrador da plataforma escolhe outro escritório na página Escritórios; o item de aplicação `F_ESCRITORIO_ATIVO` (protegido) é aplicado com `trocar_escritorio` no Initialization Code. |
| Erros | `errorHandlingFunctionName` = `pkg_ecloud_util.tratar_erro_apex`: mensagens de regra (-20000..-20999) aparecem sem "ORA-20xxx:"; chave única e FK viram texto amigável. |
| Fuso horário | `autoTimeZone: true`: a sessão usa o fuso do navegador (data/hora do fato gerador e "processada em" no horário local). |
| Autorização do app | `usuario-cadastrado`: só entra quem tem linha ativa em `USUARIO`; a pessoa do portal (perfil `CLIENTE`) só passa nas páginas 1 (que a leva para a 130), 113, 130-132, 135, 136, 151 e 160 (Ajuda). `equipe-escritorio` (todo perfil menos `CLIENTE`) fecha o menu e as páginas do escritório; `cliente-portal` abre as do portal. |
| Assinatura | Processo de aplicação `ACESSO_ASSINATURA` (antes de cada página): senha marcada para troca leva à página 113; escritório `SUSPENSO` só abre Minha assinatura (106) e Trocar senha. O admin da plataforma nunca é bloqueado. Aviso de teste/fatura/suspensão no topo pela Página global (`pkg_ecloud_assinatura.aviso_html`). |
| Perfis | `administrador` (Administrador ou admin da plataforma), `contador-ou-administrador`, `admin-plataforma`. Assistente usa as páginas de simulação, DANFSe e consultas, sem editar clientes. |
| HTTP | Nenhuma página chama a API diretamente: processos chamam `pkg_rtc_calc.calcular`, `pkg_rtc_danfse.registrar_upload/regerar`, `pkg_rtc_http.testar_conexao` e `pkg_rtc_dados_abertos.sincronizar_tudo`. A chave fica só na Web Credential `RTC_API_KEY`. |

## 2. Páginas

| Pág. | Nome | Perfil | Conteúdo |
|---|---|---|---|
| 1 | Painel | todos | Filtros (período, regime, cliente); resumo; gráficos por mês, por regime e por cliente; erros mais frequentes com orientação. |
| 10/11 | Escritórios | admin da plataforma | Relatório + formulário modal (CNPJ com DV, UF e município IBGE em cascata); troca do escritório ativo. |
| 12/13 | Usuários | Administrador | Relatório + formulário (perfil, admin da plataforma só editável pelo admin da plataforma). |
| 20/21 | Clientes | todos veem; Administrador e Contador editam | Dados da pessoa ou empresa primeiro; depois o bloco de endereço, que começa pelo CEP e preenche endereço, bairro, UF e município (`cep.js`: ViaCEP no navegador, BrasilAPI como reserva). O formulário mostra só os campos do tipo de pessoa: jurídica (CNPJ, razão social, nome fantasia, CRT) ou física (CPF, nome completo, CAEPF, forma de apuração do LCDPR). Comuns: inscrição estadual, endereço, UF, município IBGE (9 dígitos aceitos), regime Regular/Simples/Produtor rural não contribuinte, contato. |
| 30 | Simulações | todos | Relatório de `VW_SIMULACAO_RESUMO`; botões Nova Regime Regular / Nova Simples Nacional. |
| 31 | Simulação – Regime Regular | todos | Cabeçalho (cliente, data/hora do fato gerador, UF e município, tpDoc, compra governamental); grade de itens (NCM/NBS, CST, cClassTrib, base, quantidade, unidade e grupo IS); botões Salvar, Calcular, Duplicar, Excluir; totais, resultado por item e erros amigáveis com orientação. |
| 32 | Simulação – Simples Nacional | todos | Cabeçalho (data, tpDoc, CRT, regime IBS/CBS, ente governamental); itens (atividade do Simples, cClassTrib, NCM/NBS, base, IS, % IBS/CBS); mesmo fluxo. |
| 40 | DANFSe | todos | Histórico por cliente (filtro), status, mensagem e link para o PDF. |
| 41 | Gerar DANFSe (modal) | todos | Upload do XML (até 5 MiB), stc 0/1/2, canhoto; XML recusado mostra a mensagem amigável; "Gerar novamente" com outras opções. |
| 42 | Baixar DANFSe | todos | Download do PDF (`apex_http.download`), sujeito ao VPD. |
| 43 | Emitentes de NFS-e | todos (criar: Administrador) | Prestadores da NFS-e Nacional (escritório e clientes): ambiente, situação do cadastro na Focus, token no ambiente, validade do certificado, numeração da DPS. Admin. da plataforma vê a URL do webhook para o painel da Focus. |
| 44 | Emitente de NFS-e | Administrador | Criar a partir do escritório ou de um cliente; editar dados do cadastro na Focus, numeração e padrões das notas; certificado A1 (Validar com dry_run, Cadastrar, Trocar certificado); Sincronizar; passar para produção ou voltar para homologação. Admin. da plataforma grava o token à mão (Web Credential). |
| 45 | Notas de serviço (NFS-e) | todos (criar: Contador/Administrador) | Lista com situação, prestador, tomador, valor, DPS, número da NFS-e e mensagem. |
| 46 | Nota de serviço (NFS-e) | todos (ações: Contador/Administrador) | Rascunho (emitente, tomador do cadastro ou digitado, valor), dados do tomador e do serviço (só editáveis em rascunho/rejeitada), pendências, erros da Focus, Salvar e emitir, Consultar na Focus, Baixar/gerar DANFSe, Duplicar, Cancelar com justificativa, Reenviar e-mail; admin. da plataforma pede o webhook de novo. |
| 50–54 | Consultas | todos | cClassTrib (com documentos fiscais), CST, NCM, NBS e atividades do Simples, lidos do cache, com a última sincronização. |
| 60 | Configuração das APIs | admin da plataforma | URLs e tempo limite (`pkg_rtc_config.definir`), **Testar conexão** (versão do serviço e da base de cada calculadora; DANFSe mostra o status), status do cache e **Sincronizar agora**. |
| 61/62 | Log de chamadas | Administrador | `RTC_CHAMADA_LOG` com detalhe de requisição e resposta. |
| 70/71 | Imóveis rurais | todos veem; Administrador e Contador editam | Relatório por produtor + formulário modal (registro 0040) com grade de contrapartes (0045), que aparece depois de criar o imóvel. |
| 72/73 | Contas bancárias | idem | Relatório com saldo no livro e no banco + formulário modal (0050); caixa = código 000. |
| 74 | Centros de custo | idem | Grade editável (safra, atividade, talhão), opcional no lançamento. |
| 75 | Categorias do livro caixa | idem | Grade do plano do escritório (natureza, tipo no LCDPR, grupo) e botão **Criar plano padrão**. |
| 76 | Layouts de extrato CSV | idem | Grade: separador, decimal, máscara de data, codificação e colunas. |
| 77 | Regras de conciliação | idem | Grade com regras do produtor e regras gerais do escritório. |
| 80 | Livro caixa | todos | Filtros (produtor, período, conta), resumo do período e relatório de `VW_LIVRO_CAIXA`; botões Novo lançamento e Transferência. |
| 81 | Lançamento (modal) | Administrador e Contador gravam | `pkg_livro_caixa.lancar/alterar/excluir`; conciliado ou transferência fica só leitura. |
| 82 | Transferência (modal) | idem | `pkg_livro_caixa.transferir` (duas pernas, fora do LCDPR). |
| 83/84 | Extratos | idem | Importações por produtor; modal de envio OFX/CSV até 10 MiB (`pkg_extrato.importar_upload`) que mostra o resultado e permite excluir. |
| 85 | Conciliação bancária | idem | Conta e período; situação livro x banco; sugestões; extrato e livro pendentes; conciliados; **Conciliar automaticamente**. |
| 86 | Conciliar movimento (modal) | idem | Conciliar com lançamento (valor parcial opcional), lançar e conciliar, ignorar com motivo, desfazer. |
| 88/89 | LCDPR | idem | Ano, situação inicial/especial e responsável; pendências (`pkg_lcdpr.validar`); **Gerar arquivo**; histórico e download (CR LF, UTF-8). |
| 90 | Painel do produtor | todos | Saldos por conta, entradas e saídas por mês, saldo no fim do mês, resultado rural mensal e pendências do LCDPR do ano. |
| 100 | Anúncios do login | admin. plataforma | Lista com situação (no ar, agendado, encerrado, inativo), período, onde aparece e exibições/cliques dos últimos 30 dias. |
| 101 | Anúncio | admin. plataforma | Modal: textos, etiquetas, botão e link, cor de destaque, período, ordem, imagem enviada ao R2 pelo Worker de mídia, remover imagem, excluir. |
| 102 | Depoimentos | admin. plataforma | Todos os depoimentos, pendentes primeiro. |
| 103 | Revisar depoimento | admin. plataforma | Modal: aprovar e publicar, reprovar com motivo (o escritório vê), remover. |
| 104 | Meu depoimento | todos | Escrever ou editar o próprio depoimento (nota em estrelas) e acompanhar a situação. No menu do usuário. |
| 105 | Ofertas e parceiros | todos | Anúncios marcados para ofertas, em cartões. |
| 106 | Minha assinatura | todos | Plano, situação, fatura em aberto com **Pagar agora** (link da Stone) e **Já paguei, atualizar** (`atualizar_fatura`), histórico; Administrador troca de plano. No menu do usuário. |
| 107/108 | Planos e cobrança | admin. plataforma | Planos (preço por mês, meses por fatura, aparece no cadastro, ativo) com o número de assinaturas e a URL do webhook para o painel da Stone; modal de edição (sem excluir: plano em uso tem FK). |
| 10/11 (assinatura) | Escritórios | admin. plataforma | Colunas situação, teste até, plano e origem; no modal, quadro da assinatura com **Iniciar assinatura**, **Liberar acesso** até uma data e **Cancelar escritório**. |
| 13 (senha) | Usuário | Administrador | Usuário novo recebe por e-mail o link para criar a senha; botão **Enviar link de senha** para reenviar. |
| 110 | Cadastre seu escritório | público | CNPJ, razão social, endereço com CEP (`cep.js`), UF e município, responsável (e-mail = usuário), senha, plano e canal do código (e-mail ou WhatsApp). Passo 2: código de 6 dígitos (`pkg_ecloud_verificacao`, docs/08); a conta nasce no código certo e a pessoa entra pelo login. Com `CADASTRO_EXIGE_CODIGO = 'N'` cria tudo direto (`pkg_ecloud_cadastro.cadastrar`) e já entra. |
| 111 | Esqueci a senha | público | Envia o link de redefinição (mesma mensagem exista ou não o e-mail). |
| 112 | Criar nova senha | público | Recebe `P112_TOKEN` do e-mail (redefinir ou primeira senha) e grava a senha. |
| 113 | Trocar senha | todos | Senha atual e nova (`pkg_ecloud_auth.trocar_senha`). No menu do usuário. |
| 120 | Protocolos | equipe | Relatório interativo com filtro rápido (em aberto, comigo, cliente respondeu, vencidos, fechados, todos), prazo e atraso; **Abrir protocolo**. |
| 121 | Abrir protocolo | equipe | Cliente, assunto, prioridade, responsável (vazio = padrão do assunto), título, descrição e até 10 arquivos (`pkg_ecloud_protocolo.abrir`). |
| 122 | Protocolo (alias `protocolo`) | equipe | Resumo, linha do tempo (`linha_do_tempo_html`), responder (com arquivos e "aguardar o cliente"), nota interna, situação, responsável, encerrar/reabrir/cancelar com motivo, assunto/prioridade/prazo, remover arquivo, avisos enviados com **Mandar de novo**. Arquivo baixa por link assinado (request `ARQUIVO`). Deep link ligado para os e-mails. |
| 123/124 | Assuntos do protocolo | Administrador | Lista e modal (nome, descrição, prazo em dias, responsável padrão, ordem, visível ao cliente, ativo). |
| 130 | Meus protocolos | portal | Protocolos do cliente, "aguardando você"; **Abrir protocolo**. |
| 131 | Abrir protocolo | portal | Assunto (só os visíveis), título, descrição e arquivos. |
| 132 | Meu protocolo (alias `meu-protocolo`) | portal | Linha do tempo sem notas internas, responder com arquivos, reabrir, cancelar (se o escritório não respondeu) e avaliar. |
| 133 | Link do protocolo (alias `link`) | público | Troca `P133_TOKEN` pela sessão (`pkg_ecloud_ctx.usar_link`), faz commit e vai para a 134 sem o token; link inválido mostra o motivo. |
| 134 | Protocolo pelo link | público | Igual à 132 sem menu (template *Minimal*), sem cancelar; o protocolo vem do contexto LINK, nunca da URL. |
| 135 | Minhas notificações | todos | E-mail, celular e canais dos avisos (`pkg_ecloud_portal.minhas_notificacoes`). No menu do usuário. |
| 136 | Mensagens | portal | Conversa do cliente com o escritório (docs/13-chat-interno.md, seção 12): o `chat.js` em modo portal, sem lista; abre ou cria a conversa do próprio cliente. Selo de não lidas no item **Mensagens** do menu. |
| 140 | Contas de cobrança | Administrador | Chave Pix do escritório (tipo, chave, recebedor, cidade; vazia desliga o Pix estático) e relatório das contas Stone/Asaas com chave mascarada, aviso de pagamento e último teste; **Nova conta**. |
| 141 | Conta de cobrança | Administrador | Modal: provedor e ambiente (fixos depois de criada), chave da API (vai para a Web Credential `HON_<id>`, campo de senha), apelido, padrão; situação com a URL do aviso; **Testar conexão**, **Inativar**, **Apagar a chave** (`pkg_honorario.salvar_conta`/`testar_conta`/`inativar_conta`/`apagar_credencial`). |
| 142/143 | Contratos de honorários | equipe (grava: Contador ou Administrador) | Relatório e modal do `HONORARIO_CONTRATO`: cliente, descrição, valor, dia do vencimento, situação, meio, conta (vazia = padrão do provedor), forma, primeiro/último mês, dias de antecedência. Pix estático esconde conta e forma. |
| 144 | Cobranças de honorários | equipe | **Gerar o mês** (`gerar_competencia`, com ou sem emitir; Contador ou Administrador) e relatório interativo das cobranças; **Nova cobrança avulsa**. |
| 145 | Cobrança de honorários | equipe | Resumo, QR Code e copia e cola do Pix (**Copiar Pix**), linha digitável, **Abrir boleto ou link**, **Emitir**, **Atualizar situação**, **Cancelar** e **Desfazer a baixa** com motivo, **Dar baixa** e linha do tempo (`HONORARIO_EVENTO`). |
| 146 | Cobrança avulsa | Contador ou Administrador | Modal: cliente, descrição, valor, vencimento, meio, conta, forma e **Emitir agora** (`gerar_avulsa` + `emitir`). |
| 150 | Chat | equipe | Chat interno (docs/13-chat-interno.md): lista de conversas com busca e filtros **Todas**, **Não lidas**, **Grupos** e **Clientes**, avatar com iniciais, online e cargo; conversa com bolhas, separador de data, checks (cinza, dois cinza, dois azuis), anexos, emoticons, editar e apagar a própria mensagem; **Nova** conversa, conversa com **Cliente** ou grupo; menu da conversa (fixar, silenciar, participantes, renomear, adicionar, sair, excluir para todos). Tudo pelo `chat.js` e pelos Ajax Callbacks `CHAT_*`. |
| 151 | Baixar anexo do chat | equipe | Sem tela: `pkg_ecloud_chat.baixar_anexo` (VPD; anexo alheio dá 404). Itens sem checksum porque o link é montado no navegador. |
| 0 (chat) | Página global | equipe | Marcador `#ecChatSelo`: o `chat-selo.js` (carregado no app inteiro) consulta as não lidas a cada 20 s e põe o selo no item **Chat** do menu e no título da aba. |
| 13 (cargo) | Usuário | Administrador | Campo **Cargo** (aparece no chat abaixo do nome). |
| 21 (honorários) | Cliente | equipe | Faixa com os contratos ativos, cobranças em aberto, vencidas e último pagamento, com link para a 144. |
| 21 (portal) | Cliente | Administrador/Contador | Celular e canais dos avisos do contato; região **Acesso ao portal**: pessoas, convite (`convidar`), reenviar, ativar e desativar. |
| 160 | Ajuda | todos | Manual das funcionalidades (docs/14-ajuda.md), no item **Ajuda** do fim do menu: busca nos tópicos, índice que acompanha a rolagem, links para as páginas e **Imprimir**. A equipe vê o manual do escritório (região `ajuda-equipe`) e o portal vê o do cliente (`ajuda-portal`). |
| 9999 | Entrar | público | Cartão de vidro com o logo, links **Esqueci a senha** e **Cadastre seu escritório** e, à esquerda, a vitrine: carrossel de anúncios e depoimentos aprovados (docs/06-vitrine-login.md). |

### Convenções de componentes

* **Radio group nunca mostra opção nula.** No APEXlang 26.2 o `lov.displayNullValue`
  vale `Y` por padrão (inventory, `radio-group.md`), o que desenha um botão vazio acima
  das opções reais. Todo `pageItem` com `type: radioGroup` leva, dentro de `lov { }`,
  `displayNullValue: false`, seja a LOV compartilhada, SQL ou estática. Se o campo puder
  ficar sem valor, use `validation.valueRequired: false` e deixe nenhum botão marcado,
  em vez de uma opção vazia. Conferência automática:
  `python3 tools/verificar_convencoes_apex.py` (esperado: "OK").
* **Campos esticados (stretch) no app inteiro.** Todo `pageItem` visível (qualquer `type`
  menos `hidden`) leva a opção de template *Stretch Form Item* do Universal Theme
  (`@/8842.262/universal-theme/stretch-form-item/item`, classe
  `t-Form-fieldContainer--stretchInputs`), assim o campo ocupa toda a largura das colunas
  do grid (`layout.columnSpan`) em vez de ficar do tamanho do conteúdo, como acontecia com
  UF e Município no cadastro (página 110):

  ```
  appearance {
      template: @/required-floating
      templateOptions: [
          #DEFAULT#
          t-Form-fieldContainer--stretchInputs
      ]
  }
  ```

  O tema não tem um padrão global para isso (o tema é assinado e `componentDefaults` não
  guarda opções de item), e a opção de região *Stretch Form Fields* (`t-Form--stretchInputs`)
  dependeria de cada região, então a regra fica no item. A largura do campo é decidida só
  pelo `columnSpan`. Também conferido por `python3 tools/verificar_convencoes_apex.py`.

## 3. Pré-requisitos no workspace

1. Banco instalado (`db/instalar.sql`) e workspace com o schema da aplicação como *parsing schema*.
2. Web Credential **RTC_API_KEY**, tipo *HTTP Header*, nome `X-API-Key`, valor = chave real (cadastrada só no APEX).
   URLs permitidas: as bases das três calculadoras.
3. `RTC_CONFIG.APEX_WORKSPACE` com o nome do workspace (os jobs usam para achar a credencial).
4. Para cada pessoa: conta APEX no workspace + linha em `USUARIO` com o mesmo nome. O primeiro
   administrador da plataforma é criado por script (como em `db/testes/fase1_vpd.sql`).

## 4. Como validar

```bash
# 1) Sintaxe APEXlang (skill apexlang-compile; SQLcl 26.3, sem conexão)
export SQLCL_BIN=/caminho/para/sqlcl/bin/sql
<skills>/apex/apexlang-compile/scripts/validate-apex-app.sh apex      # esperado: "Validation successful."

# 2) SQL e PL/SQL das páginas contra o schema (tabelas, colunas, pacotes)
python3 tools/verificar_sql_apex.py /tmp/verificar.sql
sql ECLOUD@base @/tmp/verificar.sql                                   # esperado: nenhum erro fora das APIs do APEX

# 3) Convenções do projeto (radio group sem opção nula, campos esticados etc.)
python3 tools/verificar_convencoes_apex.py                            # esperado: "OK"
```

Os dois passos foram executados com sucesso (SQLcl 26.3.1; Oracle AI Database 26ai Free com APEX 26.2.0 e o banco da fase 2).

## 5. Teste num APEX local (26/11/2026)

Com autorização do Daniel, o app foi importado **só no ambiente local de teste** (container
Oracle 26ai Free + APEX 26.2.0 + ORDS 26.3.1 standalone, workspace `ECLOUD_TESTE`), com o
script da skill `apexlang-deploy`. Não houve deploy em nenhum outro ambiente.

* O ID do app fica fixo em `apex/deployments/default.json` (hoje `"id": 102`, o ID do app no workspace ECLOUD; no teste local foi 100, formato tirado de um
  `apex export -exptype APEXLANG`). Sem ele, cada import criava um app novo (101, 102...).
* `db/testes/dados_demo.sql <workspace> <usuario> <senha>` cria escritório e clientes fictícios,
  a linha em `USUARIO` (Administrador + admin da plataforma) e a conta APEX do workspace. Idempotente; não usar em produção.
* Navegação automatizada (Playwright) com o usuário de demonstração:
  * todas as páginas abrem sem erro; os modais (11, 13, 21, 41) foram abertos pelos botões das páginas-mãe;
  * Regime Regular: cabeçalho, 3 itens na grade, **Calcular** → `PROCESSADA_COM_PENDENCIAS`, CBS R$ 42,24, IBS R$ 0,48, REG-011 no item 3 (igual ao teste de integração);
  * Simples Nacional: 2 itens → CBS R$ 26,12, IBS R$ 11,88, IS R$ 50,00; atividade 99 não calculada com o motivo da API;
  * DANFSe: upload de XML válido do padrão nacional → status Gerado, download do PDF;
  * cliente novo pelo modal; **Testar conexão** mostra versão do serviço e da base das três APIs;
  * Painel com gráficos e erros mais frequentes; erro de regra aparece sem "ORA-".

Correções feitas a partir do teste:

| Problema | Correção |
|---|---|
| Import falhou: `executionMappingIdentifier` repetido entre páginas 31 e 32 | Identificadores únicos no app inteiro (não só na página), incluindo `savedReportMappingIdentifier`. |
| Gráficos do Painel com ORA-00932 (`:P1_DATA_FIM + 1`) | `to_date(:P1_DATA_FIM, 'DD/MM/YYYY') + 1` (item de página chega como texto no gráfico). |
| Data/hora padrão do fato gerador (`systimestamp`) recusada ao salvar | Padrão `to_char(current_timestamp, 'DD/MM/YYYY HH24:MI')` e `autoTimeZone`. |
| Grade do Regime Regular sem alíquotas nominais (REG-037 para fato gerador a partir de 2027) | Colunas `ALIQ_CBS`, `ALIQ_IBS_UF`, `ALIQ_IBS_MUN`, `ALIQ_IS_AD_VALOREM`, `ALIQ_IS_AD_REM`, `IS_IMPOSTO_INFORMADO`. |
| Mensagens com "ORA-20042:" | Função de tratamento de erros do app. |
| Botões com ícone dos dois lados; páginas sem título; eixo dos gráficos com 0, 1, 1, 2... | `t-Button--iconLeft`; entradas no breadcrumb; `majorTicks.minStep: 1`. |

Observação: textos internos do APEX ("Row created.", "Actions", "Add Row", "1 error has occurred")
saem em inglês porque o APEX local não tem o idioma pt-br instalado. No ambiente alvo, instale a
tradução pt-br do APEX (`builder/pt-br/load_pt-br.sql`) para esses textos saírem em português.

Menu lateral (ordem): Painel, Clientes, Produtor rural (submenu do módulo A), Tributos RTC
(Simulações e DANFSe), Consultas, Ofertas e parceiros, Administração.

## 6. Módulo A (produtor rural) – fase 3

* Páginas 70 a 90 no grupo **Produtor rural**, com entrada própria no menu e no breadcrumb.
* O produtor escolhido em qualquer página do módulo fica no item de aplicação `F_PRODUTOR_ID`
  e vale para as outras páginas da sessão. Trocar o produtor recarrega a página.
* Gravações passam pelos pacotes da fase 2 (`PKG_LIVRO_CAIXA`, `PKG_EXTRATO`, `PKG_CONCILIACAO`,
  `PKG_LCDPR`); cadastros simples (imóvel, conta, grades) usam o processamento automático do
  APEX, com VPD e as constraints da fase 1.
* LOVs novas: produtores, categorias, layouts-csv e os domínios do LCDPR (tipo de exploração,
  contraparte, documento, lançamento, situação inicial e especial etc.).
* `tools/verificar_sql_apex.py` passou a compilar de fato os blocos PL/SQL com binds de item
  (antes o PARSE não compilava bloco com bind) e aceita function body booleano ou texto.
  Num banco sem APEX sobram só os erros das APIs do APEX (`APEX_APPLICATION`, `APEX_UTIL`, ...).

### Teste do módulo A num APEX local (27/11/2026)

Com autorização do Daniel, o app foi importado **só num container local de teste** (Oracle
26ai Free `gvenzl/oracle-free:23` + APEX 26.2.0 + ORDS standalone, workspace `ECLOUD_TESTE`,
dados fictícios). A imagem `-slim` não serve: o APEX exige o Oracle XML DB.

Fluxo navegado com Playwright, pelas próprias telas: cliente pessoa física (CPF, CAEPF, regime
não contribuinte) → imóvel arrendado com contraparte na grade → exclusão de imóvel com
contraparte → conta corrente e caixa (000) → plano padrão (21 categorias) → lançamentos
(participante inválido recusado) → transferência → importação OFX (4 movimentos, 2 conciliados
na importação; o mesmo arquivo de novo é recusado) → conciliação (sugestão, lançar e conciliar,
ignorar, desfazer) → LCDPR (sem pendências, 22 linhas, download em UTF-8 com CR LF) → painel do
produtor com gráficos. Todas as páginas do módulo abrem sem erro.

| Problema | Correção |
|---|---|
| Download do LCDPR com PLS-00363 | `apex_http.download` recebe o BLOB numa variável (`p_blob` é IN OUT). |
| Resumo do movimento na página 86 mostrava o movimento aberto antes | Itens calculados por SQL com `source.used: always`. |
| Botões de rádio e listas com uma opção vazia a mais (inclusive Regime na página 21 e stc na 41, que já existiam) | `displayNullValue: false` quando não há opção nula. |
| Conciliação sem conta escolhida ficava em branco | Região com a orientação "Escolha a conta". |
| Transferência aparecia com imóvel "000 - Comum" no livro caixa | Imóvel só para lançamentos que vão ao LCDPR. |

O deploy (`apexlang-deploy`) é a fase 4 e só será feito com sua autorização e o ambiente alvo informado.
