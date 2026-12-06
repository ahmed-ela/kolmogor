#!/usr/bin/env python3
"""Compile-time static hazard checker, formal lifecycle verifier, and LLVM IR coroutine DSE verifier for Kolmogor.

Checks:
  1. Static crash-hazard invariants across Sources/AutomationCore and Sources/Computa:
     - No `lazy var` accessed inside `deinit` (prevents dealloc-time object resurrection / UAF)
     - No `Task { ... self ... }` spawned inside `deinit`
     - No `URLSession(..., delegate: self, ...)` (prevents retain cycle + deinit resurrection UAF)
     - No unsynchronized stored `var` on `@unchecked Sendable` classes
     - No non-`@Sendable` background Objective-C callbacks (`ASWebAuthenticationSession`,
       `AVAudioNode.installTap`, `AVCaptureDevice.requestAccess`, `SFSpeechRecognizer.requestAuthorization`)
       which trigger Swift 6 `@MainActor` isolation SIGTRAPs when delivered off the main queue
     - No `nonisolated(unsafe)`, `DispatchQueue.main.sync`, `unowned`, `fatalError(`, or `withUnsafe*Continuation`
  2. Formal explicit-state lifecycle model checking (`--model-check`)
  3. Strict compiler warnings gate (`swift build -Xswiftc -warnings-as-errors`)
  4. LLVM IR formal differential check (`--ir-audit [singlefile|wmo|both]`):
     - Probes whether the active `swiftc` has the Apple Swift 6.3/6.4 LLVM 21 DSEPass + `coro.end.async` bug
     - Compares `-O` vs `-O -Xllvm -dse-memoryssa-walklimit=0` LLVM IR across every `swifttailcc`
       async function and verifies 0 caller/reloaded-`@out`/heap store bytes are dropped on
       coroutine returns.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time
from pathlib import Path

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(line_buffering=True)

REPO = Path(__file__).resolve().parent.parent
SOURCES = REPO / "Sources"


def strip_comments_and_strings_line(line: str) -> str:
    s = line.strip()
    if s.startswith("//") or s.startswith("///"):
        return ""
    out: list[str] = []
    i = 0
    in_str = False
    escape = False
    while i < len(line):
        ch = line[i]
        if in_str:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == "\"":
                in_str = False
        else:
            if ch == "\"":
                in_str = True
                out.append("\"\"")
            elif ch == "/" and i + 1 < len(line) and line[i + 1] == "/":
                break
            else:
                out.append(ch)
        i += 1
    return "".join(out)


def find_matching_delimiter(src: str, open_idx: int, open_ch: str, close_ch: str) -> int:
    depth = 0
    i = open_idx
    in_str = False
    escape = False
    while i < len(src):
        ch = src[i]
        if in_str:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == "\"":
                in_str = False
        else:
            if ch == "\"":
                in_str = True
            elif ch == open_ch:
                depth += 1
            elif ch == close_ch:
                depth -= 1
                if depth == 0:
                    return i
        i += 1
    return len(src) - 1


def extract_brace_block(src: str, open_brace_idx: int) -> str:
    close_idx = find_matching_delimiter(src, open_brace_idx, "{", "}")
    return src[open_brace_idx : close_idx + 1]


def _check_background_objc_callbacks(src: str, rel: str) -> list[str]:
    """Flag non-@Sendable inline closures passed to Objective-C APIs delivered off the main queue."""
    violations: list[str] = []
    specs = [
        (
            "ASWebAuthenticationSession completion handler",
            re.compile(r"\bASWebAuthenticationSession\s*\("),
            "completionHandler",
        ),
        (
            "AVAudioNode.installTap block",
            re.compile(r"\.\s*installTap\s*\("),
            "block",
        ),
        (
            "AVCaptureDevice.requestAccess completion handler",
            re.compile(r"\bAVCaptureDevice\s*\.\s*requestAccess\s*\("),
            "completionHandler",
        ),
        (
            "SFSpeechRecognizer.requestAuthorization handler",
            re.compile(r"\bSFSpeechRecognizer\s*\.\s*requestAuthorization\b"),
            None,
        ),
    ]

    for label, pattern, param_name in specs:
        for m in pattern.finditer(src):
            line_no = src[: m.start()].count("\n") + 1
            tail = src[m.end() :]
            closure_header: str | None = None

            if src[m.end() - 1] == "(":
                open_paren = m.end() - 1
                close_paren = find_matching_delimiter(src, open_paren, "(", ")")
                arg_text = src[open_paren + 1 : close_paren]
                after_paren = src[close_paren + 1 :]
                trailing = re.match(r"\s*\{([^\n]*)", after_paren)
                if trailing:
                    closure_header = trailing.group(1)
                elif param_name:
                    labeled = re.search(rf"\b{param_name}\s*:\s*\{{([^\n]*)", arg_text)
                    if labeled:
                        closure_header = labeled.group(1)
            else:
                direct = re.match(r"\s*(?:\(\s*)?\{([^\n]*)", tail)
                if direct:
                    closure_header = direct.group(1)

            if closure_header is not None and "@Sendable" not in closure_header:
                violations.append(
                    f"{rel}:{line_no}: {label} must be `@Sendable` "
                    "(background delivery triggers Swift 6 @MainActor isolation SIGTRAP)"
                )

    return violations


def run_static_audit(root: Path = SOURCES) -> list[str]:
    violations: list[str] = []
    swift_files = sorted(root.rglob("*.swift"))

    for path in swift_files:
        src = path.read_text(encoding="utf-8")
        try:
            rel = str(path.relative_to(REPO))
        except ValueError:
            rel = str(path.relative_to(root))
        lines = src.splitlines()

        # 1. deinit accessing lazy var or capturing self in Task
        lazy_vars = set(re.findall(r"\blazy\s+var\s+(\w+)", src))
        for m in re.finditer(r"\bdeinit\s*\{", src):
            body = extract_brace_block(src, m.end() - 1)
            line_no = src[: m.start()].count("\n") + 1
            for lv in sorted(lazy_vars):
                if re.search(rf"\b{re.escape(lv)}\b", body):
                    violations.append(
                        f"{rel}:{line_no}: deinit accesses `lazy var {lv}` "
                        "(lazy initialization inside deinit can resurrect a refcount-0 object and cause UAF)"
                    )
            if re.search(r"\bTask\s*(?:\.\s*detached)?\s*\{[^}]*\bself\b", body, re.S):
                violations.append(
                    f"{rel}:{line_no}: deinit spawns a Task referencing `self`"
                )

        # 2. URLSession(..., delegate: self, ...)
        for m in re.finditer(r"URLSession\([^)]*delegate:\s*self\b", src):
            line_no = src[: m.start()].count("\n") + 1
            violations.append(
                f"{rel}:{line_no}: URLSession retains `delegate: self` strongly "
                "(creates retain cycle and UAF risk on invalidation; use a dedicated delegate helper)"
            )

        # 3. Non-@Sendable Objective-C callbacks delivered off the main queue
        #    (Background delivery traps with Swift 6 @MainActor isolation SIGTRAP)
        violations.extend(_check_background_objc_callbacks(src, rel))

        # 4. @unchecked Sendable class with unsynchronized stored var
        for m in re.finditer(
            r"(?:final\s+)?class\s+(\w+)[^{]*@unchecked\s+Sendable[^{]*\{", src
        ):
            name = m.group(1)
            body = extract_brace_block(src, m.end() - 1)
            line_no = src[: m.start()].count("\n") + 1
            has_sync = bool(
                re.search(
                    r"\b(?:NSLock|OSAllocatedUnfairLock|os_unfair_lock|DispatchQueue|Mutex|withLock|NSCondition|DispatchSemaphore)\b",
                    body,
                )
            )
            if has_sync:
                continue
            depth = 0
            for offset, raw_line in enumerate(body.splitlines()):
                stripped = raw_line.strip()
                if depth == 1 and not stripped.startswith("//"):
                    if re.match(
                        r"^(?:(?:private|fileprivate|internal|public|open)(?:\(set\))?\s+)*(?:lazy\s+)?var\s+\w+",
                        stripped,
                    ):
                        before_eq = stripped.split("=", 1)[0]
                        if "{" not in before_eq:
                            violations.append(
                                f"{rel}:{line_no + offset}: `@unchecked Sendable` class `{name}` "
                                f"has unsynchronized stored property: `{stripped[:80]}`"
                            )
                depth += raw_line.count("{") - raw_line.count("}")

        # 5. Line-by-line banned crash hazards
        for idx, raw_line in enumerate(lines, 1):
            clean = strip_comments_and_strings_line(raw_line)
            if not clean:
                continue
            if re.search(r"\bnonisolated\s*\(\s*unsafe\s*\)", clean):
                violations.append(
                    f"{rel}:{idx}: `nonisolated(unsafe)` bypasses concurrency checks"
                )
            if "DispatchQueue.main.sync" in clean:
                violations.append(
                    f"{rel}:{idx}: `DispatchQueue.main.sync` risks main-thread deadlock"
                )
            if re.search(r"\bfatalError\s*\(", clean):
                violations.append(f"{rel}:{idx}: `fatalError(` in production target")
            if re.search(r"\bwithUnsafe(?:Throwing)?Continuation\b", clean):
                violations.append(
                    f"{rel}:{idx}: use `withCheckedContinuation` instead of unsafe continuation"
                )
            if re.search(r"(?:\[\s*unowned\b|,\s*unowned\b|\bunowned\s+(?:let|var)\b)", clean):
                violations.append(
                    f"{rel}:{idx}: `unowned` reference risks trap/UAF; prefer `weak`"
                )

    return violations


def run_warnings_as_errors() -> bool:
    print("==> Running strict Swift 6 build (`swift build -Xswiftc -warnings-as-errors`)...")
    t0 = time.time()
    res = subprocess.run(
        ["swift", "build", "-Xswiftc", "-warnings-as-errors"],
        cwd=REPO,
        capture_output=True,
        text=True,
    )
    dt = time.time() - t0
    if res.returncode != 0:
        print(f"FAIL: strict build failed in {dt:.1f}s")
        combined = (res.stdout + "\n" + res.stderr).splitlines()
        diags = [l for l in combined if re.search(r"\.swift:\d+:\d+:\s*(?:error|warning):", l)]
        if diags:
            for d in diags[:40]:
                print("  ", d)
        else:
            print(res.stdout[-2000:])
            print(res.stderr[-2000:])
        return False
    print(f"PASS: zero-warning strict build succeeded in {dt:.1f}s")
    return True


def run_model_check() -> bool:
    script = REPO / "Scripts" / "verify-lifecycle-models.py"
    print("==> Running formal explicit-state lifecycle model checker...")
    res = subprocess.run([sys.executable, str(script)], cwd=REPO)
    return res.returncode == 0


def probe_compiler_coro_dse_bug() -> bool:
    """Returns True if the active swiftc reproduces the Swift 6.3/6.4 LLVM 21 DSEPass + coro.end.async bug."""
    repro = """
