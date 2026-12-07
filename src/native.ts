// Bridge to the native iPhone/iPad app. Absent on Mac and in the browser preview, where every call is a no-op.
import type { Board, Pad } from './board.ts';
import { safeIcon } from './icons.ts';
import { errorMessage } from './dom.ts';

export interface NativeHandler {
  postMessage(body: string): Promise<unknown>;
}
declare global {
  interface Window {
    webkit?: { messageHandlers?: { klangdeck?: NativeHandler } };
  }
}
export const nativeHandler = () => window.webkit?.messageHandlers?.klangdeck;

/** Largest decoded WAV sent to the widget when iOS cannot play the original file (matches the app's cap). */
export const WIDGET_WAV_LIMIT = 32 * 1024 * 1024;

export interface NativeSources {
  readSound(id: string): Promise<ArrayBuffer | undefined>;
  demoSound(index: number): ArrayBuffer;
  /** The saved sound `id` as WAV, from the board's decoded buffer, or undefined when it would exceed WIDGET_WAV_LIMIT. */
  wavSound(id: string): Promise<ArrayBuffer | undefined>;
  iconPng(name: string): Promise<ArrayBuffer>;
}
interface Reply {
  missing?: string[];
  /** The app cannot play this sound file natively. */
  unplayable?: boolean;
  /** Length in seconds of a sound the native player started. */
  duration?: number;
  /** The app's ticket for a press that waits for its file; sent back unchanged with the retry. */
  ticket?: unknown;
}

export const soundId = (pad: Pad) => pad.demo !== null ? `demo-${pad.demo}` : pad.audio;

export function base64(bytes: ArrayBuffer) {
  const view = new Uint8Array(bytes);
  let text = '';
  for (let i = 0; i < view.length; i += 0x8000) text += String.fromCharCode(...view.subarray(i, i + 0x8000));
  return btoa(text);
}

/**
 * Sends the widget artwork `delay` ms after the last request. A hidden page sends nothing, and a failed capture (lost
 * WebGL context, blank frame) or send leaves the request pending; `resume` retries it once the page is visible again.
 */
export function createArtSender(
  capture: () => Record<'shell' | 'key', string>,
  send: (images: Record<'shell' | 'key', string>) => Promise<void>,
  hidden: () => boolean,
  warn: (error: unknown) => void,
  delay = 1500
) {
  let timer: ReturnType<typeof setTimeout> | undefined, pending = false, round = 0;
  const request = () => {
    clearTimeout(timer);
    pending = true;
    const mine = ++round;
    timer = setTimeout(() => {
      if (hidden()) return;
      // Captured inside the promise, so a capture that throws is reported the same way as a failed send.
      void Promise.resolve().then(() => send(capture())).then(() => {
        if (mine === round) pending = false;
      }, warn);
    }, delay);
  };
  return { request, resume: () => { if (pending && !hidden()) request(); } };
}

/** The board's own copy of a sound is gone, so neither the app nor Web Audio can play it. */
class MissingFile extends Error {}

/**
 * Mirrors the current sound bank into the app's shared storage for the widget.
 * Sends a small manifest; the app answers with files it lacks; only those are uploaded, once per id.
 * One sync runs at a time and later boards replace queued ones, so the app never deletes files a newer board needs.
 */
