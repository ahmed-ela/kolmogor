import assert from 'node:assert/strict';
import test from 'node:test';
import { once } from 'node:events';
import { spawn } from 'node:child_process';
import { mkdtemp,readFile,writeFile,rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';

for(const [provider,cli,model] of [['codex','codex','fixture'],['gemini','agy','gemini-fixture'],['claude','claude','claude-fixture']]){
  test(provider+' pause stops the child even while its CLI has produced no output', {timeout:10000},async t=>{
    const dir=await mkdtemp(join(tmpdir(),'kg-pause-'));
    t.after(()=>rm(dir,{recursive:true,force:true}));
    await writeFile(join(dir,cli),'#!/usr/bin/env node\nprocess.stdin.once("data",()=>require("fs").writeFileSync(process.env.QA_PID,String(process.pid)));process.stdin.resume();',{mode:0o700});
    const scripts=await Promise.all([provider+'-chat.cjs','turn-input.cjs'].map(f=>readFile(new URL('../'+f,import.meta.url),'utf8')));
    // Codex normally starts with its pod-only working directory. Use the disposable directory on the test host.
    const script=scripts.join('\n').replace("const cwd = '/opt/kolmogor-chat/workspace';","const cwd = "+JSON.stringify(dir)+";");
    const worker=spawn(process.execPath,['-e',script,'workspace-chat'],{
      env:{...process.env,PATH:dir+':'+process.env.PATH,QA_PID:join(dir,'pid')},stdio:['pipe','pipe','pipe']});
    t.after(()=>worker.kill());
    const exit=once(worker,'close');
    let output='';
    worker.stdout.on('data',buf=>output+=buf);
    worker.stdin.write(JSON.stringify({thread:null,prompt:'synthetic',model})+'\n');
    let pid;
    for (let i=0;i<300&&!pid;i++){try{pid=Number(await readFile(join(dir,'pid'),'utf8'));}catch{await wait(10);}}
    assert.ok(pid,'CLI received its initialization');
    worker.stdin.write('pause\n');
    assert.deepEqual(await exit,[0,null]);
    assert.deepEqual(JSON.parse(output),{status:'paused'});
    assert.throws(()=>process.kill(pid,0),{code:'ESRCH'});
  });
}
