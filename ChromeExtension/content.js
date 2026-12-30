// Draws the streamed game at the screen's own resolution, right on top of the page's video.
// Every frame is taken as soon as it is decoded and shown at the next refresh; none is held back.
// Frame generation adds one picture after each of them, twice as many in all, on screens of 120 Hz and up.
// The page's own video, sound and controls are left alone.
let picture;
let settings = { upscaling: false, frames: false };

class Picture {
  constructor(video, track) {
    this.video = video;
    this.track = track;
    this.canvas = document.createElement('canvas');
    this.canvas.ariaHidden = 'true';
    this.box = [0, 0];
    this.refresh = (now) => this.move(now);
    this.intervals = [];
    this.observer = new ResizeObserver(([entry]) => {
      const { inlineSize, blockSize } = entry.devicePixelContentBoxSize[0];
      this.place(inlineSize, blockSize);
    });
    this.observer.observe(video, { box: 'device-pixel-content-box' });
    this.run();
  }

  async run() {
    try {
      this.upscaler = await makeUpscaler(this.canvas);
      if (this.stopped) return this.upscaler.close();
      this.upscaler.device.lost.then(() => this.stop());
      this.reader = new MediaStreamTrackProcessor({ track: this.track, maxBufferSize: 1 }).readable.getReader();
      while (!this.stopped) {
        const { done, value: frame } = await this.reader.read();
        if (done) break;
        try { this.show(frame); } finally { frame.close(); }
      }
    } catch (error) {
      console.error('Upscaling:', error);
    }
    this.stop();
  }

  show(frame) {
    if (this.stopped || document.hidden || !this.video.isConnected) return;
    const [w, h] = [frame.displayWidth, frame.displayHeight];
    const [across, down] = [this.box[0] / w, this.box[1] / h];
    const fit = this.fit === 'fill' ? [across, down] : Array(2).fill(this.fit === 'cover' ? Math.max(across, down) : Math.min(across, down));
    const size = [Math.round(w * fit[0]), Math.round(h * fit[1])];
    // Nothing to enlarge in a small window.
    const upscale = settings.upscaling && size[0] > w && size[1] > h;
    if (settings.frames) this.next ??= requestAnimationFrame(this.refresh);
    this.adding = settings.frames && this.fast;
    if (!upscale && !this.adding) return this.canvas.remove();

    // When the game made this frame, on this Mac's clock. The network's unevenness is averaged out.
    const made = frame.timestamp / 1000;
    const late = performance.now() - made;
    if (this.late === undefined || Math.abs(late - this.late) > 100) this.late = late;
    else this.late += (late - this.late) * 0.05;
    const span = made - this.made;
    this.made = made;
    this.span = span;
    this.upscaler.take(frame, ...size, upscale, this.adding ? span > 5 && span < 60 : undefined);
    this.upscaler.show(0);
    if (this.adding) {
      this.upscaler.follow();
      this.fresh = true;
      this.added = false;
    }
    if (!this.canvas.isConnected) this.video.after(this.canvas);
  }

  /// At every refresh of the screen.
  move(now) {
    this.next = undefined;
    if (this.stopped || !settings.frames) return;
    this.next = requestAnimationFrame(this.refresh);
    if (this.last) this.measure(now - this.last);
    this.last = now;
    if (!this.adding || this.added) return;
    // The game's own frame gets its refresh first.
    if (this.fresh) return void (this.fresh = false);
    // Then one more, at the refresh closest to halfway to the next frame.
    if (now - this.made - this.late < (this.span - this.interval) / 2) return;
    this.added = true;
    this.upscaler.show(0.5);
  }

  /// How fast the screen is, from the shortest of its refreshes: a busy moment only makes some longer.
  measure(interval) {
    this.intervals.push(interval);
    if (this.intervals.length < 60) return;
    this.interval = this.intervals.sort((a, b) => a - b)[6];
    this.intervals = [];
    this.fast = this.interval < 1000 / 116; // 120 Hz, with room for uneven clocks
  }

  place(width, height) {
    this.box = [width, height];
    const { video } = this;
    const style = getComputedStyle(video);
    this.fit = style.objectFit;
    Object.assign(this.canvas.style, {
      position: style.position === 'fixed' ? 'fixed' : 'absolute',
      left: `${video.offsetLeft}px`, top: `${video.offsetTop}px`, width: `${video.offsetWidth}px`, height: `${video.offsetHeight}px`,
      maxWidth: 'none', maxHeight: 'none', margin: '0', zIndex: style.zIndex,
      objectFit: style.objectFit, objectPosition: style.objectPosition, pointerEvents: 'none',
    });
  }

  stop() {
    if (this.stopped) return;
    this.stopped = true;
    this.observer.disconnect();
    cancelAnimationFrame(this.next);
    this.reader?.cancel().catch(() => {});
    this.canvas.remove();
    this.upscaler?.close();
  }
}

const isOn = () => settings.upscaling || settings.frames;

function start(video) {
  const track = video.srcObject instanceof MediaStream && video.srcObject.getVideoTracks()[0];
  if (!isOn() || !track || (picture && !picture.stopped && picture.video === video && picture.track === track)) return;
  picture?.stop();
  picture = new Picture(video, track);
}

function change(to) {
  settings = to;
  if (isOn()) document.querySelectorAll('video').forEach(start);
  else picture?.stop();
}

document.addEventListener('playing', (event) => { if (event.target instanceof HTMLVideoElement) start(event.target); }, true);
const load = () => chrome.storage.local.get({ upscaling: true, frames: true }).then(change);
chrome.storage.onChanged.addListener(load);
load();
