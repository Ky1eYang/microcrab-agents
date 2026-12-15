// This test guest has no Auxiliary composition step. Add its single identity
// to the completed outer Component before validation and linkage checks.
import { readFileSync, writeFileSync } from "node:fs";

const [identity, input, output] = process.argv.slice(2);
const section = Buffer.from("microcrab:agent-catalog@1");
const catalog = Buffer.from(JSON.stringify([JSON.parse(readFileSync(identity, "utf8"))]));
function uleb(value) {
  const bytes = [];
  do {
    const low = value & 127;
    value >>>= 7;
    bytes.push(value ? low | 128 : low);
  } while (value);
  return Buffer.from(bytes);
}
const payload = Buffer.concat([uleb(section.length), section, catalog]);
writeFileSync(output, Buffer.concat([readFileSync(input), Buffer.of(0), uleb(payload.length), payload]));
