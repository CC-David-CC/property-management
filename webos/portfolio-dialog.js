import { summarizeBook } from '../src/core/portfolio.js';
import { BOOK_CURRENCIES, centsToInput, formatMoney } from '../src/core/money.js';
import { downloadText, toCSV } from '../src/core/csv.js';
import { field, select, textInput } from '../src/ui/components.js';
import { formDialog, openDialog } from '../src/ui/dialog.js';
import { h } from '../src/ui/dom.js';

const button = (label, onClick, style = 'btn') => h(`button.${style}`, { type: 'button', onClick }, label);
const columns = ['Property', 'Country', 'Local date', 'Units', 'Occupied', 'Vacant', 'Balances due', 'Deposits held', 'Open work orders'];
const values = (row, money) => [row.property, row.country, row.date, row.units, row.occupied,
  row.units - row.occupied, money(row.balance), money(row.deposits), row.workOrders];

export function showPortfolio({ books, active, switchBook, addBook, renameBook }) {
  function table(book) {
    return h('div.table-wrap', h('table.table', { 'aria-label': `${book.name} property totals in ${book.currency}` },
      h('thead', h('tr', columns.map(label => h('th', { scope: 'col' }, label)))),
      h('tbody', book.rows.map(row => h('tr',
        h('th', { scope: 'row' }, row.property),
        values(row, amount => formatMoney(amount, book.currency)).slice(1).map(value => h('td', String(value))))))));
  }

  async function editName(book) {
    const name = textInput({ name: 'name', value: book.name, maxlength: 80, required: true });
    const result = await formDialog({
      title: 'Rename book', body: field('Book name', name, { required: true }),
      onSubmit: data => String(data.get('name')).trim(),
    });
    if (!result) return;
    renameBook(book.id, result);
    draw();
  }

  async function create() {
    const name = textInput({ name: 'name', maxlength: 80, required: true });
    const currency = select({ name: 'currency', value: active().store.state.settings.currency, options: BOOK_CURRENCIES });
    const result = await formDialog({
      title: 'Add a property book', submitLabel: 'Add book',
      body: h('div.form-grid', field('Book name', name, { required: true }), field('Currency', currency)),
      onSubmit: data => ({ name: String(data.get('name')).trim(), currency: data.get('currency') }),
    });
    if (result) await addBook(result.name, result.currency, dialog.close);
  }

  function download() {
    const rows = books().map(book => summarizeBook(book)).flatMap(book =>
      book.rows.map(row => [book.name, book.currency, ...values(row, centsToInput)]));
    downloadText('property-portfolio.csv', toCSV([['Book', 'Currency', ...columns], ...rows]));
  }

  function draw() {
    const current = active();
    content.replaceChildren(...books().map(book => {
      const summary = summarizeBook(book);
      return h('section.card',
        h('div.card-head', h('h3.grow', `${book.name} · ${summary.currency}`),
          book.id === current.id
            ? h('span.subtle', 'Open')
            : button(`Open ${book.name}`, () => switchBook(book.id, dialog.close), 'btn.sm'),
          button(`Rename ${book.name}`, () => editName(book), 'btn.sm.ghost')),
        summary.rows.length ? table(summary) : h('div.card-body.subtle', 'No properties in this book.'));
    }));
  }

  const content = h('div.stack');
  const dialog = openDialog({
    title: 'Portfolio', size: 'wide',
    body: h('div.stack', h('p.subtle', 'Each book has its own properties, accounts, and currency.'), content),
    footer: [button('Export property CSV', download), button('Add book', create, 'btn.primary')],
  });
  draw();
}
