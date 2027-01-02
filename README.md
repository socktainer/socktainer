# Socktainer 🚢

[![Website](https://img.shields.io/badge/website-socktainer.github.io-blue)](https://socktainer.github.io)
[![Release](https://img.shields.io/github/v/release/socktainer/socktainer)](https://github.com/socktainer/socktainer/releases)
[![Homebrew](https://img.shields.io/homebrew/v/socktainer)](https://formulae.brew.sh/formula/socktainer)
[![Build](https://github.com/socktainer/socktainer/actions/workflows/next-build.yaml/badge.svg)](https://github.com/socktainer/socktainer/actions/workflows/next-build.yaml)
[![License](https://img.shields.io/github/license/socktainer/socktainer)](LICENSE)
[![Discord](https://img.shields.io/badge/discord-join-5865F2?logo=discord&logoColor=white)](https://discord.gg/Pw9VWKcUEt)

<p align="center">
  <img src="https://raw.githubusercontent.com/socktainer/media/main/socktainer-demo.gif" alt="Socktainer demo: Docker CLI talking to Apple containers through socktainer" width="800">
</p>

> [!NOTE]
> `socktainer` maintains to be compatible with [Docker Engine API v1.51](https://github.com/moby/moby/blob/v28.5.2/api/swagger.yaml).
>
> Progress is tracked in [#14](https://github.com/socktainer/socktainer/issues/14) and [#90](https://github.com/socktainer/socktainer/issues/90).

<!--toc:start-->

- [Socktainer 🚢](#socktainer-🚢)
  - [Quick Start ⚡](#quick-start)
    - [Launch socktainer 🏁](#launch-socktainer-🏁)
    - [Using Docker CLI 🐳](#using-docker-cli-🐳)
  - [Key Features ✨](#key-features)
  - [Requirements 📋](#requirements-📋)
  - [Installation 🛠️](#installation-🛠️)
    - [Homebrew](#homebrew)
      - [Stable Release](#stable-release)
      - [Pre Release](#pre-release)
    - [GitHub Releases](#github-releases)
  - [Usage 🚀](#usage-🚀)
    - [Volume sync mode](#volume-sync-mode)
    - [VM memory](#vm-memory)
    - [DNS upstream](#dns-upstream)
    - [Volume compatibility — Postgres](#volume-compatibility--postgres)
  - [Building from Source 🏗️](#building-from-source-🏗️)
    - [Prerequisites](#prerequisites)
    - [Build & Run](#build-run)
    - [Testing ✅](#testing)
    - [API conformance (TCK)](#api-conformance-tck)
  - [Contributing 🤝](#contributing-🤝)
    - [Workflow](#workflow)
    - [Developer Notes 🧑‍💻](#developer-notes-🧑‍💻)
  - [Security & Limitations ⚠️](#security-limitations-️)
  - [Community 💬](#community-💬)
  - [License 📄](#license-📄)
  - [Acknowledgements 🙏](#acknowledgements-🙏)
  <!--toc:end-->

Socktainer is a CLI/daemon that exposes a **Docker-compatible REST API** on top of Apple's containerization libraries 🍏📦.

It allows common Docker clients (like the Docker CLI) to interact with local containers on macOS using the Docker API surface 🐳💻.

📖 Documentation and website: **[socktainer.github.io](https://socktainer.github.io)**

[**Podman Desktop Apple Container extension**](https://github.com/podman-desktop/extension-apple-container) uses socktainer to visualize Apple containers/images in [Podman Desktop](https://podman-desktop.io/).

---

## Quick Start ⚡

Get started with socktainer CLI in just a few commands:

### Launch socktainer 🏁

```bash
./socktainer
[ INFO ] Docker context 'socktainer' ready — run: docker context use socktainer
[ NOTICE ] DNS server listening on port 2054
[ NOTICE ] Server started on http+unix: $HOME/.socktainer/container.sock
...
```

If Apple Container's own service isn't already running, socktainer starts it
automatically first (like colima does for Docker) — no separate `container
system start` step needed — then continues with the rest of startup above:

```text
Launching container-apiserver...
[ INFO ] Apple Container service not running — attempting to start it...
[ INFO ] Apple Container service started
[ INFO ] Docker context 'socktainer' ready — run: docker context use socktainer
...
```

<details>
<summary>Opt out of automatic Apple Container startup</summary>

Pass `--no-auto-start` to skip this — useful in CI or when managing Apple
Container's lifecycle yourself. If the service still isn't running, the normal
compatibility check (unless that's also disabled) catches it and aborts with a
clear message rather than starting socktainer against a dead backend:

```bash
socktainer --no-auto-start
```

</details>

<details>
<summary>Check Apple Container compatibility without starting socktainer</summary>

`--check-compatibility-only` pings Apple Container's service, prints the
version socktainer requires and the version the service reports, and exits. It
does not bind the socket, run socktainer's auto-start of Apple Container's
service (`container system start`) or touch Docker contexts, so it is safe to
run next to a socktainer that is already serving. (If Apple Container's service
is registered with launchd but not running, the ping itself may still let
launchd start it on demand.)

```bash
socktainer --check-compatibility-only
```

Exit status: `0` compatible (the service reports the required version or a
newer patch release of it), `1` incompatible version, `69` the service is
unreachable or its version can't be detected. (The `--check-compatibility` /
`--no-check-compatibility` pair only controls the check socktainer runs at
startup before serving.)

</details>

### Using Docker CLI 🐳

Socktainer automatically registers a `socktainer` Docker context on startup.
Activate it once:

```bash
docker context use socktainer
```

Then use Docker normally — no `DOCKER_HOST` needed:

```bash
docker ps        # List running containers
docker ps -a     # List all containers
docker images    # List available images
```

Switch back to another runtime at any time:

```bash
docker context use colima    # or "default", etc.
```

<details>
<summary>Opt out of automatic context creation</summary>

Pass `--no-docker-context` to skip writing the context file on startup — useful
in CI or when managing Docker contexts manually:

```bash
socktainer --no-docker-context
```

Note: this flag skips **creating** the context but does not remove one that was
already created. To remove it: `docker context rm socktainer`.

</details>

<details>
<summary>Alternative: set DOCKER_HOST manually</summary>

```bash
export DOCKER_HOST=unix://$HOME/.socktainer/container.sock
docker ps
docker images
```

Or inline without exporting:

```bash
DOCKER_HOST=unix://$HOME/.socktainer/container.sock docker ps
DOCKER_HOST=unix://$HOME/.socktainer/container.sock docker images
```

</details>

---

## Key Features ✨

- Built on **Apple’s Container Framework** 🍏
- Provides **Docker REST API compatibility** 🔄 (partial)
- Listens on a Unix domain socket `$HOME/.socktainer/container.sock` and auto-registers a `socktainer` Docker context
- Supports container lifecycle operations: inspect, stop, remove 🛠️
- Supports image listing, pulling, deletion, logs, health checks, container stats. Exec without interactive mode 📄
- `docker stats` reports memory against the Apple Container VM limit (configurable via `--memory`, default 1 GiB per container), not the host RAM
- Broadcasts container events for client liveness monitoring 📡

---

## Requirements 📋

- **macOS 26 (Tahoe) on Apple Silicon (arm64)** Apple’s container APIs only work on arm64 Macs 🍏💻
- **Apple Container 1.8.0**

---

## Installation 🛠️

### Homebrew

`socktainer` is included in [Homebrew Formulae](https://formulae.brew.sh/formula/socktainer#default):

```shell
brew install socktainer
```

If you want to install the latest head version of socktainer:

```shell
brew install socktainer --HEAD
```

> [!NOTE]
> Formerly we have provided our own Homebrew tap. You may want to integrate it with the Homebrew official, and you can run the following command:
> 
> ```shell
> brew untap socktainer/tap
> ```

### GitHub Releases

Download from socktainer [releases](https://github.com/socktainer/socktainer/releases) page the zip or binary. Ensure the binary has execute permissions (`+x`) before running it.

---

## Usage 🚀

Refer to **Quick Start** above for immediate usage examples.

### Socket path

The Docker API is served on `$HOME/.socktainer/container.sock` by default. To serve it
elsewhere, pass an absolute path:

```bash
socktainer --socket-path "$HOME/.mytool/socktainer/api.sock"
SOCKTAINER_SOCKET_PATH="$HOME/.mytool/socktainer/api.sock" socktainer
```

This moves the socket only. To run a second instance beside the one your Docker context
points at, give it a state directory of its own too: see
[Running a second, private instance](#running-a-second-private-instance).

The flag takes precedence over `SOCKTAINER_SOCKET_PATH`. The socket is opened to all
users (the docker.sock relay needs it), so its directory is what keeps other users out:
a missing directory is created owner-only (`0700`), and an existing one open to group or
other users, through its mode or an access control list, is refused rather than changed.
Anything but a socket at the path is refused too, and so is a socket another instance or
process serves on (an instance holds a lock beside its socket, `api.sock.lock` here).
Give the socket a directory of its own.
Without `--no-docker-context`, the `socktainer` Docker context is pointed at the custom
socket.

### State directory

socktainer persists some state of its own: restart-policy overrides and container
lifecycle records, files staged for containers not started yet, and the generated
`/etc/hosts` files of containers created with `--add-host`. It keeps them in Apple
Container's application support directory by default
(`~/Library/Application Support/com.apple.container`). `--state-dir` (or
`SOCKTAINER_STATE_DIR`, the flag winning) moves them to an absolute directory of your
choosing, created owner-only (`0700`) when missing.

Each instance rewrites these files whole from what it holds in memory, so two instances
cannot share a state directory: socktainer locks it while it runs (`socktainer.lock`), and
refuses to start when another instance holds it.

### Running a second, private instance

A tool can run a socktainer of its own beside the one your Docker context points at by
giving it its own socket, state directory and DNS port:

```bash
socktainer \
  --socket-path "$HOME/.mytool/socktainer/api.sock" \
  --state-dir "$HOME/.mytool/socktainer/state" \
  --dns-port 2154 \
  --no-docker-context
```

The DNS server (`socktainer-dns` mode) is first tried on port 2054, or the one
`--dns-port` / `SOCKTAINER_DNS_PORT` names (the flag winning), and moves up to the next
free port when that one is taken.

Only the default instance supports restart policies: one with a state directory of its own
refuses to create containers with `--restart` (or `restart:` in a Compose file), and restarts
none.

Both instances still drive the same Apple Container service, so each one lists every
container and image, whichever instance created it. Keep to one instance per container: only
the instance a container was created through knows its exec instances, and the default
instance takes a stop of its containers made through the other one for a crash, so it may
restart them. In `socktainer-dns` mode, each named network's DNS forwarder container is named
after the network, so two instances should not both attach containers to the same named
network.

### Volume sync mode

Named volumes default to `nosync` — guest `fsync()` calls are not flushed to the
host disk on demand, matching Colima's behavior and giving ~1.5× speedup for
write-heavy workloads (postgres WAL, Kafka, Redis AOF).

**Tradeoff:** data written to a volume since the last OS page-cache flush could be
lost if the **host** (Mac) crashes or loses power. In a dev environment this is
acceptable; data is safe across normal `docker stop` / host restarts.

**Override globally** — apply the same mode to all named volumes (bind mounts and anonymous volumes are not affected):

```bash
socktainer --volume-sync=fsync   # honor guest fsyncs (durable)
socktainer --volume-sync=full    # fully synchronous writes (slowest)
socktainer --volume-sync=nosync  # default
```

**Override per volume** — `docker volume create -o sync=<mode>` persists the
choice for that volume regardless of the global flag:

```bash
docker volume create -o sync=fsync my-pgdata
docker run -v my-pgdata:/var/lib/postgresql/data postgres
```

Or using Docker Compose with `driver_opts`:

```yaml
services:
  postgres:
    image: postgres:latest
    volumes:
      - pgdata:/var/lib/postgresql/data

volumes:
  pgdata:
    driver: local
    driver_opts:
      sync: fsync
```

Valid modes: `nosync` · `fsync` · `full`

### VM memory

Each container runs in its own Apple Container VM with a fixed memory allocation.
Socktainer honors Docker's `--memory` flag and `mem_limit:` / `deploy.resources.limits.memory:` in Compose files.

```bash
docker run --memory 2g postgres          # 2 GiB VM
docker run --memory 512m redis           # 512 MiB VM
docker run postgres                      # 1 GiB VM (Apple Container default)
```

> **Note:** Apple Container allocates VM RAM at creation time — this is not a cgroup
> soft limit. Setting `--memory` too low will cause the process to OOM inside the VM.
>
> There is no "unlimited" mode: Docker's `--memory 0` (no limit) maps to the Apple
> Container default of **1 GiB**, not host RAM. To give a container more than 1 GiB,
> always pass an explicit `--memory` value.

In Docker Compose:

```yaml
services:
  kafka:
    image: confluentinc/cp-kafka
    mem_limit: 2g
  redis:
    image: redis:alpine
    mem_limit: 256m
```

### DNS upstream

Socktainer runs an embedded DNS server that resolves container names and forwards other
multi-label names (e.g. `github.com`) to an upstream resolver; unknown single-label names are
answered locally (NXDOMAIN/NODATA) and never forwarded. By default the upstream is the IPv4 gateway of the
`default` network (the vmnet gateway, e.g. `192.168.64.1`), falling back to `1.1.1.1` if the
gateway cannot be read.

On some managed Macs the vmnet gateway does not answer DNS queries, so containers on named
networks cannot resolve external names. The override only affects the embedded server, so it
applies to containers on named networks (including Docker Compose); containers on the
`default` network still query the vmnet gateway directly unless an upstream is configured (see below).

Point it at a resolver that already runs on the host (macOS has none on `127.0.0.1:53` by
default), for example a local DNS proxy installed by security or VPN software, or one you run
yourself. The address must be an IPv4 literal, with an optional port (default `53`):

```bash
socktainer --dns-upstream 127.0.0.1
SOCKTAINER_DNS_UPSTREAM=127.0.0.1:5353 socktainer
```

Use `auto` to follow the Mac's own DNS resolvers instead of naming one. Socktainer then forwards
to the global default resolvers (from SystemConfiguration, falling back to `/etc/resolv.conf`),
tries them in order if one answers SERVFAIL or REFUSED, and picks up changes such as a VPN
connecting or a network switch without a restart. Only IPv4 resolvers are used, and scoped or
split DNS (`/etc/resolver/*`, per-domain VPN resolvers) is not consulted; with no usable resolver
it uses the default described above.

```bash
socktainer --dns-upstream auto
SOCKTAINER_DNS_UPSTREAM=auto socktainer
```

When an upstream is configured (an address or `auto`), containers on the `default` network get
the embedded DNS server's forwarder as their nameserver too, so they use the same upstream, and
an explicit `--dns` / `HostConfig.Dns` (for example Compose `dns:`) is kept instead of being
replaced by the forwarder.

Do not point it at socktainer's own DNS port; that configuration is ignored with an error.

The `--dns-upstream` flag takes precedence over `SOCKTAINER_DNS_UPSTREAM`, which takes
precedence over gateway auto-detection. An invalid `--dns-upstream` value stops startup; an
invalid `SOCKTAINER_DNS_UPSTREAM` value is ignored with a warning. If you run socktainer as a
Homebrew service, the service does not read your shell environment, so set the variable in the
service's environment or run `socktainer` manually.

### Volume compatibility — Postgres

Apple Container's EXT4 volumes always contain `/lost+found`, which causes
`initdb` to fail with "directory exists but is not empty". Socktainer
automatically removes it from an empty volume when a container is created on
it, before `initdb` runs, unless a running container uses the volume.

### Loopback URLs in environment variables

Like Docker, Socktainer passes environment values through unchanged, so
`127.0.0.1` inside a container refers to the container itself. To have
URL-form values (`scheme://127.0.0.1:PORT` or `user@127.0.0.1:PORT`) rewritten
to the network gateway for a container on a named network, opt in with the
`socktainer.rewrite-loopback=true` container label.

### Peer hostnames in environment variables

Container hostnames in environment values are also left unchanged and resolved
through DNS at runtime. To have connection-string positions
(`scheme://NAME:PORT`, `user@NAME:PORT` or `host=NAME`) rewritten to the
current IP of the container that owns `NAME`, for a container on a named
network, opt in with the `socktainer.rewrite-peer-hostnames=true` container
label. The IP is captured when the container is created, so it goes stale if
that peer is later re-created with a new address.

---

## Building from Source 🏗️

### Prerequisites

- **Swift 6.4**
- **Xcode with the Swift 6.4 toolchain** (select the correct toolchain if installed in a custom location)

```bash
sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
```

### Build & Run

1. Build the project:

```bash
make
```

2. (Optional) Format the code:

```bash
make fmt
```

3. Run the debug binary:

```bash
.build/arm64-apple-macosx/debug/socktainer
```

> The server will create the socket at `$HOME/.socktainer/container.sock`.

### Testing ✅

Run unit tests:

```bash
make test
```

### API conformance (TCK)

The TCK checks a **running** socktainer endpoint by endpoint, against the
[Docker Engine API](https://github.com/moby/moby/blob/v28.5.2/api/swagger.yaml), and says how
much of it behaves like Docker. Unit tests need no daemon; this does.

```bash
socktainer &                 # or any instance: the TCK follows DOCKER_HOST
make tck                     # run every check
make tck-report              # build and open the report page
```

The same checks run unchanged against a real Docker engine, which both validates the checks
and gives the comparison the report shows (status code and response shape of every call):

```bash
colima start
make tck-reference REFERENCE=unix://$HOME/.colima/default/docker.sock
make tck-report
```

The report (`.build/tck/report.html`) gives, over the endpoints that apply to socktainer (Swarm
and plugin endpoints are left out):

| Figure | Meaning |
|---|---|
| **Conformance** | endpoints whose checks all pass |
| **Implemented** | endpoints socktainer registers a route for |
| **Covered** | endpoints with at least one check |
| **Parity** | checks answered like the reference engine: same verdict, status code and JSON shape |
| **Filters**, **Parameters**, **Status codes** | of the filter keys, query parameters and status codes the API documents for these endpoints: how many *work* (a passing check exercises them), how many are *known gaps* (tested, the engine answers something else) and how many are *untested* |

plus the state of each endpoint on both engines, the fields missing or extra compared with the
reference, the known issues, and the progress of these figures over the runs.

| Variable | Use |
|---|---|
| `DOCKER_HOST` | `unix://` socket to check (default `$HOME/.socktainer/container.sock`) |
| `TCK_IMAGE` | image with a shell used by the checks (default `alpine:latest`) |
| `TCK_FILTER` | run a subset, e.g. `make tck TCK_FILTER=ContainersTCK` (left out of the progress history) |
| `TCK_ARGS` | passed to `swift test`, e.g. `--xunit-output tck.xml` |
| `TCK_OUT` | result directory (default `.build/tck`) |

Everything the TCK creates is named `tck-…` and labelled `tck=1`; it removes it, and prunes
only by that label, so your own containers, images, volumes and build cache are left alone.

**Adding a check** is one line in the matching `Tests/socktainerTCK/*TCK.swift`: a unique id,
the endpoint as the API spells it, the expected status and, optionally, what the reply must hold.

```swift
try await TCK.check("CTR-002", .GET, "/containers/{id}/json", id) { $0["State"]["Status"].string == "created" }
```

- The suites go by concern: one per area for the life cycle, then `FiltersTCK` (every filter key
  against resources made for it), `ParametersTCK`, `ErrorsTCK` (404, 400, 409), `RunOptionsTCK`
  (`docker run` options seen from inside the container) and `ScenariosTCK` (containers finding
  each other by name, and a Compose project when `docker compose` is installed).
- A route registered without a check fails `make test` (`CatalogTCK`), so coverage cannot drift.
- A check that sends a query parameter or filter key the API does not document for its endpoint
  fails: a misspelt one would be ignored by the engine and prove nothing.
- A check for behaviour socktainer does not have yet takes `knownIssue: "#123"`: it is reported
  as a known issue without failing the run, and flagged the day it passes.
- `TCK.cli(…)` does the same through the `docker` CLI, for what a plain request cannot show
  (attach and exec streams, exit codes, stdin).
- `scripts/tck-catalog.sh` regenerates the endpoint catalog (`tck/docker-api.json`, with each
  endpoint's parameters, filter keys and status codes) when the targeted API version changes.
  Its `NA_PARAMS` and `NA_STATUSES` tables list, with the reason, what no check can exercise
  (Swarm-only parameters, a status code a real Docker engine does not return either).

---

## Contributing 🤝

We welcome contributions!

### Workflow

1. Fork the repository and create a feature branch 🌿
2. Open a PR against `main` with a clear description 📝
3. Add or update tests for new behavior (see `Tests/socktainerTests`) ✔️
4. Keep changes small and focused. Document API or behavioral changes in the PR description 📚

### Developer Notes 🧑‍💻

- Code organization under `Sources/socktainer/`:
  - `Routes/` — Route handlers 🛣️
  - `Clients/` — Client integrations 🔌
  - `Utilities/` — Helper utilities 🧰
- Document any public API or CLI changes in this README 📝

#### Piping I/O to container processes

When passing I/O to `ContainerClient.createProcess(stdio:)` or `ContainerClient.bootstrap(id:stdio:)`, **do not use Foundation's `Pipe()`**. Use `StdioPipes` from `Sources/socktainer/Utilities/DockerConnectionUtility.swift` instead.

**Background**: on Unix, every open file/socket/pipe is identified by a small integer called a *file descriptor* (fd). Apple's APIs dup the fds you pass into the container and then **immediately close your originals**. Foundation's `Pipe` doesn't know this happened — when it's eventually garbage-collected, it tries to `close()` the same fd number again. By then, that number may have been recycled for a NIO HTTP socket, so the double-close silently kills an active connection, corrupting the event loop and causing hard-to-reproduce crashes under concurrent load (issue [#107](https://github.com/socktainer/socktainer/issues/107)).

`StdioPipes` centralises allocation, EMFILE validation, and cleanup:

```swift
guard let pipes = StdioPipes.make([.stdin, .stdout, .stderr]) else { // or make(.all)
    throw Abort(.internalServerError, reason: "Failed to create I/O pipes")
}
let process: ClientProcess
do {
    process = try await ContainerClient().createProcess(..., stdio: pipes.stdioArray)
} catch {
    pipes.closeAll()          // Apple never received the fds — close all 6
    throw error
}
do {
    try await process.start()
} catch {
    pipes.closeAfterHandoff() // Apple owns stdin.read, stdout.write, stderr.write
    throw error
}
// Use pipes.stdout?.read, pipes.stderr?.read, pipes.stdin?.write in tasks
```

Ownership rules:
- **stdout/stderr**: Apple closes `.write`. You close `.read` when the reader task ends.
- **stdin**: Apple closes `.read`. You close `.write` when done sending input.
- `StdioPipes.make()` closes any partial pipes on EMFILE and returns `nil` — always `guard let`.

`make test` includes a `lint-pipes` check that fails if `= Pipe()` appears in any source file other than the one legitimate exception (`ClientRegistryService.swift`, which uses Foundation's own `Process`, not Apple Container APIs).

---

## Security & Limitations ⚠️

- Intended for **local development and experimentation** 🏠
- Running third-party container workloads carries inherent risks. Review sandboxing and container configurations 🔒
- Docker API compatibility is **partial**, focused on commonly used endpoints. See `Sources/socktainer/Routes/` for implemented routes
- Private registry auth currently depends on Apple `container` behavior. If login succeeds but private pulls/builds still fail, a manual workaround may be required. See [apple/container#816 comment 3534438608](https://github.com/apple/container/issues/816#issuecomment-3534438608) and [comment 3503618765](https://github.com/apple/container/issues/816#issuecomment-3503618765).
- `docker run --privileged` has no direct Apple Containerization equivalent — Apple Container has no privileged mode — but socktainer maps it onto the closest available approximation: **granting every capability** (`--cap-add=ALL`), the same grant its own builder container uses, and, as Docker does, **dropping the default masked and read-only paths** (so `/proc/sys` is writable; explicit `MaskedPaths`/`ReadonlyPaths` still apply). This is enough to unblock common uses of `--privileged` (e.g. buildx's `docker-container` driver rbind-mounting its build context, or Dagger's engine enabling IP forwarding), but it is not a full equivalent of real privileged mode — device access, seccomp, and AppArmor are unaffected. Use granular `--cap-add` / `--cap-drop` (and `--read-only`, `--sysctl`) directly if you need finer control than "all or nothing."
- `docker run --cpus` is honored, but Apple Container allocates a **whole vCPU count** to each container's VM rather than throttling a shared kernel's CFS quota. A fractional value is floored to the nearest whole core (minimum 1) — e.g. `--cpus=1.5` gets 1 vCPU, `--cpus=0.5` still gets 1. `--cpu-shares` (relative weighting) and `--cpu-period`/`--cpu-quota` have no equivalent and are not applied.
- On Apple silicon, every container's VM gets **Rosetta** when Rosetta is already installed, so x86_64 binaries run inside any container, as they do under Docker Desktop and colima. An amd64 container gets Rosetta whether or not it is installed (Apple installs it on first use); an arm64 container on a host without Rosetta does not. The startup log reports the host's Rosetta state. This is decided when a container is created: a container created before upgrading keeps its old settings until it is recreated (for a buildx builder, `docker buildx rm` then `docker buildx create`).
- In an arm64 container that has Rosetta, socktainer also **masks the x86_64 QEMU that BuildKit and Dagger's engine bundle** (`/usr/bin/buildkit-qemu-x86_64`, `/usr/local/bin/buildkit-qemu-x86_64`), replacing the file with `/dev/null`. Both tools decide whether to emulate amd64 with a self-check that always fails under Rosetta, because it runs in an empty chroot where Rosetta cannot start ([moby/buildkit#7110](https://github.com/moby/buildkit/issues/7110)), and then fall back to that QEMU. With it masked, they run `linux/amd64` steps natively and the kernel hands them to Rosetta, which is what Apple's own builder does by renaming the file at startup. A buildx builder still lists only `linux/arm64` in `docker buildx ls`, because the self-check still fails, but `--platform linux/amd64` builds work and run under Rosetta.
- Bind-mounting `/var/run/docker.sock` (e.g. `-v /var/run/docker.sock:/var/run/docker.sock`, used by tools like Supabase's `vector` log collector) is **transparently relayed** to socktainer's own Docker-compatible API, rather than dropped. This matches Docker's own behavior for the same bind mount, and carries the same well-known risk: **any container that requests this mount gets full control of every other container socktainer manages**, not just itself — the same exposure Docker itself has always had with this idiom, not something new to socktainer. This scales with the number of containers that request the mount, since each gets its own fully-privileged, independent connection.
- `docker export` streams the container's root filesystem; exporting a running container yields a volatile snapshot, same as Docker. One visible difference: the tar contains **no `/.dockerenv`** — Docker's daemon fabricates that file inside every container at start, Apple Container does not. Tools that probe `/.dockerenv` to detect "am I inside a container" won't find it in filesystems exported from socktainer.
- `docker run --restart` is honored (`no`, `always`, `unless-stopped`, `on-failure[:max-retries]`), matching moby's restart-manager behavior closely, including its quirks:
  - Backoff between restart attempts doubles on rapid successive crashes (100ms → up to 1 minute), but resets back to 100ms once the container has managed to stay up for at least 10 seconds.
  - A manual stop or kill suppresses every policy for the current run. After a daemon restart, `always` restores a previously started instance, `unless-stopped` preserves a manual stop, and stopped `on-failure` instances are restored when a durable nonzero exit code and retry allowance remain (including after a manual stop); instances stay stopped when the exit code or bounded retry budget is unavailable.
  - Startup recovery uses durable instance identity and start evidence: running managed instances are adopted without another bootstrap, while stopped legacy instances lacking start evidence require an explicit start.

- `docker update` supports **restart policies only** (`--restart`). CPU and memory limits cannot change after create — Apple Container runs each container in a VM whose resources are fixed at boot. Resource-only updates return an error; a restart-policy update combined with resource flags applies the policy and returns a warning for the ignored fields. Updated policies are stored durably and, like create-time policies, are honored by startup recovery after a daemon restart.
- `docker load` accepts tarballs from real Docker (plain, gzip or zstd compressed). Index entries whose blobs are not in the tarball are dropped on load — `docker save` on real Docker ships only the pulling platform's blobs while keeping the full multi-platform index, so only that platform is imported.
- `docker save` writes only the platforms whose content is stored, as Docker does: Apple's Containerization pull stores an image's full multi-platform index but downloads only the local platform's blobs. The `docker save | docker load` round-trip is supported, but keeps one platform per image: the host's if it was saved.
- **`docker rmi` can expose an older build.** An existing image store may contain both a legacy short name (`foo:latest`) and the full name (`docker.io/library/foo:latest`). Socktainer prefers the full name but does not rewrite existing entries. When both exist, `docker rmi foo` removes only the full name. A subsequent `docker run foo` can then use the older local image. Check `docker images` for a remaining short name.
- `docker rename` works only for containers that have **never been started**, which covers Compose recreation (it renames its new replacement before starting it). Apple Container has no rename and names a container by its id, so socktainer recreates the container under the new name, keeping its Docker ID. A container that has run keeps a writable root filesystem that recreating would lose, so renaming it returns `409 Conflict`.
- `docker pause` / `docker unpause` are **not supported** — there is no freezer/checkpoint equivalent for Apple Container VMs.
- `docker network connect` / `disconnect` are accepted as **no-ops**: Virtualization.framework offers no NIC hotplug and Apple Container has no post-create attach API, so network membership is fixed at container create. Containers on user-created networks reach each other by name through socktainer's DNS, which covers the common Compose use.
- **Static container IPs** (`--ip`, IPAM per-container config) cannot be honored: Apple Container assigns addresses from a rotating allocator with no way to request a specific one. Name-based discovery via socktainer DNS is the supported alternative; addresses stay stable for a container's lifetime.
- `docker top` runs `ps` inside the container, so it needs `/bin/sh` there. Images without `ps` list `PID PPID CMD` read from `/proc`, and `ps_args` are ignored.
- Not yet implemented (endpoints answer an explicit error instead of pretending): `docker diff`, `docker search`, and `GET /distribution/{name}/json`.

### Docker Compose — inter-service DNS

Socktainer registers service names in its DNS server so Compose services can
reach each other by name. Two aliases are created per service:

| Alias | Example | Description |
|---|---|---|
| `service` | `db` | Short form — works within a single project |
| `service.project` | `db.myapp` | Project-qualified — unique across concurrent projects |

Set the project name explicitly via `name:` at the top of your Compose file
(otherwise Docker Compose derives it from the directory name):

```yaml
name: myapp   # sets com.docker.compose.project=myapp

services:
  web:
    image: nginx:alpine
    # can reach the database as 'db' or 'db.myapp'
  db:
    image: postgres:17
    environment:
      POSTGRES_PASSWORD: secret
```

> **Note:** Apple Container uses a single global hostname namespace. Two
> Compose projects running simultaneously with identically-named services
> (e.g. both have a `db` service) will share the short-form alias — last
> started wins. Use the qualified form (`db.myapp`) to resolve unambiguously.

### DNS modes

Socktainer resolves container names in one of two modes, selected at daemon start:

| Mode | Flag | How it works |
|---|---|---|
| `socktainer-dns` (default) | `--dns-mode socktainer-dns` | One DNS forwarder container per named network; names are served by socktainer's in-process DNS server. |
| `apple-dns` | `--dns-mode apple-dns` | No sidecars: names are registered as network aliases on each attachment and served by Apple Container's built-in DNS. |

The mode can also be set via the `SOCKTAINER_DNS_MODE` environment variable
(the flag takes precedence). `apple-dns` needs setup on the apple/container
side; the daemon refuses to start until it is done. See apple/container's
[networking guide](https://github.com/apple/container/blob/main/docs/networking.md)
for the steps.

In `apple-dns` mode:

- A container's hostname, name and aliases on a named network become
  `<label>.<network>.<domain>` unless they already end in a dot or the configured
  `<domain>`. Search domains let containers reach each other by short name.
- **Scaled Compose services**: the service name resolves to replica 1 only;
  replicas ≥2 are reachable by their container name alone and never take over
  the service name, even after replica 1 stops.
- **Compose recreation fails**: any attempt by `docker compose up` to recreate a
  container attached to a user-defined network will be rejected with a `409 Conflict`
  "name already in use" error, even if the old container is stopped. Recreate via
  `docker compose down && docker compose up`.
- **`--internal` (host-only) networks get no DNS at all**: neither external nor
  container names resolve. Use `--dns-mode socktainer-dns` (the default) when containers
  on internal networks need name resolution.
- **Unregistered short names can leak to your upstream DNS**: `socktainer-dns` mode
  answers them locally; `apple-dns` mode forwards them to your normal resolver.

### Container-to-container connections fail with `EHOSTUNREACH`

If inter-container connections start failing with `no route to host` / `EHOSTUNREACH` after heavy use (many networks created and destroyed), Apple Container's `vmnet` state has degraded — reset it with `container system stop && container system start`, then restart socktainer.

### Internal networks

Use `docker network create --internal <name>` or Compose's `internal: true` to create a network without external connectivity, backed by Apple Container's host-only mode. Network inspect reports `Internal: true`; the driver remains `nat`.

### Network subnets (IPAM)

Socktainer pins a stable subnet on each network it creates so that inter-container DNS keeps working across a `container system` restart (an unpinned network's subnet is reassigned by `vmnet` on restart, which would leave containers' DNS nameservers pointing at a dead address). An explicit `--subnet` / Compose `ipam.config.subnet` is honored; otherwise a free `192.168.x.0/24` is chosen automatically.

`IPAM.Config` fields other than `Subnet` — `Gateway`, `IPRange`, and `AuxiliaryAddresses` — are **not supported** by the Apple Container backend (the gateway is always the subnet's `.1` and addresses are allocated by `vmnet`). They are ignored, and a `WARNING` is logged when requested.

> **Note:** networks created before this behavior shipped are not pinned retroactively — recreate them (`docker compose down && docker compose up`) to get a stable subnet.

### Label key normalization

Apple Container only accepts lowercase label keys matching `[a-z0-9](?:[a-z0-9\-\.\/]*[a-z0-9])?`. Docker allows mixed-case, underscores, and other characters. Socktainer automatically normalizes label keys at create time:

- Uppercase → lowercase (`sessionId` → `sessionid`)
- Underscores → hyphens (`my_key` → `my-key`)
- Other invalid characters are dropped
- An `INFO` log is emitted for every key that is changed
- A `WARNING` is logged when a key becomes empty after normalization (dropped) or when two keys normalize to the same string (collision, last value wins)

Original keys are preserved via an internal mapping label (`socktainer.label-original-keys`) that is stored alongside the normalized keys and stripped from all API responses. As a result, `docker inspect`, filter lookups, and Go-template label access all return and match the original key exactly:

```bash
# Works — original key is restored transparently
docker inspect --format '{{index .Config.Labels "MyApp"}}' <container>
docker ps --filter label=MyApp=value
```

The one edge case: if two keys normalize to the same string (e.g. `MyKey` and `mykey`), the last one wins — a `WARNING` is logged so the loss is visible in Socktainer's output.

---

## Community 💬

Join the Socktainer community to ask questions, share ideas, or get help:

- **Website**: [socktainer.github.io](https://socktainer.github.io) – documentation and project news
- **Discord**: [discord.gg/Pw9VWKcUEt](https://discord.gg/Pw9VWKcUEt) – chat in real time with contributors and users
- **GitHub Discussions**: [socktainer/discussions](https://github.com/socktainer/socktainer/discussions) – ask questions or propose features
- **GitHub Issues**: [socktainer/issues](https://github.com/socktainer/socktainer/issues) – report bugs or request features

## License 📄

See the `LICENSE` file in the repository root.

---

## Acknowledgements 🙏

- Built using **Apple containerization libraries** 🍏
- Enables Docker CLI and other Docker clients to interact with local macOS containers 🐳💻
