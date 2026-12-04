/*
 * Ecloud - selo de mensagens não lidas do chat (docs/13-chat-interno.md).
 *
 * Carregado em todas as páginas (application.apx). Só faz polling quando a
 * página global desenha o marcador #ecChatSelo (equipe do escritório ou pessoa
 * do portal, fora das páginas do chat 150 e 136): a cada 20 s chama CHAT_SINCRONIZAR sem conversa e sem lista,
 * o que registra a presença, marca as mensagens como entregues e devolve o
 * total de não lidas. Com a aba oculta o polling para; ao voltar, roda na hora.
 *
 * window.ecChatSelo.atualizar(n) também é usado pelo chat.js nas páginas 150 e 136.
 */
(function () {
    "use strict";

    var tituloOriginal = null;

    // Link do menu lateral para o chat: "Chat" da equipe (alias CHAT, página 150)
    // ou "Mensagens" do portal (alias MENSAGENS, página 136).
    function linksDoChat() {
        var todos = document.querySelectorAll(".t-TreeNav a[href], .t-NavigationBar a[href], .a-TreeView a[href]");
        var achados = [];
        for (var i = 0; i < todos.length; i++) {
            var h = todos[i].getAttribute("href") || "";
            if (/\/(chat|mensagens)(\?|$|#)|:(CHAT|MENSAGENS):|:(150|136):/i.test(h)) {
                achados.push(todos[i]);
            }
        }
        return achados;
    }

    function atualizar(n) {
        n = Math.max(parseInt(n, 10) || 0, 0);
        var texto = n > 99 ? "99+" : String(n);
        linksDoChat().forEach(function (a) {
            var selo = a.querySelector(".ec-chat-selo");
            if (!selo) {
                selo = document.createElement("span");
                selo.className = "ec-chat-selo";
                selo.setAttribute("aria-live", "polite");
                (a.querySelector(".a-TreeView-label") || a).appendChild(selo);
            }
            selo.textContent = n > 0 ? texto : "";
            selo.hidden = n === 0;
            selo.setAttribute("aria-label", n === 1 ? "1 mensagem não lida" : n + " mensagens não lidas");
        });
        // Título da aba com o total, como nos apps de mensagem: "(3) Painel".
        if (tituloOriginal === null) {
            tituloOriginal = document.title.replace(/^\(\d+\+?\)\s*/, "");
        }
        document.title = n > 0 ? "(" + texto + ") " + tituloOriginal : tituloOriginal;
    }

    window.ecChatSelo = { atualizar: atualizar };

    function iniciar() {
        var marcador = document.getElementById("ecChatSelo");
        if (!marcador || !window.apex || !apex.server) {
            return;
        }
        var intervalo = parseInt(marcador.getAttribute("data-poll"), 10) || 20000;
        var timer = null;
        var emCurso = false;

        function agendar() {
            clearTimeout(timer);
            if (document.visibilityState !== "hidden") {
                timer = setTimeout(rodar, intervalo);
            }
        }

        function rodar() {
            if (emCurso) {
                return;
            }
            emCurso = true;
            apex.server.process("CHAT_SINCRONIZAR", {
                x01: "",
                x02: "0",
                x03: "N",
                x04: "N"
            }, { loadingIndicator: null, queue: { name: "ecChatSelo", action: "replace" } })
                .done(function (r) {
                    if (r && typeof r.naoLidas !== "undefined") {
                        atualizar(r.naoLidas);
                    }
                })
                .always(function () {
                    emCurso = false;
                    agendar();
                });
        }

        document.addEventListener("visibilitychange", function () {
            if (document.visibilityState === "visible") {
                rodar();
            } else {
                clearTimeout(timer);
            }
        });
        rodar();
    }

    if (document.readyState === "loading") {
        document.addEventListener("DOMContentLoaded", iniciar);
    } else {
        iniciar();
    }
})();
