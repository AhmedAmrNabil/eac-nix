usage() {
  printf '%s\n' 'Usage: eac-nix-esp install ESP SYSTEM | eac-nix-esp {status|remove} ESP'
  exit 2
}

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

(( $# >= 2 )) || usage
operation=$1
esp=$(realpath -e -- "$2")
(( EUID == 0 )) || die "Run as root."
[[ $(findmnt -rn -o FSTYPE --mountpoint "$esp") == vfat ]] ||
  die "ESP must be a mounted vfat filesystem."
[[ -d /sys/firmware/efi ]] || die "Boot the normal system in UEFI mode first."

exec 9>/run/eac-nix-esp.lock
flock -x 9
mode=${EAC_NIX_MODE:-cachyos}
assets="$esp/EFI/eac-nix"
roots=/nix/var/nix/gcroots/eac-nix

cachyos_entry="$esp/loader/entries/eac-nix-gaming.conf"
cachyos_previous="$esp/loader/entries/eac-nix-previous.conf"
ogc_entry="$assets/entries/eac-nix-gaming.conf"
ogc_previous="$assets/entries/eac-nix-previous.conf"

case "$mode" in
  cachyos)
    entry="$cachyos_entry"
    previous="$cachyos_previous"
    ;;
  ogc)
    entry="$ogc_entry"
    previous="$ogc_previous"
    ;;
  *)
    die "Unsupported EAC_NIX_MODE: $mode"
    ;;
esac

