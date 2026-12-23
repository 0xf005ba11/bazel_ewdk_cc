#!/usr/bin/env python3
# SPDX-FileCopyrightText: Copyright (c) 2022 Ira Strawser
# SPDX-License-Identifier: MIT

"""POSIX wrapper that invokes EWDK Windows tools under Wine."""

import contextlib
import fcntl
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

MODE = "%{mode}"
WINE_BIN = "%{wine_bin}"
WINESERVER_BIN = "%{wineserver_bin}"
WINEPREFIX = "%{wine_prefix}"
DEFAULT_WINEPATH = "%{default_winepath}"
TOOL_PATH = "%{tool_path}"
CL_PATH = "%{cl_path}"
ARMASM_PATH = "%{armasm_path}"
DRIVE_MAP = %{drive_map}
WINE_TMP = "%{wine_tmp}"

_SLOW_WARNING_INTERVAL = 3600  # seconds

_SHOW_INCLUDES_RE = re.compile(r"^(Note: including file:\s+)(.+)$")
_WIN_ABS_RE = re.compile(r"^([A-Za-z]):[\\/](.*)$")


def _win_to_linux_path(path):
    m = _WIN_ABS_RE.match(path)
    if m:
        drive = m.group(1).lower()
        rest = m.group(2).replace("\\", "/")
        if drive in DRIVE_MAP:
            root = DRIVE_MAP[drive].rstrip("/")
            return root + "/" + rest if rest else root + "/"
        if drive == "z":
            return "/" + rest
    return path.replace("\\", "/")


def _rewrite_line(line):
    m = _SHOW_INCLUDES_RE.match(line)
    if m:
        return m.group(1) + _win_to_linux_path(m.group(2).strip())
    return line


def _build_env(tmp_dir):
    env = dict(os.environ)
    # Bazel sets PWD=/proc/self/cwd; Wine reads PWD and would resolve relative
    # paths against /proc/self/cwd (or fail inside wineserver). Use the real cwd.
    env["PWD"] = os.getcwd()
    env["WINEPREFIX"] = WINEPREFIX
    env.setdefault("WINEDEBUG", "-all")
    env.setdefault("VSLANG", "1033")
    win_tmp = "Z:" + tmp_dir.replace("/", "\\")
    env["TMP"] = win_tmp
    env["TEMP"] = win_tmp
    if not env.get("WINEPATH") and DEFAULT_WINEPATH:
        env["WINEPATH"] = DEFAULT_WINEPATH
    return env


