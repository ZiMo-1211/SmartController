// entry/src/main/ets/managers/AsrWebSocketManager.ets
// 本地语音识别客户端（SenseVoice）—— 生产级实现
//
// 【设备端协议】asr_ws_server.py，端口 8007，无需云端鉴权：
//   server -> client  {"type":"ready"}
//   client -> server  {"type":"config","sample_rate":16000}
//   server -> client  {"type":"config_ok"}
//   client -> server  二进制 PCM（s16le / 16kHz / 单声道，按 3200 字节分帧，可多帧）
//   client -> server  {"type":"ping"}       server -> client {"type":"pong"}
//   client -> server  {"type":"reset"}      server -> client {"type":"reset_ok"}
//   client -> server  {"type":"end"}
//   server -> client  {"type":"result","text":...,"ms":...,"audio_sec":...}
//   server -> client  {"type":"error","message":...}
//
// 【可靠性 / 安全性设计】
//   1. 地址校验：只接受来自 API_URL 的合法主机名/IP，固定端口，拒绝路径、端口注入和非法字符
//   2. 状态机 + 会话代次：拒绝重复连接、重复结束；过期会话的异步回调一律丢弃
//   3. 全链路超时：连接 5s / 就绪 5s / 结果 15s / 心跳 5s，任何环节都不会无限等待
//   4. 资源上限：音频最长 60s、单条消息 64KB、识别文本 4096 字，防止内存被撑爆
//   5. 消息严格校验：只处理已知类型，非法 JSON 直接丢弃不崩溃；日志不打印识别内容（隐私）
//   6. 回调隔离：业务回调抛错不会影响状态机；所有终态路径统一清理定时器
//   7. 就绪前音频缓冲：解决"按下即说话"时音频早于 ready 到达导致的丢帧
//   8. 100ms 分帧聚合：减少 WebSocket 帧数量，发送更平滑，且与设备端参考实现一致
//   9. 心跳保活：长按说话时探测连接存活，断线快速失败而不是卡住界面

import webSocket from '@ohos.net.webSocket';
import util from '@ohos.util';
import { API_URL } from 'ets/network/API_URL';
import { Constants } from '../common/Constants';

// 设备端本地语音识别服务端口
const LOCAL_ASR_PORT: number = 8007;

// 超时参数（毫秒）
const CONNECT_TIMEOUT_MS: number = 5000;
const READY_TIMEOUT_MS: number = 5000;
const RESULT_TIMEOUT_MS: number = 15000;
const HEARTBEAT_INTERVAL_MS: number = 10000;
const HEARTBEAT_TIMEOUT_MS: number = 5000;

// 资源上限
const FRAME_BYTES: number = 3200;            // 100ms @ 16kHz / 16bit / 单声道
const MAX_AUDIO_BYTES: number = 60 * 32000;  // 单次最长 60 秒音频
const MAX_MESSAGE_BYTES: number = 64 * 1024; // 单条服务端消息上限
const MAX_TEXT_LEN: number = 4096;           // 识别文本最大长度
const MAX_HOST_LEN: number = 253;
const MAX_SEND_FAILURES: number = 3;

// 连接状态
const ST_IDLE: number = 0;
const ST_CONNECTING: number = 1;
const ST_READY: number = 2;
const ST_WAITING: number = 3;
const ST_CLOSED: number = 4;

// 回调接口：与原调用方（VoiceInputButton）完全一致，UI 无需改动
interface AsrCallbacks {
  onOpen?: () => void;
  onResult?: (text: string, isFinal: boolean) => void;
  onError?: (error: Error) => void;
  onClose?: () => void;
}

interface WebSocketError extends Error {
  code?: number;
  data?: string;
}

type JsonValue = object | string | number | boolean;

export class AsrWebSocketManager {
  private ws: webSocket.WebSocket | undefined;
  private callbacks: AsrCallbacks = {};
  private state: number = ST_IDLE;

  // 会话代次：每次连接/关闭自增，用于丢弃旧连接的异步回调
  private session: number = 0;

  // 定时器句柄，-1 表示未设置
  private connectTimer: number = -1;
  private readyTimer: number = -1;
  private resultTimer: number = -1;
  private heartbeatTimer: number = -1;
  private pongTimer: number = -1;

