#!/usr/bin/env node
// Dragon Leap control plane: a small always-on service that holds no traffic, only the owner's device list,
// each device's latest status, a per-device profile (exits, routes) and a queue of commands.
//
//  - Devices (a phone, later a Mac) are enrolled once with a one-time code and then sign every request with
//    their own key (ECDSA P-256; the iPhone's key lives in the Secure Enclave). They push status and pull
//    commands in one long-poll call.
//  - Agents hold leases: bearer tokens with a scope (read < propose < switch) and an expiry. Every command
//    records which lease sent it.
//  - Admin (mint a code or lease, set a profile) is a second listener on loopback only: reach it with the
//    `admin` subcommand on the machine that runs the service.
//
// No dependencies: Node 20+.  Usage:  node server.mjs serve | admin <verb> ...
import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';

const SKEW_S = 120;
const MAX_BODY = 256 * 1024;
const MAX_WAIT_S = 300;        // a phone holds one poll this long between check-ins (ios/Shared/Power.swift)
const HISTORY = 2000;         // telemetry samples kept per device
const SCOPES = ['read', 'propose', 'switch'];
const OPS = new Set(['up', 'down', 'mode', 'on_demand', 'exit', 'refresh_profile', 'power', 'telemetry']);
const SPKI_P256 = Buffer.from('3059301306072a8648ce3d020106082a8648ce3d030107034200', 'hex');

const sha256 = (b) => crypto.createHash('sha256').update(b).digest('hex');
const rand = (n = 16) => crypto.randomBytes(n).toString('hex');
const now = () => Math.floor(Date.now() / 1000);

// ---------------------------------------------------------------------------------------------- state

