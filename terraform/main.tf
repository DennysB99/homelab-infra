# ==============================================================================
# GLOBALS & LOCALS
# ==============================================================================
# Safely extracts IPs and strips the "sensitive" flag so the terminal isn't muted.
locals {
  master_ip = nonsensitive([for name, ip in local.secrets.virtual_machines.k3s_cluster : ip if can(regex("master", name))][0])

  # Moving AMP to DMZ VLAN
  amp_ip = "10.0.4.40"

  # Every VM's address and ID, for saving SSH host keys (Section 4, stage 1).
  vm_hosts = merge(
    { for name, vm in proxmox_virtual_environment_vm.k3s_nodes : name => {
      id = vm.id, ip = nonsensitive(local.secrets.virtual_machines.k3s_cluster[name])
    } },
    { for name, vm in proxmox_virtual_environment_vm.docker_nodes : name => {
      id = vm.id, ip = nonsensitive(local.secrets.virtual_machines.docker_hosts[name])
    } },
    { amp-core-01 = { id = proxmox_virtual_environment_vm.amp_node.id, ip = local.amp_ip } }
  )
}

# ==============================================================================
# SECTION 1: K3S KUBERNETES CLUSTER (THE COMPUTE LAYER)
# ==============================================================================
resource "proxmox_virtual_environment_vm" "k3s_nodes" {
  for_each = nonsensitive(local.secrets.virtual_machines.k3s_cluster)

  name      = each.key
  node_name = "pve"

  clone {
    vm_id = 8000
    full  = true
  }

  cpu {
    type  = "host"
    cores = 8
  }
  memory {
    dedicated = 3072
  }

  vga {
    type = "std"
  }

  disk {
    datastore_id = "local-lvm"
    interface    = "scsi0"
    size         = 32 # the template's 10 GB is too small for k3s, its images and updates
  }

  # This size is for new servers. Grow an existing one in Proxmox: with this provider
  # version, adding a disk here would delete and rebuild the running server.
  lifecycle {
    ignore_changes = [disk]
  }

  network_device {
    bridge  = "vmbr0"
    vlan_id = 50
  }

  stop_on_destroy = true

  initialization {
    ip_config {
      ipv4 {
        address = "${each.value}/24"
        gateway = local.secrets.virtual_machines.gw_ip
      }
    }

    user_account {
      username = local.secrets.ansible.user
      password = local.secrets.ansible.password
      keys     = [local.secrets.ansible.public_key]
    }
  }
}

# ==============================================================================
# SECTION 2: DOCKER HOSTS (THE STANDALONE APP LAYER)
# ==============================================================================
resource "proxmox_virtual_environment_vm" "docker_nodes" {
  for_each = nonsensitive(local.secrets.virtual_machines.docker_hosts)

  name      = each.key
  node_name = "pve"

  clone {
    vm_id = 8000
    full  = true
  }

  cpu {
    type  = "host"
    cores = 4
  }
  memory {
    dedicated = 4096
  }

  vga {
    type = "std"
  }

  network_device {
    bridge  = "vmbr0"
    vlan_id = 50
  }

  stop_on_destroy = true

  # App data lives on this VM's own disk: refuse any plan that would delete or replace it.
  lifecycle {
    prevent_destroy = true
  }

  disk {
    datastore_id = "local-lvm"
    interface    = "scsi0"
    size         = 100
  }

  initialization {
    ip_config {
      ipv4 {
        address = "${each.value}/24"
        gateway = local.secrets.virtual_machines.gw_ip
      }
    }
    user_account {
      username = local.secrets.ansible.user
      password = local.secrets.ansible.password
      keys     = [local.secrets.ansible.public_key]
    }
  }
}

