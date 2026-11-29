// Contacts results are kept within the model's single-receipt budget.
export const isContactsTool = tool => tool === 'contacts_list' || tool === 'contacts_get';
const plain = (text, max) => typeof text === 'string' && !!text.trim() &&
  Buffer.byteLength(text) <= max && !/[\p{Cc}\u202a-\u202e\u2066-\u2069]/u.test(text);

export function validContactsAction(action) {
  const list = action.tool === 'contacts_list';
  const fields = list ? ['tool','query','offset'] : ['tool','id','name','offset'];
  if (!isContactsTool(action.tool) || !Object.keys(action).every(k=>fields.includes(k))) return false;
  if ('offset' in action && !(Number.isSafeInteger(action.offset) && action.offset >= 0 && action.offset <= 2147483647)) return false;
  return list ? (!('query' in action) || action.query === '' || plain(action.query,256))
    : plain(action.id,256) && plain(action.name,256);
}

const errors = new Map([
  ['contacts_permission', 'Allow Contacts access for Kolmogor Messages in the paired Mac’s Privacy & Security settings, then retry the lookup.'],
  ['contacts_stale', 'The selected contact changed or is unavailable. Search for the name again.'],
  ['contacts_failed', 'The paired Mac could not read Apple Contacts.'],
]);

export function contactsResult(receipt, action) {
  if (errors.has(receipt.status)) return {ok:false, output:errors.get(receipt.status)};
  const data = receipt.page;
  if (receipt.status !== 'contacts_page' || !data || !Array.isArray(data.items) || data.items.length > 12 ||
      Object.keys(data).some(k=>!['items','nextOffset'].includes(k))) return null;
  const next = data.nextOffset;
  if (next != null && (!data.items.length || next !== (action.offset ?? 0) + data.items.length)) return null;
  for (const row of data.items) {
    if (!row || typeof row !== 'object') return null;
    if (action.tool === 'contacts_list') {
      if (Object.keys(row).length !== 2 || !plain(row.id,256) || !plain(row.name,256)) return null;
    } else if (Object.keys(row).length !== 3 || !['phone','email'].includes(row.kind) ||
               !plain(row.value,512) || !plain(row.label,128)) return null;
  }
  const output = JSON.stringify({items:data.items,nextOffset:next ?? null});
  return Buffer.byteLength(output) <= 6900 ? {ok:true,output} : null;
}
