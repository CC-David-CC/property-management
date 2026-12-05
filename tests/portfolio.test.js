import { describe, expect, it } from 'vitest';
import { newBook, openPortfolio, savePortfolio } from '../webos/project.js';
import { summarizeBook } from '../src/core/portfolio.js';
import { buildCharge } from '../src/core/ledger.js';
import { ACC } from '../src/core/accounts.js';
import { rentRoll, vacancy } from '../src/core/reports.js';
import { computeIndex } from '../src/core/ledger.js';
import { formatMoney } from '../src/core/money.js';

const codec = {
  pack: async refs => Object.fromEntries(refs.map(ref => [ref.path, 'fixture'])),
  unpack: (refs, files) => new Map(refs.map(ref => [ref.path, files[ref.path]])),
};

function addLease(book, name, zone, amount) {
  book.store.put('properties', { id: 'house', name, timeZone: zone });
  book.store.put('units', { id: 'unit', name: 'Home', propertyId: 'house' });
  const lease = { id: 'lease', unitId: 'unit', propertyId: 'house', start: '2028-02-29', type: 'at-will' };
  book.store.put('leases', lease);
  book.store.put('transactions', buildCharge({
    id: 'rent', lease, date: '2028-02-29', items: [{ accountId: ACC.rent, amount }],
  }));
}

describe('property portfolios', () => {
  it('retains mixed property use in the saved portfolio without counting it as vacant rentals', async () => {
    const { books, activeId } = await openPortfolio(null, codec);
    const store = books[0].store;
    addLease(books[0], 'West', 'America/Los_Angeles', 100000);
    store.patch('properties', 'house', { parcelReference: 'Register 8 / Lot 4', owners: [{ ownerId: 'owner', pct: 100 }] });
    store.put('owners', { id: 'owner', name: 'Landholder' });
    store.put('units', { id: 'office', name: 'Shop office', propertyId: 'house', rights: {
      use: 'owner-occupied', occupantOwnerId: 'owner', governedBy: 'Landholder',
    } });
    store.put('units', { id: 'stairs', name: 'Stairs', propertyId: 'house', rights: {
      use: 'shared', sharedWith: 'Tenants and owner', maintainedBy: 'Caretaker', governedBy: 'Building association',
      recordReference: 'Access schedule 1',
    } });
    const serialized = await savePortfolio(books, activeId, codec);
    const reopened = (await openPortfolio(serialized, codec)).books[0];
    expect(reopened.store.get('properties', 'house').parcelReference).toBe('Register 8 / Lot 4');
    expect(reopened.store.get('units', 'stairs').rights).toMatchObject({
      sharedWith: 'Tenants and owner', maintainedBy: 'Caretaker', recordReference: 'Access schedule 1',
    });
    const now = new Date('2028-03-01T16:00:00Z');
    expect(summarizeBook(reopened, now).rows[0]).toMatchObject({ units: 1, occupied: 1 });
    const environment = { today: '2028-03-01', ledger: computeIndex(reopened.store.all('transactions')) };
    expect(rentRoll(reopened.store, {}, environment).rows.map(row => row.unitId)).toEqual(['unit']);
    expect(vacancy(reopened.store, {}, environment).rows).toEqual([]);
    delete serialized.collections.units.find(unit => unit.id === 'stairs').rights.sharedWith;
    await expect(openPortfolio(serialized, codec)).rejects.toThrow('invalid use register entry');
  });

  it('initializes the default chart before the host watches a new book for edits', async () => {
    const {books}=await openPortfolio(null,codec);
    expect(books[0].store.get('accounts',ACC.rent)).toBeDefined();
    const next=await newBook('Japan','JPY');
    expect(next.store.get('accounts',ACC.rent)).toBeDefined();
  });

  it('preserves a flat project until a second currency book is added', async () => {
    const { books, activeId } = await openPortfolio(null, codec);
    addLease(books[0], 'West', 'America/Los_Angeles', 100000);
    const flat = await savePortfolio(books, activeId, codec);
    expect(flat).toMatchObject({ format: 'property-management-backup', settings: { currency: 'USD' } });
    const reopened = await openPortfolio(flat, codec);
    const asia = await newBook('Japan', 'JPY');
    addLease(asia, 'East', 'Asia/Tokyo', 9000000);
    const portfolio = await savePortfolio([...reopened.books, asia], asia.id, codec);
    const roundTrip = await openPortfolio(portfolio, codec);
    expect(roundTrip.activeId).toEqual(asia.id);
    expect(roundTrip.books.map(book => book.store.get('properties', 'house').name)).toEqual(['West', 'East']);
    const at = new Date('2028-02-29T06:00:00Z');
    const reports = roundTrip.books.map(book => summarizeBook(book, at));
    expect(reports).toMatchObject([
      { currency: 'USD', rows: [{ date: '2028-02-28', occupied: 0, balance: 0 }] },
      { currency: 'JPY', rows: [{ date: '2028-02-29', occupied: 1, balance: 9000000 }] },
    ]);
    expect(formatMoney(9000025, 'JPY', 'en-US')).toBe('¥90,000.25');
  });

  it('rejects a damaged inactive book before opening the portfolio', async () => {
    const { books } = await openPortfolio(null, codec);
    const europe = await newBook('Europe', 'EUR');
    addLease(europe, 'East', 'Europe/Paris', 120000);
    const portfolio = await savePortfolio([...books, europe], books[0].id, codec);
    portfolio.books[1].backup.collections['tx.2028-02'][0].lines = [];
    await expect(openPortfolio(portfolio, codec)).rejects.toThrow('invalid date, month, or posting');
  });

  it('keeps backup timestamps stable on save retries and reopening', async () => {
    const opened = await openPortfolio(null, codec);
    const original = await savePortfolio(opened.books, opened.activeId, codec);
    original.exportedAt = '2027-06-01T12:00:00.000Z';
    const { books, activeId } = await openPortfolio(original, codec);
    const other = await newBook('Japan', 'JPY');
    const first = await savePortfolio([...books, other], activeId, codec);
    const retry = await savePortfolio([...books, other], activeId, codec);
    expect(first.books[0].backup.exportedAt).toBe(original.exportedAt);
    expect(retry).toEqual(first);
    const reopened = await openPortfolio(first, codec);
    expect(await savePortfolio(reopened.books, reopened.activeId, codec)).toEqual(first);
  });
});