# ==============================================================================
# SECTION 2.5: AMP MANAGEMENT PANEL (GAME SERVER LAYER)
# ==============================================================================
resource "proxmox_virtual_environment_vm" "amp_node" {
  name      = "amp-core-01"
  node_name = "pve"

  clone {
    vm_id = 8000
    full  = true
  }

  cpu {
    type  = "host"
    cores = 4
  }
  memory {
    dedicated = 11264
  }

  vga {
    type = "std"
  }

  network_device {
    bridge  = "vmbr0"
    vlan_id = 4
  }

  stop_on_destroy = true

  # .ampdata is on the NAS, but the AMP install is on this disk: refuse any plan that would delete or replace the VM.
  lifecycle {
    prevent_destroy = true
  }

  disk {
    datastore_id = "local-lvm"
    interface    = "scsi0"
    size         = 150 # Larger disk for game instances
  }

  initialization {
    ip_config {
      ipv4 {
        address = "${local.amp_ip}/24"
        gateway = "10.0.4.1"
      }
    }
    user_account {
      username = local.secrets.ansible.user
      password = local.secrets.ansible.password
      keys     = [local.secrets.ansible.public_key]
    }
  }
}

# ==============================================================================
# SECTION 3: MANIFEST GENERATORS (THE BRIDGE)
# ==============================================================================
# These files used to be local_file resources. Forget the old ones without deleting
# anything: they share a path with the new ones, so a delete could remove the new file.
# The blocks can go once this has been applied.
removed {
  from = local_file.ansible_inventory
  lifecycle {
    destroy = false
  }
}

removed {
  from = local_file.authentik_manifest
  lifecycle {
    destroy = false
  }
}

removed {
  from = local_file.media_compose
  lifecycle {
    destroy = false
  }
}

removed {
  from = local_file.backup_compose
  lifecycle {
    destroy = false
  }
}

# No secrets in here: site.yml reads them from secrets.yaml (SOPS) itself.
# ansible_host_key_checking is set here because it beats ANSIBLE_HOST_KEY_CHECKING=False in a shell.
resource "local_sensitive_file" "ansible_inventory" {
  content = <<-EOT
    [master]
    %{for name, ip in local.secrets.virtual_machines.k3s_cluster~}
    %{if can(regex("master", name))~}
    ${name} ansible_host=${ip}
    %{endif~}
    %{endfor~}

    [workers]
    %{for name, ip in local.secrets.virtual_machines.k3s_cluster~}
    %{if can(regex("worker", name))~}
    ${name} ansible_host=${ip}
    %{endif~}
    %{endfor~}

    # Wall kiosks (Family Frame): bare metal, not part of k3s
    [kiosk]
    %{for name, ip in try(local.secrets.bare_metal.kiosks, {})~}
    ${name} ansible_host=${ip} ansible_user=${local.secrets.bare_metal.user} ansible_ssh_private_key_file=~/.ssh/id_ed25519
    %{endfor~}

    [docker]
    %{for name, ip in local.secrets.virtual_machines.docker_hosts~}
    ${name} ansible_host=${ip}
    %{endfor~}

    [amp]
    amp-core-01 ansible_host=${local.amp_ip}

    [all:vars]
    ansible_user=${local.secrets.ansible.user}
    ansible_ssh_private_key_file=${local.secrets.ansible.private_key_file}
    ansible_host_key_checking=true
    nfs_server=${local.secrets.storage.nfs_server}
    nfs_path=${local.secrets.storage.nfs_path}

  EOT

  filename        = "${path.module}/../ansible/hosts.ini"
  file_permission = "0600"
}

resource "local_sensitive_file" "authentik_manifest" {
  content = templatefile("${path.module}/../kubernetes/apps/authentik.yaml.tftpl", {
    nfs_server        = local.secrets.storage.nfs_server
    nfs_path          = local.secrets.storage.nfs_path
    secret_key        = local.secrets.authentik.secret_key
    postgres_name     = local.secrets.authentik.postgres_name
    postgres_user     = local.secrets.authentik.postgres_user
    postgres_password = local.secrets.authentik.postgres_password
    # Public key for the database backups: the same one that protects secrets.yaml.
    age_recipient = yamldecode(file("${path.module}/../.sops.yaml")).creation_rules[0].key_groups[0].age[0]
  })
  filename        = "${path.module}/../kubernetes/apps/authentik.yaml"
  file_permission = "0600"
}

