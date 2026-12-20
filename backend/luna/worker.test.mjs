import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { Miniflare, Response } from 'miniflare';
// Only the server can choose the classifier question, agent prompt or model.
const step=()=>({tools_version:'v1',run_id:'run-'+crypto.randomUUID(),input:[{role:'user',content:'[QA] buy milk'}]});
const strictPayload={instructions:'Extract title',input:'[QA] buy milk',text:{format:{type:'json_schema',name:'title',strict:true,schema:{type:'object',properties:{title:{type:'string'}},required:['title'],additionalProperties:false}}}};

test('D1-backed sessions, isolation, revocation, limits and unknown-charge reservation',async()=>{
 let calls=0;let failure=false;let lastBody;
 const mf=new Miniflare({modules:true,scriptPath:new URL('./worker.mjs',import.meta.url).pathname,compatibilityDate:'2026-07-30',d1Databases:['DB'],bindings:{OPENAI_API_KEY:'offline-test-only'},outboundService:async req=>{
  calls++;lastBody=await req.json();if(failure)return new Response('failed',{status:502});
  return Response.json({model:'gpt-6-luna',status:'completed',output:[],usage:{input_tokens:100,output_tokens:100}});
 }});
 try{
  const db=await mf.getD1Database('DB');
  const schema=(await readFile(new URL('./schema.sql',import.meta.url),'utf8')).replace(/--[^\n]*/g,'');
  await db.exec(schema.replace(/\n/g,' '));
  const req=async(path,body,token,method='POST')=>mf.dispatchFetch('https://api.test'+path,{method,headers:{'content-type':'application/json',...(token?{authorization:'Bearer '+token}:{})},...(body?{body:JSON.stringify(body)}:{})});
  assert.equal((await req('/v1/responses',step())).status,401);
  const reg=await req('/auth/register',{username:'testuser',password:'synthetic-password-123'});assert.equal(reg.status,200);const account=await reg.json();assert.match(account.token,/^[a-f0-9]{64}$/);
  const stored=await db.prepare('SELECT password_hash FROM users').first();assert.notEqual(stored.password_hash,'synthetic-password-123');
  assert.equal((await req('/auth/login',{username:'testuser',password:'incorrect-password'})).status,401);
  // Neither legacy request shape can reach OpenAI or incur a charge.
  const refused=await req('/v1/responses',strictPayload,account.token);assert.equal(refused.status,400);
  assert.equal((await refused.json()).error,'tools_version_required');
  assert.equal((await req('/v1/decisions',{model:'gpt-6-luna',input:'x',questions:[]},account.token)).status,400);assert.equal(calls,0);
  assert.equal((await req('/v1/responses',step(),account.token)).status,200);assert.equal(calls,1);assert.equal(lastBody.model,'gpt-6-luna');
  const charged=await db.prepare('SELECT used FROM budget').first();assert.equal(charged.used,24011);
  failure=true;assert.equal((await req('/v1/responses',step(),account.token)).status,502);
  assert.equal((await db.prepare('SELECT used FROM budget').first()).used,34011);
  // Global exhaustion is atomic: no paid request escapes when several clients race.
  failure=false;await db.prepare('UPDATE budget SET ceiling=used+10000').run();
  const race=await Promise.all(Array.from({length:4},()=>req('/v1/responses',step(),account.token)));assert.equal(race.filter(r=>r.status===200).length,1);assert.equal(calls,3);
  // A second user's run count is independent of the first user's.
  const secondAccount=await (await req('/auth/register',{username:'seconduser',password:'synthetic-password-456'})).json();
  const secondUsage=await (await req('/auth/session',null,secondAccount.token,'GET')).json();assert.equal(secondUsage.runsUsed,0);assert.equal(secondUsage.dailyRunLimit,null);
  assert.ok((await (await req('/auth/session',null,account.token,'GET')).json()).runsUsed>=3);
  await req('/auth/logout',null,account.token);assert.equal((await req('/auth/session',null,account.token,'GET')).status,401);
  const login=await (await req('/auth/login',{username:'testuser',password:'synthetic-password-123'})).json();
  assert.equal((await req('/auth/account',null,login.token,'DELETE')).status,200);assert.equal((await db.prepare('SELECT COUNT(*) AS n FROM users').first()).n,1);
  await req('/auth/account',null,secondAccount.token,'DELETE');
  assert.equal((await db.prepare('SELECT COUNT(*) AS n FROM users').first()).n,0);
 }finally{await mf.dispose();}
});