  // 音频缓冲
  private preReadyAudio: ArrayBuffer[] = []; // ready 之前到达的音频（防止丢帧）
  private carry: Uint8Array = new Uint8Array(0); // 不足一帧的尾音
  private totalBytes: number = 0;
  private sendFailures: number = 0;

  // 流程标志
  private endRequested: boolean = false; // ready 之前用户已松开
  private awaitingPong: boolean = false;
  private connectPromise: Promise<void> | undefined;
  private resolveConnect: ((value: void) => void) | undefined;
  private rejectConnect: ((reason: Error) => void) | undefined;

  setCallbacks(callbacks: AsrCallbacks): void {
    this.callbacks = callbacks;
  }

  /**
   * 连接本地语音识别服务。
   * Promise 在收到服务端 {"type":"ready"} 后才兑现，确保调用方开始送音频时链路已就绪。
   * 重复调用是幂等的：连接中直接返回同一个 Promise。
   */
  connect(): Promise<void> {
    if (this.state === ST_CONNECTING && this.connectPromise) {
      return this.connectPromise;
    }
    if (this.state === ST_READY) {
      return Promise.resolve();
    }

    // 清理可能残留的旧会话
    this.closeInternal();

    let url: string;
    try {
      url = this.buildUrl();
    } catch (e) {
      return Promise.reject(e instanceof Error ? e : new Error(String(e)));
    }

    const session: number = this.session;
    console.info(`[本地ASR] 连接 ${url}（会话 ${session}）`);

    this.connectPromise = new Promise<void>((resolve, reject) => {
      this.resolveConnect = resolve;
      this.rejectConnect = reject;

      try {
        const ws = webSocket.createWebSocket();
        this.ws = ws;
        this.state = ST_CONNECTING;

        ws.on('open', (err: Error) => {
          if (session !== this.session) return;
          this.clearTimer('connect');
          if (err) {
            this.fail(session, `连接失败: ${err.message}`);
            return;
          }
          // ready 由服务端主动推送；此处只启动就绪超时
          this.readyTimer = setTimeout(() => {
            this.fail(session, '语音服务就绪超时');
          }, READY_TIMEOUT_MS);
        });

        ws.on('message', (err: Error, value: string | ArrayBuffer) => {
          if (session !== this.session) return;
          if (err) {
            console.warn(`[本地ASR] 消息通道异常: ${err.message}`);
            return;
          }
          this.handleMessage(value, session);
        });

        ws.on('error', (err: Error) => {
          if (session !== this.session) return;
          const wsErr = err as WebSocketError;
          console.error(`[本地ASR] 连接错误 code=${wsErr.code}`);
          this.fail(session, `语音服务错误: ${err.message || '未知错误'}`);
        });

        ws.on('close', (err: Error, value: webSocket.CloseResult) => {
          if (session !== this.session) return;
          const code = value ? value.code : -1;
          console.info(`[本地ASR] 连接关闭 code=${code}`);
          const wasActive: boolean =
            this.state === ST_CONNECTING || this.state === ST_READY || this.state === ST_WAITING;
          this.closeInternal();
          if (wasActive) {
            this.safeError(new Error('语音服务连接已断开'));
          }
          this.safeClose();
        });

        this.connectTimer = setTimeout(() => {
          this.fail(session, '连接设备语音服务超时');
        }, CONNECT_TIMEOUT_MS);

        ws.connect(url, (err: Error) => {
          if (session !== this.session) return;
          if (err) {
            this.fail(session, `连接失败: ${err.message}`);
          }
        });
      } catch (e) {
        this.fail(session, `创建连接失败: ${e instanceof Error ? e.message : String(e)}`);
      }
    });

    return this.connectPromise;
  }

  /**
   * 发送音频。ready 之前到达的音频会先排队，就绪后按序补发，不会丢帧。
   */
  sendAudio(data: ArrayBuffer): void {
    if (!data || data.byteLength === 0) return;

    if (this.state === ST_CONNECTING) {
      if (this.totalBytes + data.byteLength > MAX_AUDIO_BYTES) {
        this.fail(this.session, '语音过长（超过 60 秒）');
        return;
      }
      this.totalBytes += data.byteLength;
      this.preReadyAudio.push(data.slice(0));
      return;
    }

    if (this.state !== ST_READY) {
      // 已提交识别或已关闭后到达的迟到音频，直接丢弃
      return;
    }

    if (this.totalBytes + data.byteLength > MAX_AUDIO_BYTES) {
      this.fail(this.session, '语音过长（超过 60 秒）');
      return;
    }
    this.totalBytes += data.byteLength;
    this.appendAndFlush(data);
  }

