function element(tag, caption) {
  const node = document.createElement(tag);
  if (caption !== undefined) node.textContent = caption;
  return node;
}

function field(caption, input) {
  const row = element('div');
  row.className = 'assessment-field';
  const label = element('label', caption);
  input.id = 'assessment-' + crypto.randomUUID();
  label.htmlFor = input.id;
  row.append(label, input);
  return row;
}

function choices(items) {
  const node = element('select');
  node.add(new Option('Choose an option', ''));
  for (const item of items) node.add(new Option(item.name, item.id));
  if (items.length === 1) node.selectedIndex = 1;
  node.required = true;
  return node;
}

function input(type = 'text', maxLength = 400) {
  const node = element('input');
  node.type = type;
  node.maxLength = maxLength;
  node.required = true;
  return node;
}

function whole(raw, signed = false) {
  const text = raw.trim();
  if (!/^-?\d+$/.test(text)) throw Error('Enter a whole number.');
  const value = Number(text);
  if (!Number.isSafeInteger(value) || Math.abs(value) > 90_071_992_547_409 || value === 0 || (!signed && value < 0)) {
    throw Error('Enter a whole amount within the allowed range.');
  }
  return value;
}

const format = new Intl.NumberFormat();
const cc = value => format.format(BigInt(value)) + ' CC';
const kinds = [{id:'rate', name:'Property rate'},{id:'fee', name:'Service fee'},{id:'toll', name:'Toll'}];

function facts(rows) {
  const list = element('dl');
  for (const [label, value] of rows) list.append(element('dt', label), element('dd', value));
  return list;
}

