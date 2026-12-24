// THE OUTCOME OF A WRITE THAT DID NOT SUCCEED (b108). Every write route answers a failure with the header
// x-cel-outcome, and the page reads that mark (app/src/api.ts), never the status number:
//   refused  nothing was done; the response's words are the reason.
//   unknown  the write was started and gave no answer (it timed out, was killed, or ended without a usable answer):
//            it may have been done.
// A command that never started (node could not run its program) did nothing: refused. A command that exited with a
// code answered in its own words: refused. A command that was stopped is unknown, never refused.

export const OUTCOME_HEADER = 'x-cel-outcome';

// true when node could not start the program at all (a spawn error: the program is not there, or not executable)
export const notRun = (err) => !!err && typeof err.syscall === 'string' && err.syscall.startsWith('spawn');

// THE EXIT CODE of a finished command, the one place that reads it: 0 for a clean run; null when it was stopped (killed,
// timed out, or a signal - a bash that traps TERM exits with a number, and that number is not an answer); else its exit
// code; null when it has none (a stream overrun, a spawn error).
export const codeOf = (err) => {
  if (!err) return 0;
  if (err.killed || err.signal) return null;
  return typeof err.code === 'number' ? err.code : null;
};

// one finished command, as a { code, notRun } call: code is its exit code, or null when it was stopped
export const callOf = (err) => ({ code: codeOf(err), notRun: notRun(err) });

// the outcome of a call that gave no usable answer
export const outcomeOfCall = (call) => (call.notRun || (typeof call.code === 'number' && call.code !== 0) ? 'refused' : 'unknown');

// a failed response's kind: the route's own, else by status (5xx unknown, any other refused)
export const kindOf = (code, kind) => kind || (code >= 500 ? 'unknown' : 'refused');

// the headers of a response: none for a success; the outcome mark for a failure
export const outcomeHeaders = (code, kind) => (code >= 400 ? { [OUTCOME_HEADER]: kindOf(code, kind) } : {});
