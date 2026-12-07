import AppKit
import Foundation
import Network
import Security

// MARK: - Cloud Browser Mac Exit Relay

/// Routes the cloud machine's browser traffic through this Mac so the cloud
/// browser exits from the user's own IP (and respects the Mac's system proxy).
///
/// Architecture:
/// - Cloud machine runs `~/.notchi/browser-relay.mjs`:
///   - Local SOCKS5 server on `127.0.0.1:1080` (used only by the browser's
///     `--proxy-server=socks5://127.0.0.1:1080` flag; shell commands stay direct).
///   - Authenticated WebSocket endpoint on `0.0.0.0:10880`, published via
///     `CloudMachineBackend.publish(port:)` and gated by a per-session random
///     256-bit token.
/// - This Mac (`CloudBrowserRelay.shared`) dials that WebSocket, receives
///   multiplexed TCP stream open/data/close frames, opens outbound TCP
///   connections via `Network.framework` (honoring `ProxyConfig.resolved()`),
///   and pipes bytes back.
/// - If this Mac is offline or asleep, the cloud relay falls back to direct
///   connections from the cloud machine and reports the fallback in its status
///   file so `CloudBrowserCDP` can tell the model.
actor CloudBrowserRelay {
    static let shared = CloudBrowserRelay()

    static let socksPort = 1080
    static let wsPort = 10880
    static var scriptPath: String { "\(CloudMachineAccount.activeHomeDirectory)/.notchi/browser-relay.mjs" }

    // Frame types (1-byte type + 4-byte big-endian streamId + payload)
    private static let frameOpen: UInt8 = 1
    private static let frameOpenOK: UInt8 = 2
    private static let frameOpenErr: UInt8 = 3
    private static let frameData: UInt8 = 4
    private static let frameClose: UInt8 = 5
    private static let framePing: UInt8 = 6
    private static let framePong: UInt8 = 7

    private var written = false
    private var wsTask: URLSessionWebSocketTask?
    private var connectedProvider: CloudMachineProvider?
    private var isConnected = false
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var pongWaiters: [CheckedContinuation<Bool, Never>] = []
    private var streams: [UInt32: MacTunnelStream] = [:]
    private var sleepObserverRegistered = false

    func resetWritten() {
        written = false
        disconnect()
    }

    /// Ensures the cloud relay is running and this Mac's WebSocket tunnel is live.
    /// Returns `true` when traffic will exit through this Mac, or `false` if the
    /// tunnel could not be established (caller should fall back to cloud direct).
    func ensureConnected() async -> Bool {
        registerSleepObserverIfNeeded()
        let activeProvider = CloudMachineAccount.activeProvider

        if isConnected, connectedProvider == activeProvider, wsTask != nil {
            if await ping(timeoutSeconds: 2.5) {
                return true
            }
            disconnect()
        }

        do {
            let machine = CloudMachineAccount.activeMachine
            let path = Self.scriptPath

            if !written {
                try await machine.write(Data(Self.relayScript.utf8), to: path)
                written = true
            }

            let token = Self.randomHexToken(byteCount: 32)
            let startCmd = """
            pkill -f 'browser-relay\\.mjs' 2>/dev/null || true
            sleep 0.2
            nohup node \(path) >/tmp/notchi-relay.log 2>&1 </dev/null &
            for i in $(seq 1 30); do
              if [ -f /tmp/notchi-relay.ready ]; then exit 0; fi
              sleep 0.1
            done
            cat /tmp/notchi-relay.log 2>/dev/null | tail -n 10
            exit 1
            """
            let startResult = try await machine.exec(
                "rm -f /tmp/notchi-relay.ready && " + startCmd,
                env: ["NOTCHI_RELAY_TOKEN": token],
                cwd: nil,
                timeout: 20
            )
            if startResult.exitCode != 0 {
                // Machine may have been recreated; rewrite script once.
                if startResult.output.contains("Cannot find module") || startResult.output.contains("ENOENT") {
                    try await machine.write(Data(Self.relayScript.utf8), to: path)
                    let retry = try await machine.exec(
                        "rm -f /tmp/notchi-relay.ready && " + startCmd,
                        env: ["NOTCHI_RELAY_TOKEN": token],
                        cwd: nil,
                        timeout: 20
                    )
                    guard retry.exitCode == 0 else { return false }
                } else {
                    return false
                }
            }

            let published = try await machine.publish(port: Self.wsPort)
            guard let wsURL = Self.webSocketURL(from: published, token: token) else {
                return false
            }

            disconnect()
            var req = URLRequest(url: wsURL)
            req.timeoutInterval = 15
            let task = ProxyConfig.urlSession.webSocketTask(with: req)
            task.maximumMessageSize = 4 * 1024 * 1024
            wsTask = task
            connectedProvider = activeProvider
            task.resume()

            startReceiveLoop(for: task)
            let ok = await ping(timeoutSeconds: 8.0)
            guard ok else {
                disconnect()
                return false
            }

            isConnected = true
            startPingLoop(for: task)
            return true
        } catch {
            disconnect()
            return false
        }
    }

    func disconnect() {
        isConnected = false
        connectedProvider = nil
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        if let task = wsTask {
            task.cancel(with: .goingAway, reason: nil)
            wsTask = nil
        }
        let activeStreams = streams
        streams.removeAll()
        for (_, stream) in activeStreams {
            stream.close()
        }
        let waiters = pongWaiters
        pongWaiters.removeAll()
        for w in waiters {
            w.resume(returning: false)
        }
    }

    // MARK: - Sleep handling

    private func registerSleepObserverIfNeeded() {
        guard !sleepObserverRegistered else { return }
        sleepObserverRegistered = true
        Task { @MainActor in
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { await CloudBrowserRelay.shared.disconnect() }
            }
        }
    }

    // MARK: - Framing & loops

    private func startReceiveLoop(for task: URLSessionWebSocketTask) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self else { return }
                    switch message {
                    case .data(let data):
                        await self.handleFrame(data, from: task)
                    case .string:
                        break
                    @unknown default:
                        break
                    }
                } catch {
                    guard let self else { return }
                    await self.handleDisconnect(of: task)
                    return
                }
            }
        }
    }

    private func startPingLoop(for task: URLSessionWebSocketTask) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled, let self else { return }
                let alive = await self.ping(timeoutSeconds: 6.0)
                if !alive {
                    await self.handleDisconnect(of: task)
                    return
                }
            }
        }
    }

    private func handleDisconnect(of task: URLSessionWebSocketTask) {
        guard wsTask === task else { return }
        disconnect()
    }

    private func ping(timeoutSeconds: TimeInterval) async -> Bool {
        guard wsTask != nil else { return false }
        sendFrame(type: Self.framePing, streamId: 0, payload: Data())
        return await withCheckedContinuation { cont in
            let idx = pongWaiters.count
            pongWaiters.append(cont)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                self.timeoutPongWaiter(at: idx)
            }
        }
    }

    private func timeoutPongWaiter(at index: Int) {
        // Resolve all pending waiters as timed out if still waiting.
        guard !pongWaiters.isEmpty, index < pongWaiters.count else { return }
        let waiters = pongWaiters
        pongWaiters.removeAll()
        for w in waiters { w.resume(returning: false) }
    }

    private func sendFrame(type: UInt8, streamId: UInt32, payload: Data) {
        guard let task = wsTask else { return }
        var frame = Data(capacity: 5 + payload.count)
        frame.append(type)
        var be = streamId.bigEndian
        withUnsafeBytes(of: &be) { frame.append(contentsOf: $0) }
        frame.append(payload)
        task.send(.data(frame)) { _ in }
    }

    private func handleFrame(_ data: Data, from task: URLSessionWebSocketTask) {
        guard wsTask === task, data.count >= 5 else { return }
        let type = data[data.startIndex]
        let streamId = data.withUnsafeBytes { raw -> UInt32 in
            let b0 = UInt32(raw[1]) << 24
            let b1 = UInt32(raw[2]) << 16
            let b2 = UInt32(raw[3]) << 8
            let b3 = UInt32(raw[4])
            return b0 | b1 | b2 | b3
        }
        let payload = data.count > 5 ? data.subdata(in: (data.startIndex + 5)..<data.endIndex) : Data()

        switch type {
        case Self.framePing:
            sendFrame(type: Self.framePong, streamId: 0, payload: Data())
        case Self.framePong:
            let waiters = pongWaiters
            pongWaiters.removeAll()
            for w in waiters { w.resume(returning: true) }
        case Self.frameOpen:
            handleOpen(streamId: streamId, payload: payload)
        case Self.frameData:
            streams[streamId]?.sendToRemote(payload)
        case Self.frameClose:
            if let stream = streams.removeValue(forKey: streamId) {
                stream.close()
            }
        default:
            break
        }
    }

    private func handleOpen(streamId: UInt32, payload: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let host = obj["host"] as? String, !host.isEmpty,
              let portNum = (obj["port"] as? NSNumber)?.intValue,
              (1...65535).contains(portNum) else {
            sendFrame(type: Self.frameOpenErr, streamId: streamId, payload: Data("Invalid target".utf8))
            return
        }

        if Self.isBlockedLocalHost(host) {
            sendFrame(type: Self.frameOpenErr, streamId: streamId, payload: Data("Local target blocked".utf8))
            return
        }

        if let existing = streams.removeValue(forKey: streamId) {
            existing.close()
        }

        let stream = MacTunnelStream(
            streamId: streamId,
            targetHost: host,
            targetPort: UInt16(portNum),
            onOpenOK: { [weak self] id in
                Task { await self?.onStreamOpenOK(id) }
            },
            onOpenErr: { [weak self] id, reason in
                Task { await self?.onStreamOpenErr(id, reason: reason) }
            },
            onData: { [weak self] id, chunk in
                Task { await self?.onStreamData(id, data: chunk) }
            },
            onClose: { [weak self] id in
                Task { await self?.onStreamClosed(id) }
            }
        )
        streams[streamId] = stream
        stream.start()
    }

    private func onStreamOpenOK(_ id: UInt32) {
        guard streams[id] != nil else { return }
        sendFrame(type: Self.frameOpenOK, streamId: id, payload: Data())
    }

    private func onStreamOpenErr(_ id: UInt32, reason: String) {
        streams.removeValue(forKey: id)?.close()
        sendFrame(type: Self.frameOpenErr, streamId: id, payload: Data(reason.utf8))
    }

    private func onStreamData(_ id: UInt32, data: Data) {
        guard streams[id] != nil, !data.isEmpty else { return }
        sendFrame(type: Self.frameData, streamId: id, payload: data)
    }

    private func onStreamClosed(_ id: UInt32) {
        guard streams.removeValue(forKey: id) != nil else { return }
        sendFrame(type: Self.frameClose, streamId: id, payload: Data())
    }

    // MARK: - Helpers

    private static func randomHexToken(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func webSocketURL(from published: String, token: String) -> URL? {
        let trimmed = published.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var comps = URLComponents(string: trimmed) else { return nil }
        switch comps.scheme?.lowercased() {
        case "https": comps.scheme = "wss"
        case "http": comps.scheme = "ws"
        case "wss", "ws": break
        default: return nil
        }
        var items = comps.queryItems ?? []
        items.append(URLQueryItem(name: "token", value: token))
        comps.queryItems = items
        return comps.url
    }

    private static func isBlockedLocalHost(_ raw: String) -> Bool {
        let host = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "0.0.0.0" {
            return true
        }
        if host.hasPrefix("127.") || host.hasPrefix("169.254.") || host.hasSuffix(".local") {
            return true
        }
        return false
    }

    // MARK: - Cloud-side Node.js SOCKS5 + WebSocket relay

    private static let relayScript = #"""
// Notchi cloud-side SOCKS5 -> WebSocket relay.
//
// Listens on:
//   127.0.0.1:1080  (SOCKS5, local only — used by Chrome's --proxy-server)
//   0.0.0.0:10880   (WebSocket, published via publish_port, gated by NOTCHI_RELAY_TOKEN)
//
// When the user's Mac connects to the WebSocket, SOCKS5 CONNECT requests are
// multiplexed over that WebSocket so browser traffic exits through the Mac.
// When the Mac is disconnected (offline/asleep), SOCKS5 falls back to direct
// cloud connections and records the state in /tmp/notchi-relay-status.json.
import http from 'node:http';
import net from 'node:net';
import crypto from 'node:crypto';
import fs from 'node:fs';

const SOCKS_PORT = 1080;
const WS_PORT = 10880;
const TOKEN = process.env.NOTCHI_RELAY_TOKEN || '';
const STATUS_FILE = '/tmp/notchi-relay-status.json';
const READY_FILE = '/tmp/notchi-relay.ready';
const IDLE_MS = 25 * 60 * 1000;

const FRAME_OPEN = 1;
const FRAME_OPEN_OK = 2;
const FRAME_OPEN_ERR = 3;
const FRAME_DATA = 4;
const FRAME_CLOSE = 5;
const FRAME_PING = 6;
const FRAME_PONG = 7;

if (!TOKEN || TOKEN.length < 16) {
  console.error('NOTCHI_RELAY_TOKEN missing');
  process.exit(1);
}

let activeWS = null;
let nextStreamId = 1;
const streams = new Map(); // id -> { sock, state, timer }
let lastActivity = Date.now();
let lastFallbackAt = 0;

function writeStatus() {
  try {
    fs.writeFileSync(STATUS_FILE, JSON.stringify({
      connected: Boolean(activeWS && activeWS.open),
      lastFallbackAt,
      updatedAt: Date.now(),
    }));
  } catch {}
}

function tokenMatches(given) {
  if (!given || typeof given !== 'string') return false;
  const a = Buffer.from(TOKEN, 'utf8');
  const b = Buffer.from(given, 'utf8');
  if (a.length !== b.length) return false;
  return crypto.timingSafeEqual(a, b);
}

// MARK: Minimal RFC 6455 WebSocket wrapper

function encodeWsFrame(opcode, payload) {
  const len = payload.length;
  let header;
  if (len < 126) {
    header = Buffer.allocUnsafe(2);
    header[0] = 0x80 | opcode;
    header[1] = len;
  } else if (len < 65536) {
    header = Buffer.allocUnsafe(4);
    header[0] = 0x80 | opcode;
    header[1] = 126;
    header.writeUInt16BE(len, 2);
  } else {
    header = Buffer.allocUnsafe(10);
    header[0] = 0x80 | opcode;
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(len), 2);
  }
  return Buffer.concat([header, payload]);
}

