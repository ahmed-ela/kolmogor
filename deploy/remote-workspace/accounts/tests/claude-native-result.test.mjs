import assert from 'node:assert/strict';
import test from 'node:test';
import {randomUUID} from 'node:crypto';
import {createServer} from 'node:net';
import {once, EventEmitter} from 'node:events';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {PassThrough,Writable} from 'node:stream';
import {createInterface} from 'node:readline';
import {setImmediate as tick} from 'node:timers/promises';
import {DatabaseSync} from 'node:sqlite';
import claude from '../claude-chat.cjs';
import mcp from '../workspace-mcp.cjs';
import {workspaceBroker} from '../broker-client.mjs';
import {WorkspaceChats} from '../chats.mjs';

const model='claude-test', account='fixture@example.invalid';
function fixture(thread, variant, inputs) {
  return () => {
    const proc=new EventEmitter();
    proc.stdout=new PassThrough();
    const emit = event => proc.stdout.write(JSON.stringify(event)+'\n');
    const assistant = content => emit({type:'assistant',session_id:thread,message:{model,content}});
    proc.stdin=new Writable({
      write(line,_,done) {
        const frame=JSON.parse(line);
        if (frame.type==='control_request') {
          assert.deepEqual(frame.request.sdkMcpServers,['workspace']);
          emit({type:'control_response',response:{request_id:frame.request_id,response:{
            account:{email:account},models:[{resolvedModel:model}]}}});
        } else if (frame.type==='user') {
          inputs.push(frame.message);
          assistant([{type:'tool_use',id:'call-one',name:'mcp__workspace__connections',input:{}}]);
          const rpc = {id:7,method:'tools/call',params:{name:variant==='wrong tool'?'terminal':'connections',arguments:{}}};
          emit({type:'control_request',request_id:'native-request',request:{subtype:'mcp_message',server_name:'workspace',message:rpc}});
        } else {
          const reply = frame.response.response.mcp_response;
          assert.equal(frame.response.request_id,'native-request');
          assert.equal(reply.id,7);
          const receipt=JSON.parse(reply.result.content[0].text);
          assert.equal(receipt.output,'fixture receipt');
          assert.equal(reply.result.isError,variant==='tool error');
          let content=variant==='wrong output'?[{type:'text',text:'{}'}]:reply.result.content;
          if (variant.includes('image')) {
            const picture=content[1];
            assert.deepEqual(picture,{type:'image',mimeType:'image/jpeg',data:'/9j/AA=='});
            content=[content[0],{type:'image',source:{type:'base64',media_type:picture.mimeType,
              data:variant==='wrong image'?'altered':picture.data}}];
            content.push({type:'text',text:'[Image: source: /home/node/.claude/projects/-tmp/'+
              (variant==='wrong image path'?randomUUID():thread)+'/tool-results/mcp-workspace-blob-12345678-test.jpg]'});
          }
          emit({type:'user',session_id:thread,message:{content:[{type:'tool_result',tool_use_id:
            variant==='wrong ID'?'other-call':'call-one',is_error:reply.result.isError,content}]}});
          assistant([{type:'text',text:receipt.output}]);
          emit({type:'result',session_id:thread,subtype:'success',result:receipt.output});
        }
        done();
      },
      final(done) {proc.stdout.end();proc.emit('close',0);done();}
    });
    return proc;
  };
}
for (const variant of ['success','tool error','wrong tool','wrong ID','wrong output','image','wrong image','wrong image path']) {
  test('Claude native receipt — '+variant,async()=>{
    const thread=randomUUID(),inputs=[],proposals=[],deltas=[];
    const tools={catalog:mcp.definitions({}),async request(frame) {
      assert.deepEqual(frame,{thread,account,model,action:{tool:'connections'}});
      proposals.push(frame);
      return {tool:'connections',ok:variant!=='tool error',output:'fixture receipt',...(variant.includes('image') && {image:'/9j/AA=='})};
    }};
    const pending=claude.reply({thread,model,prompt:'check',expectedEmail:account,tools},
      fixture(thread,variant,inputs),t=>deltas.push(t));
    if (variant.startsWith('wrong')) {
      await assert.rejects(pending,/Unverified/);
      assert.deepEqual(deltas,[]);
    } else {
      assert.equal((await pending).reply,'fixture receipt');
      assert.deepEqual(deltas,[{delta:'fixture receipt'}]);
    }
    assert.equal(proposals.length,variant==='wrong tool'?0:1);
    assert.deepEqual(inputs,[{role:'user',content:'check'}]);
  });
}

for (const scenario of ['allow','deny','disconnect','repeat']) {
  test('Restricted Claude action over the live broker protocol — '+scenario,async t=>{
    const dir=await mkdtemp(join(tmpdir(),'kg-'));
    const path=join(dir,'broker.sock'), server=createServer();
    server.listen(path);await once(server,'listening');
    t.after(async()=>{server.close();await rm(dir,{recursive:true,force:true});});
    const workspace='owner', selected='claude/'+model, thread=randomUUID(), request=randomUUID();
    const broker=workspaceBroker(path), db=new DatabaseSync(':memory:');
    const dispatches=[];
    const chats=new WorkspaceChats(db,broker.chat,async(owner,action)=>{
      assert.equal(owner,workspace);dispatches.push(action);return {ok:true,output:'fixture receipt'};
    });
    const socketPromise=once(server,'connection');
    const {id}=chats.send(workspace,null,request,'check',selected);
    const [peer]=await socketPromise;t.after(()=>peer.destroy());
    const source=createInterface({input:peer})[Symbol.asyncIterator]();
    const first=JSON.parse((await source.next()).value);
    assert.equal(first.turn.prompt,'check');
    const call={id:randomUUID(),action:{tool:'connections'},thread,account,model:selected};
    const send=data=>peer.write(JSON.stringify(data)+'\n');
    send({toolRequest:call});
    const turn=()=>chats.read(workspace,id,999).turns[0];
    async function until(f){for(let i=0;i<500&&!f();i++)await tick();assert.ok(f());}
    await until(()=>turn().actions.length);
    const [pending]=turn().actions;
    assert.equal(pending.state,'pending');assert.equal(dispatches.length,0);
    if(scenario==='disconnect') peer.destroy();
    else {
      assert.equal(chats.actions.decide(workspace,id,request,pending.id,scenario!=='deny'),true);
      if(scenario!=='deny') {
        const receipt=JSON.parse((await source.next()).value);
        assert.deepEqual(receipt,{id:call.id,toolResult:{tool:'connections',ok:true,output:'fixture receipt'}});
        if(scenario==='repeat')send({toolRequest:call});
        else send({status:'completed',thread,model:selected,account,reply:'fixture receipt'});
      }
    }
    await until(()=>turn().state!=='working');
    assert.equal(dispatches.length,['allow','repeat'].includes(scenario)?1:0);
    assert.equal(turn().actions.length,1);
    if(scenario==='allow') assert.equal(turn().reply,'fixture receipt');
    else assert.notEqual(turn().state,'completed');
    assert.equal(chats.actions.decide(workspace,id,request,pending.id,true),false);
    db.close();
  });
}
