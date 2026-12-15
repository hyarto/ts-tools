#!/usr/bin/env node
// xfer 客户端（Node >=18，零依赖）：分块并行上传/下载，断点续传，sha256 校验。
// 配置: 环境变量 XFER_URL / XFER_PSK，或 --url / --psk，或 ~/.xfer.json {"url","psk"}
//
//   xfer.mjs ls [远程目录]
//   xfer.mjs put <本地文件|目录> [远程路径]     (目录会递归上传)
//   xfer.mjs get <远程路径> [本地路径]
//   xfer.mjs rm  <远程路径>
//   xfer.mjs sha <远程路径>
// 选项: --chunk-mb 4  --parallel 4  --no-verify
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';

const argv = process.argv.slice(2);
const flags = {};
const pos = [];
for (let i = 0; i < argv.length; i++) {

	const a = argv[i];
	if (a === '--no-verify') flags.noVerify = true;
	else if (a.startsWith('--')) flags[a.slice(2)] = argv[++i];
	else pos.push(a);

}

let cfgFile = {};
try { cfgFile = JSON.parse(fs.readFileSync(path.join(os.homedir(), '.xfer.json'), 'utf8')); } catch {}
const URL_BASE = (flags.url || process.env.XFER_URL || cfgFile.url || '').replace(/\/+$/, '');
const PSK = flags.psk || process.env.XFER_PSK || cfgFile.psk || '';
const CHUNK = Math.max(1, Number(flags['chunk-mb'] || 4)) * 1024 * 1024;
const PAR = Math.max(1, Number(flags.parallel || 4));

if (!URL_BASE || !PSK) {

	console.error('缺少 XFER_URL / XFER_PSK（或 --url --psk，或 ~/.xfer.json）');
	process.exit(1);

}

const enc = (rel) => rel.split('/').map(encodeURIComponent).join('/');
const H = { authorization: 'Bearer ' + PSK };

async function req(method, p, { body, headers, retries = 6 } = {}) {

	let last;
	for (let k = 0; k <= retries; k++) {

		try {

			const r = await fetch(URL_BASE + p, { method, body, headers: { ...H, ...headers }, signal: AbortSignal.timeout(120_000) });
			if (r.status === 401) throw Object.assign(new Error('PSK 错误 (401)'), { fatal: true });
			if (r.status === 429) throw Object.assign(new Error('被限流 (429)'), { fatal: true });
			if (r.status >= 500 || r.status === 502 || r.status === 530) throw new Error('HTTP ' + r.status);
			return r;

		} catch (e) {

			if (e.fatal) throw e;
			last = e;
			await new Promise((ok) => setTimeout(ok, Math.min(8000, 500 * 2 ** k)));

		}

	}

	throw last;

}

const fmt = (n) => (n >= 1 << 30 ? (n / (1 << 30)).toFixed(2) + ' GB' : n >= 1 << 20 ? (n / (1 << 20)).toFixed(1) + ' MB' : (n / 1024).toFixed(1) + ' KB');

function progress(label, total) {

	let done = 0; const t0 = Date.now(); let lastPrint = 0;
	return {
		add(n) { done += n; this.print(); },
		print(force) {

			const now = Date.now();
			if (!force && now - lastPrint < 300) return;
			lastPrint = now;
			const sp = done / Math.max(0.001, (now - t0) / 1000);
			process.stderr.write(`\r${label}  ${fmt(done)}/${fmt(total)}  ${(done / Math.max(1, total) * 100).toFixed(0)}%  ${fmt(sp)}/s   `);

		},
		end() { this.print(true); process.stderr.write('\n'); }
	};

}

async function pool(items, n, fn) {

	let i = 0;
	await Promise.all(Array.from({ length: Math.min(n, items.length) }, async () => {

		while (i < items.length) { const it = items[i++]; await fn(it); }

	}));

}

async function sha256Local(file) {

	const h = crypto.createHash('sha256');
	await new Promise((ok, bad) => fs.createReadStream(file).on('data', (d) => h.update(d)).on('end', ok).on('error', bad));
	return h.digest('hex');

}

