function element(tag, text) {
  const node = document.createElement(tag);
  if (text !== undefined) node.textContent = text;
  return node;
}

function field(title, control) {
  const label = element('label', title + ' ');
  label.append(control);
  return label;
}

export async function installTeamMaintenance(studio, context, signal) {
  function current() {
    if (signal.aborted || !context.valid()) throw new DOMException('Account session ended.', 'AbortError');
  }
  async function request(operation, values = {}) {
    current();
    const result = await context.files.request(operation, {resource:'property-management', ...values});
    current();
    return result;
  }

  await request('work-list');
  const launch = element('button', 'Team maintenance');
  launch.type = 'button';
  studio.element.querySelector('.binary-studio-tools').append(launch);
  launch.addEventListener('click', () => {
    const dialog = element('dialog');
    const body = element('section');
    const message = element('p');
    const close = element('button','Close');
    close.type = 'button';
    message.setAttribute('role','status');
    dialog.className = 'team-maintenance';
    dialog.setAttribute('aria-label','Team maintenance');
    dialog.style.cssText = 'width:min(34rem,90vw);max-height:85dvh;overflow:auto;overflow-wrap:anywhere';
    dialog.append(element('h2','Team maintenance'), element('p','Your account ID: '+context.owner), body, message, close);
    studio.element.append(dialog);
    dialog.showModal();
    close.onclick = () => dialog.close();
    const end = () => dialog.close();
    signal.addEventListener('abort',end,{once:true});
    dialog.addEventListener('close', () => {
      signal.removeEventListener('abort',end);
      dialog.remove();
      launch.focus();
    }, {once:true});
    let busy = false, selectedTeam;
    async function run(action) {
      if (busy || !dialog.open) return;
      busy = true;
      body.inert = true;
      message.textContent = '';
      try { current(); await action(); }
      catch (error) {
        if (dialog.open && error.name !== 'AbortError') message.textContent = error.status === 409
          ? 'The saved project changed. Reopen it to review the newer revision. Your entry is still here.'
          : error.status === 403 ? 'Access refused. Your entry is still here.' : error.message;
      } finally {
        body.inert = false;
        busy = false;
      }
    }
    function button(label, action) {
      const control = element('button',label);
      control.type = 'button';
      control.onclick = () => void run(action);
      return control;
    }

    async function list() {
      const {businesses,assignments} = await request('work-list');
      body.replaceChildren();
      const name = element('input');
      name.maxLength = 120;
      const newId = crypto.randomUUID();
      body.append(field('New business name',name),button('Create business', async () => {
        await request('business-create',{business:newId,name:name.value.trim()});
        selectedTeam = newId;
        await list();
        message.textContent = 'Business created.';
      }));
      const managed = businesses.filter(b => b.role === 'manager');
      if (managed.length) {
        const team = element('select'), worker = element('input');
        team.append(...managed.map(b => new Option(b.name,b.id)));
        if (managed.some(b => b.id === selectedTeam)) team.value = selectedTeam;
        team.onchange = () => { selectedTeam = team.value; };
        body.append(element('h3','Manage workers'),field('Business',team),field('Worker account ID',worker));
        const membership = async active => {
          await request('worker-membership',{business:team.value,worker:worker.value.trim(),active});
          message.textContent = active ? 'Worker added.' : 'Worker removed from this business.';
        };
        body.append(button('Add worker',() => membership(true)), button('Remove worker',() => membership(false)));
        const binding = studio.inspect();
        if (binding.path && binding.acceptedRevision && !binding.dirty) {
          body.append(button('Assign from saved project',() => choose(binding,team.value,worker.value.trim())));
        }
      }
      body.append(element('h3','My assigned work'));
      for (const row of assignments) {
        body.append(button(row.name+' · '+row.file+' · '+row.job,() => openJob(row)));
      }
      if (!assignments.length) body.append(element('p','No work orders assigned.'));
      body.append(button('Refresh assignments',list));
    }

    function checkBinding(binding) {
      const visible = studio.inspect();
      if (visible.path !== binding.path || visible.acceptedRevision !== binding.acceptedRevision || visible.dirty) {
        throw Error('Reopen your saved project before assigning work.');
      }
    }

    async function choose(binding, business, worker) {
      if (!worker) throw Error('Enter the worker account ID first.');
      checkBinding(binding);
      const path = binding.path;
      const file = await context.files.read(path);
      current();
      checkBinding(binding);
      if (file.acceptedRevision !== binding.acceptedRevision) throw Error('The saved project changed. Reopen it before assigning work.');
      const doc = JSON.parse(new TextDecoder().decode(file.data));
      const books = doc.format === 'property-management-portfolio' ? doc.books : [{id:'main',name:'Main book',backup:doc}];
      const jobs = books.flatMap(book => (book.backup.collections.workOrders ?? []).map(job => ({book,job})));
      body.replaceChildren(element('h3','Assign a work order'));
      if (jobs.length) {
        const select = element('select');
        select.append(...jobs.map(({book,job},i) => new Option(book.name+' · '+job.title+' · '+job.id,String(i))));
        body.append(field('Work order',select),button('Assign work order',async () => {
          const {book,job} = jobs[Number(select.value)];
          checkBinding(binding);
          await request('work-assign',{business,path,revision:binding.acceptedRevision,book:book.id,job:job.id,worker});
          await list();
          message.textContent = 'Work order assigned.';
        }));
      } else body.append(element('p','The saved project has no work orders.'));
      body.append(button('Back to assignments',list));
    }

    async function openJob(row, draft = '') {
      const {business,project,book,job} = row;
      const key = {business,project,book,job};
      const task = await request('work-open',key);
      body.replaceChildren(element('h3',task.title || job),element('p','Status: '+task.status),
        element('p','Accepted revision: '+task.revision));
      if (['assigned','new','waiting','in-progress'].includes(task.status)) {
        const day = element('input');
        day.type = 'date';
        day.value = draft;
        body.append(field('Completion date',day),button('Save completion',async () => {
          if (!day.value) throw Error('Choose the date the work was completed.');
          await request('work-complete',{...key,revision:task.revision,date:day.value});
          await openJob(row);
          message.textContent = 'Completion saved.';
        }),button('Reopen work order',() => openJob(row,day.value)),button('Save private draft to My files',async () => {
          const filename = 'Work order draft '+crypto.randomUUID()+'.txt';
          const note = [row.name,row.file,'Work order: '+job,task.title,'Accepted revision: '+task.revision,'Draft completion date: '+day.value].join('\n');
          await context.files.write(filename,new TextEncoder().encode(note+'\n'));
          current();
          message.textContent = 'Saved '+filename+' to My files.';
        }));
      } else if (task.completedOn) body.append(element('p','Completed on '+task.completedOn));
      body.append(button('Back to assignments',list));
    }
    void run(list);
  }, {signal});
}
