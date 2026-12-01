"""API for declaring a golangci-lint lint aspect that visits go_{library,binary,test} rules.

Typical usage in `tools/lint/linters.bzl`:

```starlark
load("@rules_lint//lint:golangci_lint.bzl", "lint_golangci_lint_aspect")

golangci_lint = lint_golangci_lint_aspect(
    binary = Label("@rules_lint//lint:golangci_lint_bin"),
    config = Label("//:.golangci.yml"),
)
```

This aspect is hermetic, per-package, and remote-cache friendly. It reuses
rules_go's `go_pkg_info_aspect` to obtain each package's pre-computed metadata
(`.pkg.json`), transitive export data (`.x`), and stdlib archives, then runs the
real golangci-lint binary against a static, file-reading `GOPACKAGESDRIVER`
(`//lint/private/gopackagesdriver_static`). No bazel-in-bazel, no network, no
shared module cache. Requires rules_go >= 0.61.0 for cgo test inputs.
"""

load("@io_bazel_rules_go//go/private:providers.bzl", "GoStdLib")
load("@io_bazel_rules_go//go/tools/gopackagesdriver:aspect.bzl", "GoPkgInfo", "go_pkg_info_aspect")
load("//lint/private:lint_aspect.bzl", "LintOptionsInfo", "OUTFILE_FORMAT", "SARIF_PARSER_TOOLCHAIN", "output_files", "should_visit")

_MNEMONIC = "AspectRulesLintGolangciLint"

# The rules_go Go toolchain type, used to reach the GoSDK (for GOROOT) at lint
# time. Reached via ctx.toolchains[...] because the aspect declares it in
# `toolchains` below.
_GO_TOOLCHAIN = "@io_bazel_rules_go//go:toolchain"
_DRIVER_TOOLCHAIN = Label("//tools/toolchains:gopackagesdriver_toolchain_type")

# Shared golangci-lint fact stores (see `share_facts` on lint_golangci_lint_aspect).
#
# stores: depset of tree artifacts, this package's store plus all transitive
# dependency stores, each written by a facts action.
GolangciFactsInfo = provider(
    doc = "Transitive golangci-lint cache stores (analyzer facts and results) for a Go package.",
    fields = {"stores": "depset of tree artifacts holding golangci-lint cache entries"},
)

def _stage_pkg_json(ctx, pkg_info, mnemonic):
    """Stage all .pkg.json (target + transitive deps + stdlib) into one directory."""
    json_files = pkg_info.pkg_json_files
    stdlib_json = [pkg_info.stdlib_json_file] if pkg_info.stdlib_json_file else []

    # Stage all .pkg.json (target + transitive deps + stdlib) into a single dir
    # the driver can glob via GOPACKAGESDRIVER_JSON_DIR. The stdlib_json_file
    # (~294 stdlib packages in one file) MUST be included: without it the driver's
    # registry has no stdlib packages, so it can neither inject their ExportFile
    # nor resolve dependencies' stdlib imports (e.g. encoding/xml, fmt).
    stage_inputs = depset(direct = stdlib_json, transitive = [json_files])
    json_dir = ctx.actions.declare_directory(OUTFILE_FORMAT.format(label = ctx.label.name, mnemonic = mnemonic, suffix = "pkgjson.d"))
    stage_args = ctx.actions.args()
    stage_args.add(json_dir.path)
    stage_args.add_all(stage_inputs)
    ctx.actions.run_shell(
        inputs = stage_inputs,
        outputs = [json_dir],
        command = 'dir="$1"; shift; mkdir -p "$dir"; for f in "$@"; do dest="$dir/$(basename "$f")"; cp -f "$f" "$dest"; chmod u+w "$dest"; done',
        arguments = [stage_args],
        mnemonic = mnemonic + "Stage",
        progress_message = "Staging Go package metadata for %{label}",
    )
    return json_dir

