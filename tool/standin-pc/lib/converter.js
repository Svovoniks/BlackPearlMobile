// Converts the `--video` while the phone watches, as BlackPearl's StreamConverter does: ffmpeg runs from the piece the
// phone asks for, with the arguments BlackPearl gives it (src/BlackPearl.Core/StreamQuality.cs, ConversionArguments),
// and its transport stream is cut into 4-second pieces at the keyframes forced at each piece's start. A piece still
// converting is waited for up to 5 seconds, then answered `busy`, so the phone asks again.
import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';

export const segmentMs = 4000;
// As StreamConverter: a piece this close ahead of the running conversion is waited for; one further away restarts it
// there. Conversion stops this far past the furthest piece asked for.
const nearSegments = 10;
const aheadSegments = 75;
const answerMs = 5000;
// While others wait elsewhere, a run that still has waiters of its own yields after this many pieces.
const sliceSegments = 8;
// Every converted timestamp is the video's own plus this (StreamQuality.TimestampOffsetSeconds).
const timestampOffset = 10;

/** BlackPearl's qualities: height and the most an H.264 picture takes, in kbps. */
export const qualities = { '1080p': { height: 1080, kbps: 5000 }, '720p': { height: 720, kbps: 2800 }, '480p': { height: 480, kbps: 1400 } };

/** The encoder arguments BlackPearl gives ffmpeg (StreamQuality.EncoderArguments), for the encoders this tool knows. */
export function encoderArguments(encoder, kbps) {
  const rate = `${kbps}k`;
  const above = `${kbps + 1}k`;
  const shared = ['-g', '100000', '-bufsize', `${kbps * 2}k`];
  switch (encoder) {
    case 'h264_nvenc':
      return ['-c:v', encoder, '-preset', 'p4', '-rc', 'vbr', '-cq', '24', '-b:v', '0', '-maxrate', rate, '-no-scenecut', '1', '-forced-idr', '1', ...shared];
    case 'h264_qsv':
      return ['-c:v', encoder, '-preset', 'fast', '-global_quality', '24', '-b:v', rate, '-maxrate', above, '-forced_idr', '1', ...shared];
    case 'h264_amf':
      return ['-c:v', encoder, '-rc', 'vbr_peak', '-b:v', rate, '-maxrate', rate, '-forced_idr', '1', ...shared];
    default:
      return ['-c:v', 'libx264', '-preset', 'veryfast', '-crf', '22', '-maxrate', rate, '-sc_threshold', '0', '-keyint_min', '100000', ...shared];
  }
}

const number = (value) => String(Math.round(value * 1e6) / 1e6);

/** Cuts ffmpeg's transport stream into pieces, as BlackPearl's TransportSegmenter. */
class Segmenter {
  constructor(originSeconds, sound = false) {
    this.origin = originSeconds;
    // Sound alone: every audio frame can start a piece.
    this.sound = sound;
    this.carry = Buffer.alloc(0);
    this.tables = Buffer.alloc(188 * 2);
    this.association = false;
    this.map = false;
    this.current = null;
    this.index = -1;
  }

  feed(data, completed) {
    let bytes = this.carry.length > 0 ? Buffer.concat([this.carry, data]) : data;
    let at = 0;
    for (; at + 188 <= bytes.length; at += 188) this.accept(bytes.subarray(at, at + 188), completed);
    this.carry = Buffer.from(bytes.subarray(at));
  }

  finish(completed) {
    if (this.current && this.current.length > 0) completed(this.index, Buffer.concat(this.current));
    this.current = null;
  }

  accept(packet, completed) {
    if (packet[0] !== 0x47) throw new Error('The converted stream is not a transport stream.');
    const pid = ((packet[1] & 0x1f) << 8) | packet[2];
    if (pid === 0) {
      packet.copy(this.tables, 0);
      this.association = true;
    } else if (pid === 0x1000) {
      packet.copy(this.tables, 188);
      this.map = true;
    } else if (pid === 0x100) {
      const frame = Segmenter.frame(packet);
      if (frame) {
        const index = Math.floor(((frame.timestamp / 90000 - timestampOffset - this.origin) * 1000) / segmentMs + 0.0001);
        if ((frame.keyframe || this.sound) && (index > this.index || this.current === null)) {
          if (this.current && this.current.length > 0) completed(this.index, Buffer.concat(this.current));
          this.index = Math.max(index, 0);
          this.current = [];
          if (this.association && this.map) this.current.push(Buffer.from(this.tables));
        }
      }
    }
    this.current?.push(Buffer.from(packet));
  }

