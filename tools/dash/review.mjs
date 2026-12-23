// THE REVIEW A PR SHOWS, for every reader of it (Home, the Pull requests screen and PR page, a product's Overview, Land all, the
// classic page and talk): one function, so no reader keeps its own reading of the forge's review decision.
//
// Where cel's own verdict is what lands a PR (a solo product), the PR's review is cel's answer for its current head. No answer is
// never approved, whatever the forge says: the PR says its approval is still being read (no answer yet, or a PR newer than the last
// answer), or that it could not be read (the read failed). A person's change request on the forge is still shown while cel has
// not decided the PR (no answer, an unreadable one, or one still pending): it would vanish otherwise. The forge's APPROVED never
// counts for a cel product. A product whose approvals are given on the forge keeps the forge's review decision, as before.
//
//   cel         the PR's product is one cel decides (its repo is a solo product's)
//   forge       the forge's own review decision (APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED or empty)
//   answer      cel's answer for the PR at its current head (lib/solo.sh's state: approved, changes, pending, unknown, n/a), or null
//   unanswered  why there is no answer: 'reading' (not read yet) or 'failed' (the read failed); anything else reads as 'reading'

export const APPROVAL_UNREAD = 'APPROVAL_UNREAD';
export const APPROVAL_UNAVAILABLE = 'APPROVAL_UNAVAILABLE';

// cel's own result, before the forge's change request is allowed to show through
function celReview(answer, unanswered) {
  if (answer) {
    if (answer.state === 'n/a') return null; // cel does not decide this PR: the forge's review stands
    if (answer.state === 'approved') return 'APPROVED';
    if (answer.state === 'changes') return 'CHANGES_REQUESTED';
    if (answer.state === 'unknown') return APPROVAL_UNAVAILABLE;
    return 'REVIEW_REQUIRED';
  }
  return unanswered === 'failed' ? APPROVAL_UNAVAILABLE : APPROVAL_UNREAD;
}

// how a review reads to the owner, in words (talk and the classic page's PR line print these, never the constant)
export function reviewWords(review) {
  return ({ APPROVED: 'approved', CHANGES_REQUESTED: 'changes requested', REVIEW_REQUIRED: 'not reviewed yet',
    APPROVAL_UNREAD: 'approval still being read', APPROVAL_UNAVAILABLE: 'approval could not be read' })[review] || 'none';
}

export function reviewOf({ cel, forge, answer, unanswered }) {
  if (!cel) return forge || 'REVIEW_REQUIRED';
  const own = celReview(answer, unanswered);
  if (own === null) return forge || 'REVIEW_REQUIRED';
  // a person's change request stands while cel's own answer does not decide the PR; the forge's approval never does
  const undecided = own === 'REVIEW_REQUIRED' || own === APPROVAL_UNREAD || own === APPROVAL_UNAVAILABLE;
  if (undecided && forge === 'CHANGES_REQUESTED') return 'CHANGES_REQUESTED';
  return own;
}
