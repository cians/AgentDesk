// Tool call rows, their details and unified diffs.
"use strict";

(() => {
  const { h } = AD;
  const DIFF_LIMIT = 400;
  const DIFF_CHUNK = 200;
  const OUTPUT_LIMIT = 100_000;

  const VERBS = {
    command: "运行", edit: "编辑", read: "读取", search: "搜索",
    web: "访问网页", mcp: "调用", agent: "子 Agent", other: "调用",
  };
  const MARKS = {
    failed: "失败", declined: "已拒绝", cancelled: "已取消", awaitingApproval: "等待批准",
  };

  const kindOf = (call) => (Object.hasOwn(VERBS, call.kind) ? call.kind : "other");

  function verb(call) {
    const kind = kindOf(call);
    const changes = call.fileChanges || [];
    let word = VERBS[kind];
    if (kind === "edit" && changes.length) {
      if (changes.every((change) => change.kind === "add")) word = "创建";
      else if (changes.every((change) => change.kind === "delete")) word = "删除";
    }
    if (kind === "agent") return word;
    if (call.status === "running") return `正在${word}`;
    return call.status === "completed" || call.status === "failed" ? `已${word}` : word;
  }

  const lineCounts = (changes) => changes.reduce(
    (total, change) => ({
      additions: total.additions + (change.additions || 0),
      deletions: total.deletions + (change.deletions || 0),
    }),
    { additions: 0, deletions: 0 });

  function header(id, call, open) {
    const kind = kindOf(call);
    const title = String(call.title || call.name || "");
    const isPath = (kind === "read" || kind === "edit") && title.includes("/") && !title.includes("\n");
    const changes = call.fileChanges || [];
    const counts = lineCounts(changes);
    const mark = MARKS[call.status];
    return AD.disclosure(`tool:${id}`, open, "row",
      AD.icon(kind),
      h("span", { class: call.status === "running" ? "verb shimmer" : "verb" }, verb(call)),
      isPath ? AD.pathLabel(title, "title mono")
        : h("span", { class: "title mono", title }, title.split("\n")[0]),
      changes.length > 0 && AD.stats(counts.additions, counts.deletions),
      mark && h("span", { class: `mark ${call.status}` },
        AD.icon(call.status === "awaitingApproval" ? "waiting" : call.status), mark),
      call.durationMs >= 1000 && h("span", { class: "duration" }, AD.duration(call.durationMs)));
  }

  const stripANSI = (text) => text.replace(/\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-_])/g, "");

  function outputText(output) {
    const text = stripANSI(output);
    return text.length > OUTPUT_LIMIT ? `…（仅显示末尾部分）…\n${text.slice(-OUTPUT_LIMIT)}` : text;
  }

  function textBlock(label, text, className) {
    return h("div", { class: `code-block ${className}` },
      h("div", { class: "code-head" }, h("span", null, label), AD.copyButton(text)),
      h("pre", null, h("code", null, text)));
  }

  function details(call) {
    const kind = kindOf(call);
    const changes = call.fileChanges || [];
    const parts = [];
    if (call.detail) parts.push(h("div", { class: "explanation" }, call.detail));
    const image = AD.images.ofCall(call);
    if (image) parts.push(AD.images.thumbnail(image, "thumb large"));
    if (kind === "command") {
      parts.push(textBlock("命令", call.input || call.title || "", "command"));
    } else if (call.input && !changes.length) {
      parts.push(textBlock("输入", call.input, "input"));
    }
    changes.forEach((change) => parts.push(diff(change, `tool:${call.id}:${change.path}`, true)));
    // A successful edit's output only repeats what the diff shows.
    if (call.output && !(changes.length && call.status === "completed")) {
      parts.push(outputBlock(call.output));
    }
    if (call.exitCode !== undefined && call.exitCode !== null) {
      parts.push(h("div", { class: `exit-code${call.exitCode ? " failed" : ""}` }, `退出码 ${call.exitCode}`));
    }
    if (!parts.length) parts.push(h("div", { class: "explanation full-title" }, call.title || call.name || ""));
    return h("div", { class: "detail" }, parts);
  }

  const outputBlock = (output) => textBlock("输出", outputText(output), "output");

  // Replaces the text of a shown output, keeping the reader's place in it.
  function updateOutput(element, output) {
    const code = element.querySelector(".code-block.output code");
    const box = code.parentElement;
    const following = box.scrollHeight - box.scrollTop - box.clientHeight < 8;
    code.textContent = outputText(output);
    code.closest(".code-block").querySelector("[data-copy]").adCopy = code.textContent;
    if (following) box.scrollTop = box.scrollHeight;
  }

  // Everything the detail view shows apart from streamed output.
  const shape = (call) => JSON.stringify(
    [call.status, call.title, call.detail, call.input, call.exitCode, call.fileChanges, Boolean(call.output)]);

  function toolBlock(item, rev) {
    const call = { ...item.data, id: item.id };
    const open = AD.isOpen(`tool:${item.id}`);
    // Which long diffs have been asked for in full.
    const full = (call.fileChanges || []).map((change) => AD.isOpen(`all:tool:${item.id}:${change.path}`)).join();
    const fill = (element) => {
      element.replaceChildren(header(item.id, call, open));
      if (open) element.append(details(call));
      element.adShape = shape(call) + full;
      element.adOpen = open;
    };
    return {
      key: `item:${item.id}`,
      signature: `${rev}:${open}:${full}`,
      create() {
        const element = h("div", { class: `tool ${call.status}` });
        fill(element);
        return element;
      },
      patch(element) {
        element.className = `tool ${call.status}`;
        const hasOutput = element.querySelector(".code-block.output code");
        // Streaming output only replaces the text.
        if (open && element.adOpen && hasOutput && element.adShape === shape(call) + full) {
          updateOutput(element, call.output);
        } else {
          fill(element);
        }
      },
    };
  }

  function parseDiff(text) {
    const rows = [];
    let oldLine = 0;
    let newLine = 0;
    for (const line of String(text || "").split("\n")) {
      if (line.startsWith("@@")) {
        const match = /^@@+ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@+ ?(.*)$/.exec(line);
        oldLine = match ? Number(match[1]) : 0;
        newLine = match ? Number(match[2]) : 0;
        if (rows.length || oldLine > 1 || match?.[3]) rows.push({ type: "hunk", text: match?.[3] || "" });
      } else if (line.startsWith("+")) {
        rows.push({ type: "add", new: newLine++, text: line.slice(1) });
      } else if (line.startsWith("-")) {
        rows.push({ type: "del", old: oldLine++, text: line.slice(1) });
      } else if (line.startsWith("\\")) {
        rows.push({ type: "meta", text: "文件末尾没有换行符" });
      } else if (line.length) {
        rows.push({ type: "context", old: oldLine++, new: newLine++, text: line.slice(1) });
      }
    }
    return rows;
  }

  function diffRow(row) {
    if (row.type === "hunk" || row.type === "meta") {
      return h("div", { class: `diff-row ${row.type}` },
        h("span", { class: "ln" }), h("span", { class: "ln" }), h("span", { class: "sign" }, row.type === "hunk" ? "⋯" : ""),
        h("span", { class: "text" }, row.text));
    }
    return h("div", { class: `diff-row ${row.type}` },
      h("span", { class: "ln" }, row.old ?? ""), h("span", { class: "ln" }, row.new ?? ""),
      h("span", { class: "sign" }, row.type === "add" ? "+" : row.type === "del" ? "−" : ""),
      h("span", { class: "text" }, row.text || "\n"));
  }

  // `header` is false where the surrounding row already names the file.
  function diff(change, key, showHeader) {
    const rows = parseDiff(change.diff);
    const path = String(change.path || "");
    const lines = h("div", { class: "diff-lines" });
    const element = h("div", { class: "diff" });
    if (showHeader) {
      const resolved = AD.resolvePath(path);
      element.append(h("div", { class: "diff-head" },
        h("a", resolved ? { class: "file-ref", "data-kind": "file", "data-target": resolved, tabindex: 0, role: "link" } : null,
          AD.pathLabel(path)),
        change.kind === "add" && h("span", { class: "badge" }, "新建"),
        change.kind === "delete" && h("span", { class: "badge" }, "删除"),
        AD.stats(change.additions || 0, change.deletions || 0),
        AD.copyButton(change.diff || "")));
    }
    if (!rows.length) {
      element.append(h("div", { class: "diff-empty" }, "没有可显示的内容"));
      return element;
    }
    const all = AD.isOpen(`all:${key}`);
    const shown = all ? rows : rows.slice(0, DIFF_LIMIT);
    // Long diffs are split so that the browser can skip laying out the chunks off screen.
    for (let start = 0; start < shown.length; start += DIFF_CHUNK) {
      const slice = shown.slice(start, start + DIFF_CHUNK);
      const chunk = h("div", { class: start >= DIFF_LIMIT ? "diff-chunk deferred" : "diff-chunk" }, slice.map(diffRow));
      if (start >= DIFF_LIMIT) chunk.style.containIntrinsicSize = `auto calc(${slice.length * 20} * var(--px))`;
      lines.append(chunk);
    }
    element.append(h("div", { class: "diff-scroll" }, lines));
    if (shown.length < rows.length) {
      element.append(h("button", { class: "more", "data-toggle": `all:${key}`, "aria-expanded": "false" },
        `显示其余 ${rows.length - shown.length} 行`));
    }
    return element;
  }

  AD.tools = { toolBlock, diff, lineCounts, kindOf, outputBlock, updateOutput };
})();
