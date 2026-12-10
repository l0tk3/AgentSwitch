/** A folder path completed the way zsh does it (2026-12-10, user #310: 任何需要输入路径的地方都应该加上zsh级别的目录补全和
 *  提示; docs/files-v0.md §15). The same rules as the Mac's PathCompletion and the phones': what is typed split at its
 *  last `/`, the folders matching the word (as typed, else whatever the case, else holding it), Tab writing the one
 *  folder or the start they share, else going through them. The folders come from the service's own `GET /files`. */

/** `~/Desktop/Pro` → head `~/Desktop/`, folder `~/Desktop/`, word `Pro`; `Des` and `~` → the home folder, written
 *  `~/` before what is taken; a relative `a/b` is under the home folder too. */
export function split(typed) {
  const text = typed.replace(/^ +/, "");
  if (text === "~") return { head: "~/", folder: "~", word: "" };
  const slash = text.lastIndexOf("/");
  if (slash < 0) return { head: "~/", folder: "~", word: text };
  const head = text.slice(0, slash + 1);
  const word = text.slice(slash + 1);
  if (head.startsWith("/") || head.startsWith("~/")) return { head, folder: head, word };
  return { head: `~/${head}`, folder: `~/${head}`, word };
}

const byName = (a, b) => a.localeCompare(b, undefined, { sensitivity: "base" });

/** The names matching `word`, in zsh's order, sorted without regard to case. */
export function matches(names, word) {
  const sorted = [...names].sort(byName);
  if (!word) return sorted;
  const exact = sorted.filter((n) => n.startsWith(word));
  if (exact.length) return exact;
  const lower = word.toLowerCase();
  const folded = sorted.filter((n) => n.toLowerCase().startsWith(lower));
  if (folded.length) return folded;
  return sorted.filter((n) => n.toLowerCase().includes(lower));
}

/** The longest start the names share, compared without regard to case and written as the first one has it. */
export function commonPrefix(names) {
  if (!names.length) return "";
  const first = names[0];
  let length = first.length;
  for (const name of names.slice(1)) {
    let n = 0;
    while (n < length && n < name.length && first[n].toLowerCase() === name[n].toLowerCase()) n++;
    length = n;
  }
  return first.slice(0, length);
}

/** What the first Tab does: `{write}` (one folder, with `/`; or the start they share), `{cycle: true}`, or null. */
export function tab(typed, found) {
  const s = split(typed);
  if (found.length === 1) return { write: `${s.head}${found[0]}/` };
  if (!found.length) return null;
  const prefix = commonPrefix(found);
  if (prefix.length >= s.word.length && prefix !== s.word && found.every((n) => n.toLowerCase().startsWith(prefix.toLowerCase()))) return { write: s.head + prefix };
  return { cycle: true };
}

/** The folder completion of one input: a list under it as it is typed; Tab / ⇧Tab, ↑↓, → at the end, ↩ and Esc as zsh
 *  has them, each taken before the page's own keys only when the list has a use for it. `level(folder, hidden)` gives
 *  `{names, more}` (folders only) or null. */
