#!/usr/bin/env python3
"""
Recursively bundles all non-system Mach-O dynamic libraries (libmpv + transitive Homebrew deps)
into Lutra.app/Contents/Frameworks, rewrites all install names to @rpath/<lib>, strips host
Homebrew rpaths, ad-hoc signs every dylib, and verifies 100% zero external Homebrew references.
"""

import os
import re
import shutil
import stat
import subprocess
import sys
from collections import deque

SYSTEM_PREFIXES = ("/System/", "/usr/lib/")
HOMEBREW_PREFIX = os.environ.get("HOMEBREW_PREFIX", "/opt/homebrew")
SEARCH_DIRS = [
    os.path.join(HOMEBREW_PREFIX, "lib"),
    os.path.join(HOMEBREW_PREFIX, "opt/mpv/lib"),
    "/usr/local/lib",
]


def run_out(cmd):
    return subprocess.check_output(cmd, text=True, stderr=subprocess.STDOUT)


def parse_otool_deps(binary_path):
    out = run_out(["otool", "-L", binary_path])
    lines = out.splitlines()[1:]
    deps = []
    for line in lines:
        m = re.match(r"^\s*(.+?)\s+\(compatibility version", line)
        if m:
            deps.append(m.group(1).strip())
    return deps


def parse_rpaths(binary_path):
    out = run_out(["otool", "-l", binary_path])
    rpaths = []
    lines = out.splitlines()
    for i, line in enumerate(lines):
        if "cmd LC_RPATH" in line:
            for j in range(i + 1, min(i + 6, len(lines))):
                m = re.match(r"^\s*path\s+(.+?)\s+\(offset", lines[j])
                if m:
                    rpaths.append(m.group(1).strip())
                    break
    return rpaths


def resolve_dep(dep_str, parent_real_dir, parent_rpaths):
    if dep_str.startswith(SYSTEM_PREFIXES):
        return None
    if dep_str.startswith("/"):
        if os.path.exists(dep_str):
            return os.path.realpath(dep_str)
        return None

    if dep_str.startswith("@loader_path/"):
        rel = dep_str[len("@loader_path/"):]
        cand = os.path.normpath(os.path.join(parent_real_dir, rel))
        if os.path.exists(cand):
            return os.path.realpath(cand)

    if dep_str.startswith("@rpath/"):
        rel = dep_str[len("@rpath/"):]
        candidates = []
        for rp in parent_rpaths:
            if rp.startswith("@loader_path"):
                sub = rp.replace("@loader_path", parent_real_dir, 1)
                candidates.append(os.path.join(sub, rel))
            elif rp.startswith("/"):
                candidates.append(os.path.join(rp, rel))
        for sd in SEARCH_DIRS:
            candidates.append(os.path.join(sd, rel))
        for cand in candidates:
            if os.path.exists(cand):
                return os.path.realpath(cand)

    return None


