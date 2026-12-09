# source_sha256: read a rendered SopsSecret on stdin and print its source-sha256.
#
# Each `ref+sops://<file>#<key>` names a file inside one store bundle of every encrypted
# file, so the bundle's path changes whenever ANY secret is added or edited. Hashing the
# manifest as rendered would then mark every SopsSecret changed. Each reference that names
# an existing file is hashed as its file's content instead, so a secret counts as changed
# only when its own source does. Shared by the post-process command and check-secrets.
source_sha256() {
  local s p h
  s=$(cat)
  while IFS= read -r p; do
    [ -f "$p" ] || continue
    h=$(sha256sum <"$p" | cut -d' ' -f1)
    s=${s//"ref+sops://$p"/"ref+sops://sha256:$h"}
  done < <(printf '%s' "$s" | grep -o 'ref+sops://[^#[:space:]"]*' | sed 's|^ref+sops://||' | sort -u)
  printf '%s' "$s" | sha256sum | cut -d' ' -f1
}