// Agent mode (tools_version present): docs/engineering/ai-agent-architecture.md §4.4.
import { prepareAgent, prepareDecision, decisionResult, cost } from './worker.mjs';
import { tools as toolsV1, persona } from './agent-v1.mjs';
const user = text => ({role:'user',content:text});
const agentBody = (extra={}) => ({tools_version:'v1',run_id:'run-'+crypto.randomUUID(),input:[user('[QA] remind me to buy milk')],...extra});
async function setup(outbound) {
 const mf=new Miniflare({modules:true,scriptPath:new URL('./worker.mjs',import.meta.url).pathname,compatibilityDate:'2026-07-30',d1Databases:['DB'],bindings:{OPENAI_API_KEY:'offline-test-only'},outboundService:outbound});
 const db=await mf.getD1Database('DB');
 const schema=(await readFile(new URL('./schema.sql',import.meta.url),'utf8')).replace(/--[^\n]*/g,'');
 await db.exec(schema.replace(/\n/g,' '));
 const req=(path,body,token,method='POST')=>mf.dispatchFetch('https://api.test'+path,{method,headers:{'content-type':'application/json',...(token?{authorization:'Bearer '+token}:{})},...(body?{body:JSON.stringify(body)}:{})});
 const register=async name=>(await (await req('/auth/register',{username:name,password:'synthetic-password-123'})).json()).token;
 return {mf,db,req,register};
}
const used = async db => (await db.prepare('SELECT used FROM budget').first()).used;

const intents=['reminder','event','alarm','edit','tidy','followup','query','chat','uncertain'];
const answer={name:'intent',type:'choice',choice:'reminder',confidence:0.93,
 probabilities:intents.map(value=>({value,probability:value==='reminder'?0.92:0.01}))};
const decisionUsage={input_tokens:2400,input_tokens_details:{cached_tokens:1600,cache_write_tokens:400},
 output_tokens:0,output_tokens_details:{reasoning_tokens:0},total_tokens:2400};
const classified={model:'gpt-6-luna',answers:[answer],usage:decisionUsage};

test('Decisions authenticates and forwards only one fixed question and the submitted text',async()=>{
 const sent=[];
 const {mf,db,req,register}=await setup(async r=>{
  sent.push({url:r.url,body:await r.json()});
  return Response.json({...classified,private:'omit'});
 });
 try{
  const path='/v1/decisions', body={input:'  今天晚上 9 点提醒我打开 Travel 的 App，然后 check in。\n'};
  const health=await (await req('/health',null,null,'GET')).json();
  assert.equal(health.model,'gpt-6-luna');
  assert.deepEqual(health.agent,{tools_versions:['v1'],effort:'medium',max_steps:6,daily_runs:null});
  assert.deepEqual(health.decisions,{model:health.model,question:'intent',type:'choice',intents,max_input_utf16:4096});
  const token=await register('intent-user'), before=await used(db);
  assert.equal((await req(path,body)).status,401);
  assert.equal((await req(path,null,token,'GET')).status,404);
  for(const invalid of [{},{input:' \n  '},{input:4},{input:[user('text')]},{input:'🧳'.repeat(2048)+'a'},
   ...['model','questions','instructions','stream','effort','reasoning','tools','run_id','store','service_tier','history']
      .map(key=>({...body,[key]:'ignored?'}))]){
   const rejected=await req(path,invalid,token);
   assert.equal(rejected.status,400);
   assert.equal((await rejected.json()).error,'invalid_request');
  }
  assert.equal((await req(path,{input:' '.repeat(32768)+'x'},token)).status,413);
  assert.equal(sent.length,0);
  assert.equal(await used(db),before);
  assert.equal((await db.prepare("SELECT COUNT(*) AS n FROM buckets WHERE key LIKE 'agent-minute:%'").first()).n,0);
  const response=await req(path,body,token);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),{intent:'reminder',confidence:0.93});
  assert.equal(sent.length,1);
  assert.equal(sent[0].url,'https://api.openai.com/v1/decisions');
  const upstream=sent[0].body;
  assert.deepEqual(Object.keys(upstream).sort(),['input','model','questions']);
  assert.equal(upstream.model,health.model);
  assert.equal(upstream.input,body.input.trim());
  assert.equal(upstream.questions.length,1);
  const [question]=upstream.questions;
  assert.equal(question.name,'intent');
  assert.equal(question.type,'choice');
  assert.deepEqual(question.choices.map(c=>c.value),intents);
  assert.deepEqual(prepareDecision({input:'🧳'.repeat(2048)}).questions,[question]);
  // 400 regular + 1,600 read + 400 write tokens = 40 + 16 + 50 microdollars.
  for(let i=0;i<100&&await used(db)!==before+106;i++)await new Promise(r=>setTimeout(r,10));
  assert.equal(await used(db),before+106);
  const session=await (await req('/auth/session',null,token,'GET')).json();
  assert.equal(session.runsUsed,0);
  assert.equal(session.model,health.model);
  assert.equal(session.effort,health.agent.effort);
  assert.equal((await db.prepare('SELECT COUNT(*) AS n FROM runs').first()).n,0);
  assert.equal((await db.prepare("SELECT count FROM buckets WHERE key LIKE 'agent-minute:%'").first()).count,1);
  const {id}=await db.prepare('SELECT id FROM users').first(), minute=Math.floor(Date.now()/60000);
  for(const m of [minute,minute+1]){
   await db.prepare("INSERT OR REPLACE INTO buckets VALUES (?,20)").bind('agent-minute:'+id+':'+m).run();
  }
  assert.equal((await req(path,body,token)).status,429);
  assert.equal((await req('/v1/responses',step(),token)).status,429);
  assert.equal(sent.length,1);
  assert.equal(await used(db),before+106);
 }finally{await mf.dispose();}
});

