#!/usr/bin/env node
'use strict';

const fs = require('fs');
const path = require('path');
const os = require('os');
const { spawn } = require('child_process');

// ---------- Config ----------
const SCRIPT_DIR = __dirname;
const CAPTURE_SWIFT = path.join(SCRIPT_DIR, 'capture.swift');
const ROOT = path.join(os.homedir(), 'Recordings');
const FFMPEG_CANDIDATES = ['/opt/homebrew/bin/ffmpeg', '/usr/local/bin/ffmpeg', 'ffmpeg'];
const FFMPEG_BIN = FFMPEG_CANDIDATES.find(p => p === 'ffmpeg' || fs.existsSync(p)) || 'ffmpeg';

const BACKOFF_MS = [1000, 2000, 5000, 10000, 15000, 30000];
const STABILITY_RESET_MS = 60_000;
const SHUTDOWN_FINALIZE_MS = 10_000;
const SHUTDOWN_HARD_KILL_MS = 20_000;

// ---------- Day directory ----------
const today = new Date();
const dayStr = `${today.getFullYear()}-${String(today.getMonth()+1).padStart(2,'0')}-${String(today.getDate()).padStart(2,'0')}`;
const dayDir = path.join(ROOT, dayStr);
fs.mkdirSync(dayDir, { recursive: true });

const supervisorLogPath = path.join(dayDir, 'supervisor.log');
const captureLogPath    = path.join(dayDir, 'capture.log');
const ffmpegLogPath     = path.join(dayDir, 'ffmpeg.log');
const supervisorLog = fs.createWriteStream(supervisorLogPath, { flags: 'a' });
const captureLog    = fs.createWriteStream(captureLogPath,    { flags: 'a' });
const ffmpegLog     = fs.createWriteStream(ffmpegLogPath,     { flags: 'a' });

function log(msg) {
    const line = `[${new Date().toISOString()}] ${msg}\n`;
    process.stderr.write(line);
    // Only write to file if it hasn't been closed/destroyed
    if (supervisorLog && !supervisorLog.destroyed && supervisorLog.writable) {
        try { supervisorLog.write(line); } catch (e) {}
    }
}

// ---------- Pipeline state ----------
// We treat (swift + ffmpeg) as a single pipeline. If either dies, we tear down
// the whole pair and respawn together. This eliminates pipe-rebinding bugs.
let pipeline = null;            // { swift, ffmpeg, ffmpegOutPath, generation, dead }
let generation = 0;
let restartTimer = null;
let consecutiveFailures = 0;
let lastSuccessAt = 0;
let shuttingDown = false;

function nextPartPath() {
    let i = 0;
    while (true) {
        i += 1;
        const p = path.join(dayDir, `work_recording_part${String(i).padStart(3,'0')}.mp4`);
        if (!fs.existsSync(p)) return p;
    }
}

