#!/bin/bash
set -euo pipefail

# ================== KONFIG ==================
# GANTI dengan webhook barumu (rotasi dulu, jangan pakai yang sempat dipublikasikan)
WEBHOOK_URL="https://discord.com/api/webhooks/xxx/xxxx"

# Nama dasar file ZIP
NAMA="backup"

# Prefix nama file chunk (jadi: blob_00000, blob_00001, ...)
CHUNK_PREFIX="blob"

# Ukuran chunk (match contoh kamu)
CHUNK_SIZE=10485504  # 10 MB (sesuai contoh: 10485504)

# Ukuran chunk default aman (<~8MB). Bisa override saat run: CHUNK_SIZE=9500000 ./script.sh
CHUNK_SIZE="${CHUNK_SIZE:-7900000}"

# File history (append setiap run) -- TIDAK DIPAKAI DI VERSI INI
HISTORY_FILE="${HISTORY_FILE:-uploads_history.json}"
# ================== /KONFIG (JANGAN DEIT) ==================

# ================== CEK DEPENDENSI ==================
need() { command -v "$1" >/dev/null 2>&1 || { echo "Butuh '$1', tolong install dulu."; exit 1; }; }
need zip
need curl
need jq
need split
command -v stat >/dev/null 2>&1 || true

# ================== UTIL ==================
get_size() { if stat --version >/dev/null 2>&1; then stat -c%s "$1"; else stat -f%z "$1"; fi; }

with_wait_true() {
  local url="$1"
  if [[ "$url" == *"?"* ]]; then
    [[ "$url" == *"wait=true"* ]] && echo "$url" || echo "${url}&wait=true"
  else
    echo "${url}?wait=true"
  fi
}

_do_upload() {
  local file_path="$1" content_text="$2" url="$3"
  curl -sS -w '\n%{http_code}' -X POST \
    -F "payload_json={\"content\":\"${content_text}\"}" \
    -F "file=@${file_path}" \
    "$url"
}

parse_json_field() { printf '%s' "$1" | jq -r "$2" 2>/dev/null || true; }

re_split() {
  local zip_file="$1" new_size="$2"
  echo "Auto fallback: re-split ke ${new_size} bytes..."
  rm -f ${CHUNK_PREFIX}_* 2>/dev/null || true
  split -b "${new_size}" -d -a 5 "${zip_file}" "${CHUNK_PREFIX}_"
}

