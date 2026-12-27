#!/bin/sh
# ============================================================================
#  usb_capacity_test.sh — тест реального объёма USB-флешки (Linux)
#  POSIX sh: работает в bash, dash, ash/busybox (Alpine) без переустановки.
#  Только встроенные средства: lsblk, dd, stat, awk, sed, mount/umount,
#  findmnt, blockdev, sync, date.  Внешние утилиты (jq, python) НЕ нужны.
# ============================================================================
set -u

# ------------------------------ параметры -----------------------------------
BLOCK_BYTES=268435456         # 256 МБ — блок записи (крупнее = меньше накладных расходов)
BLOCK_BS=256M                 # то же в виде аргумента dd
SYNC_EVERY_FAST=8             # быстрый режим: сброс на носитель раз в 8 блоков (2 ГБ)
LIMIT_FACTOR=1.5              # предел безопасности: заявленный объём × 1.5

MB=1048576
GB=1073741824
TB=1099511627776

# ------------------------------ проверка прав -------------------------------
if [ "$(id -u)" -ne 0 ]; then
  echo "ОШИБКА: скрипт нужно запускать от root (sudo)." >&2
  echo "Причина: монтирование/размонтирование и запись в корень тома, а также" >&2
  echo "сброс буферов на носитель требуют прав администратора." >&2
  echo "Запуск: sudo ./usb_capacity_test.sh" >&2
  exit 1
fi

# --------------------- проверка наличия нужных средств ----------------------
for t in lsblk dd stat awk sed mount umount findmnt blockdev date sync; do
  if ! command -v "$t" >/dev/null 2>&1; then
    echo "ОШИБКА: не найдена утилита '$t'." >&2
    echo "Установите пакет (util-linux / coreutils / busybox), затем повторите запуск." >&2
    exit 1
  fi
done

# ---------------------------------------------------------------------------
# Защита от засыпания: на время работы не даём системе гасить экран,
# уходить в сон/гибернацию и блокировать сеанс.
#   1) systemd-inhibit (systemd-дистрибутивы) — перезапускаем себя под ним;
#   2) запасной вариант для X11 — xset s off -dpms (возвращаем в cleanup).
# ---------------------------------------------------------------------------
if [ -z "${USB_TEST_INHIBITED:-}" ] && command -v systemd-inhibit >/dev/null 2>&1; then
  if systemd-inhibit --list >/dev/null 2>&1; then
    export USB_TEST_INHIBITED=1
    echo "Блокирую сон, гибернацию и выключение экрана (systemd-inhibit) на время работы..."
    exec systemd-inhibit --what=idle:sleep:handle-lid-switch \
      --who="usb_capacity_test" --why="Тест реального объёма USB-флешки" \
      --mode=block "$0" "$@"
  fi
fi
XSET_USED=0
if [ -z "${USB_TEST_INHIBITED:-}" ] && [ -n "${DISPLAY:-}" ] && command -v xset >/dev/null 2>&1; then
  if xset s off -dpms >/dev/null 2>&1; then XSET_USED=1; fi
fi
if [ -z "${USB_TEST_INHIBITED:-}" ] && [ "$XSET_USED" -eq 0 ]; then
  echo "ВНИМАНИЕ: не удалось заблокировать сон/выключение экрана (нет systemd-inhibit и xset)." >&2
  echo "Не отходите от компьютера во время теста." >&2
fi

# -------------------------------- утилиты -----------------------------------
# Достаёт значение ключа KEY="value" из строки вывода lsblk -P.
# Префиксный пробел нужен, чтобы первый ключ NAME= ловился так же, как остальные.
field() {
  printf ' %s\n' "$1" | sed -n "s/.* $2=\"\([^\"]*\)\".*/\1/p"
}

# Деление с выводом двух знаков после точки.
# calc_num <число байт> <делитель>
calc_num() {
  awk -v a="$1" -v b="$2" 'BEGIN { printf "%.2f", a / b }'
}

# Сравнение вещественных: cmp_gt <a> <b> -> 0, если a > b
cmp_gt() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'
}

