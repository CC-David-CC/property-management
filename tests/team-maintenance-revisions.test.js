// @vitest-environment jsdom
import {afterEach, beforeAll, expect, it, vi} from 'vitest';
import {installTeamMaintenance} from '../webos/team-maintenance.js';

beforeAll(() => {
  HTMLDialogElement.prototype.showModal ??= function () { this.open = true; };
});
afterEach(() => document.body.replaceChildren());

async function setup() {
  const root = document.createElement('div');
  root.innerHTML = '<div class="binary-studio-tools"></div>';
  document.body.append(root);
  const binding = {path:'Rentals.propertymgmt', acceptedRevision:'item.1', dirty:false};
  const listing = {businesses:[{id:'team', role:'manager', name:'Vale'}], assignments:[]};
  const request = vi.fn(async () => listing);
  const read = vi.fn(async () => ({
    acceptedRevision:'item.1', data:new TextEncoder().encode(JSON.stringify({
      collections:{workOrders:[{id:'repair', title:'Drain'}]}
    }))
  }));
  const studio = {element:root, inspect:() => ({...binding})};
  await installTeamMaintenance(studio, {valid:() => true, files:{request,read}}, new AbortController().signal);
  async function click(label) {
    const button = await vi.waitFor(() => {
      const found = [...root.querySelectorAll('button')].find(node => node.textContent === label);
      expect(found).toBeDefined();
      return found;
    });
    button.click();
    await vi.waitFor(() => expect(root.querySelector('section')?.inert).toBe(false));
  }
  await click('Team maintenance');
  const workerField = [...root.querySelectorAll('label')].find(node => node.textContent.includes('Worker account ID'));
  workerField.querySelector('input').value = 'worker';
  const assignments = () => request.mock.calls.filter(([operation]) => operation === 'work-assign');
  return {root, binding, read, click, assignments};
}

it('requires the opened revision before showing assignable work', async () => {
  const app = await setup();
  const response = await app.read();
  app.read.mockResolvedValue({...response, acceptedRevision:'item.2'});
  await app.click('Assign from saved project');
  expect(app.root.querySelector('[role=status]').textContent).toContain('Reopen it');
  expect(app.root.textContent).not.toContain('Drain');
  expect(app.assignments()).toHaveLength(0);
});

it.each(['changed revision','pending edits'])('keeps a changed open project from being assigned (%s)', async change => {
  const app = await setup();
  await app.click('Assign from saved project');
  if (change === 'pending edits') app.binding.dirty = true;
  else app.binding.acceptedRevision = 'item.2';
  await app.click('Assign work order');
  expect(app.root.querySelector('[role=status]').textContent).toContain('Reopen your saved project');
  expect(app.assignments()).toHaveLength(0);
});

it('sends the revision reviewed by the manager with the assignment', async () => {
  const app = await setup();
  await app.click('Assign from saved project');
  await app.click('Assign work order');
  expect(app.assignments()).toEqual([['work-assign', {
    resource:'property-management', business:'team', path:app.binding.path,
    revision:'item.1', book:'main', job:'repair', worker:'worker'
  }]]);
});
