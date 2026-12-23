// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Daniel M. German <dmg@turingmachine.org>
// Assisted-by: Claude:claude-opus-4-7
// Assisted-by: Claude:claude-opus-5-5
//
// consent.js — per-tab, per-site consent gate for requests that act on
// a page (code eval, reload, loading a URL).
//
// Threat model: anything that can connect to ws://127.0.0.1:9130 can
// send EVAL_IN_ACTIVE_TAB requests and run JavaScript with full access
// to cookies, localStorage, and authenticated session state of the
// active tab.  We don't want any process — including a compromised
// Emacs — to silently exfiltrate sensitive data.
//
// A grant covers one SITE in one TAB.  A site is the page's origin
// (scheme, host and port: https://www.netflix.com), so a grant given on
// one site never covers another site the tab moves to — by a link, a
// redirect, the user typing a URL, or Emacs loading one.  A tab can
// hold grants for several sites; every gate checks the site of the
// page the tab shows *now*.  Leaving a site keeps its grant (coming
// back works while it lasts); closing the tab drops all of them.
//
// Gate: the first EVAL_IN_ACTIVE_TAB request on a site without a grant
// paints an in-page overlay with a code preview and four buttons:
//   - Deny             → return an error to Emacs.
//   - Allow once       → execute this request, prompt again next time.
//   - Allow 1 hour     → execute now AND remember this site for 1 hour
//                        (or until the tab closes, whichever is first).
//   - Allow this tab   → execute now AND remember this site until the
//                        tab closes.
// NAVIGATE_TAB to a URL asks the same way (in the page the tab shows)
// unless both the current site and the URL's site have a grant; the
// grant it stores is for the URL's site.
//
// Grants are stored in storage.session as a map keyed by tab id, then
// by site:
//
//   { "<tabId>": { "<site>": { expiry: <ms-since-epoch> | null } } }
//
// expiry === null  →  no time limit; dies when the tab closes.
// expiry: number   →  expires at that wall-clock time.
//
// Session storage survives service-worker shutdowns but clears on
// browser restart.  core.js wipes a tab's entry on tabs.onRemoved.
// Expired entries are harmless (every gate checks `expiry > now`).
// An entry in the older per-tab shape ({ expiry } with no site) is
// read as no grant, so a grant from before the upgrade must be given
// again.

import { executeInTab } from "./executor.js";
import { safeTabsCall, staleTabMessage } from "./stale-tab.js";

const CONSENT_KEY        = "consentByTab";
const CODE_PREVIEW_CHARS = 800;
const CONSENT_TIMEOUT_MS = 30000;  // 30s, then treat as deny
const ONE_HOUR_MS        = 60 * 60 * 1000;

const api = (typeof browser !== "undefined") ? browser : chrome;

// ── Sites ────────────────────────────────────────────────────────────────────

/**
 * The site a grant for URL covers: its origin, or "file://" for local
 * files (whose origin is opaque).  null when URL has no site a grant
 * can name (about:, data:, an unparsable string).  The overlay computes
 * the same value from `location' in the page; keep the two in step.
 */
export function siteOf(url) {
  let u;
  try { u = new URL(url); } catch { return null; }
  if (u.protocol === "file:") return "file://";
  if (u.origin && u.origin !== "null") return u.origin;
  return null;
}

async function tabSite(tabId) {
  try {
    const tab = await api.tabs.get(tabId);
    return siteOf(tab?.url ?? "");
  } catch {
    void api.runtime.lastError;
    return null;
  }
}

// ── Persistence ──────────────────────────────────────────────────────────────

async function loadMap() {
  const stored = await api.storage.session.get([CONSENT_KEY]);
  return stored[CONSENT_KEY] ?? {};
}

async function saveMap(map) {
  await api.storage.session.set({ [CONSENT_KEY]: map });
}

function isLive(grant) {
  if (!grant || typeof grant !== "object") return false;
  if (grant.expiry == null) return true;
  return grant.expiry > Date.now();
}