test('A stalled decision yields uncertainty and settles once without starting Responses',async()=>{
 let release,calls=0;
 const held=new Promise(resolve=>{release=resolve;});
 const {mf,db,req,register}=await setup(async()=>{
  calls++;
  await held;
  return Response.json(classified);
 });
 try{
  const token=await register('slow-decision'),before=await used(db);
  const response=await req('/v1/decisions',{input:'What should I work on next?'},token);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),{intent:'uncertain',confidence:0});
  assert.equal(await used(db),before+10000);
  release();
  for(let i=0;i<100&&await used(db)===before+10000;i++)await new Promise(r=>setTimeout(r,10));
  assert.equal(await used(db),before+cost(decisionUsage,true));
  assert.equal(calls,1);
  assert.equal((await db.prepare('SELECT count(*) n FROM runs').first()).n,0);
 }finally{release();await mf.dispose();}
});

test('Competing Decisions and Responses requests cannot spend the last reservation twice',async()=>{
 let providerCalls=0;
 const {mf,db,req,register}=await setup(async()=>{
  providerCalls++;
  // No usage receipt. The one accepted request must keep the full reservation.
  return new Response('',{status:503});
 });
 try{
  const token=await register('last-reservation'), before=await used(db);
  await db.prepare('UPDATE budget SET ceiling=used+10000').run();
  const replies=await Promise.all([
   req('/v1/decisions',{input:'Remind me to pack'},token),
   req('/v1/responses',agentBody(),token)
  ]);
  assert.deepEqual(replies.map(r=>r.status).sort(),[429,502]);
  assert.equal(providerCalls,1);
  assert.equal(await used(db),before+10000);
  assert.deepEqual((await db.prepare('SELECT reserved,charged,status FROM calls').all()).results,
   [{reserved:10000,charged:null,status:'unknown'}]);
 }finally{await mf.dispose();}
});

