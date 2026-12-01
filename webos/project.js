import { createMemoryBackend } from '../src/core/backend.js';
import { BACKUP_FORMAT, BACKUP_VERSION, exportBackup, validateBackup } from '../src/core/backup.js';
import { ensureDefaults } from '../src/core/bootstrap.js';
import { newId } from '../src/core/ids.js';
import { BOOK_CURRENCIES } from '../src/core/money.js';
import { createStore } from '../src/core/store.js';

const PORTFOLIO_FORMAT = 'property-management-portfolio';
const MAIN_BOOK = 'main';
const ID = /^[A-Za-z0-9_-]{1,64}$/;

function seedFrom(backup) {
  const result = validateBackup(backup);
  if (!result.ok) throw Error(result.error);
  if (backup.version !== BACKUP_VERSION || !Object.values(backup.collections).every(Array.isArray) ||
      result.count !== Object.values(backup.collections).reduce((n, rows) => n + rows.length, 0)) {
    throw Error('Invalid Property Management backup.');
  }
  const collections = result.byCollection;
  for (const rows of Object.values(collections)) {
    if (new Set(rows.map(r => r.id)).size !== rows.length) throw Error('Invalid duplicate record.');
  }
  const properties = new Set((collections.properties ?? []).map(r => r.id));
  const units = new Map((collections.units ?? []).map(r => [r.id, r.propertyId]));
  if ([...units.values()].some(id => !properties.has(id)) ||
      (collections.leases ?? []).some(lease => units.get(lease.unitId) !== lease.propertyId || !units.has(lease.unitId))) {
    throw Error('Invalid property or unit association.');
  }
  if (result.settings?.currency != null && !BOOK_CURRENCIES.includes(result.settings.currency)) {
    throw Error('Invalid book currency.');
  }
  return { settings: result.settings, collections };
}

const references = collections => Object.values(collections).flatMap(rows => rows.flatMap(row => row.attachments ?? []));

function portfolioReferences(collections) {
  const seen = new Set();
  return collections.flatMap(book => {
    const refs = references(book);
    if (refs.some(ref => seen.has(ref?.path))) throw Error('An attachment belongs to more than one book.');
    for (const ref of refs) seen.add(ref?.path);
    return refs;
  });
}

async function createBook({ id, name, seed, exportedAt = new Date().toISOString() }) {
  const store = createStore({ backend: createMemoryBackend(seed) });
  await store.init();
  if (!seed.collections) ensureDefaults(store);
  return { id, name, store, exportedAt };
}

export function validBookName(name) {
  return typeof name === 'string' && name === name.trim() && name.length > 0 && name.length <= 80;
}

export function newBook(name, currency) {
  if (!validBookName(name) || !BOOK_CURRENCIES.includes(currency)) throw Error('Enter a book name and currency.');
  return createBook({ id: newId(), name, seed: { settings: { currency, onboarded: true } } });
}

export async function openPortfolio(doc, codec) {
  let records, activeId;
  if (doc?.format === PORTFOLIO_FORMAT) {
    if (!Array.isArray(doc.books) || doc.books.length === 0) throw Error('The portfolio has no books.');
    const ids = new Set();
    records = doc.books.map(record => {
      if (typeof record?.id !== 'string' || !ID.test(record.id) || ids.has(record.id) || !validBookName(record.name)) {
        throw Error('Invalid portfolio book name or identifier.');
      }
      ids.add(record.id);
      if (!BOOK_CURRENCIES.includes(record.backup?.settings?.currency)) throw Error('Invalid book currency.');
      return {
        id: record.id, name: record.name, seed: seedFrom(record.backup),
        exportedAt: record.backup.exportedAt ?? undefined,
      };
    });
    activeId = doc.activeBookId;
    if (!ids.has(activeId)) throw Error('The active book is missing from the portfolio.');
  } else {
    activeId = MAIN_BOOK;
    records = [{
      id: MAIN_BOOK, name: 'Main book', seed: doc ? seedFrom(doc) : {},
      exportedAt: doc?.exportedAt ?? undefined,
    }];
  }
  const refs = portfolioReferences(records.map(record => record.seed.collections ?? {}));
  const blobs = doc ? codec.unpack(refs, doc.files) : new Map();
  return { books: await Promise.all(records.map(createBook)), activeId, blobs };
}

export async function savePortfolio(books, activeBookId, codec, readFile) {
  // The same book edition must send the same payload after an unconfirmed save.
  const payloads = books.map(({ id, name, store, exportedAt }) => ({
    id, name, backup: structuredClone(exportBackup(store, { now: exportedAt })),
  }));
  const refs = portfolioReferences(payloads.map(book => book.backup.collections));
  const files = await codec.pack(refs, readFile);
  const [primary] = payloads;
  if (payloads.length === 1 && primary.id === MAIN_BOOK && primary.name === 'Main book') {
    return { ...primary.backup, format: BACKUP_FORMAT, files };
  }
  return { format: PORTFOLIO_FORMAT, activeBookId, books: payloads, files };
}
