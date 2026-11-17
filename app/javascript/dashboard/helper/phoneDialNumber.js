import {
  findPhoneNumbersInText,
  parsePhoneNumberFromString,
} from 'libphonenumber-js';

// Numbers without a country code are local to the clinic (8 7xx..., 7xx...).
export const DEFAULT_DIAL_COUNTRY = 'KZ';

export const isNonDisplayableVoiceIdentity = value =>
  /^(voice-anonymous:|(?:unknown|anonymous|restricted|unavailable|private)$)/i.test(
    String(value ?? '').trim()
  );

export const preprocessCarrierPhoneInput = raw => {
  let value = String(raw ?? '').trim();
  const uri =
    value.match(/<(?:sips?|tel):([^@;>?]+)[^>]*>/i) ||
    value.match(/^(?:sips?|tel):([^@;>?]+)/i);
  if (uri) value = uri[1];
  value = value.replace(/^%2b/i, '+');
  if (!/^[+\d ().-]+$/.test(value)) return value;
  const digits = value.replace(/[^\d+]/g, '');
  return digits
    .replace(/^(?:00|810)([1-9]\d{6,14})$/, '+$1')
    .replace(/^8([79]\d{9})$/, '+7$1')
    .replace(/^7(\d{10})$/, '+7$1');
};

// Turns whatever an operator typed or pasted — "8 (701) 123-45-67",
// "+7 701 123 45 67", "77011234567", a copied contact line with a name or a
// trailing newline — into the E.164 number to dial, or '' when the text holds
// no complete valid number.
export const normalizeDialNumber = (
  text,
  defaultCountry = DEFAULT_DIAL_COUNTRY
) => {
  const value = preprocessCarrierPhoneInput(text);
  if (isNonDisplayableVoiceIdentity(value)) return '';
  if (/^\+?\d{1,6}$/.test(value)) return '';
  if (!value) return '';

  const parsed = parsePhoneNumberFromString(value, defaultCountry);
  if (parsed?.isValid()) return parsed.number;

  const match = findPhoneNumbersInText(value, defaultCountry).find(
    ({ number }) => number?.isValid()
  );
  return match ? match.number.number : '';
};