# Прогресс-бар в одной строке: [####....] 12.3%  5.12 / 232.89 GB  68.0 MB/s
# $1 — записано байт, $2 — заявленный объём, $3 — скорость в МБ/с
draw_bar() {
  awk -v w="$1" -v t="$2" -v s="$3" 'BEGIN {
    gb = 1073741824;
    pct = (t > 0) ? w / t * 100 : 0; if (pct > 100) pct = 100;
    n = int(pct / 100 * 30);
    bar = ""; for (i = 0; i < n; i++) bar = bar "#"; for (i = n; i < 30; i++) bar = bar ".";
    printf "\r[%s] %5.1f%%  %7.2f / %7.2f GB  %6.1f MB/s   ", bar, pct, w / gb, t / gb, s;
  }'
}

# Преобразование человекопонятного размера lsblk (например "7.5G") в байты
# (используется только как резерв, если blockdev не сработал).
human_to_bytes() {
  awk -v s="$1" 'BEGIN {
    n = s; sub(/[A-Za-z]+$/, "", n) + 0;
    u = s; gsub(/^[0-9.]+/, "", u);
    if (u == "B") m = 1;
    else if (u == "K") m = 1024;
    else if (u == "M") m = 1048576;
    else if (u == "G") m = 1073741824;
    else if (u == "T") m = 1099511627776;
    else m = 1;
    printf "%.0f", n * m;
  }'
}

printf '\n===========================================================\n'
printf '  ТЕСТ РЕАЛЬНОГО ОБЪЁМА USB-ФЛЕШКИ (Linux)\n'
printf '===========================================================\n'

# ---------------------------------------------------------------------------
# 1. Определяем системный диск, чтобы его исключить.
#    Корень "/" ищем через findmnt, затем поднимаемся к родительскому диску.
# ---------------------------------------------------------------------------
root_src=$(findmnt -no SOURCE / 2>/dev/null | head -n1)
root_disk=""
if [ -n "${root_src:-}" ]; then
  root_disk=$(lsblk -no PKNAME "$root_src" 2>/dev/null | head -n1 | tr -d ' ')
  if [ -z "$root_disk" ]; then
    # резерв: снимаем номер раздела и суффикс p (nvme0n1p2 -> nvme0n1)
    root_disk=$(basename "$root_src" | sed 's/[0-9][0-9]*$//; s/p$//')
  fi
fi

# ---------------------------------------------------------------------------
# 2. Поиск съёмных USB-флешек.
#    lsblk -P даёт пары KEY="value" (одна строка — одно устройство).
#    Отбор: TYPE="disk" и (TRAN="usb" или RM="1"), без системного диска.
# ---------------------------------------------------------------------------
LSBLK_OUT=$(lsblk -P -o NAME,SIZE,TYPE,TRAN,RM,MOUNTPOINT,MODEL 2>/dev/null) || {
  echo "ОШИБКА: lsblk не отработал (возможно, устаревшая версия без -P)." >&2
  exit 1
}

entries=""      # строки вида: N|/dev/sdX|<байт>|<челов.размер>|<модель>|<точка монтирования>
count=0

