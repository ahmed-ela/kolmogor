// Optional USB transport for SavedLoginDeviceFixtureTests. Keys and challenges are disposable test inputs.
import {execFileSync} from 'node:child_process';
import {mkdtempSync,readFileSync,rmSync,writeFileSync} from 'node:fs';
import {join} from 'node:path';
import {tmpdir} from 'node:os';
import {setTimeout as delay} from 'node:timers/promises';
import {DatabaseSync} from 'node:sqlite';
import assert from 'node:assert/strict';
import {SavedLoginApprovals} from '../saved-login.mjs';

export async function phoneApproval({target,account,prepare}) {
  const device=process.env.KOLMOGOR_FIXTURE_DEVICE;
  const tmp=mkdtempSync(join(tmpdir(),'kolmogor-approve-fixture-'));
  const copy=(dir,from,to)=>execFileSync('xcrun',['devicectl','device','copy',dir,'--device',device,'--domain-type','appDataContainer',
    '--domain-identifier','com.ahmedelamin.Kolmogor','--source',from,'--destination',to,'--quiet','--timeout','8'],{timeout:10500,stdio:'ignore'});
  const file=name=>join(tmp,name);
  const read=key=>{rmSync(file(key),{force:true});copy('from','tmp/'+key,file(key));return readFileSync(file(key));};
  const db=new DatabaseSync(':memory:');
  try {
    const pin=read('workspace-login-public-key');assert.equal(pin.length,65);assert.equal(pin[0],4);
    const service=new SavedLoginApprovals(db), owner='fixture-owner';
    db.prepare('INSERT INTO workspace_login_phones VALUES(?,?)').run(owner,pin.toString('base64'));
    const readyUntil=Date.now()+85000;
    let ready=false;
    while(Date.now()<readyUntil && !ready) {
      try{ready=read('saved-login-qualification-ready').toString()==='waiting';} catch{}
      if(!ready)await delay(500);
    }
    assert.ok(ready,'Physical fixture test has not started');
    const common={owner,session:'fixture-session',route:'fixture-action',binding:{profile:'fixture',workspace:'physical-phone-fixture',...target}};
    const offer=await service.issue({...common,inspect:async ticket=>(await prepare(ticket)).status});
    assert.ok(offer);writeFileSync(file('offer'),JSON.stringify(offer),{mode:0o600});
    copy('to',file('offer'),'tmp/saved-login-qualification-offer');
    console.log('Original Chrome fixture is waiting for the iPhone approval.');
    const deadline=JSON.parse(Buffer.from(offer.payload,'base64')).expires;
    while(Date.now()<deadline){
      let reply;
      try{reply=JSON.parse(read('saved-login-qualification-result'));}catch{}
      if(reply?.ticket===offer.ticket) {
        const grant=service.take({...common,...reply});
        assert.ok(grant && grant.account===account,'Phone signature did not authorize the original Chrome observation');
        assert.equal(service.take({...common,...reply}),undefined,'Repeated phone receipt must fail');
        return [grant.ticket,grant.document];
      }
      await delay(750);
    }
    throw Error('No current Face ID approval before expiry');
  }finally{db.close();rmSync(tmp,{recursive:true,force:true});}
}
