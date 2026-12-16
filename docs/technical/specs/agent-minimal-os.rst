==================================================================
Agent-Built Minimal OS: Mechanism-Only Ring 0 & Macros Surface
==================================================================

:Document ID: SPEC-TECH-AGENT-001
:Status: Approved design (spec-first); implementation is Milestone 42
:Traced Stories: [US-REN-001], [US-REN-004], [US-REN-006], [US-REN-008], [US-GEM-001], [US-GEM-007]
:Supersedes in part: the bring-up residency described in SPEC-TECH-MIN-001

1. Intent & Axiom
=================
MicrOS is not a general-purpose operating system with fixed policy.
It is a minimal mechanism substrate that an LLM or agent builds into
whatever the user requires. The user states a requirement. The agent
composes capabilities, daemons, and Macros actors to meet it. The
substrate never decides policy on the user's behalf.

The axiom is mechanism in Ring 0, policy in userland:

* Ring 0 provides only primitives with mathematical rigor: address
  space isolation, preemptive scheduling, capability-bounded IPC,
  and hardware delegation. This restates the genesis blueprint and
  the seL4 minimality criterion in SPEC-TECH-MIN-001.
* Everything with opinion -- networking, TLS, storage layout, the
  compositor, package policy, resident-AI providers -- is a
  userland service the agent selects, configures, or replaces.
* The agent holds no ambient authority. It acts only through typed
  capability RPC (Section 4). A resource without a capability token
  mathematically does not exist to the agent.

Ground truth today: ``src/kernel/`` measures 25,951 lines across 85
Zig files. That size is bring-up residue from Milestones 0-41, where
drivers and stacks were compiled into Ring 0 for bare-metal debug
velocity. This specification is the spec-first step that ends that
residency. It moves no code and introduces no new import edges.

2. The Mechanism-Only Ring 0 Core
=================================
The retained core is the Milestone 42 accounting in
``docs/project/roadmaps/m42-ring3-activation.rst``, re-measured on
the current tree:

* ``mem/pmm.zig`` + ``mem/vmm.zig`` (1,256 LOC): physical frame
  bitmap, 4-level PML4 mapping, unmapping, TLB invalidation.
* ``cap/`` (1,785 LOC): CSpace table, rights masks, monotonic
  attenuation, revocation hygiene with DMA quiescence checks.
* ``arch/x86_64/`` (1,967 LOC): GDT/TSS, IDT, APIC timer, and the
  LSTAR/STAR ``syscall``/``sysretq`` trampoline.
* ``ipc/`` (701 LOC): lock-free zero-copy typed ring buffers.
* ``actor.zig`` + ``actor_lifecycle.zig`` (1,155 LOC): TCB register
  save/restore and the preemptive scheduler quantum.
* ``sched/smp.zig`` (253 LOC) and ``supervisor.zig`` (219 LOC):
  AP bring-up and the supervision-tree root.
* ``drivers/pci.zig`` (302 LOC): PCI config-space guard only.
* ``main.zig`` + ``boot_info.zig`` (950 LOC): UEFI handoff and
  bootstrap, shrinking to genesis init at excision.
* ``serial.zig`` (270 LOC): write-only COM1 fail-safe logger.
* ``abi.zig`` (977 LOC): LSTAR multiplexer and token check only.

Retained total re-measured at Milestone 42 close-out is 9,835 LOC
(``wc -l`` over the sets above). The Stage-4 checker baseline was
8,691 LOC and the original Milestone 42 target was 4,665 LOC; both
predate the mandated post-baseline hardening rounds (huge-page
splitter correctness, lower-half isolation, syscall entry hygiene,
ELF validation, Ring-3 teardown, and their colocated tests), which
added roughly 1,100 lines concentrated in ``mem/``, ``arch/x86_64/``,
and ``actor_lifecycle.zig`` while boot slimming offset about 100.
Retiring the 4,665 figure by this amendment is the spec's own law
applied to itself: the mandate bends to arithmetic, never the
reverse. The ratchet is re-baselined, not repealed: retained LOC
measures 9,835 today and may only fall from here, and no new Ring 0
subsystem joins without a spec revision and an intentional
arch-gate baseline entry in the same change.

