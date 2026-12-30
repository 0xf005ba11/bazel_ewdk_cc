# SPDX-FileCopyrightText: Copyright (c) 2022 Ira Strawser
# SPDX-License-Identifier: MIT

"""Linux/Wine EWDK toolchain discovery and wrapper generation.

Unlike the Windows path, this does NOT invoke SetupBuildEnv.cmd, vsdevcmd.bat,
or MSBuild.exe (which fail under plain Wine without .NET). Instead it discovers
the standard EWDK directory layout directly and generates lightweight Python
wrappers around Wine for each tool.
"""

def _get_envvar(env, name, default = None):
    for k, v in env.items():
        if k.lower() == name.lower():
            return v
    return default

def _linux_subdirs(repository_ctx, path):
    """Return sorted direct subdirectory names of path, or [] if missing."""
    p = repository_ctx.path(path)
    if not p.exists:
        return []
    result = []
    for entry in p.readdir():
        if entry.is_dir:
            result.append(entry.basename)
    return sorted(result)

def _exists(repository_ctx, path):
    return repository_ctx.path(path).exists

def _pick_child_ci(repository_ctx, parent, wanted_lower):
    """Find a direct child entry matching wanted_lower case-insensitively."""
    p = repository_ctx.path(parent)
    if not p.exists:
        return None
    for entry in p.readdir():
        if entry.basename.lower() == wanted_lower:
            return entry.basename
    return None

def _join_if_exists(repository_ctx, base, *parts):
    """Traverse parts case-insensitively; return full Linux path or None."""
    cur = base.rstrip("/")
    for part in parts:
        found = _pick_child_ci(repository_ctx, cur, part.lower())
        if found == None:
            return None
        cur = cur + "/" + found
    return cur

def _join_or_expected(repository_ctx, base, *parts):
    """Like _join_if_exists, but return the expected path when it is missing."""
    return _join_if_exists(repository_ctx, base, *parts) or "/".join([base.rstrip("/")] + list(parts))

def _to_win_path(linux_path, ewdk_root, drive_letter, extra_map = None):
    """Convert a Linux path inside ewdk_root (or extra_map) to a Windows path."""
    norm = linux_path.rstrip("/")
    if extra_map:
        for lroot, dletter in extra_map.items():
            lr = lroot.rstrip("/")
            if norm == lr:
                return dletter.upper() + ":\\"
            if norm.startswith(lr + "/"):
                return dletter.upper() + ":\\" + norm[len(lr) + 1:].replace("/", "\\")
    er = ewdk_root.rstrip("/")
    if norm == er:
        return drive_letter.upper() + ":\\"
    if norm.startswith(er + "/"):
        return drive_letter.upper() + ":\\" + norm[len(er) + 1:].replace("/", "\\")
    return "Z:" + norm.replace("/", "\\")

