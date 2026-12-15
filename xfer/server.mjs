// xfer 服务端：零依赖。通过 PSK (Bearer) 鉴权的文件上传/下载服务，配合 cloudflared tunnel 暴露。
// 用法: node server.mjs [--root DIR] [--port N]    环境变量: XFER_PSK (不设则随机生成)
//
// API (全部需要 Authorization: Bearer <PSK>，/healthz 除外且不泄露任何信息)
//   GET    /ls/<dir>                列目录 (JSON)
//   GET    /stat/<path>             {size, sha256?, part:{chunkSize,total,chunks:[offset...]}|null}
//   GET    /f/<path>                下载，支持 Range
//   PUT    /chunk/<path>?offset=N&total=T&cs=CHUNK   上传一个分块（幂等，可并行/重试）
//   POST   /commit/<path>?total=T&sha=<hex>          合并完成：校验大小(+sha256)并原子改名
//   GET    /sha/<path>              计算 sha256
//   DELETE /f/<path>                删除文件/空目录
import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { fileURLToPath } from 'node:url';

const arg = (k, d) => { const i = process.argv.indexOf('--' + k); return i > 0 ? process.argv[i + 1] : d; };
const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(arg('root', path.join(HERE, 'box')));
const PORT = Number(arg('port', 0));
const PSK = process.env.XFER_PSK || crypto.randomBytes(24).toString('base64url');
const PSK_BUF = crypto.createHash('sha256').update(PSK).digest();
fs.mkdirSync(ROOT, { recursive: true });

// ---- 鉴权 + 失败限流 ----
const fails = new Map(); // ip -> {n, until}
const clientIp = (req) => req.headers['cf-connecting-ip'] || req.socket.remoteAddress || '?';

function authed(req) {

	const h = req.headers.authorization || '';
	const given = h.startsWith('Bearer ') ? h.slice(7) : (req.headers['x-psk'] || '');
	const a = crypto.createHash('sha256').update(String(given)).digest();
	return crypto.timingSafeEqual(a, PSK_BUF);

}

function safePath(rel) {

	const p = path.resolve(ROOT, '.' + path.sep + decodeURIComponent(rel || ''));
	if (p !== ROOT && !p.startsWith(ROOT + path.sep)) return null;
	return p;

}

const send = (res, code, body, headers = {}) => {

	const isObj = body !== null && typeof body === 'object' && !Buffer.isBuffer(body);
	res.writeHead(code, { 'content-type': isObj ? 'application/json' : 'text/plain; charset=utf-8', ...headers });
	res.end(isObj ? JSON.stringify(body) : body);

};

// 分块清单: <file>.xfer-part.json  {chunkSize,total,chunks:[...]}  数据: <file>.xfer-part
const partData = (p) => p + '.xfer-part';
const partMeta = (p) => p + '.xfer-part.json';
const locks = new Map();
const withLock = async (key, fn) => {

	const prev = locks.get(key) || Promise.resolve();
	let rel; const next = new Promise((r) => (rel = r));
	const tail = prev.then(() => next);
	locks.set(key, tail);
	await prev;
	try { return await fn(); } finally { rel(); if (locks.get(key) === tail) locks.delete(key); }

};

async function readMeta(p) { try { return JSON.parse(await fsp.readFile(partMeta(p), 'utf8')); } catch { return null; } }

async function sha256File(p) {

	const h = crypto.createHash('sha256');
	await new Promise((ok, bad) => fs.createReadStream(p).on('data', (d) => h.update(d)).on('end', ok).on('error', bad));
	return h.digest('hex');

}

