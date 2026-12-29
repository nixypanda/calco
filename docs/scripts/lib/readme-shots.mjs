// Demo servers, web capture and iOS capture for the README screenshots. Every
// run uses its own database, ports and simulator, so nothing you work with changes.

import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { promises as fs } from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";

import {
  capture,
  connectToPage,
  delay,
  evaluate,
  injectStaticStyles,
  launchChrome,
  navigate,
  trackApiRequests,
} from "./cdp.mjs";

export const THEMES = ["light", "dark"];
export const TIME_ZONE = Intl.DateTimeFormat().resolvedOptions().timeZone;
const PHONE = { width: 375, height: 812, scale: 2 };
const DESKTOP = { width: 1600, height: 1000, scale: 1 };
const DEVICE_TYPE = "iPhone 13 mini";

// Ctrl-C skips `finally`, and would leave the servers and the simulator behind.
const interruptCleanups = new Set();
for (const signal of ["SIGINT", "SIGTERM"]) {
  process.once(signal, () => {
    for (const cleanup of interruptCleanups) cleanup();
    process.exit(130);
  });
}

/** The local calendar date `daysAgo` days back, as YYYY-MM-DD. */
export function localDate(daysAgo = 0) {
  const now = new Date();
  return new Intl.DateTimeFormat("en-CA").format(
    new Date(now.getFullYear(), now.getMonth(), now.getDate() - daysAgo, 12),
  );
}

export function parsePlatforms(args) {
  const unknown = args.filter((arg) => arg !== "--web" && arg !== "--ios");
  if (unknown.length) throw new Error(`Unknown option ${unknown[0]}; use --web or --ios.`);
  const all = args.length === 0;
  return { web: all || args.includes("--web"), ios: all || args.includes("--ios") };
}

/** Runs `body` with a scratch directory and a `start` for servers; both are gone afterwards. */
export async function withDemo(body) {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "readme-shots-"));
  const children = [];
  const killServers = () => {
    for (const child of children) {
      if (child.exitCode === null) process.kill(-child.pid, "SIGTERM");
    }
  };
  interruptCleanups.add(killServers);
  const start = async (command, args, { cwd, env, url, timeout = 600_000 }) => {
    // Its own process group: cargo and npm leave their child running otherwise.
    const child = spawn(command, args, {
      cwd,
      env: { ...process.env, ...env },
      detached: true,
      stdio: ["ignore", "ignore", "inherit"],
    });
    children.push(child);
    const deadline = Date.now() + timeout;
    while (Date.now() < deadline) {
      if (child.exitCode !== null) throw new Error(`${command} exited with ${child.exitCode}.`);
      const ready = await fetch(url).then((response) => response.ok, () => false);
      if (ready) return;
      await delay(250);
    }
    throw new Error(`${command} did not answer at ${url}.`);
  };
  const stop = async () => {
    const exits = children
      .filter((child) => child.exitCode === null)
      .map((child) => once(child, "exit"));
    killServers();
    await Promise.race([Promise.all(exits), delay(5_000)]);
    interruptCleanups.delete(killServers);
    await fs.rm(directory, { recursive: true, force: true });
  };
  try {
    return await body({ directory, start });
  } finally {
    await stop();
  }
}

export async function freePort() {
  const server = net.createServer().listen(0, "127.0.0.1");
  await once(server, "listening");
  const { port } = server.address();
  server.close();
  await once(server, "close");
  return port;
}

/** A JSON client that keeps the session cookie from signing in. */
export class DemoApi {
  constructor(baseUrl) {
    this.baseUrl = baseUrl;
    this.cookie = "";
  }

