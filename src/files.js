/** Local attachment bytes stored in the property project file. */
import { newId } from './core/ids.js';

const MAX_EDGE = 2000;
const MAX_BYTES = 25 * 1024 * 1024;
const memory = new Map(); // project path -> Blob
const urlCache = new Map(); // path -> object URL
// Viewed files stay ready for the session, within limits: the least
// recently opened ones are released first. (A released URL does not
// affect an image already on screen.)
const urlSizes = new Map(); // path -> bytes
const URL_CACHE_FILES = 40;
const URL_CACHE_BYTES = 80 * 1024 * 1024;

export function isImage(type) {
  return /^image\/(png|jpe?g|webp|gif|avif|heic|heif)$/i.test(type || '');
}

/** Resize large raster images; returns a Blob (or the original file). */
export async function shrinkImage(file) {
  if (!/^image\/(png|jpe?g|webp)$/i.test(file.type) || typeof createImageBitmap !== 'function') return file;
  try {
    const bmp = await createImageBitmap(file);
    const scale = Math.min(1, MAX_EDGE / Math.max(bmp.width, bmp.height));
    if (scale === 1 && file.size < 1.5 * 1024 * 1024) {
      bmp.close?.();
      return file;
    }
    const w = Math.round(bmp.width * scale);
    const h = Math.round(bmp.height * scale);
    const canvas = typeof OffscreenCanvas === 'function' ? new OffscreenCanvas(w, h) : Object.assign(document.createElement('canvas'), { width: w, height: h });
    const ctx = canvas.getContext('2d');
    ctx.drawImage(bmp, 0, 0, w, h);
    bmp.close?.();
    const type = file.type === 'image/png' ? 'image/png' : 'image/jpeg';
    const blob = canvas.convertToBlob ? await canvas.convertToBlob({ type, quality: 0.85 }) : await new Promise((r) => canvas.toBlob(r, type, 0.85));
    return blob && blob.size < file.size ? blob : file;
  } catch {
    return file;
  }
}

function safeName(name) {
  // Runs of dots collapse so a name never reads as a parent folder.
  return String(name || 'file').replace(/[^\w.\- ]+/g, '_').replace(/\.{2,}/g, '.').slice(-80) || 'file';
}

/** Upload one File; resolves the attachment reference. */
export async function saveFile(file, folder = 'files') {
  if (file.size > MAX_BYTES) throw new Error(`${file.name} is larger than 25 MB.`);
  const blob = await shrinkImage(file);
  const id = newId();
  const name = safeName(file.name);
  const path = `${folder}/${id}-${name}`;
  memory.set(path, blob);
  return { id, name: file.name, type: blob.type || file.type, size: blob.size, path, createdAt: new Date().toISOString() };
}

/** Object URL for viewing an attachment. Cached for the session. */
export async function fileUrl(att) {
  if (urlCache.has(att.path)) {
    // Most recently used last.
    const url = urlCache.get(att.path);
    urlCache.delete(att.path);
    urlCache.set(att.path, url);
    return url;
  }
  let blob = memory.get(att.path);
  if (!blob) throw new Error('File not available');
  const mime = att.type || blob.type;
  const type = isImage(mime) || mime === 'application/pdf' ? mime : 'application/octet-stream';
  if (blob.type !== type) blob = new Blob([blob], { type });
  const url = URL.createObjectURL(blob);
  urlCache.set(att.path, url);
  urlSizes.set(att.path, blob.size);
  trimUrlCache();
  return url;
}

function trimUrlCache() {
  let bytes = [...urlSizes.values()].reduce((a, n) => a + n, 0);
  for (const [path, url] of urlCache) {
    if (urlCache.size <= 1 || (urlCache.size <= URL_CACHE_FILES && bytes <= URL_CACHE_BYTES)) break;
    URL.revokeObjectURL(url);
    urlCache.delete(path);
    bytes -= urlSizes.get(path) || 0;
    urlSizes.delete(path);
  }
}

export async function deleteFile(att) {
  memory.delete(att.path);
  const url = urlCache.get(att.path);
  if (url) URL.revokeObjectURL(url);
  urlCache.delete(att.path);
  urlSizes.delete(att.path);

}

export function formatBytes(n) {
  if (!n) return '0 B';
  const u = ['B', 'KB', 'MB', 'GB'];
  const i = Math.min(u.length - 1, Math.floor(Math.log(n) / Math.log(1024)));
  return `${(n / 1024 ** i).toFixed(i ? 1 : 0)} ${u[i]}`;
}

export function replaceProjectFiles(files) {
  for(const url of urlCache.values()) URL.revokeObjectURL(url);
  urlCache.clear();urlSizes.clear();memory.clear();
  for(const [path,blob] of files) memory.set(path,blob);
}
export function projectFile(path){return memory.get(path);}