async function putFile(local, remote) {

	const st = await fsp.stat(local);
	const total = st.size;
	const sha = flags.noVerify ? '' : await sha256Local(local);

	const ex = await (await req('GET', '/stat/' + enc(remote))).json();
	if (ex.exists && ex.size === total && sha) {

		const r = await (await req('GET', '/sha/' + enc(remote))).json();
		if (r.sha256 === sha) { console.error(`= ${remote} 已存在且一致，跳过`); return; }

	}

	const have = new Set(ex.part && ex.part.total === total && ex.part.chunkSize === CHUNK ? ex.part.chunks : []);
	const offsets = [];
	for (let o = 0; o < Math.max(total, 1); o += CHUNK) if (total > 0 && !have.has(o)) offsets.push(o);
	const pr = progress('↑ ' + remote, total);
	pr.add(have.size * CHUNK > total ? total : have.size * CHUNK);

	const fh = await fsp.open(local, 'r');
	try {

		await pool(offsets, PAR, async (o) => {

			const len = Math.min(CHUNK, total - o);
			const buf = Buffer.alloc(len);
			await fh.read(buf, 0, len, o);
			const r = await req('PUT', `/chunk/${enc(remote)}?offset=${o}&total=${total}&cs=${CHUNK}`, { body: buf, headers: { 'content-type': 'application/octet-stream' } });
			if (!r.ok) throw new Error(`chunk ${o}: HTTP ${r.status} ${await r.text()}`);
			pr.add(len);

		});

	} finally { await fh.close(); }

	const c = await req('POST', `/commit/${enc(remote)}?total=${total}&sha=${sha}`);
	if (!c.ok) throw new Error('commit 失败: ' + (await c.text()));
	pr.end();
	console.error(`✓ ${remote} (${fmt(total)})${sha ? ' sha256=' + sha.slice(0, 12) : ''}`);

}

async function walk(dir, base = '') {

	const out = [];
	for (const e of await fsp.readdir(dir, { withFileTypes: true })) {

		const rel = base ? base + '/' + e.name : e.name;
		if (e.isDirectory()) out.push(...await walk(path.join(dir, e.name), rel));
		else if (e.isFile()) out.push([path.join(dir, e.name), rel]);

	}

	return out;

}

async function getFile(remote, local) {

	const st = await (await req('GET', '/stat/' + enc(remote))).json();
	if (!st.exists) throw new Error('远程不存在: ' + remote);
	const total = st.size;
	if (!local) local = path.basename(remote);
	if (fs.existsSync(local) && fs.statSync(local).isDirectory()) local = path.join(local, path.basename(remote));
	await fsp.mkdir(path.dirname(path.resolve(local)), { recursive: true });
	const tmp = local + '.xfer-dl';
	const fh = await fsp.open(tmp, 'w');
	const pr = progress('↓ ' + remote, total);
	try {

		const offs = [];
		for (let o = 0; o < total; o += CHUNK) offs.push(o);
		await pool(offs, PAR, async (o) => {

			const end = Math.min(total, o + CHUNK) - 1;
			for (let k = 0; ; k++) {

				const r = await req('GET', '/f/' + enc(remote), { headers: { range: `bytes=${o}-${end}` } });
				if (r.status !== 206 && r.status !== 200) throw new Error('HTTP ' + r.status);
				const buf = Buffer.from(await r.arrayBuffer());
				if (buf.length !== end - o + 1) { if (k > 5) throw new Error('分块长度不符'); continue; }
				await fh.write(buf, 0, buf.length, o);
				pr.add(buf.length);
				break;

			}

		});

	} finally { await fh.close(); }

	pr.end();
	if (!flags.noVerify) {

		const want = (await (await req('GET', '/sha/' + enc(remote))).json()).sha256;
		const got = await sha256Local(tmp);
		if (want !== got) throw new Error(`sha256 不一致 远程 ${want} 本地 ${got}`);

	}

	await fsp.rename(tmp, local);
	console.error(`✓ ${local} (${fmt(total)})${flags.noVerify ? '' : ' sha256 OK'}`);

}

const [cmd, a1, a2] = pos;

try {

	if (cmd === 'ls') {

		const r = await req('GET', '/ls/' + enc(a1 || ''));
		if (!r.ok) throw new Error('HTTP ' + r.status);
		for (const e of await r.json()) console.log(`${e.dir ? 'd' : '-'} ${String(e.size).padStart(12)}  ${new Date(e.mtime).toISOString().slice(0, 19)}  ${e.name}${e.dir ? '/' : ''}`);

	} else if (cmd === 'put' && a1) {

		const st = await fsp.stat(a1);
		if (st.isDirectory()) {

			const base = (a2 || path.basename(path.resolve(a1))).replace(/\/+$/, '');
			for (const [abs, rel] of await walk(a1)) await putFile(abs, base + '/' + rel);

		} else await putFile(a1, (a2 || path.basename(a1)).replace(/^\/+/, ''));

	} else if (cmd === 'get' && a1) await getFile(a1.replace(/^\/+/, ''), a2);
	else if (cmd === 'rm' && a1) {

		const r = await req('DELETE', '/f/' + enc(a1));
		console.log(r.ok ? 'deleted' : 'HTTP ' + r.status);

	} else if (cmd === 'sha' && a1) console.log(JSON.stringify(await (await req('GET', '/sha/' + enc(a1))).json()));
	else {

		console.error('用法: xfer.mjs ls|put|get|rm|sha ...   见文件头注释');
		process.exit(1);

	}

} catch (e) {

	console.error('\n!! ' + (e.message || e));
	process.exit(1);

}
