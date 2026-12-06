import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { createRequire } from 'node:module';
import { EventEmitter, once } from 'node:events';
import { PassThrough } from 'node:stream';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { DatabaseSync } from 'node:sqlite';

import { Accounts } from '../identity.mjs';
import { accountServer } from '../server.mjs';
import { WorkspaceChats, matchesImageMagicBytes } from '../chats.mjs';
import { WorkspaceAgents } from '../agents.mjs';
import {
  MAX_CHAT_IMAGE_BYTES,
  computeScaledDimensions,
  isSameOriginChatImageUrl,
  isSupportedChatImageFile,
  normalizeChatImageFile,
  renderSafeReplyImageMarkup,
} from '../web/chat-images.js';

const require = createRequire(import.meta.url);
const geminiWorker = require('../gemini-chat.cjs');
const codexWorker = require('../codex-chat.cjs');
const claudeWorker = require('../claude-chat.cjs');

// Minimal valid magic-byte raster payloads for tests
const VALID_PNG_BUF = Buffer.from(
  '89504e470d0a1a0a0000000d4948445200000001000000010802000000907753de0000000c49444154789c63f8cfc000000301010018dd8db00000000049454e44ae426082',
  'hex',
);
const VALID_JPEG_BUF = Buffer.from('ffd8ffe000104a46494600010100000100010000ffd9', 'hex');
const VALID_WEBP_BUF = Buffer.concat([Buffer.from('RIFF'), Buffer.alloc(4), Buffer.from('WEBP'), Buffer.from('VP8 ')]);
const VALID_GIF_BUF = Buffer.from('GIF89a\x01\x00\x01\x00\x00\x00\x00;', 'binary');

const OWNER_A = 'kolmogor-ws-u-' + 'a'.repeat(40);
const OWNER_B = 'kolmogor-ws-u-' + 'b'.repeat(40);

test('chat-images client normalization scales proportionally and compresses within 1 MB', async () => {
  assert.deepEqual(computeScaledDimensions(4032, 3024, 1536), { width: 1536, height: 1152 });
  assert.deepEqual(computeScaledDimensions(800, 600, 1536), { width: 800, height: 600 });
  assert.equal(isSupportedChatImageFile({ name: 'IMG_1024.HEIC', type: '' }), true);
  assert.equal(isSupportedChatImageFile({ name: 'shot.png', type: 'image/png' }), true);
  assert.equal(isSupportedChatImageFile({ name: 'evil.svg', type: 'image/svg+xml' }), false);
  assert.equal(isSupportedChatImageFile({ name: 'notes.txt', type: 'text/plain' }), false);

  const smallPngUrl = 'data:image/png;base64,' + VALID_PNG_BUF.toString('base64');
  const hugePngUrl = 'data:image/png;base64,' + 'A'.repeat(Math.ceil((MAX_CHAT_IMAGE_BYTES * 4) / 3) + 128);
  const compactJpegUrl = 'data:image/jpeg;base64,' + VALID_JPEG_BUF.toString('base64');

  const pngOut = await normalizeChatImageFile(
    { name: 'screen.png', type: 'image/png', size: 1000 },
    {
      decode: async () => ({ source: {}, width: 1200, height: 900, close() {} }),
      encodeCanvas: (_src, w, h, mime) => {
        assert.equal(w, 1200);
        assert.equal(h, 900);
        assert.equal(mime, 'image/png');
        return smallPngUrl;
      },
    },
  );
  assert.equal(pngOut.mimeType, 'image/png');
  assert.equal(pngOut.filename, 'screen.png');
  assert.equal(pngOut.width, 1200);
  assert.equal(pngOut.height, 900);

  const attempts = [];
  const jpegOut = await normalizeChatImageFile(
    { name: 'IMG_0001.HEIC', type: 'image/heic', size: 5_000_000 },
    {
      decode: async () => ({ source: {}, width: 4032, height: 3024, close() {} }),
      encodeCanvas: (_src, w, h, mime, quality) => {
        attempts.push({ w, h, mime, quality });
        return quality <= 0.74 ? compactJpegUrl : hugePngUrl;
      },
    },
  );
  assert.equal(jpegOut.mimeType, 'image/jpeg');
  assert.equal(jpegOut.filename, 'IMG_0001.jpg');
  assert.equal(jpegOut.width, 1536);
  assert.equal(jpegOut.height, 1152);
  assert.ok(attempts.length >= 2);

  await assert.rejects(() => normalizeChatImageFile({ name: 'doc.pdf', type: 'application/pdf', size: 1024 }));
  await assert.rejects(() => normalizeChatImageFile({ name: 'giant.jpg', type: 'image/jpeg', size: 30 * 1024 * 1024 }));
});

