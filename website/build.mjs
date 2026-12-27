import { X509Certificate } from "node:crypto";
import { cp, lstat, mkdir, readdir, readFile, realpath, rm } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const source = fileURLToPath(new URL("./", import.meta.url));
const output = join(root, "dist");

// api/v1/lib/premium.php と同じ Apple Root CA - G3。配布先でも単独で読める PEM だけを許す。
const appleRootSHA256 = "63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179";

export async function checkAppleRoot(directory) {
  const path = join(await realpath(directory), "api/v1/lib/AppleRootCA-G3.pem");
  try {
    if ((await lstat(path)).isFile() && (await realpath(path)) === path) {
      const pem = await readFile(path, "utf8");
      const cert = new X509Certificate(pem);
      const now = Date.now();
      if (pem.startsWith("-----BEGIN CERTIFICATE-----") &&
          cert.fingerprint256.replaceAll(":", "").toLowerCase() === appleRootSHA256 &&
          pem.replace(/[\r\n]/g, "") === cert.toString().replace(/[\r\n]/g, "") &&
          Date.parse(cert.validFrom) <= now && now <= Date.parse(cert.validTo)) return;
    }
  } catch {
    // 欠落・読み込み失敗・不正な証明書はいずれも配布不可。
  }
  throw new Error("Missing or invalid api/v1/lib/AppleRootCA-G3.pem");
}

async function build(target) {
  if (target === "rental") await checkAppleRoot(source);
  await rm(output, { recursive: true, force: true });
  await mkdir(join(output, "assets"), { recursive: true });

  for (const file of await readdir(source)) {
    if (["build.mjs", "serve.mjs", "package-rental.mjs"].includes(file)) continue;
    if (target === "rental" && file === "server") continue;
    if (target === "cloud" && ["api", ".htaccess"].includes(file)) continue;
    await cp(join(source, file), join(output, file), { recursive: true });
  }

  await cp(join(root, "docs", "support-manual.md"), join(output, "support-manual.md"));
  if (target === "cloud") {
    await mkdir(join(output, ".openai"), { recursive: true });
    await cp(join(root, ".openai", "hosting.json"), join(output, ".openai", "hosting.json"));
  } else {
    await checkAppleRoot(output);
  }

  console.log(`Built Stellise ${target} website in dist/`);
}

// package-rental.mjs から検査だけを呼ぶとき、既存の dist を作り直さない。
if (import.meta.main ?? (process.argv[1] && await realpath(process.argv[1]) === fileURLToPath(import.meta.url))) {
  await build(process.argv.includes("--target=rental") ? "rental" : "cloud");
}
