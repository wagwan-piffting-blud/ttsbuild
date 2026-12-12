// The "Updates…" button and dialog of every engine's GUI, injected by
// gui_update.rs as the main window's initialization script: the version, the
// check at launch (at most once a day, off with the checkbox) and "Check Now".
// The checks, and the questions a new release raises, run in Rust.
(() => {
    const AUTO = "ttsbuild.updates.auto";
    const LAST = "ttsbuild.updates.last";
    const DAY = 24 * 60 * 60 * 1000;

    function start() {
        const invoke = window.__TAURI__?.core?.invoke;
        const anchor = document.getElementById("defaultsBtn");
        if (!invoke || !anchor || document.getElementById("updatesBtn")) {
            return;
        }

        const btn = document.createElement("button");
        btn.type = "button";
        btn.id = "updatesBtn";
        btn.textContent = "Updates…";
        anchor.after(btn);

        const d = document.createElement("dialog");
        d.id = "updates";
        d.setAttribute("aria-labelledby", "updatesTitle");
        d.innerHTML = `<form method="dialog">
            <h2 id="updatesTitle">Updates</h2>
            <p id="updatesVersion"></p>
            <p><label><input type="checkbox" id="updatesAuto"> Look for a new release at launch, once a day</label></p>
            <p id="updatesStatus" role="status" aria-live="polite"></p>
            <div class="bar">
                <span class="grow"></span>
                <button value="close">Close</button>
                <button type="button" id="updatesNow" class="primary">Check Now</button>
            </div>
        </form>`;
        document.body.append(d);
        const $ = (id) => document.getElementById(id);

        invoke("update_info").then((info) => {
            const auto = info.release && localStorage.getItem(AUTO) !== "off";
            $("updatesVersion").textContent = !info.release
                ? `This is ${info.name} ${info.version}, not a release build: it does not update itself.`
                : info.install
                ? `This is ${info.name} ${info.version}.`
                : `This is ${info.name} ${info.version}. This copy cannot replace itself; a new release is offered with its download page.`;
            $("updatesAuto").checked = auto;
            $("updatesAuto").disabled = !info.release;
            $("updatesNow").disabled = !info.release;
            if (auto && Date.now() - Number(localStorage.getItem(LAST) || 0) > DAY) {
                localStorage.setItem(LAST, String(Date.now()));
                invoke("update_check").catch(() => {});
            }
        });

        $("updatesAuto").addEventListener("change", (e) => {
            localStorage.setItem(AUTO, e.target.checked ? "on" : "off");
        });
        btn.addEventListener("click", () => {
            $("updatesStatus").textContent = "";
            d.showModal();
        });
        $("updatesNow").addEventListener("click", async () => {
            $("updatesNow").disabled = true;
            $("updatesStatus").textContent = "Checking…";
            try {
                $("updatesStatus").textContent = await invoke("update_check");
            } catch (e) {
                $("updatesStatus").textContent = String(e);
            } finally {
                $("updatesNow").disabled = false;
            }
        });
    }

    if (document.readyState === "loading") {
        document.addEventListener("DOMContentLoaded", start);
    } else {
        start();
    }
})();
