import RFB from './core/rfb.js';
import { initLogging } from './core/util/logging.js';

initLogging('warn');

const viewportEl = document.getElementById('viewport');
const screenEl = document.getElementById('screen');
const touchEl = document.getElementById('touch');

let rfb = null;
let channel = null;
let frameTimeoutTimer = null;
let viewportRefreshTimer = null;
let nextUpdateTimer = null;

let firstFramePainted = false;
let connected = false;
let rxBytesTotal = 0;
let rxChunksTotal = 0;
let frameCount = 0;
let clickCount = 0;
let reqCount = 0;
let lastProgressBucket = -1;

// Desktop geometry & GPU-accelerated zoom/pan state
let fbWidth = 1280;
let fbHeight = 800;
let zoom = 1;
let panX = 0;
let panY = 0;
let geometry = null;
let viewOnly = false;
let dragMode = false;
let lastPoint = { x: 0, y: 0 };
let mouseMask = 0;

// Frame pacing (max 15 FPS, waits for async JPEG decode/paint before requesting next)
const TARGET_FPS = 15;
let lastUpdateAt = 0;
let refreshInFlight = false;
let queuedIncremental = null;
let lastViewportKey = '';

function logNative(level, msg) {
  try {
    if (window.VncBridge && typeof window.VncBridge.onLog === 'function') {
      window.VncBridge.onLog(level, String(msg));
    }
  } catch (_) {}
}

window.addEventListener('error', (e) => {
  logNative('E', `window.error: ${e.message || e} @ ${e.filename || ''}:${e.lineno || 0}`);
});
window.addEventListener('unhandledrejection', (e) => {
  logNative('E', `unhandledrejection: ${e.reason && e.reason.message ? e.reason.message : e.reason}`);
});

function b64ToBytes(b64) {
  const bin = atob(b64);
  const len = bin.length;
  const out = new Uint8Array(len);
  for (let i = 0; i < len; i++) {
    out[i] = bin.charCodeAt(i);
  }
  return out;
}

function bytesToB64(input) {
  let bytes;
  if (input instanceof ArrayBuffer) {
    bytes = new Uint8Array(input);
  } else if (ArrayBuffer.isView(input)) {
    bytes = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
  } else {
    return '';
  }
  const chunk = 0x8000;
  let bin = '';
  for (let i = 0; i < bytes.length; i += chunk) {
    bin += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
  }
  return btoa(bin);
}

// --- Viewport Geometry & Visible-Rect Calculation ---

function computeGeometry() {
  const vw = viewportEl.clientWidth;
  const vh = viewportEl.clientHeight;
  if (!vw || !vh || !fbWidth || !fbHeight) return null;

  const fitScale = Math.min(vw / fbWidth, vh / fbHeight);
  const scale = fitScale * zoom;
  const scaledW = fbWidth * scale;
  const scaledH = fbHeight * scale;

  let left, top;
  if (scaledW <= vw) {
    panX = 0;
    left = (vw - scaledW) / 2;
  } else {
    const minLeft = vw - scaledW;
    left = Math.max(minLeft, Math.min(0, panX));
    panX = left;
  }

  if (scaledH <= vh) {
    panY = 0;
    top = (vh - scaledH) / 2;
  } else {
    const minTop = vh - scaledH;
    top = Math.max(minTop, Math.min(0, panY));
    panY = top;
  }

  // Visible sub-rectangle in Mac framebuffer coordinates
  const rx = Math.max(0, Math.floor((0 - left) / scale));
  const ry = Math.max(0, Math.floor((0 - top) / scale));
  const rx2 = Math.min(fbWidth, Math.ceil((vw - left) / scale));
  const ry2 = Math.min(fbHeight, Math.ceil((vh - top) / scale));
  const rect = {
    x: rx,
    y: ry,
    width: Math.max(1, rx2 - rx),
    height: Math.max(1, ry2 - ry),
  };

  return { scale, fitScale, left, top, rect };
}