const server = http.createServer(async (req, res) => {

	try {

		const u = new URL(req.url, 'http://x');
		if (u.pathname === '/healthz') return send(res, 200, 'ok');

		const ip = clientIp(req);
		const f = fails.get(ip);
		if (f && f.until > Date.now()) return send(res, 429, 'too many failures');
		if (!authed(req)) {

			const n = (f?.n || 0) + 1;
			fails.set(ip, { n, until: n >= 8 ? Date.now() + 60_000 * Math.min(n - 7, 30) : 0 });
			await new Promise((r) => setTimeout(r, 400));
			return send(res, 401, 'unauthorized');

		}

		fails.delete(ip);

		const m = u.pathname.match(/^\/(ls|stat|f|chunk|commit|sha)(?:\/(.*))?$/);
		if (!m) return send(res, 404, 'not found');
		const [, op, rel] = m;
		const p = safePath(rel);
		if (!p) return send(res, 400, 'bad path');
		const method = req.method;

		if (op === 'ls' && method === 'GET') {

			const ents = await fsp.readdir(p, { withFileTypes: true }).catch(() => null);
			if (!ents) return send(res, 404, 'no such dir');
			const out = [];
			for (const e of ents) {

				if (e.name.endsWith('.xfer-part') || e.name.endsWith('.xfer-part.json')) continue;
				const st = await fsp.stat(path.join(p, e.name)).catch(() => null);
				if (st) out.push({ name: e.name, dir: e.isDirectory(), size: st.size, mtime: st.mtimeMs });

			}

			return send(res, 200, out);

		}

		if (op === 'stat' && method === 'GET') {

			const st = await fsp.stat(p).catch(() => null);
			const meta = await readMeta(p);
			return send(res, 200, { exists: !!st && st.isFile(), size: st?.size ?? null, part: meta });

		}

		if (op === 'sha' && method === 'GET') {

			const st = await fsp.stat(p).catch(() => null);
			if (!st?.isFile()) return send(res, 404, 'no such file');
			return send(res, 200, { sha256: await sha256File(p), size: st.size });

		}

		if (op === 'f' && method === 'GET') {

			const st = await fsp.stat(p).catch(() => null);
			if (!st?.isFile()) return send(res, 404, 'no such file');
			let start = 0, end = st.size - 1, code = 200;
			const r = /^bytes=(\d*)-(\d*)$/.exec(req.headers.range || '');
			if (r) {

				if (r[1] !== '') { start = Number(r[1]); if (r[2] !== '') end = Math.min(end, Number(r[2])); }
				else { start = Math.max(0, st.size - Number(r[2])); }
				if (start > end || start >= st.size) return send(res, 416, 'bad range', { 'content-range': `bytes */${st.size}` });
				code = 206;

			}

			res.writeHead(code, {
				'content-type': 'application/octet-stream',
				'accept-ranges': 'bytes',
				'content-length': end - start + 1,
				...(code === 206 ? { 'content-range': `bytes ${start}-${end}/${st.size}` } : {})
			});
			if (st.size === 0) return res.end();
			fs.createReadStream(p, { start, end }).pipe(res);
			return;

		}

		if (op === 'f' && method === 'DELETE') {

			const st = await fsp.stat(p).catch(() => null);
			if (!st) return send(res, 404, 'no such file');
			if (p === ROOT) return send(res, 400, 'refuse');
			await (st.isDirectory() ? fsp.rmdir(p) : fsp.unlink(p));
			await fsp.rm(partData(p), { force: true }); await fsp.rm(partMeta(p), { force: true });
			return send(res, 200, { ok: true });

		}

		if (op === 'chunk' && method === 'PUT') {

			if (p === ROOT) return send(res, 400, 'bad path');
			const offset = Number(u.searchParams.get('offset'));
			const total = Number(u.searchParams.get('total'));
			const cs = Number(u.searchParams.get('cs'));
			if (!Number.isInteger(offset) || !Number.isInteger(total) || !(cs > 0) || offset < 0 || offset >= Math.max(total, 1)) return send(res, 400, 'bad params');
			const chunks = [];
			for await (const c of req) chunks.push(c);
			const body = Buffer.concat(chunks);
			if (offset + body.length > total) return send(res, 400, 'chunk beyond total');
			await fsp.mkdir(path.dirname(p), { recursive: true });
			await withLock(p, async () => {

				let meta = await readMeta(p);
				if (!meta || meta.total !== total || meta.chunkSize !== cs) {

					meta = { chunkSize: cs, total, chunks: [] };
					await fsp.rm(partData(p), { force: true });

				}

				const fh = await fsp.open(partData(p), 'a+');
				try { await fh.write(body, 0, body.length, offset); } finally { await fh.close(); }
				if (!meta.chunks.includes(offset)) meta.chunks.push(offset);
				await fsp.writeFile(partMeta(p), JSON.stringify(meta));

			});
			return send(res, 200, { ok: true, bytes: body.length });

		}

		if (op === 'commit' && method === 'POST') {

			const total = Number(u.searchParams.get('total'));
			const sha = (u.searchParams.get('sha') || '').toLowerCase();
			const result = await withLock(p, async () => {

				if (total === 0) { await fsp.mkdir(path.dirname(p), { recursive: true }); await fsp.writeFile(p, ''); return { code: 200, body: { ok: true, size: 0 } }; }
				const meta = await readMeta(p);
				if (!meta || meta.total !== total) return { code: 409, body: { error: 'no matching upload in progress' } };
				const need = Math.ceil(total / meta.chunkSize);
				const have = new Set(meta.chunks);
				const missing = [];
				for (let i = 0; i < need; i++) if (!have.has(i * meta.chunkSize)) missing.push(i * meta.chunkSize);
				if (missing.length) return { code: 409, body: { error: 'missing chunks', missing } };
				const st = await fsp.stat(partData(p));
				if (st.size !== total) return { code: 409, body: { error: `size mismatch ${st.size}/${total}` } };
				if (sha) {

					const real = await sha256File(partData(p));
					if (real !== sha) return { code: 422, body: { error: 'sha256 mismatch', got: real } };

				}

				await fsp.rename(partData(p), p);
				await fsp.rm(partMeta(p), { force: true });
				return { code: 200, body: { ok: true, size: total } };

			});
			return send(res, result.code, result.body);

		}

		return send(res, 405, 'method not allowed');

	} catch (e) {

		console.error('[xfer] error', req.method, req.url, e);
		if (!res.headersSent) send(res, 500, 'server error'); else res.destroy();

	}

});

server.requestTimeout = 0;
server.headersTimeout = 30_000;
server.listen(PORT, '127.0.0.1', () => {

	const port = server.address().port;
	console.log(JSON.stringify({ event: 'listening', port, root: ROOT, psk: PSK }));

});