function spawnPipeline() {
    if (shuttingDown) return;
    generation += 1;
    const gen = generation;
    const outPath = nextPartPath();

    log(`[gen ${gen}] Spawning pipeline -> ${outPath}`);
    ffmpegLog.write(`\n===== [gen ${gen}] ffmpeg start ${new Date().toISOString()} -> ${outPath} =====\n`);
    captureLog.write(`\n===== [gen ${gen}] capture start ${new Date().toISOString()} =====\n`);

    const ffmpegArgs = [
        '-y',
        '-f', 'image2pipe',
        '-vcodec', 'mjpeg',
        '-framerate', '0.2',
        '-i', 'pipe:0',
        '-c:v', 'hevc_videotoolbox',
        '-tag:v', 'hvc1',
        '-q:v', '50', // quality/size ratio - 0=bad quality, 100=good quality
        '-movflags', 'frag_keyframe+empty_moov+default_base_moof',
        '-g', `${(12*5)}`, // keyframe every 5 min
        '-nostats',
        outPath,
    ];

    // ffmpeg -i "input" -c:v libx265 -crf 41 -maxrate 30K -bufsize 60K -tag:v hvc1 -movflags frag_keyframe+empty_moov+default_base_moof -g 360 "output"

    const ffmpeg = spawn(FFMPEG_BIN, ffmpegArgs, { stdio: ['pipe', 'pipe', 'pipe'] });
    ffmpeg.stdout.on('data', d => ffmpegLog.write(d));
    ffmpeg.stderr.on('data', d => ffmpegLog.write(d));
    ffmpeg.stdin.on('error', err => log(`[gen ${gen}] ffmpeg stdin error: ${err.code || err.message}`));

    const swift = spawn('swift', [CAPTURE_SWIFT], { stdio: ['ignore', 'pipe', 'pipe'] });
    swift.stderr.on('data', d => captureLog.write(d));
    swift.stdout.on('error', err => log(`[gen ${gen}] swift stdout error: ${err.code || err.message}`));

    swift.stdout.pipe(ffmpeg.stdin, { end: true });

    const p = {
        swift, ffmpeg, outPath, gen,
        teardownStarted: false,
        restartScheduled: false,
        watchdog: null,
    };
    pipeline = p;

    const teardownAndRestart = (reason) => {
        if (p.restartScheduled) return;
        p.restartScheduled = true;
        if (p.watchdog) { clearTimeout(p.watchdog); p.watchdog = null; }

        log(`[gen ${gen}] Tearing down pipeline (reason: ${reason})`);

        // Make sure both children are dead before scheduling restart
        const ensureDead = (child, name) => {
            return new Promise(resolve => {
                if (child.exitCode !== null || child.signalCode !== null) return resolve();
                let killed = false;
                const onDone = () => { if (!killed) { killed = true; resolve(); } };
                child.once('exit', onDone);
                try { child.kill('SIGTERM'); } catch {}
                setTimeout(() => {
                    if (child.exitCode === null && child.signalCode === null) {
                        log(`[gen ${gen}] ${name} not exiting, SIGKILL`);
                        try { child.kill('SIGKILL'); } catch {}
                    }
                }, 5000);
                setTimeout(onDone, 10000); // hard timeout
            });
        };

        Promise.all([
            ensureDead(swift, 'swift'),
            ensureDead(ffmpeg, 'ffmpeg'),
        ]).then(() => {
            log(`[gen ${gen}] Pipeline torn down. Scheduling restart.`);
            scheduleRestart();
        });
    };

    const onExit = (who) => (code, signal) => {
        log(`[gen ${gen}] ${who} exited code=${code} signal=${signal}`);
        if (p.teardownStarted) return;
        p.teardownStarted = true;
        teardownAndRestart(`${who} exited`);
    };

    swift.on('exit',  onExit('swift'));
    ffmpeg.on('exit', onExit('ffmpeg'));
    swift.on('error', err => {
        log(`[gen ${gen}] swift spawn error: ${err.message}`);
        if (!p.teardownStarted) { p.teardownStarted = true; teardownAndRestart('swift spawn error'); }
    });
    ffmpeg.on('error', err => {
        log(`[gen ${gen}] ffmpeg spawn error: ${err.message}`);
        if (!p.teardownStarted) { p.teardownStarted = true; teardownAndRestart('ffmpeg spawn error'); }
    });

    // Watchdog: if mp4 file doesn't grow for 12 min, the pipeline is stuck. Restart.
    let lastSize = 0;
    let lastGrowAt = Date.now();
    const watchdog = setInterval(() => {
        if (p.teardownStarted) { clearInterval(watchdog); return; }
        try {
            const st = fs.statSync(outPath);
            if (st.size > lastSize) {
                lastSize = st.size;
                lastGrowAt = Date.now();
            } else if (Date.now() - lastGrowAt > 12*60_000) {
                // No growth for 12 min - file grows at least every ~5 min at 0.2fps 5 min keyframe
                log(`[gen ${gen}] WATCHDOG: ${outPath} not growing for 12 min, restarting pipeline`);
                clearInterval(watchdog);
                if (!p.teardownStarted) { p.teardownStarted = true; teardownAndRestart('watchdog: no growth'); }
            }
        } catch (e) {
            // file doesn't exist yet, ok
        }
    }, 30_000);
    p.watchdog = watchdog;

    // Reset failure count after 60s of stable life
    setTimeout(() => {
        if (pipeline && pipeline.gen === gen && !pipeline.teardownStarted) {
            consecutiveFailures = 0;
        }
    }, 60_000).unref();
}

