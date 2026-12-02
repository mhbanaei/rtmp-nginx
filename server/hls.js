'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { spawn } = require('node:child_process');

/**
 * HLS segment manager for the local RTMP ingest.
 *
 * ffmpeg only remuxes (-c copy): no video/audio transcoding happens, so the
 * original OBS quality is preserved and CPU stays close to idle. Segments are
 * written to <mediaDir>/<streamKey>/ and served by server/hls-http.js.
 */

const SEGMENT_PATTERN = /^seg_\d{6}\.ts$/;
const KEY_PATTERN = /^[A-Za-z0-9_-]{6,64}$/;
const SWEEP_MS = 10 * 1000;
const RESTART_DELAY_MS = 2000;
const MAX_RESTARTS = 10;
// Stop muxing when nobody has fetched a playlist/segment for this long. With no
// viewer there is then no copying, no disk writes and no CPU use at all.
const DEFAULT_IDLE_MS = 20 * 1000;

function isSafeKey(value) {
  return KEY_PATTERN.test(String(value || ''));
}

class HlsManager {
  constructor({
    mediaDir,
    rtmpPort,
    app = 'live',
    ffmpeg = process.env.FFMPEG_PATH || 'ffmpeg',
    logger = console.log,
    isPublisherLive = null,
    segmentSeconds = Number(process.env.HLS_SEGMENT_SECONDS) || 2,
    playlistSize = Number(process.env.HLS_PLAYLIST_SIZE) || 6,
    idleMs = Number(process.env.HLS_IDLE_MS) || DEFAULT_IDLE_MS
  }) {
    this.mediaDir = path.resolve(mediaDir);
    this.rtmpPort = rtmpPort;
    this.app = app;
    this.ffmpeg = ffmpeg;
    this.logger = logger;
    this.isPublisherLive = isPublisherLive;
    this.segmentSeconds = segmentSeconds;
    this.playlistSize = playlistSize;
    this.idleMs = idleMs;
    this.jobs = new Map();
    this.lastAccess = new Map();

    fs.mkdirSync(this.mediaDir, { recursive: true });

    this.sweeper = setInterval(() => this.sweep(), SWEEP_MS);
    this.sweeper.unref?.();
  }

  dirFor(streamKey) {
    return path.join(this.mediaDir, streamKey);
  }

  playlistFor(streamKey) {
    return path.join(this.dirFor(streamKey), 'index.m3u8');
  }

  /** Whether a publisher is currently connected for this stream key. */
  isLive(streamKey) {
    const key = String(streamKey || '');
    if (!isSafeKey(key)) return false;
    try {
      if (typeof this.isPublisherLive === 'function') return Boolean(this.isPublisherLive(key));
    } catch {
      return false;
    }
    return this.jobs.has(key);
  }

  /** Whether the playlist exists already (the first viewer started the muxer). */
  isReady(streamKey) {
    if (!isSafeKey(streamKey)) return false;
    try {
      return fs.existsSync(this.playlistFor(streamKey));
    } catch {
      return false;
    }
  }

  /**
   * Called for every playlist/segment request. Starts the muxer on demand, so
   * playback data is only produced while somebody is actually watching.
   */
  ensure(streamKey) {
    const key = String(streamKey || '');
    if (!isSafeKey(key)) return false;
    if (this.jobs.has(key)) {
      this.lastAccess.set(key, Date.now());
      return true;
    }
    if (!this.isLive(key)) return false;
    this.logger('[hls] first viewer: starting on-demand muxer');
    return this.start(key);
  }

  start(streamKey) {
    const key = String(streamKey || '');
    if (!isSafeKey(key)) {
      this.logger('[hls] refusing to start muxer for an invalid stream key');
      return false;
    }
    if (this.jobs.has(key)) {
      this.lastAccess.set(key, Date.now());
      return true;
    }
    this.lastAccess.set(key, Date.now());

    const outDir = this.dirFor(key);
    try {
      fs.mkdirSync(outDir, { recursive: true });
    } catch (err) {
      this.logger(`[hls] cannot create ${outDir}: ${err.message}`);
      return false;
    }

    const job = { key, proc: null, startedAt: new Date().toISOString(), restarts: 0, stopped: false, timer: null };
    this.jobs.set(key, job);
    this.launch(job);
    return true;
  }