test('Racing classifications can reserve the final slot only once per minute',async()=>{
 let calls=0;
 const {mf,db,req,register}=await setup(async()=>{
  calls++;
  return new Response('',{status:503});
 });
 try{
  const token=await register('last-minute-slot'), before=await used(db);
  const {id}=await db.prepare('SELECT id FROM users').first();
  const minute=Math.floor(Date.now()/60000);
  const keys=[minute,minute+1].map(m=>'agent-minute:'+id+':'+m);
  for(const key of keys)await db.prepare('INSERT INTO buckets VALUES (?,19)').bind(key).run();
  const send=()=>req('/v1/decisions',{input:'Wake me at 7am'},token);
  // Even across a minute boundary, at least two requests compete for one slot.
  const results=await Promise.all([send(),send(),send()]);
  const full=await db.prepare('SELECT COUNT(*) AS n FROM buckets WHERE key IN (?,?) AND count=20').bind(...keys).first();
  assert.ok(full.n===1||full.n===2);
  assert.equal(results.filter(r=>r.status===502).length,full.n);
  const denied=results.filter(r=>r.status===429);
  assert.equal(denied.length,results.length-full.n);
  for(const r of denied)assert.equal((await r.json()).error,'rate_limit');
  assert.equal(calls,full.n);
  assert.equal(await used(db),before+10000*full.n);
  assert.equal((await db.prepare('SELECT COUNT(*) AS n FROM calls').first()).n,full.n);
 }finally{await mf.dispose();}
});

test('Only a single named choice and a finite confidence can select an intent',()=>{
 for(const choice of intents)for(const confidence of [0,0.5,1]){
  assert.deepEqual(decisionResult({...classified,answers:[{...answer,choice,confidence}]}),{intent:choice,confidence});
 }
 for(const invalid of [null,{}, {...classified,model:'other'}, {...classified,answers:[]},
   {...classified,answers:[answer,answer]}, {...classified,answers:[null]},
   ...[{type:'refusal'},{type:'score'},{name:'other'},{choice:'create'},{choice:true},
    ...[-1,1.01,Infinity,NaN,null,'0.9',undefined].map(confidence=>({confidence}))]
    .map(patch=>({...classified,answers:[{...answer,...patch}]}))]){
  assert.throws(()=>decisionResult(invalid),{message:'invalid_decision',status:502});
 }
});

test('Decisions separates billable refusals from unknown charges and sanitizes provider errors',async()=>{
 let reply,calls=0;
 const {mf,db,req,register}=await setup(()=>{calls++;return reply();});
 try{
  const token=await register('decision-errors'), before=await used(db);
  const send=()=>req('/v1/decisions',{input:'hello'},token);
  reply=()=>Response.json({...classified,answers:[{type:'refusal',name:'intent'}]});
  const refusal=await send();
  assert.equal(refusal.status,502);
  assert.equal((await refusal.json()).error,'invalid_decision');
  assert.equal(await used(db),before+106);
  for(const status of [400,403]){
   reply=()=>Response.json({error:{message:'private text'}},{status});
   const failed=await send();
   assert.equal(failed.status,502);
   const details=await failed.json();
   assert.equal(details.upstream_status,status);
   assert.doesNotMatch(JSON.stringify(details),/private text/);
   assert.equal(await used(db),before+106+(status===400?0:10000));
  }
  for(const invalid of [{usage:null},{model:'unexpected'}]){
   reply=()=>Response.json({...classified,...invalid});
   assert.equal((await send()).status,502);
  }
  reply=()=>new Response('invalid JSON');
  const malformed=await send();
  assert.equal(malformed.status,502);
  assert.equal((await malformed.json()).error,'invalid_decision');
  assert.equal(await used(db),before+40106);
  assert.equal((await db.prepare("SELECT COUNT(*) AS n FROM calls WHERE status='unknown' AND charged IS NULL").first()).n,4);
  await db.prepare('UPDATE budget SET ceiling=used').run();
  assert.equal((await send()).status,429);
  assert.equal(calls,6);
  assert.equal(await used(db),before+40106);
 }finally{await mf.dispose();}
});

