import test from 'node:test';
import assert from 'node:assert/strict';
import { createArtSender, base64, createNativeSync, type NativeSources } from '../src/native.ts';
import { makeBank, type Board } from '../src/board.ts';

interface Message {
  type: string;
  keep?: string[];
  board?: { bank: string; pads: { name: string; icon: string; sound: string | null }[] };
  kind?: string;
  id?: string;
  data?: string;
}

/** Stands in for the Swift store: reports missing files, stores uploads, commits complete boards. */
function fakeApp(reject: (message: Message) => string | null = () => null, unplayable: (message: Message) => boolean = () => false) {
  const files = new Set<string>(), messages: Message[] = [], commits: NonNullable<Message['board']>[] = [];
  const handler = {
    async postMessage(body: string) {
      const message = JSON.parse(body) as Message;
      messages.push(message);
      const error = reject(message);
      if (error) throw new Error(`Klangdeck rejected the request: ${error}`);
      if (unplayable(message)) return { unplayable: true };
      if (message.type === 'asset') files.add(`${message.kind}:${message.id}`);
      if (message.type !== 'board' || !message.board) return { ok: true };
      const wanted = message.board.pads.flatMap(p => [`icon:${p.icon}`, ...p.sound ? [`sound:${p.sound}`] : []]);
      const missing = [...new Set(wanted.filter(key => !files.has(key)))].sort();
      if (missing.length) return { missing };
      commits.push(message.board);
      // Like SharedStore.commit: sounds and icons outside this board and its keep list are deleted.
      for (const key of files) if (!key.startsWith('art:') && !wanted.includes(key) && !message.keep?.includes(key.slice(key.indexOf(':') + 1))) files.delete(key);
      return { ok: true };
    }
  };
  return { handler, files, messages, commits, uploads: () => messages.filter(m => m.type === 'asset').map(m => `${m.kind}:${m.id}`) };
}

const bytes = (text: string) => new TextEncoder().encode(text).buffer;
function sources(overrides: Partial<NativeSources> = {}): NativeSources {
  return {
    readSound: async id => bytes(`original ${id}`),
    demoSound: index => bytes(`demo ${index}`),
    wavSound: async id => bytes(`wav ${id}`),
    iconPng: async name => bytes(`png ${name}`),
    ...overrides
  };
}
function board(): Board {
  const bank = makeBank('My sounds', true);
  bank.pads[3] = { ...bank.pads[3], name: 'Clap', audio: 'clap-id' };
  for (const pad of bank.pads) pad.icon = 'Music';
  const other = makeBank('Other');
  other.pads[0] = { ...other.pads[0], name: 'Horn', audio: 'horn-id' };
  for (const pad of other.pads) pad.icon = 'Music';
  return { current: 0, banks: [bank, other] };
}

test('desktop without the native handler is a no-op', async () => {
  const notices: string[] = [];
  const sync = createNativeSync(undefined, sources(), message => notices.push(message));
  await sync.sync(board());
  sync.stop();
  assert.deepEqual(sync.diagnostics(), { status: 'off', art: false, appOnly: [] });
  assert.deepEqual(notices, []);
});

test('uploads only missing files, then commits the current bank with every bank kept', async () => {
  const app = fakeApp(), sync = createNativeSync(app.handler, sources(), () => {});
  await sync.sync(board());
  assert.deepEqual(app.uploads().sort(), ['icon:Music', 'sound:clap-id', 'sound:demo-0', 'sound:demo-1', 'sound:demo-2']);
  assert.equal(app.commits.length, 1);
  assert.deepEqual(app.commits[0].pads.slice(0, 4).map(p => p.sound), ['demo-0', 'demo-1', 'demo-2', 'clap-id']);
  assert.deepEqual(app.messages.at(-1)?.keep?.sort(), ['Music', 'clap-id', 'demo-0', 'demo-1', 'demo-2', 'horn-id']);
  assert.equal(sync.diagnostics().status, 'synced');

  // A rename sends only the manifest again; no audio is copied.
  const renamed = board();
  renamed.banks[0].pads[0].name = 'Bell';
  const before = app.uploads().length;
  await sync.sync(renamed);
  assert.equal(app.uploads().length, before);
  assert.equal(app.commits.at(-1)?.pads[0].name, 'Bell');

  // An unchanged board sends nothing at all.
  const sent = app.messages.length;
  await sync.sync(renamed);
  assert.equal(app.messages.length, sent);
});