OLD_IFS=$IFS
IFS='
'
for line in $LSBLK_OUT; do
  IFS=$OLD_IFS
  [ -z "$line" ] && { IFS='
'; continue; }

  e_name=$(field "$line" NAME)
  e_type=$(field "$line" TYPE)
  e_tran=$(field "$line" TRAN)
  e_rm=$(field "$line" RM)
  e_mp=$(field "$line" MOUNTPOINT)
  e_model=$(field "$line" MODEL)
  e_size=$(field "$line" SIZE)

  IFS='
'

  [ "$e_type" = "disk" ] || continue
  if [ "$e_tran" != "usb" ] && [ "$e_rm" != "1" ]; then continue; fi
  [ "$e_name" = "$root_disk" ] && continue
  [ -z "$e_name" ] && continue

  dev="/dev/$e_name"
  bytes=$(blockdev --getsize64 "$dev" 2>/dev/null | tr -d ' ')
  [ -z "$bytes" ] && bytes=$(lsblk -bno SIZE "$dev" 2>/dev/null | head -n1 | tr -d ' ')
  if [ -z "$bytes" ] || [ "$bytes" = "0" ]; then
    bytes=$(human_to_bytes "$e_size")
  fi
  [ -z "$e_model" ] && e_model="н/д"

  count=$((count + 1))
  entries="$entries$count|$dev|$bytes|$e_size|$e_model|$e_mp
"
done
IFS=$OLD_IFS

if [ "$count" -eq 0 ]; then
  echo "Съёмные USB-накопители не найдены."
  echo "Проверьте, что флешка подключена (и видна как USB: lsblk -o NAME,TRAN,RM)."
  exit 2
fi

printf '\nНайденные съёмные USB-устройства:\n'
printf '%s' "$entries" | while IFS='|' read -r idx dev bytes huname model mp; do
  [ -z "$idx" ] && continue
  if [ -n "$mp" ]; then mp_txt="$mp"; else mp_txt="не смонтировано"; fi
  printf '  [%s] %s  %s\n' "$idx" "$dev" "$model"
  printf '       объём (заявленный): %s (%s байт)   точка монтирования: %s\n' "$huname" "$bytes" "$mp_txt"
done

# ---------------------------------------------------------------------------
# 3. Выбор целевой флешки по номеру.
# ---------------------------------------------------------------------------
printf '\n'
printf 'Введите номер целевой флешки (или Enter для выхода): '
read -r choice || choice=""
case "$choice" in
  '') echo 'Отмена. Ничего не изменено.'; exit 0 ;;
  *[!0-9]*) echo 'ОШИБКА: номер должен быть числом. Выход без действий.'; exit 1 ;;
esac
if [ "$choice" -lt 1 ] || [ "$choice" -gt "$count" ]; then
  echo 'ОШИБКА: такого номера нет. Выход без действий.'
  exit 1
fi

sel_line=$(printf '%s' "$entries" | sed -n "${choice}p")
# Разбор строки через read, а не set --: при пустой точке монтирования
# строка заканчивается на '|', и set -- отбрасывает пустое последнее поле
# (при set -u это давало "parameter not set"). read сохраняет его пустым.
OLD_IFS=$IFS
IFS='|'
read -r _sel_idx TARGET_DEV DECLARED _sel_human _sel_model TARGET_MP_GIVEN <<EOF
$sel_line
EOF
IFS=$OLD_IFS
TARGET_DEV=${TARGET_DEV:-}
DECLARED=${DECLARED:-}
TARGET_MP_GIVEN=${TARGET_MP_GIVEN:-}   # может быть пусто

# ---------------------------------------------------------------------------
# 4. Точка монтирования: если том не смонтирован — монтируем во временную папку.
#    Для диска без разделов монтируем сам диск, с разделами — первый раздел.
#    Всё, что смонтировали мы, снимаем в trap cleanup на EXIT.
# ---------------------------------------------------------------------------
TMPMNT=""
FILE=""
FILES_LIST=""
MOUNTED_BY_US=0

cleanup() {
  # удаляем все созданные тестовые файлы (в т.ч. при ошибке/прерывании)
  if [ -n "$FILES_LIST" ]; then
    OLD_IFS=$IFS
    IFS='
'
    for _f in $FILES_LIST; do
      [ -n "$_f" ] && rm -f "$_f" 2>/dev/null
    done
    IFS=$OLD_IFS
  fi
  sync 2>/dev/null
  if [ "${XSET_USED:-0}" -eq 1 ]; then
    xset s on +dpms >/dev/null 2>&1
  fi
  if [ "$MOUNTED_BY_US" -eq 1 ] && [ -n "$TMPMNT" ]; then
    umount "$TMPMNT" 2>/dev/null
    rmdir "$TMPMNT" 2>/dev/null
  fi
}
trap cleanup EXIT INT TERM

if [ -n "$TARGET_MP_GIVEN" ]; then
  MP="$TARGET_MP_GIVEN"
else
  # ищем раздел на диске
  part=""
  part_list=$(lsblk -Pno NAME,TYPE "$TARGET_DEV" 2>/dev/null)
  OLD_IFS=$IFS
  IFS='
'
  for pl in $part_list; do
    IFS=$OLD_IFS
    p_name=$(field "$pl" NAME)
    p_type=$(field "$pl" TYPE)
    IFS='