case "$operation" in
  install)
    (( $# == 3 )) || usage
    system=$(realpath -e -- "$3")
    [[ $system =~ ^/nix/store/[0-9a-z]{32}-[a-zA-Z0-9._+-]+$ ]] ||
      die "SYSTEM must resolve to a Nix Store system closure."
    [[ -x $system/init && -f $system/initrd && -f $system/kernel-params ]] ||
      die "Incomplete boot closure."
    [[ ! -e $system/append-initrd-secrets ]] || die "Initrd secrets are unsupported."
    params=$(<"$system/kernel-params")
    [[ $params != *$'\n'* && $params != *$'\r'* ]] || die "Invalid kernel command line."
    for required in lockdown=integrity module.sig_enforce=1 iommu.passthrough=0 \
      intel_iommu=on sysctl.kernel.kexec_load_disabled=1 lsm=landlock,lockdown,yama,integrity,bpf; do
      [[ " $params " == *" $required "* ]] || die "Missing EAC parameter: $required"
    done
    sbverify --cert "$EAC_NIX_CERT" "$system/kernel"

    generation=$(basename "$system")
    if [[ $mode == ogc ]]; then
      for f in shimx64.efi mmx64.efi grubx64.efi; do
        [[ -f $EAC_NIX_BOOT_DIR/$f ]] || die "Missing OGC boot binary: $f"
      done
      entry_content=$(printf 'title EAC Gaming\nversion 2\nlinux /EFI/eac-nix/%s/linux.efi\ninitrd /EFI/eac-nix/%s/initrd\noptions init=%s/init %s' \
        "$generation" "$generation" "$system" "$params")
      grub_cfg=$(printf 'set timeout=3\nset blsdir=/EFI/eac-nix/entries\nfunction load_video {\n  insmod all_video\n}\nblscfg')
      if [[ $(readlink "$roots/$generation" || true) == "$system" ]] &&
        cmp -s -- "$entry" <(printf '%s\n' "$entry_content") &&
        cmp -s -- "$assets/grub.cfg" <(printf '%s\n' "$grub_cfg") &&
        cmp -s -- "$system/kernel" "$assets/$generation/linux.efi" &&
        cmp -s -- "$system/initrd" "$assets/$generation/initrd" &&
        cmp -s -- "$EAC_NIX_BOOT_DIR/shimx64.efi" "$assets/shimx64.efi" &&
        cmp -s -- "$EAC_NIX_BOOT_DIR/mmx64.efi" "$assets/mmx64.efi" &&
        cmp -s -- "$EAC_NIX_BOOT_DIR/grubx64.efi" "$assets/grubx64.efi" &&
        [[ ! -e $assets/systemd-bootx64.efi && ! -e $cachyos_entry && ! -e $cachyos_previous ]]; then
        exit 0
      fi
    else
      sbverify --cert "$EAC_NIX_CERT" "$EAC_NIX_LOADER"
      entry_content=$(printf 'title EAC Gaming\nlinux /EFI/eac-nix/%s/linux.efi\ninitrd /EFI/eac-nix/%s/initrd\noptions init=%s/init %s' \
        "$generation" "$generation" "$system" "$params")
      if [[ $(readlink "$roots/$generation" || true) == "$system" ]] &&
        cmp -s -- "$entry" <(printf '%s\n' "$entry_content") &&
        cmp -s -- "$system/kernel" "$assets/$generation/linux.efi" &&
        cmp -s -- "$system/initrd" "$assets/$generation/initrd" &&
        cmp -s -- "$EAC_NIX_LOADER" "$assets/systemd-bootx64.efi" &&
        [[ ! -e $assets/shimx64.efi && ! -e $assets/entries ]]; then
        exit 0
      fi
    fi

    mkdir -p "$roots" "$assets/$generation" "$(dirname "$entry")"
    if [[ $(readlink "$roots/$generation" || true) != "$system" ]]; then
      ln -sfn "$system" "$roots/$generation"
    fi
    for pair in kernel:linux.efi initrd:initrd; do
      src="$system/${pair%:*}"
      dest="$assets/$generation/${pair#*:}"
      if ! cmp -s -- "$src" "$dest"; then
        install -m644 -- "$src" "$dest.tmp"
        cmp -- "$src" "$dest.tmp"
        mv -fT -- "$dest.tmp" "$dest"
      fi
    done

    entry_tmp=$(mktemp "$(dirname "$entry")/.eac-nix.XXXXXXXX")
    loader_tmp=
    previous_tmp=
    grub_cfg_tmp=
    shim_tmps=()
    cleanup() {
      rm -f -- "$entry_tmp" ${loader_tmp:+"$loader_tmp"} ${previous_tmp:+"$previous_tmp"} ${grub_cfg_tmp:+"$grub_cfg_tmp"} "${shim_tmps[@]}"
    }
    trap cleanup EXIT

    if [[ $mode == ogc ]]; then
      for f in shimx64.efi mmx64.efi grubx64.efi; do
        if ! cmp -s -- "$EAC_NIX_BOOT_DIR/$f" "$assets/$f"; then
          tmp=$(mktemp "$assets/.$f.XXXXXXXX")
          shim_tmps+=("$tmp")
          install -m644 -- "$EAC_NIX_BOOT_DIR/$f" "$tmp"
          cmp -- "$EAC_NIX_BOOT_DIR/$f" "$tmp"
          mv -fT -- "$tmp" "$assets/$f"
        fi
      done
      if ! cmp -s -- "$assets/grub.cfg" <(printf '%s\n' "$grub_cfg"); then
        grub_cfg_tmp=$(mktemp "$assets/.grub.cfg.XXXXXXXX")
        printf '%s\n' "$grub_cfg" > "$grub_cfg_tmp"
      fi
    else
      if ! cmp -s -- "$EAC_NIX_LOADER" "$assets/systemd-bootx64.efi"; then
        loader_tmp=$(mktemp "$assets/.loader.XXXXXXXX")
        cat "$EAC_NIX_LOADER" > "$loader_tmp"
        sbverify --cert "$EAC_NIX_CERT" "$loader_tmp"
      fi
    fi

    printf '%s\n' "$entry_content" > "$entry_tmp"
    if [[ -f $entry ]]; then
      old_kernel=$(sed -n 's|^linux /EFI/eac-nix/\([a-zA-Z0-9._+-]*\)/linux\.efi$|\1|p' "$entry")
      if [[ $old_kernel =~ ^[a-z0-9]{32}-[a-zA-Z0-9._+-]+$ && $old_kernel != "$generation" && -f $assets/$old_kernel/initrd ]] &&
        sbverify --cert "$EAC_NIX_CERT" "$assets/$old_kernel/linux.efi"; then
        previous_tmp=$(mktemp "$(dirname "$entry")/.eac-nix.XXXXXXXX")
        if [[ $mode == ogc ]]; then
          sed -e '1s/^title EAC Gaming$/title EAC Gaming (previous)/' -e 's/^version 2$/version 1/' "$entry" > "$previous_tmp"
        else
          sed '1s/^title EAC Gaming$/title EAC Gaming (previous)/' "$entry" > "$previous_tmp"
        fi
      fi
    fi
    sync -f "$esp"
    if [[ -n $loader_tmp ]]; then
      mv -fT -- "$loader_tmp" "$assets/systemd-bootx64.efi"
    fi
    if [[ -n $grub_cfg_tmp ]]; then
      mv -fT -- "$grub_cfg_tmp" "$assets/grub.cfg"
    fi
    if [[ -n $previous_tmp ]]; then
      mv -fT -- "$previous_tmp" "$previous"
    fi
    sync -f "$esp"
    mv -fT -- "$entry_tmp" "$entry"
    if [[ $mode == ogc ]]; then
      rm -f -- "$assets/systemd-bootx64.efi" "$cachyos_entry" "$cachyos_previous"
    else
      rm -rf -- "$assets/shimx64.efi" "$assets/mmx64.efi" "$assets/grubx64.efi" "$assets/grub.cfg" "$assets/entries"
    fi
    sync -f "$esp"
    ;;
  status)
    (( $# == 2 )) || usage
    for path in "$cachyos_entry" "$cachyos_previous" "$ogc_entry" "$ogc_previous" "$assets" "$roots"; do
      if [[ -e $path ]]; then
        ls -ld -- "$path"
        if [[ -d $path ]]; then
          ls -1A -- "$path"
        elif [[ $path == *.conf ]]; then
          sed -n '/^linux /p' "$path"
        fi
      fi
    done
    ;;
  remove)
    (( $# == 2 )) || usage
    rm -f -- "$cachyos_entry" "$cachyos_previous"
    sync -f "$esp"
    rm -rf -- "$assets" "$roots"
    sync -f "$esp"
    ;;
  *) usage ;;
esac