class WsConn {
  constructor(socket) {
    this.socket = socket;
    this.open = true;
    this.buf = Buffer.alloc(0);
    this.fragOpcode = 0;
    this.fragChunks = [];
    this.lastPong = Date.now();

    socket.setNoDelay(true);
    socket.on('data', (chunk) => this.onData(chunk));
    socket.on('close', () => this.onClose());
    socket.on('error', () => this.onClose());

    this.pingInterval = setInterval(() => {
      if (!this.open) return;
      if (Date.now() - this.lastPong > 55000) {
        this.close();
        return;
      }
      this.sendRaw(0x09, Buffer.alloc(0));
    }, 20000);
  }

  sendRaw(opcode, payload) {
    if (!this.open || this.socket.destroyed) return;
    try { this.socket.write(encodeWsFrame(opcode, payload)); } catch { this.close(); }
  }

  sendBinary(buf) {
    this.sendRaw(0x02, buf);
  }

  sendTunnel(type, streamId, payload = Buffer.alloc(0)) {
    const out = Buffer.allocUnsafe(5 + payload.length);
    out[0] = type;
    out.writeUInt32BE(streamId, 1);
    if (payload.length) payload.copy(out, 5);
    this.sendBinary(out);
  }

  close() {
    if (!this.open) return;
    this.open = false;
    clearInterval(this.pingInterval);
    try { this.socket.write(encodeWsFrame(0x08, Buffer.alloc(0))); } catch {}
    try { this.socket.destroy(); } catch {}
    this.onClose();
  }