resource "local_sensitive_file" "gatus_manifest" {
  content = templatefile("${path.module}/../kubernetes/apps/gatus.yaml.tftpl", {
    servers = merge(
      local.secrets.virtual_machines.k3s_cluster,
      local.secrets.virtual_machines.docker_hosts,
      { amp-core-01 = local.amp_ip }
    )
    proxmox_ip = "10.0.1.10"
    nas_ip     = local.secrets.storage.nfs_server
    sites      = { hass = "/manifest.json", n8n = "/healthz", photos = "/", games = "/" }
    webhook_id = local.secrets.home_assistant.gatus_webhook_id
    ntfy_topic = local.secrets.ntfy.topic
  })
  filename        = "${path.module}/../kubernetes/apps/gatus.yaml"
  file_permission = "0600"
}

resource "local_sensitive_file" "media_compose" {
  content         = <<EOT
services:
  gluetun:
    # This build has no version tag: the digest is what pins it.
    image: qmcgaw/gluetun:latest@sha256:c82194893755302d2c4207e8a1a78a465eda14ca905e840b67b52bd248e82c44
    container_name: gluetun
    cap_add:
      - NET_ADMIN
    devices:
      - /dev/net/tun:/dev/net/tun
    environment:
      - VPN_SERVICE_PROVIDER=protonvpn
      - VPN_TYPE=${try(local.secrets.vpn.type, "wireguard")}
      - WIREGUARD_PRIVATE_KEY=${try(local.secrets.vpn.wireguard_private_key, "")}
      - OPENVPN_USER=${try(local.secrets.vpn.username, "")}
      - OPENVPN_PASSWORD=${try(local.secrets.vpn.password, "")}
      - VPN_PORT_FORWARDING=on
      - VPN_PORT_FORWARDING_PROVIDER=protonvpn
      - VPN_PORT_FORWARDING_STATUS_FILE=/gluetun/forwarded_port
      - FIREWALL=on
    volumes:
      - /var/lib/docker-data/gluetun:/gluetun
    ports:
      - "8080:8080" # qBittorrent Web UI
    restart: unless-stopped

  qbittorrent:
    image: lscr.io/linuxserver/qbittorrent:5.3.2_v2.1.3-ls497@sha256:5f60c84225b8798b5e5d80773b5f9788858062ae925984be76718bea912f32a7
    container_name: qbittorrent
    network_mode: service:gluetun
    environment:
      - PUID=1000
      - PGID=1000
      - TZ=America/New_York
      - WEBUI_PORT=8080
    volumes:
      - /var/lib/docker-data/qbittorrent/config:/config
      - /mnt/HDDs/media:/data
    restart: unless-stopped
    depends_on:
      gluetun:
        condition: service_healthy

  qbportweaver:
    # This build has no version tag: the digest is what pins it.
    image: snoringdragon/gluetun-qbittorrent-port-manager:latest@sha256:679b7a92c494f93b78ad37ef24f3a261e73d0a1a52505ad4f1e39580eedfa14f
    container_name: qbportweaver
    network_mode: service:gluetun
    environment:
      - QBITTORRENT_SERVER=localhost
      - QBITTORRENT_PORT=8080
      - QBITTORRENT_USER=admin
      - QBITTORRENT_PASS=${local.secrets.qbittorrent.password}
      - PORT_FORWARDED=/tmp/gluetun/forwarded_port
    volumes:
      - /var/lib/docker-data/gluetun:/tmp/gluetun:ro
    restart: unless-stopped
    depends_on:
      gluetun:
        condition: service_healthy
      qbittorrent:
        condition: service_started

  prowlarr:
    image: lscr.io/linuxserver/prowlarr:3.2.1.5871-ls175@sha256:1e7ebf860496bf38d1fd2886a8589ec13b833f56f41e5a02f2ced826292673ae
    container_name: prowlarr
    environment:
      - PUID=1000
      - PGID=1000
      - TZ=America/New_York
    volumes:
      - /var/lib/docker-data/prowlarr:/config
    ports:
      - "9696:9696"
    restart: unless-stopped

  flaresolverr:
    image: ghcr.io/flaresolverr/flaresolverr:v3.5.2@sha256:c80ae007ce2ccdcd217a12426e4f039ef763ff90738c808d38810c3e59323767
    container_name: flaresolverr
    environment:
      - LOG_LEVEL=info
      - TZ=America/New_York
    ports:
      - "8191:8191"
    restart: unless-stopped

  sonarr:
    image: lscr.io/linuxserver/sonarr:4.0.20.3014-ls11@sha256:d6bac2bcea29983e4588289bfcea8264639a7f2fce5d2a71af2c4283c15e9293
    container_name: sonarr
    environment:
      - PUID=1000
      - PGID=1000
      - TZ=America/New_York
    volumes:
      - /var/lib/docker-data/sonarr:/config
      - /mnt/HDDs/media:/data
    ports:
      - "8989:8989"
    restart: unless-stopped

  radarr:
    image: lscr.io/linuxserver/radarr:7.1.2.11103-ls333@sha256:19c62708aa10459ab1a71261e0b3d4827f619a08a6b0d9b10deea854b587f25a
    container_name: radarr
    environment:
      - PUID=1000
      - PGID=1000
      - TZ=America/New_York
    volumes:
      - /var/lib/docker-data/radarr:/config
      - /mnt/HDDs/media:/data
    ports:
      - "7878:7878"
    restart: unless-stopped

  seanime:
    image: umagistr/seanime:v3.10.6@sha256:b2bbf54e19c339451d189cf119f7e020a8b43f6e4f1a15587100fb4418b0e9ad
    container_name: seanime
    command: ["sh", "-c", 'exec /app/seanime --host 0.0.0.0 --password "$$SEANIME_PASSWORD"']
    environment:
      - PUID=1000
      - PGID=1000
      - SEANIME_PASSWORD=${local.secrets.seanime.password}
    volumes:
      - /var/lib/docker-data/seanime:/root/.config/Seanime
      - /mnt/HDDs/media:/data
    ports:
      - "43211:43211"
    restart: unless-stopped

  bazarr:
    image: lscr.io/linuxserver/bazarr:v1.6.3-ls379@sha256:492fc7168d647b0e01d4b1ebe4189f5d860aa67f58672cb91ea92bfd450831d9
    container_name: bazarr
    environment:
      - PUID=1000
      - PGID=1000
      - TZ=America/New_York
    volumes:
      - /var/lib/docker-data/bazarr:/config
      - /mnt/HDDs/media:/data
    ports:
      - "6767:6767"
    restart: unless-stopped

  recyclarr:
    image: ghcr.io/recyclarr/recyclarr:8.3.2@sha256:55afe316d3e4e4e3b9120cef7c79436b1b5311f6a18d4ef4b7653e720499c90a
    container_name: recyclarr
    environment:
      - PUID=1000
      - PGID=1000
      - TZ=America/New_York
    volumes:
      - /var/lib/docker-data/recyclarr:/config
    restart: unless-stopped

  plex:
    image: lscr.io/linuxserver/plex:1.43.6.11212-fa660d0cd-ls340@sha256:61b02a5581f539c418fd3aea890852ca35609ca8f47dba84283586cc168a1292
    container_name: plex
    environment:
      - PUID=1000
      - PGID=1000
      - TZ=America/New_York
      - VERSION=docker
      - PLEX_CLAIM=${try(local.secrets.plex.claim_token, "")}
    volumes:
      - /var/lib/docker-data/plex:/config
      - /mnt/HDDs/media/library:/data
    devices:
      - /dev/dri:/dev/dri
    ports:
      - "32400:32400"
    restart: unless-stopped

  seerr:
    image: ghcr.io/seerr-team/seerr:v3.5.2@sha256:aadee014b40e28cf9aa4928bc9d1183a6eb08f8c44d543cddc9efdcb16549be2
    container_name: seerr
    environment:
      - PUID=1000
      - PGID=1000
      - TZ=America/New_York
      - LOG_LEVEL=info
    volumes:
      - /var/lib/docker-data/seerr:/app/config
    ports:
      - "5055:5055"
    restart: unless-stopped

  tautulli:
    image: lscr.io/linuxserver/tautulli:v2.19.2-ls257@sha256:c8a800191a2d221642d436673f3bf3d08d39797dc71414e728499f8482cb3ef7
    container_name: tautulli
    environment:
      - PUID=1000
      - PGID=1000
      - TZ=America/New_York
    volumes:
      - /var/lib/docker-data/tautulli:/config
    ports:
      - "8181:8181"
    restart: unless-stopped

  sabnzbd:
    image: lscr.io/linuxserver/sabnzbd:5.2.1-ls290@sha256:4d4ed164011a0f0ba287604e01cd0fb17115060b0c29824c025bcdac0292a11c
    container_name: sabnzbd
    environment:
      - PUID=1000
      - PGID=1000
      - TZ=America/New_York
    volumes:
      - /var/lib/docker-data/sabnzbd:/config
      - /mnt/HDDs/media:/data
    ports:
      - "8085:8080"
    restart: unless-stopped

  n8n:
    image: docker.n8n.io/n8nio/n8n:3.7.9@sha256:99c1425f3661ec39acabcb81d0155957a928e4b56a484c29cf15272bb1153bdc
    container_name: n8n
    restart: unless-stopped
    ports:
      - "5678:5678"
    environment:
      - PUID=1000
      - PGID=1000
      - TZ=America/New_York
      - GENERIC_TIMEZONE=America/New_York
      - N8N_PORT=5678
      - WEBHOOK_URL=https://n8n.netnook.cloud/
      - NODES_EXCLUDE=[]
    volumes:
      - /var/lib/docker-data/n8n:/home/node/.n8n
EOT
  filename        = "${path.module}/../docker/media/docker-compose.yml"
  file_permission = "0600"
}

