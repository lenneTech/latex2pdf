// latex2pdf: compiles LaTeX received by HTTP POST into a PDF with pdflatex.
// Configuration through environment variables, see README.md.
import { spawn } from 'node:child_process';
import { createHash, timingSafeEqual } from 'node:crypto';
import { createReadStream } from 'node:fs';
import { chown, mkdtemp, open, rm, stat, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { availableParallelism, tmpdir } from 'node:os';
import { delimiter, join, resolve } from 'node:path';
import { pipeline } from 'node:stream/promises';
import pkg from './package.json' with { type: 'json' };

// Runs pdflatex twice, so references and the table of contents resolve.
const PASSES = 2;

// A client that reads nothing of the PDF for this long is disconnected.
const SEND_IDLE_TIMEOUT_MS = 60_000;

// Only the end of the TeX log is read for the error message; -halt-on-error stops there.
const LOG_TAIL_BYTES = 1024 * 1024;

// In strict mode a server running as root starts every parallel pdflatex run (one per
// slot) as its own unprivileged user. A document then reads neither the server's
// environment nor the files of another running document, whatever TeX primitive it uses.
const SLOT_UID_BASE = 60000;
// Keeps the slot users below 65000; rootless Docker maps only 65536 user ids.
const MAX_CONCURRENCY = 5000;

const config = {
  port: intEnv('PORT', 80, 1),
  // Directories pdflatex searches for relative paths (TEXINPUTS), before the TeX Live tree.
  inputs: (process.env.LATEX_INPUTS || '').split(delimiter).filter(Boolean).map((dir) => resolve(dir)),
  // Strict mode, always on since 3.0.0: TeX's file commands read only the document's own files,
  // the LATEX_INPUTS directories and the TeX Live tree, and every pdflatex run has its own user.
  strict: true,
  timeoutMs: intEnv('LATEX_TIMEOUT', 60) * 1000,
  maxBodyBytes: intEnv('LATEX_MAX_BODY_MB', 10, 1) * 1024 * 1024,
  concurrency: intEnv('LATEX_CONCURRENCY', Math.min(availableParallelism(), MAX_CONCURRENCY), 1, MAX_CONCURRENCY),
  queue: intEnv('LATEX_QUEUE', 100),
  token: process.env.LATEX_TOKEN || '',
};
const isolated = config.strict && process.getuid() === 0;
if (!isolated) {
  console.warn(
    `latex2pdf: running as uid ${process.getuid()}, so pdflatex runs as the same user as the server and a ` +
      'document can read its environment and other running documents. Run the container as root (the default) ' +
      'to give every pdflatex run its own user.',
  );
}
if (process.env.LATEX_STRICT !== undefined) {
  console.warn('latex2pdf: LATEX_STRICT is ignored since 3.0.0, strict mode is always on');
}

class HttpError extends Error {
  constructor(status, message, headers = {}) {
    super(message);
    this.status = status;
    this.headers = headers;
  }
}

// Status for a request whose client went away; nothing is sent.
const CLIENT_GONE = 499;

function intEnv(name, fallback, min = 0, max = Number.MAX_SAFE_INTEGER) {
  const raw = process.env[name];
  if (raw === undefined || raw === '') return fallback;
  const value = Number(raw);
  if (!Number.isInteger(value) || value < min || value > max) {
    console.error(`latex2pdf: ${name} must be an integer from ${min} to ${max}, got "${raw}"`);
    process.exit(1);
  }
  return value;
}

// Authentication with an optional bearer token
const sha256 = (value) => createHash('sha256').update(value).digest();
const tokenHash = config.token ? sha256(config.token) : null;

function authorized(req) {
  if (!tokenHash) return true;
  const match = /^Bearer\s+(.+)$/i.exec(req.headers.authorization ?? '');
  return match !== null && timingSafeEqual(sha256(match[1]), tokenHash);
}

// Limits the number of parallel compilations; further requests wait in a bounded queue.
// A slot is a number from 0 to concurrency - 1; in strict mode it selects the user of pdflatex.
const freeSlots = Array.from({ length: config.concurrency }, (_, slot) => slot);
const waiting = [];

function acquireSlot(signal) {
  if (signal.aborted) return Promise.reject(new HttpError(CLIENT_GONE, 'Client closed request'));
  if (freeSlots.length) return Promise.resolve(freeSlots.pop());
  if (waiting.length >= config.queue) {
    return Promise.reject(new HttpError(503, 'Too many requests, try again later', { 'Retry-After': '5' }));
  }
  return new Promise((resolveSlot, rejectSlot) => {
    const grant = (slot) => {
      signal.removeEventListener('abort', cancel);
      resolveSlot(slot);
    };
    const cancel = () => {
      waiting.splice(waiting.indexOf(grant), 1);
      rejectSlot(new HttpError(CLIENT_GONE, 'Client closed request'));
    };
    waiting.push(grant);
    signal.addEventListener('abort', cancel, { once: true });
  });
}

function releaseSlot(slot) {
  const next = waiting.shift();
  if (next) next(slot); // hands the slot over to the oldest waiting request
  else freeSlots.push(slot);
}

const tooLarge = () =>
  new HttpError(413, `Request body larger than ${config.maxBodyBytes / 1024 / 1024} MB`, { Connection: 'close' });

function readBody(req) {
  return new Promise((resolveBody, rejectBody) => {
    if (Number(req.headers['content-length']) > config.maxBodyBytes) return rejectBody(tooLarge());
    const chunks = [];
    let size = 0;
    req.on('data', (chunk) => {
      size += chunk.length;
      if (size > config.maxBodyBytes) {
        req.removeAllListeners('data');
        req.pause();
        rejectBody(tooLarge());
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolveBody(Buffer.concat(chunks)));
    req.on('error', rejectBody);
  });
}

// Environment of pdflatex: only what TeX needs, so no secret of the server reaches the document.
function texEnv(dir) {
  return {
    PATH: process.env.PATH,
    HOME: dir,
    LANG: 'C.UTF-8',
    TEXINPUTS: (config.inputs.length ? config.inputs : [dir]).join(delimiter) + delimiter,
    TTFONTS: dir + delimiter,
    OPENTYPEFONTS: dir + delimiter,
    openout_any: 'p', // write only into the working directory
    shell_escape: 'p', // run only the restricted commands of TeX Live
    ...(config.strict ? { openin_any: 'p' } : {}), // read no absolute paths and no ../
  };
}

function runPdflatex(dir, deadline, signal, user) {
  return new Promise((resolveRun, rejectRun) => {
    // The client may have left while the document was written; an abort listener added now would never fire.
    if (signal.aborted) return rejectRun(new HttpError(CLIENT_GONE, 'Client closed request'));
    let settled = false;
    const settle = (callback, value) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      signal.removeEventListener('abort', onAbort);
      callback(value);
    };
    // detached: own process group, so a kill also ends commands started by the document
    const child = spawn('pdflatex', ['-halt-on-error', '-interaction=nonstopmode', 'texput.tex'], {
      cwd: dir,
      env: texEnv(dir),
      stdio: 'ignore',
      detached: true,
      ...user,
    });
    let failure = null;
    const killGroup = () => {
      try {
        process.kill(-child.pid, 'SIGKILL');
      } catch {
        // the group has already ended
      }
    };
    const stop = (error) => {
      failure ??= error;
      killGroup();
    };
    const onAbort = () => stop(new HttpError(CLIENT_GONE, 'Client closed request'));
    const timer = Number.isFinite(deadline)
      ? setTimeout(
          () => stop(new HttpError(400, `LaTeX compilation timed out after ${config.timeoutMs / 1000} s`)),
          Math.max(deadline - Date.now(), 0),
        )
      : undefined;
    signal.addEventListener('abort', onAbort, { once: true });
    // Commands the document started (bibtex, makeindex …) must not outlive pdflatex.
    child.on('exit', killGroup);
    child.on('error', (error) => settle(rejectRun, new HttpError(500, `Unable to run pdflatex: ${error.message}`)));
    child.on('close', (code) => (failure ? settle(rejectRun, failure) : settle(resolveRun, code)));
  });
}

// Error lines of the TeX log, in the format of node-latex used up to 2.1.0
async function latexErrors(dir) {
  let log;
  try {
    const file = await open(join(dir, 'texput.log'));
    try {
      const { size } = await file.stat();
      const length = Math.min(size, LOG_TAIL_BYTES);
      const { buffer, bytesRead } = await file.read(Buffer.alloc(length), 0, length, size - length);
      log = buffer.subarray(0, bytesRead).toString('utf8');
    } finally {
      await file.close();
    }
  } catch {
    return 'No error log file.';
  }
  const lines = log.split('\n');
  const errors = [];
  lines.forEach((line, i) => {
    if (line.startsWith('! Undefined control sequence.')) errors.push(lines[i - 1], line, lines[i + 1]);
    else if (line.startsWith('!')) errors.push(line);
  });
  return `LaTeX Syntax Error\n${errors.join('\n')}`;
}

async function compile(latex, signal, slot) {
  const user = isolated ? { uid: SLOT_UID_BASE + slot, gid: SLOT_UID_BASE + slot } : {};
  // mkdtemp creates the directory with mode 0700, so only its owner (and root) can enter it.
  const dir = await mkdtemp(join(tmpdir(), 'latex2pdf-'));
  try {
    await writeFile(join(dir, 'texput.tex'), latex);
    if (isolated) await chown(dir, user.uid, user.gid);
    const deadline = config.timeoutMs ? Date.now() + config.timeoutMs : Infinity;
    for (let pass = 0; pass < PASSES; pass++) {
      const code = await runPdflatex(dir, deadline, signal, user);
      if (code !== 0) throw new HttpError(400, await latexErrors(dir));
    }
    const pdf = join(dir, 'texput.pdf');
    try {
      const { size } = await stat(pdf);
      return { dir, pdf, size };
    } catch (error) {
      // pdflatex succeeds without writing a PDF when the document has no pages.
      if (error.code === 'ENOENT') throw new HttpError(400, 'LaTeX produced no PDF: the document has no pages');
      throw error;
    }
  } catch (error) {
    await rm(dir, { recursive: true, force: true });
    throw error;
  }
}

// Streams the PDF from disk, so a large PDF does not sit in memory, then removes the directory.
async function sendPdf(res, { dir, pdf, size }) {
  try {
    res.writeHead(200, { 'Content-Type': 'application/pdf', 'Content-Length': size });
    res.setTimeout(SEND_IDLE_TIMEOUT_MS, () => res.destroy());
    await pipeline(createReadStream(pdf), res);
  } catch {
    // the client went away or stopped reading
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

function send(res, status, body, headers = {}) {
  if (res.headersSent || res.destroyed) return;
  res.writeHead(status, { 'Content-Type': 'text/plain; charset=utf-8', ...headers });
  res.end(body);
}

async function handle(req, res) {
  const client = new AbortController();
  res.on('close', () => {
    if (!res.writableEnded) client.abort();
  });
  try {
    const { pathname } = new URL(req.url, 'http://localhost');
    if (req.method === 'GET' && pathname === '/health') return send(res, 200, 'OK');
    if (!authorized(req)) throw new HttpError(401, 'Unauthorized', { 'WWW-Authenticate': 'Bearer' });
    if (req.method !== 'POST') throw new HttpError(405, 'POST only!', { Allow: 'POST' });
    const latex = await readBody(req);
    if (latex.length === 0) throw new HttpError(400, 'Missing LaTeX');
    const slot = await acquireSlot(client.signal);
    let result;
    try {
      result = await compile(latex, client.signal, slot);
    } finally {
      releaseSlot(slot); // sending the PDF holds no slot
    }
    await sendPdf(res, result);
  } catch (error) {
    if (error instanceof HttpError) {
      if (error.status !== CLIENT_GONE) send(res, error.status, error.message, error.headers);
    } else {
      console.error(error);
      send(res, 500, 'Internal server error');
    }
  }
}

const server = createServer(handle);

// A client announcing a too large body gets the 413 before it sends the body.
server.on('checkContinue', (req, res) => {
  if (Number(req.headers['content-length']) > config.maxBodyBytes) {
    const error = tooLarge();
    return send(res, error.status, error.message, error.headers);
  }
  res.writeContinue();
  handle(req, res);
});

server.listen(config.port, () => {
  const inputs = config.inputs.length ? config.inputs.join(delimiter) : 'none';
  console.log(
    `latex2pdf ${pkg.version} listening on port ${config.port}: strict mode ` +
      `${config.strict ? (isolated ? 'on (one user per slot)' : 'on (shared user)') : 'off'}, ` +
      `LATEX_INPUTS ${inputs}, token ${tokenHash ? 'required' : 'not required'}, ` +
      `timeout ${config.timeoutMs / 1000 || 'none'} s, concurrency ${config.concurrency}, queue ${config.queue}`,
  );
});

for (const signal of ['SIGTERM', 'SIGINT']) {
  process.once(signal, () => {
    server.close(() => process.exit(0));
    server.closeIdleConnections();
    setTimeout(() => process.exit(0), 10_000).unref();
  });
}
