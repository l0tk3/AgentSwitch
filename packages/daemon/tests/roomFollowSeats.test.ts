/** Which seat a terminal goes to when seats follow their sessions (rooms/follow.ts; review #4480, #4482): by the session
 *  first, by the name only when nothing else can be meant. */

import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, it } from "vitest";
import { follow, type Running } from "../src/rooms/follow.js";
import { RoomStore } from "../src/rooms/store.js";

const was = {agent:"claude-code", name:"same", cwd:"/fake", model:null, profile:null};
const run = (id:string, session:string|null, patch:Partial<Running>={}):Running =>
  ({ id, session, exited:false, resumedFrom:null, forked:false, cwd:was.cwd, was, ...patch });
function pair(reverse=false) {
  const store = new RoomStore(mkdtempSync(join(tmpdir(),"follow-4480-")));
  const room = store.create({name:"r"}).id;
  const handles = new Map<string,string>();
  for (const terminal of reverse ? ["app","site"] : ["site","app"]) {
    handles.set(terminal,store.seat(room,{terminal,was}).handle);
  }
  const note = (terminal:string,id:string)=>store.note(room,handles.get(terminal)!,{id,cwd:was.cwd});
  const bound = (terminal:string)=>store.get(room).seats.find(s=>s.handle===handles.get(terminal))!.terminal;
  return {store, note, bound};
}
for (const reverse of [false,true]) {
  for (const source of ["session","resumedFrom","exited"]) {
    it("known session beats a matching name: "+source+", app first="+reverse,()=>{
      const {store,note,bound}=pair(reverse);
      const live=source==="resumedFrom"?run("new",null,{resumedFrom:"app-id"}):run("new","app-id");
      if(source!=="exited") note("app","app-id");
      const running=source==="exited"?[run("app","app-id",{exited:true}),live]:[live];
      follow(store,running);
      expect([bound("site"),bound("app")]).toEqual(["site","new"]);
      follow(store,running);
      expect([bound("site"),bound("app")]).toEqual(["site","new"]);
    });
  }
}
it("when both seats have no id, one same-name terminal is ambiguous",()=>{
  const {store,bound}=pair();
  follow(store,[run("new","app-id")]);
  expect([bound("site"),bound("app")]).toEqual(["site","app"]);
});
it("same-name fallback gets only the remaining unambiguous terminal",()=>{
  const {store,note,bound}=pair();
  note("app","app-id");
  follow(store,[run("new","app-id"),run("other","site-id")]);
  expect([bound("site"),bound("app")]).toEqual(["other","new"]);
});

it("a terminal whose session is a member's who left, or a fork of a member's, goes to nobody by its name", () => {
  const left = pair();
  left.note("app", "app-id");
  const room = left.store.list()[0]!.id;
  left.store.unseat(room, left.store.get(room).seats.find((s) => s.terminal === "app")!.handle);
  follow(left.store, [run("new", "app-id")]);
  expect(left.bound("site")).toBe("site");
  const forked = pair();
  forked.note("app", "app-id");
  follow(forked.store, [run("app", "app-id"), run("fork", "fork-id", { resumedFrom: "app-id", forked: true })]);
  expect([forked.bound("site"), forked.bound("app")]).toEqual(["site", "app"]);
});
it("a seat with no session known still follows by its name when it is the only one", () => {
  const { store, bound, note } = pair();
  note("app", "app-id");
  follow(store, [run("app", "app-id"), run("other", "site-id")]);
  expect(bound("site")).toBe("other");
});
