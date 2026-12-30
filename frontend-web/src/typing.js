// Keeps typed text from being undone.
//
// Elm writes a field's text from its model on every frame, and it can hold a port
// call back for a few milliseconds. A frame drawn in between would restore the text
// from before the keystroke, so frames wait until the core has heard it. Elm takes
// `requestAnimationFrame` when it loads: import this first.
const longestWaitMs = 100;

const nextFrame = window.requestAnimationFrame.bind(window);
let undelivered = 0;
let typedAt = 0;

document.addEventListener(
    "input",
    ({ target }) => {
        if (target.matches("textarea, input:not([type=file])")) {
            undelivered += 1;
            typedAt = performance.now();
        }
    },
    { capture: true },
);

export function typingDelivered() {
    undelivered = Math.max(0, undelivered - 1);
}

window.requestAnimationFrame = (draw) =>
    nextFrame(function attempt() {
        if (undelivered > 0 && performance.now() - typedAt < longestWaitMs) {
            setTimeout(attempt);
        } else {
            undelivered = 0;
            draw(performance.now());
        }
    });
