import "./main.css";
import { typingDelivered } from "./typing";
import { Elm } from "./Main.elm";
import { createBarcodeScanner } from "./barcodeScanner";
import { startCore } from "./core";
import { shrinkPhotos } from "./photoShrinker";

// Elm owns the route-change scroll policy: it resets the document when exactly
// one pane is visible, and leaves two-pane desktop layouts alone. Browser
// restoration would otherwise fight that policy on back/forward.
if ("scrollRestoration" in window.history) {
    window.history.scrollRestoration = "manual";
}

const preferenceDefaults = {
    themeMode: "system",
    language: "en_US",
};

const documentLanguages = {
    en_US: "en-US",
    hi_IN: "hi-IN",
};

// Preferences are best-effort. Storage can be disabled by privacy settings,
// throw SecurityError for an opaque origin, or reject writes when full, and
// none of that may block app startup or a preference change.
function readPreference(key) {
    try {
        return localStorage.getItem(key) || preferenceDefaults[key];
    } catch (_) {
        return preferenceDefaults[key];
    }
}

function writePreference(key, value) {
    try {
        localStorage.setItem(key, value);
    } catch (_) {
        // The in-memory preference still applies for this page session.
    }
}

function applyDocumentLanguage(language) {
    document.documentElement.lang =
        documentLanguages[language] || documentLanguages[preferenceDefaults.language];
}

// "system" follows the OS; explicit light/dark values keep overriding it. The
// colors mirror Ui.Theme's paper backgrounds so the browser-owned page chrome
// and theme-color meta do not flash a different shade before Elm renders.
const browserThemeColors = {
    light: "#f4f2ed",
    dark: "#121614",
};
const darkModeQuery =
    typeof window.matchMedia === "function"
        ? window.matchMedia("(prefers-color-scheme: dark)")
        : null;
let currentThemePreference = readPreference("themeMode");

function systemPrefersDark() {
    return darkModeQuery ? darkModeQuery.matches : false;
}

function browserThemeMode(preference) {
    if (preference === "light" || preference === "dark") {
        return preference;
    }
    return systemPrefersDark() ? "dark" : "light";
}

function applyBrowserTheme(preference) {
    const mode = browserThemeMode(preference);
    const color = browserThemeColors[mode];
    document.documentElement.dataset.theme = mode;
    document.documentElement.style.colorScheme = mode;
    document.documentElement.style.backgroundColor = color;
    if (document.body) {
        document.body.style.backgroundColor = color;
    }
    const themeColor = document.querySelector('meta[name="theme-color"]');
    if (themeColor) {
        themeColor.setAttribute("content", color);
    }
}

let currentLanguage = readPreference("language");
applyDocumentLanguage(currentLanguage);
applyBrowserTheme(currentThemePreference);

const app = Elm.Main.init({
    node: document.getElementById("root"),
    flags: {
        windowWidth: window.innerWidth,
        windowHeight: window.innerHeight,
        themeMode: currentThemePreference,
        systemPrefersDark: systemPrefersDark(),
        language: currentLanguage,
    },
});

function handleSystemThemeChange() {
    applyBrowserTheme(currentThemePreference);
    app.ports.systemThemeChanged.send(systemPrefersDark());
}

if (darkModeQuery) {
    if (typeof darkModeQuery.addEventListener === "function") {
        darkModeQuery.addEventListener("change", handleSystemThemeChange);
    } else if (typeof darkModeQuery.addListener === "function") {
        // Older Safari versions only expose the deprecated listener API.
        darkModeQuery.addListener(handleSystemThemeChange);
    }
}

const coreLanguages = {
    en_US: "English",
    hi_IN: "Hindi",
};

const deviceTimeZone = () => Intl.DateTimeFormat().resolvedOptions().timeZone;
const deviceDate = () => new Date().toLocaleDateString("en-CA");

function browserCountry() {
    try {
        return new Intl.Locale(navigator.language).region ?? null;
    } catch {
        return null;
    }
}

function readClock() {
    return {
        today: deviceDate(),
        local_time: new Date().toLocaleTimeString("en-GB", {
            hour: "2-digit",
            minute: "2-digit",
        }),
        timezone: deviceTimeZone(),
        country: browserCountry(),
    };
}

// `crypto.randomUUID` only exists on https and localhost, and the app is also
// opened over plain http on a home network.
function randomUuid() {
    const bytes = crypto.getRandomValues(new Uint8Array(16));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
    return hex.replace(/^(.{8})(.{4})(.{4})(.{4})/, "$1-$2-$3-$4-");
}

const currentPath = () => location.pathname + location.search;

// Until the core has loaded, what the user does waits here.
const waiting = [];
let send = (event) => waiting.push(event);

let currentPane = null;

// Only the page on top uses the camera.
function sendScannerEvent(event) {
    if (currentPane?.page.Search) {
        send({ Page: { pane: currentPane.id, event: { Search: { Scanner: event } } } });
    } else if (currentPane?.page.Chat) {
        const attachments = { Attachments: { Scanner: event } };
        send({ Page: { pane: currentPane.id, event: { Chat: attachments } } });
    }
}

const scannerEvents = {
    started: () => "Started",
    stopped: () => "Stopped",
    detected: ({ barcode }) => ({ Detected: barcode }),
    failed: ({ message }) => ({ Failed: message }),
};

const barcodeScanner = createBarcodeScanner({
    videoElementId: "calco-barcode-scanner-video",
    onEvent: (event) => sendScannerEvent(scannerEvents[event.event](event)),
});

