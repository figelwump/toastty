import { env, exports } from "cloudflare:workers";
import { runInDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import sessionFixture from "../../../../Tests/RemoteProtocol/Fixtures/v1/push-session.json";
import taskFixture from "../../../../Tests/RemoteProtocol/Fixtures/v1/push-task.json";
import { policy } from "../../src/relay-protocol";
import { RelayStore } from "../../src/relay-store";
import verificationFixture from "../../../../Tests/RemoteProtocol/Fixtures/v1/push-verification.json";

// Failure modes: proof before begin response; lost HTTP responses; expired or
// replayed proof; reversed enrollment order; cross-role credentials; revocation
// during APNs I/O; repeated sends; malformed/big requests; and cache eviction.
const configuration = env as RelayEnv;
const outbound = vi.fn<typeof fetch>();
const token = "ab".repeat(32);
const pairingID = sessionFixture.toastty.pairingID;
const encode = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
function attempt(deviceToken = token) {
  return {
    registrationID: crypto.randomUUID(), deviceToken, pairingID,
    managementToken: encode(crypto.getRandomValues(new Uint8Array(32))),
    sendToken: encode(crypto.getRandomValues(new Uint8Array(32)))
  };
}
type Attempt = ReturnType<typeof attempt>;
interface VerificationPayload { toastty: { nonce: string; registrationID: string; pairingID: string } }
function call(path: string, method: string, body?: unknown, credential?: string) {
  return exports.default.fetch(`https://relay.test${path}`, {
    method,
    headers: { "content-type": "application/json", "CF-Connecting-IP": "192.0.2.10", ...(credential ? { authorization: `Bearer ${credential}` } : {}) },
    body: body === undefined ? undefined : JSON.stringify(body)
  });
}
function registrationPath(value: Attempt) { return `/v1/registrations/${value.registrationID}`; }
function pushPayload(index = outbound.mock.calls.length - 1): VerificationPayload {
  return JSON.parse(String(outbound.mock.calls[index][1]?.body)) as VerificationPayload;
}
async function enroll(value = attempt()) {
  const response = await call("/v1/registrations", "POST", value);
  expect(response.status).toBe(201);
  const nonce = pushPayload().toastty.nonce;
  const completed = await call(`${registrationPath(value)}/complete`, "POST", { nonce }, value.managementToken);
  expect(completed.status).toBe(200);
  return { value, nonce };
}
function send(value: Attempt, overrides: Record<string, unknown> = {}) {
  return call(`${registrationPath(value)}/notifications`, "POST", {
    eventID: sessionFixture.toastty.eventID,
    conversationID: sessionFixture.toastty.conversationID,
    sessionTitle: sessionFixture.aps.alert.title,
    status: "ready", ...overrides
  }, value.sendToken);
}

function sendTask(value: Attempt, overrides: Record<string, unknown> = {}) {
  return call(`${registrationPath(value)}/notifications`, "POST", {
    kind: "task",
    eventID: taskFixture.toastty.eventID,
    taskID: taskFixture.toastty.taskID,
    conversationID: taskFixture.toastty.conversationID,
    reason: "question",
    taskTitle: "iOS task support",
    detail: "Should the badge count tasks or sessions?",
    pullRequestNumber: null, ...overrides
  }, value.sendToken);
}
function lastPayload() { return JSON.parse(String(outbound.mock.calls.at(-1)?.[1]?.body)); }

let publicKey: CryptoKey;
beforeEach(async () => {
  // Clear only the application's tables. The current workerd version crashes
  // in its runtime-wide reset helper, which also touches the test runner.
  await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) => {
    for (const table of ["registrations", "limits", "events", "provider_token"]) {
      state.storage.sql.exec(`DELETE FROM ${table}`);
    }
  });
  const keys = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  if (!("privateKey" in keys)) throw new Error("Expected an asymmetric test key pair");
  publicKey = keys.publicKey;
  const exported = await crypto.subtle.exportKey("pkcs8", keys.privateKey);
  if (!(exported instanceof ArrayBuffer)) throw new Error("Expected binary PKCS8 test key");
  const pkcs8 = new Uint8Array(exported);
  configuration.APNS_PRIVATE_KEY = `-----BEGIN PRIVATE KEY-----\n${btoa(String.fromCharCode(...pkcs8))}\n-----END PRIVATE KEY-----`;
  configuration.PUSH_ENABLED = "true";
  outbound.mockReset().mockResolvedValue(new Response(null, { status: 200 }));
  vi.stubGlobal("fetch", outbound);
});
afterEach(() => { vi.unstubAllGlobals(); });

