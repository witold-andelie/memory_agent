// SD3 P13：静态资源发布到 S3 后与 API 不同源，API 基址由 config.js 注入
// （deploy.sh 生成）。本地单源运行时 window.RECALL_API_BASE 未定义，退回 ""。
const API_BASE = (window.RECALL_API_BASE || "").replace(/\/$/, "");

const api = (path, opts = {}) =>
  fetch(`${API_BASE}/api${path}`, {
    headers: { "Content-Type": "application/json" },
    // 跨源需要 include 才会带上会话 cookie；同源下等价于 same-origin
    credentials: "include",
    ...opts,
  });

const state = { threadId: null, busy: false };

// ------------------------------------------------------------- session ----
async function ensureSession() {
  const r = await api("/session", { method: "POST" });
  if (r.status === 201 || r.ok) return;
}

async function init() {
  const me = await api("/threads");
  if (me.status === 401) { await ensureSession(); }
  bindTabs(); bindChat(); bindMemory();
  await loadThreads();
}

// ---------------------------------------------------------------- tabs ----
function bindTabs() {
  document.querySelectorAll(".tab").forEach((btn) =>
    btn.addEventListener("click", () => {
      document.querySelectorAll(".tab").forEach((b) => b.classList.remove("active"));
      btn.classList.add("active");
      document.querySelectorAll(".view").forEach((v) => v.classList.add("hidden"));
      document.getElementById(`view-${btn.dataset.view}`).classList.remove("hidden");
      if (btn.dataset.view === "memory") loadMemories();
      if (btn.dataset.view === "analytics") loadAnalytics();
    })
  );
}

// --------------------------------------------------------------- threads --
async function loadThreads() {
  const r = await api("/threads");
  const list = document.getElementById("thread-list");
  list.innerHTML = "";
  for (const t of await r.json()) {
    const li = document.createElement("li");
    li.textContent = `${t.title} (${t.message_count})`;
    li.className = t.id === state.threadId ? "active" : "";
    li.onclick = () => openThread(t.id);
    list.appendChild(li);
  }
}

async function openThread(id) {
  state.threadId = id;
  document.getElementById("messages").innerHTML = "";
  clearPanel();
  const r = await api(`/threads/${id}/messages`);
  for (const m of await r.json()) appendBubble(m.role, m.content);
  loadThreads();
}

function bindChat() {
  document.getElementById("new-thread").onclick = async () => {
    const r = await api("/threads", { method: "POST" });
    const t = await r.json();
    await openThread(t.id);
  };
  const form = document.getElementById("composer");
  form.onsubmit = (e) => { e.preventDefault(); send(); };
  document.getElementById("input").addEventListener("keydown", (e) => {
    if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); send(); }
  });
}

async function send() {
  if (state.busy) return;
  const input = document.getElementById("input");
  const text = input.value.trim();
  if (!text) return;
  if (!state.threadId) {
    const r = await api("/threads", { method: "POST" });
    state.threadId = (await r.json()).id;
  }
  input.value = "";
  state.busy = true;
  document.getElementById("send").disabled = true;
  clearPanel();
  appendBubble("user", text);
  const bubble = appendBubble("assistant", "");

  try {
    const resp = await api(`/threads/${state.threadId}/messages`, {
      method: "POST",
      body: JSON.stringify({ content: text }),
    });
    await readSSE(resp, bubble);
  } finally {
    state.busy = false;
    document.getElementById("send").disabled = false;
    loadThreads();
  }
}

// 解析 POST SSE 流
async function readSSE(resp, bubble) {
  const reader = resp.body.getReader();
  const decoder = new TextDecoder();
  let buf = "";
  let reply = "";
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    buf += decoder.decode(value, { stream: true });
    let idx;
    while ((idx = buf.indexOf("\n\n")) >= 0) {
      const frame = buf.slice(0, idx);
      buf = buf.slice(idx + 2);
      const lines = frame.split("\n");
      const event = (lines.find((l) => l.startsWith("event:")) || "").slice(6).trim();
      const dataLine = lines.find((l) => l.startsWith("data:"));
      if (!dataLine) continue;
      const data = JSON.parse(dataLine.slice(5).trim());
      if (event === "token") {
        reply += data.t;
        bubble.querySelector(".text").textContent = reply;
      } else if (event === "memory_hits") {
        document.getElementById("retrieval-latency").textContent =
          `recall() ${data.latency_ms}ms`;
        renderHits(data.hits);
      } else if (event === "memory_adopted") {
        document.getElementById("retrieval-latency").textContent +=
          ` · ${data.used}/${data.hits} used in reply`;
      } else if (event === "memory_written") {
        addWrite(data);
      }
    }
  }
}

// --------------------------------------------------------- memory panel ---
function clearPanel() {
  document.getElementById("hits").innerHTML = "";
  document.getElementById("writes").innerHTML = "";
  document.getElementById("retrieval-latency").textContent = "";
}