def _wineserver_running(env):
    if not WINESERVER_BIN:
        return False
    return (
        subprocess.call(
            [WINESERVER_BIN, "-k0"],
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        == 0
    )


def _warn_serialized():
    """Explain slow builds, at most once per interval. Call with LOCK_EX held."""
    stamp = os.path.join(WINEPREFIX, ".ewdk_slow_warning")
    try:
        if time.time() - os.path.getmtime(stamp) < _SLOW_WARNING_INTERVAL:
            return
    except OSError:
        pass
    try:
        with open(stamp, "w"):
            pass
    except OSError:
        return
    sys.stderr.write(
        "WARNING: no persistent wineserver is running, so EWDK actions run one at a "
        "time and take several seconds each. To fix this, run:\n"
        "  WINEPREFIX={} {} -p\n".format(shlex.quote(WINEPREFIX), shlex.quote(WINESERVER_BIN))
    )


@contextlib.contextmanager
def _wine_server_guard(env):
    """Avoid races when no external persistent wineserver is running.

    When an external `wineserver -p` is running, every action takes LOCK_SH
    so all actions execute in parallel. When no external server is running,
    actions serialize with LOCK_EX because Bazel reaps each action's child
    wineserver when that action exits, which otherwise causes concurrent
    cl.exe/rc.exe invocations to exit 0 without creating outputs.
    """
    if not WINESERVER_BIN:
        yield
        return
    lock_path = os.path.join(WINEPREFIX, ".ewdk_wineserver.lock")
    try:
        lf = open(lock_path, "a+")
    except OSError:
        yield
        return
    started_server = False
    try:
        while True:
            if _wineserver_running(env):
                fcntl.flock(lf.fileno(), fcntl.LOCK_SH)
                if _wineserver_running(env):
                    break
                fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
            else:
                fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
                if _wineserver_running(env):
                    fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
                    continue
                started_server = True
                _warn_serialized()
                break
        yield
    finally:
        try:
            if started_server:
                subprocess.call(
                    [WINESERVER_BIN, "-w"],
                    env=env,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
        finally:
            try:
                fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
            finally:
                lf.close()


def _run_wine(exe, args, env, rewrite_includes=False):
    with _wine_server_guard(env):
        cmd = [WINE_BIN, exe] + args
        if not rewrite_includes:
            return subprocess.call(cmd, env=env)

        proc = subprocess.Popen(
            cmd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=sys.stderr,
        )
        assert proc.stdout is not None
        for raw in proc.stdout:
            text = raw.decode("utf-8", errors="replace").rstrip("\r\n")
            sys.stdout.write(_rewrite_line(text) + "\n")
        sys.stdout.flush()
        return proc.wait()


def _run_arm_asm(args, env):
    userargs = []
    incdirs = []
    cl_incdirs = []
    state = None
    output = None
    inp = None
    cl_arm64ec = []

    for arg in args:
        if arg.startswith("/DBAZEL_CURRENT_REPOSITORY"):
            continue
        if state == "out":
            output = arg
            state = None
            continue
        if state == "in":
            inp = arg
            state = None
            continue
        if arg.startswith("/I"):
            cl_incdirs.append(arg)
            incdirs.append(arg[2:])
            continue
        if arg == "/Fo":
            state = "out"
            continue
        if arg == "/Ta":
            state = "in"
            continue
        low = arg.lower()
        if low == "/nologo":
            arg = "-nologo"
        elif low == "/zh:sha_256":
            arg = "-gh:SHA256"
        elif low == "/machine:arm64ec":
            userargs.extend(["-machine", "ARM64EC"])
            cl_arm64ec = ["/D_ARM64EC_", "/arm64EC"]
            continue
        if arg.startswith("-"):
            userargs.append(arg)
            continue
        if not arg.startswith("/"):
            inp = arg

    if not output or not inp:
        sys.stderr.write("arm_asm wrapper missing input or output path\n")
        return 1

    preprocessed = output + ".preprocessed.asm"
    cl_args = [
        "/nologo",
        "/c",
        "/P",
        *cl_arm64ec,
        *cl_incdirs,
        "/Fi" + preprocessed,
        "/TC",
        inp,
    ]
    rc = _run_wine(CL_PATH, cl_args, env, rewrite_includes=True)
    if rc != 0:
        return rc

    asm_args = list(userargs)
    if incdirs:
        asm_args.extend(["-i", ";".join(incdirs)])
    asm_args.extend([preprocessed, output])
    return _run_wine(ARMASM_PATH, asm_args, env, rewrite_includes=False)


def _short_win_path(path, tmp_dir, state):
    abs_p = os.path.abspath(path)
    # Windows MAX_PATH (260) breaks Wine/MSVC tools on deep Bazel external/
    # paths. Symlink long paths into our short per-invocation temp dir while
    # preserving the basename and extension.
    if len(abs_p) + 2 > 240:
        idx = state["idx"]
        state["idx"] += 1
        sub = os.path.join(tmp_dir, "p{}".format(idx))
        os.makedirs(sub, exist_ok=True)
        link = os.path.join(sub, os.path.basename(abs_p))
        os.symlink(abs_p, link)
        abs_p = link
    return "Z:" + abs_p.replace("/", "\\")


def _rewrite_link_arg(arg, tmp_dir, state):
    if arg.startswith("@"):
        pfile = arg[1:]
        if os.path.isfile(pfile):
            with open(pfile, "r", encoding="utf-8", errors="replace") as f:
                raw_lines = f.readlines()
            new_lines = []
            for raw in raw_lines:
                line = raw.rstrip("\r\n")
                stripped = line.strip()
                if stripped.startswith('"') and stripped.endswith('"') and len(stripped) >= 2:
                    inner = stripped[1:-1]
                    rewritten = _rewrite_link_arg(inner, tmp_dir, state)
                    new_lines.append('"{}"\n'.format(rewritten))
                elif stripped:
                    new_lines.append(_rewrite_link_arg(stripped, tmp_dir, state) + "\n")
            idx = state["idx"]
            state["idx"] += 1
            out_pf = os.path.join(tmp_dir, "params_{}.rsp".format(idx))
            with open(out_pf, "w", encoding="utf-8") as f:
                f.writelines(new_lines)
            return "@" + _short_win_path(out_pf, tmp_dir, state)
        return arg

    for prefix in ("/LIBPATH:", "-LIBPATH:", "/OUT:", "-OUT:", "/IMPLIB:", "-IMPLIB:", "/PDB:", "-PDB:"):
        if arg.startswith(prefix):
            val = arg[len(prefix):]
            if val.startswith("/") and os.path.exists(val):
                return prefix + _short_win_path(val, tmp_dir, state)
            if not prefix.endswith("OUT:") and os.path.exists(val) and len(os.path.abspath(val)) + 2 > 240:
                return prefix + _short_win_path(val, tmp_dir, state)
            return arg

    if arg.startswith("/"):
        # Avoid treating Linux absolute file paths (e.g. rustc's
        # /tmp/rustc.../symbols.o) as MSVC linker flags.
        if os.path.exists(arg):
            return _short_win_path(arg, tmp_dir, state)
        return arg

    if not arg.startswith("-") and os.path.exists(arg) and len(os.path.abspath(arg)) + 2 > 240:
        return _short_win_path(arg, tmp_dir, state)

    return arg


def main():
    args = sys.argv[1:]
    with tempfile.TemporaryDirectory(prefix="ewdk_wine_") as tmp_dir:
        env = _build_env(tmp_dir)
        return _dispatch(args, env, tmp_dir)


def _dispatch(args, env, tmp_dir):
    if MODE == "exec":
        return _run_wine(TOOL_PATH, args, env, rewrite_includes=False)
    if MODE == "link":
        state = {"idx": 0}
        fixed = [_rewrite_link_arg(a, tmp_dir, state) for a in args]
        return _run_wine(TOOL_PATH, fixed, env, rewrite_includes=False)
    if MODE == "cl":
        return _run_wine(TOOL_PATH, args, env, rewrite_includes=True)
    if MODE == "deps_scanner":
        out = env.get("DEPS_SCANNER_OUTPUT_FILE", "").strip('"')
        return _run_wine(
            TOOL_PATH,
            ["/TP", "/scanDependencies", out] + args,
            env,
            rewrite_includes=True,
        )
    if MODE == "tracewpp":
        if len(args) < 3:
            sys.stderr.write("tracewpp wrapper expects at least 3 args\n")
            return 1
        src_tmh = _win_to_linux_path(args[0])
        dst_tmh = _win_to_linux_path(args[1])
        rc = _run_wine(TOOL_PATH, args[2:], env, rewrite_includes=False)
        if rc == 0:
            if not os.path.exists(src_tmh) and src_tmh.endswith("."):
                src_tmh = src_tmh[:-1]
            shutil.copyfile(src_tmh, dst_tmh)
        return rc
    if MODE == "arm_asm":
        return _run_arm_asm(args, env)
    if MODE == "ewdk_command":
        if not args:
            return 0
        # Same batch file as on Windows, so built-ins (copy, &&, etc.) work. Pass
        # the arguments separately: Wine quotes each one itself, and would escape
        # any quotes added here.
        bat = os.path.join(tmp_dir, "ewdk_command.bat")
        with open(bat, "w", newline="") as f:
            f.write("@echo off\r\n%*\r\n")
        bat = "Z:" + bat.replace("/", "\\")
        return _run_wine("cmd.exe", ["/c", bat] + args, env, rewrite_includes=False)
    if MODE == "unsupported":
        sys.stderr.write(TOOL_PATH + "\n")
        return 1

    sys.stderr.write("Unknown wine_wrapper mode: {}\n".format(MODE))
    return 1


if __name__ == "__main__":
    sys.exit(main())
