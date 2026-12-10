# This is the workspace template itself — run by Coder's own provisioner
# on every build, never by you directly. Registered with the control
# plane via ../register (`task template`).

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    coder = {
      source = "coder/coder"
      # Exact, not ~> — Coder's provisioner runs init -upgrade on every
      # build, so a floating constraint re-touches the lock file (and
      # prints "made changes to provider dependency selections") on every
      # new matching release. Bump deliberately when you want a newer one.
      version = "2.20.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "2.38.0"
    }
  }
}

# Set via versions[].tf_vars, not a coder_parameter — not user-facing.
# Empty means the default provisioner; set names a tainted node pool to schedule onto.
variable "team_node_pool" {
  type    = string
  default = ""
}

# coder-demo-eks's platform VPC CIDR (terraform/core-infra's var.vpc_cidr) —
# passed by convention, not a cross-state lookup, per this repo's
# independence from that one. Peered to the team cluster, so this is where
# the Coder control plane (and its NLB) actually lives.
variable "coder_egress_cidr" {
  type    = string
  default = "10.0.0.0/16"
}

# ── Workspace parameters ───────────────────────────────────────────────────────

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

# Per-developer GitHub auth, not a shared PAT. Requires CODER_EXTERNAL_AUTH_0_ID=github.
data "coder_external_auth" "github" {
  id = "github"
}

data "coder_parameter" "repo_url" {
  name         = "repo_url"
  display_name = "Git Repository"
  description  = "Repository to clone on workspace start"
  default      = "https://github.com/patelajk2319-coder/api-python"
  type         = "string"
  mutable      = true
}

data "coder_parameter" "runtime" {
  name         = "runtime"
  display_name = "Kernel isolation"
  description  = "The RuntimeClass of the workspace Pod. Needs gVisor installed on the cluster's workspaces node pool."
  default      = "none"
  type         = "string"
  mutable      = false

  option {
    name  = "None (fastest, shares the node kernel)"
    value = "none"
  }
  option {
    name  = "gVisor"
    value = "gvisor"
  }
}

data "coder_parameter" "instance_size" {
  name         = "instance_size"
  display_name = "Workspace Size"
  description  = "Sizes the workspace container. The Docker-in-Docker sidecar is sized separately, fixed regardless of this choice."
  default      = "medium"
  type         = "string"
  mutable      = false

  option {
    name  = "Small  (1 CPU / 2 GB)"
    value = "small"
  }
  option {
    name  = "Medium (2 CPU / 4 GB)"
    value = "medium"
  }
  option {
    name  = "Large  (4 CPU / 8 GB)"
    value = "large"
  }
}

# ── Resource sizing ────────────────────────────────────────────────────────────

