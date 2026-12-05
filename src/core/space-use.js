export const SPACE_USES = {
  rental: 'Rental unit',
  'owner-occupied': 'Owner-occupied',
  shared: 'Shared area',
};

export const spaceUse = unit => unit?.rights?.use ?? 'rental';
export const isRental = unit => spaceUse(unit) === 'rental';

export function spaceOwnerIds(property, rights = {}) {
  return rights.ownerId ? [rights.ownerId] : (property.owners ?? []).map(owner => owner.ownerId);
}

export function validSpaceRights(rights) {
  if (rights === undefined) return true;
  return Boolean(rights && Object.hasOwn(SPACE_USES, rights.use)
    && ['ownerId', 'occupantOwnerId', 'sharedWith', 'maintainedBy', 'governedBy', 'recordReference']
      .every(key => rights[key] === undefined || typeof rights[key] === 'string')
    && (rights.use !== 'owner-occupied' || rights.occupantOwnerId?.trim())
    && (rights.use !== 'shared' || rights.sharedWith?.trim()));
}