  static frame(packet) {
    if ((packet[1] & 0x40) === 0) return null;
    const adaptation = (packet[3] & 0x20) !== 0;
    const start = adaptation ? 5 + packet[4] : 4;
    if (start + 14 > 188 || packet[start] !== 0 || packet[start + 1] !== 0 || packet[start + 2] !== 1 || (packet[start + 7] & 0x80) === 0) return null;
    const keyframe = adaptation && packet[4] !== 0 && (packet[5] & 0x40) !== 0;
    const b = packet.subarray(start + 9, start + 14);
    const timestamp = ((b[0] >> 1) & 7) * 2 ** 30 + b[1] * 2 ** 22 + (b[2] >> 1) * 2 ** 15 + b[3] * 2 ** 7 + (b[4] >> 1);
    return { timestamp, keyframe };
  }
}

/** One conversion of the video at one quality, made while the phone reads it. */
export class Converter {
  /**
   * @param {object} options
   * @param {string} options.ffmpeg
   * @param {string} options.path the video
   * @param {number} options.durationMs
   * @param {number} options.originSeconds where the video's timestamps start
   * @param {number} options.sourceHeight
   * @param {string} options.quality `1080p`, `720p` or `480p`, or `sound` for the sound alone (Sound on the phone)
   * @param {string} options.encoder
   * @param {(event: string, fields?: object) => void} options.log
   */
  constructor({ ffmpeg, path, durationMs, originSeconds = 0, sourceHeight, quality, encoder, log }) {
    this.ffmpeg = ffmpeg;
    this.path = path;
    this.durationMs = durationMs;
    this.origin = originSeconds;
    this.sound = quality === 'sound';
    const shape = qualities[quality] ?? qualities['480p'];
    this.height = Math.floor(Math.min(shape.height, sourceHeight || shape.height) / 2) * 2;
    this.kbps = shape.kbps;
    this.quality = quality;
    this.encoder = encoder;
    this.log = log;
    this.id = randomBytes(16).toString('hex');
    this.segments = Math.ceil(durationMs / segmentMs);
    /** index → Buffer */
    this.store = new Map();
    /** index → [resolve] */
    this.waiters = new Map();
    this.run = null;
    this.demand = 0;
    this.disposed = false;
  }

  /** The piece at `index`, waiting up to 5 s for it; null when it isn't ready by then. */
  async piece(index) {
    if (this.disposed) throw new Error('The conversion was stopped.');
    if (this.store.has(index)) return this.store.get(index);
    this.demand = Math.max(this.demand, index);
    // As StreamConverter.LengthAsync: a far piece restarts the run there unless others wait for what it converts now.
    if (!this.run) this.start(index);
    else if ((index < this.run.next || index > this.run.next + nearSegments) && !this.busy(this.run)) this.start(index);
    this.run?.resume();
    return await new Promise((resolve) => {
      const list = this.waiters.get(index) ?? [];
      this.waiters.set(index, list);
      const done = (piece) => {
        clearTimeout(timer);
        resolve(piece);
      };
      list.push(done);
      const timer = setTimeout(() => {
        const left = (this.waiters.get(index) ?? []).filter((each) => each !== done);
        if (left.length > 0) this.waiters.set(index, left);
        else this.waiters.delete(index);
        resolve(null);
        // Nobody is left waiting for what the run converts: one waiting elsewhere gets it now.
        if (!this.disposed && this.run && !this.busy(this.run)) {
          const other = this.elsewhere(this.run);
          if (other !== null) this.start(other);
        }
      }, answerMs);
    });
  }

  busy(run) {
    return [...this.waiters.keys()].some((index) => index >= run.next && index <= run.next + nearSegments);
  }

  elsewhere(run) {
    const far = [...this.waiters.keys()].filter((index) => (index < run.next || index > run.next + nearSegments) && !this.store.has(index));
    return far.length > 0 ? Math.min(...far) : null;
  }

