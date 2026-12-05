#!/usr/bin/env bash
# Experiment for katl-dev/katl#1494: build the installer image with mkosi on a
# hosted runner, with no container runtime. Run inside the tool shell.
set -euo pipefail

phase="$1"
lab="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
katl="$GITHUB_WORKSPACE/katl"
scratch="$RUNNER_TEMP/host-mkosi"
summary() { printf '%s\n' "$*" | tee -a "$GITHUB_STEP_SUMMARY"; }

profile() {
    local name="$1" path="$2"
    sudo apparmor_parser -r <<PROFILE
abi <abi/4.0>,
profile $name $path flags=(unconfined) {
  userns,
}
PROFILE
    summary "- granted \`userns\` to \`$path\`"
}

case "$phase" in
    facts)
        summary "## Runner facts"
        summary "- apparmor_restrict_unprivileged_userns: $(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || echo absent)"
        summary "- subuid: $(grep "^$(id -un):" /etc/subuid || echo none)"
        summary "- subgid: $(grep "^$(id -un):" /etc/subgid || echo none)"
        summary "- system newuidmap: $(ls -l "$(PATH=/usr/bin:/bin command -v newuidmap)" 2>/dev/null || echo none)"
        summary "- distro userns profiles: $(ls /etc/apparmor.d 2>/dev/null | grep -i 'unshare\|bwrap\|userns' | tr '\n' ' ' || true)"
        summary "- unshare: $(realpath "$(command -v unshare)")"
        summary "- mkosi: $(mkosi --version) at $(realpath "$(command -v mkosi)")"
        summary "- free disk: $(df -h --output=avail / | tail -1)"
        ;;
    ids)
        if ! PATH=/usr/bin:/bin command -v newuidmap >/dev/null; then
            sudo apt-get install -y --no-install-recommends uidmap
            summary "- installed the uidmap package"
        fi
        if ! grep -q "^$(id -un):" /etc/subuid; then
            sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$(id -un)"
            summary "- added a subordinate ID range for $(id -un)"
        fi
        ;;
    tools-tree)
        image="$(sed -n 's/^image=//p' "$katl/mkosi-builder.lock")"
        mkdir -p "$scratch"
        time skopeo copy --quiet "docker://$image" "oci:$scratch/oci:builder"
        time umoci raw unpack --rootless --image "$scratch/oci:builder" "$scratch/tools"
        resolv=/run/systemd/resolve/resolv.conf
        [[ -r "$resolv" ]] || resolv=/etc/resolv.conf
        rm -f "$scratch/tools/etc/resolv.conf"
        cp -L "$resolv" "$scratch/tools/etc/resolv.conf"
        summary "- tools tree: $image, $(du -sh "$scratch/tools" | cut -f1)"
        ;;
    grant)
        mode="$2"
        summary "## Grant: $mode"
        case "$mode" in
            none) ;;
            sysctl)
                sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
                summary "- set kernel.apparmor_restrict_unprivileged_userns=0"
                ;;
            unshare | unshare-python)
                profile katl-lab-unshare "$(realpath "$(command -v unshare)")"
                if [[ "$mode" == unshare-python ]]; then
                    mkosi_bin="$(realpath "$(command -v mkosi)")"
                    python="$(grep -ahom1 '/nix/store/[^ "'"'"']*/bin/python3[0-9.]*' "$mkosi_bin" "$(dirname "$mkosi_bin")"/.mkosi-wrapped 2>/dev/null | head -1 || true)"
                    if [[ -n "$python" ]]; then
                        profile katl-lab-python "$(realpath "$python")"
                    else
                        summary "- could not find the mkosi interpreter in $mkosi_bin"
                    fi
                fi
                ;;
        esac
        ;;
    probe)
        mkdir -p "$scratch/probe"
        if out="$(unshare --map-auto --map-root-user --mount sh -c "
            cat /proc/self/uid_map &&
            mount -t tmpfs none '$scratch/probe' &&
            touch '$scratch/probe/x' && chown 42:43 '$scratch/probe/x' &&
            stat -c 'owner in namespace %u:%g' '$scratch/probe/x'" 2>&1)"; then
            summary "- probe: full-range namespace works"
        else
            summary "- probe: FAILED"
        fi
        printf '%s\n' "$out"
        ;;
    build)
        cd "$katl"
        patch scripts/mkosi < "$lab/installer.diff"
        export KATL_CONTAINER_RUNTIME=direct KATL_VERSION=0.0.0-dev
        export KATL_TOOLS_TREE="$scratch/tools"
        export KATL_MKOSI_CACHE_DIR="$scratch/out/image-cache"
        export KATL_MKOSI_PACKAGE_CACHE_DIR="$scratch/out/package-cache"
        export KATL_MKOSI_WORKSPACE_DIR="$scratch/ws"
        start=$SECONDS
        if unshare --map-auto --map-root-user -- scripts/mkosi build-installer; then
            summary "- build: succeeded in $((SECONDS - start)) s"
        else
            summary "- build: FAILED after $((SECONDS - start)) s"
            exit 1
        fi
        ;;
    ownership)
        # Entries the build wrote that the runner user does not own show that
        # non-root image IDs were representable, so the full range was in effect.
        foreign="$(find "$scratch/out" "$katl/_build" -xdev \( ! -uid "$(id -u)" -o ! -gid "$(id -g)" \) -printf '%u:%g %M %P\n' 2>/dev/null || true)"
        count="$(printf '%s' "$foreign" | grep -c . || true)"
        summary "- entries not owned by the runner user: $count"
        printf '%s\n' "$foreign" | head -20
        ls -la "$katl/_build/mkosi" | head -30
        [[ "$count" -gt 0 ]]
        ;;
    denials)
        summary "## AppArmor denials"
        denials="$(sudo dmesg | grep -i 'apparmor="DENIED"' | sed 's/^\[[^]]*\] //' | sort | uniq -c | sort -rn | head -20 || true)"
        summary '```'
        summary "${denials:-none}"
        summary '```'
        ;;
esac
