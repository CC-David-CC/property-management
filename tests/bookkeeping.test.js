import { describe, it, expect } from 'vitest';
import { ACC } from '../src/core/accounts.js';
import { createStore } from '../src/core/store.js';
import { createMemoryBackend } from '../src/core/backend.js';
import { startBookkeeping } from '../src/bookkeeping.js';
import { propertyCalendar } from '../src/core/dates.js';
import { occupancyStats } from '../src/core/counts.js';

const lease = { id: 'L1', propertyId: 'P1', unitId: 'U1', type: 'fixed', start: '2026-10-01', end: '2027-09-30', recurring: [{ id: 'r', accountId: ACC.rent, amount: 100000, day: 1, start: '2026-10-01', postedThrough: null }], lateFee: { enabled: false } };
const tick = () => new Promise((r) => setTimeout(r, 0));

describe('automatic posting', () => {
  it('posts as soon as it is turned back on, not the next day', async () => {
    const store = createStore({ backend: createMemoryBackend({ collections: { leases: [lease] } }), flushDelay: 0, timeoutMs: 0 });
    await store.init();
    store.saveSettings({ accounting: { autoPost: false } });
    const posted = [];
    const stop = startBookkeeping(store, { today: () => '2026-10-12', onPosted: (n) => posted.push(n) });
    try {
      await tick();
      expect(store.all('transactions').filter((t) => t.kind === 'charge')).toHaveLength(0);
      store.saveSettings({ accounting: { autoPost: true } });
      await tick();
      expect(store.all('transactions').filter((t) => t.kind === 'charge').map((t) => t.date)).toEqual(['2026-10-01']);
      expect(posted).toEqual([1]);
    } finally {
      stop();
    }
  });

  it('posts once on the local due day at each property and reports occupancy by the same dates', async () => {
    const properties = [
      { id: 'P1', timeZone: 'America/Los_Angeles' },
      { id: 'P2', timeZone: 'Asia/Tokyo' },
    ];
    const units = [{ id: 'U1', propertyId: 'P1' }, { id: 'U2', propertyId: 'P2' }];
    const leases = [lease, { ...lease, id: 'L2', propertyId: 'P2', unitId: 'U2' }];
    const store = createStore({ backend: createMemoryBackend({ collections: { properties, units, leases } }), flushDelay: 0 });
    await store.init();
    const day = '2026-10-01';
    let clock = new Date('2026-10-01T06:30:00Z');
    const stop = startBookkeeping(store, { today: () => day, now: () => clock });
    const posted = () => store.all('transactions').map(t => [t.leaseId, t.date]).sort();
    const occupied = () => occupancyStats(store, day, propertyCalendar(properties, day, clock).forProperty).occupied;
    try {
      expect(posted()).toEqual([['L2', day]]);
      expect(occupied()).toBe(1);
      clock = new Date('2026-10-01T08:30:00Z');
      store.patch('properties', 'P1', { name: 'West' });
      await tick();
      expect(posted()).toEqual([['L1', day], ['L2', day]]);
      expect(occupied()).toBe(2);
      store.patch('properties', 'P1', { name: 'West edited' });
      await tick();
      expect(posted()).toEqual([['L1', day], ['L2', day]]);
    } finally {
      stop();
    }
  });
});