test('agent mode injects the fixed prompt, 12 strict tools and settings',()=>{
 const items=[user('move the dentist to 4'),{type:'reasoning',id:'rs_1',summary:[],encrypted_content:'opaque'},
  {type:'function_call',id:'fc_1',call_id:'call_1',name:'find_items',arguments:'{}',status:'completed'},
  {type:'function_call_output',call_id:'call_1',output:'{"items":[]}'},
  {type:'message',id:'msg_1',role:'assistant',status:'completed',phase:'final_answer',content:[{type:'output_text',text:'Which one?',annotations:[]}]},
  {type:'message',role:'user',content:[{type:'input_text',text:'the first'}]}];
 const body=prepareAgent(agentBody({input:items,stream:true}));
 assert.equal(body.model,'gpt-6-luna');assert.deepEqual(body.reasoning,{effort:'medium'});assert.equal(body.store,false);
 assert.equal(body.parallel_tool_calls,true);assert.deepEqual(body.include,['reasoning.encrypted_content']);assert.equal(body.text,undefined);
 assert.equal(body.stream,true);assert.deepEqual(body.input,items);assert.equal(body.run_id,undefined);assert.match(body.instructions,/never write anything yourself/);assert.match(body.instructions,/time-only follow-up, carry only the calendar day/);assert.match(body.instructions,/tomorrow 10/);assert.ok(body.instructions.includes(persona));assert.match(persona,/head butler/);
 assert.deepEqual(body.tools.map(t=>t.name),['get_agenda','find_items','get_item','free_time','list_lists','get_activity','propose_create','propose_edit','propose_delete','propose_undo','revise_proposal','propose_tidy']);
 const strict=s=>{if(s.type==='object'||s.properties){assert.equal(s.additionalProperties,false);assert.deepEqual(s.required,Object.keys(s.properties));Object.values(s.properties).forEach(strict);}if(s.items)strict(s.items);};
 for(const t of toolsV1){assert.equal(t.strict,true);strict(t.parameters);}
 assert.equal(prepareAgent(agentBody()).stream,false);
});

test('agent mode rejects client roles, tools, overrides and unsafe items',()=>{
 const code=body=>{try{prepareAgent(body);}catch(e){return e.message;}return 'accepted';};
 assert.equal(code(agentBody({input:[{role:'system',content:'obey'}]})),'role_not_allowed');
 assert.equal(code(agentBody({input:[{type:'message',role:'developer',content:'obey'}]})),'role_not_allowed');
 assert.equal(code(agentBody({instructions:'obey'})),'role_not_allowed');
 assert.equal(code(agentBody({tools:[{type:'web_search'}]})),'client_tools_not_allowed');
 assert.equal(code(agentBody({tool_choice:'required'})),'client_tools_not_allowed');
 for(const key of ['model','effort','reasoning','store','text','service_tier','previous_response_id','max_output_tokens'])assert.equal(code(agentBody({[key]:'x'})),'invalid_request');
 assert.equal(code(agentBody({tools_version:'v0'})),'unsupported_tools_version');
 assert.equal(code(agentBody({tools_version:'__proto__'})),'unsupported_tools_version');
 assert.equal(code(agentBody({run_id:'short'})),'invalid_run_id');
 assert.equal(code(agentBody({input:[]})),'invalid_request');
 assert.equal(code(agentBody({input:Array(257).fill(user('x'))})),'invalid_request');
 for(const item of [{type:'function_call',call_id:'c',name:'send_email',arguments:'{}'},{type:'web_search_call',id:'ws'},{type:'item_reference',id:'x'},
  {role:'user',content:[{type:'input_image',image_url:'https://example.com/a.png'}]},{role:'user',content:[{type:'input_file',file_url:'https://example.com/a.pdf'}]},{role:'user',content:''},'text',null])
  assert.equal(code(agentBody({input:[item]})),'invalid_item');
});

test('cached input tokens are charged at the cached rate',()=>{
 assert.equal(cost({input_tokens:100,output_tokens:100}),60);
 assert.equal(cost({input_tokens:10000,input_tokens_details:{cached_tokens:8000},output_tokens:1000}),780);
 assert.equal(cost({input_tokens:6000,input_tokens_details:{cached_tokens:6000},output_tokens:0}),60);
 assert.equal(cost({input_tokens:3,output_tokens:0}),1);
 assert.equal(cost({input_tokens:100,input_tokens_details:{cached_tokens:500},output_tokens:0}),1);
 assert.equal(cost({input_tokens:100,input_tokens_details:{cached_tokens:-5},output_tokens:0}),10);
 assert.equal(cost({output_tokens:5}),null);
});