test('rapid edits coalesce: a board superseded mid-sync is never committed, only the newest queued one', async () => {
  const app = fakeApp(), sync = createNativeSync(app.handler, sources(), () => {});
  const first = board(), second = board(), third = board();
  second.banks[0].name = 'Second';
  third.banks[0].name = 'Third';
  const done = sync.sync(first);
  void sync.sync(second);
  await sync.sync(third);
  await done;
  assert.deepEqual(app.commits.map(c => c.bank), ['Third']);
});

test('a codec the app cannot play falls back to a decoded WAV, built from the sound id', async () => {
  const app = fakeApp(undefined, m => m.type === 'asset' && m.id === 'clap-id' && m.data === base64(bytes('original clap-id')));
  const asked: string[] = [];
  const sync = createNativeSync(app.handler, sources({ wavSound: async id => (asked.push(id), bytes(`wav ${id}`)) }), () => {});
  await sync.sync(board());
  assert.equal(app.commits.at(-1)?.pads[3].sound, 'clap-id');
  assert.deepEqual(asked, ['clap-id'], 'the board decodes by stable id, so it can reuse the buffer it already holds');
  assert.equal(app.messages.filter(m => m.id === 'clap-id').at(-1)?.data, base64(bytes('wav clap-id')));
  assert.deepEqual(sync.diagnostics().appOnly, []);
});

test('a sound with no playable form stays in the app only, with a notice', async () => {
  const notices: string[] = [];
  const app = fakeApp(undefined, m => m.type === 'asset' && m.id === 'clap-id');
  const sync = createNativeSync(app.handler, sources({ wavSound: async () => undefined }), message => notices.push(message));
  await sync.sync(board());
  assert.equal(app.commits.at(-1)?.pads[3].sound, null);
  assert.deepEqual(sync.diagnostics(), { status: 'synced', art: false, appOnly: ['clap-id'] });
  assert.match(notices[0], /Clap.*widget skips it.*silent mode/, 'the notice says the widget skips it and the app may be silent');
});

test('a transient storage failure is retried on the next sync, not marked app-only', async () => {
  let failing = true;
  const notices: string[] = [];
  const app = fakeApp(m => failing && m.type === 'asset' && m.id === 'clap-id' ? 'Klangdeck storage is unavailable.' : null);
  const sync = createNativeSync(app.handler, sources(), message => notices.push(message));
  await sync.sync(board());
  assert.deepEqual(sync.diagnostics(), { status: 'error', art: false, appOnly: [] });
  assert.equal(app.commits.length, 0, 'success is never reported before the app commits');
  assert.match(notices[0], /widget could not be updated/);
  failing = false;
  await sync.sync(board());
  assert.equal(sync.diagnostics().status, 'synced');
  assert.equal(app.commits.at(-1)?.pads[3].sound, 'clap-id');
});

test('base64 matches Node for large binary input', () => {
  const data = new Uint8Array(100_003).map((_, i) => i * 7);
  assert.equal(base64(data.buffer), Buffer.from(data).toString('base64'));
});

/** The fake app plays a sound only once its file was uploaded, like the Swift bridge; Stop makes waiting tickets obsolete. */
function playingApp(unplayable: (message: Message) => boolean = () => false) {
  const app = fakeApp(undefined, unplayable), played: string[] = [];
  let generation = 3;
  const handler = {
    async postMessage(body: string) {
      const message = JSON.parse(body) as Message & { ticket?: { generation: number } };
      if (message.type === 'stop') generation++;
      if (message.type !== 'play') return app.handler.postMessage(body);
      app.messages.push(message);
      if (message.ticket && message.ticket.generation !== generation) return { duration: 0 };
      if (!app.files.has(`sound:${message.id}`)) return { missing: [`sound:${message.id}`], ticket: message.ticket ?? { generation, press: 7 } };
      played.push(message.id!);
      return { duration: 1.3 };
    }
  };
  return { ...app, handler, played };
}

