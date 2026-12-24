import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, expect, it } from "vitest";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { RoomKit } from "../src/rooms/kit.js";
import type { SeatLive } from "../src/rooms/state.js";
import { RoomStore } from "../src/rooms/store.js";

const was = (name: string) => ({ agent: "claude-code", name, cwd: `/work/${name}`, model: "fable", profile: null });

/** A room of three sessions (lead is an admin). */
function made() {
  const store = new RoomStore(mkdtempSync(join(tmpdir(), "as-roomt-")), () => Date.now());
  const room = store.create({ name: "r" });
  store.seat(room.id, { terminal: "t1", was: was("lead"), canAdd: true });
  store.seat(room.id, { terminal: "t2", was: was("web") });
  store.seat(room.id, { terminal: "t3", was: was("mac") });
  const seat = (terminal: string): SeatLive | null => ({ state: "busy", card: { agent: "claude-code", name: terminal, cwd: "/w", model: null, profile: null, mode: "default", node: null } });
  const delivery = new RoomDelivery({ store, seat });
  const kit = new RoomKit({ store, seat, delivery });
  return { store, room, kit, delivery };
}

describe("a room's shared folder through the service", () => {
  it("the same picture put again is the one there is, not another copy (user #1708)", () => {
    const { store, room } = made();
    const one = store.putFile(room.id, "pasted.png", Buffer.from("same"));
    expect(store.putFile(room.id, "pasted-20261214-231150.png", Buffer.from("same"))).toEqual(one);
    expect(store.putFile(room.id, "pasted.png", Buffer.from("else")).name).toBe("pasted-2.png");
    // Different names of the same bytes stay distinct (review #1731); same name + bytes reuses without -2/-3 (#5378).
    const alpha = store.putFile(room.id, "alpha.md", Buffer.from("同一段"));
    expect(alpha.name).toBe("alpha.md");
    expect(store.putFile(room.id, "beta.md", Buffer.from("同一段")).name).toBe("beta.md");
    expect(store.putFile(room.id, "alpha.md", Buffer.from("同一段"))).toEqual(alpha);
    const alphaV2 = store.putFile(room.id, "alpha.md", Buffer.from("改过"));
    expect(alphaV2.name).toBe("alpha-2.md");
    expect(store.putFile(room.id, "alpha.md", Buffer.from("改过"))).toEqual(alphaV2);
  });
});

