// Copies the ABI to the front end and the bot. Run it after changing the contract.
import { readFileSync, writeFileSync } from 'node:fs';

const root = new URL('../../', import.meta.url);
const artifact = new URL('contracts/artifacts/contracts/Lottery.sol/Lottery.json', root);
const { abi } = JSON.parse(readFileSync(artifact, 'utf8'));
const json = JSON.stringify({ abi }, null, 2);

writeFileSync(new URL('frontend/src/abi/lottery.ts', root), `export default ${json} as const;\n`);
writeFileSync(new URL('telegram-bot/src/ABI/Lottery.json', root), `${json}\n`);
