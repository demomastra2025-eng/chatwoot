import { email as emailValidator } from '@vuelidate/validators';

export const validEmailsByComma = value => {
  if (value === null || value === undefined) return true;
  const trimmed = String(value).trim();
  if (!trimmed.length) return true;

  const emails = trimmed.split(',').map(segment => segment.trim());
  return emails.every(
    email =>
      email.length > 0 && !/\s/.test(email) && emailValidator.$validator(email)
  );
};
