#!/usr/bin/env python3
"""Build libmuse_wakeword.a for iOS arm64 (deployment target 12.2) using Xcode 26.5."""

from __future__ import annotations

import concurrent.futures
import glob
import hashlib
import os
import re
import subprocess
import tempfile
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SDK_REPO = Path("/tmp/muse-gadget-sdk")
WW_DIR = SDK_REPO / "esp32" / "components" / "muse_wakeword"
LINUX_WW_DIR = SDK_REPO / "linux" / "wakeword"
BRIDGE_SRC = ROOT / "MuseBleProbe" / "WakeWordBridge.c"
DEPS_DIR = Path("/tmp/muse-wakeword-deps")
OUT_DIR = ROOT / "MuseBleProbe" / "Vendor"

XCODE_DEV = Path("/Applications/Xcode_26.5.app/Contents/Developer")
IOS_SDK = XCODE_DEV / "Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"
TOOLCHAIN = XCODE_DEV / "Toolchains/XcodeDefault.xctoolchain/usr/bin"
CC = str(TOOLCHAIN / "clang")
CXX = str(TOOLCHAIN / "clang++")
LIBTOOL = str(TOOLCHAIN / "libtool")

REGISTRY = "https://components-file.espressif.com/components"
ARCHIVES = [
    (
        "pytorch/executorch",
        "1.6.0-dev.20261112",
        "pytorch__executorch-v1.6.0-dev.20261112.zip",
        "7885747a7a47fe81b72f52b52884c122439a3304b117d0774dc05af3e03ba312",
    ),
    (
        "espressif/esp-nn",
        "1.5.0",
        "espressif__esp-nn-v1.5.0.zip",
        "50bdc2b89b54c1fae5d308a5961bb7a261453bbcc4e384ff1c696dea7514e1ce",
    ),
    (
        "esphome/esp-micro-speech-features",
        "1.2.3",
        "esphome__esp-micro-speech-features-v1.2.3.zip",
        "052a8f32e7a82f49593bfdc067638a8cee6542443726d1a7e5b01b3bd9d67eac",
    ),
]


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest().lower()


def fetch_and_unpack(src_root: Path) -> tuple[Path, Path, Path]:
    DEPS_DIR.mkdir(parents=True, exist_ok=True)
    dirs = {}
    for name, version, filename, expected_sha in ARCHIVES:
        archive = DEPS_DIR / filename
        if not archive.is_file() or sha256_file(archive) != expected_sha:
            url = f"{REGISTRY}/{name}/{version}/{filename}"
            print(f"Downloading {name} {version} ...", flush=True)
            tmp = archive.with_suffix(".part")
            urllib.request.urlretrieve(url, tmp)
            actual = sha256_file(tmp)
            if actual != expected_sha:
                tmp.unlink(missing_ok=True)
                raise RuntimeError(f"SHA-256 mismatch for {filename}: {actual} != {expected_sha}")
            tmp.replace(archive)
        short = name.split("/", 1)[1]
        dest = src_root / short
        dest.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(archive) as zf:
            zf.extractall(dest)
        dirs[short] = dest
    return dirs["executorch"], dirs["esp-nn"], dirs["esp-micro-speech-features"]


def parse_cmake_list(cmake_text: str, var_name: str) -> list[str]:
    m = re.search(rf"set\({re.escape(var_name)}\s+(.*?)\)", cmake_text, re.S)
    if not m:
        raise RuntimeError(f"Could not find {var_name} in et_generated.cmake")
    return re.findall(r'"(src/[^"]+)"', m.group(1))