def _golangci_setup(ctx, driver, pkg_info, sdk, stdlib, config, json_dir, cacheprog):
    """Compute the env, inputs, tools and shell prologue shared by lint and facts actions."""

    # Transitive sources, including generated sources and cgo output trees.
    # Fact-producing analyzers must inspect dependencies on a cold cache.
    srcs = pkg_info.compiled_go_files
    stdlib_json = [pkg_info.stdlib_json_file] if pkg_info.stdlib_json_file else []

    # rules_go builds the stdlib into a single "pkg" tree exposed via
    # GoStdLib.libs, laid out as pkg/<goos>_<goarch>/<importpath>.a. The static
    # driver injects each as the ExportFile for the corresponding Standard
    # package (spike finding #1). NOTE: the GoSDK's own `libs` is empty for
    # modern (>=1.20) SDKs, which is why we read the BUILT stdlib here instead.
    stdlib_libs_list = stdlib.libs.to_list()

    # GOROOT is the directory containing the SDK root_file. golangci-lint shells
    # out to `go env` for its build context, so the go binary must also be on
    # PATH (at $GOROOT/bin). Dependency type info still comes from the injected
    # stdlib ExportFiles, not from compiling against GOROOT.
    goroot = sdk.root_file.dirname

    env = {
        "GOPACKAGESDRIVER": driver.path,
        "GOPACKAGESDRIVER_JSON_DIR": json_dir.path,
        "GOPACKAGESDRIVER_ROOTS": str(ctx.label),
        # The bazel placeholders in the staged JSON resolve against the sandbox
        # execroot, which the action runs in (cwd == execroot == ".").
        "GOPACKAGESDRIVER_EXECROOT": ".",
        "GOPACKAGESDRIVER_WORKSPACE": ".",
        "GOPACKAGESDRIVER_OUTPUT_BASE": ".",
        "GOFLAGS": "-mod=mod",
        "GOPROXY": "off",
        # x/tools' gcimporter has a data race when decoding export data
        # concurrently (golang/go #34895, #67725, #70015); GOMAXPROCS=1 removes
        # the common multi-core trigger of "concurrent map read and map write"
        # crashes. NOTE: this is a pragmatic mitigation, not a hard guarantee —
        # Go's preemptive scheduler can still interleave goroutines under a single
        # P — but in practice it eliminates the flake, and per-package lint actions
        # are small so the single-threaded cost is negligible. If flakes ever
        # resurface, the real fix is upstream serialization in the importer.
        "GOMAXPROCS": "1",
    }

    # GOPACKAGESDRIVER_STDLIB_PKG_DIR points at the dir that *contains* the
    # <goos>_<goarch>/ subtree of precompiled .a files. GoStdLib.libs is a single
    # tree artifact: the "pkg" directory itself (.../stdlib_/pkg). The driver
    # appends "<goos>_<goarch>/<importpath>.a" to it.
    if stdlib_libs_list:
        env["GOPACKAGESDRIVER_STDLIB_PKG_DIR"] = stdlib_libs_list[0].path

    transitive_inputs = [pkg_info.pkg_json_files, pkg_info.export_files, srcs, pkg_info.stdlib_cache_dir, sdk.srcs, sdk.headers, sdk.tools, sdk.libs, depset([sdk.go])]
    direct_inputs = [json_dir, driver, config, sdk.root_file] + stdlib_json + stdlib_libs_list
    tools = [driver]

    # Fixed /tmp paths share undeclared cache state between local actions.
    # Use a fresh directory per action, including when sandboxing is disabled.
    # golangci-lint also locks os.TempDir()/golangci-lint.lock, so isolate
    # TMPDIR to let independent Bazel actions run concurrently.
    prologue = """cache_dir="$(mktemp -d)" || exit 1; trap 'rm -rf "$cache_dir"' EXIT; """
    prologue += 'export HOME="$cache_dir" GOCACHE="$cache_dir/go" GOLANGCI_LINT_CACHE="$cache_dir/golangci" TMPDIR="$cache_dir/tmp"; mkdir -p "$TMPDIR"; '

    # GOROOT/PATH must be absolute: Go refuses to exec a `go` binary found via a
    # relative path ("cannot run executable found relative to current
    # directory"). The action runs at the execroot, so prefix with $PWD at
    # runtime. golangci-lint shells out to `go env` for its build context.
    prologue += 'export GOROOT="$PWD/' + goroot + '"; export PATH="$GOROOT/bin:$PATH"; '

    # Shared fact stores: every golangci-lint cache get/put goes to the helper,
    # which reads only declared dependency stores and writes only the declared
    # output store (if any). A get no store can answer is a miss, so
    # golangci-lint analyzes that dependency from source.
    if cacheprog:
        direct_inputs.append(cacheprog.import_file)
        transitive_inputs.append(cacheprog.imports)
        tools.append(cacheprog.tool)
        spec = '$PWD/{tool} -import-file=$PWD/{imports}'.format(tool = cacheprog.tool.path, imports = cacheprog.import_file.path)
        if cacheprog.out_dir:
            spec += " -dir=$PWD/" + cacheprog.out_dir.path
        else:
            spec += " -readonly"
        if cacheprog.stats:
            spec += " -stats"
        prologue += 'export GOLANGCI_LINT_CACHEPROG="' + spec + '"; '

    return struct(
        env = env,
        inputs = depset(direct = direct_inputs, transitive = transitive_inputs),
        tools = tools,
        prologue = prologue,
    )