test('a tap before the sync uploaded its sound uploads that file once, then plays it natively', async () => {
  const app = playingApp();
  const sync = createNativeSync(app.handler, sources(), () => {});
  const syncing = sync.sync(board());
  assert.equal(await sync.play('clap-id', 'Clap'), 1.3, 'first tap plays natively, not through Web Audio');
  await syncing;
  assert.deepEqual(app.played, ['clap-id']);
  assert.equal(app.uploads().filter(key => key === 'sound:clap-id').length, 1, 'the tap and the sync share one upload');
  assert.equal(await sync.play('clap-id'), 1.3);
  assert.equal(app.uploads().filter(key => key === 'sound:clap-id').length, 1, 'a later tap uploads nothing');
});

test('only a file iOS cannot play falls back to Web Audio, with a notice; Mac never asks', async () => {
  const notices: string[] = [];
  const app = playingApp(message => message.kind === 'sound' && message.id === 'clap-id');
  const sync = createNativeSync(app.handler, sources({ wavSound: async () => undefined }), message => notices.push(message));
  assert.equal(await sync.play('clap-id', 'Clap'), null);
  assert.match(notices[0], /Clap.*silent mode/);
  assert.equal(await sync.play('clap-id', 'Clap'), null);
  assert.equal(notices.length, 1, 'one notice per sound');
  assert.equal(await createNativeSync(undefined, sources(), () => {}).play('demo-2'), null);
});

test('the retry after an upload sends back the app ticket unchanged, so the app can cancel it', async () => {
  const app = playingApp();
  const sync = createNativeSync(app.handler, sources(), () => {});
  await sync.play('clap-id');
  const plays = app.messages.filter(m => m.type === 'play') as (Message & { ticket?: unknown })[];
  assert.deepEqual(plays.map(m => m.ticket), [undefined, { generation: 3, press: 7 }]);
});

test('a bank switch or newer press during the upload ends the tap without a retry, fallback or Stop', async () => {
  const notices: string[] = [];
  let valid = true, finishRead: (bytes: ArrayBuffer) => void = () => {};
  const app = playingApp(message => message.kind === 'sound');
  const sync = createNativeSync(app.handler, sources({ readSound: () => new Promise(resolve => { finishRead = resolve; }), wavSound: async () => undefined }), message => notices.push(message));
  const pending = sync.play('clap-id', 'Clap', () => valid);
  await new Promise(resolve => setTimeout(resolve, 0));
  valid = false;
  finishRead(new ArrayBuffer(8)); // iOS cannot play it, yet an obsolete tap must not fall back to Web Audio
  assert.equal(await pending, 0);
  assert.equal(app.messages.filter(m => m.type === 'play').length, 1, 'no retry');
  assert.equal(app.messages.filter(m => m.type === 'stop').length, 0, 'no compensating Stop that could end newer sounds');
  assert.deepEqual(notices, []);
  assert.deepEqual(sync.diagnostics().appOnly, [], 'the next sync decides, not an obsolete tap');
});

const gate = () => {
  let open = () => {};
  const opened = new Promise<void>(resolve => { open = resolve; });
  return { opened, open };
};

test('an older board still syncing neither commits over a newer import nor silences its first tap', async () => {
  const app = playingApp(), iconStarted = gate(), iconRelease = gate(), soundWritten = gate(), soundAck = gate();
  let soundAcks = 0;
  // The tap's sound upload is stored at once, but its reply arrives only after the newer board's manifest went out.
  const handler = {
    async postMessage(body: string) {
      const message = JSON.parse(body) as Message;
      const reply = await app.handler.postMessage(body);
      if (message.type === 'board' && message.board?.bank === 'B') soundAck.open();
      if (message.type === 'asset' && message.id === 'new-id' && ++soundAcks === 1) {
        soundWritten.open();
        await soundAck.opened;
      }
      return reply;
    }
  };
  let icons = 0;
  const sync = createNativeSync(handler, sources({
    iconPng: async name => {
      if (++icons === 1) {
        iconStarted.open();
        await iconRelease.opened;
      }
      return bytes(`png ${name}`);
    }
  }), () => {});
  const older = board();
  older.banks[0].name = 'A';
  const newer = structuredClone(older);
  newer.banks[0].name = 'B';
  newer.banks[0].pads[0] = { ...newer.banks[0].pads[0], name: 'New', audio: 'new-id', demo: null, icon: 'Bell' };
  const syncing = sync.sync(older);
  await iconStarted.opened;
  void sync.sync(newer);
  const tap = sync.play('new-id', 'New');
  await soundWritten.opened;
  iconRelease.open();
  assert.equal(await tap, 1.3, 'the first tap of the import plays');
  await syncing;
  assert.deepEqual(app.played, ['new-id']);
  assert.deepEqual(app.commits.map(b => b.bank), ['B'], 'the obsolete board A is never committed');
  assert.ok(app.files.has('sound:new-id'), 'no commit deleted the imported sound');
  assert.equal(app.uploads().filter(key => key === 'sound:new-id').length, 1);
  const plays = app.messages.filter(m => m.type === 'play') as (Message & { ticket?: unknown })[];
  assert.ok(plays.slice(1).every(m => JSON.stringify(m.ticket) === JSON.stringify(plays[1].ticket)), 'every retry carries the first ticket');
});

