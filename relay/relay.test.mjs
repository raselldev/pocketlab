// End-to-end relay test with a fake phone.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { WebSocket } from "ws";

const PORT = 18_000 + Math.floor(Math.random() * 1000);
const SECRET = "test-secret-0123456789";

test("forwards requests to the connected phone", async (t) => {
  const relay = spawn(process.execPath, ["relay.mjs"], { env: { ...process.env, PORT: String(PORT), RELAY_SECRET: SECRET } });
  t.after(() => relay.kill());
  await new Promise((resolve) => relay.stdout.on("data", (d) => String(d).includes("listening") && resolve()));

  const offline = await fetch(`http://127.0.0.1:${PORT}/x`);
  assert.equal(offline.status, 503);

  const denied = new WebSocket(`ws://127.0.0.1:${PORT}/_pocket/connect`, { headers: { Authorization: "Bearer wrong" } });
  await new Promise((resolve) => denied.on("error", resolve));

  const phone = new WebSocket(`ws://127.0.0.1:${PORT}/_pocket/connect`, { headers: { Authorization: `Bearer ${SECRET}` } });
  await new Promise((resolve) => phone.on("open", resolve));
  phone.on("message", (data) => {
    const frame = JSON.parse(data);
    const body = Buffer.from(`${frame.method} ${frame.target} ${Buffer.from(frame.body, "base64")}`).toString("base64");
    phone.send(JSON.stringify({ id: frame.id, status: 201, headers: [["Content-Type", "text/plain"], ["Connection", "close"]], body }));
  });

  const res = await fetch(`http://127.0.0.1:${PORT}/hello?x=1`, { method: "POST", body: "ping" });
  assert.equal(res.status, 201);
  assert.equal(res.headers.get("content-type"), "text/plain");
  assert.equal(await res.text(), "POST /hello?x=1 ping");
  phone.close();
});