  /**
   * 提交识别。重复调用只会生效一次（幂等）。
   */
  sendEnd(): void {
    if (this.state === ST_CONNECTING) {
      // 用户松手早于 ready：先记账，就绪后立即补发
      this.endRequested = true;
      return;
    }
    if (this.state !== ST_READY) return;

    this.flushCarry();
    this.sendText('{"type":"end"}');
    this.state = ST_WAITING;
    this.stopHeartbeat();
    console.info(`[本地ASR] 已提交识别，音频 ${(this.totalBytes / 32000).toFixed(2)} 秒`);

    this.resultTimer = setTimeout(() => {
      this.fail(this.session, '识别超时（15 秒未返回结果）');
    }, RESULT_TIMEOUT_MS);
  }

  /**
   * 主动断开。所有终态都会清理定时器、缓冲和会话，可安全重复调用。
   */
  disconnect(): void {
    this.closeInternal();
  }

  // ---------------- 内部实现 ----------------

  /**
   * 仅允许受信任的主机地址 + 固定端口，防止注入路径、自定义端口或非法字符。
   */
  private buildUrl(): string {
    let host: string = '';
    try {
      host = String(API_URL).trim();
    } catch (e) {
      host = '';
    }
    if (host.length === 0) {
      throw new Error('未设置设备 IP');
    }
    // 只接受纯 IP / 域名。协议头、路径、查询串、端口、用户名等一律拒绝（fail closed），
    // 避免被篡改的配置把语音流量导向意外地址。
    if (host.includes('://') || host.includes('/') || host.includes('?') ||
        host.includes('#') || host.includes(':') || host.includes('\\') ||
        host.includes('@') || host.includes(' ')) {
      throw new Error('设备 IP 不合法（只允许 IP 或域名）');
    }
    if (host.length > MAX_HOST_LEN || host.startsWith('.') || host.endsWith('.')) {
      throw new Error('设备 IP 不合法');
    }
    for (let i = 0; i < host.length; i++) {
      const c: string = host.charAt(i);
      const ok: boolean = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
        (c >= '0' && c <= '9') || c === '.' || c === '-';
      if (!ok) {
        throw new Error('设备 IP 含非法字符');
      }
    }
    return `ws://${host}:${LOCAL_ASR_PORT}`;
  }

