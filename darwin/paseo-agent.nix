#
#  The read-only Paseo *investigation* agent — a SECOND, hidden macOS user that
#  runs its own Paseo daemon and drives Claude Code with a locked-down profile.
#  Enabled on macbook-m1 ONLY (see machines/macbook-m1.nix; pacesetter imports
#  macbook-m1 and force-disables it).
#
#  Design: an alert fires -> the self-hosted Paseo Hub dispatches an
#  investigation to this daemon -> it SSHes/queries the fleet read-only and, at
#  most, opens one PR per repo. It must never mutate a live system and never
#  push to a default branch. Enforcement here is defence-in-depth (a dedicated
#  unprivileged user, no admin home access, a scoped Claude settings file); the
#  hard guarantees come from the read-only logins (ansible/nixos PRs), the
#  protect-<branch> rulesets and each repo's Octo STS trust policy.
#
#  Secrets never live in the Nix store (world-readable). The agent's SSH private
#  key, its env file (CLAUDE_CODE_OAUTH_TOKEN), its kubeconfig and the bot's
#  git identity (github-bot username/email) are rendered from the `paseo-agent`
#  1Password vault by op-secrets (darwin/op-secrets.nix) at every `make
#  switch`; the templates in ./paseo-agent/*.tpl hold only op:// references.
#
#  No GitHub secret is stored anywhere. git and gh get 1-hour, single-repo
#  tokens from Octo STS (octo-sts.dev) through ./paseo-agent/sereno-token.sh:
#  it creates a 10-minute token for vega's ServiceAccount paseo/sereno (no
#  rights in the cluster; the agent may create tokens for it only) and
#  exchanges it. Each repo's .github/chainguard/sereno.sts.yaml limits the
#  token to contents + pull requests (no workflows, no administration), and
#  only for k8s-config, nixos-config, ansible and infrastructure. git uses it
#  as its credential helper; `gh` on the agent's PATH is a wrapper
#  (./paseo-agent/gh-wrapper.sh) that sets GH_TOKEN per invocation.
#
#  The Hub admin/enroll keys and the atni (Hetzner VM) read-only token live in
#  a second vault, `paseo-agent-admin`, that the Mac's service account can't
#  read; only the `paseo-agent-setup` script (./paseo-agent/setup.sh) uses
#  them. The Hub dispatch key lives in the cluster's vault `vega` (External
#  Secrets syncs it to Secret paseo/paseo-hub-api-key); the service account
#  can't read that either. Rotation = change the value in 1Password + `make
#  switch` (for the dispatch key: `paseo-agent-setup secrets`, or wait for the
#  hourly refresh).
#
{ config, lib, pkgs, user, ... }:

let
  agentUser = "paseo-agent";
  agentHome = "/Users/${agentUser}";
  agentUid = 2001;
  agentGid = 2001;
  envFile = "${agentHome}/.paseo/env";
  paseoBin = "/Applications/Paseo.app/Contents/Resources/bin/paseo";

  # The launchd job: load the rendered env file (if present) into the
  # environment, then exec the daemon. With CLAUDE_CODE_OAUTH_TOKEN set, the
  # Claude processes it spawns use that token instead of the login Keychain.
  daemonWrapper = pkgs.writeShellScript "paseo-agent-daemon" ''
    set -a
    [ -r ${envFile} ] && . ${envFile}
    set +a
    exec ${paseoBin} daemon run --home ${agentHome}/.paseo
  '';

  # Interactive/one-off setup steps (1Password items, GitHub rulesets, Hub
  # enrollment, verification). Uses the Homebrew `op` on PATH, deliberately
  # not pkgs._1password-cli (signed binary with desktop-app unlock). git is
  # for deploy-trigger's fresh clone of k8s-config, yq-go for verify's
  # trust-policy check. gh here is the real gh, run as mattias with his own
  # login.
  setupScript = pkgs.writeShellApplication {
    name = "paseo-agent-setup";
    runtimeInputs = with pkgs; [
      gh jq yq-go kubectl fluxcd openssh coreutils gnused curl prometheus-alertmanager git diffutils
    ];
    text = builtins.readFile ./paseo-agent/setup.sh;
  };

  # GitHub tokens from Octo STS for the agent's repos (see the header). Used by
  # git as a credential helper and by the gh wrapper, by store path; it is not
  # on the agent's PATH.
  serenoToken = pkgs.writeShellApplication {
    name = "sereno-token";
    runtimeInputs = with pkgs; [ kubectl curl jq coreutils ];
    text = builtins.readFile ./paseo-agent/sereno-token.sh;
  };

  # The agent's `gh`: the real one with a per-repo GH_TOKEN from sereno-token.
  ghWrapper = pkgs.writeShellApplication {
    name = "gh";
    runtimeInputs = [ pkgs.git ];
    text = builtins.replaceStrings
      [ "@realGh@" "@serenoToken@" ]
      [ "${pkgs.gh}/bin/gh" "${serenoToken}/bin/sereno-token" ]
      (builtins.readFile ./paseo-agent/gh-wrapper.sh);
  };

  # Repos the agent works on, cloned into ~/ops at activation (see step 2b).
  # sereno-token and gh-wrapper.sh carry the same list.
  agentRepos = [ "k8s-config" "nixos-config" "ansible" "infrastructure" ];

  # Seed ~/.paseo/config.json if absent, else surgically rewrite ONLY
  # daemon.listen — same approach and reasoning as darwin/paseo.nix (Paseo owns
  # that file at runtime; shell heredocs don't survive Nix '' indent stripping,
  # so the logic is a writeText python script run as the agent via sudo -u).
  setListen = pkgs.writeText "paseo-agent-set-listen.py" ''
    import json, os, sys
    path, want = sys.argv[1], sys.argv[2]
    os.makedirs(os.path.dirname(path), exist_ok=True)
    if os.path.exists(path):
        try:
            with open(path) as f:
                cfg = json.load(f)
        except (ValueError, OSError) as e:
            print("paseo-agent: %s unreadable (%s); leaving it alone" % (path, e))
            sys.exit(0)
    else:
        cfg = {}
    daemon = cfg.setdefault("daemon", {})
    cur = daemon.get("listen", "")
    if cur != want:
        daemon["listen"] = want
        with open(path, "w") as f:
            json.dump(cfg, f, indent=2)
        print("paseo-agent: set daemon.listen to %s (was %r)" % (want, cur))
  '';