  launch(job) {
    if (job.stopped) return;
    const outDir = this.dirFor(job.key);
    try {
      fs.mkdirSync(outDir, { recursive: true });
    } catch {
      /* reported below through ffmpeg failure */
    }

    const input = `rtmp://127.0.0.1:${this.rtmpPort}/${this.app}/${job.key}`;
    const args = [
      '-hide_banner',
      '-loglevel', 'warning',
      '-nostdin',
      '-rtmp_live', 'live',
      '-i', input,
      // No transcoding: audio and video are copied bit-for-bit.
      '-c', 'copy',
      '-f', 'hls',
      '-hls_time', String(this.segmentSeconds),
      '-hls_list_size', String(this.playlistSize),
      '-hls_flags', 'delete_segments+append_list+omit_endlist+independent_segments',
      '-hls_delete_threshold', '2',
      '-hls_segment_filename', path.join(outDir, 'seg_%06d.ts'),
      this.playlistFor(job.key)
    ];

    let child;
    try {
      child = spawn(this.ffmpeg, args, { windowsHide: true, stdio: ['ignore', 'ignore', 'pipe'] });
    } catch (err) {
      this.logger(`[hls] cannot start ffmpeg: ${err.message}`);
      this.scheduleRestart(job);
      return;
    }

    job.proc = child;
    if (child.stderr) {
      child.stderr.setEncoding('utf8');
      child.stderr.on('data', (chunk) => {
        const text = String(chunk).trim();
        if (text) this.logger(`[hls] ${text.split(/\r?\n/)[0].slice(0, 200)}`);
      });
    }
    child.on('error', (err) => {
      this.logger(`[hls] ffmpeg error: ${err.message}`);
    });
    child.on('exit', (code) => {
      if (job.proc !== child) return;
      job.proc = null;
      if (job.stopped) return;
      this.logger(`[hls] muxer for a live stream exited (code ${code === null ? '?' : code}); restarting`);
      this.scheduleRestart(job);
    });
    this.logger('[hls] muxer started (remux only, no transcoding)');
  }

  scheduleRestart(job) {
    if (job.stopped || job.timer) return;
    if (job.restarts >= MAX_RESTARTS) {
      this.logger('[hls] too many muxer restarts; giving up until the next publish');
      this.stop(job.key, { keepFiles: false });
      return;
    }
    job.restarts += 1;
    job.timer = setTimeout(() => {
      job.timer = null;
      this.launch(job);
    }, RESTART_DELAY_MS);
    job.timer.unref?.();
  }

  stop(streamKey, { keepFiles = false } = {}) {
    const key = String(streamKey || '');
    const job = this.jobs.get(key);
    if (job) {
      job.stopped = true;
      if (job.timer) clearTimeout(job.timer);
      job.timer = null;
      const child = job.proc;
      job.proc = null;
      this.jobs.delete(key);
      this.lastAccess.delete(key);
      if (child) {
        try {
          child.kill();
        } catch {
          /* already gone */
        }
        // Windows may not honour a soft kill for a blocked ffmpeg process.
        setTimeout(() => {
          try {
            if (child.exitCode === null) {
              spawn('taskkill', ['/pid', String(child.pid), '/T', '/F'], {
                windowsHide: true,
                stdio: 'ignore'
              }).on('error', () => {});
            }
          } catch {
            /* already gone */
          }
        }, 1500).unref?.();
      }
    }
    if (!keepFiles) this.removeFiles(key);
  }

  removeFiles(streamKey) {
    if (!isSafeKey(streamKey)) return;
    const dir = this.dirFor(streamKey);
    try {
      fs.rmSync(dir, { recursive: true, force: true });
      this.logger('[hls] segment directory cleared');
    } catch (err) {
      this.logger(`[hls] cannot clear segments: ${err.message}`);
    }
  }

  /** Stop muxers nobody is watching, and drop leftovers from crashed sessions. */
  sweep() {
    const now = Date.now();
    for (const [key, job] of Array.from(this.jobs.entries())) {
      const seen = this.lastAccess.get(key) || Date.parse(job.startedAt) || now;
      if (now - seen < this.idleMs) continue;
      this.logger(`[hls] no viewer for ${Math.round(this.idleMs / 1000)}s: stopping muxer (no playback data generated)`);
      this.stop(key);
    }

    let entries = [];
    try {
      entries = fs.readdirSync(this.mediaDir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      if (!entry.isDirectory()) continue;
      if (this.jobs.has(entry.name)) continue;
      this.removeFiles(entry.name);
    }
  }

  shutdown() {
    clearInterval(this.sweeper);
    for (const key of Array.from(this.jobs.keys())) this.stop(key);
  }
}

module.exports = { HlsManager, SEGMENT_PATTERN, isSafeKey };
