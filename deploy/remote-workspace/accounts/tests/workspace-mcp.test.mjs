import assert from 'node:assert/strict';
import test from 'node:test';
import {spawn, spawnSync} from 'node:child_process';
import {once} from 'node:events';
import {text} from 'node:stream/consumers';
import {mkdtempSync, readFileSync, writeFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {fileURLToPath} from 'node:url';
import mcp from '../workspace-mcp.cjs';

const source = fileURLToPath(new URL('../workspace-mcp.cjs',import.meta.url));
function call(dir, messages) {
  const input = messages.map((params,i) => JSON.stringify({jsonrpc:'2.0',id:i+1,...params})).join('\n')+'\n';
  const result = spawnSync(process.execPath,[source,dir],{input,encoding:'utf8'});
  assert.equal(result.status,0);
  return result.stdout.trim().split('\n').map(JSON.parse);
}
test('native tool discovery is per turn and a second request cannot replace the first', t=>{
  const dir=mkdtempSync(join(tmpdir(),'kolmogor-native-test-'));
  t.after(()=>rmSync(dir,{recursive:true,force:true}));
  const catalog=mcp.definitions({});
  writeFileSync(join(dir,'tools.json'),JSON.stringify(catalog));
  const request=(name,args={})=>({method:'tools/call',params:{name,arguments:args}});
  const [init,list,unauthorized,invalid,first,second]=call(dir,[
    {method:'initialize',params:{protocolVersion:'2025-06-18'}},{method:'tools/list'},
    request('imessage_send'),request('connections',{tool:'terminal'}),
    request('connections'),request('terminal',{command:'echo fixture'})]);
  assert.equal(init.result.instructions,undefined);
  assert.deepEqual(list.result.tools,catalog);
  assert.equal(unauthorized.error.code,-32602);
  assert.equal(invalid.error.code,-32602);
  const {id,action}=JSON.parse(readFileSync(join(dir,'proposal.json'),'utf8'));
  assert.deepEqual(action,{tool:'connections'});
  assert.deepEqual(JSON.parse(first.result.content[0].text),{status:'pending_dispatch',id});
  assert.equal(second.result.isError,true);
  assert.ok(mcp.definitions({imessage:true}).some(tool=>tool.name==='imessage_send'));
  assert.ok(!mcp.definitions({imessage:true}).some(tool=>tool.name==='contacts_list'));
  assert.ok(mcp.definitions({imessage:true,contacts:true}).some(tool=>tool.name==='contacts_list'));
});

test('only a completed, confirmed native proposal leaves the worker as an action', {timeout:20000}, async () => {
  const turnInput=readFileSync(new URL('../turn-input.cjs',import.meta.url),'utf8');
  const worker = `
    const workspaceMcpSource = ${JSON.stringify(readFileSync(source,'utf8'))};
    async function runWorkspaceTurn({prompt,tools}) {
      const fixture={tool:'connections'};
      if(prompt==='text') return {status:'completed',reply:JSON.stringify(fixture)};
      const file=require('node:path').join(tools.dir,'proposal.json');
      require('node:fs').writeFileSync(file,JSON.stringify({id:'test-receipt',action:fixture}));
      const id=prompt==='wrong receipt'?'old-id':'test-receipt';
      if(prompt!=='unconfirmed') tools.confirm('connections',[{type:'text',text:JSON.stringify({status:'pending_dispatch',id})}]);
      return {status:prompt==='failed'?'failed':'completed',rerouted:prompt==='rerouted',thread:'fixture-thread',model:'fixture-model'};
    }
    ${turnInput}`;
  for(const [mode,status] of [['text','completed'],['confirmed','action'],['unconfirmed','interrupted'],
    ['wrong receipt','interrupted'],['failed','failed'],['rerouted','interrupted']]) {
    const proc=spawn(process.execPath,['-e',worker,'workspace-chat']);
    const completed=once(proc,'close'), output=text(proc.stdout);
    proc.stdin.write(JSON.stringify({prompt:mode,tools:{}})+'\n');
    assert.deepEqual(await completed,[0,null]);
    const result=JSON.parse(await output);
    assert.equal(result.status,status);
    assert.deepEqual(result.action,mode==='confirmed'?{tool:'connections'}:undefined);
  }
});

test('Claude receives separate context and literal user content without prompt flags', async ()=>{
  const {reply}=await import('../claude-chat.cjs');
  const {EventEmitter}=await import('node:events');
  const {PassThrough,Writable}=await import('node:stream');
  const session='1be65b11-18d8-49d0-b74b-abb7c96934ca',model='claude-fixture';
  const prompt='  sign in\nplease  ', context='{"previousSignIn":{"tab":"fixture"}}';
  let input;
  function start(args){
    assert.ok(!args.some(arg=>arg.includes('system-prompt')));
    const proc=new EventEmitter();
    proc.stdout=new PassThrough();
    proc.stdin=new Writable({
      write(chunk,_,done){
        const frame=JSON.parse(chunk);
        if(frame.type==='control_request') proc.stdout.write(JSON.stringify({type:'control_response',
          response:{request_id:frame.request_id,response:{account:{email:'fixture@example.invalid'},
            models:[{resolvedModel:model}]}}})+'\n');
        else input=frame.message.content;
        done();
      },
      final(done){proc.stdout.end();proc.emit('close',0);done();}
    });
    return proc;
  }
  await reply({thread:session,model,prompt,context},start,()=>{});
  assert.deepEqual(input,[{type:'text',text:context},{type:'text',text:prompt}]);
});
