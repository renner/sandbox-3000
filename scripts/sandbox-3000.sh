# Sandbox 3000: shell functions that run coding agents in a throwaway
# container. Source this file; it defines:
#   oc  - opencode
#   cl  - Claude Code

# Default image to pull; override with SDBX_IMAGE, or skip the pull with
# --no-pull.
: "${SDBX_IMAGE:=ghcr.io/renner/sandbox-3000:latest}"

# Paths (relative to the home directory) copied by --copy-config-from, one
# list per tool. Directories are copied recursively. Edit to taste; session
# data and credentials are deliberately left out.
if [ "${#SDBX_COPY_PATHS_OPENCODE[@]}" -eq 0 ]; then
  SDBX_COPY_PATHS_OPENCODE=(
    .config/opencode
    .config/git
    .gitconfig
    .local/state/opencode/model.json
    .bashrc
    .profile
    .bash_history
  )
fi
if [ "${#SDBX_COPY_PATHS_CLAUDE[@]}" -eq 0 ]; then
  SDBX_COPY_PATHS_CLAUDE=(
    .claude/settings.json
    .claude/CLAUDE.md
    .claude/agents
    .claude/skills
    .claude/commands
    .claude.json
    .config/git
    .gitconfig
    .bashrc
    .profile
    .bash_history
  )
fi

oc() { _sdbx_run opencode opencode "$@"; }
cl() { _sdbx_run claude claude "$@"; }

