usage() {
  printf '%s\n' 'Usage: sudo eac-clean [--no-gc] [--dry-run] [--esp PATH]'
}

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

run_gc=1
dry_run=0
esp=${esp:-/boot}

while (( $# > 0 )); do
  case "$1" in
    --no-gc)
      run_gc=0
      shift
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    --esp)
      (( $# >= 2 )) || { usage >&2; exit 2; }
      esp=$2
      shift 2
      ;;
    --esp=*)
      esp=${1#*=}
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
done

(( EUID == 0 )) || die "Run as root."
esp=$(realpath -e -- "$esp")
[[ $(findmnt -rn -o FSTYPE --mountpoint "$esp") == vfat ]] ||
  die "ESP must be a mounted vfat filesystem."

exec 9>/run/eac-nix-esp.lock
flock -x 9

assets="$esp/EFI/eac-nix"
roots=/nix/var/nix/gcroots/eac-nix

declare -A keep=()
keep_list=()
for entry in \
  "$esp/loader/entries/eac-nix-gaming.conf" \
  "$esp/loader/entries/eac-nix-previous.conf" \
  "$assets/entries/eac-nix-gaming.conf" \
  "$assets/entries/eac-nix-previous.conf"; do
  [[ -f $entry ]] || continue
  gen=$(sed -n 's|^linux /EFI/eac-nix/\([a-zA-Z0-9._+-]*\)/linux\.efi$|\1|p' "$entry")
  if [[ $gen =~ ^[0-9a-z]{32}-[a-zA-Z0-9._+-]+$ && -z ${keep[$gen]+x} ]]; then
    keep[$gen]=1
    keep_list+=("$gen")
  fi
done

(( ${#keep_list[@]} > 0 )) || die "No EAC entries found; aborting."

is_kept() {
  [[ $1 =~ ^[0-9a-z]{32}-[a-zA-Z0-9._+-]+$ && -n ${keep[$1]+x} ]]
}

printf 'Keeping: %s\n' "${keep_list[*]}"

shopt -s nullglob
esp_changed=0

if [[ -d $assets ]]; then
  for dir in "$assets"/*/; do
    dir=${dir%/}
    gen=${dir##*/}
    [[ $gen == entries ]] && continue
    if ! is_kept "$gen"; then
      if (( dry_run )); then
        printf 'Would remove: %s\n' "$dir"
      else
        printf 'Removing: %s\n' "$dir"
        rm -rf -- "$dir"
        esp_changed=1
      fi
    fi
  done
fi

if [[ -d $roots ]]; then
  for root in "$roots"/*; do
    gen=${root##*/}
    if ! is_kept "$gen"; then
      if (( dry_run )); then
        printf 'Would remove: %s\n' "$root"
      else
        printf 'Removing: %s\n' "$root"
        rm -rf -- "$root"
      fi
    fi
  done
fi

if (( esp_changed )); then
  sync -f "$esp"
fi

exec 9>&-

if (( run_gc )); then
  if (( dry_run )); then
    printf 'Would run: nix-collect-garbage\n'
  else
    nix-collect-garbage
  fi
fi
