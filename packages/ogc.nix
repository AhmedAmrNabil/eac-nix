{ pkgs, lib }:
let
  sources = builtins.fromJSON (builtins.readFile ./ogc-sources.json);
  inherit (sources) release driverVersion;
  version = lib.head (lib.splitString "-" release);

  fetchLayer = repo: digest: pkgs.fetchurl {
    name = "${repo}-${digest}.tar.gz";
    url = "https://ghcr.io/v2/ublue-os/${repo}/blobs/sha256:${digest}";
    curlOptsList = [
      "-H"
      "Authorization: Bearer QQ=="
    ];
    sha256 = digest;
  };

  akmods = pkgs.stdenvNoCC.mkDerivation {
    pname = "ublue-ogc-akmods";
    inherit version;
    src = fetchLayer "akmods" sources.akmods.digest;
    sourceRoot = ".";
    unpackCmd = "tar -xzf $curSrc";
    installPhase = "cp -a . $out";
    dontFixup = true;
  };

  ca = pkgs.runCommand "ublue-ogc-ca" {
    nativeBuildInputs = with pkgs; [ rpm cpio openssl ];
  } ''
    rpm2cpio ${akmods}/rpms/ublue-os/${sources.akmods.addons} | cpio -idm --quiet
    mkdir "$out"
    install -Dm644 etc/pki/akmods/certs/akmods-ublue.der "$out/akmods-ublue.der"
    openssl x509 -inform DER -in "$out/akmods-ublue.der" -out "$out/akmods-ublue.crt"
    for spec in crt:PEM der:DER; do
      fp=$(openssl x509 -in "$out/akmods-ublue.''${spec%:*}" -inform "''${spec#*:}" -noout -fingerprint -sha256)
      test "''${fp#*=}" = "${sources.ublueCaFingerprint}"
    done
  '';

  entries = lib.filter (line: line != "") (lib.splitString "\n" (builtins.readFile ./ogc-kernel-features.txt));
  features = builtins.listToAttrs (map (line:
    let fields = builtins.match "([^=]+)=(.*)" line;
    in lib.nameValuePair (builtins.elemAt fields 0) (builtins.elemAt fields 1)
  ) entries);
  kernelConfig = rec {
    isSet = option: builtins.hasAttr option features;
    getValue = option: features.${option} or null;
    isYes = option: getValue option == "y";
    isModule = option: getValue option == "m";
    isNo = option: getValue option == "n";
    isEnabled = option: isYes option || isModule option;
    isDisabled = option: !isSet option || isNo option;
  };

  kernel = lib.makeOverridable ({ kernelPatches ? [ ], randstructSeed ? "", features ? { } }:
    assert lib.assertMsg (kernelPatches == [ ] && randstructSeed == "")
      "eac-nix uses an immutable vendor kernel and does not support kernel patches or a randstruct seed.";
    pkgs.runCommand "linux-ogc-${release}" {
      nativeBuildInputs = with pkgs; [ rpm cpio sbsigntool kmod ];
      passthru = {
        features = features // {
          ia32Emulation = kernelConfig.isYes "IA32_EMULATION";
          efiBootStub = kernelConfig.isYes "EFI_STUB";
        };
        inherit version;
        modDirVersion = release;
        buildDTBs = false;
        target = "bzImage";
        configfile = pkgs.writeText "ogc-kernel-config" (lib.concatMapStrings (line: "CONFIG_${line}\n") entries);
        config = kernelConfig;
        kernelOlder = lib.versionOlder version;
        kernelAtLeast = lib.versionAtLeast version;
      };
    } ''
      rpm2cpio ${akmods}/kernel-rpms/kernel-core-${release}.rpm | cpio -idm --quiet
      rpm2cpio ${akmods}/kernel-rpms/kernel-modules-${release}.rpm | cpio -idm --quiet
      m=lib/modules/${release}
      sbverify --cert ${ca}/akmods-ublue.crt "$m/vmlinuz"
      sed -n 's/^CONFIG_//p' "$m/config" > features
      cmp features ${./ogc-kernel-features.txt}
      install -Dm644 "$m/vmlinuz" "$out/bzImage"
      rm -rf "$m"/{vmlinuz,.vmlinuz.hmac,build,source,updates,weak-updates,systemtap}
      mkdir -p "$out/lib/modules"
      cp -a "$m" "$out/lib/modules/${release}"
      chmod -R u+w "$out/lib/modules/${release}"
      depmod -b "$out" ${release}
    ''
  ) { };

  verifyModules = dir: ''
    for module in $(find "${dir}" -type f -name '*.ko*'); do
      vermagic=$(modinfo -F vermagic "$module")
      test "''${vermagic%% *}" = "${release}"
      case "$module" in
        *.ko.xz) xz -dc -- "$module" ;;
        *.ko.zst) zstd -dc -- "$module" ;;
        *.ko.gz) gzip -dc -- "$module" ;;
        *.ko) cat -- "$module" ;;
        *) echo "Unsupported module compression: $module" >&2; exit 1 ;;
      esac | python3 ${../scripts/module-signature.py} module.ko signature.der
      openssl cms -verify -binary -inform DER -in signature.der -content module.ko \
        -certfile ${ca}/akmods-ublue.crt -nointern -noverify -out /dev/null
    done
  '';

  extraModules = pkgs.runCommand "ublue-ogc-extra-kmods-${release}" {
    nativeBuildInputs = with pkgs; [ rpm cpio kmod openssl python3 xz zstd gzip ];
  } ''
    for rpm_file in \
      ${akmods}/rpms/kmods/${sources.akmods.xoneKmod} \
      ${akmods}/rpms/kmods/${sources.akmods.xpadneoKmod} \
      ${akmods}/rpms/kmods/${sources.akmods.v4l2loopbackKmod}; do
      rpm2cpio "$rpm_file" | cpio -idm --quiet
    done
    d="lib/modules/${release}/extra"
    test -f "$d/xone/xone_dongle.ko.xz"
    test -f "$d/xone/xone_gip_gamepad.ko.xz"
    test -f "$d/xpadneo/hid-xpadneo.ko.xz"
    test -f "$d/v4l2loopback/v4l2loopback.ko.xz"
    ${verifyModules "$d"}
    mkdir -p "$out/lib/modules/${release}"
    cp -a "$d" "$out/lib/modules/${release}/extra"
  '';

  xoneFirmware = pkgs.runCommand "ublue-ogc-xone-firmware-${release}" {
    nativeBuildInputs = with pkgs; [ rpm cpio ];
  } ''
    rpm2cpio ${akmods}/rpms/common/${sources.akmods.xoneCommon} | cpio -idm --quiet
    mkdir -p "$out/lib/firmware"
    cp -a usr/lib/firmware/xow_dongle*.bin "$out/lib/firmware/"
  '';

  xpadneoUdevRules = pkgs.runCommand "ublue-ogc-xpadneo-udev-${release}" {
    nativeBuildInputs = with pkgs; [ rpm cpio ];
  } ''
    rpm2cpio ${akmods}/rpms/common/${sources.akmods.xpadneoCommon} | cpio -idm --quiet
    mkdir -p "$out/lib/udev/rules.d"
    cp -a usr/lib/udev/rules.d/*.rules "$out/lib/udev/rules.d/"
  '';

  baseModulesTree = pkgs.runCommand "ogc-modules-tree-${release}" {
    nativeBuildInputs = [ pkgs.kmod ];
  } ''
    mkdir -p "$out"
    cp -a ${kernel}/lib "$out/"
    chmod -R u+w "$out/lib/modules/${release}"
    cp -a ${extraModules}/lib/modules/${release}/extra "$out/lib/modules/${release}/"
    depmod -b "$out" ${release}
  '';

  nvidiaModules = pkgs.runCommand "ublue-ogc-nvidia-open-${driverVersion}" {
    nativeBuildInputs = with pkgs; [ gnutar gzip rpm cpio kmod openssl python3 xz zstd ];
    src = fetchLayer "akmods-nvidia-open" sources.nvidiaAkmods.digest;
  } ''
    tar -xzf "$src" "rpms/kmods/${sources.nvidiaAkmods.kmod}"
    rpm2cpio "rpms/kmods/${sources.nvidiaAkmods.kmod}" | cpio -idm --quiet
    d="lib/modules/${release}/extra/nvidia"
    for name in nvidia nvidia-drm nvidia-modeset nvidia-uvm nvidia-peermem; do
      test -f "$d/$name.ko.xz"
      test "$(modinfo -F version "$d/$name.ko.xz")" = "${driverVersion}"
    done
    ${verifyModules "$d"}
    mkdir -p "$out/lib/modules/${release}/extra"
    cp -a "$d" "$out/lib/modules/${release}/extra/nvidia"
  '';

  nvidiaModulesTree = pkgs.runCommand "ogc-modules-with-nvidia-${release}" {
    nativeBuildInputs = [ pkgs.kmod ];
  } ''
    mkdir -p "$out"
    cp -a ${baseModulesTree}/lib "$out/"
    chmod -R u+w "$out/lib/modules/${release}"
    cp -a ${nvidiaModules}/lib/modules/${release}/extra/nvidia "$out/lib/modules/${release}/extra/"
    depmod -b "$out" ${release}
  '';

  boot = pkgs.stdenvNoCC.mkDerivation {
    pname = "fedora-ogc-boot-chain";
    version = "shim-${sources.fedora.shim.version}-${sources.fedora.shim.release}+grub-${sources.fedora.grub.version}-${sources.fedora.grub.release}";
    srcs = [
      (pkgs.fetchurl {
        inherit (sources.fedora.shim) url hash;
      })
      (pkgs.fetchurl {
        inherit (sources.fedora.grub) url hash;
      })
    ];
    sourceRoot = ".";
    nativeBuildInputs = with pkgs; [ rpm cpio ];
    unpackCmd = "rpm2cpio $curSrc | cpio -idm --quiet";
    installPhase = ''
      shim=usr/lib/efi/shim/${sources.fedora.shim.version}-${sources.fedora.shim.release}/EFI/fedora
      grub="usr/lib/efi/grub2/1:${sources.fedora.grub.version}-${sources.fedora.grub.release}/EFI/fedora"
      install -Dm644 -t "$out" "$shim/shimx64.efi" "$shim/mmx64.efi" "$grub/grubx64.efi"
    '';
    dontFixup = true;
  };
in
{
  inherit
    ca
    kernel
    extraModules
    xoneFirmware
    xpadneoUdevRules
    baseModulesTree
    nvidiaModules
    nvidiaModulesTree
    boot
    ;
  espTool = pkgs.writeShellApplication {
    name = "eac-nix-esp";
    runtimeInputs = with pkgs; [ coreutils diffutils gnused util-linux sbsigntool ];
    text = ''
      export EAC_NIX_MODE=ogc
      export EAC_NIX_CERT=${ca}/akmods-ublue.crt
      export EAC_NIX_BOOT_DIR=${boot}
      ${builtins.readFile ../scripts/esp.sh}
    '';
  };
  enrollMok = pkgs.writeShellApplication {
    name = "eac-nix-enroll-mok";
    runtimeInputs = with pkgs; [ coreutils gnugrep mokutil ];
    text = ''
      cert=${ca}/akmods-ublue.der
      if mokutil --test-key "$cert" 2>/dev/null | grep -qi "already enrolled"; then
        printf 'Universal Blue OGC MOK is already enrolled (%s).\n' "$cert"
        exit 0
      fi
      printf 'Enrolling Universal Blue OGC MOK (%s).\n' "$cert"
      printf 'Choose a one-time password; enter it in MokManager on the next reboot.\n'
      mokutil --import "$cert"
      printf 'Run sudo eac-nix-boot-next && sudo reboot, then choose "Enroll MOK" in MokManager.\n'
    '';
  };
  nvidiaDriver =
    ((pkgs.linuxPackages.nvidiaPackages.mkDriver {
      version = driverVersion;
      sha256_64bit = sources.driverHash;
      useSettings = false;
      usePersistenced = false;
    }).override { firmware = true; }).overrideAttrs (previous: {
      passthru = previous.passthru // {
        open = nvidiaModules;
      };
    });
}