// A tab's grants by site.  The older shape ({ expiry } per tab) has no
// site, so it grants nothing.
function tabGrants(map, tabId) {
  const entry = map[tabId];
  if (!entry || typeof entry !== "object" || "expiry" in entry) return {};
  return entry;
}

function liveSites(grants) {
  return Object.entries(grants)
    .filter(([, grant]) => isLive(grant))
    .map(([site, grant]) => ({ site, expiry: grant.expiry }))
    .sort((a, b) => a.site.localeCompare(b.site));
}

// ── Public state queries ────────────────────────────────────────────────────

/** Whether TAB has a live grant for SITE (default: the site it shows). */
export async function tabHasConsent(tabId, site) {
  const s = site === undefined ? await tabSite(tabId) : site;
  if (!s) return false;
  return isLive(tabGrants(await loadMap(), tabId)[s]);
}

/**
 * The tab's consent, for the popup:
 *   { site, state: "granted" | "absent", expiry, sites: [{site, expiry}] }
 * SITE is the site the tab shows (null on internal pages), STATE and
 * EXPIRY describe its grant, SITES lists every live grant of the tab.
 */
export async function getTabConsent(tabId) {
  const site   = await tabSite(tabId);
  const sites  = liveSites(tabGrants(await loadMap(), tabId));
  const here   = sites.find((g) => g.site === site);
  return here
    ? { site, state: "granted", expiry: here.expiry, sites }
    : { site, state: "absent",  expiry: null,        sites };
}

/** Every tab with a live grant: [{ tabId, sites: [{site, expiry}] }]. */
export async function listTabConsents() {
  const map = await loadMap();
  return Object.keys(map)
    .map((id) => ({ tabId: Number(id), sites: liveSites(tabGrants(map, id)) }))
    .filter((t) => t.sites.length > 0);
}

/**
 * Grant SITE (default: the site the tab shows) in a tab.
 *   durationMs = 0 (or null/undefined)  →  no expiry; lives until tab close.
 *   durationMs > 0                      →  expires at now + durationMs.
 */
export async function rememberTabConsent(tabId, durationMs, site) {
  const s = site === undefined ? await tabSite(tabId) : site;
  if (!s) throw new Error("this page has no site a permission can name");
  const map = await loadMap();
  const grant = { expiry: durationMs > 0 ? Date.now() + durationMs : null };
  await saveMap({ ...map, [tabId]: { ...tabGrants(map, tabId), [s]: grant } });
}

/** Drop SITE's grant in a tab, or all of the tab's grants without SITE. */
export async function forgetTabConsent(tabId, site) {
  const map = await loadMap();
  if (!(tabId in map)) return;
  const { [tabId]: entry, ...others } = map;
  if (site === undefined) {
    await saveMap(others);
    return;
  }
  const { [site]: _dropped, ...kept } = tabGrants({ [tabId]: entry }, tabId);
  await saveMap(Object.keys(kept).length ? { ...others, [tabId]: kept } : others);
}

// ── Overlay ──────────────────────────────────────────────────────────────────
//
// The overlay function below runs INSIDE THE PAGE via
// chrome.scripting.executeScript.  It must be self-contained: no closures
// from this module, no imports, no `chrome.*` calls (the page context
// doesn't have them).  Arguments come in via the `args` parameter.
//
// SPEC is { title, lines: [string], code: string | null, scope }.
// It resolves to { choice, site }: SITE is the page's own site,
// computed as siteOf() does, so the caller can tell that the page it
// asked about is still the one the user answered on.

