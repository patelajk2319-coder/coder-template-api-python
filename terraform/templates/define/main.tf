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

# Set via coderd_template's versions[].tf_vars in
# terraform/templates/register/main.tf, per pushed template version —
# not a coder_parameter, since this isn't a
# user-facing choice. Empty means "the default/built-in provisioner" (no
# node-pool taints exist there to target); non-empty names a labeled,
# tainted node pool this workspace must schedule onto instead, for template
# versions routed to an external provisioner whose cluster has one.
variable "team_node_pool" {
  type    = string
  default = ""
}

# ── Workspace parameters ───────────────────────────────────────────────────────

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

# Each developer authorizes their own GitHub identity once via the dashboard —
# no shared PAT baked into the template. Requires CODER_EXTERNAL_AUTH_0_ID=github
# configured on the control plane.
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
# Docker image pulls from inside the dind sidecar (registry auth + layer
# blobs) go over 443 same as any other HTTPS traffic — no separate rule needed.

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
      # 10Gi was too tight in practice — real usage has hit 47-50GB on
      # comparable workspaces. resources_monitoring below gives an early
      # warning at 90%; this just sets the ceiling that warning has room
      # under.
      requests = { storage = "50Gi" }
    }
  }

  wait_until_bound = false
}

# ── Coder workspace agent ──────────────────────────────────────────────────────

resource "coder_agent" "main" {
  arch = "amd64"
  os   = "linux"

  # Alerts in the Coder dashboard at 90% disk usage — distinct from the
  # "Disk" metadata block below, which is just a display value with no
  # threshold. PVC fills are the #1 cause of silent workspace failures.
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
    # Same mechanism as the coder-login module — lets the agent-firewall
    # wrapper's `coder-no-caps` binary authenticate to submit audit logs,
    # without a separate `coder login` step.
    CODER_SESSION_TOKEN = data.coder_workspace_owner.me.session_token
    CODER_URL           = data.coder_workspace.me.access_url
  }

  # Blocking: agent doesn't report ready until startup script exits.
  startup_script_behavior = "blocking"

  startup_script = <<-EOT
    #!/bin/bash
    set -e

    # Tools install into $HOME/.local/bin on the PVC — first boot installs, restarts skip.
    # $HOME/.venv/bin takes priority so task run's bare `uvicorn` resolves there,
    # not the base image's externally-managed system Python.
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

    # ── tmux (keeps the Claude Code app's session alive across browser
    # disconnects) — not in codercom/enterprise-base:ubuntu by default.
    if ! command -v tmux &>/dev/null; then
      sudo apt-get update -qq && sudo apt-get install -y -qq tmux
    fi

    # ── Clone (or update) repository ───────────────────────────────────────────
    # $HOME is a persistent PVC — on a restart this directory already exists
    # from a previous boot, so pull the latest instead of only cloning once.
    REPO_DIR="${local.repo_dir}"
    if [[ ! -d "$REPO_DIR" ]]; then
      git clone --depth=1 "${data.coder_parameter.repo_url.value}" "$REPO_DIR"
    else
      git -C "$REPO_DIR" pull --ff-only \
        || echo "[warn] $REPO_DIR has local changes — skipped pulling latest"
    fi

    # ── Python venv — mirrors a developer's own laptop setup, so task run's
    # bare `uvicorn --reload` works the same as it would outside a workspace.
    # $HOME is a persistent PVC — venv survives restarts, only created once;
    # pip install re-runs every boot (cheap no-op) to pick up requirements.txt changes.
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
# Shown directly on the workspace page in the dashboard. Developers should
# never need this repo, its .env, or admin credentials just to reach their own
# workspace's API from a local tool — `coder port-forward` works for any
# authenticated Coder user against workspaces they own.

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
# AI Gateway auth: enable_ai_gateway routes Claude Code through coderd's AI
# Bridge using the workspace owner's own Coder session token — no Anthropic
# API key is ever issued to the workspace.
#
# allowedProviders=["customEndpoint"] (written into managed-settings.json,
# Claude Code's own highest-precedence, user-unoverridable config — not a
# network control) is the actual fix for /login: Agent Firewall only wraps
# this app's own launch command, so a plain terminal (coder ssh, code-server)
# has full network access to console.anthropic.com/claude.ai regardless —
# confirmed live. allowedProviders makes Claude Code itself refuse to
# authenticate via claude.ai/Console OAuth even when the network path is
# open, while every other kind of traffic (pip, git, docker, ...) stays
# completely unaffected. authentication_config="managed_settings" is
# required alongside it: the docs require the gateway's ANTHROPIC_BASE_URL
# to be pinned in the *same* managed-settings env block, not left as a
# plain shell env var, for "customEndpoint" to count as satisfied.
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

