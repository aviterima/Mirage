import test from "node:test";
import assert from "node:assert/strict";
import { PACKAGE, digest, installID, redeem, directions, reserve, completeLeg, hasRoute } from "./store.mjs";

const install = "cccccccc-ffff-4444-9000-aaaaaaaaaaaa";
const walletId = digest(install);
const order = { purchaseToken: "token/example.1", productId: "mirage_routes_4" };
function fixture() {
  const docs = new Map();
  const doc = id => ({ id, get: async () => ({ exists: docs.has(id), data: () => docs.get(id) }) });
  let chain = Promise.resolve();
  const db = {
    collection: key => ({ doc: id => doc(key + "/" + id) }),
    runTransaction(fn) {
      // Model the serializable outcome of two requests reaching the same receipt.
      const result = chain.then(() => fn({
        get: ref => ref.get(),
        create: (ref, val) => { assert.ok(!docs.has(ref.id)); docs.set(ref.id, val); },
        set: (ref, val) => docs.set(ref.id, { ...docs.get(ref.id), ...val }),
      }));
      chain = result.catch(() => {});
      return result;
    },
  };
  const payment = { purchaseState: 0, productId: order.productId, consumptionState: 0,
    obfuscatedExternalAccountId: walletId };
  const publisher = {
    async get(req) {
      assert.equal(req.packageName, PACKAGE);
      return { data: { ...payment } };
    },
    async consume() { payment.consumptionState = 1; },
  };
  return { db, wallet: doc(walletId), publisher, payment, docs, ...order };
}

test("strict install ID and case normalization", () => {
  assert.equal(installID(install.toUpperCase()), install);
  assert.throws(() => installID("-".repeat(36)));
  assert.throws(() => installID("../other"));
});
test("concurrent redemptions and replay yield one pack", async () => {
  const f = fixture();
  const responses = await Promise.all([redeem(f), redeem(f)]);
  assert.deepEqual(responses[0], { verified: true, credits: 4 });
  assert.deepEqual(responses[1], responses[0]);
  assert.deepEqual(await redeem(f), responses[0]);
  assert.equal(f.payment.consumptionState, 1);
  assert.deepEqual(f.docs.get(walletId), { credits: 4, places: 2, geocode: 4, directions: 10 });
  assert.ok(!JSON.stringify([...f.docs.entries()]).includes(order.purchaseToken));
});
test("second distinct Play purchase adds to the same wallet", async () => {
  const f = fixture();
  await redeem(f);
  f.payment.consumptionState = 0;
  f.payment.productId = "mirage_routes_10";
  assert.equal((await redeem({ ...f, productId: f.payment.productId, purchaseToken: "another" })).credits, 14);
});
test("consume failure and response loss recover without a second grant", async () => {
  const f = fixture();
  f.publisher.consume = async () => { throw new Error("unavailable"); };
  await assert.rejects(redeem(f), { status: 503 });
  assert.equal(f.docs.get(walletId).credits, 4);
  f.publisher.consume = async () => { f.payment.consumptionState = 1; throw new Error("response lost"); };
  assert.deepEqual(await redeem(f), { verified: true, credits: 4 });
});
test("reject pending, refunded, wrong account, wrong pack and untracked consumed tokens", async () => {
  for (const patch of [{ purchaseState: 2 }, { purchaseState: 1 }, { refundableQuantity: 0 },
    { obfuscatedExternalAccountId: "someone-else" }, { quantity: 2 }, { productId: "mirage_routes_30" },
    { consumptionState: 1 }]) {
    const f = fixture();
    Object.assign(f.payment, patch);
    await assert.rejects(redeem(f), { status: 409 });
    assert.equal(f.docs.size, 0);
  }
});
test("no assistant, arbitrary pack or empty token", async () => {
  for (const productId of ["mirage_assistant", "credits_500", "constructor", "__proto__"])
    await assert.rejects(redeem({ ...fixture(), productId }), { status: 400 });
  await assert.rejects(redeem({ ...fixture(), purchaseToken: "" }), { status: 400 });
});
const query = { origin: "32.00,-111.5", destination: "33,-110", mode: "driving" };
const leg = directions(query, walletId);
test("normalize coordinates and remove high cost parameters, keep transit", () => {
  const trip = directions({ ...query, origin: "32,-111.50", departure_time: "now", traffic_model: "best_guess", key: "bogus" }, walletId);
  assert.equal(trip.id, leg.id);
  assert.deepEqual([...trip.params.keys()], ["origin","destination","mode"]);
  assert.equal(directions({ ...query, mode: "transit", transit_mode: "bus" }, walletId).params.get("transit_mode"), "bus");
  assert.throws(() => directions({ ...query, origin: "100,15" }, walletId));
  assert.throws(() => directions({ ...query, waypoints: Array(11).fill("30,2").join("|") }, walletId));
});
test("search consumes bounded allowance only and requires a positive balance", () => {
  for (const kind of ["places", "geocode"]) {
    const w = { credits: 1, [kind]: 1 };
    assert.deepEqual(reserve(w, kind, null, 0).patch, { [kind]: 0 });
    assert.throws(() => reserve({ ...w, credits: 0 }, kind, null, 0), { status: 402 });
    assert.throws(() => reserve({ ...w, [kind]: 0 }, kind, null, 0), { status: 429 });
  }
});
test("only a complete route debits one credit per leg", () => {
  const trip = directions({ ...query, waypoints: "32,-112" }, walletId);
  const one = { distance: { value: 50 }, duration: { value: 30 } };
  const ok = { status: "OK", routes: [{ legs: [one, one], overview_polyline: { points: "test" } }] };
  assert.equal(trip.count, 2);
  assert.equal(hasRoute(ok, 2), true);
  assert.equal(hasRoute(ok, 3), false);
  assert.equal(hasRoute({ status: "ZERO_RESULTS" }, 2), false);
  assert.equal(hasRoute({ status: "OK", routes: [{}] }, 2), false);
  const w = { credits: 2, directions: 8 };
  assert.deepEqual(reserve(w, "directions", trip, 1).patch, { directions: 7 });
  assert.equal(completeLeg(w, trip, 2).credits, 0);
  assert.throws(() => reserve({ ...w, credits: 1 }, "directions", trip, 1), { status: 402 });
});
test("one paid preview allows one bounded same-route repeat, even at a zero balance", () => {
  const w = { credits: 1, directions: 4 };
  Object.assign(w, reserve(w, "directions", leg, 10).patch);
  Object.assign(w, completeLeg(w, leg, 12));
  assert.equal(w.credits, 0);
  assert.deepEqual(completeLeg(w, leg, 13), {});
  {
    const now = 20;
    const r = reserve(w, "directions", leg, now);
    assert.equal(r.repeat, true);
    Object.assign(w, r.patch);
    assert.equal(w.credits, 0);
  }
  assert.throws(() => reserve(w, "directions", leg, 50), { status: 429 });
  assert.throws(() => reserve(w, "directions", leg, 1800012), { status: 402 });
});

test("launch packs bound the number of paid calls and exclude deferred products", async () => {
  for (const count of [4, 10]) {
    const f = fixture();
    f.payment.productId = f.productId = "mirage_routes_" + count;
    await redeem(f);
    const w = f.docs.get(walletId);
    assert.deepEqual(w, { credits: count, places: count/2, geocode: count, directions: 5*count/2 });
    assert.equal(32*w.places + 5*w.geocode + 5*w.directions, count === 10 ? 335 : 134);
  }
  for (const productId of ["mirage_routes_30", "mirage_assistant"]) {
    await assert.rejects(redeem({ ...fixture(), productId }), {status:400});
  }
});
