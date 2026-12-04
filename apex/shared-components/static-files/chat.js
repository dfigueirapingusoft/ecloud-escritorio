/*
 * Ecloud - chat do escritório (docs/13-chat-interno.md): página 150 (equipe:
 * conversas internas e dos clientes) e página 136 (portal do cliente:
 * data-modo="portal", só a conversa do próprio cliente, sem lista).
 *
 * Desenha a lista de conversas e a conversa aberta dentro de #ecChat e fala com
 * o banco só pelos Ajax Callbacks da aplicação:
 *   CHAT_SINCRONIZAR  polling a cada 3 s (presença, entregue, lida, novas mensagens)
 *   CHAT_ENVIAR       envio (texto em p_clob_01, anexos em f01, x02 = UUID)
 *   CHAT_ANEXO        upload do anexo em base64 (p_clob_01) antes do envio
 *   CHAT_ACAO         conversas, grupos, clientes, edição, exclusão, mensagens antigas
 *
 * Todo texto vindo do banco entra com textContent (nunca innerHTML); links
 * http/https viram <a> montados nó a nó. Os únicos innerHTML são ícones SVG fixos.
 */
window.ecChat = (function () {
    "use strict";

    // ------------------------------------------------------------------
    // Emoticons: lista própria por categoria (sem biblioteca nem CDN).
    // ------------------------------------------------------------------
    var EMOJIS = [
        { nome: "Carinhas", icone: "😀", lista: "😀 😃 😄 😁 😆 😅 🤣 😂 🙂 🙃 😉 😊 😇 🥰 😍 🤩 😘 😗 😚 😙 😋 😛 😜 🤪 😝 🤑 🤗 🤭 🤫 🤔 🤐 🤨 😐 😑 😶 😏 😒 🙄 😬 😌 😔 😪 😴 😷 🤒 🤕 🥵 🥶 🥴 😵 🤯 🤠 🥳 😎 🤓 🧐 😕 😟 🙁 😮 😯 😲 😳 🥺 😦 😧 😨 😰 😥 😢 😭 😱 😖 😣 😞 😓 😩 😫 🥱 😤 😡 😠 🤬" },
        { nome: "Gestos", icone: "👍", lista: "👍 👎 👌 🤌 ✌️ 🤞 🤟 🤘 🤙 👈 👉 👆 👇 ☝️ ✋ 🤚 🖐️ 🖖 👋 👏 🙌 👐 🤲 🤝 🙏 ✍️ 💪 🫶 👀 🧠" },
        { nome: "Corações", icone: "❤️", lista: "❤️ 🧡 💛 💚 💙 💜 🖤 🤍 🤎 💔 ❣️ 💕 💞 💓 💗 💖 💘 💝 ✨ ⭐ 🌟 💫 🔥 💯 ✅ ❌ ⚠️ ❗ ❓ 💡" },
        { nome: "Trabalho", icone: "💼", lista: "💼 📁 📂 📄 📃 📑 📊 📈 📉 🧾 💰 💵 💳 🏦 🧮 🗂️ 📅 📆 🗓️ ⏰ ⏳ ⌛ 📌 📎 🖇️ ✏️ 🖊️ 📝 📧 📨 📩 📤 📥 📞 ☎️ 💻 🖥️ 🖨️ 🔒 🔓 🔑" },
        { nome: "Comemoração", icone: "🎉", lista: "🎉 🎊 🥳 🎂 🍰 🎁 🎈 🏆 🥇 🥈 🥉 🏅 🎯 🚀 ☕ 🍕 🍔 🍟 🍺 🍻 🥂 🍷 🍫 🍩 🍪" },
        { nome: "Natureza", icone: "🌱", lista: "🌱 🌿 🍀 🌵 🌳 🌻 🌷 🌹 🌸 🍂 🍁 🌾 🐮 🐔 🐷 🐶 🐱 🐴 🐝 🦋 ☀️ 🌤️ ⛅ 🌧️ ⛈️ ❄️ 🌈 🌙" }
    ];

    var SVG_CHECK = '<svg viewBox="0 0 16 11" aria-hidden="true"><path d="M5.5 10.2 1.3 6l1.1-1.1 3.1 3.1L13.6 0l1.1 1.1z"/></svg>';
    var SVG_CHECK2 = '<svg viewBox="0 0 20 11" aria-hidden="true"><path d="M5.5 10.2 1.3 6l1.1-1.1 3.1 3.1L13.6 0l1.1 1.1z"/><path d="M10.5 10.2 9.4 9.1l1.1-1.1 0 0L18.6 0l1.1 1.1z"/></svg>';
    var CORES = ["#3a8bff", "#1f9d8b", "#8a5cf6", "#e0763a", "#d64575", "#2f7d32", "#0e7490", "#b45309"];

    var C = {};          // configuração vinda dos data-* do #ecChat
    var raiz = null;     // elemento #ecChat
    var el = {};         // referências do DOM montado
    var S = {
        conversas: [],
        filtro: "TODAS",
        busca: "",
        atual: null,        // conversa aberta (objeto da lista)
        msgs: {},           // mensagens por SEQ
        nos: {},            // nó do DOM por SEQ
        maxSeq: 0,
        minSeq: 0,
        leitura: { entregueAte: 0, lidaAte: 0 },
        participantes: [],
        pendentes: [],      // mensagens sendo enviadas
        anexos: [],         // anexos do campo de mensagem
        editando: null,     // mensagem em edição
        offset: 0,          // relógio do servidor - relógio local (ms)
        ciclo: 0,
        forcarDesde: null,
        emCurso: false,
        deNovo: false,
        timer: null,
        falhas: 0,
        carregandoAnteriores: false,
        fimAnteriores: false
    };

    // ------------------------------------------------------------------
    // Utilitários
    // ------------------------------------------------------------------
    function h(tag, props, filhos) {
        var n = document.createElement(tag);
        if (props) {
            Object.keys(props).forEach(function (k) {
                var v = props[k];
                if (v === null || v === undefined || v === false) {
                    return;
                }
                if (k === "text") {
                    n.textContent = v;
                } else if (k === "cls") {
                    n.className = v;
                } else if (k.indexOf("on") === 0) {
                    n.addEventListener(k.substring(2), v);
                } else if (k === "html") {
                    n.innerHTML = v; // só para SVG fixo deste arquivo
                } else {
                    n.setAttribute(k, v === true ? "" : v);
                }
            });
        }
        (filhos || []).forEach(function (f) {
            if (f === null || f === undefined || f === false) {
                return;
            }
            n.appendChild(typeof f === "string" ? document.createTextNode(f) : f);
        });
        return n;
    }

    function icone(classe) {
        return h("span", { cls: "fa " + classe, "aria-hidden": "true" });
    }

    function botaoIcone(classe, titulo, aoClicar, extra) {
        return h("button", {
            type: "button",
            cls: "ec-chat-btn-icone" + (extra ? " " + extra : ""),
            title: titulo,
            "aria-label": titulo,
            onclick: aoClicar
        }, [icone(classe)]);
    }

    function normalizar(t) {
        return String(t || "").normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase();
    }

    // Iniciais do nome ("Escritório Chat A" -> "EA"), como PKG_ECLOUD_CHAT.INICIAIS.
    function iniciaisDe(nome) {
        var partes = String(nome || "").trim().split(/\s+/).filter(Boolean);
        if (!partes.length) {
            return "?";
        }
        if (partes.length === 1) {
            return partes[0].slice(0, 2).toUpperCase();
        }
        return (partes[0].charAt(0) + partes[partes.length - 1].charAt(0)).toUpperCase();
    }

    function portal() {
        return C.modo === "portal";
    }

    function agora() {
        return Date.now() + S.offset;
    }

    function data(iso) {
        return iso ? new Date(iso) : null;
    }

    function doisDigitos(n) {
        return (n < 10 ? "0" : "") + n;
    }

    function hora(d) {
        return d ? doisDigitos(d.getHours()) + ":" + doisDigitos(d.getMinutes()) : "";
    }

    function chaveDia(d) {
        return d.getFullYear() + "-" + d.getMonth() + "-" + d.getDate();
    }

    function rotuloDia(d) {
        var hoje = new Date(agora());
        var ontem = new Date(agora() - 86400000);
        if (chaveDia(d) === chaveDia(hoje)) {
            return "Hoje";
        }
        if (chaveDia(d) === chaveDia(ontem)) {
            return "Ontem";
        }
        return doisDigitos(d.getDate()) + "/" + doisDigitos(d.getMonth() + 1) + "/" + d.getFullYear();
    }

    function horaNaLista(iso) {
        var d = data(iso);
        if (!d) {
            return "";
        }
        var r = rotuloDia(d);
        if (r === "Hoje") {
            return hora(d);
        }
        return r === "Ontem" ? r : r.substring(0, 5);
    }

    function tamanho(bytes) {
        bytes = Number(bytes) || 0;
        if (bytes < 1024) {
            return bytes + " B";
        }
        if (bytes < 1048576) {
            return Math.round(bytes / 1024) + " KB";
        }
        return (bytes / 1048576).toFixed(1).replace(".", ",") + " MB";
    }

    function corDe(id) {
        return CORES[Math.abs(parseInt(id, 10) || 0) % CORES.length];
    }

    function avatar(iniciais, id, online, grupo) {
        var a = h("span", { cls: "ec-chat-avatar", "aria-hidden": "true" }, [
            grupo ? icone("fa-users") : (iniciais || "?")
        ]);
        a.style.backgroundColor = corDe(id);
        if (online === "S") {
            a.appendChild(h("span", { cls: "ec-chat-online", title: "Online" }));
        }
        return a;
    }

    function uuid() {
        if (window.crypto && crypto.randomUUID) {
            return crypto.randomUUID();
        }
        return "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx".replace(/[xy]/g, function (c) {
            var r = Math.random() * 16 | 0;
            return (c === "x" ? r : (r & 0x3 | 0x8)).toString(16);
        });
    }

    function urlAnexo(id, inline) {
        return (inline ? C.urlAbrir : C.urlBaixar).replace("999999999", String(id));
    }

    // Texto com links clicáveis, montado nó a nó (sem innerHTML).
    function textoComLinks(texto) {
        var frag = document.createDocumentFragment();
        var re = /\bhttps?:\/\/[^\s<>"']+/gi;
        var ultimo = 0;
        var m;
        while ((m = re.exec(texto)) !== null) {
            var url = m[0].replace(/[.,;:!?)]+$/, "");
            if (m.index > ultimo) {
                frag.appendChild(document.createTextNode(texto.substring(ultimo, m.index)));
            }
            frag.appendChild(h("a", { href: url, target: "_blank", rel: "noopener noreferrer", text: url }));
            ultimo = m.index + url.length;
            re.lastIndex = ultimo;
        }
        if (ultimo < texto.length) {
            frag.appendChild(document.createTextNode(texto.substring(ultimo)));
        }
        return frag;
    }

    function erro(msg) {
        apex.message.clearErrors();
        apex.message.showErrors([{ type: "error", location: "page", message: msg, unsafe: false }]);
    }

    // Chama um Ajax Callback e resolve com a resposta; {"erro": ...} rejeita.
    function chamar(processo, dados, silencioso) {
        return new Promise(function (resolver, rejeitar) {
            apex.server.process(processo, dados, { loadingIndicator: null })
                .done(function (r) {
                    if (r && r.erro) {
                        if (!silencioso) {
                            erro(r.erro);
                        }
                        rejeitar({ msg: r.erro, servidor: true });
                    } else {
                        resolver(r || {});
                    }
                })
                .fail(function (xhr, status, msg) {
                    var texto = "Sem resposta do servidor. Confira a conexão e tente de novo.";
                    if (!silencioso) {
                        erro(texto);
                    }
                    rejeitar({ msg: texto, servidor: false, detalhe: msg || status });
                });
        });
    }

    function acao(nome, dados, silencioso) {
        var d = Object.assign({ x01: nome }, dados || {});
        return chamar("CHAT_ACAO", d, silencioso);
    }

    // ------------------------------------------------------------------
    // Montagem da tela
    // ------------------------------------------------------------------
    function montar() {
        raiz.textContent = "";

        // Lista de conversas
        el.busca = h("input", {
            type: "search",
            cls: "ec-chat-busca",
            placeholder: "Buscar conversa",
            "aria-label": "Buscar conversa",
            oninput: function () {
                S.busca = el.busca.value;
                desenharLista();
            }
        });
        el.filtros = h("div", { cls: "ec-chat-filtros", role: "tablist", "aria-label": "Filtrar conversas" },
            [["TODAS", "Todas"], ["NAO_LIDAS", "Não lidas"], ["GRUPOS", "Grupos"], ["CLIENTES", "Clientes"]].map(function (f) {
                return h("button", {
                    type: "button",
                    role: "tab",
                    cls: "ec-chat-filtro",
                    "data-filtro": f[0],
                    "aria-selected": f[0] === S.filtro ? "true" : "false",
                    onclick: function () {
                        S.filtro = f[0];
                        el.filtros.querySelectorAll("button").forEach(function (b) {
                            b.setAttribute("aria-selected", b.getAttribute("data-filtro") === S.filtro ? "true" : "false");
                        });
                        desenharLista();
                    }
                }, [f[1]]);
            }));
        el.lista = h("ul", { cls: "ec-chat-lista", "aria-label": "Conversas" });
        el.painelLista = h("aside", { cls: "ec-chat-conversas" }, [
            h("div", { cls: "ec-chat-conversas-topo" }, [
                h("h2", { cls: "ec-chat-titulo", text: "Conversas" }),
                h("button", { type: "button", cls: "t-Button t-Button--hot t-Button--small ec-chat-nova", onclick: abrirNovaConversa }, [
                    icone("fa-plus"), " Nova"
                ])
            ]),
            h("div", { cls: "ec-chat-busca-box" }, [icone("fa-search"), el.busca]),
            el.filtros,
            el.lista
        ]);

        // Conversa aberta
        el.cabecalho = h("header", { cls: "ec-chat-cabecalho" });
        el.mensagens = h("div", { cls: "ec-chat-mensagens", role: "log", "aria-live": "polite", tabindex: "0" });
        el.mensagens.addEventListener("scroll", aoRolar);
        el.novas = h("button", { type: "button", cls: "ec-chat-novas", hidden: true, onclick: function () { rolarFim(true); } }, [
            icone("fa-arrow-down"), " Novas mensagens"
        ]);
        el.texto = h("textarea", {
            cls: "ec-chat-texto",
            rows: "1",
            placeholder: "Mensagem",
            "aria-label": "Mensagem",
            maxlength: String(C.maxTexto)
        });
        el.texto.addEventListener("keydown", aoTeclar);
        el.texto.addEventListener("input", ajustarTexto);
        el.texto.addEventListener("paste", aoColar);
        el.arquivo = h("input", { type: "file", multiple: true, hidden: true, accept: C.extensoes.map(function (e) { return "." + e; }).join(",") });
        el.arquivo.addEventListener("change", function () {
            adicionarArquivos(el.arquivo.files);
            el.arquivo.value = "";
        });
        el.emojis = montarEmojis();
        el.chips = h("div", { cls: "ec-chat-chips" });
        el.edicao = h("div", { cls: "ec-chat-edicao", hidden: true });
        el.enviar = h("button", { type: "button", cls: "ec-chat-enviar", title: "Enviar", "aria-label": "Enviar", onclick: enviar }, [icone("fa-paper-plane")]);
        el.composer = h("footer", { cls: "ec-chat-composer" }, [
            el.edicao,
            el.chips,
            el.emojis,
            h("div", { cls: "ec-chat-composer-linha" }, [
                botaoIcone("fa-smile-o", "Emoticons", alternarEmojis),
                botaoIcone("fa-paperclip", "Anexar arquivo", function () { el.arquivo.click(); }),
                el.texto,
                el.enviar
            ]),
            el.arquivo
        ]);
        el.vazio = h("div", { cls: "ec-chat-vazio" }, [
            icone("fa-comments-o"),
            h("p", { text: "Escolha uma conversa ou comece uma nova." }),
            h("button", { type: "button", cls: "t-Button t-Button--hot", onclick: abrirNovaConversa, text: "Nova conversa" })
        ]);
        el.conversa = h("section", { cls: "ec-chat-conversa" }, [el.cabecalho, el.mensagens, el.novas, el.composer]);
        el.direita = h("div", { cls: "ec-chat-direita" }, [el.vazio, el.conversa]);
        el.aviso = h("div", { cls: "ec-chat-aviso", hidden: true, role: "status" });

        raiz.appendChild(el.aviso);
        raiz.appendChild(el.painelLista);
        raiz.appendChild(el.direita);

        // Arrastar arquivos para a conversa
        el.direita.addEventListener("dragover", function (e) {
            if (S.atual && e.dataTransfer && Array.prototype.indexOf.call(e.dataTransfer.types, "Files") >= 0) {
                e.preventDefault();
                el.direita.classList.add("is-arrastando");
            }
        });
        el.direita.addEventListener("dragleave", function () {
            el.direita.classList.remove("is-arrastando");
        });
        el.direita.addEventListener("drop", function (e) {
            el.direita.classList.remove("is-arrastando");
            if (S.atual && e.dataTransfer && e.dataTransfer.files.length) {
                e.preventDefault();
                adicionarArquivos(e.dataTransfer.files);
            }
        });
        document.addEventListener("click", function (e) {
            if (!el.emojis.hidden && !el.emojis.contains(e.target) && !e.target.closest(".ec-chat-composer-linha .ec-chat-btn-icone")) {
                el.emojis.hidden = true;
            }
            fecharMenus(e);
        });

        mostrarConversa(false);
    }

    function mostrarConversa(aberta) {
        el.vazio.hidden = aberta;
        el.conversa.hidden = !aberta;
        raiz.classList.toggle("ec-chat--aberta", aberta);
    }

    // ------------------------------------------------------------------
    // Lista de conversas
    // ------------------------------------------------------------------
    function conversasFiltradas() {
        var b = normalizar(S.busca.trim());
        return S.conversas.filter(function (c) {
            if (S.filtro === "NAO_LIDAS" && !(c.naoLidas > 0)) {
                return false;
            }
            if (S.filtro === "GRUPOS" && c.tipo !== "GRUPO") {
                return false;
            }
            if (S.filtro === "CLIENTES" && c.tipo !== "CLIENTE") {
                return false;
            }
            if (b) {
                var alvo = normalizar((c.titulo || "") + " " + (c.cargo || "") + " " + ((c.ultima && c.ultima.texto) || ""));
                return alvo.indexOf(b) >= 0;
            }
            return true;
        });
    }

    function previaUltima(c) {
        var u = c.ultima;
        if (!u) {
            return c.tipo === "GRUPO" ? "Grupo criado" : "Nenhuma mensagem ainda";
        }
        if (u.apagada === "S") {
            return "Mensagem apagada";
        }
        var t = u.texto || (u.anexos > 0 ? (u.anexos === 1 ? "📎 Anexo" : "📎 " + u.anexos + " anexos") : "");
        if (u.tipo === "SISTEMA") {
            return t;
        }
        if (c.tipo === "GRUPO" || c.tipo === "CLIENTE" || u.autor === "Você") {
            return (u.autor || "") + ": " + t;
        }
        return t;
    }

    function desenharLista() {
        var lista = conversasFiltradas();
        var chave = JSON.stringify([lista, S.atual && S.atual.id, S.conversas.length]);
        if (chave === S.chaveLista) {
            return; // nada mudou: não mexe no DOM (foco e rolagem ficam)
        }
        S.chaveLista = chave;
        el.lista.textContent = "";
        if (!lista.length) {
            el.lista.appendChild(h("li", { cls: "ec-chat-lista-vazia", text: S.conversas.length ? "Nenhuma conversa encontrada." : "Nenhuma conversa ainda." }));
            return;
        }
        lista.forEach(function (c) {
            var ativo = S.atual && S.atual.id === c.id;
            var meta = h("span", { cls: "ec-chat-item-meta" }, [
                h("span", { cls: "ec-chat-item-hora", text: c.ultima ? horaNaLista(c.ultima.em) : "" }),
                h("span", { cls: "ec-chat-item-icones" }, [
                    c.silenciada === "S" ? icone("fa-bell-slash-o") : null,
                    c.fixada === "S" ? icone("fa-thumb-tack") : null,
                    c.naoLidas > 0 ? h("span", { cls: "ec-chat-badge" + (c.silenciada === "S" ? " is-silenciada" : ""), text: c.naoLidas > 99 ? "99+" : String(c.naoLidas) }) : null
                ])
            ]);
            var item = h("li", null, [
                h("button", {
                    type: "button",
                    cls: "ec-chat-item" + (ativo ? " is-ativo" : "") + (c.naoLidas > 0 ? " is-nao-lida" : ""),
                    "aria-current": ativo ? "true" : null,
                    onclick: function () { abrir(c.id); }
                }, [
                    avatar(c.iniciais, c.usuarioId || c.clienteId || c.id, c.online, c.tipo === "GRUPO"),
                    h("span", { cls: "ec-chat-item-corpo" }, [
                        h("span", { cls: "ec-chat-item-linha" }, [
                            h("span", { cls: "ec-chat-item-nome", text: c.titulo }),
                            c.cargo ? h("span", { cls: "ec-chat-item-cargo", text: c.cargo }) : null
                        ]),
                        h("span", { cls: "ec-chat-item-previa", text: previaUltima(c) })
                    ]),
                    meta
                ])
            ]);
            el.lista.appendChild(item);
        });
    }

    // ------------------------------------------------------------------
    // Conversa aberta
    // ------------------------------------------------------------------
    function acharConversa(id) {
        for (var i = 0; i < S.conversas.length; i++) {
            if (S.conversas[i].id === id) {
                return S.conversas[i];
            }
        }
        return null;
    }

    function abrir(id) {
        id = parseInt(id, 10);
        if (!id) {
            return;
        }
        if (!S.atual || S.atual.id !== id) {
            descartarAnexos();
            cancelarEdicao();
            S.atual = acharConversa(id) || { id: id, titulo: "", tipo: "DIRETA" };
            S.msgs = {};
            S.nos = {};
            S.maxSeq = 0;
            S.minSeq = 0;
            S.pendentes = [];
            S.participantes = [];
            S.leitura = { entregueAte: 0, lidaAte: 0 };
            S.fimAnteriores = false;
            el.mensagens.textContent = "";
            el.mensagens.appendChild(h("div", { cls: "ec-chat-carregando", text: "Carregando..." }));
            el.texto.value = "";
            ajustarTexto();
            try {
                history.replaceState(null, "", "#conversa=" + id);
            } catch (e) { /* sem histórico */ }
        }
        desenharCabecalho();
        desenharLista();
        mostrarConversa(true);
        sincronizar(true);
        setTimeout(function () { el.texto.focus(); }, 50);
    }

    function fechar() {
        if (portal()) {
            return;   // o portal tem uma conversa só
        }
        descartarAnexos();
        cancelarEdicao();
        S.atual = null;
        mostrarConversa(false);
        desenharLista();
        try {
            history.replaceState(null, "", location.pathname + location.search);
        } catch (e) { /* sem histórico */ }
    }

    function desenharCabecalho() {
        var c = S.atual;
        if (!c) {
            el.cabecalho.textContent = "";
            S.chaveCabecalho = null;
            return;
        }
        var sub;
        if (portal()) {
            sub = "Equipe do escritório";
        } else if (c.tipo === "CLIENTE") {
            sub = c.online === "S" ? "Cliente · online" : "Cliente";
        } else if (c.tipo === "GRUPO") {
            var nomes = S.participantes.map(function (p) { return p.nome.split(" ")[0]; });
            sub = nomes.length ? "Você, " + nomes.slice(0, 5).join(", ") + (nomes.length > 5 ? " e mais " + (nomes.length - 5) : "") : (c.cargo || "");
        } else {
            var outro = S.participantes[0];
            var online = outro ? outro.online : c.online;
            sub = online === "S" ? "Online" : (c.cargo || "Offline");
        }
        var online2 = c.tipo === "GRUPO" || portal() ? null
            : (c.tipo === "CLIENTE" ? c.online : (S.participantes[0] || c).online);
        var chave = JSON.stringify([c.id, c.titulo, c.tipo, c.iniciais, sub, online2]);
        if (chave === S.chaveCabecalho) {
            return;
        }
        S.chaveCabecalho = chave;
        el.cabecalho.textContent = "";
        el.cabecalho.appendChild(botaoIcone("fa-arrow-left", "Voltar para as conversas", fechar, "ec-chat-voltar"));
        el.cabecalho.appendChild(avatar(c.iniciais, c.usuarioId || c.clienteId || c.id, online2, c.tipo === "GRUPO"));
        el.cabecalho.appendChild(h("div", { cls: "ec-chat-cabecalho-texto" }, [
            h("h3", { cls: "ec-chat-cabecalho-nome", text: c.titulo || "Conversa" }),
            h("span", { cls: "ec-chat-cabecalho-sub" + (/online$/i.test(sub) ? " is-online" : ""), text: sub })
        ]));
        el.cabecalho.appendChild(botaoIcone("fa-ellipsis-v", "Mais opções", function (e) {
            e.stopPropagation();
            abrirMenuConversa(e.currentTarget);
        }));
    }

    function noFundo() {
        var m = el.mensagens;
        return m.scrollHeight - m.scrollTop - m.clientHeight < 80;
    }

    function rolarFim(suave) {
        el.mensagens.scrollTo({ top: el.mensagens.scrollHeight, behavior: suave ? "smooth" : "auto" });
        el.novas.hidden = true;
    }

    function checks(seq) {
        if (seq <= S.leitura.lidaAte) {
            return { cls: "is-lida", svg: SVG_CHECK2, titulo: "Lida" };
        }
        if (seq <= S.leitura.entregueAte) {
            return { cls: "is-entregue", svg: SVG_CHECK2, titulo: "Entregue" };
        }
        return { cls: "is-gravada", svg: SVG_CHECK, titulo: "Enviada" };
    }

    function podeEditar(m) {
        var d = data(m.em);
        return m.meu === "S" && m.apagada !== "S" && m.tipo === "TEXTO" && m.texto &&
            d && agora() - d.getTime() < C.editarMinutos * 60000;
    }

    function noAnexo(a) {
        var imagem = /^image\/(png|jpeg|gif|webp)$/.test(a.mime);
        if (imagem) {
            return h("a", { cls: "ec-chat-anexo-imagem", href: urlAnexo(a.id, true), target: "_blank", rel: "noopener", title: a.nome }, [
                h("img", { src: urlAnexo(a.id, true), alt: a.nome, loading: "lazy" })
            ]);
        }
        var classe = "fa-file-o";
        if (a.mime === "application/pdf") {
            classe = "fa-file-pdf-o";
        } else if (/sheet|excel|spreadsheet|csv/.test(a.mime)) {
            classe = "fa-file-excel-o";
        } else if (/word|opendocument\.text/.test(a.mime)) {
            classe = "fa-file-word-o";
        } else if (/presentation|powerpoint/.test(a.mime)) {
            classe = "fa-file-powerpoint-o";
        } else if (/zip/.test(a.mime)) {
            classe = "fa-file-archive-o";
        } else if (/text|xml|json/.test(a.mime)) {
            classe = "fa-file-text-o";
        }
        return h("a", {
            cls: "ec-chat-anexo",
            href: urlAnexo(a.id, a.mime === "application/pdf"),
            target: a.mime === "application/pdf" ? "_blank" : null,
            rel: "noopener"
        }, [
            icone(classe),
            h("span", { cls: "ec-chat-anexo-texto" }, [
                h("span", { cls: "ec-chat-anexo-nome", text: a.nome }),
                h("span", { cls: "ec-chat-anexo-tamanho", text: tamanho(a.tamanho) })
            ]),
            icone("fa-download")
        ]);
    }

    function montarMensagem(m) {
        if (m.tipo === "SISTEMA") {
            return h("div", { cls: "ec-chat-sistema", "data-seq": m.seq }, [h("span", { text: m.texto || "" })]);
        }
        var meu = m.meu === "S";
        var bolha = h("div", { cls: "ec-chat-bolha" });
        if (!meu && S.atual && (S.atual.tipo === "GRUPO" || S.atual.tipo === "CLIENTE")) {
            var autor = h("span", { cls: "ec-chat-autor", text: m.autor || "" });
            autor.style.color = corDe(m.autorId);
            bolha.appendChild(autor);
        }
        if (m.apagada === "S") {
            bolha.classList.add("is-apagada");
            bolha.appendChild(h("span", { cls: "ec-chat-msg-texto" }, [icone("fa-ban"), " Mensagem apagada"]));
        } else {
            if (m.anexos && m.anexos.length) {
                bolha.appendChild(h("div", { cls: "ec-chat-anexos" }, m.anexos.map(noAnexo)));
            }
            if (m.texto) {
                var t = h("span", { cls: "ec-chat-msg-texto" });
                t.appendChild(textoComLinks(m.texto));
                bolha.appendChild(t);
            }
        }
        var rodape = h("span", { cls: "ec-chat-msg-rodape" }, [
            m.editada === "S" && m.apagada !== "S" ? h("span", { cls: "ec-chat-editada", text: "editada" }) : null,
            h("time", { datetime: m.em, text: hora(data(m.em)) })
        ]);
        if (meu && m.apagada !== "S") {
            var k = checks(m.seq);
            rodape.appendChild(h("span", { cls: "ec-chat-check " + k.cls, title: k.titulo, "aria-label": k.titulo, html: k.svg }));
        }
        bolha.appendChild(rodape);

        var linha = h("div", { cls: "ec-chat-msg" + (meu ? " is-minha" : ""), "data-seq": m.seq }, [bolha]);
        if (meu && m.apagada !== "S") {
            linha.appendChild(botaoIcone("fa-ellipsis-h", "Opções da mensagem", function (e) {
                e.stopPropagation();
                abrirMenuMensagem(e.currentTarget, m.seq);
            }, "ec-chat-msg-acoes"));
        }
        return linha;
    }

    function montarPendente(p) {
        var bolha = h("div", { cls: "ec-chat-bolha" }, [
            p.anexos ? h("span", { cls: "ec-chat-msg-texto ec-chat-mudo", text: "📎 " + p.anexos + (p.anexos === 1 ? " anexo" : " anexos") }) : null,
            p.texto ? h("span", { cls: "ec-chat-msg-texto", text: p.texto }) : null,
            h("span", { cls: "ec-chat-msg-rodape" }, [
                p.falhou ? h("span", { cls: "ec-chat-falhou", text: "não enviada" }) : icone("fa-clock-o")
            ])
        ]);
        return h("div", { cls: "ec-chat-msg is-minha is-pendente" }, [bolha]);
    }

    // Redesenha a área de mensagens reaproveitando os nós já montados
    // (imagens não são baixadas de novo).
    function desenharMensagens(modo) {
        var area = el.mensagens;
        var estavaNoFundo = noFundo();
        var alturaAntes = area.scrollHeight;
        var topoAntes = area.scrollTop;
        var seqs = Object.keys(S.msgs).map(Number).sort(function (a, b) { return a - b; });
        var frag = document.createDocumentFragment();
        var diaAnterior = null;

        if (S.minSeq > 1 && !S.fimAnteriores) {
            frag.appendChild(h("div", { cls: "ec-chat-carregando", text: S.carregandoAnteriores ? "Carregando..." : "Role para cima para ver mensagens antigas" }));
        }
        if (!seqs.length && !S.pendentes.length) {
            frag.appendChild(h("div", { cls: "ec-chat-sem-mensagens", text: "Nenhuma mensagem ainda. Diga olá! 👋" }));
        }
        seqs.forEach(function (seq) {
            var m = S.msgs[seq];
            var d = data(m.em);
            if (d && chaveDia(d) !== diaAnterior) {
                diaAnterior = chaveDia(d);
                frag.appendChild(h("div", { cls: "ec-chat-dia" }, [h("span", { text: rotuloDia(d) })]));
            }
            if (!S.nos[seq]) {
                S.nos[seq] = montarMensagem(m);
            }
            frag.appendChild(S.nos[seq]);
        });
        S.pendentes.forEach(function (p) {
            frag.appendChild(montarPendente(p));
        });
        area.textContent = "";
        area.appendChild(frag);

        if (modo === "anteriores") {
            area.scrollTop = area.scrollHeight - alturaAntes + topoAntes;
        } else if (modo === "fim" || estavaNoFundo) {
            rolarFim(false);
        } else if (modo === "novas") {
            el.novas.hidden = false;
        }
    }

    function atualizarChecks() {
        Object.keys(S.nos).forEach(function (seq) {
            var no = S.nos[seq].querySelector(".ec-chat-check");
            if (no) {
                var k = checks(Number(seq));
                if (!no.classList.contains(k.cls)) {
                    no.className = "ec-chat-check " + k.cls;
                    no.title = k.titulo;
                    no.setAttribute("aria-label", k.titulo);
                    no.innerHTML = k.svg;
                }
            }
        });
    }

    // Junta mensagens recebidas; devolve true se algo mudou.
    function aplicarMensagens(lista) {
        var mudou = false;
        var deOutros = false;
        (lista || []).forEach(function (m) {
            var velha = S.msgs[m.seq];
            if (!velha || velha.texto !== m.texto || velha.editada !== m.editada || velha.apagada !== m.apagada) {
                S.msgs[m.seq] = m;
                delete S.nos[m.seq];
                mudou = true;
                if (!velha && m.meu !== "S" && m.seq > S.maxSeq) {
                    deOutros = true;
                }
            }
            S.maxSeq = Math.max(S.maxSeq, m.seq);
            S.minSeq = S.minSeq ? Math.min(S.minSeq, m.seq) : m.seq;
        });
        return { mudou: mudou, deOutros: deOutros };
    }

    function aoRolar() {
        if (el.mensagens.scrollTop < 60) {
            carregarAnteriores();
        }
        if (noFundo()) {
            el.novas.hidden = true;
        }
    }

    function carregarAnteriores() {
        if (!S.atual || S.carregandoAnteriores || S.fimAnteriores || !(S.minSeq > 1)) {
            return;
        }
        var conv = S.atual.id;
        S.carregandoAnteriores = true;
        acao("ANTERIORES", { x02: conv, x03: S.minSeq }, true).then(function (r) {
            S.carregandoAnteriores = false;
            if (!S.atual || S.atual.id !== conv) {
                return;
            }
            var lista = r.mensagens || [];
            if (!lista.length) {
                S.fimAnteriores = true;
            }
            aplicarMensagens(lista);
            if (S.minSeq <= 1) {
                S.fimAnteriores = true;
            }
            desenharMensagens("anteriores");
        }, function () {
            S.carregandoAnteriores = false;
        });
    }

    // ------------------------------------------------------------------
    // Polling (CHAT_SINCRONIZAR)
    // ------------------------------------------------------------------
    function agendar() {
        clearTimeout(S.timer);
        if (document.visibilityState !== "hidden") {
            S.timer = setTimeout(function () { sincronizar(false); }, C.poll);
        }
    }

    function sincronizar(abrindo) {
        if (S.emCurso) {
            S.deNovo = true;
            return;
        }
        clearTimeout(S.timer);
        S.emCurso = true;
        S.ciclo++;
        var conv = S.atual ? S.atual.id : null;
        var desde = S.maxSeq;
        // A cada 10 ciclos (30 s) relê as últimas 50 mensagens para pegar
        // edições e exclusões dos outros; depois de editar/apagar, na hora.
        if (conv && S.forcarDesde !== null) {
            desde = Math.max(Math.min(S.forcarDesde, S.maxSeq - 50), 0);
            S.forcarDesde = null;
        } else if (conv && S.maxSeq > 0 && S.ciclo % 10 === 0) {
            desde = Math.max(S.maxSeq - 50, 0);
        }

        chamar("CHAT_SINCRONIZAR", {
            x01: conv || "",
            x02: String(desde),
            x03: document.visibilityState === "hidden" ? "N" : "S",
            x04: "S"
        }, true).then(function (r) {
            S.falhas = 0;
            el.aviso.hidden = true;
            if (r.agora) {
                S.offset = Date.parse(r.agora) - Date.now();
            }
            if (window.ecChatSelo) {
                window.ecChatSelo.atualizar(r.naoLidas);
            }
            if (r.conversas) {
                S.conversas = r.conversas;
                if (S.atual) {
                    var c = acharConversa(S.atual.id);
                    if (c) {
                        S.atual = c;
                    }
                }
                desenharLista();
            }
            // portal: sem lista; o título é o nome do escritório
            if (r.titulo && S.atual && S.atual.id === conv && S.atual.titulo !== r.titulo) {
                S.atual.titulo = r.titulo;
                S.atual.iniciais = iniciaisDe(r.titulo);
            }
            if (conv && S.atual && S.atual.id === conv && r.mensagens) {
                var res = aplicarMensagens(r.mensagens);
                // pendentes já gravadas saem da tela
                var antes = S.pendentes.length;
                S.pendentes = S.pendentes.filter(function (p) {
                    return !(p.mensagemId && Object.keys(S.msgs).some(function (k) { return S.msgs[k].id === p.mensagemId; }));
                });
                var lei = r.leitura || { entregueAte: 0, lidaAte: 0 };
                var leituraMudou = lei.entregueAte !== S.leitura.entregueAte || lei.lidaAte !== S.leitura.lidaAte;
                S.leitura = lei;
                S.participantes = r.participantes || [];
                if (S.minSeq <= 1) {
                    S.fimAnteriores = true;
                }
                if (abrindo) {
                    desenharMensagens("fim");
                } else if (res.mudou || antes !== S.pendentes.length) {
                    desenharMensagens(res.deOutros && !noFundo() ? "novas" : null);
                }
                if (leituraMudou) {
                    atualizarChecks();
                }
                desenharCabecalho();
            }
        }, function (e) {
            // conversa que a pessoa não pode mais ver (saiu, foi tirada, link velho)
            if (e && e.servidor && conv && S.atual && S.atual.id === conv) {
                erro(e.msg);
                fechar();
                return;
            }
            S.falhas++;
            if (S.falhas >= 3) {
                el.aviso.textContent = "Sem conexão com o servidor. Tentando de novo...";
                el.aviso.hidden = false;
            }
        }).then(function () {
            S.emCurso = false;
            if (S.deNovo) {
                S.deNovo = false;
                sincronizar(false);
            } else {
                agendar();
            }
        });
    }

    // ------------------------------------------------------------------
    // Envio, edição e exclusão
    // ------------------------------------------------------------------
    function ajustarTexto() {
        el.texto.style.height = "auto";
        el.texto.style.height = Math.min(el.texto.scrollHeight, 160) + "px";
    }

    function aoTeclar(e) {
        if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
            e.preventDefault();
            enviar();
        } else if (e.key === "Escape" && S.editando) {
            cancelarEdicao();
        }
    }

    function enviar() {
        if (!S.atual) {
            return;
        }
        var texto = el.texto.value.replace(/\s+$/, "");
        if (S.editando) {
            salvarEdicao(texto);
            return;
        }
        if (S.anexos.some(function (a) { return !a.anexoId && !a.falhou; })) {
            erro("Aguarde o envio dos anexos terminar.");
            return;
        }
        var anexos = S.anexos.filter(function (a) { return a.anexoId; });
        if (!texto.trim() && !anexos.length) {
            return;
        }
        var p = { ref: uuid(), texto: texto, anexos: anexos.length, conversa: S.atual.id };
        S.pendentes.push(p);
        S.anexos = [];
        desenharChips();
        el.texto.value = "";
        ajustarTexto();
        el.emojis.hidden = true;
        desenharMensagens("fim");
        enviarPendente(p, anexos.map(function (a) { return a.anexoId; }));
    }

    function enviarPendente(p, ids) {
        chamar("CHAT_ENVIAR", { x01: p.conversa, x02: p.ref, p_clob_01: p.texto, f01: ids }).then(function (r) {
            p.mensagemId = r.mensagemId;
            sincronizar(false);
        }, function () {
            // devolve o texto ao campo para a pessoa tentar de novo
            S.pendentes = S.pendentes.filter(function (x) { return x !== p; });
            if (S.atual && S.atual.id === p.conversa) {
                if (!el.texto.value) {
                    el.texto.value = p.texto;
                    ajustarTexto();
                }
                desenharMensagens(null);
            }
        });
    }

    function iniciarEdicao(seq) {
        var m = S.msgs[seq];
        if (!m || !podeEditar(m)) {
            erro("Só dá para editar a própria mensagem até " + C.editarMinutos + " minutos depois do envio.");
            return;
        }
        S.editando = m;
        el.edicao.textContent = "";
        el.edicao.appendChild(icone("fa-pencil"));
        el.edicao.appendChild(h("span", { text: " Editando mensagem" }));
        el.edicao.appendChild(botaoIcone("fa-times", "Cancelar edição", cancelarEdicao));
        el.edicao.hidden = false;
        el.texto.value = m.texto;
        ajustarTexto();
        el.texto.focus();
    }

    function cancelarEdicao() {
        if (!S.editando) {
            return;
        }
        S.editando = null;
        el.edicao.hidden = true;
        el.texto.value = "";
        ajustarTexto();
    }

    function salvarEdicao(texto) {
        var m = S.editando;
        if (!texto.trim()) {
            erro("A mensagem não pode ficar vazia. Para tirar, use Apagar.");
            return;
        }
        acao("EDITAR", { x02: m.id, p_clob_01: texto }).then(function () {
            cancelarEdicao();
            S.forcarDesde = m.seq - 1;
            sincronizar(false);
        });
    }

    function apagarMensagem(seq) {
        var m = S.msgs[seq];
        if (!m) {
            return;
        }
        apex.message.confirm("Apagar esta mensagem para todos da conversa?", function (ok) {
            if (ok) {
                acao("APAGAR", { x02: m.id }).then(function () {
                    S.forcarDesde = m.seq - 1;
                    sincronizar(false);
                });
            }
        });
    }

    // ------------------------------------------------------------------
    // Anexos
    // ------------------------------------------------------------------
    function extensao(nome) {
        var i = nome.lastIndexOf(".");
        return i > 0 ? nome.substring(i + 1).toLowerCase() : "";
    }

    function adicionarArquivos(arquivos) {
        if (!S.atual) {
            return;
        }
        Array.prototype.forEach.call(arquivos || [], function (f) {
            if (S.anexos.length >= C.maxAnexos) {
                erro("No máximo " + C.maxAnexos + " anexos por mensagem.");
                return;
            }
            if (C.extensoes.indexOf(extensao(f.name)) < 0) {
                erro("Tipo de arquivo não aceito: " + f.name + ". Aceitos: " + C.extensoes.join(", ") + ".");
                return;
            }
            if (f.size > C.maxAnexo) {
                erro(f.name + " passa de " + tamanho(C.maxAnexo) + ".");
                return;
            }
            if (!f.size) {
                erro(f.name + " está vazio.");
                return;
            }
            var a = { nome: f.name, tamanho: f.size, conversa: S.atual.id };
            S.anexos.push(a);
            desenharChips();
            var leitor = new FileReader();
            leitor.onload = function () {
                var base64 = String(leitor.result).replace(/^data:[^,]*,/, "");
                chamar("CHAT_ANEXO", { x01: a.conversa, x02: f.name, x03: f.type || "application/octet-stream", p_clob_01: base64 })
                    .then(function (r) {
                        a.anexoId = r.anexoId;
                        if (S.anexos.indexOf(a) < 0) {
                            acao("DESCARTAR_ANEXO", { x02: a.anexoId }, true);
                        }
                        desenharChips();
                    }, function () {
                        a.falhou = true;
                        desenharChips();
                    });
            };
            leitor.onerror = function () {
                a.falhou = true;
                desenharChips();
            };
            leitor.readAsDataURL(f);
        });
    }

    function removerAnexo(a) {
        S.anexos = S.anexos.filter(function (x) { return x !== a; });
        if (a.anexoId) {
            acao("DESCARTAR_ANEXO", { x02: a.anexoId }, true);
        }
        desenharChips();
    }

    function descartarAnexos() {
        S.anexos.slice().forEach(removerAnexo);
    }

    function desenharChips() {
        el.chips.textContent = "";
        S.anexos.forEach(function (a) {
            el.chips.appendChild(h("span", { cls: "ec-chat-chip" + (a.falhou ? " is-erro" : "") + (!a.anexoId && !a.falhou ? " is-subindo" : "") }, [
                icone(a.falhou ? "fa-exclamation-triangle" : (a.anexoId ? "fa-paperclip" : "fa-spinner fa-anim-spin")),
                h("span", { cls: "ec-chat-chip-nome", text: a.nome }),
                h("span", { cls: "ec-chat-chip-tam", text: a.falhou ? "falhou" : tamanho(a.tamanho) }),
                botaoIcone("fa-times", "Tirar " + a.nome, function () { removerAnexo(a); })
            ]));
        });
        el.chips.hidden = !S.anexos.length;
    }

    function aoColar(e) {
        var itens = e.clipboardData && e.clipboardData.files;
        if (itens && itens.length) {
            e.preventDefault();
            var lista = Array.prototype.map.call(itens, function (f) {
                if (f.name && f.name !== "image.png") {
                    return f;
                }
                var ext = (f.type.split("/")[1] || "png").replace("jpeg", "jpg");
                return new File([f], "imagem-" + new Date().toISOString().replace(/[:.]/g, "-") + "." + ext, { type: f.type });
            });
            adicionarArquivos(lista);
        }
    }

    // ------------------------------------------------------------------
    // Emoticons
    // ------------------------------------------------------------------
    function montarEmojis() {
        var grade = h("div", { cls: "ec-chat-emoji-grade" });
        var abas = h("div", { cls: "ec-chat-emoji-abas", role: "tablist" });
        function mostrar(i) {
            grade.textContent = "";
            EMOJIS[i].lista.split(" ").forEach(function (em) {
                grade.appendChild(h("button", { type: "button", cls: "ec-chat-emoji", title: em, onclick: function () { inserirEmoji(em); } }, [em]));
            });
            abas.querySelectorAll("button").forEach(function (b, j) {
                b.setAttribute("aria-selected", i === j ? "true" : "false");
            });
        }
        EMOJIS.forEach(function (cat, i) {
            abas.appendChild(h("button", { type: "button", role: "tab", cls: "ec-chat-emoji-aba", title: cat.nome, "aria-label": cat.nome, onclick: function () { mostrar(i); } }, [cat.icone]));
        });
        var painel = h("div", { cls: "ec-chat-emojis", hidden: true }, [abas, grade]);
        mostrar(0);
        return painel;
    }

    function alternarEmojis(e) {
        e.stopPropagation();
        el.emojis.hidden = !el.emojis.hidden;
    }

    function inserirEmoji(em) {
        var t = el.texto;
        var ini = t.selectionStart === undefined ? t.value.length : t.selectionStart;
        var fim = t.selectionEnd === undefined ? t.value.length : t.selectionEnd;
        t.value = t.value.substring(0, ini) + em + t.value.substring(fim);
        t.selectionStart = t.selectionEnd = ini + em.length;
        t.focus();
        ajustarTexto();
    }

    // ------------------------------------------------------------------
    // Menus e diálogos
    // ------------------------------------------------------------------
    function fecharMenus(e) {
        document.querySelectorAll(".ec-chat-menu").forEach(function (m) {
            if (!e || !m.contains(e.target)) {
                m.remove();
            }
        });
    }

    function menu(ancora, itens) {
        fecharMenus();
        var m = h("div", { cls: "ec-chat-menu", role: "menu" }, itens.filter(Boolean).map(function (it) {
            return h("button", {
                type: "button",
                role: "menuitem",
                cls: "ec-chat-menu-item" + (it.perigo ? " is-perigo" : ""),
                onclick: function () {
                    fecharMenus();
                    it.acao();
                }
            }, [icone(it.icone), " " + it.texto]);
        }));
        document.body.appendChild(m);
        var r = ancora.getBoundingClientRect();
        var largura = m.offsetWidth;
        m.style.top = Math.min(r.bottom + 4, window.innerHeight - m.offsetHeight - 8) + "px";
        m.style.left = Math.max(8, Math.min(r.right - largura, window.innerWidth - largura - 8)) + "px";
        var primeiro = m.querySelector("button");
        if (primeiro) {
            primeiro.focus();
        }
    }

    function abrirMenuMensagem(ancora, seq) {
        var m = S.msgs[seq];
        if (!m) {
            return;
        }
        menu(ancora, [
            podeEditar(m) ? { icone: "fa-pencil", texto: "Editar", acao: function () { iniciarEdicao(seq); } } : null,
            { icone: "fa-trash-o", texto: "Apagar", perigo: true, acao: function () { apagarMensagem(seq); } }
        ]);
    }

    function abrirMenuConversa(ancora) {
        var c = S.atual;
        if (!c) {
            return;
        }
        var grupo = c.tipo === "GRUPO";
        var admin = c.papel === "ADMIN";
        // Excluir para todos: grupo pelo admin do grupo, direta pelas duas
        // pessoas, cliente só pelo perfil Administrador (o pacote confere de novo)
        var podeExcluir = !portal() && ((grupo && admin) || c.tipo === "DIRETA" || (c.tipo === "CLIENTE" && C.admin));
        menu(ancora, [
            portal() ? null : { icone: "fa-thumb-tack", texto: c.fixada === "S" ? "Desafixar conversa" : "Fixar conversa", acao: function () { preferencia(c, c.fixada === "S" ? "N" : "S", null); } },
            { icone: c.silenciada === "S" ? "fa-bell-o" : "fa-bell-slash-o", texto: c.silenciada === "S" ? "Ativar avisos" : "Silenciar conversa", acao: function () { preferencia(c, null, c.silenciada === "S" ? "N" : "S"); } },
            grupo || (c.tipo === "CLIENTE" && !portal()) ? { icone: "fa-users", texto: "Participantes", acao: abrirParticipantes } : null,
            grupo && admin ? { icone: "fa-pencil", texto: "Renomear grupo", acao: abrirRenomear } : null,
            grupo && admin ? { icone: "fa-user-plus", texto: "Adicionar pessoas", acao: abrirAdicionar } : null,
            grupo ? { icone: "fa-sign-out", texto: "Sair do grupo", perigo: true, acao: sairDoGrupo } : null,
            podeExcluir ? { icone: "fa-trash-o", texto: "Excluir conversa", perigo: true, acao: excluirConversa } : null
        ]);
    }

    function preferencia(c, fixada, silenciada) {
        acao("PREFERENCIAS", { x02: c.id, x03: fixada || "", x04: silenciada || "" }).then(function () {
            if (portal() && silenciada) {
                c.silenciada = silenciada;   // o portal não recebe a lista com a preferência
            }
            sincronizar(false);
        });
    }

    function dialogo(titulo, corpo, botoes) {
        var fundo = h("div", { cls: "ec-chat-dialogo-fundo" });
        var anterior = document.activeElement;
        function fecharDialogo() {
            fundo.remove();
            document.removeEventListener("keydown", tecla);
            if (anterior && anterior.focus) {
                anterior.focus();
            }
        }
        function tecla(e) {
            if (e.key === "Escape") {
                fecharDialogo();
            }
        }
        var caixa = h("div", { cls: "ec-chat-dialogo", role: "dialog", "aria-modal": "true", "aria-label": titulo }, [
            h("div", { cls: "ec-chat-dialogo-topo" }, [
                h("h2", { text: titulo }),
                botaoIcone("fa-times", "Fechar", fecharDialogo)
            ]),
            h("div", { cls: "ec-chat-dialogo-corpo" }, [corpo]),
            h("div", { cls: "ec-chat-dialogo-botoes" }, (botoes || []).map(function (b) {
                return h("button", {
                    type: "button",
                    cls: "t-Button" + (b.principal ? " t-Button--hot" : ""),
                    onclick: function () { b.acao(fecharDialogo); }
                }, [b.texto]);
            }))
        ]);
        fundo.appendChild(caixa);
        fundo.addEventListener("mousedown", function (e) {
            if (e.target === fundo) {
                fecharDialogo();
            }
        });
        document.addEventListener("keydown", tecla);
        document.body.appendChild(fundo);
        var foco = caixa.querySelector("input, button.ec-chat-pessoa, .ec-chat-dialogo-botoes button");
        if (foco) {
            foco.focus();
        }
        return fecharDialogo;
    }

    // Lista de pessoas da equipe com busca; modo "um" (clique abre) ou "varios" (marcar).
    function seletorPessoas(opcoes) {
        var marcados = {};
        var busca = h("input", { type: "search", cls: "ec-chat-busca ec-chat-busca-pessoas", placeholder: "Buscar por nome ou cargo", "aria-label": "Buscar pessoa" });
        var lista = h("ul", { cls: "ec-chat-pessoas" });
        var timer = null;
        function carregar() {
            acao("USUARIOS", { x02: busca.value }, true).then(function (r) {
                lista.textContent = "";
                var pessoas = (r.usuarios || []).filter(function (u) {
                    return !opcoes.excluir || opcoes.excluir.indexOf(u.usuarioId) < 0;
                });
                if (!pessoas.length) {
                    lista.appendChild(h("li", { cls: "ec-chat-lista-vazia", text: "Ninguém encontrado." }));
                }
                pessoas.forEach(function (u) {
                    var caixa = opcoes.varios ? h("input", { type: "checkbox", tabindex: "-1", "aria-hidden": "true" }) : null;
                    if (caixa) {
                        caixa.checked = !!marcados[u.usuarioId];
                    }
                    var botao = h("button", {
                        type: "button",
                        cls: "ec-chat-pessoa",
                        "aria-pressed": opcoes.varios ? (marcados[u.usuarioId] ? "true" : "false") : null,
                        onclick: function () {
                            if (opcoes.varios) {
                                marcados[u.usuarioId] = !marcados[u.usuarioId];
                                caixa.checked = marcados[u.usuarioId];
                                botao.setAttribute("aria-pressed", marcados[u.usuarioId] ? "true" : "false");
                            } else {
                                opcoes.escolher(u);
                            }
                        }
                    }, [
                        caixa,
                        avatar(u.iniciais, u.usuarioId, u.online, false),
                        h("span", { cls: "ec-chat-item-corpo" }, [
                            h("span", { cls: "ec-chat-item-nome", text: u.nome }),
                            h("span", { cls: "ec-chat-item-previa", text: (u.cargo || (u.perfil || "").toLowerCase()) + (u.online === "S" ? " · online" : "") })
                        ])
                    ]);
                    lista.appendChild(h("li", null, [botao]));
                });
            });
        }
        busca.addEventListener("input", function () {
            clearTimeout(timer);
            timer = setTimeout(carregar, 250);
        });
        carregar();
        return {
            no: h("div", { cls: "ec-chat-seletor" }, [busca, lista]),
            marcados: function () {
                return Object.keys(marcados).filter(function (k) { return marcados[k]; }).map(Number);
            }
        };
    }

    // Clientes do escritório para "Nova conversa > Cliente". Cliente sem
    // ninguém no portal aparece desabilitado, com a explicação.
    function seletorClientes(escolher) {
        var busca = h("input", { type: "search", cls: "ec-chat-busca ec-chat-busca-pessoas", placeholder: "Buscar por nome ou CNPJ", "aria-label": "Buscar cliente" });
        var lista = h("ul", { cls: "ec-chat-pessoas" });
        var timer = null;
        function carregar() {
            acao("CLIENTES", { x02: busca.value }, true).then(function (r) {
                lista.textContent = "";
                var clientes = r.clientes || [];
                if (!clientes.length) {
                    lista.appendChild(h("li", { cls: "ec-chat-lista-vazia", text: "Nenhum cliente ativo encontrado." }));
                }
                clientes.forEach(function (cl) {
                    var semPortal = !(cl.pessoas > 0);
                    var previa = semPortal ? "Sem ninguém com acesso ao portal"
                        : (cl.pessoas === 1 ? "1 pessoa no portal" : cl.pessoas + " pessoas no portal")
                          + (cl.conversaId ? " · conversa aberta" : "") + (cl.online === "S" ? " · online" : "");
                    lista.appendChild(h("li", null, [h("button", {
                        type: "button",
                        cls: "ec-chat-pessoa" + (semPortal ? " is-desabilitada" : ""),
                        "aria-disabled": semPortal ? "true" : null,
                        title: semPortal ? "Cadastre uma pessoa deste cliente com o perfil Cliente para conversar pelo portal." : null,
                        onclick: function () {
                            if (semPortal) {
                                erro("Este cliente ainda não tem ninguém com acesso ao portal. Cadastre uma pessoa do cliente (perfil Cliente) para conversar.");
                                return;
                            }
                            escolher(cl);
                        }
                    }, [
                        avatar(cl.iniciais, cl.clienteId, cl.online, false),
                        h("span", { cls: "ec-chat-item-corpo" }, [
                            h("span", { cls: "ec-chat-item-nome", text: cl.nome }),
                            h("span", { cls: "ec-chat-item-previa", text: previa })
                        ])
                    ])]));
                });
            });
        }
        busca.addEventListener("input", function () {
            clearTimeout(timer);
            timer = setTimeout(carregar, 250);
        });
        carregar();
        return h("div", { cls: "ec-chat-seletor" }, [busca, lista]);
    }

    function abrirNovaConversa() {
        var titulo = h("input", { type: "text", cls: "ec-chat-campo", maxlength: String(C.maxTitulo), placeholder: "Nome do grupo", "aria-label": "Nome do grupo" });
        var fechar = null;
        var direta = seletorPessoas({
            escolher: function (u) {
                acao("ABRIR_DIRETA", { x02: u.usuarioId }).then(function (r) {
                    fechar();
                    abrir(r.conversaId);
                });
            }
        });
        var grupo = seletorPessoas({ varios: true });
        var painelDireta = h("div", null, [direta.no]);
        var painelCliente = h("div", { hidden: true }, [seletorClientes(function (cl) {
            acao("ABRIR_CLIENTE", { x02: cl.clienteId }).then(function (r) {
                fechar();
                abrir(r.conversaId);
            });
        })]);
        var painelGrupo = h("div", { hidden: true }, [titulo, grupo.no]);
        var paineis = [["Conversa", painelDireta], ["Cliente", painelCliente], ["Novo grupo", painelGrupo]];
        var botoes = [];
        var abas = h("div", { cls: "ec-chat-filtros ec-chat-abas", role: "tablist" }, paineis.map(function (a, i) {
            return h("button", {
                type: "button",
                role: "tab",
                cls: "ec-chat-filtro",
                "aria-selected": i === 0 ? "true" : "false",
                onclick: function (e) {
                    paineis.forEach(function (p, j) { p[1].hidden = i !== j; });
                    e.currentTarget.parentNode.querySelectorAll("button").forEach(function (b, j) {
                        b.setAttribute("aria-selected", i === j ? "true" : "false");
                    });
                    // só "Novo grupo" tem botão (Criar grupo); os outros abrem no clique
                    corpo.parentNode.parentNode.querySelector(".ec-chat-dialogo-botoes").hidden = a[1] !== painelGrupo;
                }
            }, [a[0]]);
        }));
        var corpo = h("div", null, [abas, painelDireta, painelCliente, painelGrupo]);
        botoes.push({
            texto: "Criar grupo",
            principal: true,
            acao: function (fecharDialogo) {
                var ids = grupo.marcados();
                if (!titulo.value.trim()) {
                    erro("Dê um nome ao grupo.");
                    titulo.focus();
                    return;
                }
                if (!ids.length) {
                    erro("Escolha pelo menos uma pessoa para o grupo.");
                    return;
                }
                acao("CRIAR_GRUPO", { x02: titulo.value.trim(), f01: ids }).then(function (r) {
                    fecharDialogo();
                    abrir(r.conversaId);
                });
            }
        });
        fechar = dialogo("Nova conversa", corpo, botoes);
        corpo.parentNode.parentNode.querySelector(".ec-chat-dialogo-botoes").hidden = true;
    }

    function abrirParticipantes() {
        var c = S.atual;
        var admin = c.tipo === "GRUPO" && c.papel === "ADMIN";
        var lista = h("ul", { cls: "ec-chat-pessoas" }, [
            h("li", null, [h("div", { cls: "ec-chat-pessoa is-estatica" }, [
                h("span", { cls: "ec-chat-avatar ec-chat-avatar-voce", text: "Eu" }),
                h("span", { cls: "ec-chat-item-corpo" }, [
                    h("span", { cls: "ec-chat-item-nome", text: "Você" }),
                    h("span", { cls: "ec-chat-item-previa", text: c.tipo === "CLIENTE" ? "Equipe do escritório" : (admin ? "Administrador do grupo" : "Membro") })
                ])
            ])])
        ].concat(S.participantes.map(function (p) {
            var acoes = admin ? h("span", { cls: "ec-chat-pessoa-acoes" }, [
                p.papel !== "ADMIN" ? botaoIcone("fa-star-o", "Tornar " + p.nome + " administrador", function () {
                    acao("PROMOVER", { x02: c.id, x03: p.usuarioId }).then(function () {
                        fecharDialogo();
                        sincronizar(false);
                    });
                }) : null,
                botaoIcone("fa-user-times", "Tirar " + p.nome + " do grupo", function () {
                    apex.message.confirm("Tirar " + p.nome + " do grupo?", function (ok) {
                        if (ok) {
                            acao("REMOVER", { x02: c.id, x03: p.usuarioId }).then(function () {
                                fecharDialogo();
                                sincronizar(false);
                            });
                        }
                    });
                })
            ]) : null;
            return h("li", null, [h("div", { cls: "ec-chat-pessoa is-estatica" }, [
                avatar(p.iniciais, p.usuarioId, p.online, false),
                h("span", { cls: "ec-chat-item-corpo" }, [
                    h("span", { cls: "ec-chat-item-nome", text: p.nome }),
                    h("span", { cls: "ec-chat-item-previa", text: (p.papel === "ADMIN" ? "Administrador · " : "") + (p.cargo || "") + (p.online === "S" ? " · online" : "") })
                ]),
                acoes
            ])]);
        })));
        var fecharDialogo = dialogo("Participantes (" + (S.participantes.length + 1) + ")", lista, [
            { texto: "Fechar", acao: function (f) { f(); } }
        ]);
    }

    function abrirRenomear() {
        var c = S.atual;
        var campo = h("input", { type: "text", cls: "ec-chat-campo", maxlength: String(C.maxTitulo), "aria-label": "Nome do grupo" });
        campo.value = c.titulo || "";
        dialogo("Renomear grupo", campo, [
            { texto: "Cancelar", acao: function (f) { f(); } },
            {
                texto: "Salvar",
                principal: true,
                acao: function (f) {
                    acao("RENOMEAR", { x02: c.id, x03: campo.value.trim() }).then(function () {
                        f();
                        sincronizar(false);
                    });
                }
            }
        ]);
    }

    function abrirAdicionar() {
        var c = S.atual;
        var sel = seletorPessoas({ varios: true, excluir: S.participantes.map(function (p) { return p.usuarioId; }) });
        dialogo("Adicionar pessoas", sel.no, [
            { texto: "Cancelar", acao: function (f) { f(); } },
            {
                texto: "Adicionar",
                principal: true,
                acao: function (f) {
                    var ids = sel.marcados();
                    if (!ids.length) {
                        erro("Escolha pelo menos uma pessoa.");
                        return;
                    }
                    acao("ADICIONAR", { x02: c.id, f01: ids }).then(function () {
                        f();
                        sincronizar(false);
                    });
                }
            }
        ]);
    }

    function excluirConversa() {
        var c = S.atual;
        var nome = c.tipo === "GRUPO" ? "o grupo \"" + (c.titulo || "") + "\""
            : (c.tipo === "CLIENTE" ? "a conversa com " + (c.titulo || "o cliente") : "a conversa com " + (c.titulo || "esta pessoa"));
        apex.message.confirm("Excluir " + nome + " para todos? As mensagens e os anexos somem para todo mundo"
            + (c.tipo === "CLIENTE" ? ", inclusive para o cliente" : "") + ", e não dá para desfazer.", function (ok) {
            if (ok) {
                acao("EXCLUIR", { x02: c.id }).then(function () {
                    S.conversas = S.conversas.filter(function (x) { return x.id !== c.id; });
                    fechar();
                    sincronizar(false);
                });
            }
        });
    }

    function sairDoGrupo() {
        var c = S.atual;
        apex.message.confirm("Sair do grupo \"" + (c.titulo || "") + "\"? Você deixa de ver as mensagens.", function (ok) {
            if (ok) {
                acao("SAIR", { x02: c.id }).then(function () {
                    fechar();
                    sincronizar(false);
                });
            }
        });
    }

    // ------------------------------------------------------------------
    // Início
    // ------------------------------------------------------------------
    function iniciar(seletor) {
        raiz = document.querySelector(seletor || "#ecChat");
        if (!raiz) {
            return;
        }
        var d = raiz.dataset;
        C = {
            poll: parseInt(d.poll, 10) || 3000,
            maxTexto: parseInt(d.maxTexto, 10) || 4000,
            maxAnexo: parseInt(d.maxAnexo, 10) || 10485760,
            maxAnexos: parseInt(d.maxAnexos, 10) || 5,
            maxTitulo: parseInt(d.maxTitulo, 10) || 80,
            editarMinutos: parseInt(d.editarMinutos, 10) || 15,
            extensoes: (d.extensoes || "").toLowerCase().split(/[,\s]+/).filter(Boolean),
            urlBaixar: d.urlBaixar || "",
            urlAbrir: d.urlAbrir || "",
            modo: d.modo === "portal" ? "portal" : "equipe",
            admin: d.admin === "S"
        };
        montar();
        raiz.classList.toggle("ec-chat--portal", portal());
        document.addEventListener("visibilitychange", function () {
            if (document.visibilityState === "visible") {
                sincronizar(false);
            } else {
                clearTimeout(S.timer);
            }
        });
        if (portal()) {
            // portal: abre (ou cria) a conversa do próprio cliente
            acao("MINHA_CONVERSA", {}, true).then(function (r) {
                S.atual = { id: r.conversaId, tipo: "CLIENTE", titulo: "", silenciada: "N" };
                abrir(r.conversaId);
            }, function (e) {
                el.vazio.querySelector("p").textContent = e.msg;
            });
            return;
        }
        var m = /conversa=(\d+)/.exec(location.hash);
        if (m) {
            abrir(m[1]);
        } else {
            sincronizar(false);
        }
    }

    return { iniciar: iniciar };
})();