function scheduleRestart() {
    if (shuttingDown) {
        finalizeShutdown();
        return;
    }
    if (restartTimer) return;
    const idx = Math.min(consecutiveFailures, BACKOFF_MS.length - 1);
    const delay = BACKOFF_MS[idx];
    consecutiveFailures += 1;
    log(`Pipeline down. Restart in ${delay} ms (failure #${consecutiveFailures})`);
    restartTimer = setTimeout(() => {
        restartTimer = null;
        pipeline = null;
        spawnPipeline();
    }, delay);
}

// ---------- Shutdown ----------
let shutdownDeadline = 0;

function shutdown(signal) {
    if (shuttingDown) return;
    shuttingDown = true;
    log(`Received ${signal}. Graceful shutdown...`);

    if (restartTimer) { clearTimeout(restartTimer); restartTimer = null; }

    if (!pipeline || pipeline.dead) {
        finalizeShutdown();
        return;
    }

    // Kill swift first => ffmpeg gets EOF => mp4 finalizes
    try { pipeline.swift.kill('SIGTERM'); } catch {}

    shutdownDeadline = Date.now() + SHUTDOWN_FINALIZE_MS;
    const tick = setInterval(() => {
        if (!pipeline || pipeline.dead ||
            (pipeline.swift.exitCode !== null && pipeline.ffmpeg.exitCode !== null)) {
            clearInterval(tick);
            finalizeShutdown();
            return;
        }
        if (Date.now() > shutdownDeadline) {
            log('ffmpeg taking too long to finalize, sending SIGTERM');
            try { pipeline.ffmpeg.kill('SIGTERM'); } catch {}
        }
        if (Date.now() > shutdownDeadline + 5000) {
            log('Force kill');
            try { pipeline.ffmpeg.kill('SIGKILL'); } catch {}
            try { pipeline.swift.kill('SIGKILL'); } catch {}
        }
    }, 500);
    setTimeout(() => {
        clearInterval(tick);
        finalizeShutdown();
    }, SHUTDOWN_HARD_KILL_MS).unref();
}

let finalizing = false;
function finalizeShutdown() {
    if (finalizing) return;
    finalizing = true;
    
    log('Pipeline stopped. Exiting.');
    
    // Safety net: Force exit after 2 seconds no matter what
    setTimeout(() => process.exit(0), 2000);

    let pending = 3;
    const done = () => { if (--pending <= 0) process.exit(0); };
    
    // Safely close logs
    try { if (!supervisorLog.destroyed) supervisorLog.end(done); else done(); } catch(e) { done(); }
    try { if (!captureLog.destroyed) captureLog.end(done); else done(); } catch(e) { done(); }
    try { if (!ffmpegLog.destroyed) ffmpegLog.end(done); else done(); } catch(e) { done(); }
}

process.on('SIGINT',  () => shutdown('SIGINT'));
process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGHUP',  () => shutdown('SIGHUP'));
process.on('uncaughtException',  err => log(`uncaughtException: ${err.stack || err.message}`));
process.on('unhandledRejection', err => log(`unhandledRejection: ${err}`));

// ---------- Go ----------
log(`record-day starting. Day dir: ${dayDir}`);
log(`ffmpeg: ${FFMPEG_BIN}`);
log(`capture: ${CAPTURE_SWIFT}`);
spawnPipeline();