locals {
  sizes = {
    small  = { cpu_req = "1", cpu_lim = "2", mem_req = "2Gi", mem_lim = "4Gi" }
    medium = { cpu_req = "2", cpu_lim = "4", mem_req = "4Gi", mem_lim = "8Gi" }
    large  = { cpu_req = "4", cpu_lim = "6", mem_req = "8Gi", mem_lim = "12Gi" }
  }
  size = local.sizes[data.coder_parameter.instance_size.value]

  workspace_namespace = "coder-ws-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"

  repo_dir = "/home/coder/${basename(trimsuffix(data.coder_parameter.repo_url.value, ".git"))}"

  # The Coder control plane (including the AI Gateway, which is the same
  # host) rides a direct NetworkPolicy rule to coder_egress_cidr, not
  # through Squid — excluded here so clients don't try routing it through
  # Squid anyway, which would reject it as an RFC1918 destination.
  coder_host = regex("^https?://([^/:]+)", data.coder_workspace.me.access_url)[0]
  coder_port = try(
    tonumber(regex("^https?://[^/:]+:([0-9]+)", data.coder_workspace.me.access_url)[0]),
    startswith(lower(data.coder_workspace.me.access_url), "https://") ? 443 : 80,
  )

  # Everything else a workspace legitimately reaches, filtered by Squid on
  # hostname. Same list the agent-firewall module's allowlist used.
  squid_allowed_domains = [
    "github.com",
    "www.github.com",
    "api.github.com",
    "raw.githubusercontent.com",
    "codeload.github.com",
    "objects.githubusercontent.com",
    # Release *asset* downloads (what go-task's/code-server's own installers
    # fetch) redirect here specifically — a different CDN host than the
    # objects.githubusercontent.com above. Confirmed live via curl -L.
    "release-assets.githubusercontent.com",
    "registry-1.docker.io",
    "auth.docker.io",
    "index.docker.io",
    "production.cloudflare.docker.com",
    # Docker Hub also serves blobs from this CloudFront host, not just the
    # Cloudflare one above — confirmed live, a docker build failed on it.
    "production.cloudfront.docker.com",
    "pypi.org",
    "files.pythonhosted.org",
    # Agent Firewall never wrapped startup_script or the claude-code module's
    # own install script (only the one process it was explicitly invoked on)
    # — their curl calls had unrestricted access before. Now that the whole
    # Pod is network-contained, they need to be allowed explicitly.
    "taskfile.dev",
    "download.docker.com",
    "claude.ai",
    "downloads.claude.ai",
    # code-server's own install script and extension marketplace — same
    # reasoning, Agent Firewall never wrapped this either.
    "code-server.dev",
    "open-vsx.org",
  ]

  # Relay-only (TLS tunneled, never terminated — no CA cert to install
  # anywhere) and HTTPS-only — none of the allowed domains need plain HTTP.
  squid_conf = <<-EOT
    http_port 3128
    dns_nameservers 8.8.8.8 1.1.1.1

    acl allowed dstdomain -n ${join(" ", local.squid_allowed_domains)}
    acl private_dst dst 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.168.0.0/16 198.18.0.0/15 224.0.0.0/3 ::/128 ::1 fc00::/7 fe80::/10

    acl CONNECT method CONNECT
    acl tls_port port 443
    acl ip6_literal dstdom_regex -n :
    http_access deny manager
    http_access deny ip6_literal
    http_access deny CONNECT !tls_port
    http_access deny !CONNECT
    http_access allow allowed !private_dst
    http_access deny all

    cache deny all
    pid_filename none
    cache_log stdio:/dev/stderr
    access_log stdio:/dev/stdout
    logfile_rotate 0
  EOT

  proxy_labels = { "app" = "coder-workspace-proxy" }

  # By ClusterIP, not DNS name — simpler than relying on in-cluster DNS
  # resolving before the workspace's own first network call.
  proxy_url = "http://${kubernetes_service_v1.proxy.spec[0].cluster_ip}:3128"
  proxy_env = {
    HTTP_PROXY  = local.proxy_url
    HTTPS_PROXY = local.proxy_url
    http_proxy  = local.proxy_url
    https_proxy = local.proxy_url
    NO_PROXY    = "${local.coder_host},localhost,127.0.0.1"
    no_proxy    = "${local.coder_host},localhost,127.0.0.1"
  }
}

# ── Workspace namespace ────────────────────────────────────────────────────────

resource "kubernetes_namespace" "workspace" {
  metadata {
    name = local.workspace_namespace
    labels = {
      "coder.com/workspace-id"    = data.coder_workspace.me.id
      "coder.com/workspace-owner" = data.coder_workspace_owner.me.name
    }
  }
}

# ── Network isolation — Squid proxy + NetworkPolicy, replacing Agent Firewall ──
# Agent Firewall only ever wrapped the one process it was invoked on; a
# plain terminal in the same workspace was never covered. This covers every
# process in the Pod instead. Modeled on Coder's own reference template:
# github.com/coder/registry/tree/main/registry/coder-labs/templates/kubernetes-sandboxed