  arguments(first) {
    const seconds = segmentMs / 1000;
    const args = ['-hide_banner', '-nostdin', '-loglevel', 'error'];
    if (first > 0) args.push('-ss', number(first * seconds));
    if (this.sound) {
      // As StreamQuality.ConversionArguments with Sound: the first audio track alone, as AAC.
      args.push('-copyts', '-i', this.path, '-map', '0:a:0', '-vn', '-sn', '-dn', '-c:a', 'aac', '-b:a', '160k', '-ac', '2', '-ar', '48000');
      args.push('-output_ts_offset', String(timestampOffset), '-muxdelay', '0', '-muxpreload', '0', '-mpegts_flags', '+resend_headers', '-flush_packets', '1', '-f', 'mpegts', 'pipe:1');
      return args;
    }
    const filter = `[0:v:0]scale=-2:${this.height}:flags=bicubic,scale=trunc(ih*dar/2+0.5)*2:ih:flags=bicubic,setsar=1,format=yuv420p[out]`;
    args.push('-copyts', '-i', this.path, '-filter_complex', filter, '-map', '[out]');
    args.push('-map', '0:a:0', '-c:a', 'aac', '-b:a', '160k', '-ac', '2', '-ar', '48000', '-sn', '-dn');
    args.push(...encoderArguments(this.encoder, this.kbps));
    const cell = `floor((t-${number(this.origin)})/${number(seconds)}+0.0001)`;
    args.push('-force_key_frames', `expr:isnan(prev_forced_t)+gt(${cell},${cell.replace('(t-', '(prev_forced_t-')})`);
    args.push('-output_ts_offset', String(timestampOffset), '-muxdelay', '0', '-muxpreload', '0', '-mpegts_flags', '+resend_headers', '-flush_packets', '1', '-f', 'mpegts', 'pipe:1');
    return args;
  }

  start(first) {
    this.stop();
    const started = Date.now();
    const process = spawn(this.ffmpeg, this.arguments(first), { stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true });
    const segmenter = new Segmenter(this.origin, this.sound);
    const run = {
      next: first,
      produced: 0,
      process,
      paused: false,
      resume: () => {
        if (run.paused && run.next <= this.demand + aheadSegments) {
          run.paused = false;
          process.stdout.resume();
        }
      },
    };
    this.run = run;
    this.log('convert', { stream: this.id.slice(0, 8), quality: this.quality, from: first, encoder: this.encoder });
    let errors = '';
    process.stderr.on('data', (data) => (errors = (errors + data).slice(-2000)));
    const completed = (index, piece) => {
      if (this.run !== run || index < run.next || index >= this.segments) return;
      if (index === first && run.next === first) this.log('first piece', { stream: this.id.slice(0, 8), index, ms: Date.now() - started, bytes: piece.length });
      this.store.set(index, piece);
      run.next = index + 1;
      run.produced++;
      for (const [waited, list] of [...this.waiters]) {
        if (!this.store.has(waited)) continue;
        this.waiters.delete(waited);
        for (const done of list) done(this.store.get(waited));
      }
      const other = this.elsewhere(run);
      if (run.next >= this.segments || this.store.has(run.next)) {
        this.stop();
        const wanted = [...this.waiters.keys()].filter((key) => !this.store.has(key)).sort((a, b) => a - b)[0];
        if (wanted !== undefined) this.start(wanted);
      } else if (other !== null && (!this.busy(run) || run.produced >= sliceSegments)) {
        this.start(other);
      } else if (run.next > this.demand + aheadSegments) {
        run.paused = true;
        process.stdout.pause();
      }
    };
    process.stdout.on('data', (data) => {
      if (this.run !== run) return;
      try {
        segmenter.feed(data, completed);
      } catch (error) {
        this.log('convert failed', { error: error.message });
        this.stop();
      }
    });
    process.on('close', (code) => {
      if (this.run !== run) return;
      if (code === 0) segmenter.finish(completed);
      else this.log('convert stopped', { code, error: errors.trim().split('\n').slice(-3).join(' | ') });
      if (this.run === run) this.run = null;
    });
    process.on('error', (error) => this.log('convert failed', { error: error.message }));
  }

  stop() {
    const run = this.run;
    if (!run) return;
    this.run = null;
    try {
      run.process.kill();
    } catch {
      // Already gone.
    }
  }

  dispose() {
    if (this.disposed) return;
    this.disposed = true;
    this.stop();
    for (const list of this.waiters.values()) for (const done of list) done(null);
    this.waiters.clear();
    this.store.clear();
  }
}

/** The video's first timestamp, height and duration, from ffprobe beside `ffmpeg`. */
export async function probe(ffmpeg, path) {
  const ffprobe = ffmpeg.replace(/ffmpeg(\.exe)?$/i, (_, exe) => `ffprobe${exe ?? ''}`);
  const output = await new Promise((resolve, reject) => {
    const child = spawn(ffprobe, ['-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=height,start_time:format=duration', '-of', 'json', path], { windowsHide: true });
    let text = '';
    child.stdout.on('data', (data) => (text += data));
    child.on('error', reject);
    child.on('close', (code) => (code === 0 ? resolve(text) : reject(new Error(`ffprobe exited with ${code}`))));
  });
  const json = JSON.parse(output);
  const stream = json.streams?.[0] ?? {};
  return { height: Number(stream.height) || 1080, originSeconds: Number(stream.start_time) || 0, durationMs: Math.round(Number(json.format?.duration) * 1000) || null };
}
