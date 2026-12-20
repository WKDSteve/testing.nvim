// The stand-in for window.showDirectoryPicker of a browser sheet with `pick_dir` (testing.sheet.browser): it answers
// with a handle on a throwaway copy of the sheet's fixture folder, read and written through the binding
// `__testingPickDir` of the runner (browser_runner.mjs). A real handle cannot be made from a folder on disk, and the
// origin private file system refuses file:// pages, where most of the apps run. The handles answer as
// FileSystemDirectoryHandle and FileSystemFileHandle do (their prototypes, `instanceof` holds) and survive IndexedDB:
// put and add store a marker with the path, reading it back gives a handle on that path again.

(() => {
  const call = (op, args) => window.__testingPickDir(op, args);
  // the name of the picked folder, filled in by the runner
  const rootName = __TESTING_PICK_DIR_NAME__;
  const MARK = '__testing_pick_dir_handle__';
  const realDir = globalThis.FileSystemDirectoryHandle;
  const realFile = globalThis.FileSystemFileHandle;
  const join = (path, name) => (path === '' ? name : `${path}/${name}`);
  const checkName = (name) => {
    if (typeof name !== 'string' || name === '' || name === '.' || name === '..' || /[\\/]/.test(name)) {
      throw new TypeError(`Name is not allowed: ${name}`);
    }
  };
  const notFound = (path) => new DOMException(`A requested file or directory could not be found: ${path}`, 'NotFoundError');
  const mismatch = (path) =>
    new DOMException(`The path supplied exists, but was not an entry of requested type: ${path}`, 'TypeMismatchError');

  const toBytes = async (data) => {
    if (typeof data === 'string') return new TextEncoder().encode(data);
    if (data instanceof Blob) return new Uint8Array(await data.arrayBuffer());
    if (data instanceof ArrayBuffer) return new Uint8Array(data);
    if (ArrayBuffer.isView(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
    throw new TypeError('write: a string, Blob, ArrayBuffer or view');
  };
  const toBase64 = (bytes) => {
    let s = '';
    for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
    return btoa(s);
  };
  const fromBase64 = (b64) => Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));

  function own(obj, props) {
    for (const [k, v] of Object.entries(props)) Object.defineProperty(obj, k, { value: v, enumerable: false });
    return obj;
  }

  function fileHandle(path) {
    const name = path.split('/').pop();
    const h = Object.create(realFile ? realFile.prototype : Object.prototype);
    return own(h, {
      [MARK]: path,
      kind: 'file',
      name,
      isSameEntry: async (other) => other?.[MARK] === path && other.kind === 'file',
      queryPermission: async () => 'granted',
      requestPermission: async () => 'granted',
      getFile: async () => {
        const got = await call('read', { path });
        if (!got) throw notFound(path);
        return new File([fromBase64(got.data)], name, { lastModified: got.mtime });
      },
      createWritable: async (opts = {}) => {
        let bytes = new Uint8Array(0);
        if (opts.keepExistingData) {
          const got = await call('read', { path });
          if (got) bytes = fromBase64(got.data);
        }
        let pos = 0;
        let closed = false;
        const put = async (chunk, at) => {
          const add = await toBytes(chunk);
          const start = at ?? pos;
          const next = new Uint8Array(Math.max(bytes.length, start + add.length));
          next.set(bytes);
          next.set(add, start);
          bytes = next;
          pos = start + add.length;
        };
        const write = async (data) => {
          if (closed) throw new TypeError('the stream is closed');
          if (data && typeof data === 'object' && 'type' in data && !(data instanceof Blob) && !ArrayBuffer.isView(data)) {
            if (data.type === 'seek') pos = data.position;
            else if (data.type === 'truncate') {
              bytes = bytes.length >= data.size ? bytes.slice(0, data.size) : Uint8Array.from({ length: data.size }, (_, i) => bytes[i] ?? 0);
              pos = Math.min(pos, data.size);
            } else await put(data.data, data.position);
            return;
          }
          await put(data);
        };
        const close = async () => {
          if (closed) return;
          closed = true;
          await call('write', { path, data: toBase64(bytes) });
        };
        const stream = new WritableStream({ write: (chunk) => write(chunk), close: () => close() });
        return own(stream, {
          write,
          close,
          seek: async (p) => {
            pos = p;
          },
          truncate: async (size) => write({ type: 'truncate', size }),
        });
      },
    });
  }

  function dirHandle(path, rootName) {
    const name = path === '' ? rootName : path.split('/').pop();
    const h = Object.create(realDir ? realDir.prototype : Object.prototype);
    const entries = async function* () {
      const list = await call('list', { path });
      if (!list) throw notFound(path);
      for (const e of list) {
        const p = join(path, e.name);
        yield [e.name, e.kind === 'directory' ? dirHandle(p, rootName) : fileHandle(p)];
      }
    };
    return own(h, {
      [MARK]: path,
      kind: 'directory',
      name,
      isSameEntry: async (other) => other?.[MARK] === path && other.kind === 'directory',
      queryPermission: async () => 'granted',
      requestPermission: async () => 'granted',
      entries,
      keys: async function* () {
        for await (const [n] of entries()) yield n;
      },
      values: async function* () {
        for await (const [, v] of entries()) yield v;
      },
      [Symbol.asyncIterator]: entries,
      getFileHandle: async (n, opts = {}) => {
        checkName(n);
        const p = join(path, n);
        const kind = await call('stat', { path: p });
        if (kind === 'directory') throw mismatch(p);
        if (!kind) {
          if (!opts.create) throw notFound(p);
          await call('write', { path: p, data: '' });
        }
        return fileHandle(p);
      },
      getDirectoryHandle: async (n, opts = {}) => {
        checkName(n);
        const p = join(path, n);
        const kind = await call('stat', { path: p });
        if (kind === 'file') throw mismatch(p);
        if (!kind) {
          if (!opts.create) throw notFound(p);
          await call('mkdir', { path: p });
        }
        return dirHandle(p, rootName);
      },
      removeEntry: async (n, opts = {}) => {
        checkName(n);
        const p = join(path, n);
        const err = await call('remove', { path: p, recursive: opts.recursive === true });
        if (err === 'missing') throw notFound(p);
        if (err === 'not-empty') {
          throw new DOMException(`The directory is not empty: ${p}`, 'InvalidModificationError');
        }
      },
      resolve: async (other) => {
        const o = other?.[MARK];
        if (typeof o !== 'string') return null;
        if (path === '') return o === '' ? [] : o.split('/');
        if (o === path) return [];
        return o.startsWith(`${path}/`) ? o.slice(path.length + 1).split('/') : null;
      },
    });
  }

  let root;
  const rootHandle = () => {
    if (!root) root = dirHandle('', rootName);
    return root;
  };
  window.showDirectoryPicker = async () => rootHandle();

  // IndexedDB: a stand-in cannot be cloned (it holds functions). put/add store { [MARK]: path, kind }, the values read
  // back become handles again, so an app that remembers its folder finds it after a reload.
  // a stand-in carries its path as a hidden own property, a stored marker as a plain one
  const isHandle = (v) => !!v && typeof v === 'object' && Object.getOwnPropertyDescriptor(v, MARK)?.enumerable === false;
  const pack = (v, seen = new Set()) => {
    if (isHandle(v)) return { [MARK]: v[MARK], kind: v.kind };
    if (!v || typeof v !== 'object' || seen.has(v) || ArrayBuffer.isView(v) || v instanceof Blob || v instanceof Date) return v;
    seen.add(v);
    if (Array.isArray(v)) return v.map((x) => pack(x, seen));
    if (Object.getPrototypeOf(v) !== Object.prototype) return v;
    const out = {};
    for (const [k, x] of Object.entries(v)) out[k] = pack(x, seen);
    return out;
  };
  const unpack = (v, seen = new Set()) => {
    if (!v || typeof v !== 'object' || seen.has(v)) return v;
    if (typeof v[MARK] === 'string' && !isHandle(v)) {
      return v.kind === 'directory' ? dirHandle(v[MARK], rootName) : fileHandle(v[MARK]);
    }
    seen.add(v);
    if (Array.isArray(v)) {
      for (let i = 0; i < v.length; i += 1) v[i] = unpack(v[i], seen);
    } else if (Object.getPrototypeOf(v) === Object.prototype) {
      for (const k of Object.keys(v)) v[k] = unpack(v[k], seen);
    }
    return v;
  };
  if (globalThis.IDBObjectStore) {
    for (const m of ['put', 'add']) {
      const orig = IDBObjectStore.prototype[m];
      IDBObjectStore.prototype[m] = function (value, ...rest) {
        return orig.call(this, pack(value), ...rest);
      };
    }
    const wrapGetter = (proto, prop) => {
      const d = Object.getOwnPropertyDescriptor(proto, prop);
      if (!d || !d.get) return;
      Object.defineProperty(proto, prop, {
        ...d,
        get() {
          return unpack(d.get.call(this));
        },
      });
    };
    wrapGetter(IDBRequest.prototype, 'result');
    if (globalThis.IDBCursorWithValue) wrapGetter(IDBCursorWithValue.prototype, 'value');
  }
})();
