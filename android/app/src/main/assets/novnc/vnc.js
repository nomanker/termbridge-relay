import RFB from './core/rfb.js';
import { initLogging } from './core/util/logging.js';

initLogging('info');

const screenEl = document.getElementById('screen');
let rfb = null;
let channel = null;
let framePollTimer = null;
let frameTimeoutTimer = null;
let firstFramePainted = false;
let rxBytesTotal = 0;
let rxChunksTotal = 0;
let lastProgressBucket = -1;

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

class NativeBridgeChannel {
  constructor() {
    this.binaryType = 'arraybuffer';
    this.protocol = '';
    this.readyState = WebSocket.CONNECTING;
    this.onopen = null;
    this.onmessage = null;
    this.onerror = null;
    this.onclose = null;
  }

  send(data) {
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
    if (rxChunksTotal === 1) {
      logNative('I', `first rx chunk=${bytes.length}B`);
    }
    if (!firstFramePainted) {
      const kb = Math.floor(rxBytesTotal / 1024);
      const bucket = Math.floor(kb / 64);
      if (bucket !== lastProgressBucket && kb >= 16) {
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

function notifyStatus(state, detail) {
  if (window.VncBridge) {
    window.VncBridge.onStatus(state, detail || '');
  }
}

function stopFrameWatchers() {
  if (framePollTimer) {
    clearInterval(framePollTimer);
    framePollTimer = null;
  }
  if (frameTimeoutTimer) {
    clearTimeout(frameTimeoutTimer);
    frameTimeoutTimer = null;
  }
}

function checkFirstFramePainted() {
  if (firstFramePainted) return true;
  const canvas = screenEl.querySelector('canvas');
  if (!canvas || !canvas.width || !canvas.height) return false;
  try {
    const ctx = canvas.getContext('2d', { willReadFrequently: true });
    if (!ctx) return false;
    const pts = [
      [Math.floor(canvas.width / 2), Math.floor(canvas.height / 2)],
      [Math.floor(canvas.width / 4), Math.floor(canvas.height / 4)],
      [Math.floor((canvas.width * 3) / 4), Math.floor((canvas.height * 3) / 4)],
    ];
    for (const [x, y] of pts) {
      const px = ctx.getImageData(x, y, 1, 1).data;
      if (px[3] === 255) {
        firstFramePainted = true;
        stopFrameWatchers();
        logNative('I', `first frame painted canvas=${canvas.width}x${canvas.height} rx=${rxBytesTotal}B chunks=${rxChunksTotal}`);
        // Force a layout rescale once canvas has real dimensions
        if (rfb) {
          rfb.scaleViewport = rfb.scaleViewport;
        }
        notifyStatus('connected', `${canvas.width}×${canvas.height}`);
        return true;
      }
    }
  } catch (err) {
    logNative('W', `canvas readback err: ${err}`);
    firstFramePainted = true;
    stopFrameWatchers();
    notifyStatus('connected', '');
    return true;
  }
  return false;
}

function startFrameWatchers() {
  stopFrameWatchers();
  firstFramePainted = false;
  framePollTimer = setInterval(() => {
    checkFirstFramePainted();
  }, 150);
  frameTimeoutTimer = setTimeout(() => {
    if (!firstFramePainted) {
      const canvas = screenEl.querySelector('canvas');
      const dim = canvas ? `${canvas.width}x${canvas.height}` : 'none';
      logNative('W', `first frame timeout rx=${rxBytesTotal}B chunks=${rxChunksTotal} canvas=${dim}`);
      notifyStatus('error', `已认证但未收到完整桌面画面（已收 ${Math.floor(rxBytesTotal / 1024)} KB），请点重新连接`);
    }
  }, 20000);
}

function cleanupRfb() {
  stopFrameWatchers();
  firstFramePainted = false;
  rxBytesTotal = 0;
  rxChunksTotal = 0;
  lastProgressBucket = -1;
  if (rfb) {
    try { rfb.disconnect(); } catch (_) {}
    rfb = null;
  }
  channel = null;
  screenEl.innerHTML = '';
}

function startSession() {
  cleanupRfb();
  channel = new NativeBridgeChannel();
  try {
    rfb = new RFB(screenEl, channel, {});
    rfb.scaleViewport = true;
    rfb.clipViewport = false;
    rfb.resizeSession = false;
    rfb.dragViewport = false;
    rfb.viewOnly = false;
    rfb.qualityLevel = 6;
    rfb.compressionLevel = 2;
    rfb.background = '#0d1117';

    rfb.addEventListener('connect', () => {
      logNative('I', `rfb connect event rx=${rxBytesTotal}B`);
      notifyStatus('connecting', '认证成功，正在接收 Mac 画面…');
      if (!checkFirstFramePainted()) {
        startFrameWatchers();
      }
    });

    rfb.addEventListener('disconnect', (e) => {
      stopFrameWatchers();
      const clean = e && e.detail && e.detail.clean;
      logNative('I', `rfb disconnect clean=${clean} rx=${rxBytesTotal}B`);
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
      stopFrameWatchers();
      const reason = (e && e.detail && e.detail.reason) || '认证失败，请检查 Mac 用户名与密码';
      logNative('W', `securityfailure: ${reason}`);
      if (window.VncBridge) {
        window.VncBridge.onSecurityFailure(reason);
      }
    });

    rfb.addEventListener('desktopname', (e) => {
      const name = (e && e.detail && e.detail.name) || '';
      logNative('I', `desktopname=${name}`);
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

// X11 keysyms for common macOS remote keys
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
  if (!rfb) return;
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
    if (!rfb) return;
    rfb.scaleViewport = !!fitScreen;
    rfb.clipViewport = !fitScreen;
    rfb.dragViewport = !fitScreen;
  },
  setViewOnly: (viewOnly) => {
    if (!rfb) return;
    rfb.viewOnly = !!viewOnly;
  },
  sendSpecialKey: (name) => {
    if (!rfb) return;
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
    if (!rfb || !text) return;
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
