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
def get_search_dirs():
    dirs = []
    hb_prefix = os.environ.get("HOMEBREW_PREFIX")
    if not hb_prefix:
        try:
            hb_prefix = subprocess.check_output(["brew", "--prefix"], text=True, stderr=subprocess.DEVNULL).strip()
        except Exception:
            hb_prefix = ""
    if hb_prefix:
        dirs.extend([
            os.path.join(hb_prefix, "lib"),
            os.path.join(hb_prefix, "opt/mpv/lib"),
        ])
    for d in ["/opt/homebrew/lib", "/opt/homebrew/opt/mpv/lib", "/usr/local/lib"]:
        if d not in dirs:
            dirs.append(d)
    return dirs


SEARCH_DIRS = get_search_dirs()


def run_out(cmd):
    return subprocess.check_output(cmd, text=True, stderr=subprocess.STDOUT)


def parse_otool_id(binary_path):
    try:
        out = run_out(["otool", "-D", binary_path])
        lines = [l.strip() for l in out.splitlines() if l.strip()]
        if len(lines) >= 2:
            return lines[1]
    except Exception:
        pass
    return None


def is_external_absolute_path(path):
    return path.startswith("/") and not path.startswith(SYSTEM_PREFIXES)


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

    # Seed with main executable
    main_rpaths = parse_rpaths(main_bin)
    main_rewrites = []
    for dep in parse_otool_deps(main_bin):
        real = resolve_dep(dep, os.path.dirname(main_bin), main_rpaths)
        if real:
            base = os.path.basename(real)
            main_rewrites.append((dep, base))
            if base not in bundled:
                bundled[base] = real
                queue.append((base, real))

    # Also seed dynamically loaded Vulkan-on-Metal driver (libMoltenVK.dylib) for libplacebo vo=gpu-next
    for mvk_cand in (
        "/opt/homebrew/opt/molten-vk/lib/libMoltenVK.dylib",
        "/opt/homebrew/lib/libMoltenVK.dylib",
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
            if idx == 0 and (dep == parse_otool_id(real_path) or os.path.basename(dep) == base):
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
            if is_external_absolute_path(rp):
                cmd.extend(["-delete_rpath", rp])
        if "@loader_path" not in existing_rpaths:
            cmd.extend(["-add_rpath", "@loader_path"])
        cmd.append(dst)
        subprocess.check_call(cmd)

    # Rewrite main executable dependencies and remove /opt/homebrew rpaths
    cmd_main = ["install_name_tool"]
    for raw_dep, dep_base in main_rewrites:
        if raw_dep != f"@rpath/{dep_base}":
            cmd_main.extend(["-change", raw_dep, f"@rpath/{dep_base}"])
    for rp in parse_rpaths(main_bin):
        if is_external_absolute_path(rp):
            cmd_main.extend(["-delete_rpath", rp])
    if "@executable_path/../Frameworks" not in parse_rpaths(main_bin):
        cmd_main.extend(["-add_rpath", "@executable_path/../Frameworks"])
    cmd_main.append(main_bin)
    subprocess.check_call(cmd_main)

    # Sign every bundled dylib individually first
    for base in sorted(bundled.keys()):
        dst = os.path.join(fw_dir, base)
        subprocess.check_call(["codesign", "--force", "--sign", "-", dst])

    # Strict audit: verify zero non-system absolute paths remain anywhere!
    all_targets = [main_bin] + [os.path.join(fw_dir, b) for b in sorted(bundled.keys())]
    leaks = []
    for target in all_targets:
        for dep in parse_otool_deps(target):
            if is_external_absolute_path(dep):
                leaks.append((os.path.basename(target), dep))
        for rp in parse_rpaths(target):
            if is_external_absolute_path(rp):
                leaks.append((os.path.basename(target), f"LC_RPATH:{rp}"))

    if leaks:
        print("ERROR: External library leaks detected:", leaks, file=sys.stderr)
        sys.exit(1)

    print(f"   Verified 0 external Homebrew dependencies across {len(all_targets)} Mach-O binaries.")


if __name__ == "__main__":
    main()
