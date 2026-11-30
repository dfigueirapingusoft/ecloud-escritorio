# Consulta automática de CNPJ no cadastro de clientes

Pedido do Daniel em 30/11/2026: ao digitar o CNPJ na página 21 (Cliente), o
app preenche sozinho razão social, nome fantasia, endereço com CEP, UF,
município IBGE, CNAE, situação cadastral e a opção pelo Simples/MEI. A opção
pelo Simples/MEI também serve para sugerir o regime e o CRT, que decidem em
qual simulação o cliente aparece.

## Decisões

* **Fonte: BrasilAPI** (escolha do Daniel em 30/11/2026, entre BrasilAPI,
  CNPJá, CNPJ.ws e Serpro). É grátis, não pede chave nem tem plano pago, e
  aceita o CNPJ alfanumérico. Ela repassa a consulta à Minha Receita, que usa
  os dados abertos mensais do CNPJ publicados pela Receita. Contrato em
  `docs/contratos/openapi-brasilapi-cnpj.json`.
* **Sem chave e sem Web Credential.** O serviço `BRASILAPI` de
  `PKG_RTC_HTTP` chama sem `p_credential_static_id`
  (`PKG_RTC_CONFIG.credencial_static_id('BRASILAPI')` devolve nulo). A URL
  base fica em `RTC_CONFIG.BRASILAPI_BASE_URL`.
* **Cache comum a todos os escritórios** (`CNPJ_CONSULTA`). Os dados são
  públicos e o mesmo CNPJ costuma ser cliente de mais de um escritório. O
  cache não guarda quem consultou, porque isso fica em `RTC_CHAMADA_LOG`, que
  tem VPD. Por isso a tabela não tem `ESCRITORIO_ID` nem política (está
  comentado em `02_vpd.sql`), e só `PKG_ECLOUD_CNPJ` lê e grava nela.
* **A consulta preenche e sugere, mas não decide.** Os campos vêm
  preenchidos para a pessoa conferir antes de salvar. Regime e CRT só são
  sugeridos e continuam sendo escolha do escritório.
* **Sem a BrasilAPI, o cadastro continua funcionando.** Se ela estiver fora
  do ar, a página avisa e a pessoa digita os dados à mão, como hoje.

## O que a BrasilAPI entrega (e o que não entrega)

| Campo do cadastro | Campo da BrasilAPI | Observação |
|---|---|---|
| Razão social | `razao_social` | |
| Nome fantasia | `nome_fantasia` | vazio vira nulo |
| CEP | `cep` | 8 dígitos |
| Endereço | `descricao_tipo_de_logradouro` + `logradouro` | ex.: "AVENIDA PAULISTA" |
| Número | `numero` | "S/N" quando não há número; cortado em 6 posições (tamanho da coluna) |
| Complemento, bairro | `complemento`, `bairro` | cortados em 50 posições |
| UF | `uf` | "EX" (exterior) não é preenchido |
| Município IBGE | `codigo_municipio_ibge` | **não** usar `codigo_municipio`, que é o código da Receita (TOM) |
| Telefone, e-mail | `ddd_telefone_1`, `email` | preenchidos só se estiverem vazios |
| CNAE principal | `cnae_fiscal`, `cnae_fiscal_descricao` | coluna nova |
| Situação cadastral | `descricao_situacao_cadastral` | NULA, ATIVA, SUSPENSA, INAPTA, BAIXADA; coluna nova |
| Opção pelo Simples / MEI | `opcao_pelo_simples`, `opcao_pelo_mei` | true/false/null viram S/N/nulo; colunas novas |

Não vem da BrasilAPI: **inscrição estadual** (a Receita não publica, então
continua digitada), **excesso de sublimite** do Simples (CRT 2) e consulta
em **tempo real**. A base é mensal, então uma mudança de situação ou uma
opção pelo Simples recente pode levar até cerca de um mês para aparecer. A
página mostra a data da consulta.

## Regime e CRT sugeridos

| Receita | Regime sugerido | CRT sugerido |
|---|---|---|
| MEI = sim | SIMPLES | 4 (MEI) |
| Simples = sim | SIMPLES | 1 (o 2, excesso de sublimite, o escritório ajusta à mão) |
| Simples = não | REGULAR | 3 |
| não informado | (não sugere) | (não sugere) |

Cliente novo: a página já seleciona o regime e o CRT sugeridos. Cliente
existente: a página não troca o que está gravado. Se a sugestão for
diferente, ela mostra o aviso "Na Receita este CNPJ consta como optante pelo
Simples (CRT 1); no cadastro está Regime Regular." e a pessoa decide.

## Cache e limites

* `CNPJ_CACHE_DIAS` (30): validade de um CNPJ encontrado (200). A base da
  Receita na BrasilAPI é mensal, então consultar de novo antes disso só
  repete o mesmo dado.
* `CNPJ_CACHE_404_HORAS` (24): validade de um "não encontrado". Um CNPJ
  aberto há pouco tempo só aparece na base do mês seguinte.