resource "local_sensitive_file" "backup_compose" {
  content         = <<EOT
services:
  kopia:
    image: kopia/kopia:0.23.1@sha256:89fd95ee2942880ca00eae964266958a394421ddbdf69bca62e38afc55f5900e
    container_name: kopia
    command:
      - server
      - start
      - --insecure
      - --address=http://0.0.0.0:5200
      - --server-username=debian
      - --server-password=${local.secrets.kopia.repository_password}
    restart: unless-stopped
    ports:
      - "5200:5200"
    environment:
      - KOPIA_PASSWORD=${local.secrets.kopia.repository_password}
    volumes:
      - /var/lib/docker-data:/app/data:ro
      - /mnt/HDDs/backups:/app/backup-target
      - /var/lib/kopia/config:/app/config
      - /var/lib/kopia/cache:/app/cache
EOT
  filename        = "${path.module}/../docker/backup/docker-compose.yml"
  file_permission = "0600"
}


resource "null_resource" "deploy_media_compose" {
  depends_on = [local_sensitive_file.media_compose, local_sensitive_file.backup_compose, null_resource.ansible_provision]

  triggers = {
    compose_hash = local_sensitive_file.media_compose.content_sha256
    backup_hash  = local_sensitive_file.backup_compose.content_sha256
    script_hash  = filesha256("${path.module}/../docker/media/qbittorrent_password.py")
    restore_hash = filesha256("${path.module}/../docker/backup/restore_new_vm.py")
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    environment = {
      # Not secrets. Marked so, or OpenTofu hides the messages below.
      SSH_USER  = nonsensitive(local.secrets.ansible.user)
      SSH_KEY   = nonsensitive(local.secrets.ansible.private_key_file)
      DOCKER_IP = nonsensitive(local.secrets.virtual_machines.docker_hosts["docker-core-01"])
    }

    # Stops at the first error, so a failed step fails the apply. The new compose files are
    # checked before anything is stopped. They hold secrets: they go straight to a root-only
    # file over SSH, never through /tmp.
    command = <<-EOT
      set -euo pipefail

      on_host() {
        ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes "$SSH_USER@$DOCKER_IP" "$@"
      }

      echo "📁 Preparing folders on the Docker host..."
      on_host 'bash -s' <<'REMOTE'
      set -euo pipefail
      sudo -n rm -f /tmp/docker-compose-media.yml /tmp/docker-compose-backup.yml # left by older deploys
      sudo -n mkdir -p /var/lib/kopia
      REMOTE

      # A new VM gets its app data back from Kopia before anything starts.
      on_host "sudo -n sh -c 'umask 077; cat > /var/lib/kopia/setup.yml'" < "${local_sensitive_file.backup_compose.filename}"
      restored=0
      on_host "sudo -n env COMPOSE=/var/lib/kopia/setup.yml python3 -" < "${path.module}/../docker/backup/restore_new_vm.py" || restored=$?
      on_host "sudo -n rm -f /var/lib/kopia/setup.yml"
      [ "$restored" = 0 ] || exit "$restored"

      on_host 'bash -s' <<'REMOTE'
      set -euo pipefail
      sudo -n mkdir -p /var/lib/docker-data/n8n /var/lib/docker-data/media /var/lib/docker-data/backup /var/lib/kopia
      sudo -n chown -R debian:debian /var/lib/docker-data /var/lib/kopia
      REMOTE

      echo "🚀 Copying and checking the compose files..."
      on_host "sudo -n sh -c 'umask 077; rm -f /var/lib/docker-data/media/new.yml; cat > /var/lib/docker-data/media/new.yml'" < "${local_sensitive_file.media_compose.filename}"
      on_host "sudo -n sh -c 'umask 077; rm -f /var/lib/docker-data/backup/new.yml; cat > /var/lib/docker-data/backup/new.yml'" < "${local_sensitive_file.backup_compose.filename}"

      on_host 'bash -s' <<'REMOTE'
      set -euo pipefail
      for stack in media backup; do
        cd "/var/lib/docker-data/$stack"
        sudo -n docker compose -f new.yml config --quiet </dev/null
      done
      for stack in media backup; do
        cd "/var/lib/docker-data/$stack"
        sudo -n mv -f new.yml docker-compose.yml
      done

      # Kopia first, so a VPN problem in the media stack can't hold up the backups.
      echo "💾 Starting the Kopia backup stack (restarts only if it changed)..."
      cd /var/lib/docker-data/backup
      sudo -n docker compose -f docker-compose.yml up -d --remove-orphans </dev/null

      REMOTE

      echo "🔑 Checking the qBittorrent password..."
      on_host "sudo -n python3 - before" < "${path.module}/../docker/media/qbittorrent_password.py"

      on_host 'bash -s' <<'REMOTE'
      set -euo pipefail
      echo "📦 Starting the media stack (restarts only what changed)..."
      cd /var/lib/docker-data/media
      sudo -n docker compose -f docker-compose.yml up -d --remove-orphans </dev/null
      # These two share gluetun's network, so they have to follow it when it's replaced.
      gluetun=$(sudo -n docker inspect -f '{{.Id}}' gluetun)
      for c in qbittorrent qbportweaver; do
        if [ "$(sudo -n docker inspect -f '{{.HostConfig.NetworkMode}}' $c)" != "container:$gluetun" ]; then
          sudo -n docker compose -f docker-compose.yml up -d --force-recreate --no-deps $c </dev/null
        fi
      done
      REMOTE

      on_host "sudo -n python3 - after" < "${path.module}/../docker/media/qbittorrent_password.py"
      echo "✅ Media and backup stacks are up."
    EOT
  }
}

