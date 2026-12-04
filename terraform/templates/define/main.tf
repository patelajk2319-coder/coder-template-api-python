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

  # Agent Firewall's config needs the bare host, not the full access URL.
  coder_domain = regex("^https?://([^/:]+)", data.coder_workspace.me.access_url)[0]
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

# ── Network policy — egress allowlist ─────────────────────────────────────────
# dind's registry pulls go over 443 too — no separate rule needed.

resource "kubernetes_network_policy" "workspace_egress" {
  metadata {
    name      = "workspace-egress"
    namespace = kubernetes_namespace.workspace.metadata[0].name
  }

  spec {
    pod_selector {}
    policy_types = ["Egress"]

    egress {
      ports {
        port     = "53"
        protocol = "UDP"
      }
    }

    egress {
      ports {
        port     = "443"
        protocol = "TCP"
      }
    }

    egress {
      ports {
        port     = "80"
        protocol = "TCP"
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
    # Lets the agent-firewall wrapper authenticate to submit audit logs (same mechanism as coder-login).
    CODER_SESSION_TOKEN = data.coder_workspace_owner.me.session_token
    CODER_URL           = data.coder_workspace.me.access_url
  }

  # Blocking: agent doesn't report ready until startup script exits.
  startup_script_behavior = "blocking"

  startup_script = <<-EOT
    #!/bin/bash
    set -e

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
    if ! command -v tmux &>/dev/null; then
      sudo apt-get update -qq && sudo apt-get install -y -qq tmux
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

  extensions = ["ms-python.python", "ms-azuretools.vscode-docker"]
  settings   = { "workbench.colorTheme" = "Default Dark Modern" }
}

# ── AI agent — Claude Code behind Agent Firewall ────────────────────────────────
# enable_ai_gateway authenticates via the owner's Coder session token — no API key issued.
# allowedProviders doesn't stop /login from completing — confirmed live, a personal
# account can still sign in and gets stuck retrying (Agent Firewall blocks the
# resulting traffic, but the session is unusable until `claude auth logout`).
# forceLoginOrgUUID looked like a fix but isn't: it's an Anthropic Enterprise Admin
# Console control and conflicts with a bearer-token env-based customEndpoint setup —
# confirmed live, it refuses the normal session outright ("cannot be checked against
# that policy"). No config-level fix exists; Agent Firewall blocking the resulting
# traffic is the real backstop here.
module "claude-code" {
  source   = "registry.coder.com/coder/claude-code/coder"
  version  = "5.5.2"
  agent_id = coder_agent.main.id
  workdir  = local.repo_dir

  install_claude_code   = true
  enable_ai_gateway     = true
  authentication_config = "managed_settings"
  managed_settings = {
    allowedProviders = ["customEndpoint"]
  }
}

# Default-deny — anything not listed below (e.g. an exfil attempt) is blocked and
# logged as decision=deny. jail_type=nsjail: landjail needs Landlock ABI v4 (kernel
# 6.7+), unavailable on this AMI's 6.1 kernel.
module "agent-firewall" {
  source   = "registry.coder.com/coder/agent-firewall/coder"
  version  = "0.0.4"
  agent_id = coder_agent.main.id

  agent_firewall_config = <<-YAML
    allowlist:
      - domain=${local.coder_domain}
      - domain=github.com
      - domain=www.github.com
      - domain=api.github.com
      - domain=raw.githubusercontent.com
      - domain=codeload.github.com
      - domain=objects.githubusercontent.com
      - domain=registry-1.docker.io
      - domain=auth.docker.io
      - domain=index.docker.io
      - domain=production.cloudflare.docker.com
      - domain=pypi.org
      - domain=files.pythonhosted.org
    jail_type: nsjail
    log_dir: /tmp/agent_firewall_logs
    log_level: warn
    proxy_port: 8087
  YAML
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
    # Module install scripts run async at boot — wait for both before exec.
    until [ -x "${module.agent-firewall.agent_firewall_wrapper_path}" ] && command -v claude &>/dev/null; do
      sleep 1
    done
    cd "${local.repo_dir}"
    # The trust prompt is pre-accepted for this dir, not $HOME.
    exec tmux new-session -A -s claude-code \
      '"${module.agent-firewall.agent_firewall_wrapper_path}" --config="${module.agent-firewall.agent_firewall_config_path}" -- claude'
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

      # nsjail self-escalates via sudo/setpriv using these — not full privileged like dind.
      security_context {
        capabilities {
          add = ["NET_ADMIN", "SYS_ADMIN"]
        }
      }

      env {
        name  = "CODER_AGENT_TOKEN"
        value = coder_agent.main.token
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
