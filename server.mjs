import http from 'node:http';
import crypto from 'node:crypto';
import dgram from 'node:dgram';
import os from 'node:os';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawn } from 'node:child_process';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const CONFIG_PATH = process.env.VM_AGENT_CONFIG || path.join(__dirname, 'config.json');
const APP_DIR = path.join(__dirname, 'app');
const APP_APK_NAME = 'vm-remote.apk';
const VM_HELPER = path.join(__dirname, 'vm-helper.ps1');
const VERSION = '1.1.0';
const DISCOVERY_PORT = Number(process.env.VM_DISCOVERY_PORT) || 8797;
const DISCOVERY_MAGIC = 'VMREMOTE_DISCOVER_V1';

function readManifest() {
  try {
    const data = JSON.parse(fs.readFileSync(path.join(APP_DIR, 'manifest.json'), 'utf8'));
    const versionCode = Number(data.versionCode);
    if (!Number.isInteger(versionCode) || versionCode <= 0) return null;
    return {
      versionCode,
      versionName: String(data.versionName || ''),
      notes: String(data.notes || ''),
      sha256: String(data.sha256 || ''),
      publishedAt: String(data.publishedAt || ''),
    };
  } catch {
    return null;
  }
}

function latestApp() {
  const manifest = readManifest();
  if (!manifest) return { ok: true, available: false };
  let size = 0;
  try { size = fs.statSync(path.join(APP_DIR, APP_APK_NAME)).size; } catch { return { ok: true, available: false }; }
  return { ok: true, available: true, ...manifest, size, url: '/api/app/download' };
}

function loadConfig() {
  let cfg = {};
  try { cfg = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8')); } catch {}
  let changed = false;
  if (!cfg.port) { cfg.port = 8789; changed = true; }
  if (!cfg.token || String(cfg.token).length < 6) {
    cfg.token = crypto.randomBytes(4).toString('hex');
    changed = true;
  }
  if (changed) {
    try { fs.writeFileSync(CONFIG_PATH, JSON.stringify(cfg, null, 2)); } catch (error) { console.error('Could not write config.json:', error.message); }
  }
  return cfg;
}

const config = loadConfig();
const TOKEN = String(config.token);
const PORT = Number(config.port) || 8789;

// ---- Voicemeeter helper ----
// The helper keeps one login to VoicemeeterRemote64.dll alive and answers numbered lines.
let vmProc = null;
let vmReady = false;
let vmSeq = 0;
let vmLineBuffer = '';
let vmPending = [];
const vmWaiters = new Map();

function settleVmWaiters(message) {
  for (const waiter of vmWaiters.values()) {
    clearTimeout(waiter.timer);
    waiter.resolve({ ok: false, error: message });
  }
  vmWaiters.clear();
}

function prewarmHelper(child) {
  setTimeout(() => {
    if (vmProc !== child || !vmReady) return;
    vmRequest('S', 20000).catch(() => {});
  }, 50);
}

function startVmHelper() {
  if (vmProc && vmProc.exitCode === null) return vmProc;
  vmReady = false;
  vmLineBuffer = '';
  const child = spawn('powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', VM_HELPER], {
    stdio: ['pipe', 'pipe', 'pipe'],
    windowsHide: true,
  });
  vmProc = child;
  child.stdin.on('error', () => {});
  if (child.stdout) {
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (chunk) => {
      vmLineBuffer += String(chunk).replace(/\r/g, '');
      const lines = vmLineBuffer.split('\n');
      vmLineBuffer = lines.pop() ?? '';
      for (const raw of lines) {
        const text = raw.trim();
        if (!text) continue;
        if (text === 'READY') {
          if (vmReady) continue;
          vmReady = true;
          const queued = vmPending;
          vmPending = [];
          for (const payload of queued) { try { child.stdin.write(payload); } catch {} }
          prewarmHelper(child);
          continue;
        }
        const match = /^(\d+) (.*)$/.exec(text);
        if (!match) { log(`vm helper: ${text.slice(0, 200)}`); continue; }
        const waiter = vmWaiters.get(match[1]);
        if (!waiter) continue;
        vmWaiters.delete(match[1]);
        clearTimeout(waiter.timer);
        let parsed;
        try { parsed = JSON.parse(match[2]); } catch { parsed = { ok: false, error: 'The Voicemeeter helper sent an unexpected reply' }; }
        waiter.resolve(parsed);
      }
    });
  }
  if (child.stderr) {
    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk) => {
      const text = String(chunk).trim();
      if (text) log(`vm helper stderr: ${text.slice(0, 200)}`);
    });
  }
  child.on('exit', (code) => {
    if (vmProc === child) { vmProc = null; vmReady = false; vmPending = []; }
    settleVmWaiters('The Voicemeeter helper stopped unexpectedly');
    log(`vm helper exited (${code})`);
  });
  return child;
}

