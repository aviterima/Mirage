// Server-side pilot rules. Firestore holds balances, counters and anonymous receipts.
// Never trust an Android-supplied price, credit quantity or precomputed balance.
import { createHash } from "node:crypto";

export const PACKAGE = "com.erikaai.mirage";
export const PACKS = new Map([
  ["mirage_routes_4", 4], ["mirage_routes_10", 10], ["mirage_routes_30", 30],
]);
export const digest = text => createHash("sha256").update(text).digest("hex");

export class Denied extends Error {
  constructor(status, message) { super(message); this.status = status; }
}
export function installID(raw) {
  if (typeof raw !== "string" || !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(raw))
    throw new Denied(401, "Missing or invalid install ID.");
  return raw.toLowerCase();
}

export async function redeem({ db, wallet, publisher, productId, purchaseToken }) {
  const amount = PACKS.get(productId);
  if (!amount || typeof purchaseToken !== "string" || !/^[!-~]{1,4096}$/.test(purchaseToken))
    throw new Denied(400, "Invalid route pack or purchase token.");
  const ref = db.collection("playPackReceipts").doc(digest(purchaseToken));
  const request = { packageName: PACKAGE, productId, token: purchaseToken };
  const { data: payment } = await publisher.get(request);
  if (payment.purchaseState !== 0 || ![0, 1].includes(payment.consumptionState) ||
      (payment.productId != null && payment.productId !== productId) ||
      (payment.quantity ?? 1) !== 1 || (payment.refundableQuantity ?? 1) !== 1 ||
      payment.obfuscatedExternalAccountId !== wallet.id)
    throw new Denied(409, "This purchase is not complete or does not match this installation.");

  // No external actions inside the transaction. Firestore may rerun this callback.
  await db.runTransaction(async tx => {
    const receipt = await tx.get(ref);
    if (receipt.exists) {
      const old = receipt.data();
      if (old.owner !== wallet.id || old.productId !== productId)
        throw new Denied(409, "Purchase belongs to a different wallet or pack.");
      return;
    }
    if (payment.consumptionState !== 0) throw new Denied(409, "Purchase already consumed.");
    const w = (await tx.get(wallet)).data() ?? {};
    tx.create(ref, { owner: wallet.id, productId, amount, grantedAt: Date.now() });
    tx.set(wallet, {
      credits: (w.credits ?? 0) + amount,
      places: (w.places ?? 0) + amount / 2,
      geocode: (w.geocode ?? 0) + amount,
      // Budget one initial directions attempt, two preview/start repeats and
      // one additional attempt for a technical failure per credit, pooled.
      directions: (w.directions ?? 0) + 4 * amount,
    }, { merge: true });
  });
  // Grant first, then consume. A lost response or a failed consume is retriable
  // with the same token. Consumed tokens can only succeed with a matching receipt.
  if (payment.consumptionState === 0) {
    try { await publisher.consume(request); }
    catch {
      const { data } = await publisher.get(request);
      if (data.purchaseState !== 0 || data.consumptionState !== 1)
        throw new Denied(503, "Purchase recorded. Refresh purchases to finish processing.");
    }
  }
  return { verified: true, credits: (await wallet.get()).data().credits };
}

function point(value) {
  if (typeof value !== "string" || value.length > 64 ||
      !/^-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?,-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?$/.test(value))
    throw new Denied(400, "A latitude and longitude are required.");
  const [lat, lng] = value.split(",").map(Number);
  if (Math.abs(lat) > 90 || Math.abs(lng) > 180) throw new Denied(400, "Invalid coordinates.");
  return lat + "," + lng;
}

export function directions(query, walletID) {
  const { origin, destination, mode = "driving", transit_mode: transit } = query;
  if (!["driving", "walking", "bicycling", "transit"].includes(mode))
    throw new Denied(400, "Unknown travel mode.");
  const stops = query.waypoints == null ? [] : String(query.waypoints).split("|").map(point);
  if (stops.length > 10) throw new Denied(400, "Use at most ten intermediate stops per request.");
  const params = new URLSearchParams({ origin: point(origin), destination: point(destination), mode });
  if (stops.length) params.set("waypoints", stops.join("|"));
  // Use standard driving only. Passing departure_time on a drive can incur
  // Advanced traffic charges. Do not forward arbitrary caller-provided flags.
  if (mode === "transit") {
    params.set("departure_time", "now");
    if (transit != null && typeof transit === "string" && /^(bus|subway|train|tram|rail)$/.test(transit))
      params.set("transit_mode", transit);
  }
  return { params, count: stops.length + 1, id: digest(walletID + "/" + params.toString()) };
}

export function hasRoute(body, count) {
  const route = body?.routes?.[0];
  return body?.status === "OK" && typeof route?.overview_polyline?.points === "string" &&
    route.overview_polyline.points.length > 0 && Array.isArray(route.legs) &&
    route.legs.length === count && route.legs.every(leg => leg?.distance?.value >= 0 && leg?.duration?.value >= 0);
}

const low = () => new Denied(402, "Insufficient route credits. Open Route packs to add more.");
const limit = kind => new Denied(429, kind === "directions"
  ? "Route request limit reached. Contact support if you need help using your remaining credits."
  : "This pack’s pooled " + (kind === "places" ? "place searches" : "address lookups") +
    " are used up. Drop a pin or pick a saved place instead.");
const live = (w, leg, now) => leg && w.recent?.[leg.id]?.until > now;

// Bound provider spend even when requests fail, are abandoned or arrive together.
// This consumes request quota only. A route credit moves only in completeLeg.
export function reserve(w, kind, leg, now) {
  const repeat = live(w, leg, now);
  if (!repeat && (w.credits ?? 0) < (leg?.count ?? 1)) throw low();
  if ((w[kind] ?? 0) < 1) throw limit(kind);
  const patch = { [kind]: w[kind] - 1 };
  if (repeat) {
    const prior = w.recent[leg.id];
    if (prior.repeats <= 0) throw limit(kind);
    patch.recent = { ...w.recent, [leg.id]: { ...prior, repeats: prior.repeats - 1 } };
  }
  return { patch, repeat: Boolean(repeat) };
}

// Both preview and start may finish before the other commits. Re-read the
// receipt atomically at completion so one successful route spends only once.
export function completeLeg(w, leg, now) {
  if (live(w, leg, now)) return {};
  if ((w.credits ?? 0) < leg.count) throw low();
  const recent = Object.fromEntries(Object.entries(w.recent ?? {}).filter(([, item]) => item.until > now));
  if (Object.keys(recent).length >= 250) throw limit("directions");
  recent[leg.id] = { until: now + 30 * 60_000, repeats: 2 };
  return { credits: w.credits - leg.count, recent };
}
