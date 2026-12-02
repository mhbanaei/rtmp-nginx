'use strict';

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const express = require('express');
const { parseCookies } = require('./auth');
const { SEGMENT_PATTERN, isSafeKey } = require('./hls');

const VIEWER_COOKIE = 'r42_viewer';
const VIEWER_DAYS = 7;

function viewerToken(password, expiresAt) {
  return crypto.createHmac('sha256', `r42-viewer|${password}`).update(String(expiresAt)).digest('hex');
}

function confirmViewer(password, token) {
  if (!password) return true;
  const text = String(token || '');
  const dot = text.lastIndexOf('.');
  if (dot <= 0) return false;
  const expiresAt = Number(text.slice(0, dot));
  if (!Number.isFinite(expiresAt) || expiresAt < Date.now()) return false;
  const expected = Buffer.from(viewerToken(password, expiresAt), 'hex');
  let given;
  try {
    given = Buffer.from(text.slice(dot + 1), 'hex');
  } catch {
    return false;
  }
  return expected.length === given.length && crypto.timingSafeEqual(expected, given);
}

/**
 * HLS + player service, served on its own port (default 8080) so the panel
 * stays on 9998. Playback URLs:
 *   http://HOST:8080/hls/STREAM_KEY.m3u8    (playlist)
 *   http://HOST:8080/hls/STREAM_KEY/seg_000002.ts
 *   http://HOST:8080/?key=STREAM_KEY        (browser player)
 */