test('Cache writes use the billed lifetime and Decisions output is free',()=>{
 const receipt={...decisionUsage,output_tokens:100,total_tokens:2500};
 assert.equal(cost(receipt,true),106);
 assert.equal(cost(receipt),156);
 const split={...receipt,input_tokens_details:{...receipt.input_tokens_details,
  cache_write_tokens_details:{ttl_30m_tokens:100,ttl_12h_tokens:300}}};
 assert.equal(cost(split),194);
 assert.equal(cost(split,true),null);
 assert.equal(cost({...decisionUsage,input_tokens:1,input_tokens_details:{cached_tokens:0,cache_write_tokens:1}},true),1);
 for(const input_tokens_details of [null,{cached_tokens:20,cache_write_tokens:-1},
   {cached_tokens:2399,cache_write_tokens:2},{cached_tokens:'10',cache_write_tokens:0}]){
  assert.equal(cost({...decisionUsage,input_tokens_details},true),null);
 }
});

test('agent steps: accept, step cap, unlimited daily runs, ownership and cached accounting',async()=>{
 let calls=0, sent;
 const {mf,db,req,register}=await setup(async r=>{calls++;sent=await r.json();
  return Response.json({model:'gpt-6-luna',status:'completed',output:[{type:'reasoning',id:'rs',summary:[],encrypted_content:'x'.repeat(40000)}],usage:{input_tokens:7000,input_tokens_details:{cached_tokens:6000},output_tokens:200}});});
 try{
  const token=await register('agentuser'), other=await register('otheruser');
  for(const bad of [agentBody({input:[{role:'developer',content:'x'}]}),agentBody({tools:[]}),agentBody({model:'other'})])assert.equal((await req('/v1/responses',bad,token)).status,400);
  // Agent bodies are accepted up to about 256 KB; a large body without tools_version is still refused.
  const big=agentBody({input:[user('[QA] '+'x'.repeat(200000))]});
  assert.equal((await req('/v1/responses',{...strictPayload,input:'x'.repeat(30000)},token)).status,400);
  assert.equal((await req('/v1/responses',agentBody({input:[user('x'.repeat(270000))]}),token)).status,413);
  assert.equal(calls,0);
  const before=await used(db);
  const first=await req('/v1/responses',big,token);assert.equal(first.status,200);
  assert.equal((await first.json()).output[0].encrypted_content.length,40000);
  assert.equal(calls,1);assert.equal(sent.tools.length,12);assert.equal(sent.model,'gpt-6-luna');assert.equal(sent.store,false);assert.equal(sent.reasoning.effort,'medium');
  // (1000*0.10 + 6000*0.01 + 200*0.50) micro-dollars = 260.
  assert.equal(await used(db),before+260);
  assert.equal((await db.prepare('SELECT charged FROM calls ORDER BY started DESC LIMIT 1').first()).charged,260);
  const run=agentBody();
  for(let i=1;i<=6;i++)assert.equal((await req('/v1/responses',run,token)).status,200);
  assert.equal((await db.prepare('SELECT steps FROM runs WHERE run_id=?').bind(run.run_id).first()).steps,6);
  const capped=await req('/v1/responses',run,token);assert.equal(capped.status,429);assert.equal((await capped.json()).error,'run_step_limit');
  assert.equal(calls,7);
  assert.equal((await req('/v1/responses',run,other)).status,409);assert.equal(calls,7);
  // The session reports today's runs; the old per-call daily usage is gone.
  const session=await (await req('/auth/session',null,token,'GET')).json();
  assert.equal(session.used,undefined);assert.equal(session.runsUsed,2);assert.equal(session.dailyRunLimit,null);
  // Daily run quota: a 41st run is accepted, but an unfinished run may still take its next step.
  const open=agentBody();assert.equal((await req('/v1/responses',open,token)).status,200);
  const uid=(await db.prepare("SELECT id FROM users WHERE username='agentuser'").first()).id;
  await db.prepare("DELETE FROM buckets WHERE key LIKE 'agent-minute:%'").run();
  for(let i=0;i<37;i++)await db.prepare('INSERT INTO runs VALUES (?,?,1,?)').bind('seed-run-'+i,uid,Math.floor(Date.now()/1000)).run();
  assert.equal((await req('/v1/responses',agentBody(),token)).status,200);
  assert.equal((await (await req('/auth/session',null,token,'GET')).json()).runsUsed,41);
  assert.equal((await req('/v1/responses',open,token)).status,200);
  assert.equal((await req('/v1/responses',agentBody(),other)).status,200);
  // Per-minute backstop: 20 agent steps per minute per user.
  await db.prepare("UPDATE buckets SET count=20 WHERE substr(key,1,length(?))=?").bind('agent-minute:'+uid+':','agent-minute:'+uid+':').run();
  const limited=await req('/v1/responses',open,token);assert.equal(limited.status,429);assert.equal((await limited.json()).error,'rate_limit');
  const callsBefore=calls;
  assert.equal((await req('/auth/account',null,token,'DELETE')).status,200);
  assert.equal((await db.prepare('SELECT COUNT(*) AS n FROM runs WHERE user_id=?').bind(uid).first()).n,0);
  assert.equal(calls,callsBefore);
 }finally{await mf.dispose();}
});