def golangci_lint_action(ctx, executable, driver, pkg_info, sdk, stdlib, config, stdout, sarif, exit_code = None, options = [], mnemonic = _MNEMONIC, json_dir = None, cacheprog = None):
    """Run golangci-lint hermetically against a single Go package.

    Args:
        ctx: aspect evaluation context
        executable: the golangci-lint binary
        driver: the static GOPACKAGESDRIVER binary
        pkg_info: the GoPkgInfo provider from go_pkg_info_aspect
        sdk: the rules_go GoSDK provider (used to derive GOROOT and the go binary)
        stdlib: the rules_go GoStdLib provider (precompiled stdlib .a archives)
        config: the .golangci.yml config file
        stdout: human-readable report output file
        sarif: machine-readable (raw, pre-normalization) SARIF report output file
        exit_code: optional file capturing the exit code; if None, fail on violation
        options: extra command-line options
        mnemonic: action/output identifier; distinct for differently configured instances.
        json_dir: optional staged .pkg.json directory; staged here if None.
        cacheprog: optional struct(tool, import_file, imports, out_dir, stats) that
            routes golangci-lint's cache to declared fact stores. out_dir must be
            None here: the lint action only reads stores.

    Returns:
        nothing; declares the lint action.
    """
    if json_dir == None:
        json_dir = _stage_pkg_json(ctx, pkg_info, mnemonic)

    setup = _golangci_setup(ctx, driver, pkg_info, sdk, stdlib, config, json_dir, cacheprog)

    args = ctx.actions.args()
    args.add("run")
    args.add("--config", config.path)
    args.add_all(options)

    outputs = [stdout, sarif]

    # golangci-lint resolves a *relative* --output.sarif.path against its notion
    # of the workspace root, which under Bazel sandboxing is NOT the sandbox
    # execroot (it tries to mkdir the real workspace's bazel-out → "operation not
    # permitted"). Anchor the SARIF output at an absolute $PWD path inside the
    # sandbox, then copy it to the declared Bazel output. Likewise pass the
    # package pattern "./..." after the flags. The driver ignores the pattern
    # (roots come from GOPACKAGESDRIVER_ROOTS), but the CLI requires one.
    sarif_setup = 'gl_sarif="$PWD/rules_lint_golangci.sarif"; '
    run_golangci = '"$bin" "$@" --output.sarif.path "$gl_sarif" ./... >' + stdout.path + " 2>&1"
    copy_sarif = 'cp "$gl_sarif" ' + sarif.path

    # $1 is the golangci-lint binary path; "$@" (after shift) are its args. We
    # avoid str.format here because the shell expansions $@ / $? collide with
    # format's {} fields.
    if exit_code:
        # golangci-lint exits 1 when issues are found; capture rather than fail.
        command = setup.prologue + sarif_setup + 'bin="$1"; shift; ' + run_golangci + "; echo $? >" + exit_code.path + "; " + copy_sarif
        outputs.append(exit_code)
    else:
        # Fail with golangci-lint's own status, printing its findings so the
        # failed action shows them.
        command = setup.prologue + sarif_setup + 'bin="$1"; shift; ' + run_golangci + "; status=$?; " + copy_sarif + '; if [ "$status" -ne 0 ]; then cat ' + stdout.path + ' >&2; fi; exit "$status"'

    run_args = ctx.actions.args()
    run_args.add(executable.path)

    ctx.actions.run_shell(
        inputs = setup.inputs,
        outputs = outputs,
        command = command,
        arguments = [run_args, args],
        env = setup.env,
        mnemonic = mnemonic,
        progress_message = "Linting %{label} with golangci-lint",
        tools = [executable] + setup.tools,
        toolchain = _DRIVER_TOOLCHAIN,
    )