function layoutViewport(scheduleRefresh = true) {
  const g = computeGeometry();
  if (!g) return;
  geometry = g;
  screenEl.style.width = `${fbWidth}px`;
  screenEl.style.height = `${fbHeight}px`;
  screenEl.style.transform = `translate(${g.left}px, ${g.top}px) scale(${g.scale})`;

  if (scheduleRefresh && connected && firstFramePainted) {
    const key = `${g.rect.x},${g.rect.y},${g.rect.width},${g.rect.height}`;
    if (key !== lastViewportKey) {
      clearTimeout(viewportRefreshTimer);
      viewportRefreshTimer = setTimeout(() => {
        if (connected) requestFrame(false);
      }, 90);
    }
  }
}

function clientToMacPoint(clientX, clientY, clampOutside = false) {
  if (!geometry) return null;
  const bounds = viewportEl.getBoundingClientRect();
  const vx = clientX - bounds.left;
  const vy = clientY - bounds.top;
  let mx = (vx - geometry.left) / geometry.scale;
  let my = (vy - geometry.top) / geometry.scale;
  if (!clampOutside && (mx < 0 || my < 0 || mx > fbWidth || my > fbHeight)) {
    return null;
  }
  mx = Math.max(0, Math.min(fbWidth - 1, Math.round(mx)));
  my = Math.max(0, Math.min(fbHeight - 1, Math.round(my)));
  return { x: mx, y: my };
}

function zoomAround(baseGeo, nextZoom, anchorX, anchorY, targetX, targetY) {
  const nextScale = baseGeo.fitScale * nextZoom;
  const srcX = (anchorX - baseGeo.left) / baseGeo.scale;
  const srcY = (anchorY - baseGeo.top) / baseGeo.scale;
  panX = targetX - srcX * nextScale;
  panY = targetY - srcY * nextScale;
  zoom = nextZoom;
  layoutViewport(true);
}

// --- Frame Pacing & Raw RFB Pointer/Update Helpers ---

function sendRawBytes(bytes) {
  if (!channel || channel.readyState !== WebSocket.OPEN) return;
  channel.sendDirect(bytes);
}

function sendPointer(pt, mask) {
  if (!connected || viewOnly || !pt) return;
  lastPoint = pt;
  sendRawBytes(new Uint8Array([
    5,
    mask & 0xff,
    (pt.x >> 8) & 0xff,
    pt.x & 0xff,
    (pt.y >> 8) & 0xff,
    pt.y & 0xff,
  ]));
}

function sendClick(clientX, clientY, right = false) {
  const pt = clientToMacPoint(clientX, clientY, false);
  if (!pt) {
    logNative('W', `tap ignored outside desktop (${Math.round(clientX)},${Math.round(clientY)})`);
    return;
  }
  clickCount += 1;
  if (clickCount <= 5) {
    logNative('I', `tap #${clickCount} (${pt.x},${pt.y}) right=${right}`);
  }
  sendPointer(pt, right ? 4 : 1);
  sendPointer(pt, 0);
}

function sendScroll(dx, dy) {
  if (!connected || viewOnly) return;
  const axes = [
    [dy, 8, 16],
    [dx, 32, 64],
  ];
  for (const [delta, pos, neg] of axes) {
    const steps = Math.min(8, Math.ceil(Math.abs(delta) / 28));
    for (let i = 0; i < steps; i++) {
      sendPointer(lastPoint, delta > 0 ? pos : neg);
      sendPointer(lastPoint, 0);
    }
  }
}

