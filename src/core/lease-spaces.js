/** The first unit carries the financial entries for the complete agreement. */
export function leaseUnits(lease) {
  return [lease.unitId, ...(lease.additionalUnitIds || [])];
}

export function coversUnit(lease, unitId) {
  return lease.unitId === unitId || !!lease.additionalUnitIds?.includes(unitId);
}

/** Validate references within one book, including nonresident guarantors. */
export function scopeError(lease, units, parties) {
  const additional = lease.additionalUnitIds === undefined ? [] : lease.additionalUnitIds;
  const guarantees = lease.guarantees === undefined ? [] : lease.guarantees;
  if (!Array.isArray(additional) || !Array.isArray(guarantees)) return 'Invalid lease spaces or guarantees.';
  const covered = new Set([lease.unitId]);
  for (const id of additional) {
    if (!units.has(id) || covered.has(id)) return 'Choose a different existing unit for each covered space.';
    covered.add(id);
  }
  const pairs = new Set();
  for (const g of guarantees) {
    if (!g || Object.keys(g).length !== 2 || !parties.has(g.partyId) || !covered.has(g.unitId)) {
      return 'Each guarantee needs a named party and a space covered by this lease.';
    }
    const key = JSON.stringify([g.partyId, g.unitId]);
    if (pairs.has(key)) return 'This party already guarantees that space.';
    pairs.add(key);
  }
  return '';
}
