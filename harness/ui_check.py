#!/usr/bin/env python3
"""UI-, PWA- und Offline-Prüfung für Lector (Playwright, Chromium).

Aufruf:
    python3 harness/ui_check.py --base http://10.120.x.y:3400 \
        [--localhost-base http://localhost:3400] [--shots /tmp/lector-shots] \
        [--save-previews docs]

Prüft:
  * Mobile 320–430 px: kein horizontales Scrollen, keine Überläufer, Inputs >= 16 px,
    Touch-Ziele >= 40 px, overflow-x-Schutz
  * Desktop/Tablet 768–1920 px: kein horizontales Scrollen, :focus-visible
  * PWA: Manifest (Name, start_url, standalone, Icons 192/512/maskable), Icons 200,
    apple-touch/theme-color/viewport-fit, Service Worker (über --localhost-base)
  * Offline (über --localhost-base): Reload ohne Netz zeigt die App-Shell, keine leere Seite
  * Browser-Konsole: keine JS-Fehler, keine 404-Assets
  * Screenshots inkl. docs/preview.png (1440x900) und docs/preview-mobile.png (390x844)
"""
from __future__ import annotations

import argparse
import json
import sys
import urllib.request
from pathlib import Path
from urllib.parse import urljoin

from playwright.sync_api import sync_playwright

MOBILE_WIDTHS = [320, 360, 375, 390, 414, 430]
DESKTOP_WIDTHS = [768, 1024, 1280, 1440, 1920]

passed = 0
failed = 0
warned = 0


def warn(name: str, detail: str = "") -> None:
    global warned
    warned += 1
    print(f"WARN (Upstream): {name}" + (f" – {detail}" if detail else ""))


def check(name: str, cond: bool, detail: str = "") -> bool:
    global passed, failed
    if cond:
        passed += 1
        print(f"PASS: {name}")
    else:
        failed += 1
        print(f"FAIL: {name}" + (f" – {detail}" if detail else ""))
    return cond


def http_status(url: str) -> tuple[int, str]:
    req = urllib.request.Request(url, headers={"User-Agent": "lector-ui-check"})
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            return r.status, r.headers.get("content-type", "")
    except Exception as e:  # noqa: BLE001
        return 0, str(e)


def http_json(url: str):
    with urllib.request.urlopen(url, timeout=15) as r:
        return json.loads(r.read().decode("utf-8", "replace"))


def wait_ready(page, timeout_ms: int = 20000) -> None:
    page.wait_for_load_state("domcontentloaded")
    try:
        page.wait_for_load_state("networkidle", timeout=timeout_ms)
    except Exception:  # noqa: BLE001
        pass
    page.wait_for_timeout(800)


def overflow_check(page) -> list[str]:
    return page.evaluate(
        """() => {
            const vw = window.innerWidth;
            const bad = [];
            const scroller = (el) => {
              let n = el;
              while (n && n !== document.documentElement) {
                const s = getComputedStyle(n);
                if ((s.overflowX === 'auto' || s.overflowX === 'scroll') && n.scrollWidth > n.clientWidth + 2) return true;
                n = n.parentElement;
              }
              return false;
            };
            for (const el of document.querySelectorAll('body *')) {
              const r = el.getBoundingClientRect();
              if (r.width === 0 && r.height === 0) continue;
              if (r.right > vw + 0.5 || r.left < -0.5) {
                const s = getComputedStyle(el);
                if (s.visibility === 'hidden' || s.display === 'none') continue;
                if (scroller(el)) continue;
                bad.push((el.tagName || '?') + '.' + (el.className || '').toString().slice(0, 40) + ' [' + Math.round(r.left) + '..' + Math.round(r.right) + ']');
                if (bad.length >= 6) break;
              }
            }
            return bad;
        }"""
    )


def small_inputs(page) -> list[str]:
    return page.evaluate(
        """() => {
            const out = [];
            for (const el of document.querySelectorAll('input, select, textarea')) {
              const r = el.getBoundingClientRect();
              const s = getComputedStyle(el);
              if (r.width === 0 || r.height === 0 || s.visibility === 'hidden') continue;
              const fs = parseFloat(s.fontSize || '0');
              if (fs < 16) out.push((el.tagName || '?') + ' font=' + fs);
            }
            return out;
        }"""
    )


