/** The models a Codex terminal under a profile that pays by a key may use (docs/profiles-v0.md §3.6, user #839).
 *
 *  Codex checks a model by its own catalog: `/model <name>` in its prompt, its picker, and the app-server's `model/list`
 *  that the service changes models through — a name outside it is refused there and never sent ("Model '…' is
 *  unavailable. Use /model to see available models.", codex-rs tui/src/chatwidget/model_command.rs). Its catalog is
 *  OpenAI's own models; a relay serves others (`gpt-daybreak-blue-latest`). So a terminal under such a profile is
 *  started with a catalog of its own (`-c model_catalog_json=<file>`, which Codex reads at its start, 0.172): the
 *  models the relay listed for the key, kept with the profile (profiles/apiKeys.ts).
 *
 *  An entry's shape is Codex's own (`ModelInfo`), taken from the catalog it keeps itself (`models_cache.json` in its
 *  home folder): a name it knows keeps its entry as it is; any other is a copy of one it lists, under the relay's name.
 *  No cache to take the shape from (Codex never fetched its catalog here): no file, and the terminal starts as before.
 *  Tried 2026-11-29 against 0.172 with a local fake relay: `model/list` gave the catalog's names, and a turn on
 *  `gpt-daybreak-blue-latest` went to the relay's `/v1/responses` with that name. */

import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

type Entry = Record<string, unknown> & { slug?: unknown; visibility?: unknown; supported_in_api?: unknown };

/** Codex's own catalog, as it keeps it (`{ models: [...] }`), from the first of `files` there is; null without one. */
function codexOwn(files: readonly string[]): Entry[] | null {
  for (const file of files) {
    try {
      if (!existsSync(file)) continue;
      const models = (JSON.parse(readFileSync(file, "utf8")) as { models?: unknown }).models;
      if (Array.isArray(models) && models.length) return models.filter((m): m is Entry => !!m && typeof m === "object" && typeof (m as Entry).slug === "string");
    } catch { /* the next */ }
  }
  return null;
}

/** The catalog for `names`, in their order: Codex's own entry for a name it has, else a copy of `template` under the
 *  name. Null when there is nothing to take the shape from, or no name. */
export function codexCatalog(names: readonly string[], own: readonly Entry[]): { models: Entry[] } | null {
  const wanted = [...new Set(names.filter(Boolean))];
  // The shape: one it shows in its picker and sends to the API, else any.
  const template = own.find((m) => m.visibility === "list" && m.supported_in_api === true) ?? own[0];
  if (!wanted.length || !template) return null;
  const models = wanted.map((slug, i): Entry => {
    const known = own.find((m) => m.slug === slug);
    if (known) return { ...known, visibility: "list" };
    // What the template says of itself in words, and what it would offer instead, is its own: left out. Its
    // instructions (`model_messages`, `base_instructions`) stay: Codex refuses a catalog with an entry that has
    // neither, and then does not start at all (0.172: "missing both `base_instructions` and
    // `model_messages.instructions_template`").
    return { ...structuredClone(template), slug, display_name: slug, description: null, upgrade: null, availability_nux: null, visibility: "list", priority: i };
  });
  return { models };
}

/** The catalog written to `dir` (the terminal's own folder) for `names`; its path, or null when there is none to write.
 *  `cacheFiles`: where Codex keeps its own catalog, first the folder it runs in. */
export function writeCodexCatalog(dir: string, names: readonly string[], cacheFiles: readonly string[]): string | null {
  const own = codexOwn(cacheFiles);
  const catalog = own && codexCatalog(names, own);
  if (!catalog) return null;
  const file = join(dir, "codex-models.json");
  try { writeFileSync(file, JSON.stringify(catalog), { mode: 0o600 }); return file; } catch { return null; }
}
