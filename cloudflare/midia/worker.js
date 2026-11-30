/*
 * Ecloud - Worker de mídia: guarda no Cloudflare R2 as imagens dos anúncios da
 * tela de login (pasta pública anuncios/) e os arquivos dos protocolos (pasta
 * privada protocolos/). Contrato: docs/contratos/openapi-midia.json.
 *
 *   GET    /health            saúde (testar conexão do PKG_RTC_HTTP)
 *   GET    /objetos/<chave>   pasta pública: imagem com cache longo (a URL muda com ?v=)
 *                             pasta privada: só com ?exp=&sig=&nome= válidos (link de POST /links)
 *   PUT    /objetos/<chave>   grava o objeto       (header X-Upload-Token)
 *   DELETE /objetos/<chave>   apaga o objeto       (header X-Upload-Token)
 *   POST   /links             link assinado de download da pasta privada (header X-Upload-Token)
 *
 * O banco chama PUT/DELETE por APEX_WEB_SERVICE com a Web Credential
 * MIDIA_UPLOAD_TOKEN (HTTP Header X-Upload-Token). O Worker grava no bucket
 * pelo binding MIDIA: nenhuma chave do R2 sai da Cloudflare.
 *
 * Configuração (wrangler.toml e secrets):
 *   MIDIA               binding do bucket R2
 *   UPLOAD_TOKEN        secret: o mesmo valor da Web Credential (wrangler secret put UPLOAD_TOKEN)
 *   PASTAS_PERMITIDAS   pastas aceitas no PUT/DELETE, separadas por vírgula (padrão "anuncios")
 *   TAMANHO_MAXIMO      bytes aceitos no PUT nas pastas públicas (padrão 2097152 = 2 MiB)
 *   ORIGENS_PERMITIDAS  origens para CORS do GET público (padrão "*")
 *   PASTAS_PRIVADAS     pastas cujo GET exige link assinado (padrão "protocolos")
 *   TAMANHO_MAXIMO_PROTOCOLO  bytes aceitos no PUT das pastas privadas (padrão 26214400 = 25 MiB)
 *   LINK_SECRET         secret: chave do HMAC dos links (wrangler secret put LINK_SECRET);
 *                       sem ele nenhum link é gerado nem aceito
 *
 * Link assinado: sig = HMAC-SHA256(LINK_SECRET, "<chave>\n<exp>\n<nome>") em hex;
 * exp em segundos (UTC), no máximo 1 hora à frente. O banco nunca vê o LINK_SECRET.
 */

export const VERSAO = "1.1.0";

const TIPOS = new Set(["image/png", "image/jpeg", "image/webp", "image/gif"]);
// Pastas privadas (protocolos): os tipos que o banco manda pela extensão
// (PKG_ECLOUD_PROTOCOLO_ARQUIVO.content_type).
const TIPOS_PRIVADOS = new Set([
    "application/pdf", "application/xml", "text/xml", "text/csv", "text/plain", "application/zip",
    "image/png", "image/jpeg",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "application/vnd.ms-excel", "application/msword", "application/octet-stream"
]);
const LINK_VALIDADE_PADRAO = 300;
const LINK_VALIDADE_MAXIMA = 3600;
const CHAVE_VALIDA = /^[a-z0-9][a-z0-9/_.-]{0,498}$/;

function json(status, corpo, extras) {
    return new Response(JSON.stringify(corpo), {
        status,
        headers: Object.assign({ "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" }, extras || {})
    });
}

function erro(status, codigo, mensagem) {
    return json(status, { erro: codigo, mensagem });
}

// Comparação em tempo constante para o token.
function mesmoToken(a, b) {
    if (typeof a !== "string" || typeof b !== "string" || !b) {
        return false;
    }
    const ea = new TextEncoder().encode(a);
    const eb = new TextEncoder().encode(b);
    let dif = ea.length ^ eb.length;
    for (let i = 0; i < eb.length; i++) {
        dif |= (ea[i] || 0) ^ eb[i];
    }
    return dif === 0;
}

function chaveDe(pathname) {
    let chave;
    try {
        chave = decodeURIComponent(pathname.slice("/objetos/".length));
    } catch (e) {
        return null;
    }
    if (!CHAVE_VALIDA.test(chave) || chave.includes("..") || chave.includes("//") || chave.endsWith("/")) {
        return null;
    }
    return chave;
}

function lista(valor, padrao) {
    return String(valor === undefined ? padrao : valor).split(",").map((p) => p.trim()).filter(Boolean);
}

function pastaPermitida(chave, env) {
    return lista(env.PASTAS_PERMITIDAS, "anuncios").some((p) => chave.startsWith(p + "/"));
}

function pastaPrivada(chave, env) {
    return lista(env.PASTAS_PRIVADAS, "protocolos").some((p) => chave.startsWith(p + "/"));
}

