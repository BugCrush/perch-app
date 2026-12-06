// Per-device relay tokens: the host registers the hash of each new app's own token; from
// then on that device id takes only its own token. Ids without one keep the machine's shared
// device token (older apps, devices asking to pair, hosts that register nothing).
import { env, runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";

import type { MachineRelay } from "../src/machine";
import { connect, connectDevice, connectHost, DEVICE_TOKEN, HOST_TOKEN, newMachineId, randomFrame, sha256Hex } from "./helpers";

// Synthetic tokens (the app derives its own from its device key).
const PHONE_TOKEN = "phone-own-token-for-tests";
const TABLET_TOKEN = "tablet-own-token-for-tests";

function stubFor(mid: string): DurableObjectStub<MachineRelay> {
  return env.MACHINE.get(env.MACHINE.idFromName(mid));
}

async function post(path: string, token: string, body: unknown): Promise<Response> {
  return SELF.fetch(`https://relay.test${path}`, {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
}

async function putHash(mid: string, deviceId: string, token: string, auth = HOST_TOKEN): Promise<Response> {
  return SELF.fetch(`https://relay.test/m/${mid}/devices/${deviceId}/token-hash`, {
    method: "PUT",
    headers: { Authorization: `Bearer ${auth}`, "Content-Type": "application/json" },
    body: JSON.stringify({ hash: await sha256Hex(token) }),
  });
}

async function deleteHash(mid: string, deviceId: string, query = "", auth = HOST_TOKEN): Promise<Response> {
  return SELF.fetch(`https://relay.test/m/${mid}/devices/${deviceId}/token-hash${query}`, {
    method: "DELETE",
    headers: { Authorization: `Bearer ${auth}` },
  });
}

/** A device socket the relay accepted and then closed at once: its close code. */
async function refusedWith(mid: string, deviceId: string, token: string): Promise<number> {
  const r = await connect(`/m/${mid}/device?d=${deviceId}&t=${encodeURIComponent(token)}`);
  if (!r.socket) throw new Error(`expected a closed socket, got ${r.status} ${r.body}`);
  return (await r.socket.whenClosed()).code;
}

async function pushTokenOf(mid: string, deviceId: string): Promise<string | undefined> {
  const v = await runInDurableObject(stubFor(mid), (_i, state) => state.storage.get<{ token: string }>(`push:${deviceId}`));
  return v?.token;
}

describe("per-device relay tokens", () => {
  it("an old host registers nothing: every device id keeps the shared token, as before", async () => {
    const mid = newMachineId();
    const host = await connectHost(mid);
    const phone = await connectDevice(mid, "phone");
    expect(await host.nextJson()).toEqual({ t: "open", d: "phone" });
    expect((await post(`/m/${mid}/devices/phone/push-token`, DEVICE_TOKEN, { token: "fcm-1" })).status).toBe(200);
    // An own token nobody registered is just a wrong token (an old relay answers the same).
    expect((await connect(`/m/${mid}/device?d=tablet&t=${PHONE_TOKEN}`)).status).toBe(403);
    expect((await post(`/m/${mid}/devices/tablet/push-token`, PHONE_TOKEN, { token: "x" })).status).toBe(403);
    phone.close();
    host.close();
  });

  it("stores only the hash", async () => {
    const mid = newMachineId();
    (await connectHost(mid)).close();
    expect((await putHash(mid, "phone", PHONE_TOKEN)).status).toBe(200);
    const stored = await runInDurableObject(stubFor(mid), async (_i, state) => [...(await state.storage.list()).entries()]);
    const text = JSON.stringify(stored);
    expect(text).not.toContain(PHONE_TOKEN);
    expect(text).toContain(await sha256Hex(PHONE_TOKEN));
  });

  it("a registered id takes only its own token; other ids keep the shared one", async () => {
    const mid = newMachineId();
    const host = await connectHost(mid);
    expect((await putHash(mid, "phone", PHONE_TOKEN)).status).toBe(200);

    // The shared token for that id: accepted, then closed with 4033 (the app switches).
    expect(await refusedWith(mid, "phone", DEVICE_TOKEN)).toBe(4033);
    expect(await host.silent(200)).toBe(true);
    const r = await post(`/m/${mid}/devices/phone/push-token`, DEVICE_TOKEN, { token: "fcm-x" });
    expect(r.status).toBe(403);
    expect(await r.json()).toEqual({ error: "deviceTokenRequired" });

    // Its own token works for the socket and the push token.
    const phone = await connectDevice(mid, "phone", PHONE_TOKEN);
    expect(await host.nextJson()).toEqual({ t: "open", d: "phone" });
    phone.send(randomFrame(8));
    expect(await host.nextBytes()).toBeInstanceOf(Uint8Array);
    expect((await post(`/m/${mid}/devices/phone/push-token`, PHONE_TOKEN, { token: "fcm-phone" })).status).toBe(200);
    expect(await pushTokenOf(mid, "phone")).toBe("fcm-phone");

    // Another device's token, a wrong one: refused outright.
    expect((await connect(`/m/${mid}/device?d=phone&t=${TABLET_TOKEN}`)).status).toBe(403);

    // A device asking to pair (no key yet) and an old app: the shared token, unchanged.
    const tablet = await connectDevice(mid, "tablet");
    expect(await host.nextJson()).toEqual({ t: "open", d: "tablet" });
    expect((await post(`/m/${mid}/devices/tablet/push-token`, DEVICE_TOKEN, { token: "fcm-tablet" })).status).toBe(200);
    tablet.close();
    phone.close();
    host.close();
  });

  it("a removed device that still knows the pairing secret cannot drop or kick a registered device", async () => {
    const mid = newMachineId();
    const host = await connectHost(mid);
    await putHash(mid, "phone", PHONE_TOKEN);
    const phone = await connectDevice(mid, "phone", PHONE_TOKEN);
    expect(await host.nextJson()).toEqual({ t: "open", d: "phone" });
    await post(`/m/${mid}/devices/phone/push-token`, PHONE_TOKEN, { token: "fcm-phone" });

    // The shared token, the phone's id: no push token change, no socket replaced.
    expect((await post(`/m/${mid}/devices/phone/push-token`, DEVICE_TOKEN, { token: null })).status).toBe(403);
    expect((await post(`/m/${mid}/devices/phone/push-token`, DEVICE_TOKEN, { token: "evil" })).status).toBe(403);
    expect(await pushTokenOf(mid, "phone")).toBe("fcm-phone");
    for (let i = 0; i < 3; i++) expect(await refusedWith(mid, "phone", DEVICE_TOKEN)).toBe(4033);
    expect(phone.closed).toBeNull();
    expect(await host.silent(200)).toBe(true);
    phone.send(randomFrame(4));
    expect(await host.nextBytes()).toBeInstanceOf(Uint8Array);
    phone.close();
    host.close();
  });

  it("removal drops the hash and push token, closes the device and keeps the shared token out", async () => {
    const mid = newMachineId();
    const host = await connectHost(mid);
    await putHash(mid, "phone", PHONE_TOKEN);
    const phone = await connectDevice(mid, "phone", PHONE_TOKEN);
    expect(await host.nextJson()).toEqual({ t: "open", d: "phone" });
    await post(`/m/${mid}/devices/phone/push-token`, PHONE_TOKEN, { token: "fcm-phone" });

    const r = await deleteHash(mid, "phone");
    expect(r.status).toBe(200);
    expect(await r.json()).toEqual({ removed: true, revoked: true });
    expect((await phone.whenClosed()).code).toBe(4034);
    expect(await pushTokenOf(mid, "phone")).toBeUndefined();

    // Neither its own token nor the shared one opens the id now.
    expect((await connect(`/m/${mid}/device?d=phone&t=${PHONE_TOKEN}`)).status).toBe(403);
    expect(await refusedWith(mid, "phone", DEVICE_TOKEN)).toBe(4034);
    const p = await post(`/m/${mid}/devices/phone/push-token`, DEVICE_TOKEN, { token: "fcm-again" });
    expect(p.status).toBe(403);
    expect(await p.json()).toEqual({ error: "deviceRevoked" });

    // Approved again with a new key: a new hash opens it again (and only that).
    const NEW_TOKEN = "phone-new-own-token-for-tests";
    expect((await putHash(mid, "phone", NEW_TOKEN)).status).toBe(200);
    const again = await connectDevice(mid, "phone", NEW_TOKEN);
    again.close();
    expect((await connect(`/m/${mid}/device?d=phone&t=${PHONE_TOKEN}`)).status).toBe(403);
    expect(await refusedWith(mid, "phone", DEVICE_TOKEN)).toBe(4033);
    host.close();
  });

  it("a device allowed again (new key) is released: the shared token opens its id until the new hash", async () => {
    const mid = newMachineId();
    const host = await connectHost(mid);
    await putHash(mid, "phone", PHONE_TOKEN);
    await post(`/m/${mid}/devices/phone/push-token`, PHONE_TOKEN, { token: "fcm-phone" });
    const live = await connectDevice(mid, "phone", PHONE_TOKEN);
    expect(await host.nextJson()).toEqual({ t: "open", d: "phone" });
    expect(await (await deleteHash(mid, "phone", "?release=1")).json()).toEqual({ released: true });
    // Only the hash goes: the push token and the live socket stay.
    expect(await pushTokenOf(mid, "phone")).toBe("fcm-phone");
    expect(live.closed).toBeNull();
    // It picks up its new key with the shared token...
    const pickup = await connectDevice(mid, "phone");
    expect((await live.whenClosed()).code).toBe(4000);
    pickup.close();
    // ...and a revoked id (removed, then allowed again on the LAN) is opened again too.
    await deleteHash(mid, "phone", "?revoke=1");
    expect(await refusedWith(mid, "phone", DEVICE_TOKEN)).toBe(4034);
    await deleteHash(mid, "phone", "?release=1");
    (await connectDevice(mid, "phone")).close();
    host.close();
  });

  it("removal of an id that never had a hash: revoked only when the host asks", async () => {
    const mid = newMachineId();
    (await connectHost(mid)).close();
    // An old app's device (the host asks no revoke): the shared token still opens the id,
    // as with an old host (removal used to drop only the push token).
    await post(`/m/${mid}/devices/old/push-token`, DEVICE_TOKEN, { token: "fcm-old" });
    expect(await (await deleteHash(mid, "old")).json()).toEqual({ removed: true, revoked: false });
    expect(await pushTokenOf(mid, "old")).toBeUndefined();
    (await connectDevice(mid, "old")).close();

    // A new app whose registration never landed: the host asks for the revoke.
    expect(await (await deleteHash(mid, "new", "?revoke=1")).json()).toEqual({ removed: true, revoked: true });
    expect(await refusedWith(mid, "new", DEVICE_TOKEN)).toBe(4034);
  });

  it("only the machine's host token registers or removes hashes", async () => {
    const mid = newMachineId();
    (await connectHost(mid)).close();
    expect((await putHash(mid, "phone", PHONE_TOKEN, DEVICE_TOKEN)).status).toBe(403);
    expect((await putHash(mid, "phone", PHONE_TOKEN, "wrong")).status).toBe(403);
    expect((await deleteHash(mid, "phone", "", DEVICE_TOKEN)).status).toBe(403);
    expect(
      (
        await SELF.fetch(`https://relay.test/m/${mid}/devices/phone/token-hash`, {
          method: "PUT",
          headers: { Authorization: `Bearer ${HOST_TOKEN}` },
          body: JSON.stringify({ hash: "not-a-hash" }),
        })
      ).status,
    ).toBe(400);
    expect((await SELF.fetch(`https://relay.test/m/${mid}/devices/phone/token-hash`, { headers: { Authorization: `Bearer ${HOST_TOKEN}` } })).status).toBe(405);
    expect((await putHash(mid, "bad id!", PHONE_TOKEN)).status).toBe(400);
    // Nothing was registered by the refused requests.
    (await connectDevice(mid, "phone")).close();

    // An unknown machine: refused, and the request registers nothing.
    const fresh = newMachineId();
    expect((await putHash(fresh, "phone", PHONE_TOKEN)).status).toBe(403);
    const hashes = await runInDurableObject(stubFor(fresh), (_i, state) => state.storage.get("hostHash"));
    expect(hashes).toBeUndefined();
  });

  it("what the host registered survives the object going to sleep (storage, not memory)", async () => {
    const mid = newMachineId();
    (await connectHost(mid)).close();
    await putHash(mid, "phone", PHONE_TOKEN);
    await runInDurableObject(stubFor(mid), (instance: MachineRelay) => instance.forgetForTest());
    expect(await refusedWith(mid, "phone", DEVICE_TOKEN)).toBe(4033);
    (await connectDevice(mid, "phone", PHONE_TOKEN)).close();
  });

  it("a registered device id still connects only once: its own newer socket replaces the older", async () => {
    const mid = newMachineId();
    const host = await connectHost(mid);
    await putHash(mid, "tablet", TABLET_TOKEN);
    const a = await connectDevice(mid, "tablet", TABLET_TOKEN);
    expect(await host.nextJson()).toEqual({ t: "open", d: "tablet" });
    const b = await connectDevice(mid, "tablet", TABLET_TOKEN);
    expect((await a.whenClosed()).code).toBe(4000);
    b.close();
    host.close();
  });
});
