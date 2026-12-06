import { describe, expect, it } from 'vitest';
import { BACKUP_FORMAT, BACKUP_VERSION, validateBackup } from '../src/core/backup.js';

const balanced = [
  { accountId: 'cash', amount: 11000 },
  { accountId: 'rent', amount: -11000 },
];
const transaction = { id: 'posting-1', date: '2028-02-29', lines: balanced };

function validate(change = {}, collection = 'tx.2028-02') {
  return validateBackup({
    format: BACKUP_FORMAT,
    version: BACKUP_VERSION,
    collections: { [collection]: [{ ...transaction, ...change }] },
  });
}

describe('ledger backups', () => {
  it('accepts balanced postings on leap day, including voided postings and logical collections', () => {
    expect(validate().byCollection.transactions).toEqual([transaction]);
    expect(validate({ voided: true }, 'transactions').ok).toBe(true);
  });

  it.each([
    { date: '2028-02-31' },
    { date: '2027-02-29' },
    { date: '2028-02-29T12:00:00Z' },
    { dueDate: '2028-02-31' },
    { lines: [] },
    { lines: [null, balanced[1]] },
    { lines: [balanced[0], { accountId: 'rent', amount: '-11000' }] },
    { lines: [balanced[0], { accountId: 'rent', amount: -11000.25 }] },
    { lines: [balanced[0], { accountId: 'rent', amount: -10000 }] },
  ])('rejects a damaged posting %#', (change) => {
    expect(validate(change)).toMatchObject({ ok: false, error: expect.stringContaining('posting-1') });
  });

  it('rejects a posting in the wrong saved month', () => {
    expect(validate({}, 'tx.2028-03').ok).toBe(false);
  });
});

describe('property coordinates', () => {
  function properties(...records) {
    return validateBackup({format: BACKUP_FORMAT, version: BACKUP_VERSION, collections: {properties: records}});
  }

  it('preserves a complete pair and accepts older properties without coordinates', () => {
    const legacy = {id: 'unmapped'};
    const mapped = {id: 'mapped', coordinates: {latitude: 0, longitude: -180}};
    expect(properties(legacy, mapped).byCollection.properties).toEqual([legacy, mapped]);
  });

  it.each([
    {latitude: 33},
    {latitude: 91, longitude: 0},
    {latitude: 0, longitude: -181},
    {latitude: '33', longitude: 0},
    {latitude: 33, longitude: 0, altitude: 2},
  ])('rejects a damaged point %#', coordinates => {
    expect(properties({id: 'site', coordinates})).toMatchObject({
      ok: false, error: expect.stringContaining('invalid coordinates'),
    });
  });
});
