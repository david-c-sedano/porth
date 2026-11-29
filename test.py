#!/usr/bin/env python

"""
For historical reasons, I have allowed the testing system for Porth to be written in Python
because Porth *was* fORTH in Python (PORTH) after all????
and I hate answering big design questions so it's easy to just modify Tsoding's original test system

but man, I haven't written Python since I was a wee lad in freshman year of college!
Imagine writing python!!! xDDDD
"""

import argparse
import os
import shlex
import subprocess
import sys
import re
from pathlib import Path
from types import SimpleNamespace

def test_case(argv=None, stdin=b"", returncode=0, stdout=b"", stderr=b""):
    return SimpleNamespace(
        argv=[] if argv is None else argv,
        stdin=stdin,
        returncode=returncode,
        stdout=stdout,
        stderr=stderr
    )

def read_int_field(f,name):
    prefix = b":i " + name + b" "
    line = f.readline()
    if not line.startswith(prefix) or not line.endswith(b"\n"):
        raise ValueError(f"exptected integer {name!r}, got {line!r}")
    return int(line[len(prefix):-1])

def read_blob_field(f,name):
    prefix = b":b " + name + b" "
    line = f.readline()
    if not line.startswith(prefix) or not line.endswith(b"\n"):
        raise ValueError(f"expected blob field {name!r}, got {line!r}")
    size = int(line[len(prefix):-1])
    if size < 0:
        raise ValueError(f"negative blob size for {name!r}")
    blob = f.read(size)
    if len(blob) != size or f.read(1) != b"\n":
        raise ValueError(f"bad blob length/delimiter for {name!r}")
    return blob
        
def write_int_field(f,name,value):
    f.write(b":i %s %d\n" % (name, value))

def write_blob_field(f,name,blob):
    f.write(b":b %s %d\n" % (name, len(blob)))
    f.write(blob)
    f.write(b"\n")

def load_test_case(p):
    with p.open("rb") as f:
        argc = read_int_field(f, b"argc")
        if argc < 0:
            raise ValueError("negative argc")
        argv = [read_blob_field(f, b"arg%d" % i).decode("utf-8") for i in range(argc)]
        tc = test_case(
            argv, 
            read_blob_field(f, b"stdin"), 
            read_int_field(f, b"returncode"), 
            read_blob_field(f, b"stdout"),
            read_blob_field(f, b"stderr")
        )
        if f.read(1):
            raise ValueError("unexpected trailing data")
        return tc

def load(p):
    path = p.with_suffix(".blob")
    return load_test_case(path) if path.is_file() else None

def save_test_case(p,tc):
    tmp = p.with_name(p.name + ".tmp")
    with tmp.open("wb") as f:
        write_int_field(f, b"argc", len(tc.argv))
        for i, arg in enumerate(tc.argv):
            write_blob_field(f, b"arg%d" % i, arg.encode("utf-8"))
        write_blob_field(f, b"stdin",  tc.stdin)
        write_int_field(f, b"returncode", tc.returncode)
        write_blob_field(f, b"stdout", tc.stdout)
        write_blob_field(f, b"stderr", tc.stderr)
    tmp.replace(p)

def command(args,p,tc):
    cmd = [str(args.exe)]
    source = str(p.resolve())
    for inc in args.include:
        cmd += ["-I", inc]
    if tc is None and args.checkonly:
        return cmd + ["checkonly", source]
    cmd += ["x86_jit", "-silent"]
    if tc is None:
        return cmd + ["-stop", source]
    return cmd + [source, *tc.argv]

def run(args,p,tc):
    cmd = command(args, p, tc)
    if args.verbose:
        print("[CMD]", subprocess.list2cmdline(cmd) if os.name == "nt" else shlex.join(cmd))
    return subprocess.run(
        cmd, cwd=args.cwd,
        input=tc.stdin if tc else b"",
        capture_output=True,
        timeout=args.timeout,
        check=False
    )

def compare(args,tc,result):
    def norm(b):
        if args.normalize_crlf and isinstance(b, bytes):
            return b.replace(b"\r\n", b"\n")
        return b
    differences = []
    for key in ("returncode", "stdout", "stderr"):
        expected = getattr(tc, key)
        actual = getattr(result, key)
        if norm(expected) != norm(actual):
            differences.append((key, expected, actual))
    return differences

