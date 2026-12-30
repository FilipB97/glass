/** This device's clipboard: text, rich text and an image, where present. */
export async function readClipboard() {
  if (!navigator.clipboard.read) return { text: await navigator.clipboard.readText() };
  const clip = { text: '' };
  for (const item of await navigator.clipboard.read()) {
    const get = (type) => (item.types.includes(type) ? item.getType(type) : undefined);
    if (!clip.text) clip.text = await (await get('text/plain'))?.text() ?? '';
    clip.html ??= await (await get('text/html'))?.text();
    clip.image ??= await get('image/png');
  }
  return clip;
}
