// Firestore rules tests for the Firebase Spark (free) plan build, where the
// app writes to Firestore directly (lib/services/backend.dart).
import { before, beforeEach, after, test } from "node:test";
import { readFileSync } from "node:fs";
import {
  initializeTestEnvironment,
  assertFails,
  assertSucceeds,
} from "@firebase/rules-unit-testing";
import {
  doc,
  getDoc,
  getDocs,
  setDoc,
  updateDoc,
  writeBatch,
  collection,
  query,
  where,
  serverTimestamp,
  Timestamp,
  Bytes,
} from "firebase/firestore";

let env;
const now = () => Timestamp.now();
const item = (over = {}) => ({
  ownerId: "owner",
  type: "found",
  title: "Хар түрийвч",
  description: "Хар өнгийн арьсан түрийвч",
  category: "Түрийвч",
  district: "Баянгол",
  placeName: "Төв шуудан",
  eventDate: Timestamp.fromDate(new Date("2026-12-01T00:00:00Z")),
  imagePaths: [],
  searchTokens: ["түрийвч"],
  status: "open",
  isHidden: false,
  isDeleted: false,
  pendingCount: 0,
  disputeCount: 0,
  verifiedClaimId: null,
  createdAt: Timestamp.fromDate(new Date("2026-12-01T00:00:00Z")),
  updatedAt: Timestamp.fromDate(new Date("2026-12-01T00:00:00Z")),
  ...over,
});
const db = (uid, extra = {}) =>
  uid
    ? env.authenticatedContext(uid, { email: `${uid}@example.test`, ...extra }).firestore()
    : env.unauthenticatedContext().firestore();

before(async () => {
  env = await initializeTestEnvironment({
    projectId: "demo-lost-found",
    firestore: {
      host: "127.0.0.1",
      port: 8080,
      rules: readFileSync(new URL("../../firestore.rules", import.meta.url), "utf8"),
    },
  });
});
after(() => env?.cleanup());
beforeEach(async () => {
  await env.clearFirestore();
  await env.withSecurityRulesDisabled(async (ctx) => {
    const d = ctx.firestore();
    await setDoc(doc(d, "items/item"), item());
    await setDoc(doc(d, "items/hidden"), item({ isHidden: true }));
    await setDoc(doc(d, "itemSecrets/item"), { ownerId: "owner", secretDetail: "Нууц тэмдэг" });
    for (const u of ["owner", "alice", "bob"])
      await setDoc(doc(d, `privateProfiles/${u}`), {
        name: u, email: `${u}@example.test`, phone: "99112233",
      });
  });
});

async function claim(uid = "alice", id = "c1") {
  const d = db(uid), b = writeBatch(d);
  b.set(doc(d, `claims/${id}`), {
    itemId: "item", itemTitle: "Хар түрийвч", ownerId: "owner", claimantId: uid,
    answer: "Дотор нь оюутны үнэмлэх бий", contents: "", proofPaths: [],
    status: "pending", createdAt: now(), updatedAt: now(),
  });
  b.set(doc(d, `claimContacts/${id}`), {
    ownerId: "owner", claimantId: uid,
    claimant: { name: uid, email: `${uid}@example.test`, phone: "99112233" },
  });
  b.set(doc(d, `claimLocks/${uid}_item`), {
    claimId: id, claimantId: uid, itemId: "item", active: true,
  });
  b.update(doc(d, "items/item"), { pendingCount: 1, status: "claimed", updatedAt: now() });
  b.set(doc(collection(d, "notifications")), {
    actorId: uid, recipientId: "owner", type: "claim_received", title: "Шинэ нэхэмжлэл",
    body: "Хар түрийвч", refType: "claim", refId: id, isRead: false, createdAt: now(),
  });
  b.set(doc(collection(d, "auditLogs")), {
    actorId: uid, action: "claim.create", targetId: id, createdAt: now(),
  });
  return b.commit();
}

test("guests list public items but not hidden ones or secrets", async () => {
  const g = db(null);
  await assertSucceeds(getDocs(query(collection(g, "items"), where("isHidden", "==", false))));
  await assertFails(getDocs(collection(g, "items")));
  await assertFails(getDoc(doc(g, "items/hidden")));
  await assertFails(getDoc(doc(g, "itemSecrets/item")));
  await assertSucceeds(getDoc(doc(db("owner"), "itemSecrets/item")));
  await assertFails(getDoc(doc(db("alice"), "itemSecrets/item")));
});

test("owner creates an item with its secret; forged owner is rejected", async () => {
  const d = db("alice"), b = writeBatch(d);
  b.set(doc(d, "items/new1"), item({ ownerId: "alice" }));
  b.set(doc(d, "itemSecrets/new1"), { ownerId: "alice", secretDetail: "abc", createdAt: now() });
  await assertSucceeds(b.commit());
  await assertFails(setDoc(doc(d, "items/new2"), item({ ownerId: "bob" })));
  await assertFails(setDoc(doc(d, "items/new3"), item({ ownerId: "alice", status: "verified" })));
  await assertFails(setDoc(doc(db("nobody"), "items/new4"), item({ ownerId: "nobody" })));
});