def preview(value):
    if isinstance(value, bytes) and len(value) > 3000:
        return repr(value[:3000]) + f" ... ({len(value)} bytes total)"
    return repr(value)

def strip_ansi(b):
    return re.sub(rb"\x1b\[[0-?]*[ -/]*[@-~]", b"", b)

parser = argparse.ArgumentParser()
parser.add_argument("--exe", type=Path, default=Path("porth.exe" if os.name == "nt" else "porth"))
parser.add_argument("--cwd", type=Path, default=Path.cwd())
parser.add_argument("-I", "--include", action="append", default=[])
parser.add_argument("--timeout", type=float, default=10)
parser.add_argument("--normalize-crlf", action="store_true")
parser.add_argument("--checkonly", action="store_true")
parser.add_argument("-v", "--verbose", action="store_true")
parser.add_argument("--arg", action="append", default=[])
parser.add_argument("--stdin-file", type=Path)
parser.add_argument("command", nargs="?", choices=("run","record","input"), default="run")
parser.add_argument("target", nargs="?", type=Path, default=Path("tests"))
args = parser.parse_args()

if args.timeout <= 0:
    parser.error("--timeout must be positive")
args.cwd = args.cwd.resolve()
args.exe = args.exe.resolve()
if args.command != "input" and not args.exe.is_file():
    parser.error(f"compiler executable not found: {args.exe}")
if not args.cwd.is_dir():
    parser.error(f"working directory not found: {args.cwd}")
if args.command != "input" and (args.arg or args.stdin_file is not None):
    parser.error("--arg and --stdin-file are only for input")

target = args.target
if target.is_dir():
    files = sorted(p for p in target.glob("*.porth") if p.is_file())
elif target.is_file() and target.suffix == ".porth":
    files = [target]
else:
    parser.error(f"not a .porth file or directory: {target}")
if not files:
    parser.error(f"no .porth files in {target}")

if args.command == "input":
    if not target.is_file():
        parser.error("input requires a single .porth file")
    p = files[0]
    tc = load(p) or test_case()
    tc.argv = args.arg
    if args.stdin_file is None:
        if sys.stdin.isatty():
            print("Enter stdin; finish with Ctrl-Z-Enter on Windows, Ctrl-D on Unix...")
        tc.stdin = sys.stdin.buffer.read()
    else:
        tc.stdin = args.stdin_file.read_bytes()
    out = p.with_suffix(".blob")
    save_test_case(out, tc)
    print(f"[INPUT] {out} (run record to refresh expected outputs)")
    sys.exit(0) 

passed = 0 
compiled = 0 
recorded = 0
failed = []
for p in files:
    try: 
        tc = load(p)
        if args.command == "record":
            tc = tc or test_case()
        result = run(args, p, tc)
        result.stdout = strip_ansi(result.stdout)
        result.stderr = strip_ansi(result.stderr)
        if args.command == "record":
            out = p.with_suffix(".blob")
            save_test_case(out, test_case(tc.argv, tc.stdin, result.returncode, result.stdout, result.stderr))
            print(f"[RECORD] {out} (exit {result.returncode})")
            recorded += 1
        elif tc is None:
            if result.returncode == 0:
                print(f"[{'CHECK' if args.checkonly else 'COMPILE'}] {p}")
                compiled += 1
            else:
                print(f"[FAIL] {p} (compile-only exit {result.returncode})")
                print(f"  stdout: {preview(result.stdout)}\n  stderr: {preview(result.stderr)}")
                failed.append(p)
        else:
            differences = compare(args, tc, result)
            if not differences:
                print(f"[PASS] {p}")
                passed += 1
            else:
                print(f"[FAIL] {p} (blob: {p.with_suffix('.blob')})")
                for key, expected, actual in differences:
                    print(f"  {key}:")
                    print(f"    expected: {preview(expected)}")
                    print(f"    actual:   {preview(actual)}")
                failed.append(p)
    except (subprocess.TimeoutExpired, OSError, ValueError) as e:
        print(f"[FAIL] {p}: {e}")
        failed.append(p)

print(f"\nPassed: {passed}, Compile-only: {compiled}, Recorded: {recorded}, Failed: {len(failed)}")
if failed:
    print("Failed files:")
    for p in failed:
        print(f"  {p}")
sys.exit(1 if failed else 0)