# ==============================================================================
# SECTION 4: THE ORCHESTRATOR (MODULAR STAGES)
# ==============================================================================

# STAGE 1: Wait for SSH and save each VM's host key
# A new VM's key is saved to ~/.ssh/known_hosts on first contact. After that, every connection
# must show the same key. A key is forgotten only when its VM is destroyed or rebuilt here, so a
# key that changes for any other reason stops the apply.
resource "null_resource" "ssh_host_key" {
  for_each = local.vm_hosts

  triggers = {
    vm_id = each.value.id
    ip    = each.value.ip
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    environment = {
      # Not secrets (a user name and a file path). Marked so, or OpenTofu hides the messages below.
      SSH_USER = nonsensitive(local.secrets.ansible.user)
      SSH_KEY  = nonsensitive(local.secrets.ansible.private_key_file)
      VM_NAME  = each.key
      VM_IP    = self.triggers.ip
    }

    # lockf: VMs run in parallel and share known_hosts.
    command = <<-EOT
      echo "⏳ Waiting for $VM_NAME ($VM_IP)..."
      SECONDS=0
      while true; do
        out=$(lockf -k ~/.ssh/known_hosts.lock ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=accept-new "$SSH_USER@$VM_IP" true 2>&1) && break
        case "$out" in
          *"Host key verification failed"*)
            echo "❌ $VM_NAME ($VM_IP) shows a different SSH host key from the saved one. Stopping."
            echo "   Compare it with the key in the VM's Proxmox console before trusting it:"
            echo "   ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"
            exit 1 ;;
        esac
        if [ $SECONDS -gt 900 ]; then
          echo "❌ $VM_NAME ($VM_IP) can't be reached after 15 minutes: $out"
          exit 1
        fi
        sleep 5
      done
      echo "✅ $VM_NAME is online. Saved host key:"
      ssh-keygen -l -F "$VM_IP" | grep -i ed25519 || true
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["/bin/bash", "-c"]
    environment = { VM_IP = self.triggers.ip }
    command     = "lockf -k ~/.ssh/known_hosts.lock ssh-keygen -R \"$VM_IP\" >/dev/null 2>&1 || true"
  }
}

