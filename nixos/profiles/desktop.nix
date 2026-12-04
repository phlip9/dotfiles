{
  lib,
  pkgs,
  ...
}:
{
  imports = [
    # LUKS -> greetd -> niri auto-login
    ./desktop-login.nix
    # point `nixpkgs` and `home-manager` to our npins in flake registry
    ./nix-sources.nix
  ];

  # --- Kernel/Boot --- #

  # don't timeout to emergency shell while waiting for LUKS disk encryption
  # password
  boot.initrd.systemd.settings.Manager.DefaultDeviceTimeoutSec = "infinity";

  # Ensure a clean & sparkling /tmp on fresh boots.
  boot.tmp.cleanOnBoot = true;

  # Limit max journal size
  services.journald.settings.Journal.SystemMaxUse = "512M";

  # --- Nix --- #

  # Use cache.phlip9.com nix cache
  phlip9.nix-cache.enable = true;

  # Enable periodic nix store GC + hard link optimization services.
  phlip9.nix-gc.enable = true;

  nix = {
    settings = {
      # Fallback quickly if substituters are not available.
      connect-timeout = lib.mkDefault 2;
      fallback = true;

      # Avoid copying unnecessary stuff over SSH
      builders-use-substitutes = true;

      # The default at 10 is rarely enough.
      log-lines = lib.mkDefault 25;

      # needed for NixOS container tests
      auto-allocate-uids = true;
      use-cgroups = true; # optional for CppNix
      extra-system-features = [ "uid-range" ];

      experimental-features = [
        # needed for NixOS container tests
        "auto-allocate-uids"
        "cgroups"

        # enable `nix` command and flakes support
        "nix-command"
        "flakes"
      ];
    };
  };

  # --- Window/Display Manager --- #

  # # enable X11 windowing system
  # services.xserver.enable = true;

  # # enable GNOME display manager
  # services.displayManager = {
  #   gdm.enable = true;
  # };

  # # enable GNOME desktop environment
  # services.desktopManager.gnome.enable = true;

  # # enable COSMIC desktop environment
  # services.desktopManager.cosmic.enable = true;
  # services.displayManager.cosmic-greeter.enable = true;

  # niri scrolling tiling wayland compositor
  # - docs: <https://github.com/YaLTeR/niri/wiki/Getting-Started>
  programs.niri.enable = true;

  # noctalia wayland desktop shell
  # - repo: <https://github.com/noctalia-dev/noctalia>
  # - docs: <https://docs.noctalia.dev/noctalia/>
  programs.noctalia = {
    enable = true;
    systemd.enable = true;
    recommendedServices.enable = false;
  };

  # desktop environment packages
  environment.systemPackages = with pkgs; [
    # oculante # fast and simple image viewer and editor (broken)
    adwaita-icon-theme # mouse cursor and icons
    app2unit # have noctalia launcher open apps in their own units
    apple-cursor # macOS-looking cursor
    eog # GNOME image viewer
    ffmpegthumbnailer # nautilus uses this for video thumbnails
    fuzzel # application launcher
    gnome-themes-extra # dark adwaita theme
    gradia # pretty screenshots
    libnotify # send desktop notifications from CLI
    losslesscut-bin # lossless video/audio editing
    nautilus # file chooser
    wl-clipboard # clipboard support
    xwayland-satellite # niri will support X11 apps if this is in PATH
  ];

  # change system power/performance profiles
  services.power-profiles-daemon.enable = true;
  services.upower.enable = true;

  # (currently) required for xdg-document-portal
  #
  # NixOS 26.11 just this opt-in and FUSE consumers in NixOS upstream haven't
  # explicitly added dependencies on FUSE, so need to enable this here for now.
  # can probably remove this in the future.
  programs.fuse.enable = true;

  # # remove gnome gunk
  # environment.gnome.excludePackages = [
  #   pkgs.decibels
  #   pkgs.epiphany # remove this if things break
  #   pkgs.gnome-calculator
  #   pkgs.gnome-calendar
  #   pkgs.gnome-characters
  #   pkgs.gnome-clocks
  #   pkgs.gnome-connections
  #   pkgs.gnome-contacts
  #   pkgs.gnome-logs
  #   pkgs.gnome-maps
  #   pkgs.gnome-music
  #   pkgs.gnome-software
  #   pkgs.gnome-system-monitor
  #   pkgs.gnome-text-editor
  #   pkgs.gnome-tour
  #   pkgs.gnome-weather
  #   pkgs.orca
  #   pkgs.simple-scan
  #   pkgs.snapshot
  #   # pkgs.totem
  #   pkgs.yelp
  # ];
  # programs.evince.enable = false;
  # programs.geary.enable = false;
  # services.gnome = {
  #   gnome-online-accounts.enable = false;
  #   gnome-remote-desktop.enable = false;
  #   localsearch.enable = false;
  #   rygel.enable = false;
  #   tinysparql.enable = false;
  #   # gcr-ssh-agent = false; # TODO(phlip9): disable
  # };
  services.speechd.enable = false;

  # configure keymap
  services.xserver.xkb = {
    layout = "us";
    variant = "";
  };

  # disable CUPS. don't need printing.
  services.printing.enable = false;

  # enable sound with pipewire
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };

  # fonts
  fonts = {
    packages = [
      pkgs.inter
      pkgs.merriweather
      pkgs.noto-fonts-monochrome-emoji
      pkgs.source-code-pro
    ];
    fontconfig = {
      # my default font stack
      defaultFonts = {
        monospace = [ "Source Code Pro" ];
        sansSerif = [ "Inter" ];
        serif = [ "Merriweather" ];
        emoji = [ "Noto Emoji" ];
      };
      # LCD subpixel rendering for my standard 108 DPI LCD display
      subpixel = {
        rgba = "rgb";
        lcdfilter = "light";
      };
      # disable ugly, legacy bitmap fonts
      allowBitmaps = false;
      # # TODO(phlip9): experiment
      # hinting.style = "medium";
      # hinting.style = "full";
    };
  };

  # # QT
  # qt = {
  #   enable = true;
  #   platformTheme = "gnome";
  #   style = "adwaita";
  # };

  # caps2esc
  services.xremap = {
    enable = true;
    extraArgs = [
      "--watch"
      "--device=daskeyboard"
    ];
    config = # yaml
      ''
        modmap:
          - name: CapsLock to Ctrl/Esc
            remap:
              CAPSLOCK:
                held: LEFTCTRL
                alone: ESC
                free_hold: true
      '';
  };
}
