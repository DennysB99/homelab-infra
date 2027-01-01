# Homelab Infrastructure as Code (IaC)

[![Terraform](https://img.shields.io/badge/Terraform-%235835CC.svg?style=flat&logo=terraform&logoColor=white)](#)
[![Ansible](https://img.shields.io/badge/Ansible-%23EE0000.svg?style=flat&logo=ansible&logoColor=white)](#)
[![Kubernetes](https://img.shields.io/badge/Kubernetes-%23326CE5.svg?style=flat&logo=kubernetes&logoColor=white)](#)
[![Docker](https://img.shields.io/badge/Docker-%232496ED.svg?style=flat&logo=docker&logoColor=white)](#)
[![Proxmox](https://img.shields.io/badge/Proxmox-%23E57000.svg?style=flat&logo=proxmox&logoColor=white)](#)
[![SOPS](https://img.shields.io/badge/SOPS-Security-brightgreen.svg?style=flat)](#)
[![pre-commit](https://img.shields.io/badge/pre--commit-enabled-brightgreen?logo=pre-commit)](https://github.com/pre-commit/pre-commit)

A fully declarative, git-driven homelab infrastructure repository. This project provisions, configures, and deploys a multi-node virtualized environment on a Proxmox VE hypervisor, integrating automated service configurations, secure network tunnels, Single Sign-On (SSO), and media automation.

---

## 🏗️ Architecture Overview

The infrastructure is built in modular layers, separating virtualized hardware provisioning from software configuration:

```mermaid
graph TD
    PVE[Proxmox VE Hypervisor] --> VM_K3s[K3s Cluster]
    PVE --> VM_Docker[Docker Standalone Host]
    PVE --> VM_AMP[AMP Game Server Host]

    subgraph K3s Cluster
        Master[k3s-master-01]
        Worker1[k3s-worker-01]
        Worker2[k3s-worker-02]
    end

    subgraph Standalone Docker
        Media[Media Stack Compose]
        Kopia[Kopia Backup]
    end

    subgraph Edge
        Pi[Family Frame wall kiosk — Pi 5]
    end
```

### 1. Provisioning & Hypervisor Layer (Terraform)
* Proxmox Virtual Machines are deployed declaratively using the modern `bpg/proxmox` provider.
* Custom golden templates are built with **Packer** (Debian 12 base image + Cloud-Init) for fast, repeatable VM deployment.

### 2. Configuration Management (Ansible)
* **Control Plane Bootstrap**: Installs and clusters K3s across master and worker nodes.
* **Network & Tunnel Integration**: Automatically installs Tailscale on every server node and authenticates via OAuth keys.
* **Kiosk Hosts**: Bare-metal wall kiosks live in the `[kiosk]` inventory group, outside k3s, with no Tailscale or NFS. The Family Frame app itself lives in its own repo.
* **Storage Mounting**: Connects NFS volumes from the NAS directly to the target hosts for persistent data storage.

### 3. Compute Layers
* **Kubernetes (K3s)**: A lightweight, highly resilient cluster hosting core microservices (Authentik, Cloudflare Tunnel).
* **Docker Core**: A standalone compute VM running high-density docker-compose stacks for media automation and backups.
* **AMP Game Host**: A dedicated, containerized game server orchestration panel (Minecraft, etc.) mounted directly to NFS game storage.

---

## 🔒 Security & GitOps Secret Management

This repository is public-portfolio friendly. All sensitive secrets, tokens, and credentials are completely hidden using professional, zero-trust secrets management:

### 1. Git-Safe Secrets (SOPS + Age)
* All sensitive variables are stored in `secrets.yaml`, encrypted locally using Mozilla's **SOPS** with **Age** keys.
* The encrypted file is committed directly to GitHub safely. Key names and structure remain visible, while actual values are encrypted.

### 2. Zero-Disk Private Key Management (Proton Pass Integration)
* To prevent private keys from living on the local disk, the `age` decryption key is stored inside a secure vault in **Proton Pass**.
* The local terminal uses the **Proton Pass CLI (`pass-cli`)** authenticated via a personal access token (`Terraform Automation`) to load the private key directly into the terminal session's RAM:
  ```bash
  export SOPS_AGE_KEY=$(pass-cli item view --item-title "sops-private-key" --vault-name "Hosted" --field password)
  ```
* No decryption keys ever touch the local filesystem.

### 3. Pre-Commit Hooks (Security Enforcement)
Every commit is checked with **pre-commit** before it can be pushed. Run `pre-commit install` once per clone, and `pre-commit run --all-files` to check everything by hand.
* **Secrets:** **gitleaks** and **detect-secrets** look for anything shaped like a credential. `scripts/check_secrets.py` makes sure every value in `secrets.yaml` is encrypted, and that none of the real passwords, tokens or keys appear in another file. Comparing them needs `SOPS_AGE_KEY`.
* **Files:** state, inventory and generated files that hold secrets can't be committed.
* **Mistakes:** OpenTofu formatting and validity, **ansible-lint**, **shellcheck**, YAML and JSON.

---

## 🌐 Network Routing & Reverse Proxy

* **Layer 7 Ingress**: **Traefik Ingress Controller** handles traffic routing into the cluster.
* **Cloudflare Tunnel (`cloudflared`)**: Runs inside the cluster namespace, exposing services securely (like Authentik) to the internet without opening ports on the local home router.

---

## 🎬 Media Automation Stack

Deployed via `docker-compose` on `docker-core-01`, featuring:
* **Gluetun VPN Integration**: Routes download clients (qBittorrent) strictly through ProtonVPN via Wireguard.
* **Dynamic Port Forwarding**: A port-weaver manager automatically grabs the forwarded VPN port and updates the download client configuration.
* **The "Arr" Automation Stack**: Sonarr, Radarr, Prowlarr, FlareSolverr, Recyclarr, and Bazarr.
* **Media Server & Requests**: Plex Media Server, Tautulli (analytics), Seerr (requests), and Seanime (anime tracking).

---

## 🔒 Security Updates

* **Automatic**: every server installs Debian's security updates nightly (6-7 AM UTC) and clears out old kernels, keeping the running one and the one before it.
* **Manual**: Docker, Tailscale and other updates (`sudo apt update && sudo apt full-upgrade`), and every restart. `/var/run/reboot-required` exists when a server is waiting for one.
* **k3s**: set the version in `ansible/k3s-update.yml` and `ansible/site.yml`, then apply. It updates one node at a time. Traefik comes with k3s, so read its migration notes too.
* **AMP**: a Docker update restarts AMP's panel. Wait until the panel opens (`http://<amp-core-01>:8080`) before rebooting `amp-core-01`: if it's still starting, it misses the stop request and the reboot waits 11 minutes. Keep that long limit, it gives a running game server time to save.

---

## 📈 Monitoring

* **Main copy (Gatus on k3s)**: checks the servers, NAS, Proxmox, main apps and public sites every minute. Dashboard on the home network: `http://<any k3s node>:30287`.
* **Second copy (Gatus on the NAS, a TrueNAS app)**: separate hardware, watches the main copy and Home Assistant. Its settings are in `nas/gatus-watch.yaml`: run `nas/copy-gatus-settings.sh`, then paste into the TrueNAS shell.
* **Health reports**: every server answers on port 9110 (k3s nodes only) whether its security updates ran, its disk is under 85% and no new kernel has waited over 7 days for a restart. The Docker host also reports the age of the Authentik and Kopia backups. The main copy asks every 30 minutes. Set up by `ansible/health-report.yml`. Home Assistant checks its own backup.
* **Alerts**: go to the ntfy app through ntfy on the NAS, so they still work when Proxmox is down. Checks of the NAS itself alert through Home Assistant instead. ntfy's `server.yml` is in `nas/ntfy`.

---

## 💾 Backup Strategy

* **Application Backups (Kopia)**: Deployed on the Docker host, creating deduplicated, encrypted backups of the `/var/lib/docker-data` volumes directly to local NFS backup storage.
* **Rebuilding the Docker host**: a new VM restores the newest Kopia backup by itself before any app starts, and the apply stops if that fails. Before a planned rebuild, take a fresh backup first: `sudo docker exec kopia kopia snapshot create /app/data`.
