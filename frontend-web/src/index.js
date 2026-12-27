import "./main.css";
import { Elm } from "./Main.elm";
import { createBarcodeScanner } from "./barcodeScanner";
import { shrinkPhotos } from "./photoShrinker";

// Elm owns the route-change scroll policy: it resets the document when the new
// route's rendered workspace has exactly one visible pane (including Phone and
// Tablet contextual routes with two model panes), and leaves two-pane desktop
// layouts alone. Browser restoration would otherwise fight that policy on
// back/forward.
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

const storedLanguage = readPreference("language");
applyDocumentLanguage(storedLanguage);
applyBrowserTheme(currentThemePreference);

const app = Elm.Main.init({
    node: document.getElementById("root"),
    flags: {
        windowWidth: window.innerWidth,
        windowHeight: window.innerHeight,
        themeMode: currentThemePreference,
        systemPrefersDark: systemPrefersDark(),
        language: storedLanguage,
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

// Browser integration ports: Elm owns app state and asks JavaScript for the
// few browser effects it cannot perform directly.
let lastSentDate = null;

// The layout harness needs a deterministic date-gate window. In development a
// `?holdLocalCtx=1` URL suppresses every automatic send until the harness calls
// the exposed release function. `import.meta.env.DEV` is false in production
// builds, so the flag is ignored and the immediate send is unchanged.
const holdLocalCtx =
    import.meta.env.DEV && new URLSearchParams(location.search).has("holdLocalCtx");
let localCtxHeld = holdLocalCtx;

function sendLocalCtx() {
    const date = new Date().toLocaleDateString("en-CA");
    const timezone = Intl.DateTimeFormat().resolvedOptions().timeZone;
    lastSentDate = date;
    app.ports.localCtxReceived.send({ date, timezone });
}

function sendLocalCtxIfAllowed() {
    if (!localCtxHeld) {
        sendLocalCtx();
    }
}

app.ports.requestLocalCtx.subscribe(sendLocalCtxIfAllowed);

// `crypto.randomUUID` only exists on https and localhost, and the app is also
// opened over plain http on a home network.
function randomUuid() {
    const bytes = crypto.getRandomValues(new Uint8Array(16));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
    return hex.replace(/^(.{8})(.{4})(.{4})(.{4})/, "$1-$2-$3-$4-");
}

function browserCountry() {
    try {
        return new Intl.Locale(navigator.language).region ?? null;
    } catch {
        return null;
    }
}

app.ports.requestChatCtx.subscribe(() => {
    const now = new Date();
    app.ports.chatCtxReceived.send({
        today: now.toLocaleDateString("en-CA"),
        timezone: Intl.DateTimeFormat().resolvedOptions().timeZone,
        localTime: now.toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" }),
        country: browserCountry(),
        freshId: randomUuid(),
    });
});

function releaseLocalCtx() {
    if (!localCtxHeld) return;
    localCtxHeld = false;
    if (window.__calcoSendLocalCtx) {
        delete window.__calcoSendLocalCtx;
    }
    sendLocalCtx();
}

if (holdLocalCtx) {
    window.__calcoSendLocalCtx = releaseLocalCtx;
} else {
    // Elm blocks its first render until it knows the date, and a command sent
    // from `init` would have been dispatched before the line above subscribed.
    sendLocalCtx();
}

// A tab can outlive the day it booted on, and nothing else tells Elm the date
// moved. Only push on an actual rollover: an unsolicited context is a no-op for
// the save paths, but there is no reason to wake every pane once a minute.
function sendLocalCtxIfDayChanged() {
    if (!localCtxHeld && new Date().toLocaleDateString("en-CA") !== lastSentDate) {
        sendLocalCtx();
    }
}

setInterval(sendLocalCtxIfDayChanged, 60000);

document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible") {
        sendLocalCtxIfDayChanged();
    }
});

app.ports.persistThemeMode.subscribe((mode) => {
    currentThemePreference = mode;
    writePreference("themeMode", mode);
    applyBrowserTheme(mode);
});

app.ports.persistLanguage.subscribe((language) => {
    applyDocumentLanguage(language);
    writePreference("language", language);
});

app.ports.reloadPage.subscribe(() => {
    location.reload();
});

app.ports.revokePhotoPreviewUrls.subscribe((urls) => {
    urls.forEach((url) => URL.revokeObjectURL(url));
});

app.ports.shrinkPhotos.subscribe(async ({ ticket, files }) => {
    // Copied before the first await, because the picker's list empties itself.
    const { photos, unreadable } = await shrinkPhotos(Array.from(files));
    app.ports.photosShrunk.send({ ticket, photos, unreadable });
});

app.ports.copyText.subscribe(async (request) => {
    const result = {
        generation: request.generation,
        requestId: request.requestId,
        succeeded: false,
    };
    try {
        if (!navigator.clipboard || typeof navigator.clipboard.writeText !== "function") {
            throw new Error("Clipboard API unavailable");
        }
        await navigator.clipboard.writeText(request.text);
        result.succeeded = true;
    } catch (_) {
        // Clipboard access can be blocked; the token remains selectable.
    }
    app.ports.copyTextResult.send(result);
});

// Barcode scanner port wiring.
const barcodeScanner = createBarcodeScanner({
    videoElementId: "calco-barcode-scanner-video",
    onEvent: (event) => app.ports.barcodeScannerEvent.send(event),
});

app.ports.requestBarcodeScanStart.subscribe(() => {
    barcodeScanner.start().catch(() => {
        app.ports.barcodeScannerEvent.send({
            event: "failed",
            message: "Barcode scanning could not be started. Enter the barcode manually.",
        });
    });
});

app.ports.requestBarcodeScanStop.subscribe(() => {
    barcodeScanner.stop();
});

window.addEventListener("pagehide", () => {
    barcodeScanner.stop();
    document.querySelectorAll('img[src^="blob:"]').forEach((image) => {
        URL.revokeObjectURL(image.src);
    });
});

document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "hidden") {
        barcodeScanner.stop();
    }
});