'
    if [ "$p_type" = "part" ]; then part="/dev/$p_name"; break; fi
  done
  IFS=$OLD_IFS
  if [ -z "$part" ]; then part="$TARGET_DEV"; fi

  TMPMNT=$(mktemp -d 2>/dev/null) || { echo 'ОШИБКА: не удалось создать временную папку.'; exit 1; }
  if ! mount "$part" "$TMPMNT" 2>/dev/null; then
    # вторая попытка — с явным типом (некоторые системы требуют -t vfat)
    if ! mount -t auto "$part" "$TMPMNT" 2>/dev/null; then
      echo "ОШИБКА: не удалось смонтировать $part в $TMPMNT." >&2
      echo "Возможные причины: нет прав, повреждённая ФС, нет подходящего драйвера ФС." >&2
      exit 1
    fi
  fi
  MOUNTED_BY_US=1
  MP="$TMPMNT"
fi

if [ ! -w "$MP" ]; then
  echo "ОШИБКА: нет прав на запись в $MP." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 4a. Проверка файловой системы тома: тип, режим (ro/rw), предел размера файла.
#     vfat/fat/msdos — файл не больше 4 ГБ минус 1 байт, поэтому запись
#     дробится на части по 4032 МБ (63 блока по 64 МБ).
#     exfat, ntfs, ext4, btrfs, xfs и т.п. — большие файлы разрешены.
# ---------------------------------------------------------------------------
FSTYPE=$(findmnt -no FSTYPE -T "$MP" 2>/dev/null | head -n1 | tr -d ' ')
[ -z "$FSTYPE" ] && FSTYPE="неизвестна"
MPOPTS=$(findmnt -no OPTIONS -T "$MP" 2>/dev/null | head -n1)
case ",$MPOPTS," in
  *,ro,*) echo "ОШИБКА: том $MP смонтирован только для чтения (ro)." >&2; exit 1 ;;
esac
# пробная запись: убеждаемся, что ФС реально позволяет писать
PROBE="$MP/.usb_probe_$$"
if ! : > "$PROBE" 2>/dev/null; then
  echo "ОШИБКА: не удалось создать пробный файл в $MP (ФС только для чтения или повреждена)." >&2
  exit 1
fi
rm -f "$PROBE" 2>/dev/null

CHUNK_BLOCKS=0
case "$FSTYPE" in
  vfat|fat|msdos|umsdos) CHUNK_BLOCKS=15 ;;   # 15 × 256 МБ = 3840 МБ < 4 ГБ-1
  *) CHUNK_BLOCKS=0 ;;
esac

# ---------------------------------------------------------------------------
# 4b. Выбор режима записи.
#     [1] Обычный — сброс на носитель (conv=fsync) после каждого блока 256 МБ.
#     [2] Быстрый — сброс на носитель раз в 8 блоков (2 ГБ) через sync:
#         меньше обращений к диску на синхронизацию, запись идёт быстрее,
#         но тест менее строгий.
# ---------------------------------------------------------------------------
printf '\nРежим записи:\n'
printf '  [1] Обычный — сброс на носитель после каждого блока 256 МБ (точнее)\n'
printf '  [2] Быстрый — сброс раз в 8 блоков (2 ГБ), меньше накладных расходов (быстрее)\n'
printf 'Выберите режим [1/2], по умолчанию 1: '
read -r mode_choice || mode_choice=""
case "$mode_choice" in
  2) MODE_NAME="быстрый"; SYNC_EVERY=$SYNC_EVERY_FAST ;;
  *) MODE_NAME="обычный"; SYNC_EVERY=1 ;;
esac
printf 'Выбран режим: %s\n' "$MODE_NAME"

# ---------------------------------------------------------------------------
# 5. Предупреждение и подтверждение (регистрозависимо, только YES).
# ---------------------------------------------------------------------------
printf '\n'
printf '\033[31m###########################################################\n\033[0m'
printf '\033[31m# ВНИМАНИЕ! Все данные на устройстве %s будут УНИЧТОЖЕНЫ.\n\033[0m' "$MP"
printf '\033[31m# ФС: %s. Все имеющиеся файлы будут удалены перед тестом.\n\033[0m' "$FSTYPE"
printf '\033[31m# Продолжить? Введите YES заглавными.\n\033[0m'
printf '\033[31m###########################################################\n\033[0m'
printf 'Введите YES для продолжения: '
read -r answer || answer=""
if [ "$answer" != "YES" ]; then
  echo 'Ответ не совпал с YES. Выход без действий.'
  exit 0
