// Another process puts a folder of the same name in place while a terminal's pictures are being copied (review #4371):
// what is there then is not this service's, and stays.
import { mkdtempSync, mkdirSync, writeFileSync, existsSync, renameSync, rmSync } from "node:fs"
import {join} from "node:path"
import {tmpdir} from "node:os"
import {afterEach,it,expect} from "vitest"
import {AttachmentClaims,sweepAttachments,storageTerminalRules} from "../src/terminals/stateFiles.js"
import {storagePlaces} from "../src/files/storage.js"

const roots: string[] = []
afterEach(() => { for (const r of roots.splice(0)) rmSync(r, { recursive: true, force: true }) })
const base = () => { const r = mkdtempSync(join(tmpdir(), "agentswitch-claims-")); roots.push(r); return r }

it.each(["storage","startup"])("replacement during picture retention: %s",action=>{
 const home=base(), attachRoot=join(home,"tmp"),claims=new AttachmentClaims(home)
 const folder=join(attachRoot,"aaaaaaaa"), other=join(folder,"other.txt")
 expect(claims.make(folder)).toBe(true)
 writeFileSync(join(folder,"picture.png"),"fixture")
 function keep(path:string){
   // Model another process replacing this path while pictures are being preserved.
   renameSync(path,join(home,"original"))
   mkdirSync(path)
   writeFileSync(other,"new folder")
   return true
 }
 if(action==="storage"){
  const place=storagePlaces({home,attachRoot,terminalRules:storageTerminalRules(home,keep),releaseBusy:()=>false,terminalIds:()=>new Set<string>(),terminalsSettled:()=>true}).find(p=>p.key==="attachments")!
  place.clear()
 }else sweepAttachments(attachRoot,new Set(),{owns:path=>claims.owns(path),keep})
 expect(existsSync(other)).toBe(true)
})
it("prune tolerates an invalid entry in the marker directory",()=>{
 const home=base(),claims=new AttachmentClaims(home)
 const invalid=join(home,"attachments","aaaaaaaa")
 mkdirSync(invalid,{recursive:true})
 writeFileSync(join(invalid,"memo.txt"),"fixture")
 expect(()=>claims.prune(join(home,"tmp"))).not.toThrow()
 expect(existsSync(join(invalid,"memo.txt"))).toBe(true)
})