# _sdbx_run TOOL COMMAND [ARGS...]
# TOOL names the resources (volume, container); COMMAND runs in the container.
_sdbx_run() {
  local tool=$1 cmd=$2
  shift 2

  local rc
  local -a podman_args=()
  local instance=""
  local instance_set=0
  local copy_from=""
  local copy_from_set=0
  local force=0
  local do_pull=1
  local image="$SDBX_IMAGE"

  # Parse our own options; everything else goes to the tool.
  #   --podman-arg X          pass X to `podman run` (repeat per argument)
  #   --no-pull               use $image as-is (for local builds)
  #   --instance NAME         isolated instance (own volume and container)
  #   --copy-config-from [N]  copy allowlisted config from an instance
  #   --force                 allow copying into an existing volume
  #   --                      stop parsing
  while [ $# -gt 0 ]; do
    case "$1" in
      --podman-arg)
        if [ $# -lt 2 ]; then
          echo "$cmd: --podman-arg needs a value" >&2
          return 2
        fi
        podman_args+=("$2")
        shift 2
        ;;
      --podman-arg=*)
        podman_args+=("${1#*=}")
        shift
        ;;
      --no-pull)
        do_pull=0
        shift
        ;;
      --instance)
        if [ $# -lt 2 ]; then
          echo "$cmd: --instance needs a value" >&2
          return 2
        fi
        instance="$2"
        instance_set=1
        shift 2
        ;;
      --instance=*)
        instance="${1#*=}"
        instance_set=1
        shift
        ;;
      --copy-config-from)
        copy_from_set=1
        if [ $# -ge 2 ] && [[ "$2" != -* ]]; then
          copy_from="$2"
          shift 2
        else
          copy_from=""
          shift
        fi
        ;;
      --copy-config-from=*)
        copy_from="${1#*=}"
        copy_from_set=1
        shift
        ;;
      --force)
        force=1
        shift
        ;;
      --)
        shift
        break
        ;;
      *)
        break
        ;;
    esac
  done

  local -a copy_paths
  case "$tool" in
    opencode) copy_paths=("${SDBX_COPY_PATHS_OPENCODE[@]}") ;;
    claude)   copy_paths=("${SDBX_COPY_PATHS_CLAUDE[@]}") ;;
    *) echo "$cmd: unknown tool '$tool'" >&2; return 2 ;;
  esac

  # Resource names. The ssh-agent socket is shared by all tools.
  local suffix=""
  if [ "$instance_set" -eq 1 ]; then
    suffix="-${instance}"
  fi
  local sock="$XDG_RUNTIME_DIR/agent-sandbox${suffix}.sock"
  local container_name="sdbx-${tool}${suffix}"
  local volume source_volume
  volume=$(_sdbx_volume "$tool" "$instance_set" "$instance")

  if [ "$force" -eq 1 ] && [ "$copy_from_set" -eq 0 ]; then
    echo "$cmd: --force only makes sense together with --copy-config-from" >&2
    return 2
  fi

  # Validate the copy request up front, before touching ssh-agent or the network
  local source_desc target_desc
  if [ "$copy_from_set" -eq 1 ]; then
    if [ -n "$copy_from" ]; then
      source_volume=$(_sdbx_volume "$tool" 1 "$copy_from")
      source_desc="instance '$copy_from'"
    else
      source_volume=$(_sdbx_volume "$tool" 0 "")
      source_desc="default"
    fi
    if [ "$instance_set" -eq 1 ]; then
      target_desc="instance '${instance}'"
    else
      target_desc="default"
    fi

    if ! podman volume inspect "$source_volume" >/dev/null 2>&1; then
      echo "$cmd: source $source_desc (volume $source_volume) does not exist" >&2
      return 1
    fi
    if [ "$source_volume" = "$volume" ]; then
      echo "$cmd: source and target are the same volume ($volume)" >&2
      return 1
    fi
    if [ "$force" -eq 0 ] && podman volume inspect "$volume" >/dev/null 2>&1; then
      echo "$cmd: volume $volume already exists; use --force to overwrite config files" >&2
      return 1
    fi
  fi

  # Start ssh-agent if nothing is listening on the socket
  SSH_AUTH_SOCK="$sock" ssh-add -l >/dev/null 2>&1
  rc=$?
  if [ "$rc" -eq 2 ]; then
    rm -f "$sock"
    ssh-agent -a "$sock" >/dev/null
  fi

  # Make sure the signing key is loaded
  SSH_AUTH_SOCK="$sock" ssh-add -l >/dev/null 2>&1 || \
    SSH_AUTH_SOCK="$sock" ssh-add -c ~/.ssh/agent_sandbox

  # Pull the image unless --no-pull was specified. If the pull fails (e.g.
  # offline), fall back to whatever copy is already present locally.
  if [ "$do_pull" -eq 1 ]; then
    podman pull -q "$image" >/dev/null || \
      echo "$cmd: could not pull $image, using the local copy if present" >&2
  fi

  # Pass every podman secret named sdbx_env_<VAR> into the container as $VAR.
  # The old oc_env_<VAR> prefix still works, with a warning, unless the same
  # variable is also defined with the new prefix.
  local -a extra=()
  local name var secrets legacy_seen=0
  secrets=$(podman secret ls --format '{{.Name}}' 2>/dev/null)
  while IFS= read -r name; do
    case $name in
      sdbx_env_?*) extra+=(--secret "$name,type=env,target=${name#sdbx_env_}") ;;
    esac
  done <<<"$secrets"
  while IFS= read -r name; do
    case $name in
      oc_env_?*)
        var=${name#oc_env_}
        if grep -qx "sdbx_env_$var" <<<"$secrets"; then
          continue
        fi
        extra+=(--secret "$name,type=env,target=$var")
        legacy_seen=1
        ;;
    esac
  done <<<"$secrets"
  if [ "$legacy_seen" -eq 1 ]; then
    echo "$cmd: secrets named oc_env_<VAR> are deprecated; recreate them as sdbx_env_<VAR>" >&2
  fi

  # Copy config from a template instance if requested. Source is mounted
  # read-only; only the allowlisted paths (files or directories) are copied.
  if [ "$copy_from_set" -eq 1 ]; then
    echo "$cmd: copying config from $source_desc to $target_desc" >&2
    podman run --rm --userns=keep-id:uid=1000,gid=1000 \
      -v "$source_volume":/src:ro -v "$volume":/dst "$image" \
      sh -c '
        n=0
        for p in "$@"; do
          if [ -e "/src/$p" ]; then
            (cd /src && cp -a --parents "$p" /dst/) || exit 1
            echo "  copied: $p" >&2
            n=$((n + 1))
          else
            echo "  skipped (not found): $p" >&2
          fi
        done
        [ "$n" -gt 0 ] || { echo "nothing to copy" >&2; exit 1; }
      ' sh "${copy_paths[@]}" || {
        echo "$cmd: copying config failed" >&2
        return 1
      }
  fi

  podman run --rm -it \
    ${podman_args[@]+"${podman_args[@]}"} \
    ${extra[@]+"${extra[@]}"} \
    --name "$container_name" \
    --userns=keep-id:uid=1000,gid=1000 \
    -v "$PWD":/work:Z \
    -v "$volume":/home/agent \
    -v "$sock":/run/ssh-agent.sock \
    -e SSH_AUTH_SOCK=/run/ssh-agent.sock \
    --security-opt label=disable \
    --cap-drop=ALL --security-opt no-new-privileges \
    "$image" "$cmd" "$@"
}

# _sdbx_volume TOOL INSTANCE_SET INSTANCE
# Prints the home volume name. For opencode, falls back to the pre-rename
# volume (opencode-home[-NAME]) when only that one exists.
_sdbx_volume() {
  local tool=$1 set=$2 instance=$3 suffix=""
  [ "$set" -eq 1 ] && suffix="-${instance}"
  local new="sdbx-${tool}-home${suffix}"
  if [ "$tool" = opencode ] \
     && ! podman volume inspect "$new" >/dev/null 2>&1 \
     && podman volume inspect "opencode-home${suffix}" >/dev/null 2>&1; then
    printf '%s\n' "opencode-home${suffix}"
  else
    printf '%s\n' "$new"
  fi
}