test("only the owner edits; owner cannot unhide an admin-hidden item", async () => {
  await assertSucceeds(updateDoc(doc(db("owner"), "items/item"), { title: "Шинэ нэр", updatedAt: now() }));
  await assertFails(updateDoc(doc(db("alice"), "items/item"), { title: "Хак" }));
  await assertFails(updateDoc(doc(db("owner"), "items/hidden"), { isHidden: false }));
  await assertSucceeds(updateDoc(doc(db("admin", { admin: true }), "items/hidden"), { isHidden: false }));
});

test("claim flow: create, decide, contacts after verification", async () => {
  await assertSucceeds(claim());
  // claimant cannot claim twice-style tamper of other fields
  await assertFails(updateDoc(doc(db("alice"), "items/item"), { title: "x" }));
  // owner cannot see contacts before verification
  await assertFails(getDoc(doc(db("owner"), "claimContacts/c1")));
  const d = db("owner"), b = writeBatch(d);
  b.update(doc(d, "claims/c1"), { status: "verified", decisionReason: "", updatedAt: now() });
  b.set(doc(d, "claimContacts/c1"), {
    owner: { name: "owner", email: "owner@example.test", phone: "99112233" },
  }, { merge: true });
  b.set(doc(d, "claimLocks/alice_item"), { claimId: "c1", claimantId: "alice", itemId: "item", active: true });
  b.update(doc(d, "items/item"), { status: "verified", verifiedClaimId: "c1", pendingCount: 0, updatedAt: now() });
  await assertSucceeds(b.commit());
  await assertSucceeds(getDoc(doc(db("alice"), "claimContacts/c1")));
  await assertSucceeds(getDoc(doc(db("owner"), "claimContacts/c1")));
  await assertFails(getDoc(doc(db("bob"), "claimContacts/c1")));
  // claimant cannot self-verify
  await assertFails(updateDoc(doc(db("alice"), "claims/c1"), { status: "verified" }));
});

test("claimant withdraws; others cannot read the claim", async () => {
  await claim();
  await assertFails(getDoc(doc(db("bob"), "claims/c1")));
  await assertSucceeds(getDocs(query(collection(db("owner"), "claims"), where("ownerId", "==", "owner"))));
  await assertSucceeds(getDocs(query(
    collection(db("owner"), "claims"), where("itemId", "==", "item"), where("ownerId", "==", "owner"),
  )));
  const d = db("alice"), b = writeBatch(d);
  b.update(doc(d, "claims/c1"), { status: "withdrawn", updatedAt: now() });
  b.set(doc(d, "claimLocks/alice_item"), { claimId: "c1", claimantId: "alice", itemId: "item", active: false });
  b.update(doc(d, "items/item"), { pendingCount: 0, status: "open", updatedAt: now() });
  await assertSucceeds(b.commit());
});

test("a user without a lock cannot change item counters", async () => {
  await assertFails(updateDoc(doc(db("bob"), "items/item"), { pendingCount: 0, status: "open" }));
});

test("notifications: only recipient reads and marks read; actor must be self", async () => {
  await claim();
  const mine = await getDocs(query(collection(db("owner"), "notifications"), where("recipientId", "==", "owner")));
  await assertSucceeds(updateDoc(mine.docs[0].ref, { isRead: true }));
  await assertFails(getDocs(collection(db("alice"), "notifications")));
  await assertFails(setDoc(doc(db("alice"), "notifications/x"), {
    actorId: "bob", recipientId: "owner", type: "t", title: "t", body: "", refType: "item", refId: "item", isRead: false, createdAt: now(),
  }));
});

test("media: own images up to 750KB, item images public", async () => {
  const data = Bytes.fromUint8Array(new Uint8Array(1000));
  const m = { kind: "items", ownerId: "alice", parentId: "it1", mime: "image/jpeg", data, createdAt: serverTimestamp() };
  await assertSucceeds(setDoc(doc(db("alice"), "media/items~alice~it1~a1.jpg"), m));
  await assertSucceeds(getDoc(doc(db(null), "media/items~alice~it1~a1.jpg")));
  await assertFails(setDoc(doc(db("alice"), "media/items~bob~it1~a2.jpg"), m));
  await assertFails(setDoc(doc(db("alice"), "media/items~alice~it1~a3.jpg"), {
    ...m, data: Bytes.fromUint8Array(new Uint8Array(800 * 1024)),
  }));
  await assertSucceeds(setDoc(doc(db("alice"), "media/claims~alice~c9~p1.jpg"), { ...m, kind: "claims", parentId: "c9" }));
  await assertFails(getDoc(doc(db("bob"), "media/claims~alice~c9~p1.jpg")));
});

test("admin-only collections", async () => {
  await assertFails(getDocs(collection(db("alice"), "auditLogs")));
  await assertSucceeds(getDocs(collection(db("admin", { admin: true }), "auditLogs")));
  await assertSucceeds(getDocs(collection(db("admin", { admin: true }), "privateProfiles")));
  await assertFails(getDocs(collection(db("alice"), "privateProfiles")));
});
