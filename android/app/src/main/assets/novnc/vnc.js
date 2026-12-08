import RFB from './core/rfb.js';

const screenEl = document.getElementById('screen');
let rfb = null;
let channel = null;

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
    if (typeof this.onopen === 'function') {
      this.onopen({});
    }
  }

  _deliverData(b64) {
    if (this.readyState !== WebSocket.OPEN) return;
    const bytes = b64ToBytes(b64);
    if (typeof this.onmessage === 'function') {
      this.onmessage({ data: bytes.buffer });
    }
  }

  _deliverError(message) {
    if (typeof this.onerror === 'function') {
      this.onerror({ message: message || 'tunnel error' });
    }
  }

  _deliverClose(reason) {
    if (this.readyState === WebSocket.CLOSED) return;
    this.readyState = WebSocket.CLOSED;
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

function cleanupRfb() {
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
      notifyStatus('connected', '');
    });

    rfb.addEventListener('disconnect', (e) => {
      const clean = e && e.detail && e.detail.clean;
      notifyStatus('disconnected', clean ? '连接已关闭' : '远程桌面连接已断开');
    });

    rfb.addEventListener('credentialsrequired', (e) => {
      const types = (e && e.detail && e.detail.types) || ['password'];
      if (window.VncBridge) {
        window.VncBridge.onCredentialsRequired(JSON.stringify(types));
      }
    });

    rfb.addEventListener('securityfailure', (e) => {
      const reason = (e && e.detail && e.detail.reason) || '认证失败，请检查 Mac 用户名与密码';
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
    // ASCII printable characters can be typed directly; Unicode/Chinese uses RFB clipboard + Cmd+V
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

if (window.VncBridge) {
  window.VncBridge.onPageReady();
}
