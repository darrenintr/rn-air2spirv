# SPDX-License-Identifier: LGPL-3.0-or-later
"""Compare RADV pipeline creation from two local compiled Metal stages."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def compile_command(deps, binary):
    # Accept either cargo's release/deps or the split release/build layout.
    directories = sorted(deps.glob("*/*/out")) if deps.name == "build" else [deps]
    cmd = ["rustc", "--edition=2021", "-C", "opt-level=2", "-o", str(binary),
           str(Path(__file__).resolve().with_suffix(".rs"))]
    for folder in directories:
        cmd.extend(("-L", f"dependency={folder}"))
    for name in ("ash", "libloading", "metal2vulkan", "metal2vulkan_runtime", "libc"):
        found = [f for folder in directories for f in folder.glob(f"lib{name}-*.rlib")]
        if len(found) != 1:
            raise ValueError(f"expected one release rlib for {name}, found {len(found)}")
        cmd.extend(("--extern", f"{name}={found[0]}"))
    return cmd


def environment(run, mode):
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("RADV_", "MESA_", "VK_"))}
    env.update(MESA_SHADER_CACHE_DIR=str(run / "mesa"), XDG_CACHE_HOME=str(run / "xdg"),
               TMPDIR=str(run))
    if mode == "nir":
        env["RADV_PERFTEST"] = "nircache"
    return env


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def validate_cache(cache, expected):
    # Compare complete files, including the driver header and the compressed payload.
    sizes = {p.stat().st_size for p in expected}
    wanted = {digest(p) for p in expected}
    if len(wanted) != 2:
        raise ValueError("expected two distinct native shader files")
    actual = {digest(p) for p in cache.glob("*/*")
              if p.is_file() and p.stat().st_size in sizes}
    if not wanted <= actual:
        raise ValueError("missing or different native shader output")
    return sorted(wanted)


def trial(args, binary, run, mode):
    run.mkdir()
    cmd = [str(binary), str(args.vk), str(args.vertex), str(args.fragment),
           *map(str, args.formats)]
    with (run / "stdout").open("w") as out, (run / "stderr").open("w") as err:
        result = subprocess.run(cmd, cwd=run, env=environment(run, mode), stdout=out, stderr=err)
    if result.returncode:
        raise RuntimeError(f"compiler exited with {result.returncode}, see {run / 'stderr'}")
    steps = [json.loads(line) for line in (run / "stdout").read_text().splitlines()
             if line.startswith("{")]
    if [step["format"] for step in steps] != list(args.formats):
        raise ValueError("unexpected pipeline results")
    matched = validate_cache(run / "mesa" / "mesa_shader_cache", args.expected)
    report = dict(mode=mode, steps=steps, matched_sha256=matched)
    (run / "result.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("vk", "deps", "vertex", "fragment", "output"):
        parser.add_argument("--" + name, required=True, type=Path)
    parser.add_argument("--expected", required=True, nargs=2, type=Path)
    parser.add_argument("--formats", nargs=2, type=int, default=[80, 115])
    parser.add_argument("--pairs", type=int, default=1)
    args = parser.parse_args()
    if args.pairs < 1 or len(set(args.formats)) != 2:
        parser.error("use at least one pair and two distinct color formats")
    for name in ("vertex", "fragment", "vk", "deps", "output"):
        setattr(args, name, getattr(args, name).resolve(strict=True))
    for path in (args.vertex, args.fragment, *args.expected,
                 args.vk / "libvulkan.1.dylib", args.vk / "libvulkan_radeon.dylib"):
        if not path.is_file():
            parser.error(f"missing input {path.name}")
    if digest(args.expected[0]) == digest(args.expected[1]):
        parser.error("two distinct reference files are required")
    work = Path(tempfile.mkdtemp(prefix="replay.", dir=args.output))
    print(f"Local results in {work}", file=sys.stderr, flush=True)
    binary = work / "compile-pair"
    subprocess.run(compile_command(args.deps, binary), check=True)
    for index in range(args.pairs):
        for mode in (("base", "nir") if index % 2 == 0 else ("nir", "base")):
            trial(args, binary, work / f"{index + 1}-{mode}", mode)


if __name__ == "__main__":
    main()