  private handleMessage(data: string | ArrayBuffer, session: number): void {
    let jsonStr: string = '';
    try {
      if (typeof data === 'string') {
        jsonStr = data;
      } else {
        if (data.byteLength > MAX_MESSAGE_BYTES) {
          this.fail(session, '服务端消息过大');
          return;
        }
        const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
        jsonStr = decoder.decodeToString(new Uint8Array(data), { stream: false });
      }
    } catch (e) {
      console.warn('[本地ASR] 消息解码失败，已忽略');
      return;
    }

    if (jsonStr.length === 0) return;
    if (jsonStr.length > MAX_MESSAGE_BYTES) {
      this.fail(session, '服务端消息过大');
      return;
    }

    let resp: Record<string, JsonValue>;
    try {
      resp = JSON.parse(jsonStr) as Record<string, JsonValue>;
    } catch (e) {
      console.warn('[本地ASR] 收到非法 JSON，已忽略');
      return;
    }
    if (resp === null || typeof resp !== 'object') {
      console.warn('[本地ASR] 消息格式错误，已忽略');
      return;
    }

    const type: string = typeof resp['type'] === 'string' ? resp['type'] as string : '';

    if (type === 'ready') {
      if (this.state !== ST_CONNECTING) return;
      this.clearTimer('ready');
      // 按协议先声明采样率，再送音频
      this.sendText(`{"type":"config","sample_rate":${Constants.SAMPLE_RATE}}`);
      this.state = ST_READY;
      this.connectPromise = undefined;

      const resolve = this.resolveConnect;
      this.resolveConnect = undefined;
      this.rejectConnect = undefined;
      if (resolve) resolve();
      this.safeOpen();
      this.startHeartbeat(session);

      // 补发 ready 之前缓存的音频，避免"按下即说话"丢帧
      const queued: ArrayBuffer[] = this.preReadyAudio;
      this.preReadyAudio = [];
      for (let i = 0; i < queued.length; i++) {
        if (session !== this.session) return;
        this.appendAndFlush(queued[i]);
      }
      if (this.endRequested) {
        this.endRequested = false;
        this.sendEnd();
      }
      return;
    }

    if (type === 'pong') {
      this.awaitingPong = false;
      this.clearTimer('pong');
      return;
    }

    if (type === 'config_ok' || type === 'reset_ok') {
      return;
    }

    if (type === 'result') {
      if (this.state !== ST_WAITING) return;
      this.clearTimer('result');
      this.stopHeartbeat();

      let text: string = '';
      const raw: JsonValue | undefined = resp['text'];
      if (typeof raw === 'string') {
        text = (raw as string).trim();
      }
      if (text.length > MAX_TEXT_LEN) {
        text = text.substring(0, MAX_TEXT_LEN);
      }
      const cost: string = typeof resp['ms'] === 'number' ? String(resp['ms']) : '-';
      console.info(`[本地ASR] 识别完成，长度 ${text.length}，耗时 ${cost}ms`);

      const cb = this.callbacks.onResult;
      // 先清理再回调：回调里调用 stopRecording()/disconnect() 不会造成重入混乱
      this.closeInternal();
      if (cb) {
        try {
          cb(text, true);
        } catch (e) {
          console.error(`[本地ASR] onResult 回调异常: ${JSON.stringify(e)}`);
        }
      }
      return;
    }

    if (type === 'error') {
      let message: string = '本地识别失败';
      const raw: JsonValue | undefined = resp['message'];
      if (typeof raw === 'string' && (raw as string).length > 0) {
        message = (raw as string).substring(0, 200);
      }
      this.fail(session, message);
      return;
    }

    // 未知类型一律忽略，保持向前兼容（服务端新增字段不会导致崩溃）
  }

  /**
   * 把音频按 3200 字节聚合后发送，少于 100ms 的尾音留到 end 前补发。
   */
  private appendAndFlush(data: ArrayBuffer): void {
    const incoming: Uint8Array = new Uint8Array(data);
    let offset: number = 0;

    if (this.carry.byteLength > 0) {
      const need: number = FRAME_BYTES - this.carry.byteLength;
      const take: number = Math.min(need, incoming.byteLength);
      const merged: Uint8Array = new Uint8Array(this.carry.byteLength + take);
      merged.set(this.carry, 0);
      merged.set(incoming.subarray(0, take), this.carry.byteLength);
      this.carry = merged;
      offset = take;
      if (this.carry.byteLength === FRAME_BYTES) {
        this.sendBinary(this.carry.buffer.slice(0) as ArrayBuffer);
        this.carry = new Uint8Array(0);
      }
    }

    while (incoming.byteLength - offset >= FRAME_BYTES) {
      const frame: Uint8Array = incoming.slice(offset, offset + FRAME_BYTES);
      this.sendBinary(frame.buffer.slice(frame.byteOffset, frame.byteOffset + frame.byteLength) as ArrayBuffer);
      offset += FRAME_BYTES;
    }

    if (offset < incoming.byteLength) {
      this.carry = new Uint8Array(incoming.slice(offset));
    }
  }

  private flushCarry(): void {
    if (this.carry.byteLength > 0) {
      this.sendBinary(this.carry.buffer.slice(0) as ArrayBuffer);
      this.carry = new Uint8Array(0);
    }
  }

  private sendBinary(buffer: ArrayBuffer): void {
    const ws = this.ws;
    if (!ws || this.state === ST_CLOSED) return;
    ws.send(buffer, (err: Error) => {
      if (err) {
        this.sendFailures++;
        console.error(`[本地ASR] 音频帧发送失败(${this.sendFailures}): ${err.message}`);
        if (this.sendFailures >= MAX_SEND_FAILURES) {
          this.fail(this.session, '音频发送连续失败');
        }
      } else {
        this.sendFailures = 0;
      }
    });
  }