describe("account-free registration and session alerts", () => {
  it("proves receipt before enabling a grant and matches the shared payloads", async () => {
    const value = attempt();
    const response = await call("/v1/registrations", "POST", value);
    expect(response.status).toBe(201);
    const receipt = await response.json<{ registrationID: string; state: string; expiresAt: number }>();
    const verification = JSON.parse(String(outbound.mock.calls[0][1]?.body));
    expect(verification).toEqual({ ...verificationFixture, toastty: {
      ...verificationFixture.toastty, registrationID: value.registrationID, nonce: verification.toastty.nonce
    } });
    expect(receipt).toEqual({ registrationID: value.registrationID, state: "pending", expiresAt: expect.any(Number) });
    expect(receipt.expiresAt).toBeGreaterThan(Date.now() / 1000);
    expect(JSON.stringify(receipt)).not.toContain(verification.toastty.nonce);
    expect((await send(value)).status).toBe(409);
    expect((await call(`${registrationPath(value)}/complete`, "POST", { nonce: value.sendToken }, value.managementToken)).status).toBe(403);
    expect((await call(`${registrationPath(value)}/complete`, "POST", { nonce: verification.toastty.nonce }, value.sendToken)).status).toBe(401);
    expect((await call(`${registrationPath(value)}/complete`, "POST", { nonce: verification.toastty.nonce }, value.managementToken)).status).toBe(200);
    expect((await send(value)).status).toBe(202);
    expect(JSON.parse(String(outbound.mock.calls[1][1]?.body))).toEqual({ ...sessionFixture, toastty: {
      ...sessionFixture.toastty, registrationID: value.registrationID
    } });
    const headers = new Headers(outbound.mock.calls[1][1]?.headers);
    expect(headers.get("apns-topic")).toBe("com.giantthings.toastty.mobile.dev");
    expect(headers.get("apns-push-type")).toBe("alert");
    expect(outbound.mock.calls[1][1]?.redirect).toBe("manual");
  });

  it("allows completion while the verification request is still awaiting APNs", async () => {
    const value = attempt();
    let release!: () => void;
    let received!: (nonce: string) => void;
    const receipt = new Promise<string>(resolve => { received = resolve; });
    outbound.mockImplementationOnce(async (_url, init) => {
      received((JSON.parse(String(init?.body)) as VerificationPayload).toastty.nonce);
      await new Promise<void>(resolve => { release = resolve; });
      return new Response(null, { status: 200 });
    });
    const beginning = call("/v1/registrations", "POST", value);
    const nonce = await receipt;
    const complete = await call(`${registrationPath(value)}/complete`, "POST", { nonce }, value.managementToken);
    expect(complete.status).toBe(200);
    release();
    await beginning;
    await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) => {
      const row = state.storage.sql.exec<{ verification_outcome: string | null; verification_refresh: number }>(
        "SELECT verification_outcome, verification_refresh FROM registrations WHERE id = ?", value.registrationID).one();
      expect(row.verification_outcome).toBeNull();
      expect(row.verification_refresh).toBe(0);
    });
    expect((await call(registrationPath(value), "GET", undefined, value.managementToken)).status).toBe(200);
    expect((await send(value)).status).toBe(202);
  });

  it("retries begin and complete without another verification notification", async () => {
    const value = attempt();
    await call("/v1/registrations", "POST", value);
    const nonce = pushPayload().toastty.nonce;
    const retry = await call("/v1/registrations", "POST", value);
    expect(retry.status).toBe(202);
    expect(outbound).toHaveBeenCalledTimes(1);
    for (let i = 0; i < 2; i++) {
      expect((await call(`${registrationPath(value)}/complete`, "POST", { nonce }, value.managementToken)).status).toBe(200);
    }
    expect((await call("/v1/registrations", "POST", { ...value, deviceToken: "cd".repeat(32) })).status).toBe(409);
    expect(outbound).toHaveBeenCalledTimes(1);
  });

  it("does not let an older proof replace a newer active registration", async () => {
    const first = attempt();
    await call("/v1/registrations", "POST", first);
    const oldNonce = pushPayload().toastty.nonce;
    const { value: second } = await enroll();
    expect((await call(`${registrationPath(first)}/complete`, "POST", { nonce: oldNonce }, first.managementToken)).status).toBe(409);
    expect((await send(second)).status).toBe(202);
  });

  it("keeps the previous active grant until a replacement proves receipt", async () => {
    const { value: first } = await enroll();
    const second = attempt();
    await call("/v1/registrations", "POST", second);
    const nonce = pushPayload().toastty.nonce;
    expect((await send(first)).status).toBe(202);
    await call(`${registrationPath(second)}/complete`, "POST", { nonce }, second.managementToken);
    expect((await send(first, { eventID: crypto.randomUUID() })).status).toBe(410);
    expect((await send(second)).status).toBe(202);
  });

  it("does not expose management status or accept sends with the wrong role", async () => {
    const { value } = await enroll();
    expect((await call(registrationPath(value), "GET", undefined, value.sendToken)).status).toBe(401);
    expect((await call(`${registrationPath(value)}/notifications`, "POST", {}, value.managementToken)).status).toBe(401);
    expect((await call(registrationPath(value), "DELETE", undefined, attempt().sendToken)).status).toBe(401);
    expect((await call(registrationPath(value), "DELETE", undefined, value.sendToken)).status).toBe(204);
    expect((await send(value)).status).toBe(410);
    expect((await call(registrationPath(value), "DELETE", undefined, value.managementToken)).status).toBe(204);
  });

  it("does not repeat an event after an ambiguous APNs outcome", async () => {
    const { value } = await enroll();
    outbound.mockRejectedValueOnce(new Error("network failed after send"));
    expect((await send(value)).status).toBe(502);
    const duplicate = await send(value);
    expect(duplicate.status).toBe(409);
    expect(outbound).toHaveBeenCalledTimes(2);
  });

  it("deduplicates successful sends and disables an unregistered destination", async () => {
    const { value } = await enroll();
    expect((await send(value)).status).toBe(202);
    expect((await send(value)).status).toBe(202);
    expect(outbound).toHaveBeenCalledTimes(2);
    outbound.mockResolvedValueOnce(new Response('{"reason":"Unregistered"}', { status: 410 }));
    expect((await send(value, { eventID: crypto.randomUUID() })).status).toBe(410);
    expect((await call(registrationPath(value), "GET", undefined, value.managementToken)).status).toBe(410);
  });

  it("rejects oversized, malformed and caller-selected notification content", async () => {
    expect((await call("/v1/registrations", "POST", { ...attempt(), unexpected: true })).status).toBe(400);
    expect((await call("/v1/registrations", "POST", { ...attempt(), deviceToken: "not-a-token" })).status).toBe(400);
    expect((await call("/v1/registrations", "POST", { data: "x".repeat(4097) })).status).toBe(413);
    const { value } = await enroll();
    expect((await send(value, { sessionTitle: "😀".repeat(129) })).status).toBe(400);
    expect((await send(value, { sessionTitle: "bad\u0000title" })).status).toBe(400);
    expect((await send(value, { body: "caller content" })).status).toBe(400);
    expect(outbound).toHaveBeenCalledTimes(1);
  });

  it("limits verification sends without disclosing an existing nonce", async () => {
    for (let i = 0; i < 3; i++) expect((await call("/v1/registrations", "POST", attempt())).status).toBe(201);
    const limited = await call("/v1/registrations", "POST", attempt());
    expect(limited.status).toBe(429);
    expect(Number(limited.headers.get("retry-after"))).toBeGreaterThan(0);
    expect(outbound).toHaveBeenCalledTimes(3);
  });

  it("persists its provider JWT for reuse and signs valid ES256", async () => {
    const first = await enroll();
    const original = new Headers(outbound.mock.calls[0][1]?.headers).get("authorization")!.slice(7);
    const [header, payload, signature] = original.split(".");
    expect(JSON.parse(atob(header.replaceAll("-", "+").replaceAll("_", "/")))).toEqual({ alg: "ES256", kid: "TESTKEY001" });
    expect(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, publicKey,
      Uint8Array.from(atob(signature.replaceAll("-", "+").replaceAll("_", "/")), c => c.charCodeAt(0)),
      new TextEncoder().encode(`${header}.${payload}`))).toBe(true);
    const persisted = await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) =>
      state.storage.sql.exec<{ token: string }>("SELECT token FROM provider_token WHERE id = 1").one().token);
    expect(persisted).toBe(original);
    await send(first.value);
    expect(new Headers(outbound.mock.calls[1][1]?.headers).get("authorization")).toBe(`bearer ${original}`);
  });

  it("expires pending proof without relying on alarm timing", async () => {
    const value = attempt();
    await call("/v1/registrations", "POST", value);
    const nonce = pushPayload().toastty.nonce;
    const stub = configuration.PUSH_STATE.getByName("relay-v1");
    await runInDurableObject(stub, (_instance, state) => {
      state.storage.sql.exec("UPDATE registrations SET expires_at = 1 WHERE id = ?", value.registrationID);
    });
    expect((await call(`${registrationPath(value)}/complete`, "POST", { nonce }, value.managementToken)).status).toBe(410);
  });

  it("does not resend begin while its first verification request is in flight", async () => {
    const value = attempt();
    let release!: () => void;
    let received!: () => void;
    const started = new Promise<void>(resolve => { received = resolve; });
    outbound.mockImplementationOnce(async () => {
      received();
      await new Promise<void>(resolve => { release = resolve; });
      return new Response(null, { status: 200 });
    });
    const first = call("/v1/registrations", "POST", value);
    await started;
    expect((await call("/v1/registrations", "POST", value)).status).toBe(202);
    expect(outbound).toHaveBeenCalledTimes(1);
    release();
    expect((await first).status).toBe(201);
  });

  it("keeps revocation final when a verification response arrives later", async () => {
    const value = attempt();
    let release!: () => void;
    let received!: (nonce: string) => void;
    const started = new Promise<string>(resolve => { received = resolve; });
    outbound.mockImplementationOnce(async (_url, init) => {
      received((JSON.parse(String(init?.body)) as VerificationPayload).toastty.nonce);
      await new Promise<void>(resolve => { release = resolve; });
      return new Response(null, { status: 200 });
    });
    const beginning = call("/v1/registrations", "POST", value);
    const nonce = await started;
    expect((await call(registrationPath(value), "DELETE", undefined, value.managementToken)).status).toBe(204);
    expect((await call(`${registrationPath(value)}/complete`, "POST", { nonce }, value.managementToken)).status).toBe(410);
    release();
    expect((await beginning).status).toBe(410);
    expect((await send(value)).status).toBe(410);
  });

  it("keeps revocation final when an already accepted send finishes later", async () => {
    const { value } = await enroll();
    let release!: () => void;
    let received!: () => void;
    const started = new Promise<void>(resolve => { received = resolve; });
    outbound.mockImplementationOnce(async () => {
      received();
      await new Promise<void>(resolve => { release = resolve; });
      return new Response(null, { status: 200 });
    });
    const sending = send(value);
    await started;
    await call(registrationPath(value), "DELETE", undefined, value.managementToken);
    release();
    expect((await sending).status).toBe(202);
    expect((await send(value, { eventID: crypto.randomUUID() })).status).toBe(410);
  });

  it("does not reactivate an older proof after the newer grant has been revoked", async () => {
    const older = attempt();
    await call("/v1/registrations", "POST", older);
    const nonce = pushPayload().toastty.nonce;
    const { value: newer } = await enroll();
    await call(registrationPath(newer), "DELETE", undefined, newer.managementToken);
    expect((await call(`${registrationPath(older)}/complete`, "POST", { nonce }, older.managementToken)).status).toBe(409);
  });

  it("can finish proof after an ambiguous begin response without another push", async () => {
    const value = attempt();
    outbound.mockRejectedValueOnce(new Error("connection lost after write"));
    expect((await call("/v1/registrations", "POST", value)).status).toBe(503);
    const nonce = pushPayload().toastty.nonce;
    expect((await call("/v1/registrations", "POST", value)).status).toBe(202);
    expect((await call(`${registrationPath(value)}/complete`, "POST", { nonce }, value.managementToken)).status).toBe(200);
    expect(outbound).toHaveBeenCalledTimes(1);
  });

  it("preserves emoji joiners and keeps status messages fixed", async () => {
    const { value } = await enroll();
    const title = "Review 👩🏽‍💻 changes";
    expect((await send(value, { sessionTitle: title, status: "needs_approval" })).status).toBe(202);
    const payload = JSON.parse(String(outbound.mock.calls[1][1]?.body));
    expect(payload.aps.alert).toEqual({ title, body: "Needs approval" });
    expect((await send(value, { eventID: crypto.randomUUID(), sessionTitle: "line\u2028break" })).status).toBe(400);
  });

  it("stores only credential and nonce hashes, with a short fixed verification alert", async () => {
    const value = attempt();
    const result = await call("/v1/registrations", "POST", value);
    const body = await result.json<{ expiresAt: number }>();
    const nonce = pushPayload().toastty.nonce;
    const stored = await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) =>
      JSON.stringify(state.storage.sql.exec("SELECT * FROM registrations").toArray()));
    for (const secret of [value.managementToken, value.sendToken, nonce]) expect(stored).not.toContain(secret);
    const headers = new Headers(outbound.mock.calls[0][1]?.headers);
    expect(headers.get("apns-expiration")).toBe(String(body.expiresAt));
    expect(headers.get("apns-collapse-id")).toBe("toastty-verification");
    expect(headers.get("apns-topic")).toBe("com.giantthings.toastty.mobile.dev");
  });

  it("refreshes a definitely rejected provider token once, but not other failures", async () => {
    const { value } = await enroll();
    await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) => {
      state.storage.sql.exec("UPDATE provider_token SET created_at = ?", Math.floor(Date.now() / 1000) - 1201);
    });
    outbound.mockResolvedValueOnce(new Response('{"reason":"ExpiredProviderToken"}', { status: 403 }));
    expect((await send(value)).status).toBe(202);
    expect(outbound).toHaveBeenCalledTimes(3);
    expect(new Headers(outbound.mock.calls[2][1]?.headers).get("authorization"))
      .not.toBe(new Headers(outbound.mock.calls[1][1]?.headers).get("authorization"));
    outbound.mockResolvedValueOnce(new Response('{"reason":"InternalServerError"}', { status: 500 }));
    expect((await send(value, { eventID: crypto.randomUUID() })).status).toBe(502);
    expect(outbound).toHaveBeenCalledTimes(4);
    outbound.mockResolvedValueOnce(new Response('{"reason":"ExpiredProviderToken"}', { status: 403 }));
    expect((await send(value, { eventID: crypto.randomUUID() })).status).toBe(503);
    expect(outbound).toHaveBeenCalledTimes(5);
  });

  it("normalizes Swift uppercase IDs and replaces the previous Mac pairing", async () => {
    expect(policy.eventSeconds).toBeGreaterThanOrEqual(policy.challengeSeconds);
    const { value: first } = await enroll();
    const next = { ...attempt(), pairingID: crypto.randomUUID().toUpperCase() };
    next.registrationID = next.registrationID.toUpperCase();
    await call("/v1/registrations", "POST", next);
    const nonce = pushPayload().toastty.nonce;
    expect((await call(`${registrationPath(next)}/complete`, "POST", { nonce }, next.managementToken)).status).toBe(200);
    expect((await send(first)).status).toBe(410);
    expect((await send(next)).status).toBe(202);
    const status = await call(registrationPath(next), "GET", undefined, next.managementToken);
    expect(await status.json()).toMatchObject({ state: "active", pairingID: next.pairingID.toLowerCase() });
  });

  it("rejects expired active grants before pruning and never retries uncertain server responses", async () => {
    const { value } = await enroll();
    for (const response of [new Response("upstream", { status: 502 }), new Response(null, { status: 302 })]) {
      const eventID = crypto.randomUUID();
      outbound.mockResolvedValueOnce(response);
      expect((await send(value, { eventID })).status).toBe(502);
      expect((await send(value, { eventID })).status).toBe(409);
    }
    expect(outbound).toHaveBeenCalledTimes(3);
    expect((await send(value, { sessionTitle: "\ud800" })).status).toBe(400);
    await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) => {
      state.storage.sql.exec("UPDATE registrations SET expires_at = 1");
    });
    expect((await send(value, { eventID: crypto.randomUUID() })).status).toBe(410);
  });

  it("classifies invalid APNs destinations and stays closed while disabled", async () => {
    outbound.mockResolvedValueOnce(new Response('{"reason":"BadDeviceToken"}', { status: 400 }));
    const invalid = await call("/v1/registrations", "POST", attempt());
    expect(invalid.status).toBe(422);
    expect(await invalid.json()).toEqual({ error: "invalid_device_token" });
    configuration.PUSH_ENABLED = "false";
    expect((await call("/v1/registrations", "POST", attempt())).status).toBe(503);
    expect(outbound).toHaveBeenCalledTimes(1);
  });

  it("rolls back a rate-limited event and sends the maximum multibyte title safely", async () => {
    const { value } = await enroll();
    await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) => {
      state.storage.sql.exec("INSERT INTO limits (key, count, expires_at) VALUES ('send-global', ?, ?)",
        policy.sendsGlobalPerMinute, Math.floor(Date.now() / 1000) + 60);
    });
    expect((await send(value)).status).toBe(429);
    await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) => {
      expect(state.storage.sql.exec("SELECT * FROM events").toArray()).toHaveLength(0);
      expect(state.storage.sql.exec("SELECT * FROM limits WHERE key LIKE 'send:%'").toArray()).toHaveLength(0);
      state.storage.sql.exec("DELETE FROM limits WHERE key = 'send-global'");
    });
    expect((await send(value, { sessionTitle: "😀".repeat(128) })).status).toBe(202);
    expect(new TextEncoder().encode(String(outbound.mock.calls.at(-1)?.[1]?.body)).byteLength).toBeLessThan(4096);
    expect(outbound).toHaveBeenCalledTimes(2);
  });
});