def _discover_ewdk_layout(repository_ctx, ewdkdir, host_sdk_arch, host_msvc_dir):
    """Inspect an extracted/mounted EWDK directory without running cmd or MSBuild."""
    root = ewdkdir.rstrip("/")
    pf = _join_if_exists(repository_ctx, root, "Program Files")
    if not pf:
        fail("Could not find 'Program Files' under EWDKDIR=%s" % root)

    vs_base = _join_if_exists(repository_ctx, pf, "Microsoft Visual Studio")
    if not vs_base:
        fail("Could not find 'Microsoft Visual Studio' under %s" % pf)
    vs_versions = _linux_subdirs(repository_ctx, vs_base)
    vs_dir = None
    for v in reversed(vs_versions):
        cand = _join_if_exists(repository_ctx, vs_base, v, "BuildTools")
        if cand:
            vs_dir = cand
            break
    if not vs_dir:
        fail("Could not find BuildTools under %s" % vs_base)

    msvc_base = _join_if_exists(repository_ctx, vs_dir, "VC", "Tools", "MSVC")
    if not msvc_base:
        fail("Could not find VC/Tools/MSVC under %s" % vs_dir)
    msvc_versions = _linux_subdirs(repository_ctx, msvc_base)
    if not msvc_versions:
        fail("No MSVC toolset versions found under %s" % msvc_base)
    msvc_version = msvc_versions[-1]
    msvc_dir = msvc_base + "/" + msvc_version

    host_binroot = _join_if_exists(repository_ctx, msvc_dir, "bin", host_msvc_dir)
    if not host_binroot:
        # Fall back to Hostx64 (e.g. if a kit lacks Hostarm64)
        host_binroot = _join_if_exists(repository_ctx, msvc_dir, "bin", "Hostx64")
    if not host_binroot:
        fail("Could not find host compiler bin directory under %s/bin" % msvc_dir)

    sdk_dir = _join_if_exists(repository_ctx, pf, "Windows Kits", "10")
    if not sdk_dir:
        fail("Could not find 'Windows Kits/10' under %s" % pf)

    sdk_inc_base = _join_if_exists(repository_ctx, sdk_dir, "Include")
    sdk_versions = [v for v in _linux_subdirs(repository_ctx, sdk_inc_base) if v.startswith("10.")]
    if not sdk_versions:
        fail("No Windows 10 SDK versions found under %s" % sdk_inc_base)
    sdk_version = sdk_versions[-1]

    sdk_bin_dir = _join_if_exists(repository_ctx, sdk_dir, "bin", sdk_version, host_sdk_arch)
    if not sdk_bin_dir:
        sdk_bin_dir = _join_if_exists(repository_ctx, sdk_dir, "bin", sdk_version, "x64")
    if not sdk_bin_dir:
        fail("Could not find Windows SDK bin/%s under %s" % (sdk_version, sdk_dir))

    wpp_cfgdir = _join_if_exists(repository_ctx, sdk_dir, "bin", sdk_version, "WppConfig", "Rev1")
    netfx_dir = None
    netfx_base = _join_if_exists(repository_ctx, pf, "Windows Kits", "NETFXSDK")
    if netfx_base:
        nf_versions = _linux_subdirs(repository_ctx, netfx_base)
        if nf_versions:
            netfx_dir = netfx_base + "/" + nf_versions[-1]

    netfx_tools_x86 = None
    netfx_tools_x64 = None
    ms_sdks_win = _join_if_exists(repository_ctx, pf, "Microsoft SDKs", "Windows")
    if ms_sdks_win:
        for ver in reversed(_linux_subdirs(repository_ctx, ms_sdks_win)):
            bin_dir = _join_if_exists(repository_ctx, ms_sdks_win, ver, "bin")
            if not bin_dir:
                continue
            for entry in _linux_subdirs(repository_ctx, bin_dir):
                if entry.lower().startswith("netfx") and entry.lower().endswith("tools"):
                    netfx_tools_x86 = bin_dir + "/" + entry
                    netfx_tools_x64 = _join_if_exists(repository_ctx, netfx_tools_x86, "x64")
                    break
            if netfx_tools_x86:
                break

    return struct(
        root = root,
        vs_dir = vs_dir,
        msvc_dir = msvc_dir,
        msvc_version = msvc_version,
        host_binroot = host_binroot,
        sdk_dir = sdk_dir,
        sdk_version = sdk_version,
        sdk_bin_dir = sdk_bin_dir,
        wpp_cfgdir = wpp_cfgdir,
        netfx_dir = netfx_dir,
        netfx_tools_x86 = netfx_tools_x86,
        netfx_tools_x64 = netfx_tools_x64,
    )

