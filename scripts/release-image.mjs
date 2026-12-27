#!/usr/bin/env node
// Renders a release card from share/index.html as an animated WebP, a GIF and an MP4: opens the card in
// headless Chrome over the DevTools protocol, steps its clip frame by frame and encodes the
// captures. Needs Node 22+, Google Chrome (or $CHROME), ffmpeg and img2webp (brew install ffmpeg webp).
//
//   node scripts/release-image.mjs                    # newest release → share/VERSION.webp, .gif and .mp4
//   node scripts/release-image.mjs --layout bento --version 0.4.0 --out /tmp/cards
//   node scripts/release-image.mjs --still 1.2       # one PNG, at 1.2 s into the clip

import { execFile, spawn } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, extname, join, normalize, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs, promisify } from 'node:util';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const WIDTH = 1600;
const HEIGHT = 900;
const GIF_WIDTH = 900;
// GIF delays are whole hundredths of a second, so both formats use a frame time that is one.
const FRAME_MS = 80;
const TIMEOUT = 10 * 60_000;
const MIME = { '.html': 'text/html; charset=utf-8', '.svg': 'image/svg+xml', '.png': 'image/png', '.woff2': 'font/woff2', '.mp4': 'video/mp4' };

const { values: o } = parseArgs({
	options: {
		version: { type: 'string' },
		layout: { type: 'string', default: 'showcase' },
		out: { type: 'string', default: join(ROOT, 'share') },
		still: { type: 'string' }
	}
});

function find_chrome() {
	const found = [process.env.CHROME, '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', '/Applications/Chromium.app/Contents/MacOS/Chromium'].find((p) => p && existsSync(p));
	if (!found) throw new Error('no Chrome found; set CHROME to a Chrome or Chromium executable');
	return found;
}

function serve() {
	const server = createServer((req, res) => {
		const file = normalize(join(ROOT, decodeURIComponent(new URL(req.url, 'http://x').pathname)));
		if (!file.startsWith(normalize(ROOT) + sep) || !existsSync(file) || !statSync(file).isFile()) return void res.writeHead(404).end();
		res.writeHead(200, { 'Content-Type': MIME[extname(file)] ?? 'application/octet-stream' }).end(readFileSync(file));
	});
	return new Promise((done) => server.listen(0, '127.0.0.1', () => done({ server, origin: `http://127.0.0.1:${server.address().port}` })));
}