def golangci_lint_facts_action(ctx, executable, driver, pkg_info, sdk, stdlib, config, json_dir, cacheprog, mnemonic = _MNEMONIC):
    """Run golangci-lint on one package only to fill its fact store.

    The store (cacheprog.out_dir, a tree artifact) gets every cache entry that the
    dependency stores could not answer: this package's analyzer facts and results,
    plus entries for dependencies that have no store of their own (for example the
    standard library). Diagnostics are discarded; the lint action reports them.

    Args:
        ctx: aspect evaluation context
        executable: the golangci-lint binary
        driver: the static GOPACKAGESDRIVER binary
        pkg_info: the GoPkgInfo provider from go_pkg_info_aspect
        sdk: the rules_go GoSDK provider
        stdlib: the rules_go GoStdLib provider
        config: the .golangci.yml config file
        json_dir: staged .pkg.json directory
        cacheprog: struct(tool, import_file, imports, out_dir, stats); out_dir is required
        mnemonic: action/output identifier

    Returns:
        nothing; declares the facts action.
    """
    setup = _golangci_setup(ctx, driver, pkg_info, sdk, stdlib, config, json_dir, cacheprog)

    args = ctx.actions.args()
    args.add("run")
    args.add("--config", config.path)

    # Exit status 1 only means "issues found", which is expected here. Any other
    # non-zero status is a real failure (bad config, load error, helper error).
    command = setup.prologue + 'mkdir -p "' + cacheprog.out_dir.path + '"; bin="$1"; shift; '
    command += '"$bin" "$@" ./... >"$cache_dir/out.log" 2>&1; status=$?; '
    command += 'if [ "$status" -gt 1 ]; then cat "$cache_dir/out.log" >&2; exit "$status"; fi; '
    command += 'grep "^golangci_cacheprog: " "$cache_dir/out.log" >&2 || true'

    run_args = ctx.actions.args()
    run_args.add(executable.path)

    ctx.actions.run_shell(
        inputs = setup.inputs,
        outputs = [cacheprog.out_dir],
        command = command,
        arguments = [run_args, args],
        env = setup.env,
        mnemonic = mnemonic + "Facts",
        progress_message = "Computing golangci-lint facts for %{label}",
        tools = [executable] + setup.tools,
        toolchain = _DRIVER_TOOLCHAIN,
    )