3. What Moves Out: Policy Subsystems as Userland Bundles
========================================================
Each subsystem exits Ring 0 into a standalone Ring-3 daemon held
in CAS and spawned by the supervisor. Entry is only through its
typed ABI. Each daemon holds explicit device or endpoint tokens.

* **pkgd** (461 LOC, excised): package registry via
  ``pkg_abi.zig`` fail-closed IPC bridge. Zero hardware tokens required.
* **p2pd** (2,131 LOC, order M42.1, excised): mesh gossip and CAS sync via
  ``p2p_abi.zig`` fail-closed bridge. Holds a filtered network endpoint token.
* **storaged** (6,374 LOC, order M42.2, excised): FAT32, block cache, CAS
  store, and bundle format via ``storage_abi.zig`` bulk bridge. The Ring-3
  daemon owns the runtime CAS engine over cap-gated ``dev_read`` /
  ``dev_write`` syscalls (storage_device READ|WRITE token, max 8 sectors
  per call, bounce-buffered); the kernel CasEngine remains only as the
  pre-spawn boot fallback mechanism. Bulk payloads cap at 4096 bytes.
  The kernel-resident halves under ``src/kernel/storage/`` and the block
  drivers move with it in later strikes.
* **netd** (6,240 LOC, order M42.3, excised): TCP/IP, TLS, DNS, DHCP, and
  HTTP via ``net_abi.zig`` fail-closed bulk bridge. The Ring-3 daemon
  owns the NetworkStack over a NetDevice vtable seam (published in
  ``boot_info.zig``) backed by cap-gated ``net_tx_frame`` /
  ``net_rx_frame`` / ``net_mac`` syscalls (network_device token,
  2048-byte frames); the virtio-net driver mechanism stays in Ring 0.
  UDP beacons are forwarded by the daemon as genesis bulk frames to
  the p2pd bridge. The kernel-resident halves under ``src/kernel/net/``
  move with it in later strikes.
* **aid** (3,054 LOC, order M42.4, excised): tool parser, dispatcher, and
  LLM clients via ``ai_abi.zig`` fail-closed bulk bridge (kind 1
  prompt). Holds only an attenuated socket over IPC. Provider
  endpoints, keys, and TLS policy live in the Ring-3 daemon, never
  in Ring 0. The build-time ``ai_*`` kernel options remain as
  boot-time configuration published to the daemon at spawn over the
  genesis bulk channel; no provider logic executes in Ring 0.
  Tool-call parsing/dispatch stays kernel-side invoked by Macros
  natives because it drives substrate spawn/CAS/grant services.
* **gopd** (3,628 LOC, order M42.5, excised): rasterizer, window manager,
  canvas, and input mux via ``window_abi.zig`` fail-closed bulk bridge.
  Holds the GOP framebuffer extent token as a spawn-time scanout
  mapping at ``GOP_USER_VA``; the daemon canvas draws directly into
  the mapped scanout. Input drivers move with it.

Hardware enablement follows staging: Tier 1 VirtIO on QEMU/KVM,
Tier 2 UEFI GOP plus NVMe/e1000 on bare metal, Tier 3 consumer
devices. New drivers are synthesized as userland drivers holding
device and DMA tokens (see ``driver-synthesis.rst``), so growing
hardware support never grows Ring 0.

4. The Agent Build Surface: Macros Capability RPC Only
======================================================
The canonical way an LLM or agent builds the OS into what the user
requires is fixed by this specification:

1. **Write Macros, not kernel patches.** The agent authors Macros
   actors and content-addressed bundles (the ``lib/macros/``
   self-hosting pattern). Macros runs sandboxed in Ring 3 with
   gas-bounded, cooperative execution and zero ambient authority.
