import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { Store, Service, publicHandler, adminHandler, signingText } from './server.mjs';

const listen = (h) => new Promise((r) => { const s = http.createServer(h).listen(0, '127.0.0.1', () => r(s)); });

async function rig() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dlcp-'));
  const svc = new Service(new Store(path.join(dir, 'state.json')));
  const pub = await listen(publicHandler(svc)), adm = await listen(adminHandler(svc));
  const P = `http://127.0.0.1:${pub.address().port}`, A = `http://127.0.0.1:${adm.address().port}`;
  const admin = async (method, p, body) => (await fetch(A + p, { method, body: body && JSON.stringify(body) })).json();
  const { privateKey, publicKey } = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const jwk = publicKey.export({ format: 'jwk' });
  const x963 = Buffer.concat([Buffer.from([4]), Buffer.from(jwk.x, 'base64url'), Buffer.from(jwk.y, 'base64url')]).toString('base64');
  const sign = (text) => crypto.sign('sha256', Buffer.from(text), { key: privateKey, dsaEncoding: 'ieee-p1363' }).toString('base64');
  const device = { id: null };
  const call = async (path_, body, over = {}) => {
    const raw = JSON.stringify(body), time = over.time ?? Math.floor(Date.now() / 1000), nonce = over.nonce ?? crypto.randomBytes(8).toString('hex');
    const r = await fetch(P + path_, { method: 'POST', body: raw, headers: { 'x-dl-device': device.id, 'x-dl-time': String(time), 'x-dl-nonce': nonce,
      'x-dl-sig': over.sig ?? sign(signingText('POST', path_, time, nonce, Buffer.from(raw))) } });
    return { status: r.status, body: await r.json() };
  };
  const agent = async (method, p, token, body) => { const r = await fetch(P + p, { method, body: body && JSON.stringify(body), headers: { authorization: `Bearer ${token}` } }); return { status: r.status, body: await r.json() }; };
  const enroll = async (name = 'iphone') => {
    const { code } = await admin('POST', '/admin/enroll-code', { name });
    const r = await fetch(P + '/v1/enroll', { method: 'POST', body: JSON.stringify({ code, pubkey: x963, sig: sign(`DL1-enroll\n${code}\n${x963}`) }) });
    const j = await r.json(); device.id = j.device; return { status: r.status, j, code };
  };
  return { svc, P, admin, call, agent, enroll, sign, x963, close: () => { pub.closeAllConnections(); adm.closeAllConnections(); pub.close(); adm.close(); } };
}

test('enroll, sync, command, ack, with a signed device and a leased agent', async () => {
  const t = await rig();
  const e = await t.enroll();
  assert.equal(e.status, 200);
  assert.equal((await t.admin('GET', '/admin/devices')).devices[0].name, 'iphone');

  const lease = await t.admin('POST', '/admin/lease', { label: 'mac-dragonctl', scope: 'switch', hours: 1 });
  // the phone pushes status; nothing pending
  let s = await t.call('/v1/sync', { status: { state: 'up', mode: 'split' }, wg_public_key: 'abc' });
  assert.equal(s.status, 200); assert.deepEqual(s.body.commands, []);
  // the agent sees it
  const v = await t.agent('GET', '/v1/devices/iphone', lease.token);
  assert.equal(v.body.status.state, 'up'); assert.equal(v.body.wg_public_key, 'abc');
  // a long-polling phone is woken by a command, and the agent's call returns when the phone acks
  const poll = t.call('/v1/sync', { wait: 20 });
  await new Promise((r) => setTimeout(r, 100));
  const cmd = t.agent('POST', '/v1/devices/iphone/commands', lease.token, { op: 'mode', args: { mode: 'full' }, wait: 10 });
  const got = await poll;
  assert.equal(got.body.commands.length, 1); assert.equal(got.body.commands[0].op, 'mode'); assert.equal(got.body.commands[0].by, 'mac-dragonctl');
  assert.equal((await t.call('/v1/ack', { id: got.body.commands[0].id, ok: true, result: { mode: 'full' }, status: { state: 'up', mode: 'full' } })).status, 200);
  const done = await cmd;
  assert.equal(done.body.state, 'done'); assert.equal(done.body.device_status.mode, 'full');
  assert.equal((await t.call('/v1/sync', {})).body.commands.length, 0);
  t.close();
});

test('device signatures: replay, tampering, skew and unknown keys are refused', async () => {
  const t = await rig(); await t.enroll();
  const nonce = 'aa'.repeat(8);
  assert.equal((await t.call('/v1/sync', {}, { nonce })).status, 200);
  assert.equal((await t.call('/v1/sync', {}, { nonce })).body.error, 'replay');
  assert.equal((await t.call('/v1/sync', {}, { sig: 'AAAA' })).status, 401);
  assert.equal((await t.call('/v1/sync', {}, { time: 1000 })).body.error, 'clock skew');
  // a signature for another path does not carry over
  const time = Math.floor(Date.now() / 1000), n2 = 'bb'.repeat(8);
  const r = await fetch(t.P + '/v1/ack', { method: 'POST', body: '{}', headers: { 'x-dl-device': t.svc && Object.keys(t.svc.db.s.devices)[0], 'x-dl-time': String(time), 'x-dl-nonce': n2,
    'x-dl-sig': t.sign(signingText('POST', '/v1/sync', time, n2, Buffer.from('{}'))) } });
  assert.equal(r.status, 401);
  t.close();
});

