import { cp, mkdir, readdir, rm } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const source = fileURLToPath(new URL("./", import.meta.url));
const output = fileURLToPath(new URL("../dist/", import.meta.url));
// 公開先はさくら（PHP）だけ。以前の Vercel / Node 版（cloud）は 2026-12 に廃止（Issue #15）

await rm(output, { recursive: true, force: true });
await mkdir(join(output, "assets"), { recursive: true });

for (const file of await readdir(source)) {
  if (["build.mjs", "package-rental.mjs"].includes(file)) continue;
  await cp(join(source, file), join(output, file), {
    recursive: true
  });
}

// chat.php が読むマニュアル。直接は開けないように .htaccess で 403 にしている
await cp(join(root, "docs", "support-manual.md"), join(output, "support-manual.md"));

console.log("Built Stellise website in dist/");
