// Mirage gateway. The Play pilot is opt-in and isolated from legacy test installs.
import express from "express";
import { Firestore } from "@google-cloud/firestore";
import { google } from "googleapis";
import { PACKAGE, Denied, digest, installID, redeem, directions, hasRoute, reserve, completeLeg } from "./store.mjs";

const KEY = process.env.GOOGLE_MAPS_KEY;
if (!KEY) throw new Error("GOOGLE_MAPS_KEY is required");
const checkoutEnabled = process.env.PLAY_CHECKOUT === "true";
const legacyGrant = Number(process.env.FREE_CREDITS ?? 200);
const publisher = checkoutEnabled ? google.androidpublisher({
  version: "v3",
  auth: new google.auth.GoogleAuth({ scopes: ["https://www.googleapis.com/auth/androidpublisher"] }),
}).purchases.products : null;
const db = new Firestore();
const app = express();
app.use(express.json({ limit: "64kb" }));

// Express 4 does not automatically pass async exceptions to error handlers.
const wrap = fn => (req, res, next) => Promise.resolve(fn(req, res, next)).catch(next);
const balance = async ref => (await ref.get()).data()?.credits ?? 0;
app.use("/v1", wrap(async (req, res, next) => {
  res.set("Cache-Control", "no-store");
  const id = installID(req.get("X-Mirage-Install"));
  if (checkoutEnabled) {
    req.wallet = db.collection("playWallets").doc(digest(id));
  } else {
    req.wallet = db.collection("installs").doc(id);
    await db.runTransaction(async tx => {
      if (!(await tx.get(req.wallet)).exists)
        tx.create(req.wallet, { credits: legacyGrant, created: new Date() });
    });
  }
  next();
}));

app.get("/v1/credits", wrap(async (req, res) => {
  const credits = await balance(req.wallet);
  res.set("X-Mirage-Credits", String(credits)).json({ credits, checkoutEnabled, packageName: PACKAGE });
}));

app.post("/v1/purchase", wrap(async (req, res) => {
  if (!checkoutEnabled) throw new Denied(403, "Purchases are disabled on this gateway.");
  const { productId, purchaseToken } = req.body ?? {};
  const result = await redeem({ db, wallet: req.wallet, publisher, productId, purchaseToken });
  res.set("X-Mirage-Credits", String(result.credits)).json(result);
}));

async function mutate(ref, change) {
  return db.runTransaction(async tx => {
    const w = (await tx.get(ref)).data() ?? {};
    const { patch, repeat } = change(w, Date.now());
    if (Object.keys(patch).length) tx.update(ref, patch);
    return { credits: patch.credits ?? w.credits ?? 0, repeat };
  });
}

async function proxy(req, res, kind, path, init = {}, leg = null) {
  let current = await mutate(req.wallet, (w, now) => {
    if (checkoutEnabled) return reserve(w, kind, leg, now);
    if (!(w.credits > 0)) throw new Denied(402, "Out of test credits.");
    return { patch: { credits: w.credits - 1 } };
  });
  res.set("X-Mirage-Credits", String(current.credits));
  const response = await fetch(path, { ...init, signal: AbortSignal.timeout(9000) });
  const body = await response.json();
  if (checkoutEnabled && leg && !current.repeat && response.ok && hasRoute(body, leg.count)) {
    current = await mutate(req.wallet, (w, now) => ({ patch: completeLeg(w, leg, now) }));
    res.set("X-Mirage-Credits", String(current.credits));
  }
  res.status(response.status).json(body);
}

app.get("/v1/directions", wrap(async (req, res) => {
  const leg = checkoutEnabled ? directions(req.query, req.wallet.id) : null;
  const q = leg?.params ?? new URLSearchParams(req.query);
  q.set("key", KEY);
  await proxy(req, res, "directions", "https://maps.googleapis.com/maps/api/directions/json?" + q, {}, leg);
}));

app.get("/v1/geocode", wrap(async (req, res) => {
  if (checkoutEnabled && (typeof req.query.address !== "string" || !req.query.address.trim() ||
      req.query.address.length > 512)) throw new Denied(400, "Enter a valid address.");
  const q = new URLSearchParams(checkoutEnabled ? { address: req.query.address } : req.query);
  q.set("key", KEY);
  await proxy(req, res, "geocode", "https://maps.googleapis.com/maps/api/geocode/json?" + q);
}));

app.post("/v1/places/searchText", wrap(async (req, res) => {
  const { textQuery, maxResultCount, locationBias } = req.body ?? {};
  if (typeof textQuery !== "string" || !textQuery.trim() || textQuery.length > 512)
    throw new Denied(400, "Enter a valid place.");
  // Lock the field mask. The client must not be able to request Enterprise fields.
  await proxy(req, res, "places", "https://places.googleapis.com/v1/places:searchText", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "X-Goog-Api-Key": KEY,
      "X-Goog-FieldMask": "places.id,places.location,places.displayName,places.formattedAddress,places.addressComponents",
    },
    body: JSON.stringify({ textQuery, maxResultCount, locationBias }),
  });
}));

app.get("/healthz", (_req, res) => res.send("ok"));
app.use((err, req, res, _next) => {
  // Never return or log raw upstream exceptions, tokens, request URLs or keys.
  const known = err instanceof Denied;
  const code = known ? err.status : err.type === "entity.parse.failed" ? 400 : 503;
  const message = known ? err.message : "Could not process this request. Please try again.";
  if (code === 402 && req.wallet) {
    // A multi-leg request can fail even though a smaller balance remains.
    return balance(req.wallet).catch(() => null).then(n => {
      if (n != null) res.set("X-Mirage-Credits", String(n));
      res.status(code).json({ status: "OUT_OF_CREDITS", error_message: message, error: { message } });
    });
  }
  res.status(code).json({ status: "REQUEST_DENIED", error_message: message, error: { message } });
});
app.listen(process.env.PORT || 8080, () => console.log("Mirage gateway ready"));
