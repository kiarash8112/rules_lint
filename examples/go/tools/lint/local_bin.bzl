"EXPERIMENT: wrap a prebuilt local binary as an executable target."

def _local_bin_impl(ctx):
    out = ctx.actions.declare_file(ctx.label.name)
    ctx.actions.symlink(output = out, target_file = ctx.file.src, is_executable = True)
    return [DefaultInfo(executable = out, files = depset([out]))]

local_bin = rule(
    implementation = _local_bin_impl,
    attrs = {"src": attr.label(allow_single_file = True)},
    executable = True,
)
