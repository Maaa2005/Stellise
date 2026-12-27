// node --test tests/rental.test.mjs
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { X509Certificate } from "node:crypto";
import { copyFile, mkdir, mkdtemp, readdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { rootCertificates } from "node:tls";

// dist・配布先・設定ファイルはすべて一時ディレクトリ内の架空のもの。
async function fixture(t) {
  const root = await mkdtemp(join(tmpdir(), "stellise-build-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  for (const dir of ["website/api/v1/lib", "docs", "rental-server", ".openai"]) {
    await mkdir(join(root, dir), { recursive: true });
  }
  for (const file of ["website/build.mjs", "website/package-rental.mjs"]) {
    await copyFile(new URL(`../${file}`, import.meta.url), join(root, file));
  }
  for (const file of ["docs/support-manual.md", "rental-server/README.md",
    "rental-server/stellise-secrets.example.php", ".openai/hosting.json"]) {
    await writeFile(join(root, file), "{}");
  }
  return root;
}

function run(root, ...args) {
  const result = spawnSync(process.execPath, args, { cwd: root, encoding: "utf8", env: {} });
  assert.ifError(result.error);
  return result;
}

// 構文が正しく有効期間内でも、別の公開ルートなら拒否する。鍵の生成も署名も不要。
const other = rootCertificates.map(pem => new X509Certificate(pem)).find(cert =>
  cert.ca && !cert.subject.includes("Apple") && Date.parse(cert.validFrom) < Date.now() && Date.now() < Date.parse(cert.validTo));
assert.ok(other);
for (const [label, content] of [["欠落", null], ["破損", "not a certificate"], ["別のルート", other.toString()]]) {
  for (const stage of ["website", "dist"]) {
    test(`${stage}: ${label}なら配布処理を止める`, async t => {
      const root = await fixture(t);
      const lib = join(root, stage, "api/v1/lib");
      await mkdir(lib, { recursive: true });
      if (content !== null) await writeFile(join(lib, "AppleRootCA-G3.pem"), content);
      const result = stage === "website"
        ? run(root, "website/build.mjs", "--target=rental")
        : run(root, "website/package-rental.mjs");
      assert.equal(result.status, 1);
      assert.match(result.stderr, /AppleRootCA-G3\.pem/);
      assert.ok(!(await readdir(root)).includes(stage === "website" ? "dist" : "rental-release"));
    });
  }
}

test("通常のビルドでも証明書を確認し、欠落時は生成しない", async t => {
  const root = await fixture(t);
  const result = run(root, "website/build.mjs");
  assert.equal(result.status, 1);
  assert.match(result.stderr, /AppleRootCA-G3\.pem/);
  assert.ok(!(await readdir(root)).includes("dist"));
});
