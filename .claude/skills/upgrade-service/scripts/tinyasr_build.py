"""Build wyoming-tinyasr with the Vietnamese model and install it into /opt/wyoming-tinyasr.

Mirrors the Dockerfile of github.com/jarekmor/TinyASR_HomeAssistant: the TinyASR commit and the Rust
version come from that file. patches/sse.patch is left out, because it only adds support for CPUs without AVX.
The replaced files are kept as <name>.prev. The caller restarts wyoming-tinyasr.
Usage: tinyasr_build.py <full commit of jarekmor/TinyASR_HomeAssistant>
"""

import gzip
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tarfile
import urllib.request
from concurrent.futures import ThreadPoolExecutor

BUILD, OUT = "/opt/tinyasr-build", "/opt/wyoming-tinyasr"
SRC, ASR = BUILD + "/src", BUILD + "/src/vendor/tinyasr"
MODELS = ("vi.tzf", "silero_vad.onnx")
RUSTUP = "https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init"
ENV = dict(os.environ, RUSTUP_HOME=BUILD + "/rustup", CARGO_HOME=BUILD + "/cargo", CARGO_BUILD_JOBS="3")


def fetch(repo, rev, dest, keep=lambda name: True):
    url = f"https://codeload.github.com/{repo}/tar.gz/{rev}"
    with urllib.request.urlopen(url) as r, tarfile.open(fileobj=r, mode="r|gz") as tar:
        for member in tar:
            member.name = member.name.partition("/")[2]
            if member.name and keep(member.name):
                tar.extract(member, dest, filter="data")


def install_rust(version):
    data = urllib.request.urlopen(RUSTUP).read()
    expected = urllib.request.urlopen(RUSTUP + ".sha256").read().split()[0].decode()
    if hashlib.sha256(data).hexdigest() != expected:
        sys.exit("rustup-init: checksum mismatch")
    path = BUILD + "/rustup-init"
    with open(path, "wb") as f:
        f.write(data)
    os.chmod(path, 0o755)
    subprocess.run([path, "-y", "--no-modify-path", "--profile", "minimal", "--default-toolchain", version], env=ENV, check=True)


def find(pattern, text):
    match = re.search(pattern, text, re.M)
    if not match:
        sys.exit(f"Dockerfile: {pattern} not found, the upstream build has changed")
    return match[1]


def main():
    if len(sys.argv) != 2 or not re.fullmatch(r"[0-9a-f]{40}", sys.argv[1]):
        sys.exit(__doc__)
    server_rev = sys.argv[1]
    shutil.rmtree(BUILD, ignore_errors=True)
    os.makedirs(BUILD)
    os.makedirs(OUT, exist_ok=True)

    fetch("jarekmor/TinyASR_HomeAssistant", server_rev, SRC)
    if os.listdir(SRC + "/patches") != ["sse.patch"]:
        sys.exit("patches/ has changed upstream: review it before building")
    with open(SRC + "/Dockerfile") as f:
        dockerfile = f.read()
    asr_rev = find(r"^ARG TINYASR_REV=([0-9a-f]{40})$", dockerfile)
    rust = find(r"^FROM rust:([\d.]+)", dockerfile)

    wanted = {"Cargo.toml", "README.md", "LICENSE", *(f"models/{m}.gz" for m in MODELS)}
    with ThreadPoolExecutor() as pool:
        jobs = [
            pool.submit(install_rust, rust),
            pool.submit(fetch, "dkaraush/tinyasr", asr_rev, ASR, lambda n: n in wanted or n.startswith("src/")),
        ]
        for job in jobs:
            job.result()
    subprocess.run([BUILD + "/cargo/bin/cargo", "build", "--release", "--locked"], cwd=SRC, env=ENV, check=True)

    # Prepare every new file first, then swap them in by rename: the running binary cannot be overwritten.
    shutil.copy2(SRC + "/target/release/wyoming-tinyasr", OUT + "/wyoming-tinyasr.new")
    for name in MODELS:
        with gzip.open(f"{ASR}/models/{name}.gz") as src, open(f"{OUT}/{name}.new", "wb") as dst:
            shutil.copyfileobj(src, dst)
    with open(OUT + "/COMMITS.new", "w") as f:
        f.write(f"server {server_rev}\ntinyasr {asr_rev}\n")
    for name in ("wyoming-tinyasr", *MODELS, "COMMITS"):
        path = f"{OUT}/{name}"
        if os.path.exists(path):
            os.replace(path, path + ".prev")
        os.replace(path + ".new", path)
    print("BUILD-DONE", flush=True)


if __name__ == "__main__":
    main()