function createHlsApp({ mediaDir, hls, isPlayableKey, viewerPassword = '', publicDir, logger = console.log }) {
  const app = express();
  const root = path.resolve(mediaDir);
  const page = path.join(publicDir, 'watch.html');

  app.disable('x-powered-by');
  app.use((req, res, next) => {
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('X-Frame-Options', 'SAMEORIGIN');
    res.setHeader('Referrer-Policy', 'same-origin');
    res.setHeader(
      'Content-Security-Policy',
      "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; script-src 'self'; media-src 'self' blob:; worker-src 'self' blob:; connect-src 'self'; frame-ancestors 'self'; base-uri 'self'"
    );
    next();
  });

  const attempts = new Map();
  const limited = (req, res, next) => {
    const ip = req.ip || 'unknown';
    const now = Date.now();
    let bucket = attempts.get(ip);
    if (!bucket || bucket.reset < now) {
      bucket = { count: 0, reset: now + 10 * 60 * 1000 };
      attempts.set(ip, bucket);
    }
    bucket.count += 1;
    if (bucket.count > 30) return res.status(429).json({ error: 'too many attempts' });
    return next();
  };

  const viewerOk = (req) => {
    if (!viewerPassword) return true;
    return confirmViewer(viewerPassword, parseCookies(req.headers.cookie)[VIEWER_COOKIE]);
  };

  app.post('/api/viewer/login', limited, express.json({ limit: '4kb' }), (req, res) => {
    if (!viewerPassword) return res.json({ ok: true, required: false });
    const given = String((req.body || {}).password || '');
    const expected = Buffer.from(viewerPassword);
    const candidate = Buffer.from(given);
    const match =
      expected.length === candidate.length && crypto.timingSafeEqual(expected, candidate);
    if (!match) return res.status(401).json({ error: 'invalid password' });
    const expiresAt = Date.now() + VIEWER_DAYS * 24 * 60 * 60 * 1000;
    res.setHeader(
      'Set-Cookie',
      `${VIEWER_COOKIE}=${expiresAt}.${viewerToken(viewerPassword, expiresAt)}; Path=/; HttpOnly; SameSite=Lax; Max-Age=${VIEWER_DAYS * 86400}`
    );
    return res.json({ ok: true, required: true });
  });

  app.get('/api/status', (req, res) => {
    const key = String(req.query.key || '');
    const playable = isSafeKey(key) && isPlayableKey(key);
    // "live" means the publisher is connected, which is independent of whether
    // the on-demand muxer is running yet. "ready" means segments exist already.
    return res.json({
      live: playable && hls.isLive(key),
      ready: playable && hls.isReady(key),
      passwordRequired: Boolean(viewerPassword),
      authorized: viewerOk(req)
    });
  });

  app.get('/healthz', (req, res) => res.json({ ok: true, muxers: hls.jobs.size }));

  app.get(/^\/hls\/([A-Za-z0-9_-]{6,64})\.m3u8$/, (req, res) => {
    const key = req.params[0];
    if (!isPlayableKey(key)) return res.status(404).type('text/plain').send('stream not available');
    if (!viewerOk(req)) return res.status(401).json({ error: 'viewer password required' });
    // On-demand: the first playlist request starts the muxer if a publisher is live.
    if (!hls.ensure(key)) return res.status(404).type('text/plain').send('stream not available');
    const file = path.join(root, key, 'index.m3u8');
    if (!fs.existsSync(file)) {
      // The muxer was just started by this request. Answer with a valid, empty
      // live playlist instead of 404: players treat a missing playlist as a
      // fatal error and give up, but they keep polling an empty one until the
      // first segment exists.
      res.setHeader('Content-Type', 'application/vnd.apple.mpegurl');
      res.setHeader('Cache-Control', 'no-cache, no-store, must-revalidate');
      res.setHeader('Access-Control-Allow-Origin', '*');
      return res
        .status(200)
        .send(
          '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:' +
            (Number(hls.segmentSeconds) || 2) +
            '\n#EXT-X-MEDIA-SEQUENCE:0\n'
        );
    }
    let body;
    try {
      // Players resolve segment names against the playlist directory (/hls/),
      // so prefix them with the key to reach /hls/<key>/<segment>.ts.
      body = fs
        .readFileSync(file, 'utf8')
        .split(/\r?\n/)
        .map((line) => (SEGMENT_PATTERN.test(line.trim()) ? `${key}/${line.trim()}` : line))
        .join('\n');
    } catch (err) {
      res.setHeader('Retry-After', '1');
      return res.status(503).type('text/plain').send('playlist is being written');
    }
    res.setHeader('Content-Type', 'application/vnd.apple.mpegurl');
    res.setHeader('Cache-Control', 'no-cache, no-store, must-revalidate');
    res.setHeader('Access-Control-Allow-Origin', '*');
    return res.send(body);
  });

  app.get(/^\/hls\/([A-Za-z0-9_-]{6,64})\/([^/\\]+)$/, (req, res) => {
    const key = req.params[0];
    const name = req.params[1];
    if (!isPlayableKey(key)) return res.status(404).type('text/plain').send('stream not available');
    if (!viewerOk(req)) return res.status(401).json({ error: 'viewer password required' });
    if (!SEGMENT_PATTERN.test(name)) return res.status(404).type('text/plain').send('not found');
    hls.ensure(key); // segment fetches keep an active viewer session alive
    const file = path.join(root, key, name);
    if (!fs.existsSync(file)) return res.status(404).type('text/plain').send('segment expired');
    res.setHeader('Content-Type', 'video/mp2t');
    res.setHeader('Cache-Control', 'public, max-age=4');
    res.setHeader('Access-Control-Allow-Origin', '*');
    return res.sendFile(file);
  });

  app.use('/assets', express.static(path.join(publicDir, 'assets'), { maxAge: '1h' }));
  // Player logic changes with the server: no long-lived browser cache here.
  app.use('/js', express.static(path.join(publicDir, 'js'), { maxAge: 0, etag: true }));

  app.get('/', (req, res) => res.sendFile(page));
  app.get('/watch', (req, res) => res.sendFile(page));

  app.use((req, res) => res.status(404).type('text/plain').send('404'));
  app.use((err, req, res, next) => {
    logger(`[hls-http] ${req.method} ${req.originalUrl}: ${err.message}`);
    if (res.headersSent) return next(err);
    return res.status(500).type('text/plain').send('server error');
  });

  return app;
}

module.exports = { createHlsApp, VIEWER_COOKIE };