  onClose() {
    this.open = false;
    clearInterval(this.pingInterval);
    if (activeWS === this) {
      activeWS = null;
      for (const [id, st] of streams) {
        clearTimeout(st.timer);
        try { st.sock.destroy(); } catch {}
        streams.delete(id);
      }
      writeStatus();
    }
  }

  onData(chunk) {
    this.lastPong = Date.now();
    lastActivity = Date.now();
    this.buf = this.buf.length ? Buffer.concat([this.buf, chunk]) : chunk;

    while (this.buf.length >= 2) {
      const b0 = this.buf[0];
      const b1 = this.buf[1];
      const fin = (b0 & 0x80) !== 0;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let len = b1 & 0x7f;
      let offset = 2;

      if (len === 126) {
        if (this.buf.length < 4) return;
        len = this.buf.readUInt16BE(2);
        offset = 4;
      } else if (len === 127) {
        if (this.buf.length < 10) return;
        len = Number(this.buf.readBigUInt64BE(2));
        offset = 10;
      }
      const maskOffset = offset;
      if (masked) offset += 4;
      if (this.buf.length < offset + len) return;

      const payload = Buffer.allocUnsafe(len);
      this.buf.copy(payload, 0, offset, offset + len);
      if (masked) {
        const m0 = this.buf[maskOffset];
        const m1 = this.buf[maskOffset + 1];
        const m2 = this.buf[maskOffset + 2];
        const m3 = this.buf[maskOffset + 3];
        for (let i = 0; i < len; i++) {
          payload[i] ^= (i & 3) === 0 ? m0 : (i & 3) === 1 ? m1 : (i & 3) === 2 ? m2 : m3;
        }
      }
      this.buf = this.buf.subarray(offset + len);

      if (opcode === 0x08) { this.close(); return; }
      if (opcode === 0x09) { this.sendRaw(0x0a, payload); continue; }
      if (opcode === 0x0a) { this.lastPong = Date.now(); continue; }

      if (opcode !== 0x00) {
        this.fragOpcode = opcode;
        this.fragChunks = [payload];
      } else {
        this.fragChunks.push(payload);
      }
      if (fin) {
        const full = this.fragChunks.length === 1 ? this.fragChunks[0] : Buffer.concat(this.fragChunks);
        const op = this.fragOpcode;
        this.fragChunks = [];
        if (op === 0x02) handleTunnelFrame(this, full);
      }
    }
  }
}

