# 14 – Página de Ajuda (manual das funcionalidades)

Pedido do Daniel em 04/12/2026: documentação em HTML de tudo o que já está no
app, aberta por um item **Ajuda** no menu.

## O que foi feito

| Peça | Onde |
|---|---|
| Página 160 **Ajuda** (alias `AJUDA`) | `apex/pages/p00160-ajuda.apx` |
| Item **Ajuda** no fim do menu lateral (sequência 900, ícone `fa-question-circle-o`), sem autorização própria | `apex/shared-components/lists/navigation-menu.apx` |
| Estilo (paleta `--ec-*` do `app.css`, impressão e celular) | `apex/shared-components/static-files/ajuda.css` |
| Busca, índice que acompanha a rolagem e botão Imprimir | `apex/shared-components/static-files/ajuda.js` (`ecAjuda.iniciar()`) |
| Perfil CLIENTE liberado na 160 | autorização `usuario-cadastrado` (`authorizations.apx`) |

A página tem duas regiões *Static Content* com template *Blank with Attributes*:

* `ajuda-equipe` (autorização `equipe-escritorio`): manual do escritório, um
  tópico por módulo (primeiros passos, painel, clientes, protocolos, chat,
  honorários, simulações RTC, DANFSe, NFS-e Nacional, consultas, produtor
  rural, assinatura, conta, ofertas e depoimentos, administração, plataforma,
  perfis e perguntas frequentes);
* `ajuda-portal` (autorização `cliente-portal`): manual da pessoa do portal
  (meus protocolos, mensagens, link do aviso, conta e perguntas frequentes).

Cada tópico diz onde fica no menu e traz um link **Abrir** para a página
(`f?p=&APP_ID.:<página>:&APP_SESSION.`). Links de páginas restritas (ex.:
administração da plataforma) continuam protegidos pela autorização da página
de destino. O conteúdo é HTML fixo (sem SQL nem chamadas), então a página não
consulta o banco.

O link mágico do protocolo (páginas 133/134, template *Minimal*, sem menu) não
chega à Ajuda: a autorização `usuario-cadastrado` exige usuário logado.

## Manutenção

Funcionalidade nova ou alterada: atualize o texto da página 160 no mesmo PR.
Cuidados no HTML da região:

* `&NOME.` é substituição do APEX: no texto, escreva "e" em vez de `&` seguido
  de letras, ou use `&amp;`;
* âncoras do índice usam `id` com hífen (`#ajuda-clientes`), que nunca formam
  substituição `#NOME#`;
* tópico novo = `<section id="ajuda-..." class="ec-ajuda-secao">` e a linha
  correspondente no `<nav class="ec-ajuda-indice">`; a busca e o índice pegam
  sozinhos.

## Como testar

1. `validate-apex-app.sh apex` (esperado: "Validation successful.") e
   `python3 tools/verificar_convencoes_apex.py` ("OK").
2. No app: entre com um usuário da equipe, clique em **Ajuda** no fim do menu,
   busque "Pix" (só Honorários e Perguntas frequentes ficam, com a pergunta do
   Pix aberta), clique num item do índice e num **Abrir**.
3. Entre com uma pessoa do portal: o menu mostra Meus protocolos, Mensagens e
   Ajuda; a página mostra só o manual do portal.
