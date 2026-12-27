// Photo shrinking
//
// This stays in JavaScript because Elm can't decode or redraw an image. A photo
// of a food label stays readable at this size, and every photo in a chat is
// sent again with each message, so the originals would be far too large.
const maxSide = 1600;
const jpegQuality = 0.85;

/** Returns `{ file, url }`. Throws when the browser can't read the image. */
async function shrinkPhoto(original) {
    const bitmap = await createImageBitmap(original);
    try {
        const scale = Math.min(1, maxSide / Math.max(bitmap.width, bitmap.height));
        const canvas = document.createElement("canvas");
        canvas.width = Math.max(1, Math.round(bitmap.width * scale));
        canvas.height = Math.max(1, Math.round(bitmap.height * scale));
        const context = canvas.getContext("2d");
        // JPEG has no transparency, so clear pixels would turn black.
        context.fillStyle = "#fff";
        context.fillRect(0, 0, canvas.width, canvas.height);
        context.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
        const blob = await new Promise((resolve) => {
            canvas.toBlob(resolve, "image/jpeg", jpegQuality);
        });
        if (!blob) throw new Error("The photo could not be encoded");
        const file = new File([blob], "photo.jpg", { type: "image/jpeg" });
        return { file, url: URL.createObjectURL(file) };
    } finally {
        bitmap.close();
    }
}

/** Shrinks photos one at a time, to keep memory low on phones. */
export async function shrinkPhotos(originals) {
    const photos = [];
    let unreadable = 0;
    for (const original of originals) {
        try {
            photos.push(await shrinkPhoto(original));
        } catch {
            unreadable += 1;
        }
    }
    return { photos, unreadable };
}