function requestFrame(incremental) {
  if (!connected || !channel || channel.readyState !== WebSocket.OPEN) return;
  if (refreshInFlight) {
    queuedIncremental = (queuedIncremental === null ? true : queuedIncremental) && incremental;
    return;
  }
  clearTimeout(nextUpdateTimer);
  nextUpdateTimer = null;

  const now = performance.now();
  const minInterval = 1000 / TARGET_FPS;
  const delay = minInterval - (now - lastUpdateAt);
  if (incremental && delay > 0) {
    nextUpdateTimer = setTimeout(() => {
      nextUpdateTimer = null;
      requestFrame(true);
    }, delay);
    return;
  }

  lastUpdateAt = now;
  const r = geometry ? geometry.rect : { x: 0, y: 0, width: fbWidth, height: fbHeight };
  lastViewportKey = `${r.x},${r.y},${r.width},${r.height}`;
  const pkt = new Uint8Array(10);
  const view = new DataView(pkt.buffer);
  pkt[0] = 3; // FramebufferUpdateRequest
  pkt[1] = incremental ? 1 : 0;
  view.setUint16(2, r.x);
  view.setUint16(4, r.y);
  view.setUint16(6, r.width);
  view.setUint16(8, r.height);
  // Only block on non-incremental full refreshes; an idle incremental wait
  // must allow pan/zoom full refreshes to wake the server immediately.
  if (!incremental) {
    refreshInFlight = true;
  }
  reqCount += 1;
  if (reqCount <= 5) {
    logNative('I', `req #${reqCount} inc=${incremental ? 1 : 0} rect=${r.x},${r.y},${r.width}x${r.height}`);
  }
  sendRawBytes(pkt);
}

function onFrameRendered() {
  refreshInFlight = false;
  frameCount += 1;
  if (!firstFramePainted) {
    firstFramePainted = true;
    clearTimeout(frameTimeoutTimer);
    frameTimeoutTimer = null;
    layoutViewport(false);
    logNative('I', `first frame painted canvas=${fbWidth}x${fbHeight} rx=${rxBytesTotal}B chunks=${rxChunksTotal}`);
    notifyStatus('connected', `${fbWidth}×${fbHeight}`);
  } else if (frameCount <= 5 || frameCount % 30 === 0) {
    logNative('I', `frame #${frameCount} painted rx=${rxBytesTotal}B chunks=${rxChunksTotal}`);
  }
  const next = queuedIncremental;
  queuedIncremental = null;
  requestFrame(next === null ? true : next);
}

// --- NativeBridgeChannel & StreamingRfb Subclass ---

class NativeBridgeChannel {
  constructor() {
    this.binaryType = 'arraybuffer';
    this.protocol = '';
    this.readyState = WebSocket.CONNECTING;
    this.onopen = null;
    this.onmessage = null;
    this.onerror = null;
    this.onclose = null;
    this._postInit = false;
  }

  send(data) {
    if (this.readyState !== WebSocket.OPEN) return;
    const u8 = data instanceof ArrayBuffer
      ? new Uint8Array(data)
      : new Uint8Array(data.buffer, data.byteOffset, data.byteLength);

    // Intercept noVNC's automatic FramebufferUpdateRequest after connect so our
    // viewport-aware frame pacer owns all update requests (prevents duplicate full frames).
    if (this._postInit && u8.length === 10 && u8[0] === 3) {
      return;
    }

    this.sendDirect(u8);
  }

  sendDirect(data) {
    if (this.readyState !== WebSocket.OPEN) return;
    const b64 = bytesToB64(data);
    if (b64 && window.VncBridge) {
      window.VncBridge.sendBase64(b64);
    }
  }

  close() {
    if (this.readyState === WebSocket.CLOSED) return;
    this.readyState = WebSocket.CLOSED;
    if (window.VncBridge) {
      window.VncBridge.requestClose();
    }
    if (typeof this.onclose === 'function') {
      this.onclose({ code: 1000, reason: 'closed', wasClean: true });
    }
  }

  _deliverOpen() {
    this.readyState = WebSocket.OPEN;
    logNative('I', 'channel open');
    if (typeof this.onopen === 'function') {
      this.onopen({});
    }
  }