in
{
  options.paseoAgent.enable =
    lib.mkEnableOption "the read-only Paseo investigation agent user and daemon";

  config = lib.mkIf config.paseoAgent.enable {

    # --- 1. The dedicated user + group ---------------------------------------
    # nix-darwin only touches users/groups it is told it owns (knownUsers /
    # knownGroups) and needs fixed ids for them. programs.zsh.enable defaults
    # true on darwin, so shell = pkgs.zsh satisfies the shell-program check.
    users.knownGroups = [ agentUser ];
    users.groups.paseo-agent.gid = agentGid;

    users.knownUsers = [ agentUser ];
    users.users.paseo-agent = {
      uid = agentUid;
      gid = agentGid;
      home = agentHome;
      shell = pkgs.zsh;
      isHidden = true;
      createHome = true;
      description = "Paseo investigation agent (read-only)";
    };

    # --- 1b. The agent's credentials, rendered from 1Password ----------------
    # darwin/op-secrets.nix renders these (as the agent, from root-run
    # `op inject`) at the START of postActivation, before the steps below.
    # Needs /etc/op/token (`paseo-agent-setup init`); until then each switch
    # warns and keeps whatever was there.
    opSecrets = {
      paseo-agent-ssh = {
        template = ./paseo-agent/ssh-key.tpl;
        path = "${agentHome}/.ssh/id_ed25519";
        owner = agentUser;
      };
      paseo-agent-env = {
        template = ./paseo-agent/env.tpl;
        path = envFile;
        owner = agentUser;
      };
      paseo-agent-kubeconfig = {
        template = ./paseo-agent/kubeconfig.tpl;
        path = "${agentHome}/.kube/config";
        owner = agentUser;
      };
      paseo-agent-git-identity = {
        template = ./paseo-agent/git-identity.tpl;
        path = "${agentHome}/.config/git/identity";
        owner = agentUser;
      };
    };

    # The setup script — macbook-m1 only, because it lives inside this mkIf.
    environment.systemPackages = [ setupScript ];

    # --- 1c. pty isolation for everything run AS the agent -------------------
    # paseo-agent-setup and activation run agent-controlled code (its
    # ~/.ssh/config ProxyCommand, a kubectl exec plugin in its kubeconfig,
    # anything under its home) via `sudo -u paseo-agent`. use_pty gives each
    # such command its own pseudo-terminal, so it can't push keystrokes into
    # the calling terminal (TIOCSTI). Rendered by nix-darwin to
    # /etc/sudoers.d/10-nix-darwin-extra-config.
    security.sudo.extraConfig = ''
      Defaults>${agentUser} use_pty
    '';

    # --- 2. Lock the admin home + wire the agent's daemon --------------------
    # postActivation runs last (after user creation), as root. We: create the
    # agent's launchd log dir (launchd won't mkdir -p the parents), point its
    # Paseo daemon at this Mac's Tailscale IP on port 6768 (mattias's own daemon
    # owns 6767), restart the daemon if its rendered env changed, clone the
    # agent's repos, and finally chmod 700 the admin home so the agent can't
    # read mattias's kubeconfig / ssh keys.
    system.activationScripts.postActivation.text = lib.mkAfter ''
      # Agent-owned launchd log directory.
      sudo -u ${agentUser} /bin/mkdir -p "${agentHome}/Library/Logs"

      # Bind the agent's Paseo daemon to this Mac's Tailscale IP, port 6768.
      PASEO_AGENT_CFG="${agentHome}/.paseo/config.json"
      TS_BIN=""
      for c in /usr/local/bin/tailscale /Applications/Tailscale.app/Contents/MacOS/Tailscale; do
        [ -x "$c" ] && TS_BIN="$c" && break
      done
      if [ -z "$TS_BIN" ]; then
        echo "paseo-agent: tailscale CLI not found; leaving $PASEO_AGENT_CFG alone"
      else
        TS_IP="$("$TS_BIN" ip -4 2>/dev/null | /usr/bin/head -n1)"
        if [ -z "$TS_IP" ]; then
          echo "paseo-agent: could not resolve Tailscale IP; leaving $PASEO_AGENT_CFG alone"
        else
          sudo -u ${agentUser} ${pkgs.python3}/bin/python3 ${setListen} "$PASEO_AGENT_CFG" "$TS_IP:6768"
        fi
      fi

      # ~/.paseo/env is agent-controlled: only read it (as the agent) when it's
      # a regular file and not a symlink, and bound every read with a timeout
      # so a swapped-in FIFO can't hang activation.
      PASEO_AGENT_ENV_OK=""
      if ${pkgs.coreutils}/bin/timeout 10 sudo -u ${agentUser} \
           /bin/sh -c '[ -f "$1" ] && [ ! -L "$1" ]' sh ${envFile}; then
        PASEO_AGENT_ENV_OK=1
      fi

      # Restart the agent daemon when its rendered env changed (first render or
      # a rotation): launchd (re)started it earlier in activation, before
      # op-secrets ran, and it only reads the env file at start. The
      # last-seen checksum is kept root-only.
      PASEO_AGENT_ENV_SUM=""
      if [ -n "$PASEO_AGENT_ENV_OK" ]; then
        PASEO_AGENT_ENV_SUM="$(${pkgs.coreutils}/bin/timeout 10 sudo -u ${agentUser} ${pkgs.coreutils}/bin/sha256sum ${envFile} 2>/dev/null | ${pkgs.coreutils}/bin/cut -d' ' -f1 || true)"
      fi
      if [ -n "$PASEO_AGENT_ENV_SUM" ] \
         && [ "$(${pkgs.coreutils}/bin/cat /var/db/paseo-agent-env.sha256 2>/dev/null || true)" != "$PASEO_AGENT_ENV_SUM" ]; then
        if /bin/launchctl kickstart -k system/dev.paseo.agent; then
          (umask 077; echo "$PASEO_AGENT_ENV_SUM" > /var/db/paseo-agent-env.sha256)
          echo "paseo-agent: env changed; restarted system/dev.paseo.agent"
        else
          echo "paseo-agent: WARNING env changed but restarting system/dev.paseo.agent failed" >&2
        fi
      fi
      unset PASEO_AGENT_ENV_SUM PASEO_AGENT_ENV_OK

      # --- 2b. Clone the agent's repos (once) ---------------------------------
      # As the agent, with sereno-token as git's only credential helper, given
      # on the command line so this works before home-manager's gitconfig
      # exists. sereno-token needs the agent's kubeconfig (rendered by
      # op-secrets at the start of postActivation); it's agent-controlled, so
      # it's checked as the agent, as a regular non-symlink file, with a
      # timeout. GIT_TERMINAL_PROMPT=0: with use_pty, a failed helper would
      # otherwise make git prompt on this terminal. A repo that can't be
      # cloned yet warns; a later switch retries.
      sudo -u ${agentUser} /bin/mkdir -p "${agentHome}/ops/worktrees"
      PASEO_AGENT_KUBE_OK=""
      if ${pkgs.coreutils}/bin/timeout 10 sudo -u ${agentUser} \
           /bin/sh -c '[ -f "$1" ] && [ ! -L "$1" ]' sh ${agentHome}/.kube/config; then
        PASEO_AGENT_KUBE_OK=1
      fi
      if [ -z "$PASEO_AGENT_KUBE_OK" ]; then
        echo "paseo-agent: no kubeconfig yet (paseo-agent-setup kubeconfig); skipping repo clones"
      else
        for repo in ${lib.concatStringsSep " " agentRepos}; do
          if [ -d "${agentHome}/ops/$repo/.git" ]; then continue; fi
          if ${pkgs.coreutils}/bin/timeout 300 sudo -u ${agentUser} -H \
               /usr/bin/env PATH="${pkgs.git}/bin:/usr/bin:/bin" GIT_TERMINAL_PROMPT=0 \
               ${pkgs.git}/bin/git -c credential.helper= \
                 -c 'credential.helper=!${serenoToken}/bin/sereno-token git-credential' \
                 -c credential.useHttpPath=true \
                 clone "https://github.com/MattiasGees/$repo" "${agentHome}/ops/$repo" </dev/null; then
            echo "paseo-agent: cloned MattiasGees/$repo into ${agentHome}/ops/$repo"
          else
            echo "paseo-agent: WARNING could not clone MattiasGees/$repo (Octo STS app installed on the repo and its .github/chainguard/sereno.sts.yaml merged?); a later switch retries" >&2
          fi
        done
      fi
      unset PASEO_AGENT_KUBE_OK

      # Make the admin home private to mattias (hides kubeconfig / ssh keys from
      # the new unprivileged user).
      chmod 700 /Users/${user}
    '';

    # --- 3. The Paseo daemon under launchd, running as the agent -------------
    # The daemon reads daemon.listen from ${agentHome}/.paseo/config.json (seeded
    # above). The bundled binary comes from the Paseo.app cask in
    # darwin/configuration.nix. The command is a wrapper that first loads the
    # op-secrets-rendered env file (CLAUDE_CODE_OAUTH_TOKEN).
    launchd.daemons.paseo-agent = {
      serviceConfig = {
        Label = "dev.paseo.agent";
        UserName = agentUser;
        KeepAlive = true;
        RunAtLoad = true;
        StandardOutPath = "${agentHome}/Library/Logs/paseo-agent.log";
        StandardErrorPath = "${agentHome}/Library/Logs/paseo-agent.err.log";
      };
      command = "${daemonWrapper}";
      # A launchd daemon has no login shell, so it sees only this literal PATH.
      # home-manager useUserPackages = true installs home.packages to
      # /etc/profiles/per-user/<user>/bin (NOT ~/.nix-profile/bin), so that must
      # come first or the claude processes the daemon spawns can't find
      # kubectl/gh/jq/yq-go/kustomize/promtool/ansible. /opt/homebrew/bin stays
      # for the `claude` CLI (Homebrew cask).
      path = [
        "/etc/profiles/per-user/${agentUser}/bin"
        "/run/current-system/sw/bin"
        "/opt/homebrew/bin"
        "/usr/bin"
        "/bin"
        "/usr/sbin"
      ];
      environment = {
        HOME = agentHome;
        PASEO_HOME = "${agentHome}/.paseo";
      };
    };

    # --- 4. The agent's home-manager profile ---------------------------------
    home-manager.users.paseo-agent = { pkgs, ... }: {
      home.stateVersion = "23.05";
      home.homeDirectory = agentHome;

      # Read-only investigation toolkit. prometheus.cli provides promtool.
      # `gh` is the Octo STS wrapper (ghWrapper); the real gh is deliberately
      # not on the agent's PATH.
      home.packages = with pkgs; [
        kubectl ghWrapper git jq yq-go curl kustomize prometheus.cli ansible python3
      ];

      # Bot git identity: user.name/user.email live in ~/.config/git/identity,
      # rendered from 1Password (github-bot/username, github-bot/email) by
      # op-secrets, so nothing identifying sits in the world-readable store.
      # GitHub HTTPS auth: sereno-token answers git's credential requests with
      # a 1-hour Octo STS token for that one repo (useHttpPath sends the repo
      # path); it stays silent for any other repo or host. The empty helper
      # first resets any inherited helper.
      programs.git = {
        enable = true;
        settings = {
          init.defaultBranch = "main";
          credential."https://github.com" = {
            helper = [
              ""
              "!${serenoToken}/bin/sereno-token git-credential"
            ];
            useHttpPath = true;
          };
        };
        includes = [ { path = "${agentHome}/.config/git/identity"; } ];
      };

      # Interactive shells (`sudo -iu paseo-agent`) load the same env file as
      # the daemon, so claude works when testing by hand.
      programs.zsh = {
        enable = true;
        initContent = ''
          [ -r ~/.paseo/env ] && { set -a; . ~/.paseo/env; set +a; }
        '';
      };

      # SSH to the read-only fleet logins. This repo's pinned home-manager uses
      # the new programs.ssh.settings schema (capitalised ssh_config directives;
      # matchBlocks is a deprecated alias), mirroring modules/shell/ssh.nix, so
      # per-host blocks go under settings.<alias>. The private key
      # ~/.ssh/id_ed25519 is rendered from 1Password (ssh-key/private_key) by
      # op-secrets.
      programs.ssh = {
        enable = true;
        enableDefaultConfig = false;
        settings =
          let
            common = {
              User = agentUser;
              IdentityFile = "~/.ssh/id_ed25519";
              IdentitiesOnly = true;
              BatchMode = "yes";
              StrictHostKeyChecking = "accept-new";
            };
          in
          {
            # vega has no host-level Tailscale: its LAN address, reached over
            # the tailnet via pi1's subnet route (192.168.1.0/24).
            "vega" = common // { HostName = "192.168.1.85"; };
            "polaris" = common // { HostName = "polaris.orca-lionfish.ts.net"; };
            "pi1" = common // { HostName = "pi1.orca-lionfish.ts.net"; };
            "atni" = common // { HostName = "atni.orca-lionfish.ts.net"; };
            "seedbox" = common // { HostName = "100.101.146.28"; };
          };
      };

      home.sessionVariables = {
        KUBECONFIG = "${agentHome}/.kube/config";
      };

      # Claude Code settings for the agent, in Claude Code rule syntax.
      # NOTE: Claude Code may rewrite ~/.claude/settings.json at runtime, so this
      # file is a STARTING posture, not a durable sandbox — durable enforcement
      # is a known open item. We deliberately do NOT ship a machine-global
      # managed-settings file, because that would also bind mattias's own Claude.
      # Prefix-matched Bash rules also can't fully express "HTTP GET only" or a
      # port on a Tailscale IP; the real read-only guarantees come from the
      # unprivileged logins and remote branch protection (see ops/CLAUDE.md).
      # The curl/git deny rules below are a porous speed-bump, not a boundary
      # (curl flag order, shell tricks, alternative clients all evade prefix
      # matching); the durable control — a network egress allowlist for this
      # user — is a documented later item.
      home.file.".claude/settings.json".text = builtins.toJSON {
        disableClaudeAiConnectors = true;
        enabledPlugins = { };
        permissions = {
          allow = [
            # Read-only kubectl.
            "Bash(kubectl get:*)"
            "Bash(kubectl describe:*)"
            "Bash(kubectl logs:*)"
            "Bash(kubectl top:*)"
            "Bash(kubectl events:*)"
            "Bash(kubectl explain:*)"
            "Bash(kubectl api-resources:*)"
            "Bash(kubectl version:*)"
            "Bash(kubectl cluster-info:*)"
            "Bash(kubectl config get-contexts:*)"
            "Bash(kubectl config current-context:*)"
            "Bash(kubectl config view:*)"
            # Read-only fleet logins (ssh <host> <cmd>).
            "Bash(ssh vega:*)"
            "Bash(ssh polaris:*)"
            "Bash(ssh pi1:*)"
            "Bash(ssh atni:*)"
            "Bash(ssh seedbox:*)"
            # Prometheus read-only API (GET; -s-prefixed consistently).
            "Bash(curl -s https://prometheus.k8s.mattiasgees.be:*)"
            "Bash(curl -s https://grafana.k8s.mattiasgees.be:*)"
            # Alertmanager: read PATHS only, never the whole host — a host-wide
            # allow would let a silence POST ride in on top of it.
            "Bash(curl -s https://alertmanager.k8s.mattiasgees.be/api/v2/alerts:*)"
            "Bash(curl -s https://alertmanager.k8s.mattiasgees.be/api/v2/status:*)"
            # Git, gh (read + PR open), build/verify tools.
            "Bash(git:*)"
            "Bash(gh pr create:*)"
            "Bash(gh pr view:*)"
            "Bash(gh pr list:*)"
            "Bash(gh pr diff:*)"
            "Bash(gh pr status:*)"
            "Bash(kustomize build:*)"
            "Bash(promtool:*)"
            "Bash(jq:*)"
            "Bash(terraform fmt:*)"
            "Bash(terraform validate:*)"
            "Bash(ansible-playbook --syntax-check:*)"
            # Writes confined to the agent's working tree.
            "Read(//Users/paseo-agent/**)"
            "Edit(//Users/paseo-agent/ops/**)"
            "Write(//Users/paseo-agent/ops/**)"
            # Runbook references.
            "WebFetch(domain:runbooks.prometheus-operator.dev)"
          ];
          deny = [
            # Speed-bump against pushing to a default branch or using
            # `git -c <cfg>=<exec>` for arbitrary exec. NOT a boundary: the agent
            # must still push its own agent/<name> branch (plain `git push` is
            # allowed) so `gh pr create` can open the PR. A refspec like
            # `git push origin HEAD:main` evades these prefixes — the
            # protect-<branch> ruleset on each repo (paseo-agent-setup github)
            # is the real control.
            "Bash(git -c:*)"
            "Bash(git push origin main:*)"
            "Bash(git push origin master:*)"
            "Bash(git push origin mattias:*)"
            "Bash(git push --force:*)"
            "Bash(git push -f:*)"
            # No privileged / state-changing gh. The agent never approves or
            # merges anything.
            "Bash(gh pr merge:*)"
            "Bash(gh pr review:*)"
            "Bash(gh api:*)"
            "Bash(gh repo:*)"
            "Bash(gh gist:*)"
            "Bash(gh workflow:*)"
            "Bash(gh run:*)"
            # Terraform is CI-only for this agent (plan included).
            "Bash(terraform plan:*)"
            "Bash(terraform apply:*)"
            "Bash(terraform destroy:*)"
            "Bash(terraform import:*)"
            "Bash(terraform state:*)"
            # GitHub tokens only through git and gh: no minting them by hand.
            # A speed bump like the rest (a copy of the commands evades it);
            # the real limit is each repo's .github/chainguard/sereno.sts.yaml
            # and the agent's token-only RBAC on vega.
            "Bash(kubectl create token:*)"
            "Bash(sereno-token:*)"
            "Bash(${serenoToken}/bin/sereno-token:*)"
            # The Paseo CLI and both daemon ports are off-limits.
            "Bash(paseo:*)"
            "Bash(curl http://localhost:6767:*)"
            "Bash(curl http://localhost:6768:*)"
            "Bash(curl http://127.0.0.1:6767:*)"
            "Bash(curl http://127.0.0.1:6768:*)"
            # No mutating HTTP (covers Alertmanager silences and any seedbox
            # write): deny every curl flag that sets a method or sends a body.
            "Bash(curl -X:*)"
            "Bash(curl -XPOST:*)"
            "Bash(curl -X POST:*)"
            "Bash(curl -X PUT:*)"
            "Bash(curl -X DELETE:*)"
            "Bash(curl -X PATCH:*)"
            "Bash(curl --request:*)"
            "Bash(curl -d:*)"
            "Bash(curl --data:*)"
            "Bash(curl --data-raw:*)"
            "Bash(curl --data-binary:*)"
            "Bash(curl -F:*)"
            "Bash(curl --form:*)"
            "Bash(curl -T:*)"
            "Bash(curl --upload-file:*)"
            "Bash(amtool:*)"
            # No web search.
            "WebSearch"
            # No reading the admin's home or system secret stores.
            "Read(//Users/mattias/**)"
            "Read(//Users/Shared/**)"
            "Read(//etc/**)"
            "Read(//private/etc/**)"
            "Read(//var/root/**)"
          ];
        };
      };

      # The agent's operating runbook.
      home.file."ops/CLAUDE.md".source = ./paseo-agent/CLAUDE.md;
    };
  };
}
