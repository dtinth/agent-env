#!/usr/bin/env node
/**
 * clankerpod setup — generate a compose.yaml and .env for this workstation.
 *
 *   deno run -A https://raw.githubusercontent.com/dtinth/clankerpod/main/setup.ts
 *
 * Deliberately dependency-free: it is meant to be run straight from a URL,
 * before anything has been cloned or pulled, so it should not need an import
 * map, a lockfile, or a network fetch beyond itself and generate.ts beside it.
 *
 * This file is the terminal half: prompts, files, exit codes. What the answers
 * turn into lives in generate.ts, a pure module a web UI can use as well.
 *
 * It asks about eight things and writes good defaults for the other fifty.
 * .env.example remains the reference for everything it does not ask about.
 *
 * Re-running it is the point: it reads back what it wrote last time, offers
 * those as the defaults, and preserves the secrets already in .env. That makes
 * it an upgrade tool as well as a scaffolder.
 *
 *   --answers <file>   take answers from JSON instead of prompting
 *   --out <dir>        write somewhere other than the current directory
 *   --force            overwrite without asking
 */
import {
  chmodSync,
  mkdirSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { generateKeyPairSync, createPrivateKey, createPublicKey } from "node:crypto";
import { dirname, basename } from "node:path";
import process from "node:process";
import { createInterface, type Interface } from "node:readline";
import {
  allowListProblem,
  type Answers,
  answersFromCompose,
  type AuthMode,
  CHECKS,
  DEFAULT_NAME,
  generate,
  hostPathFor,
  clientSecretKey,
  GOOGLE_CLIENT_CREATE_URL,
  isIPv4,
  needsClientSecret,
  LEGACY_ANSWERS_FILE,
  parseEnvFile,
  type Boundary,
  type Tls,
  type Publish,
  type Ssh,
  gatewayTls,
  type Component,
  COMPONENTS,
  DEFAULT_COMPONENTS,
  DEFAULT_DESKTOP_SIZE,
  desktopOf,
  DESKTOP_SIZES,
  isComponent,
  migrateAnswers,
  portClashProblem,
  type Problem,
  publicUrlFor,
  refusal,
  sortComponents,
  startupScriptBody,
  validate,
  VERSION,
  type Wireguard,
  type Workspace,
} from "./generate.ts";

// ---------------------------------------------------------------------------
// Terminal helpers
// ---------------------------------------------------------------------------

const C = {
  b: (s: string) => `\x1b[1m${s}\x1b[0m`,
  dim: (s: string) => `\x1b[2m${s}\x1b[0m`,
  y: (s: string) => `\x1b[33m${s}\x1b[0m`,
  g: (s: string) => `\x1b[32m${s}\x1b[0m`,
  r: (s: string) => `\x1b[31m${s}\x1b[0m`,
};

let interactive = true;
let preset: Record<string, unknown> = {};
/** Where the generated files land; relative answers resolve against it. */
let outDir = ".";
/**
 * The OAuth client secret, if one was pasted. Kept apart from the answers,
 * which compose.yaml carries; it is for .env only.
 */
let clientSecret: string | undefined;
/**
 * WireGuard private keys, set while collecting a wireguard deployment: the
 * server's (for .env) and the ones generated this run (for each new peer's
 * client config). Kept apart from the answers, which compose.yaml carries.
 */
let wgKeyOptions: { serverPrivateKey?: string; clientPrivateKeys?: Record<string, string> };

const args = process.argv.slice(2);

let rl: Interface | undefined;
/** Set once the wizard is done asking, so closing stdin then is expected. */
let finished = false;

/** One line from the terminal. Closing stdin instead ends the wizard. */
function prompt(question: string): Promise<string | null> {
  if (!rl) {
    rl = createInterface({ input: process.stdin, output: process.stdout });
    // Input ending mid-wizard (Ctrl-D, a closed pipe) is not an answer.
    // Treating it as "take the default" would run the remaining questions
    // unattended — including "Overwrite them?" — so stop, writing nothing.
    rl.on("close", () => {
      if (finished) return;
      note();
      note(C.r("Input closed before the questions were answered. Nothing written."));
      process.exit(1);
    });
    // Without a listener readline swallows Ctrl-C and just pauses, which
    // leaves the wizard hanging at a prompt nobody can answer.
    rl.on("SIGINT", () => {
      note();
      process.exit(130);
    });
  }
  const r = rl;
  return new Promise((resolve) => r.question(`${question} `, resolve));
}

function note(s = "") {
  console.log(s);
}
function warn(s: string) {
  console.log(`${C.y("!")} ${s}`);
}

function bad(key: string, why: string): never {
  note(`${C.r("Invalid answer")} for ${C.b(key)}: ${why}`);
  process.exit(2);
}

/** Report a problem with the answers as a whole, and stop. */
function fail(p: Problem): never {
  note();
  note(C.r(p.message));
  for (const line of p.detail ?? []) note(`  ${line}`);
  process.exit(1);
}

/** A numbered menu. Written by hand so the script stays dependency-free. */
async function select<T extends string>(
  key: string,
  question: string,
  options: { value: T; label: string; hint?: string }[],
  fallback: T,
): Promise<T> {
  if (key in preset) {
    const v = preset[key] as T;
    // An --answers file is automation input, and automation is exactly where a
    // silently-wrong value turns into a broken deployment nobody typed.
    if (!options.some((o) => o.value === v)) {
      bad(key, `expected one of ${options.map((o) => o.value).join(", ")}, got "${v}"`);
    }
    return v;
  }
  if (!interactive) return fallback;

  note();
  note(C.b(question));
  options.forEach((o, i) => {
    const mark = o.value === fallback ? C.g("*") : " ";
    note(`  ${mark} ${i + 1}) ${o.label}`);
    if (o.hint) note(`       ${C.dim(o.hint)}`);
  });
  while (true) {
    const raw = await prompt(`  choice [${options.findIndex((o) => o.value === fallback) + 1}]:`);
    if (raw === null || raw.trim() === "") return fallback;
    const n = Number(raw.trim());
    if (Number.isInteger(n) && n >= 1 && n <= options.length) {
      return options[n - 1].value;
    }
    warn(`pick 1-${options.length}`);
  }
}

async function ask(
  key: string,
  question: string,
  fallback = "",
  opts: { optional?: boolean; validate?: (v: string) => string | null } = {},
): Promise<string> {
  if (key in preset) {
    // Typed answers are trimmed; an answers file should behave the same, and
    // new URL() trims for its own parsing while the raw value goes on to be
    // written verbatim.
    const given = preset[key];
    // A number is a fine answer to a port question; anything stranger is
    // shown as written, for the validator to turn away.
    const v = (
      typeof given === "string" ? given : given == null ? "" : JSON.stringify(given)
    ).trim();
    if (!v && !opts.optional) bad(key, "required");
    const err = v && opts.validate ? opts.validate(v) : null;
    if (err) bad(key, err);
    return v;
  }
  if (!interactive) return fallback;

  while (true) {
    const suffix = fallback ? ` [${fallback}]` : opts.optional ? ` ${C.dim("(optional)")}` : "";
    const raw = await prompt(`${C.b(question)}${suffix}:`);
    const value = raw === null || raw.trim() === "" ? fallback : raw.trim();
    if (!value && !opts.optional) {
      warn("required");
      continue;
    }
    // An optional question that came back blank is answered: there is nothing
    // for a validator to check, and running one would reject the very answer
    // the question offered — the preset path skips it for the same reason.
    const err = value && opts.validate ? opts.validate(value) : null;
    if (err) {
      warn(err);
      continue;
    }
    return value;
  }
}

async function yesNo(key: string, question: string, fallback: boolean): Promise<boolean> {
  if (key in preset) {
    const v = preset[key];
    if (typeof v === "boolean") return v;
    if (v === "true") return true;
    if (v === "false") return false;
    // Truthiness would make the string "false" enable rootless Docker, which
    // adds SYS_ADMIN and relaxes seccomp. Not a thing to infer.
    bad(key, `expected true or false, got ${JSON.stringify(v)}`);
  }
  if (!interactive) return fallback;
  while (true) {
    const raw = await prompt(`${C.b(question)} ${fallback ? "[Y/n]" : "[y/N]"}:`);
    if (raw === null || raw.trim() === "") return fallback;
    const v = raw.trim().toLowerCase();
    if (["y", "yes"].includes(v)) return true;
    if (["n", "no"].includes(v)) return false;
  }
}

// ---------------------------------------------------------------------------
// WireGuard keys
//
// WireGuard uses X25519, so a raw 32-byte key in standard base64 is exactly
// what a wg config wants. node:crypto makes them; generate.ts never touches
// crypto, so it stays a pure, synchronous function. The browser configurator
// does the same with Web Crypto.
// ---------------------------------------------------------------------------

/** A fresh keypair, both halves base64. */
function wgKeypair(): { priv: string; pub: string } {
  const { publicKey, privateKey } = generateKeyPairSync("x25519");
  // The raw 32 bytes are the tail of the DER encoding either way.
  const priv = privateKey.export({ type: "pkcs8", format: "der" }).subarray(-32);
  const pub = publicKey.export({ type: "spki", format: "der" }).subarray(-32);
  return { priv: priv.toString("base64"), pub: pub.toString("base64") };
}

/** The public key for a base64 private key, so a kept server key keeps its
 *  identity across a re-run. Null if the stored value is not a usable key. */
function wgPublicFor(privBase64: string): string | null {
  try {
    const der = Buffer.concat([
      Buffer.from("302e020100300506032b656e04220420", "hex"),
      Buffer.from(privBase64, "base64"),
    ]);
    const key = createPublicKey(createPrivateKey({ key: der, format: "der", type: "pkcs8" }));
    return key.export({ type: "spki", format: "der" }).subarray(-32).toString("base64");
  } catch {
    return null;
  }
}

// ---------------------------------------------------------------------------
// Questions
// ---------------------------------------------------------------------------

async function collect(prev: Partial<Answers>): Promise<Answers> {
  note(C.b("\nclankerpod setup"));
  note(
    C.dim("A hosted agent workstation: a desktop, a terminal, SSH, and an agent if you want one."),
  );
  if (Object.keys(prev).length) {
    note(C.dim(`Re-running — previous answers are the defaults, and secrets in .env are kept.`));
  }

  // The name tells deployments on one host apart: Compose keys its containers
  // and volumes on it, and outside Tailscale it is the shell prompt's hostname.
  const name = await ask("name", "Name of this environment", prev.name ?? DEFAULT_NAME, {
    validate: CHECKS.name,
  });

  // 1. Where it runs. This is the top-level branch: it decides the ports, the
  //    sidecars, the PUBLIC_URL and the sensible auth mode. Everything else
  //    follows from it.
  const boundary = await select<Boundary>(
    "boundary",
    "Where will this run?",
    [
      {
        value: "host",
        label: "This machine",
        hint: "The container owns the network. You choose how the web and SSH are exposed.",
      },
      {
        value: "tailscale",
        label: "A tailnet, via Tailscale",
        hint: "A Tailscale sidecar is the boundary; tailscale serve terminates TLS. SSH and mosh just work.",
      },
      {
        value: "wireguard",
        label: "A WireGuard tunnel, dialed into this host",
        hint: "A WireGuard sidecar, for a public-IP host that is not on a tailnet. Client configs are generated for you.",
      },
    ],
    prev.boundary ?? "host",
  );

  let publicUrl = "";
  let tls: Tls = "upstream";
  let publish: Publish = "loopback";
  let domain: string | undefined;
  let httpsPort: number | undefined;
  let acmeEmail: string | undefined;
  let tsHostname: string | undefined;
  let wireguard: Wireguard | undefined;

  // The gateway's own public domain: the host public-ingress cell, and the
  // optional WireGuard public domain, ask for exactly this and set tls=gateway.
  const askPublicDomain = async (optional: boolean) => {
    domain = await ask(
      "domain",
      optional
        ? "Public domain for https (optional) — blank keeps the tunnel the only way in"
        : "Domain name, or this host's public IPv4 address",
      prev.domain ?? (optional ? "" : "agent.example.com"),
      { optional, validate: CHECKS.domain },
    );
    if (!domain) return;
    tls = "gateway";
    // A non-standard HTTPS port is fine — Google allows ports in redirect URIs,
    // and one hostname across several ports shares the host-scoped session
    // cookie. 80 is published for ACME either way.
    httpsPort = Number(
      await ask("httpsPort", "HTTPS port to serve on", String(prev.httpsPort ?? 443), {
        validate: CHECKS.port,
      }),
    );
    acmeEmail = await ask(
      "acmeEmail",
      "Email for Let's Encrypt (expiry notices)",
      prev.acmeEmail ?? "",
      { optional: true, validate: CHECKS.acmeEmail },
    );
  };

  if (boundary === "host") {
    const ingress = await select<"loopback" | "public" | "expose">(
      "webIngress",
      "How is the web served?",
      [
        {
          value: "loopback",
          label: "Bound to localhost (127.0.0.1)",
          hint: "Reach it locally, or put your own TLS proxy in front.",
        },
        {
          value: "public",
          label: "A public domain, with TLS handled here",
          hint: "The gateway gets a Let's Encrypt certificate and serves HTTPS itself — no extra container.",
        },
        {
          value: "expose",
          label: "Behind a platform (Dokploy, Coolify)",
          hint: "The platform's proxy routes to the container; no ports are published.",
        },
      ],
      prev.boundary === "host" && prev.publish === "public"
        ? "public"
        : prev.boundary === "host" && prev.publish === "expose"
          ? "expose"
          : "loopback",
    );
    if (ingress === "public") {
      publish = "public";
      await askPublicDomain(false);
      publicUrl = publicUrlFor({ boundary, tls, domain, httpsPort, publicUrl });
    } else if (ingress === "expose") {
      publish = "expose";
      publicUrl = await ask(
        "publicUrl",
        "The URL the platform serves this at",
        prev.publicUrl ?? "https://agent.example.com",
        { validate: CHECKS.publicUrl },
      );
    } else {
      publish = "loopback";
      publicUrl = await ask(
        "publicUrl",
        "The URL of a proxy in front (optional) — blank for a local-only run",
        prev.publicUrl && prev.publicUrl !== "http://localhost:8080" ? prev.publicUrl : "",
        { optional: true, validate: CHECKS.publicUrl },
      );
      publicUrl = publicUrlFor({ boundary, tls, publicUrl });
    }
  }

  if (boundary === "tailscale") {
    // Google forbids raw IPs in redirect URIs, so the MagicDNS name is the only
    // address that works for the OAuth modes — and it is nicer anyway.
    tsHostname = await ask(
      "tsHostname",
      "Full MagicDNS name of this machine (e.g. work.tailXXXX.ts.net)",
      prev.tsHostname ?? `${name}.example.ts.net`,
      { validate: CHECKS.tsHostname },
    );
    publicUrl = publicUrlFor({ boundary, tls, tsHostname, publicUrl });
  }

  if (boundary === "wireguard") {
    const endpoint = await ask(
      "wgEndpoint",
      "What peers dial — this host's public address and the WireGuard port",
      prev.wireguard?.endpoint ?? "203.0.113.7:51820",
      { validate: CHECKS.wgEndpoint },
    );
    const listenPort = Number(endpoint.slice(endpoint.lastIndexOf(":") + 1));
    const address = await ask(
      "wgAddress",
      "The server's own address inside the tunnel",
      prev.wireguard?.address ?? "10.8.0.1/24",
      { validate: CHECKS.wgAddress },
    );

    // The server keypair: kept across a re-run so existing client configs stay
    // valid. Its private half is in .env; derive the public half from it. With
    // no usable stored key, mint a fresh pair and warn that clients reissue.
    const envText = readIfExists(`${outDir.replace(/\/$/, "")}/.env`) ?? "";
    let serverPriv = parseEnvFile(envText).WG_PRIVATE_KEY?.value ?? "";
    let serverPub = serverPriv ? (wgPublicFor(serverPriv) ?? "") : "";
    if (!serverPub) {
      if (serverPriv) warn("The stored WG_PRIVATE_KEY is not a usable key; generating a new one.");
      const kp = wgKeypair();
      serverPriv = kp.priv;
      serverPub = kp.pub;
    }

    // Peers by label. A known label keeps its key and address, so the config
    // already on that device still works; a new one gets a fresh keypair, the
    // next free address, and a client config written out this run.
    const prevPeers = prev.wireguard?.peers ?? [];
    const peersRaw = await ask(
      "wgPeers",
      "Peer devices, comma-separated (e.g. laptop, phone) — or leave blank to add later",
      prevPeers.map((p) => p.name).join(", "),
      {
        optional: true,
        validate: (v: string) => {
          const seen = new Set<string>();
          for (const t of v.split(/[\s,]+/).filter(Boolean)) {
            const why = CHECKS.wgPeerName(t);
            if (why) return `${t}: ${why}`;
            if (seen.has(t.toLowerCase())) return `${t}: listed twice`;
            seen.add(t.toLowerCase());
          }
          return null;
        },
      },
    );
    const names = peersRaw.split(/[\s,]+/).filter(Boolean);
    const serverHost = address.split("/")[0];
    const base = Number(serverHost.split(".")[3] || "1");
    const clientPrivateKeys: Record<string, string> = {};
    const peers = names.map((name, i) => {
      const was = prevPeers.find((p) => p.name === name);
      if (was) return was;
      const kp = wgKeypair();
      clientPrivateKeys[name] = kp.priv;
      const octets = serverHost.split(".");
      octets[3] = String(base + i + 1);
      return { name, publicKey: kp.pub, address: octets.join(".") };
    });

    wireguard = { endpoint, listenPort, address, serverPublicKey: serverPub, peers };
    wgKeyOptions = { serverPrivateKey: serverPriv, clientPrivateKeys };

    // Optional: a public domain alongside the tunnel. With one, the gateway
    // terminates TLS on a public 443 — so https:// works, with a real
    // certificate and the secure context Selkies and the clipboard need —
    // while ssh and mosh stay on the tunnel. Blank keeps the tunnel the only
    // way in, the gateway plain HTTP over it.
    await askPublicDomain(true);
    publicUrl = publicUrlFor({ boundary, tls, domain, httpsPort, wireguard, publicUrl });
  }

  // SSH is its own axis, independent of the web. Under a tunnel boundary it can
  // still be forwarded on a host port (published on the sidecar), reached only
  // over the tunnel, or turned off; mosh follows it.
  const ssh = await select<Ssh>(
    "ssh",
    "How is SSH (and mosh) reached?",
    [
      {
        value: "host-port",
        label: "On a host port",
        hint:
          boundary === "host"
            ? "Published on the host — public, or loopback when the web is."
            : "Published on the sidecar's host port, beside the tunnel.",
      },
      {
        value: "tunnel",
        label: boundary === "host" ? "Exposed only, for a platform to route" : "Over the tunnel",
        hint: "Nothing is published on the host.",
      },
      { value: "off", label: "Off", hint: "No SSH, and no mosh." },
    ],
    prev.ssh ?? (boundary === "host" ? "host-port" : "tunnel"),
  );
  let sshPort: number | undefined;
  if (ssh === "host-port") {
    sshPort = Number(
      await ask("sshPort", "Host port for SSH", String(prev.sshPort ?? 2222), {
        validate: CHECKS.port,
      }),
    );
  }

  // 2. Who gets in. The mode decides what is reasonable here, which is the
  //    single best reason for this script to exist.
  const publicEndpoint =
    (boundary === "host" && publish === "public") || (boundary === "wireguard" && !!domain);
  const authDefault: AuthMode = prev.authMode ?? (publicEndpoint ? "google" : "basic");

  const authMode = await select<AuthMode>(
    "authMode",
    "Who can get in?",
    [
      {
        value: "google",
        label: "Google sign-in",
        hint: "oauth2-proxy, restricted to an allow list.",
      },
      {
        value: "github",
        label: "GitHub sign-in",
        hint: "oauth2-proxy, restricted to accounts, orgs or teams.",
      },
      {
        value: "basic",
        label: "A username and password",
        hint: "Fine on localhost or behind a VPN.",
      },
      {
        value: "none",
        label: "No authentication",
        hint: "Only sane when something else is the boundary.",
      },
    ],
    authDefault,
  );

  // A public endpoint with no sign-in is strongly discouraged, not refused: a
  // deliberate choice (your own edge auth, a throwaway box) is still allowed.
  const caution = refusal({ boundary, tls, publish, authMode });
  if (caution) {
    note();
    warn(caution.message);
    caution.detail?.forEach((d) => warn(d));
  }
  if (
    authMode === "none" &&
    boundary === "host" &&
    (publish === "loopback" || publish === "expose")
  ) {
    warn("AUTH_MODE=none with a proxy in front: make sure the proxy is the one authenticating.");
  }

  let googleClientId: string | undefined;
  let githubClientId: string | undefined;
  let githubUsers: string | undefined;
  let githubOrg: string | undefined;
  let githubTeam: string | undefined;
  let allowedEmails: string | undefined;
  let allowedEmailDomains: string | undefined;
  let gatewayUser: string | undefined;

  if (authMode === "google") {
    // In the order Google's console asks for things.
    note();
    note(`  1. Open ${GOOGLE_CLIENT_CREATE_URL}`);
    note(`  2. Pick ${C.b("Web application")}, and add this under Authorized redirect URIs:`);
    note(`       ${publicUrl}/oauth2/callback`);
    note("  3. Create it, and paste what it shows:");
    googleClientId = await ask("googleClientId", "Client ID", prev.googleClientId ?? "", {
      validate: CHECKS.googleClientId,
    });
    // Asked only at the terminal: an answers file is kept as the record of a
    // deployment, and a secret does not belong in one.
    if (interactive) {
      const kept = !needsClientSecret("google", readIfExists(`${outDir}/.env`) ?? "");
      clientSecret =
        (await ask(
          "__googleClientSecret",
          `Client secret (${kept ? "blank keeps the one in .env" : "blank to put it in .env later"})`,
          "",
          { optional: true },
        )) || undefined;
    }
    allowedEmails = await ask(
      "allowedEmails",
      "Allowed emails (comma-separated)",
      prev.allowedEmails ?? "",
      { optional: true },
    );
    allowedEmailDomains = await ask(
      "allowedEmailDomains",
      "Allowed email domains (comma-separated)",
      prev.allowedEmailDomains ?? "",
      { optional: true },
    );
    const noList = allowListProblem({
      authMode,
      allowedEmails,
      allowedEmailDomains,
    });
    if (noList) fail(noList);
  }

  if (authMode === "github") {
    githubClientId = await ask(
      "githubClientId",
      "GitHub OAuth app client ID",
      prev.githubClientId ?? "",
    );
    note(C.dim(`  Register this callback URL with that app: ${publicUrl}/oauth2/callback`));
    githubUsers = await ask(
      "githubUsers",
      "Allowed GitHub usernames (comma-separated)",
      prev.githubUsers ?? "",
      { optional: true },
    );
    githubOrg = await ask("githubOrg", "Allowed GitHub organisation", prev.githubOrg ?? "", {
      optional: true,
    });
    githubTeam = await ask(
      "githubTeam",
      githubOrg
        ? "Allowed teams in that org (comma-separated slugs)"
        : "Allowed teams (comma-separated, each one org:team)",
      prev.githubTeam ?? "",
      {
        optional: true,
        // Blank stays valid — the question is optional, and this runs on
        // the empty answer too.
        validate: (v) => CHECKS.githubTeam(v, githubOrg),
      },
    );
    // The image counts an email rule as an allow list for GitHub too, so the
    // wizard has to be able to write one — otherwise an email-only deployment
    // the container would accept cannot be generated here at all.
    allowedEmails = await ask(
      "allowedEmails",
      "Allowed emails (comma-separated)",
      prev.allowedEmails ?? "",
      { optional: true },
    );
    allowedEmailDomains = await ask(
      "allowedEmailDomains",
      "Allowed email domains (comma-separated)",
      prev.allowedEmailDomains ?? "",
      { optional: true },
    );
    const noList = allowListProblem({
      authMode,
      githubUsers,
      githubOrg,
      githubTeam,
      allowedEmails,
      allowedEmailDomains,
    });
    if (noList) fail(noList);
  }

  if (authMode === "basic") {
    gatewayUser = await ask("gatewayUser", "Username", prev.gatewayUser ?? "dev");
  }

  // 3. What runs. One list, CLANKERPOD_COMPONENTS, asked about a piece at a
  //    time; each piece defaults to what was running before.
  const components = await chooseComponents(prev.components, boundary);
  const desktop = desktopOf(components);

  const knownSize = (v: string | undefined) => DESKTOP_SIZES.some((s) => s.value === v);
  const sizeCheck = (v: string) => (/^\d{3,5}x\d{3,5}$/.test(v) ? null : "write it like 1920x1080");
  // Without a desktop these are not asked, and the previous ones are kept for
  // when it comes back.
  let desktopSize = prev.desktopSize;
  let desktopScale = prev.desktopScale;
  if (desktop && "desktopSize" in preset) {
    // An --answers file names the size outright; there is no menu to pick from.
    desktopSize = await ask("desktopSize", "Screen size", DEFAULT_DESKTOP_SIZE, {
      validate: sizeCheck,
    });
  } else if (desktop) {
    const pick = await select<string>(
      "desktopSizePick",
      "How big should the desktop screen be?",
      [
        ...DESKTOP_SIZES.map((s) => ({ value: s.value as string, label: s.label })),
        { value: "custom", label: "Something else", hint: "you type width and height" },
      ],
      prev.desktopSize && !knownSize(prev.desktopSize)
        ? "custom"
        : (prev.desktopSize ?? DEFAULT_DESKTOP_SIZE),
    );
    desktopSize =
      pick === "custom"
        ? await ask(
            "desktopSizeCustom",
            "Width x height, like 2200x1300",
            prev.desktopSize ?? DEFAULT_DESKTOP_SIZE,
            {
              validate: sizeCheck,
            },
          )
        : pick;
  }
  desktopSize = desktopSize?.toLowerCase();
  if (desktop) {
    // A number in an answers file, a menu string at the prompt.
    if ("desktopScale" in preset) preset.desktopScale = String(preset.desktopScale);
    desktopScale = Number(
      await select<string>(
        "desktopScale",
        "How large should text and windows look? (raise it on a high-resolution screen)",
        [
          { value: "100", label: "100%", hint: "normal" },
          { value: "125", label: "125%" },
          { value: "150", label: "150%" },
          { value: "200", label: "200%", hint: "HiDPI, for a 4K screen" },
          { value: "300", label: "300%" },
        ],
        String(prev.desktopScale ?? 100),
      ),
    );
  }
  // VNC_LISTEN_ALL only affects the noVNC backend (x11vnc); Selkies ignores it.
  // Kept across a switch away from the desktop, like the size and scale above.
  let vncListenAll = prev.vncListenAll;
  if (desktop === "desktop") {
    vncListenAll = await yesNo(
      "vncListenAll",
      "Let VNC clients connect directly (bind 0.0.0.0)? For a direct client over Tailscale; a VNC_PASSWORD is generated to gate it",
      prev.vncListenAll ?? false,
    );
  }
  let primaryPort: number | undefined;
  let primaryCommand: string | undefined;
  const opencode = components.includes("opencode");
  // Not asked with opencode, so an answers file naming one would be dropped
  // without a word.
  if (opencode && preset.primaryCommand) {
    bad("primaryCommand", "OpenCode is at /, so there is no command to run there");
  }
  if (!opencode) {
    primaryPort = Number(
      await ask(
        "primaryPort",
        "Port inside the container that / should proxy to",
        String(prev.primaryPort ?? 3000),
        { validate: CHECKS.port },
      ),
    );
    primaryCommand =
      (await ask(
        "primaryCommand",
        "A command to run there ($PORT is the port; blank to start your own later)",
        prev.primaryCommand ?? "",
        { optional: true },
      )) || undefined;
  }

  // Limits are for a shared host. Blank means none, which is what a machine of
  // its own wants. On a re-run, Enter keeps the limit already there, as with
  // every other question, so "-" takes over what blank meant.
  const optionalNumber = async (
    key: string,
    question: string,
    prevValue: number | undefined,
    validate: (v: string) => string | null,
  ): Promise<number | undefined> => {
    const v = await ask(
      key,
      prevValue === undefined ? question : question.replace("blank", "-"),
      prevValue === undefined ? "" : String(prevValue),
      { optional: true, validate: (v) => (v === "-" ? null : validate(v)) },
    );
    return v && v !== "-" ? Number(v) : undefined;
  };
  const memoryGiB = await optionalNumber(
    "memoryGiB",
    "Memory limit in GiB (blank for none)",
    prev.memoryGiB,
    CHECKS.memoryGiB,
  );
  // Not asked without a memory limit, but read from an answers file anyway, so
  // validation can say it needs one rather than it vanishing.
  const swapGiB =
    memoryGiB === undefined && !("swapGiB" in preset)
      ? undefined
      : await optionalNumber(
          "swapGiB",
          "Swap on top of that in GiB (0 for none; blank lets Docker allow as much again)",
          prev.swapGiB,
          CHECKS.swapGiB,
        );
  const cpus = await optionalNumber(
    "cpus",
    "CPU limit, like 2 or 0.5 (blank for none)",
    prev.cpus,
    CHECKS.cpus,
  );
  // Too long to type at a prompt: kept from last time, or taken from an answers
  // file, and written with the configurator otherwise.
  const given = "startupScript" in preset ? preset.startupScript : prev.startupScript;
  if (given !== undefined && typeof given !== "string") {
    bad("startupScript", "the startup script is text");
  }
  const startupScript =
    startupScriptBody({ startupScript: given as string | undefined }) || undefined;
  if (startupScript) {
    const lines = startupScript.split("\n").length;
    note(`Keeping the startup script (${lines} line${lines === 1 ? "" : "s"}).`);
  }

  const sshKeys = await ask(
    "sshKeys",
    "SSH public key(s) for the dev user (separate several with ;)",
    prev.sshKeys ?? "",
    { optional: true },
  );
  if (!sshKeys) {
    warn("No SSH keys: you will only be able to get in through the browser.");
  }

  // 5. Where the code lives. A host path needs PUID/PGID to match, which is
  //    the classic thing to get wrong by hand.
  const wsKind = await select<"volume" | "path">(
    "workspaceKind",
    "Where should /workspace come from?",
    [
      {
        value: "volume",
        label: "A Docker volume",
        hint: "Managed by Docker; survives recreation.",
      },
      {
        value: "path",
        label: "A directory on this host",
        hint: "Edit the same files from outside the container.",
      },
    ],
    prev.workspace?.kind ?? "volume",
  );

  // Owner of a bind-mounted directory, which the container's user must match.
  // Relative paths in the compose file resolve against the compose file, which
  // lives in --out — not against wherever this was run from.
  const ownerOf = (path: string) => {
    let puid = 1000,
      pgid = 1000;
    try {
      const st = statSync(path.startsWith("/") ? path : `${outDir.replace(/\/$/, "")}/${path}`);
      if (typeof st.uid === "number") puid = st.uid;
      if (typeof st.gid === "number") pgid = st.gid;
      note(
        C.dim(`  Owned by ${puid}:${pgid} — the container will run as that, so files stay yours.`),
      );
    } catch {
      warn(
        `Cannot stat ${path} — defaulting PUID/PGID to 1000:1000, fix in compose.yaml if that is wrong.`,
      );
    }
    return { puid, pgid };
  };

  const askHostPath = async (key: string, label: string, previous: string) => {
    const path = await ask(key, label, previous, { validate: CHECKS.workspacePath });
    if (hostPathFor(path) === path) return path;
    note(
      C.dim(
        `  Reading "${path}" as "${hostPathFor(path)}" — compose treats a bare name as a volume.`,
      ),
    );
    return hostPathFor(path);
  };

  let workspace: Workspace = { kind: "volume" };
  if (wsKind === "path") {
    const path = await askHostPath(
      "workspacePath",
      "Host directory to mount at /workspace",
      prev.workspace?.path ?? "",
    );
    workspace = { kind: "path", path, ...ownerOf(path) };
  }

  // 6. The home directory holds logins, dotfiles and installed tools. A host
  //    directory makes them easy to back up and inspect.
  const homeKind = await select<"volume" | "path">(
    "homeKind",
    "Where should the home directory (/home/dev) come from?",
    [
      {
        value: "volume",
        label: "A Docker volume",
        hint: "Managed by Docker; survives recreation.",
      },
      {
        value: "path",
        label: "A directory on this host",
        hint: "Back up or inspect logins and dotfiles directly.",
      },
    ],
    prev.home?.kind ?? "volume",
  );

  let home: Workspace = { kind: "volume" };
  if (homeKind === "path") {
    const path = await askHostPath(
      "homePath",
      "Host directory to mount at /home/dev",
      prev.home?.path ?? "",
    );
    // One container user owns both, so /workspace's IDs win if it is a path too.
    home = { kind: "path", path, ...(workspace.kind === "path" ? {} : ownerOf(path)) };
  }

  const timezone = await ask(
    "timezone",
    "Time zone",
    prev.timezone ?? Intl.DateTimeFormat().resolvedOptions().timeZone ?? "UTC",
  );

  // Checked where the numbers are still attached to the questions that
  // produced them.
  const clash = portClashProblem({
    boundary,
    tls,
    publish,
    sshPort,
    ssh,
    httpsPort,
  });
  if (clash) fail(clash);

  return {
    version: VERSION,
    name,
    boundary,
    tls,
    publish,
    ssh,
    publicUrl,
    domain,
    httpsPort,
    acmeEmail,
    tsHostname,
    wireguard,
    authMode,
    googleClientId,
    githubClientId,
    githubUsers,
    githubOrg,
    githubTeam,
    allowedEmails,
    allowedEmailDomains,
    gatewayUser,
    components,
    desktopSize,
    desktopScale,
    vncListenAll,
    primaryPort,
    primaryCommand,
    memoryGiB,
    swapGiB,
    cpus,
    startupScript,
    sshKeys,
    sshPort,
    workspace,
    home,
    timezone,
  };
}

/**
 * CLANKERPOD_COMPONENTS, a question per component. An answers file gives the
 * list as `components`, or in version 1's terms (`preset`, `desktopBackend`,
 * `rootlessDocker`), which still mean what they did.
 */
async function chooseComponents(
  previous: Component[] | undefined,
  boundary: Boundary,
): Promise<Component[]> {
  let start = previous ?? [...DEFAULT_COMPONENTS];
  const old = ["preset", "desktopBackend", "rootlessDocker"].filter((k) => k in preset);
  if ("components" in preset && old.length) {
    bad(old[0], "give the components, or the older preset/desktopBackend/rootlessDocker, not both");
  }
  if ("components" in preset) {
    const given = preset.components;
    const list = Array.isArray(given)
      ? given
      : typeof given === "string"
        ? given
            .split(",")
            .map((c) => c.trim())
            .filter(Boolean)
        : null;
    if (!list) bad("components", 'expected a list, like ["desktop", "terminal"]');
    const unknown = list.filter((c) => !isComponent(c));
    if (unknown.length) {
      bad("components", `unknown ${unknown.join(", ")}; expected some of ${COMPONENTS.join(", ")}`);
    }
    // Both desktops is an answer to report, not to quietly resolve: validate
    // says so after the questions.
    return sortComponents(list);
  }
  // Version 1's keys, checked as strictly as they were then: "false" must not
  // be read as true and widen the sandbox.
  const legacy: { preset?: string; desktopBackend?: string; rootlessDocker?: boolean } = {};
  if ("preset" in preset) {
    legacy.preset = await select(
      "preset",
      "",
      [
        { value: "vanilla", label: "" },
        { value: "opencode", label: "" },
      ],
      "vanilla",
    );
  }
  if ("desktopBackend" in preset) {
    legacy.desktopBackend = await select(
      "desktopBackend",
      "",
      [
        { value: "novnc", label: "" },
        { value: "selkies", label: "" },
      ],
      "novnc",
    );
  }
  if ("rootlessDocker" in preset) {
    legacy.rootlessDocker = await yesNo("rootlessDocker", "", false);
  }
  if (Object.keys(legacy).length) {
    start = migrateAnswers({ components: start, ...legacy }).components ?? start;
  }
  if (!interactive) return start;

  const on = new Set<Component>(start);
  const desktop = await select<"none" | Component>(
    "__desktop",
    "A desktop in the browser?",
    [
      {
        value: "desktop",
        label: "Yes, with noVNC",
        hint: "works everywhere, several people can drive it at once",
      },
      {
        value: "desktop-selkies",
        label: "Yes, with Selkies (prototype)",
        hint: "audio and smoother video; needs https or localhost, one person drives",
      },
      { value: "none", label: "No desktop" },
    ],
    desktopOf(start) ?? "none",
  );
  on.delete("desktop");
  on.delete("desktop-selkies");
  if (desktop !== "none") on.add(desktop);

  const choose = async (c: Component, question: string) => {
    if (await yesNo(`__${c}`, question, on.has(c))) on.add(c);
    else on.delete(c);
  };
  await choose("terminal", "A terminal in the browser?");
  await choose("files", "A file manager in the browser?");
  await choose("opencode", "OpenCode at /?");
  await choose("docker", "Let the agent run its own containers (rootless Docker)?");
  if (on.has("docker")) {
    note(
      C.dim("  Adds five host flags that widen the sandbox. See AGENTS.md before shipping this."),
    );
    if (boundary !== "host") {
      const net = boundary === "tailscale" ? "Tailscale" : "WireGuard";
      warn(`Rootless Docker inside the ${net} network namespace is UNTESTED.`);
      warn("Inner published ports land in the tunnel namespace and need extra config.");
    }
  }
  await choose("smb", "Share the workspace over SMB, for the Files app or Finder?");
  if (on.has("smb")) {
    note(C.dim("  Sign in as dev; the password is on the /~env/ page."));
    if (boundary === "host") {
      note(C.dim("  Port 445 is not published: forward it yourself, on a network you trust."));
    }
  }
  return sortComponents([...on]);
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

function arg(name: string): string | undefined {
  const i = args.indexOf(`--${name}`);
  return i >= 0 ? args[i + 1] : undefined;
}

function readIfExists(path: string): string | null {
  try {
    return readFileSync(path, "utf8");
  } catch {
    return null;
  }
}

async function main() {
  outDir = arg("out") ?? ".";
  const force = args.includes("--force");
  const answersArg = arg("answers");

  if (answersArg) {
    preset = JSON.parse(readFileSync(answersArg, "utf8"));
    interactive = false;
  } else if (!process.stdin.isTTY) {
    // Falling back to defaults here would generate a deployment nobody chose,
    // and write it over whatever was there.
    note(C.r("No terminal to ask questions on."));
    note("  Run this interactively, or pass --answers <file.json> to say what");
    note("  you want. It will not guess.");
    process.exit(2);
  }

  const p = (f: string) => `${outDir.replace(/\/$/, "")}/${f}`;
  // The answers live in compose.yaml now; a deployment from before that still
  // has them in the file beside it.
  // Either may be from before components, and so may the .env beside them.
  const prev: Partial<Answers> = migrateAnswers(
    answersFromCompose(readIfExists(p("compose.yaml")) ?? "") ??
      JSON.parse(readIfExists(p(LEGACY_ANSWERS_FILE)) ?? "{}"),
    readIfExists(p(".env")) ?? "",
  );
  const answers = await collect(prev);
  // collect() has already asked about everything validate() checks, one
  // question at a time; this is the backstop, not the first line. Warnings (a
  // dangerous but deliberate choice) were cautioned about during collect() and
  // do not stop generation.
  for (const problem of validate(answers)) {
    if (problem.severity !== "warn") fail(problem);
  }
  const files = generate(answers, {
    existingEnv: readIfExists(p(".env")) ?? "",
    clientSecret,
    wireguard: answers.boundary === "wireguard" ? wgKeyOptions : undefined,
  });

  note();
  const clobber = Object.keys(files).filter((f) => readIfExists(p(f)) !== null);
  if (clobber.length && !force && !interactive) {
    note(C.r("These already exist, and this is not an interactive run:"));
    note(`  ${clobber.join(", ")}`);
    note("  Pass --force to overwrite them.");
    process.exit(1);
  }
  if (clobber.length && !force && interactive) {
    note(`${C.y("These already exist and will be overwritten:")} ${clobber.join(", ")}`);
    if (!(await yesNo("__overwrite", "Overwrite them?", true))) {
      note("Nothing written.");
      process.exit(1);
    }
  }

  try {
    mkdirSync(outDir, { recursive: true });
  } catch {
    /* already there */
  }
  // Write beside, then rename: an interruption partway through used to leave
  // .env from one generation next to a compose file from another, which is a
  // deployment that never existed.
  const staged: [string, string][] = [];
  try {
    for (const [name, body] of Object.entries(files)) {
      const final = p(name);
      // A client config lands in wireguard/, so its directory may not exist
      // yet; the staged temp file sits beside it with a dotted name.
      const dir = dirname(final);
      mkdirSync(dir, { recursive: true });
      const tmp = `${dir}/.${basename(final)}.tmp`;
      writeFileSync(tmp, body);
      // .env and every client config hold a private key: owner-only.
      if (name === ".env" || name.startsWith("wireguard/")) chmodSync(tmp, 0o600);
      staged.push([tmp, final]);
    }
  } catch (e) {
    for (const [tmp] of staged) {
      try {
        rmSync(tmp);
      } catch {
        /* nothing to clean up */
      }
    }
    throw e;
  }
  for (const [tmp, final] of staged) {
    renameSync(tmp, final);
    note(`${C.g("wrote")} ${final}`);
  }

  // All three are inlined in compose.yaml now, so a copy on disk is from an
  // older generation whatever the mode.
  const stale = ["Caddyfile", "ts-serve.json", LEGACY_ANSWERS_FILE].filter(
    (f) => !(f in files) && readIfExists(p(f)) !== null,
  );
  if (stale.length) {
    note();
    for (const f of stale) {
      warn(`${p(f)} is left over from a previous run and is no longer used.`);
    }
    warn("Left in place in case you edited it — delete it when you are sure.");
  }

  note();
  note(C.b("Next:"));
  // Numbered as they come: which steps there are depends on the answers.
  let n = 0;
  const step = (s: string) => note(`  ${++n}. ${s}`);
  const key = clientSecretKey(answers.authMode);
  // Only while .env still has the placeholder: a pasted or kept secret is done.
  if (key && needsClientSecret(answers.authMode, files[".env"])) {
    const which = answers.authMode === "google" ? "Google" : "GitHub";
    step(`Put your ${which} client secret in .env (${key}).`);
  }
  // Google's was one of the questions; GitHub's is still to do.
  if (answers.authMode === "github") {
    step(`Register this redirect URI: ${answers.publicUrl}/oauth2/callback`);
  }
  // An address needs no record; it is already where it points.
  if (gatewayTls(answers) && answers.domain && !isIPv4(answers.domain)) {
    step(`Point an A record for ${answers.domain} at this host, before first start.`);
  }
  if (answers.boundary === "host" && answers.publish === "expose") {
    step(`Have the platform route ${answers.publicUrl} to port 8080 of the clankerpod service.`);
  }
  if (answers.boundary === "tailscale") {
    step("Put a tagged, reusable auth key in .env (TS_AUTHKEY).");
  }
  if (answers.boundary === "wireguard") {
    step(`Open UDP port ${answers.wireguard?.listenPort} to this host.`);
    if (answers.domain) {
      step("Open TCP 80 and 443 too, for the public domain and its certificate.");
    }
    const confs = Object.keys(files).filter((f) => f.startsWith("wireguard/"));
    if (confs.length) {
      step(`Install each client config on its device: ${confs.join(", ")}`);
    } else {
      step("Re-run to add peer devices; a client config is written for each new one.");
    }
  }
  // SSH forwarded on a host port under a tunnel is published on the sidecar, so
  // the host needs that TCP port open too.
  if (answers.ssh === "host-port" && answers.boundary !== "host") {
    step(`Open TCP port ${answers.sshPort ?? 2222} to this host, for SSH beside the tunnel.`);
  }
  note(`  ${"docker compose up -d"}`);
  note(`  ${"docker compose exec clankerpod clankerpod urls"}`);
  note();
  note(`Reachable at ${C.b(answers.publicUrl)}`);
  if (answers.sshPort) {
    note(`SSH on host port ${C.b(String(answers.sshPort))} — change it here if that is taken.`);
  }
  note(`The environment's own pages live under ${C.b(answers.publicUrl + "/~env/")}`);
}

await main();
finished = true;
rl?.close();