# The workspace Pod: egress only to the Coder control plane (direct — this
# also covers the AI Gateway, same host) and to the Squid Pod on 3128.
# Nothing else — this is what makes Squid non-bypassable, since nothing
# that ignores the HTTP_PROXY env vars has anywhere else to send traffic.
resource "kubernetes_network_policy_v1" "workspace_egress" {
  metadata {
    name      = "workspace-egress"
    namespace = kubernetes_namespace.workspace.metadata[0].name
  }

  spec {
    pod_selector {}
    policy_types = ["Egress"]

    egress {
      to {
        ip_block {
          cidr = var.coder_egress_cidr
        }
      }
      ports {
        protocol = "TCP"
        port     = tostring(local.coder_port)
      }
    }

    egress {
      to {
        pod_selector {
          match_labels = local.proxy_labels
        }
      }
      ports {
        protocol = "TCP"
        port     = "3128"
      }
    }

    # DNS allowed broadly, same as before this migration — a successful
    # lookup still can't reach anywhere this policy doesn't allow, so this
    # doesn't weaken the actual containment, only resolves names.
    egress {
      ports {
        port     = "53"
        protocol = "UDP"
      }
      ports {
        port     = "53"
        protocol = "TCP"
      }
    }
  }
}

# The Squid Pod: ingress only from this workspace, egress only to public
# addresses on 443 plus DNS. Squid also refuses private/link-local
# addresses itself (the squid_conf's private_dst ACL).
resource "kubernetes_network_policy_v1" "proxy_egress" {
  metadata {
    name      = "proxy-egress"
    namespace = kubernetes_namespace.workspace.metadata[0].name
  }

  spec {
    pod_selector {
      match_labels = local.proxy_labels
    }
    policy_types = ["Ingress", "Egress"]

    ingress {
      from {
        pod_selector {
          match_labels = { app = "coder-workspace" }
        }
      }
      ports {
        protocol = "TCP"
        port     = "3128"
      }
    }

    egress {
      to {
        ip_block {
          cidr = "0.0.0.0/0"
          except = [
            "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
            "172.16.0.0/12", "192.0.0.0/24", "192.168.0.0/16", "198.18.0.0/15",
            "224.0.0.0/3",
          ]
        }
      }
      ports {
        protocol = "TCP"
        port     = "443"
      }
    }

    egress {
      to {
        ip_block {
          cidr = "0.0.0.0/0"
        }
      }
      ports {
        protocol = "UDP"
        port     = "53"
      }
      ports {
        protocol = "TCP"
        port     = "53"
      }
    }
  }
}

resource "kubernetes_config_map_v1" "proxy" {
  metadata {
    name      = "squid"
    namespace = kubernetes_namespace.workspace.metadata[0].name
  }
  data = {
    "squid.conf" = local.squid_conf
  }
}

resource "kubernetes_service_v1" "proxy" {
  metadata {
    name      = "squid"
    namespace = kubernetes_namespace.workspace.metadata[0].name
  }
  spec {
    selector = local.proxy_labels
    port {
      name        = "squid"
      port        = 3128
      target_port = 3128
    }
  }
}

