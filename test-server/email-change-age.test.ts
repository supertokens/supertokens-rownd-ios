import assert from 'node:assert/strict';
import { test } from 'node:test';
import { parseEmailChangeMaxAge } from './email-change-age';

test('email change max age defaults to 600 seconds and accepts seconds or null', () => {
  assert.equal(parseEmailChangeMaxAge(undefined), 600);
  assert.equal(parseEmailChangeMaxAge('5'), 5);
  assert.equal(parseEmailChangeMaxAge('null'), null);
});

test('email change max age rejects invalid thresholds', () => {
  for (const value of ['', '0', '-1', '1.5', 'Infinity', '1e3', '9007199254740992']) {
    assert.throws(() => parseEmailChangeMaxAge(value), /IOS_EMAIL_CHANGE_MAX_AGE/);
  }
});