function hex(buffer) {
    return [...new Uint8Array(buffer)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function assinar(env, chave, exp, nome) {
    const chaveHmac = await crypto.subtle.importKey(
        "raw", new TextEncoder().encode(env.LINK_SECRET), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
    const dados = new TextEncoder().encode(chave + "\n" + exp + "\n" + nome);
    return hex(await crypto.subtle.sign("HMAC", chaveHmac, dados));
}

// Nome para o Content-Disposition: sem controles, aspas, barras e com no máximo 255 caracteres.
function nomeSeguro(nome) {
    const limpo = String(nome || "").replace(/[\u0000-\u001f\u007f"\\/]/g, "_").trim().slice(0, 255);
    return limpo || "arquivo";
}

function contentDisposition(nome) {
    const ascii = nome.normalize("NFD").replace(/[^\x20-\x7e]/g, "").replace(/[%;]/g, "_") || "arquivo";
    return 'attachment; filename="' + ascii + '"; filename*=UTF-8\'\'' + encodeURIComponent(nome);
}

async function linkValido(env, chave, url) {
    if (!env.LINK_SECRET) {
        return false;
    }
    const exp = url.searchParams.get("exp") || "";
    const sig = url.searchParams.get("sig") || "";
    const nome = url.searchParams.get("nome") || "";
    if (!/^[0-9]{1,12}$/.test(exp) || !/^[0-9a-f]{64}$/.test(sig)) {
        return false;
    }
    const agora = Math.floor(Date.now() / 1000);
    const n = Number(exp);
    if (n < agora || n > agora + LINK_VALIDADE_MAXIMA) {
        return false;
    }
    return mesmoToken(sig, await assinar(env, chave, exp, nome));
}

function cors(request, env) {
    const permitidas = String(env.ORIGENS_PERMITIDAS || "*").split(",").map((o) => o.trim());
    const origem = request.headers.get("Origin");
    if (permitidas.includes("*")) {
        return { "Access-Control-Allow-Origin": "*" };
    }
    return origem && permitidas.includes(origem) ? { "Access-Control-Allow-Origin": origem, Vary: "Origin" } : {};
}

// Pasta privada: download com link assinado, sem cache e sem CORS; o navegador
// sempre baixa (attachment) e não interpreta o conteúdo (nosniff + sandbox).
async function servirPrivado(request, env, chave, url) {
    if (!(await linkValido(env, chave, url))) {
        return erro(403, "LINK_INVALIDO", "Link vencido ou inválido. Gere um novo pelo protocolo.");
    }
    const objeto = await env.MIDIA.get(chave);
    if (!objeto) {
        return erro(404, "NAO_ENCONTRADO", "Arquivo não encontrado.");
    }
    const headers = new Headers();
    headers.set("Content-Type", (objeto.httpMetadata && objeto.httpMetadata.contentType) || "application/octet-stream");
    headers.set("Content-Disposition", contentDisposition(nomeSeguro(url.searchParams.get("nome"))));
    headers.set("Cache-Control", "private, no-store");
    headers.set("X-Content-Type-Options", "nosniff");
    headers.set("Content-Security-Policy", "sandbox; default-src 'none'");
    headers.set("Referrer-Policy", "no-referrer");
    return new Response(request.method === "HEAD" ? null : objeto.body, { status: 200, headers });
}

async function gerarLink(request, env, url) {
    if (!env.LINK_SECRET) {
        return erro(400, "LINK_INVALIDO", "LINK_SECRET não configurado no Worker.");
    }
    let entrada;
    try {
        entrada = await request.json();
    } catch (e) {
        return erro(400, "CHAVE_INVALIDA", "Corpo JSON inválido.");
    }
    const chave = String((entrada && entrada.chave) || "");
    if (!CHAVE_VALIDA.test(chave) || chave.includes("..") || chave.includes("//") || chave.endsWith("/")
        || !pastaPrivada(chave, env) || !pastaPermitida(chave, env)) {
        return erro(400, "CHAVE_INVALIDA", "A chave precisa estar numa pasta privada liberada.");
    }
    const validade = Math.min(Math.max(Number(entrada.validadeSegundos) || LINK_VALIDADE_PADRAO, 30), LINK_VALIDADE_MAXIMA);
    const nome = nomeSeguro(entrada.nomeArquivo);
    const existe = typeof env.MIDIA.head === "function" ? await env.MIDIA.head(chave) : await env.MIDIA.get(chave);
    if (!existe) {
        return erro(404, "NAO_ENCONTRADO", "Arquivo não encontrado.");
    }
    const exp = String(Math.floor(Date.now() / 1000) + validade);
    const sig = await assinar(env, chave, exp, nome);
    const link = new URL("/objetos/" + chave.split("/").map(encodeURIComponent).join("/"), url.origin);
    link.searchParams.set("exp", exp);
    link.searchParams.set("sig", sig);
    link.searchParams.set("nome", nome);
    return json(200, { url: link.toString(), expiraEm: new Date(Number(exp) * 1000).toISOString() });
}

async function servir(request, env, chave) {
    const objeto = await env.MIDIA.get(chave);
    if (!objeto) {
        return erro(404, "NAO_ENCONTRADO", "Imagem não encontrada.");
    }
    const headers = new Headers(cors(request, env));
    if (typeof objeto.writeHttpMetadata === "function") {
        objeto.writeHttpMetadata(headers);
    }
    if (!headers.has("Content-Type")) {
        headers.set("Content-Type", (objeto.httpMetadata && objeto.httpMetadata.contentType) || "application/octet-stream");
    }
    // A URL muda a cada troca de imagem (?v=<versão>): pode ficar em cache por 1 ano.
    headers.set("Cache-Control", "public, max-age=31536000, immutable");
    headers.set("X-Content-Type-Options", "nosniff");
    if (objeto.httpEtag) {
        headers.set("ETag", objeto.httpEtag);
    }
    return new Response(request.method === "HEAD" ? null : objeto.body, { status: 200, headers });
}

async function gravar(request, env, chave) {
    const privado = pastaPrivada(chave, env);
    const tipo = String(request.headers.get("Content-Type") || "").split(";")[0].trim().toLowerCase();
    if (!(privado ? TIPOS_PRIVADOS : TIPOS).has(tipo)) {
        return erro(415, "TIPO_NAO_ACEITO", privado ? "Tipo de arquivo não aceito." : "Envie PNG, JPEG, WebP ou GIF.");
    }
    const maximo = privado ? Number(env.TAMANHO_MAXIMO_PROTOCOLO || 26214400) : Number(env.TAMANHO_MAXIMO || 2097152);
    const texto = "O arquivo passa do tamanho máximo de " + maximo + " bytes.";
    const declarado = Number(request.headers.get("Content-Length") || 0);
    if (declarado > maximo) {
        return erro(413, "MUITO_GRANDE", texto);
    }
    const corpo = await request.arrayBuffer();
    if (corpo.byteLength === 0) {
        return erro(400, "CHAVE_INVALIDA", "Corpo vazio.");
    }
    if (corpo.byteLength > maximo) {
        return erro(413, "MUITO_GRANDE", texto);
    }
    await env.MIDIA.put(chave, corpo, { httpMetadata: { contentType: tipo } });
    return json(201, { chave, bytes: corpo.byteLength, contentType: tipo });
}

export default {
    async fetch(request, env) {
        const url = new URL(request.url);
        const metodo = request.method.toUpperCase();

        if (url.pathname === "/health") {
            return metodo === "GET" ? json(200, { status: "ok", versao: VERSAO })
                                    : erro(405, "METODO_NAO_PERMITIDO", "Use GET.");
        }
        if (url.pathname === "/links") {
            if (metodo !== "POST") {
                return erro(405, "METODO_NAO_PERMITIDO", "Use POST.");
            }
            if (!mesmoToken(request.headers.get("X-Upload-Token"), env.UPLOAD_TOKEN)) {
                return erro(401, "NAO_AUTORIZADO", "Token ausente ou inválido.");
            }
            return gerarLink(request, env, url);
        }
        if (!url.pathname.startsWith("/objetos/")) {
            return erro(404, "NAO_ENCONTRADO", "Caminho não encontrado.");
        }
        const chave = chaveDe(url.pathname);
        if (!chave) {
            return erro(400, "CHAVE_INVALIDA", "Chave do objeto inválida.");
        }

        if (metodo === "GET" || metodo === "HEAD") {
            return pastaPrivada(chave, env) ? servirPrivado(request, env, chave, url) : servir(request, env, chave);
        }
        if (metodo === "OPTIONS") {
            return new Response(null, { status: 204, headers: Object.assign({ "Access-Control-Allow-Methods": "GET, HEAD" }, cors(request, env)) });
        }
        if (metodo !== "PUT" && metodo !== "DELETE") {
            return erro(405, "METODO_NAO_PERMITIDO", "Método não permitido.");
        }

        if (!mesmoToken(request.headers.get("X-Upload-Token"), env.UPLOAD_TOKEN)) {
            return erro(401, "NAO_AUTORIZADO", "Token ausente ou inválido.");
        }
        if (!pastaPermitida(chave, env)) {
            return erro(400, "CHAVE_INVALIDA", "Pasta não permitida.");
        }
        if (metodo === "DELETE") {
            await env.MIDIA.delete(chave);
            return new Response(null, { status: 204 });
        }
        return gravar(request, env, chave);
    }
};