function showConsentOverlay(spec, timeoutMs) {
  const pageSite = location.protocol === "file:"
        ? "file://"
        : (location.origin && location.origin !== "null" ? location.origin : null);
  return new Promise((resolve) => {
    document.getElementById("__browser-gt-consent")?.remove();

    const overlay = document.createElement("div");
    overlay.id = "__browser-gt-consent";
    overlay.style.cssText = [
      "position: fixed",
      "top: 12px",
      "right: 12px",
      "z-index: 2147483647",
      "max-width: 480px",
      "background: #ffffff",
      "color: #1a1a1a",
      "border: 2px solid #2a8a2a",
      "border-radius: 10px",
      "padding: 14px 16px",
      "box-shadow: 0 8px 32px rgba(0,0,0,0.25)",
      "font-family: system-ui, -apple-system, sans-serif",
      "font-size: 13px",
      "line-height: 1.45",
    ].join(";");

    const title = document.createElement("div");
    title.textContent = spec.title;
    title.style.cssText = "font-weight: 600; margin-bottom: 6px;";
    overlay.appendChild(title);

    for (const text of spec.lines) {
      const line = document.createElement("div");
      line.textContent = text;
      line.style.cssText = "color: #333; font-size: 12px; margin-bottom: 6px;"
        + " word-break: break-all;";
      overlay.appendChild(line);
    }

    if (spec.code != null) {
      const pre = document.createElement("pre");
      pre.textContent = spec.code;
      pre.style.cssText = [
        "background: #f4f4f4",
        "border: 1px solid #ddd",
        "border-radius: 4px",
        "padding: 8px",
        "margin: 4px 0 8px 0",
        "max-height: 140px",
        "overflow: auto",
        "font-family: ui-monospace, Menlo, monospace",
        "font-size: 11px",
        "white-space: pre-wrap",
        "word-break: break-all",
        "color: #1a1a1a",
      ].join(";");
      overlay.appendChild(pre);
    }

    const scope = document.createElement("div");
    scope.textContent = spec.scope;
    scope.style.cssText = "color: #666; font-size: 11px; margin-bottom: 10px;";
    overlay.appendChild(scope);

    const row = document.createElement("div");
    row.style.cssText = "display: flex; gap: 6px; justify-content: flex-end; flex-wrap: wrap;";

    const mkBtn = (label, value, bg, fg) => {
      const btn = document.createElement("button");
      btn.textContent = label;
      btn.style.cssText = [
        "padding: 6px 10px",
        "font-size: 12px",
        "border: 1px solid #aaa",
        "border-radius: 4px",
        "background: " + bg,
        "color: " + fg,
        "cursor: pointer",
      ].join(";");
      btn.addEventListener("click", () => {
        clearTimeout(killTimer);
        overlay.remove();
        resolve({ choice: value, site: pageSite });
      });
      return btn;
    };

    row.appendChild(mkBtn("Deny",           "deny", "#c33",     "#fff"));
    row.appendChild(mkBtn("Allow once",     "once", "#f4f4f4",  "#222"));
    row.appendChild(mkBtn("Allow 1 hour",   "hour", "#fff4d9",  "#222"));
    row.appendChild(mkBtn("Allow this tab", "tab",  "#dceedb",  "#222"));
    overlay.appendChild(row);

    overlay.addEventListener("keydown", (e) => e.stopPropagation(), true);
    (document.body || document.documentElement).appendChild(overlay);

    const killTimer = setTimeout(() => {
      overlay.remove();
      resolve({ choice: "deny", site: pageSite });
    }, timeoutMs);
  });
}

// ── Prompt orchestration ─────────────────────────────────────────────────────

// Show SPEC in the page TABID shows and return the user's choice.  The
// page must still be on EXPECTEDSITE when the user answers: an answer
// given on another page (the tab navigated while the overlay was
// being shown) is not consent to EXPECTEDSITE, and is refused.
async function askConsent(tabId, spec, expectedSite) {
  let answer;
  try {
    answer = await safeTabsCall(
      () => executeInTab({
        tabId,
        func: showConsentOverlay,
        args: [spec, CONSENT_TIMEOUT_MS],
      }),
      `consent overlay in tab ${tabId}`,
      tabId);
  } catch (e) {
    // A closed tab is not an unscriptable page; do not relabel it as one.
    if (staleTabMessage(e, tabId)) throw e;
    throw new Error(
      `consent prompt could not be shown (${e?.message ?? e}); ` +
      `internal and store-managed pages cannot be evaluated`,
    );
  }
  if (!answer || typeof answer !== "object") return "deny";
  if (answer.site !== expectedSite) {
    throw new Error(
      `the tab changed site while asking for consent (asked for ${expectedSite}, ` +
      `answered on ${answer.site}); try again`);
  }
  return answer.choice;
}