function handleTunnelFrame(ws, buf) {
  if (buf.length < 5) return;
  const type = buf[0];
  const streamId = buf.readUInt32BE(1);
  const payload = buf.subarray(5);

  if (type === FRAME_PING) {
    ws.sendTunnel(FRAME_PONG, 0);
    return;
  }
  if (type === FRAME_PONG) return;

  const st = streams.get(streamId);
  if (!st) return;

  if (type === FRAME_OPEN_OK) {
    clearTimeout(st.timer);
    st.state = 'open';
    try {
      st.sock.write(Buffer.from([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]));
    } catch {
      cleanupStream(streamId, true);
      return;
    }
    st.sock.resume();
  } else if (type === FRAME_OPEN_ERR) {
    clearTimeout(st.timer);
    try { st.sock.write(Buffer.from([0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])); } catch {}
    cleanupStream(streamId, false);
  } else if (type === FRAME_DATA) {
    if (st.state === 'open' && !st.sock.destroyed) {
      try { st.sock.write(payload); } catch { cleanupStream(streamId, true); }
    }
  } else if (type === FRAME_CLOSE) {
    clearTimeout(st.timer);
    streams.delete(streamId);
    try { st.sock.end(); } catch {}
  }
}

function cleanupStream(streamId, notifyMac) {
  const st = streams.get(streamId);
  if (!st) return;
  clearTimeout(st.timer);
  streams.delete(streamId);
  try { st.sock.destroy(); } catch {}
  if (notifyMac && activeWS && activeWS.open) {
    activeWS.sendTunnel(FRAME_CLOSE, streamId);
  }
}

