// Pocket Server relay.
//
// Run on any machine with a public address (VPS, fly.io, …):
//   RELAY_SECRET=long-random-string PORT=8080 node relay.mjs
// Then in the app: Settings → Public tunnel → wss://your-host/_pocket/connect + the same secret.
// Put a TLS terminator (Caddy, nginx, the platform's load balancer) in front for https/wss.

import http from "node:http";
import { randomUUID, timingSafeEqual } from "node:crypto";
import { WebSocketServer } from "ws";

const PORT = Number(process.env.PORT || 8080);
const SECRET = process.env.RELAY_SECRET || "";
const TIMEOUT_MS = Number(process.env.RELAY_TIMEOUT_MS || 30_000);
const MAX_BODY = 10 * 1024 * 1024;
const HOP_BY_HOP = new Set(["connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "te", "trailer", "content-length"]);

if (SECRET.length < 16) {
  console.error("Set RELAY_SECRET to at least 16 characters.");
  process.exit(1);
}

let phone = null;              // the connected Pocket Server
const pending = new Map();     // id -> { res, timer }

function secretMatches(header) {
  const presented = Buffer.from((header || "").replace(/^Bearer\s+/i, ""));
  const expected = Buffer.from(SECRET);
  return presented.length === expected.length && timingSafeEqual(presented, expected);
}

const wss = new WebSocketServer({ noServer: true, maxPayload: MAX_BODY * 2 });

wss.on("connection", (socket) => {
  if (phone) phone.close(4000, "replaced by a newer connection");
  phone = socket;
  console.log("phone connected");
  socket.isAlive = true;
  socket.on("pong", () => { socket.isAlive = true; });
  socket.on("message", (data) => {
    let frame;
    try { frame = JSON.parse(data.toString()); } catch { return; }
    const entry = pending.get(frame.id);
    if (!entry) return;
    pending.delete(frame.id);
    clearTimeout(entry.timer);
    const headers = {};
    for (const [name, value] of frame.headers || []) {
      const key = name.toLowerCase();
      if (HOP_BY_HOP.has(key)) continue;
      headers[key] = headers[key] ? [].concat(headers[key], value) : value;
    }
    const body = Buffer.from(frame.body || "", "base64");
    headers["content-length"] = String(body.length);
    entry.res.writeHead(frame.status || 502, headers);
    entry.res.end(body);
  });
  socket.on("close", () => {
    if (phone === socket) phone = null;
    console.log("phone disconnected");
  });
});

// Keep NAT mappings alive and drop dead sockets.
setInterval(() => {
  if (!phone) return;
  if (!phone.isAlive) { phone.terminate(); phone = null; return; }
  phone.isAlive = false;
  phone.ping();
}, 20_000);

const server = http.createServer((req, res) => {
  if (req.url === "/_pocket/health") {
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ phone: Boolean(phone), pending: pending.size }));
    return;
  }
  if (!phone) {
    res.writeHead(503, { "content-type": "text/plain" });
    res.end("Pocket Server is offline\n");
    return;
  }
  const chunks = [];
  let size = 0;
  req.on("data", (chunk) => {
    size += chunk.length;
    if (size > MAX_BODY) { res.writeHead(413).end(); req.destroy(); return; }
    chunks.push(chunk);
  });
  req.on("end", () => {
    if (res.writableEnded) return;
    const id = randomUUID();
    const headers = [];
    for (let i = 0; i < req.rawHeaders.length; i += 2) {
      const name = req.rawHeaders[i];
      if (!HOP_BY_HOP.has(name.toLowerCase())) headers.push([name, req.rawHeaders[i + 1]]);
    }
    const forwardedFor = [req.headers["x-forwarded-for"], req.socket.remoteAddress].filter(Boolean).join(", ");
    headers.push(["X-Forwarded-For", forwardedFor]);
    const timer = setTimeout(() => {
      pending.delete(id);
      res.writeHead(504, { "content-type": "text/plain" }).end("Pocket Server did not respond in time\n");
    }, TIMEOUT_MS);
    pending.set(id, { res, timer });
    phone.send(JSON.stringify({ id, method: req.method, target: req.url, headers, body: Buffer.concat(chunks).toString("base64") }));
  });
});

server.on("upgrade", (req, socket, head) => {
  if (new URL(req.url, "http://x").pathname !== "/_pocket/connect" || !secretMatches(req.headers.authorization)) {
    socket.write("HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n");
    socket.destroy();
    return;
  }
  wss.handleUpgrade(req, socket, head, (ws) => wss.emit("connection", ws, req));
});

server.listen(PORT, () => console.log(`pocket relay listening on :${PORT}`));