function vmRequest(command, timeoutMs = 10000) {
  const child = startVmHelper();
  const id = String(++vmSeq);
  const line = `${id} ${command}\n`;
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      vmWaiters.delete(id);
      resolve({ ok: false, error: 'Voicemeeter did not answer in time' });
    }, timeoutMs);
    vmWaiters.set(id, { resolve, timer });
    if (vmReady) {
      try { child.stdin.write(line); } catch {
        vmWaiters.delete(id);
        clearTimeout(timer);
        resolve({ ok: false, error: 'The Voicemeeter helper is not available' });
      }
    } else if (vmPending.length < 100) {
      vmPending.push(line);
    } else {
      vmWaiters.delete(id);
      clearTimeout(timer);
      resolve({ ok: false, error: 'The Voicemeeter helper is busy starting' });
    }
  });
}

const B64 = (value) => Buffer.from(String(value), 'utf8').toString('base64');

async function vmState() {
  const result = await vmRequest('S');
  if (!result || result.ok !== true) return { ok: false, error: (result && result.error) || 'Could not read Voicemeeter' };
  return result;
}

async function setFloatChanges(changes) {
  if (!Array.isArray(changes) || !changes.length) return { ok: false, error: 'Nothing to change' };
  if (changes.length > 64) return { ok: false, error: 'Too many changes in one request' };
  for (const change of changes) {
    const param = String((change && change.param) || '');
    const value = Number(change && change.value);
    if (!/^[A-Za-z0-9_.\[\]]{1,64}$/.test(param)) return { ok: false, error: 'Invalid parameter name' };
    if (!Number.isFinite(value)) return { ok: false, error: `Invalid value for ${param}` };
    const result = await vmRequest(`P ${param} ${Math.round(value * 10000) / 10000}`);
    if (!result || result.ok !== true) return { ok: false, error: (result && result.error) || 'Voicemeeter refused the change' };
  }
  return { ok: true };
}

async function setText(body) {
  const param = String((body && body.param) || '');
  const value = String((body && body.value) ?? '');
  if (!/^[A-Za-z0-9_.\[\]]{1,64}$/.test(param)) return { ok: false, error: 'Invalid parameter name' };
  if (value.length > 128) return { ok: false, error: 'Text is too long' };
  const result = await vmRequest(`T ${B64(param)} ${B64(value)}`);
  if (!result || result.ok !== true) return { ok: false, error: (result && result.error) || 'Voicemeeter refused the change' };
  return { ok: true };
}

async function setDevice(body) {
  const kind = String((body && body.kind) || '').toLowerCase();
  const index = Number(body && body.index);
  const driver = String((body && body.driver) || '').toLowerCase();
  const name = String((body && body.name) || '');
  if (kind !== 'strip' && kind !== 'bus') return { ok: false, error: 'Invalid channel type' };
  if (!Number.isInteger(index) || index < 0 || index > 7) return { ok: false, error: 'Channel index out of range' };
  if (!['wdm', 'ks', 'mme', 'asio'].includes(driver)) return { ok: false, error: 'Unknown device driver type' };
  if (name.length > 128) return { ok: false, error: 'Device name is too long' };
  if (kind === 'strip' && driver === 'asio') return { ok: false, error: 'ASIO is not supported on inputs' };
  if (kind === 'bus' && driver === 'asio' && index !== 0) return { ok: false, error: 'ASIO output is only available on bus A1' };
  const prefix = kind === 'strip' ? 'Strip' : 'Bus';
  const result = await vmRequest(`T ${B64(`${prefix}[${index}].device.${driver}`)} ${B64(name)}`);
  if (!result || result.ok !== true) return { ok: false, error: (result && result.error) || 'Voicemeeter refused the device change' };
  return { ok: true };
}

async function setAppVolume(body) {
  const virtual = Number(body && body.virtual);
  const pid = Number(body && body.pid);
  if (!Number.isInteger(virtual) || virtual < 0 || virtual > 2) return { ok: false, error: 'Unknown virtual input' };
  if (!Number.isInteger(pid) || pid <= 0) return { ok: false, error: 'Invalid app' };
  let volumeArg = -1;
  if (body && body.volume !== undefined) {
    const volume = Number(body.volume);
    if (!Number.isFinite(volume) || volume < 0 || volume > 100) return { ok: false, error: 'Volume must be between 0 and 100' };
    volumeArg = Math.round(volume * 10) / 10;
  }
  let muteArg = -1;
  if (body && body.mute !== undefined) muteArg = body.mute ? 1 : 0;
  if (volumeArg < 0 && muteArg < 0) return { ok: false, error: 'Nothing to change' };
  const result = await vmRequest(`W ${virtual} ${pid} ${volumeArg} ${muteArg}`);
  if (!result || result.ok !== true) return { ok: false, error: (result && result.error) || 'Could not change the app volume' };
  return { ok: true };
}