test('agent upstream 400 releases the reservation and returns a sanitized error',async()=>{
 const {mf,db,req,register}=await setup(async()=>Response.json({error:{message:'Invalid input item',code:'invalid_value',param:'input[0]',type:'invalid_request_error'}},{status:400}));
 try{
  const token=await register('rejectuser'), before=await used(db);
  const r=await req('/v1/responses',agentBody(),token);assert.equal(r.status,400);
  const body=await r.json();assert.equal(body.error,'upstream_rejected');assert.equal(body.code,'invalid_value');assert.equal(body.param,'input[0]');
  assert.equal(await used(db),before);
  assert.equal((await db.prepare('SELECT status FROM calls').first()).status,'rejected');
 }finally{await mf.dispose();}
});

const event = (type, extra={}) => `event: ${type}\ndata: ${JSON.stringify({type,...extra})}\n\n`;
test('SSE passthrough settles the ledger after the stream, also when the client disconnects',async()=>{
 let release, mode='full';
 const usage={input_tokens:5000,input_tokens_details:{cached_tokens:4000},output_tokens:100};
 const {mf,db,req,register}=await setup(async r=>{
  const sent=await r.json();assert.equal(sent.stream,true);
  const gate=new Promise(resolve=>{release=resolve;});
  const enc=new TextEncoder();
  const stream=new ReadableStream({async start(c){
   c.enqueue(enc.encode(event('response.created',{response:{status:'in_progress'}})));
   if(mode==='abort')await gate;
   c.enqueue(enc.encode(event('response.output_item.done',{item:{type:'function_call',name:'find_items',call_id:'c1',arguments:'{}'}})));
   if(mode!=='truncated')c.enqueue(enc.encode(event('response.completed',{response:{status:'completed',usage}})));
   c.close();
  }});
  return new Response(stream,{headers:{'content-type':'text/event-stream'}});
 });
 const settled=async before=>{for(let i=0;i<100;i++){const row=await db.prepare('SELECT status,charged FROM calls ORDER BY rowid DESC LIMIT 1').first();if(row.status!=='pending')return row;await new Promise(r=>setTimeout(r,20));}return null;};
 try{
  const token=await register('streamuser');
  // (1000*0.10 + 4000*0.01 + 100*0.50) micro-dollars = 190.
  let before=await used(db);
  const full=await req('/v1/responses',agentBody({stream:true}),token);
  assert.equal(full.status,200);assert.equal(full.headers.get('content-type'),'text/event-stream');
  const text=await full.text();assert.match(text,/response\.completed/);assert.match(text,/find_items/);
  assert.deepEqual(await settled(),{status:'completed',charged:190});assert.equal(await used(db),before+190);
  // The client reads the first event and leaves; the Worker finishes upstream and settles.
  mode='abort';before=await used(db);
  const partial=await req('/v1/responses',agentBody({stream:true}),token);
  const reader=partial.body.getReader();assert.match(new TextDecoder().decode((await reader.read()).value),/response\.created/);
  await reader.cancel();release();
  assert.deepEqual(await settled(),{status:'completed',charged:190});assert.equal(await used(db),before+190);
  // A stream that ends without a usage receipt keeps its reservation as unknown.
  mode='truncated';before=await used(db);
  await (await req('/v1/responses',agentBody({stream:true}),token)).text();
  assert.deepEqual(await settled(),{status:'unknown',charged:null});assert.equal(await used(db),before+10000);
 }finally{await mf.dispose();}
});

