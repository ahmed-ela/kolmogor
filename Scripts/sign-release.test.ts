import { afterEach, expect, test } from "bun:test";
import { cp, lstat, mkdtemp, mkdir, readFile, realpath, rename, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createHash } from "node:crypto";
import { parseSignOptions, signRelease, type SignRunner } from "./sign-release";

const roots: string[] = [];
afterEach(async () => { for (const root of roots.splice(0)) await rm(root, { recursive: true, force: true }); });
const sha = (text: string) => createHash("sha256").update(text).digest("hex");
const identity = "Developer ID Application: Fixture (TEAM123456)";

async function fixture() {
  const root = await realpath(await mkdtemp(join(tmpdir(), "computa-sign-"))); roots.push(root);
  const app = join(root, "input.app"), output = join(root, "signed.app");
  const runtime = "Contents/Resources/AgentRuntime/codex-app-server";
  const manifestPath = "Contents/Resources/AgentRuntime/manifest.json";
  for (const relative of ["Contents/MacOS", "Contents/Resources/AgentRuntime"]) await mkdir(join(app, relative), { recursive: true });
  for (const relative of ["Contents/Info.plist", "Contents/MacOS/Kolmogor"]) await writeFile(join(app, relative), "fixture");
  await writeFile(join(app, runtime), "original");
  const manifest = { executable: "codex-app-server", platform: "macos", architecture: "arm64", binarySize: 8, binarySHA256: sha("original"), sourceCommit: "pinned-source", patchSHA256: "pinned-patch" };
  await writeFile(join(app, manifestPath), JSON.stringify(manifest));
  const calls: string[][] = [];
  const run: SignRunner = async command => {
    calls.push(command);
    if (command[0] === "/usr/bin/security") return `  1) ${"A".repeat(40)} "${identity}"`;
    if (command[0] === "/usr/bin/plutil") return "com.ahmedelamin.LocalCodex";
    if (command[0] === "/usr/bin/ditto") await cp(command[1], command[2], { recursive: true });
    if (command.includes("--sign") && command.at(-1) === join(output, runtime)) await writeFile(join(output, runtime), "signed-runtime");
    if (command.includes("--sign") && command.at(-1) === output) {
      const sealed = JSON.parse(await readFile(join(output, manifestPath), "utf8"));
      expect(sealed.binarySHA256).toBe(sha("signed-runtime"));
      expect(sealed.binarySize).toBe(14);
    }
    return "";
  };
  return { app, output, runtime, manifestPath, calls, run, options: { app, output, identity } };
}

test("signs copy inside out, refreshes integrity before sealing, preserves original and provenance", async () => {
  const f = await fixture(); const result = await signRelease(f.options, f.run);
  expect(await readFile(join(f.app, f.runtime), "utf8")).toBe("original");
  expect(JSON.parse(await readFile(join(f.output, f.manifestPath), "utf8")).sourceCommit).toBe("pinned-source");
  expect(result.runtimeSHA256).toBe(sha("signed-runtime"));
  const signs = f.calls.filter(call => call.includes("--sign"));
  expect(signs.map(call => call.at(-1))).toEqual([join(f.output, f.runtime), f.output]);
  expect(signs.every(call => call.includes("--timestamp") && call.includes("runtime"))).toBe(true);
  const appSign = signs.at(-1)!;
  expect(appSign).toContain("--entitlements");
  expect(appSign[appSign.indexOf("--entitlements") + 1]).toEndWith("Config/Kolmogor.entitlements");
});

test("refuses a modified runtime before staging or signing", async () => {
  const f = await fixture(); await writeFile(join(f.app, f.runtime), "altered");
  await expect(signRelease(f.options, f.run)).rejects.toThrow("integrity manifest");
  expect(f.calls.some(call => call.includes("--sign") || call[0] === "/usr/bin/ditto")).toBe(false);
});

