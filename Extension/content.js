// ytclean: ссылки youtube из safari открываются в приложении.
// переподписанному youtube ios не отдаёт universal links, поэтому страница youtube.com / m.youtube.com / youtu.be
// переводится на схему youtube://, которую приложение открывает само. шортсы открываются как обычные видео.
(() => {
    const hosts = new Set(["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"]);
    const video_id = /^[A-Za-z0-9_-]{11}$/;
    const junk = new Set(["si", "pp", "feature", "app", "v"]); // метки «поделиться» и сам id видео

    function app_url(location) {
        const host = location.hostname.toLowerCase();
        if (!hosts.has(host)) return null;
        const parts = location.pathname.split("/").filter(Boolean);
        const params = new URLSearchParams(location.search);
        const [first = "", second = ""] = parts;

        let video = null;
        if (host === "youtu.be") video = first;
        else if (first === "watch") video = params.get("v");
        else if (["shorts", "live", "embed", "v"].includes(first)) video = second;
        else if (first === "playlist") {
            const list = params.get("list");
            return list ? "youtube://playlist?list=" + encodeURIComponent(list) : null;
        } else if (first.startsWith("@")) return "youtube://" + first;
        else if (["channel", "c", "user"].includes(first) && second) return `youtube://${first}/${second}`;
        else return null;

        if (!video_id.test(video || "")) return null;
        const rest = new URLSearchParams();
        for (const [key, value] of params) if (!junk.has(key)) rest.append(key, value); // t=, list=, index=
        const query = rest.toString();
        return "youtube://watch?v=" + video + (query ? "&" + query : "");
    }

    // m.youtube.com — одностраничный сайт: адрес меняется без перезагрузки, поэтому проверяем его периодически.
    // один и тот же адрес не открываем дважды: если в окне «открыть в youtube?» нажали «отменить», страница остаётся
    let last = null;
    function check() {
        const href = window.location.href;
        if (href === last) return;
        last = href;
        const target = app_url(window.location);
        if (target) window.location.href = target;
    }

    check();
    window.addEventListener("popstate", check);
    document.addEventListener("yt-navigate-finish", check);
    setInterval(check, 700);
})();