def _normalize_sarif_action(ctx, raw_sarif, normalized_sarif):
    """Rewrite golangci-lint SARIF result URIs to workspace-relative paths.

    golangci-lint emits `artifactLocation.uri` values that are relative to the
    linter's CWD (the bazel execroot), reaching first-party sources via deep
    `../` traversal and external-dep sources via the bazel cache (spike finding
    #3). Neither form is portable across machines, which defeats remote-cache
    sharing of the SARIF output.

    This action canonicalizes each `uri` by keying on the `/execroot/<repo>/`
    segment that Bazel always places in the absolute path: everything after it is
    the workspace-relative path. For the main repo that yields `tools/sarif/sarif.go`;
    for a dependency it yields `external/...`, which reads as clearly non-local and
    never masquerades as a first-party path.

    Args:
        ctx: aspect evaluation context
        raw_sarif: the SARIF file produced by golangci-lint
        normalized_sarif: the rewritten, workspace-relative SARIF (machine output)
    """
    args = ctx.actions.args()
    args.add("-in", raw_sarif.path)
    args.add("-out", normalized_sarif.path)
    args.add("-label", ctx.label)
    args.add("-mnemonic", _MNEMONIC)
    ctx.actions.run(
        inputs = [raw_sarif],
        outputs = [normalized_sarif],
        executable = ctx.toolchains[SARIF_PARSER_TOOLCHAIN].sarif_parser_info.bin,
        toolchain = SARIF_PARSER_TOOLCHAIN,
        arguments = [args],
        mnemonic = ctx.attr._mnemonic + "Sarif",
        progress_message = "Normalizing golangci-lint SARIF URIs for %{label}",
    )

def _dep_stores(ctx):
    """Collect the transitive fact stores of a target's Go dependencies."""
    stores = []
    for attr_name in ("deps", "embed"):
        for dep in getattr(ctx.rule.attr, attr_name, None) or []:
            if GolangciFactsInfo in dep:
                stores.append(dep[GolangciFactsInfo].stores)
    return depset(transitive = stores)

def _write_import_file(ctx, output, stores):
    """Write one store directory path per line for the helper's -import-file."""
    args = ctx.actions.args()
    args.set_param_file_format("multiline")
    args.add_all(stores, expand_directories = False)
    ctx.actions.write(output = output, content = args)

# buildifier: disable=function-docstring
def _golangci_lint_aspect_impl(target, ctx):
    if GoPkgInfo not in target:
        return []

    share_facts = ctx.attr._share_facts
    visit = should_visit(ctx.rule, ctx.attr._rule_kinds)

    # With share_facts, every Go dependency gets a fact store, even when it is
    # not linted itself (external repos, other rule kinds, "no-lint" targets).
    if not visit and not share_facts:
        return []

    pkg_info = target[GoPkgInfo]
    sdk = ctx.toolchains[_GO_TOOLCHAIN].sdk
    stdlib = ctx.attr._go_stdlib[GoStdLib]
    golangci_lint = ctx.executable._golangci_lint
    driver = ctx.toolchains[_DRIVER_TOOLCHAIN].gopackagesdriver_info.bin
    config = ctx.file._config_file
    mnemonic = ctx.attr._mnemonic

    json_dir = _stage_pkg_json(ctx, pkg_info, mnemonic)

    providers = []
    lint_cacheprog = None

    if share_facts:
        # Debug aid: --define=golangci_lint_cacheprog_stats=1 prints the helper's
        # get/hit/miss/put counts (into the human report for lint actions).
        stats = "golangci_lint_cacheprog_stats" in ctx.var

        dep_stores = _dep_stores(ctx)
        store = ctx.actions.declare_directory(OUTFILE_FORMAT.format(label = target.label.name, mnemonic = mnemonic, suffix = "facts.d"))
        facts_imports = ctx.actions.declare_file(OUTFILE_FORMAT.format(label = target.label.name, mnemonic = mnemonic, suffix = "facts.imports"))
        _write_import_file(ctx, facts_imports, dep_stores)

        golangci_lint_facts_action(
            ctx,
            golangci_lint,
            driver,
            pkg_info,
            sdk,
            stdlib,
            config,
            json_dir,
            struct(tool = ctx.executable._cacheprog, import_file = facts_imports, imports = dep_stores, out_dir = store, stats = stats),
            mnemonic = mnemonic,
        )

        all_stores = depset(direct = [store], transitive = [dep_stores])
        providers.append(GolangciFactsInfo(stores = all_stores))

        if visit:
            # The lint action reads this package's own store too: the facts
            # action already cached its results, so linting is mostly a lookup.
            lint_imports = ctx.actions.declare_file(OUTFILE_FORMAT.format(label = target.label.name, mnemonic = mnemonic, suffix = "lint.imports"))
            _write_import_file(ctx, lint_imports, all_stores)
            lint_cacheprog = struct(tool = ctx.executable._cacheprog, import_file = lint_imports, imports = all_stores, out_dir = None, stats = stats)

    if not visit:
        return providers

    options = ctx.attr._options[LintOptionsInfo]
    outputs, info = output_files(mnemonic, target, ctx)

    extra_options = []
    if options.color:
        extra_options.extend(["--color", "always"])

    # NOTE: golangci-lint's --fix modifies sources in place rather than emitting
    # a unified diff (unlike shellcheck's --format diff). Producing a hermetic
    # patch would require staging writable source copies and diffing; patch/fix
    # mode is intentionally not wired here. See the report / README.

    # golangci-lint writes SARIF to a path we control. Capture the raw SARIF in
    # a temp file and normalize it into the machine output.
    raw_sarif = ctx.actions.declare_file(OUTFILE_FORMAT.format(label = target.label.name, mnemonic = mnemonic, suffix = "raw_sarif"))

    golangci_lint_action(
        ctx,
        golangci_lint,
        driver,
        pkg_info,
        sdk,
        stdlib,
        config,
        outputs.human.out,
        raw_sarif,
        outputs.human.exit_code,
        extra_options,
        mnemonic = mnemonic,
        json_dir = json_dir,
        cacheprog = lint_cacheprog,
    )

    _normalize_sarif_action(ctx, raw_sarif, outputs.machine.out)

    # The machine exit code mirrors the human exit code for this single action.
    if outputs.machine.exit_code:
        ctx.actions.symlink(output = outputs.machine.exit_code, target_file = outputs.human.exit_code)

    return [info] + providers