async function setFx(body) {
  const target = String((body && body.target) || '').toLowerCase();
  if (target !== 'reverb' && target !== 'delay') return { ok: false, error: 'Unknown FX target' };
  const changes = [];
  const prefix = target === 'reverb' ? 'Fx.Reverb' : 'Fx.Delay';
  if (body.on !== undefined) changes.push({ param: `${prefix}.On`, value: body.on ? 1 : 0 });
  if (body.ab !== undefined) changes.push({ param: `${prefix}.AB`, value: body.ab ? 1 : 0 });
  return setFloatChanges(changes);
}

function readJson(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', (chunk) => {
      size += chunk.length;
      if (size > 64 * 1024) { reject(new Error('Request body too large')); req.destroy(); return; }
      chunks.push(chunk);
    });
    req.on('end', () => {
      if (!chunks.length) { resolve({}); return; }
      try { resolve(JSON.parse(Buffer.concat(chunks).toString('utf8'))); } catch { reject(new Error('Invalid JSON body')); }
    });
    req.on('error', reject);
  });
}

function respond(res, code, body) {
  const data = JSON.stringify(body);
  res.writeHead(code, {
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'no-store',
    'content-length': Buffer.byteLength(data),
  });
  res.end(data);
}

function networkAdapters() {
  const out = [];
  for (const [name, list] of Object.entries(os.networkInterfaces())) {
    for (const item of list || []) {
      if (item.family !== 'IPv4' || item.internal) continue;
      const mac = String(item.mac || '').toUpperCase();
      const usable = mac && mac !== '00:00:00:00:00:00' && mac !== 'FF:FF:FF:FF:FF:FF' ? mac : '';
      out.push({ name, address: item.address, mac: usable });
    }
  }
  return out;
}

const VIRTUAL_ADAPTER = /virtual|vethernet|vmware|virtualbox|hyper-v|wsl|tailscale|zerotier|bluetooth|npcap|loopback|mumu|docker/i;

function primaryMac(adapters = networkAdapters()) {
  const usable = adapters.filter((item) => item.mac && !VIRTUAL_ADAPTER.test(item.name));
  return (usable.find((item) => /ethernet|eth|lan|wi-?fi|wlan/i.test(item.name)) || usable[0] || { mac: '' }).mac;
}

let lastClient = null;

function authorized(req) {
  const given = String(req.headers['x-vm-token'] || '');
  const a = Buffer.from(given);
  const b = Buffer.from(TOKEN);
  const ok = a.length === b.length && crypto.timingSafeEqual(a, b);
  if (ok) {
    const address = String(req.socket.remoteAddress || '').replace(/^::ffff:/, '');
    if (address && !address.startsWith('127.') && address !== '::1') lastClient = { address, at: Date.now() };
  }
  return ok;
}

function log(line) {
  const now = new Date();
  const stamp = now.toTimeString().slice(0, 8);
  console.log(`[${stamp}] ${line}`);
}

