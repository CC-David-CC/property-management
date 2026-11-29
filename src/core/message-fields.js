export const MAX_TOTAL_RECIPIENTS = 200;
export const MAX_SUBJECT_CHARS = 200;
export const MAX_BODY_CHARS = 20_000;

export const isEmail = (s) => {
  const v = String(s || '').trim();
  return v.length <= 254 && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(v);
};