function launch(chrome, profile) {
	const child = spawn(
		chrome,
		['--headless=new', '--remote-debugging-port=0', `--user-data-dir=${profile}`, '--no-first-run', '--no-default-browser-check', '--hide-scrollbars', '--mute-audio', '--force-color-profile=srgb', 'about:blank'],
		{ stdio: ['ignore', 'ignore', 'pipe'] }
	);
	const port = new Promise((done, fail) => {
		let log = '';
		child.stderr.on('data', (chunk) => {
			log += chunk;
			const m = log.match(/DevTools listening on ws:\/\/[^:]+:(\d+)\//);
			if (m) done(m[1]);
		});
		child.on('exit', (code) => fail(new Error(`Chrome exited (${code}): ${log.slice(-400)}`)));
	});
	return { child, port };
}

async function connect(port) {
	const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
	const ws = new WebSocket(targets.find((t) => t.type === 'page').webSocketDebuggerUrl);
	await new Promise((open, fail) => {
		ws.onopen = open;
		ws.onerror = fail;
	});
	let seq = 0;
	const pending = new Map();
	const waiting = new Map();
	ws.onmessage = (ev) => {
		const m = JSON.parse(String(ev.data));
		const call = pending.get(m.id);
		if (call) {
			pending.delete(m.id);
			if (m.error) call.fail(new Error(m.error.message));
			else call.done(m.result);
		} else {
			waiting.get(m.method)?.();
		}
	};
	const send = (method, params = {}) =>
		new Promise((done, fail) => {
			pending.set(++seq, { done, fail });
			ws.send(JSON.stringify({ id: seq, method, params }));
		});
	const event = (method) => new Promise((done) => waiting.set(method, done));
	const evaluate = async (expression) => {
		const { result, exceptionDetails } = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
		if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
		return result.value;
	};
	return { send, event, evaluate };
}

const run = promisify(execFile);
const size = (file) => `${file} (${(statSync(file).size / 1e6).toFixed(1)} MB)`;

const work = mkdtempSync(join(tmpdir(), 'sidepulse-release-image-'));
const { server, origin } = await serve();
const { child, port } = launch(find_chrome(), join(work, 'chrome'));
const cleanup = () => {
	child.kill('SIGKILL');
	server.close();
	rmSync(work, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
};
setTimeout(() => {
	console.error(`timed out after ${TIMEOUT / 60_000} minutes`);
	cleanup();
	process.exit(1);
}, TIMEOUT).unref();

try {
	const { send, event, evaluate } = await connect(await port);
	await send('Page.enable');
	await send('Emulation.setDeviceMetricsOverride', { width: WIDTH, height: HEIGHT, deviceScaleFactor: 2, mobile: false });
	const loaded = event('Page.loadEventFired');
	await send('Page.navigate', { url: `${origin}/share/index.html?still${o.version ? `&v=${o.version}` : ''}#${o.layout}` });
	await loaded;
	const duration = await evaluate('card_ready');
	const version = await evaluate('release.version');
	if (o.version && o.version !== version) throw new Error(`share/index.html has no release ${o.version}`);
	if (!(await evaluate(`layouts.some((l) => l.id === ${JSON.stringify(o.layout)})`))) throw new Error(`share/index.html has no layout ${o.layout}`);

	// The clip's scale halves the 2x raster, so text and edges are supersampled.
	const capture = async (time, file) => {
		await evaluate(`card_seek(${JSON.stringify(o.layout)}, ${time})`);
		const { data } = await send('Page.captureScreenshot', { format: 'png', optimizeForSpeed: true, clip: { x: 0, y: 0, width: WIDTH, height: HEIGHT, scale: 0.5 } });
		writeFileSync(file, Buffer.from(data, 'base64'));
	};

	mkdirSync(o.out, { recursive: true });
	const base = join(o.out, o.layout === 'showcase' ? version : `${version}-${o.layout}`);
	if (o.still !== undefined) {
		await capture(Number(o.still), `${base}.png`);
		console.log(size(`${base}.png`));
	} else {
		const frames = [];
		for (let ms = 0; ms < duration * 1000; ms += FRAME_MS) {
			const file = join(work, `${String(frames.length).padStart(4, '0')}.png`);
			await capture(ms / 1000, file);
			frames.push(file);
		}
		// The greys crowd small colours (the LEDs', the Antigravity logo's) out of a GIF palette, so its input gets bars of them, blinking because stats_mode=diff counts only what changes.
		const colors = await evaluate(`['--ask', '--working', '--done'].map((name) => getComputedStyle(document.documentElement).getPropertyValue(name))`);
		const bars = [...colors, '#4285f4', '#ea4335'].flatMap((color) => [color, `${color}@0.5`]).map((color, i) => `drawbox=x=${i * 24}:w=24:h=ih:c=${color}:t=fill:enable='mod(n,2)'`);
		await Promise.all([
			run('img2webp', ['-loop', '0', '-d', String(FRAME_MS), '-lossy', '-q', '80', '-m', '4', ...frames, '-o', `${base}.webp`]),
			run('ffmpeg', [
				'-v', 'error', '-y', '-framerate', String(1000 / FRAME_MS), '-i', join(work, '%04d.png'),
				'-vf', `scale=${GIF_WIDTH}:-1:flags=lanczos,split[a][b];[a]${bars.join(',')},palettegen=max_colors=224:stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle`,
				`${base}.gif`
			]),
			run('ffmpeg', [
				'-v', 'error', '-y', '-framerate', String(1000 / FRAME_MS), '-i', join(work, '%04d.png'),
				'-vf', 'scale=out_color_matrix=bt709:out_range=tv,format=yuv420p', '-colorspace', 'bt709', '-color_primaries', 'bt709', '-color_trc', 'bt709',
				'-r', '25', '-c:v', 'libx264', '-crf', '18', '-movflags', '+faststart',
				`${base}.mp4`
			])
		]);
		for (const type of ['webp', 'gif', 'mp4']) console.log(size(`${base}.${type}`));
	}
} finally {
	cleanup();
}
process.exit(0);