  _deliverData(b64) {
    if (this.readyState !== WebSocket.OPEN) return;
    const bytes = b64ToBytes(b64);
    rxBytesTotal += bytes.length;
    rxChunksTotal += 1;
    if (!firstFramePainted) {
      const kb = Math.floor(rxBytesTotal / 1024);
      const bucket = Math.floor(kb / 32);
      if (bucket !== lastProgressBucket && kb >= 8) {
        lastProgressBucket = bucket;
        notifyStatus('connecting', `正在接收 Mac 画面（${kb} KB）…`);
      }
    }
    if (typeof this.onmessage === 'function') {
      this.onmessage({ data: bytes.buffer });
    }
  }

  _deliverError(message) {
    logNative('E', `channel error: ${message}`);
    if (typeof this.onerror === 'function') {
      this.onerror({ message: message || 'tunnel error' });
    }
  }

  _deliverClose(reason) {
    if (this.readyState === WebSocket.CLOSED) return;
    this.readyState = WebSocket.CLOSED;
    logNative('I', `channel close: ${reason}`);
    if (typeof this.onclose === 'function') {
      this.onclose({ code: 1006, reason: reason || 'closed', wasClean: false });
    }
  }
}

class StreamingRfb extends RFB {
  _framebufferUpdate() {
    const complete = super._framebufferUpdate();
    if (complete) {
      // Wait for async hardware JPEG decode & canvas paint before requesting next frame
      void this._display.flush().then(() => {
        if (rfb === this) {
          onFrameRendered();
        }
      });
    }
    return complete;
  }

  _resize(width, height) {
    super._resize(width, height);
    if (width > 0 && height > 0) {
      fbWidth = width;
      fbHeight = height;
      zoom = 1;
      panX = 0;
      panY = 0;
      layoutViewport(false);
    }
  }
}

function notifyStatus(state, detail) {
  if (window.VncBridge) {
    window.VncBridge.onStatus(state, detail || '');
  }
}

function cleanupRfb() {
  clearTimeout(frameTimeoutTimer);
  clearTimeout(viewportRefreshTimer);
  clearTimeout(nextUpdateTimer);
  frameTimeoutTimer = null;
  viewportRefreshTimer = null;
  nextUpdateTimer = null;
  if (rfb) {
    const prevRfb = rfb;
    rfb = null;
    try { prevRfb.disconnect(); } catch (_) {}
  }
  firstFramePainted = false;
  connected = false;
  refreshInFlight = false;
  queuedIncremental = null;
  rxBytesTotal = 0;
  rxChunksTotal = 0;
  frameCount = 0;
  clickCount = 0;
  reqCount = 0;
  lastProgressBucket = -1;
  lastViewportKey = '';
  mouseMask = 0;
  channel = null;
  screenEl.innerHTML = '';
}

function startSession() {
  cleanupRfb();
  channel = new NativeBridgeChannel();
  try {
    rfb = new StreamingRfb(screenEl, channel, {});
    // Viewport scaling & touch gestures are handled by our GPU transform layer
    rfb.scaleViewport = false;
    rfb.clipViewport = false;
    rfb.resizeSession = false;
    rfb.dragViewport = false;
    rfb.viewOnly = false;
    rfb.qualityLevel = 6;
    rfb.compressionLevel = 2;
    rfb.background = 'transparent';

    rfb.addEventListener('connect', () => {
      connected = true;
      logNative('I', `rfb connected fb=${fbWidth}x${fbHeight} rx=${rxBytesTotal}B`);
      notifyStatus('connecting', '认证成功，正在接收 Mac 画面…');
      // Enable pacer interception for subsequent automatic requests & issue initial frame request
      if (channel) {
        channel._postInit = true;
      }
      refreshInFlight = true;
      frameTimeoutTimer = setTimeout(() => {
        if (!firstFramePainted && connected) {
          logNative('W', `first frame timeout rx=${rxBytesTotal}B chunks=${rxChunksTotal}`);
          notifyStatus('error', `已认证但未收到桌面画面（已收 ${Math.floor(rxBytesTotal / 1024)} KB），请点重新连接`);
        }
      }, 20000);
    });

    rfb.addEventListener('disconnect', (e) => {
      connected = false;
      clearTimeout(frameTimeoutTimer);
      clearTimeout(nextUpdateTimer);
      const clean = e && e.detail && e.detail.clean;
      logNative('I', `rfb disconnect clean=${clean} frames=${frameCount} rx=${rxBytesTotal}B`);
      notifyStatus('disconnected', clean ? '连接已关闭' : '远程桌面连接已断开');
    });

    rfb.addEventListener('credentialsrequired', (e) => {
      const types = (e && e.detail && e.detail.types) || ['password'];
      logNative('I', `credentialsrequired types=${JSON.stringify(types)}`);
      if (window.VncBridge) {
        window.VncBridge.onCredentialsRequired(JSON.stringify(types));
      }
    });

    rfb.addEventListener('securityfailure', (e) => {
      connected = false;
      clearTimeout(frameTimeoutTimer);
      const reason = (e && e.detail && e.detail.reason) || '认证失败，请检查 Mac 用户名与密码';
      logNative('W', `securityfailure: ${reason}`);
      if (window.VncBridge) {
        window.VncBridge.onSecurityFailure(reason);
      }
    });

    rfb.addEventListener('desktopname', (e) => {
      const name = (e && e.detail && e.detail.name) || '';
      if (window.VncBridge && name) {
        window.VncBridge.onDesktopName(name);
      }
    });

    notifyStatus('connecting', '');
  } catch (err) {
    logNative('E', `startSession error: ${err && err.message ? err.message : err}`);
    notifyStatus('error', String(err && err.message ? err.message : err));
  }
}

