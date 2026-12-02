import test from 'node:test';
import assert from 'node:assert/strict';
import { generateKeyPairSync, sign } from 'node:crypto';
import { DatabaseSync } from 'node:sqlite';
import { SavedLoginApprovals } from '../saved-login.mjs';

function scenario(){
  const db=new DatabaseSync(':memory:'); let now=1000;
  const approvals=new SavedLoginApprovals(db,()=>now);
  const keys=generateKeyPairSync('ec',{namedCurve:'P-256'});
  const jwk=keys.publicKey.export({format:'jwk'});
  const pin=Buffer.concat([Buffer.from([4]),Buffer.from(jwk.x,'base64url'),Buffer.from(jwk.y,'base64url')]).toString('base64');
  const common={owner:'owner',session:'authenticated-session',route:'/original/chat/action',binding:{profile:'profile',workspace:'workspace',tab:'A'.repeat(32),url:'https://outlook.office.com/mail/'}};
  const observation={ready:true,account:'demo@example.invalid',document:'B'.repeat(32)};
  const enroll=()=>db.prepare('INSERT OR REPLACE INTO workspace_login_phones VALUES(?,?)').run(common.owner,pin);
  async function request(){
    const result=await approvals.issue({...common,inspect:async()=>observation});
    if (!result) return;
    const sig=sign('sha256',Buffer.concat([Buffer.from('Kolmogor workspace Chrome saved login v1\0'),Buffer.from(result.payload,'base64')]),keys.privateKey);
    return {ticket:result.ticket,signature:sig.toString('base64')};
  }
  return {db,approvals,common,observation,enroll,request,advance:()=>{now+=90000;}};
}
test('only a paired phone approving the exact outstanding action can submit once',async()=>{
  const s=scenario();assert.equal(await s.request(),undefined);s.enroll();
  const signed=await s.request();
  for(const changed of [{session:'other'},{owner:'other'},{route:'/other'}]){
    assert.equal(s.approvals.take({...s.common,...signed,...changed}),undefined);
  }
  assert.equal(s.approvals.take({...s.common,...signed})?.account,s.observation.account);
  assert.equal(s.approvals.take({...s.common,...signed}),undefined);
});
test('replaced, expired, tampered and revoked approvals cannot submit',async()=>{
  const s=scenario();s.enroll();const old=await s.request();const current=await s.request();
  assert.equal(s.approvals.take({...s.common,...old}),undefined);
  assert.equal(s.approvals.take({...s.common,...current,signature:old.signature}),undefined);
  const expire=await s.request();s.advance();assert.equal(s.approvals.take({...s.common,...expire}),undefined);
  const changed=await s.request();
  assert.equal(s.approvals.take({...s.common,...changed,binding:{...s.common.binding,tab:'C'.repeat(32)}}),undefined);
  const revoked=await s.request();s.db.exec('DELETE FROM workspace_login_phones');assert.equal(s.approvals.take({...s.common,...revoked}),undefined);
});
test('missing Chrome AutoFill cannot create an approval',async()=>{
  const s=scenario();s.enroll();s.observation.ready=false;assert.equal(await s.request(),undefined);
});