// Task alerts: the relay words each alert from a fixed reason, so a send
// credential chooses only the task title, a question, and a PR number. A Mac
// that predates them keeps sending session alerts unchanged.
describe("task alerts", () => {
  it("matches the shared task payload and keeps session alerts unchanged", async () => {
    const { value } = await enroll();
    expect((await sendTask(value)).status).toBe(202);
    expect(lastPayload()).toEqual({ ...taskFixture, toastty: { ...taskFixture.toastty, registrationID: value.registrationID } });
    const headers = new Headers(outbound.mock.calls.at(-1)?.[1]?.headers);
    expect(headers.get("apns-collapse-id")).toBe(taskFixture.toastty.eventID);
    expect((await send(value)).status).toBe(202);
    expect(lastPayload()).toEqual({ ...sessionFixture, toastty: { ...sessionFixture.toastty, registrationID: value.registrationID } });
  });

  it("words each reason with fixed text and omits a missing conversation", async () => {
    const { value } = await enroll();
    const cases: [Record<string, unknown>, { title: string; body: string }][] = [
      [{ detail: null }, { title: "iOS task support asks", body: "Waiting for your reply" }],
      [{ reason: "review", detail: null, pullRequestNumber: 263 }, { title: "PR #263 is ready for review", body: "iOS task support" }],
      [{ reason: "review", detail: null }, { title: "Ready for review", body: "iOS task support" }],
      [{ reason: "merge_stopped", detail: null, pullRequestNumber: 7 }, { title: "Merge stopped", body: "iOS task support · PR #7" }],
      [{ reason: "merge_stopped", detail: null }, { title: "Merge stopped", body: "iOS task support" }],
      [{ reason: "setup_failed", detail: null }, { title: "Setup failed", body: "iOS task support" }],
      [{ reason: "move_failed", detail: null }, { title: "Move to worktree failed", body: "iOS task support" }],
      [{ reason: "cleanup_stopped", detail: null, conversationID: null }, { title: "Cleanup stopped", body: "iOS task support" }]
    ];
    for (const [overrides, text] of cases) {
      expect((await sendTask(value, { eventID: crypto.randomUUID(), ...overrides })).status).toBe(202);
      expect(lastPayload().aps.alert).toEqual(text);
    }
    expect(lastPayload().toastty).not.toHaveProperty("conversationID");
    expect(lastPayload().toastty.taskID).toBe(taskFixture.toastty.taskID);
  });

  it("rejects task fields a reason does not carry and malformed task content", async () => {
    const { value } = await enroll();
    const rejected: Record<string, unknown>[] = [
      { kind: "session" }, { kind: "Task" }, { reason: "agent_finished" }, { reason: null },
      { taskID: "not-a-uuid" }, { conversationID: "" }, { eventID: null },
      { taskTitle: "" }, { taskTitle: "bad\u0000title" }, { taskTitle: "line\u2028break" }, { taskTitle: "😀".repeat(129) },
      { detail: "" }, { detail: "two\nlines" }, { detail: "x".repeat(513) }, { detail: 42 },
      { reason: "setup_failed", detail: "create_hook exited 1 in /Users/someone/repo" },
      { pullRequestNumber: 12 }, { reason: "setup_failed", detail: null, pullRequestNumber: 12 },
      { reason: "review", detail: null, pullRequestNumber: 0 }, { reason: "review", detail: null, pullRequestNumber: 1.5 },
      { reason: "review", detail: null, pullRequestNumber: "263" }, { reason: "review", detail: null, pullRequestNumber: 2 ** 31 }
    ];
    for (const overrides of rejected) {
      expect((await sendTask(value, { eventID: crypto.randomUUID(), ...overrides })).status, JSON.stringify(overrides)).toBe(400);
    }
    const body = { kind: "task", eventID: crypto.randomUUID(), taskID: crypto.randomUUID(), conversationID: null,
      reason: "review", taskTitle: "Title", detail: null, pullRequestNumber: null };
    const { pullRequestNumber: _omitted, ...missing } = body;
    expect((await call(`${registrationPath(value)}/notifications`, "POST", missing, value.sendToken)).status).toBe(400);
    expect((await call(`${registrationPath(value)}/notifications`, "POST", { ...body, sessionTitle: "x" }, value.sendToken)).status).toBe(400);
    // A session alert must not carry task fields either.
    expect((await send(value, { taskID: crypto.randomUUID() })).status).toBe(400);
    expect(outbound).toHaveBeenCalledTimes(1);
  });

  it("deduplicates a task event across alert kinds without spending quota", async () => {
    const { value } = await enroll();
    expect((await sendTask(value)).status).toBe(202);
    expect((await sendTask(value)).status).toBe(202);
    expect(outbound).toHaveBeenCalledTimes(2);
    // An event ID names one alert, whatever its kind.
    expect((await send(value, { eventID: taskFixture.toastty.eventID })).status).toBe(202);
    expect(outbound).toHaveBeenCalledTimes(2);
    await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) => {
      const [limit] = state.storage.sql.exec("SELECT count FROM limits WHERE key LIKE 'send:%'").toArray();
      expect(limit.count).toBe(1);
    });
  });

  it("keeps the largest task alert within Apple's payload limit", async () => {
    const { value } = await enroll();
    const quote = "\"".repeat(policy.titleBytes);
    expect((await sendTask(value, { taskTitle: "😀".repeat(128), detail: quote })).status).toBe(202);
    expect(new TextEncoder().encode(String(outbound.mock.calls.at(-1)?.[1]?.body)).byteLength).toBeLessThan(4096);
    expect((await sendTask(value, { eventID: crypto.randomUUID(), taskTitle: quote, detail: quote })).status).toBe(202);
    expect(new TextEncoder().encode(String(outbound.mock.calls.at(-1)?.[1]?.body)).byteLength).toBeLessThan(4096);
  });
});