// --- Smooth Native-Feel Touch Gestures (Pinch Zoom, Pan, Tap Click, 2-Finger Scroll/Right-Click) ---

const fingers = new Map();
let gesture = null;
let holdTimer = null;

function fingersCenter() {
  const pts = [...fingers.values()];
  return {
    x: (pts[0].x + pts[1].x) / 2,
    y: (pts[0].y + pts[1].y) / 2,
    distance: Math.hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y),
  };
}

function releasePointer() {
  clearTimeout(holdTimer);
  holdTimer = null;
  if (mouseMask) {
    mouseMask = 0;
    sendPointer(lastPoint, 0);
  }
  fingers.clear();
  gesture = null;
}

touchEl.addEventListener('contextmenu', (e) => e.preventDefault());

touchEl.addEventListener('pointerdown', (e) => {
  e.preventDefault();
  try { touchEl.setPointerCapture(e.pointerId); } catch (_) {}
  if (!connected) return;

  if (e.pointerType === 'mouse') {
    const pt = clientToMacPoint(e.clientX, e.clientY, false);
    if (!pt) return;
    mouseMask |= e.button === 2 ? 4 : e.button === 1 ? 2 : 1;
    sendPointer(pt, mouseMask);
    return;
  }

  fingers.set(e.pointerId, { x: e.clientX, y: e.clientY });
  if (fingers.size === 1) {
    gesture = {
      x: e.clientX,
      y: e.clientY,
      lastX: e.clientX,
      lastY: e.clientY,
      moved: false,
      drag: dragMode,
      multi: false,
      at: Date.now(),
    };
    if (dragMode && !viewOnly) {
      mouseMask = 1;
      sendPointer(clientToMacPoint(e.clientX, e.clientY, true), 1);
    }
    holdTimer = setTimeout(() => {
      if (gesture && !gesture.moved && fingers.size === 1 && !viewOnly) {
        gesture.drag = true;
        mouseMask = 1;
        sendPointer(clientToMacPoint(gesture.x, gesture.y, true), 1);
      }
    }, 350);
  } else if (fingers.size === 2) {
    clearTimeout(holdTimer);
    holdTimer = null;
    if (mouseMask) {
      mouseMask = 0;
      sendPointer(lastPoint, 0);
    }
    const c = fingersCenter();
    gesture = {
      multi: true,
      start: c,
      last: c,
      zoom,
      geometry: geometry ? { ...geometry } : computeGeometry(),
      moved: false,
      mode: '',
      at: Date.now(),
    };
  }
});