// MARK: HTTP + WebSocket upgrade server (0.0.0.0:10880)

const wsHttpServer = http.createServer((req, res) => {
  res.writeHead(200, { 'Content-Type': 'text/plain' });
  res.end('ok');
});

wsHttpServer.on('upgrade', (req, socket) => {
  try {
    const url = new URL(req.url || '/', 'http://localhost');
    const auth = req.headers.authorization || '';
    const bearer = auth.startsWith('Bearer ') ? auth.slice(7).trim() : '';
    const given = url.searchParams.get('token') || bearer;
    const key = req.headers['sec-websocket-key'];
    if (!key || !tokenMatches(given)) {
      socket.write('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n');
      socket.destroy();
      return;
    }
    const accept = crypto
      .createHash('sha1')
      .update(key + '258EAFA5-E914-47CF-A7CA-C5AB0DC85B11')
      .digest('base64');
    socket.write(
      'HTTP/1.1 101 Switching Protocols\r\n'
      + 'Upgrade: websocket\r\n'
      + 'Connection: Upgrade\r\n'
      + `Sec-WebSocket-Accept: ${accept}\r\n\r\n`
    );
    if (activeWS) activeWS.close();
    activeWS = new WsConn(socket);
    writeStatus();
  } catch {
    try { socket.destroy(); } catch {}
  }
});

// MARK: Local SOCKS5 server (127.0.0.1:1080)

function connectDirectFallback(clientSock, host, port) {
  lastFallbackAt = Date.now();
  writeStatus();
  const remote = net.connect({ host, port });
  let replied = false;
  remote.setTimeout(20000);
  remote.on('connect', () => {
    replied = true;
    remote.setTimeout(0);
    if (!clientSock.destroyed) {
      clientSock.write(Buffer.from([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]));
      clientSock.pipe(remote);
      remote.pipe(clientSock);
    }
  });
  remote.on('timeout', () => remote.destroy());
  remote.on('error', () => {
    if (!replied && !clientSock.destroyed) {
      try { clientSock.write(Buffer.from([0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])); } catch {}
    }
    try { clientSock.destroy(); } catch {}
  });
  clientSock.on('error', () => remote.destroy());
  clientSock.on('close', () => remote.destroy());
}

