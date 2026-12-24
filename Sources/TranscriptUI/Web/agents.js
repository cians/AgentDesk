// Sub-agents: what is known about each one, and the rows that open its transcript.
"use strict";

(() => {
  const { h } = AD;

  const STATES = {
    running: { icon: "spinner", label: "运行中" },
    awaitingApproval: { icon: "waiting", label: "等待批准" },
    completed: { icon: "check", label: "已完成" },
    failed: { icon: "cross", label: "失败" },
    declined: { icon: "dash", label: "已拒绝" },
    cancelled: { icon: "dash", label: "已取消" },
  };

  const known = new Map();
  // The items that mention each agent, so that all of them follow a change of its status.
  const mentions = new Map();

  const of = (item) => (item.type === "tool" && Array.isArray(item.data.subagents)
    ? item.data.subagents.filter((agent) => agent && typeof agent.id === "string" && agent.id)
    : []);

  function reset() {
    known.clear();
    mentions.clear();
  }

  // Takes in what an item says about its agents and returns the IDs of the items to render again.
  // The newest mention wins, as in the app's side panel.
  function register(item) {
    const stale = [];
    const agents = of(item);
    for (const agent of agents) {
      const old = known.get(agent.id);
      const merged = {
        id: agent.id,
        // A later call addressing several agents may only know them by a shared description.
        title: (old && (!agent.title || agents.length > 1) ? old.title : agent.title) || "",
        role: agent.role || old?.role || "",
        modelID: agent.modelID || old?.modelID || "",
        status: agent.status,
      };
      known.set(agent.id, merged);
      if (!mentions.has(agent.id)) mentions.set(agent.id, new Set());
      mentions.get(agent.id).add(item.id);
      if (old && JSON.stringify(old) !== JSON.stringify(merged)) stale.push(...mentions.get(agent.id));
    }
    return stale;
  }

  const get = (id) => known.get(id);
  const isRunning = (id) => ["running", "awaitingApproval"].includes(known.get(id)?.status);

  function fillRow(row, agent) {
    const state = Object.hasOwn(STATES, agent.status) ? STATES[agent.status] : { icon: "dash", label: "状态未知" };
    const title = agent.title || "子 Agent";
    row.setAttribute("aria-label", [state.label, title, agent.role].filter(Boolean).join("，"));
    row.title = [title, [agent.role, agent.modelID].filter(Boolean).join(" · ")].filter(Boolean).join("\n");
    row.replaceChildren(
      h("span", { class: `agent-state ${agent.status}`, title: state.label }, AD.icon(state.icon)),
      h("span", { class: "title" }, title),
      agent.role ? h("span", { class: "role" }, agent.role) : "",
      AD.icon("chevron"));
  }

  function row(agent) {
    // The explicit tab index makes WebKit reach the button with Tab.
    const element = h("button", { class: "agent-row", "data-agent": agent.id, tabindex: 0 });
    fillRow(element, agent);
    return element;
  }

  // A row of the compact list shown for a collapsed turn.
  function listBlock(id) {
    const agent = get(id);
    return {
      key: `agent:${id}`,
      signature: JSON.stringify(agent),
      create: () => row(agent),
      patch: (element) => fillRow(element, agent),
    };
  }

  // A row where the call that introduced the agent stands. `output` is the call's, for the one
  // row of a call that offers it.
  function callBlock(item, rev, id, output) {
    const agent = get(id);
    const key = `agentOutput:${item.id}`;
    const open = Boolean(output) && AD.isOpen(key);
    const fill = (element) => {
      const line = element.firstElementChild;
      fillRow(line.firstElementChild, agent);
      line.querySelector("[data-toggle]")?.remove();
      if (output) line.append(AD.disclosure(key, open, "agent-output", h("span", null, "输出")));
      const detail = element.querySelector(":scope > .detail");
      if (!open) detail?.remove();
      else if (!detail) element.append(h("div", { class: "detail" }, AD.tools.outputBlock(output)));
      else AD.tools.updateOutput(detail, output);
    };
    return {
      key: `agent:${item.id}:${id}`,
      signature: `${JSON.stringify(agent)}:${output ? rev : ""}:${open}`,
      create() {
        const element = h("div", { class: "agent" }, h("div", { class: "agent-line" }, row(agent)));
        fill(element);
        return element;
      },
      patch: fill,
    };
  }

  AD.agents = { of, reset, register, get, isRunning, listBlock, callBlock };
})();
