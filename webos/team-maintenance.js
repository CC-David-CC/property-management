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

export async function installTeamMaintenance(studio, context, signal, projectStore, accountingStore) {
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
      const {businesses,assignments,rentPosting,vendorPosting} = await request('work-list');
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
          const membership=await request('worker-membership',{business:team.value,worker:worker.value.trim(),active});
          message.textContent = membership.invited ? 'Invitation sent. The worker can accept in My businesses.' :
            active ? 'Worker added.' : 'Worker removed from this business.';
        };
        body.append(button('Add worker',() => membership(true)), button('Remove worker',() => membership(false)));
        const binding = studio.inspect();
        if ((binding.path || binding.project) && binding.acceptedRevision && !binding.dirty) {
          if (rentPosting) {
            body.append(element('h3','Accounting'),button('Configure rent postings',() => configurePostings(binding,team.value,'rent')),
              button('Rent posting status',() => postingStatus(binding,team.value,'rent')));
          }
          if (vendorPosting) {
            body.append(button('Configure vendor postings',() => configurePostings(binding,team.value,'vendor')),
              button('Vendor posting status',() => postingStatus(binding,team.value,'vendor')));
          }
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
      if (visible.path !== binding.path || visible.project !== binding.project ||
          visible.acceptedRevision !== binding.acceptedRevision || visible.dirty) {
        throw Error('Reopen your saved project.');
      }
    }

    function sourceSelector(binding) {
      return binding.project ? {project:binding.project} : {path:binding.path};
    }

    async function readProject(binding) {
      checkBinding(binding);
      const file = binding.project
        ? await projectStore.open(context.files,binding.project,binding.acceptedRevision)
        : await context.files.read(binding.path);
      current();
      checkBinding(binding);
      if (file.acceptedRevision !== binding.acceptedRevision) {
        throw Object.assign(Error('The saved project changed.'),{status:409});
      }
      return JSON.parse(new TextDecoder('utf-8',{fatal:true}).decode(file.data));
    }

    async function postingStatus(binding,business,family) {
      checkBinding(binding);
      const operation = binding.project ? family+'-app-status' : family+'-status';
      const {routes} = await request(operation,{business,...sourceSelector(binding)});
      body.replaceChildren(element('h3',family==='rent'?'Rent posting status':'Vendor posting status'));
      if (!routes.length) body.append(element('p','No '+family+' posting route is configured for this project.'));
      for (const row of routes) {
        body.append(element('p',row.book+' → '+row.destinationBook+' · '+row.posted+' posted · '+row.pending+' pending'));
        if (row.issue) body.append(element('p',row.issue));
      }
      body.append(button('Refresh status',() => postingStatus(binding,business,family)),button('Back',list));
    }

    async function configurePostings(binding,business,family) {
      const vendor=family==='vendor';
      checkBinding(binding);
      const projectSelect = element('select');
      projectSelect.add(new Option('Choose a saved project',''));
      projectSelect.add(new Option('Open from My files','files'));
      const destination = element('input');
      destination.placeholder='Accounting.accountingbook';
      const fileField = field('Accounting file in My files',destination);
      let page;
      const loadMore = button('Load more Accounting projects',()=>loadProjects(page.next));
      async function loadProjects(after) {
        page = await accountingStore.list(context.files,after);
        current();
        checkBinding(binding);
        for (const project of page.projects) projectSelect.add(new Option(project.title,project.id));
        loadMore.hidden=page.next===null;
      }
      await loadProjects(null);
      if (!page.projects.length) projectSelect.value='files';
      const showFile = () => { fileField.hidden=projectSelect.value!=='files'; };
      projectSelect.onchange=showFile;
      showFile();
      body.replaceChildren(element('h3','Configure '+family+' postings'),
        field('Saved Accounting project',projectSelect),loadMore,fileField,
        button('Choose books and accounts',async () => {
          const selected=projectSelect.value;
          if (!selected) throw Error('Choose a saved Accounting project.');
          const path=selected==='files' ? destination.value.trim() : null;
          if (path!==null && !path.toLowerCase().endsWith('.accountingbook')) throw Error('Choose an Accounting file in My files.');
          const property=await readProject(binding);
          const target=path===null ? await accountingStore.open(context.files,selected,null) : await context.files.read(path);
          const targetChoice=path===null ? {project:selected} : path;
          current();
          checkBinding(binding);
          const accounting=JSON.parse(new TextDecoder('utf-8',{fatal:true}).decode(target.data));
          if (accounting.app!=='accounting') throw Error('Choose an Accounting project.');
          const rentalBooks=property.format==='property-management-portfolio' ? property.books : [{id:'main',name:'Main book',backup:property}];
          const ledgerBooks=[{profile:accounting.location,document:accounting},...(accounting.books ?? [])];
          const sourceBook=element('select'),targetBook=element('select'),accounts=element('section'),domain=element('input');
          domain.maxLength=120;
          rentalBooks.forEach((book,i) => sourceBook.add(new Option(book.name,String(i))));
          ledgerBooks.forEach((book,i) => targetBook.add(new Option(book.profile?.name ?? 'Main book',String(i))));
          function accountsForBooks() {
            const rental=rentalBooks[Number(sourceBook.value)].backup;
            const ledger=ledgerBooks[Number(targetBook.value)].document.backup;
            accounts.replaceChildren();
            if ((rental.settings.currency ?? 'USD')!==(ledger.settings.currency ?? 'USD')) {
              accounts.append(element('p','Choose books with the same currency.'));
              return;
            }
            const chart=ledger.collections.accounts.filter(a => a.active!==false);
            for (const account of rental.collections.accounts.filter(a => a.active!==false)) {
              const select=element('select');
              select.dataset.sourceAccount=account.id;
              select.add(new Option('Unmapped',''));
              chart.forEach(a => select.add(new Option(a.name,a.id)));
              accounts.append(field(account.name,select),element('br'));
            }
          }
          sourceBook.onchange=targetBook.onchange=accountsForBooks;
          body.replaceChildren(element('h3',vendor?'Vendor posting accounts':'Rent posting accounts'),field('Property book',sourceBook),field('Accounting book',targetBook),
            element('p',vendor?'Map accounts payable, the payment bank and the accounts used for bill items. New bills and payments post after setup. Confirm the destination already includes any opening payables.':'Map receivables, rent, and the accounts for security deposits and refunds. Posting begins with the next saved transaction.'),
            accounts,field('Shared bank reference domain (optional)',domain),button('Start '+family+' posting',async () => {
              checkBinding(binding);
              const mapping=Object.fromEntries([...accounts.querySelectorAll('select')].filter(sel => sel.value)
                .map(sel => [sel.dataset.sourceAccount,sel.value]));
              if (!Object.keys(mapping).length) throw Error('Map the rental accounts used for posting.');
              const operation=binding.project ? family+'-app-route' : family+'-route';
              await request(operation,{business,...sourceSelector(binding),revision:binding.acceptedRevision,book:rentalBooks[Number(sourceBook.value)].id,
                destination:targetChoice,destinationRevision:target.acceptedRevision,destinationBook:ledgerBooks[Number(targetBook.value)].profile?.id ?? '@primary',
                accounts:mapping,referenceDomain:domain.value.trim() || null});
              await postingStatus(binding,business,family);
            }),button('Back',list));
          accountsForBooks();
        }),button('Back',list));
    }

    async function choose(binding, business, worker) {
      if (!worker) throw Error('Enter the worker account ID first.');
      const doc = await readProject(binding);
      const books = doc.format === 'property-management-portfolio' ? doc.books : [{id:'main',name:'Main book',backup:doc}];
      const jobs = books.flatMap(book => (book.backup.collections.workOrders ?? []).map(job => ({book,job})));
      body.replaceChildren(element('h3','Assign a work order'));
      if (jobs.length) {
        const select = element('select');
        select.append(...jobs.map(({book,job},i) => new Option(book.name+' · '+job.title+' · '+job.id,String(i))));
        body.append(field('Work order',select),button('Assign work order',async () => {
          const {book,job} = jobs[Number(select.value)];
          checkBinding(binding);
          const operation = binding.project ? 'work-app-assign' : 'work-assign';
          await request(operation,{business,...sourceSelector(binding),revision:binding.acceptedRevision,book:book.id,job:job.id,worker});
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
      if (task.inspection) {
        body.append(element('p', task.inspection.place + ' · ' + task.inspection.date),
          element('p', task.inspection.observation));
      }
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
