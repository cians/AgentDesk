// Turns a turn's items into blocks: grouping, collapsing and the list of changed files.
"use strict";

(() => {
  const { h } = AD;
  const UNFINISHED = new Set(["running", "awaitingApproval"]);

  const isWork = (item) => item.type === "tool" || item.type === "reasoning";
  const isFinished = (item) =>
    item.type === "tool" ? !UNFINISHED.has(item.data.status) : !item.data.isStreaming;
  const isVisible = (item) =>
    !((item.type === "reasoning" || item.type === "assistant") && !String(item.data.text || "").trim());
  const isProblem = (item) => item.type === "notice" && item.data.level !== "info";

  // Fades in the copy button and time on hover without moving anything.
  function actions(timestamp, text) {
    return h("div", { class: "actions" },
      timestamp && h("time", null, AD.time(timestamp)),
      AD.copyButton(text));
  }

  function attachmentImage(attachment) {
    if (attachment.kind !== "image") return null;
    if (/^data:image\//i.test(attachment.dataURL || "")) return attachment.dataURL;
    return attachment.path?.startsWith("/") ? AD.fileURL(attachment.path) : null;
  }

  function chip(attachment) {
    const path = attachment.path?.startsWith("/") ? attachment.path : null;
    return h(path ? "a" : "span",
      path ? { class: "chip", "data-kind": "file", "data-target": path, tabindex: 0, role: "link", title: path } : { class: "chip" },
      AD.icon(attachment.kind === "image" ? "image" : "file"), h("span", null, attachment.name || "附件"));
  }

  function thumbnail(attachment, source) {
    const image = h("img", { src: source, alt: attachment.name || "图片附件" });
    const button = h("button", { class: "thumb", title: attachment.name || "图片附件" }, image);
    image.addEventListener("error", () => button.replaceWith(chip(attachment)), { once: true });
    return button;
  }

  function userBlock(item, rev) {
    const key = `user:${item.id}`;
    const open = AD.isOpen(key);
    return {
      key,
      signature: `${rev}:${open}`,
      create() {
        const attachments = item.data.attachments || [];
        const text = String(item.data.text || "");
        return h("div", { class: "user" },
          attachments.length > 0 && h("div", { class: "attachments" }, attachments.map((attachment) => {
            const source = attachmentImage(attachment);
            return source ? thumbnail(attachment, source) : chip(attachment);
          })),
          text && h("div", { class: "bubble" },
            h("div", { class: open ? "bubble-text" : "bubble-text clamp" }, text),
            h("button", { class: "expand", "data-toggle": key, "aria-expanded": String(open), hidden: !open },
              open ? "收起" : "展开")),
          actions(item.timestamp, text));
      },
    };
  }

  function assistantBlock(item, rev) {
    const fill = (element) => {
      AD.markdown.render(element.firstElementChild, String(item.data.text || ""), item.data.isStreaming);
      element.querySelector(":scope > .actions [data-copy]").adCopy = item.data.text;
    };
    return {
      key: `item:${item.id}`,
      signature: String(rev),
      create() {
        const element = h("div", { class: "assistant" }, h("div", { class: "md" }), actions(item.timestamp, ""));
        fill(element);
        return element;
      },
      patch: fill,
    };
  }

  // The newest line of streaming reasoning, without its Markdown decoration.
  const latestLine = (text) => (text.trimEnd().split("\n").at(-1) || "").replace(/^[\s#>*-]+|[*_`]+/g, "");

  function reasoningBlock(item, rev) {
    const key = `reason:${item.id}`;
    const open = AD.isOpen(key);
    const fill = (element) => {
      const { text, isStreaming } = item.data;
      const body = element.querySelector(":scope > .md");
      element.firstElementChild.replaceWith(AD.disclosure(key, open, "row",
        AD.icon("reasoning"),
        h("span", { class: isStreaming ? "verb shimmer" : "verb" }, "思考过程"),
        isStreaming && !open && h("span", { class: "title latest" }, latestLine(text))));
      if (body) AD.markdown.render(body, text, isStreaming);
    };
    return {
      key: `item:${item.id}`,
      signature: `${rev}:${open}`,
      create() {
        const element = h("div", { class: "reasoning" }, h("div"), open && h("div", { class: "md muted" }));
        fill(element);
        return element;
      },
      patch(element) {
        if (Boolean(element.querySelector(":scope > .md")) !== open) {
          element.querySelector(":scope > .md")?.remove();
          if (open) element.append(h("div", { class: "md muted" }));
        }
        fill(element);
      },
    };
  }

  function planBlock(item, rev) {
    return {
      key: `item:${item.id}`,
      signature: String(rev),
      create() {
        const steps = item.data.steps || [];
        const done = steps.filter((step) => step.status === "completed").length;
        return h("div", { class: "plan" },
          h("div", { class: "plan-title" }, `计划 · ${done}/${steps.length}`),
          h("ul", null, steps.map((step) => {
            const status = ["pending", "inProgress", "completed"].includes(step.status) ? step.status : "pending";
            const label = { pending: "待办", inProgress: "进行中", completed: "已完成" }[status];
            return h("li", { class: status, "aria-label": `${label}：${step.title}` },
              AD.icon(status), h("span", null, step.title));
          })));
      },
    };
  }

  function noticeBlock(item, rev) {
    return {
      key: `item:${item.id}`,
      signature: String(rev),
      create() {
        const level = ["warning", "error"].includes(item.data.level) ? item.data.level : "info";
        return h("div", { class: `notice ${level}`, role: level === "info" ? "note" : "alert" },
          level !== "info" && AD.icon(level === "error" ? "failed" : "warning"),
          h("span", null, item.data.text));
      },
    };
  }

  const BUILDERS = {
    assistant: assistantBlock,
    reasoning: reasoningBlock,
    tool: (item, rev) => AD.tools.toolBlock(item, rev),
    plan: planBlock,
    notice: noticeBlock,
  };

  function summary(items) {
    // In order of first appearance.
    const counts = new Map();
    const outcomes = { failed: 0, declined: 0, cancelled: 0 };
    for (const item of items) {
      if (item.type !== "tool") continue;
      const { status } = item.data;
      if (Object.hasOwn(outcomes, status)) outcomes[status] += 1;
      // What was refused or stopped did not happen, so it is not counted as done.
      if (status === "declined" || status === "cancelled") continue;
      const kind = AD.tools.kindOf(item.data);
      if (!counts.has(kind)) counts.set(kind, new Set());
      const paths = kind === "edit" || kind === "read"
        ? (item.data.fileChanges?.length ? item.data.fileChanges.map((change) => change.path) : [item.data.title])
        : [item.id];
      paths.forEach((path) => counts.get(kind).add(path));
    }
    const phrases = {
      command: (n) => `运行 ${n} 条命令`,
      edit: (n) => `编辑 ${n} 个文件`,
      read: (n) => `读取 ${n} 个文件`,
      search: (n) => `搜索 ${n} 次`,
      web: (n) => `访问网页 ${n} 次`,
      mcp: (n) => `调用 ${n} 次工具`,
      agent: (n) => `运行 ${n} 个子 Agent`,
      other: (n) => `调用 ${n} 次工具`,
    };
    const text = [...counts].map(([kind, set]) => phrases[kind](set.size)).join("，");
    const marks = [
      outcomes.failed && `${outcomes.failed} 项失败`,
      outcomes.declined && `${outcomes.declined} 项已拒绝`,
      outcomes.cancelled && `${outcomes.cancelled} 项已取消`,
    ].filter(Boolean).join("，");
    const skipped = outcomes.declined + outcomes.cancelled;
    return {
      text: text ? `已${text}` : skipped ? "工具调用" : "思考过程",
      icon: counts.size ? counts.keys().next().value : skipped ? "other" : "reasoning",
      marks,
      failed: outcomes.failed > 0,
    };
  }

  function groupBlock(items, rev, openByDefault) {
    const key = `group:${items[0].id}`;
    const open = AD.isOpen(key, openByDefault);
    const finished = items.filter(isFinished);
    const { text, icon, marks, failed } = summary(finished);
    const header = () => AD.disclosure(key, open, "row summary",
      AD.icon(icon), h("span", { class: "title" }, text),
      marks && h("span", { class: failed ? "mark failed" : "mark" }, marks));
    const shown = open ? items : items.filter((item) => !isFinished(item));
    return {
      key,
      signature: `${open}:${icon}:${text}:${marks}`,
      create() {
        const element = h("div", { class: "group" }, header(), h("div", { class: "group-rows" }));
        element.adBody = element.lastElementChild;
        return element;
      },
      patch(element) {
        element.firstElementChild.replaceWith(header());
      },
      children: shown.map((item) => BUILDERS[item.type](item, rev(item))),
    };
  }

  // Consecutive tool calls and reasoning fold into one summary row.
  function grouped(items, rev, openNewest) {
    const segments = [];
    for (const item of items) {
      const last = segments.at(-1);
      if (isWork(item) && last && isWork(last[0])) last.push(item);
      else segments.push([item]);
    }
    const newest = segments.findLast((segment) => isWork(segment[0]));
    return segments.flatMap((segment) => {
      if (segment.length > 1 && segment.filter(isFinished).length > 1) {
        return [groupBlock(segment, rev, openNewest && segment === newest)];
      }
      return segment.filter((item) => BUILDERS[item.type]).map((item) => BUILDERS[item.type](item, rev(item)));
    });
  }

  function turnHeader(turn, work, rev) {
    const key = `turn:${turn.key}`;
    const open = work.length > 0 && AD.isOpen(key);
    const { status, durationMs } = turn.end.data;
    const duration = durationMs >= 1000 ? AD.duration(durationMs) : null;
    let label = "已处理";
    if (status === "completed") label = duration ? `已处理 ${duration}` : label;
    else {
      label = status === "interrupted" ? "已中断" : "失败";
      if (duration) label += ` · ${duration}`;
    }
    const header = () => (work.length
      ? AD.disclosure(key, open, `turn-head ${status}`, h("span", null, label))
      : h("div", { class: `turn-head ${status}` }, h("span", null, label)));
    return {
      key,
      signature: `${open}:${label}:${work.length > 0}`,
      create() {
        const element = h("div", { class: "turn-work" }, header(), h("div", { class: "turn-items" }));
        element.adBody = element.lastElementChild;
        return element;
      },
      patch(element) {
        element.firstElementChild.replaceWith(header());
      },
      children: open ? grouped(work, rev, false) : [],
    };
  }

  function filesBlock(turn, rev) {
    const files = new Map();
    for (const item of turn.items) {
      if (item.type !== "tool" || item.data.status !== "completed") continue;
      for (const change of item.data.fileChanges || []) {
        const file = files.get(change.path) || { path: change.path, changes: [] };
        file.changes.push(change);
        files.set(change.path, file);
      }
    }
    if (!files.size) return null;
    const list = [...files.values()].map((file) => {
      const key = `file:${turn.key}:${file.path}`;
      const counts = AD.tools.lineCounts(file.changes);
      const last = file.changes.at(-1);
      // Successive edits of one file are shown one after the other.
      const merged = {
        ...last,
        ...counts,
        kind: file.changes[0].kind === "add" && last.kind !== "delete" ? "add" : last.kind,
        diff: file.changes.map((change) => change.diff).filter(Boolean).join("\n"),
      };
      return { key, open: AD.isOpen(key), all: AD.isOpen(`all:${key}`), merged };
    });
    const total = AD.tools.lineCounts(list.map((file) => file.merged));
    return {
      key: `files:${turn.key}`,
      signature: JSON.stringify(list.map((file) => [file.key, file.open, file.all, file.merged.diff])),
      create() {
        return h("div", { class: "files" },
          h("div", { class: "files-head" },
            h("span", null, `已更改 ${list.length} 个文件`), AD.stats(total.additions, total.deletions)),
          list.map(({ key, open, merged }) => {
            const resolved = AD.resolvePath(merged.path);
            return h("div", { class: "file" },
              h("div", { class: "file-row" },
                AD.disclosure(key, open, "file-toggle",
                  AD.pathLabel(merged.path),
                  merged.kind === "add" && h("span", { class: "badge" }, "新建"),
                  merged.kind === "delete" && h("span", { class: "badge" }, "删除"),
                  AD.stats(merged.additions, merged.deletions)),
                resolved && h("a", { class: "file-open", "data-kind": "file", "data-target": resolved, tabindex: 0, role: "link", title: "打开文件" }, AD.icon("file")),
                AD.copyButton(merged.diff)),
              open && AD.tools.diff(merged, key, false));
          }));
      },
    };
  }

  // `rev` returns an item's revision; `running` marks the turn still being worked on.
  function describe(turn, rev, running) {
    const blocks = [];
    if (turn.user) blocks.push(userBlock(turn.user, rev(turn.user)));
    const items = turn.items.filter(isVisible);
    const render = (list) => grouped(list, rev, running);

    if (turn.end && !running) {
      // The answer is the last run of assistant messages; everything before it was the work.
      let end = items.findLastIndex((item) => item.type === "assistant") + 1;
      let start = end;
      while (start > 0 && items[start - 1].type === "assistant") start -= 1;
      if (!end) start = end = items.length;
      const before = items.slice(0, start);
      const work = before.filter((item) => !isProblem(item));
      if (work.length || turn.end.data.status !== "completed") blocks.push(turnHeader(turn, work, rev));
      blocks.push(...render(before.filter(isProblem)), ...render(items.slice(start, end)), ...render(items.slice(end)));
    } else {
      blocks.push(...render(items));
    }
    if (!running) {
      const files = filesBlock(turn, rev);
      if (files) blocks.push(files);
    }
    return blocks;
  }

  AD.turns = { describe };
})();
