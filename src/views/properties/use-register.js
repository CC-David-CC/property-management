import { app, lookup, occupancyMap } from '../../app.js';
import { downloadText, toCSV } from '../../core/csv.js';
import { displayName, formatAddress } from '../../core/format.js';
import { isRental, spaceOwnerIds, spaceUse, SPACE_USES } from '../../core/space-use.js';
import { dataTable, field, select, textInput } from '../../ui/components.js';
import { h } from '../../ui/dom.js';
import { kvList } from '../common.js';

export function useFields(property, unit) {
  const rights = unit?.rights ?? {};
  const use = select({
    name: 'spaceUse', value: spaceUse(unit),
    options: Object.entries(SPACE_USES).map(([value, label]) => ({ value, label })),
  });
  const owners = [...app.store.all('owners')].sort((a, b) => displayName(a).localeCompare(displayName(b)));
  const owner = select({
    name: 'spaceOwner', value: rights.ownerId || '',
    options: [{ value: '', label: 'Inherit property owners' },
      ...owners.map(person => ({ value: person.id, label: displayName(person) }))],
  });
  const occupant = select({ name: 'occupantOwner', options: [] });
  const occupantField = field('Occupying owner', occupant);
  const shared = textInput({ name: 'sharedWith', value: rights.sharedWith || '', maxlength: 240 });
  const sharedField = field('Who may use this area', shared, { span2: true });
  function update() {
    const ownerIds = spaceOwnerIds(property, { ownerId: owner.value });
    const previous = occupant.value || rights.occupantOwnerId || '';
    occupant.replaceChildren(h('option', { value: '' }, 'Select an owner'), ...owners
      .filter(person => ownerIds.includes(person.id))
      .map(person => h('option', { value: person.id }, displayName(person))));
    occupant.value = ownerIds.includes(previous) ? previous : ownerIds.length === 1 ? ownerIds[0] : '';
    occupantField.hidden = use.value !== 'owner-occupied';
    sharedField.hidden = use.value !== 'shared';
    occupant.required = !occupantField.hidden;
    shared.required = !sharedField.hidden;
  }
  use.addEventListener('change', update);
  owner.addEventListener('change', update);
  update();
  return [
    field('Use of space', use), field('Space owner', owner), occupantField, sharedField,
    field('Maintained by', textInput({ name: 'maintainedBy', value: rights.maintainedBy || '', maxlength: 160 })),
    field('Governed by', textInput({ name: 'governedBy', value: rights.governedBy || '', maxlength: 160 })),
    field('Supporting record reference', textInput({ name: 'recordReference', value: rights.recordReference || '', maxlength: 240 }), {
      hint: 'Enter the agreement or register reference. Attach a copy under the unit’s files.',
      span2: true,
    }),
  ];
}

export function readUseFields(form) {
  const value = name => String(form.get(name) ?? '').trim();
  const use = value('spaceUse');
  return {
    use,
    ownerId: value('spaceOwner'),
    occupantOwnerId: use === 'owner-occupied' ? value('occupantOwner') : '',
    sharedWith: use === 'shared' ? value('sharedWith') : '',
    maintainedBy: value('maintainedBy'),
    governedBy: value('governedBy'),
    recordReference: value('recordReference'),
  };
}

function facts(property, unit, lease) {
  const rights = unit.rights ?? {};
  const use = spaceUse(unit);
  const ownerName = id => {
    const owner = lookup.owner(id);
    return owner ? displayName(owner) : 'Owner unavailable';
  };
  const owners = spaceOwnerIds(property, rights).map(ownerName).join(', ');
  const occupant = lease ? lookup.tenantNames(lease)
    : use === 'owner-occupied' && rights.occupantOwnerId ? ownerName(rights.occupantOwnerId)
    : use === 'shared' ? rights.sharedWith : isRental(unit) ? 'Vacant' : '';
  return [
    ['Use', lease ? 'Leased' : SPACE_USES[use]],
    ['Owner', owners],
    ['Occupant or permitted users', occupant],
    ['Maintained by', rights.maintainedBy],
    ['Governed by', rights.governedBy],
    ['Supporting record', rights.recordReference],
    ['Property lease reference', lease?.id],
  ];
}

export function unitUseCard(property, unit, lease) {
  return h('section.card',
    h('div.card-head', h('h2.grow', 'Use and responsibilities')),
    h('div.card-body', kvList([['Space reference', unit.id], ...facts(property, unit, lease)]
      .map(([label, value]) => [label, value || 'Not recorded']))));
}

export function useRegister(property, units) {
  const occupancy = occupancyMap();
  const rows = [...units].sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true }))
    .map(unit => ({ unit, facts: facts(property, unit, occupancy.get(unit.id)) }));
  if (!rows.length) return h('p.subtle', 'Add units or shared areas to record their use.');
  const headers = rows[0].facts.map(([label]) => label);
  const prefix = ['Space', 'Space reference', 'Property', 'Address', 'Land or parcel reference', 'As of'];
  const asOf = app.today(property.id);
  const summary = [property.name, formatAddress(property.address), property.parcelReference, asOf];
  const open = row => h('a.primary-link', { href: `#/units/${row.unit.id}` }, row.unit.name);
  return h('section.card.list-card',
    h('div.toolbar', h('h2.rn-toolbar-title', 'Use register'), h('div.grow'),
      h('button.btn.sm', { type: 'button', onClick: () => downloadText('property-use-register.csv',
        toCSV([[...prefix, ...headers], ...rows.map(row => [
          row.unit.name, row.unit.id, ...summary, ...row.facts.map(([, value]) => value),
        ])])) }, 'Export use register')),
    h('div.card-body', kvList([
      ['Land or parcel reference', property.parcelReference || 'Not recorded'],
      ['As of', asOf],
    ])),
    dataTable({
      caption: `Use register for ${property.name}`,
      rows,
      columns: [{ id: 'space', label: 'Space', render: open },
        ...headers.map((label,index) => ({ id: `fact-${index}`, label, render: row => row.facts[index][1] || 'Not recorded' }))],
      mobile: row => h('section.mobile-row', h('div.grow', open(row),
        kvList(row.facts.map(([label, value]) => [label, value || 'Not recorded'])))),
    }));
}