// Production alerts: a task with the production-down mark. Only the down
// alert goes out at the Time Sensitive level. The relay words both alerts,
// so a send credential adds only a service name, a fixed task state and a
// number of minutes. A Mac that predates them sends none.
describe("production alerts", () => {
  const down = { reason: "production_down", service: "vishal.emptyos.app", taskState: "working", downMinutes: null, detail: null };
  const up = { reason: "production_up", service: "vishal.emptyos.app", downMinutes: 28, detail: null };
  const subtitle = "iOS task support";

  it("words each alert, marks only the down alert Time Sensitive, and groups a task's alerts", async () => {
    const { value } = await enroll();
    const cases: [Record<string, unknown>, { title: string; subtitle: string; body: string }, boolean][] = [
      [down, { title: "Production down: vishal.emptyos.app", subtitle, body: "The task is working on it." }, true],
      [{ ...down, taskState: "waiting", detail: "Run the prepared recovery?" },
        { title: "Production down: vishal.emptyos.app", subtitle, body: "Asks you: Run the prepared recovery?" }, true],
      [{ ...down, taskState: "waiting" }, { title: "Production down: vishal.emptyos.app", subtitle, body: "Waits for you." }, true],
      [{ ...down, taskState: "idle" }, { title: "Production down: vishal.emptyos.app", subtitle, body: "The task is idle." }, true],
      [{ ...down, taskState: "waiting", detail: "Retry?", downMinutes: 17 },
        { title: "Production down: vishal.emptyos.app", subtitle, body: "Still down after 17 min. Asks you: Retry?" }, true],
      [{ ...down, taskState: "waiting", downMinutes: 0 },
        { title: "Production down: vishal.emptyos.app", subtitle, body: "Still down after under 1 min. Waits for you." }, true],
      [up, { title: "Back up: vishal.emptyos.app", subtitle, body: "Back up after 28 min." }, false],
      [{ ...up, downMinutes: 120 }, { title: "Back up: vishal.emptyos.app", subtitle, body: "Back up after 2 h." }, false],
      [{ ...up, downMinutes: 65, conversationID: null }, { title: "Back up: vishal.emptyos.app", subtitle, body: "Back up after 1 h 5 min." }, false]
    ];
    for (const [overrides, text, timeSensitive] of cases) {
      const eventID = crypto.randomUUID();
      expect((await sendTask(value, { eventID, ...overrides })).status, JSON.stringify(overrides)).toBe(202);
      const payload = lastPayload();
      expect(payload.aps.alert).toEqual(text);
      expect(payload.aps.sound).toBe("default");
      expect(payload.aps["thread-id"]).toBe(`task-${taskFixture.toastty.taskID}`);
      if (timeSensitive) expect(payload.aps["interruption-level"]).toBe("time-sensitive");
      else expect(payload.aps).not.toHaveProperty("interruption-level");
      // A tap opens the task, as for every task alert.
      expect(payload.toastty.kind).toBe("task");
      expect(payload.toastty.taskID).toBe(taskFixture.toastty.taskID);
      expect(new Headers(outbound.mock.calls.at(-1)?.[1]?.headers).get("apns-collapse-id")).toBe(eventID);
    }
    expect(lastPayload().toastty).not.toHaveProperty("conversationID");
    // Other task alerts stay at the normal level, in no thread.
    expect((await sendTask(value, { eventID: crypto.randomUUID() })).status).toBe(202);
    expect(lastPayload().aps).toEqual(taskFixture.aps);
  });

  it("rejects keys a reason does not carry and malformed production content", async () => {
    const { value } = await enroll();
    const { downMinutes: _minutes, ...upWithoutMinutes } = up;
    const { taskState: _state, ...downWithoutState } = down;
    const rejected: Record<string, unknown>[] = [
      { ...down, service: "" }, { ...down, service: "two\nlines" }, { ...down, service: "x".repeat(513) }, { ...down, service: 42 },
      { ...down, service: null }, { ...down, taskState: "running" }, { ...down, taskState: null },
      { ...down, downMinutes: -1 }, { ...down, downMinutes: 1.5 }, { ...down, downMinutes: "17" },
      { ...down, downMinutes: policy.downMinutes + 1 },
      // Only a task that waits for the user carries its question.
      { ...down, detail: "Retry?" }, { ...down, taskState: "idle", detail: "Retry?" },
      { ...down, pullRequestNumber: 12 }, { ...up, downMinutes: null }, { ...up, detail: "Retry?" },
      { ...up, taskState: "working" }, upWithoutMinutes, downWithoutState,
      // Another reason does not carry the production keys.
      { service: "vishal.emptyos.app" }, { reason: "review", detail: null, service: "x", taskState: "working", downMinutes: null }
    ];
    for (const overrides of rejected) {
      expect((await sendTask(value, { eventID: crypto.randomUUID(), ...overrides })).status, JSON.stringify(overrides)).toBe(400);
    }
    expect(outbound).toHaveBeenCalledTimes(1);
  });

  it("keeps the largest production alert within Apple's payload limit", async () => {
    const { value } = await enroll();
    const quote = "\"".repeat(policy.titleBytes);
    expect((await sendTask(value, {
      ...down, taskTitle: quote, service: quote, taskState: "waiting", detail: quote, downMinutes: policy.downMinutes
    })).status).toBe(202);
    expect(new TextEncoder().encode(String(outbound.mock.calls.at(-1)?.[1]?.body)).byteLength).toBeLessThan(4096);
  });
});