  async send(method, route, body) {
    const response = await fetch(`${this.baseUrl}${route}`, {
      method,
      headers: { "Content-Type": "application/json", Cookie: this.cookie },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    const text = await response.text();
    if (!response.ok) throw new Error(`${method} ${route}: ${response.status} ${text}`);
    const setCookie = response.headers.get("set-cookie");
    if (setCookie) this.cookie = setCookie.split(";")[0];
    return text ? JSON.parse(text) : null;
  }

  get sessionToken() {
    return this.cookie.slice(this.cookie.indexOf("=") + 1);
  }
}

/**
 * Captures each shot in both themes. A shot is { name, path, waitFor, desktop?,
 * prepare?(page), cleanup?() }.
 */
export async function captureWeb({ baseUrl, cookie, shots, output }) {
  const profile = await fs.mkdtemp(path.join(os.tmpdir(), "readme-chrome-"));
  const chrome = await launchChrome(profile);
  let client;
  try {
    client = await connectToPage(chrome.port);
    await client.send("Page.enable");
    await client.send("Runtime.enable");
    await client.send("Network.enable");
    await client.send("Emulation.setEmulatedMedia", {
      features: [{ name: "prefers-reduced-motion", value: "reduce" }],
    });
    const separator = cookie.indexOf("=");
    await client.send("Network.setCookie", {
      name: cookie.slice(0, separator),
      value: cookie.slice(separator + 1),
      url: baseUrl,
    });
    const network = trackApiRequests(client);
    await navigate(client, baseUrl, network);
    for (const theme of THEMES) {
      await evaluate(client, `localStorage.setItem("themeMode", ${JSON.stringify(theme)})`);
      for (const shot of shots) {
        const { width, height, scale } = shot.desktop ? DESKTOP : PHONE;
        await client.send("Emulation.setDeviceMetricsOverride", {
          width,
          height,
          deviceScaleFactor: scale,
          mobile: false,
        });
        await navigate(client, `${baseUrl}${shot.path}`, network);
        await waitForContent(client, shot.waitFor);
        await network.waitForIdle();
        await shot.prepare?.(client);
        await network.waitForIdle();
        await removeDevOverlays(client);
        await injectStaticStyles(client);
        await waitForImages(client);
        await delay(400);
        await save(path.join(output, theme, `${shot.name}.png`), await capture(client));
        await shot.cleanup?.();
      }
    }
  } finally {
    client?.close();
    const exited = once(chrome.child, "exit");
    chrome.child.kill("SIGTERM");
    await Promise.race([exited, delay(5_000)]);
    await fs.rm(profile, { recursive: true, force: true, maxRetries: 5 });
  }
}

/** Waits for text that the page shows, holds in a field, or gives as a button's name. */
export async function waitForContent(client, text, timeout = 20_000) {
  const content = `[
    document.body.innerText,
    ...[...document.querySelectorAll("input, textarea")].map((field) => field.value),
    ...[...document.querySelectorAll("[aria-label]")].map((e) => e.getAttribute("aria-label")),
  ].join("\\n")`;
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if ((await evaluate(client, content)).includes(text)) return;
    await delay(100);
  }
  throw new Error(`Never saw "${text}" on the page:\n${await evaluate(client, content)}`);
}

export async function clickNamed(client, name) {
  const clicked = await evaluate(
    client,
    `(() => {
      const button = [...document.querySelectorAll("button, [role=button]")].find((element) =>
        [element.getAttribute("aria-label"), element.textContent.trim()]
          .includes(${JSON.stringify(name)}));
      button?.click();
      return Boolean(button);
    })()`,
  );
  if (!clicked) throw new Error(`Could not find the "${name}" button.`);
}

/** Runs the README UI test once per theme and saves the screenshots it attaches. */
export async function captureIos({ iosDirectory, app, test, environment, afterTheme, output }) {
  const derivedData = path.join(iosDirectory, "build/readme-shots");
  const products = path.join(derivedData, "Build/Products");
  for (const file of await fs.readdir(products).catch(() => [])) {
    if (file.endsWith(".xctestrun")) await fs.rm(path.join(products, file));
  }
  const log = path.join(derivedData, "build.log");
  await fs.mkdir(derivedData, { recursive: true });
  console.log(`Building the ${app} UI tests (log: ${log})`);
  await xcodebuild(log, [
    "build-for-testing",
    "-project", path.join(iosDirectory, `${app}.xcodeproj`),
    "-scheme", `${app}-E2E`,
    "-configuration", "Test",
    "-destination", "generic/platform=iOS Simulator",
    "-derivedDataPath", derivedData,
    "-skipMacroValidation",
  ]);
  const testRun = (await fs.readdir(products)).find((file) => file.endsWith(".xctestrun"));

  await withSimulator(`${app} README ${DEVICE_TYPE}`, async (udid) => {
    for (const theme of THEMES) {
      simctl("ui", udid, "appearance", theme);
      const results = path.join(derivedData, `results-${theme}`);
      await fs.rm(results, { recursive: true, force: true });
      await fs.mkdir(results);
      const bundle = path.join(results, "tour.xcresult");
      await xcodebuild(
        path.join(results, "test.log"),
        [
          "test-without-building",
          "-xctestrun", path.join(products, testRun),
          "-destination", `platform=iOS Simulator,id=${udid}`,
          "-derivedDataPath", path.join(results, "derived"),
          "-resultBundlePath", bundle,
          "-parallel-testing-enabled", "NO",
          `-only-testing:${test}`,
        ],
        Object.fromEntries(
          Object.entries(environment).map(([key, value]) => [`TEST_RUNNER_${key}`, value]),
        ),
      );
      await exportAttachments(bundle, path.join(results, "attachments"), path.join(output, theme));
      await afterTheme?.();
    }
  });
}

async function withSimulator(name, body) {
  const runtimes = JSON.parse(simctl("list", "runtimes", "available", "-j")).runtimes;
  const version = (runtime) => runtime.version.split(".").map(Number);
  const runtime = runtimes
    .filter((entry) => entry.supportedDeviceTypes.some((type) => type.name === DEVICE_TYPE))
    .sort((a, b) => version(b)[0] - version(a)[0] || version(b)[1] - version(a)[1])[0];
  if (!runtime) throw new Error(`No installed iOS runtime supports ${DEVICE_TYPE}.`);
  const udid = simctl("create", name, DEVICE_TYPE, runtime.identifier);
  const remove = () => {
    try {
      simctl("shutdown", udid);
    } catch {
      // It never booted.
    }
    simctl("delete", udid);
  };
  interruptCleanups.add(remove);
  try {
    simctl("bootstatus", udid, "-b");
    simctl(
      "status_bar", udid, "override", "--time", "9:41", "--batteryState", "discharging",
      "--batteryLevel", "100", "--wifiBars", "3", "--cellularBars", "4",
    );
    // Keeps Ringo from blinking in a screenshot.
    simctl(
      "spawn", udid, "defaults", "write", "com.apple.Accessibility",
      "ReduceMotionEnabled", "-bool", "true",
    );
    await body(udid);
  } finally {
    interruptCleanups.delete(remove);
    remove();
  }
}

async function exportAttachments(bundle, directory, output) {
  execFileSync(
    "/usr/bin/xcrun",
    ["xcresulttool", "export", "attachments", "--path", bundle, "--output-path", directory],
    { env: appleEnvironment(), stdio: ["ignore", "ignore", "inherit"] },
  );
  const manifest = JSON.parse(await fs.readFile(path.join(directory, "manifest.json"), "utf8"));
  const attachments = manifest
    .flatMap((entry) => entry.attachments)
    .filter((entry) => entry.suggestedHumanReadableName.startsWith("ios-"));
  if (!attachments.length) throw new Error(`${bundle} has no README screenshots.`);
  for (const attachment of attachments) {
    // Xcode appends _<n>_<uuid>.png to the name the test chose.
    const name = attachment.suggestedHumanReadableName.split("_")[0];
    const source = path.join(directory, attachment.exportedFileName);
    const width = String(PHONE.width * PHONE.scale);
    execFileSync("/usr/bin/sips", ["--resampleWidth", width, source], { stdio: "ignore" });
    await save(path.join(output, `${name}.png`), await fs.readFile(source));
  }
}

async function xcodebuild(log, args, environment = {}) {
  const file = await fs.open(log, "w");
  try {
    const child = spawn("/usr/bin/xcodebuild", args, {
      env: { ...appleEnvironment(), ...environment },
      stdio: ["ignore", file.fd, file.fd],
    });
    const [code] = await once(child, "exit");
    if (code !== 0) throw new Error(`xcodebuild ${args[0]} failed; see ${log}`);
  } finally {
    await file.close();
  }
}

function simctl(...args) {
  return execFileSync("/usr/bin/xcrun", ["simctl", ...args], {
    env: appleEnvironment(),
    encoding: "utf8",
    stdio: ["ignore", "pipe", "inherit"],
  }).trim();
}

/** The Nix shell sets SDK and linker variables that break Xcode. */
function appleEnvironment() {
  return {
    PATH: "/usr/bin:/bin:/usr/sbin:/sbin",
    HOME: os.homedir(),
    TMPDIR: os.tmpdir(),
    DEVELOPER_DIR: "/Applications/Xcode.app/Contents/Developer",
  };
}

async function removeDevOverlays(client) {
  await evaluate(
    client,
    `document.querySelectorAll('vite-error-overlay, body > div[style*="bottom: 2em"]')
      .forEach((element) => element.remove())`,
  );
}

async function waitForImages(client) {
  await evaluate(
    client,
    `Promise.race([
      Promise.all([...document.images].map((image) => image.decode().catch(() => {}))),
      new Promise((resolve) => setTimeout(resolve, 5000)),
    ]).then(() => true)`,
    true,
  );
}

async function save(file, image) {
  await fs.mkdir(path.dirname(file), { recursive: true });
  await fs.writeFile(file, image);
  console.log(`${path.relative(process.cwd(), file)} (${Math.round(image.length / 1024)} KiB)`);
}