def _bootstrap_wine_prefix(repository_ctx, wine_bin, wine_prefix, ewdk_drive, ewdk_root, ewdk32_drive, ewdk32_root):
    """Initialize a minimal Wine prefix (no .NET required) and map EWDK drives."""
    wineserver = repository_ctx.which("wineserver")
    wineboot = repository_ctx.which("wineboot")
    env = {
        "WINEPREFIX": wine_prefix,
        "WINEDEBUG": "-all",
        # Prevent interactive Wine Mono / Gecko installer prompts on headless bootstrap.
        "WINEDLLOVERRIDES": "mscoree,mshtml=",
        "PATH": _get_envvar(repository_ctx.os.environ, "PATH", "/usr/bin:/bin"),
    }

    prefix_path = repository_ctx.path(wine_prefix)
    drive_c = prefix_path.get_child("drive_c")

    # Below, wait for wineserver to exit (which flushes the registry) only if it was
    # not already running: `wineserver -w` never returns for a persistent server.
    if not drive_c.exists:
        repository_ctx.report_progress("Initializing Wine prefix at %s..." % wine_prefix)
        boot_cmd = [wineboot, "-u"] if wineboot else [wine_bin, "wineboot", "-u"]
        if wineserver:
            res = repository_ctx.execute(
                ["sh", "-c", '"$WINE_WS" -k0 >/dev/null 2>&1 && ws=: || ws=$WINE_WS; "$@" </dev/null >/dev/null 2>&1; rc=$?; "$ws" -w >/dev/null 2>&1; exit $rc', "--"] + [str(c) for c in boot_cmd],
                environment = dict(env, WINE_WS = str(wineserver)),
            )
        else:
            res = repository_ctx.execute(boot_cmd, environment = env)
        if res.return_code != 0:
            fail("Failed to initialize Wine prefix (%s): %s" % (wine_prefix, res.stderr))

    # MSVC 14.51+ cl.exe calls CryptAcquireContextW(PROV_RSA_FULL) to create
    # temporary IL filenames. Fresh Wine prefixes may lack Type 001 until
    # rsaenh.dll is registered and system.reg is flushed.
    system_reg = prefix_path.get_child("system.reg")
    needs_rsaenh = True
    if system_reg.exists:
        content = repository_ctx.read(system_reg)
        if "Provider Types\\\\Type 001" in content:
            needs_rsaenh = False
    if needs_rsaenh:
        repository_ctx.report_progress("Registering rsaenh.dll in Wine prefix...")
        if wineserver:
            res = repository_ctx.execute(
                ["sh", "-c", '"$2" -k0 >/dev/null 2>&1 && ws=: || ws=$2; "$1" regsvr32 /s rsaenh.dll </dev/null >/dev/null 2>&1; rc=$?; "$ws" -w >/dev/null 2>&1; exit $rc', "--", wine_bin, str(wineserver)],
                environment = env,
            )
        else:
            res = repository_ctx.execute([wine_bin, "regsvr32", "/s", "rsaenh.dll"], environment = env)
        if res.return_code != 0:
            fail("Failed to register rsaenh.dll in Wine prefix: %s" % res.stderr)

    # Ensure C:\wintmp exists for TMP/TEMP.
    wintmp = drive_c.get_child("wintmp")
    if not wintmp.exists:
        repository_ctx.execute(["mkdir", "-p", str(wintmp)])

    # Map EWDK drive letter(s) inside dosdevices/.
    dosdevices = prefix_path.get_child("dosdevices")
    if not dosdevices.exists:
        repository_ctx.execute(["mkdir", "-p", str(dosdevices)])
    repository_ctx.execute(["ln", "-sfn", ewdk_root, str(dosdevices.get_child(ewdk_drive.lower() + ":"))])
    if ewdk32_root and ewdk32_drive:
        repository_ctx.execute(["ln", "-sfn", ewdk32_root, str(dosdevices.get_child(ewdk32_drive.lower() + ":"))])

def _dict_to_starlark_str(d):
    items = ['"{}": "{}"'.format(k, v) for k, v in d.items()]
    return "{" + ", ".join(items) + "}"

def _list_to_starlark_str(xs):
    return "[" + ", ".join(['"{}"'.format(x) for x in xs]) + "]"

