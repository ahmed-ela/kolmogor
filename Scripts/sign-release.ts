#!/usr/bin/env bun
// Sign a COPY of a completed build. Never edits the source bundle or installation.
import { createHash } from "node:crypto";
import { fileURLToPath } from "node:url";
import { rejectRetiredBundleResources } from "./retired-bundle-resources";
import { lstat, mkdir, readFile, readdir, readlink, realpath, writeFile } from "node:fs/promises";
import { basename, dirname, join, resolve, sep } from "node:path";

export interface SignOptions { app: string; output: string; identity: string; browserPasskeyProfile?: string }
export type SignRunner = (command: string[]) => Promise<string>;
const bundleID = "com.ahmedelamin.LocalCodex";
// Keep the public app eligible for grants made to earlier notarized releases,
// including after certificate renewal by the same team.
const publicRequirementFile = new URL("../Config/PublicApp.requirement", import.meta.url);
const appEntitlementsFile = fileURLToPath(new URL("../Config/Kolmogor.entitlements", import.meta.url));
const digest = (data: Uint8Array) => createHash("sha256").update(data).digest("hex");
const help = "Usage: bun Scripts/sign-release.ts --app BUILD.app --output NEW.app --identity 'Developer ID Application: …' [--browser-passkey-profile FILE]";

export function parseSignOptions(args: string[]): SignOptions {
  const required = ["--app", "--output", "--identity"];
  const values: Record<string, string> = {};
  for (let i = 0; i < args.length; i += 2) {
    const key = args[i];
    if (![...required, "--browser-passkey-profile"].includes(key) || values[key] !== undefined) throw new Error(help);
    const value = args[i + 1];
    if (!value || value.startsWith("-") || /[\x00-\x1f\x7f]/.test(value)) throw new Error(help);
    values[key] = value;
  }
  if (required.some(key => !values[key])) throw new Error(help);
  return { app: resolve(values["--app"]), output: resolve(values["--output"]), identity: values["--identity"],
    browserPasskeyProfile: values["--browser-passkey-profile"] ? resolve(values["--browser-passkey-profile"]) : undefined };
}

async function regular(path: string, directory = false): Promise<void> {
  const stat = await lstat(path);
  if (stat.isSymbolicLink() || (directory ? !stat.isDirectory() : !stat.isFile())) {
    throw new Error(`Expected a regular ${directory ? "directory" : "file"}: ${path}`);
  }
}

async function validatePaths(directory: string, framework = join(directory, "Contents/Frameworks/Sparkle.framework")): Promise<void> {
  // Sparkle uses standard versioned framework links. Their resolved targets
  // must stay inside that framework, including throughout a staged copy.
  for (const child of await readdir(directory, { withFileTypes: true })) {
    const path = join(directory, child.name);
    const stat = await lstat(path);
    if (stat.isSymbolicLink()) {
      if (!path.startsWith(framework + sep) || (await readlink(path)).startsWith("/") || !(await realpath(path)).startsWith(framework + sep)) {
        throw new Error(`Refusing a symlink inside the bundle: ${path}`);
      }
    } else if (stat.isDirectory()) await validatePaths(path, framework);
    else if (!stat.isFile()) throw new Error(`Unsupported bundle entry: ${path}`);
  }
}

async function canonicalOutput(requested: string): Promise<string> {
  let ancestor = dirname(resolve(requested));
  const missing: string[] = [basename(requested)];
  while (true) {
    try { return join(await realpath(ancestor), ...missing); }
    catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT" || ancestor === dirname(ancestor)) throw error;
      missing.unshift(basename(ancestor)); ancestor = dirname(ancestor);
    }
  }
}