# STAGE 2: Run Ansible Playbook
resource "null_resource" "ansible_provision" {
  depends_on = [null_resource.ssh_host_key, local_sensitive_file.ansible_inventory]

  triggers = {
    inventory_hash = local_sensitive_file.ansible_inventory.content_sha256
    # The k3s version there only matters for new nodes, and k3s_update updates the others: a new version
    # alone mustn't rerun the whole setup (it restarts AMP), so it's replaced by a fixed one in the hash.
    playbook_hash  = sha256(replace(file("${path.module}/../ansible/site.yml"), "/k3s_version: \\S+/", "k3s_version: v1.35.5+k3s1"))
    login_password = sha256(local.secrets.ansible.password)
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = "cd ${path.module}/../ansible && ansible-playbook -i hosts.ini site.yml"
  }
}

# Keeps the existing k3s nodes on the version in k3s-update.yml
resource "null_resource" "k3s_update" {
  depends_on = [null_resource.ansible_provision]

  triggers = {
    inventory_hash = local_sensitive_file.ansible_inventory.content_sha256
    playbook_hash  = filesha256("${path.module}/../ansible/k3s-update.yml")
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = "cd ${path.module}/../ansible && ansible-playbook -i hosts.ini k3s-update.yml"
  }
}

# The health page each server shows Gatus. Its own playbook, so changing it doesn't rerun the whole setup.
resource "null_resource" "health_report" {
  depends_on = [null_resource.ansible_provision]

  triggers = {
    inventory_hash = local_sensitive_file.ansible_inventory.content_sha256
    playbook_hash  = filesha256("${path.module}/../ansible/health-report.yml")
    report_hash    = filesha256("${path.module}/../ansible/files/homelab-report.py")
    backups_hash   = filesha256("${path.module}/../ansible/files/homelab-backups.py")
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = "cd ${path.module}/../ansible && ansible-playbook -i hosts.ini health-report.yml"
  }
}