const socksServer = net.createServer((sock) => {
  lastActivity = Date.now();
  sock.setNoDelay(true);
  let stage = 'greeting';
  let buf = Buffer.alloc(0);

  const onHandshakeData = (chunk) => {
    buf = buf.length ? Buffer.concat([buf, chunk]) : chunk;

    if (stage === 'greeting') {
      if (buf.length < 2) return;
      if (buf[0] !== 0x05) { sock.destroy(); return; }
      const nmethods = buf[1];
      if (buf.length < 2 + nmethods) return;
      buf = buf.subarray(2 + nmethods);
      stage = 'request';
      sock.write(Buffer.from([0x05, 0x00]));
    }

    if (stage === 'request') {
      if (buf.length < 4) return;
      if (buf[0] !== 0x05 || buf[1] !== 0x01) {
        sock.write(Buffer.from([0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0]));
        sock.destroy();
        return;
      }
      const atyp = buf[3];
      let host = '';
      let offset = 4;
      if (atyp === 0x01) {
        if (buf.length < 10) return;
        host = `${buf[4]}.${buf[5]}.${buf[6]}.${buf[7]}`;
        offset = 8;
      } else if (atyp === 0x03) {
        if (buf.length < 5) return;
        const len = buf[4];
        if (buf.length < 5 + len + 2) return;
        host = buf.subarray(5, 5 + len).toString('utf8');
        offset = 5 + len;
      } else if (atyp === 0x04) {
        if (buf.length < 22) return;
        const parts = [];
        for (let i = 0; i < 16; i += 2) parts.push(buf.readUInt16BE(4 + i).toString(16));
        host = parts.join(':');
        offset = 20;
      } else {
        sock.write(Buffer.from([0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0]));
        sock.destroy();
        return;
      }
      const port = buf.readUInt16BE(offset);
      const leftover = buf.subarray(offset + 2);
      buf = Buffer.alloc(0);
      sock.removeListener('data', onHandshakeData);
      stage = 'bridged';

      if (!activeWS || !activeWS.open) {
        connectDirectFallback(sock, host, port);
        if (leftover.length) sock.unshift(leftover);
        return;
      }

      const streamId = nextStreamId++;
      if (nextStreamId > 0x7fffffff) nextStreamId = 1;
      sock.pause();
      const timer = setTimeout(() => {
        try { sock.write(Buffer.from([0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])); } catch {}
        cleanupStream(streamId, true);
      }, 20000);
      streams.set(streamId, { sock, state: 'opening', timer });

      sock.on('data', (data) => {
        lastActivity = Date.now();
        if (!activeWS || !activeWS.open) { cleanupStream(streamId, false); return; }
        const CHUNK = 32768;
        for (let i = 0; i < data.length; i += CHUNK) {
          activeWS.sendTunnel(FRAME_DATA, streamId, data.subarray(i, i + CHUNK));
        }
      });
      sock.on('end', () => cleanupStream(streamId, true));
      sock.on('close', () => cleanupStream(streamId, true));
      sock.on('error', () => cleanupStream(streamId, true));

      activeWS.sendTunnel(FRAME_OPEN, streamId, Buffer.from(JSON.stringify({ host, port })));
      if (leftover.length) sock.unshift(leftover);
    }
  };

  sock.on('data', onHandshakeData);
  sock.on('error', () => { try { sock.destroy(); } catch {} });
});

setInterval(() => {
  if (streams.size === 0 && Date.now() - lastActivity > IDLE_MS) {
    process.exit(0);
  }
}, 60000).unref();

let listening = 0;
function markReady() {
  listening++;
  if (listening === 2) {
    writeStatus();
    try { fs.writeFileSync(READY_FILE, String(process.pid)); } catch {}
  }
}

