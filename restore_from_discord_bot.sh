#!/bin/bash
set -euo pipefail

# ====== Konfigurasi / Dependensi ======
need() { command -v "$1" >/dev/null 2>&1 || { echo "Butuh '$1'. Install dulu: $1"; exit 1; }; }
need jq
need curl
command -v stat >/dev/null 2>&1 || true
command -v aria2c >/dev/null 2>&1 || true

BOT_TOKEN="Token_bot_Discord"
DATA_WORLD_FILE="${DATA_WORLD_FILE:-data_world.json}"
API="https://discord.com/api/v10"
CDN="https://cdn.discordapp.com/attachments"
CONCURRENCY="${CONCURRENCY:-8}"

get_size() { if stat --version >/dev/null 2>&1; then stat -c%s "$1"; else stat -f%z "$1"; fi; }

BOT_TOKEN="${BOT_TOKEN:-}"
if [[ -z "$BOT_TOKEN" ]]; then
  read -rsp "Masukkan BOT_TOKEN: " BOT_TOKEN; echo
fi

# ====== Baca data_world.json ======
[[ -s "$DATA_WORLD_FILE" ]] || { echo "File $DATA_WORLD_FILE kosong/tidak ada."; exit 1; }
jq -e 'type=="array"' "$DATA_WORLD_FILE" >/dev/null 2>&1 || { echo "$DATA_WORLD_FILE bukan array JSON valid."; exit 1; }

COUNT=$(jq 'length' "$DATA_WORLD_FILE")
(( COUNT>0 )) || { echo "Tidak ada entry di $DATA_WORLD_FILE"; exit 1; }

echo "Daftar backup:"
for ((i=0; i<COUNT; i++)); do
  name=$(jq -r ".[$i].name" "$DATA_WORLD_FILE")
  bytes=$(jq -r ".[$i].size" "$DATA_WORLD_FILE")
  chunks=$(jq -r ".[$i].total_chunks" "$DATA_WORLD_FILE")
  ch=$(jq -r ".[$i].channel_id" "$DATA_WORLD_FILE")
  mm=$(jq -r ".[$i].meta_message_id // .[$i].message_id // empty" "$DATA_WORLD_FILE")

  # Konversi ukuran ke satuan manusiawi
  if (( bytes >= 1073741824 )); then
    size_fmt=$(printf "%.2f GB" "$(bc -l <<< "$bytes/1073741824")")
  elif (( bytes >= 1048576 )); then
    size_fmt=$(printf "%.2f MB" "$(bc -l <<< "$bytes/1048576")")
  elif (( bytes >= 1024 )); then
    size_fmt=$(printf "%.2f KB" "$(bc -l <<< "$bytes/1024")")
  else
    size_fmt="${bytes} bytes"
  fi

  printf "%2d) %-40s | [%s] | chunks:%s | channel:%s | meta_msg:%s\n" \
    $((i+1)) "$name" "$size_fmt" "$chunks" "$ch" "$mm"
done

read -rp "Pilih nomor yang mau di-restore [1-$COUNT]: " pick
[[ "$pick" =~ ^[0-9]+$ ]] && (( pick>=1 && pick<=COUNT )) || { echo "Pilihan tidak valid."; exit 1; }
idx=$((pick-1))

NAME=$(jq -r ".[$idx].name" "$DATA_WORLD_FILE")
DECLARED_SIZE=$(jq -r ".[$idx].size" "$DATA_WORLD_FILE")
CHANNEL_ID=$(jq -r ".[$idx].channel_id" "$DATA_WORLD_FILE")
META_MESSAGE_ID=$(jq -r ".[$idx].meta_message_id // .[$idx].message_id // empty" "$DATA_WORLD_FILE")

[[ -n "$CHANNEL_ID" && -n "$META_MESSAGE_ID" && "$CHANNEL_ID" != "null" && "$META_MESSAGE_ID" != "null" ]] \
  || { echo "Entry tidak punya channel_id/meta_message_id yang valid."; exit 1; }

read -rp "Folder tujuan (default: ./restore_out): " DEST
DEST=${DEST:-./restore_out}
mkdir -p "$DEST"
OUT_ZIP="${DEST}/${NAME}"
[[ -e "$OUT_ZIP" ]] && OUT_ZIP="${DEST}/${NAME%.zip}.$(date -u +"%Y%m%d_%H%M%SZ").zip"

WORKDIR=$(mktemp -d -t restore_bot_XXXXXXXX)
trap 'rm -rf "$WORKDIR"' EXIT

auth() { echo "Authorization: Bot ${BOT_TOKEN}"; }

# ====== Ambil pesan metadata (ID pesan) lalu unduh attachment 'blob' ======
echo "Mengambil pesan metadata $META_MESSAGE_ID di channel $CHANNEL_ID ..."
META_MSG_JSON="${WORKDIR}/meta_message.json"
curl -fsSL -H "$(auth)" "$API/channels/$CHANNEL_ID/messages/$META_MESSAGE_ID" -o "$META_MSG_JSON"