export function installAssessments(studio, context, signal) {
  const title = 'Town assessments';
  const launcher = element('button', title);
  launcher.type = 'button';
  studio.element.querySelector('.binary-studio-tools').append(launcher);
  launcher.addEventListener('click', open, {signal});

  function open() {
    if (signal.aborted || !context.valid() || studio.element.querySelector('dialog[open]')) return;
    const dialog = element('dialog');
    dialog.className = 'binary-studio-assessments';
    dialog.setAttribute('aria-label', title);
    const header = element('header');
    const top = element('div');
    const status = element('p');
    status.setAttribute('role', 'status');
    const body = element('section');
    const close = element('button', 'Close');
    const dismiss = () => dialog.close();
    close.type = 'button';
    close.onclick = dismiss;
    top.append(element('h2', title), close);
    header.append(top, status);
    dialog.append(header, body);
    studio.element.append(dialog);
    dialog.showModal();
    signal.addEventListener('abort', dismiss, {once:true});
    dialog.addEventListener('close', () => {
      signal.removeEventListener('abort', dismiss);
      dialog.remove();
      if (!signal.aborted) launcher.focus();
    }, {once:true});

    const submissions = new Map();
    function active() {
      if (!dialog.open || signal.aborted || !context.valid()) throw new DOMException('Account session ended.', 'AbortError');
    }
    async function request(operation, fields = {}, nonce) {
      active();
      const key = JSON.stringify([operation, fields]);
      if (nonce) {
        if (!submissions.has(key)) submissions.set(key, crypto.randomUUID());
        fields = {...fields, [nonce]:submissions.get(key)};
      }
      const result = await context.files.request('assessment-' + operation, {resource:'invoicing', ...fields});
      active();
      if (nonce) submissions.delete(key);
      return result;
    }

    async function run(action) {
      if (body.inert || !dialog.open) return;
      body.inert = true;
      status.textContent = '';
      try { status.textContent = await action() ?? ''; }
      catch (error) { if (dialog.open && error.name !== 'AbortError') status.textContent = error.message; }
      finally { body.inert = false; }
    }
    function button(caption, action) {
      const node = element('button', caption);
      node.type = 'button';
      node.onclick = () => void run(action);
      return node;
    }
    function form(caption, children, submit) {
      const node = element('form');
      const control = element('button', caption);
      control.type = 'submit';
      node.append(...children, control);
      node.onsubmit = event => { event.preventDefault(); void run(submit); };
      return node;
    }

    async function list() {
      const result = await request('list');
      body.replaceChildren();
      dialog.scrollTop = 0;
      if (result.towns.length) {
        const town = choices(result.towns);
        body.append(form('Prepare assessment', [field('Town', town)], () => start(town.value)));
      }
      for (const row of result.assessments) {
        const card = element('article');
        card.append(element('h3', row.basis), element('p', `${row.town} · ${row.place}`),
          element('p', `${row.starts} to ${row.ends} · ${row.voided ? 'Voided' : row.issued ? row.number : 'Preparation'}`),
          button('Open assessment', () => show(row.id)));
        body.append(card);
      }
      if (!result.assessments.length) body.append(element('p', 'No assessments are available to your account.'));
    }

    async function start(town) {
      const saved = studio.inspect();
      if (!saved.project || !saved.acceptedRevision || saved.dirty) {
        throw Error('Open the town Property Management project and save any pending edits.');
      }
      const source = {town, project:saved.project, revision:saved.acceptedRevision};
      const {places, persons} = await request('sources', source);
      body.replaceChildren(button('Back to assessments', list));
      if (!places.length || !persons.length) {
        body.append(element('p', 'Register a property or facility and confirm a resident or customer in My businesses.'));
        return;
      }
      const property = choices(places.map((place, index) => ({id:String(index), name:place.name})));
      const person = choices(persons);
      const kind = choices(kinds);
      const basis = input();
      const quantity = input('text', 14);
      const rate = input('text', 14);
      quantity.inputMode = rate.inputMode = 'numeric';
      const starts = input('date');
      const ends = input('date');
      const due = input('date');
      body.append(form('Save assessment', [field('Property or facility', property), field('Liable WebOS account', person),
        field('Assessment type', kind), field('Assessment basis', basis), field('Quantity', quantity), field('Rate in whole CC', rate),
        field('Period starts', starts), field('Period ends', ends), field('Payment due', due)], async () => {
        const {book, property:id, unit} = places[Number(property.value)];
        const result = await request('create', {...source, book, property:id, unit, liable:person.value, kind:kind.value,
          basis:basis.value.trim(), quantity:whole(quantity.value), rate:whole(rate.value), starts:starts.value, ends:ends.value, due:due.value}, 'target');
        await show(result.id);
        return 'Assessment saved.';
      }));
    }

    function adjustments(doc) {
      const area = element('article');
      area.append(element('h3', 'Adjustments'));
      for (const item of doc.adjustments) area.append(element('p', `${cc(item.amount)} · ${item.reason} · ${item.by}`));
      if (doc.canAdjust) {
        const amount = input('text', 15);
        amount.inputMode = 'text';
        const reason = input();
        area.append(form('Record adjustment', [field('Signed adjustment in CC', amount), field('Adjustment reason', reason)], async () => {
          await request('adjust', {target:doc.id, amount:whole(amount.value, true), reason:reason.value.trim()}, 'requestId');
          await show(doc.id);
          return 'Assessment adjustment recorded.';
        }));
      }
      return area;
    }

    function paymentInstructions(doc) {
      const posted = doc.payments.filter(row => !row.credited).reduce((sum, row) => sum + BigInt(row.principal), 0n);
      const stillToSend = BigInt(doc.remaining) - posted;
      if (stillToSend <= 0n) return element('p','The town received your transfer. Its collector is applying the payment.');
      const panel = element('article');
      panel.append(element('h3', 'Pay in Ledger'),
        element('p', 'In Ledger, open Organization wallets and choose Pay an organization from my wallet.'),
        facts([['Town wallet reference',doc.business],['Shared payment purpose',doc.transferPurpose],
          ['Principal still to send',cc(stillToSend)],['Current transfer fee',cc(doc.transferFee)]]),
        button('Copy town wallet reference', async () => { await navigator.clipboard.writeText(doc.business); return 'Town wallet reference copied.'; }),
        button('Copy shared payment purpose', async () => { await navigator.clipboard.writeText(doc.transferPurpose); return 'Payment purpose copied.'; }));
      return panel;
    }

    async function show(target) {
      const doc = await request('open', {target});
      const assessment = kinds.find(item => item.id === doc.kind);
      body.replaceChildren(button('Back to assessments', list), element('h3',doc.basis),
        element('p',`${doc.town} · ${doc.place} · ${assessment.name}`),
        facts([['Liable account',doc.liableName ?? doc.liable], ['Assessment period',`${doc.starts} to ${doc.ends}`],
          ['Payment due',doc.due], ['Quantity',doc.quantity], ['Rate per unit',cc(doc.rate)], ['Assessment total',cc(doc.total)],
          ['Amount credited',cc(doc.credited)], ['Outstanding balance',cc(doc.remaining)]]));
      dialog.scrollTop = 0;
      if (doc.number) body.append(element('p',`Invoice ${doc.number} · ${doc.voided ? 'Voided' : doc.issued ? 'Issued' : 'Draft'}`));
      if (doc.canAdjust || doc.adjustments.length) body.append(adjustments(doc));
      if (doc.canBill && !doc.books.length) {
        body.append(element('p', 'Connect a town invoice book to a CodiCoin ledger book through Accounting posting in Invoicing.'));
      } else if (doc.books.length) {
        const book = choices(doc.books);
        body.append(form('Create invoice draft', [field('Town invoice book connected to CC Accounting',book)], async () => {
          const chosen = doc.books.find(item => item.id === book.value);
          const receipt = await request('draft', {target, project:chosen.id, revision:chosen.revision});
          await show(target);
          return `Draft ${receipt.number} saved. Open it in Invoicing, mark it sent and save the book.`;
        }));
      }
      if (doc.isLiable && doc.issued && !doc.voided && BigInt(doc.remaining) > 0n) body.append(paymentInstructions(doc));
      for (const payment of doc.payments) {
        const card = element('article');
        card.append(element('h3', payment.credited ? 'Applied payment' : 'Posted transfer awaiting application'),
          facts([['Principal',cc(payment.principal)],['Payer’s transfer fee',cc(payment.fee)],['Ledger reference',payment.reference]]));
        if (payment.accountingRevision) card.append(element('p','Accounting revision ' + payment.accountingRevision));
        if (doc.canCollect && !payment.credited) card.append(button('Credit transfer principal', async () => {
          await request('collect', {target, reference:payment.reference});
          await show(target);
          return 'Transfer principal credited against the assessment.';
        }));
        body.append(card);
      }
      body.append(button('Refresh assessment', () => show(target)));
    }

    void run(list);
  }
}
