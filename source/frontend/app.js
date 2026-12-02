// Static frontend: Cognito login (code + PKCE) and the to-do UI.
(() => {
  "use strict";

  const cfg = window.APP_CONFIG;
  const TOKENS_KEY = "todo.tokens";
  const PKCE_KEY = "todo.pkce";

  const $ = (id) => document.getElementById(id);
  const state = { items: [], filter: "", nextToken: null };

  let toastTimer;
  function toast(message, isError = false) {
    const el = $("toast");
    el.textContent = message;
    el.className = "toast" + (isError ? " error" : "");
    el.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => (el.hidden = true), 3500);
  }

  function today() {
    const d = new Date();
    return new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().slice(0, 10);
  }

  function base64url(bytes) {
    let s = "";
    bytes.forEach((b) => (s += String.fromCharCode(b)));
    return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  }

  function randomString(len = 64) {
    return base64url(crypto.getRandomValues(new Uint8Array(len)));
  }

  async function sha256(text) {
    const data = new TextEncoder().encode(text);
    return new Uint8Array(await crypto.subtle.digest("SHA-256", data));
  }

  async function login() {
    const verifier = randomString();
    const stateParam = randomString(16);
    sessionStorage.setItem(PKCE_KEY, JSON.stringify({ verifier, state: stateParam }));
    const params = new URLSearchParams({
      response_type: "code",
      client_id: cfg.clientId,
      redirect_uri: cfg.redirectUri,
      scope: "openid email",
      code_challenge_method: "S256",
      code_challenge: base64url(await sha256(verifier)),
      state: stateParam,
    });
    window.location.assign(`${cfg.cognitoDomain}/oauth2/authorize?${params}`);
  }

  function logout() {
    sessionStorage.removeItem(TOKENS_KEY);
    const params = new URLSearchParams({ client_id: cfg.clientId, logout_uri: cfg.redirectUri });
    window.location.assign(`${cfg.cognitoDomain}/logout?${params}`);
  }

  async function tokenRequest(body) {
    const res = await fetch(`${cfg.cognitoDomain}/oauth2/token`, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ client_id: cfg.clientId, ...body }),
    });
    if (!res.ok) throw new Error(`Token request failed (${res.status})`);
    const t = await res.json();
    return { ...t, expires_at: Date.now() + (t.expires_in - 60) * 1000 };
  }

  async function handleRedirect() {
    const url = new URL(window.location.href);
    const code = url.searchParams.get("code");
    const returnedState = url.searchParams.get("state");
    const error = url.searchParams.get("error_description") || url.searchParams.get("error");
    if (!code && !error) return;

    window.history.replaceState({}, document.title, url.pathname);
    if (error) throw new Error(error);

    const pkce = JSON.parse(sessionStorage.getItem(PKCE_KEY) || "{}");
    sessionStorage.removeItem(PKCE_KEY);
    if (!pkce.verifier || pkce.state !== returnedState) throw new Error("Sign-in state mismatch, please try again");

    const tokens = await tokenRequest({
      grant_type: "authorization_code",
      code,
      redirect_uri: cfg.redirectUri,
      code_verifier: pkce.verifier,
    });
    sessionStorage.setItem(TOKENS_KEY, JSON.stringify(tokens));
  }

  function storedTokens() {
    try {
      return JSON.parse(sessionStorage.getItem(TOKENS_KEY));
    } catch {
      return null;
    }
  }

  async function idToken() {
    let tokens = storedTokens();
    if (!tokens) return null;
    if (Date.now() >= tokens.expires_at) {
      if (!tokens.refresh_token) return null;
      try {
        const fresh = await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token });
        tokens = { ...fresh, refresh_token: tokens.refresh_token };
        sessionStorage.setItem(TOKENS_KEY, JSON.stringify(tokens));
      } catch {
        sessionStorage.removeItem(TOKENS_KEY);
        return null;
      }
    }
    return tokens.id_token;
  }

  function claims(jwt) {
    try {
      const payload = jwt.split(".")[1].replace(/-/g, "+").replace(/_/g, "/");
      return JSON.parse(decodeURIComponent(escape(atob(payload))));
    } catch {
      return {};
    }
  }

  async function api(method, path, body) {
    const token = await idToken();
    if (!token) {
      render();
      throw new Error("Your session expired, please sign in again");
    }
    const res = await fetch(`${cfg.apiBaseUrl}${path}`, {
      method,
      headers: { Authorization: token, ...(body ? { "Content-Type": "application/json" } : {}) },
      body: body ? JSON.stringify(body) : undefined,
    });
    if (res.status === 204) return null;
    const data = await res.json().catch(() => ({}));
    if (!res.ok) {
      if (res.status === 403 && !data.message) throw new Error("Blocked by AWS WAF or not authorised (403)");
      if (res.status === 429) throw new Error("Too many requests - slow down (429)");
      throw new Error(data.message || `Request failed (${res.status})`);
    }
    return data;
  }

  function itemEl(t) {
    const li = document.createElement("li");
    li.className = "item" + (t.status === "DONE" ? " done" : "");

    const cb = document.createElement("input");
    cb.type = "checkbox";
    cb.checked = t.status === "DONE";
    cb.title = cb.checked ? "Mark as open" : "Mark as done";
    cb.addEventListener("change", () => update(t, { status: cb.checked ? "DONE" : "OPEN" }));

    const body = document.createElement("div");
    const title = document.createElement("div");
    title.className = "title";
    title.textContent = t.title;
    body.appendChild(title);
    if (t.description) {
      const d = document.createElement("div");
      d.className = "desc";
      d.textContent = t.description;
      body.appendChild(d);
    }
    const meta = document.createElement("div");
    meta.className = "meta";
    const prio = document.createElement("span");
    prio.className = `badge ${t.priority}`;
    prio.textContent = t.priority.toLowerCase();
    meta.appendChild(prio);
    if (t.dueDate) {
      const due = document.createElement("span");
      const overdue = t.status !== "DONE" && t.dueDate < today();
      due.className = "badge" + (overdue ? " overdue" : "");
      due.textContent = (overdue ? "overdue · " : "due ") + t.dueDate;
      meta.appendChild(due);
    }
    body.appendChild(meta);

    const actions = document.createElement("div");
    actions.className = "actions";
    const edit = document.createElement("button");
    edit.className = "icon-btn";
    edit.title = "Rename";
    edit.textContent = "✎";
    edit.addEventListener("click", () => {
      const next = prompt("New title", t.title);
      if (next && next.trim() && next.trim() !== t.title) update(t, { title: next.trim() });
    });
    const del = document.createElement("button");
    del.className = "icon-btn del";
    del.title = "Delete";
    del.textContent = "✕";
    del.addEventListener("click", () => remove(t));
    actions.append(edit, del);

    li.append(cb, body, actions);
    return li;
  }

  function renderList() {
    const visible = state.items
      .filter((t) => !state.filter || t.status === state.filter)
      .sort((a, b) => a.createdAt.localeCompare(b.createdAt));
    const list = $("list");
    list.replaceChildren(...visible.map(itemEl));
    $("empty").hidden = visible.length > 0;
    $("moreBtn").hidden = !state.nextToken;
  }

  function render() {
    const tokens = storedTokens();
    const signedIn = !!tokens;
    $("signedOut").hidden = signedIn;
    $("signedIn").hidden = !signedIn;
    $("session").hidden = !signedIn;
    if (signedIn) $("who").textContent = claims(tokens.id_token).email || "";
  }

  async function load(append = false) {
    const q = new URLSearchParams();
    if (state.filter) q.set("status", state.filter);
    if (append && state.nextToken) q.set("nextToken", state.nextToken);
    const qs = q.toString() ? `?${q}` : "";
    try {
      const data = await api("GET", `/todos${qs}`);
      state.items = append ? state.items.concat(data.items) : data.items;
      state.nextToken = data.nextToken;
      renderList();
    } catch (e) {
      toast(e.message, true);
    }
  }

  async function add(evt) {
    evt.preventDefault();
    const form = evt.target;
    const payload = { title: $("title").value.trim(), priority: $("priority").value };
    if ($("dueDate").value) payload.dueDate = $("dueDate").value;
    if ($("description").value.trim()) payload.description = $("description").value.trim();
    const btn = form.querySelector("button[type=submit]");
    btn.disabled = true;
    try {
      const created = await api("POST", "/todos", payload);
      // GET /todos is cached for 30s, so use the response instead of re-fetching
      state.items.push(created);
      renderList();
      form.reset();
      $("priority").value = "MEDIUM";
      $("title").focus();
    } catch (e) {
      toast(e.message, true);
    } finally {
      btn.disabled = false;
    }
  }

  async function update(t, patch) {
    try {
      const updated = await api("PATCH", `/todos/${encodeURIComponent(t.todoId)}`, patch);
      state.items = state.items.map((x) => (x.todoId === t.todoId ? updated : x));
    } catch (e) {
      toast(e.message, true);
    }
    renderList();
  }

  async function remove(t) {
    if (!confirm(`Delete "${t.title}"?`)) return;
    try {
      await api("DELETE", `/todos/${encodeURIComponent(t.todoId)}`);
      state.items = state.items.filter((x) => x.todoId !== t.todoId);
      renderList();
    } catch (e) {
      toast(e.message, true);
    }
  }

  async function init() {
    $("loginBtn").addEventListener("click", login);
    $("logoutBtn").addEventListener("click", logout);
    $("addForm").addEventListener("submit", add);
    $("refreshBtn").addEventListener("click", () => load());
    $("moreBtn").addEventListener("click", () => load(true));
    document.querySelectorAll(".tab").forEach((tab) =>
      tab.addEventListener("click", () => {
        document.querySelectorAll(".tab").forEach((x) => x.classList.toggle("active", x === tab));
        state.filter = tab.dataset.filter;
        state.nextToken = null;
        load();
      })
    );

    try {
      await handleRedirect();
    } catch (e) {
      toast(e.message, true);
    }
    render();
    if (storedTokens()) load();
  }

  init();
})();