# A separate Pod, not a sidecar — so the workspace Pod's own NetworkPolicy
# can allow egress to it by pod selector without needing to also trust
# whatever else runs inside the workspace container.
resource "kubernetes_pod_v1" "proxy" {
  depends_on = [kubernetes_network_policy_v1.proxy_egress]

  lifecycle {
    replace_triggered_by = [kubernetes_config_map_v1.proxy]
  }

  metadata {
    name      = "squid"
    namespace = kubernetes_namespace.workspace.metadata[0].name
    labels    = local.proxy_labels
  }

  spec {
    automount_service_account_token = false

    # Every node pool in this cluster is tainted — without this, Squid can
    # never schedule anywhere at all. Same pool as the workspace Pod it
    # serves, so it comes up on the same node.
    node_selector = var.team_node_pool != "" ? {
      "coder.com/node-pool" = var.team_node_pool
    } : null

    dynamic "toleration" {
      for_each = var.team_node_pool != "" ? [var.team_node_pool] : []
      content {
        key      = "coder.com/node-pool"
        operator = "Equal"
        value    = toleration.value
        effect   = "NoSchedule"
      }
    }

    # No run_as_user/group pin — Canonical's rock-based ubuntu/squid image
    # already runs as its own non-root user; forcing an unverified UID here
    # risks a permission failure on whatever that actual UID turns out to be.
    security_context {
      run_as_non_root = true
      seccomp_profile {
        type = "RuntimeDefault"
      }
    }

    container {
      name              = "squid"
      image             = "ubuntu/squid:7.2-26.04"
      image_pull_policy = "IfNotPresent"

      # No read_only_root_filesystem — this image's entrypoint is Canonical's
      # Pebble (a rock), which bakes its own service-plan files under
      # /var/lib/pebble/default. A read-only root (or a volume mounted over
      # that path to work around it) breaks Pebble's own startup — confirmed
      # live, twice, with two different failures. Non-root and dropped
      # capabilities are still real hardening without fighting the image.
      security_context {
        allow_privilege_escalation = false
        capabilities {
          drop = ["ALL"]
        }
      }

      resources {
        requests = { cpu = "50m", memory = "64Mi" }
        limits   = { cpu = "500m", memory = "256Mi" }
      }

      readiness_probe {
        tcp_socket {
          port = 3128
        }
        period_seconds = 2
      }

      volume_mount {
        name       = "conf"
        mount_path = "/etc/squid/squid.conf"
        sub_path   = "squid.conf"
        read_only  = true
      }
    }

    volume {
      name = "conf"
      config_map {
        name = kubernetes_config_map_v1.proxy.metadata[0].name
      }
    }
  }
}

# ── Persistent home directory ──────────────────────────────────────────────────

resource "kubernetes_persistent_volume_claim" "home" {
  metadata {
    name      = "home"
    namespace = kubernetes_namespace.workspace.metadata[0].name
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "gp3"
    resources {
      # 10Gi was too tight in practice — real usage hits 47-50GB.
      requests = { storage = "50Gi" }
    }
  }

  wait_until_bound = false
}

# ── Coder workspace agent ──────────────────────────────────────────────────────

