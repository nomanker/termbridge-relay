(() => {
  'use strict';

  const params = new URLSearchParams(window.location.search);
  const TOKEN = params.get('token') || '';
  const WS_BASE = `ws://${window.location.host}`;

  const PRESETS = {
    eco: { preset: 'eco', maxWidth: 960, fps: 24, bitrateKbps: 500, label: '省流' },
    smooth: { preset: 'smooth', maxWidth: 1280, fps: 30, bitrateKbps: 1000, label: '流畅' },
    hd: { preset: 'hd', maxWidth: 1920, fps: 30, bitrateKbps: 2400, label: '高清' },
    uhd: { preset: 'uhd', maxWidth: 2560, fps: 30, bitrateKbps: 4500, label: '超清' },
  };

  // Desktop binary protocol constants (matches Mac DesktopStreamHelper)
  const MSG_HELLO = 0x01;
  const MSG_KEYFRAME = 0x02;
  const MSG_DELTA = 0x03;
  const MSG_STATUS = 0x04;
  const MSG_AUDIO = 0x06;
  const MSG_CARET = 0x07;

  const CMD_CONFIG = 0x10;
  const CMD_REQ_KEYFRAME = 0x11;
  const CMD_MOUSE = 0x12;
  const CMD_KEY = 0x13;
  const CMD_LOCAL_FLUSH_CLIPBOARD = 0xfe;

  const MOUSE_MOVE = 0;
  const MOUSE_LEFT_DOWN = 1;
  const MOUSE_LEFT_UP = 2;
  const MOUSE_RIGHT_DOWN = 3;
  const MOUSE_RIGHT_UP = 4;
  const MOUSE_SCROLL = 5;
  const MOUSE_DOUBLE_CLICK = 8;

  const $ = (id) => document.getElementById(id);

  // --- App State ---
  let appState = { appVersion: '0.13.0', activeProfileId: '', profiles: [], status: 'idle', detail: '', hosts: [] };
  let controlWs = null;
  let reqSeq = 1;
  const pendingReplies = new Map();
  let toastTimer = null;

  // --- Toast ---
  function showToast(msg, isError = false) {
    const el = $('toast');
    el.textContent = msg;
    el.className = isError ? 'toast error' : 'toast';
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.add('hidden'), 4500);
  }

  // --- Control WebSocket RPC ---
  function connectControl() {
    controlWs = new WebSocket(`${WS_BASE}/api/control?token=${encodeURIComponent(TOKEN)}`);
    controlWs.onmessage = (ev) => {
      try {
        const msg = JSON.parse(ev.data);
        if (msg.type === 'state') {
          appState = msg.data;
          renderDashboard();
        } else if (msg.type === 'reply' && msg.reqId && pendingReplies.has(msg.reqId)) {
          const { resolve, reject } = pendingReplies.get(msg.reqId);
          pendingReplies.delete(msg.reqId);
          if (msg.ok) resolve(msg.data);
          else reject(new Error(msg.error || '操作失败'));
        }
      } catch (e) {
        console.error('control message parse error', e);
      }
    };
    controlWs.onclose = () => {
      setTimeout(connectControl, 1500);
    };
  }

  function controlCall(cmd, payload = {}) {
    return new Promise((resolve, reject) => {
      if (!controlWs || controlWs.readyState !== WebSocket.OPEN) {
        reject(new Error('本地控制通道未就绪'));
        return;
      }
      const reqId = `r${reqSeq++}`;
      pendingReplies.set(reqId, { resolve, reject });
      controlWs.send(JSON.stringify({ reqId, cmd, ...payload }));
      setTimeout(() => {
        if (pendingReplies.has(reqId)) {
          pendingReplies.delete(reqId);
          reject(new Error('请求超时'));
        }
      }, 15000);
    });
  }

  // --- Dashboard Rendering ---
  function renderDashboard() {
    $('versionBadge').textContent = `v${appState.appVersion || '0.13.0'}`;
    $('statusDot').className = `dot ${appState.status || 'idle'}`;
    $('statusText').textContent = appState.detail || '未连接';

    const tabs = $('profileTabs');
    tabs.innerHTML = '';
    for (const p of appState.profiles || []) {
      const btn = document.createElement('button');
      btn.className = `profile-tab ${p.id === appState.activeProfileId ? 'active' : ''}`;
      btn.textContent = p.profileName || '默认';
      btn.onclick = () => controlCall('select_profile', { profileId: p.id }).catch((e) => showToast(e.message, true));
      tabs.appendChild(btn);
    }

    const hosts = (appState.hosts || []).filter((h) => (h.hostId || '').startsWith('herdr-'));
    $('hostCount').textContent = String(hosts.length);
    const list = $('hostList');
    list.innerHTML = '';

    if (hosts.length === 0) {
      const empty = document.createElement('div');
      empty.className = 'empty-state';
      empty.innerHTML = appState.status === 'idle'
        ? '<p>尚未配置中继连接</p><p>在 Mac 端 Tether 菜单栏点击「复制配对链接」，然后点右上角「粘贴配对链接」即可连接。</p>'
        : '<p>当前房间暂无在线 Mac</p><p>请确认目标 Mac 已打开 Tether 并开启「共享本机 Herdr」。</p>';
      list.appendChild(empty);
      return;
    }

    for (const h of hosts) {
      const isHerdr = (h.hostId || '').startsWith('herdr-');
      const card = document.createElement('div');
      card.className = 'host-card';

      const info = document.createElement('div');
      info.className = 'host-info';
      const nameEl = document.createElement('div');
      nameEl.className = 'host-name';
      nameEl.textContent = h.name || h.hostId;
      const idEl = document.createElement('div');
      idEl.className = 'host-id';
      idEl.textContent = isHerdr ? h.hostId : `${h.hostId} · 需开启共享本机 Herdr`;
      info.appendChild(nameEl);
      info.appendChild(idEl);

      const actions = document.createElement('div');
      actions.className = 'host-actions';

      const btnSsh = document.createElement('button');
      btnSsh.className = 'btn secondary sm';
      btnSsh.textContent = 'SSH';
      btnSsh.disabled = !isHerdr;
      btnSsh.title = '自动配置 ~/.ssh/config 并打开终端 SSH 直连此 Mac';
      btnSsh.onclick = async () => {
        try {
          const res = await controlCall('open_ssh', { hostId: h.hostId, hostName: h.name });
          showToast(`已写入 ~/.ssh/config (${res.alias}) 并打开终端`);
        } catch (e) {
          showToast(e.message, true);
        }
      };

      const btnDesktop = document.createElement('button');
      btnDesktop.className = 'btn primary sm';
      btnDesktop.textContent = '远程桌面';
      btnDesktop.disabled = !isHerdr;
      btnDesktop.onclick = () => openRemoteDesktop(h);

      actions.appendChild(btnSsh);
      actions.appendChild(btnDesktop);

      card.appendChild(info);
      card.appendChild(actions);
      list.appendChild(card);
    }
  }

  // --- Settings Modal ---
  function openSettingsModal() {
    const active = (appState.profiles || []).find((p) => p.id === appState.activeProfileId) || (appState.profiles || [])[0];
    $('inPairingUri').value = '';
    $('inProfileName').value = active?.profileName || '默认';
    $('inRelayUrl').value = active?.relayURL || '';
    $('inDiscoveryUrl').value = active?.discoveryURL || '';
    $('inDiscoveryToken').value = active?.discoveryToken || '';
    $('inSecret').value = active?.secret || '';
    $('inTlsPin').value = active?.tlsPin || '';
    $('btnDeleteProfile').disabled = (appState.profiles || []).length <= 1;
    $('settingsMsg').classList.add('hidden');
    $('settingsModal').classList.remove('hidden');
  }

  function closeSettingsModal() {
    $('settingsModal').classList.add('hidden');
  }

  function showSettingsMsg(text, isError = false) {
    const el = $('settingsMsg');
    el.textContent = text;
    el.className = isError ? 'settings-msg error' : 'settings-msg';
  }

  $('btnSettings').onclick = openSettingsModal;
  $('btnCloseSettings').onclick = closeSettingsModal;
  $('btnCancelSettings').onclick = closeSettingsModal;

  $('btnNewProfile').onclick = async () => {
    try {
      await controlCall('create_profile', { name: `配置 ${(appState.profiles?.length || 0) + 1}` });
      openSettingsModal();
    } catch (e) {
      showToast(e.message, true);
    }
  };

  $('btnImportClip').onclick = async () => {
    try {
      const res = await controlCall('import_clipboard_pairing');
      showToast(`已导入配对配置「${res.profileName}」并开始连接`);
    } catch (e) {
      showToast(e.message, true);
    }
  };

  $('btnApplyPairing').onclick = async () => {
    try {
      const res = await controlCall('import_pairing', { uri: $('inPairingUri').value });
      closeSettingsModal();
      showToast(`已导入配对配置「${res.profileName}」`);
    } catch (e) {
      showSettingsMsg(e.message, true);
    }
  };

  $('btnTestDiscovery').onclick = async () => {
    showSettingsMsg('正在测试动态发现接口...');
    try {
      const res = await controlCall('test_discovery', {
        discoveryURL: $('inDiscoveryUrl').value,
        discoveryToken: $('inDiscoveryToken').value,
        relayURL: $('inRelayUrl').value,
      });
      showSettingsMsg(`解析成功：${res.resolvedUrl}`);
    } catch (e) {
      showSettingsMsg(e.message, true);
    }
  };

  $('btnSaveSettings').onclick = async () => {
    try {
      await controlCall('save_profile', {
        profile: {
          id: appState.activeProfileId,
          profileName: $('inProfileName').value,
          relayURL: $('inRelayUrl').value,
          discoveryURL: $('inDiscoveryUrl').value,
          discoveryToken: $('inDiscoveryToken').value,
          secret: $('inSecret').value,
          tlsPin: $('inTlsPin').value,
        },
      });
      closeSettingsModal();
      showToast('已保存设置并重新连接');
    } catch (e) {
      showSettingsMsg(e.message, true);
    }
  };

  $('btnDeleteProfile').onclick = async () => {
    try {
      await controlCall('delete_profile', { profileId: appState.activeProfileId });
      closeSettingsModal();
      showToast('已删除当前配置');
    } catch (e) {
      showSettingsMsg(e.message, true);
    }
  };

  $('btnUpdate').onclick = async () => {
    try {
      showToast('正在检查 GitHub 最新版本...');
      const res = await controlCall('check_update');
      if (!res.hasUpdate) {
        showToast(`当前已是最新版本 v${res.currentVersion}`);
      } else {
        showToast(`发现新版本 ${res.tagName}，正在浏览器打开下载页...`);
        await controlCall('open_url', { url: res.downloadUrl || res.releaseUrl });
      }
    } catch (e) {
      showToast(`检查更新失败：${e.message}`, true);
    }
  };

  // =========================================================================
  // Remote Desktop Client (Hardware H.264 VideoDecoder + AAC AudioDecoder + IME)
  // =========================================================================

  const textEncoder = new TextEncoder();
  const textDecoder = new TextDecoder();

  const canvas = $('desktopCanvas');
  const ctx = canvas.getContext('2d', { alpha: false, desynchronized: true });
  const stage = $('canvasStage');
  const imeInput = $('imeInput');

  let activeHost = null;
  let desktopWs = null;
  let currentPresetKey = 'hd';
  let audioEnabled = true;
  let clipboardEnabled = true;
  let ctrlToCmd = true;
  let videoWidth = 1280;
  let videoHeight = 800;
  let zoomScale = 1.0;
  let panX = 0;
  let panY = 0;
  let firstFrameSeen = false;
  let reconnectAttempts = 0;
  let reconnectTimer = null;

  // Caret & IME state
  let remoteCaretNorm = null;
  let lastClickCanvasPos = null;
  let isComposing = false;

  // Mouse & Scroll state
  let leftBtnDown = false;
  let rightBtnDown = false;
  let isPanning = false;
  let panLastX = 0;
  let panLastY = 0;
  let lastMoveSentAt = 0;
  let pendingScrollDx = 0;
  let pendingScrollDy = 0;
  let pendingScrollPt = null;
  let scrollFlushTimer = null;
  let scrollIdleTicks = 0;

  // WebCodecs VideoDecoder
  let videoDecoder = null;
  let configuredCodec = null;
  let awaitingKeyframe = true;

  // WebCodecs AudioDecoder + Web Audio playback
  let audioDecoder = null;
  let audioCtx = null;
  let nextAudioTime = 0;
  let audioChannels = 1;
  let audioSampleRate = 48000;

  function openRemoteDesktop(host) {
    activeHost = host;
    $('dashboardView').classList.remove('active');
    $('desktopView').classList.add('active');
    $('dtHostName').textContent = host.name || host.hostId;
    resetZoom();
    reconnectAttempts = 0;
    connectDesktop();
  }

  function closeRemoteDesktop() {
    if (reconnectTimer) { clearTimeout(reconnectTimer); reconnectTimer = null; }
    stopScrollCoalescing();
    teardownDesktopWs();
    teardownVideoDecoder();
    teardownAudioDecoder();
    activeHost = null;
    if (document.fullscreenElement) {
      document.exitFullscreen().catch(() => {});
    }
    $('desktopView').classList.remove('active');
    $('dashboardView').classList.add('active');
  }

  function teardownDesktopWs() {
    if (desktopWs) {
      desktopWs.onopen = null;
      desktopWs.onmessage = null;
      desktopWs.onclose = null;
      desktopWs.onerror = null;
      try { desktopWs.close(); } catch {}
      desktopWs = null;
    }
  }

  function setOverlay(message, spinner = false, showRetry = false) {
    const ov = $('dtOverlay');
    if (!message) {
      ov.classList.add('hidden');
      return;
    }
    ov.classList.remove('hidden');
    $('dtOverlayMsg').textContent = message;
    $('dtSpinner').classList.toggle('hidden', !spinner);
    $('btnOverlayRetry').classList.toggle('hidden', !showRetry);
  }

  function connectDesktop() {
    if (!activeHost) return;
    teardownDesktopWs();
    teardownVideoDecoder();
    teardownAudioDecoder();
    firstFrameSeen = false;
    awaitingKeyframe = true;
    remoteCaretNorm = null;

    $('dtDot').className = 'dot connecting';
    $('dtStats').textContent = '正在建立 H.264 硬件实时流...';
    setOverlay('正在建立 H.264 硬件实时流...', true, false);

    const p = PRESETS[currentPresetKey];
    const qs = new URLSearchParams({
      token: TOKEN,
      hostId: activeHost.hostId,
      preset: p.preset,
      maxWidth: String(p.maxWidth),
      fps: String(p.fps),
      bitrate: String(p.bitrateKbps),
      audio: audioEnabled ? '1' : '0',
      clipboard: clipboardEnabled ? '1' : '0',
    });

    const ws = new WebSocket(`${WS_BASE}/api/desktop?${qs.toString()}`);
    ws.binaryType = 'arraybuffer';
    desktopWs = ws;

    ws.onmessage = (ev) => {
      if (ws !== desktopWs || !(ev.data instanceof ArrayBuffer)) return;
      handleDesktopPacket(new Uint8Array(ev.data));
    };

    ws.onclose = () => {
      if (ws !== desktopWs || !activeHost) return;
      $('dtDot').className = 'dot error';
      if (reconnectAttempts < 3) {
        reconnectAttempts++;
        $('dtStats').textContent = `自动重连中 (${reconnectAttempts}/3)...`;
        setOverlay(`连接中断，正在自动重连 (${reconnectAttempts}/3)...`, true, false);
        reconnectTimer = setTimeout(() => { if (activeHost) connectDesktop(); }, 1200);
      } else {
        $('dtStats').textContent = '已断开';
        setOverlay('远端桌面连接已断开', false, true);
      }
    };
  }

  function sendDesktopCmd(type, payloadBytes) {
    if (!desktopWs || desktopWs.readyState !== WebSocket.OPEN) return;
    const body = payloadBytes || new Uint8Array(0);
    const out = new Uint8Array(1 + body.length);
    out[0] = type;
    out.set(body, 1);
    desktopWs.send(out);
  }

  function sendKeyJson(obj) {
    sendDesktopCmd(CMD_KEY, textEncoder.encode(JSON.stringify(obj)));
  }

  function sendConfigJson(obj) {
    sendDesktopCmd(CMD_CONFIG, textEncoder.encode(JSON.stringify(obj)));
  }

  function sendMouse(action, nx, ny, buttons = 0, scrollDx = 0, scrollDy = 0) {
    const cx = Math.min(1, Math.max(0, nx));
    const cy = Math.min(1, Math.max(0, ny));
    const xi = Math.round(cx * 65535);
    const yi = Math.round(cy * 65535);
    const dx = Math.max(-32000, Math.min(32000, Math.trunc(scrollDx)));
    const dy = Math.max(-32000, Math.min(32000, Math.trunc(scrollDy)));
    const payload = new Uint8Array(10);
    const dv = new DataView(payload.buffer);
    dv.setUint8(0, action);
    dv.setUint16(1, xi, false);
    dv.setUint16(3, yi, false);
    dv.setUint8(5, buttons);
    dv.setInt16(6, dx, false);
    dv.setInt16(8, dy, false);
    sendDesktopCmd(CMD_MOUSE, payload);
  }

  function handleDesktopPacket(pkt) {
    if (pkt.length < 1) return;
    const type = pkt[0];
    const payload = pkt.subarray(1);

    switch (type) {
      case MSG_HELLO: {
        try {
          const hello = JSON.parse(textDecoder.decode(payload));
          videoWidth = Math.max(1, hello.width || 1280);
          videoHeight = Math.max(1, hello.height || 800);
          resizeCanvasLayout();
          if (hello.audio && audioEnabled) {
            setupAudioDecoder(hello.audioSampleRate || 48000, hello.audioChannels || 1);
          }
          if (!firstFrameSeen) {
            $('dtStats').textContent = `H.264 ${videoWidth}×${videoHeight} 等待首帧...`;
          }
        } catch {}
        break;
      }

      case MSG_KEYFRAME:
      case MSG_DELTA: {
        if (payload.length <= 8) return;
        const dv = new DataView(payload.buffer, payload.byteOffset, 8);
        const hi = dv.getUint32(0, false);
        const lo = dv.getUint32(4, false);
        const tsMs = hi * 4294967296 + lo;
        const annexB = payload.subarray(8);
        decodeH264Frame(type === MSG_KEYFRAME, tsMs, annexB);
        break;
      }

      case MSG_AUDIO: {
        if (!audioEnabled || payload.length <= 8) return;
        const dv = new DataView(payload.buffer, payload.byteOffset, 8);
        const tsMs = dv.getUint32(0, false) * 4294967296 + dv.getUint32(4, false);
        decodeAacPacket(tsMs, payload.subarray(8));
        break;
      }

      case MSG_CARET: {
        if (payload.length < 9) return;
        if (payload[0] === 0) {
          remoteCaretNorm = null;
        } else {
          const dv = new DataView(payload.buffer, payload.byteOffset, 9);
          remoteCaretNorm = {
            x: dv.getUint16(1, false) / 65535,
            y: dv.getUint16(3, false) / 65535,
            w: dv.getUint16(5, false) / 65535,
            h: dv.getUint16(7, false) / 65535,
          };
        }
        positionImeProxy();
        break;
      }

      case MSG_STATUS: {
        try {
          const st = JSON.parse(textDecoder.decode(payload));
          if (st.t === 'stats') {
            if (st.w > 0 && st.h > 0 && (st.w !== videoWidth || st.h !== videoHeight)) {
              videoWidth = st.w;
              videoHeight = st.h;
              resizeCanvasLayout();
            }
            const kb = Number(st.avgFrameKb || 0).toFixed(1);
            const ax = st.accessibility !== false;
            $('dtDot').className = ax ? 'dot connected' : 'dot connecting';
            $('dtStats').textContent = ax
              ? `H.264 · ${st.fps}fps · ${kb}KB · ${st.kbps}kbps`
              : `H.264 · ${st.fps}fps · 远端未开辅助功能`;
          } else if (st.t === 'permission_required') {
            $('dtDot').className = 'dot connecting';
            setOverlay(st.message || '请在远端 Mac 开启屏幕录制权限', false, true);
          } else if (st.t === 'error') {
            $('dtDot').className = 'dot error';
            setOverlay(st.message || '远端桌面推流错误', false, true);
          }
        } catch {}
        break;
      }
    }
  }

  // --- Hardware H.264 VideoDecoder (WebCodecs) ---
  function extractAvcCodecFromAnnexB(data) {
    for (let i = 0; i + 7 < data.length; i++) {
      let scLen = 0;
      if (data[i] === 0 && data[i + 1] === 0 && data[i + 2] === 1) scLen = 3;
      else if (data[i] === 0 && data[i + 1] === 0 && data[i + 2] === 0 && data[i + 3] === 1) scLen = 4;
      if (scLen > 0) {
        const nalType = data[i + scLen] & 0x1f;
        if (nalType === 7 && i + scLen + 3 < data.length) {
          const p = data[i + scLen + 1].toString(16).padStart(2, '0');
          const c = data[i + scLen + 2].toString(16).padStart(2, '0');
          const l = data[i + scLen + 3].toString(16).padStart(2, '0');
          return `avc1.${p}${c}${l}`;
        }
        i += scLen;
      }
    }
    return null;
  }

  function ensureVideoDecoder(codec) {
    if (typeof VideoDecoder === 'undefined') {
      setOverlay('当前 WebView2 环境不支持 WebCodecs H.264 硬件解码', false, false);
      return false;
    }
    if (videoDecoder && videoDecoder.state === 'configured' && configuredCodec === codec) {
      return true;
    }
    teardownVideoDecoder();
    try {
      videoDecoder = new VideoDecoder({
        output: (frame) => {
          if (canvas.width !== frame.displayWidth || canvas.height !== frame.displayHeight) {
            canvas.width = frame.displayWidth;
            canvas.height = frame.displayHeight;
            videoWidth = frame.displayWidth;
            videoHeight = frame.displayHeight;
            resizeCanvasLayout();
          }
          ctx.drawImage(frame, 0, 0, canvas.width, canvas.height);
          frame.close();

          if (!firstFrameSeen) {
            firstFrameSeen = true;
            reconnectAttempts = 0;
            $('dtDot').className = 'dot connected';
            setOverlay(null);
            focusIme();
          }
        },
        error: () => {
          awaitingKeyframe = true;
          teardownVideoDecoder();
          sendDesktopCmd(CMD_REQ_KEYFRAME);
        },
      });
      videoDecoder.configure({
        codec,
        optimizeForLatency: true,
        hardwareAcceleration: 'prefer-hardware',
      });
      configuredCodec = codec;
      return true;
    } catch {
      teardownVideoDecoder();
      return false;
    }
  }

  function teardownVideoDecoder() {
    if (videoDecoder) {
      try { videoDecoder.close(); } catch {}
      videoDecoder = null;
    }
    configuredCodec = null;
  }

  function decodeH264Frame(isKey, tsMs, annexB) {
    if (isKey) {
      const codec = extractAvcCodecFromAnnexB(annexB) || configuredCodec || 'avc1.4d002a';
      if (!ensureVideoDecoder(codec)) return;
      awaitingKeyframe = false;
    }
    if (awaitingKeyframe || !videoDecoder || videoDecoder.state !== 'configured') return;
    if (!isKey && videoDecoder.decodeQueueSize > 3) return;

    try {
      videoDecoder.decode(new EncodedVideoChunk({
        type: isKey ? 'key' : 'delta',
        timestamp: Math.round(tsMs * 1000),
        data: annexB,
      }));
    } catch {
      awaitingKeyframe = true;
      sendDesktopCmd(CMD_REQ_KEYFRAME);
    }
  }

  // --- Hardware AAC AudioDecoder (WebCodecs + Web Audio) ---
  function setupAudioDecoder(sampleRate, channels) {
    if (typeof AudioDecoder === 'undefined') return;
    audioSampleRate = sampleRate || 48000;
    audioChannels = channels === 2 ? 2 : 1;

    if (!audioCtx) {
      const Ctx = window.AudioContext || window.webkitAudioContext;
      if (Ctx) audioCtx = new Ctx({ sampleRate: audioSampleRate, latencyHint: 'interactive' });
    }
    if (audioCtx && audioCtx.state === 'suspended') {
      audioCtx.resume().catch(() => {});
    }

    teardownAudioDecoder();
    try {
      audioDecoder = new AudioDecoder({
        output: (audioData) => {
          scheduleDecodedAudio(audioData);
          audioData.close();
        },
        error: () => {
          teardownAudioDecoder();
        },
      });
      // AAC-LC 48kHz AudioSpecificConfig: 0x11 0x88 (mono) / 0x11 0x90 (stereo)
      const asc = new Uint8Array([0x11, audioChannels === 2 ? 0x90 : 0x88]);
      audioDecoder.configure({
        codec: 'mp4a.40.2',
        sampleRate: audioSampleRate,
        numberOfChannels: audioChannels,
        description: asc,
      });
      nextAudioTime = 0;
    } catch {
      teardownAudioDecoder();
    }
  }

  function teardownAudioDecoder() {
    if (audioDecoder) {
      try { audioDecoder.close(); } catch {}
      audioDecoder = null;
    }
    nextAudioTime = 0;
  }

  function decodeAacPacket(tsMs, rawAac) {
    if (!audioEnabled) return;
    if (!audioDecoder || audioDecoder.state !== 'configured') {
      setupAudioDecoder(audioSampleRate, audioChannels);
    }
    if (!audioDecoder || audioDecoder.state !== 'configured') return;
    if (audioDecoder.decodeQueueSize > 8) return;
    try {
      audioDecoder.decode(new EncodedAudioChunk({
        type: 'key',
        timestamp: Math.round(tsMs * 1000),
        data: rawAac,
      }));
    } catch {}
  }

  function scheduleDecodedAudio(audioData) {
    if (!audioEnabled || !audioCtx || audioCtx.state !== 'running') return;
    const frames = audioData.numberOfFrames;
    const ch = audioData.numberOfChannels;
    const sr = audioData.sampleRate;
    if (frames <= 0 || ch <= 0) return;

    const audioBuf = audioCtx.createBuffer(ch, frames, sr);
    const isPlanar = (audioData.format || '').includes('planar');
    if (isPlanar) {
      for (let c = 0; c < ch; c++) {
        const dest = audioBuf.getChannelData(c);
        audioData.copyTo(dest, { planeIndex: c, format: 'f32-planar' });
      }
    } else {
      const interleaved = new Float32Array(frames * ch);
      audioData.copyTo(interleaved, { planeIndex: 0, format: 'f32' });
      for (let c = 0; c < ch; c++) {
        const dest = audioBuf.getChannelData(c);
        for (let i = 0; i < frames; i++) dest[i] = interleaved[i * ch + c];
      }
    }

    const now = audioCtx.currentTime;
    if (nextAudioTime < now + 0.01 || nextAudioTime - now > 0.25) {
      nextAudioTime = now + 0.025;
    }
    const src = audioCtx.createBufferSource();
    src.buffer = audioBuf;
    src.connect(audioCtx.destination);
    src.start(nextAudioTime);
    nextAudioTime += audioBuf.duration;
  }

  // --- Layout, Zoom & Pan ---
  function resizeCanvasLayout() {
    const sw = stage.clientWidth;
    const sh = stage.clientHeight;
    if (sw < 2 || sh < 2) return;
    const vidAspect = Math.max(1, videoWidth) / Math.max(1, videoHeight);
    const stageAspect = sw / sh;
    let baseW, baseH;
    if (vidAspect > stageAspect) {
      baseW = sw;
      baseH = sw / vidAspect;
    } else {
      baseH = sh;
      baseW = sh * vidAspect;
    }
    canvas.style.width = `${baseW}px`;
    canvas.style.height = `${baseH}px`;

    const maxPanX = Math.max(0, (baseW * zoomScale - sw) / 2);
    const maxPanY = Math.max(0, (baseH * zoomScale - sh) / 2);
    panX = Math.max(-maxPanX, Math.min(maxPanX, panX));
    panY = Math.max(-maxPanY, Math.min(maxPanY, panY));
    canvas.style.transform = `translate(${panX}px, ${panY}px) scale(${zoomScale})`;

    const zoomBtn = $('btnZoomReset');
    if (zoomScale > 1.01) {
      zoomBtn.textContent = `${Math.round(zoomScale * 100)}%`;
      zoomBtn.classList.remove('hidden');
    } else {
      zoomBtn.classList.add('hidden');
    }
    positionImeProxy();
  }

  function resetZoom() {
    zoomScale = 1.0;
    panX = 0;
    panY = 0;
    resizeCanvasLayout();
  }

  window.addEventListener('resize', resizeCanvasLayout);

  function normalizedPointFromClient(clientX, clientY) {
    const r = canvas.getBoundingClientRect();
    if (r.width < 2 || r.height < 2) return null;
    const nx = Math.min(1, Math.max(0, (clientX - r.left) / r.width));
    const ny = Math.min(1, Math.max(0, (clientY - r.top) / r.height));
    return [nx, ny];
  }

  function positionImeProxy() {
    const stageRect = stage.getBoundingClientRect();
    const canvasRect = canvas.getBoundingClientRect();
    if (canvasRect.width < 2 || canvasRect.height < 2) return;

    let x, y;
    if (remoteCaretNorm) {
      x = (canvasRect.left - stageRect.left) + remoteCaretNorm.x * canvasRect.width;
      y = (canvasRect.top - stageRect.top) + (remoteCaretNorm.y + remoteCaretNorm.h) * canvasRect.height;
    } else if (lastClickCanvasPos) {
      x = lastClickCanvasPos.x;
      y = lastClickCanvasPos.y;
    } else {
      x = stageRect.width * 0.5;
      y = stageRect.height - 80;
    }
    x = Math.max(12, Math.min(stageRect.width - 24, x));
    y = Math.max(24, Math.min(stageRect.height - 24, y));
    imeInput.style.left = `${x}px`;
    imeInput.style.top = `${y}px`;
  }

  function focusIme() {
    if (audioCtx && audioCtx.state === 'suspended') {
      audioCtx.resume().catch(() => {});
    }
    imeInput.focus({ preventScroll: true });
  }

  // --- Mouse & 60Hz Coalesced Wheel ---
  canvas.addEventListener('contextmenu', (e) => e.preventDefault());

  canvas.addEventListener('mousedown', (e) => {
    e.preventDefault();
    focusIme();
    const sr = stage.getBoundingClientRect();
    lastClickCanvasPos = { x: e.clientX - sr.left, y: e.clientY - sr.top };
    positionImeProxy();

    if (zoomScale > 1.01 && e.altKey && e.button === 0) {
      isPanning = true;
      panLastX = e.clientX;
      panLastY = e.clientY;
      return;
    }

    const pt = normalizedPointFromClient(e.clientX, e.clientY);
    if (!pt) return;
    if (e.button === 0) {
      leftBtnDown = true;
      if (e.detail === 2) {
        sendMouse(MOUSE_DOUBLE_CLICK, pt[0], pt[1], 1);
      } else {
        sendMouse(MOUSE_LEFT_DOWN, pt[0], pt[1], 1);
      }
    } else if (e.button === 2) {
      rightBtnDown = true;
      sendMouse(MOUSE_RIGHT_DOWN, pt[0], pt[1], 2);
    }
  });

  window.addEventListener('mousemove', (e) => {
    if (!activeHost) return;
    if (isPanning) {
      panX += e.clientX - panLastX;
      panY += e.clientY - panLastY;
      panLastX = e.clientX;
      panLastY = e.clientY;
      resizeCanvasLayout();
      return;
    }
    const now = performance.now();
    if (now - lastMoveSentAt < 16) return;
    const pt = normalizedPointFromClient(e.clientX, e.clientY);
    if (!pt) return;
    lastMoveSentAt = now;
    const btns = leftBtnDown ? 1 : (rightBtnDown ? 2 : 0);
    sendMouse(MOUSE_MOVE, pt[0], pt[1], btns);
  });

  window.addEventListener('mouseup', (e) => {
    if (isPanning) { isPanning = false; return; }
    if (!activeHost) return;
    const pt = normalizedPointFromClient(e.clientX, e.clientY);
    if (e.button === 0 && leftBtnDown) {
      leftBtnDown = false;
      if (pt && e.detail !== 2) sendMouse(MOUSE_LEFT_UP, pt[0], pt[1], 0);
    } else if (e.button === 2 && rightBtnDown) {
      rightBtnDown = false;
      if (pt) sendMouse(MOUSE_RIGHT_UP, pt[0], pt[1], 0);
    }
  });

  canvas.addEventListener('wheel', (e) => {
    e.preventDefault();
    if (e.ctrlKey) {
      const factor = e.deltaY < 0 ? 1.15 : 0.87;
      zoomScale = Math.max(1.0, Math.min(4.0, zoomScale * factor));
      if (zoomScale < 1.03) { zoomScale = 1.0; panX = 0; panY = 0; }
      resizeCanvasLayout();
      return;
    }
    const pt = normalizedPointFromClient(e.clientX, e.clientY);
    if (!pt) return;
    // Invert deltaY so wheel-down scrolls content down on macOS
    const mul = e.deltaMode === 1 ? 24 : (e.deltaMode === 2 ? 120 : 1.0);
    pendingScrollDx += (-e.deltaX * mul);
    pendingScrollDy += (-e.deltaY * mul);
    pendingScrollPt = pt;
    scrollIdleTicks = 0;

    if (!scrollFlushTimer) {
      flushScrollTick();
      scrollFlushTimer = setInterval(() => {
        if (!flushScrollTick()) {
          scrollIdleTicks++;
          if (scrollIdleTicks >= 3) stopScrollCoalescing();
        } else {
          scrollIdleTicks = 0;
        }
      }, 16);
    }
  }, { passive: false });

  function flushScrollTick() {
    if (!pendingScrollPt) return false;
    const dx = Math.trunc(pendingScrollDx);
    const dy = Math.trunc(pendingScrollDy);
    pendingScrollDx -= dx;
    pendingScrollDy -= dy;
    if (dx === 0 && dy === 0) return false;
    sendMouse(MOUSE_SCROLL, pendingScrollPt[0], pendingScrollPt[1], 0, dx, dy);
    return true;
  }

  function stopScrollCoalescing() {
    if (scrollFlushTimer) { clearInterval(scrollFlushTimer); scrollFlushTimer = null; }
    pendingScrollDx = 0;
    pendingScrollDy = 0;
    pendingScrollPt = null;
    scrollIdleTicks = 0;
  }

  // --- Windows Native IME + Keyboard Shortcuts -> Mac ---
  imeInput.addEventListener('compositionstart', () => { isComposing = true; });
  imeInput.addEventListener('compositionend', (e) => {
    isComposing = false;
    const committed = e.data || imeInput.value;
    imeInput.value = '';
    if (committed) {
      sendKeyJson({ t: 'text', text: committed });
    }
  });

  imeInput.addEventListener('input', () => {
    if (isComposing) return;
    const val = imeInput.value;
    imeInput.value = '';
    if (val) {
      sendKeyJson({ t: 'text', text: val });
    }
  });

  // Map Windows KeyboardEvent.code -> macOS virtual keyCode for raw_key fallback
  const CODE_TO_MAC_KEYCODE = {
    KeyA: 0, KeyS: 1, KeyD: 2, KeyF: 3, KeyH: 4, KeyG: 5, KeyZ: 6, KeyX: 7, KeyC: 8, KeyV: 9,
    KeyB: 11, KeyQ: 12, KeyW: 13, KeyE: 14, KeyR: 15, KeyY: 16, KeyT: 17,
    Digit1: 18, Digit2: 19, Digit3: 20, Digit4: 21, Digit6: 22, Digit5: 23, Equal: 24,
    Digit9: 25, Digit7: 26, Minus: 27, Digit8: 28, Digit0: 29, BracketRight: 30, KeyO: 31,
    KeyU: 32, BracketLeft: 33, KeyI: 34, KeyP: 35, KeyL: 37, KeyJ: 38, Quote: 39,
    KeyK: 40, Semicolon: 41, Backslash: 42, Comma: 43, Slash: 44, KeyN: 45, KeyM: 46,
    Period: 47, Space: 49, Backquote: 50,
    F1: 122, F2: 120, F3: 99, F4: 118, F5: 96, F6: 97, F7: 98, F8: 100, F9: 101, F10: 109, F11: 103, F12: 111,
    Home: 115, PageUp: 116, End: 119, PageDown: 121,
  };

  imeInput.addEventListener('keydown', (e) => {
    if (!activeHost) return;
    if (isComposing || e.isComposing || e.keyCode === 229) return;

    // Alt+Tab -> remote Mac AXUIElement MRU app switcher
    if (e.altKey && !e.ctrlKey && e.code === 'Tab') {
      e.preventDefault();
      sendKeyJson({ t: 'switch_app', reverse: e.shiftKey });
      return;
    }

    const useCmd = (ctrlToCmd && e.ctrlKey && !e.altKey) || e.metaKey;
    const keyLower = (e.key || '').toLowerCase();

    if (useCmd && !e.shiftKey && ['c', 'v', 'x', 'a', 'z', 's', 'f', 'w', 't', 'r', 'l'].includes(keyLower)) {
      e.preventDefault();
      if (keyLower === 'v') {
        sendDesktopCmd(CMD_LOCAL_FLUSH_CLIPBOARD);
      }
      sendKeyJson({ t: 'key', key: `cmd_${keyLower}` });
      return;
    }

    if (e.ctrlKey && !ctrlToCmd && !e.altKey && !e.shiftKey && ['c', 'd', 'l'].includes(keyLower)) {
      e.preventDefault();
      sendKeyJson({ t: 'key', key: `ctrl_${keyLower}` });
      return;
    }

    // Special named non-printable keys
    if (!e.ctrlKey && !e.metaKey && !e.altKey) {
      const named = {
        Enter: 'enter',
        Tab: 'tab',
        Backspace: 'backspace',
        Delete: 'delete',
        Escape: 'esc',
        ArrowLeft: 'left',
        ArrowRight: 'right',
        ArrowUp: 'up',
        ArrowDown: 'down',
      }[e.key];
      if (named) {
        e.preventDefault();
        sendKeyJson({ t: 'key', key: named });
        return;
      }
      // Printable keys flow through textarea `input` / IME naturally!
      if (e.key && e.key.length === 1) return;
    }

    // Combo keys & function/navigation keys -> Mac raw_key
    const macCode = CODE_TO_MAC_KEYCODE[e.code];
    if (macCode !== undefined) {
      e.preventDefault();
      let mask = 0;
      if (useCmd) mask |= 1;
      if (e.shiftKey) mask |= 2;
      if (e.altKey) mask |= 4;
      if (e.ctrlKey && !useCmd) mask |= 8;
      if (useCmd && e.code === 'KeyV') {
        sendDesktopCmd(CMD_LOCAL_FLUSH_CLIPBOARD);
      }
      sendKeyJson({ t: 'raw_key', keyCode: macCode, flags: mask });
    }
  });

  // --- Desktop Toolbar Controls ---
  $('btnBack').onclick = closeRemoteDesktop;
  $('btnReconnect').onclick = () => { reconnectAttempts = 0; connectDesktop(); };
  $('btnOverlayRetry').onclick = () => { reconnectAttempts = 0; connectDesktop(); };
  $('btnZoomReset').onclick = resetZoom;

  $('btnCtrlToCmd').onclick = () => {
    ctrlToCmd = !ctrlToCmd;
    $('btnCtrlToCmd').classList.toggle('active', ctrlToCmd);
    focusIme();
  };

  $('btnSendCtrlC').onclick = () => {
    sendKeyJson({ t: 'key', key: 'ctrl_c' });
    focusIme();
  };

  $('btnClipboard').onclick = () => {
    clipboardEnabled = !clipboardEnabled;
    $('btnClipboard').classList.toggle('active', clipboardEnabled);
    sendConfigJson({ clipboardSync: clipboardEnabled });
    focusIme();
  };

  $('btnAudio').onclick = () => {
    audioEnabled = !audioEnabled;
    $('btnAudio').classList.toggle('active', audioEnabled);
    $('btnAudio').textContent = audioEnabled ? '🔊 声音' : '🔇 静音';
    sendConfigJson({ audio: audioEnabled });
    if (!audioEnabled) teardownAudioDecoder();
    else setupAudioDecoder(audioSampleRate, audioChannels);
    focusIme();
  };

  $('btnFullscreen').onclick = () => {
    if (!document.fullscreenElement) {
      document.documentElement.requestFullscreen().catch(() => {});
    } else {
      document.exitFullscreen().catch(() => {});
    }
    focusIme();
  };

  $('presetGroup').querySelectorAll('.preset-btn').forEach((btn) => {
    btn.onclick = () => {
      const key = btn.dataset.preset;
      if (!PRESETS[key]) return;
      currentPresetKey = key;
      $('presetGroup').querySelectorAll('.preset-btn').forEach((b) => b.classList.toggle('active', b === btn));
      const p = PRESETS[key];
      sendConfigJson({ preset: p.preset, maxWidth: p.maxWidth, fps: p.fps, bitrateKbps: p.bitrateKbps, audio: audioEnabled });
      $('dtStats').textContent = `切换画质: ${p.label}...`;
      focusIme();
    };
  });

  // Boot
  connectControl();
})();