fi

# ---------------------------------------------------------------------------
# 5a. Удаление всех имеющихся файлов и папок в корне флешки.
#     Служебные каталоги (lost+found и т.п.), которые не удаляются, пропускаем.
# ---------------------------------------------------------------------------
removed=0
failed=0
for it in "$MP"/* "$MP"/.[!.]* "$MP"/..?*; do
  [ -e "$it" ] || [ -L "$it" ] || continue
  if rm -rf -- "$it" 2>/dev/null; then
    removed=$((removed + 1))
  else
    failed=$((failed + 1))
    echo "  не удалось удалить: $it" >&2
  fi
done
echo "Очистка тома $MP: удалено объектов: $removed, не удалось: $failed"

# ---------------------------------------------------------------------------
# 6. Запись блоками по 256 МБ ненулевых случайных данных (/dev/urandom).
#    Обычный режим: dd с conv=fsync — сброс на носитель после каждого блока.
#    Быстрый режим: dd без fsync, sync раз в SYNC_EVERY блоков (2 ГБ).
#    dd пишет по смещению seek=cblocks (conv=notrunc), поэтому файл растёт
#    последовательно. Если ФС ограничивает размер файла (vfat), после
#    CHUNK_BLOCKS блоков открывается следующая часть usb_test_<ts>_partNNN.bin.
#    Ошибка dd (ENOSPC и др.) — конец цикла. Прогресс — одной строкой (draw_bar).
# ---------------------------------------------------------------------------
ts=$(date +%Y%m%d_%H%M%S)
BASE="$MP/usb_test_${ts}"

if [ "$CHUNK_BLOCKS" -gt 0 ]; then
  printf '\nФайловая система: %s — один файл ограничен 4 ГБ, запись будет разбита на части по %s МБ\n' \
    "$FSTYPE" "$(awk -v n="$CHUNK_BLOCKS" 'BEGIN{printf "%.0f", n * 256}')"
else
  printf '\nФайловая система: %s — ограничения на размер одного файла нет, пишем одним файлом.\n' "$FSTYPE"
fi
printf 'Заявленный объём: %s байт (%s GB), предел безопасности ×%s\n' \
  "$DECLARED" "$(calc_num "$DECLARED" "$GB")" "$LIMIT_FACTOR"
printf 'Режим: %s, блок 256 МБ, сброс на носитель каждые %s блок(ов)\n' "$MODE_NAME" "$SYNC_EVERY"
printf 'Запись начата...\n'

if [ "$SYNC_EVERY" -eq 1 ]; then DD_CONV="notrunc,fsync"; else DD_CONV="notrunc"; fi

start_ts=$(date +%s)
blocks=0           # всего блоков (для прогресса и счётчика уникальности)
cblocks=0          # блоков в текущей части
written=0
part=0
stop_reason="заполнение тома"
fake=0

while :; do
  # нужна новая часть: первая или текущая достигла предела размера файла ФС
  if [ -z "$FILE" ] || { [ "$CHUNK_BLOCKS" -gt 0 ] && [ "$cblocks" -ge "$CHUNK_BLOCKS" ]; }; then
    part=$((part + 1))
    if [ "$CHUNK_BLOCKS" -gt 0 ]; then
      FILE=$(printf '%s_part%03d.bin' "$BASE" "$part")
    else
      FILE="${BASE}.bin"
    fi
    FILES_LIST="${FILES_LIST}${FILE}
"
    cblocks=0
    printf '\n  Файл %s: %s\n' "$part" "$FILE"
  fi

  if ! dd if=/dev/urandom of="$FILE" bs="$BLOCK_BS" seek="$cblocks" count=1 \
        conv="$DD_CONV" 2>/dev/null; then
    stop_reason="том заполнен (ENOSPC) или ошибка записи"
    break
  fi
  blocks=$((blocks + 1))
  cblocks=$((cblocks + 1))
  written=$((blocks * BLOCK_BYTES))

  # быстрый режим: сброс на носитель раз в SYNC_EVERY блоков
  if [ "$SYNC_EVERY" -gt 1 ] && [ $((blocks % SYNC_EVERY)) -eq 0 ]; then
    sync 2>/dev/null
  fi

  # лимит безопасности ×1.5 от заявленного объёма
  if cmp_gt "$written" "$(awk -v d="$DECLARED" -v f="$LIMIT_FACTOR" 'BEGIN{printf "%.0f", d*f}')"; then
    fake=1
    stop_reason="превышен заявленный объём ×$LIMIT_FACTOR — возможна подделка контроллера"
    break
  fi

  # прогресс-бар: объём, проценты от заявленного, скорость
  now_ts=$(date +%s)
  dur=$((now_ts - start_ts)); [ "$dur" -le 0 ] && dur=1
  spd=$(awk -v w="$written" -v t="$dur" -v m="$MB" 'BEGIN{printf "%.1f", w / m / t}')
  draw_bar "$written" "$DECLARED" "$spd"
done

printf '\n'
sync 2>/dev/null
end_ts=$(date +%s)
duration=$((end_ts - start_ts)); [ "$duration" -le 0 ] && duration=1

# Фактический объём = сумма размеров всех записанных частей (до удаления в trap).
real=0
if [ -n "$FILES_LIST" ]; then
  OLD_IFS=$IFS
  IFS='
'
  for f in $FILES_LIST; do
    [ -n "$f" ] || continue
    if [ -f "$f" ]; then
      sz=$(stat -c %s "$f" 2>/dev/null | tr -d ' ')
      [ -n "$sz" ] && real=$((real + sz))
    fi
  done
  IFS=$OLD_IFS
fi
[ -z "$real" ] && real=0

# ---------------------------------------------------------------------------
# 7. Итог: ровно 4 строки «Реальный объём», затем дополнительная информация.
#    Удаление файла и размонтирование выполнит trap cleanup на EXIT.
# ---------------------------------------------------------------------------
avg_spd=$(awk -v b="$real" -v t="$duration" -v m="$MB" 'BEGIN{printf "%.2f", b / m / t}')
pct=$(awk -v b="$real" -v d="$DECLARED" 'BEGIN{ if (d>0) printf "%.2f", b / d * 100; else printf "0.00" }')

printf '\n==================== РЕЗУЛЬТАТ ====================\n'
printf 'Реальный объём: %s TB\n' "$(calc_num "$real" "$TB")"
printf 'Реальный объём: %s GB\n' "$(calc_num "$real" "$GB")"
printf 'Реальный объём: %s MB\n' "$(calc_num "$real" "$MB")"
printf 'Реальный объём: %s KB\n' "$(awk -v b="$real" 'BEGIN { printf "%.2f", b / 1024 }')"
printf '---------------------------------------------------\n'
printf 'Реальный объём, байт: %s\n' "$real"
printf 'Заявленный объём: %s GB (%s байт)\n' "$(calc_num "$DECLARED" "$GB")" "$DECLARED"
printf 'Процент от заявленного: %s %%\n' "$pct"
printf 'Средняя скорость записи: %s МБ/с\n' "$avg_spd"
printf 'Время теста: %s с\n' "$duration"
printf 'Причина остановки: %s\n' "$stop_reason"
printf 'Файловая система: %s   частей записано: %s   дробление: %s\n' \
  "$FSTYPE" "$part" "$(if [ "$CHUNK_BLOCKS" -gt 0 ]; then echo да; else echo нет; fi)"
printf 'Режим записи: %s   блок: 256 МБ   сброс на носитель каждые %s блок(ов)\n' "$MODE_NAME" "$SYNC_EVERY"
if [ "$fake" -eq 1 ]; then
  printf 'ПРЕДУПРЕЖДЕНИЕ: записано больше, чем заявлено ×%s. Контроллер может показывать фиктивный объём.\n' "$LIMIT_FACTOR"
fi
printf 'Временный файл удаляется, том размонтируется (если монтировали мы)...\n'
printf '===================================================\n'
exit 0
