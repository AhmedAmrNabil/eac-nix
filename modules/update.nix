{ config, lib, pkgs, ... }:
let
  cfg = config.programs.eac-nix.update;
  cachyosSources = builtins.fromJSON (builtins.readFile ../packages/sources.json);
  ogcSources = builtins.fromJSON (builtins.readFile ../packages/ogc-sources.json);
  sources = if cfg.useOGC then ogcSources else cachyosSources;
  ogc = import ../packages/ogc.nix { inherit pkgs lib; };
  esp = config.boot.loader.efi.efiSysMountPoint;
  target = "path:${toString cfg.flake}#nixosConfigurations.${cfg.configuration}.config.system.build.toplevel";
  runtimeDir = "eac-nix-update";
  statusFile = "/run/${runtimeDir}/status";
  bootNext = pkgs.writeShellApplication {
    name = "eac-nix-boot-next";
    runtimeInputs = with pkgs; [ efibootmgr util-linux ];
    text = ''
      esp=${lib.escapeShellArg esp}
      ${builtins.readFile ../scripts/boot-next.sh}
    '';
  };
  eacClean = pkgs.writeShellApplication {
    name = "eac-clean";
    runtimeInputs = [ pkgs.coreutils pkgs.gnused pkgs.util-linux config.nix.package ];
    text = ''
      esp=${lib.escapeShellArg esp}
      ${builtins.readFile ../scripts/clean.sh}
    '';
  };
  update = pkgs.writeShellApplication {
    name = "eac-nix-update";
    runtimeInputs = [ pkgs.coreutils config.nix.package ];
    text = ''
      status_file=${statusFile}
      report() {
        if ! { printf '%s\n' "$1" > "$status_file.tmp" &&
          chmod 0644 "$status_file.tmp" &&
          mv -fT -- "$status_file.tmp" "$status_file"; }; then
          printf 'Could not publish the EAC update status.\n' >&2
        fi
      }

      work=$(mktemp -d)
      result=failed
      trap 'report "$result"; rm -rf -- "$work"' EXIT
      trap 'exit 143' TERM
      report building
      nix build --no-update-lock-file --max-jobs 1 --cores 2 \
        --out-link "$work/system" ${lib.escapeShellArg target}
      "$work/system/eac-nix-esp" install ${lib.escapeShellArg esp} "$work/system"
      ${lib.optionalString cfg.autoClean ''
        ${lib.getExe eacClean} --no-gc
      ''}
      ${lib.optionalString cfg.registerBootEntry ''
        result=firmware-failed
        ${lib.getExe bootNext} --register
      ''}
      result=ready
    '';
  };
  notify = pkgs.writeShellApplication {
    name = "eac-nix-notify";
    runtimeInputs = with pkgs; [ coreutils libnotify ];
    text = ''
      status_file=${statusFile}
      ${builtins.readFile ../scripts/update-notify.sh}
    '';
  };
in {
  options.programs.eac-nix.update = {
    enable = lib.mkEnableOption "building and publishing EAC after ordinary NixOS activation";
    useOGC = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Track the OGC kernel's NVIDIA driver version when useCachyosDrivers is enabled and install eac-nix-enroll-mok.";
    };
    flake = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Immutable host flake source, normally self.outPath.";
    };
    configuration = lib.mkOption {
      type = lib.types.strMatching "[a-zA-Z0-9_-]+";
      default = "nixos-eac";
      description = "Name of the separate EAC NixOS configuration.";
    };
    registerBootEntry = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Register the signed EAC loader in the UEFI boot menu after publication, preserving the firmware boot order.";
    };
    autoClean = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Remove stale EAC ESP generations and GC roots not referenced by the active or previous boot entries after publication, without triggering Nix garbage collection.";
    };
    useCachyosDrivers = lib.mkEnableOption "pinning the ordinary host's NVIDIA open driver to the same version as eac-nix so userspace binaries are shared";
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      assertions = [{
        assertion = cfg.flake != null && lib.hasPrefix "${builtins.storeDir}/" (toString cfg.flake);
        message = "Set programs.eac-nix.update.flake to the host flake's self.outPath.";
      }];

      environment.systemPackages = [ bootNext eacClean ] ++ lib.optional cfg.useOGC ogc.enrollMok;

      systemd.user.paths.eac-nix-notify = {
        description = "Watch for EAC Gaming update notifications";
        wantedBy = [ "default.target" ];
        pathConfig.PathChanged = statusFile;
      };

      systemd.user.services.eac-nix-notify = {
        description = "Show the EAC Gaming update status";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe notify;
        };
      };

      systemd.services.eac-nix-update = {
        description = "Build and publish the separate EAC boot configuration";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" "nix-daemon.socket" ];
        requires = [ "nix-daemon.socket" ];
        unitConfig.RequiresMountsFor = esp;
        serviceConfig = {
          Type = "exec";
          RemainAfterExit = true;
          RuntimeDirectory = runtimeDir;
          RuntimeDirectoryPreserve = "yes";
          ExecStart = lib.getExe update;
        };
      };
    }
    (lib.mkIf cfg.useCachyosDrivers {
      hardware.nvidia = {
        open = lib.mkForce true;
        nvidiaSettings = lib.mkForce false;
        nvidiaPersistenced = lib.mkForce false;
        package = lib.mkForce (config.boot.kernelPackages.nvidiaPackages.mkDriver {
          version = sources.driverVersion;
          sha256_64bit = sources.driverHash;
          openSha256 = sources.driverOpenHash;
          useSettings = false;
          usePersistenced = false;
        });
      };
    })
  ]);
}
