// The web shell around the shared Rust core.
//
// The core decides everything the app does. This passes events in, carries out the
// effects that come back, and publishes what to show.
import init, { WebCore } from "../core/wasm/calco_core.js";

const nanosPerMilli = 1e6;

/** `shell` carries out a `ShellOp`: `(operation, answer) => void`. */
export async function startCore({ onView, shell }) {
    await init();
    const core = new WebCore();
    const timers = new Map();
    let showed = null;

    function perform(requests) {
        let render = false;
        for (const { id, effect } of JSON.parse(requests)) {
            const answer = (reply) => perform(core.resolve(id, JSON.stringify(reply)));
            if ("Render" in effect) {
                render = true;
            } else if ("Http" in effect) {
                sendRequest(effect.Http).then(answer);
            } else if ("Time" in effect) {
                wait(effect.Time, answer);
            } else {
                shell(effect.Shell, answer);
            }
        }
        if (render) {
            const view = core.view();
            if (view !== showed) {
                showed = view;
                onView(JSON.parse(view));
            }
        }
    }

    function wait(request, answer) {
        if (request.notifyAfter) {
            const { id, duration } = request.notifyAfter;
            const arrive = () => {
                timers.delete(id);
                answer({ durationElapsed: { id } });
            };
            timers.set(id, setTimeout(arrive, duration.nanos / nanosPerMilli));
        } else if (request.clear) {
            const { id } = request.clear;
            clearTimeout(timers.get(id));
            timers.delete(id);
            answer({ cleared: { id } });
        } else {
            throw new Error(`The core never asks for this: ${JSON.stringify(request)}`);
        }
    }

    return (event) => perform(core.update(JSON.stringify(event)));
}

async function sendRequest({ method, url, headers, body }) {
    try {
        const response = await fetch(url, {
            method,
            headers: headers.map(({ name, value }) => [name, value]),
            body: body.length > 0 ? new Uint8Array(body) : undefined,
        });
        return {
            Ok: {
                status: response.status,
                headers: Array.from(response.headers, ([name, value]) => ({ name, value })),
                body: Array.from(new Uint8Array(await response.arrayBuffer())),
            },
        };
    } catch (error) {
        return { Err: { Io: String(error) } };
    }
}