function renderHits(hits) {
  const ul = document.getElementById("hits");
  ul.innerHTML = "";
  if (!hits.length) { ul.innerHTML = "<li class='dim'>No hits</li>"; return; }
  for (const h of hits) {
    const li = document.createElement("li");
    const paths = [];
    if (h.vec_rank) paths.push(`vec#${h.vec_rank}`);
    if (h.kw_rank) paths.push(`kw#${h.kw_rank}`);
    li.innerHTML = `<span class="kind k-${h.kind}">${h.kind}</span>
      ${escapeHtml(h.content)}
      <div class="dim">${paths.join(" + ")} · score ${h.fused_score}</div>`;
    ul.appendChild(li);
  }
}

function addWrite(w) {
  const ul = document.getElementById("writes");
  const li = document.createElement("li");
  li.innerHTML = `<span class="kind k-${w.kind}">${w.kind}</span>
    ${escapeHtml(w.content)}
    <div class="dim">${w.action === "superseded_existing" ? "superseded existing (P7)" : "added (P8)"}</div>`;
  ul.appendChild(li);
}

// -------------------------------------------------------- memory browser --
function bindMemory() {
  document.getElementById("mem-refresh").onclick = loadMemories;
  ["mem-status", "mem-kind", "mem-q"].forEach((id) =>
    document.getElementById(id).addEventListener("change", loadMemories));
}

async function loadMemories() {
  const status = document.getElementById("mem-status").value;
  const kind = document.getElementById("mem-kind").value;
  const q = document.getElementById("mem-q").value;
  const qs = new URLSearchParams({ status });
  if (kind) qs.set("kind", kind);
  if (q) qs.set("q", q);
  const r = await api(`/memories?${qs}`);
  const tbody = document.querySelector("#memory-table tbody");
  tbody.innerHTML = "";
  for (const m of await r.json()) {
    const tr = document.createElement("tr");
    tr.innerHTML = `
      <td><span class="kind k-${m.kind}">${m.kind}</span></td>
      <td>${escapeHtml(m.content)}</td>
      <td>${m.status}</td>
      <td>v${m.version}</td>
      <td>${m.hit_count}</td>
      <td class="dim">${escapeHtml(m.source_message || "—")}</td>
      <td class="ops"></td>`;
    const ops = tr.querySelector(".ops");
    if (m.status === "active") {
      ops.appendChild(btn("Archive", () => memAction(m.id, "archive")));
      ops.appendChild(btn("Delete", () => memDelete(m.id)));
    } else {
      ops.appendChild(btn("Restore", () => memAction(m.id, "restore")));
    }
    tbody.appendChild(tr);
  }
}

const btn = (label, fn) => {
  const b = document.createElement("button");
  b.textContent = label;
  b.onclick = fn;
  return b;
};

async function memAction(id, action) {
  await api(`/memories/${id}?action=${action}`, { method: "PATCH" });
  loadMemories();
}
async function memDelete(id) {
  await api(`/memories/${id}`, { method: "DELETE" });
  loadMemories();
}

// ------------------------------------------------------------- analytics --
async function loadAnalytics() {
  const r = await api("/analytics/summary");
  const a = await r.json();
  const cards = document.getElementById("analytics-cards");
  const fmt = (v) => (v == null ? "—" : Math.round(v));
  cards.innerHTML = `
    <div class="card"><h3>Retrievals</h3><p class="big">${a.retrievals.count}</p>
      <p class="dim">p50 ${fmt(a.retrievals.p50_ms)}ms · p95 ${fmt(a.retrievals.p95_ms)}ms
        · ${a.retrievals.miss} no-recall</p></div>
    <div class="card"><h3>Memories</h3><p class="big">${a.memories.total}</p>
      <p class="dim">superseded ${a.memories.superseded} · links ${a.memories.links}</p></div>
    <div class="card wide"><h3>Adoption funnel (hit → used in reply)</h3>
      ${a.funnel.map((f) => `<p><span class="kind k-${f.kind}">${f.kind}</span>
        ${f.hits} hits → ${f.adopted} adopted</p>`).join("") || "<p class='dim'>No data yet</p>"}</div>
    <div class="card wide"><h3>Top recalled memories</h3>
      ${a.top_memories.map((t) => `<p>${escapeHtml(t.content)} <span class="dim">×${t.hits}</span></p>`).join("") || "<p class='dim'>No data yet</p>"}</div>`;
}

// ---------------------------------------------------------------- utils ---
function appendBubble(role, text) {
  const box = document.getElementById("messages");
  const div = document.createElement("div");
  div.className = `bubble ${role}`;
  div.innerHTML = `<div class="role">${role === "user" ? "You" : "Recall"}</div><div class="text"></div>`;
  div.querySelector(".text").textContent = text;
  box.appendChild(div);
  box.scrollTop = box.scrollHeight;
  return div;
}

function escapeHtml(s) {
  const d = document.createElement("div");
  d.textContent = s ?? "";
  return d.innerHTML;
}

init();
