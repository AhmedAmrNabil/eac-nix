{ pkgs, nixpkgs, vendor, ogc }:
let
  sources = builtins.fromJSON (builtins.readFile ../packages/sources.json);
  ogcSources = builtins.fromJSON (builtins.readFile ../packages/ogc-sources.json);
  evaluate = includeModule: extra: (nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = pkgs.lib.optionals includeModule [ ../modules ../modules/update.nix ] ++ [
      {
        system.stateVersion = "26.11";
        nixpkgs.config.allowUnfree = true;
        fileSystems."/" = { device = "/dev/vda"; fsType = "ext4"; };
        boot.loader.grub.enable = false;
      }
      extra
    ];
  }).config;
  baseline = evaluate false { };
  disabled = evaluate true { };
  amd = evaluate true { programs.eac-nix.enable = true; };
  nvidia = evaluate true {
    programs.eac-nix = { enable = true; nvidia.enable = true; };
    # Evaluate the opt-in configuration without building proprietary userspace.
    nixpkgs.config.nvidia.acceptLicense = true;
    hardware.graphics = { enable = true; enable32Bit = true; };
  };
  amdOgc = evaluate true {
    programs.eac-nix = { enable = true; useOGC = true; };
  };
  nvidiaOgc = evaluate true {
    programs.eac-nix = { enable = true; useOGC = true; nvidia.enable = true; };
    nixpkgs.config.nvidia.acceptLicense = true;
    hardware.graphics = { enable = true; enable32Bit = true; };
  };
  updater = evaluate true {
    programs.eac-nix.update = {
      enable = true;
      flake = builtins.path { path = ../.; name = "eac-nix-test-flake"; };
    };
  };
  updaterNoAutoClean = evaluate true {
    programs.eac-nix.update = {
      enable = true;
      autoClean = false;
      flake = builtins.path { path = ../.; name = "eac-nix-test-flake"; };
    };
  };
  updaterWithDrivers = evaluate true {
    programs.eac-nix.update = {
      enable = true;
      useCachyosDrivers = true;
      flake = builtins.path { path = ../.; name = "eac-nix-test-flake"; };
    };
    nixpkgs.config.nvidia.acceptLicense = true;
  };
  updaterOgcWithDrivers = evaluate true {
    programs.eac-nix.update = {
      enable = true;
      useOGC = true;
      useCachyosDrivers = true;
      flake = builtins.path { path = ../.; name = "eac-nix-test-flake"; };
    };
    nixpkgs.config.nvidia.acceptLicense = true;
  };
  fixture = name: kernel: pkgs.runCommand name { } ''
    mkdir -p "$out"
    touch "$out/init" "$out/initrd"
    chmod +x "$out/init"
    ln -s ${kernel} "$out/kernel"
    printf '%s' 'lockdown=integrity module.sig_enforce=1 iommu.passthrough=0 intel_iommu=on sysctl.kernel.kexec_load_disabled=1 lsm=landlock,lockdown,yama,integrity,bpf' > "$out/kernel-params"
  '';
  first = fixture "eac-fixture-first" "${vendor.kernel}/bzImage";
  second = fixture "eac-fixture-second" "${vendor.kernel}/bzImage";
  ogcFirst = fixture "eac-ogc-fixture-first" "${ogc.kernel}/bzImage";
  ogcSecond = fixture "eac-ogc-fixture-second" "${ogc.kernel}/bzImage";
  invalid = fixture "eac-fixture-invalid" "${pkgs.writeText "unsigned" "unsigned"}";
