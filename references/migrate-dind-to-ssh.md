# Migrating an Existing DinD Container to Hardened Direct Container SSH

Use this recipe when onboarding a new DinD container on a shared server so that all daily agent/developer work connects directly to the container's `sshd` without ever logging into the physical host shell.

## Hardening Checklist

1. **Dedicated container-only SSH keypair** on the local machine (`ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519_<name>`). Never put the container key on the physical host.
2. **Bind internal IP only & avoid port conflicts**: check `containers.local.json` and run `ss -tln | grep ':<SSH_PORT> '` on the host before picking a port (one unique high port per container on the same host, e.g. `22101`, `22102`, ...). Publish `-p <INTERNAL_HOST_IP>:<SSH_PORT>:22` (never bare `-p <SSH_PORT>:22`, which binds `0.0.0.0`) and verify port reachability from the jump box first. If a port ever collides later, switch to the next free port and update the container launch script, `~/.ssh/config`, and `containers.local.json`.
3. **Read-only SSH mounts**: mount host `authorized_keys` and persistent `host_keys/` as `:ro` into `/run/<name>-ssh-src/`, then copy them to `/run/<name>-ssh/` with `chown root:root` and `chmod 600` at container startup. Do NOT mount the host management directory read-write into the container.
4. **Preserve all container env vars (including empty strings)**: export `PATH` and domain env vars (e.g. `CUDA_VISIBLE_DEVICES=""`) using `[[ "${!k+x}" == "x" ]]` (not `-n`, which drops empty values) into both `/etc/environment` and `/etc/profile.d/99-container-env.sh`.
5. **Container-safe PAM & root lock**: run `usermod -p '*' root` and `sed -i 's@session\s*required\s*pam_loginuid.so@session optional pam_loginuid.so@g' /etc/pam.d/sshd`.
6. **`sshd` watchdog**: run `dockerd` and `sshd -D -e` under `tini`, monitoring both PIDs so an unexpected `sshd` crash auto-restarts while `dockerd` exit triggers Docker `--restart unless-stopped`.
7. **Valid Dockerfile syntax**: write `sshd_config.d` via `printf` or `COPY` (never a raw multi-line heredoc after `RUN ... &&`).

## Minimal Dockerfile Layer (Append to Existing DinD Dockerfile)

```dockerfile
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends openssh-server; \
    rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    mkdir -p /run/sshd /root/.ssh /etc/ssh/sshd_config.d /run/container-ssh/host_keys; \
    chmod 700 /root/.ssh /run/container-ssh /run/container-ssh/host_keys; \
    usermod -p '*' root; \
    sed -i 's@session\s*required\s*pam_loginuid.so@session optional pam_loginuid.so@g' /etc/pam.d/sshd; \
    printf '%s\n' \
        'Port 22' \
        'ListenAddress 0.0.0.0' \
        'PermitRootLogin prohibit-password' \
        'PubkeyAuthentication yes' \
        'PasswordAuthentication no' \
        'KbdInteractiveAuthentication no' \
        'ChallengeResponseAuthentication no' \
        'UsePAM yes' \
        'PrintMotd no' \
        'HostKey /run/container-ssh/host_keys/ssh_host_ed25519_key' \
        'HostKey /run/container-ssh/host_keys/ssh_host_rsa_key' \
        'AuthorizedKeysFile /run/container-ssh/authorized_keys' \
        'ClientAliveInterval 30' \
        'ClientAliveCountMax 6' \
        > /etc/ssh/sshd_config.d/99-container.conf
```

## Two-Container Alternative (Optional)

If you later split into a pure DinD engine + a non-privileged dev container sharing a private `docker.sock`:
- Ensure both containers mount the project workspace and output directories at **identical absolute paths** (so inner `docker run -v <path>:<path>` calls resolve properly).
- Remember that access to the DinD `docker.sock` still grants full control of that DinD engine; the primary benefit is zero-downtime dev container restarts while inner jobs keep running.