export function attach(input, level) {
  const list = document.createElement("div");
  list.className = "path-complete";
  list.hidden = true;
  input.closest(".folder")?.after(list);
  let cache = new Map();
  let found = [];
  let more = 0;
  let lit = -1;
  let cycling = null;
  let wrote = null;
  let dismissed = false;
  let timer = 0;
  let asked = 0;

  const keyOf = (s) => s.folder + (s.word.startsWith(".") ? "\0h" : "");
  const shown = () => document.activeElement === input && !dismissed && found.length > 0;

  function draw() {
    list.hidden = !shown();
    if (list.hidden) return;
    const word = cycling ? "" : split(input.value).word;
    list.replaceChildren(...found.map((name, i) => {
      const row = document.createElement("button");
      row.type = "button";
      row.className = `row${i === lit ? " on" : ""}${name.startsWith(".") ? " dim" : ""}`;
      const at = word ? name.toLowerCase().indexOf(word.toLowerCase()) : -1;
      const glyph = document.createElement("span");
      glyph.className = "glyph";
      glyph.textContent = "▸";
      const label = document.createElement("span");
      if (at >= 0) {
        const hit = document.createElement("b");
        hit.textContent = name.slice(at, at + word.length);
        label.append(name.slice(0, at), hit, name.slice(at + word.length));
      } else label.append(name);
      row.append(glyph, label);
      // Taken on mousedown, before the input loses the keyboard.
      row.addEventListener("mousedown", (e) => { e.preventDefault(); take(name); });
      return row;
    }), ...(more > 0 ? [Object.assign(document.createElement("div"), { className: "more", textContent: `+${more}` })] : []));
    list.children[lit]?.scrollIntoView({ block: "nearest" });
  }

  function put(text) {
    wrote = text;
    input.value = text;
    input.setSelectionRange(text.length, text.length);
    input.dispatchEvent(new Event("input", { bubbles: true }));
  }

  function show(s) {
    if (cycling) return;
    const lv = cache.get(keyOf(s));
    found = lv ? matches(lv.names, s.word) : [];
    more = lv && !s.word ? lv.more : 0;
    if (lit >= found.length) lit = -1;
    draw();
  }

  function refresh(delay) {
    const s = split(input.value);
    const key = keyOf(s);
    clearTimeout(timer);
    if (cache.has(key)) return show(s);
    const n = ++asked;
    timer = setTimeout(async () => {
      let lv = null;
      try { lv = await level(s.folder, s.word.startsWith(".")); } catch { lv = null; }
      if (n !== asked) return;
      cache.set(key, lv ?? { names: [], more: 0 });
      if (split(input.value).folder === s.folder) show(split(input.value));
    }, delay ? 150 : 0);
  }

  function take(name) {
    const head = cycling?.head ?? split(input.value).head;
    cycling = null;
    lit = -1;
    put(`${head}${name}/`);
    refresh(false);
  }

  input.addEventListener("input", () => {
    if (input.value === wrote) return;
    wrote = null;
    cycling = null;
    lit = -1;
    dismissed = false;
    refresh(true);
  });
  input.addEventListener("focus", () => { cache = new Map(); dismissed = false; refresh(false); });
  input.addEventListener("blur", () => { lit = -1; cycling = null; list.hidden = true; });
  input.addEventListener("keydown", (e) => {
    if (e.isComposing || e.keyCode === 229) return;
    const stop = () => { e.preventDefault(); e.stopPropagation(); };
    if (e.key === "Tab") {
      stop();
      if (cycling) {
        const count = cycling.names.length;
        lit = ((lit < 0 ? (e.shiftKey ? 0 : -1) : lit) + (e.shiftKey ? -1 : 1) + count) % count;
        put(cycling.head + cycling.names[lit]);
        return draw();
      }
      const s = split(input.value);
      const lv = cache.get(keyOf(s));
      const all = lv ? matches(lv.names, s.word) : found;
      const did = tab(input.value, all);
      if (!did) return;
      if (did.write) { put(did.write); refresh(false); return; }
      cycling = { head: s.head, names: all };
      found = all;
      dismissed = false;
      lit = e.shiftKey ? all.length - 1 : 0;
      put(s.head + all[lit]);
      return draw();
    }
    if (!shown()) return;
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      stop();
      const count = found.length;
      lit = lit < 0 ? (e.key === "ArrowDown" ? 0 : count - 1) : (lit + (e.key === "ArrowDown" ? 1 : -1) + count) % count;
      return draw();
    }
    const atEnd = input.selectionStart === input.value.length && input.selectionEnd === input.value.length;
    if ((e.key === "Enter" || (e.key === "ArrowRight" && atEnd)) && lit >= 0) { stop(); return take(found[lit]); }
    if (e.key === "Escape") { stop(); dismissed = true; lit = -1; cycling = null; draw(); }
  }, true);
  return list;
}
