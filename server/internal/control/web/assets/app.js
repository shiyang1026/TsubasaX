(function () {
  "use strict";

  const state = {
    principal: null,
    nodes: [],
    health: null,
    users: [],
    subTokens: [],
    apiTokens: [],
    syncHistory: [],
  };

  const loginView = document.getElementById("login-view");
  const appView = document.getElementById("app-view");
  const sessionBar = document.getElementById("session-bar");
  const principalInfo = document.getElementById("principal-info");
  const loginError = document.getElementById("login-error");
  const noticeBanner = document.getElementById("notice-banner");
  const dialog = document.getElementById("secret-dialog");
  const dialogTitle = document.getElementById("dialog-title");
  const dialogHint = document.getElementById("dialog-hint");
  const dialogContent = document.getElementById("dialog-content");

  async function api(method, path, body) {
    const opts = {
      method,
      credentials: "same-origin",
      headers: { Accept: "application/json" },
    };
    if (body !== undefined) {
      opts.headers["Content-Type"] = "application/json";
      opts.body = JSON.stringify(body);
    }
    const resp = await fetch(path, opts);
    let data = null;
    const ct = resp.headers.get("Content-Type") || "";
    if (ct.includes("application/json")) {
      data = await resp.json();
    }
    if (!resp.ok) {
      const msg = (data && data.error) ? data.error : ("HTTP " + resp.status);
      const err = new Error(msg);
      err.status = resp.status;
      throw err;
    }
    return data;
  }

  function showNotice(text, isError) {
    noticeBanner.textContent = text;
    noticeBanner.classList.toggle("notice-err", Boolean(isError));
    noticeBanner.classList.toggle("notice-ok", !isError);
    noticeBanner.hidden = false;
  }

  function formatHostPort(host, port) {
    if (host.includes(":") && !host.startsWith("[")) {
      return "[" + host + "]:" + port;
    }
    return host + ":" + port;
  }

  function showDialog(title, hint, content) {
    dialogTitle.textContent = title;
    dialogHint.textContent = hint;
    dialogContent.textContent = content;
    dialog.showModal();
  }

  function clearChildren(el) {
    while (el.firstChild) {
      el.removeChild(el.firstChild);
    }
  }

  function cell(text) {
    const td = document.createElement("td");
    td.textContent = text;
    return td;
  }

  function badge(text, kind) {
    const span = document.createElement("span");
    span.className = "badge" + (kind ? " badge-" + kind : "");
    span.textContent = text;
    return span;
  }

  function makeBtn(label, cls, onClick) {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "btn btn-sm " + cls;
    btn.textContent = label;
    btn.addEventListener("click", onClick);
    return btn;
  }

  function isAdmin() {
    return state.principal && state.principal.role === "admin";
  }

  function applySessionUI() {
    if (!state.principal) {
      loginView.hidden = false;
      appView.hidden = true;
      sessionBar.hidden = true;
      document.body.classList.remove("readonly");
      return;
    }
    loginView.hidden = true;
    appView.hidden = false;
    sessionBar.hidden = false;
    principalInfo.textContent = state.principal.token_name + " (" + state.principal.role + ")";
    document.body.classList.toggle("readonly", !isAdmin());
  }

  async function loadAll() {
    const [nodes, health, users, subTokens, apiTokens, history] = await Promise.all([
      api("GET", "/api/v1/nodes"),
      api("GET", "/api/v1/health"),
      api("GET", "/api/v1/users"),
      api("GET", "/api/v1/tokens/sub"),
      api("GET", "/api/v1/tokens/api"),
      api("GET", "/api/v1/sync/history"),
    ]);
    state.nodes = nodes || [];
    state.health = health || null;
    state.users = users || [];
    state.subTokens = subTokens || [];
    state.apiTokens = apiTokens || [];
    state.syncHistory = history || [];
    renderAll();
  }

  function renderAll() {
    renderSummary();
    renderNodes();
    renderUsers();
    renderTokens();
    renderSyncHistory();
  }

  function renderSummary() {
    const box = document.getElementById("summary-cards");
    clearChildren(box);
    const h = state.health || { total_nodes: 0, healthy_nodes: 0, degraded_nodes: 0, unhealthy_nodes: 0 };
    const nowMS = Date.now();
    const activeSubs = state.subTokens.filter((t) => !t.revoked && (!t.expires_at || Date.parse(t.expires_at) > nowMS)).length;
    const tiles = [
      ["总节点数", String(h.total_nodes || 0)],
      ["健康节点", String(h.healthy_nodes || 0)],
      ["降级 / 异常", String((h.degraded_nodes || 0) + (h.unhealthy_nodes || 0))],
      ["代理用户", String(state.users.length)],
      ["有效订阅令牌", String(activeSubs)],
    ];
    for (const [label, value] of tiles) {
      const tile = document.createElement("div");
      tile.className = "summary-tile";
      const l = document.createElement("div");
      l.className = "label";
      l.textContent = label;
      const v = document.createElement("div");
      v.className = "value";
      v.textContent = value;
      tile.appendChild(l);
      tile.appendChild(v);
      box.appendChild(tile);
    }
  }

  function renderNodes() {
    const tbody = document.querySelector("#nodes-table tbody");
    clearChildren(tbody);
    const healthByID = new Map();
    if (state.health && Array.isArray(state.health.nodes)) {
      for (const nh of state.health.nodes) {
        healthByID.set(nh.node_id, nh);
      }
    }
    for (const n of state.nodes) {
      const tr = document.createElement("tr");
      const nh = healthByID.get(n.id);
      tr.appendChild(cell(n.id));
      tr.appendChild(cell(n.name + (n.region ? " (" + n.region + ")" : "")));
      tr.appendChild(cell(formatHostPort(n.public_host, n.udp_port) + (n.tcp_port ? " / TCP:" + n.tcp_port : "")));

      const statusTd = document.createElement("td");
      const st = nh ? nh.status : "unknown";
      const kind = st === "healthy" ? "ok" : (st === "degraded" ? "warn" : (st === "unhealthy" ? "err" : ""));
      statusTd.appendChild(badge(st, kind));
      if (!n.enabled) {
        statusTd.appendChild(document.createTextNode(" "));
        statusTd.appendChild(badge("disabled", "warn"));
      }
      tr.appendChild(statusTd);

      let metricText = "-";
      if (nh) {
        metricText = nh.latency_ms + "ms";
        if (typeof nh.cert_days_left === "number") {
          metricText += " / 证书 " + nh.cert_days_left.toFixed(0) + "d";
        }
      }
      tr.appendChild(cell(metricText));
      tr.appendChild(cell(n.last_sync_error ? "失败: " + n.last_sync_error : (n.last_synced_at ? n.last_synced_at.slice(0, 19).replace("T", " ") : "未同步")));

      const opTd = document.createElement("td");
      opTd.className = "actions admin-only";
      opTd.appendChild(makeBtn("探活", "btn-secondary", async () => {
        try {
          await api("POST", "/api/v1/nodes/" + encodeURIComponent(n.id) + "/probe");
          showNotice("节点 " + n.id + " 探活完成", false);
          await loadAll();
        } catch (err) {
          showNotice(err.message, true);
        }
      }));
      opTd.appendChild(makeBtn("同步", "btn-secondary", async () => {
        try {
          await api("POST", "/api/v1/sync", { node_ids: [n.id] });
          showNotice("节点 " + n.id + " 同步完成", false);
          await loadAll();
        } catch (err) {
          showNotice("同步失败: " + err.message, true);
          await loadAll();
        }
      }));
      opTd.appendChild(makeBtn("删除", "btn-danger", async () => {
        if (!window.confirm("确认删除节点 " + n.id + " ?")) return;
        try {
          await api("DELETE", "/api/v1/nodes/" + encodeURIComponent(n.id));
          showNotice("已删除节点 " + n.id, false);
          await loadAll();
        } catch (err) {
          showNotice(err.message, true);
        }
      }));
      tr.appendChild(opTd);
      tbody.appendChild(tr);
    }
  }

  function renderUsers() {
    const tbody = document.querySelector("#users-table tbody");
    clearChildren(tbody);
    for (const u of state.users) {
      const tr = document.createElement("tr");
      tr.appendChild(cell(u.name));
      const stTd = document.createElement("td");
      stTd.appendChild(badge(u.enabled ? "enabled" : "disabled", u.enabled ? "ok" : "warn"));
      tr.appendChild(stTd);
      tr.appendChild(cell((u.node_tags && u.node_tags.length) ? u.node_tags.join(", ") : "全部节点"));
      tr.appendChild(cell(u.rotated_at ? u.rotated_at.slice(0, 19).replace("T", " ") : "-"));

      const opTd = document.createElement("td");
      opTd.className = "actions admin-only";
      opTd.appendChild(makeBtn("查看链接", "btn-secondary", async () => {
        try {
          const links = await api("GET", "/api/v1/users/" + encodeURIComponent(u.name) + "/links");
          const lines = (links || []).map((l) => l.uri).join("\n");
          showDialog("用户链接: " + u.name, "每行一条标准 tsubasa:// 链接。", lines || "(当前无可用节点)");
        } catch (err) {
          showNotice(err.message, true);
        }
      }));
      opTd.appendChild(makeBtn("轮换密码", "btn-primary", async () => {
        if (!window.confirm("确认为用户 " + u.name + " 执行两阶段密码轮换并同步到节点？")) return;
        try {
          await api("POST", "/api/v1/users/" + encodeURIComponent(u.name) + "/rotate", {});
          showNotice("用户 " + u.name + " 密码轮换并同步成功", false);
          await loadAll();
        } catch (err) {
          showNotice("轮换失败并已回滚: " + err.message, true);
          await loadAll();
        }
      }));
      opTd.appendChild(makeBtn(u.enabled ? "禁用" : "启用", "btn-secondary", async () => {
        try {
          await api("PUT", "/api/v1/users/" + encodeURIComponent(u.name), { enabled: !u.enabled });
          showNotice("已更新用户 " + u.name + " 状态", false);
          await loadAll();
        } catch (err) {
          showNotice(err.message, true);
        }
      }));
      opTd.appendChild(makeBtn("删除", "btn-danger", async () => {
        if (!window.confirm("确认删除用户 " + u.name + " ?")) return;
        try {
          await api("DELETE", "/api/v1/users/" + encodeURIComponent(u.name));
          showNotice("已删除用户 " + u.name, false);
          await loadAll();
        } catch (err) {
          showNotice(err.message, true);
        }
      }));
      tr.appendChild(opTd);
      tbody.appendChild(tr);
    }
  }

  function renderTokens() {
    const subBody = document.querySelector("#sub-tokens-table tbody");
    clearChildren(subBody);
    for (const t of state.subTokens) {
      const tr = document.createElement("tr");
      tr.appendChild(cell(t.id));
      tr.appendChild(cell(t.name));
      tr.appendChild(cell(t.user_name));
      tr.appendChild(cell((t.node_tags && t.node_tags.length) ? t.node_tags.join(", ") : "-"));
      const stTd = document.createElement("td");
      stTd.appendChild(badge(t.revoked ? "revoked" : "active", t.revoked ? "err" : "ok"));
      tr.appendChild(stTd);

      const opTd = document.createElement("td");
      opTd.className = "actions admin-only";
      if (!t.revoked) {
        opTd.appendChild(makeBtn("轮换", "btn-secondary", async () => {
          try {
            const res = await api("POST", "/api/v1/tokens/sub/" + encodeURIComponent(t.id) + "/rotate");
            showDialog("新订阅地址", "旧令牌已吊销，请妥善保存新地址（仅展示一次）。", window.location.origin + res.path);
            await loadAll();
          } catch (err) {
            showNotice(err.message, true);
          }
        }));
        opTd.appendChild(makeBtn("吊销", "btn-danger", async () => {
          try {
            await api("DELETE", "/api/v1/tokens/sub/" + encodeURIComponent(t.id));
            showNotice("已吊销订阅令牌 " + t.id, false);
            await loadAll();
          } catch (err) {
            showNotice(err.message, true);
          }
        }));
      }
      tr.appendChild(opTd);
      subBody.appendChild(tr);
    }

    const apiBody = document.querySelector("#api-tokens-table tbody");
    clearChildren(apiBody);
    for (const t of state.apiTokens) {
      const tr = document.createElement("tr");
      tr.appendChild(cell(t.id));
      tr.appendChild(cell(t.name));
      tr.appendChild(cell(t.role));
      const stTd = document.createElement("td");
      stTd.appendChild(badge(t.revoked ? "revoked" : "active", t.revoked ? "err" : "ok"));
      tr.appendChild(stTd);

      const opTd = document.createElement("td");
      opTd.className = "actions admin-only";
      if (!t.revoked) {
        opTd.appendChild(makeBtn("吊销", "btn-danger", async () => {
          try {
            await api("DELETE", "/api/v1/tokens/api/" + encodeURIComponent(t.id));
            showNotice("已吊销 API 令牌 " + t.id, false);
            await loadAll();
          } catch (err) {
            showNotice(err.message, true);
          }
        }));
      }
      tr.appendChild(opTd);
      apiBody.appendChild(tr);
    }
  }

  function renderSyncHistory() {
    const tbody = document.querySelector("#sync-table tbody");
    clearChildren(tbody);
    for (const rec of state.syncHistory) {
      const tr = document.createElement("tr");
      tr.appendChild(cell(rec.id));
      tr.appendChild(cell(rec.action + (rec.target_user ? " (" + rec.target_user + ")" : "")));
      const stTd = document.createElement("td");
      const kind = rec.status === "succeeded" ? "ok" : (rec.status === "rolled_back" ? "warn" : "err");
      stTd.appendChild(badge(rec.status, kind));
      tr.appendChild(stTd);
      tr.appendChild(cell(rec.finished_at ? rec.finished_at.slice(0, 19).replace("T", " ") : "-"));
      const summary = (rec.nodes || []).map((n) => n.node_id + ":" + (n.success ? "ok" : (n.rolled_back ? "rolled_back" : "err"))).join(", ");
      tr.appendChild(cell(summary || "-"));
      tbody.appendChild(tr);
    }
  }

  function splitCSV(raw) {
    return (raw || "").split(",").map((s) => s.trim()).filter(Boolean);
  }

  document.getElementById("login-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    loginError.hidden = true;
    const tokenInput = document.getElementById("token-input");
    try {
      const me = await api("POST", "/api/v1/auth/login", { token: tokenInput.value.trim() });
      tokenInput.value = "";
      state.principal = me;
      applySessionUI();
      await loadAll();
    } catch (err) {
      loginError.textContent = "登录失败: " + err.message;
      loginError.hidden = false;
    }
  });

  document.getElementById("logout-btn").addEventListener("click", async () => {
    try {
      await api("POST", "/api/v1/auth/logout");
    } catch (_) {}
    state.principal = null;
    applySessionUI();
  });

  document.getElementById("refresh-btn").addEventListener("click", async () => {
    try {
      await loadAll();
      showNotice("数据已刷新", false);
    } catch (err) {
      showNotice(err.message, true);
    }
  });

  document.getElementById("sync-all-btn").addEventListener("click", async () => {
    try {
      await api("POST", "/api/v1/sync", {});
      showNotice("全量节点同步完成", false);
      await loadAll();
    } catch (err) {
      showNotice("同步失败: " + err.message, true);
      await loadAll();
    }
  });

  document.getElementById("toggle-add-node").addEventListener("click", () => {
    const f = document.getElementById("add-node-form");
    f.hidden = !f.hidden;
  });

  document.getElementById("add-node-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const fd = new FormData(e.target);
    const look = (fd.get("look") || "").trim();
    const transport = (fd.get("transport") || "").trim();
    const payload = {
      id: fd.get("id").trim(),
      name: fd.get("name").trim(),
      region: fd.get("region").trim(),
      tags: splitCSV(fd.get("tags")),
      enabled: true,
      public_host: fd.get("public_host").trim(),
      udp_port: Number(fd.get("udp_port") || 443),
      tcp_port: Number(fd.get("tcp_port") || 0),
      transport,
      look,
      sni: fd.get("sni").trim(),
      tls_mode: fd.get("tls_mode"),
      tls_pin: fd.get("tls_pin").trim(),
      obfs: look === "",
      obfs_prefix: "",
      ssh: {
        host: fd.get("ssh_host").trim(),
        user: fd.get("ssh_user").trim(),
        host_key_sha256: fd.get("ssh_host_key").trim(),
      },
    };
    try {
      await api("POST", "/api/v1/nodes", payload);
      e.target.reset();
      e.target.hidden = true;
      showNotice("节点 " + payload.id + " 已添加", false);
      await loadAll();
    } catch (err) {
      showNotice(err.message, true);
    }
  });

  document.getElementById("toggle-add-user").addEventListener("click", () => {
    const f = document.getElementById("add-user-form");
    f.hidden = !f.hidden;
  });

  document.getElementById("add-user-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const fd = new FormData(e.target);
    const payload = {
      name: fd.get("name").trim(),
      node_tags: splitCSV(fd.get("node_tags")),
      enabled: true,
    };
    try {
      await api("POST", "/api/v1/users", payload);
      e.target.reset();
      e.target.hidden = true;
      showNotice("用户 " + payload.name + " 已创建", false);
      await loadAll();
    } catch (err) {
      showNotice(err.message, true);
    }
  });

  document.getElementById("add-sub-token-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const fd = new FormData(e.target);
    try {
      const res = await api("POST", "/api/v1/tokens/sub", {
        name: fd.get("name").trim(),
        user_name: fd.get("user_name").trim(),
        node_tags: splitCSV(fd.get("node_tags")),
      });
      e.target.reset();
      showDialog("订阅地址已生成", "请立即保存该订阅 URL，关闭后无法再次查看明文。", window.location.origin + res.path);
      await loadAll();
    } catch (err) {
      showNotice(err.message, true);
    }
  });

  document.getElementById("add-api-token-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const fd = new FormData(e.target);
    try {
      const res = await api("POST", "/api/v1/tokens/api", {
        name: fd.get("name").trim(),
        role: fd.get("role"),
      });
      e.target.reset();
      showDialog("API 令牌已生成", "请立即保存该令牌，关闭后无法再次查看明文。", res.plaintext);
      await loadAll();
    } catch (err) {
      showNotice(err.message, true);
    }
  });

  for (const tabBtn of document.querySelectorAll(".tab")) {
    tabBtn.addEventListener("click", () => {
      const target = tabBtn.dataset.tab;
      for (const b of document.querySelectorAll(".tab")) {
        b.classList.toggle("active", b === tabBtn);
      }
      for (const p of document.querySelectorAll(".tab-panel")) {
        p.hidden = p.id !== "panel-" + target;
      }
    });
  }

  document.getElementById("dialog-close-btn").addEventListener("click", () => dialog.close());
  document.getElementById("dialog-copy-btn").addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(dialogContent.textContent);
      showNotice("已复制到剪贴板", false);
    } catch (_) {
      showNotice("复制失败，请手动选中复制", true);
    }
  });

  (async function init() {
    try {
      state.principal = await api("GET", "/api/v1/auth/me");
      applySessionUI();
      await loadAll();
    } catch (_) {
      state.principal = null;
      applySessionUI();
    }
  })();
})();