def lint_golangci_lint_aspect(binary, config, rule_kinds = ["go_library", "go_binary", "go_test"], mnemonic = _MNEMONIC, share_facts = False):
    """A factory function to create a golangci-lint linter aspect.

    Attrs:
        binary: a golangci-lint executable, typically `@rules_lint//lint:golangci_lint_bin`.
        config: the `.golangci.yml` config file.
        rule_kinds: which rule kinds to visit; defaults to go_library, go_binary, go_test.
        mnemonic: action/output identifier; use a distinct value for each differently configured instance.
        share_facts: experimental. Compute each Go package's analyzer facts once, in
            its own action, and share them with dependent lint actions as declared
            inputs (tree artifacts). Bazel's local and remote caches then reuse
            dependency analysis across lint roots. The aspect propagates along
            `deps` and `embed`. A fact a dependency store cannot supply falls back
            to source analysis.

    Returns:
        an aspect definition.
    """
    return aspect(
        implementation = _golangci_lint_aspect_impl,
        # Fact stores flow from dependencies to dependents.
        attr_aspects = ["deps", "embed"] if share_facts else [],
        # Reuse rules_go's per-package metadata (pkg.json, .x, stdlib).
        requires = [go_pkg_info_aspect],
        attrs = {
            "_mnemonic": attr.string(default = mnemonic),
            "_share_facts": attr.bool(default = share_facts),
            "_options": attr.label(
                default = "//lint:options",
                providers = [LintOptionsInfo],
            ),
            "_golangci_lint": attr.label(
                default = binary,
                executable = True,
                cfg = "exec",
            ),
            "_cacheprog": attr.label(
                default = Label("//lint/private/golangci_cacheprog"),
                executable = True,
                cfg = "exec",
            ),
            "_config_file": attr.label(
                default = config,
                allow_single_file = True,
            ),
            "_go_stdlib": attr.label(
                default = "@io_bazel_rules_go//:stdlib",
                providers = [GoStdLib],
            ),
            "_rule_kinds": attr.string_list(
                default = rule_kinds,
            ),
        },
        toolchains = [_GO_TOOLCHAIN, _DRIVER_TOOLCHAIN, SARIF_PARSER_TOOLCHAIN],
    )
