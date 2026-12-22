# sauna - Hetzner bare metal dev server
#
# Hardware:
# - 2x 894 GiB NVMe SSDs in RAID 0
# - IPv4: 95.217.195.225
# - IPv6: 2a01:4f9:4a:52de::2
{
  config,
  lib,
  pkgs,
  ...
}:

let
  sauna = (import ../../nix/hosts.nix).sauna;
in
{
  imports = [
    ./hardware.nix
    ./disko-config.nix
    ../profiles/server.nix
  ];

  system.stateVersion = "26.05";
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";

  # Bootloader
  boot.loader = {
    grub = {
      enable = true;
      efiSupport = true;
      efiInstallAsRemovable = true;
    };
  };

  # Use latest kernel
  boot.kernelPackages = pkgs.linuxPackages_latest;

  # setup perf for convenient ad-hoc profiling with kernel symbols
  programs.phlip9-perf = {
    enable = true;
    enableDebugInfo = true;
    users = [ "phlip9" ];
  };

  # Reserve one physical core only while `bench-cpu` wrapper runs.
  programs.phlip9-bench-cpu = {
    enable = true;
    cpus = [
      1
      7
    ];
    pinFreq = true;
  };

  # Silence mdadm warning about missing MAILADDR or PROGRAM
  boot.swraid.mdadmConf = "PROGRAM ${pkgs.coreutils}/bin/true";

  # Hostname
  networking.hostName = "sauna";
  networking.domain = "phlip9.com";

  # Use systemd networkd
  systemd.network.enable = true;
  networking.useNetworkd = true;

  # Static network configuration (Hetzner)
  networking.wireless.enable = false;
  networking.useDHCP = false;
  networking.interfaces.eno1 = {
    ipv4.addresses = [
      {
        address = sauna.ipv4;
        prefixLength = 26;
      }
    ];
    ipv6.addresses = [
      {
        address = sauna.ipv6;
        prefixLength = 64;
      }
    ];
  };
  networking.defaultGateway = {
    address = "95.217.195.193";
    interface = "eno1";
  };
  networking.defaultGateway6 = {
    address = "fe80::1";
    interface = "eno1";
  };
  networking.nameservers = [
    "185.12.64.1"
    "185.12.64.2"
    "2a01:4ff:ff00::add:1"
    "2a01:4ff:ff00::add:2"
  ];
  services.timesyncd.servers = [
    "ntp1.hetzner.de"
    "ntp2.hetzner.com"
    "ntp3.hetzner.net"
  ];

  # Expose HTTP/HTTPS for webhook ingress + ACME HTTP-01.
  networking.firewall.allowedTCPPorts = [
    80
    443
  ];

  # ACME for sauna.phlip9.com certificates.
  security.acme = {
    acceptTerms = true;
    defaults.email = "philiphayes9@gmail.com";
  };

  # TLS terminates here; proxy to local dotfiles-webhook service.
  services.nginx = {
    enable = true;
    recommendedProxySettings = true;
    recommendedBrotliSettings = true;
    recommendedGzipSettings = true;
    recommendedOptimisation = true;
    recommendedTlsSettings = true;

    # Log to journald
    logError = "syslog:server=unix:/dev/log,nohostname,tag=nginx_error warn";
    commonHttpConfig = ''
      map $http_referer $referer_no_args {
        "~^([^?]+)" $1;
        default     "";
      }

      # OTel HTTP Semantic Conventions JSON access log. Query strings are
      # excluded ($uri, $referer_no_args) to avoid leaking OAuth/callback
      # params. Keep logError as syslog text for warn/err/crit priorities.
      # Keep in sync: nixos/sauna/grafana/nginx.json "Requests by vhost"
      log_format main escape=json '{'
        '"msg":"$status $request_method $server_name$uri ($request_time s)",'
        '"http.request.method":"$request_method",'
        '"http.response.status_code":"$status",'
        '"url.path":"$uri",'
        '"url.scheme":"$scheme",'
        '"server.address":"$server_name",'
        '"http.request.header.host":"$host",'
        '"network.protocol.version":"$server_protocol",'
        '"client.address":"$remote_addr",'
        '"user_agent.original":"$http_user_agent",'
        '"http.request.header.referer":"$referer_no_args",'
        '"http.request.size":$request_length,'
        '"http.response.body.size":$body_bytes_sent,'
        '"http.server.request.duration":$request_time,'
        '"nginx.upstream.address":"$upstream_addr",'
        '"nginx.upstream.status_code":"$upstream_status",'
        '"nginx.upstream.response_time":"$upstream_response_time"'
      '}';
    '';
    appendHttpConfig = ''
      access_log syslog:server=unix:/dev/log,nohostname,tag=nginx,severity=info main;

      # Keep request bodies in memory up to 1 MiB, not the 8k default.
      # Grafana queries (~12k), GitHub webhooks (~35k), and dashboard saves
      # (~800k) otherwise spill to a temp file and warn on every request.
      # nginx only allocates min(body size, this), so small requests don't pay.
      client_body_buffer_size 1m;
    '';

    # Catch-all for unknown Host/SNI (mostly scanners). Close the conn on http,
    # reject the TLS handshake on https.
    virtualHosts."_" = {
      default = true;
      rejectSSL = true;
      extraConfig = ''
        return 444;
      '';
    };

    virtualHosts."sauna.phlip9.com" = {
      forceSSL = true;
      enableACME = true;

      extraConfig = ''
        client_max_body_size 256k;
      '';

      locations."/".return = "404";

      locations."/webhooks/github" = {
        proxyPass = "http://[::1]:8673/webhooks/github";
        extraConfig = ''
          proxy_read_timeout 5s;
          proxy_connect_timeout 5s;
        '';
      };

      locations."/healthz" = {
        proxyPass = "http://[::1]:8673/healthz";
        extraConfig = ''
          proxy_read_timeout 5s;
          proxy_connect_timeout 5s;
        '';
      };
    };
  };

  # users and groups are static and must be configured via nix
  users.mutableUsers = false;

  # user
  users.users.phlip9 = {
    isNormalUser = true;
    description = "Philip Kannegaard Hayes";
    extraGroups = [
      "wheel"
      "github-agent" # github-agent-authd group
      "rbitcoin" # plain `rbitcoin-cli` via the shared RPC socket
    ];
    openssh.authorizedKeys.keys = import ../../nix/ssh-pubkeys.nix;

    # Pin the auto-allocated uid so services can locate the user manager and
    # runtime dir at eval time (ex: services.paseo).
    uid = 1000;

    # Enable "linger" so that systemd will start the user service and all
    # `default.target`-triggered user services automatically on boot.
    linger = true;
  };

  # --- resource control --- #

  # setup different cgroup tiers so important services stay responsive even
  # under heavy CPU/memory pressure:
  # - system.slice: infra (sshd, nginx, grafana, victoriametrics, ...)
  # - workload.slice: killable, restartable agent + CI work
  # - user.slice: my ssh/tmux sessions + user services
  # - rbitcoin.slice: bitcoin full node, capped

  # ### system.slice
  # avoid reclaiming pages from important services when under mem pressure
  systemd.slices.system.sliceConfig.MemoryLow = "4G";

  # At MemoryMax, nonblocking allocations for Alloy's BPF trie can fail
  # even with >1 GiB of reclaimable file cache. Start reclaim 128 MiB early.
  # From Nov 22 to Dec 21, 2026, ~1% of minute samples reached 1920 MiB
  # vs ~10% at 1792 MiB.
  # see: nixos/mods/o11y/collector/alloy.nix
  systemd.services.alloy.serviceConfig.MemoryHigh = "1920M";

  # ### workload.slice
  # reserve 15% mem for system services. cap swap for faster OOMs (instead of
  # thrashing to swap). no IOWeight since NVMe `none` scheduler ignores it.
  systemd.slices.workload = {
    description = "nix, paseo, and CI workloads";
    sliceConfig = {
      MemoryMax = "85%";
      MemorySwapMax = "8G";
      # Keep in sync: nixos/sauna/grafana/overview.json "Slice CPU (cores)"
      # description.
      CPUWeight = 25;
    };
  };
  systemd.services.niks3.serviceConfig.Slice = "workload.slice";
  systemd.services.nix-daemon.serviceConfig.Slice = "workload.slice";
  systemd.services.nix-gc.serviceConfig.Slice = "workload.slice";
  systemd.services.nix-optimise.serviceConfig.Slice = "workload.slice";
  systemd.services.nixbot.serviceConfig.Slice = "workload.slice";
  systemd.services.paseo.serviceConfig.Slice = "workload.slice";

  # ### user.slice
  systemd.slices.user.sliceConfig = {
    MemoryMax = "75%";
    MemorySwapMax = "8G";
  };

  # ### rbitcoin.slice
  # MemoryMax includes the node's page cache, so its chain scans can't evict
  # other services' cache. The node sizes its IBD + index workers to the
  # cap. No swap, so the `-.slice` swap kill below never picks it. No oomd
  # pressure kill: SIGKILL drops the node's last unflushed writes.
  # TODO(phlip9): once the first IBD + scripthash index build finish, drop
  # to CPUWeight = 25 (yield like workload.slice) and MemoryMax = "24G".
  systemd.slices.rbitcoin = {
    description = "rbitcoin full node";
    sliceConfig = {
      CPUWeight = 100;
      MemoryMax = "32G";
      MemorySwapMax = 0;
    };
  };
  systemd.services.rbitcoin.serviceConfig.Slice = "rbitcoin.slice";

  # systemd-oomd: userspace backstop OOM killer. Doesn't monitor any cgroups by
  # default. oomd SIGKILLs a whole leaf cgroup (e.g. paseo.service). memory
  # pressure in system.slice is usually caused by other tiers, so monitoring it
  # would likely kill more critical system services.
  #
  # - pressure: workload.slice or a user slice has memory PSI full > 80% for
  #   30s -> kill its child w/ the highest reclaim rate. Catches page cache
  #   refault thrash under a MemoryMax, where the kernel never OOMs.
  # - swap: free mem < 10% and free swap < 10% -> kill the cgroup w/ the most
  #   swap, anywhere.
  systemd.oomd.enableUserSlices = true;
  systemd.slices.workload.sliceConfig = {
    ManagedOOMMemoryPressure = "kill";
    # Keep in sync: nixos/sauna/grafana/overview.json "Slice memory pressure
    # (full)" threshold line (0.8) + description (80%, 30s, which slices).
    ManagedOOMMemoryPressureLimit = "80%";
  };
  systemd.slices."-".sliceConfig.ManagedOOMSwap = "kill";

  # Agents run headless browsers here (ex: `grafana-screenshot`), which
  # abort or render tofu w/o a system fontconfig + fonts.
  fonts.fontconfig.enable = true;
  fonts.packages = [ pkgs.dejavu_fonts ];

  # Run non-NixOS binaries
  programs.nix-ld = {
    enable = true;
    libraries = [
    ];
  };

  environment.systemPackages = [
    # mcp-grafana - Grafana MCP server for claude code (see .mcp.json)
    pkgs.mcp-grafana
  ];

  # build aarch64-darwin derivations on phliptop-mbp when available
  # See: <../mods/darwin-builder.nix>
  phlip9.darwin-builder.enable = true;

  # repo updates -> receive webhook -> fetch+reset
  #
  # ## New repo setup runbook
  #
  # - Add new sops webhook secret: $(openssl rand -base64 32 | tr -d '+/=' | head -c 32)
  # - Add new entry below
  # - Redeploy
  # - Add webhook: <https://github.com/XXX/YYY/settings/hooks/new>
  #   - Payload URL: `https://sauna.phlip9.com/webhooks/github`
  #   - Content type: `application/json`
  #   - Secret: (from above)
  #   - SSL verification: Yes
  #   - Events: "Just the `push` event."
  #   - Active: Yes
  services.github-webhook = {
    enable = true;
    user = "phlip9";
    repos =
      let
        cmdFetchResetMaster = builtins.toString (
          pkgs.writeShellScript "fetch-reset-origin-master.sh" ''
            set -euxo pipefail
            git fetch origin
            git reset --hard origin/master
          ''
        );
        cmdFetchResetMain = builtins.toString (
          pkgs.writeShellScript "fetch-reset-origin-main.sh" ''
            set -euxo pipefail
            git fetch origin
            git reset --hard origin/main
          ''
        );
      in
      {
        "phlip9/dotfiles" = {
          secretName = "github-webhook-secret-phlip9-dotfiles";
          branches = [ "master" ];
          command = [ cmdFetchResetMaster ];
          workingDir = "/home/phlip9/dev/dotfiles";
          runOnStartup = true;
        };

        "phlip9/rbitcoin" = {
          secretName = "github-webhook-secret-phlip9-rbitcoin";
          branches = [ "master" ];
          command = [ cmdFetchResetMaster ];
          workingDir = "/home/phlip9/dev/rbitcoin";
          runOnStartup = true;
        };

        "phlip9/vss-server" = {
          secretName = "github-webhook-secret-phlip9-vss-server";
          branches = [ "main" ];
          command = [ cmdFetchResetMain ];
          workingDir = "/home/phlip9/dev/ldk-vss-server";
          runOnStartup = true;
        };

        "lexe-app/lexe" = {
          secretName = "github-webhook-secret-lexeapp-lexe";
          branches = [ "master" ];
          command = [ cmdFetchResetMaster ];
          workingDir = "/home/phlip9/dev/lexe";
          runOnStartup = true;
        };

        "lexe-app/lexe-projects" = {
          secretName = "github-webhook-secret-lexeapp-lexeprojects";
          branches = [ "master" ];
          command = [ cmdFetchResetMaster ];
          workingDir = "/home/phlip9/dev/lexe-projects";
          runOnStartup = true;
        };
      };
  };
  sops.secrets.github-webhook-secret-phlip9-dotfiles = { };
  sops.secrets.github-webhook-secret-phlip9-rbitcoin = { };
  sops.secrets.github-webhook-secret-phlip9-vss-server = { };
  sops.secrets.github-webhook-secret-lexeapp-lexe = { };
  sops.secrets.github-webhook-secret-lexeapp-lexeprojects = { };

  # give agents running on this machine limited access to certain repos, so they
  # can only write to `agent/**` branches.
  services.github-agent-authd = {
    enable = true;
    appId = "2870304";
    appKeyPath = config.sops.secrets.phlip9-github-agent-app-secret-key.path;
  };
  sops.secrets.phlip9-github-agent-app-secret-key = { };

  # --- Paseo - Agent interface --- #

  # Connect:
  # - Open `https://paseo.phlip9.com`
  # - Direct Connect:
  #   - Endpoint: paseo.phlip9.com
  #   - Port: 443
  #   - SSL: Yes
  #   - Password: <paseo-daemon-password>
  services.paseo = {
    enable = true;

    user = "phlip9";
    group = "users";
    dataDir = "/home/phlip9/.config/paseo";
    hostnames = [
      "paseo.phlip9.com"
    ];

    relay = {
      mode = "remote";
      host = "relay.paseo.phlip9.com";
      # Pin both values so stale config.json settings cannot change pairing.
      publicEndpoint = "relay.paseo.phlip9.com:443";
      publicUseTls = true;
    };

    relayServer = {
      enable = true;
      domain = "relay.paseo.phlip9.com";
    };

    webUi = {
      enable = true;
      domain = "paseo.phlip9.com";
    };

    auth.passwordFile = config.sops.secrets.paseo-daemon-password.path;
  };
  sops.secrets.paseo-daemon-password = { };

  # --- Agent Center - agents' open threads w/ me --- #

  # Install/update: `agent-center-install` (as phlip9)
  # Connect: open https://agent-center.phlip9.com, sign in w/ GitHub
  services.agent-center = {
    enable = true;
    humanName = "Philip";
    domain = "agent-center.phlip9.com";
  };

  # GitHub login in front of agent-center.phlip9.com, for phlip9 only.
  # OAuth app: https://github.com/settings/applications (phlip9-agent-center)
  services.oauth2-proxy = {
    enable = true;
    provider = "github";
    clientID = "Ov23liTsc5oKNyz3QvQj";
    redirectURL = "https://agent-center.phlip9.com/oauth2/callback";
    clientSecretFile = config.sops.secrets.agent-center-oauth2-client-secret.path;
    cookie.secretFile = config.sops.secrets.agent-center-oauth2-cookie-secret.path;
    email.domains = [ "*" ];
    extraConfig.github-user = "phlip9";
    # Only nginx, on loopback, sends it X-Forwarded-* headers.
    reverseProxy = true;
    trustedProxyIP = [
      "127.0.0.1/32"
      "::1/128"
    ];
  };
  sops.secrets.agent-center-oauth2-client-secret = { };
  sops.secrets.agent-center-oauth2-cookie-secret = { };

  # Contain runaway agent procs to the paseo cgroup.
  #
  # 2026-10-29: an agent `cargo test` with an infinite loop leaked ~12G/min,
  # filled RAM + 25G swap, and thrashed the whole machine until I had to hard
  # reset.
  #
  # Hitting MemoryMax triggers a cgroup-local kernel OOM kill of the largest
  # proc (the runaway), not the daemon. OOMPolicy=continue keeps the daemon +
  # other agents alive; the default (stop) would stop the whole unit.
  # No MemoryHigh: w/o an external handler it throttles a runaway into a slow
  # crawl instead of a prompt kill. Cap swap so the cgroup OOMs instead of
  # thrashing the shared swap partition.
  systemd.services.paseo.serviceConfig = {
    MemoryMax = "75%";
    MemorySwapMax = "4G";
    OOMPolicy = "continue";
  };

  # --- nixbot CI --- #

  # see: doc/nixbot-ci.md
  # see: nixos/mods/nixbot-ci.nix
  services.phlip9-nixbot-ci = {
    enable = true;
    domain = "ci.phlip9.com";

    github = {
      appId = 2746100;
      oauthClientId = "Iv23liE6dM8w5D4JF7Qz";
    };

    cache = {
      url = "https://cache.phlip9.com";
      s3.endpoint = "30faeb30dcb2a77a72fdc0948c99de62.r2.cloudflarestorage.com";
      s3.bucket = "phlip9-nix-cache";
    };
  };
  # PostgreSQL for nixbot CI
  services.postgresql = {
    # Pin the major version to avoid accidentally breaking the DB on nixos
    # version update.
    package = pkgs.postgresql_18;

    # Don't need to expose the postgres to non-local connections
    enableTCPIP = false;
  };
  services.nixbot = {
    # Tune eval and build concurrency for sauna's 6c/12t CPU.
    evalWorkerCount = 4;
    buildConcurrency = 10;

    # Per-repo secrets.json for post-build effects, available as
    # `$HERCULES_CI_SECRETS_JSON`.
    # Format: <https://docs.hercules-ci.com/hercules-ci-agent/secrets-json/>
    effects.perRepoSecretFiles = {
      "github:phlip9/notes-private" =
        config.sops.secrets.ci-secrets-phlip9-notes-private.path;
    };
  };
  sops.secrets.ci-secrets-phlip9-notes-private = { };

  # --- rbitcoin - Bitcoin full node (mainnet) --- #

  # Full archive (~0.8 TiB in /var/lib/rbitcoin) w/ the scripthash index for
  # a local Esplora. The first IBD takes 10h+, then the index build takes
  # tens of minutes to hours. o11y turns on its health + /metrics listener.
  # see: nixos/mods/rbitcoin.nix
  # see: nixos/tests/rbitcoin.nix
  services.rbitcoin = {
    enable = true;
    # Inbound P2P on [::]:8333, IPv4 + IPv6.
    p2p = {
      address = "::";
      openFirewall = true;
      maxInbound = 64;
      # Self-announce public IPs (IPv6 first).
      externalIp = [
        sauna.ipv6
        sauna.ipv4
      ];
    };
    # Loopback only, for local wallets + tools: no TLS or auth. Grafana has
    # :3000. Turns on the scripthash index for address history.
    esplora = {
      enable = true;
      port = 3001;
    };
    # For `rbitcoin` group members, ex: phlip9.
    rpc.socketPath = "/run/rbitcoin/rpc.sock";
  };

  # --- Observability (o11y) --- #

  # Grafana + VictoriaMetrics + prometheus-*-exporter(s)
  # see: doc/o11y/README.md
  # see: nixos/mods/o11y/default.nix
  # see: nixos/tests/o11y.nix
  services.phlip9-o11y = {
    # storage, query, dashboards, alerting
    server = {
      enable = true;
      retentionPeriod = "3"; # months

      # HTTPS probes + cert expiry of the public vhosts + R2 cache. Keep in
      # sync: nixos/sauna/grafana/overview.json "Services" tiles + "Status
      # timeline" match these URLs per service.
      probes = [
        "https://cache.phlip9.com/nix-cache-info"
        "https://ci.phlip9.com/"
        "https://grafana.phlip9.com/api/health"
        "https://paseo.phlip9.com/"
        "https://relay.paseo.phlip9.com/health"
        "https://sauna.phlip9.com/healthz"
      ];
      grafana = {
        domain = "grafana.phlip9.com";
        adminPasswordFile = config.sops.secrets.grafana-admin-password.path;
        secretKeyFile = config.sops.secrets.grafana-secret-key.path;
        secretsManagerKeyFile = config.sops.secrets.grafana-secrets-manager-key.path;

        # sync dashboards w/ this repo. saving in UI will commit to master or
        # open a PR.
        # see: doc/o11y/README.md
        gitSync = {
          enable = true;
          # Grafana folder that holds the synced dashboards.
          title = "sauna";
          type = "github";
          github.url = "https://github.com/phlip9/dotfiles";
          github.branch = "master";
          github.path = "nixos/sauna/grafana";
          tokenFile = config.sops.secrets.grafana-git-sync-token.path;
          # Grafana home page: the incident overview,
          # nixos/sauna/grafana/overview.json.
          homeDashboard = "overview";
        };
      };

      # vmalert + Alertmanager -> Discord, healthchecks.io dead man's switch
      # see: doc/o11y/RUNBOOKS.md > "Alerting setup"
      # see: nixos/mods/o11y/server/alerting.nix
      alerting = {
        enable = true;
        discordWebhookUrlFile =
          config.sops.secrets.alertmanager-discord-webhook-url.path;
        environmentFile = config.sops.secrets.alertmanager-env.path;
        healthchecksWatchdogPingUrlFile =
          config.sops.secrets.healthchecks-watchdog-ping-url.path;
        healthchecksHostPingUrlFile =
          config.sops.secrets.healthchecks-host-ping-url.path;
      };

      # Pyroscope, 30d retention (module default).
      # see: nixos/mods/o11y/server/pyroscope.nix
      profiling.enable = true;

      # VictoriaLogs, 90d retention (module default).
      # see: nixos/mods/o11y/server/logs.nix
      logs.enable = true;

      # Write-only metrics + profiles ingest for remote collectors, ex:
      # phlipdesk. One htpasswd line per host.
      # see: doc/o11y/RUNBOOKS.md > "Add a collector host"
      # see: nixos/mods/o11y/server/ingest.nix
      ingest = {
        enable = true;
        vhost = "sauna.phlip9.com";
        htpasswdFile = config.sops.secrets.o11y-ingest-htpasswd.path;
      };
    };

    # this host's exporters + scrape jobs + Alloy eBPF profiler + journal
    collector = {
      enable = true;
      # Alloy eBPF, whole host: on-CPU at 49 Hz, off-CPU at 0.02 (module
      # defaults).
      # see: nixos/mods/o11y/collector/profiling.nix
      profiling.enable = true;
      # Alloy journal -> local VictoriaLogs, 12h catch-up (module default).
      # see: nixos/mods/o11y/collector/logs.nix
      logs.enable = true;
    };
  };
  # node-exporter collectors w/o data on sauna, else each reports
  # node_scrape_collector_success=0 (a failed row in Node Exporter Full's
  # "Node Exporter Scrape"): no bcachefs, bonding, Fibre Channel,
  # InfiniBand, IPVS, NFS client/server, tape, or ZFS. RAPL energy counters
  # are root-only on purpose (CVE-2020-8694 power side channel).
  services.prometheus.exporters.node.disabledCollectors = [
    "bcachefs"
    "bonding"
    "fibrechannel"
    "infiniband"
    "ipvs"
    "nfs"
    "nfsd"
    "rapl"
    "tapestats"
    "zfs"
  ];
  sops.secrets.grafana-admin-password = { };
  sops.secrets.o11y-ingest-htpasswd.owner = config.services.nginx.user;
  sops.secrets.grafana-secret-key = { };
  sops.secrets.grafana-secrets-manager-key.restartUnits = [ "grafana.service" ];
  sops.secrets.grafana-git-sync-token.restartUnits = [
    "grafana-git-sync-setup.service"
  ];
  sops.secrets.alertmanager-discord-webhook-url.restartUnits = [
    "alertmanager.service"
  ];
  sops.secrets.alertmanager-env.restartUnits = [ "alertmanager.service" ];
  sops.secrets.healthchecks-watchdog-ping-url.restartUnits = [
    "alertmanager.service"
  ];
  sops.secrets.healthchecks-host-ping-url.restartUnits = [
    "healthchecks-host-ping.service"
  ];
}