const server = http.createServer(async (req, res) => {
  const started = Date.now();
  const url = new URL(req.url || '/', 'http://localhost');
  const route = `${req.method} ${url.pathname}`;
  let status = 200;
  const reply = (code, body) => { status = code; respond(res, code, body); };
  try {
    if (req.method === 'GET' && url.pathname === '/ping') {
      reply(200, { ok: true, app: 'vm-agent', version: VERSION, name: os.hostname(), mac: primaryMac() });
      return;
    }
    if (!authorized(req)) {
      reply(401, { ok: false, error: 'Wrong pairing code' });
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/app/latest') {
      reply(200, latestApp());
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/app/download') {
      const manifest = readManifest();
      const file = path.join(APP_DIR, APP_APK_NAME);
      let stat = null;
      try { stat = fs.statSync(file); } catch {}
      if (!manifest || !stat) { reply(404, { ok: false, error: 'No app build published' }); return; }
      const filename = `VM-Remote-${manifest.versionName || manifest.versionCode}.apk`.replace(/[^A-Za-z0-9._-]/g, '_');
      res.writeHead(200, {
        'content-type': 'application/vnd.android.package-archive',
        'content-length': String(stat.size),
        'content-disposition': `attachment; filename="${filename}"`,
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
      });
      const stream = fs.createReadStream(file);
      stream.on('error', () => res.destroy());
      res.on('close', () => stream.destroy());
      stream.pipe(res);
      log(`app download ${filename}`);
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/status') {
      const adapters = networkAdapters();
      reply(200, {
        ok: true,
        name: os.hostname(),
        user: os.userInfo().username,
        platform: process.platform,
        version: VERSION,
        uptimeSeconds: Math.round(os.uptime()),
        mac: primaryMac(adapters),
        addresses: adapters.map((item) => ({ name: item.name, address: item.address, mac: item.mac })),
        lastClient,
      });
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/state') {
      const result = await vmState();
      reply(result.ok ? 200 : 500, result);
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/set') {
      const body = await readJson(req);
      const changes = Array.isArray(body.changes) ? body.changes : [{ param: body.param, value: body.value }];
      const result = await setFloatChanges(changes);
      if (!result.ok) { reply(400, result); return; }
      reply(200, { ok: true });
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/text') {
      const body = await readJson(req);
      const result = await setText(body);
      if (!result.ok) { reply(400, result); return; }
      log(`${body.param} = ${String(body.value).slice(0, 60)}`);
      reply(200, { ok: true });
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/apps') {
      const result = await vmRequest('V');
      reply(result && result.ok ? 200 : 500, result || { ok: false, error: 'Could not list app volumes' });
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/appvol') {
      const body = await readJson(req);
      const result = await setAppVolume(body);
      if (!result.ok) { reply(400, result); return; }
      reply(200, { ok: true });
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/devices') {
      const result = await vmRequest('D');
      reply(result && result.ok ? 200 : 500, result || { ok: false, error: 'Could not list audio devices' });
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/device') {
      const body = await readJson(req);
      const result = await setDevice(body);
      if (!result.ok) { reply(400, result); return; }
      log(`device ${body.kind}[${body.index}].${body.driver} = ${String(body.name || '(none)').slice(0, 60)}`);
      reply(200, { ok: true });
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/fx') {
      const body = await readJson(req);
      const result = await setFx(body);
      if (!result.ok) { reply(400, result); return; }
      reply(200, { ok: true });
      return;
    }
    reply(404, { ok: false, error: 'Not found' });
  } catch (error) {
    reply(400, { ok: false, error: String(error.message || error) });
  } finally {
    const quiet = status < 400 && (url.pathname === '/api/state' || url.pathname === '/api/set' || url.pathname === '/api/status' || url.pathname === '/api/apps' || url.pathname === '/api/appvol');
    if (!quiet) log(`${route} ${status} ${Date.now() - started}ms`);
  }
});

function lanAddresses() {
  return networkAdapters().map((item) => ({ name: item.name, address: item.address }));
}

function startDiscovery() {
  const socket = dgram.createSocket({ type: 'udp4', reuseAddr: true });
  socket.on('error', (error) => {
    console.error(`Auto search (UDP ${DISCOVERY_PORT}) unavailable: ${error.code || error.message}`);
    try { socket.close(); } catch {}
  });
  socket.on('message', (message, rinfo) => {
    if (message.length > 512 || message.toString('utf8').trim() !== DISCOVERY_MAGIC) return;
    const adapters = networkAdapters();
    const payload = Buffer.from(JSON.stringify({
      app: 'vm-remote-agent',
      version: VERSION,
      name: os.hostname(),
      port: PORT,
      mac: primaryMac(adapters),
      adapters,
    }));
    socket.send(payload, rinfo.port, rinfo.address);
  });
  socket.bind(DISCOVERY_PORT, '0.0.0.0', () => {
    console.log(`Auto search: answering on UDP ${DISCOVERY_PORT}`);
  });
}

server.on('error', (error) => {
  console.error(`VM Agent failed to start: ${error.message}`);
  process.exit(1);
});

server.listen(PORT, '0.0.0.0', () => {
  console.log('');
  console.log(`VM Agent v${VERSION} is running`);
  console.log(`Port: ${PORT}`);
  const addresses = lanAddresses();
  for (const item of addresses) console.log(`  http://${item.address}:${PORT}  (${item.name})`);
  console.log('');
  console.log(`Pairing code: ${TOKEN}`);
  console.log('Open the VM Remote app on your phone, enter one of the addresses above,');
  console.log('the port, and this pairing code. Keep this window open while using the app.');
  console.log('');
  startDiscovery();
  startVmHelper();
});

process.on('exit', () => {
  try { if (vmProc) vmProc.kill(); } catch {}
});
