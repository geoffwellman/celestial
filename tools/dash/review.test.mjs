// The review a PR shows (review.mjs reviewOf): where cel's own verdict lands a PR, no cel answer is never approved, whatever the
// forge says; a product whose approvals are given on the forge keeps the forge's review. Run: node --test tools/dash/review.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { APPROVAL_UNAVAILABLE, APPROVAL_UNREAD, reviewOf, reviewWords } from './review.mjs';

test('each review reads as words for talk and the classic page, and an unread approval never reads as approved', () => {
  assert.equal(reviewWords('APPROVED'), 'approved');
  assert.equal(reviewWords('CHANGES_REQUESTED'), 'changes requested');
  assert.equal(reviewWords('REVIEW_REQUIRED'), 'not reviewed yet');
  assert.equal(reviewWords(APPROVAL_UNREAD), 'approval still being read');
  assert.equal(reviewWords(APPROVAL_UNAVAILABLE), 'approval could not be read');
  assert.notEqual(reviewWords(APPROVAL_UNREAD), 'approved');
});

test("a cel product's PR with no answer yet is not approved, even when the forge says so: its approval is still being read", () => {
  assert.equal(reviewOf({ cel: true, forge: 'APPROVED', answer: null, unanswered: 'reading' }), APPROVAL_UNREAD);
});

test("a cel product's PR whose approvals read failed with no recent answer is not approved: its approval could not be read", () => {
  assert.equal(reviewOf({ cel: true, forge: 'APPROVED', answer: null, unanswered: 'failed' }), APPROVAL_UNAVAILABLE);
});

test('a cel product with no unanswered state given is treated as still being read, never as approved', () => {
  assert.equal(reviewOf({ cel: true, forge: 'APPROVED', answer: null }), APPROVAL_UNREAD);
});

test("a cel answer for the current head decides: approved, changes asked, or not approved yet; an unreadable one is 'could not be read'", () => {
  assert.equal(reviewOf({ cel: true, forge: 'REVIEW_REQUIRED', answer: { state: 'approved' }, unanswered: 'reading' }), 'APPROVED');
  assert.equal(reviewOf({ cel: true, forge: 'APPROVED', answer: { state: 'changes' }, unanswered: 'reading' }), 'CHANGES_REQUESTED');
  assert.equal(reviewOf({ cel: true, forge: 'APPROVED', answer: { state: 'pending' } }), 'REVIEW_REQUIRED');
  assert.equal(reviewOf({ cel: true, forge: 'APPROVED', answer: { state: 'unknown' } }), APPROVAL_UNAVAILABLE);
});

test("a product whose approvals are given on the forge still shows the forge's review", () => {
  assert.equal(reviewOf({ cel: false, forge: 'APPROVED', answer: null, unanswered: 'reading' }), 'APPROVED');
  assert.equal(reviewOf({ cel: false, forge: '', answer: null }), 'REVIEW_REQUIRED');
});

test("a person's change request on the forge is kept for a cel product's PR whenever cel does not decide it", () => {
  assert.equal(reviewOf({ cel: true, forge: 'CHANGES_REQUESTED', answer: null, unanswered: 'reading' }), 'CHANGES_REQUESTED');
  assert.equal(reviewOf({ cel: true, forge: 'CHANGES_REQUESTED', answer: null, unanswered: 'failed' }), 'CHANGES_REQUESTED');
  assert.equal(reviewOf({ cel: true, forge: 'CHANGES_REQUESTED', answer: { state: 'pending' } }), 'CHANGES_REQUESTED');
  assert.equal(reviewOf({ cel: true, forge: 'CHANGES_REQUESTED', answer: { state: 'unknown' } }), 'CHANGES_REQUESTED');
  assert.equal(reviewOf({ cel: true, forge: 'CHANGES_REQUESTED', answer: { state: 'n/a' } }), 'CHANGES_REQUESTED');
});

test("cel's own n/a for a PR is the forge's review: cel does not decide that PR", () => {
  assert.equal(reviewOf({ cel: true, forge: 'APPROVED', answer: { state: 'n/a' } }), 'APPROVED');
});
