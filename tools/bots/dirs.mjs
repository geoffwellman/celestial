// WHERE THE BOTS ARE, as cel and the dashboard both read them: the declarations folder and the state folder
// (docs/bots.md). The environment names each one; else XDG; else the home folder.
import { join } from 'node:path';

export const botsDir = (env = process.env) => env.CEL_BOTS_DIR || join(env.XDG_DATA_HOME || join(env.HOME || '', '.local/share'), 'cel', 'bots');
export const stateDir = (env = process.env) => env.CEL_BOTS_STATE_DIR || join(env.XDG_STATE_HOME || join(env.HOME || '', '.local/state'), 'cel', 'bots');