touchEl.addEventListener('pointermove', (e) => {
  if (!connected) return;
  if (e.pointerType === 'mouse') {
    const pt = clientToMacPoint(e.clientX, e.clientY, mouseMask !== 0);
    if (pt) sendPointer(pt, mouseMask);
    return;
  }
  if (!fingers.has(e.pointerId) || !gesture) return;
  fingers.set(e.pointerId, { x: e.clientX, y: e.clientY });

  if (gesture.multi) {
    if (fingers.size !== 2 || !gesture.geometry) return;
    const c = fingersCenter();
    const ratio = c.distance / Math.max(1, gesture.start.distance);
    if (!gesture.mode && Math.abs(ratio - 1) > 0.06) {
      gesture.mode = 'pinch';
    }
    if (!gesture.mode && Math.hypot(c.x - gesture.start.x, c.y - gesture.start.y) > 8) {
      gesture.mode = 'scroll';
    }
    if (!gesture.mode) return;
    gesture.moved = true;

    if (gesture.mode === 'pinch') {
      const nextZoom = Math.max(1, Math.min(6, gesture.zoom * ratio));
      const rect = viewportEl.getBoundingClientRect();
      zoomAround(
        gesture.geometry,
        nextZoom,
        gesture.start.x - rect.left,
        gesture.start.y - rect.top,
        c.x - rect.left,
        c.y - rect.top
      );
    } else if (gesture.mode === 'scroll') {
      const pt = clientToMacPoint(c.x, c.y, true);
      if (pt) lastPoint = pt;
      sendScroll(Math.round((c.x - gesture.last.x) * 1.8), Math.round((c.y - gesture.last.y) * 1.8));
    }
    gesture.last = c;
  } else {
    if (Math.hypot(e.clientX - gesture.x, e.clientY - gesture.y) > 8) {
      gesture.moved = true;
      clearTimeout(holdTimer);
      holdTimer = null;
    }
    if (gesture.drag && !viewOnly) {
      const pt = clientToMacPoint(e.clientX, e.clientY, true);
      if (pt) sendPointer(pt, 1);
    } else if (gesture.moved) {
      panX += e.clientX - gesture.lastX;
      panY += e.clientY - gesture.lastY;
      layoutViewport(true);
    }
    gesture.lastX = e.clientX;
    gesture.lastY = e.clientY;
  }
});

function handlePointerEnd(e, cancelled = false) {
  clearTimeout(holdTimer);
  holdTimer = null;
  if (e.pointerType === 'mouse') {
    mouseMask &= ~(e.button === 2 ? 4 : e.button === 1 ? 2 : 1);
    const pt = clientToMacPoint(e.clientX, e.clientY, true);
    if (pt) sendPointer(pt, mouseMask);
    return;
  }
  fingers.delete(e.pointerId);
  if (!gesture) return;
  if (!cancelled && !gesture.moved && !gesture.drag && Date.now() - gesture.at < 650) {
    if (gesture.multi && fingers.size === 1) {
      sendClick(gesture.start.x, gesture.start.y, true);
      gesture.moved = true;
    } else if (!gesture.multi) {
      sendClick(e.clientX, e.clientY, false);
    }
  }
  if (mouseMask) {
    mouseMask = 0;
    const pt = clientToMacPoint(e.clientX, e.clientY, true);
    if (pt) sendPointer(pt, 0);
  }
  if (fingers.size === 0) {
    gesture = null;
  }
}

touchEl.addEventListener('pointerup', (e) => handlePointerEnd(e, false));
touchEl.addEventListener('pointercancel', (e) => {
  handlePointerEnd(e, true);
  releasePointer();
});

window.addEventListener('resize', () => layoutViewport(true));
window.addEventListener('blur', releasePointer);

// --- X11 Keysyms for macOS Shortcuts ---

