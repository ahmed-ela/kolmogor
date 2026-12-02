import test from 'node:test';
import assert from 'node:assert/strict';
import {validContactsAction, contactsResult} from '../apple-contacts.mjs';

test('Contacts accepts only bounded read requests and coherent pages', () => {
  const list = {tool:'contacts_list',offset:12};
  const get = {tool:'contacts_get',id:'id-13',name:'Name'};
  for (const action of [list,get,{tool:'contacts_list'}]) assert.ok(validContactsAction(action));
  for (const action of [{...list,text:'send'}, {...get,name:''}, {...list,offset:-1},
                        {...list,query:'bad\nname'}, {tool:'contacts_delete',id:'id'}]) {
    assert.equal(validContactsAction(action),false);
  }
  const read = (items,nextOffset) => contactsResult({status:'contacts_page',page:{items,nextOffset}},list);
  const row = {id:'id-13',name:'Name'};
  assert.deepEqual(JSON.parse(read([row],13).output),{items:[row],nextOffset:13});
  assert.deepEqual(JSON.parse(read([]).output),{items:[],nextOffset:null});
  assert.equal(read([],12),null);
  assert.equal(read([row],12),null);
  assert.equal(read(Array(13).fill(row)),null);
  assert.equal(read([{...row,notes:'private'}]),null);
  assert.equal(contactsResult({status:'contacts_page',page:{items:[row]}},get),null);
  for (const status of ['contacts_failed','contacts_permission','contacts_stale']) {
    const result = contactsResult({status,page:{items:[{secret:'private'}]}},get);
    assert.equal(result.ok,false);
    assert.doesNotMatch(result.output,/private/);
  }
});