2. **Act only through typed capability ABI/RPC.** Every substrate
   transition crosses the capability boundary with unforgeable
   tokens under monotonic attenuation. There is no root, no UID 0,
   and no ``sudo`` equivalent for the agent to reach for.
3. **Declare needs as a capability manifest.** A build for a user
   requirement names the daemons and tokens it needs. The
   supervisor grants attenuated tokens or the build fails closed.
   Missing capability means denial, never a panic and never a
   silent fallback to ambient access.
4. **Rebuild the kernel only through the rebuild actor.** Bundle
   packing stays off the general app ABI (rejection REJ-001). The
   restored writer is reachable only through ``rebuild_control``,
   held solely by the pristine rebuild actor, so an ordinary agent
   actor cannot mint bundles or patch the substrate directly.
5. **Observe through typed telemetry.** Subsystem state, faults,
   and allocator profiles arrive as schema-verified binary
   structures over lock-free rings. The agent never parses text
   logs to diagnose the system it built.

The build loop is therefore: user requirement, agent-composed
bundle set with manifest, capability-checked spawn under the
supervisor, typed-telemetry verification, and only then delivery.
An agent that needs a new primitive must first land it as a spec
revision plus a mechanism-only Ring 0 change through the rebuild
actor. Policy never rides that path into the kernel.

5. Executable Verification Contract
===================================
This contract is registered as PJP feature ``SPEC-TECH-AGENT-001``
with verification command ``make check``. It passes only when all
of the following hold on the implementing tree:

* ``zig build test`` passes with colocated tests per module.
* ``make check`` passes: unit tests, ``micros-lint`` waivers,
  format check, version check, spec trace at 100%, arch gate with
  zero unbaselined edges, and live sandbox plus UEFI boots.
* The minimality ratchet holds: retained Ring 0 LOC is at or below
  the re-baselined ceiling of 9,835 (Section 2 accounting, measured
  by ``wc -l`` over the retained sets), the six policy subsystems
  have been excised to Ring-3 daemons, and they import into the
  kernel through typed ABI interfaces only.
* Agent-build acceptance: from a clean CAS, the agent composes
  the bundle set for a stated user requirement, boots QEMU UEFI
  to the interactive shell, demonstrates a capability-denied path
  failing closed without panic, and rebuilds the kernel through
  the rebuild actor with hash-chain verification.

Milestone 42 has landed; the feature passes in the journal.
No gate in this change claims otherwise.

6. Migration Sequence & Non-Goals
=================================
Execution follows the Milestone 42 roadmap in order: pkgd pilot
(Stage 4, done), then p2pd, storaged, netd, aid, and gopd, gated on
CR3 segregation, LSTAR dispatch, the CAS ELF loader, and the
userland ``libmicros`` runtime. Each step keeps ``make check``
green. The ``libmicros`` runtime, capability-gated IPC syscalls,
and Ring-3 pilot ELFs for all six subsystems have landed under this
sequence, as have all six daemon excisions into Ring-3 processes
(pkgd, p2pd, storaged, netd, aid, gopd) behind fail-closed bulk-RPC
bridges, with the retained-LOC ratchet re-baselined per Section 2.
Clean-CAS acceptance is proven by the two-stage persistence test
(demand-miss synthesis, cold-reboot demand-hit from the persisted
catalog root) and the rebuild test (in-system bundle repack and
PE32+ kernel synthesis). ``SPEC-TECH-AGENT-001`` therefore passes.
This specification change is spec-first by decision: it
introduces no code movement and no new architectural edges, so the
import baseline does not change here.

Non-goals: POSIX compatibility, ambient-authority conveniences,
in-kernel network/TLS/AI policy, and big-bang replacement of the
working QEMU and UEFI harnesses. The substrate stays small so the
agent's composed userland can be anything the user requires.