test("refuses development input and fails distribution when the signed copy misses the public identity", async () => {
  const f = await fixture();
  await expect(signRelease(f.options, async call => call[0] === "/usr/bin/plutil"
    ? "com.ahmedelamin.LocalCodex.dev" : f.run(call))).rejects.toThrow("bundle identifier");
  expect(f.calls.some(call => call.includes("--sign"))).toBe(false);
  await expect(signRelease(f.options, async call => {
    if (call.includes("--verify") && call.at(-1) === f.output) {
      const requirement = call[call.indexOf("-R") + 1];
      expect(requirement).toContain('identifier "com.ahmedelamin.LocalCodex"');
      expect(requirement).toContain('certificate leaf[subject.OU] = "MSMG8CJLB3"');
      expect(requirement).toContain("1.2.840.113635.100.6.1.13");
      throw new Error("signing identity mismatch");
    }
    return f.run(call);
  })).rejects.toThrow("signing identity mismatch");
});

test("does not overwrite existing apps or sign in place", async () => {
  const f = await fixture();
  await expect(signRelease({ ...f.options, output: f.app }, f.run)).rejects.toThrow("separate");
  await mkdir(f.output);
  await expect(signRelease(f.options, f.run)).rejects.toThrow("already exists");
  expect(f.calls).toHaveLength(0);
});

test("refuses unavailable identity and rejects duplicate or option-like CLI arguments", async () => {
  const f = await fixture();
  await expect(signRelease({ ...f.options, identity: "Apple Development: Fixture" }, f.run)).rejects.toThrow("Developer ID");
  expect(() => parseSignOptions(["--app", "a.app", "--output", "b.app", "--identity", "-"])).toThrow();
  expect(() => parseSignOptions(["--app", "a.app", "--app", "b.app"])).toThrow();
});

test("rejects nested output before creating a directory in the source", async () => {
  const f = await fixture();
  await expect(signRelease({ ...f.options, output: join(f.app, "new-dir/signed.app") }, f.run)).rejects.toThrow("separate");
  await expect(lstat(join(f.app, "new-dir"))).rejects.toMatchObject({ code: "ENOENT" });
  expect(f.calls).toHaveLength(0);
});

test("rejects symlinked resource ancestors without signing or changing external files", async () => {
  const f = await fixture();
  const original = join(f.app, "Contents/Resources/AgentRuntime");
  const external = join(f.output, "../external-runtime");
  await rename(original, external); await symlink(external, original);
  await expect(signRelease(f.options, f.run)).rejects.toThrow("symlink");
  expect(await readFile(join(external, "codex-app-server"), "utf8")).toBe("original");
  expect(f.calls).toHaveLength(0);
});

test("refuses stale retired resources before signing or copying without changing the source", async () => {
  for (const relative of ["Contents/Resources/ChromeBridge", "Contents/Resources/BrowserExtension"]) {
    const f = await fixture();
    await mkdir(join(f.app, relative));
    await expect(signRelease(f.options, f.run)).rejects.toThrow("Retired bundle resource remains");
    expect((await lstat(join(f.app, relative))).isDirectory()).toBe(true);
    expect(f.calls).toHaveLength(0);
    expect(await lstat(f.output).catch(() => null)).toBeNull();
  }
});

test("rechecks copied resources before applying a signature", async () => {
  const f = await fixture();
  const run: SignRunner = async command => {
    const result = await f.run(command);
    if (command[0] === "/usr/bin/ditto") await mkdir(join(f.output, "Contents/Resources/BrowserExtension"));
    return result;
  };
  await expect(signRelease(f.options, run)).rejects.toThrow("Retired bundle resource remains");
  expect(f.calls.some(call => call.includes("--sign"))).toBe(false);
});

test("signs phone passkeys before the app without inheriting app or renderer grants", async () => {
  const f = await fixture();
  const phone = "Contents/Helpers/kolmogor-phone-passkeys";
  await mkdir(join(f.app, "Contents/Helpers"));
  await writeFile(join(f.app, phone), "fixture");
  await signRelease(f.options, f.run);
  const signs = f.calls.filter(call => call.includes("--sign"));
  expect(signs.map(call => call.at(-1))).toEqual([join(f.output, f.runtime), join(f.output, phone), f.output]);
  expect(signs[1]).toContain("com.ahmedelamin.LocalCodex.PhonePasskeys");
  expect(signs[1]).not.toContain("--entitlements");
  expect(signs[1]).toContain("runtime");
});