/**
 * Board A's manifest has already crossed the bridge when the import queues board B, so the sync cannot skip it.
 * A commits after the tap uploaded the new sound and deletes it (like SharedStore); B answers its first missing list
 * only after the tap's retry, so the tap must upload again and play a third time with the same ticket.
 * `stopDuringRepair` models a native Stop during the second upload: the app's generation moves on.
 */
async function alreadyDispatchedCommit(stopDuringRepair: boolean) {
  const sent = gate(), commit = gate(), written = gate(), ack = gate(), retry = gate();
  const files = new Set(['icon:Music']), events: string[] = [], tickets: unknown[] = [];
  let uploads = 0, plays = 0, generation = 0;
  const a: Board = { current: 0, banks: [makeBank('A')] };
  a.banks[0].pads.forEach(p => p.icon = 'Music');
  const b = structuredClone(a);
  b.banks[0].name = 'B';
  Object.assign(b.banks[0].pads[0], { audio: 'new', icon: 'Bell' });
  const handler = {
    async postMessage(json: string) {
      const m = JSON.parse(json) as Message & { ticket?: { generation: number; press: number } };
      events.push(`${m.type}:${m.id ?? m.board?.bank ?? ''}`);
      if (m.type === 'play') {
        tickets.push(m.ticket);
        if (m.ticket) {
          retry.open();
          if (m.ticket.generation !== generation) return { duration: 0 };
        }
        if (!files.has(`sound:${m.id}`)) return { missing: [`sound:${m.id}`], ticket: m.ticket ?? { generation, press: 1 } };
        plays++;
        return { duration: 1 };
      }
      if (m.type === 'asset') {
        files.add(`${m.kind}:${m.id}`);
        if (m.kind === 'sound' && ++uploads === 1) {
          written.open();
          await ack.opened;
        } else if (m.kind === 'sound' && stopDuringRepair) generation++;
        return {};
      }
      if (m.type === 'board' && m.board) {
        if (m.board.bank === 'A') {
          sent.open();
          await commit.opened;
        }
        const wanted = new Set(m.board.pads.flatMap(p => [`icon:${p.icon}`, ...p.sound ? [`sound:${p.sound}`] : []]));
        const missing = [...wanted].filter(k => !files.has(k)).sort();
        if (missing.length) {
          if (m.board.bank === 'B') await retry.opened;
          return { missing };
        }
        for (const k of files) {
          if (!wanted.has(k) && !m.keep?.includes(k.split(':')[1])) {
            events.push(`delete:${k}`);
            files.delete(k);
          }
        }
        if (m.board.bank === 'A') ack.open();
      }
      return {};
    }
  };
  const sync = createNativeSync(handler, { readSound: async () => new ArrayBuffer(1), demoSound: () => new ArrayBuffer(1), wavSound: async () => undefined, iconPng: async () => new ArrayBuffer(1) }, () => {});
  const syncing = sync.sync(a);
  await sent.opened;
  void sync.sync(b);
  const tap = sync.play('new');
  await written.opened;
  commit.open();
  const result = await tap;
  await syncing;
  assert.ok(events.includes('delete:sound:new'), 'the already-dispatched commit of A deleted the first upload');
  assert.equal(uploads, 2, 'the second repair ran');
  assert.deepEqual(tickets, [undefined, { generation: 0, press: 1 }, { generation: 0, press: 1 }], 'three Play requests, both retries with the first ticket');
  assert.equal(sync.diagnostics().status, 'synced');
  return { result, plays };
}

