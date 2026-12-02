# Default image to pull; overridden by OC_IMAGE env var, or --no-pull flag.
: "${OC_IMAGE:=ghcr.io/renner/opencode-sandbox:latest}"

# Paths (relative to the home directory) copied by --copy-config-from.
# Directories are copied recursively. Edit this list to taste; session data
# (opencode.db, snapshots, logs, caches) is deliberately left out.
if [ "${#OC_COPY_PATHS[@]}" -eq 0 ]; then
  OC_COPY_PATHS=(
    .config/opencode
    .config/git
    .gitconfig
    .local/state/opencode/model.json
    .bashrc
    .profile
    .bash_history
  )
fi

oc() {
  local rc
  local -a podman_args=()
  local instance=""
  local instance_set=0
  local copy_from=""
  local copy_from_set=0
  local force=0

  # Parse oc's own options.
  local do_pull=1
  local image="$OC_IMAGE"
  # Repeat --podman-arg once per podman argument, e.g.:
  #   oc --podman-arg -p --podman-arg 4321:4321
  # Use -- to stop parsing and pass the remaining arguments to opencode.
  # --no-pull: skip the podman pull, use $image as-is (for local builds).
  # --instance NAME: use named instance for isolation
  # --copy-config-from [NAME]: copy config files from an instance; omit NAME for legacy default
  # --force: allow copying config to an existing volume (overwrites files)
  while [ $# -gt 0 ]; do
    case "$1" in
      --podman-arg)
        if [ $# -lt 2 ]; then
          echo "oc: --podman-arg needs a value" >&2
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
          echo "oc: --instance needs a value" >&2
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

  local sock volume container_name source_volume target_existed=0
  if [ "$instance_set" -eq 1 ]; then
    sock="$XDG_RUNTIME_DIR/agent-sandbox-${instance}.sock"
    volume="opencode-home-${instance}"
    container_name="opencode-sandbox-${instance}"
  else
    sock="$XDG_RUNTIME_DIR/agent-sandbox.sock"
    volume="opencode-home"
    container_name="opencode-sandbox"
  fi

  if [ "$force" -eq 1 ] && [ "$copy_from_set" -eq 0 ]; then
    echo "oc: --force only makes sense together with --copy-config-from" >&2
    return 2
  fi

  # Validate the copy request up front, before touching ssh-agent or the network
  local source_desc target_desc
  if [ "$copy_from_set" -eq 1 ]; then
    if [ -n "$copy_from" ]; then
      source_volume="opencode-home-${copy_from}"
      source_desc="instance '$copy_from'"
    else
      source_volume="opencode-home"
      source_desc="legacy default"
    fi
    if [ "$instance_set" -eq 1 ]; then
      target_desc="instance '${instance}'"
    else
      target_desc="legacy default"
    fi

    if ! podman volume inspect "$source_volume" >/dev/null 2>&1; then
      echo "oc: source $source_desc (volume $source_volume) does not exist" >&2
      return 1
    fi
    if [ "$source_volume" = "$volume" ]; then
      echo "oc: source and target are the same volume ($volume)" >&2
      return 1
    fi
    # Remember whether the target already existed: podman auto-creates a named
    # volume on first mount, so a failed copy into a fresh instance has to
    # remove that volume again to keep retries clean.
    if podman volume inspect "$volume" >/dev/null 2>&1; then
      target_existed=1
      if [ "$force" -eq 0 ]; then
        echo "oc: volume $volume already exists; use --force to overwrite config files" >&2
        return 1
      fi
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
      echo "oc: could not pull $image, using the local copy if present" >&2
  fi

  # Pass every podman secret named oc_env_<VAR> into the container as $VAR
  # (see README); without any, start as usual.
  local -a extra=()
  local name
  while IFS= read -r name; do
    case $name in
      oc_env_?*) extra+=(--secret "$name,type=env,target=${name#oc_env_}") ;;
    esac
  done < <(podman secret ls --format '{{.Name}}' 2>/dev/null)

  # Copy config from a template instance if requested. Source is mounted
  # read-only; only the allowlisted paths (files or directories) are copied.
  if [ "$copy_from_set" -eq 1 ]; then
    echo "oc: copying config from $source_desc to $target_desc" >&2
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
        [ "$n" -gt 0 ] || { echo "oc: nothing to copy" >&2; exit 1; }
      ' sh "${OC_COPY_PATHS[@]}" || {
        echo "oc: copying config failed" >&2
        # Only clean up a volume this run created; never remove one that
        # already existed, since --force may have partially overwritten it.
        if [ "$target_existed" -eq 0 ] && podman volume inspect "$volume" >/dev/null 2>&1; then
          if podman volume rm --force "$volume" >/dev/null 2>&1; then
            echo "oc: removed newly created volume $volume after failed copy" >&2
          else
            echo "oc: could not remove newly created volume $volume; remove it with: podman volume rm $volume" >&2
          fi
        fi
        return 1
      }
  fi

  podman run --rm -it \
    "${podman_args[@]}" \
    ${extra[@]+"${extra[@]}"} \
    --name "$container_name" \
    --userns=keep-id:uid=1000,gid=1000 \
    -v "$PWD":/work:Z \
    -v "$volume":/home/agent \
    -v "$sock":/run/ssh-agent.sock \
    -e SSH_AUTH_SOCK=/run/ssh-agent.sock \
    --security-opt label=disable \
    --cap-drop=ALL --security-opt no-new-privileges \
    "$image" opencode "$@"
}