struct Item: Sendable { let a: String; let b: String }
struct Report: Sendable { let issues: [String]; var items: [Item] }
actor Probe {
    var flag = false
    @inline(never) func prep() async {}
    @inline(never) func finish() async -> Report { Report(issues: ["x"], items: []) }
    func run() async -> Report {
        let items = [Item(a: "1", b: "2")]
        let task = Task { () -> Report in
            await self.prep()
            self.flag = true
            var report = await self.finish()
            if report.issues.isEmpty { report.items = items }
            return report
        }
        return await task.value
    }
}
@main struct Main {
    static func main() async {
        let r = await Probe().run()
        if r.items.count != 0 { fatalError() }
    }
}
"""
    with tempfile.TemporaryDirectory(prefix="kolmogor-dse-probe-") as tmp:
        src = Path(tmp) / "probe.swift"
        exe = Path(tmp) / "probe"
        src.write_text(repro)
        comp = subprocess.run(
            ["swiftc", "-O", "-parse-as-library", str(src), "-o", str(exe)],
            capture_output=True,
            text=True,
        )
        if comp.returncode != 0:
            return False
        run = subprocess.run([str(exe)], capture_output=True)
        return run.returncode != 0


def _store_size(stmt: str) -> int:
    m = re.match(
        r"store\s+(?:volatile\s+)?(<(\d+)\s*x\s*([^>]+)>|ptr|i(\d+)|double|float)", stmt
    )
    if not m:
        return 8
    if m.group(2):
        cnt = int(m.group(2))
        elem = m.group(3).strip()
        eb = (
            8
            if elem in ("ptr", "double")
            else (
                4
                if elem == "float"
                else (int(elem[1:]) // 8 if elem.startswith("i") else 8)
            )
        )
        return cnt * max(1, eb)
    if m.group(1) in ("ptr", "double"):
        return 8
    if m.group(1) == "float":
        return 4
    if m.group(4):
        return max(1, int(m.group(4)) // 8)
    return 8


_DEF_RE = re.compile(r"^define\s+.*?swifttailcc\s+void\s+@(\"[^\"]+\"|[^\s(]+)\((.*)\)")


def _parse_swifttailcc(ll_path: Path) -> dict[str, list[str]]:
    funcs: dict[str, list[str]] = {}
    cur = None
    lines: list[str] = []
    with ll_path.open("r", errors="replace") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if cur is None:
                m = _DEF_RE.match(line)
                if m:
                    cur = m.group(1).strip("\"")
                    lines = [line]
            else:
                lines.append(line)
                if line == "}":
                    funcs[cur] = lines
                    cur = None
                    lines = []
    return funcs


def _analyze_external_return_stores(lines: list[str]) -> tuple[int, list[tuple[int, str, str]]]:
    body = "\n".join(lines)
    if "musttail call swifttailcc void %" not in body:
        return 0, []
    hdr = lines[0]
    m = _DEF_RE.match(hdr)
    async_param = None
    other_ptr_params: set[str] = set()
    if m:
        for arg in m.group(2).split(","):
            am = re.search(r"(%[^\s,]+)\s*$", arg.strip())
            if not am:
                continue
            p = am.group(1)
            if "swiftasync" in arg:
                async_param = p
            elif "ptr" in arg:
                other_ptr_params.add(p)
    defs: dict[str, str] = {}
    for l in lines[1:]:
        dm = re.match(r"^\s+(%[^\s=]+)\s*=\s*(.+)$", l)
        if dm:
            defs[dm.group(1)] = dm.group(2).strip()

    def classify(ptr: str) -> str:
        seen: set[str] = set()
        cur = ptr
        while cur and cur not in seen:
            seen.add(cur)
            if cur == async_param:
                return "ASYNC_FRAME"
            if cur in other_ptr_params:
                return "CALLER_PARAM"
            rhs = defs.get(cur)
            if not rhs:
                return "OTHER"
            if rhs.startswith("alloca "):
                return "ALLOCA"
            if any(
                k in rhs
                for k in (
                    "@swift_task_alloc",
                    "@swift_allocObject",
                    "@swift_initStackObject",
                    "@swift_slowAlloc",
                    "@llvm.swift.async.context.addr",
                    "@swift_allocError",
                )
            ):
                return "LOCAL_ALLOC"
            if rhs.startswith("getelementptr"):
                gm = re.search(r"getelementptr\b[^,]+,\s*ptr\s+(%[^\s,]+|@[^\s,]+)", rhs)
                if gm:
                    cur = gm.group(1)
                    continue
            if rhs.startswith("load ptr, ptr "):
                lm = re.search(r"load ptr,\s*ptr\s+(%[^\s,]+)", rhs)
                if lm:
                    src = lm.group(1)
                    if src == async_param:
                        return "PARENT_ASYNC_CTX"
                    if classify(src) == "ASYNC_FRAME":
                        return "RELOADED_PTR"
                    return "HEAP_LOAD"
            return "OTHER"
        return "OTHER"

    total = 0
    kept: list[tuple[int, str, str]] = []
    for l in lines[1:]:
        s = l.strip()
        if not s.startswith("store ") or ".spill." in s or "async.ctx" in s or "poison" in s:
            continue
        sm = re.search(r",\s*ptr\s+(%[^\s,]+|@[^\s,]+)", s)
        if not sm:
            continue
        kind = classify(sm.group(1))
        if kind in ("CALLER_PARAM", "RELOADED_PTR", "HEAP_LOAD"):
            sz = _store_size(s)
            total += sz
            kept.append((sz, kind, s))
    return total, kept


def _find_resource_bundle_accessor() -> Path | None:
    build_dir = REPO / ".build"
    if not build_dir.exists():
        return None
    for p in sorted(build_dir.rglob("resource_bundle_accessor.swift")):
        if "testable" in str(p) or "Tests" in str(p):
            continue
        if "Kolmogor_Computa" in p.read_text(encoding="utf-8", errors="ignore"):
            return p
    return None


def _swift_plugin_flags(sdk: str) -> list[str]:
    sample = next((SOURCES / "AutomationCore").rglob("*.swift"))
    probe = subprocess.run(
        [
            "swiftc", "-###", "-O", "-swift-version", "6",
            "-sdk", sdk, "-target", "arm64-apple-macosx14.0", "-c", str(sample),
        ],
        capture_output=True,
        text=True,
    )
    flags: list[str] = []
    for line in (probe.stdout + "\n" + probe.stderr).splitlines():
        if "swift-frontend" in line and "-frontend" in line:
            toks = shlex.split(line)
            i = 0
            while i < len(toks):
                if toks[i] in ("-plugin-path", "-external-plugin-path", "-in-process-plugin-server-path"):
                    flags += [toks[i], toks[i + 1]]
                    i += 2
                else:
                    i += 1
            break
    return flags


def run_ir_audit(mode: str) -> list[str]:
    print(f"==> Running LLVM IR coroutine DSE audit (mode={mode})...")
    bug_present = probe_compiler_coro_dse_bug()
    ver = subprocess.check_output(["swift", "--version"], stderr=subprocess.DEVNULL, text=True).splitlines()[0]
    print(f"    Toolchain: {ver}")
    bug_label = "YES" if bug_present else "NO"
    print(f"    Compiler exhibits LLVM 21 DSEPass+coro.end.async bug: {bug_label}")

    sdk = subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip()
    frontend = subprocess.check_output(["xcrun", "--find", "swift-frontend"], text=True).strip()
    plugin_flags = _swift_plugin_flags(sdk)
    ac_files = sorted((SOURCES / "AutomationCore").rglob("*.swift"))
    comp_files = sorted((SOURCES / "Computa").rglob("*.swift"))
    rba = _find_resource_bundle_accessor()
    if rba is None:
        subprocess.run(["swift", "build"], cwd=REPO, check=True, stdout=subprocess.DEVNULL)
        rba = _find_resource_bundle_accessor()
    if rba:
        comp_files.append(rba)

    violations: list[str] = []
    with tempfile.TemporaryDirectory(prefix="kolmogor-ir-audit-") as tmp_s:
        tmp = Path(tmp_s)
        mod_dir = tmp / "modules"
        mod_dir.mkdir()
        subprocess.run(
            [
                "swiftc", "-O", "-swift-version", "6", "-strict-concurrency=complete",
                "-DSWIFT_PACKAGE", "-sdk", sdk, "-target", "arm64-apple-macosx14.0",
                "-module-name", "AutomationCore", "-parse-as-library",
                "-emit-module", "-emit-module-path", str(mod_dir / "AutomationCore.swiftmodule"),
            ]
            + [str(f) for f in ac_files],
            check=True,
            capture_output=True,
            text=True,
        )

        def compare_ll_pair(label: str, ll_o: Path, ll_nodse: Path) -> None:
            fa = _parse_swifttailcc(ll_o)
            fb = _parse_swifttailcc(ll_nodse)
            for name, ba in fa.items():
                if name not in fb:
                    continue
                ta, _ = _analyze_external_return_stores(ba)
                tb, _ = _analyze_external_return_stores(fb[name])
                if ta < tb:
                    dem = subprocess.check_output(
                        ["swift", "demangle"], input=name.encode()
                    ).decode().strip()
                    violations.append(
                        f"[{label}] {dem}: -O writes {ta}B vs no-DSE {tb}B (dropped {tb - ta}B on coroutine return)"
                    )

        if mode in ("singlefile", "both"):
            for mod_name, files, incs in [
                ("AutomationCore", ac_files, ()),
                ("Computa", comp_files, (mod_dir,)),
            ]:
                out_a, out_b = tmp / f"sf_{mod_name}_O", tmp / f"sf_{mod_name}_noDSE"
                out_a.mkdir(); out_b.mkdir()
                all_str = [str(f) for f in files]
                base = [
                    frontend, "-emit-ir", "-O", "-swift-version", "6",
                    "-strict-concurrency=complete", "-D", "SWIFT_PACKAGE",
                    "-sdk", sdk, "-target", "arm64-apple-macosx14.0",
                    "-module-name", mod_name, "-parse-as-library",
                ] + plugin_flags
                for inc in incs:
                    base += ["-I", str(inc)]

                def compile_one(job):
                    f, odir, extra = job
                    key = re.sub(r"[^A-Za-z0-9_.-]+", "_", str(f.name))
                    out_ll = odir / f"{key}_{abs(hash(str(f))) % 100000}.ll"
                    cmd = base + list(extra) + ["-primary-file", str(f)] + [x for x in all_str if x != str(f)] + ["-o", str(out_ll)]
                    r = subprocess.run(cmd, capture_output=True, text=True)
                    if r.returncode != 0:
                        raise RuntimeError(f"Failed {f}: {r.stderr[-800:]}")
                    return f, extra, out_ll

                t0 = time.time()
                jobs = [(f, out_a, ()) for f in files] + [
                    (f, out_b, ("-Xllvm", "-dse-memoryssa-walklimit=0")) for f in files
                ]
                map_a, map_b = {}, {}
                with concurrent.futures.ThreadPoolExecutor(max_workers=max(4, (os.cpu_count() or 8) - 2)) as ex:
                    for f, extra, ll in ex.map(compile_one, jobs):
                        (map_b if extra else map_a)[f] = ll
                for f in files:
                    compare_ll_pair(f"singlefile/{mod_name}/{f.name}", map_a[f], map_b[f])
                print(f"    singlefile {mod_name}: audited {len(files)} files in {time.time() - t0:.1f}s")

        if mode in ("wmo", "both"):
            for mod_name, files, incs in [
                ("AutomationCore", ac_files, ()),
                ("Computa", comp_files, (mod_dir,)),
            ]:
                ll_a = tmp / f"wmo_{mod_name}_O.ll"
                ll_b = tmp / f"wmo_{mod_name}_noDSE.ll"

                def compile_wmo(tag: str, out_ll: Path, extra: tuple[str, ...]) -> None:
                    ts = time.time()
                    cmd = [
                        "swiftc", "-O", "-wmo", "-swift-version", "6",
                        "-strict-concurrency=complete", "-DSWIFT_PACKAGE",
                        "-sdk", sdk, "-target", "arm64-apple-macosx14.0",
                        "-module-name", mod_name, "-parse-as-library",
                        "-emit-ir", "-o", str(out_ll),
                    ]
                    for inc in incs:
                        cmd += ["-I", str(inc)]
                    cmd += list(extra) + [str(f) for f in files]
                    r = subprocess.run(cmd, capture_output=True, text=True)
                    if r.returncode != 0 or not out_ll.is_file():
                        raise RuntimeError(
                            f"WMO failed ({mod_name}/{tag}, rc={r.returncode}, exists={out_ll.is_file()}): "
                            f"{(r.stderr or r.stdout)[-1200:]}"
                        )
                    print(f"      wmo {mod_name} [{tag}]: {out_ll.stat().st_size // (1024 * 1024)} MiB IR in {time.time() - ts:.1f}s")

                t0 = time.time()
                # Run the two WMO passes sequentially to keep peak memory and TMPDIR pressure bounded on 16 GiB hosts.
                compile_wmo("-O", ll_a, ())
                compile_wmo("-O no-DSE", ll_b, ("-Xllvm", "-dse-memoryssa-walklimit=0"))
                compare_ll_pair(f"wmo/{mod_name}", ll_a, ll_b)
                ll_a.unlink(missing_ok=True)
                ll_b.unlink(missing_ok=True)
                print(f"    wmo {mod_name}: audited {len(files)} files in {time.time() - t0:.1f}s")

    return violations


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--static", action="store_true", help="Run static Swift crash-hazard audit")
    ap.add_argument("--model-check", action="store_true", help="Run formal lifecycle state-machine model checker")
    ap.add_argument("--warnings", action="store_true", help="Run `swift build -Xswiftc -warnings-as-errors`")
    ap.add_argument(
        "--ir-audit",
        choices=["singlefile", "wmo", "both"],
        default=None,
        help="Run LLVM IR differential coroutine DSE verifier",
    )
    ap.add_argument("--all", action="store_true", help="Run static audit, model check, strict warnings build, and WMO IR audit")
    args = ap.parse_args()

    if not (args.static or args.model_check or args.warnings or args.ir_audit or args.all):
        args.static = True
        args.model_check = True
        args.warnings = True

    failed = False
    if args.static or args.all:
        print("==> Running static Swift crash-hazard audit...")
        v = run_static_audit()
        if v:
            print(f"FAIL: {len(v)} static crash-hazard violation(s):")
            for item in v:
                print("  -", item)
            failed = True
        else:
            print("PASS: 0 static crash-hazard violations")

    if args.model_check or args.all:
        if not run_model_check():
            failed = True

    if args.warnings or args.all:
        if not run_warnings_as_errors():
            failed = True

    ir_mode = args.ir_audit or ("wmo" if args.all else None)
    if ir_mode:
        v = run_ir_audit(ir_mode)
        if v:
            print(f"FAIL: {len(v)} LLVM IR coroutine DSE miscompilation(s) detected:")
            for item in v:
                print("  -", item)
            failed = True
        else:
            print(f"PASS: 0 LLVM IR coroutine DSE miscompilations detected ({ir_mode})")

    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