test('an older board commit already on its way deletes the tap upload; the second repair still plays it once', async () => {
  assert.deepEqual(await alreadyDispatchedCommit(false), { result: 1, plays: 1 });
});

test('Stop during the second repair upload: the last retry carries the same ticket and plays nothing', async () => {
  assert.deepEqual(await alreadyDispatchedCommit(true), { result: 0, plays: 0 });
});

test('Stop during the repair upload ends the tap: the retry with the old ticket plays nothing', async () => {
  const app = playingApp();
  let finishRead: (bytes: ArrayBuffer) => void = () => {};
  const sync = createNativeSync(app.handler, sources({ readSound: () => new Promise(resolve => { finishRead = resolve; }) }), () => {});
  const pending = sync.play('clap-id', 'Clap');
  await new Promise(resolve => setTimeout(resolve, 0));
  sync.stop();
  finishRead(bytes('original clap-id'));
  assert.equal(await pending, 0);
  assert.deepEqual(app.played, []);
  assert.equal(app.messages.filter(m => m.type === 'play').length, 2, 'one retry, answered as cancelled');
});

test('a file that keeps vanishing gives up after the first Play and two repairs', async () => {
  const app = playingApp();
  const handler = {
    async postMessage(body: string) {
      const message = JSON.parse(body) as Message;
      if (message.type === 'play') app.files.delete(`sound:${message.id}`);
      return app.handler.postMessage(body);
    }
  };
  const sync = createNativeSync(handler, sources(), () => {});
  await assert.rejects(sync.play('clap-id'), /did not reach the app/);
  assert.equal(app.messages.filter(m => m.type === 'play').length, 3);
  assert.equal(app.uploads().length, 2);
});

/**
 * playingApp whose sound uploads go through `upload`; every other message reaches the app unchanged.
 * `play` runs after the app handled the Play, so throwing there loses a reply the app already acted on.
 */
function storingApp(upload: (body: string, app: ReturnType<typeof playingApp>) => Promise<unknown>, play?: (count: number) => void) {
  const app = playingApp();
  let plays = 0;
  const handler = {
    async postMessage(body: string) {
      const message = JSON.parse(body) as Message;
      if (message.type === 'asset' && message.kind === 'sound') return upload(body, app);
      const reply = await app.handler.postMessage(body);
      if (message.type === 'play') play?.(++plays);
      return reply;
    }
  };
  return { app, handler };
}
const storageFull = () => Promise.reject(new Error('Klangdeck rejected the request: storage is full'));

test('the app cannot store a tapped sound: one more Play with the same ticket, then Web Audio for this tap only', async () => {
  let failing = true;
  const notices: string[] = [];
  const { app, handler } = storingApp((body, app) => failing ? storageFull() : app.handler.postMessage(body));
  const sync = createNativeSync(handler, sources(), message => notices.push(message));
  assert.equal(await sync.play('clap-id', 'Clap'), null);
  const plays = app.messages.filter(m => m.type === 'play') as (Message & { ticket?: unknown })[];
  assert.deepEqual(plays.map(m => m.ticket), [undefined, { generation: 3, press: 7 }], 'the first Play, then one more with the same ticket');
  assert.match(notices[0], /could not store “Clap”.*Web Audio this time/);
  assert.deepEqual(sync.diagnostics().appOnly, [], 'a storage failure is not remembered as app-only');
  failing = false;
  assert.equal(await sync.play('clap-id', 'Clap'), 1.3, 'once storage works again, the next tap plays natively');
  assert.deepEqual(app.played, ['clap-id']);
  assert.equal(notices.length, 1);
});

test('Stop or a newer press while the app fails to store the sound ends the tap: no fallback, no notice', async () => {
  for (const cancel of ['stop', 'newer press'] as const) {
    const notices: string[] = [];
    let valid = true, fail: (error: Error) => void = () => {};
    const { app, handler } = storingApp(() => new Promise((_, reject) => { fail = reject; }));
    const sync = createNativeSync(handler, sources(), message => notices.push(message));
    const pending = sync.play('clap-id', 'Clap', () => valid);
    await new Promise(resolve => setTimeout(resolve, 0));
    if (cancel === 'stop') sync.stop();
    else valid = false;
    fail(new Error('storage is full'));
    assert.equal(await pending, 0, cancel);
    assert.deepEqual(app.played, [], cancel);
    assert.deepEqual(notices, [], cancel);
  }
});