export class Store {
  constructor(file) {
    this.file = file;
    this.s = { devices: {}, codes: {}, leases: {}, commands: {}, audit: [] };
    try { this.s = { ...this.s, ...JSON.parse(fs.readFileSync(file, 'utf8')) }; } catch { /* first run */ }
  }
  save() {
    fs.mkdirSync(path.dirname(this.file), { recursive: true, mode: 0o700 });
    const tmp = `${this.file}.${process.pid}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(this.s), { mode: 0o600 });
    fs.renameSync(tmp, this.file);
  }
  audit(who, what, detail = {}) {
    this.s.audit.push({ t: now(), who, what, ...detail });
    if (this.s.audit.length > 500) this.s.audit.splice(0, this.s.audit.length - 500);
  }
}

// ----------------------------------------------------------------------------------------- signatures

/** The text a device signs: binds method, path, time, nonce and body. */
export function signingText(method, url, time, nonce, body) {
  return `DL1\n${method}\n${url}\n${time}\n${nonce}\n${sha256(body)}`;
}

export function publicKeyFromX963(b64) {
  const raw = Buffer.from(b64, 'base64');
  if (raw.length !== 65 || raw[0] !== 4) throw new Error('public key must be an uncompressed P-256 point');
  return crypto.createPublicKey({ key: Buffer.concat([SPKI_P256, raw]), format: 'der', type: 'spki' });
}

export function verify(pubB64, text, sigB64) {
  try {
    return crypto.verify('sha256', Buffer.from(text), { key: publicKeyFromX963(pubB64), dsaEncoding: 'ieee-p1363' }, Buffer.from(sigB64, 'base64'));
  } catch { return false; }
}

// ------------------------------------------------------------------------------------------- service

export class Service {
  constructor(store) {
    this.db = store;
    this.nonces = new Map();   // nonce -> expiry
    this.waiters = new Map();  // device id -> Set<fn>: long-polls to wake on a new command
    this.ackWaiters = new Map(); // command id -> Set<fn>
    this.failures = { n: 0, until: 0 }; // enrollment-code guessing brake
  }

  wake(deviceId) { for (const f of this.waiters.get(deviceId) ?? []) f(); }
  onAck(cmdId) { for (const f of this.ackWaiters.get(cmdId) ?? []) f(); }
  wait(map, key, ms) {
    return new Promise((resolve) => {
      const set = map.get(key) ?? new Set(); map.set(key, set);
      const done = () => { clearTimeout(t); set.delete(done); resolve(); };
      const t = setTimeout(done, ms);
      set.add(done);
    });
  }

  // ---- admin
  mintCode({ name, kind = 'phone', minutes = 15 }) {
    if (!/^[a-z][a-z0-9-]{0,31}$/.test(name ?? '')) throw httpError(400, 'name must be lowercase letters, digits, dashes');
    const code = `${rand(2)}-${rand(2)}-${rand(2)}`.toUpperCase();
    this.db.s.codes[sha256(code)] = { name, kind, expires: now() + minutes * 60 };
    this.db.audit('admin', 'enroll-code', { name });
    this.db.save();
    return { code, name, expires_in_s: minutes * 60 };
  }
  mintLease({ label, scope = 'read', hours = 24 }) {
    if (!SCOPES.includes(scope)) throw httpError(400, `scope is one of ${SCOPES.join(', ')}`);
    if (!/^[\w .@-]{1,64}$/.test(label ?? '')) throw httpError(400, 'label required');
    const token = `dl_${rand(24)}`;
    this.db.s.leases[sha256(token)] = { label, scope, created: now(), expires: now() + Math.round(hours * 3600) };
    this.db.audit('admin', 'lease', { label, scope, hours });
    this.db.save();
    return { token, label, scope, expires: this.db.s.leases[sha256(token)].expires };
  }
  setProfile(name, profile) {
    const d = this.byName(name);
    d.profile = profile;
    d.profile_rev = (d.profile_rev ?? 0) + 1;
    this.db.audit('admin', 'profile', { device: d.id, rev: d.profile_rev });
    this.db.save();
    this.wake(d.id);
    return { device: d.name, profile_rev: d.profile_rev };
  }
  revoke({ lease, device }) {
    if (device) { const d = this.byName(device); delete this.db.s.devices[d.id]; }
    if (lease) for (const [h, l] of Object.entries(this.db.s.leases)) if (l.label === lease) delete this.db.s.leases[h];
    this.db.audit('admin', 'revoke', { lease, device });
    this.db.save();
    return { ok: true };
  }

  byName(name) {
    const d = Object.values(this.db.s.devices).find((x) => x.name === name || x.id === name);
    if (!d) throw httpError(404, `no device named ${name}`);
    return d;
  }

  // ---- device side
  enroll(body) {
    if (now() < this.failures.until) throw httpError(429, 'too many wrong codes; wait');
    const rec = this.db.s.codes[sha256(String(body.code ?? '').toUpperCase())];
    if (!rec || rec.expires < now()) {
      if (++this.failures.n >= 5) { this.failures = { n: 0, until: now() + 300 }; }
      throw httpError(403, 'bad or expired code');
    }
    this.failures.n = 0;
    // proof of possession: the new key signs the code and its own public key
    if (!verify(body.pubkey, `DL1-enroll\n${body.code}\n${body.pubkey}`, body.sig)) throw httpError(403, 'key proof failed');
    delete this.db.s.codes[sha256(String(body.code).toUpperCase())];
    const old = Object.values(this.db.s.devices).find((d) => d.name === rec.name);
    if (old) delete this.db.s.devices[old.id];   // re-enrolling a name replaces the device (lost phone)
    const id = `d_${rand(6)}`;
    this.db.s.devices[id] = { id, name: rec.name, kind: rec.kind, pubkey: body.pubkey, created: now(), last_seen: now(),
      status: null, profile: old?.profile ?? null, profile_rev: old?.profile_rev ?? 0, label: body.label ?? null };
    this.db.audit(`device:${id}`, 'enroll', { name: rec.name });
    this.db.save();
    return { device: id, name: rec.name, profile_rev: this.db.s.devices[id].profile_rev };
  }

  authDevice(req, url, body) {
    const h = req.headers;
    const id = h['x-dl-device'], time = Number(h['x-dl-time']), nonce = h['x-dl-nonce'], sig = h['x-dl-sig'];
    const d = this.db.s.devices[id];
    if (!d || !nonce || !sig || !Number.isFinite(time)) throw httpError(401, 'unsigned');
    if (Math.abs(now() - time) > SKEW_S) throw httpError(401, 'clock skew');
    if (this.nonces.has(nonce)) throw httpError(401, 'replay');
    if (!verify(d.pubkey, signingText(req.method, url, time, nonce, body), sig)) throw httpError(401, 'bad signature');
    this.nonces.set(nonce, now() + SKEW_S * 2);
    for (const [n, exp] of this.nonces) if (exp < now()) this.nonces.delete(n);
    return d;
  }

  /** Keep the status, and its telemetry as a time series so battery work can compare windows. */
  record(d, status) {
    d.status = { ...status, received: now() };
    const t = status.telemetry;
    if (!t || typeof t !== 'object') return;
    d.history = d.history ?? [];
    d.history.push({ t: now(), state: status.state, network: status.network, power: status.power ?? null, ...t });
    if (d.history.length > HISTORY) d.history.splice(0, d.history.length - HISTORY);
  }

  async sync(d, body) {
    if (body.status) this.record(d, body.status);
    if (body.wg_public_key) d.wg_public_key = body.wg_public_key;
    d.last_seen = now();
    const pending = () => Object.values(this.db.s.commands).filter((c) => c.device === d.id && c.state === 'pending');
    const want = Math.min(Number(body.wait ?? 0), MAX_WAIT_S);
    const rev = () => d.profile_rev > Number(body.profile_rev ?? 0);
    if (!pending().length && !rev() && want > 0) await this.wait(this.waiters, d.id, want * 1000);
    d.last_seen = now();
    const out = { commands: pending().map(({ id, op, args, by }) => ({ id, op, args, by })), profile_rev: d.profile_rev, server_time: now() };
    if (rev()) out.profile = d.profile;
    this.db.save();
    return out;
  }

  ack(d, body) {
    const c = this.db.s.commands[body.id];
    if (!c || c.device !== d.id) throw httpError(404, 'no such command');
    c.state = 'done'; c.ok = !!body.ok; c.result = body.result ?? null; c.acked = now();
    if (body.status) this.record(d, body.status);
    this.db.audit(`device:${d.id}`, 'ack', { command: c.id, ok: c.ok });
    this.db.save();
    this.onAck(c.id);
    return { ok: true };
  }

  // ---- agent side
  authLease(req, need) {
    const m = /^Bearer (dl_[0-9a-f]+)$/.exec(req.headers.authorization ?? '');
    const l = m && this.db.s.leases[sha256(m[1])];
    if (!l) throw httpError(401, 'no lease');
    if (l.expires < now()) throw httpError(401, 'lease expired');
    if (SCOPES.indexOf(l.scope) < SCOPES.indexOf(need)) throw httpError(403, `lease ${l.label} has scope ${l.scope}; ${need} needed`);
    return l;
  }
  view(d) {
    const age = d.last_seen ? now() - d.last_seen : null;
    return { name: d.name, id: d.id, kind: d.kind, last_seen_s_ago: age, status: d.status, profile_rev: d.profile_rev, wg_public_key: d.wg_public_key ?? null };
  }
  async command(lease, name, body) {
    const d = this.byName(name);
    if (!OPS.has(body.op)) throw httpError(400, `op is one of ${[...OPS].join(', ')}`);
    const a = body.args ?? {};
    if (body.op === 'mode' && !['split', 'full'].includes(a.mode)) throw httpError(400, 'mode is split or full');
    if (body.op === 'on_demand' && !['cellular', 'wifi'].some((k) => typeof a[k] === 'boolean')) throw httpError(400, 'on_demand needs cellular and/or wifi booleans');
    if (body.op === 'power' && !['saver', 'baseline'].includes(a.power)) throw httpError(400, 'power is saver or baseline');
    if (body.op === 'telemetry' && typeof a.on !== 'boolean') throw httpError(400, 'telemetry needs on: true or false');
    const c = { id: `c_${rand(6)}`, device: d.id, op: body.op, args: a, by: lease.label, created: now(), state: 'pending' };
    this.db.s.commands[c.id] = c;
    // keep the queue short
    const all = Object.values(this.db.s.commands).sort((x, y) => y.created - x.created);
    for (const old of all.slice(200)) delete this.db.s.commands[old.id];
    this.db.audit(`lease:${lease.label}`, body.op, { device: d.id, args: a, command: c.id });
    this.db.save();
    this.wake(d.id);
    const wait = Math.min(Number(body.wait ?? 0), MAX_WAIT_S);
    if (wait > 0 && c.state === 'pending') await this.wait(this.ackWaiters, c.id, wait * 1000);
    return { ...c, device_status: d.status, last_seen_s_ago: now() - d.last_seen };
  }
}

function httpError(code, message) { const e = new Error(message); e.code = code; return e; }

// --------------------------------------------------------------------------------------------- HTTP

async function readBody(req) {
  const chunks = []; let n = 0;
  for await (const c of req) { n += c.length; if (n > MAX_BODY) throw httpError(413, 'body too large'); chunks.push(c); }
  return Buffer.concat(chunks);
}
const send = (res, code, obj) => { const b = JSON.stringify(obj); res.writeHead(code, { 'content-type': 'application/json', 'cache-control': 'no-store' }); res.end(b); };

export function publicHandler(svc, prefix = '/dl') {
  return async (req, res) => {
    try {
      let url = req.url;
      if (prefix && url.startsWith(prefix + '/')) url = url.slice(prefix.length);
      const p = url.split('?')[0];
      const raw = await readBody(req);
      const json = () => { try { return raw.length ? JSON.parse(raw) : {}; } catch { throw httpError(400, 'bad json'); } };
      const m = req.method;
      if (m === 'GET' && p === '/v1/health') return send(res, 200, { ok: true, time: now() });
      if (m === 'POST' && p === '/v1/enroll') return send(res, 200, svc.enroll(json()));
      if (p === '/v1/sync' && m === 'POST') { const d = svc.authDevice(req, url, raw); return send(res, 200, await svc.sync(d, json())); }
      if (p === '/v1/ack' && m === 'POST') { const d = svc.authDevice(req, url, raw); return send(res, 200, svc.ack(d, json())); }
      let g;
      if (m === 'GET' && p === '/v1/devices') { svc.authLease(req, 'read'); return send(res, 200, { devices: Object.values(svc.db.s.devices).map((d) => svc.view(d)) }); }
      if (m === 'GET' && (g = /^\/v1\/devices\/([\w-]+)$/.exec(p))) { svc.authLease(req, 'read'); return send(res, 200, svc.view(svc.byName(g[1]))); }
      if (m === 'GET' && (g = /^\/v1\/devices\/([\w-]+)\/history$/.exec(p))) {
        svc.authLease(req, 'read');
        const since = Number(new URLSearchParams(url.split('?')[1] ?? '').get('since') ?? 0);
        return send(res, 200, { history: (svc.byName(g[1]).history ?? []).filter((x) => x.t >= since) });
      }
      if (m === 'POST' && (g = /^\/v1\/devices\/([\w-]+)\/commands$/.exec(p))) { const l = svc.authLease(req, 'switch'); return send(res, 200, await svc.command(l, g[1], json())); }
      if (m === 'GET' && (g = /^\/v1\/commands\/(c_[0-9a-f]+)$/.exec(p))) { svc.authLease(req, 'read'); const c = svc.db.s.commands[g[1]]; if (!c) throw httpError(404, 'no such command'); return send(res, 200, c); }
      throw httpError(404, 'not found');
    } catch (e) {
      send(res, e.code && e.code < 600 ? e.code : 500, { error: e.message });
    }
  };
}

export function adminHandler(svc) {
  return async (req, res) => {
    try {
      const raw = await readBody(req);
      const body = raw.length ? JSON.parse(raw) : {};
      const p = req.url.split('?')[0];
      let g;
      if (req.method === 'POST' && p === '/admin/enroll-code') return send(res, 200, svc.mintCode(body));
      if (req.method === 'POST' && p === '/admin/lease') return send(res, 200, svc.mintLease(body));
      if (req.method === 'POST' && p === '/admin/revoke') return send(res, 200, svc.revoke(body));
      if (req.method === 'PUT' && (g = /^\/admin\/profile\/([\w-]+)$/.exec(p))) return send(res, 200, svc.setProfile(g[1], body));
      if (req.method === 'GET' && p === '/admin/devices') return send(res, 200, { devices: Object.values(svc.db.s.devices).map((d) => ({ ...svc.view(d), profile: d.profile })) });
      if (req.method === 'GET' && p === '/admin/audit') return send(res, 200, { audit: svc.db.s.audit.slice(-100) });
      throw httpError(404, 'not found');
    } catch (e) { send(res, e.code && e.code < 600 ? e.code : 500, { error: e.message }); }
  };
}

// ----------------------------------------------------------------------------------------------- CLI

async function main() {
  const [cmd, ...rest] = process.argv.slice(2);
  const dir = process.env.DRAGONLEAP_CP_DIR ?? path.join(os.homedir(), '.local/share/dragonleap-cp');
  const publicPort = Number(process.env.DRAGONLEAP_CP_PORT ?? 8830);
  const adminPort = Number(process.env.DRAGONLEAP_CP_ADMIN_PORT ?? 8831);
  if (cmd === 'serve') {
    const svc = new Service(new Store(path.join(dir, 'state.json')));
    http.createServer(publicHandler(svc, process.env.DRAGONLEAP_CP_PREFIX ?? '/dl')).listen(publicPort, '127.0.0.1');
    http.createServer(adminHandler(svc)).listen(adminPort, '127.0.0.1');
    console.log(`dragonleap control plane: public 127.0.0.1:${publicPort}, admin 127.0.0.1:${adminPort}, state ${dir}`);
    return;
  }
  if (cmd === 'admin') {
    const [verb, ...a] = rest;
    const flag = (n, d) => { const i = a.indexOf(`--${n}`); return i < 0 ? d : a[i + 1]; };
    const call = async (method, p, body) => {
      const r = await fetch(`http://127.0.0.1:${adminPort}${p}`, { method, body: body === undefined ? undefined : JSON.stringify(body) });
      const j = await r.json(); if (!r.ok) { console.error(j.error); process.exit(1); } return j;
    };
    let out;
    if (verb === 'enroll-code') out = await call('POST', '/admin/enroll-code', { name: flag('name'), kind: flag('kind', 'phone'), minutes: Number(flag('minutes', 15)) });
    else if (verb === 'lease') out = await call('POST', '/admin/lease', { label: flag('label'), scope: flag('scope', 'read'), hours: Number(flag('hours', 24)) });
    else if (verb === 'revoke') out = await call('POST', '/admin/revoke', { lease: flag('lease'), device: flag('device') });
    else if (verb === 'profile') out = await call('PUT', `/admin/profile/${a[0]}`, JSON.parse(fs.readFileSync(a[1] === '-' ? 0 : a[1], 'utf8')));
    else if (verb === 'devices') out = await call('GET', '/admin/devices');
    else if (verb === 'audit') out = await call('GET', '/admin/audit');
    else { console.error('admin enroll-code --name N [--kind phone] | lease --label L --scope read|propose|switch --hours H | profile NAME FILE|- | devices | audit | revoke --lease L|--device N'); process.exit(2); }
    console.log(JSON.stringify(out, null, 2));
    return;
  }
  console.error('usage: server.mjs serve | admin <verb>'); process.exit(2);
}

if (import.meta.url === `file://${process.argv[1]}`) main();