resource "coder_agent" "main" {
  arch = "amd64"
  os   = "linux"

  # Alerts at 90% disk usage — PVC fills are the #1 cause of silent workspace failures.
  resources_monitoring {
    volume {
      path      = "/home/coder"
      enabled   = true
      threshold = 90
    }
  }

  env = {
    GITHUB_TOKEN = data.coder_external_auth.github.access_token
    # dind sidecar shares this pod's network namespace — reachable over localhost.
    DOCKER_HOST = "tcp://localhost:2375"
    # Lets api-python's own `task build` print the exact port-forward command —
    # unset when api-python is run standalone outside a Coder workspace.
    CODER_WORKSPACE_NAME = data.coder_workspace.me.name
  }

  # Blocking: agent doesn't report ready until startup script exits.
  startup_script_behavior = "blocking"

  startup_script = <<-EOT
    #!/bin/bash
    set -e

    # ── Wait for the workspace NetworkPolicy to actually be enforced ──────────
    # VPC CNI can apply a new Pod's NetworkPolicy up to ~30s late. Block the
    # real network use below (git clone, pip install, docker build) until a
    # direct, unproxied call to an arbitrary external address actually
    # fails, so nothing can slip out through that window. Probes a plain
    # external IP, not the Kubernetes API server — confirmed live that EKS's
    # control-plane endpoint is reachable regardless of this NetworkPolicy,
    # so it's not a valid signal for whether *this* policy is enforced yet.
    # Adapted from Coder's own reference template's start-agent.sh; simplified
    # to a one-time gate since this script runs once, not continuously.
    for i in $(seq 1 240); do
      # Check curl's own exit code, not an -w http-code output — a
      # refused/timed-out connection prints a literal zero code, not an
      # empty string.
      curl -sk -o /dev/null --noproxy '*' --connect-timeout 0.3 -m 1 https://1.1.1.1/ 2>/dev/null || break
      sleep 0.25
    done

    # Squid's own TCP port can accept connections (passing its readiness
    # probe) slightly before it can actually proxy a request — confirmed
    # live, a real CONNECT through it failed right after the above loop
    # exited. Wait for an actual proxied request to succeed before trusting
    # the proxy path for the real work below.
    for i in $(seq 1 120); do
      curl -sk -o /dev/null -m 3 https://github.com/ 2>/dev/null && break
      sleep 0.25
    done

    # $HOME/.venv/bin first so task run's bare uvicorn resolves there, not the system Python.
    mkdir -p "$HOME/.local/bin"
    export PATH="$HOME/.venv/bin:$HOME/.local/bin:$PATH"
    grep -qxF 'export PATH="$HOME/.venv/bin:$HOME/.local/bin:$PATH"' "$HOME/.bashrc" || \
      echo 'export PATH="$HOME/.venv/bin:$HOME/.local/bin:$PATH"' >> "$HOME/.bashrc"

    # ── Git identity ───────────────────────────────────────────────────────────
    git config --global user.name  "${data.coder_workspace_owner.me.full_name != "" ? data.coder_workspace_owner.me.full_name : data.coder_workspace_owner.me.name}"
    git config --global user.email "${data.coder_workspace_owner.me.email}"

    # ── Git credentials ────────────────────────────────────────────────────────
    git config --global credential.https://github.com.helper \
      "!f() { echo username=x-access-token; echo password=$${GITHUB_TOKEN}; }; f"

    # ── Docker CLI (talks to the dind sidecar over DOCKER_HOST) ───────────────
    if ! command -v docker &>/dev/null; then
      DOCKER_CLI_VERSION="27.3.1"
      curl -fsSL "https://download.docker.com/linux/static/stable/x86_64/docker-$${DOCKER_CLI_VERSION}.tgz" -o /tmp/docker.tgz
      tar -xzf /tmp/docker.tgz -C /tmp docker/docker
      mv /tmp/docker/docker "$HOME/.local/bin/docker"
      rm -rf /tmp/docker.tgz /tmp/docker
    fi

    # ── go-task (drives api-python's own Taskfile — task build/test/run) ─────
    if ! command -v task &>/dev/null; then
      sh -c "$(curl -fsSL https://taskfile.dev/install.sh)" -- -d -b "$HOME/.local/bin" 2>/dev/null
    fi

    # tmux keeps the Claude Code session alive across browser disconnects — not in the base image.
    # gVisor's sandboxed filesystem mounts nosuid, so sudo (setuid root) can
    # fail here — confirmed live. Non-fatal: the rest of the workspace is
    # more important than this one convenience.
    if ! command -v tmux &>/dev/null; then
      sudo apt-get update -qq && sudo apt-get install -y -qq tmux \
        || echo "[warn] tmux install failed — Claude Code may not survive a browser disconnect"
    fi

    # ── Clone (or update) repository ───────────────────────────────────────────
    # $HOME is a persistent PVC — pull instead of clone on restart.
    # Check for .git, not just the dir — claude-code's install script
    # pre-creates an empty workdir to pre-accept its trust prompt, and can
    # win the race against this script.
    REPO_DIR="${local.repo_dir}"
    if [[ ! -d "$REPO_DIR/.git" ]]; then
      rm -rf "$REPO_DIR"
      git clone --depth=1 "${data.coder_parameter.repo_url.value}" "$REPO_DIR"
    else
      git -C "$REPO_DIR" pull --ff-only \
        || echo "[warn] $REPO_DIR has local changes — skipped pulling latest"
    fi

    # ── Python venv ────────────────────────────────────────────────────────────
    # Persistent on the PVC, created once — pip install re-runs each boot to pick up changes.
    [[ -d "$HOME/.venv" ]] || python3 -m venv "$HOME/.venv"
    "$HOME/.venv/bin/pip" install --quiet -r "$REPO_DIR/requirements.txt"

    # ── Docker-in-Docker demo: build and run api-python against the sidecar ──
    for i in $(seq 1 30); do
      docker version &>/dev/null && break
      sleep 1
    done

    cd "$REPO_DIR"
    task build
  EOT

  metadata {
    display_name = "CPU"
    key          = "cpu_usage"
    script       = "coder stat cpu"
    interval     = 5
    timeout      = 5
  }

  metadata {
    display_name = "Memory"
    key          = "mem_usage"
    script       = "coder stat mem"
    interval     = 5
    timeout      = 5
  }

  metadata {
    display_name = "Disk"
    key          = "disk"
    script       = "coder stat disk --path $HOME"
    interval     = 60
    timeout      = 5
  }
}

