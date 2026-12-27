# Fuzzers

Whatever somebody gives to `rekernel`, it says what is wrong with it, or makes an image of it that does not get out of
its sandbox. That is a lot to believe of parsers, compilers and a host of thousands of lines, so there are programs that
try to show the opposite, from what the tool reads to what a guest does once it runs:

| | What is wrong or random | What has to be so |
|---|---|---|
| `zig build fuzz` ([src/fuzz_tests.zig](../../src/fuzz_tests.zig)) | what the parsers read, led by coverage: manifests, command lines, archives, Wasm, snapshots, packets, names and rules of networks | no panic, no leak, and what is written reads back as the same |
| `--phase wasm2c` | modules for `wasm2c` | it ends with an error, or with C |
| `--phase seal` | manifests, objects, archives and options for `rekernel seal` | it ends with an error, or with an image, and nothing of it runs on |
| `--phase hostile` | the guest's kernel, which somebody else took over | the machine ends, and that is all |
| `--phase modules` | kernels that are WebAssembly of any kind | an image does the same at all levels of optimization, and stops where WebAssembly does |
| `--phase programs` | C programs with constructors, files, variables and `fork()`, in both modes and from snapshots | their output is as computed beforehand |
| `--phase guest` | a program that attacks its kernel, broken disks, and packets of `AF_VSOCK` | the machine ends in good order, or says why not |

Images run in their sandbox, as always. There is a file and a listener beside each machine that it is not to reach, and
that must not see anything of it (`Secrets` in [tools.py](tools.py)). No process may be left after it.

## Running them

```sh
zig build test                               # the tests of src/fuzz_tests.zig, and what they found before
zig build fuzz --fuzz=50K                    # all of them, led by coverage
zig build fuzz -Dfuzz-filter=wasm64 --fuzz   # one of them, without end

python3 test/fuzz --phase hostile            # one phase
python3 test/fuzz --phase all --kit "$KIT"   # all, with a kernel kit for those that have Linux
```

`--seed` and `--iters` say what is done and for how long: with the same ones a phase does the same again, but for what
threads do to each other. `--keep DIRECTORY` leaves the images there. `zig build test-tsan` runs the unit tests with
ThreadSanitizer.

## The hostile kernel

The guest's kernel is not trusted ([SECURITY.md](../../SECURITY.md)), and nothing that a program does shows whether the
host stands up to one that a program took over. So `--phase hostile` has a kernel of its own,
[hostile_kernel.c](hostile_kernel.c), for both modes:

- It does each thing that no kernel may do (`attacks`), one in a machine. Each has to end that with a trap.
- *Storms*: several CPUs call the host's functions at once, with addresses, lengths, handles and tasks that are right,
  wrong, or just at the edge, and memory that changes under the host's hands. The functions are read from the host's
  source ([host_calls.py](host_calls.py)), so a new one takes part by itself.
- In `separate` mode it runs programs too ([hostile_program.c](hostile_program.c)), which move between CPUs, get
  signals, throw exceptions through the kernel, and end anywhere.
- So it does in an image of `--deterministic-fuel`, where these have page tables in software. Half of the storms there are
  replayed, and have to leave the same memory both times.

A storm's `wild` says how often it does what makes no sense. With `wild=0` the kernel is an honest one that does odd
things in odd order: such a storm has to last to its end, with the host and the kernel of one mind about which tasks may
change CPUs. The host of these images is built with the checks of Zig and
some of its own (`std.debug.runtime_safety`).

A hole that was closed needs something here that finds it again: take the check out of the host, and see a storm, an
attack or a unit test fail.

## What they found

By `hostile`, all in the host of native images:

- A task that switched to itself, or ended and went on, had its stack freed or given to another CPU while in use.
- The kernel could have a program wait for it on one CPU and go on with it on another, with frames of the first one
  still on the stack. The first fix of that kept a program for ever where it was if a signal handler of another had
  started it with `exec()`; the tests of `fork()` noticed, the storms did not, and now do.
- The kernel said itself when an exception had passed it. It could have its own code taken for that of a program, which
  may be interrupted and moved to another CPU anywhere. Now the program's code says so where it catches one.
- An exception of a program that another CPU went on with was thrown to where the first CPU had left the stack.
- An exception that nobody caught was a null pointer in the host. It ended the machine, not the program: any program
  that jumps to a function that has returned could do it.
- A signal can interrupt a program that is on its way to where it catches an exception, and the signal handler that the
  kernel calls then may leave with another exception, to the same place. The host took that place for used up, and
  called `abort`: any program with such a handler could end the machine.
- In the few instructions after the host had caught an exception of a signal handler, another one went past the host. It
  counted that handler for ever, and so the program stayed on one CPU. Storms met this and the last once in some hundreds
  of times, on a busy machine. Now some of the programs' threads do little else than throw.
- The kernel can ask where it is, for a report. The text had addresses in it: so the guest knew where the host's code is,
  and a replayed machine did not have the same memory again.
- `memory.atomic.wait64` ended a machine that is replayed.
- The handler of traps called `getenv` while the program could still be interrupted, whose lock was then taken twice.

By the others, before:

- Lengths of sections and of memory that overflowed in the parsers of Wasm, objects and snapshots; archives that grew
  without a limit, or led out of their root.
- An `--allow-host` with a name that has no address allowed every host.
- Addresses of the guest that wrapped around before they were compared (block devices, snapshots).
- `int main(void)` gave a program two symbols of the same name.
- A program that ended by itself lost the profile of its first CPU.
- The length in a header of `AF_VSOCK` was passed on without a look at how much there was, and the guest's kernel
  stopped at that.