export async function signRelease(options: SignOptions, run: SignRunner): Promise<{ app: string; mainSHA256: string; runtimeSHA256: string }> {
  await regular(options.app, true);
  const app = await realpath(options.app);
  if (!app.endsWith(".app") || !options.output.endsWith(".app")) throw new Error("Source and output must be .app bundles.");
  const output = await canonicalOutput(options.output);
  if (output === app || output.startsWith(app + sep) || app.startsWith(output + sep)) {
    throw new Error("The output must be separate from the source bundle.");
  }
  try { await lstat(output); throw new Error("Output already exists; choose a new staging path."); }
  catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
  await validatePaths(app);
  await rejectRetiredBundleResources(app);

  const identityList = await run(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"]);
  const identities = identityList.split("\n").flatMap(line => {
    const match = line.match(/^\s*\d+\)\s+([0-9a-fA-F]{40})\s+"(Developer ID Application: [^"]+)"\s*$/);
    return match ? [{ hash: match[1], name: match[2] }] : [];
  }).filter(value => value.name === options.identity || value.hash.toLowerCase() === options.identity.toLowerCase());
  if (identities.length !== 1) throw new Error("Select one installed Developer ID Application identity. No credentials were created.");
  const identity = identities[0].hash;
  for (const file of ["Contents/Info.plist", "Contents/MacOS/Kolmogor",
    "Contents/Resources/AgentRuntime/codex-app-server", "Contents/Resources/AgentRuntime/manifest.json"]) await regular(join(app, file));
  if ((await run(["/usr/bin/plutil", "-extract", "CFBundleIdentifier", "raw", "-o", "-", join(app, "Contents/Info.plist")])).trim() !== bundleID) {
    throw new Error("Expected the Kolmogor bundle identifier.");
  }
  const manifestPath = "Contents/Resources/AgentRuntime/manifest.json";
  const runtimePath = "Contents/Resources/AgentRuntime/codex-app-server";
  const manifest = JSON.parse(await readFile(join(app, manifestPath), "utf8"));
  const originalRuntime = await readFile(join(app, runtimePath));
  if (manifest.executable !== "codex-app-server" || manifest.platform !== "macos" || manifest.architecture !== "arm64"
      || manifest.binarySize !== originalRuntime.length || manifest.binarySHA256 !== digest(originalRuntime)) {
    throw new Error("The input runtime does not match its integrity manifest.");
  }
  await run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app]);
  await mkdir(dirname(output), { recursive: true });
  if (await realpath(dirname(output)) !== dirname(output)) throw new Error("Output parent changed during preflight.");
  await run(["/usr/bin/ditto", app, output]);
  await regular(output, true);
  await validatePaths(output);
  await rejectRetiredBundleResources(output);
  // Sign inside out. Signing changes Mach-O bytes, so refresh the runtime's
  // integrity fields before sealing the outer app. Preserve source provenance.
  const nested = [[runtimePath, `${bundleID}.AgentRuntime`]];
  const phone = "Contents/Helpers/kolmogor-phone-passkeys";
  if (await Bun.file(join(output, phone)).exists()) {
    await regular(join(output, phone));
    nested.push([phone, `${bundleID}.PhonePasskeys`]);
  }
  for (const [relative, identifier] of nested) {
    await run(["/usr/bin/codesign", "--force", "--options", "runtime", "--timestamp", "--identifier", identifier,
      "--sign", identity, join(output, relative)]);
    await run(["/usr/bin/codesign", "--verify", "--strict", "-R", "=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists", join(output, relative)]);
  }
  const framework = join(output, "Contents/Frameworks/Sparkle.framework");
  const frameworkInfo = await lstat(framework).catch((error: NodeJS.ErrnoException) => {
    if (error.code !== "ENOENT") throw error;
  });
  if (frameworkInfo) {
    // SwiftPM's binary archive supplies ad-hoc helper signatures. Seal each
    // helper inside out, retaining the downloader's sandbox entitlements.
    const version = join(framework, "Versions/B");
    for (const helper of ["XPCServices/Downloader.xpc", "XPCServices/Installer.xpc", "Autoupdate", "Updater.app"]) {
      const path = join(version, helper);
      const preserve = helper === "XPCServices/Downloader.xpc" ? ["--preserve-metadata=entitlements"] : [];
      await run(["/usr/bin/codesign", "--force", ...preserve, "--options", "runtime",
        "--timestamp", "--sign", identity, path]);
      await run(["/usr/bin/codesign", "--verify", "--strict", "-R",
        "=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists", path]);
    }
    await run(["/usr/bin/codesign", "--force", "--options", "runtime", "--timestamp", "--sign", identity, framework]);
    await run(["/usr/bin/codesign", "--verify", "--strict", "--deep", framework]);
  }
  const frameworks = join(output, "Contents/Frameworks");
  const chromium = join(frameworks, "Chromium Embedded Framework.framework");
  const chromiumInfo = await lstat(chromium).catch((error: NodeJS.ErrnoException) => {
    if (error.code !== "ENOENT") throw error;
  });
  if (chromiumInfo) {
    // Sign the libraries before sealing the framework. JIT belongs only to
    // Chromium's isolated renderer and GPU processes, never the workspace.
    await regular(chromium, true);
    const libraries = join(chromium, "Libraries");
    const names = (await readdir(libraries)).filter(name => name.endsWith(".dylib")).sort();
    if (names.join(",") !== "libcef_sandbox.dylib,libvk_swiftshader.dylib,libvulkan.dylib") {
      throw new Error("Unexpected Chromium library layout. Review the pinned SDK before signing.");
    }
    const seal = async (path: string, jit = false) => {
      const extra = jit ? ["--entitlements", join(import.meta.dir, "../Config/ChromiumJIT.entitlements")] : [];
      await run(["/usr/bin/codesign", "--force", "--options", "runtime", "--timestamp", ...extra, "--sign", identity, path]);
      await run(["/usr/bin/codesign", "--verify", "--deep", "--strict", "-R",
        "=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists", path]);
    };
    for (const name of names) {
      await regular(join(libraries, name));
      await seal(join(libraries, name));
    }
    await seal(chromium);
    for (const role of ["", "Alerts", "Renderer", "GPU"]) {
      const label = "Kolmogor Helper" + (role ? ` (${role})` : "");
      const path = join(frameworks, label + ".app");
      await regular(join(path, "Contents/MacOS", label));
      await seal(path, role === "Renderer" || role === "GPU");
    }
  }
  const signedRuntime = await readFile(join(output, runtimePath));
  manifest.binarySHA256 = digest(signedRuntime);
  manifest.binarySize = signedRuntime.length;
  await writeFile(join(output, manifestPath), JSON.stringify(manifest, null, 2) + "\n");
  if (options.browserPasskeyProfile) {
    await run(["/usr/bin/python3", join(import.meta.dir, "sign_browser_passkeys.py"),
      output, options.browserPasskeyProfile, identity]);
  } else {
    if (await Bun.file(join(output, "Contents/embedded.provisionprofile")).exists()) {
      throw new Error("An embedded profile requires explicit provisioning when re-signing Kolmogor.");
    }
    await run(["/usr/bin/codesign", "--force", "--options", "runtime", "--entitlements", appEntitlementsFile, "--timestamp", "--sign", identity, output]);
  }
  const publicRequirement = (await readFile(publicRequirementFile, "utf8")).trim();
  await run(["/usr/bin/codesign", "--verify", "--deep", "--strict", "-R", publicRequirement, output]);
  return { app: output, mainSHA256: digest(await readFile(join(output, "Contents/MacOS/Kolmogor"))), runtimeSHA256: manifest.binarySHA256 };
}

if (import.meta.main) {
  try {
    if (process.argv.slice(2).includes("--help")) { console.log(help); process.exit(0); }
    if (process.platform !== "darwin" || process.arch !== "arm64") throw new Error("Release signing requires Apple Silicon macOS.");
    const result = await signRelease(parseSignOptions(process.argv.slice(2)), async command => {
      const child = Bun.spawn(command, { stdout: "pipe", stderr: "inherit", stdin: "ignore" });
      const text = await new Response(child.stdout).text();
      const code = await child.exited;
      if (code !== 0) throw new Error(`Signing command failed (${code}): ${command[0]}`);
      return text;
    });
    console.log(JSON.stringify(result, null, 2));
    console.log("Developer ID signed with secure timestamps. Notarization is a separate step; this is not a Gatekeeper acceptance claim.");
  } catch (error) { console.error(error instanceof Error ? error.message : String(error)); process.exitCode = 1; }
}
