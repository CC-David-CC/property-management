import { app, lookup } from '../../app.js';
import { h } from '../../ui/dom.js';
import { field, select } from '../../ui/components.js';
import { personName } from '../../core/format.js';
import { scopeError } from '../../core/lease-spaces.js';

export function leaseSpaceFields(base, primary, changed, availableSpace = () => true) {
  const extraRows = h('div.stack');
  const guaranteeRows = h('div.stack');
  const additional = [];
  const guarantees = [];
  const units = app.store.all('units').filter(availableSpace);
  const parties = app.store.all('tenants');
  const option = id => ({ value: id, label: lookup.unitLabel(id) });
  const button = (label, handler) => h('button.btn.sm', { type: 'button', onClick: handler }, label);

  function fields() {
    return {
      additionalUnitIds: additional.map(input => input.value),
      guarantees: guarantees.map(row => ({ partyId: row.party.value, unitId: row.space.value })),
    };
  }

  function refreshSpaces() {
    const covered = new Set([primary(), ...additional.map(input => input.value)].filter(Boolean));
    for (const { space } of guarantees) {
      const previous = space.value;
      const options = [h('option', { value: '' }, 'Choose a covered space')];
      for (const id of covered) options.push(h('option', { value: id }, lookup.unitLabel(id)));
      if (previous && !covered.has(previous)) {
        options.push(h('option', { value: previous }, lookup.unitLabel(previous) + ' (outside this lease)'));
      }
      space.replaceChildren(...options);
      space.value = previous;
    }
  }

  function addSpace(id = '') {
    const input = select({ name: 'additionalUnitId', value: id, options: [
      { value: '', label: 'Choose a unit' }, ...units.map(unit => option(unit.id)),
    ] });
    additional.push(input);
    input.addEventListener('change', () => { refreshSpaces(); changed(); });
    const row = h('div.row', field('Additional covered space', input), button('Remove space', () => {
      additional.splice(additional.indexOf(input), 1);
      row.remove();
      refreshSpaces();
      changed();
    }));
    extraRows.append(row);
    refreshSpaces();
    return input;
  }

  function addGuarantee(value = {}) {
    const party = select({ name: 'guarantorId', value: value.partyId, options: [
      { value: '', label: 'Choose a person' }, ...parties.map(p => ({ value: p.id, label: personName(p) })),
    ] });
    const space = select({ name: 'guaranteedUnitId', options: [] });
    const entry = { party, space };
    guarantees.push(entry);
    refreshSpaces();
    space.value = value.unitId || '';
    const row = h('div.form-grid', field('Guarantor', party), field('Guaranteed space', space), button('Remove guarantee', () => {
      guarantees.splice(guarantees.indexOf(entry), 1);
      row.remove();
      changed();
    }));
    row.addEventListener('change', changed);
    guaranteeRows.append(row);
    return party;
  }

  for (const id of base.additionalUnitIds || []) addSpace(id);
  for (const guarantee of base.guarantees || []) addGuarantee(guarantee);
  return {
    node: h('div.stack', extraRows, h('div.row', button('Add covered space', () => { addSpace().focus(); changed(); })),
      guaranteeRows, h('div.row', button('Add guarantee', () => { addGuarantee().focus(); changed(); }))),
    refreshSpaces, fields,
    error: () => scopeError({ unitId: primary(), ...fields() }, new Set(units.map(u => u.id)), new Set(parties.map(p => p.id))),
  };
}