async function copyText(text) {
    try {
        // Missing on plain http; the text remains selectable.
        await navigator.clipboard.writeText(text);
        return "Done";
    } catch {
        return "Failed";
    }
}

const chatTimeoutMs = 180000;
const photoFiles = new Map();
let chatRequest = null;

async function sendChat({ url, request, photos }) {
    chatRequest?.abort();
    const controller = new AbortController();
    chatRequest = controller;
    let timedOut = false;
    const timer = setTimeout(() => {
        timedOut = true;
        controller.abort();
    }, chatTimeoutMs);
    const body = new FormData();
    body.append("request", new Blob([request], { type: "application/json" }));
    photos.forEach((id, index) => {
        body.append("photos", photoFiles.get(id), `photo-${index + 1}.jpg`);
    });
    try {
        const response = await fetch(url, { method: "POST", body, signal: controller.signal });
        const retryAfter = Number.parseInt(response.headers.get("Retry-After"), 10);
        return {
            Http: {
                status: response.status,
                retry_after: Number.isNaN(retryAfter) ? null : retryAfter,
                body: Array.from(new Uint8Array(await response.arrayBuffer())),
            },
        };
    } catch {
        return timedOut ? "TimedOut" : "Failed";
    } finally {
        clearTimeout(timer);
    }
}

let chosenPhotos = [];

app.ports.photosChosen.subscribe(({ files, event }) => {
    // The picker's list empties itself.
    chosenPhotos = Array.from(files);
    send(event);
});

async function preparePhotos(limit) {
    const { photos, unreadable } = await shrinkPhotos(chosenPhotos.slice(0, limit));
    photos.forEach(({ file, url }) => photoFiles.set(url, file));
    return { Photos: { ids: photos.map(({ url }) => url), unreadable } };
}

function forgetPhotos(ids) {
    ids.forEach((id) => {
        photoFiles.delete(id);
        URL.revokeObjectURL(id);
    });
}

const spaceAboveTarget = 16;

function scrollTo(id) {
    // Elm draws the target in the next frame, after anything already waiting for it.
    requestAnimationFrame(() =>
        requestAnimationFrame(() => {
            const target = document.getElementById(id);
            if (target) {
                const top =
                    id === "chat-end"
                        ? document.documentElement.scrollHeight
                        : target.getBoundingClientRect().top + window.scrollY - spaceAboveTarget;
                window.scrollTo(0, top);
            }
        }),
    );
}

function shell(operation, answer) {
    const [[name, value]] =
        typeof operation === "string" ? [[operation]] : Object.entries(operation);
    switch (name) {
        case "Navigate":
            if (value.replace) {
                history.replaceState(null, "", value.path);
            } else {
                history.pushState(null, "", value.path);
            }
            break;
        case "CopyText":
            copyText(value).then(answer);
            break;
        case "StartScanner":
            barcodeScanner.start().catch(() => sendScannerEvent({ Failed: null }));
            break;
        case "StopScanner":
            barcodeScanner.stop();
            break;
        case "PreparePhotos":
            preparePhotos(value.limit).then(answer);
            break;
        case "ForgetPhotos":
            forgetPhotos(value);
            break;
        case "SendChat":
            sendChat(value).then(answer);
            break;
        case "CancelChat":
            chatRequest?.abort();
            break;
        case "ReadClock":
            answer({ Clock: { clock: readClock(), fresh_id: randomUuid() } });
            break;
        case "ScrollTo":
            scrollTo(value);
            break;
        case "SetLanguage":
            // Elm, which asked for it, has already saved it.
            break;
        default:
            throw new Error(`The web shell can't do this: ${name}`);
    }
}

function showView(view) {
    currentPane = view.panes.at(-1) ?? null;
    app.ports.coreView.send(view);
}

let clockDate = deviceDate();

startCore({ onView: showView, shell })
    .then((sendToCore) => {
        clockDate = deviceDate();
        sendToCore({
            Start: {
                api_base: location.origin,
                language: coreLanguages[currentLanguage] ?? "English",
                clock: readClock(),
                path: currentPath(),
                native: false,
                widget: false,
            },
        });
        send = sendToCore;
        waiting.forEach(send);
    })
    .catch((error) => console.error("CalCo could not start", error));

app.ports.coreEvent.subscribe((event) => {
    send(event);
    typingDelivered();
});

app.ports.openPath.subscribe((path) => {
    history.pushState(null, "", path);
    send({ Navigated: path });
});

app.ports.reportError.subscribe((message) => {
    console.error(message);
});

// A tab can outlive the day it booted on, and nothing else tells the core the
// date moved.
function sendClockIfDayChanged() {
    if (deviceDate() !== clockDate) {
        clockDate = deviceDate();
        send({ ClockChanged: readClock() });
    }
}

setInterval(sendClockIfDayChanged, 60000);

document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible") {
        sendClockIfDayChanged();
    } else {
        barcodeScanner.stop();
    }
});

app.ports.persistThemeMode.subscribe((mode) => {
    currentThemePreference = mode;
    writePreference("themeMode", mode);
    applyBrowserTheme(mode);
});

app.ports.persistLanguage.subscribe((language) => {
    currentLanguage = language;
    applyDocumentLanguage(language);
    writePreference("language", language);
});

app.ports.reloadPage.subscribe(() => {
    location.reload();
});

window.addEventListener("pagehide", () => {
    barcodeScanner.stop();
    forgetPhotos([...photoFiles.keys()]);
});
