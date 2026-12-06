// One Durable Object per machine id. It forwards opaque encrypted frames between the
// host's WebSocket and each device's WebSocket, adding only the device id, and stores
// nothing but token hashes (the host's, the machine's shared device token's, and each
// device's own where the host registered one), device push tokens and timestamps.
import { DurableObject } from "cloudflare:workers";

import {
  envelope,
  hostOffline,
  hostOnline,
  ID_PATTERN,
  MACHINE_ID_PATTERN,
  openEnvelope,
  sameHash,
  sha256Hex,
  tokenOf,
} from "./protocol";
import type { BoardStore } from "./board";
import type { PairPageEnv } from "./pair_page";
import { REQUEST_UNITS, type RelayAdmin } from "./admin";
import { FcmPushSender, parseServiceAccount, PushSender, UnconfiguredPushSender } from "./push";

export interface Env extends PairPageEnv {
  MACHINE: DurableObjectNamespace<MachineRelay>;
  BOARD: DurableObjectNamespace<BoardStore>;
  ADMIN: DurableObjectNamespace<RelayAdmin>;
  /** "required": a machine registering for the first time needs an invite code. */
  INVITES?: string;
  /** The owner's key to /admin/... (a Worker secret). */
  ADMIN_TOKEN?: string;
  /** The shared pool's daily units (default POOL_DAILY_UNITS). */
  POOL_DAILY_UNITS?: string;
  /** "1": log a line per forwarded frame (size and first bytes); "full": also the whole
   * frame in base64. For local checks only. */
  RELAY_LOG_FRAMES?: string;
  /** The Firebase service-account key (JSON) for FCM; without it push is not configured. */
  FCM_SERVICE_ACCOUNT?: string;
}

type Attachment = { role: "host" } | { role: "device"; deviceId: string; replaced?: boolean };

const HASH_PATTERN = /^[0-9a-f]{64}$/;

/** A device socket refused because its id has a token of its own (registered by the host)
 * and it came with the machine's shared device token: the app retries with its own. */
export const CLOSE_DEVICE_TOKEN_REQUIRED = 4033;

/** A device socket refused because the host removed that device id: the shared token no
 * longer opens anything for it (its own token was deleted). */
export const CLOSE_DEVICE_REVOKED = 4034;

/** Why a device's token was refused (null: it was taken). */
type DeviceRefusal = "noToken" | "unknownMachine" | "badToken" | "deviceTokenRequired" | "deviceRevoked";
const MAX_PUSH_PAYLOAD = 3000;

/** Messages (forwarded frames and push requests) one machine may send through the relay in
 * a UTC day, so one busy machine cannot use up the free allowance everybody shares. */
export const MACHINE_DAILY_LIMIT = 50000;

/** Units a machine gathers before it reports them to the pool (one report = one request). */
const REPORT_EVERY = 1000;

/** How often the day's count is written (every this many messages, and on a new day). */
const COUNT_FLUSH_EVERY = 100;

/** Unwritten units worth an alarm that writes them (one request's worth: a smaller burst
 * would cost more for the alarm than it carries), and how soon it fires: well before an
 * idle object with hibernating sockets is evicted (about 10 s). */
const SAVE_AFTER_UNITS = 20;
const SAVE_DELAY_MS = 3000;

function utcDay(ms: number): string {
  return new Date(ms).toISOString().slice(0, 10);
}

function json(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
}