const KEYSYMS = {
  esc: [0xff1b, 'Escape'],
  tab: [0xff09, 'Tab'],
  enter: [0xff0d, 'Enter'],
  backspace: [0xff08, 'Backspace'],
  up: [0xff52, 'ArrowUp'],
  down: [0xff54, 'ArrowDown'],
  left: [0xff51, 'ArrowLeft'],
  right: [0xff53, 'ArrowRight'],
  ctrl: [0xffe3, 'ControlLeft'],
  meta: [0xffe7, 'MetaLeft'],
  super: [0xffeb, 'MetaLeft'],
  c: [0x0063, 'KeyC'],
  v: [0x0076, 'KeyV'],
  a: [0x0061, 'KeyA'],
  z: [0x007a, 'KeyZ'],
};

function sendCombo(mod, key) {
  if (!rfb || !connected || viewOnly) return;
  rfb.sendKey(mod[0], mod[1], true);
  rfb.sendKey(key[0], key[1], true);
  rfb.sendKey(key[0], key[1], false);
  rfb.sendKey(mod[0], mod[1], false);
}

window.__vnc = {
  start: () => startSession(),
  onOpen: () => {
    if (channel) channel._deliverOpen();
  },
  onData: (b64) => {
    if (channel) channel._deliverData(b64);
  },
  onError: (msg) => {
    if (channel) channel._deliverError(msg);
  },
  onClose: (reason) => {
    if (channel) channel._deliverClose(reason);
  },
  sendCredentials: (username, password) => {
    if (!rfb) return;
    const creds = { password: password || '' };
    if (username) creds.username = username;
    rfb.sendCredentials(creds);
  },
  setScaleMode: (fitScreen) => {
    if (fitScreen) {
      zoom = 1;
      panX = 0;
      panY = 0;
    } else {
      // Zoom to comfortable ~2.2x inspection zoom centered on screen
      const vw = viewportEl.clientWidth;
      const vh = viewportEl.clientHeight;
      const g = geometry || computeGeometry();
      if (g) {
        zoomAround(g, 2.2, vw / 2, vh / 2, vw / 2, vh / 2);
        return;
      }
      zoom = 2.2;
    }
    layoutViewport(true);
  },
  setViewOnly: (nextViewOnly) => {
    viewOnly = !!nextViewOnly;
    if (rfb) rfb.viewOnly = viewOnly;
    if (viewOnly) releasePointer();
  },
  sendSpecialKey: (name) => {
    if (!rfb || !connected || viewOnly) return;
    switch (name) {
      case 'esc':
      case 'tab':
      case 'enter':
      case 'backspace':
      case 'up':
      case 'down':
      case 'left':
      case 'right': {
        const k = KEYSYMS[name];
        rfb.sendKey(k[0], k[1]);
        break;
      }
      case 'cmd_c':
        sendCombo(KEYSYMS.super, KEYSYMS.c);
        break;
      case 'cmd_v':
        sendCombo(KEYSYMS.super, KEYSYMS.v);
        break;
      case 'cmd_a':
        sendCombo(KEYSYMS.super, KEYSYMS.a);
        break;
      case 'space_left':
        sendCombo(KEYSYMS.ctrl, KEYSYMS.left);
        break;
      case 'space_right':
        sendCombo(KEYSYMS.ctrl, KEYSYMS.right);
        break;
      case 'mission_control':
        sendCombo(KEYSYMS.ctrl, KEYSYMS.up);
        break;
    }
  },
  sendText: (text) => {
    if (!rfb || !connected || viewOnly || !text) return;
    const isAscii = /^[\x20-\x7e\n]+$/.test(text);
    if (isAscii) {
      for (const ch of text) {
        if (ch === '\n') {
          rfb.sendKey(KEYSYMS.enter[0], KEYSYMS.enter[1]);
        } else {
          rfb.sendKey(ch.charCodeAt(0), null);
        }
      }
    } else {
      rfb.clipboardPasteFrom(text);
      setTimeout(() => sendCombo(KEYSYMS.super, KEYSYMS.v), 80);
    }
  },
  disconnect: () => cleanupRfb(),
};

logNative('I', 'vnc.js loaded');
if (window.VncBridge) {
  window.VncBridge.onPageReady();
}
