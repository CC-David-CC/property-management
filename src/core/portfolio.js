import { OPEN_WORK_ORDER } from './counts.js';
import { propertyCalendar, today } from './dates.js';
import { computeIndex } from './ledger.js';
import { leaseUnits } from './lease-spaces.js';
import { leaseStatus } from './leases.js';
import { isRental } from './space-use.js';

export function summarizeBook(book, now = new Date()) {
  const { store } = book;
  const currency = store.state.settings.currency;
  const properties = store.all('properties');
  const calendar = propertyCalendar(properties, today(now), now);
  const rows = new Map(properties.map(property => [property.id, {
    property: property.name, country: property.address?.country || '',
    date: calendar.forProperty(property.id), units: 0, occupied: 0,
    balance: 0, deposits: 0, workOrders: 0,
  }]));
  const indexes = new Map();
  const transactions = store.all('transactions');
  function ledgerOn(date) {
    if (!indexes.has(date)) indexes.set(date, computeIndex(transactions.filter(tx => tx.date <= date)));
    return indexes.get(date);
  }
  const occupied = new Set();
  for (const lease of store.all('leases')) {
    const row = rows.get(lease.propertyId);
    if (!row || lease.draft) continue;
    const info = ledgerOn(row.date).lease(lease.id);
    row.balance += Math.max(0, info.balance);
    row.deposits += info.deposits;
    if (leaseStatus(lease, row.date) === 'active') {
      for (const id of leaseUnits(lease)) occupied.add(id);
    }
  }
  for (const unit of store.all('units')) {
    const row = rows.get(unit.propertyId);
    if (!row || !isRental(unit)) continue;
    row.units++;
    if (occupied.has(unit.id)) row.occupied++;
  }
  for (const work of store.all('workOrders')) {
    const row = rows.get(work.propertyId);
    if (row && OPEN_WORK_ORDER.has(work.status)) row.workOrders++;
  }
  return { id: book.id, name: book.name, currency, rows: [...rows.values()] };
}