# ── Developer-facing access note ────────────────────────────────────────────────
# Shown on the workspace page — any authenticated user can port-forward their own workspace, no admin creds needed.

resource "coder_metadata" "api_access" {
  count       = data.coder_workspace.me.start_count
  resource_id = kubernetes_pod.workspace[0].id

  item {
    key   = "Local API access"
    value = "coder port-forward ${data.coder_workspace.me.name} --tcp 8000:8000"
  }
}

# ── App shortcuts ──────────────────────────────────────────────────────────────

module "code_server" {
  source   = "registry.coder.com/coder/code-server/coder"
  version  = "1.5.2"
  agent_id = coder_agent.main.id
  folder   = local.repo_dir

  # No pre-installed extensions — open-vsx.org has been returning 403 to
  # this cluster's NAT gateway IP (confirmed live: the request reaches
  # open-vsx.org through Squid correctly, it's open-vsx.org itself
  # rejecting the IP), a pre-existing issue unrelated to this migration
  # that a failed extension install turns fatal for code-server's whole
  # install script. Users can install extensions manually if needed.
  extensions = []
  settings   = { "workbench.colorTheme" = "Default Dark Modern" }
}

# ── AI agent — Claude Code ───────────────────────────────────────────────────────
# enable_ai_gateway authenticates via the owner's Coder session token — no API key
# issued. Containment is now the Pod-wide NetworkPolicy + Squid proxy above, not a
# per-process wrapper — covers a plain terminal too, which Agent Firewall never did.
# allowedProviders doesn't stop /login from completing — confirmed live, a personal
# account can still sign in and gets stuck retrying until `claude auth logout`; the
# NetworkPolicy blocking the resulting traffic is the real backstop.
module "claude-code" {
  source   = "registry.coder.com/coder/claude-code/coder"
  version  = "5.5.2"
  agent_id = coder_agent.main.id
  workdir  = local.repo_dir

  install_claude_code = true
  enable_ai_gateway   = true
  # "managed_settings" always writes the gateway token to
  # /etc/claude-code/managed-settings.d via an unconditional `sudo` whenever
  # the AI Gateway is enabled — not just when allowedProviders is set — and
  # sudo always fails under gVisor's nosuid mount (same issue as our own
  # tmux install), leaving the agent stuck in start_error. Fall back to
  # "environment" (the module's own default) under gvisor instead: the
  # token lands in the workspace env, readable by its own owner either way,
  # and the NetworkPolicy + Squid proxy above remains the real backstop
  # against a personal-account login, same as the managed_settings path.
  authentication_config = data.coder_parameter.runtime.value == "gvisor" ? "environment" : "managed_settings"
  managed_settings = data.coder_parameter.runtime.value == "gvisor" ? null : {
    allowedProviders = ["customEndpoint"]
  }
}

resource "coder_app" "claude_code" {
  agent_id     = coder_agent.main.id
  slug         = "claude-code"
  display_name = "Claude Code"
  icon         = "/icon/claude.svg"
  share        = "owner"

  command = <<-EOT
    #!/usr/bin/env bash
    set -e
    export PATH="$HOME/.local/bin:$PATH"
    until command -v claude &>/dev/null; do
      sleep 1
    done
    cd "${local.repo_dir}"
    # The trust prompt is pre-accepted for this dir, not $HOME.
    exec tmux new-session -A -s claude-code claude
  EOT
}

# ── Workspace pod ──────────────────────────────────────────────────────────────
# target_state below skips the node-scale-up/image-pull wait, but the dashboard still
# can't show logs until the agent connects — don't restart during that gap, it cancels the build.