// Store what CHOICE grants for SITE.  "once" stores nothing.
async function applyChoice(tabId, choice, site) {
  switch (choice) {
    case "deny":
    case undefined:
      throw new Error("Permission denied by user");
    case "once":
      return;
    case "hour":
      await rememberTabConsent(tabId, ONE_HOUR_MS, site);
      return;
    case "tab":
      await rememberTabConsent(tabId, 0, site);         // null expiry
      return;
    default:
      throw new Error(`unexpected consent answer: ${choice}`);
  }
}

// ── Public gates ─────────────────────────────────────────────────────────────

/**
 * Gate for code eval: return once the site TABID shows may run CODE.
 * Returns the site the consent covers; throws on deny or timeout.
 */
export async function ensureConsent(tabId, code) {
  const site = await tabSite(tabId);
  if (site && await tabHasConsent(tabId, site)) return site;
  const preview = code.length > CODE_PREVIEW_CHARS
        ? code.slice(0, CODE_PREVIEW_CHARS) + "\n…"
        : code;
  const choice = await askConsent(tabId, {
    title: "Emacs wants to evaluate JavaScript on this page",
    lines: [site ?? "(this page has no site)"],
    code:  preview,
    scope: `Allowing covers ${site ?? "this page"} in this tab only.`,
  }, site);
  if (!site && choice !== "deny") {
    throw new Error("this page has no site a permission can name");
  }
  await applyChoice(tabId, choice, site);
  return site;
}

/**
 * Gate for NAVIGATE_TAB: return once Emacs may load URL in TABID.
 * It may when the site the tab shows and URL's site both have a grant
 * (leaving a page discards its state, as a reload does).  Otherwise
 * the overlay, shown on the current page, says why it asks; allowing
 * grants URL's site.  Only http(s) URLs can be loaded.
 */
export async function ensureNavigateConsent(tabId, url) {
  let parsed;
  try { parsed = new URL(url); } catch {
    throw new Error(`not a URL: ${JSON.stringify(url)}`);
  }
  if (parsed.protocol !== "https:" && parsed.protocol !== "http:") {
    throw new Error(`only http and https URLs can be loaded in a tab, not ${parsed.protocol}`);
  }
  const target  = siteOf(parsed.href);
  const current = await tabSite(tabId);
  const currentOk = current !== null && await tabHasConsent(tabId, current);
  const targetOk  = await tabHasConsent(tabId, target);
  if (currentOk && targetOk) return;

  const reasons = [
    ...(currentOk ? [] : [
      current === null
        ? "This page has no site a permission can name, and loading replaces it."
        : `This page's site, ${current}, has no permission in this tab, and loading replaces it.`,
    ]),
    ...(targetOk || target === current ? [] : [
      `${target} has no permission in this tab.`,
    ]),
  ];
  const choice = await askConsent(tabId, {
    title: "Emacs wants to load a page in this tab",
    lines: [`Load: ${parsed.href}`, ...reasons],
    code:  null,
    scope: `Allowing lets Emacs load it; 1 hour or this tab also lets `
         + `Emacs act on ${target} in this tab.`,
  }, current);
  await applyChoice(tabId, choice, target);
}

// ── Public grant helper (used by the popup) ─────────────────────────────────

export const CONSENT_DURATIONS = {
  hour:    ONE_HOUR_MS,
  tab:     0,
};
