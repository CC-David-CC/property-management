/**
 * Money is stored as integer cents everywhere. Floats only appear at the
 * edges: parsing user input and formatting for display.
 */

const formatters = new Map();

// The project ledger stores hundredths of one currency unit.
const currencyDigits = new Map(Intl.supportedValuesOf('currency').map(currency => [
  currency, new Intl.NumberFormat('en', { style: 'currency', currency }).resolvedOptions().maximumFractionDigits,
]));
export const BOOK_CURRENCIES = [...currencyDigits].filter(([, digits]) => digits <= 2).map(([currency]) => currency);

// ISO 4217 List One, 2026-09-17. Project files count hundredths even for yen.
const wholeCurrencies = new Set('BIF CLP DJF GNF ISK JPY KMF KRW PYG RWF UGX UYI VND VUV XAF XOF XPF'.split(' '));

export const paymentIncrement = (currency) => wholeCurrencies.has(currency) ? 100 : 1;

/** Read a positive settlement amount without rounding or discarding arbitrary characters. */
export function parsePaymentAmount(input, currency) {
  let value = String(input).trim();
  // The amount field is labeled in the book's currency. Accept that symbol, if supplied.
  const symbol = formatter(currency, 'en').formatToParts(0).find(part => part.type === 'currency')?.value;
  if (symbol && value.startsWith(symbol)) value = value.slice(symbol.length).trimStart();
  let digits = value;
  if (/^[1-9]\d{0,2}(,\d{3})+(\.\d+)?$/.test(value)) digits = value.replaceAll(',', '');
  else if (/^[1-9]\d{0,2}(\.\d{3})+,\d+$/.test(value)) digits = value.replaceAll('.', '').replace(',', '.');
  else if (/^\d+,\d+$/.test(value)) digits = value.replace(',', '.');
  if (!/^(?:\d+(?:\.\d*)?|\.\d+)$/.test(digits)) return null;
  const [whole, fraction = ''] = digits.split('.');
  const places = paymentIncrement(currency) === 100 ? 0 : 2;
  if (/[1-9]/.test(fraction.slice(places))) return null;
  const minor = Number((whole || '0') + (fraction + '00').slice(0, 2));
  return Number.isSafeInteger(minor) ? minor : null;
}

/** Whether Intl knows the currency code (a bad one would throw on every amount). */
export function isCurrency(code) {
  try {
    new Intl.NumberFormat('en', { style: 'currency', currency: code });
    return typeof code === 'string' && code.length === 3;
  } catch {
    return false;
  }
}

function formatter(currency, locale, opts = {}) {
  const key = `${locale}|${currency}|${opts.notation || ''}|${opts.minimumFractionDigits ?? ''}`;
  let f = formatters.get(key);
  if (!f) {
    f = new Intl.NumberFormat(locale, { style: 'currency', currency: isCurrency(currency) ? currency : 'USD', ...opts });
    formatters.set(key, f);
  }
  return f;
}

let defaults = { currency: 'USD', locale: undefined };

export function setMoneyDefaults({ currency, locale } = {}) {
  if (currency && isCurrency(currency)) defaults.currency = currency;
  if (locale !== undefined) defaults.locale = locale;
}

/** 12345 -> "$123.45" */
export function formatMoney(cents, currency = defaults.currency, locale = defaults.locale) {
  const exact = typeof cents === 'bigint';
  const value = exact || Number.isFinite(cents) ? cents : 0;
  const hasFraction = exact ? value % 100n !== 0n : value % 100 !== 0;
  const opts = hasFraction && currencyDigits.get(currency) < 2
    ? { minimumFractionDigits: 2, maximumFractionDigits: 2 } : {};
  const amount = exact || Number.isSafeInteger(value) ? centsToInput(value) : value / 100;
  return formatter(currency, locale, opts).format(amount);
}

/** Compact form for charts and stat tiles: 1234500 -> "$12.3K". */
export function formatMoneyShort(cents, currency = defaults.currency, locale = defaults.locale) {
  return formatter(currency, locale, { notation: 'compact', maximumFractionDigits: 1 }).format((Number.isFinite(cents) ? cents : 0) / 100);
}

/**
 * Parse what a person typed into a price field. Accepts "1,234.50", "$12",
 * "12.5", "-3", "(5.00)", and a decimal comma ("12,50", "1.234,50", the
 * decimal key on many phone keypads). Returns integer cents, or null when
 * nothing usable was typed.
 */
export function parseMoney(input) {
  if (typeof input === 'number') {
    if (!Number.isFinite(input)) return null;
    // Through the decimal string, so 1.005 is 1.005 and not 1.00499999.
    if (!/e/i.test(String(input))) return parseMoney(String(input));
    const cents = Math.round(input * 100);
    return Number.isSafeInteger(cents) ? cents : null;
  }
  if (typeof input !== 'string') return null;
  const text = input.trim();
  // A minus sign (or U+2212) before the first digit, or parentheses around the whole amount.
  const negative = /^[^\d]*[-\u2212]/.test(text) || /^[^\d]*\(.*\)\s*$/.test(text);
  const body = text.replace(/[^\d.,]/g, '');
  if (!/\d/.test(body)) return null;
  const count = (ch) => body.split(ch).length - 1;
  const lastDot = body.lastIndexOf('.');
  const lastComma = body.lastIndexOf(',');
  // Which mark, if any, separates the cents: the later one when both appear;
  // a single comma followed by one or two digits; a single dot.
  let dec = null;
  if (lastDot >= 0 && lastComma >= 0) dec = lastDot > lastComma ? '.' : ',';
  else if (lastComma >= 0) dec = count(',') === 1 && /^\d{1,2}$/.test(body.slice(lastComma + 1)) ? ',' : null;
  else if (lastDot >= 0) dec = count('.') === 1 ? '.' : null;
  const at = dec ? body.lastIndexOf(dec) : -1;
  const whole = (at >= 0 ? body.slice(0, at) : body).replace(/\D/g, '');
  const frac = at >= 0 ? body.slice(at + 1).replace(/\D/g, '') : '';
  const cents = Number(whole || '0') * 100 + Number((frac + '00').slice(0, 2)) + (Number(frac[2] ?? 0) >= 5 ? 1 : 0);
  if (!Number.isSafeInteger(cents)) return null;
  return negative ? -cents : cents;
}

/** Cents to a plain editable string: 12345 -> "123.45". */
export function centsToInput(cents) {
  if (typeof cents === 'bigint') {
    const abs = cents < 0n ? -cents : cents;
    return `${cents < 0n ? '-' : ''}${abs / 100n}.${String(abs % 100n).padStart(2, '0')}`;
  }
  if (!Number.isFinite(cents)) return '';
  const sign = cents < 0 ? '-' : '';
  const abs = Math.abs(cents);
  const remainder = abs % 100;
  return `${sign}${(abs - remainder) / 100}.${String(remainder).padStart(2, '0')}`;
}

/** Round half away from zero to whole cents. */
export function roundCents(value) {
  return Math.sign(value) * Math.round(Math.abs(value));
}