def main():
    if len(sys.argv) < 2:
        print("Usage: BundleDylibs.py <PathToAppBundle>", file=sys.stderr)
        sys.exit(1)

    app_dir = os.path.abspath(sys.argv[1])
    contents_dir = os.path.join(app_dir, "Contents")
    macos_dir = os.path.join(contents_dir, "MacOS")
    fw_dir = os.path.join(contents_dir, "Frameworks")
    os.makedirs(fw_dir, exist_ok=True)

    executables = [os.path.join(macos_dir, f) for f in os.listdir(macos_dir) if not f.startswith(".")]
    if not executables:
        print("No executable found in Contents/MacOS", file=sys.stderr)
        sys.exit(1)
    main_bin = executables[0]

    # Map canonical basename -> real source path on disk
    bundled = {}
    # Map binary_in_bundle_or_real -> list of (raw_dep_string, target_basename)
    queue = deque()

    # Prefer Lutra's embedded windowless MoltenVK libmpv.2.dylib when built via Scripts/BuildMoltenVKLibmpv.sh
    project_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    embedded_mpv_cand = os.path.join(project_root, ".build", "embedded-mpv", "lib", "libmpv.2.dylib")
    embedded_mpv_real = os.path.realpath(embedded_mpv_cand) if os.path.exists(embedded_mpv_cand) else None

    # Seed with main executable
    main_rpaths = parse_rpaths(main_bin)
    main_rewrites = []
    for dep in parse_otool_deps(main_bin):
        real = resolve_dep(dep, os.path.dirname(main_bin), main_rpaths)
        if real:
            base = os.path.basename(real)
            if base.startswith("libmpv.") and embedded_mpv_real:
                real = embedded_mpv_real
                base = os.path.basename(real)
            main_rewrites.append((dep, base))
            if base not in bundled:
                bundled[base] = real
                queue.append((base, real))

    # Also seed dynamically loaded Vulkan-on-Metal driver (libMoltenVK.dylib) for libplacebo vo=gpu-next
    for mvk_cand in (
        os.path.join(HOMEBREW_PREFIX, "opt/molten-vk/lib/libMoltenVK.dylib"),
        os.path.join(HOMEBREW_PREFIX, "lib/libMoltenVK.dylib"),
        "/usr/local/opt/molten-vk/lib/libMoltenVK.dylib",
        "/usr/local/lib/libMoltenVK.dylib",
    ):
        if os.path.exists(mvk_cand):
            real_mvk = os.path.realpath(mvk_cand)
            bundled["libMoltenVK.dylib"] = real_mvk
            queue.append(("libMoltenVK.dylib", real_mvk))
            break

    dylib_rewrites = {}
    while queue:
        base, real_path = queue.popleft()
        rpaths = parse_rpaths(real_path)
        parent_dir = os.path.dirname(real_path)
        deps = parse_otool_deps(real_path)
        rewrites = []
        for idx, dep in enumerate(deps):
            # First entry in otool -L of a dylib is often its own LC_ID_DYLIB
            if idx == 0 and (os.path.basename(dep) == base or os.path.realpath(dep) == real_path if os.path.exists(dep) else False):
                continue
            resolved = resolve_dep(dep, parent_dir, rpaths)
            if resolved:
                dep_base = os.path.basename(resolved)
                rewrites.append((dep, dep_base))
                if dep_base not in bundled:
                    bundled[dep_base] = resolved
                    queue.append((dep_base, resolved))
        dylib_rewrites[base] = rewrites

    print(f"   Bundling {len(bundled)} dynamic libraries into Contents/Frameworks...")
    for base, src_real in sorted(bundled.items()):
        dst = os.path.join(fw_dir, base)
        shutil.copy2(src_real, dst)
        os.chmod(dst, stat.S_IRWXU | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)

    # Rewrite LC_ID_DYLIB, dependency paths, and rpaths for every bundled dylib
    for base in sorted(bundled.keys()):
        dst = os.path.join(fw_dir, base)
        cmd = ["install_name_tool", "-id", f"@rpath/{base}"]
        for raw_dep, dep_base in dylib_rewrites.get(base, []):
            if raw_dep != f"@rpath/{dep_base}":
                cmd.extend(["-change", raw_dep, f"@rpath/{dep_base}"])
        existing_rpaths = parse_rpaths(dst)
        for rp in existing_rpaths:
            if rp.startswith("/opt/homebrew") or rp.startswith("/usr/local"):
                cmd.extend(["-delete_rpath", rp])
        if "@loader_path" not in existing_rpaths:
            cmd.extend(["-add_rpath", "@loader_path"])
        cmd.append(dst)
        subprocess.check_call(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    # Rewrite main executable dependencies and remove /opt/homebrew rpaths
    cmd_main = ["install_name_tool"]
    for raw_dep, dep_base in main_rewrites:
        if raw_dep != f"@rpath/{dep_base}":
            cmd_main.extend(["-change", raw_dep, f"@rpath/{dep_base}"])
    for rp in parse_rpaths(main_bin):
        if rp.startswith("/opt/homebrew") or rp.startswith("/usr/local"):
            cmd_main.extend(["-delete_rpath", rp])
    if "@executable_path/../Frameworks" not in parse_rpaths(main_bin):
        cmd_main.extend(["-add_rpath", "@executable_path/../Frameworks"])
    cmd_main.append(main_bin)
    subprocess.check_call(cmd_main, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    # Sign every bundled dylib individually first
    for base in sorted(bundled.keys()):
        dst = os.path.join(fw_dir, base)
        subprocess.check_call(["codesign", "--force", "--sign", "-", dst], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    # Strict audit: verify zero /opt/homebrew or /usr/local paths remain anywhere!
    all_targets = [main_bin] + [os.path.join(fw_dir, b) for b in sorted(bundled.keys())]
    leaks = []
    for target in all_targets:
        for dep in parse_otool_deps(target):
            if dep.startswith("/opt/homebrew") or dep.startswith("/usr/local"):
                leaks.append((os.path.basename(target), dep))
        for rp in parse_rpaths(target):
            if rp.startswith("/opt/homebrew") or rp.startswith("/usr/local"):
                leaks.append((os.path.basename(target), f"LC_RPATH:{rp}"))

    if leaks:
        print("ERROR: External library leaks detected:", leaks, file=sys.stderr)
        sys.exit(1)

    print(f"   Verified 0 external Homebrew dependencies across {len(all_targets)} Mach-O binaries.")

    # Audit LC_BUILD_VERSION minos across main executable and all bundled dylibs
    def parse_minos(binary_path):
        out = run_out(["otool", "-l", binary_path])
        lines = out.splitlines()
        for i, line in enumerate(lines):
            if "LC_BUILD_VERSION" in line:
                for j in range(i + 1, min(i + 8, len(lines))):
                    m = re.match(r"^\s*minos\s+(\d+(?:\.\d+)*)", lines[j])
                    if m:
                        return m.group(1)
        return None

    def ver_tuple(v):
        return tuple(int(p) for p in v.split("."))

    main_minos = parse_minos(main_bin) or "unknown"
    higher_dylibs = []
    max_minos = main_minos if main_minos != "unknown" else "0.0"
    for target in all_targets[1:]:
        dm = parse_minos(target)
        if dm:
            if ver_tuple(dm) > ver_tuple(max_minos):
                max_minos = dm
            if main_minos != "unknown" and ver_tuple(dm) > ver_tuple(main_minos):
                higher_dylibs.append((os.path.basename(target), dm))
    if higher_dylibs:
        sample = ", ".join(f"{n} ({v})" for n, v in sorted(higher_dylibs, key=lambda x: ver_tuple(x[1]), reverse=True)[:5])
        print(
            f"   WARNING [minos]: main binary minos={main_minos}, but {len(higher_dylibs)} bundled dylib(s) require up to macOS {max_minos} (e.g. {sample}).",
            file=sys.stderr,
        )
        if "--strict-minos" in sys.argv:
            sys.exit(2)
    else:
        print(f"   Verified minos consistency: main={main_minos}, max bundled dylib={max_minos}.")


if __name__ == "__main__":
    main()
