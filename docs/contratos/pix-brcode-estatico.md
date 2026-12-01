# Pix: BR Code estático (copia e cola) da cobrança convencional

Fonte da verdade do `PKG_PIX_BRCODE` (cobrança de honorários pelo meio
`PIX_ESTATICO`, chave Pix do cadastro do escritório). Não há API: o Ecloud
monta o texto do copia e cola e a imagem do QR Code sai dele.

Fonte: Banco Central do Brasil, *Manual de Padrões para Iniciação do Pix*,
versão 2.10.0 (`https://www.bcb.gov.br/content/estabilidadefinanceira/pix/Regulamento_Pix/II_ManualdePadroesparaIniciacaodoPix.pdf`),
lido em 01/12/2026. Páginas pelo número impresso no rodapé.

## Componentes do QR estático (p. 12)

| Componente | Campo do BR Code | Uso no Ecloud |
|---|---|---|
| Chave Pix (obrigatória) | 26-01 | `ESCRITORIO.PIX_CHAVE` |
| Valor (opcional) | 54 | `HONORARIO_COBRANCA.VALOR` (sempre enviado) |
| infoAdicional (opcional) | 26-02 | não usado na fase 2 |
| TxId (opcional) | 62-05 | `HONORARIO_COBRANCA.PIX_TXID` |
| fss (opcional) | 26-03 | não usado (só saque) |

## Campos, na ordem do exemplo oficial (p. 14 e 15)

Cada campo é `ID (2) + tamanho (2, decimal) + valor`.

| ID | Nome | Valor no Ecloud | Regra da fonte |
|---|---|---|---|
| 00 | Payload Format Indicator | `01` | exemplo p. 14 |
| 26 | Merchant Account Information | subcampos abaixo | raiz 26 limitada a 99 caracteres (p. 12) |
| 26-00 | GUI | `br.gov.bcb.pix` | obrigatório (p. 10 e 12) |
| 26-01 | Chave | chave do escritório | 1 a 77 caracteres (p. 12, nota 22) |
| 52 | Merchant Category Code | `0000` | "não informado" (p. 14) |
| 53 | Transaction Currency | `986` | R$ (p. 14) |
| 54 | Transaction Amount | valor com ponto e 2 casas (`1500.00`) | ver pendências |
| 58 | Country Code | `BR` | p. 14 |
| 59 | Merchant Name | `ESCRITORIO.PIX_RECEBEDOR` | obrigatório no BR Code; "será ignorado pelo pagador" (p. 13 e nota 26) |
| 60 | Merchant City | `ESCRITORIO.PIX_CIDADE` | exemplo `BRASILIA` (p. 14) |
| 62 | Additional Data Field Template | contém 62-05 | p. 14 |
| 62-05 | Reference Label (txid) | `PIX_TXID` ou `***` | até 25 caracteres `a-z A-Z 0-9`; `***` quando não há txid (p. 13, nota 25) |
| 63 | CRC16 | 4 hex maiúsculos | polinômio `0x1021`, valor inicial `0xFFFF`, calculado sobre todo o texto até `6304` inclusive (p. 14, nota 28) |

Exemplo oficial (p. 15), usado como caso de teste do `PKG_PIX_BRCODE.CRC16`:

```
00020126580014br.gov.bcb.pix0136123e4567-e12b-12d1-a456-4266554400005204000053039865802BR5913Fulano de Tal6008BRASILIA62070503***63041D3D
```

O CRC `1D3D` foi conferido em 01/12/2026 com CRC-16/CCITT sem reflexão e sem
XOR final (polinômio `0x1021`, início `0xFFFF`), que é o que a nota 28 descreve.

## Formato da chave no campo 26-01 (p. 10, item 2.5.1)

| Tipo (`PIX_TIPO_CHAVE`) | Formato | Exemplo da fonte |
|---|---|---|
| `EMAIL` | como digitado (o Ecloud grava em minúsculas) | `fulano_da_silva.recebedor@example.com` |
| `CPF` | 11 dígitos | `12345678900` |
| `CNPJ` | 14 posições, aceita o alfanumérico | `00038166000105`, `12ABC34501DE35` |
| `TELEFONE` | `+55` + DDD + número | `+5561912345678` |
| `ALEATORIA` | UUID com os hifens | `123e4567-e12b-12d1-a456-426655440000` |

## Conciliação

* O txid "deve ser retransmitido intacto pelo PSP do pagador" (p. 13) e chega
  ao recebedor na liquidação, o que "abre a possibilidade de conciliação"
  (p. 8, nota 6). Sem API do banco do escritório, o Ecloud não lê o extrato:
  a baixa é manual e o txid ajuda o escritório a achar o crédito.
* Criar o QR estático não faz parte da API Pix (p. 15, item 2.6.4).
* Pix Troco não existe no QR estático (p. 13).

## Pendências (não confirmadas na fonte lida)

* Tamanho máximo dos campos 59 e 60: o manual do Pix remete ao Manual do BR
  Code (nota 3, p. 7), não lido. O Ecloud limita em 25 (nome) e 15 (cidade),
  os limites da especificação EMV QRCPS citada pelo BR Code; textos menores são
  sempre válidos. Conferir na fase 2.
* Formato do campo 54 no BR Code: o manual não detalha nas páginas lidas. O
  Ecloud usa ponto decimal e duas casas, como o exemplo dinâmico de valores da
  API (`\d{1,10}\.\d{2}`, p. 20). Conferir lendo um QR gerado por banco na fase 2.
* Campo 01 (Point of Initiation Method): não aparece no exemplo estático;
  o Ecloud não o envia.
* Acentos em 59/60: o Ecloud tira acentos e usa maiúsculas (prática comum,
  não confirmada na fonte).