test('backend image upload validates magic bytes, enforces owner isolation, and forwards images to broker', async () => {
  assert.equal(matchesImageMagicBytes('image/png', VALID_PNG_BUF), true);
  assert.equal(matchesImageMagicBytes('image/jpeg', VALID_JPEG_BUF), true);
  assert.equal(matchesImageMagicBytes('image/webp', VALID_WEBP_BUF), true);
  assert.equal(matchesImageMagicBytes('image/gif', VALID_GIF_BUF), true);
  assert.equal(matchesImageMagicBytes('image/jpeg', VALID_PNG_BUF), false);
  assert.equal(matchesImageMagicBytes('image/png', Buffer.from('<svg></svg>')), false);

  const dir = mkdtempSync(join(tmpdir(), 'kolmogor-chat-img-'));
  const db = new DatabaseSync(join(dir, 'accounts.sqlite'));
  const brokerCalls = [];
  const chats = new WorkspaceChats(
    db,
    async (ns, turn) => {
      brokerCalls.push({ ns, turn });
      return {
        status: 'completed',
        thread: randomUUID(),
        model: turn.model || 'gemini/gemini-4-neon-xhigh',
        reply: `Saw ${turn.images?.length || 0} image(s)`,
      };
    },
    async () => ({ ok: true, output: 'ok' }),
  );
  const agents = new WorkspaceAgents(db, chats);
  chats.setHooks(agents.chatHooks());

  try {
    // Reject mismatched magic bytes & unsupported MIME
    assert.throws(
      () => chats.uploadImage(OWNER_A, { mimeType: 'image/jpeg', dataBase64: VALID_PNG_BUF.toString('base64') }),
      /do not match/,
    );
    assert.throws(
      () => chats.uploadImage(OWNER_A, { mimeType: 'image/svg+xml', dataBase64: Buffer.from('<svg/>').toString('base64') }),
      /Unsupported image type/,
    );

    // Upload valid PNG and JPEG for Owner A
    const img1 = chats.uploadImage(OWNER_A, {
      mimeType: 'image/png',
      dataBase64: VALID_PNG_BUF.toString('base64'),
      filename: '../../screenshot.png',
      width: 1,
      height: 1,
    });
    const img2 = chats.uploadImage(OWNER_A, {
      mimeType: 'image/jpeg',
      dataBase64: VALID_JPEG_BUF.toString('base64'),
      filename: 'camera.jpg',
      width: 1,
      height: 1,
    });
    assert.equal(img1.filename, 'screenshot.png');
    assert.equal(img1.url, '/api/chats/images/' + img1.id);

    // Owner A can read raw bytes; Owner B gets 404
    const fetched = chats.readImage(OWNER_A, img1.id);
    assert.deepEqual(fetched.data, VALID_PNG_BUF);
    assert.throws(() => chats.readImage(OWNER_B, img1.id), /Image not found/);

    // Owner B cannot attach Owner A's image
    assert.throws(
      () => chats.send(OWNER_B, null, randomUUID(), 'steal', 'gemini/gemini-4-neon-xhigh', undefined, undefined, undefined, false, { imageIds: [img1.id] }),
      /Attached image not found/,
    );

    // Create agent and send image-only turn (empty prompt text!)
    const { agent } = agents.create(OWNER_A, { name: 'Vision Agent' }, 'client-1');
    const reqId = randomUUID();
    const sent = agents.sendMessage(
      OWNER_A,
      agent.id,
      {
        request: reqId,
        prompt: '',
        imageIds: [img1.id, img2.id],
        model: 'gemini/gemini-4-neon-xhigh',
        source: 'phone',
      },
      'owner@example.com',
      'client-1',
    );
    assert.equal(sent.request, reqId);

    // Idempotent retry with same request + same imageIds succeeds
    const retryRes = agents.sendMessage(
      OWNER_A,
      agent.id,
      {
        request: reqId,
        prompt: '',
        imageIds: [img1.id, img2.id],
        model: 'gemini/gemini-4-neon-xhigh',
        source: 'phone',
      },
      'owner@example.com',
      'client-1',
    );
    assert.equal(retryRes.id, sent.id);

    // Wait for async finish() to settle
    await new Promise((r) => setTimeout(r, 80));

    assert.equal(brokerCalls.length, 1);
    assert.equal(brokerCalls[0].turn.prompt, 'See the 2 attached images.');
    assert.equal(brokerCalls[0].turn.images.length, 2);
    assert.equal(brokerCalls[0].turn.images[0].mimeType, 'image/png');
    assert.equal(brokerCalls[0].turn.images[0].data, VALID_PNG_BUF.toString('base64'));
    assert.equal(brokerCalls[0].turn.images[1].mimeType, 'image/jpeg');

    // Reading conversation returns image metadata (no raw data)
    const conv = agents.readConversation(OWNER_A, agent.id, sent.id);
    assert.equal(conv.chat.turns.length, 1);
    assert.equal(conv.chat.turns[0].prompt, '');
    assert.equal(conv.chat.turns[0].reply, 'Saw 2 image(s)');
    assert.equal(conv.chat.turns[0].images.length, 2);
    assert.equal(conv.chat.turns[0].images[0].url, '/api/chats/images/' + img1.id);
    assert.equal(conv.chat.turns[0].images[0].data, undefined);

    // Reusing an already-attached image on a new message is rejected
    assert.throws(
      () => agents.sendMessage(OWNER_A, agent.id, { request: randomUUID(), prompt: 'again', imageIds: [img1.id], model: 'gemini/gemini-4-neon-xhigh' }),
      /already attached/,
    );

    // Switching providers transfers image reference in history context
    const req2 = randomUUID();
    agents.sendMessage(OWNER_A, agent.id, { request: req2, prompt: 'follow up', model: 'gpt-5.4' });
    await new Promise((r) => setTimeout(r, 80));
    assert.equal(brokerCalls.length, 2);
    assert.match(brokerCalls[1].turn.context, /\[Attached images: screenshot\.png, camera\.jpg\]/);
  } finally {
    db.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('all 3 provider workers forward multiple user images in their native wire formats', async () => {
  const sampleImages = [
    { id: randomUUID(), mimeType: 'image/png', filename: 'a.png', data: VALID_PNG_BUF.toString('base64') },
    { id: randomUUID(), mimeType: 'image/jpeg', filename: 'b.jpg', data: VALID_JPEG_BUF.toString('base64') },
  ];

  // 1. Gemini ACP
  let geminiBlocks = null;
  {
    const sessionId = '11111111-1111-4111-8111-111111111111';
    const res = await geminiWorker.reply(
      { thread: null, prompt: 'Describe these', images: sampleImages, model: 'gemini-4-neon-xhigh' },
      () => {},
      () => {
        const proc = new EventEmitter();
        proc.pid = 0;
        proc.exitCode = null;
        proc.signalCode = null;
        proc.stdin = new PassThrough();
        proc.stdout = new PassThrough();
        let buf = '';
        proc.stdin.on('data', (chunk) => {
          buf += chunk.toString();
          let nl;
          while ((nl = buf.indexOf('\n')) >= 0) {
            const msg = JSON.parse(buf.slice(0, nl));
            buf = buf.slice(nl + 1);
            if (msg.id === 1) proc.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: 1, result: { protocolVersion: 1 } }) + '\n');
            else if (msg.id === 2) proc.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: 2, result: { sessionId, models: { availableModels: [{ modelId: 'gemini-4-neon-xhigh' }] } } }) + '\n');
            else if (msg.id === 3) proc.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: 3, result: {} }) + '\n');
            else if (msg.id === 4) proc.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: 4, result: { sessionId, models: { currentModelId: 'gemini-4-neon-xhigh' }, configOptions: [] } }) + '\n');
            else if (msg.id === 5) {
              geminiBlocks = msg.params.prompt;
              proc.stdout.write(JSON.stringify({ jsonrpc: '2.0', method: 'session/update', params: { sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'Two images!' } } } }) + '\n');
              proc.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: 5, result: { stopReason: 'end_turn' } }) + '\n');
            }
          }
        });
        proc.stdin.on('end', () => { proc.stdout.end(); proc.exitCode = 0; proc.emit('close', 0); });
        return proc;
      },
    );
    assert.equal(res.status, 'completed');
    assert.equal(geminiBlocks.length, 3);
    assert.deepEqual(geminiBlocks[1], { type: 'image', mimeType: 'image/png', data: sampleImages[0].data });
    assert.deepEqual(geminiBlocks[2], { type: 'image', mimeType: 'image/jpeg', data: sampleImages[1].data });
  }

  // 2. Codex app-server
  let codexInput = null;
  {
    const threadId = '22222222-2222-4222-8222-222222222222';
    const res = await codexWorker.reply(
      { thread: null, prompt: 'Describe these', images: sampleImages, model: 'gpt-5.4' },
      () => {
        const proc = new EventEmitter();
        proc.pid = 0;
        proc.exitCode = null;
        proc.signalCode = null;
        proc.stdin = new PassThrough();
        proc.stdout = new PassThrough();
        let buf = '';
        proc.stdin.on('data', (chunk) => {
          buf += chunk.toString();
          let nl;
          while ((nl = buf.indexOf('\n')) >= 0) {
            const msg = JSON.parse(buf.slice(0, nl));
            buf = buf.slice(nl + 1);
            if (msg.id === 1) proc.stdout.write(JSON.stringify({ id: 1, result: {} }) + '\n');
            else if (msg.id === 6) proc.stdout.write(JSON.stringify({ id: 6, result: { account: { email: 'a@example.com' } } }) + '\n');
            else if (msg.id === 4) proc.stdout.write(JSON.stringify({ id: 4, result: { data: [{ model: 'gpt-5.4', displayName: 'GPT-5.4' }] } }) + '\n');
            else if (msg.id === 2) proc.stdout.write(JSON.stringify({ id: 2, result: { thread: { id: threadId }, model: 'gpt-5.4' } }) + '\n');
            else if (msg.id === 3) {
              codexInput = msg.params.input;
              proc.stdout.write(JSON.stringify({ id: 3, result: { turn: { id: 't1' } } }) + '\n');
              proc.stdout.write(JSON.stringify({ method: 'item/completed', params: { threadId, turnId: 't1', item: { id: 'm1', type: 'agentMessage', phase: 'final_answer', text: 'Codex saw both!' } } }) + '\n');
              proc.stdout.write(JSON.stringify({ method: 'turn/completed', params: { threadId, turn: { id: 't1', status: 'completed' } } }) + '\n');
            }
          }
        });
        proc.stdin.on('end', () => { proc.stdout.end(); proc.exitCode = 0; proc.emit('close', 0); });
        return proc;
      },
      () => {},
    );
    assert.equal(res.status, 'completed');
    assert.equal(codexInput.length, 3);
    assert.deepEqual(codexInput[1], { type: 'image', url: 'data:image/png;base64,' + sampleImages[0].data });
    assert.deepEqual(codexInput[2], { type: 'image', url: 'data:image/jpeg;base64,' + sampleImages[1].data });
  }

  // 3. Claude stream-json
  let claudeContent = null;
  {
    const sessionId = '33333333-3333-4333-8333-333333333333';
    const res = await claudeWorker.reply(
      { thread: sessionId, prompt: 'Describe these', images: sampleImages, model: 'claude-sonnet-4-5' },
      () => {
        const proc = new EventEmitter();
        proc.pid = 0;
        proc.exitCode = null;
        proc.signalCode = null;
        proc.stdin = new PassThrough();
        proc.stdout = new PassThrough();
        let buf = '';
        proc.stdin.on('data', (chunk) => {
          buf += chunk.toString();
          let nl;
          while ((nl = buf.indexOf('\n')) >= 0) {
            const msg = JSON.parse(buf.slice(0, nl));
            buf = buf.slice(nl + 1);
            if (msg.type === 'control_request') {
              proc.stdout.write(JSON.stringify({
                type: 'control_response',
                response: {
                  request_id: msg.request_id,
                  response: { account: { email: 'a@example.com' }, models: [{ resolvedModel: 'claude-sonnet-4-5', value: 'default' }] },
                },
              }) + '\n');
            } else if (msg.type === 'user') {
              claudeContent = msg.message.content;
              proc.stdout.write(JSON.stringify({
                type: 'assistant',
                session_id: sessionId,
                message: { model: 'claude-sonnet-4-5', content: [{ type: 'text', text: 'Claude saw both!' }] },
              }) + '\n');
              proc.stdout.write(JSON.stringify({
                type: 'result',
                session_id: sessionId,
                subtype: 'success',
                is_error: false,
                result: 'Claude saw both!',
              }) + '\n');
              proc.stdout.end();
              proc.exitCode = 0;
              proc.emit('close', 0);
            }
          }
        });
        return proc;
      },
      () => {},
    );
    assert.equal(res.status, 'completed');
    assert.equal(claudeContent.length, 3);
    assert.deepEqual(claudeContent[1], { type: 'image', source: { type: 'base64', media_type: 'image/png', data: sampleImages[0].data } });
    assert.deepEqual(claudeContent[2], { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: sampleImages[1].data } });
  }
});