# Agent Firewall is default-deny — only domains listed below are reachable
# from inside the Claude Code process tree; everything else (e.g. an
# exfiltration attempt) is blocked and shows up as decision=deny in audit
# logs. Scoped to what this template's agent actually needs, not the
# module's full upstream allowlist.
#
# jail_type=nsjail (the module's default) — tried landjail first since it
# needs no added container privileges, but its network restrictions require
# Landlock ABI v4 (kernel 6.7+); the EKS-optimized AL2023 AMI's 6.1 kernel
# only has ABI v2. nsjail self-escalates via sudo/setpriv instead, needing
# the NET_ADMIN/SYS_ADMIN capabilities granted on the "workspace" container
# below (confirmed live: it fails with "setpriv: apply capabilities:
# Operation not permitted" without them).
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
    # The trust/onboarding prompt is pre-accepted for this directory (the
    # claude-code module's workdir) in ~/.claude.json — launching from
    # anywhere else (e.g. the tmux session's default $HOME) would hit it.
    exec tmux new-session -A -s claude-code \
      '"${module.agent-firewall.agent_firewall_wrapper_path}" --config="${module.agent-firewall.agent_firewall_config_path}" -- claude'
  EOT
}

# ── Workspace pod ──────────────────────────────────────────────────────────────
# The build itself no longer waits through node scale-up/image pull (see
# target_state below) — but Coder's dashboard still can't stream logs until
# the agent inside this pod actually starts, so a cold node still shows as
# "running, agent not connected" with no progress for a bit. Restarting
# during that gap does not speed anything up; it cancels the in-flight build.

resource "kubernetes_pod" "workspace" {
  count = data.coder_workspace.me.start_count

  # Default target_state=["Running"] blocks the build through node scale-up
  # and image pull with zero log output. "Pending" covers both — returning
  # there instead skips the wait without giving up direct-delete semantics.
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

    # Only set when routed to a cluster with a tainted workspaces node pool
    # — see var.team_node_pool. Left unset, the pod schedules anywhere the
    # default/built-in provisioner's cluster allows, same as before.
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

    # Each workspace is its own standalone pod, not a Deployment replica —
    # this spreads *different* workspaces' pods across nodes in the pool,
    # so one node loss doesn't take out many developers' workspaces at once.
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

      # Agent Firewall's nsjail backend self-escalates via sudo/setpriv to
      # acquire these, rather than running the container privileged (unlike
      # the dind sidecar). landjail (no escalation needed) isn't an option
      # here: its network restrictions need Landlock ABI v4 (kernel 6.7+),
      # the EKS-optimized AL2023 AMI's 6.1 kernel only has ABI v2.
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

    # Docker-in-Docker sidecar — privileged, root, shares the pod network
    # namespace so the workspace container reaches it over localhost:2375.
    # Scoped to this one pod, still bound by the namespace's egress
    # NetworkPolicy above.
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

    # Not persisted across restarts — dind's storage is rebuilt via `docker build`
    # in the startup script, so there's no need to burn a PVC on it.
    volume {
      name = "docker-lib"
      empty_dir {}
    }
  }
}
