die() {
  printf '%s\n' "$*" >&2
  exit 1
}

mode=${1:-next}
if (( $# > 1 )) || [[ $mode != next && $mode != --register ]]; then
  die "Usage: sudo eac-nix-boot-next [--register]"
fi
(( EUID == 0 )) || die "Run as root."
exec 9>/run/eac-nix-esp.lock
flock -x 9

if [[ -s $esp/EFI/eac-nix/entries/eac-nix-gaming.conf && -s $esp/EFI/eac-nix/shimx64.efi ]]; then
  loader='\EFI\eac-nix\shimx64.efi'
  other_loader='\EFI\eac-nix\systemd-bootx64.efi'
  loader_desc='OGC (Fedora shim + GRUB)'
elif [[ -s $esp/loader/entries/eac-nix-gaming.conf && -s $esp/EFI/eac-nix/systemd-bootx64.efi ]]; then
  loader='\EFI\eac-nix\systemd-bootx64.efi'
  other_loader='\EFI\eac-nix\shimx64.efi'
  loader_desc='CachyOS'
elif [[ -s $esp/loader/entries/eac-nix-gaming.conf || -s $esp/EFI/eac-nix/entries/eac-nix-gaming.conf ]]; then
  die "The EAC EFI loader is missing."
else
  die "Deploy EAC first."
fi

device=$(findmnt -rn -o SOURCE --mountpoint "$esp")
partuuid=$(lsblk -dnro PARTUUID "$device")
[[ $partuuid =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]] ||
  die "The ESP must be on a GPT partition."
entries=$(efibootmgr -v)

matches=()
stale_matches=()
active=
for_line='^Boot([[:xdigit:]]{4})(\*)?[[:space:]]'
while IFS= read -r line; do
  lower=${line,,}
  if [[ $lower == *",gpt,${partuuid,,},"* && $line =~ $for_line ]]; then
    if [[ $lower == *"/${loader,,}" || $lower == *"/${loader,,}"[[:space:]]* ||
          $lower == *"/file(${loader,,})"* ]]; then
      matches+=("${BASH_REMATCH[1]}")
      active=${BASH_REMATCH[2]}
    elif [[ $lower == *"/${other_loader,,}" || $lower == *"/${other_loader,,}"[[:space:]]* ||
            $lower == *"/file(${other_loader,,})"* ]]; then
      stale_matches+=("${BASH_REMATCH[1]}")
    fi
  fi
done <<< "$entries"

if [[ $mode == --register ]]; then
  for stale in "${stale_matches[@]}"; do
    efibootmgr -b "$stale" -B
  done
  if (( ${#matches[@]} == 0 )); then
    parent=$(lsblk -dnro PKNAME "$device")
    disk="/dev/$parent"
    part=$(lsblk -dnro PARTN "$device")
    [[ -b $disk && $part =~ ^[0-9]+$ ]] || die "Cannot determine the disk and partition for the mounted ESP."
    efibootmgr --create-only --disk "$disk" --part "$part" \
      --label 'NixOS EAC Gaming' --loader "$loader"
    exit 0
  fi
fi

(( ${#matches[@]} == 1 )) || die "Expected one active EAC firmware entry on the mounted ESP."
[[ $active == '*' ]] || die "The EAC firmware entry on the mounted ESP is inactive."
[[ $mode != --register ]] || exit 0
[[ $entries != BootNext:* && $entries != *$'\n'BootNext:* ]] ||
  die "A firmware BootNext is already configured."
efibootmgr --bootnext "${matches[0]}"
printf '%s\n' "The next boot uses the ${loader_desc} loader. Select EAC Gaming in its menu."