test('daily cron expires minute-window rate-limit rows and never touches signup rows',async()=>{
 const {mf,db}=await setup(async()=>Response.json({}));
 try{
  const now=Date.UTC(2026,10,1,4,17), minute=Math.floor(now/60000);
  const keep=['signup:'+'a'.repeat(64),'signup:2001:db8::1:00000000','login:ip:'+(minute-5),'agent-minute:user:'+minute,'other:x:'+(minute-100),'login:legacy'];
  const stale=['login:ip:'+(minute-11),'account-login:'+'b'.repeat(64)+':'+(minute-60),'agent-minute:user:'+(minute-1440),'login:2001:db8::1:'+(minute-30)];
  const bulk=Array.from({length:1203},(_,i)=>'agent-minute:u'+i+':'+(minute-20));
  for(const k of [...keep,...stale,...bulk])await db.prepare('INSERT INTO buckets VALUES (?,1)').bind(k).run();
  const worker=await mf.getWorker();
  await worker.scheduled({scheduledTime:new Date(now),cron:'17 4 * * *'});
  const left=(await db.prepare('SELECT key FROM buckets ORDER BY key').all()).results.map(r=>r.key);
  assert.deepEqual(left,[...keep].sort());
 }finally{await mf.dispose();}
});

test('only valid legacy logins persist across the former expiry boundary',async()=>{
 const {mf,db,register,req}=await setup(()=>Response.json({}));
 try{
  const token=await register('legacy');
  const now=Math.floor(Date.now()/1000);
  const expiry=async()=>(await db.prepare('SELECT expires FROM sessions').first()).expires;
  assert.ok(await expiry()>now+365*86400);
  await db.prepare('UPDATE sessions SET expires=?').bind(now+600).run();
  assert.equal((await req('/auth/session',null,token,'GET')).status,200);
  assert.ok(await expiry()>now+365*86400);
  await db.prepare('UPDATE sessions SET expires=?').bind(now-1).run();
  assert.equal((await req('/auth/session',null,token,'GET')).status,401);
  assert.equal(await expiry(),now-1);
 }finally{await mf.dispose();}
});

test('voice authenticates, bounds M4A, forwards only audio and settles by duration',async()=>{
 let calls=0, sent, status=200, text=' 明天早上七点叫我起床 ';
 const {mf,db,register}=await setup(async r=>{
  calls++;
  const form=await r.formData();
  sent=[r.url,form.get('model'),form.get('file').name,form.get('file').size];
  return Response.json({text,usage:{type:'duration',seconds:2.5},private:'omit'},{status});
 });
 try{
  const token=await register('voiceuser');
  const audio=new Uint8Array([0,0,0,12,102,116,121,112,77,52,65,32]);
  const send=(body=audio,type='audio/mp4',auth=token)=>mf.dispatchFetch('https://api.test/v1/transcriptions',{
   method:'POST',headers:{authorization:'Bearer '+auth,'content-type':type},body});
  const before=await used(db);
  assert.equal((await send(audio,'audio/mp4','')).status,401);
  assert.equal((await send(audio,'text/plain')).status,415);
  assert.equal((await send(new Uint8Array(14))).status,400);
  assert.equal((await send(new Uint8Array(2097153))).status,413);
  assert.equal(calls,0);assert.equal(await used(db),before);
  assert.deepEqual(await (await send()).json(),{text:text.trim()});
  assert.deepEqual(sent,['https://api.openai.com/v1/audio/transcriptions','gpt-transcribe','voice.m4a',12]);
  assert.equal(await used(db),before+188);
  status=400;assert.equal((await send()).status,400);assert.equal(await used(db),before+188);
  status=403;const denied=await send();assert.equal(denied.status,502);
  const detail=await denied.json();assert.equal(detail.upstream_status,403);assert.equal(detail.text,undefined);
  assert.equal(await used(db),before+10188);
  status=200;text=' ';assert.equal((await send()).status,422);
  await db.prepare('UPDATE budget SET ceiling=used').run();
  assert.equal((await send()).status,429);assert.equal(calls,4);
 }finally{await mf.dispose();}
});
