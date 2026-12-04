/*
 * Página 160 – Ajuda: busca nos tópicos, índice que acompanha a rolagem e
 * botão Imprimir. Sem dependência além do navegador; iniciado pela página com
 * ecAjuda.iniciar().
 */
window.ecAjuda = (function () {
    "use strict";

    function normalizar(texto) {
        return (texto || "").toLowerCase().normalize("NFD").replace(/[̀-ͯ]/g, "");
    }

    function iniciarBloco(raiz) {
        var busca = raiz.querySelector(".ec-ajuda-busca");
        var secoes = Array.prototype.slice.call(raiz.querySelectorAll(".ec-ajuda-secao"));
        var links = Array.prototype.slice.call(raiz.querySelectorAll(".ec-ajuda-indice a"));
        var nada = raiz.querySelector(".ec-ajuda-nada");
        var imprimir = raiz.querySelector(".ec-ajuda-imprimir");
        var porId = {};

        links.forEach(function (a) {
            porId[a.getAttribute("href").slice(1)] = a;
        });

        // Busca: esconde os tópicos sem o termo (sem acento e sem maiúsculas)
        // e abre as perguntas frequentes que contêm o termo.
        if (busca) {
            busca.addEventListener("input", function () {
                var termo = normalizar(busca.value.trim());
                var visiveis = 0;
                secoes.forEach(function (s) {
                    var ok = !termo || normalizar(s.textContent).indexOf(termo) >= 0;
                    s.hidden = !ok;
                    if (porId[s.id]) {
                        porId[s.id].parentNode.classList.toggle("is-oculto", !ok);
                    }
                    if (ok) {
                        visiveis++;
                    }
                    s.querySelectorAll("details").forEach(function (d) {
                        d.open = !!termo && normalizar(d.textContent).indexOf(termo) >= 0;
                    });
                });
                if (nada) {
                    nada.hidden = visiveis > 0;
                }
            });
        }

        // Índice: destaca o tópico que está na tela.
        if ("IntersectionObserver" in window) {
            var obs = new IntersectionObserver(function (entradas) {
                entradas.forEach(function (e) {
                    if (e.isIntersecting && porId[e.target.id]) {
                        links.forEach(function (a) { a.classList.remove("is-ativo"); });
                        porId[e.target.id].classList.add("is-ativo");
                    }
                });
            }, { rootMargin: "-80px 0px -70% 0px" });
            secoes.forEach(function (s) { obs.observe(s); });
        }

        if (imprimir) {
            imprimir.addEventListener("click", function () {
                raiz.querySelectorAll("details").forEach(function (d) { d.open = true; });
                window.print();
            });
        }
    }

    return {
        iniciar: function () {
            document.querySelectorAll(".ec-ajuda").forEach(iniciarBloco);
        }
    };
})();
