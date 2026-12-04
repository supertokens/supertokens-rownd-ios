export const defaultEmailChangeMaxAgeSeconds = 600;

export function parseEmailChangeMaxAge(value: string | undefined): number | null {
  if (value === undefined) return defaultEmailChangeMaxAgeSeconds;
  if (value === 'null') return null;
  const seconds = Number(value);
  if (!/^\d+$/.test(value) || !Number.isSafeInteger(seconds) || seconds <= 0) {
    throw new Error('IOS_EMAIL_CHANGE_MAX_AGE must be a positive integer in seconds or null');
  }
  return seconds;
}
