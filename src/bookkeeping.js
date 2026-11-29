/**
 * Automatic posting. Once the first load from the cloud has finished (not
 * just the cached snapshot), make sure the chart of accounts exists and
 * post recurring charges and late fees that have come due. Runs again when
 * the day changes, and when automatic posting is turned back on.
 */
import { ensureDefaults } from './core/bootstrap.js';
import { propertyCalendar } from './core/dates.js';
import { postDue } from './core/leases.js';
import { ledgerIndex } from './core/ledger.js';

export function startBookkeeping(store, { today, now = () => new Date(), onPosted = () => {}, every = 10 * 60 * 1000 } = {}) {
  let lastRun = null;
  const run = () => {
    if (!store.state.synced || !store.state.lastSyncedAt || store.state.syncing) return;
    const day = today();
    const calendar = propertyCalendar(store.all('properties'), day, now());
    ensureDefaults(store);
    // Turned off: nothing is marked done, so turning it on posts right away.
    if (store.state.settings.accounting?.autoPost === false) {
      lastRun = null;
      return;
    }
    if (calendar.key === lastRun) return;
    try {
      const n = postDue(store, {
        index: ledgerIndex(store), settings: store.state.settings, today: day,
        todayForLease: lease => calendar.forProperty(lease.propertyId),
      });
      lastRun = calendar.key;
      if (n) onPosted(n);
    } catch (err) {
      console.error('[property-management] posting failed', err);
    }
  };
  run();
  const unsubscribe = store.subscribe((c) => (c.has('sync') || c.has('settings') || c.has('properties')) && run());
  const timer = setInterval(run, every);
  return () => {
    unsubscribe();
    clearInterval(timer);
  };
}