def main() -> None:
    if not WW_DIR.is_dir() or not LINUX_WW_DIR.is_dir():
        raise RuntimeError(f"muse-gadget-sdk not found at {SDK_REPO}")

    OUT_DIR.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="ww-ios-") as work_str:
        work = Path(work_str).resolve()
        src_dir = work / "src"
        obj_dir = work / "obj"
        src_dir.mkdir()
        obj_dir.mkdir()

        et_dir, nn_dir, mf_dir = fetch_and_unpack(src_dir)
        cmake_text = (et_dir / "et_generated.cmake").read_text(encoding="utf-8")
        et_core = parse_cmake_list(cmake_text, "ET_CORE_SRCS")
        et_espnn = parse_cmake_list(cmake_text, "ET_ESPNN_SRCS")

        common_flags = [
            "-target", "arm64-apple-ios12.2",
            "-isysroot", str(IOS_SDK),
            "-O2",
            "-ffunction-sections",
            "-fdata-sections",
            "-DNDEBUG",
            "-w",
            "-Daligned_alloc=muse_aligned_alloc",
        ]
        et_defs = [
            "-DC10_USING_CUSTOM_GENERATED_MACROS",
            "-DET_USE_BUILTIN_FUNCTION_NAME=0",
            "-DFLATBUFFERS_MAX_ALIGNMENT=1024",
            "-DET_ENABLE_PROGRAM_VERIFICATION=1",
            "-DET_LOG_ENABLED=0",
            "-DET_MIN_LOG_LEVEL=Error",
        ]
        cxx_flags = ["-std=c++17", "-fno-exceptions", "-fno-rtti", "-fno-threadsafe-statics"]
        inc_et = [f"-I{et_dir / 'include'}", f"-I{et_dir / 'priv_include'}"]
        inc_nn = [f"-I{nn_dir / 'include'}", f"-I{nn_dir / 'src' / 'common'}"]
        inc_mf = [f"-I{mf_dir / 'include'}"]

        jobs: list[tuple[list[str], Path]] = []

        def add_job(compiler: str, src_path: Path, extra: list[str], is_cxx: bool = False) -> None:
            digest = hashlib.sha256(str(src_path).encode()).hexdigest()[:12]
            obj_path = obj_dir / f"{digest}-{src_path.name}.o"
            cmd = [compiler, *common_flags]
            if is_cxx:
                cmd.extend(cxx_flags)
            elif src_path.suffix.lower() not in (".s",):
                cmd.append("-std=c11")
            cmd.extend([*extra, "-c", str(src_path), "-o", str(obj_path)])
            jobs.append((cmd, obj_path))

        for rel in [*et_core, *et_espnn]:
            add_job(CXX, et_dir / rel, [f"-I{WW_DIR / 'host'}", *inc_et, *inc_nn, *et_defs], is_cxx=True)
        add_job(CXX, WW_DIR / "host" / "et_pal.cpp", [*inc_et, *et_defs], is_cxx=True)

        nn_sources = [
            *[Path(p) for p in glob.glob(str(nn_dir / "src" / "*" / "*_ansi.c"))],
            nn_dir / "src" / "convolution" / "esp_nn_conv_opt.c",
            nn_dir / "src" / "convolution" / "esp_nn_depthwise_conv_opt.c",
            nn_dir / "src" / "softmax" / "esp_nn_softmax_opt.c",
            nn_dir / "src" / "common" / "esp_nn_multicore.c",
        ]
        for s in nn_sources:
            add_job(CC, s, [f"-I{WW_DIR / 'host'}", *inc_nn, "-DCONFIG_NN_OPTIMIZED=1"])

        for s in sorted((mf_dir / "src").glob("*.c")):
            add_job(CC, s, [*inc_mf, f"-I{mf_dir / 'src'}"])

        add_job(CC, WW_DIR / "ww_frontend.c", [f"-I{WW_DIR}", f"-I{WW_DIR / 'include'}", *inc_mf, "-ffp-contract=off"])
        add_job(CC, WW_DIR / "ww_detector.c", [f"-I{WW_DIR}", f"-I{WW_DIR / 'include'}"])
        add_job(CXX, WW_DIR / "ww_runner_espnn.cpp", [f"-I{WW_DIR}", f"-I{WW_DIR / 'include'}", *inc_et, *et_defs], is_cxx=True)
        add_job(CC, LINUX_WW_DIR / "ww_resample.c", ["-ffp-contract=off"])
        add_job(CC, BRIDGE_SRC, [f"-I{WW_DIR / 'include'}"])

        pte = WW_DIR / "models" / "hey_muse.pte"
        pte_s = obj_dir / "hey_muse_pte_ios.S"
        pte_s.write_text(
            "    .section __TEXT,__const\n"
            "    .p2align 4\n"
            "    .globl _hey_muse_pte\n"
            "    .globl __binary_hey_muse_pte_start\n"
            "_hey_muse_pte:\n"
            "__binary_hey_muse_pte_start:\n"
            f'    .incbin "{pte.as_posix()}"\n'
            "    .globl __binary_hey_muse_pte_end\n"
            "__binary_hey_muse_pte_end:\n"
            "    .p2align 2\n"
            "    .globl _hey_muse_pte_length\n"
            "_hey_muse_pte_length:\n"
            f"    .long {pte.stat().st_size}\n",
            encoding="utf-8",
        )
        add_job(CC, pte_s, [])

        print(f"Compiling {len(jobs)} translation units for arm64-apple-ios12.2 ...", flush=True)

        def run_one(cmd: list[str]) -> None:
            res = subprocess.run(cmd, capture_output=True, text=True)
            if res.returncode != 0:
                raise RuntimeError(f"Compile failed:\nCMD: {' '.join(cmd)}\nSTDERR:\n{res.stderr}")

        with concurrent.futures.ThreadPoolExecutor(max_workers=min(12, os.cpu_count() or 4)) as pool:
            list(pool.map(lambda j: run_one(j[0]), jobs))

        objs = [str(j[1]) for j in jobs]
        out_lib = OUT_DIR / "libmuse_wakeword.a"
        link_cmd = [LIBTOOL, "-static", "-o", str(out_lib), *objs]
        res = subprocess.run(link_cmd, capture_output=True, text=True)
        if res.returncode != 0:
            raise RuntimeError(f"libtool failed:\n{res.stderr}")

    print(f"SUCCESS: {out_lib} ({out_lib.stat().st_size:,} bytes)")


if __name__ == "__main__":
    main()
