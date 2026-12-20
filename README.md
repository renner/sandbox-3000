# Sandbox 3000

**Sandbox 3000** is a small [podman](https://podman.io) setup for running coding
agents — [opencode](https://opencode.ai) and
[Claude Code](https://claude.com/claude-code) — in a throwaway container. Both
live in one image; `oc` launches opencode and `cl` launches Claude Code. The directory you
launch it from is mounted at `/work`, and your host SSH agent is forwarded in,
so commits can be signed without private keys ever entering the container.

## Quick start

```sh
./scripts/install.sh
cd ~/src/some-project
oc   # opencode
cl   # Claude Code
```

That's it. Each launches its agent in a sandbox with your SSH agent available.
The two keep separate home volumes, so config, logins and history never mix.

## Requirements

- `podman` (≥ 3.2 for podman secrets)
- `XDG_RUNTIME_DIR` set — already the case on systemd systems (`/run/user/$(id -u)`)
- A private SSH key at `~/.ssh/agent_sandbox` on the host is **recommended** (see [SSH keys](#ssh-keys))
- SELinux hosts are supported: the script relabels the project directory with `:Z`

## Install the shell integration

`scripts/sandbox-3000.sh` only *defines* functions, so it has to be
**sourced**; running it as a script does nothing. `scripts/install.sh` takes
care of that:

```sh
./scripts/install.sh
```

It copies `scripts/sandbox-3000.sh` to `~/.config/shell/`, adds a marked block to
`~/.bashrc` that sources it, and reminds you if `~/.ssh/agent_sandbox` is missing.
Open a new shell afterwards.

The script is safe to re-run. Running it again after a `git pull` updates the
installed functions, and the `~/.bashrc` block is never added twice. It also
migrates installs from before the rename (old `opencode-sandbox.sh` file and hook).

| Option | Effect |
| --- | --- |
| `--no-pull` | Skip pre-pulling the image |
| `--rc-file FILE` | Hook into `FILE` instead of `~/.bashrc` |
| `--uninstall` | Remove the function file and the `~/.bashrc` block |

`--uninstall` leaves the home volumes and your SSH key alone.

### Manual install

To do it by hand, copy the file and add this line to your shell's startup file:

```sh
install -D -m 0644 scripts/sandbox-3000.sh ~/.config/shell/sandbox-3000.sh

[ -f "$HOME/.config/shell/sandbox-3000.sh" ] && \
  . "$HOME/.config/shell/sandbox-3000.sh"
```

Which startup file that is depends on how your shells start:

| Shell | Startup file |
| --- | --- |
| Interactive bash (a terminal window) | `~/.bashrc` |
| Login shells | `~/.profile` (or `~/.bash_profile` if present) |

For bash, `~/.bashrc` alone is usually enough: login shells read
`~/.bash_profile`, `~/.bash_login` or `~/.profile` — whichever exists first —
and most distributions' default `.profile` sources `~/.bashrc`. Put the line in
one file only; sourcing it twice works, but just redefines the same function.

The functions use `local`, so source it from bash or zsh rather than a strict
POSIX `sh`.

## Usage

```sh
cd ~/src/some-project
oc
cl
```

`oc` and `cl` mount the **current directory** at `/work` and run opencode or
Claude Code there. They take the same options; everything below applies to both.

### Claude Code

On first run, use `/login` inside the container; the credentials are stored in
the `sdbx-claude-home` volume and persist. Alternatively store an
`ANTHROPIC_API_KEY` as a [podman secret](#api-keys). Auto-update is disabled in
the image; pull a new image to update. The container is the security boundary,
so you may want `cl --dangerously-skip-permissions`, but it is not the default.

### Running multiple instances

By default (no `--instance`), the unsuffixed resources are used:
- SSH agent socket: `$XDG_RUNTIME_DIR/agent-sandbox.sock` (shared by `oc` and `cl`)
- Named volume: `sdbx-opencode-home` / `sdbx-claude-home`
- Container name: `sdbx-opencode` / `sdbx-claude`

An existing `opencode-home[-NAME]` volume from before the rename is still used
by `oc` as long as the new `sdbx-opencode-home[-NAME]` does not exist.

To run isolated instances (e.g., for different projects simultaneously), use
`--instance NAME`:

```sh
oc --instance project1
oc --instance project2
```

Each explicitly named instance gets:
- Its own SSH agent socket: `$XDG_RUNTIME_DIR/agent-sandbox-NAME.sock`
- Its own named volume: `sdbx-<tool>-home-NAME`
- Its own container name: `sdbx-<tool>-NAME`

`--instance default` is treated as an explicit instance name and uses the
suffixed `*-default` resources; it does **not** refer to the unsuffixed
default.

Because the path is taken from `$PWD` at launch time, always `cd` to the project
you want to work on before calling `oc` or `cl`. Extra arguments are passed
through to the agent:

```sh
oc --help
```

### Copying config from a template instance

When creating a new instance, or to update an existing one, you can copy
configuration files from another instance using `--copy-config-from`. This is
useful for setting up a new project with a known-good configuration or syncing
config updates across instances:

```sh
# Copy from the unsuffixed default to a new instance
oc --instance newproject --copy-config-from

# Copy from an explicit named instance to a new instance
oc --instance newproject --copy-config-from baseconfig

# Update an existing instance's config (requires --force)
oc --instance newproject --copy-config-from baseconfig --force
```

The paths copied are listed in the `SDBX_COPY_PATHS_OPENCODE` and
`SDBX_COPY_PATHS_CLAUDE` arrays at the top of `scripts/sandbox-3000.sh`
(directories are copied recursively). For opencode: `~/.config/opencode/`,
`~/.config/git/`, `~/.gitconfig`, `~/.local/state/opencode/model.json`,
`~/.bashrc`, `~/.profile` and `~/.bash_history`. For Claude Code:
`~/.claude/settings.json`, `CLAUDE.md`, `agents/`, `skills/` and `commands/`
under `~/.claude/`, plus the same git and shell files. Paths
that don't exist in the source are reported as `skipped (not found)`; if
nothing at all could be copied, the command exits with an error. Session data
(databases, transcripts, logs, caches) is not copied, and neither are Claude
Code credentials, so each instance logs in on its own.

If a name is provided to `--copy-config-from`, it must refer to an existing
explicit instance volume of the same tool (e.g. `--copy-config-from default`
requires `sdbx-claude-home-default` for `cl`). If the source volume does not
exist, the command exits with an error.

Copying to an existing volume requires `--force` to confirm overwriting files.
The copy operation shows which files were copied.

| Option | Effect |
| --- | --- |
| `--no-pull` | Skip pre-pulling the image |
| `--instance NAME` | Use an explicitly named instance for isolation |
| `--copy-config-from [NAME]` | Copy config files from an instance; omit NAME to copy from the legacy unsuffixed default |
| `--force` | Allow copying config to an existing volume (overwrites files); requires `--copy-config-from` |

### Passing options to podman

`oc` and `cl` consume their own `--podman-arg` options and forwards each value to
`podman run`; all other arguments still go to the agent. Repeat the option once
per podman argument, for example to publish a dev server's port:

```sh
oc --podman-arg -p --podman-arg 4321:4321
```

The `--podman-arg=VALUE` form works too. Use `--` to stop parsing if an
agent argument itself starts with `--podman-arg`. A dev server started
inside the container has to listen on `0.0.0.0` (not only `127.0.0.1`) for the
published port to be reachable from the host.

### Override the container image

`oc` and `cl` pull `ghcr.io/renner/sandbox-3000:latest` on every launch. To use
a different image, set `SDBX_IMAGE`:

```sh
SDBX_IMAGE=my-registry/sandbox-3000:dev oc
```

To skip the pull entirely (for example when testing a local build), use
`--no-pull`:

```sh
./scripts/install.sh --no-pull   # skip pre-pull during install
podman build -t ghcr.io/renner/sandbox-3000:latest .
oc --no-pull             # use the local image without pulling
```

## SSH keys

The private key never enters the container. Instead, `oc` and `cl`:

1. Uses an agent socket at `$XDG_RUNTIME_DIR/agent-sandbox.sock`.
2. Checks whether an agent is listening there with `ssh-add -l`. Exit status `2`
   means nothing is listening.
3. If nothing is listening, removes the stale socket file and starts
   `ssh-agent -a "$sock"`.
4. If the agent holds no identities, loads `~/.ssh/agent_sandbox` with
   `ssh-add -c`, so **every use of the key is confirmed on the host**.
5. Bind-mounts the socket into the container at `/run/ssh-agent.sock` and sets
   `SSH_AUTH_SOCK`, so `git` and `ssh` inside the container talk to the host
   agent.

What it expects:

- the private key file `~/.ssh/agent_sandbox` exists on the host
- `XDG_RUNTIME_DIR` is set; if it is empty the socket path degrades to
  `/agent-sandbox.sock`, which `ssh-agent` cannot create
- the same key is registered on GitHub as an **authentication** key if you push
  over SSH, and as a **signing** key if you sign commits

### Verify the installation

After installing, verify the function is available:

```sh
type oc
# should print: oc is a function
```

### Commit signing inside the container

The container has no key files, so `user.signingkey` has to be the public key
itself rather than a path:

```sh
git config --global gpg.format ssh
git config --global user.signingkey "key::$(ssh-add -L | head -1)"
git config --global commit.gpgsign true
```

Run this inside the sandbox. `~/.gitconfig` there lives in the tool's home
volume, so it survives restarts.

## API keys

Store provider API keys (for example `PROVIDER_API_KEY`) as
[podman secrets](https://docs.podman.io/en/latest/markdown/podman-secret-create.1.html)
on the host. Every secret named `sdbx_env_<VAR>` is passed into the container by
`oc` and `cl` as the environment variable `<VAR>`:

```sh
./scripts/set-podman-secret.sh PROVIDER_API_KEY
```

The script prompts for the value without echoing it, creates or replaces the
secret `sdbx_env_PROVIDER_API_KEY`, and prints the matching row from
`podman secret ls`. It needs a podman with `secret create --replace` (4.x or
newer). For automation, pipe the value in instead:

```sh
printf '%s' "$PROVIDER_API_KEY" | ./scripts/set-podman-secret.sh PROVIDER_API_KEY
```

Without any such secret, they start as usual. The keys are not written to the
image, the home volumes, your shell startup files or `podman inspect`
output. To rotate one, run the script again with the same name:

```sh
./scripts/set-podman-secret.sh PROVIDER_API_KEY
```

To see what is configured, or to remove a key entirely:

```sh
podman secret ls
podman secret rm sdbx_env_PROVIDER_API_KEY
```

Reference the variables from opencode's config (`~/.config/opencode/opencode.json`
inside the container, which lives in the opencode home volume) as
`{env:PROVIDER_API_KEY}` rather than pasting the key into the file. Claude Code
reads `ANTHROPIC_API_KEY` directly from the environment.

Secrets from before the rename (`oc_env_<VAR>`) are still passed in, with a
deprecation warning, unless the same variable exists as `sdbx_env_<VAR>`.

The secrets protect the keys from image layers, the home volumes, and
shell history — but not from processes running inside the container. Use
dedicated keys with spend limits.

## What persists

- `/work` — the directory you launched `oc` from, bind-mounted read-write.
- `/home/agent` — the named volume `sdbx-opencode-home` or `sdbx-claude-home`;
  holds the agent's config and login, git config and shell history.
- Everything else lives in the container's writable layer and is discarded when
  it exits, because the container runs with `--rm`.

## Container hardening

The container is started with `--cap-drop=ALL` and
`--security-opt no-new-privileges`, and runs as the unprivileged `agent` user.
Private keys stay on the host; only the agent socket is shared. Note that the
project directory is mounted read-write.

## Repository layout

| File | Purpose |
| --- | --- |
| `Containerfile` | Builds the `sandbox-3000` image (opencode and Claude Code) |
| `scripts/sandbox-3000.sh` | Defines the `oc` and `cl` shell functions that launch it (support `--instance` for multiple instances) |
| `scripts/install.sh` | Installs, updates or removes the shell integration |
| `scripts/set-podman-secret.sh` | Creates or rotates an `sdbx_env_<VAR>` podman secret |
| `LICENSE` | MIT license |
| `.github/workflows/build.yml` | GitHub Actions workflow to build and push the image |

## Building locally

If you need a local build, run:

```sh
podman build -t ghcr.io/renner/sandbox-3000:latest .
```

The image is openSUSE Tumbleweed with `git`, `ripgrep`, `curl`, `tar`, `gzip`,
`openssh-clients`, `opencode` and a set of common agent tools installed: shell
utilities (`findutils`, `diffutils`, `patch`, `file`, `which`, `gawk`, `less`),
JSON/YAML processing (`jq`, `yq`), archive support (`unzip`, `zip`, `bzip2`,
`zstd`), navigation and inspection (`tree`, `fd`, `sqlite3`), process and
network debugging (`lsof`, `iproute2`, `psmisc`, `socat`), `rsync`, and the
agent workflow tools `gh`, `ast-grep`, `ShellCheck`, `shfmt`, `just` and
`git-delta`. Claude Code is installed from the official native installer. It runs as an unprivileged `agent` user (uid 1000) with `/work` as
the working directory.

`oc` and `cl` default to pulling `ghcr.io/renner/sandbox-3000:latest` from GHCR,
which the GitHub Actions workflow publishes on pushes to `main`. If the pull
fails, it falls back to whatever copy is already present locally. To use a
locally built image, either tag it as `ghcr.io/renner/sandbox-3000:latest`
or use `oc --no-pull` / `cl --no-pull`.

## Troubleshooting

- **`XDG_RUNTIME_DIR` not set**: the ssh-agent socket won't be created. Set it
  or run on a systemd system.
- **Nothing listening on agent socket**: `oc`/`cl` restart `ssh-agent`; if it
  still fails, verify `~/.ssh/agent_sandbox` exists.
- **Port unreachable**: a dev server inside the container must bind to
  `0.0.0.0` (not `127.0.0.1`) for `--podman-arg -p` to work.
- **Offline / no pull**: `oc` and `cl` fall back to a local image copy if the pull fails.
- **SELinux**: the `:Z` option relabels the project directory for the container.

## License

MIT license — see `LICENSE` for details.