export function createNativeSync(handler: NativeHandler | undefined, sources: NativeSources, notice: (message: string, error?: boolean) => void) {
  let queued: Board | null = null, lastSent = '', art = false, running: Promise<void> | null = null, status: 'off' | 'pending' | 'synced' | 'error' = handler ? 'pending' : 'off';
  const appOnly = new Set<string>();
  const send = async (message: object | string) => (await handler?.postMessage(typeof message === 'string' ? message : JSON.stringify(message)) ?? {}) as Reply;
  const sendAsset = (kind: string, id: string, bytes: ArrayBuffer) => send({ type: 'asset', kind, id, data: base64(bytes) });

  /** One upload per sound at a time, shared by the board sync and a tap that needs the file first. */
  const uploading = new Map<string, Promise<boolean>>();
  /** Uploaded by a tap after the sync's last manifest; that sync round skips them, a later one re-checks. */
  const fresh = new Set<string>();
  function uploadSound(id: string, tap = false) {
    let upload = uploading.get(id);
    if (!upload) {
      // A tap's file counts as fresh before it leaves `uploading`, so a sync round always sees it in one of the two.
      upload = uploadOnce(id).then(ok => {
        if (ok && tap) fresh.add(id);
        return ok;
      }).finally(() => uploading.delete(id));
      uploading.set(id, upload);
    }
    return upload;
  }
  /** Original file first; a decoded WAV only when iOS cannot play the original. Errors propagate and are retried next sync. */
  async function uploadOnce(id: string) {
    const demo = /^demo-(\d+)$/.exec(id);
    const original = demo ? sources.demoSound(Number(demo[1])) : await sources.readSound(id);
    if (!original) throw new MissingFile(`The file for sound ${id} is missing.`);
    if (!(await sendAsset('sound', id, original)).unplayable) return true;
    const wav = demo ? undefined : await sources.wavSound(id);
    return !!wav && !(await sendAsset('sound', id, wav)).unplayable;
  }
  async function syncOnce(board: Board) {
    const bank = board.banks[board.current];
    const playable = (pad: Pad) => {
      const id = soundId(pad);
      return id && !appOnly.has(id) ? id : null;
    };
    // Files of every bank stay on the device, so switching banks uploads nothing.
    const keep = [...new Set(board.banks.flatMap(b => b.pads.flatMap(pad => [safeIcon(pad.icon), playable(pad) ?? []].flat())))];
    // Rebuilt per round: a sound that turns out to be app-only drops out of the next manifest.
    const manifest = () => JSON.stringify({ type: 'board', keep, board: { bank: bank.name, pads: bank.pads.map(pad => ({ name: pad.name, icon: safeIcon(pad.icon), sound: playable(pad) })) } });
    if (manifest() === lastSent) return;
    lastSent = '';
    // Two rounds cover every missing file; a third only happens if a file vanished meanwhile.
    for (let round = 0; round < 3; round++) {
      // A newer board is waiting: its manifest supersedes this one, whose commit could delete files added since.
      if (queued) return;
      const message = manifest(), reply = await send(message);
      if (!reply.missing?.length) {
        lastSent = message;
        return;
      }
      for (const key of reply.missing) {
        const split = key.indexOf(':'), kind = key.slice(0, split), id = key.slice(split + 1);
        if (kind === 'sound' && fresh.delete(id)) continue;
        if (kind === 'icon') await sendAsset('icon', id, await sources.iconPng(id));
        else if (!await uploadSound(id)) markAppOnly(id, bank.pads.find(p => soundId(p) === id)?.name);
      }
    }
    throw new Error('The widget files did not settle.');
  }
  function markAppOnly(id: string, name = '') {
    if (appOnly.has(id)) return;
    appOnly.add(id);
    notice(`iOS cannot play “${name || 'this sound'}” directly, so the widget skips it. In the app it may stay silent while your iPhone is in silent mode.`, true);
  }
  async function drain() {
    while (queued) {
      const board = queued;
      queued = null;
      status = 'pending';
      try {
        await syncOnce(board);
        status = 'synced';
      } catch (e) {
        status = 'error';
        notice('The widget could not be updated. Your sounds are still saved in the app.', true);
        console.warn('Widget sync:', errorMessage(e));
      }
    }
    running = null;
  }
  return {
    /** Returns when this board, or a newer one, has been handled. */
    sync(board: Board) {
      if (!handler) return Promise.resolve();
      queued = structuredClone(board);
      return running ??= drain();
    },
    stop() {
      void send({ type: 'stop' }).catch(() => {});
    },
    /**
     * Plays a stored sound with the app's native player, the same file and player the widget uses.
     * A sound the app does not have yet (first launch, fresh import) is uploaded first, then played.
     * Resolves with the clip length in seconds (0 when Stop, a bank switch or a newer press came first), or
     * null when iOS cannot play this file natively, or the app cannot store it right now, and only Web Audio can.
     * Other failures reject.
     * Stop in the app or widget cancels a press waiting for its upload through the app's ticket;
     * `current` covers what only the board knows (bank and pad changes).
     */
    async play(id: string, name?: string, current: () => boolean = () => true): Promise<number | null> {
      if (!handler || appOnly.has(id)) return null;
      let ticket: unknown;
      // Play, then up to two upload-and-play repairs: an older board commit already in flight may delete a file
      // uploaded meanwhile, so every successful upload is followed by another play with the same ticket.
      for (let attempt = 0; attempt < 3; attempt++) {
        if (!current()) return 0;
        const reply = await send({ type: 'play', id, ticket });
        if (!reply.missing?.length) return reply.duration ?? 0;
        if (attempt === 2) break;
        ticket = reply.ticket;
        let uploaded: boolean;
        try {
          uploaded = await uploadSound(id, true);
        } catch (e) {
          // The board lost the file itself: Web Audio cannot play it either, so the tap fails as before.
          if (e instanceof MissingFile) throw e;
          // The app could not store the file, or stored it and the reply got lost: ask once more with the same ticket.
          // Only a second explicit "missing" for a tap still current falls back to Web Audio, for this tap alone.
          if (!current()) return 0;
          const retry = await send({ type: 'play', id, ticket });
          if (!retry.missing?.length) return retry.duration ?? 0;
          if (!current()) return 0;
          console.warn('Native sound upload:', errorMessage(e));
          notice(`Klangdeck could not store “${name || 'this sound'}” for its player, so it plays through Web Audio this time.`, true);
          return null;
        }
        if (!current()) return 0;
        if (!uploaded) {
          markAppOnly(id, name);
          return null;
        }
      }
      throw new Error('The sound file did not reach the app.');
    },
    /** Hands the widget the board's rendered shell and key images (PNG data URLs). */
    async art(images: Record<'shell' | 'key', string>) {
      for (const [id, url] of Object.entries(images)) await send({ type: 'asset', kind: 'art', id, data: url.slice(url.indexOf(',') + 1) });
      art = true;
    },
    diagnostics: () => ({ status, art, appOnly: [...appOnly] })
  };
}