test('HTTP /api/chats/images enforces auth, origin, owner isolation, headers, and serves composer upload controls', async (t) => {
  const origin = 'https://accounts.example.invalid';
  const host = new URL(origin).host;
  const accounts = new Accounts(':memory:');
  const brokerTurns = [];
  const server = accountServer({
    origin,
    accounts,
    google: {
      url: () => 'https://accounts.google.com/o/oauth2/auth',
      verify: async () => ({ sub: 'u1', email: 'u1@example.com', email_verified: true }),
    },
    broker: {
      call: async () => ({ ready: true, providers: {}, models: [] }),
      chat: async (ns, turn) => {
        brokerTurns.push({ ns, turn });
        return { status: 'completed', thread: randomUUID(), model: turn.model || 'gemini/gemini-4-neon-xhigh', reply: 'Got image!' };
      },
      tool: async () => ({ ok: true, output: 'ok' }),
      display: async () => { throw Error('unused'); },
    },
    admit: () => true,
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => { server.close(); accounts.db.close(); });
  const { port } = server.address();

  const cookieFor = (sub, email) => {
    const tx = accounts.begin('', null);
    const { session } = accounts.identify({ sub, email, email_verified: true, nonce: tx.nonce }, tx);
    return '__Host-kg_session=' + session;
  };
  const aliceCookie = cookieFor('alice', 'alice@example.com');
  const bobCookie = cookieFor('bob', 'bob@example.com');

  const req = (method, path, { cookie, jsonBody, headers = {} } = {}) =>
    new Promise((resolve, reject) => {
      const payload = jsonBody !== undefined ? Buffer.from(JSON.stringify(jsonBody)) : null;
      const r = http.request(
        {
          hostname: '127.0.0.1',
          port,
          path,
          method,
          headers: {
            Host: host,
            ...(method !== 'GET' ? { Origin: origin } : {}),
            ...(cookie ? { Cookie: cookie } : {}),
            ...(payload ? { 'Content-Type': 'application/json', 'Content-Length': payload.length } : {}),
            ...headers,
          },
        },
        (res) => {
          const chunks = [];
          res.on('data', (c) => chunks.push(c));
          res.on('end', () => {
            const buf = Buffer.concat(chunks);
            let json = null;
            try { json = JSON.parse(buf.toString('utf8')); } catch {}
            resolve({ status: res.statusCode, headers: res.headers, buf, json });
          });
        },
      );
      r.on('error', reject);
      if (payload) r.write(payload);
      r.end();
    });

  // 1. Mobile & Web HTML include image upload controls + lightbox
  const htmlRes = await req('GET', '/', { cookie: aliceCookie, headers: { 'User-Agent': 'KolmogorPhoneUI/1' } });
  assert.equal(htmlRes.status, 200);
  const htmlText = htmlRes.buf.toString('utf8');
  assert.match(htmlText, /id="chat-attach"/);
  assert.match(htmlText, /id="chat-image-input"[^>]*accept="image\/\*"[^>]*multiple/);
  assert.match(htmlText, /id="chat-attachments"/);
  assert.match(htmlText, /id="image-lightbox"/);

  // 2. Upload image as Alice
  const up = await req('POST', '/api/chats/images', {
    cookie: aliceCookie,
    jsonBody: { mimeType: 'image/png', dataBase64: VALID_PNG_BUF.toString('base64'), filename: 'ui-bug.png', width: 1, height: 1 },
  });
  assert.equal(up.status, 201);
  assert.equal(up.json.filename, 'ui-bug.png');
  assert.equal(up.json.url, '/api/chats/images/' + up.json.id);

  // 3. Alice can fetch raw bytes with strict security headers
  const got = await req('GET', up.json.url, { cookie: aliceCookie });
  assert.equal(got.status, 200);
  assert.equal(got.headers['content-type'], 'image/png');
  assert.equal(got.headers['x-content-type-options'], 'nosniff');
  assert.equal(got.headers['content-security-policy'], "default-src 'none'");
  assert.match(got.headers['cache-control'], /private/);
  assert.deepEqual(got.buf, VALID_PNG_BUF);

  // 4. Bob gets 404 on Alice's image; unauthenticated gets 401
  assert.equal((await req('GET', up.json.url, { cookie: bobCookie })).status, 404);
  assert.equal((await req('GET', up.json.url)).status, 401);

  // 5. Alice sends an agent message with only the uploaded image (empty prompt)
  const created = await req('POST', '/api/agents', { cookie: aliceCookie, jsonBody: { name: 'Mobile Vision' } });
  assert.equal(created.status, 201);
  const agentId = created.json.agent.id;
  const sent = await req('POST', `/api/agents/${agentId}/messages`, {
    cookie: aliceCookie,
    jsonBody: { request: randomUUID(), prompt: '', imageIds: [up.json.id], model: 'gemini/gemini-4-neon-xhigh', source: 'phone' },
  });
  assert.equal(sent.status, 202);
  await new Promise((r) => setTimeout(r, 80));
  assert.equal(brokerTurns.length, 1);
  assert.equal(brokerTurns[0].turn.images.length, 1);
  assert.equal(brokerTurns[0].turn.images[0].id, up.json.id);

  // 6. Mirrored Mac turns attach uploaded imageIds cleanly (including image-only prompts)
  const macUp = await req('POST', '/api/chats/images', {
    cookie: aliceCookie,
    jsonBody: { mimeType: 'image/png', dataBase64: VALID_PNG_BUF.toString('base64'), filename: 'desktop-shot.png', width: 1, height: 1 },
  });
  assert.equal(macUp.status, 201);
  const mirrorReq = randomUUID();
  const chatId = created.json.agent.activeChatId;
  const mirrored = await req('POST', `/api/agents/${agentId}/chats/${chatId}/turns/mirror`, {
    cookie: aliceCookie,
    jsonBody: {
      request: mirrorReq,
      prompt: '',
      imageIds: [macUp.json.id],
      state: 'completed',
      reply: `Here is the screenshot:\n\n![Desktop shot](${macUp.json.url})`,
      source: 'mac',
      clientId: 'mac-test-client',
    },
  });
  assert.equal(mirrored.status, 200);
  const conv = await req('GET', `/api/agents/${agentId}/chats/${chatId}`, { cookie: aliceCookie });
  assert.equal(conv.status, 200);
  const mirroredTurn = conv.json.chat.turns.find((t) => t.request === mirrorReq);
  assert.ok(mirroredTurn);
  assert.equal(mirroredTurn.images.length, 1);
  assert.equal(mirroredTurn.images[0].id, macUp.json.id);
  assert.equal(mirroredTurn.images[0].url, macUp.json.url);
});

test('reply-markdown renders same-origin /api/chats/images/<uuid> inline while blocking external image URLs', async () => {
  const safeId = '12345678-1234-4123-8123-123456789abc';
  const safeUrl = `/api/chats/images/${safeId}`;
  assert.equal(isSameOriginChatImageUrl(safeUrl), true);
  assert.equal(isSameOriginChatImageUrl('https://evil.example/pixel.png'), false);
  assert.equal(isSameOriginChatImageUrl('/api/chats/images/../secret'), false);

  const safeHtml = renderSafeReplyImageMarkup(safeUrl, 'Chart preview');
  assert.match(safeHtml, new RegExp(`<button[^>]*class="reply-image-btn"[^>]*data-image-url="${safeUrl}"`));
  assert.match(safeHtml, new RegExp(`<img class="reply-image-preview" src="${safeUrl}" alt="Chart preview"`));
  const blockedHtml = renderSafeReplyImageMarkup('https://evil.example/pixel.png', 'Tracker');
  assert.equal(blockedHtml, 'Tracker');

  // When markdown-it devDependency is installed (local dev / asset build), also verify full MarkdownIt pipeline.
  let mod = null;
  try {
    mod = await import('../web/reply-markdown.js');
  } catch (err) {
    if (err?.code !== 'ERR_MODULE_NOT_FOUND') throw err;
  }
  if (mod) {
    const fakeEl = { innerHTML: '', className: '', textContent: '' };
    mod.renderReply(
      fakeEl,
      `Preview:\n\n![Chart preview](${safeUrl})\n\n![Tracker](https://evil.example/pixel.png)`,
    );
    assert.equal(fakeEl.className, 'reply-markdown');
    assert.match(fakeEl.innerHTML, new RegExp(`<button[^>]*class="reply-image-btn"[^>]*data-image-url="${safeUrl}"`));
    assert.match(fakeEl.innerHTML, new RegExp(`<img class="reply-image-preview" src="${safeUrl}" alt="Chart preview"`));
    assert.doesNotMatch(fakeEl.innerHTML, /evil\.example/);
    assert.match(fakeEl.innerHTML, /Tracker/);
  }
});
