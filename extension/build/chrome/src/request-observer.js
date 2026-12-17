// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Daniel M. German <dmg@turingmachine.org>
// Assisted-by: Claude:claude-opus-5-5
//
// request-observer.js — tell Emacs about the requests that match a
// filter Emacs gives.
//
// Emacs sends OBSERVE_REQUESTS with an observer: an id plus a filter
// (URL match patterns, and optionally request types, a tab, and
// regexps on the initiator, the content type and the URL).  For every
// response whose headers arrive and that matches, the extension sends
// REQUEST_OBSERVED to Emacs with the request's metadata: URL, method,
// type, tab, status, content type and length.  Request and response
// bodies are never read.  UNOBSERVE_REQUESTS removes an observer.
//
// Each observer has its own webRequest listener, registered with its
// URL patterns, so no listener exists while there is no observer.
//
// Chrome's MV3 service worker idles out after about 30 s, and a
// listener added at run time is not called while it is asleep.  So
// while an observer exists the worker calls a cheap extension API
// every 20 s, which resets its idle timer (the keepalive Chrome's
// documentation describes).  Observers are also kept in session
// storage and installed again by `initRequestObserver' when the
// worker starts, in case it was stopped anyway.  Firefox's
// background page is persistent; the same code runs there.
//
// An observer whose events Emacs answers with "unknown-observer" (an
// Emacs restarted since it asked) is removed.

const api = (typeof browser !== "undefined") ? browser : chrome;

const STORE_KEY = "browserGtRequestObservers";
const KEEPALIVE_MS = 20000;

let transport = null;
const installed = new Map();   // observer id → { observer, listener }
let keepaliveTimer = null;

function log(...args) { console.log("[request-observer]", ...args); }

function sessionStore() {
  return api.storage?.session ?? null;
}

async function storedObservers() {
  const store = sessionStore();
  if (!store) return [];
  const stored = await store.get(STORE_KEY);
  return stored[STORE_KEY] || [];
}

async function saveObservers() {
  const store = sessionStore();
  if (!store) return;
  const list = [...installed.values()].map((entry) => entry.observer);
  await store.set({ [STORE_KEY]: list });
}

function updateKeepalive() {
  if (installed.size > 0 && keepaliveTimer === null) {
    keepaliveTimer = setInterval(() => {
      api.runtime.getPlatformInfo().catch(() => {});
    }, KEEPALIVE_MS);
  } else if (installed.size === 0 && keepaliveTimer !== null) {
    clearInterval(keepaliveTimer);
    keepaliveTimer = null;
  }
}

function header(details, name) {
  const found = (details.responseHeaders || [])
    .find((h) => h.name.toLowerCase() === name);
  return found?.value ?? "";
}

function regexpMatches(source, value) {
  return !source || new RegExp(source).test(value || "");
}

function eventFor(observer, details) {
  return {
    observer: observer.id,
    url: details.url,
    method: details.method,
    type: details.type,
    tabId: details.tabId,
    frameId: details.frameId,
    initiator: details.initiator ?? details.originUrl ?? "",
    statusCode: details.statusCode,
    contentType: header(details, "content-type"),
    contentLength: header(details, "content-length"),
    timeStamp: details.timeStamp,
  };
}

function makeListener(observer) {
  return (details) => {
    const event = eventFor(observer, details);
    if (!regexpMatches(observer.initiator, event.initiator)
        || !regexpMatches(observer.contentType, event.contentType)
        || !regexpMatches(observer.url, event.url)) {
      return;
    }
    if (!transport) return;
    transport.sendRequest("REQUEST_OBSERVED", event).then(
      (reply) => {
        if (reply?.status === "unknown-observer") {
          removeObserver(observer.id).catch((e) => log("remove failed:", e));
        }
      },
      (e) => log(`event for ${observer.id} not delivered:`, e?.message ?? e),
    );
  };
}

function install(observer) {
  uninstall(observer.id);
  const filter = { urls: observer.urls };
  if (observer.types) filter.types = observer.types;
  if (typeof observer.tabId === "number") filter.tabId = observer.tabId;
  const listener = makeListener(observer);
  api.webRequest.onHeadersReceived.addListener(listener, filter, ["responseHeaders"]);
  installed.set(observer.id, { observer, listener });
}

function uninstall(id) {
  const entry = installed.get(id);
  if (!entry) return false;
  api.webRequest.onHeadersReceived.removeListener(entry.listener);
  installed.delete(id);
  return true;
}

async function removeObserver(id) {
  const removed = uninstall(id);
  updateKeepalive();
  await saveObservers();
  return removed;
}

function checkObserver(payload) {
  if (!payload || typeof payload.id !== "string" || payload.id === "") {
    throw new Error("observe-requests: payload.id (string) required");
  }
  if (!Array.isArray(payload.urls) || payload.urls.length === 0) {
    throw new Error("observe-requests: payload.urls (array of match patterns) required");
  }
  for (const key of ["initiator", "contentType", "url"]) {
    if (payload[key] !== undefined) new RegExp(payload[key]);   // throws if invalid
  }
  const observer = { id: payload.id, urls: payload.urls };
  for (const key of ["types", "tabId", "initiator", "contentType", "url"]) {
    if (payload[key] !== undefined && payload[key] !== null) observer[key] = payload[key];
  }
  return observer;
}

// { id, urls, types?, tabId?, initiator?, contentType?, url? } → { status, id }.
// An observer with the same id is replaced.
export async function observeRequests(payload) {
  if (!api.webRequest) {
    throw new Error("observe-requests: the webRequest permission is missing");
  }
  const observer = checkObserver(payload);
  install(observer);
  updateKeepalive();
  await saveObservers();
  return { status: "ok", id: observer.id };
}

// { id } → { status, removed }.
export async function unobserveRequests(payload) {
  if (!payload || typeof payload.id !== "string") {
    throw new Error("unobserve-requests: payload.id (string) required");
  }
  return { status: "ok", removed: await removeObserver(payload.id) };
}

// Give the module the transport events go out on, and install the
// observers kept in session storage.
export async function initRequestObserver(theTransport) {
  transport = theTransport;
  if (!api.webRequest) return;
  try {
    for (const observer of await storedObservers()) install(observer);
    updateKeepalive();
  } catch (e) {
    log("restoring observers failed:", e);
  }
}
