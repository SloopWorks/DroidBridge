// Run with Node.js 22 or later from any directory. The RFC 8032 seeds are
// public test vectors. Never use these keys outside test fixtures.
import { createECDH, webcrypto } from "node:crypto";
import { writeFile } from "node:fs/promises";

const { subtle } = webcrypto;
const seeds = [
  "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
  "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
];
const publicKeys = [
  "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
  "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c",
];
const keyIDs = ["beta-primary", "beta-next"];
const pkcs8Prefix = Buffer.from("302e020100300506032b657004220420", "hex");
const key = await Promise.all(seeds.map(seed =>
  subtle.importKey("pkcs8", Buffer.concat([pkcs8Prefix, Buffer.from(seed, "hex")]), "Ed25519", false, ["sign"]),
));
const base64url = value => Buffer.from(value).toString("base64url");
const encode = value => base64url(JSON.stringify(value));
const installation = createECDH("prime256v1");
installation.setPrivateKey(Buffer.from("01", "hex"));
const installationThumbprint = base64url(await subtle.digest("SHA-256", installation.getPublicKey()));
const activationID = base64url(Buffer.from("00112233445566778899aabbccddeeff", "hex"));
const now = 1796102600;
const header = { typ: "droidally-beta-lease+jwt", alg: "Ed25519", kid: keyIDs[0] };
const claims = {
  v: 1,
  iss: "https://sloopworks.com",
  aud: "droidally-desktop",
  channel: "beta",
  sub: activationID,
  jti: base64url(Buffer.from("aabbccddeeff00112233445566778899", "hex")),
  installation: installationThumbprint,
  iat: now - 100,
  nbf: now - 100,
  exp: now + 900,
  beta_ends_at: now + 10_000,
  revision: 7,
  min_build: 945,
};

async function sign(protectedHeader = encode(header), payload = encode(claims), keyIndex = 0) {
  const message = protectedHeader + "." + payload;
  const signature = await subtle.sign("Ed25519", key[keyIndex], Buffer.from(message));
  const verifier = await subtle.importKey("raw", Buffer.from(publicKeys[keyIndex], "hex"), "Ed25519", false, ["verify"]);
  if (!await subtle.verify("Ed25519", verifier, signature, Buffer.from(message))) {
    throw new Error("Generated fixture failed independent Ed25519 key verification");
  }
  return message + "." + base64url(signature);
}

const change = (name, value) => sign(encode(header), encode({ ...claims, [name]: value }));
const withJSON = json => sign(encode(header), base64url(json));
const json = JSON.stringify(claims);
const cases = {
  valid: await sign(),
  rotation: await sign(encode({ ...header, kid: keyIDs[1] }), encode(claims), 1),
  validEscapedJSON: await withJSON("\n  " + json.replaceAll("/", String.raw`\/`) + "\r\n"),
  wrongPhase: await sign(encode({ ...header, typ: "droidally-access-status+jwt" })),
  wrongAlgorithm: await sign(encode({ ...header, alg: "EdDSA" })),
  remoteKey: await sign(encode({ ...header, jku: "https://example.invalid/jwks" })),
  unknownKey: await sign(encode({ ...header, kid: "beta-unknown" })),
  duplicateHeader: await sign(base64url('{"typ":"droidally-beta-lease+jwt","alg":"Ed25519","kid":"beta-primary","\\u006bid":"beta-primary"}')),
  expired: await change("exp", now),
  future: await sign(encode(header), encode({ ...claims, iat: now + 1, nbf: now + 1 })),
  wrongIssuer: await change("iss", "https://example.invalid"),
  wrongAudience: await change("aud", "another-product"),
  wrongChannel: await change("channel", "paid"),
  wrongVersion: await change("v", 2),
  legacyActivationID: await change("sub", "00112233-4455-6677-8899-aabbccddeeff"),
  shortTokenID: await change("jti", "YWJj"),
  invalidThumbprint: await change("installation", installationThumbprint + "="),
  unknownField: await change("online_required", 1),
  beforeIssue: await change("nbf", now - 200),
  pastCutoff: await change("exp", claims.beta_ends_at + 1),
  lifetimeExact: await sign(encode(header), encode({
    ...claims, exp: claims.iat + 604800, beta_ends_at: claims.iat + 604800,
  })),
  lifetimeOver: await sign(encode(header), encode({
    ...claims, exp: claims.iat + 604801, beta_ends_at: claims.iat + 604801,
  })),
  duplicatePayload: await withJSON(json.replace(/}$/, ',"\\u0069at":' + claims.iat + '}')),
  unsafeInteger: await withJSON(json.replace('"revision":7', '"revision":9007199254740992')),
  negativeInteger: await withJSON(json.replace('"revision":7', '"revision":-7')),
  decimalInteger: await withJSON(json.replace('"revision":7', '"revision":7.0')),
  exponentInteger: await withJSON(json.replace('"revision":7', '"revision":7e0')),
  leadingZero: await withJSON(json.replace('"revision":7', '"revision":07')),
  arrayValue: await withJSON(json.replace('"revision":7', '"revision":[7]')),
  unicodeWhitespace: await withJSON("\u00a0" + json),
  trailingObject: await withJSON(json + "{}"),
};

const [protectedHeader, , signature] = cases.valid.split(".");
cases.tamperedPayload = protectedHeader + "." + encode({ ...claims, min_build: 1 }) + "." + signature;
const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
const alias = alphabet[alphabet.indexOf(signature.at(-1)) + 1];
cases.nonCanonicalSignature = cases.valid.slice(0, -1) + alias;

const fixture = {
  now, issuer: claims.iss, activationID, installationThumbprint,
  signingKeys: Object.fromEntries(keyIDs.map((id, index) => [id, base64url(Buffer.from(publicKeys[index], "hex"))])),
  cases,
};
await writeFile(new URL("beta-lease-v1.json", import.meta.url), JSON.stringify(fixture, null, 2) + "\n");