def small_targets(page) -> list[dict[str, str]]:
    return page.evaluate(
        """() => {
            const out = [];
            for (const el of document.querySelectorAll('button, a, [role="button"]')) {
              const r = el.getBoundingClientRect();
              const s = getComputedStyle(el);
              if (r.width === 0 || r.height === 0 || s.visibility === 'hidden') continue;
              if (r.height < 40 || r.width < 40) {
                const header = el.matches('[data-testid="language-selector"]') ||
                  !!el.querySelector('[data-testid="app-name-label"]');
                const onboarding = location.pathname === '/setup' &&
                  el.matches('fieldset button[aria-pressed]') && r.height >= 38 && r.width >= 40;
                const label = el.getAttribute('aria-label') || el.textContent || el.tagName;
                out.push({kind: header || onboarding ? 'upstream' : 'other', label: label.trim().slice(0, 40) + ' (' + Math.round(r.width) + '×' + Math.round(r.height) + ')'});
              }
            }
            return out;
        }"""
    )


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True, help="LAN-URL der Lector-Web-UI, z. B. http://10.120.x.y:3400")
    ap.add_argument("--localhost-base", default="", help="optional: gleiche UI über localhost-Tunnel (für Service Worker/Offline)")
    ap.add_argument("--shots", default="/tmp/lector-ui-shots")
    ap.add_argument("--save-previews", default="")
    ap.add_argument("--strict-ui", action="store_true", help="auch bekannte Upstream-Hinweise als Fehler werten")
    args = ap.parse_args()

    def upstream_check(name: str, ok: bool, detail: str = "") -> None:
        if ok or args.strict_ui:
            check(name, ok, detail)
        else:
            warn(name, detail)

    base = args.base.rstrip("/")
    shots = Path(args.shots)
    shots.mkdir(parents=True, exist_ok=True)
    previews = Path(args.save_previews) if args.save_previews else None

    # ── PWA per HTTP ─────────────────────────────────────────────────────────
    print("== PWA-Bausteine (HTTP) ==")
    man_url = base + "/manifest.webmanifest"
    man = None
    try:
        man = http_json(man_url)
    except Exception as e:  # noqa: BLE001
        check("Manifest /manifest.webmanifest ladbar", False, str(e))
    if man:
        check("Manifest: name/short_name vorhanden", bool(man.get("name") and man.get("short_name")), str(man)[:120])
        check("Manifest: display=standalone", man.get("display") == "standalone", str(man.get("display")))
        check("Manifest: start_url + scope", bool(man.get("start_url")) and bool(man.get("scope")))
        check("Manifest: theme_color/background_color", bool(man.get("theme_color") and man.get("background_color")))
        icons = man.get("icons") or []
        sizes = {(i.get("sizes"), i.get("purpose", "any")) for i in icons}
        check("Manifest: Icon 192x192", any(s[0] == "192x192" for s in sizes), str(sizes))
        check("Manifest: Icon 512x512", any(s[0] == "512x512" for s in sizes), str(sizes))
        check("Manifest: maskable Icon 512x512", any(s[0] == "512x512" and s[1] == "maskable" for s in sizes), str(sizes))
        for icon in icons:
            src = icon.get("src", "")
            if not src:
                continue
            code, ctype = http_status(urljoin(man_url, src))
            check(f"Icon {src} erreichbar", code == 200 and ctype.startswith("image/"), f"HTTP {code} ({ctype})")
    for path in ("/sw.js", "/icons/icon-192.png", "/icons/icon-512.png"):
        code, ctype = http_status(base + path)
        check(f"{path} → 200", code == 200, f"HTTP {code} ({ctype})")
    code, _ = http_status(base + "/__env.js")
    check("/__env.js → 200", code == 200, f"HTTP {code}")

    with sync_playwright() as p:
        browser = p.chromium.launch()

        # ── Desktop 1440 ────────────────────────────────────────────────────
        print("== Desktop + PWA im Browser ==")
        ctx = browser.new_context(viewport={"width": 1440, "height": 900})
        page = ctx.new_page()
        console_errors: list[str] = []
        failed_requests: list[str] = []
        page.on("console", lambda m: console_errors.append(m.text) if m.type == "error" else None)
        page.on("response", lambda r: failed_requests.append(f"{r.status} {r.url}") if r.status >= 400 else None)
        page.on("pageerror", lambda error: console_errors.append(str(error)))
        landing = page.goto(base + "/", wait_until="domcontentloaded", timeout=30000)
        wait_ready(page)
        page.wait_for_timeout(1500)
        title = page.title()
        check("UI lädt (HTTP 200 und Titel)", bool(landing and landing.ok and title), title)
        check("keine JS-Konsolenfehler", len(console_errors) == 0, "; ".join(console_errors[:3]))
        check("keine 404/5xx-Assets", len(failed_requests) == 0, "; ".join(failed_requests[:4]))
        has_manifest_link = page.evaluate("() => !!document.querySelector('link[rel=\"manifest\"]')")
        check("HTML verlinkt Manifest", has_manifest_link)
        vf = page.evaluate("() => { const m=document.querySelector('meta[name=viewport]'); return m ? m.content : ''; }")
        upstream_check("viewport-fit=cover im HTML-Viewport", "viewport-fit=cover" in vf, vf)
        theme = page.evaluate("() => { const m=document.querySelector('meta[name=theme-color]'); return m ? m.content : ''; }")
        upstream_check("theme-color Meta vorhanden", bool(theme))
        page.screenshot(path=str(shots / "desktop-1440.png"), full_page=False)
        if previews:
            previews.mkdir(parents=True, exist_ok=True)
            page.screenshot(path=str(previews / "preview.png"), full_page=False)
            print(f"(Vorschaubild gespeichert: {previews / 'preview.png'})")

        # Fokus sichtbar (Tab)
        page.keyboard.press("Tab")
        page.keyboard.press("Tab")
        fv = page.evaluate("() => { const el=document.activeElement; if(!el) return ''; const s=getComputedStyle(el); return (s.outlineStyle !== 'none' && parseFloat(s.outlineWidth||'0') > 0) ? 'ok' : (s.boxShadow !== 'none' ? 'ok' : ''); }")
        check(":focus-visible sichtbar (Tab)", fv == "ok", fv)
        ctx.close()

        # ── Desktop/Tablet-Breiten ──────────────────────────────────────────
        print("== Breiten-Check Desktop/Tablet ==")
        for w in DESKTOP_WIDTHS:
            ctx = browser.new_context(viewport={"width": w, "height": 900})
            pg = ctx.new_page()
            pg.goto(base + "/", wait_until="domcontentloaded", timeout=30000)
            wait_ready(pg)
            sw = pg.evaluate("() => ({doc: document.documentElement.scrollWidth, win: window.innerWidth})")
            check(f"{w}px: kein horizontales Scrollen", sw["doc"] <= sw["win"] + 1, str(sw))
            bad = overflow_check(pg)
            check(f"{w}px: keine Überläufer", len(bad) == 0, "; ".join(bad[:3]))
            if w in (768, 1920):
                pg.screenshot(path=str(shots / f"desktop-{w}.png"))
            ctx.close()

        # ── Mobile ──────────────────────────────────────────────────────────
        print("== Mobile 320–430 px ==")
        for w in MOBILE_WIDTHS:
            ctx = browser.new_context(
                viewport={"width": w, "height": 844},
                is_mobile=True,
                has_touch=True,
                device_scale_factor=3,
            )
            pg = ctx.new_page()
            pg.goto(base + "/", wait_until="domcontentloaded", timeout=30000)
            wait_ready(pg)
            dims = pg.evaluate("() => ({doc: document.documentElement.scrollWidth, body: document.body.scrollWidth, win: window.innerWidth})")
            check(f"{w}px: kein horizontales Scrollen", dims["doc"] <= dims["win"] + 1 and dims["body"] <= dims["win"] + 1, str(dims))
            bad = overflow_check(pg)
            check(f"{w}px: keine Überläufer", len(bad) == 0, "; ".join(bad[:3]))
            si = small_inputs(pg)
            check(f"{w}px: Inputs >= 16px", len(si) == 0, "; ".join(si[:4]))
            st = small_targets(pg)
            known = [x["label"] for x in st if x["kind"] == "upstream"]
            unknown = [x["label"] for x in st if x["kind"] == "other"]
            check(f"{w}px: übrige Touch-Ziele >= 40×40px", not unknown, "; ".join(unknown[:4]))
            upstream_check(f"{w}px: bekannte Touch-Ziele in Kopfzeile und Onboarding >= 40×40px", not known, "; ".join(known))
            if w in (320, 390):
                pg.screenshot(path=str(shots / f"mobile-{w}.png"), full_page=False)
            if w == 390 and previews:
                pg.screenshot(path=str(previews / "preview-mobile.png"), full_page=False)
                print(f"(Mobiles Vorschaubild gespeichert: {previews / 'preview-mobile.png'})")
            ctx.close()

        # ── Service Worker + Offline über localhost ─────────────────────────
        if args.localhost_base:
            lb = args.localhost_base.rstrip("/")
            print("== Service Worker + Offline (localhost) ==")
            ctx = browser.new_context(viewport={"width": 390, "height": 844})
            pg = ctx.new_page()
            pg.goto(lb + "/", wait_until="domcontentloaded", timeout=30000)
            wait_ready(pg)
            try:
                pg.wait_for_function(
                    "() => !!navigator.serviceWorker?.controller",
                    timeout=15000,
                )
                check("Service Worker kontrolliert die Seite", True)
            except Exception as e:  # noqa: BLE001
                check("Service Worker kontrolliert die Seite", False, str(e))
            pg.wait_for_timeout(1200)
            ctx.set_offline(True)
            try:
                response = pg.reload(wait_until="domcontentloaded", timeout=20000)
                pg.wait_for_timeout(1500)
                offline_text = pg.evaluate("() => (document.body && document.body.innerText || '').trim()")
                check("Offline-Reload zeigt App-Shell", bool(response and response.ok and response.from_service_worker and len(offline_text) > 10), offline_text[:80])
                pg.screenshot(path=str(shots / "offline-390.png"))
            except Exception as e:  # noqa: BLE001
                check("Offline-Reload zeigt App-Shell (kein leerer Bildschirm)", False, str(e))
            ctx.set_offline(False)
            ctx.close()

        browser.close()

    print(f"\nErgebnis: {passed} bestanden, {failed} fehlgeschlagen, {warned} Upstream-Hinweise")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