resource "kubernetes_pod" "workspace" {
  count = data.coder_workspace.me.start_count

  # "Pending" skips the node-scale-up/image-pull wait that default "Running" blocks on.
  target_state = ["Pending", "Running"]

  metadata {
    name      = "coder-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"
    namespace = kubernetes_namespace.workspace.metadata[0].name
    labels = {
      "app"                       = "coder-workspace"
      "coder.com/workspace-id"    = data.coder_workspace.me.id
      "coder.com/workspace-name"  = data.coder_workspace.me.name
      "coder.com/workspace-owner" = data.coder_workspace_owner.me.name
    }
    annotations = {
      "coder.com/workspace-id" = data.coder_workspace.me.id
    }
  }

  spec {
    security_context {
      run_as_user     = 1000
      run_as_non_root = true
      fs_group        = 1000
    }

    runtime_class_name = data.coder_parameter.runtime.value == "gvisor" ? "gvisor" : null

    # Only set when routed to a cluster with a tainted workspaces pool.
    node_selector = var.team_node_pool != "" ? {
      "coder.com/node-pool" = var.team_node_pool
    } : null

    dynamic "toleration" {
      for_each = var.team_node_pool != "" ? [var.team_node_pool] : []
      content {
        key      = "coder.com/node-pool"
        operator = "Equal"
        value    = toleration.value
        effect   = "NoSchedule"
      }
    }

    # Spreads different workspaces' pods across nodes, so one node loss doesn't take out many at once.
    affinity {
      pod_anti_affinity {
        preferred_during_scheduling_ignored_during_execution {
          weight = 1 # 1-100, relative priority vs. other preferred rules
          pod_affinity_term {
            topology_key = "kubernetes.io/hostname"
            label_selector {
              match_expressions {
                key      = "app"
                operator = "In"
                values   = ["coder-workspace"]
              }
            }
          }
        }
      }
    }

    # Prevents lateral movement via the K8s API from a compromised workspace.
    automount_service_account_token = false

    container {
      name    = "workspace"
      image   = "codercom/enterprise-base:ubuntu"
      command = ["/bin/bash", "-c", coder_agent.main.init_script]

      env {
        name  = "CODER_AGENT_TOKEN"
        value = coder_agent.main.token
      }

      dynamic "env" {
        for_each = local.proxy_env
        content {
          name  = env.key
          value = env.value
        }
      }

      resources {
        requests = {
          cpu    = local.size.cpu_req
          memory = local.size.mem_req
        }
        limits = {
          cpu    = local.size.cpu_lim
          memory = local.size.mem_lim
        }
      }

      volume_mount {
        mount_path = "/home/coder"
        name       = "home"
      }
    }

    # Docker-in-Docker sidecar — privileged, shares the pod network namespace, reachable at localhost:2375.
    container {
      name  = "dind"
      image = "docker:27-dind"

      security_context {
        privileged      = true
        run_as_user     = 0
        run_as_non_root = false
      }

      env {
        name  = "DOCKER_TLS_CERTDIR"
        value = ""
      }

      # dockerd's own base-image pulls need the proxy too — it's a separate
      # container from "workspace", so it doesn't inherit that one's env.
      dynamic "env" {
        for_each = local.proxy_env
        content {
          name  = env.key
          value = env.value
        }
      }

      args = ["--host=tcp://0.0.0.0:2375"]

      resources {
        requests = {
          cpu    = "250m"
          memory = "512Mi"
        }
        limits = {
          cpu    = "1"
          memory = "1Gi"
        }
      }

      volume_mount {
        mount_path = "/var/lib/docker"
        name       = "docker-lib"
      }
    }

    volume {
      name = "home"
      persistent_volume_claim {
        claim_name = kubernetes_persistent_volume_claim.home.metadata[0].name
      }
    }

    # Not persisted — dind's storage rebuilds via docker build on restart.
    volume {
      name = "docker-lib"
      empty_dir {}
    }
  }
}