  private sendText(text: string): void {
    const ws = this.ws;
    if (!ws || this.state === ST_CLOSED) return;
    ws.send(text, (err: Error) => {
      if (err) console.error(`[本地ASR] 控制帧发送失败: ${err.message}`);
    });
  }

  private startHeartbeat(session: number): void {
    this.stopHeartbeat();
    this.heartbeatTimer = setInterval(() => {
      if (session !== this.session || this.state !== ST_READY) return;
      if (this.awaitingPong) {
        this.fail(session, '心跳无响应，连接可能已断开');
        return;
      }
      this.awaitingPong = true;
      this.sendText('{"type":"ping"}');
      this.pongTimer = setTimeout(() => {
        if (session === this.session && this.awaitingPong) {
          this.fail(session, '心跳响应超时');
        }
      }, HEARTBEAT_TIMEOUT_MS);
    }, HEARTBEAT_INTERVAL_MS);
  }

  private stopHeartbeat(): void {
    this.clearTimer('heartbeat');
    this.clearTimer('pong');
    this.awaitingPong = false;
  }

  /** 统一失败入口：只处理当前会话，副作用只执行一次 */
  private fail(session: number, message: string): void {
    if (session !== this.session || this.state === ST_CLOSED) return;
    const reject = this.rejectConnect;
    this.rejectConnect = undefined;
    this.resolveConnect = undefined;
    this.connectPromise = undefined;
    this.state = ST_CLOSED;

    console.error(`[本地ASR] ${message}`);
    if (reject) reject(new Error(message));
    this.safeError(new Error(message));
    this.closeInternal();
  }

  /** 统一清理：会话代次 +1 使所有旧回调失效 */
  private closeInternal(): void {
    this.session++;
    this.state = ST_CLOSED;
    this.clearTimer('connect');
    this.clearTimer('ready');
    this.clearTimer('result');
    this.stopHeartbeat();

    const reject = this.rejectConnect;
    this.rejectConnect = undefined;
    this.resolveConnect = undefined;
    this.connectPromise = undefined;
    if (reject) reject(new Error('连接已取消'));

    this.preReadyAudio = [];
    this.carry = new Uint8Array(0);
    this.totalBytes = 0;
    this.sendFailures = 0;
    this.endRequested = false;

    const ws = this.ws;
    this.ws = undefined;
    if (ws) {
      try {
        ws.close((err: Error) => {
          if (err) console.warn(`[本地ASR] 关闭连接异常: ${err.message}`);
        });
      } catch (e) {
        console.warn('[本地ASR] 关闭连接时发生异常');
      }
    }
  }

  private clearTimer(kind: 'connect' | 'ready' | 'result' | 'heartbeat' | 'pong'): void {
    let id: number = -1;
    if (kind === 'connect') { id = this.connectTimer; this.connectTimer = -1; }
    else if (kind === 'ready') { id = this.readyTimer; this.readyTimer = -1; }
    else if (kind === 'result') { id = this.resultTimer; this.resultTimer = -1; }
    else if (kind === 'heartbeat') { id = this.heartbeatTimer; this.heartbeatTimer = -1; }
    else { id = this.pongTimer; this.pongTimer = -1; }
    if (id !== -1) {
      if (kind === 'heartbeat') {
        clearInterval(id);
      } else {
        clearTimeout(id);
      }
    }
  }

  // 用户回调隔离：单个回调抛错不能破坏内部状态
  private safeOpen(): void {
    if (this.callbacks.onOpen) {
      try { this.callbacks.onOpen(); } catch (e) { console.error(`[本地ASR] onOpen 异常: ${JSON.stringify(e)}`); }
    }
  }

  private safeResult(text: string): void {
    if (this.callbacks.onResult) {
      try { this.callbacks.onResult(text, true); } catch (e) { console.error(`[本地ASR] onResult 异常: ${JSON.stringify(e)}`); }
    }
  }

  private safeError(error: Error): void {
    if (this.callbacks.onError) {
      try { this.callbacks.onError(error); } catch (e) { console.error(`[本地ASR] onError 异常: ${JSON.stringify(e)}`); }
    }
  }

  private safeClose(): void {
    if (this.callbacks.onClose) {
      try { this.callbacks.onClose(); } catch (e) { console.error(`[本地ASR] onClose 异常: ${JSON.stringify(e)}`); }
    }
  }
}