// Preserve HTTP behavior, idempotency, and quotas while exposing only safe categories.
describe("verification diagnostics", () => {
  const header = "x-toastty-push-diagnostic";
  it("retains the Apple result for a pending retry and clears it after proof", async () => {
    const value = attempt();
    const first = await call("/v1/registrations", "POST", value);
    expect(first.status).toBe(201);
    expect(first.headers.get(header)).toBe("apple_accepted");
    const nonce = pushPayload().toastty.nonce;
    const retry = await call("/v1/registrations", "POST", value);
    expect(retry.status).toBe(202);
    expect(retry.headers.get(header)).toBe("apple_accepted");
    expect(outbound).toHaveBeenCalledTimes(1);
    expect((await call(`${registrationPath(value)}/complete`, "POST", { nonce }, value.managementToken)).status).toBe(200);
    expect((await call("/v1/registrations", "POST", value)).headers.get(header)).toBe("existing_active");
    await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) => {
      expect(state.storage.sql.exec<{ verification_outcome: string | null }>(
        "SELECT verification_outcome FROM registrations WHERE id = ?", value.registrationID
      ).one().verification_outcome).toBeNull();
    });
  });
  it.each([
    [400, "BadDeviceToken", 422, "apple_bad_device_token"],
    [400, "DeviceTokenNotForTopic", 422, "apple_token_topic_mismatch"],
    [410, "Unregistered", 422, "apple_unregistered"],
    [403, "InvalidProviderToken", 503, "apple_provider_rejected"],
    [429, "TooManyRequests", 503, "apple_rate_limited"],
    [503, "SENTINEL_PRIVATE_PROVIDER_REASON", 503, "apple_server_error"],
  ])("reports safe Apple categories for %s %s", async (status, reason, expectedStatus, diagnostic) => {
    outbound.mockResolvedValueOnce(new Response(JSON.stringify({ reason }), { status }));
    const value = attempt();
    const response = await call("/v1/registrations", "POST", value);
    expect(response.status).toBe(expectedStatus);
    expect(response.headers.get(header)).toBe(diagnostic);
    expect(await response.text()).not.toContain("SENTINEL_PRIVATE_PROVIDER_REASON");
    if (expectedStatus === 503) {
      const retry = await call("/v1/registrations", "POST", value);
      expect(retry.status).toBe(202);
      expect(retry.headers.get(header)).toBe(diagnostic);
      expect(outbound).toHaveBeenCalledTimes(1);
    }
  });
  it("retains an uncertain result without resending verification", async () => {
    outbound.mockRejectedValueOnce(new Error("SENTINEL_PRIVATE_TRANSPORT_ERROR"));
    const value = attempt();
    const response = await call("/v1/registrations", "POST", value);
    expect(response.status).toBe(503);
    expect(response.headers.get(header)).toBe("apple_transport_unknown");
    expect(await response.text()).not.toContain("SENTINEL_PRIVATE_TRANSPORT_ERROR");
    const retry = await call("/v1/registrations", "POST", value);
    expect(retry.status).toBe(202);
    expect(retry.headers.get(header)).toBe("apple_transport_unknown");
    expect(outbound).toHaveBeenCalledTimes(1);
  });
  it("does not claim Apple acceptance while the first request is still in flight", async () => {
    let release!: () => void;
    let entered!: () => void;
    const started = new Promise<void>(resolve => { entered = resolve; });
    outbound.mockImplementationOnce(async () => {
      entered();
      await new Promise<void>(resolve => { release = resolve; });
      return new Response(null, { status: 200 });
    });
    const value = attempt();
    const first = call("/v1/registrations", "POST", value);
    await started;
    const retry = await call("/v1/registrations", "POST", value);
    expect(retry.status).toBe(202);
    expect(retry.headers.get(header)).toBe("verification_result_unknown");
    release();
    expect((await first).headers.get(header)).toBe("apple_accepted");
    expect(outbound).toHaveBeenCalledTimes(1);
  });
  it.each([
    ["verify-token:", "verification_token_limit", policy.verificationPerToken],
    ["verify-ip:", "verification_ip_limit", policy.verificationPerIP],
    ["verify-global", "verification_global_limit", policy.verificationGlobal],
  ])("identifies %s without exposing its private key", async (prefix, diagnostic, maximum) => {
    expect((await call("/v1/registrations", "POST", attempt())).status).toBe(201);
    await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) => {
      state.storage.sql.exec("UPDATE limits SET count = ? WHERE key LIKE ?", maximum, prefix + "%");
    });
    const counters = await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) =>
      state.storage.sql.exec("SELECT key, count, expires_at FROM limits ORDER BY key").toArray());
    const response = await call("/v1/registrations", "POST", attempt());
    expect(response.status).toBe(429);
    expect(response.headers.get(header)).toBe(diagnostic);
    expect(Number(response.headers.get("retry-after"))).toBeGreaterThan(0);
    expect(Number(response.headers.get("retry-after"))).toBeLessThanOrEqual(3600);
    expect(await response.text()).toBe('{"error":"rate_limited"}');
    expect(outbound).toHaveBeenCalledTimes(1);
    const after = await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) =>
      state.storage.sql.exec("SELECT key, count, expires_at FROM limits ORDER BY key").toArray());
    expect(after).toEqual(counters);
  });
  it("preserves a provider setup failure without exposing its configuration", async () => {
    const originalKeyID = configuration.APNS_KEY_ID;
    try {
      configuration.APNS_KEY_ID = "SENTINEL_INVALID_KEY_ID";
      const value = attempt();
      const response = await call("/v1/registrations", "POST", value);
      expect(response.status).toBe(503);
      expect(response.headers.get(header)).toBe("provider_unavailable");
      expect(await response.text()).not.toContain("SENTINEL_INVALID_KEY_ID");
      const retry = await call("/v1/registrations", "POST", value);
      expect(retry.status).toBe(202);
      expect(retry.headers.get(header)).toBe("provider_unavailable");
      expect(outbound).not.toHaveBeenCalled();
    } finally { configuration.APNS_KEY_ID = originalKeyID; }
  });
  it("does not report a saved result as usable after verification expiry", async () => {
    const value = attempt();
    expect((await call("/v1/registrations", "POST", value)).status).toBe(201);
    await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) => {
      state.storage.sql.exec("UPDATE registrations SET expires_at = ? WHERE id = ?",
        Math.floor(Date.now() / 1000), value.registrationID);
    });
    const expired = await call("/v1/registrations", "POST", value);
    expect(expired.status).toBe(410);
    expect(expired.headers.get(header)).toBeNull();
    expect(outbound).toHaveBeenCalledTimes(1);
  });
  it.each([
    { status: 200, reason: "", expected: 201, diagnostic: "apple_accepted" },
    { status: 429, reason: "TooManyRequests", expected: 503, diagnostic: "apple_rate_limited" },
    { status: 429, reason: "TooManyProviderTokenUpdates", expected: 503, diagnostic: "apple_provider_updates_limited" },
    { status: 0, reason: "transport", expected: 503, diagnostic: "apple_transport_unknown" },
  ])("preserves provider refresh context before $diagnostic", async ({ status, reason, expected, diagnostic }) => {
    await enroll();
    await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) => {
      state.storage.sql.exec("UPDATE provider_token SET created_at = ?", Math.floor(Date.now() / 1000) - 25 * 60);
    });
    outbound.mockResolvedValueOnce(new Response('{"reason":"ExpiredProviderToken"}', { status: 403 }));
    if (status === 0) outbound.mockRejectedValueOnce(new Error("SENTINEL_TRANSPORT"));
    else outbound.mockResolvedValueOnce(new Response(reason ? JSON.stringify({ reason }) : null, { status }));
    const value = attempt();
    const response = await call("/v1/registrations", "POST", value);
    expect(response.status).toBe(expected);
    expect(response.headers.get(header)).toBe(diagnostic);
    expect(response.headers.get("x-toastty-push-provider-refresh")).toBe("attempted");
    const retry = await call("/v1/registrations", "POST", value);
    expect(retry.status).toBe(202);
    expect(retry.headers.get(header)).toBe(diagnostic);
    expect(retry.headers.get("x-toastty-push-provider-refresh")).toBe("attempted");
    expect(outbound).toHaveBeenCalledTimes(3);
  });
  it("reports an Apple 429 even when its body cannot be decoded", async () => {
    outbound.mockResolvedValueOnce(new Response("SENTINEL_NOT_JSON", { status: 429 }));
    const response = await call("/v1/registrations", "POST", attempt());
    expect(response.status).toBe(503);
    expect(response.headers.get(header)).toBe("apple_rate_limited");
    expect(await response.text()).not.toContain("SENTINEL_NOT_JSON");
  });
  it("does not let a diagnostic write failure change a successful verification response", async () => {
    const failure = vi.spyOn(RelayStore.prototype, "recordVerificationOutcome").mockImplementationOnce(() => {
      throw new Error("SENTINEL_DIAGNOSTIC_WRITE");
    });
    try {
      const response = await call("/v1/registrations", "POST", attempt());
      expect(response.status).toBe(201);
      expect(response.headers.get(header)).toBe("apple_accepted");
      expect(failure).toHaveBeenCalledTimes(1);
      expect(await response.text()).not.toContain("SENTINEL_DIAGNOSTIC_WRITE");
    } finally { failure.mockRestore(); }
  });
  it("migrates an existing database without losing its registration", async () => {
    const { value } = await enroll();
    await runInDurableObject(configuration.PUSH_STATE.getByName("relay-v1"), (_instance, state) => {
      state.storage.sql.exec("ALTER TABLE registrations DROP COLUMN verification_outcome");
      state.storage.sql.exec("ALTER TABLE registrations DROP COLUMN verification_refresh");
      const store = new RelayStore(state.storage);
      expect(store.registration(value.registrationID)?.status).toBe("active");
      expect(store.registration(value.registrationID)?.verification_outcome).toBeNull();
    });
    expect((await send(value)).status).toBe(202);
  });
});
