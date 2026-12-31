{ config, lib, pkgs, ... }:

let
  cfg = config.bcl.role;
in
{
  options.bcl.role.workstation = { };

  config = lib.mkMerge [
    { bcl.role.knownRoles = [ "workstation" ]; }
    (lib.mkIf (config.bcl.role.name == "workstation") {
    bcl.diskSystem.encrypted = true;
    bcl.boot.plymouth.enable = true;
    bcl.boot.quiet = true;
    bcl.boot.ssh = false;
    bcl.bluetooth.enable = true;
    bcl.fingerprint.enable = lib.mkDefault true;
    bcl.sound.enable = true;
    bcl.wifi.enable = true;
    bcl.docker.enable = true;
    bcl.printScan.enable = true;
    bcl.role.setAdminPassword = true;
    bcl.keepassxc.enable = true;

    hardware.graphics = {
      enable = true;
    };

    programs.firefox = {
      enable = true;
    };

    environment.systemPackages = with pkgs; [
      file
      # System
      wavemon powertop htop iftop lsof dfc psmisc ncdu tree nmon
      dnsutils
      s-tui stress
      gnupg libsecret sops kubeseal ssh-to-age


      # office
      libreoffice 
      # nemo
      # turbovnc

      # Dev
      gitFull meld git-trim
      vscodium gh graphviz
      kubectl krew kubernetes-helm k9s kubeseal stern fluxcd helm-ls cilium-cli kubelogin-oidc
      istioctl renovate # terraform # terraform-docs
      dgoss gcrane
      go yarn gradle maven nodejs_24

      # Nix
      nixos-anywhere

      # Communication (its desktop entry registers the element:// scheme used by the SSO login)
      element-desktop

      # Media
      finamp jellyfin-desktop ffmpeg x264 x265 flac
      # mplayer mpv vlc
      gimp imagemagick ghostscript

      # Shell
      powerline-go pay-respects
      tig tk 
      # quicktile-git
      # oh-my-zsh-git
      tmux tmux-cssh xsel expect
      sshfs gocryptfs
      bc yq-go jq ipcalc dyff
      grc # pygmentize
      ranger
    ];

    services.xserver = {
      enable = true;
    };

  })
  ];
}