split_and_list() {
  echo "Memecah ZIP menjadi potongan ${CHUNK_SIZE} bytes: prefix '${CHUNK_PREFIX}_' ..."
  rm -f ${CHUNK_PREFIX}_* 2>/dev/null || true
  split -b "${CHUNK_SIZE}" -d -a 5 "${ZIP_FILE}" "${CHUNK_PREFIX}_"
  mapfile -t CHUNK_FILES < <(ls -1 "${CHUNK_PREFIX}_"* | sort)
  [[ ${#CHUNK_FILES[@]} -gt 0 ]] || { echo "Tidak ada chunk yang dihasilkan."; exit 1; }
  echo "Total chunk: ${#CHUNK_FILES[@]}"
}

# ================== BUAT ZIP (UTC) ==================
TGL_JAM=$(date -u +"%Y%m%d_%H%M%SZ")
ZIP_FILE="${NAMA}_${TGL_JAM}.zip"

echo "Membuat ZIP: ${ZIP_FILE}"

# Estimasi total ukuran data sebelum dikompres (portable)
du_bytes() {
  # Linux: du -sb; macOS/BSD: du -sk (KB) * 1024
  if du -sb . >/dev/null 2>&1; then
    du -sb "$@" | awk '{sum+=$1} END{print (sum>0)?sum:1}'
  else
    du -sk "$@" | awk '{sum+=$1} END{print ((sum>0)?sum:1)*1024}'
  fi
}

TOTAL_ESTIMATE=$(du_bytes world world_nether world_the_end)
(( TOTAL_ESTIMATE < 1 )) && TOTAL_ESTIMATE=1  # guard
TOTAL_MB=$(( TOTAL_ESTIMATE / 1048576 ))
echo "Perkiraan total data: ${TOTAL_MB} MB"

# Jalankan zip di background --> INI YANG MENGISI ZIP_PID
SECONDS=0
zip -r "${ZIP_FILE}" world world_nether world_the_end >/dev/null &
ZIP_PID=$!

# Animasi + progress ukuran real
spin=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
i=0
while kill -0 "$ZIP_PID" 2>/dev/null; do
  if [[ -f "$ZIP_FILE" ]]; then
    CURRENT_SIZE=$(get_size "$ZIP_FILE")
    PERCENT=$(( CURRENT_SIZE * 100 / TOTAL_ESTIMATE ))
    (( PERCENT > 99 )) && PERCENT=99  # cegah 100% palsu sebelum selesai
    CURRENT_MB=$(( CURRENT_SIZE / 1048576 ))
    printf "\r${spin[i++ % ${#spin[@]}]} Membuat ZIP... %3d%% (%d MB) | %ds" \
      "$PERCENT" "$CURRENT_MB" "$SECONDS"
  else
    printf "\r${spin[i++ % ${#spin[@]}]} Membuat ZIP... (menunggu file...) | %ds" "$SECONDS"
  fi
  sleep 1
done

# Pastikan proses zip sukses
if ! wait "$ZIP_PID"; then
  echo -e "\nGagal membuat ZIP."
  exit 1
fi

ZIP_SIZE=$(get_size "$ZIP_FILE")
ZIP_MB=$(( ZIP_SIZE / 1048576 ))
printf "\r✅ Membuat ZIP selesai dalam %ds, total %d MB\n" "$SECONDS" "$ZIP_MB"


# ================== PECAH & UPLOAD ==================
WAIT_URL="$(with_wait_true "$WEBHOOK_URL")"
split_and_list

ATTACHMENT_IDS=()
CHANNEL_ID=""
GUILD_ID=""

i=0
while [[ $i -lt ${#CHUNK_FILES[@]} ]]; do
  f="${CHUNK_FILES[$i]}"
  echo "Upload ($((i+1))/${#CHUNK_FILES[@]}): ${f}"

#   RESP=$(_do_upload "$f" "Uploading ${f} ($((i+1))/${#CHUNK_FILES[@]})" "$WAIT_URL")
# Kirim attachment bernama "blob" tanpa teks (bersih)
RESP=$(curl -sS -w '\n%{http_code}' -X POST \
-F "payload_json={\"content\":\"\",\"allowed_mentions\":{\"parse\":[]}}" \
-F "file=@${f};filename=blob" \
"$WAIT_URL")

  HTTP_CODE=$(echo "$RESP" | tail -n1)
  BODY=$(echo "$RESP" | sed '$d')

  if [[ "$HTTP_CODE" == 2* ]]; then
    AID=$(parse_json_field "$BODY" '.attachments[0].id // empty')
    CID=$(parse_json_field "$BODY" '.channel_id // empty')
    GID=$(parse_json_field "$BODY" '.guild_id // empty')
    if [[ -z "$AID" ]]; then
      echo "Peringatan: tidak mendapat attachment id. Pastikan webhook pakai ?wait=true."
      echo "HTTP $HTTP_CODE, respon singkat: $(echo "$BODY" | head -c 200)"
      exit 1
    fi
    ATTACHMENT_IDS+=("$AID")
    [[ -z "$CHANNEL_ID" && -n "$CID" ]] && CHANNEL_ID="$CID"
    [[ -z "$GUILD_ID" && -n "$GID" && "$GID" != "null" ]] && GUILD_ID="$GID"
    i=$((i+1))
    continue
  fi

  if [[ "$HTTP_CODE" == "429" ]]; then
    WAIT=$(parse_json_field "$BODY" '.retry_after // 1')
    [[ -z "$WAIT" ]] && WAIT=1
    echo "Rate limit 429, tunggu ${WAIT}s..."
    sleep "$WAIT"
    continue
  fi

  CODE=$(parse_json_field "$BODY" '.code // empty')
  if [[ "$HTTP_CODE" == "413" || "$CODE" == "40005" ]]; then
    echo "Chunk terlalu besar (HTTP ${HTTP_CODE}, code ${CODE})."
    NEW_SIZE=$(( CHUNK_SIZE - CHUNK_SIZE / 10 ))
    [[ $NEW_SIZE -lt 5500000 ]] && { echo "Ukuran fallback terlalu kecil. Hentikan."; exit 1; }
    CHUNK_SIZE=$NEW_SIZE
    re_split "$ZIP_FILE" "$CHUNK_SIZE"
    mapfile -t CHUNK_FILES < <(ls -1 "${CHUNK_PREFIX}_"* | sort)
    ATTACHMENT_IDS=()
    CHANNEL_ID=""
    GUILD_ID=""
    i=0
    echo "Ulang upload dari awal dengan chunkSize=${CHUNK_SIZE}."
    continue
  fi

  echo "Upload gagal (HTTP ${HTTP_CODE}). Cuplikan respon:"
  echo "$BODY" | head -c 400
  exit 1
done

# # ================== TULIS & UPLOAD .blob.json ==================
# chunk_ids_json="[$(printf '"%s",' "${ATTACHMENT_IDS[@]}" | sed 's/,$//')]"
# BLOB_JSON_FILE="${ZIP_FILE%.zip}.blob.json"

# printf '{"name":"%s","size":%s,"chunks":%s,"channel_id":"%s","chunkSize":%s}' \
#   "${ZIP_FILE}" "${ZIP_SIZE}" "${chunk_ids_json}" "${CHANNEL_ID}" "${CHUNK_SIZE}" \
#   > "${BLOB_JSON_FILE}"

# echo "Upload ${BLOB_JSON_FILE} ke Discord..."
# BLOB_RESP=$(_do_upload "${BLOB_JSON_FILE}" "Metadata ${BLOB_JSON_FILE}" "$WAIT_URL")
# BLOB_HTTP=$(echo "$BLOB_RESP" | tail -n1)
# BLOB_BODY=$(echo "$BLOB_RESP" | sed '$d')
# if [[ "$BLOB_HTTP" != 2* ]]; then
#   echo "Gagal upload metadata (.blob.json), HTTP $BLOB_HTTP"; echo "$BLOB_BODY" | head -c 400; exit 1
# fi

# MESSAGE_ID=$(parse_json_field "$BLOB_BODY" '.id // empty')
# [[ -n "$CHANNEL_ID" ]] || CHANNEL_ID=$(parse_json_field "$BLOB_BODY" '.channel_id // empty')
# [[ -n "$GUILD_ID" ]]   || GUILD_ID=$(parse_json_field "$BLOB_BODY" '.guild_id // empty')
# if [[ -z "$MESSAGE_ID" ]]; then
#   echo "Peringatan: gagal mengambil message_id untuk upload ${BLOB_JSON_FILE}."
#   echo "$BLOB_BODY" | head -c 400
#   exit 1
# fi
# ================== TULIS & UPLOAD metadata SEBAGAI "blob" ==================
chunk_ids_json="[$(printf '"%s",' "${ATTACHMENT_IDS[@]}" | sed 's/,$//')]"
BLOB_JSON_FILE="${ZIP_FILE%.zip}.blob.json"

# simpan metadata lokal (opsional, tetap kamu hapus di cleanup)
printf '{"name":"%s","size":%s,"chunks":%s,"channel_id":"%s","chunkSize":%s}' \
  "${ZIP_FILE}" "${ZIP_SIZE}" "${chunk_ids_json}" "${CHANNEL_ID}" "${CHUNK_SIZE}" \
  > "${BLOB_JSON_FILE}"

echo 'Upload metadata sebagai attachment bernama "blob"...'
BLOB_RESP=$(curl -sS -w '\n%{http_code}' -X POST \
  -F 'payload_json={"content":"","allowed_mentions":{"parse":[]}}' \
  -F "file=@${BLOB_JSON_FILE};filename=blob" \
  "$WAIT_URL")

BLOB_HTTP=$(echo "$BLOB_RESP" | tail -n1)
BLOB_BODY=$(echo "$BLOB_RESP" | sed '$d')
if [[ "$BLOB_HTTP" != 2* ]]; then
  echo "Gagal upload metadata (blob), HTTP $BLOB_HTTP"; echo "$BLOB_BODY" | head -c 400; exit 1
fi


# MESSAGE_ID=$(parse_json_field "$BLOB_BODY" '.id // empty')
# [[ -n "$CHANNEL_ID" ]] || CHANNEL_ID=$(parse_json_field "$BLOB_BODY" '.channel_id // empty')
# [[ -n "$GUILD_ID" ]]   || GUILD_ID=$(parse_json_field "$BLOB_BODY" '.guild_id // empty')
# if [[ -z "$MESSAGE_ID" ]]; then
#   echo "Peringatan: gagal mengambil message_id untuk upload metadata 'blob'."
#   echo "$BLOB_BODY" | head -c 400
#   exit 1
# fi

# Ambil ATTACHMENT ID (ID FILE) sebagai "message_id" yang kamu inginkan
ATTACHMENT_ID_META=$(parse_json_field "$BLOB_BODY" '.attachments[0].id // empty')
[[ -z "$ATTACHMENT_ID_META" ]] && { echo "Gagal ambil attachment id dari respons metadata."; exit 1; }

# Tetap ambil channel_id/guild_id bila belum ada (opsional)
[[ -n "$CHANNEL_ID" ]] || CHANNEL_ID=$(parse_json_field "$BLOB_BODY" '.channel_id // empty')
[[ -n "$GUILD_ID" ]]   || GUILD_ID=$(parse_json_field "$BLOB_BODY" '.guild_id // empty')

# Set MESSAGE_ID MENJADI ATTACHMENT ID (bukan ID pesan)
MESSAGE_ID="$ATTACHMENT_ID_META"

# ================== data_world.json (APPEND, aman & atomik) ==================
DATA_WORLD_FILE="data_world.json"

# Bangun entry terbaru
entry=$(jq -n \
  --arg name "$ZIP_FILE" \
  --argjson size "$ZIP_SIZE" \
  --argjson total_chunks "${#CHUNK_FILES[@]}" \
  --arg channel_id "$CHANNEL_ID" \
  --arg message_id "$MESSAGE_ID" \
  '{name:$name, size:$size, total_chunks:$total_chunks, channel_id:$channel_id, message_id:$message_id}')

# Jika file belum ada / kosong / tidak valid → inisialisasi sebagai array kosong
if [[ ! -s "$DATA_WORLD_FILE" ]] || ! jq -e 'type=="array"' "$DATA_WORLD_FILE" >/dev/null 2>&1; then
  echo "[]" > "$DATA_WORLD_FILE"
fi

# Append entry secara atomik (tanpa race condition)
tmp=$(mktemp)
if jq --argjson e "$entry" '. + [$e]' "$DATA_WORLD_FILE" > "$tmp"; then
  mv -f "$tmp" "$DATA_WORLD_FILE"
  echo "Ditulis/append: ${DATA_WORLD_FILE}"
else
  echo "Gagal update ${DATA_WORLD_FILE}"
  rm -f "$tmp"
  exit 1
fi


# ================== CLEANUP AKHIR (optimal) ==================
echo "Membersihkan artefak lokal..."
# hapus chunk (jaga-jaga)
find . -maxdepth 1 -type f -name "${CHUNK_PREFIX}_*" -delete 2>/dev/null || true
# hapus ZIP & blob.json lokal
[[ -f "$ZIP_FILE" ]] && rm -f "$ZIP_FILE"
[[ -f "$BLOB_JSON_FILE" ]] && rm -f "$BLOB_JSON_FILE"
# tidak ada summary/history/.bak/.lock yang dibuat pada versi ini
echo "Cleanup selesai ✅"

# ================== INFO RINGKAS ==================
if [[ -n "$GUILD_ID" && "$GUILD_ID" != "null" ]]; then
  MSG_LINK="https://discord.com/channels/${GUILD_ID}/${CHANNEL_ID}/${MESSAGE_ID}"
else
  MSG_LINK="https://discord.com/channels/${CHANNEL_ID}/${MESSAGE_ID}"
fi

echo "SEMUA SELESAI ✅"
echo "Data world: ${DATA_WORLD_FILE}"
echo "Upload URL (pesan metadata): ${MSG_LINK}"
echo "Ukuran chunk (akhir): ${CHUNK_SIZE} bytes"
echo "Total chunk: ${#CHUNK_FILES[@]}"
echo "Ukuran ZIP (asli, sebelum dihapus): ${ZIP_SIZE} bytes"
echo "Selesai pada: $(date -u +"%Y-%m-%dT%H:%M:%SZ") UTC"