def _tool_wrapper_names(platforms, arms, plat32):
    """Wrappers referenced by cc_toolchain tool_paths, which Bazel does not track itself."""
    names = []
    for platform in platforms:
        names += ["%s_%s.py" % (tool, platform) for tool in ["lib", "cl", "link", "dumpbin", "deps_scanner"]]
        if platform in arms:
            names.append("arm_asm.py" if platform in plat32 else "arm_asm64.py")
        else:
            names.append("ml_%s.py" % platform)
    return names

def _emit_wrapper(repository_ctx, wrapper_tpl, out_name, mode, common_vars, tool_path = "", cl_path = "", armasm_path = ""):
    subs = dict(common_vars)
    subs["%{mode}"] = mode
    subs["%{tool_path}"] = tool_path
    subs["%{cl_path}"] = cl_path
    subs["%{armasm_path}"] = armasm_path
    repository_ctx.template(out_name, wrapper_tpl, subs, executable = True)

def configure_ewdk_cc_wine(repository_ctx, host_cpu, build_vscode_fn, build_cmd_helpers_fn):
    """Configure EWDK C++ toolchains on Linux using Wine."""
    tpl_path = repository_ctx.path(Label("//:BUILD.ewdk.toolchains.tpl"))
    wrapper_tpl = repository_ctx.path(Label("//:wine_wrapper.py.tpl"))
    vscode_cfg_path = repository_ctx.path(Label("//:c_cpp_properties.tpl"))
    cmd_helper_path = repository_ctx.path(Label("//:cmd_helper.tpl"))

    ewdkdir = _get_envvar(repository_ctx.os.environ, "EWDKDIR")
    if not ewdkdir:
        fail("EWDKDIR envvar undefined. Please define to point to the root of the EWDK.")
    ewdkdir = ewdkdir.rstrip("/")
    if not _exists(repository_ctx, ewdkdir):
        fail("EWDKDIR does not exist: %s" % ewdkdir)

    ewdkdir32 = _get_envvar(repository_ctx.os.environ, "EWDKDIR32")
    if ewdkdir32:
        ewdkdir32 = ewdkdir32.rstrip("/")
        if ewdkdir32 == ewdkdir:
            ewdkdir32 = None
        elif not _exists(repository_ctx, ewdkdir32):
            fail("EWDKDIR32 does not exist: %s" % ewdkdir32)

    wine_bin = _get_envvar(repository_ctx.os.environ, "WINE")
    if not wine_bin:
        found_wine = repository_ctx.which("wine")
        if not found_wine:
            fail("wine not found on PATH; install Wine or set the WINE env var.")
        wine_bin = str(found_wine)
    found_wineserver = repository_ctx.which("wineserver")
    wineserver_bin = str(found_wineserver) if found_wineserver else ""

    wine_drive = (_get_envvar(repository_ctx.os.environ, "EWDK_WINE_DRIVE") or "E").rstrip(":").upper()
    if len(wine_drive) != 1:
        fail("EWDK_WINE_DRIVE must be a single drive letter, got: %s" % wine_drive)
    wine_drive32 = "F" if wine_drive != "F" else "G"

    wine_prefix = _get_envvar(repository_ctx.os.environ, "EWDK_WINEPREFIX")
    if not wine_prefix:
        wine_prefix = _get_envvar(repository_ctx.os.environ, "WINEPREFIX")
    if not wine_prefix:
        wine_prefix = str(repository_ctx.path("wineprefix"))

    if host_cpu == "arm64_linux":
        host_msvc_dir = "Hostarm64"
        host_sdk_arch = "arm64"
        host_platform = "ARM64"
    else:
        host_msvc_dir = "Hostx64"
        host_sdk_arch = "x64"
        host_platform = "x64"

    _bootstrap_wine_prefix(
        repository_ctx,
        wine_bin,
        wine_prefix,
        wine_drive,
        ewdkdir,
        wine_drive32 if ewdkdir32 else None,
        ewdkdir32,
    )

    layout = _discover_ewdk_layout(repository_ctx, ewdkdir, host_sdk_arch, host_msvc_dir)
    layout32 = _discover_ewdk_layout(repository_ctx, ewdkdir32, host_sdk_arch, host_msvc_dir) if ewdkdir32 else None

    drive_map = {wine_drive.lower(): ewdkdir}
    extra_map = {}
    if ewdkdir32:
        drive_map[wine_drive32.lower()] = ewdkdir32
        extra_map[ewdkdir32] = wine_drive32

    def _wp(path):
        return _to_win_path(path, ewdkdir, wine_drive, extra_map)

    platforms = ["x86", "x64", "arm", "arm64"]
    arms = ["arm", "arm64"]
    plat32 = ["x86", "arm"]

    build_envs = {}
    builtin_inc_dirs = {}
    wine_tmp = "C:\\wintmp"

    sdk_ver = layout.sdk_version
    default_winepath_parts = [_wp(layout.sdk_bin_dir)]
    default_winepath_parts.append(_wp(layout.host_binroot + "/" + ("arm64" if host_cpu == "arm64_linux" else "x64")))

    for platform in platforms:
        target_bin = _join_if_exists(repository_ctx, layout.host_binroot, platform)

        # Kits do not ship every library directory (26100+ has no 32-bit km libs).
        # Keep the expected path anyway: an empty LIB would fail analysis of the
        # whole toolchain, including user-mode builds.
        target_lib_msvc = _join_or_expected(repository_ctx, layout.msvc_dir, "lib", platform)

        # App INCLUDE / LIB / LIBPATH
        app_inc_linux = []
        for cand in [
            _join_if_exists(repository_ctx, layout.msvc_dir, "include"),
            _join_if_exists(repository_ctx, layout.sdk_dir, "Include", sdk_ver, "ucrt"),
            _join_if_exists(repository_ctx, layout.sdk_dir, "Include", sdk_ver, "um"),
            _join_if_exists(repository_ctx, layout.sdk_dir, "Include", sdk_ver, "shared"),
            _join_if_exists(repository_ctx, layout.sdk_dir, "Include", sdk_ver, "winrt"),
            _join_if_exists(repository_ctx, layout.sdk_dir, "Include", sdk_ver, "cppwinrt"),
        ]:
            if cand:
                app_inc_linux.append(cand)
        if platform in ["x86", "x64"] and layout.netfx_dir:
            nf_inc = _join_if_exists(repository_ctx, layout.netfx_dir, "Include", "um")
            if nf_inc:
                app_inc_linux.append(nf_inc)

        app_lib_linux = []
        for cand in [
            target_lib_msvc,
            _join_or_expected(repository_ctx, layout.sdk_dir, "Lib", sdk_ver, "ucrt", platform),
            _join_or_expected(repository_ctx, layout.sdk_dir, "Lib", sdk_ver, "um", platform),
        ]:
            if cand:
                app_lib_linux.append(cand)
        if platform in ["x86", "x64"] and layout.netfx_dir:
            nf_lib = _join_if_exists(repository_ctx, layout.netfx_dir, "Lib", "um", platform)
            if nf_lib:
                app_lib_linux.append(nf_lib)

        app_libpath_linux = []
        for cand in [
            target_lib_msvc,
            _join_if_exists(repository_ctx, layout.sdk_dir, "References", sdk_ver),
        ]:
            if cand:
                app_libpath_linux.append(cand)

        app_path_parts = []
        if target_bin:
            app_path_parts.append(_wp(target_bin))
        app_path_parts.append(_wp(layout.sdk_bin_dir))
        if platform == "x86" and layout.netfx_tools_x86:
            app_path_parts.insert(0, _wp(layout.netfx_tools_x86))
        elif platform == "x64" and layout.netfx_tools_x64:
            app_path_parts.insert(0, _wp(layout.netfx_tools_x64))

        build_envs["app_" + platform] = {
            "PATH": ";".join(app_path_parts),
            "INCLUDE": ";".join([_wp(p) for p in app_inc_linux]),
            "EXTERNAL_INCLUDE": ";".join([_wp(p) for p in app_inc_linux]),
            "LIBPATH": ";".join([_wp(p) for p in app_libpath_linux]),
            "LIB": ";".join([_wp(p) for p in app_lib_linux]),
        }

        # WDM INCLUDE / LIB / LIBPATH
        wdm_inc_linux = []
        for cand in [
            _join_if_exists(repository_ctx, layout.sdk_dir, "Include", sdk_ver, "km"),
            _join_if_exists(repository_ctx, layout.sdk_dir, "Include", sdk_ver, "km", "crt"),
            _join_if_exists(repository_ctx, layout.sdk_dir, "Include", sdk_ver, "shared"),
            _join_if_exists(repository_ctx, layout.msvc_dir, "include"),
        ]:
            if cand:
                wdm_inc_linux.append(cand)

        km_layout = layout32 if (platform in plat32 and layout32) else layout
        km_ver = km_layout.sdk_version
        wdm_lib_linux = []
        for cand in [
            _join_or_expected(repository_ctx, km_layout.sdk_dir, "Lib", km_ver, "km", platform),
            _join_or_expected(repository_ctx, layout.sdk_dir, "Lib", sdk_ver, "um", platform) if platform in arms else None,
        ]:
            if cand:
                wdm_lib_linux.append(cand)

        wdm_libpath_linux = [target_lib_msvc]
        wdm_path_parts = []
        if target_bin:
            wdm_path_parts.append(_wp(target_bin))
        wdm_path_parts.append(_wp(layout.sdk_bin_dir))

        build_envs["wdm_" + platform] = {
            "PATH": ";".join(wdm_path_parts),
            "INCLUDE": ";".join([_wp(p) for p in wdm_inc_linux]),
            "EXTERNAL_INCLUDE": ";".join([_wp(p) for p in wdm_inc_linux]),
            "LIBPATH": ";".join([_wp(p) for p in wdm_libpath_linux]),
            "LIB": ";".join([_wp(p) for p in wdm_lib_linux]),
        }

        # Deduplicated Linux include directories for Bazel's /showIncludes validation.
        seen = {}
        inc_list = []
        for p in app_inc_linux + wdm_inc_linux:
            if p not in seen:
                seen[p] = True
                inc_list.append(p)
        builtin_inc_dirs[platform] = inc_list

    def _esc(s):
        return s.replace("\\", "\\\\")

    common_vars = {
        "%{wine_bin}": _esc(wine_bin),
        "%{wineserver_bin}": _esc(wineserver_bin),
        "%{wine_prefix}": _esc(wine_prefix),
        "%{default_winepath}": _esc(";".join(default_winepath_parts)),
        "%{drive_map}": _dict_to_starlark_str(drive_map),
        "%{wine_tmp}": _esc(wine_tmp),
    }

    rc_exe = _join_if_exists(repository_ctx, layout.sdk_bin_dir, "rc.exe")
    tracewpp_exe = _join_if_exists(repository_ctx, layout.sdk_bin_dir, "tracewpp.exe")
    midl_exe = _join_if_exists(repository_ctx, layout.sdk_bin_dir, "midl.exe")
    host_cl_exe = _join_if_exists(repository_ctx, layout.host_binroot, "x64" if host_cpu != "arm64_linux" else "arm64", "cl.exe")

    if not rc_exe:
        fail("Failed to locate rc.exe in %s" % layout.sdk_bin_dir)
    if not tracewpp_exe:
        fail("Failed to locate tracewpp.exe in %s" % layout.sdk_bin_dir)
    if not midl_exe:
        fail("Failed to locate midl.exe in %s" % layout.sdk_bin_dir)

    _emit_wrapper(repository_ctx, wrapper_tpl, "rc_wrapper.py", "exec", common_vars, tool_path = rc_exe)
    _emit_wrapper(repository_ctx, wrapper_tpl, "tracewpp_wrapper.py", "tracewpp", common_vars, tool_path = tracewpp_exe)
    _emit_wrapper(repository_ctx, wrapper_tpl, "midl_wrapper.py", "exec", common_vars, tool_path = midl_exe)
    _emit_wrapper(repository_ctx, wrapper_tpl, "ewdk_command.py", "ewdk_command", common_vars)

    if repository_ctx.attr.default_constraint:
        default_constraint = 'default_constraint_value = ":ewdk_cc",'
    else:
        default_constraint = "# default_constraint_value omitted (configure(default_constraint = False))"

    launch_env_map = {
        "WINEPATH": ";".join(default_winepath_parts),
        "WINDOWSSDKDIR": _wp(layout.sdk_dir) + "\\",
        "VERSION_NUMBER": sdk_ver,
        "VCTOOLSVERSION": layout.msvc_version,
        "PLATFORM": host_platform,
    }
    launch_env_str = "".join(
        ['    "{}": "{}",\n'.format(k, v.replace("\\", "\\\\")) for k, v in launch_env_map.items()]
    )

    tpl_vars = {
        "%{exec_os_constraint}": '"@platforms//os:linux"',
        "%{arm_target_constraint}": "@platforms//cpu:arm",
        "%{msvc_path_env_key}": "WINEPATH",
        "%{ewdk_default_constraint}": default_constraint,
        "%{ewdk_launch_env}": launch_env_str,
        "%{msvc_env_tmp}": wine_tmp.replace("\\", "\\\\"),
        "%{msvc_rc_wrapper}": "rc_wrapper.py",
        "%{msvc_tracewpp_wrapper}": "tracewpp_wrapper.py",
        "%{msvc_midl_wrapper}": "midl_wrapper.py",
        "%{msvc_ewdk_command_wrapper}": "ewdk_command.py",
        "%{msvc_tool_wrappers}": _list_to_starlark_str(_tool_wrapper_names(platforms, arms, plat32)),
        "%{msvc_tracewpp_cfgdir}": (_wp(layout.wpp_cfgdir) if layout.wpp_cfgdir else "").replace("\\", "\\\\"),
    }

    for platform in platforms:
        target_bin = _join_if_exists(repository_ctx, layout.host_binroot, platform)
        tpl_vars["%%{msvc_builtin_include_dirs_%s}" % platform] = _list_to_starlark_str(builtin_inc_dirs[platform])
        tpl_vars["%%{deps_scanner_%s}" % platform] = "deps_scanner_%s.py" % platform

        if not target_bin:
            msg = "Target '%s' is not available in this EWDK (%s)" % (platform, layout.host_binroot)
            for tool_key in ["lib", "cl", "link", "dumpbin"]:
                wname = "%s_%s.py" % (tool_key, platform)
                _emit_wrapper(repository_ctx, wrapper_tpl, wname, "unsupported", common_vars, tool_path = msg)
                tpl_vars["%%{msvc_%s_path_%s}" % (tool_key, platform)] = wname
            _emit_wrapper(repository_ctx, wrapper_tpl, "deps_scanner_%s.py" % platform, "unsupported", common_vars, tool_path = msg)
            if platform in arms:
                asm_w = "arm_asm.py" if platform in plat32 else "arm_asm64.py"
                _emit_wrapper(repository_ctx, wrapper_tpl, asm_w, "unsupported", common_vars, tool_path = msg)
                tpl_vars["%%{msvc_armasm_wrapper_%s}" % platform] = asm_w
            else:
                ml_w = "ml_%s.py" % platform
                _emit_wrapper(repository_ctx, wrapper_tpl, ml_w, "unsupported", common_vars, tool_path = msg)
                tpl_vars["%%{msvc_ml_path_%s}" % platform] = ml_w
            continue

        cl_exe = _join_if_exists(repository_ctx, target_bin, "cl.exe")
        lib_exe = _join_if_exists(repository_ctx, target_bin, "lib.exe")
        link_exe = _join_if_exists(repository_ctx, target_bin, "link.exe")
        dumpbin_exe = _join_if_exists(repository_ctx, target_bin, "dumpbin.exe")

        for tool_key, exe, mode in [
            ("lib", lib_exe, "link"),
            ("cl", cl_exe, "cl"),
            ("link", link_exe, "link"),
            ("dumpbin", dumpbin_exe, "exec"),
        ]:
            wname = "%s_%s.py" % (tool_key, platform)
            if exe:
                _emit_wrapper(repository_ctx, wrapper_tpl, wname, mode, common_vars, tool_path = exe)
            else:
                _emit_wrapper(repository_ctx, wrapper_tpl, wname, "unsupported", common_vars, tool_path = "%s not found for %s" % (tool_key, platform))
            tpl_vars["%%{msvc_%s_path_%s}" % (tool_key, platform)] = wname

        _emit_wrapper(repository_ctx, wrapper_tpl, "deps_scanner_%s.py" % platform, "deps_scanner", common_vars, tool_path = cl_exe or "")

        if platform in arms:
            asm_name = "armasm.exe" if platform in plat32 else "armasm64.exe"
            asm_exe = _join_if_exists(repository_ctx, target_bin, asm_name)
            asm_w = "arm_asm.py" if platform in plat32 else "arm_asm64.py"
            if asm_exe and cl_exe:
                _emit_wrapper(repository_ctx, wrapper_tpl, asm_w, "arm_asm", common_vars, cl_path = cl_exe, armasm_path = asm_exe)
            else:
                _emit_wrapper(repository_ctx, wrapper_tpl, asm_w, "unsupported", common_vars, tool_path = "%s not found for %s" % (asm_name, platform))
            tpl_vars["%%{msvc_armasm_wrapper_%s}" % platform] = asm_w
        else:
            ml_name = "ml.exe" if platform in plat32 else "ml64.exe"
            ml_exe = _join_if_exists(repository_ctx, target_bin, ml_name)
            ml_w = "ml_%s.py" % platform
            if ml_exe:
                _emit_wrapper(repository_ctx, wrapper_tpl, ml_w, "exec", common_vars, tool_path = ml_exe)
            else:
                _emit_wrapper(repository_ctx, wrapper_tpl, ml_w, "unsupported", common_vars, tool_path = "%s not found for %s" % (ml_name, platform))
            tpl_vars["%%{msvc_ml_path_%s}" % platform] = ml_w

    for key, buildenv in build_envs.items():
        include = buildenv["INCLUDE"]
        tpl_vars["%%{msvc_env_path_%s}" % key] = buildenv["PATH"].replace("\\", "\\\\")
        tpl_vars["%%{msvc_env_include_%s}" % key] = include.replace("\\", "\\\\")
        tpl_vars["%%{msvc_env_external_include_%s}" % key] = buildenv.get("EXTERNAL_INCLUDE", include).replace("\\", "\\\\")
        tpl_vars["%%{msvc_env_libpath_%s}" % key] = buildenv["LIBPATH"].replace("\\", "\\\\")
        tpl_vars["%%{msvc_env_lib_%s}" % key] = buildenv["LIB"].replace("\\", "\\\\")

    repository_ctx.template("BUILD", tpl_path, tpl_vars)

    vscode_env = {
        "PLATFORM": host_platform,
        "_CL_PATH": _wp(host_cl_exe) if host_cl_exe else "",
        "VERSION_NUMBER": sdk_ver,
    }
    build_vscode_fn(repository_ctx, vscode_cfg_path, vscode_env, build_envs)
    build_cmd_helpers_fn(repository_ctx, cmd_helper_path, build_envs)