# ambil attachment url dari pesan metadata (fresh, signed)
META_URL=$(jq -r '.attachments[0].url // empty' "$META_MSG_JSON")
[[ -n "$META_URL" && "$META_URL" != "null" ]] || { echo "Pesan metadata tidak memiliki attachment.url"; exit 1; }

META_FILE="${WORKDIR}/meta.json"
echo "Unduh metadata blob: $META_URL"
curl -fsSL --retry 5 --retry-delay 2 -o "$META_FILE" "$META_URL"
jq -e . "$META_FILE" >/dev/null 2>&1 || { echo "Metadata tidak valid"; exit 1; }

# baca daftar chunk IDs
MAP_COUNT=$(jq '.chunks | length' "$META_FILE")
(( MAP_COUNT>0 )) || { echo "Metadata tidak berisi chunks"; exit 1; }
echo "Total chunks: $MAP_COUNT"

# ====== Bangun peta id->url segar dengan scan message history ======
echo "Membangun peta attachment id -> url (scan histori pesan)..."
NEEDED_IDS=($(jq -r '.chunks[]' "$META_FILE"))
declare -A URLMAP
found=0
page=1
before=""   # pagination

while (( found < MAP_COUNT )); do
  url="$API/channels/$CHANNEL_ID/messages?limit=100"
  [[ -n "$before" ]] && url="$url&before=$before"
  RESP="${WORKDIR}/page_${page}.json"
  curl -fsSL -H "$(auth)" "$url" -o "$RESP"

  num=$(jq 'length' "$RESP")
  (( num==0 )) && break

  # Index-kan url attachment dari page ini
  for ((i=0;i<num;i++)); do
    mid=$(jq -r ".[$i].id" "$RESP")
    # ambil semua attachment di msg ini
    att_len=$(jq ".[$i].attachments | length" "$RESP")
    if (( att_len>0 )); then
      for ((j=0;j<att_len;j++)); do
        aid=$(jq -r ".[$i].attachments[$j].id" "$RESP")
        aurl=$(jq -r ".[$i].attachments[$j].url" "$RESP")
        # simpan kalau aid termasuk NEEDED_IDS
        for need in "${NEEDED_IDS[@]}"; do
          if [[ "$aid" == "$need" && -z "${URLMAP[$aid]:-}" ]]; then
            URLMAP["$aid"]="$aurl"
            ((found++))
            break
          fi
        done
      done
    fi
    last_mid="$mid"
  done

  before="$last_mid"
  ((page++))
done

if (( found < MAP_COUNT )); then
  echo "Gagal menemukan semua attachment url. Ketemu $found dari $MAP_COUNT."
  echo "Pastikan bot punya akses 'Read Message History' di channel $CHANNEL_ID dan channel khusus upload."
  exit 1
fi
echo "Berhasil menyusun URL untuk semua chunk."

# ====== Unduh semua chunk (parallel bila ada aria2c) ======
pad=${#MAP_COUNT}
MANIFEST="${WORKDIR}/manifest.txt"
> "$MANIFEST"
for ((i=0;i<MAP_COUNT;i++)); do
  id="${NEEDED_IDS[$i]}"
  url="${URLMAP[$id]}"
  part="${WORKDIR}/part_$(printf "%0${pad}d" "$i")"
  echo -e "$url\t$part" >> "$MANIFEST"
done

echo "Mulai download $MAP_COUNT chunk..."
if command -v aria2c >/dev/null 2>&1; then
  A2="${WORKDIR}/aria2.txt"
  : > "$A2"
  while IFS=$'\t' read -r url part; do
    cat >> "$A2" <<EOF
$url
  out=$(basename "$part")
  dir=$WORKDIR
EOF
  done < "$MANIFEST"
  aria2c --input-file="$A2" --max-concurrent-downloads="$CONCURRENCY" \
         --split=8 --min-split-size=1M --max-connection-per-server=8 \
         --auto-file-renaming=false --allow-overwrite=true \
         --retry-wait=2 --max-tries=10
else
  # fallback: curl paralel sederhana
  cat "$MANIFEST" | while IFS=$'\t' read -r url part; do
    ( curl -fsSL --retry 5 --retry-delay 2 -o "$part" "$url" & )
    # batasi paralel manual
    while (( $(jobs -r | wc -l) >= CONCURRENCY )); do sleep 0.2; done
  done
  wait
fi

# verifikasi jumlah part
got=$(find "$WORKDIR" -maxdepth 1 -type f -name "part_*" | wc -l | tr -d ' ')
(( got == MAP_COUNT )) || { echo "Part kurang: $got/$MAP_COUNT"; exit 1; }

echo "Menggabungkan -> $OUT_ZIP"
cat "$WORKDIR"/part_* > "$OUT_ZIP"

OUT_SIZE=$(get_size "$OUT_ZIP")
echo "Ukuran hasil: $OUT_SIZE bytes"
if [[ "$DECLARED_SIZE" =~ ^[0-9]+$ ]] && (( DECLARED_SIZE>0 && OUT_SIZE != DECLARED_SIZE )); then
  echo "Peringatan: ukuran tidak sama (deklarasi: $DECLARED_SIZE)."
fi

echo "✅ Restore sukses. File: $OUT_ZIP"
