#!/usr/bin/env python3
"""Connects the output of wasm2c: gen.py OUT.c KERNEL_DIR HOST.c PROGRAM.wasm:PROGRAM_DIR...

Writes the table of programs, what they import from the kernel, and stubs for the devices HOST.c does not have.
"""
import pathlib
import re
import sys

DECLARATION = re.compile(r"^(?:extern )?(\w+)( ?\*?) ?(w2c_\w+)\((struct w2c_\w+|w2c_\w+)\*(?:, ([^)]*))?\);$", re.M)
EXPORTS = {"start": "_rk_start", "init_data": "__rk_init_data", "call_clone": "_rk_call_clone",
           "call_sighandler": "_rk_call_sighandler", "call_sigaction": "_rk_call_sigaction"}


def mangle(name):  # as wasm2c does
    return re.sub(r"^_", "0x5F", name)


def declarations(header):
    """name -> (result type, argument types)"""
    return {m[3]: (m[1] + m[2].strip(), m[5].split(", ") if m[5] else []) for m in DECLARATION.finditer(header)}


def uleb(data, at):
    value = shift = 0
    while True:
        value |= (data[at] & 127) << shift
        shift += 7
        at += 1
        if not data[at - 1] & 128:
            return value, at


def dylink(wasm):
    """Size and alignment of a program's data, from its first section."""
    _, at = uleb(wasm, 9)
    size, at = uleb(wasm, at)
    assert wasm[8] == 0 and wasm[at:at + size] == b"dylink.0", "not a program"
    kind, at = uleb(wasm, at + size)
    _, at = uleb(wasm, at)
    assert kind == 1
    mem_size, at = uleb(wasm, at)
    align, at = uleb(wasm, at)
    return mem_size, 1 << align


def function(name, owner, result, types, body):
    args = "".join(f", {t} a{i}" for i, t in enumerate(types))
    return f"{result} {name}(struct {owner} *env{args}) {{ (void)env; {body} }}"


def main():
    out, kernel_dir, host, *programs = sys.argv[1:]
    kernel = declarations(pathlib.Path(kernel_dir, "uk.h").read_text())
    implemented = set(re.findall(r"^[\w ]+?[ *](w2c_\w+)\(", pathlib.Path(host).read_text(), re.M))
    lines = ['#include "host.h"']
    imports, table, weak = {}, [], set()
    for program in programs:
        path, directory = program.split(":")
        name = pathlib.Path(directory).name
        header = pathlib.Path(directory, f"{name}.h").read_text()
        mem_size, mem_align = dylink(pathlib.Path(path).read_bytes())
        lines.append(f'#include "{directory}/{name}.h"')
        imports |= {k: v for k, v in declarations(header).items() if k.startswith("w2c_env_")}
        # Its other imports are addresses of weak symbols that nothing defines.
        weak |= set(re.findall(r"\bu64\* ?(w2c_GOT0x2E\w+)\((struct w2c_\w+)\*\);", header))
        modules = re.search(rf"wasm2c_{name}_instantiate\(([^)]*)\)", header)[1].split(", ")[1:]
        arguments = ", ".join("env" if m == "struct w2c_env*" else "NULL" for m in modules)
        lines.append(f"static void instantiate_{name}(void *in, struct w2c_env *env)"
                     f" {{ wasm2c_{name}_instantiate(in, {arguments}); }}")
        fields = "".join(f", .{k} = (void *)w2c_{name}_{mangle(v)}" for k, v in EXPORTS.items())
        if f"w2c_{name}_0x5F_rk_fork_state(" in header:
            fields += f", .fork_state = (void *)w2c_{name}_0x5F_rk_fork_state"
        table.append(f'  {{.name = "{name}", .instance_size = sizeof(w2c_{name}), .mem_size = {mem_size}, .mem_align = {mem_align},'
                     f" .instantiate = instantiate_{name}{fields}}},")
    lines += ["const struct program programs[] = {", *table, "};",
              f"const int program_count = {len(table)};", "", "// What programs import."]
    globals_ = {"__memory_base": "&env->memory_base", "__table_base": "&env->table_base",
                "__stack_pointer": "w2c_uk_kw_uk_usp(env->kernel)", "kw_uk_tls": "w2c_uk_kw_uk_tls(env->kernel)"}
    for name, value in globals_.items():
        lines.append(f"u64 *w2c_env_{mangle(name)}(struct w2c_env *env) {{ return {value}; }}")
        imports.pop(f"w2c_env_{mangle(name)}", None)
    imports.pop("w2c_env_memory", None)
    lines += [f"u64 *{name}({owner} *none) {{ static u64 null; (void)none; return &null; }}" for name, owner in sorted(weak)]
    for name, (result, types) in sorted(imports.items()):
        export = name.replace("w2c_env_", "w2c_uk_", 1)
        if export in kernel:
            call = f"{export}(env->kernel{''.join(f', a{i}' for i in range(len(types)))});"
            body = call if result == "void" else f"return {call}"
        else:
            body = f'missing_import("{name.removeprefix("w2c_env_")}");'
        lines.append(function(name, "w2c_env", result, types, body))
    lines += ["", "// Devices that this host does not have."]
    for name, (result, types) in sorted(kernel.items()):
        if not name.startswith("w2c_unkernel_") or name in implemented:
            continue
        value = "-19" if name.endswith("_init") and not name.endswith("cow_init") else "-1" if name.endswith("claim_port") \
            else "-38" if name.endswith("uk_fork") or "_hnet_" in name or "_snapshot_" in name else "0"
        lines.append(function(name, "w2c_unkernel", result, types, "" if result == "void" else f"return ({result})(int64_t){value};"))
    pathlib.Path(out).write_text("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