test('timestamps and signs each updater helper before its enclosing framework and app', async () => {
  const f = await fixture();
  const framework = 'Contents/Frameworks/Sparkle.framework';
  await mkdir(join(f.app, framework), { recursive: true });
  await signRelease(f.options, f.run);
  const signs = f.calls.filter(call => call.includes('--sign'));
  const nested = signs.slice(1, -2);
  expect(nested.map(call => call.at(-1))).toEqual(['XPCServices/Downloader.xpc', 'XPCServices/Installer.xpc', 'Autoupdate', 'Updater.app']
    .map(name => join(f.output, framework, 'Versions/B', name)));
  expect(nested.every(call => call.includes('--timestamp') && call.includes('runtime'))).toBe(true);
  expect(nested.filter(call => call.includes('--preserve-metadata=entitlements'))).toEqual([nested[0]]);
  expect(signs.slice(-2).map(call => call.at(-1))).toEqual([join(f.output, framework), f.output]);
});

test("the optional browser profile signs the outer app and preserves final Developer ID verification", async () => {
  const f = await fixture();
  const profile = join(f.app, "../browser.provisionprofile");
  const options = parseSignOptions(["--app", f.app, "--output", f.output, "--identity", identity,
    "--browser-passkey-profile", profile]);
  await signRelease(options, f.run);
  const outer = f.calls.findIndex(call => call[1]?.endsWith("/sign_browser_passkeys.py"));
  expect(outer).toBeGreaterThan(0);
  expect(f.calls[outer].slice(2)).toEqual([f.output, profile, "A".repeat(40)]);
  expect(f.calls[outer + 1]).toContain("--verify");
  expect(f.calls[outer + 1].at(-1)).toBe(f.output);
  expect(f.calls.filter(call => call.includes("--sign")).map(call => call.at(-1))).toEqual([join(f.output, f.runtime)]);
});

test("re-signing a provisioned input without its explicit profile cannot silently drop passkeys", async () => {
  const f = await fixture();
  await writeFile(join(f.app, "Contents/embedded.provisionprofile"), "existing profile");
  await expect(signRelease(f.options, f.run)).rejects.toThrow("explicit provisioning");
});

test("Chromium signs inside out and only its renderer and GPU get JIT privileges", async () => {
  const f = await fixture();
  const root = "Contents/Frameworks";
  const framework = join(root, "Chromium Embedded Framework.framework");
  const libraries = join(framework, "Libraries");
  await mkdir(join(f.app, libraries), { recursive: true });
  for (const name of ["libcef_sandbox", "libvk_swiftshader", "libvulkan"]) {
    await writeFile(join(f.app, libraries, name + ".dylib"), "library");
  }
  const helpers = ["", " (Alerts)", " (Renderer)", " (GPU)"].map(suffix => "Kolmogor Helper" + suffix);
  for (const label of helpers) {
    const folder = join(f.app, root, label + ".app/Contents/MacOS");
    await mkdir(folder, { recursive: true });
    await writeFile(join(folder, label), "helper");
  }
  await signRelease(f.options, f.run);
  const signs = f.calls.filter(call => call.includes("--sign"));
  expect(signs.slice(1, 4).every(call => call.at(-1)?.startsWith(join(f.output, libraries)))).toBe(true);
  expect(signs.slice(4).map(call => call.at(-1))).toEqual([
    join(f.output, framework), ...helpers.map(name => join(f.output, root, name + ".app")), f.output
  ]);
  expect(signs.filter(call => call.some(arg => arg.endsWith("/ChromiumJIT.entitlements")))
    .map(call => call.at(-1))).toEqual(helpers.slice(2).map(name => join(f.output, root, name + ".app")));
  expect(signs.every(call => call.includes("--timestamp") && call.includes("runtime"))).toBe(true);
});

test("unreviewed Chromium library layouts cannot be signed for release", async () => {
  const f = await fixture();
  await mkdir(join(f.app, "Contents/Frameworks/Chromium Embedded Framework.framework/Libraries"), { recursive: true });
  await expect(signRelease(f.options, f.run)).rejects.toThrow("Unexpected Chromium library layout");
  expect(f.calls.some(call => call.includes("--sign") && call.at(-1) === f.output)).toBe(false);
});
