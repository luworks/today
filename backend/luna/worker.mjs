import * as agentV1 from './agent-v1.mjs';
const encoder = new TextEncoder();
const MAX_BODY = 24000;
// Agent mode (tools_version present): bounded replayed history, server-owned prompt and tools.
const AGENT = {v1: agentV1};
const MAX_AGENT_BODY = 262144, MAX_AGENT_UPSTREAM = 4194304, MAX_ITEMS = 256;
const MAX_STEPS = 6, AGENT_MINUTE = 20, RESERVE = 10000;
const PERSISTENT = 253402300799; // Last second of year 9999, compatible with older clients.
const OUTPUT = 4096;
const headers = {"content-type":"application/json", "cache-control":"no-store", "x-content-type-options":"nosniff"};
const json = (body, status=200) => new Response(JSON.stringify(body), {status, headers});
const fail = (code, status=400) => { throw Object.assign(new Error(code), {status}); };
const bytes = text => encoder.encode(text);
const hex = data => Array.from(new Uint8Array(data), b=>b.toString(16).padStart(2,"0")).join("");
const random = () => hex(crypto.getRandomValues(new Uint8Array(32)));
const hash = async text => hex(await crypto.subtle.digest("SHA-256", bytes(text)));
async function passwordHash(password, salt) {
 const key=await crypto.subtle.importKey("raw",bytes(password),"PBKDF2",false,["deriveBits"]);
 return hex(await crypto.subtle.deriveBits({name:"PBKDF2",salt:bytes(salt),iterations:100000,hash:"SHA-256"},key,256));
}
function equal(a,b) { let d=a.length^b.length; for(let i=0;i<Math.max(a.length,b.length);i++)d|=(a.charCodeAt(i)||0)^(b.charCodeAt(i)||0);return d===0; }
async function boundedBytes(source,max) {
 const reader=source.body?.getReader(); if(!reader)fail("missing_body");
 let length=0;const chunks=[];
 while(true){const {value,done}=await reader.read();if(done)break;length+=value.length;if(length>max){await reader.cancel();fail("request_too_large",413);}chunks.push(value);}
 const all=new Uint8Array(length);let offset=0;for(const c of chunks){all.set(c,offset);offset+=c.length;}
 return all;
}
async function boundedText(source,max) {
 const all=await boundedBytes(source,max);
 return {text:new TextDecoder().decode(all),length:all.length};
}
const parse = text => { try{return JSON.parse(text);}catch{fail("invalid_json");} };
const boundedJSON = async (source,max=MAX_BODY) => parse((await boundedText(source,max)).text);
async function bucket(db,key,limit) {
 const r=await db.prepare("INSERT INTO buckets VALUES (?,1) ON CONFLICT(key) DO UPDATE SET count=count+1 WHERE count<? RETURNING count").bind(key,limit).first();
 if(!r)fail("rate_limit",429);
}
async function identity(request,db,now) {
 const bearer=request.headers.get("authorization")||"";if(!/^Bearer [a-f0-9]{64}$/.test(bearer))fail("sign_in_required",401);
 const tokenHash=await hash(bearer.slice(7));
 const user=await db.prepare("SELECT users.id,users.username,sessions.expires FROM sessions JOIN users ON users.id=sessions.user_id WHERE token_hash=? AND expires>?").bind(tokenHash,now).first();
 if(!user)fail("session_expired",401);
 // Upgrade only a still-valid legacy login. Never recreate a revoked session.
 if(user.expires!==PERSISTENT)await db.prepare("UPDATE sessions SET expires=? WHERE token_hash=? AND expires>?").bind(PERSISTENT,tokenHash,now).run();
 return {...user,tokenHash};
}
async function session(db,user) {
 const token=random();const expires=PERSISTENT;
 await db.prepare("INSERT INTO sessions VALUES (?,?,?)").bind(await hash(token),user.id,expires).run();
 return json({token,expires,username:user.username,model:"gpt-6-luna"});
}
const only = (value, keys) => value && typeof value === 'object' && !Array.isArray(value) && Object.keys(value).every(k => keys.includes(k));
const nonempty = value => typeof value === 'string' && value.trim().length > 0;
const ROLES = new Set(['user','assistant']), PARTS = new Set(['input_text','output_text','refusal']);
function checkItem(item,version) {
 if(!item||typeof item!=='object'||Array.isArray(item))fail('invalid_item');
 if('role' in item&&!ROLES.has(item.role))fail('role_not_allowed');
 const type=item.type??('role' in item?'message':undefined);
 if(type==='message'){
  const c=item.content;
  if(!ROLES.has(item.role)||!(nonempty(c)||(Array.isArray(c)&&c.length>0&&c.length<=64&&c.every(p=>p&&PARTS.has(p.type)&&typeof (p.text??p.refusal)==='string'))))fail('invalid_item');
 } else if(type==='function_call'){
  if(!version.toolNames.has(item.name)||!nonempty(item.call_id)||typeof item.arguments!=='string')fail('invalid_item');
 } else if(type==='function_call_output'){
  if(!nonempty(item.call_id)||typeof item.output!=='string')fail('invalid_item');
 } else if(type!=='reasoning')fail('invalid_item');
}
// Minute-window rate-limit rows (`<prefix>:<id>:<minute>`) are inert once their minute passes.
// The daily cron deletes them in small batches; `signup:<ip>` rows enforce the registration
// limit and are never touched. The minute is parsed from the end of the key (8 digits).
const WINDOWED = ['login:','account-login:','agent-minute:','voice-minute:'], EXPIRE_BATCH = 500, EXPIRE_ROUNDS = 20;
export async function expireBuckets(db,now) {
 const before=Math.floor(now/60)-10; let total=0;
 const sql="DELETE FROM buckets WHERE key IN (SELECT key FROM buckets WHERE ("+WINDOWED.map(()=>"substr(key,1,?)=?").join(" OR ")+
  ") AND substr(key,-9,1)=':' AND substr(key,-8) GLOB '[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]' AND CAST(substr(key,-8) AS INTEGER)<? LIMIT ?)";
 const args=[...WINDOWED.flatMap(p=>[p.length,p]),before,EXPIRE_BATCH];
 for(let i=0;i<EXPIRE_ROUNDS;i++){
  const n=(await db.prepare(sql).bind(...args).run()).meta.changes;total+=n;
  if(n<EXPIRE_BATCH)break;
 }
 return total;
}
// Agent mode: the client sends only replayed items; prompt, tools, model and limits are fixed here.
export function prepareAgent(body) {
 if(!body||typeof body!=='object'||Array.isArray(body))fail('invalid_request');
 if('tools' in body||'tool_choice' in body)fail('client_tools_not_allowed');
 if('instructions' in body)fail('role_not_allowed');
 if(!only(body,['input','tools_version','run_id','stream']))fail('invalid_request');
 if(!Object.hasOwn(AGENT,body.tools_version))fail('unsupported_tools_version');
 if(typeof body.run_id!=='string'||!/^[A-Za-z0-9_-]{8,64}$/.test(body.run_id))fail('invalid_run_id');
 if(body.stream!==undefined&&typeof body.stream!=='boolean')fail('invalid_request');
 const version=AGENT[body.tools_version], input=body.input;
 if(!Array.isArray(input)||!input.length||input.length>MAX_ITEMS)fail('invalid_request');
 for(const item of input)checkItem(item,version);
 return {model:'gpt-6-luna',instructions:version.instructions,input,tools:version.tools,tool_choice:'auto',parallel_tool_calls:true,
  reasoning:{effort:'low'},store:false,include:['reasoning.encrypted_content'],max_output_tokens:OUTPUT,stream:body.stream===true};
}
// One run = one user message; the server counts its steps so a client cannot loop forever.
async function runStep(db,user,runId,now) {
 const row=await db.prepare("INSERT INTO runs VALUES (?,?,1,?) ON CONFLICT(run_id) DO UPDATE SET steps=steps+1 WHERE user_id=excluded.user_id AND steps<? RETURNING steps")
  .bind(runId,user.id,now,MAX_STEPS).first();
 if(row)return row.steps;
 const existing=await db.prepare("SELECT user_id FROM runs WHERE run_id=?").bind(runId).first();
 if(existing?.user_id!==user.id)fail('invalid_run_id',409);
 fail('run_step_limit',429);
}
const safe = n => Number.isSafeInteger(n)&&n>=0;
// Micro-dollars: uncached input $0.10/M, cached input $0.01/M, output (incl. reasoning) $0.50/M.
export function cost(u) {
 if(!safe(u?.input_tokens)||!safe(u?.output_tokens))return null;
 const cached=Math.min(safe(u.input_tokens_details?.cached_tokens)?u.input_tokens_details.cached_tokens:0,u.input_tokens);
 return Math.ceil(((u.input_tokens-cached)*10+cached+u.output_tokens*50)/100);
}
async function reserve(db,user,now) {
  const id=crypto.randomUUID();
  const allowance=await db.prepare("UPDATE budget SET used=used+? WHERE id=1 AND used+?<=ceiling RETURNING used").bind(RESERVE,RESERVE).first();
  if(!allowance)fail("service_budget_exhausted",429);
  await db.prepare("INSERT INTO calls VALUES (?,?,?,?,NULL,'pending')").bind(id,user.id,now,RESERVE).run();
  return id;
}
async function settle(db,id,usage,status) {
 return settleCharge(db,id,cost(usage),status);
}
async function settleCharge(db,id,charged,status) {
 if(charged===null){await db.prepare("UPDATE calls SET status='unknown' WHERE id=?").bind(id).run();return;}
 await db.batch([db.prepare("UPDATE calls SET charged=?,status=? WHERE id=?").bind(charged,typeof status==='string'?status:'unknown',id),db.prepare("UPDATE budget SET used=used-?+? WHERE id=1").bind(RESERVE,charged)]);
}
const TERMINAL = new Set(['response.completed','response.incomplete','response.failed']);
const TAIL = 1048576;
// The last terminal event in the kept stream tail (the usage receipt), parsed once.
function lastTerminal(chunks) {
 const all=new Uint8Array(chunks.reduce((n,c)=>n+c.length,0));let offset=0;
 for(const c of chunks){all.set(c,offset);offset+=c.length;}
 const blocks=new TextDecoder().decode(all).replace(/\r/g,'').split('\n\n');
 for(let i=blocks.length-1;i>=0;i--){
  const data=blocks[i].split('\n').filter(l=>l.startsWith('data:')).map(l=>l.slice(5).trimStart()).join('\n');
  if(!data||!data.includes('"response.'))continue;
  try{const event=JSON.parse(data);if(TERMINAL.has(event.type))return event.response;}catch{}
 }
 return null;
}
// Reads the ledger half of the upstream SSE stream to its end, even after the client leaves, then
// settles. The client half is piped by the runtime; this half only keeps chunks and parses the final
// event once: decoding and parsing every event in JS cost ~20 ms CPU per step and Workers killed
// streams mid-response at the 10 ms limit (docs/qa/agent-p3-eval-20261101.md).
async function pump(body,db,id) {
 const reader=body.getReader(), tail=[];
 let size=0, kept=0, final=null;
 try {
  while(true){
   const {value,done}=await reader.read();if(done)break;
   size+=value.length;if(size>MAX_AGENT_UPSTREAM)throw new Error('upstream_too_large');
   tail.push(value);kept+=value.length;
   while(tail.length>1&&kept-tail[0].length>=TAIL)kept-=tail.shift().length;
  }
  final=lastTerminal(tail);
 } catch {
  reader.cancel().catch(()=>{});
 }
 await settle(db,id,final?.usage,final?.status);
}
// Preserve the HTTP status for diagnosis without forwarding provider messages or audio.
async function upstreamFailure(db,id,status) {
 await settleCharge(db,id,null,'unknown');
 return json({error:'upstream_unavailable',upstream_status:status,request_id:id},502);
}
async function transcribe(request,env,user,now) {
 const db=env.DB;
 if(request.headers.get('content-type')!=='audio/mp4')fail('invalid_audio',415);
 const audio=await boundedBytes(request,2*1024*1024);
 if(audio.length<12||new DataView(audio.buffer).getUint32(4)!==0x66747970)fail('invalid_audio'); // ftyp
 await bucket(db,"voice-minute:"+user.id+":"+Math.floor(now/60),10);
 const form=new FormData();
 form.set('model','gpt-transcribe');
 form.set('file',new Blob([audio],{type:'audio/mp4'}),'voice.m4a');
 const id=await reserve(db,user,now);
 try {
  const upstream=await fetch('https://api.openai.com/v1/audio/transcriptions',{
   method:'POST',headers:{authorization:'Bearer '+env.OPENAI_API_KEY},body:form,
   redirect:'manual',signal:AbortSignal.timeout(30000)
  });
  if(upstream.status===400){
   await settleCharge(db,id,0,'rejected');
   return json({error:'invalid_audio'},400);
  }
  if(!upstream.ok)return await upstreamFailure(db,id,upstream.status);
  const result=await boundedJSON(upstream,65536);
  // $0.0045/minute. Keep the reservation when the duration receipt is missing.
  const seconds=result.usage?.type==='duration'?result.usage.seconds:null;
  await settleCharge(db,id,Number.isFinite(seconds)&&seconds>0?Math.ceil(seconds*75):null,'transcribed');
  if(!nonempty(result.text))return json({error:'no_speech'},422);
  return json({text:result.text.trim()});
 } catch {
  await settleCharge(db,id,null,'unknown');
  return json({error:'upstream_unavailable'},502);
 }
}
const sse = {"content-type":"text/event-stream","cache-control":"no-store","x-content-type-options":"nosniff"};
export default {async scheduled(controller,env,ctx) {ctx.waitUntil(expireBuckets(env.DB,Math.floor(controller.scheduledTime/1000)));},
async fetch(request,env,ctx) {
 const now=Math.floor(Date.now()/1000), path=new URL(request.url).pathname,db=env.DB;
 try {
  if(path==="/health"&&request.method==="GET")return json({ok:true,model:"gpt-6-luna",agent:{tools_versions:Object.keys(AGENT),effort:"low",max_steps:MAX_STEPS,daily_runs:null}});
  if(!db)fail("service_unavailable",503);
  const ip=await hash((request.headers.get("CF-Connecting-IP")||"unknown")+":"+Math.floor(now/86400));
  if(["/auth/register","/auth/login"].includes(path)&&request.method==="POST") {
   await bucket(db,"login:"+ip+":"+Math.floor(now/60),10);
   const body=await boundedJSON(request);const username=typeof body.username==="string"?body.username.toLowerCase().trim():"", password=body.password;
   if(!/^[a-z0-9_.-]{3,48}$/.test(username)||typeof password!=="string"||password.length<12||password.length>128)fail("invalid_credentials");
   let user=await db.prepare("SELECT * FROM users WHERE username=?").bind(username).first();
   if(path==="/auth/register") {
    await bucket(db,"signup:"+ip,3);
    const count=await db.prepare("SELECT COUNT(*) AS n FROM users").first();if(count.n>=100)fail("registration_closed",429);
    if(user)fail("username_unavailable",409);
    user={id:crypto.randomUUID(),username,salt:random()};const digest=await passwordHash(password,user.salt);
    // The conditional INSERT enforces the account cap under concurrent registration.
    const r=await db.prepare("INSERT INTO users SELECT ?,?,?,?,? WHERE (SELECT COUNT(*) FROM users)<100 RETURNING id").bind(user.id,username,user.salt,digest,now).first();
    if(!r)fail("registration_closed",429);
   } else {
    await bucket(db,"account-login:"+await hash(username)+":"+Math.floor(now/60),5);
    const digest=await passwordHash(password,user?.salt||"unregistered-user-salt");
    if(!user||!equal(digest,user.password_hash))fail("invalid_credentials",401);
   }
   return await session(db,user);
  }
  const user=await identity(request,db,now);
  if(path==="/auth/session"&&request.method==="GET") {
   const runs=await db.prepare("SELECT COUNT(*) AS n FROM runs WHERE user_id=? AND started>=?").bind(user.id,Math.floor(now/86400)*86400).first();
   return json({username:user.username,model:"gpt-6-luna",dailyRunLimit:null,runsUsed:runs?.n||0});
  }
  if(path==="/auth/logout"&&request.method==="POST") {await db.prepare("DELETE FROM sessions WHERE token_hash=?").bind(user.tokenHash).run();return json({ok:true});}
  if(path==="/auth/account"&&request.method==="DELETE") {await db.batch([db.prepare("DELETE FROM sessions WHERE user_id=?").bind(user.id),db.prepare("DELETE FROM calls WHERE user_id=?").bind(user.id),db.prepare("DELETE FROM runs WHERE user_id=?").bind(user.id),db.prepare("DELETE FROM users WHERE id=?").bind(user.id)]);return json({ok:true});}
  if(!["/v1/responses","/v1/transcriptions"].includes(path)||request.method!=="POST")fail("not_found",404);
  if(!env.OPENAI_API_KEY)fail("service_unavailable",503);
  if(path==="/v1/transcriptions")return await transcribe(request,env,user,now);
  // Agent steps only (P4 removed the strict-JSON mode and the Decisions route).
  const raw=await boundedText(request,MAX_AGENT_BODY), parsed=parse(raw.text);
  if(!parsed||typeof parsed!=='object'||!('tools_version' in parsed))fail('tools_version_required');
  const body=prepareAgent(parsed), runId=parsed.run_id;
  const payload=JSON.stringify(body);
  // Each counter is atomic; denied attempts may consume quota, never call OpenAI.
  // An agent step consumes one step of its run (6 max).
  await bucket(db,"agent-minute:"+user.id+":"+Math.floor(now/60),AGENT_MINUTE);
  await runStep(db,user,runId,now);
  const id=await reserve(db,user,now);
  let upstream;
  try {
   upstream=await fetch("https://api.openai.com"+path,{method:"POST",headers:{"authorization":"Bearer "+env.OPENAI_API_KEY,"content-type":"application/json"},body:payload,redirect:"manual",signal:AbortSignal.timeout(30000)});
   if(!upstream.ok){
    if(upstream.status===400){
     // OpenAI rejects invalid requests (e.g. a bad replayed item) before generating; nothing is billed.
     const detail=await boundedJSON(upstream,65536).catch(()=>({}));
     await db.batch([db.prepare("UPDATE calls SET charged=0,status='rejected' WHERE id=?").bind(id),db.prepare("UPDATE budget SET used=used-? WHERE id=1").bind(RESERVE)]);
     const e=detail?.error||{};
     return json({error:'upstream_rejected',upstream_status:400,code:typeof e.code==='string'?e.code:null,param:typeof e.param==='string'?e.param:null,message:typeof e.message==='string'?e.message.slice(0,500):null,request_id:id},400);
    }
    return await upstreamFailure(db,id,upstream.status);
   }
   if(body.stream){
    const [client,ledger]=upstream.body.tee();
    ctx.waitUntil(pump(ledger,db,id));
    return new Response(client,{headers:{...sse,"x-request-id":id}});
   }
   const result=await boundedJSON(upstream,MAX_AGENT_UPSTREAM);
   await settle(db,id,result.usage,result.status);
   return json(result);
  } catch {
   await db.prepare("UPDATE calls SET status='unknown' WHERE id=?").bind(id).run();
   return json({error:"upstream_unavailable",request_id:id},502);
  }
 } catch(error) {return json({error:error.status?error.message:"service_unavailable"},error.status||503);}
}};