test('a sound file missing from the board rejects instead of switching to Web Audio', async () => {
  const notices: string[] = [];
  const app = playingApp();
  const sync = createNativeSync(app.handler, sources({ readSound: async () => undefined }), message => notices.push(message));
  await assert.rejects(sync.play('clap-id', 'Clap'), /file for sound clap-id is missing/);
  assert.equal(app.messages.filter(m => m.type === 'play').length, 1, 'no extra Play for a file the board does not have');
  assert.deepEqual(app.played, []);
  assert.deepEqual(notices, []);
});

test('the upload reply got lost but the file was stored: the same-ticket Play plays it once natively', async () => {
  const notices: string[] = [];
  const { app, handler } = storingApp(async (body, app) => {
    await app.handler.postMessage(body);
    throw new Error('The reply was lost.');
  });
  const sync = createNativeSync(handler, sources(), message => notices.push(message));
  assert.equal(await sync.play('clap-id', 'Clap'), 1.3);
  assert.deepEqual(app.played, ['clap-id']);
  assert.deepEqual(notices, []);
});

test('a lost reply to that extra Play rejects, without a Web Audio fallback that could play twice', async () => {
  const notices: string[] = [];
  // The app stores the file but its reply is lost, then plays the same-ticket Play and that reply is lost too.
  const { app, handler } = storingApp(async (body, app) => {
    await app.handler.postMessage(body);
    throw new Error('The upload reply was lost.');
  }, count => {
    if (count === 2) throw new Error('The reply was lost.');
  });
  const sync = createNativeSync(handler, sources(), message => notices.push(message));
  await assert.rejects(sync.play('clap-id', 'Clap'), /^Error: The reply was lost/);
  assert.deepEqual(app.played, ['clap-id'], 'the app already plays it natively, exactly once');
  assert.equal(app.messages.filter(m => m.type === 'play').length, 2);
  assert.deepEqual(notices, [], 'no Web Audio fallback notice');
  assert.deepEqual(sync.diagnostics().appOnly, []);
});

const settle = () => new Promise(resolve => setTimeout(resolve, 5));
const artImages = { shell: 'data:image/png;base64,c2hlbGw=', key: 'data:image/png;base64,a2V5' };

test('widget artwork waits while the page is hidden, then sends once it is visible again', async () => {
  let hidden = true, captures = 0;
  const sent: unknown[] = [];
  const art = createArtSender(() => (captures++, artImages), async images => { sent.push(images); }, () => hidden, () => {}, 0);
  art.request();
  await settle();
  assert.equal(captures, 0, 'a hidden page draws nothing, so it is not captured');
  art.resume();
  await settle();
  assert.equal(captures, 0, 'still hidden');
  hidden = false;
  art.resume();
  await settle();
  assert.deepEqual(sent, [artImages]);
  art.resume();
  await settle();
  assert.equal(sent.length, 1, 'nothing pending after a good send');
});

test('a failed capture sends nothing and is retried on the next resume, not in a loop', async () => {
  let blank = true, captures = 0;
  const sent: unknown[] = [], warnings: unknown[] = [];
  const art = createArtSender(() => {
    captures++;
    if (blank) throw new Error('the shell capture is blank');
    return artImages;
  }, async images => { sent.push(images); }, () => false, e => warnings.push(e), 0);
  art.request();
  await settle();
  await settle();
  assert.deepEqual([captures, sent.length, warnings.length], [1, 0, 1], 'one try, no blank artwork sent, one warning');
  blank = false;
  art.resume();
  await settle();
  assert.deepEqual(sent, [artImages]);
});

test('requests in quick succession send the artwork once', async () => {
  const sent: unknown[] = [];
  const art = createArtSender(() => artImages, async images => { sent.push(images); }, () => false, () => {}, 0);
  art.request();
  art.request();
  art.request();
  await settle();
  assert.equal(sent.length, 1);
});