socksServer.listen(SOCKS_PORT, '127.0.0.1', markReady);
wsHttpServer.listen(WS_PORT, '0.0.0.0', markReady);
"""#
}

// MARK: - Mac Outbound TCP Stream (respects Mac system / manual proxy)

private final class MacTunnelStream: @unchecked Sendable {
    private let streamId: UInt32
    private let targetHost: String
    private let targetPort: UInt16
    private let onOpenOK: @Sendable (UInt32) -> Void
    private let onOpenErr: @Sendable (UInt32, String) -> Void
    private let onData: @Sendable (UInt32, Data) -> Void
    private let onClose: @Sendable (UInt32) -> Void

    private let queue = DispatchQueue(label: "com.notchi.cloud-relay.stream", qos: .userInitiated)
    private var connection: NWConnection?
    private var closed = false
    private var openNotified = false
    private var handshakeBuffer = Data()

    private enum Mode {
        case direct
        case httpConnect(proxyHost: String, proxyPort: UInt16)
        case socks5(proxyHost: String, proxyPort: UInt16)
    }

    init(
        streamId: UInt32,
        targetHost: String,
        targetPort: UInt16,
        onOpenOK: @escaping @Sendable (UInt32) -> Void,
        onOpenErr: @escaping @Sendable (UInt32, String) -> Void,
        onData: @escaping @Sendable (UInt32, Data) -> Void,
        onClose: @escaping @Sendable (UInt32) -> Void
    ) {
        self.streamId = streamId
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.onOpenOK = onOpenOK
        self.onOpenErr = onOpenErr
        self.onData = onData
        self.onClose = onClose
    }

    func start() {
        queue.async { [self] in
            let mode = Self.resolveMode()
            let connectHost: String
            let connectPort: UInt16
            switch mode {
            case .direct:
                connectHost = targetHost
                connectPort = targetPort
            case .httpConnect(let h, let p), .socks5(let h, let p):
                connectHost = h
                connectPort = p
            }

            guard let nwPort = NWEndpoint.Port(rawValue: connectPort) else {
                failOpen("Invalid port")
                return
            }

            let params = NWParameters.tcp
            if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
                tcp.noDelay = true
                tcp.connectionTimeout = 15
            }

            let conn = NWConnection(host: NWEndpoint.Host(connectHost), port: nwPort, using: params)
            connection = conn

            conn.stateUpdateHandler = { [weak self] state in
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    switch mode {
                    case .direct:
                        self.notifyOpenOK()
                        self.readLoop()
                    case .httpConnect:
                        self.beginHTTPConnectHandshake()
                    case .socks5:
                        self.beginSOCKS5Handshake()
                    }
                case .failed(let error):
                    self.failOrClose(error.localizedDescription)
                case .cancelled:
                    self.failOrClose("Cancelled")
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    func sendToRemote(_ data: Data) {
        queue.async { [self] in
            guard !closed, let conn = connection, !data.isEmpty else { return }
            conn.send(content: data, completion: .contentProcessed { [weak self] error in
                if let error {
                    self?.failOrClose(error.localizedDescription)
                }
            })
        }
    }

    func close() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            connection?.stateUpdateHandler = nil
            connection?.cancel()
            connection = nil
        }
    }

    // MARK: - Proxy handshakes

    private func beginHTTPConnectHandshake() {
        let authority = targetHost.contains(":") ? "[\(targetHost)]:\(targetPort)" : "\(targetHost):\(targetPort)"
        let req = "CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\nProxy-Connection: Keep-Alive\r\n\r\n"
        connection?.send(content: Data(req.utf8), completion: .contentProcessed { [weak self] error in
            if let error {
                self?.failOpen(error.localizedDescription)
                return
            }
            self?.readHTTPConnectResponse()
        })
    }

    private func readHTTPConnectResponse() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let error {
                self.failOpen(error.localizedDescription)
                return
            }
            if let data, !data.isEmpty {
                self.handshakeBuffer.append(data)
                let marker = Data("\r\n\r\n".utf8)
                if let range = self.handshakeBuffer.range(of: marker) {
                    let headerData = self.handshakeBuffer.subdata(in: 0..<range.lowerBound)
                    let leftover = self.handshakeBuffer.subdata(in: range.upperBound..<self.handshakeBuffer.endIndex)
                    self.handshakeBuffer.removeAll(keepingCapacity: false)
                    let header = String(decoding: headerData, as: UTF8.self)
                    let statusLine = header.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
                    if statusLine.contains(" 200") {
                        self.notifyOpenOK()
                        if !leftover.isEmpty { self.onData(self.streamId, leftover) }
                        self.readLoop()
                    } else {
                        self.failOpen("Proxy CONNECT failed: \(statusLine)")
                    }
                    return
                }
                if self.handshakeBuffer.count > 16_384 {
                    self.failOpen("Proxy response too large")
                    return
                }
            }
            if isComplete {
                self.failOpen("Proxy closed during CONNECT")
                return
            }
            self.readHTTPConnectResponse()
        }
    }

    private func beginSOCKS5Handshake() {
        let greeting = Data([0x05, 0x01, 0x00])
        connection?.send(content: greeting, completion: .contentProcessed { [weak self] error in
            if let error {
                self?.failOpen(error.localizedDescription)
                return
            }
            self?.readExact(2) { [weak self] reply in
                guard let self, !self.closed else { return }
                guard reply.count == 2, reply[0] == 0x05, reply[1] == 0x00 else {
                    self.failOpen("SOCKS5 auth failed")
                    return
                }
                self.sendSOCKS5Connect()
            }
        })
    }

    private func sendSOCKS5Connect() {
        let hostBytes = Data(targetHost.utf8)
        guard hostBytes.count <= 255 else {
            failOpen("Host too long for SOCKS5")
            return
        }
        var req = Data(capacity: 7 + hostBytes.count)
        req.append(contentsOf: [0x05, 0x01, 0x00, 0x03, UInt8(hostBytes.count)])
        req.append(hostBytes)
        req.append(UInt8((targetPort >> 8) & 0xff))
        req.append(UInt8(targetPort & 0xff))
        connection?.send(content: req, completion: .contentProcessed { [weak self] error in
            if let error {
                self?.failOpen(error.localizedDescription)
                return
            }
            self?.readSOCKS5Reply()
        })
    }

    private func readSOCKS5Reply() {
        readExact(4) { [weak self] head in
            guard let self, !self.closed else { return }
            guard head.count == 4, head[0] == 0x05, head[1] == 0x00 else {
                self.failOpen("SOCKS5 connect rejected")
                return
            }
            switch head[3] {
            case 0x01:
                self.readExact(6) { [weak self] _ in
                    guard let self, !self.closed else { return }
                    self.notifyOpenOK()
                    self.readLoop()
                }
            case 0x04:
                self.readExact(18) { [weak self] _ in
                    guard let self, !self.closed else { return }
                    self.notifyOpenOK()
                    self.readLoop()
                }
            case 0x03:
                self.readExact(1) { [weak self] lenBuf in
                    guard let self, !self.closed, let len = lenBuf.first else { return }
                    self.readExact(Int(len) + 2) { [weak self] _ in
                        guard let self, !self.closed else { return }
                        self.notifyOpenOK()
                        self.readLoop()
                    }
                }
            default:
                self.failOpen("SOCKS5 unknown ATYP")
            }
        }
    }

    private func readExact(_ count: Int, completion: @escaping (Data) -> Void) {
        if handshakeBuffer.count >= count {
            let chunk = handshakeBuffer.subdata(in: 0..<count)
            handshakeBuffer.removeSubrange(0..<count)
            completion(chunk)
            return
        }
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let error {
                self.failOpen(error.localizedDescription)
                return
            }
            if let data, !data.isEmpty {
                self.handshakeBuffer.append(data)
            }
            if self.handshakeBuffer.count >= count {
                let chunk = self.handshakeBuffer.subdata(in: 0..<count)
                self.handshakeBuffer.removeSubrange(0..<count)
                completion(chunk)
            } else if isComplete {
                self.failOpen("Proxy closed prematurely")
            } else {
                self.readExact(count, completion: completion)
            }
        }
    }

    // MARK: - Steady-state read loop

    private func readLoop() {
        if !handshakeBuffer.isEmpty {
            let leftover = handshakeBuffer
            handshakeBuffer.removeAll(keepingCapacity: false)
            onData(streamId, leftover)
        }
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.onData(self.streamId, data)
            }
            if isComplete || error != nil {
                self.finishClosed()
                return
            }
            self.readLoop()
        }
    }

    private func notifyOpenOK() {
        guard !openNotified else { return }
        openNotified = true
        onOpenOK(streamId)
    }

    private func failOpen(_ reason: String) {
        guard !closed else { return }
        closed = true
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        if !openNotified {
            onOpenErr(streamId, reason)
        } else {
            onClose(streamId)
        }
    }

    private func failOrClose(_ reason: String) {
        if !openNotified {
            failOpen(reason)
        } else {
            finishClosed()
        }
    }

    private func finishClosed() {
        guard !closed else { return }
        closed = true
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        onClose(streamId)
    }

    private static func resolveMode() -> Mode {
        guard let resolved = ProxyConfig.resolved(),
              let url = URL(string: resolved.url),
              let host = url.host, !host.isEmpty else {
            return .direct
        }
        let scheme = url.scheme?.lowercased() ?? "http"
        let port = UInt16(url.port ?? (scheme.hasPrefix("socks") ? 1080 : 80))
        if scheme.hasPrefix("socks") {
            return .socks5(proxyHost: host, proxyPort: port)
        }
        return .httpConnect(proxyHost: host, proxyPort: port)
    }
}