in
{
  module =
    assert disabled.system.build.toplevel.drvPath == baseline.system.build.toplevel.drvPath;
    assert !(disabled.system.build ? eacEspTool);
    assert !(disabled.systemd.sockets ? easyanticheat_eos);
    assert !(disabled.systemd.services ? eac-nix-update);
    assert !(disabled.systemd.user.paths ? eac-nix-notify);
    assert updater.systemd.services.eac-nix-update.serviceConfig.Type == "exec";
    assert updater.systemd.user.paths.eac-nix-notify.pathConfig.PathChanged == "/run/eac-nix-update/status";
    assert !(updater.systemd.sockets ? easyanticheat_eos);
    assert !(updater.system.build ? eacEspTool);
    assert builtins.any (pkg: (pkg.name or "") == "eac-clean") updater.environment.systemPackages;
    assert !(builtins.any (pkg: (pkg.name or "") == "eac-clean") disabled.environment.systemPackages);
    assert !(builtins.any (pkg: (pkg.name or "") == "eac-nix-enroll-mok") updater.environment.systemPackages);
    assert builtins.any (pkg: (pkg.name or "") == "eac-nix-enroll-mok") updaterOgcWithDrivers.environment.systemPackages;
    assert updater.programs.eac-nix.update.autoClean == true;
    assert updaterNoAutoClean.programs.eac-nix.update.autoClean == false;
    assert amd.programs.eac-nix.useOGC == false;
    assert amd.boot.kernelPackages.kernel.modDirVersion == sources.release;
    assert amd.systemd.sockets ? easyanticheat_eos;
    assert nvidia.hardware.nvidia.package.version == sources.driverVersion;
    assert nvidia.hardware.nvidia.package.open == vendor.nvidiaModules;
    assert updaterWithDrivers.hardware.nvidia.open == true;
    assert updaterWithDrivers.hardware.nvidia.package.version == sources.driverVersion;
    assert updaterWithDrivers.hardware.nvidia.package.outPath == nvidia.hardware.nvidia.package.outPath;
    assert amdOgc.programs.eac-nix.useOGC == true;
    assert amdOgc.boot.kernelPackages.kernel.modDirVersion == ogcSources.release;
    assert builtins.elem "mt76x2u" amdOgc.boot.blacklistedKernelModules;
    assert builtins.any (pkg: (pkg.name or "") == "eac-nix-enroll-mok") amdOgc.environment.systemPackages;
    assert nvidiaOgc.hardware.nvidia.package.version == ogcSources.driverVersion;
    assert nvidiaOgc.hardware.nvidia.package.open == ogc.nvidiaModules;
    assert updaterOgcWithDrivers.hardware.nvidia.open == true;
    assert updaterOgcWithDrivers.hardware.nvidia.package.version == ogcSources.driverVersion;
    assert updaterOgcWithDrivers.hardware.nvidia.package.outPath == nvidiaOgc.hardware.nvidia.package.outPath;
    assert builtins.deepSeq [
      disabled.system.build.toplevel.drvPath
      amd.system.build.toplevel.drvPath
      nvidia.system.build.toplevel.drvPath
      amdOgc.system.build.toplevel.drvPath
      nvidiaOgc.system.build.toplevel.drvPath
    ] true;
    pkgs.runCommand "eac-nix-module-check" { } ''
      test -x ${updater.systemd.services.eac-nix-update.serviceConfig.ExecStart}
      test -x ${updater.systemd.user.services.eac-nix-notify.serviceConfig.ExecStart}
      test -f ${amdOgc.hardware.firmware}/lib/firmware/xow_dongle.bin -o -f ${amdOgc.hardware.firmware}/lib/firmware/xow_dongle.bin.zst
      test -f ${amdOgc.system.modulesTree}/lib/modules/${ogcSources.release}/extra/xone/xone_dongle.ko.xz
      test -f ${nvidiaOgc.system.modulesTree}/lib/modules/${ogcSources.release}/extra/nvidia/nvidia.ko.xz
      test -f ${nvidiaOgc.system.modulesTree}/lib/modules/${ogcSources.release}/extra/xone/xone_dongle.ko.xz
      grep -Fq -- 'eac-clean --no-gc' ${updater.systemd.services.eac-nix-update.serviceConfig.ExecStart}
      ! grep -Fq -- 'eac-clean' ${updaterNoAutoClean.systemd.services.eac-nix-update.serviceConfig.ExecStart}
      touch "$out"
    '';
  esp-tool = amd.system.build.eacEspTool;
  ogc-esp-tool = amdOgc.system.build.eacEspTool;
  esp-lifecycle = pkgs.runCommand "eac-nix-esp-lifecycle" {
    nativeBuildInputs = with pkgs; [ bash coreutils diffutils gnused util-linux sbsigntool ];
  } ''
    export EAC_NIX_MODE=cachyos
    export EAC_NIX_CERT=${vendor.ca}/cachyos-eac-ca.crt
    export EAC_NIX_LOADER=${vendor.boot}/systemd-bootx64.efi
    mkdir -p esp/EFI/shared esp/loader/entries
    touch esp/EFI/shared/keep esp/loader/entries/nixos.conf
    # Redirect the privileged paths and mock only the mount and root checks.
    sed -e '/EUID == 0/d' -e '/^\[\[ $(findmnt/,/mounted vfat filesystem/d' \
      -e '/\[\[ -d \/sys\/firmware\/efi/d' \
      -e 's|/run/eac-nix-esp.lock|./esp.lock|' \
      -e 's|/nix/var/nix/gcroots/eac-nix|./roots|' \
      ${../scripts/esp.sh} > esp-tool
    bash -euo pipefail esp-tool install esp ${first}
    cp esp/loader/entries/eac-nix-gaming.conf original
    if bash -euo pipefail esp-tool install esp ${invalid}; then
      exit 1
    fi
    cmp original esp/loader/entries/eac-nix-gaming.conf
    bash -euo pipefail esp-tool install esp ${second}
    grep -F ${first}/init esp/loader/entries/eac-nix-previous.conf
    grep -F ${second}/init esp/loader/entries/eac-nix-gaming.conf
    cmp ${second}/kernel "esp/EFI/eac-nix/$(basename ${second})/linux.efi"
    cmp "$EAC_NIX_LOADER" esp/EFI/eac-nix/systemd-bootx64.efi
    touch -t 200001010000 esp/loader/entries/eac-nix-gaming.conf esp/EFI/eac-nix/systemd-bootx64.efi
    bash -euo pipefail esp-tool install esp ${second}
    test "$(stat -c %Y esp/loader/entries/eac-nix-gaming.conf)" = 946684800
    test "$(stat -c %Y esp/EFI/eac-nix/systemd-bootx64.efi)" = 946684800
    grep -F ${first}/init esp/loader/entries/eac-nix-previous.conf
    bash -euo pipefail esp-tool status esp
    bash -euo pipefail esp-tool remove esp
    bash -euo pipefail esp-tool remove esp
    test ! -e esp/EFI/eac-nix
    test ! -e esp/loader/entries/eac-nix-gaming.conf
    test ! -e esp/loader/entries/eac-nix-previous.conf
    test ! -e roots
    test -f esp/EFI/shared/keep
    test -f esp/loader/entries/nixos.conf
    touch "$out"
  '';
  esp-lifecycle-ogc = pkgs.runCommand "eac-nix-esp-lifecycle-ogc" {
    nativeBuildInputs = with pkgs; [ bash coreutils diffutils gnused util-linux sbsigntool ];
  } ''
    mkdir -p esp/EFI/shared esp/loader/entries
    touch esp/EFI/shared/keep esp/loader/entries/nixos.conf
    sed -e '/EUID == 0/d' -e '/^\[\[ $(findmnt/,/mounted vfat filesystem/d' \
      -e '/\[\[ -d \/sys\/firmware\/efi/d' \
      -e 's|/run/eac-nix-esp.lock|./esp.lock|' \
      -e 's|/nix/var/nix/gcroots/eac-nix|./roots|' \
      ${../scripts/esp.sh} > esp-tool

    # Simulate stale CachyOS files on ESP and verify switching to OGC cleans them up.
    mkdir -p esp/EFI/eac-nix
    printf 'OLD-LOADER\n' > esp/EFI/eac-nix/systemd-bootx64.efi
    printf 'title EAC Gaming\n' > esp/loader/entries/eac-nix-gaming.conf
    printf 'title EAC Gaming (previous)\n' > esp/loader/entries/eac-nix-previous.conf

    export EAC_NIX_MODE=ogc
    export EAC_NIX_CERT=${ogc.ca}/akmods-ublue.crt
    export EAC_NIX_BOOT_DIR=${ogc.boot}
    bash -euo pipefail esp-tool install esp ${ogcFirst}
    test ! -e esp/EFI/eac-nix/systemd-bootx64.efi
    test ! -e esp/loader/entries/eac-nix-gaming.conf
    cmp ${ogc.boot}/shimx64.efi esp/EFI/eac-nix/shimx64.efi
    cmp ${ogc.boot}/mmx64.efi esp/EFI/eac-nix/mmx64.efi
    cmp ${ogc.boot}/grubx64.efi esp/EFI/eac-nix/grubx64.efi
    grep -Fx 'set blsdir=/EFI/eac-nix/entries' esp/EFI/eac-nix/grub.cfg
    grep -Fx 'version 2' esp/EFI/eac-nix/entries/eac-nix-gaming.conf
    cp esp/EFI/eac-nix/entries/eac-nix-gaming.conf original
    if bash -euo pipefail esp-tool install esp ${invalid}; then
      exit 1
    fi
    cmp original esp/EFI/eac-nix/entries/eac-nix-gaming.conf
    bash -euo pipefail esp-tool install esp ${ogcSecond}
    grep -F ${ogcFirst}/init esp/EFI/eac-nix/entries/eac-nix-previous.conf
    grep -Fx 'version 1' esp/EFI/eac-nix/entries/eac-nix-previous.conf
    grep -F ${ogcSecond}/init esp/EFI/eac-nix/entries/eac-nix-gaming.conf
    grep -Fx 'version 2' esp/EFI/eac-nix/entries/eac-nix-gaming.conf
    cmp ${ogcSecond}/kernel "esp/EFI/eac-nix/$(basename ${ogcSecond})/linux.efi"
    touch -t 200001010000 esp/EFI/eac-nix/entries/eac-nix-gaming.conf esp/EFI/eac-nix/shimx64.efi
    bash -euo pipefail esp-tool install esp ${ogcSecond}
    test "$(stat -c %Y esp/EFI/eac-nix/entries/eac-nix-gaming.conf)" = 946684800
    test "$(stat -c %Y esp/EFI/eac-nix/shimx64.efi)" = 946684800
    bash -euo pipefail esp-tool status esp
    bash -euo pipefail esp-tool remove esp
    test ! -e esp/EFI/eac-nix
    test ! -e roots
    test -f esp/EFI/shared/keep
    test -f esp/loader/entries/nixos.conf
    touch "$out"
  '';
  signed-kernel = vendor.kernel;
  ogc-signed-kernel = ogc.kernel;
  boot-next = pkgs.runCommand "eac-nix-boot-next-check" { nativeBuildInputs = [ pkgs.bash pkgs.util-linux ]; } ''
    mkdir -p esp/loader/entries esp/EFI/eac-nix
    printf 'EAC Gaming\n' > esp/loader/entries/eac-nix-gaming.conf
    printf 'EFI\n' > esp/EFI/eac-nix/systemd-bootx64.efi
    cat > firmware <<'FIRMWARE'
    BootOrder: 0004,0005
    Boot0004* Linux Boot Manager HD(1,GPT,aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa,0x800,0x800000)/\EFI\systemd\systemd-bootx64.efi
    Boot0000* NixOS EAC Gaming HD(1,GPT,aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa,0x800,0x800000)/File(\EFI\eac-nix\systemd-bootx64.efi)
    Boot0002* Other EAC HD(1,GPT,bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb,0x800,0x800000)/\EFI\eac-nix\systemd-bootx64.efi
    FIRMWARE
    cat > boot-next <<'SCRIPT'
    esp=esp
    findmnt() { echo /dev/example; }
    lsblk() {
      case "$2" in
        PARTUUID) echo aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa ;;
        PKNAME) echo null ;;
        PARTN) echo 1 ;;
      esac
    }
    efibootmgr() {
      if [[ $1 == -v ]]; then
        cat firmware
      else
        printf '%s\n' "$*" >> calls
      fi
    }
    SCRIPT
    sed -e '/EUID == 0/d' -e 's|/run/eac-nix-esp.lock|./esp.lock|' -e 's/-b \$disk/-e $disk/' \
      ${../scripts/boot-next.sh} >> boot-next
    bash -euo pipefail boot-next
    test "$(cat calls)" = '--bootnext 0000'
    printf 'BootNext: 0004\n' >> firmware
    if bash -euo pipefail boot-next; then
      exit 1
    fi
    test "$(cat calls)" = '--bootnext 0000'
    bash -euo pipefail boot-next --register
    test "$(cat calls)" = '--bootnext 0000'
    sed -i '/^Boot0000\*/d' firmware
    bash -euo pipefail boot-next --register
    test "$(tail -n1 calls)" = '--create-only --disk /dev/null --part 1 --label NixOS EAC Gaming --loader \EFI\eac-nix\systemd-bootx64.efi'

    # Switch ESP to OGC (shimx64.efi) and verify stale CachyOS entry is replaced.
    rm -f esp/loader/entries/eac-nix-gaming.conf esp/EFI/eac-nix/systemd-bootx64.efi
    mkdir -p esp/EFI/eac-nix/entries
    printf 'EAC Gaming\n' > esp/EFI/eac-nix/entries/eac-nix-gaming.conf
    printf 'SHIM\n' > esp/EFI/eac-nix/shimx64.efi
    cat > firmware <<'FIRMWARE'
    BootOrder: 0004
    Boot0004* Linux Boot Manager HD(1,GPT,aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa,0x800,0x800000)/\EFI\systemd\systemd-bootx64.efi
    Boot0000* NixOS EAC Gaming HD(1,GPT,aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa,0x800,0x800000)/File(\EFI\eac-nix\systemd-bootx64.efi)
    FIRMWARE
    : > calls
    bash -euo pipefail boot-next --register
    test "$(head -n1 calls)" = '-b 0000 -B'
    test "$(tail -n1 calls)" = '--create-only --disk /dev/null --part 1 --label NixOS EAC Gaming --loader \EFI\eac-nix\shimx64.efi'
    cat > firmware <<'FIRMWARE'
    BootOrder: 0004
    Boot0001* NixOS EAC Gaming HD(1,GPT,aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa,0x800,0x800000)/File(\EFI\eac-nix\shimx64.efi)
    FIRMWARE
    : > calls
    bash -euo pipefail boot-next
    test "$(cat calls)" = '--bootnext 0001'
    touch "$out"
  '';
  notifications = pkgs.runCommand "eac-nix-notifications-check" { nativeBuildInputs = [ pkgs.bash ]; } ''
    cat > notify <<'SCRIPT'
    status_file=status
    timeout() {
      shift
      "$@"
    }
    notify-send() {
      printf '%s\n' "$@" >> calls
      return 1
    }
    SCRIPT
    cat ${../scripts/update-notify.sh} >> notify
    bash -euo pipefail notify
    test ! -e calls
    for state in building ready failed firmware-failed; do
      printf '%s\n' "$state" > status
      bash -euo pipefail notify
    done
    test "$(grep -Fxc -- '--icon=applications-games' calls)" = 2
    for icon in dialog-error dialog-warning; do
      grep -Fx -- "--icon=$icon" calls
    done
    touch "$out"
  '';
  signed-boot = vendor.boot;
  signed-nvidia = vendor.nvidiaModules;
  nvidia-module-tree = nvidia.system.modulesTree;
  ogc-signed-boot = ogc.boot;
  ogc-signed-extra = ogc.extraModules;
  ogc-signed-nvidia = ogc.nvidiaModules;
  ogc-base-module-tree = amdOgc.system.modulesTree;
  ogc-nvidia-module-tree = nvidiaOgc.system.modulesTree;
  clean-tool = vendor.eacClean;
  clean = pkgs.runCommand "eac-nix-clean-check" {
    nativeBuildInputs = with pkgs; [ bash coreutils gnused util-linux ];
  } ''
    gen_a=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-nixos-system-a
    gen_b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-nixos-system-b
    gen_c=cccccccccccccccccccccccccccccccc-nixos-system-c
    gen_d=dddddddddddddddddddddddddddddddd-nixos-system-d

    mkdir -p esp/loader/entries "esp/EFI/eac-nix/$gen_a" "esp/EFI/eac-nix/$gen_b" \
      "esp/EFI/eac-nix/$gen_c" "esp/EFI/eac-nix/$gen_d" roots
    printf 'EFI\n' > esp/EFI/eac-nix/systemd-bootx64.efi
    printf 'title EAC Gaming\nlinux /EFI/eac-nix/%s/linux.efi\n' "$gen_a" > esp/loader/entries/eac-nix-gaming.conf
    printf 'title EAC Gaming (previous)\nlinux /EFI/eac-nix/%s/linux.efi\n' "$gen_b" > esp/loader/entries/eac-nix-previous.conf
    ln -s /nix/store/"$gen_a" "roots/$gen_a"
    ln -s /nix/store/"$gen_b" "roots/$gen_b"
    ln -s /nix/store/"$gen_c" "roots/$gen_c"
    ln -s /nonexistent/broken-target "roots/$gen_d"

    cat > clean-tool <<'SCRIPT'
    esp=esp
    findmnt() { echo vfat; }
    nix-collect-garbage() { echo gc >> gc-calls; }
    SCRIPT
    sed -e '/EUID == 0/d' \
      -e 's|/run/eac-nix-esp.lock|./esp.lock|' \
      -e 's|/nix/var/nix/gcroots/eac-nix|./roots|' \
      ${../scripts/clean.sh} >> clean-tool

    # Dry run leaves everything untouched and skips GC.
    bash -euo pipefail clean-tool --dry-run
    test -d "esp/EFI/eac-nix/$gen_c"
    test -L "roots/$gen_c"
    test -L "roots/$gen_d"
    test ! -e gc-calls

    # --no-gc removes stale ESP dirs and GC roots (including broken symlinks) without running GC.
    bash -euo pipefail clean-tool --no-gc
    test -d "esp/EFI/eac-nix/$gen_a"
    test -d "esp/EFI/eac-nix/$gen_b"
    test -f esp/EFI/eac-nix/systemd-bootx64.efi
    test -L "roots/$gen_a"
    test -L "roots/$gen_b"
    test ! -e "esp/EFI/eac-nix/$gen_c"
    test ! -e "esp/EFI/eac-nix/$gen_d"
    test ! -L "roots/$gen_c"
    test ! -L "roots/$gen_d"
    test ! -e gc-calls

    # Default run triggers GC while preserving active and previous generations.
    bash -euo pipefail clean-tool
    test "$(wc -l < gc-calls)" = 1
    test -d "esp/EFI/eac-nix/$gen_a"
    test -d "esp/EFI/eac-nix/$gen_b"
    test -f esp/EFI/eac-nix/systemd-bootx64.efi

    # OGC layout preserves EFI/eac-nix/entries while pruning stale generations.
    rm -f esp/loader/entries/eac-nix-gaming.conf esp/loader/entries/eac-nix-previous.conf
    mkdir -p esp/EFI/eac-nix/entries "esp/EFI/eac-nix/$gen_c"
    printf 'title EAC Gaming\nversion 2\nlinux /EFI/eac-nix/%s/linux.efi\n' "$gen_a" > esp/EFI/eac-nix/entries/eac-nix-gaming.conf
    bash -euo pipefail clean-tool --no-gc
    test -d esp/EFI/eac-nix/entries
    test -f esp/EFI/eac-nix/entries/eac-nix-gaming.conf
    test -d "esp/EFI/eac-nix/$gen_a"
    test ! -e "esp/EFI/eac-nix/$gen_b"
    test ! -e "esp/EFI/eac-nix/$gen_c"

    # Missing entries abort safely without deleting anything or running GC.
    rm -f esp/EFI/eac-nix/entries/eac-nix-gaming.conf
    if bash -euo pipefail clean-tool; then
      exit 1
    fi
    test "$(wc -l < gc-calls)" = 1
    test -d "esp/EFI/eac-nix/$gen_a"
    touch "$out"
  '';
}