* 400, 503, tempo limite e falha de rede **nunca** entram no cache.
* `CNPJ_TIMEOUT_SEG` (10): a pessoa espera na tela, e a BrasilAPI desiste da
  Minha Receita em 5 s. Para isso, `PKG_RTC_HTTP.get_json` ganhou o parâmetro
  `p_timeout_seg`.
* O botão **Consultar de novo** ignora o cache (`p_forcar`).
* A BrasilAPI não publica limite de requisições nem SLA. O cache comum evita
  repetir consultas. Se a plataforma crescer a ponto de esbarrar em limite,
  dá para trocar de fonte (CNPJá comercial) mudando só o adaptador e o
  contrato, porque a página e o cache ficam iguais.

## Fluxo na página 21 (fase 3)

1. Ao sair do campo CNPJ (pessoa jurídica, 14 posições com dígitos
   verificadores válidos) ou ao clicar no botão **Consultar CNPJ** ao lado
   dele, o static file `cnpj.js` chama o Ajax Callback `CONSULTAR_CNPJ`, que
   devolve `PKG_ECLOUD_CNPJ.consultar_json`.
2. A página preenche razão social, nome fantasia, CEP, endereço, número,
   complemento, bairro, UF e município. O município é preenchido depois de a
   lista em cascata da UF recarregar, igual ao `cep.js`. Telefone e e-mail
   só são preenchidos se estiverem vazios. A página também mostra CNAE e
   situação como texto somente leitura.
3. Avisos na própria página: situação diferente de ATIVA ("Situação na
   Receita: BAIXADA desde 12/03/2024"), estabelecimento FILIAL, regime ou CRT
   diferentes da sugestão, e a data da consulta.
4. Ao salvar, o processo `gravar_no_cliente` grava CNAE, situação,
   Simples/MEI e a data da consulta a partir do cache. A página não manda
   esses campos, então ninguém consegue forjá-los pelo navegador.
5. Erros aparecem como mensagem amigável e não bloqueiam o cadastro:
   "CNPJ não encontrado na base da Receita (empresas abertas há menos de um
   mês ainda podem não aparecer)" ou "A consulta de CNPJ está fora do ar
   agora; preencha os dados à mão."

Na lista de clientes (página 20), uma coluna **Situação na Receita** destaca
quem não está ATIVA.

## Fases

| Fase | Entrega | Situação |
|---|---|---|
| 1 | Contrato, `01h_tabelas_cnpj.sql` (colunas de CLIENTE, cache, listas do log), configuração em `05_dados_iniciais.sql`, constantes em `PKG_RTC_CONFIG`/`PKG_RTC_HTTP`, spec `03h_pacotes_spec_cnpj.sql`, validador de contratos | feita (PR #40) |
| 2 | Body `06h_pacotes_body_cnpj.sql`; `PKG_RTC_HTTP` sem credencial no serviço BRASILAPI e com `p_timeout_seg`; `url_base`/`credencial_static_id`; expurgo do cache na rotina diária; testes `fase2_cnpj.sql` (offline, com o exemplo do contrato) e `fase2_cnpj_integracao.sql` (BrasilAPI real); resposta real em `exemplos-respostas.txt` | feita, aguardando aprovação (a resposta real entra quando o teste de integração rodar no banco) |
| 3 | Página 21 (botão, Ajax Callback, `cnpj.js`, avisos, processo ao salvar) e coluna na página 20, em APEXlang validado | a fazer |
| 4 | Deploy (ACL de `brasilapi.com.br` só no on-premises) | a fazer |

## Erros (`PKG_ECLOUD_CNPJ`)

| Código | Quando | Na página |
|---|---|---|
| -20200 | CNPJ inválido (tamanho, caracteres, dígitos) ou recusado pela BrasilAPI (400) | mensagem no campo CNPJ |
| -20201 | não encontrado (404, guardado no cache por 24 h) | aviso; a pessoa digita à mão |
| -20202 | BrasilAPI fora (503, 429, 5xx, rede, tempo limite) e nada no cache | aviso; a pessoa digita à mão |
| -20203 | resposta fora do contrato (JSON inválido ou sem `razao_social`); não vai para o cache | igual ao -20202 |
| -20204 | portal do cliente, link mágico ou sessão sem escritório | não aparece (o botão é só da equipe) |

Com a BrasilAPI fora, se houver uma resposta 200 vencida no cache, ela é
usada (com o aviso da data da consulta) em vez do erro.

O expurgo do cache roda junto com o do log (`PKG_RTC_LOG.expurgar`, job
`RTC_JOB_EXPURGAR_LOG`), sem job novo.

## Pendências

* **Resposta real.** O ambiente onde a fase 1 foi escrita não alcança
  `brasilapi.com.br`. O exemplo do contrato vem da documentação oficial, e o
  teste de integração da fase 2 vai gravar uma resposta real em
  `exemplos-respostas.txt`.
* Reaproveitar a consulta no autocadastro do escritório (página 110) fica
  para depois, se o Daniel quiser.
