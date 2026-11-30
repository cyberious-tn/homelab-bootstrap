# homelab-bootstrap

Minimal bootstrap for a freshly installed **Ubuntu Server 24.04 / 26.04 LTS** machine,
so it can be administered remotely through **SSH + Tailscale**, then configured by
**Ansible** (kept in a separate repository).

One script, no dependencies beyond a stock Ubuntu Server install.

## What `bootstrap.sh` does

1. Checks Ubuntu (24.04 / 26.04) and sudo privileges.
2. Updates APT metadata and installs only: `openssh-server`, `python3`, `python3-apt`, `git`, `curl`, `ca-certificates`.
3. Enables and starts the OpenSSH server.
4. Installs Tailscale with the [official installer](https://tailscale.com/install.sh), after checking that Tailscale publishes a repository for your Ubuntu release. Enables `tailscaled` at boot.
5. If the machine is not authenticated, runs `tailscale up` and prints the login URL.
6. Disables suspend and hibernation (`/etc/systemd/sleep.conf.d/`) and makes logind ignore lid closure (`/etc/systemd/logind.conf.d/`).
7. Prints hostname, user, local IP, Tailscale IP and the SSH command, then checks that SSH, Python and Tailscale work.

It is idempotent: re-running it changes nothing that is already in place.

### What it deliberately does not do

- No firewall change, no change to SSH authentication (`sshd_config`, keys, passwords).
- No reboot, no disk or partition change.
- No Docker, Node.js, GPU drivers, databases, AI tools, or Ansible.
- No change to critical-battery or thermal protection (kernel throttling, firmware shutdown, UPower, thermald stay as they are). If UPower is installed with a `Hibernate`/`HybridSleep` critical action, the script warns that it cannot work with hibernation disabled; it does not edit it.
- No credentials: authentication is interactive.

## Usage

Run on the target machine, as a regular user with sudo. Pin a **release tag or commit SHA**
(`REF`) rather than a branch, and read the script before running it.

```bash
REF=<tag-or-commit-sha>   # e.g. v0.1.0 or a full 40-character SHA

curl -fsSL -o bootstrap.sh \
  "https://raw.githubusercontent.com/cyberious-tn/homelab-bootstrap/${REF}/bootstrap.sh"

sha256sum bootstrap.sh    # compare with the checksum you recorded for this ref
less bootstrap.sh         # inspect it
bash bootstrap.sh
```

Or with git:

```bash
git clone https://github.com/cyberious-tn/homelab-bootstrap.git
cd homelab-bootstrap
git checkout <tag-or-commit-sha>
less bootstrap.sh
bash bootstrap.sh
```

When Tailscale asks for authentication, open the printed `https://login.tailscale.com/...`
URL in any browser and sign in. The script then continues on its own.

To run on another Ubuntu release at your own risk: `ALLOW_UNSUPPORTED=1 bash bootstrap.sh`.

### After the script

- In the [Tailscale admin console](https://login.tailscale.com/admin/machines), **disable key expiry** for these machines, otherwise they will drop off the tailnet when the key expires, which is a problem while you are away.
- Confirm in the BIOS/UEFI that the machines power back on after a power loss ("Restore on AC power loss").

## Connect over SSH through Tailscale

From another machine that is logged in to the **same tailnet** (Tailscale installed and connected):

```bash
# 1. Authorize your public key once (needs password access the first time)
ssh-copy-id <user>@<tailscale-ip>

# 2. Connect
ssh <user>@<tailscale-ip>
# or, with MagicDNS enabled on the tailnet:
ssh <user>@<hostname>
```

The script prints the exact command at the end. You can also list the machines of your
tailnet with `tailscale status`, and get a machine's address with `tailscale ip -4 <hostname>`.

Once Tailscale is up you can reach the machine from anywhere, no port forwarding on the home router needed.

## Development

Static checks (also available as a manual GitHub Actions workflow, `gh workflow run lint.yml --ref <ref>`):

```bash
bash -n bootstrap.sh
shellcheck bootstrap.sh
```

The workflow never runs automatically on push or pull request.