function hex(bytes: Uint8Array, n: number): string {
  return [...bytes.subarray(0, n)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function base64(bytes: Uint8Array): string {
  let s = "";
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
}

export class MachineRelay extends DurableObject<Env> {
  /** FCM when the Worker has its service-account secret; replaced in tests. */
  pushSender: PushSender;

  /** The daily cap and the clock (replaced in tests). */
  messageLimit = MACHINE_DAILY_LIMIT;
  now: () => number = () => Date.now();

  /** Whether invites are required (the INVITES var unless a test sets it). */
  invitesRequired: boolean | null = null;

  /** Units not yet reported to the pool (a test may lower the threshold). Kept in storage
   * (`unreported`) so a machine that sleeps between short bursts still reports them. */
  private unreported = 0;
  reportEvery = REPORT_EVERY;

  /** The UTC day the shared pool was found used up (friends' machines only); in storage
   * too, or every wake-up would let another thousand units through. */
  private poolShutDay: string | null = null;

  /** `unreported` and `poolShutDay` were read from storage after this object woke up. */
  private loaded = false;

  /** Units counted since the count and `unreported` were last written. */
  private unsaved = 0;

  /** An alarm to write them is set. */
  private saveAlarm = false;

  /** Reads what the last instance of this object kept (once per wake-up). */
  private async load(): Promise<void> {
    if (this.loaded) return;
    const m = await this.ctx.storage.get<string | number>(["unreported", "poolShutDay"]);
    if (this.loaded) return;
    this.loaded = true;
    const u = m.get("unreported");
    if (typeof u === "number" && u > 0) this.unreported += u;
    const d = m.get("poolShutDay");
    if (typeof d === "string" && this.poolShutDay === null) this.poolShutDay = d;
  }

  /** For tests: drops everything held in memory, as when the object is evicted. */
  forgetForTest(): void {
    this.unreported = 0;
    this.poolShutDay = null;
    this.loaded = false;
    this.unsaved = 0;
    this.saveAlarm = false;
    this.counted = null;
  }

  /** Notes [units] not yet written; once they are worth a request, an alarm writes them
   * shortly (before the object can be evicted from memory between bursts). */
  private unsavedUnits(units: number): void {
    this.unsaved += units;
    if (this.saveAlarm || this.unsaved < SAVE_AFTER_UNITS) return;
    this.saveAlarm = true;
    this.ctx.waitUntil(this.ctx.storage.setAlarm(this.now() + SAVE_DELAY_MS));
  }

  /** Writes the day's count and the unreported units. */
  private async save(): Promise<void> {
    await this.load();
    const put: Record<string, number> = { unreported: this.unreported };
    const c = this.counted;
    if (c && c.day === utcDay(this.now())) {
      put[`count:${c.day}`] = c.count;
      c.unflushed = 0;
    }
    this.unsaved = 0;
    await this.ctx.storage.put(put);
  }

  async alarm(): Promise<void> {
    this.saveAlarm = false;
    if (!this.loaded && this.counted === null) return; // woken by the alarm: nothing in memory
    // The alarm is a request too.
    this.unreported += REQUEST_UNITS;
    await this.save();
  }

  private admin(): DurableObjectStub<RelayAdmin> {
    return this.env.ADMIN.get(this.env.ADMIN.idFromName("admin"));
  }

  private requireInvites(): boolean {
    return this.invitesRequired ?? this.env.INVITES === "required";
  }

  /** The invite this machine registered with and whether it is the owner's. Machines
   * registered before invites existed have none and are the owner's. */
  private async membership(): Promise<{ invite: string | null; exempt: boolean; revoked: boolean }> {
    await this.load();
    const m = await this.ctx.storage.get<string | boolean>(["invite", "exempt", "revoked"]);
    const invite = (m.get("invite") as string | undefined) ?? null;
    return { invite, exempt: invite === null || m.get("exempt") === true, revoked: m.get("revoked") === true };
  }

  private poolShut(exempt: boolean): boolean {
    return !exempt && this.poolShutDay === utcDay(this.now());
  }

  /** Adds [units] for the shared pool; every [reportEvery] units tells the admin object and
   * closes everything when the pool is used up (friends) or the invite was revoked. */
  private async addUnits(units: number): Promise<void> {
    const n = this.takeReport(units);
    if (n > 0) await this.report(n);
  }

  /** As [addUnits] for a forwarded frame: the report runs in the background. A call to
   * another object does not hold the input gate, so awaiting it here would let the next
   * frame overtake this one (and break the encrypted channel's counters). */
  private addUnitsLater(units: number): void {
    const n = this.takeReport(units);
    if (n > 0) this.ctx.waitUntil(this.report(n));
  }

  /** The units to report now (0: not yet). */
  private takeReport(units: number): number {
    this.unreported += units;
    this.unsavedUnits(units);
    if (this.unreported < this.reportEvery) return 0;
    const n = this.unreported;
    this.unreported = 0;
    return n;
  }

  private async report(n: number): Promise<void> {
    const m = await this.membership();
    let r;
    try {
      r = await this.admin().report(n, m.invite);
    } catch {
      this.unreported += n; // goes with the next report
      return;
    }
    // Reported: what storage holds is no longer owed (units added meanwhile stay).
    this.ctx.waitUntil(this.ctx.storage.put("unreported", this.unreported));
    if (r.revoked && m.invite) {
      await this.ctx.storage.put("revoked", true);
      for (const ws of this.ctx.getWebSockets()) MachineRelay.close(ws, 4031, "invite revoked");
      return;
    }
    if (r.shut && !m.exempt) {
      this.poolShutDay = utcDay(this.now());
      await this.ctx.storage.put("poolShutDay", this.poolShutDay);
      for (const ws of this.ctx.getWebSockets()) MachineRelay.close(ws, 4030, "shared pool used up");
    }
  }

  /** Today's count, written to storage every [COUNT_FLUSH_EVERY] messages. */
  private counted: { day: string; count: number; unflushed: number } | null = null;

  /** Today's count (read from storage once per day or after the object woke up). */
  private async today(): Promise<{ day: string; count: number; unflushed: number }> {
    const day = utcDay(this.now());
    const c = this.counted;
    if (c && c.day === day) return c;
    await this.load();
    if (c) this.ctx.waitUntil(this.ctx.storage.delete(`count:${c.day}`));
    const stored = (await this.ctx.storage.get<number>(`count:${day}`)) ?? 0;
    // Another wake-up may have loaded it meanwhile.
    if (this.counted && this.counted.day === day) return this.counted;
    return (this.counted = { day, count: stored, unflushed: 0 });
  }

  private async overLimit(): Promise<boolean> {
    return (await this.today()).count >= this.messageLimit;
  }

  /** Counts one message; false (and every socket closed with 4029) when the day's cap is
   * reached. */
  private async count(): Promise<boolean> {
    const c = await this.today();
    if (c.count >= this.messageLimit) {
      await this.flush(c);
      for (const ws of this.ctx.getWebSockets()) MachineRelay.close(ws, 4029, "daily limit");
      return false;
    }
    c.count++;
    c.unflushed++;
    await this.addUnits(1);
    if (c.unflushed >= COUNT_FLUSH_EVERY) await this.flush(c);
    return true;
  }

  /** [count] for a forwarded frame: nothing but storage (which holds the input gate) is
   * awaited before the frame goes on; the write and the pool report follow in the
   * background, so frames leave in the order they came. */
  private async countFrame(): Promise<boolean> {
    const day = utcDay(this.now());
    const c = this.counted !== null && this.counted.day === day ? this.counted : await this.today();
    if (c.count >= this.messageLimit) {
      await this.flush(c);
      for (const ws of this.ctx.getWebSockets()) MachineRelay.close(ws, 4029, "daily limit");
      return false;
    }
    c.count++;
    c.unflushed++;
    this.addUnitsLater(1);
    if (c.unflushed >= COUNT_FLUSH_EVERY) this.ctx.waitUntil(this.flush(c));
    return true;
  }

  private async flush(c: { day: string; count: number; unflushed: number }): Promise<void> {
    if (c.unflushed === 0 && (await this.ctx.storage.get<number>(`count:${c.day}`)) === c.count) return;
    await this.save();
  }

  /** A WebSocket accepted only to be closed at once: over the daily cap. */
  private static refusedSocket(code = 4029, reason = "daily limit"): Response {
    const pair = new WebSocketPair();
    const [client, server] = [pair[0], pair[1]];
    server.accept();
    server.close(code, reason);
    return new Response(null, { status: 101, webSocket: client });
  }

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    const account = parseServiceAccount(env.FCM_SERVICE_ACCOUNT);
    this.pushSender = account ? new FcmPushSender(account) : new UnconfiguredPushSender();
    // The host's keepalive is answered without waking the object from hibernation.
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  // ---------------------------------------------------------------- requests

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const parts = url.pathname.split("/").filter((p) => p.length > 0); // m, <id>, ...
    const rest = parts.slice(2);
    if (rest.length === 1 && rest[0] === "host") return this.hostSocket(request, url);
    if (rest.length === 1 && rest[0] === "device") return this.deviceSocket(request, url);
    if (rest.length === 1 && rest[0] === "push") return this.push(request, url);
    if (rest.length === 1 && rest[0] === "usage") return this.usage(request, url);
    if (rest.length === 1 && rest[0] === "check") return this.check(request, url);
    if (rest.length === 3 && rest[0] === "devices" && rest[2] === "push-token") {
      return this.pushToken(request, url, rest[1]);
    }
    if (rest.length === 3 && rest[0] === "devices" && rest[2] === "token-hash") {
      return this.deviceTokenHash(request, url, rest[1]);
    }
    return json(404, { error: "notFound" });
  }

  private async hashes(): Promise<{ host?: string; device?: string }> {
    const m = await this.ctx.storage.get<string>(["hostHash", "deviceHash"]);
    return { host: m.get("hostHash"), device: m.get("deviceHash") };
  }

  /** Checks the host token; on first contact registers both hashes (trust on first use). */
  private async authHost(request: Request, url: URL): Promise<Response | null> {
    const token = tokenOf(request, url);
    if (!token) return json(401, { error: "noToken" });
    const presented = await sha256Hex(token);
    const stored = await this.hashes();
    if (stored.host === undefined) {
      const deviceHash = request.headers.get("X-Perch-Device-Token-Hash") ?? "";
      if (!HASH_PATTERN.test(deviceHash)) return json(400, { error: "deviceTokenHashRequired" });
      const now = Date.now();
      if (this.requireInvites()) {
        const machineId = url.pathname.split("/").filter((p) => p.length > 0)[1];
        const replaces = await this.predecessor(request, machineId);
        const reg = await this.admin().register(machineId, request.headers.get("X-Perch-Invite"), replaces?.id ?? null);
        if (!reg.ok) return json(403, { error: reg.error });
        if (replaces) await replaces.stub.retire();
        await this.ctx.storage.put({ hostHash: presented, deviceHash, registeredAt: now, invite: reg.invite, exempt: reg.exempt });
        return null;
      }
      await this.ctx.storage.put({ hostHash: presented, deviceHash, registeredAt: now });
      return null;
    }
    if (!sameHash(presented, stored.host)) return json(403, { error: "badToken" });
    if ((await this.membership()).revoked) return json(403, { error: "inviteRevoked" });
    if ((await this.ctx.storage.get<boolean>("retired")) === true) return json(403, { error: "machineReplaced" });
    return null;
  }

  /** The machine id a host registering for the first time had before `forget-devices`
   * (`X-Perch-Replaces`), when it proves it held that id's host token
   * (`X-Perch-Replaces-Token`): the new id may take its place on the invite. */
  private async predecessor(request: Request, machineId: string): Promise<{ id: string; stub: DurableObjectStub<MachineRelay> } | null> {
    const id = request.headers.get("X-Perch-Replaces") ?? "";
    const token = request.headers.get("X-Perch-Replaces-Token") ?? "";
    if (!MACHINE_ID_PATTERN.test(id) || id === machineId || token.length === 0 || token.length > 200) return null;
    const stub = this.env.MACHINE.get(this.env.MACHINE.idFromName(id));
    try {
      return (await stub.provesHost(token)) ? { id, stub } : null;
    } catch {
      return null;
    }
  }

  /** RPC from a new machine id: whether [token] is this machine's host token. */
  async provesHost(token: string): Promise<boolean> {
    const stored = await this.hashes();
    if (stored.host === undefined || (await this.ctx.storage.get<boolean>("retired")) === true) return false;
    return sameHash(await sha256Hex(token), stored.host);
  }

  /** RPC: this machine id was replaced by a new one of the same host; it is refused from now
   * on (its place on the invite went to the new id). */
  async retire(): Promise<void> {
    await this.ctx.storage.put("retired", true);
    for (const ws of this.ctx.getWebSockets()) MachineRelay.close(ws, 4032, "machine replaced");
  }

  /** Checks a device's token for [deviceId]. An id the host registered a token of its own
   * for (`own:<id>`) takes only that token; an id the host removed after that (`revoked:<id>`)
   * takes nothing; any other id takes the machine's shared device token, as before (older
   * apps, devices still asking to pair, hosts that register nothing). */
  private async deviceRefusal(request: Request, url: URL, deviceId: string): Promise<DeviceRefusal | null> {
    const token = tokenOf(request, url);
    if (!token) return "noToken";
    const stored = await this.hashes();
    if (stored.device === undefined) return "unknownMachine";
    const presented = await sha256Hex(token);
    const m = await this.ctx.storage.get<string | boolean>([`own:${deviceId}`, `revoked:${deviceId}`]);
    const own = m.get(`own:${deviceId}`);
    if (typeof own === "string") {
      if (sameHash(presented, own)) return null;
      return sameHash(presented, stored.device) ? "deviceTokenRequired" : "badToken";
    }
    const shared = sameHash(presented, stored.device);
    if (m.get(`revoked:${deviceId}`) === true) return shared ? "deviceRevoked" : "badToken";
    return shared ? null : "badToken";
  }

  private static deviceRefusalResponse(why: DeviceRefusal): Response {
    return json(why === "noToken" ? 401 : 403, { error: why });
  }

  private hostSocketNow(): WebSocket | null {
    for (const ws of this.ctx.getWebSockets("host")) {
      if (ws.readyState === WebSocket.OPEN) return ws;
    }
    return null;
  }

  private deviceSockets(deviceId?: string): WebSocket[] {
    return this.ctx.getWebSockets(deviceId === undefined ? "dev" : `dev:${deviceId}`).filter((ws) => {
      const a = ws.deserializeAttachment() as Attachment | null;
      return ws.readyState === WebSocket.OPEN && a?.role === "device" && !a.replaced;
    });
  }

  private static send(ws: WebSocket, data: string | ArrayBuffer | Uint8Array): void {
    try {
      ws.send(data);
    } catch {
      // the socket is going away
    }
  }

  private static close(ws: WebSocket, code: number, reason: string): void {
    try {
      ws.close(code, reason);
    } catch {
      // already closed
    }
  }

  private async hostSocket(request: Request, url: URL): Promise<Response> {
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") return json(426, { error: "webSocketOnly" });
    const refused = await this.authHost(request, url);
    if (refused) return refused;
    if (await this.overLimit()) return MachineRelay.refusedSocket();
    const m = await this.membership();
    if (m.invite && (await this.admin().revoked(m.invite))) {
      await this.ctx.storage.put("revoked", true);
      return json(403, { error: "inviteRevoked" });
    }
    if (this.poolShut(m.exempt)) return MachineRelay.refusedSocket(4030, "shared pool used up");
    await this.addUnits(REQUEST_UNITS);
    for (const old of this.ctx.getWebSockets("host")) MachineRelay.close(old, 4000, "replaced");
    const pair = new WebSocketPair();
    const [client, server] = [pair[0], pair[1]];
    this.ctx.acceptWebSocket(server, ["host"]);
    server.serializeAttachment({ role: "host" } satisfies Attachment);
    await this.ctx.storage.put("hostSeenAt", Date.now());
    // The new host learns every connected device first (a host that replaced its own
    // older connection has no link for them: their next handshake would be dropped)...
    const devices = this.deviceSockets();
    for (const ws of devices) {
      const a = ws.deserializeAttachment() as Attachment;
      if (a.role === "device") MachineRelay.send(server, JSON.stringify({ t: "open", d: a.deviceId }));
    }
    // ...then devices waiting for the host start their handshake again.
    for (const ws of devices) MachineRelay.send(ws, hostOnline);
    return new Response(null, { status: 101, webSocket: client });
  }

  private async deviceSocket(request: Request, url: URL): Promise<Response> {
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") return json(426, { error: "webSocketOnly" });
    const deviceId = url.searchParams.get("d") ?? "";
    if (!ID_PATTERN.test(deviceId)) return json(400, { error: "badDeviceId" });
    const why = await this.deviceRefusal(request, url, deviceId);
    // These two close an accepted socket with a code the app reads (a refused upgrade does
    // not hand its status to every client): it switches to its own token, or says the
    // machine removed it.
    if (why === "deviceTokenRequired") return MachineRelay.refusedSocket(CLOSE_DEVICE_TOKEN_REQUIRED, "device token required");
    if (why === "deviceRevoked") return MachineRelay.refusedSocket(CLOSE_DEVICE_REVOKED, "device removed");
    if (why) return MachineRelay.deviceRefusalResponse(why);
    if (await this.overLimit()) return MachineRelay.refusedSocket();
    if (this.poolShut((await this.membership()).exempt)) return MachineRelay.refusedSocket(4030, "shared pool used up");
    await this.addUnits(REQUEST_UNITS);
    const host = this.hostSocketNow();
    // A device id connects once: the newer connection replaces the older.
    for (const old of this.deviceSockets(deviceId)) {
      old.serializeAttachment({ role: "device", deviceId, replaced: true } satisfies Attachment);
      MachineRelay.close(old, 4000, "replaced");
      if (host) MachineRelay.send(host, JSON.stringify({ t: "close", d: deviceId }));
    }
    const pair = new WebSocketPair();
    const [client, server] = [pair[0], pair[1]];
    this.ctx.acceptWebSocket(server, ["dev", `dev:${deviceId}`]);
    server.serializeAttachment({ role: "device", deviceId } satisfies Attachment);
    await this.ctx.storage.put(`seen:${deviceId}`, Date.now());
    if (host) {
      MachineRelay.send(host, JSON.stringify({ t: "open", d: deviceId }));
    } else {
      MachineRelay.send(server, hostOffline);
    }
    return new Response(null, { status: 101, webSocket: client });
  }

  // ---------------------------------------------------------------- push

  /** Today's message count against the cap (the host's token only). */
  private async usage(request: Request, url: URL): Promise<Response> {
    if (request.method !== "GET") return json(405, { error: "getOnly" });
    const refused = await this.authHost(request, url);
    if (refused) return refused;
    const c = await this.today();
    await this.addUnits(REQUEST_UNITS);
    const m = await this.membership();
    let pool: { used: number; limit: number; shut: boolean } | undefined;
    try {
      const p = await this.admin().pool();
      pool = { used: p.used, limit: p.limit, shut: p.shut };
    } catch {
      pool = undefined;
    }
    return json(200, { messagesToday: c.count, messageLimit: this.messageLimit, exempt: m.exempt, pool });
  }

  /** Why a host connection would be refused, as JSON (a refused WebSocket upgrade does not
   * hand its body to every client): 200 {"ok": true}, or 403/429 {"error"}. */
  private async check(request: Request, url: URL): Promise<Response> {
    if (request.method !== "GET") return json(405, { error: "getOnly" });
    const refused = await this.authHost(request, url);
    if (refused) return refused;
    await this.addUnits(REQUEST_UNITS);
    if (await this.overLimit()) return json(429, { error: "dailyLimit" });
    const m = await this.membership();
    if (m.invite && (await this.admin().revoked(m.invite))) return json(403, { error: "inviteRevoked" });
    if (this.poolShut(m.exempt)) return json(429, { error: "poolUsedUp" });
    return json(200, { ok: true, exempt: m.exempt });
  }

  private async push(request: Request, url: URL): Promise<Response> {
    if (request.method !== "POST") return json(405, { error: "postOnly" });
    const refused = await this.authHost(request, url);
    if (refused) return refused;
    if (!(await this.count())) return json(429, { error: "daily limit" });
    if (this.poolShut((await this.membership()).exempt)) return json(429, { error: "poolUsedUp" });
    await this.addUnits(REQUEST_UNITS - 1);
    let body: {
      payload?: unknown;
      devices?: unknown;
      except?: unknown;
      priority?: unknown;
      collapseKey?: unknown;
      withdraw?: unknown;
    };
    try {
      body = await request.json();
    } catch {
      return json(400, { error: "badJson" });
    }
    const payload = body.payload;
    if (typeof payload !== "string" || payload.length === 0 || payload.length > MAX_PUSH_PAYLOAD) {
      return json(400, { error: "badPayload" });
    }
    const only = Array.isArray(body.devices) ? new Set(body.devices.filter((d) => typeof d === "string")) : null;
    // Devices that have the session open in front of the owner right now.
    const except = new Set(Array.isArray(body.except) ? body.except.filter((d) => typeof d === "string") : []);
    const priority = body.priority === "normal" ? "normal" : "high";
    const collapseKey = typeof body.collapseKey === "string" ? body.collapseKey.slice(0, 64) : undefined;
    const withdraw = body.withdraw === true;
    const machineId = url.pathname.split("/").filter((p) => p.length > 0)[1];
    const tokens = await this.ctx.storage.list<{ token: string; updatedAt: number }>({ prefix: "push:" });
    let sent = 0;
    let failed = 0;
    for (const [key, value] of tokens) {
      const deviceId = key.slice("push:".length);
      if ((only && !only.has(deviceId)) || except.has(deviceId)) continue;
      const r = await this.pushSender.send({
        token: value.token,
        deviceId,
        machineId,
        payload,
        priority,
        collapseKey,
        withdraw,
      });
      if (r.ok) {
        sent++;
      } else {
        failed++;
        if (r.unregistered) await this.ctx.storage.delete(key);
      }
    }
    return json(200, { sent, failed });
  }

  private async pushToken(request: Request, url: URL, deviceId: string): Promise<Response> {
    if (request.method !== "POST") return json(405, { error: "postOnly" });
    if (!ID_PATTERN.test(deviceId)) return json(400, { error: "badDeviceId" });
    const why = await this.deviceRefusal(request, url, deviceId);
    if (why) return MachineRelay.deviceRefusalResponse(why);
    let body: { token?: unknown };
    try {
      body = await request.json();
    } catch {
      return json(400, { error: "badJson" });
    }
    if (body.token === null) {
      await this.ctx.storage.delete(`push:${deviceId}`);
      return json(200, { stored: false });
    }
    if (typeof body.token !== "string" || body.token.length === 0 || body.token.length > 4096) {
      return json(400, { error: "badToken" });
    }
    await this.ctx.storage.put(`push:${deviceId}`, { token: body.token, updatedAt: Date.now() });
    return json(200, { stored: true });
  }

  /** The host registers (PUT {"hash"}) or removes (DELETE) the hash of a device's own
   * token. From a PUT on, that id takes only its own token (the shared one is refused, so a
   * removed device that still knows the pairing secret cannot replace this device's socket
   * or push token). DELETE (the device was removed) drops the hash and the device's push
   * token and closes its sockets; with `?revoke=1`, or when a hash was registered, the id is
   * marked revoked: the shared token does not open it again until the host registers a new
   * hash. DELETE `?release=1` (the device was allowed again and gets a new key) drops only the
   * hash and any revoke: the shared token opens the id again, so the device can pick up its
   * new key over the relay; the host registers the new hash once the device has used it. */
  private async deviceTokenHash(request: Request, url: URL, deviceId: string): Promise<Response> {
    if (request.method !== "PUT" && request.method !== "DELETE") return json(405, { error: "putOrDeleteOnly" });
    if (!ID_PATTERN.test(deviceId)) return json(400, { error: "badDeviceId" });
    // Only a registered machine's host: this endpoint never registers a machine.
    if ((await this.hashes()).host === undefined) return json(403, { error: "unknownMachine" });
    const refused = await this.authHost(request, url);
    if (refused) return refused;
    await this.addUnits(REQUEST_UNITS);
    if (request.method === "PUT") {
      let body: { hash?: unknown };
      try {
        body = await request.json();
      } catch {
        return json(400, { error: "badJson" });
      }
      if (typeof body.hash !== "string" || !HASH_PATTERN.test(body.hash)) return json(400, { error: "badHash" });
      await this.ctx.storage.put(`own:${deviceId}`, body.hash);
      await this.ctx.storage.delete(`revoked:${deviceId}`);
      return json(200, { stored: true });
    }
    if (url.searchParams.get("release") === "1") {
      await this.ctx.storage.delete([`own:${deviceId}`, `revoked:${deviceId}`]);
      return json(200, { released: true });
    }
    const had = (await this.ctx.storage.get<string>(`own:${deviceId}`)) !== undefined;
    const revoke = had || url.searchParams.get("revoke") === "1";
    await this.ctx.storage.delete([`own:${deviceId}`, `push:${deviceId}`]);
    if (revoke) await this.ctx.storage.put(`revoked:${deviceId}`, true);
    for (const ws of this.deviceSockets(deviceId)) MachineRelay.close(ws, CLOSE_DEVICE_REVOKED, "device removed");
    return json(200, { removed: true, revoked: revoke });
  }

  // ---------------------------------------------------------------- frames

  private log(direction: string, deviceId: string, frame: Uint8Array): void {
    const mode = this.env.RELAY_LOG_FRAMES;
    if (mode !== "1" && mode !== "full") return;
    const line: Record<string, unknown> = { relayFrame: direction, device: deviceId, bytes: frame.length, head: hex(frame, 16) };
    if (mode === "full") line.base64 = base64(frame);
    console.log(JSON.stringify(line));
  }

  async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    const a = ws.deserializeAttachment() as Attachment | null;
    if (!a) return;
    if (a.role === "host") {
      if (typeof message === "string") {
        let m: { t?: unknown; d?: unknown; code?: unknown; reason?: unknown };
        try {
          m = JSON.parse(message);
        } catch {
          return;
        }
        if (m.t === "close" && typeof m.d === "string") {
          const code = typeof m.code === "number" && m.code >= 4000 && m.code < 5000 ? m.code : 4001;
          const reason = typeof m.reason === "string" ? m.reason.slice(0, 100) : "closed by host";
          for (const d of this.deviceSockets(m.d)) MachineRelay.close(d, code, reason);
        }
        return;
      }
      const e = openEnvelope(message);
      if (!e) return;
      if (!(await this.countFrame())) return;
      const targets = this.deviceSockets(e.deviceId);
      if (targets.length === 0) {
        MachineRelay.send(ws, JSON.stringify({ t: "close", d: e.deviceId }));
        return;
      }
      this.log("host->device", e.deviceId, e.frame);
      for (const d of targets) MachineRelay.send(d, e.frame);
      return;
    }
    if (a.replaced || typeof message === "string") return; // devices send only frames
    if (!(await this.countFrame())) return;
    const host = this.hostSocketNow();
    if (!host) {
      MachineRelay.send(ws, hostOffline);
      return;
    }
    const frame = new Uint8Array(message);
    this.log("device->host", a.deviceId, frame);
    MachineRelay.send(host, envelope(a.deviceId, frame));
  }

  async webSocketClose(ws: WebSocket, code: number, reason: string): Promise<void> {
    this.closed(ws);
    MachineRelay.close(ws, code === 1005 || code === 1006 ? 1000 : code, reason);
  }

  async webSocketError(ws: WebSocket): Promise<void> {
    this.closed(ws);
  }

  private closed(ws: WebSocket): void {
    const a = ws.deserializeAttachment() as Attachment | null;
    if (!a) return;
    if (a.role === "host") {
      if (this.hostSocketNow() === null) {
        for (const d of this.deviceSockets()) MachineRelay.send(d, hostOffline);
      }
      this.ctx.waitUntil(this.ctx.storage.put("hostSeenAt", Date.now()));
      return;
    }
    if (a.replaced) return;
    const host = this.hostSocketNow();
    if (host) MachineRelay.send(host, JSON.stringify({ t: "close", d: a.deviceId }));
  }
}