describe("topics (user #568: 类似飞书的 topic 机制)", () => {
  it("go to their people: the user's to all of them, a session's naming nobody to nobody, a name brings one in", () => {
    const { store, room } = made();
    store.post(room.id, { from: "you", text: "@web 登录后跳回首页了" });                                  // #1
    expect(store.post(room.id, { from: "web", text: "回调地址的问题", topic: 1 }).to).toEqual([]);        // #2 names nobody: nobody woken
    const mine = store.post(room.id, { from: "you", text: "改哪里？", topic: 1 });                         // #3
    expect(mine.topic).toBe(1);
    expect(mine.to).toEqual(["web"]);                                                                    // its people, not the admin
    expect(store.post(room.id, { from: "web", text: "@mac 网关你看下", topic: 1 }).to).toEqual(["mac"]); // #4 brings mac in
    expect([...store.topicPeople(room.id, 1)].sort()).toEqual(["mac", "web", "you"]);
    // A reply to a reply in a topic is in the topic; asking for a reply's topic is asking for its topic.
    expect(store.post(room.id, { from: "mac", text: "看了", replyTo: 4 }).topic).toBe(1);
    expect(store.post(room.id, { from: "mac", text: "没问题", topic: 4 }).topic).toBe(1);
    // A quote of the first message in the room's talk stays in the room's talk.
    expect(store.post(room.id, { from: "you", text: "@lead 你也看看", replyTo: 1 }).topic).toBeUndefined();
    expect(() => store.post(room.id, { from: "you", text: "x", topic: 99 })).toThrow(/no #99/);
  });

  it("are not the unread of who has no part in them, unless sent to the room as well", () => {
    const { store, room } = made();
    store.post(room.id, { from: "you", text: "@web 看一下" });
    store.post(room.id, { from: "web", text: "细节一", topic: 1 });
    store.post(room.id, { from: "web", text: "细节二", topic: 1 });
    expect(store.unreadOf(room.id, "mac").map((m) => m.seq)).toEqual([1]);
    expect(store.unreadCounts(room.id).get("mac")).toBe(1);
    store.post(room.id, { from: "web", text: "结论：改回调", topic: 1, alsoRoom: true });
    expect(store.unreadOf(room.id, "mac").map((m) => m.seq)).toEqual([1, 4]);
  });

  it("close with what they came to, open again with a reply, and are counted for the screens", () => {
    const { store, room } = made();
    store.post(room.id, { from: "you", text: "@web 看一下" });
    store.post(room.id, { from: "web", text: "一", topic: 1 });
    store.post(room.id, { from: "lead", text: "二", topic: 1 });
    expect(store.topicsOf(room.id)["1"]).toMatchObject({ replies: 2, last: { seq: 3, from: "lead" }, people: ["web", "lead"] });
    store.closeTopic(room.id, 1, "web", "回调改到新域名");
    expect(store.topicsOf(room.id)["1"]!.closed).toMatchObject({ by: "web", text: "回调改到新域名" });
    expect(() => store.closeTopic(room.id, 2, "web", "x")).toThrow(/not where a topic hangs/);
    expect(() => store.closeTopic(room.id, 1, "web", "  ")).toThrow(/Say what/);
    store.post(room.id, { from: "web", text: "又出现了", topic: 1 });
    expect(store.topicsOf(room.id)["1"]!.closed).toBeUndefined();
    store.topicMark(room.id, 1, { follow: true, seen: 4 });
    expect(store.topicsOf(room.id)["1"]).toMatchObject({ followers: ["you"], seen: 4 });
    // A follower is one of its people.
    expect(store.topicPeople(room.id, 1).has("you")).toBe(true);
  });

  it("woken for one in a topic and one in the room at once: each is to be answered where it was said (review #1962)", async () => {
    const { store, room, kit, delivery } = made();
    store.post(room.id, { from: "you", text: "@web 登录后跳回首页了" });
    await kit.call("t2", "room_post", { text: "@lead 回调地址谁管？", topic: 1 });
    await kit.call("t2", "room_post", { text: "@lead 今晚谁值班？" });
    const woken = delivery.atTurnEnd("t1")!;
    expect(woken).toContain("回调地址谁管？ [in topic #1: answer there, room_post { topic: 1 }]");
    expect(woken).toContain("Answer in the room, not the terminal");
    // A report in a topic is not taken for a question (review #1968).
    await kit.call("t2", "room_post", { text: "@lead 回调改好了", topic: 1, expects: "none" });
    await kit.call("t2", "room_post", { text: "@lead 明早发版" });
    expect(delivery.atTurnEnd("t1")!).toContain("回调改好了 [in topic #1: no reply expected; anything to add goes there, room_post { topic: 1 }]");
  });

  it("are read in their topic by a session, and the room's pages show their first message with how far they went", async () => {
    const { store, room, kit, delivery } = made();
    store.post(room.id, { from: "you", text: "@web 登录后跳回首页了" });
    await kit.call("t2", "room_post", { text: "我开个话题说", topic: 1 });
    await kit.call("t2", "room_post", { text: "@lead 回调地址谁管？", topic: 1 });
    // Who it was given to is told it is in a topic and where to answer.
    const woken = delivery.atTurnEnd("t1")!;
    expect(woken).toContain("Topic: #1");
    expect(woken).toContain("Answer in its topic: room_post { topic: 1 }");
    // What it asks others about it stays there too (user #1952).
    expect(woken).toContain("What you ask or hand on to others about it goes in the topic too");
    expect(woken).not.toContain("Answer in the room, not the terminal");
    store.post(room.id, { from: "you", text: "今晚别动 main" });
    const page = (await kit.call("t1", "room_read", { before: 99 })).text;
    expect(page).toContain("[topic: 2 replies, last @web: room_read { topic: 1 }]");
    expect(page).not.toContain("我开个话题说");                               // the topics' replies are read in them
    const topic = (await kit.call("t1", "room_read", { topic: 1 })).text;
    expect(topic).toContain("Topic #1, from: #1");
    expect(topic).toContain("Reply in it: room_post { topic: 1 }");
    expect(topic).toContain("我开个话题说");
    // Closed by who began it or an admin; the room's pages show it as what it came to.
    expect((await kit.call("t3", "room_update", { what: "close_topic", topic: 1, text: "x" })).isError).toBe(true);
    expect((await kit.call("t1", "room_update", { what: "close_topic", topic: 1, text: "回调改到新域名" })).text).toContain("closed");
    expect((await kit.call("t3", "room_read", { before: 99 })).text).toContain("[topic closed, 2 replies: 回调改到新域名]");
    // A reply in it says where it went.
    expect((await kit.call("t2", "room_post", { text: "补充", topic: 1, also_room: true })).text).toContain("topic #1 of \"r\" (and the room)");
  });
});

describe("tasks as topics (user #568: 任务即话题)", () => {
  it("a task's first message is its topic; its changes are lines there that wake nobody; done closes it with the note, undone opens it", () => {
    const { store, room, delivery } = made();
    const task = store.addTask(room.id, "you", { title: "登录页", owner: "web", detail: "回调地址改到新域名" });
    const root = store.last(room.id)!;
    expect(task.topic).toBe(root.seq);
    expect(root).toMatchObject({ from: "you", to: ["web"], task: task.n, text: "@web 登录页\n\n回调地址改到新域名" });
    // The one it was given to is told to split it and hand parts to subagents.
    expect(delivery.atTurnEnd("t2")).toContain(`#${root.seq} is yours to do: break it into steps`);
    store.setTask(room.id, "web", 1, { state: "doing" });
    const line = store.last(room.id)!;
    expect(line).toMatchObject({ from: "web", to: [], topic: root.seq, task: 1, text: "〔状态〕→ 进行中 · web" });
    // The user's line in a topic would go to its people: the list's own does not.
    store.setTask(room.id, "you", 1, { state: "done", note: "已上线" });
    expect(store.topicsOf(room.id)[String(root.seq)]!.closed).toMatchObject({ text: "已上线" });
    expect(store.last(room.id)).toMatchObject({ from: "you", to: [], topic: root.seq, text: "〔状态〕→ 完成 · web：已上线" });
    store.setTask(room.id, "you", 1, { state: "doing" });
    expect(store.topicsOf(room.id)[String(root.seq)]!.closed).toBeUndefined();
    // Not counted as what the user said.
    expect(store.get(room.id).stats["you"]?.posts ?? 0).toBe(0);
  });

  it("blocked says why in the topic, to the one that asked for it and the user", () => {
    const { store, room } = made();
    store.addTask(room.id, "lead", { title: "接口" });
    const root = store.last(room.id)!;
    expect(root.to).toEqual([]);
    store.setTask(room.id, "web", 1, { state: "blocked", note: "等密钥" });
    expect(store.last(room.id)).toMatchObject({ from: "web", topic: root.seq, text: "〔状态〕@lead @you 「接口」卡住了：等密钥" });
    expect(store.last(room.id)!.to.slice().sort()).toEqual(["lead", "you"]);
  });
});

describe("a chain of replies is one conversation (user #1493, #1497)", () => {
  it("is listed with the topics, for the apps and the sessions, and read whole from any of it (user #1508, #1512)", async () => {
    const { store, room, kit } = made();
    store.post(room.id, { from: "you", text: "我说a" });                                   // #1
    store.post(room.id, { from: "web", text: "我说b", replyTo: 1 });                        // #2
    store.post(room.id, { from: "you", text: "我说c", replyTo: 2 });                        // #3
    store.post(room.id, { from: "you", text: "@web 开个话题" });                            // #4
    store.post(room.id, { from: "web", text: "话题里的话", topic: 4 });                      // #5
    store.post(room.id, { from: "you", text: "没人回的" });                                 // #6
    expect(store.threadsOf(room.id)).toEqual({ "1": { kind: "thread", replies: 2, last: { seq: 3, from: "you", at: expect.any(Number) }, people: ["web", "you"],
      recent: [expect.objectContaining({ seq: 2, from: "web", text: "我说b" }), expect.objectContaining({ seq: 3, text: "我说c" })], title: "我说a", following: true } });
    expect(Object.keys(store.topicsOf(room.id))).toEqual(["4"]);

    // A session in neither finds both, the latest first, and reads either whole from any of its messages.
    const list = (await kit.call("t3", "room_topics", {})).text;
    expect(list).toContain("has no topics with a status yet");
    expect(list.indexOf("#4 @web 开个话题 — 1 reply (topic), last @web")).toBeGreaterThan(-1);
    expect(list.indexOf("#1 我说a — 2 replies (replies in the room), last @you")).toBeGreaterThan(list.indexOf("#4 @web"));
    expect(list).not.toContain("没人回的");
    const chain = (await kit.call("t3", "room_read", { topic: 3 })).text;
    expect(chain).toContain("Topic #1");
    expect(chain).toContain("#2 ");
    expect(chain).toContain("#3 ");
    expect(chain).not.toContain("#4 ");
    expect((await kit.call("t3", "room_read", { topic: 5 })).text).toContain("话题里的话");

    // A topic opened from the chain's first message: listed as that topic, not twice.
    store.post(room.id, { from: "you", text: "在a的话题里说", topic: 2 });                   // #7
    expect(store.threadsOf(room.id)).toEqual({});
    expect(store.topicsOf(room.id)["1"]).toMatchObject({ replies: 1, answers: 2 });
    // The latest chains only.
    store.post(room.id, { from: "web", text: "回6", replyTo: 6 });
    store.post(room.id, { from: "web", text: "再回一句", replyTo: 8 });
    store.post(room.id, { from: "web", text: "回6的另一句", replyTo: 6 });
    expect(Object.keys(store.threadsOf(room.id, 1))).toEqual(["6"]);
    // Followed when the user began it or answered in it (helper #1520), not when only members talk.
    store.post(room.id, { from: "web", text: "web 说的" });                                  // #11
    store.post(room.id, { from: "lead", text: "lead 回的", replyTo: 11 });                   // #12
    expect([store.threadsOf(room.id)["6"]!.following, store.threadsOf(room.id)["11"]!.following]).toEqual([true, false]);
    store.post(room.id, { from: "you", text: "我也说一句", replyTo: 12 });
    expect(store.threadsOf(room.id)["11"]!.following).toBe(true);
  });

  it("b answers a, c answers b: both a's; a topic opened from any of them is the whole of it", () => {
    const { store, room } = made();
    store.post(room.id, { from: "you", text: "我说a" });                                   // #1
    const b = store.post(room.id, { from: "you", text: "我说b", replyTo: 1 });              // #2
    const c = store.post(room.id, { from: "you", text: "我说c", replyTo: 2 });              // #3
    store.post(room.id, { from: "you", text: "另一件事" });                                 // #4
    expect([b.thread, c.thread, b.topic, c.topic]).toEqual([1, 1, undefined, undefined]);
    for (const n of [1, 2, 3]) expect(store.topicMessages(room.id, n).map((m) => m.seq)).toEqual([1, 2, 3]);
    expect([...store.replyCounts(room.id, [1, 2, 3])]).toEqual([[1, 2]]);
    expect(store.find(room.id, { replyTo: 2 }, 10).messages.map((m) => m.seq)).toEqual([2, 3]);
    // Said in the topic opened from c: a's topic, on its page with the chain.
    expect(store.post(room.id, { from: "you", text: "在话题里说", topic: 3 }).topic).toBe(1);   // #5
    expect(store.topicMessages(room.id, 2).map((m) => m.seq)).toEqual([1, 2, 3, 5]);
    expect(store.topicsOf(room.id)["1"]).toMatchObject({ replies: 1, answers: 2 });
  });

  it("a topic begun before from a reply of a chain goes to the chain's first message, its state with it: listed once, read the same from any of it (review #1614)", () => {
    const home = mkdtempSync(join(tmpdir(), "as-roomt-"));
    let store = new RoomStore(home, () => Date.now());
    const room = store.create({ name: "r" });
    store.post(room.id, { from: "you", text: "a" });                // #1
    store.post(room.id, { from: "you", text: "b", replyTo: 1 });    // #2
    store.post(room.id, { from: "you", text: "c", topic: 2 });      // #3: #1's topic now — as it was before, #2's
    store.post(room.id, { from: "you", text: "d", replyTo: 3 });    // #4: in the topic
    const raw = new DatabaseSync(join(home, "rooms.db"));
    for (const m of store.messages(room.id).filter((m) => m.seq >= 3)) raw.prepare("UPDATE messages SET topic = 2, body = ? WHERE room = ? AND seq = ?").run(JSON.stringify({ ...m, topic: 2 }), room.id, m.seq);
    const state = JSON.parse((raw.prepare("SELECT state FROM rooms WHERE id = ?").get(room.id) as { state: string }).state) as Record<string, unknown>;
    raw.prepare("UPDATE rooms SET state = ? WHERE id = ?").run(JSON.stringify({ ...state, topics: { "2": { followers: ["web"], seen: 4, closed: { at: 1, by: "you", text: "好了" } } } }), room.id);
    raw.exec("PRAGMA user_version = 0");
    raw.close();
    store = new RoomStore(home, () => Date.now());
    expect(store.messages(room.id).map((m) => m.topic)).toEqual([undefined, undefined, 1, 1]);
    expect(Object.keys(store.topicsOf(room.id))).toEqual(["1"]);
    expect(store.threadsOf(room.id)).toEqual({});
    expect(store.topicsOf(room.id)["1"]).toMatchObject({ followers: ["web"], seen: 4, closed: { text: "好了" }, replies: 2 });
    for (const n of [1, 2, 3, 4]) {
      expect(store.topicMessages(room.id, n).map((m) => m.seq), `#${n}`).toEqual([1, 2, 3, 4]);
      expect(store.find(room.id, { conversation: store.threadOf(room.id, n) }, 10).messages.map((m) => m.seq), `#${n}`).toEqual([2, 3, 4]);
    }
    // Opened again: nothing more to move.
    expect(new RoomStore(home, () => Date.now()).messages(room.id).map((m) => m.topic)).toEqual([undefined, undefined, 1, 1]);
  });

  it("the replies given another first by a service of before are put right: one chain, listed once, read whole (review #1690)", () => {
    for (const version of [0, 2]) {
      const home = mkdtempSync(join(tmpdir(), "as-roomt-"));
      let store = new RoomStore(home, () => Date.now());
      const room = store.create({ name: "r" });
      store.post(room.id, { from: "you", text: "a" });                // #1
      store.post(room.id, { from: "you", text: "b", replyTo: 1 });    // #2: read in from a file, no first
      store.post(room.id, { from: "you", text: "c", replyTo: 2 });    // #3: given #2 as its first, as 1.5.15 did
      store.post(room.id, { from: "you", text: "d", replyTo: 3 });    // #4: so too
      const raw = new DatabaseSync(join(home, "rooms.db"));
      for (const m of store.messages(room.id).slice(1)) {
        const { thread: _, ...rest } = m;
        raw.prepare("UPDATE messages SET body = ? WHERE room = ? AND seq = ?").run(JSON.stringify(m.seq === 2 ? rest : { ...rest, thread: 2 }), room.id, m.seq);
      }
      raw.exec(`PRAGMA user_version = ${version}`);
      raw.close();
      store = new RoomStore(home, () => Date.now());
      expect(store.messages(room.id).map((m) => m.thread), `version ${version}`).toEqual([undefined, 1, 1, 1]);
      expect(Object.keys(store.threadsOf(room.id))).toEqual(["1"]);
      for (const n of [1, 4]) expect(store.topicMessages(room.id, n).map((m) => m.seq)).toEqual([1, 2, 3, 4]);
    }
  });

  it("what is kept of a topic is kept by the first message of the chain, whichever of it is named (review #1687)", async () => {
    const { store, room, kit } = made();
    store.post(room.id, { from: "you", text: "a" });                // #1
    store.post(room.id, { from: "web", text: "b", replyTo: 1 });    // #2
    store.post(room.id, { from: "you", text: "c", replyTo: 2 });    // #3
    store.topicMark(room.id, 2, { follow: true, seen: 3 });
    store.closeTopic(room.id, 3, "you", "好了");
    expect(Object.keys(store.get(room.id).topics)).toEqual(["1"]);
    expect(store.get(room.id).topics["1"]).toMatchObject({ followers: ["you"], seen: 3, closed: { text: "好了" } });
    const task = store.addTask(room.id, "web", { title: "做", topic: 2 });
    expect(task.topic).toBe(1);
    expect(store.statusOf(room.id, 3)?.n).toBe(task.n);
    store.closeTopic(room.id, 1, "you", null);
    // Who may close it is looked at on the first: @web began #2, not #1.
    expect((await kit.call("t2", "room_update", { what: "close_topic", topic: 2, text: "定了" })).text).toContain("Only @you, who began it");
    expect((await kit.call("t1", "room_update", { what: "close_topic", topic: 3, text: "定了" })).text).toContain("Topic #1 is closed");
    // One said in a topic is not where one hangs: refused as before.
    const inTopic = store.post(room.id, { from: "you", text: "在话题里", topic: 1 });
    expect(() => store.closeTopic(room.id, inTopic.seq, "you", "x")).toThrow(/not where a topic hangs/);
  });

  it("a topic moved to the chain's first that has a status of its own: that one stays the first's, the other kept as it was (review #1686)", () => {
    for (const order of [[2, 1], [1, 2]]) {
      const home = mkdtempSync(join(tmpdir(), "as-roomt-"));
      let store = new RoomStore(home, () => Date.now());
      const room = store.create({ name: "r" });
      store.post(room.id, { from: "you", text: "a" });               // #1
      store.post(room.id, { from: "you", text: "b", replyTo: 1 });   // #2
      store.post(room.id, { from: "you", text: "c", topic: 1 });     // #3: #2's topic, as before
      const raw = new DatabaseSync(join(home, "rooms.db"));
      const m3 = store.messages(room.id).at(-1)!;
      raw.prepare("UPDATE messages SET topic = 2, body = ? WHERE room = ? AND seq = 3").run(JSON.stringify({ ...m3, topic: 2 }), room.id);
      const state = JSON.parse((raw.prepare("SELECT state FROM rooms WHERE id = ?").get(room.id) as { state: string }).state) as Record<string, unknown>;
      const tasks = order.map((topic, i) => ({ n: i + 1, title: topic === 1 ? "一的" : "二的", state: "doing", by: "you", createdAt: i, updatedAt: i, topic }));
      raw.prepare("UPDATE rooms SET state = ? WHERE id = ?").run(JSON.stringify({ ...state, tasks, lastTask: 2 }), room.id);
      raw.exec("PRAGMA user_version = 0");
      raw.close();
      store = new RoomStore(home, () => Date.now());
      expect(store.statusOf(room.id, 1)?.title, `${order}`).toBe("一的");
      expect(store.get(room.id).tasks.map((t) => [t.title, t.topic]).sort()).toEqual([["一的", 1], ["二的", 2]]);
    }
  });

  it("a status left on a reply beside its first's is that reply's: shown, done and closed as #2, the first's untouched (review #1732)", async () => {
    const home = mkdtempSync(join(tmpdir(), "as-roomt-"));
    let store = new RoomStore(home, () => Date.now());
    const room = store.create({ name: "r" });
    store.seat(room.id, { terminal: "t1", was: was("lead"), canAdd: true });
    store.post(room.id, { from: "you", text: "a" });               // #1
    store.post(room.id, { from: "you", text: "b", replyTo: 1 });   // #2
    store.post(room.id, { from: "you", text: "c", topic: 1 });     // #3: #2's topic, as before
    const raw = new DatabaseSync(join(home, "rooms.db"));
    const m3 = store.messages(room.id).at(-1)!;
    raw.prepare("UPDATE messages SET topic = 2, body = ? WHERE room = ? AND seq = 3").run(JSON.stringify({ ...m3, topic: 2 }), room.id);
    const state = JSON.parse((raw.prepare("SELECT state FROM rooms WHERE id = ?").get(room.id) as { state: string }).state) as Record<string, unknown>;
    const tasks = [1, 2].map((topic) => ({ n: topic, title: topic === 1 ? "一的" : "二的", state: "doing", by: "you", createdAt: topic, updatedAt: topic, topic }));
    // Each closed with what it came to (review #1782: the reply's was lost, and its status opened the first's again).
    const topics = { "1": { closed: { at: 1, by: "you", text: "一结了" } }, "2": { closed: { at: 2, by: "you", text: "二结了" } } };
    raw.prepare("UPDATE rooms SET state = ? WHERE id = ?").run(JSON.stringify({ ...state, tasks, topics, lastTask: 2 }), room.id);
    raw.exec("PRAGMA user_version = 0");
    raw.close();
    store = new RoomStore(home, () => Date.now());
    // A topic of its own still, all of it.
    expect([store.get(room.id).topics[1]?.closed?.text, store.get(room.id).topics[2]?.closed?.text]).toEqual(["一结了", "二结了"]);
    expect(store.messages(room.id).find((m) => m.seq === 3)?.topic).toBe(2);
    const seat = (): SeatLive | null => ({ state: "busy", card: { agent: "claude-code", name: "t1", cwd: "/w", model: null, profile: null, mode: "default", node: null } });
    const kit = new RoomKit({ store, seat, delivery: new RoomDelivery({ store, seat }) });
    expect(store.statusOf(room.id, 2)?.title).toBe("二的");
    expect(store.statusOf(room.id, 1)?.title).toBe("一的");
    expect((await kit.call("t1", "room_topics", { action: "show", n: 2 })).text).toContain("二的");
    expect((await kit.call("t1", "room_topics", { action: "done", n: 2, note: "好了" })).isError).toBeFalsy();
    expect(store.get(room.id).tasks.map((t) => [t.title, t.state])).toEqual([["一的", "doing"], ["二的", "done"]]);
    // Its status said in its own topic: the first's stays closed with what it came to.
    expect(store.get(room.id).topics[1]?.closed?.text).toBe("一结了");
    expect(store.messages(room.id).filter((m) => m.text.startsWith("〔状态〕")).map((m) => m.topic)).toEqual([2]);
    expect(store.get(room.id).topics[2]?.closed?.text).toBe("好了");
  });

  it("two replies of one chain each with a status, the first with none: the first's goes to the chain's first, the other stays whole (review #1811)", () => {
    const home = mkdtempSync(join(tmpdir(), "as-roomt-"));
    let store = new RoomStore(home, () => Date.now());
    const room = store.create({ name: "r" });
    store.post(room.id, { from: "you", text: "a" });               // #1
    store.post(room.id, { from: "you", text: "b", replyTo: 1 });   // #2
    store.post(room.id, { from: "you", text: "c", replyTo: 2 });   // #3
    store.post(room.id, { from: "you", text: "in 2", topic: 1 });  // #4: #2's topic, as before
    store.post(room.id, { from: "you", text: "in 3", topic: 1 });  // #5: #3's
    const raw = new DatabaseSync(join(home, "rooms.db"));
    for (const [seq, topic] of [[4, 2], [5, 3]] as const) {
      const m = store.messages(room.id).find((x) => x.seq === seq)!;
      raw.prepare("UPDATE messages SET topic = ?, body = ? WHERE room = ? AND seq = ?").run(topic, JSON.stringify({ ...m, topic }), room.id, seq);
    }
    const state = JSON.parse((raw.prepare("SELECT state FROM rooms WHERE id = ?").get(room.id) as { state: string }).state) as Record<string, unknown>;
    const tasks = [2, 3].map((topic) => ({ n: topic - 1, title: `${topic}的`, state: "doing", by: "you", createdAt: topic, updatedAt: topic, topic }));
    const topics = { "2": { closed: { at: 2, by: "you", text: "二结了" } }, "3": { closed: { at: 3, by: "you", text: "三结了" } } };
    raw.prepare("UPDATE rooms SET state = ? WHERE id = ?").run(JSON.stringify({ ...state, tasks, topics, lastTask: 2 }), room.id);
    raw.exec("PRAGMA user_version = 0");
    raw.close();
    store = new RoomStore(home, () => Date.now());
    // #2's went to #1; #3's, a status beside it now, stays #3's — its message with it.
    expect(store.get(room.id).tasks.map((t) => [t.title, t.topic])).toEqual([["2的", 1], ["3的", 3]]);
    expect([store.get(room.id).topics[1]?.closed?.text, store.get(room.id).topics[3]?.closed?.text]).toEqual(["二结了", "三结了"]);
    expect(store.messages(room.id).filter((m) => m.seq >= 4).map((m) => m.topic)).toEqual([1, 3]);
    expect(Object.keys(store.topicsOf(room.id)).sort()).toEqual(["1", "3"]);
  });

  it("a reply with a status beside its first's is read as its own from any of it, by the screens and the sessions; its status taken away, it is its chain's again (review #1812)", async () => {
    const home = mkdtempSync(join(tmpdir(), "as-roomt-"));
    let store = new RoomStore(home, () => Date.now());
    const room = store.create({ name: "r" });
    store.seat(room.id, { terminal: "t1", was: was("lead"), canAdd: true });
    store.post(room.id, { from: "you", text: "a" });               // #1
    store.post(room.id, { from: "you", text: "b", replyTo: 1 });   // #2
    store.post(room.id, { from: "you", text: "in 1", topic: 1 });  // #3
    store.post(room.id, { from: "you", text: "in 2", topic: 1 });  // #4: #2's topic, as before
    store.post(room.id, { from: "you", text: "c", replyTo: 1 });   // #5
    store.post(room.id, { from: "you", text: "in 2 again", topic: 1 }); // #6: #2's
    store.post(room.id, { from: "you", text: "in 2 last", topic: 1 });  // #7: #2's
    const raw = new DatabaseSync(join(home, "rooms.db"));
    for (const seq of [4, 6, 7]) {
      const m = store.messages(room.id).find((x) => x.seq === seq)!;
      raw.prepare("UPDATE messages SET topic = 2, body = ? WHERE room = ? AND seq = ?").run(JSON.stringify({ ...m, topic: 2 }), room.id, seq);
    }
    const state = JSON.parse((raw.prepare("SELECT state FROM rooms WHERE id = ?").get(room.id) as { state: string }).state) as Record<string, unknown>;
    const tasks = [1, 2].map((topic) => ({ n: topic, title: topic === 1 ? "一的" : "二的", state: "doing", by: "you", createdAt: topic, updatedAt: topic, topic }));
    raw.prepare("UPDATE rooms SET state = ? WHERE id = ?").run(JSON.stringify({ ...state, tasks, lastTask: 2 }), room.id);
    raw.exec("PRAGMA user_version = 0");
    raw.close();
    store = new RoomStore(home, () => Date.now());
    const seqs = (n: number) => store.topicPage(room.id, n).messages.map((m) => m.seq);
    // Opened from #2 or from what is said in its topic: #2's, from #2, as its status and close are (topicKey).
    for (const n of [2, 4, 7]) expect(seqs(n), `${n}`).toEqual([2, 4, 6, 7]);
    expect([store.rootOf(room.id, 7), store.topicPage(room.id, 7).root]).toEqual([store.topicKey(room.id, 2), 2]);
    // #1's: its chain said in the room and its own topic, not #2's.
    for (const n of [1, 3, 5]) expect(seqs(n), `${n}`).toEqual([1, 2, 3, 5]);
    expect(store.find(room.id, { conversation: 1 }, 50).messages.map((m) => m.seq)).toEqual([2, 3, 5]);
    const seat = (): SeatLive | null => ({ state: "busy", card: { agent: "claude-code", name: "t1", cwd: "/w", model: null, profile: null, mode: "default", node: null } });
    const kit = new RoomKit({ store, seat, delivery: new RoomDelivery({ store, seat }) });
    // The topic it is read as, and the lines said after its first.
    const read = async (topic: number) => {
      const text = (await kit.call("t1", "room_read", { topic })).text;
      return [Number(/^Topic #(\d+)/m.exec(text)?.[1]), ...[...text.matchAll(/^#(\d+) /gm)].map((m) => Number(m[1]))];
    };
    expect(await read(7)).toEqual([2, 4, 6, 7]);
    expect(await read(2)).toEqual([2, 4, 6, 7]);
    expect(await read(1)).toEqual([1, 2, 3, 5]);
    // Its status taken away: one conversation again, from #1, wherever it is opened.
    store.removeTask(room.id, "you", 2);
    expect(store.messages(room.id).filter((m) => [4, 6, 7].includes(m.seq)).map((m) => m.topic)).toEqual([1, 1, 1]);
    for (const n of [1, 2, 7]) expect(seqs(n), `${n}`).toEqual([1, 2, 3, 4, 5, 6, 7]);
    expect(store.get(room.id).tasks.map((t) => [t.title, t.topic])).toEqual([["一的", 1]]);
    expect(Object.keys(store.topicsOf(room.id))).toEqual(["1"]);
    // So it is when the service starts again.
    store = new RoomStore(home, () => Date.now());
    expect(seqs(2)).toEqual([1, 2, 3, 4, 5, 6, 7]);
  });

  /** As a service of before left it: #1, #2 answering it, each a status and a topic of its own (#3 said in #1's, #4 in
   *  #2's), each closed with what it came to. */
  function twoStatuses() {
    const home = mkdtempSync(join(tmpdir(), "as-roomt-"));
    const first = new RoomStore(home, () => Date.now());
    const room = first.create({ name: "r" });
    first.seat(room.id, { terminal: "t1", was: was("lead"), canAdd: true });
    first.post(room.id, { from: "you", text: "a" });               // #1
    first.post(room.id, { from: "you", text: "b", replyTo: 1 });   // #2
    first.post(room.id, { from: "you", text: "in 1", topic: 1 });  // #3
    first.post(room.id, { from: "you", text: "in 2", topic: 1 });  // #4: #2's, as before
    const raw = new DatabaseSync(join(home, "rooms.db"));
    const m4 = first.messages(room.id).find((x) => x.seq === 4)!;
    raw.prepare("UPDATE messages SET topic = 2, body = ? WHERE room = ? AND seq = 4").run(JSON.stringify({ ...m4, topic: 2 }), room.id);
    const state = JSON.parse((raw.prepare("SELECT state FROM rooms WHERE id = ?").get(room.id) as { state: string }).state) as Record<string, unknown>;
    const tasks = [1, 2].map((topic) => ({ n: topic, title: `task${topic}`, state: "doing", by: "you", createdAt: topic, updatedAt: topic, topic }));
    const topics = { "1": { closed: { at: 1, by: "you", text: "end1" } }, "2": { closed: { at: 2, by: "you", text: "end2" } } };
    raw.prepare("UPDATE rooms SET state = ? WHERE id = ?").run(JSON.stringify({ ...state, tasks, topics, lastTask: 2 }), room.id);
    raw.exec("PRAGMA user_version = 0");
    raw.close();
    return { home, room, store: new RoomStore(home, () => Date.now()) };
  }

  it("the first's status taken away, a reply with a status of its own stays its own, all of it (review #1828)", () => {
    const { home, room, store } = twoStatuses();
    store.removeTask(room.id, "you", 1);
    for (const s of [store, new RoomStore(home, () => Date.now())]) {
      expect(s.get(room.id).tasks.map((t) => [t.title, t.topic])).toEqual([["task2", 2]]);
      expect([s.get(room.id).topics[1]?.closed?.text, s.get(room.id).topics[2]?.closed?.text]).toEqual(["end1", "end2"]);
      expect(s.messages(room.id).find((m) => m.seq === 4)?.topic).toBe(2);
      expect(s.topicPage(room.id, 4).messages.map((m) => m.seq)).toEqual([2, 4]);
    }
  });

  it("a message is read in one conversation: the topic it is said in first, then the chain it was given, then what it answers (review #1829)", async () => {
    const { room, store } = twoStatuses();
    store.post(room.id, { from: "you", text: "in 2, answering 1", topic: 2, replyTo: 1 }); // #5
    store.post(room.id, { from: "you", text: "in 1, answering 2", topic: 1, replyTo: 2 }); // #6
    store.post(room.id, { from: "you", text: "answering 2", replyTo: 2 });                 // #7: in the room, #1's chain
    expect(store.messages(room.id).filter((m) => m.seq >= 5).map((m) => [m.topic ?? null, m.thread ?? null])).toEqual([[2, null], [1, null], [null, 1]]);
    const page = (n: number) => { const p = store.topicPage(room.id, n); return [p.root, ...p.messages.map((m) => m.seq)]; };
    for (const n of [1, 3, 6, 7]) expect(page(n), `${n}`).toEqual([1, 1, 2, 3, 6, 7]);
    for (const n of [2, 4, 5]) expect(page(n), `${n}`).toEqual([2, 2, 4, 5]);
    // A page at a time, the same.
    expect(store.topicPage(room.id, 1, {}, 2).messages.map((m) => m.seq)).toEqual([1, 7]);
    expect(store.topicPage(room.id, 1, { before: 7 }, 3).messages.map((m) => m.seq)).toEqual([1, 3, 6]);
    expect(store.find(room.id, { conversation: 1 }, 50).messages.map((m) => m.seq)).toEqual([2, 3, 6, 7]);
    expect(store.find(room.id, { conversation: 2 }, 50).messages.map((m) => m.seq)).toEqual([4, 5]);
    const seat = (): SeatLive | null => ({ state: "busy", card: { agent: "claude-code", name: "t1", cwd: "/w", model: null, profile: null, mode: "default", node: null } });
    const kit = new RoomKit({ store, seat, delivery: new RoomDelivery({ store, seat }) });
    const read = async (topic: number) => {
      const text = (await kit.call("t1", "room_read", { topic })).text;
      return [Number(/^Topic #(\d+)/m.exec(text)?.[1]), ...[...text.matchAll(/^#(\d+) /gm)].map((m) => Number(m[1]))];
    };
    expect(await read(7)).toEqual([1, 2, 3, 6, 7]);
    expect(await read(5)).toEqual([2, 4, 5]);
  });

  it("what was kept of a reply with nothing said in its topic goes to the chain's first too; nothing is kept where no topic hangs (review #1733)", () => {
    const home = mkdtempSync(join(tmpdir(), "as-roomt-"));
    let store = new RoomStore(home, () => Date.now());
    const room = store.create({ name: "r" });
    store.post(room.id, { from: "you", text: "a" });               // #1
    store.post(room.id, { from: "you", text: "b", replyTo: 1 });   // #2, nothing said in its topic
    store.post(room.id, { from: "you", text: "c" });               // #3
    store.post(room.id, { from: "you", text: "d", topic: 3 });     // #4
    const raw = new DatabaseSync(join(home, "rooms.db"));
    const state = JSON.parse((raw.prepare("SELECT state FROM rooms WHERE id = ?").get(room.id) as { state: string }).state) as Record<string, unknown>;
    const topics = { "2": { followers: ["you"], seen: 2, closed: { at: 1, by: "you", text: "结了" } } };
    const tasks = [{ n: 1, title: "二的", state: "doing", by: "you", createdAt: 1, updatedAt: 1, topic: 2 }];
    raw.prepare("UPDATE rooms SET state = ? WHERE id = ?").run(JSON.stringify({ ...state, topics, tasks, lastTask: 1 }), room.id);
    raw.exec("PRAGMA user_version = 0");
    raw.close();
    store = new RoomStore(home, () => Date.now());
    expect(store.get(room.id).topics).toEqual({ "1": { followers: ["you"], seen: 2, closed: { at: 1, by: "you", text: "结了" } } });
    expect(store.get(room.id).tasks.map((t) => [t.title, t.topic])).toEqual([["二的", 1]]);
    // Followed or read where no topic hangs: refused, not kept out of sight.
    for (const n of [4, 999]) expect(() => store.topicMark(room.id, n, { follow: true }), `#${n}`).toThrow(/not where a topic hangs/);
    expect(Object.keys(store.topicMark(room.id, 2, { seen: 3 }).topics)).toEqual(["1"]);
  });

  it("a long one is given a page at a time, the one it was opened from among them (review #1614)", () => {
    const { store, room } = made();
    store.post(room.id, { from: "you", text: "a" });                                                  // #1
    for (let i = 2; i <= 505; i++) store.post(room.id, { from: "you", text: `r${i}`, replyTo: i - 1 });
    const at3 = store.topicPage(room.id, 3);
    expect(at3.messages).toHaveLength(500);
    expect(at3.messages.slice(0, 4).map((m) => m.seq)).toEqual([1, 2, 3, 4]);
    expect(at3.more).toEqual({ before: false, after: true });
    const next = store.topicPage(room.id, 3, { after: at3.messages.at(-1)!.seq });
    expect(next.messages.map((m) => m.seq)).toEqual([1, 501, 502, 503, 504, 505]);
    expect(next.more).toEqual({ before: true, after: false });
    const latest = store.topicPage(room.id, 1);
    expect([latest.messages[0]!.seq, latest.messages[1]!.seq, latest.messages.at(-1)!.seq]).toEqual([1, 7, 505]);
    expect(latest.more).toEqual({ before: true, after: false });
    const older = store.topicPage(room.id, 1, { before: 7 });
    expect(older.messages.map((m) => m.seq)).toEqual([1, 2, 3, 4, 5, 6]);
    expect(older.more).toEqual({ before: false, after: true });
    // Past either end: nothing more that way (review #1688).
    expect(store.topicPage(room.id, 1, { after: 505 })).toMatchObject({ messages: [{ seq: 1 }], more: { before: true, after: false } });
    expect(store.topicPage(room.id, 1, { before: 2 })).toMatchObject({ messages: [{ seq: 1 }], more: { before: false, after: true } });
    // Near the end: what the newer side has not, the older gives.
    const mid = store.topicPage(room.id, 300).messages.map((m) => m.seq);
    expect([mid.length, mid.includes(300), mid[1], mid.at(-1)]).toEqual([500, true, 7, 505]);
  });

  it("replies of before are given their conversation when the rooms are opened again; so are a room's brought in", () => {
    const home = mkdtempSync(join(tmpdir(), "as-roomt-"));
    let store = new RoomStore(home, () => Date.now());
    const room = store.create({ name: "r" });
    store.post(room.id, { from: "you", text: "a" });
    store.post(room.id, { from: "you", text: "b", replyTo: 1 });
    store.post(room.id, { from: "you", text: "c", replyTo: 2 });
    // As written before conversations: no `thread`.
    const old = store.messages(room.id).map(({ thread: _, ...m }) => m);
    const raw = new DatabaseSync(join(home, "rooms.db"));
    for (const m of old) raw.prepare("UPDATE messages SET body = ? WHERE room = ? AND seq = ?").run(JSON.stringify(m), room.id, m.seq);
    // Opened again as it was, the file is taken to be of now: nothing is looked at again.
    raw.close();
    store = new RoomStore(home, () => Date.now());
    expect(store.messages(room.id).map((m) => m.thread)).toEqual([undefined, undefined, undefined]);
    // A file of before had no index of them; one of 1.5.15 had it, but not them for rooms read in from files after the
    // index was made (review #1614). Each is given them once.
    for (const was of ["DROP INDEX messages_thread", "SELECT 1"]) {
      const before = new DatabaseSync(join(home, "rooms.db"));
      for (const m of old) before.prepare("UPDATE messages SET body = ? WHERE room = ? AND seq = ?").run(JSON.stringify(m), room.id, m.seq);
      before.exec(was);
      before.exec("PRAGMA user_version = 0");
      before.close();
      store = new RoomStore(home, () => Date.now());
      expect(store.messages(room.id).map((m) => m.thread), was).toEqual([undefined, 1, 1]);
    }
    const copy = store.adopt({ ...store.get(room.id), id: store.freshId() }, old);
    expect(store.messages(copy.id).map((m) => m.thread)).toEqual([undefined, 1, 1]);
  });
});