# STAGE 3: Kubernetes Setup & App Deployment
# Applied in this order. A change to any of them triggers a deploy.
locals {
  system_manifests = [
    "traefik-config.yaml",
    "traefik-dashboard-ingress.yaml",
    "external-bridge.yaml",
    "minecraft-route.yaml",
    "cloudflared.yaml",
  ]
}

resource "null_resource" "kubernetes_setup" {
  depends_on = [
    null_resource.ansible_provision,
    null_resource.k3s_update,
    local_sensitive_file.authentik_manifest,
    local_sensitive_file.gatus_manifest
  ]

  triggers = {
    manifest_hash = sha256(join("", concat(
      [local_sensitive_file.authentik_manifest.content, local_sensitive_file.gatus_manifest.content, local.secrets.cloudflare.tunnel_token],
      [for f in local.system_manifests : filesha256("${path.module}/../kubernetes/system/${f}")]
    )))
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    environment = {
      # Not secrets. Marked so, or OpenTofu hides the messages below.
      SSH_USER  = nonsensitive(local.secrets.ansible.user)
      SSH_KEY   = nonsensitive(local.secrets.ansible.private_key_file)
      MASTER_IP = local.master_ip
    }

    command = <<-EOT
      set -euo pipefail

      # wait_for <what> <seconds> <command...>: retries until it works, fails when time is up.
      wait_for() {
        what=$1; limit=$2; shift 2; SECONDS=0
        until "$@" >/dev/null 2>&1; do
          if [ $SECONDS -ge $limit ]; then
            echo "❌ Gave up after $limit seconds waiting for $what."
            "$@" || true
            exit 1
          fi
          sleep 5
        done
      }
      on_master() {
        ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes "$SSH_USER@$MASTER_IP" "$@"
      }

      echo "🔑 Fetching Kubeconfig..."
      on_master true # stops here if the master's identity can't be confirmed
      wait_for "k3s to write its kubeconfig" 600 on_master "sudo -n test -s /etc/rancher/k3s/k3s.yaml"

      # Replaced only once the new one is complete, so a dropped connection can't empty it.
      umask 077
      mkdir -p ~/.kube
      on_master "sudo -n cat /etc/rancher/k3s/k3s.yaml" | sed "s/127.0.0.1/$MASTER_IP/g" > ~/.kube/config.new
      mv -f ~/.kube/config.new ~/.kube/config
      export KUBECONFIG=~/.kube/config

      # On a new cluster, Traefik adds its own resource types a little after k3s starts.
      wait_for "the Kubernetes API" 300 kubectl get nodes
      wait_for "Traefik's resource types" 600 kubectl get crd ingressroutes.traefik.io ingressroutetcps.traefik.io middlewares.traefik.io

      # Read here with sops, because passing it in would make OpenTofu hide all of this step's output.
      echo "🔐 Checking the Cloudflare tunnel secret..."
      token=$(sops -d --extract '["cloudflare"]["tunnel_token"]' "${path.module}/../secrets.yaml")
      [ -n "$token" ] || { echo "❌ cloudflare.tunnel_token in secrets.yaml is empty."; exit 1; }
      live=$(kubectl get secret cloudflare-tunnel-token -n kube-system --ignore-not-found -o jsonpath='{.data.token}')
      if [ "$live" != "$(printf %s "$token" | base64 | tr -d '\n')" ]; then
        printf %s "$token" | kubectl create secret generic cloudflare-tunnel-token -n kube-system --from-file=token=/dev/stdin --dry-run=client -o yaml \
          | kubectl apply --server-side --force-conflicts -f -
        # Running pods keep the old token until they restart.
        if [ -n "$(kubectl get deployment cloudflared -n kube-system --ignore-not-found -o name)" ]; then
          kubectl rollout restart deployment/cloudflared -n kube-system
        fi
      fi

      echo "🚀 Applying manifests..."
      kubectl apply -f "${path.module}/../kubernetes/apps/authentik.yaml"
      kubectl apply -f "${path.module}/../kubernetes/apps/gatus.yaml"
      for f in ${join(" ", local.system_manifests)}; do
        kubectl apply -f "${path.module}/../kubernetes/system/$f"
      done

      echo "⏳ Waiting for the apps to be ready..."
      # k3s restarts Traefik by itself when its settings change, a little after they're applied.
      traefik_has_tunnel() { kubectl get deployment traefik -n kube-system -o yaml | grep -q 'entryPoints.tunnel.address'; }
      wait_for "Traefik's new settings" 600 traefik_has_tunnel
      kubectl rollout status deployment/traefik -n kube-system --timeout=300s
      for d in authentik-postgres authentik-redis authentik-server authentik-worker; do
        kubectl rollout status "deployment/$d" -n authentik --timeout=600s
      done
      kubectl rollout status deployment/cloudflared -n kube-system --timeout=300s
      kubectl rollout status deployment/gatus -n monitoring --timeout=300s
      echo "✅ Kubernetes is up to date."
    EOT
  }
}