test('enrollment codes are one-time, must prove key possession, and guessing is braked', async () => {
  const t = await rig();
  const e = await t.enroll();
  const again = await fetch(t.P + '/v1/enroll', { method: 'POST', body: JSON.stringify({ code: e.code, pubkey: t.x963, sig: t.sign(`DL1-enroll\n${e.code}\n${t.x963}`) }) });
  assert.equal(again.status, 403);
  const { code } = await t.admin('POST', '/admin/enroll-code', { name: 'other' });
  const bad = await fetch(t.P + '/v1/enroll', { method: 'POST', body: JSON.stringify({ code, pubkey: t.x963, sig: t.sign('something else') }) });
  assert.equal(bad.status, 403);
  for (let i = 0; i < 5; i++) await fetch(t.P + '/v1/enroll', { method: 'POST', body: JSON.stringify({ code: 'NOPE', pubkey: t.x963, sig: 'x' }) });
  const braked = await fetch(t.P + '/v1/enroll', { method: 'POST', body: JSON.stringify({ code, pubkey: t.x963, sig: t.sign(`DL1-enroll\n${code}\n${t.x963}`) }) });
  assert.equal(braked.status, 429);
  t.close();
});

test('leases: scope, expiry and bad commands', async () => {
  const t = await rig(); await t.enroll();
  const read = await t.admin('POST', '/admin/lease', { label: 'reader', scope: 'read', hours: 1 });
  const sw = await t.admin('POST', '/admin/lease', { label: 'switcher', scope: 'switch', hours: 1 });
  assert.equal((await t.agent('GET', '/v1/devices', read.token)).status, 200);
  assert.equal((await t.agent('POST', '/v1/devices/iphone/commands', read.token, { op: 'down' })).status, 403);
  assert.equal((await t.agent('POST', '/v1/devices/iphone/commands', sw.token, { op: 'rm -rf' })).status, 400);
  assert.equal((await t.agent('POST', '/v1/devices/iphone/commands', sw.token, { op: 'mode', args: { mode: 'weird' } })).status, 400);
  assert.equal((await t.agent('GET', '/v1/devices', 'dl_00')).status, 401);
  const old = await t.admin('POST', '/admin/lease', { label: 'old', scope: 'read', hours: 0.0001 });
  await new Promise((r) => setTimeout(r, 1500));
  assert.equal((await t.agent('GET', '/v1/devices', old.token)).body.error, 'lease expired');
  t.close();
});

test('a profile set by the admin reaches the phone once, by revision', async () => {
  const t = await rig(); await t.enroll();
  await t.admin('PUT', '/admin/profile/iphone', { exits: { home: { endpoint: 'x:1' } } });
  const a = await t.call('/v1/sync', { profile_rev: 0 });
  assert.equal(a.body.profile.exits.home.endpoint, 'x:1'); assert.equal(a.body.profile_rev, 1);
  const b = await t.call('/v1/sync', { profile_rev: 1 });
  assert.equal(b.body.profile, undefined);
  t.close();
});

test('telemetry is kept as history, and power and telemetry commands are checked', async () => {
  const t = await rig();
  await t.enroll();
  const lease = await t.admin('POST', '/admin/lease', { label: 'battery', scope: 'switch', hours: 1 });
  const tel = (polls) => ({ since: 1, battery: 0.8, polls, seconds: { 'cellular.parked': 60 * polls } });
  await t.call('/v1/sync', { status: { state: 'parked', network: 'cellular', power: 'saver', telemetry: tel(1) } });
  await t.call('/v1/sync', { status: { state: 'parked', network: 'cellular', power: 'saver', telemetry: tel(2) } });
  await t.call('/v1/sync', { status: { state: 'parked', network: 'cellular' } });   // telemetry off: no sample
  const h = await t.agent('GET', '/v1/devices/iphone/history?since=0', lease.token);
  assert.equal(h.status, 200);
  assert.deepEqual(h.body.history.map((x) => x.polls), [1, 2]);
  assert.equal(h.body.history[0].network, 'cellular'); assert.equal(h.body.history[0].power, 'saver');
  assert.equal((await t.agent('GET', '/v1/devices/iphone/history?since=9999999999', lease.token)).body.history.length, 0);
  // the device view stays small: no history in it
  assert.equal((await t.agent('GET', '/v1/devices/iphone', lease.token)).body.history, undefined);
  assert.equal((await t.agent('POST', '/v1/devices/iphone/commands', lease.token, { op: 'power', args: { power: 'turbo' } })).status, 400);
  assert.equal((await t.agent('POST', '/v1/devices/iphone/commands', lease.token, { op: 'telemetry', args: { on: 'yes' } })).status, 400);
  assert.equal((await t.agent('POST', '/v1/devices/iphone/commands', lease.token, { op: 'power', args: { power: 'baseline' } })).status, 200);
  t.close();
});

