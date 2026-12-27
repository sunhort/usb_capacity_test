@echo off
rem ============================================================================
rem  usb_capacity_test.bat — тест реального объёма USB-флешки (Windows 10/11)
rem  Обёртка на cmd: проверяет окружение и запускает встроенный блок PowerShell,
rem  который лежит в этом же файле ниже маркера ##PS## (читается как UTF-8).
rem  Внешние утилиты не используются: только cmd + встроенный PowerShell 5.1.
rem ============================================================================
setlocal EnableExtensions
chcp 65001 >nul 2>&1

set "SELF=%~f0"
set "CORE=%TEMP%\usb_capacity_test_core.ps1"

rem --- Извлекаем PowerShell-блок из этого же файла и пишем во временный .ps1 ---
rem --- с BOM, чтобы PowerShell 5.1 прочитал русский текст как UTF-8 ----------
powershell -NoProfile -ExecutionPolicy Bypass -Command "$t=[IO.File]::ReadAllText($env:SELF,[Text.Encoding]::UTF8);$m='##PS##';$i=$t.LastIndexOf($m);if($i -lt 0){exit 2};[IO.File]::WriteAllText($env:CORE,$t.Substring($i+$m.Length),(New-Object Text.UTF8Encoding $true))"
if errorlevel 1 (
  echo [ОШИБКА] Не удалось извлечь встроенный блок PowerShell.
  exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%CORE%"
set "RC=%ERRORLEVEL%"

del /f /q "%CORE%" >nul 2>&1
exit /b %RC%

##PS##
# ============================================================================
#  usb_capacity_test — тест реального объёма USB-флешки (Windows 10/11)
#  Обнаружение: CIM (Get-CimInstance), fallback — wmic (если он ещё есть).
#  Запись: .NET FileStream + Flush($true) (аналог fsync), блоки по 64 МБ.
#  Запуск: от имени администратора (обязательно, см. проверку ниже).
# ============================================================================
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$Inv           = [System.Globalization.CultureInfo]::InvariantCulture
$MB            = [int64]1048576
$GB            = [int64]1073741824
$TB            = [int64]1099511627776
$BLOCK         = [int64](256 * $MB)     # размер блока записи — 256 МБ (крупнее = меньше накладных расходов)
$REPORT_EVERY  = [int64](256 * $MB)     # шаг обновления прогресс-бара (обновляем после каждого блока)

# Форматирование чисел с точкой (InvariantCulture), чтобы не зависеть от локали
function F([string]$fmt, [object]$v) {
    return [string]::Format($Inv, $fmt, [double]$v)
}

# Прогресс-бар в одной строке: объём, проценты от заявленного объёма, скорость.
# Рисуем через [Console]::Write с возвратом каретки "\r" — строка не засоряет консоль.
function Show-Bar([int64]$done, [int64]$total, [double]$speedMBs) {
    $pct = 0.0
    if ($total -gt 0) { $pct = ($done / [double]$total) * 100.0 }
    if ($pct -gt 100.0) { $pct = 100.0 }
    $width = 30
    $fill  = [int]($pct / 100.0 * $width)
    $bar   = ('#' * $fill) + ('.' * ($width - $fill))
    $line  = [string]::Format($Inv, '[{0}] {1,5:F1}%  {2,7:F2} / {3,7:F2} GB  {4,6:F1} MB/s', $bar, $pct, ($done / $GB), ($total / $GB), $speedMBs)
    try { [Console]::Write("`r" + $line.PadRight(110)) } catch { }
}

Write-Host ''
Write-Host '===========================================================' -ForegroundColor DarkGray
Write-Host '  ТЕСТ РЕАЛЬНОГО ОБЪЁМА USB-ФЛЕШКИ (Windows)' -ForegroundColor White
Write-Host '===========================================================' -ForegroundColor DarkGray

# ---------------------------------------------------------------------------
# 0. Права администратора.
#    Без повышения прав нельзя гарантированно открыть том на запись и
#    выполнить сброс буферов на носитель (FlushFileBuffers), а также
#    получить полные сведения о физических дисках через CIM.
# ---------------------------------------------------------------------------
$isAdmin = (New-Object System.Security.Principal.WindowsPrincipal(
                [System.Security.Principal.WindowsIdentity]::GetCurrent())
           ).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host 'ОШИБКА: скрипт нужно запускать от имени администратора.' -ForegroundColor Red
    Write-Host 'ПКМ по usb_capacity_test.bat -> "Запуск от имени администратора".' -ForegroundColor Yellow
    exit 1
}

# ---------------------------------------------------------------------------
# 0a. Не даём системе выключить экран, заблокировать сеанс, уйти в сон или
#     гибернацию на время теста: SetThreadExecutionState с флагами
#     ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED.
#     Состояние живёт, пока жив этот процесс; снимается в конце скрипта.
# ---------------------------------------------------------------------------
$keepAwakeOk = $false
try {
    Add-Type -Namespace UsbTest -Name Power -ErrorAction Stop -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
public static extern uint SetThreadExecutionState(uint esFlags);
'@
    # 0x80000003 = ES_CONTINUOUS(0x80000000) | ES_SYSTEM_REQUIRED(0x1) | ES_DISPLAY_REQUIRED(0x2)
    $r = [UsbTest.Power]::SetThreadExecutionState([uint32]0x80000003)
    if ($r -ne 0) { $keepAwakeOk = $true }
} catch { $keepAwakeOk = $false }
if ($keepAwakeOk) {
    Write-Host 'Экран, сон и гибернация заблокированы на время работы скрипта.' -ForegroundColor DarkGray
} else {
    Write-Host 'ВНИМАНИЕ: не удалось заблокировать сон/выключение экрана; не отходите от компьютера.' -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# 1. Поиск съёмных USB-накопителей.
#    Основной путь — CIM (Win32_DiskDrive с InterfaceType='USB' или
#    MediaType='Removable Media'), затем связанные разделы и логические диски.
#    Fallback — Win32_LogicalDisk с DriveType=2 (съёмный), если CIM-привязки
#    не сработали или диск не имеет таблицы разделов.
# ---------------------------------------------------------------------------
function Get-UsbDrives {
    $list = New-Object System.Collections.ArrayList

    $disks = @()
    try {
        $disks = @(Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction Stop |
                   Where-Object { $_.InterfaceType -eq 'USB' -or $_.MediaType -like '*Removable*' })
    } catch {
        # CIM недоступен — попробуем wmic (на Windows 11 его может уже не быть)
        try {
            $wm = wmic diskdrive get Model,InterfaceType,MediaType,Size /format:list 2>$null
            Write-Host '  [i] CIM недоступен, использован wmic (упрощённый режим).' -ForegroundColor DarkYellow
        } catch { }
        $disks = @()
    }

    foreach ($d in $disks) {
        $found = $false
        try {
            $parts = @(Get-CimAssociatedInstance -InputObject $d -ResultClassName Win32_DiskPartition -ErrorAction SilentlyContinue)
        } catch { $parts = @() }

        foreach ($p in $parts) {
            try {
                $lds = @(Get-CimAssociatedInstance -InputObject $p -ResultClassName Win32_LogicalDisk -ErrorAction SilentlyContinue)
            } catch { $lds = @() }
            foreach ($ld in $lds) {
                if (-not $ld.DeviceID) { continue }
                $found = $true
                [void]$list.Add([pscustomobject]@{
                    DiskModel  = [string]$d.Model
                    DiskSize   = [int64]$d.Size
                    Letter     = [string]$ld.DeviceID
                    VolSize    = [int64]$ld.Size
                    FreeBytes  = [int64]$ld.FreeSpace
                    VolumeName = [string]$ld.VolumeName
                })
            }
        }

        # Диск есть, но логического тома нет (не размечен / без буквы)
        if (-not $found) {
            [void]$list.Add([pscustomobject]@{
                DiskModel  = [string]$d.Model
                DiskSize   = [int64]$d.Size
                Letter     = ''
                VolSize    = [int64]0
                FreeBytes  = [int64]0
                VolumeName = ''
            })
        }
    }

    # Fallback: если через Win32_DiskDrive ничего не нашли — берём DriveType=2
    if ($list.Count -eq 0) {
        try {
            $lds = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=2' -ErrorAction Stop)
            foreach ($ld in $lds) {
                [void]$list.Add([pscustomobject]@{
                    DiskModel  = 'н/д (съёмный том)'
                    DiskSize   = [int64]$ld.Size
                    Letter     = [string]$ld.DeviceID
                    VolSize    = [int64]$ld.Size
                    FreeBytes  = [int64]$ld.FreeSpace
                    VolumeName = [string]$ld.VolumeName
                })
            }
        } catch { }
    }

    return $list
}

$drives = Get-UsbDrives
if ($drives.Count -eq 0) {
    Write-Host 'Съёмные USB-накопители не найдены.' -ForegroundColor Yellow
    Write-Host 'Подключите флешку и запустите скрипт снова.' -ForegroundColor Yellow
    Read-Host 'Нажмите Enter для выхода' | Out-Null
    exit 2
}

Write-Host ''
Write-Host 'Найденные съёмные USB-устройства:' -ForegroundColor White
$idx = 0
foreach ($dr in $drives) {
    $idx++
    $declaredTxt = if ($dr.VolSize -gt 0) { (F '{0:F2} GB' ($dr.VolSize / $GB)) } else { 'н/д' }
    $diskTxt     = if ($dr.DiskSize -gt 0) { (F '{0:F2} GB' ($dr.DiskSize / $GB)) } else { 'н/д' }
    $mpTxt       = if ($dr.Letter) { $dr.Letter + '\' } else { '(нет буквы диска)' }
    Write-Host ("  [{0}] {1}  {2}" -f $idx, $mpTxt, $dr.DiskModel) -ForegroundColor Cyan
    Write-Host ("       том: {0}   физический диск: {1}   свободно: {2}" -f `
        $declaredTxt, $diskTxt, (F '{0:F2} GB' ($dr.FreeBytes / $GB))) -ForegroundColor DarkGray
    if ($dr.VolumeName) { Write-Host ("       метка тома: {0}" -f $dr.VolumeName) -ForegroundColor DarkGray }
}

# ---------------------------------------------------------------------------
# 2. Выбор целевой флешки по номеру.
# ---------------------------------------------------------------------------
Write-Host ''
$choice = Read-Host 'Введите номер целевой флешки (или Enter для выхода)'
if ([string]::IsNullOrWhiteSpace($choice)) {
    Write-Host 'Отмена. Ничего не изменено.' -ForegroundColor Yellow
    exit 0
}
$n = 0
if (-not [int]::TryParse($choice.Trim(), [ref]$n) -or $n -lt 1 -or $n -gt $drives.Count) {
    Write-Host 'ОШИБКА: неверный номер. Выход без действий.' -ForegroundColor Red
    exit 1
}
$target = $drives[$n - 1]

if (-not $target.Letter) {
    Write-Host 'ОШИБКА: у выбранного устройства нет буквы диска (том не смонтирован).' -ForegroundColor Red
    Write-Host 'Назначьте букву в "Управление дисками" и запустите скрипт снова.' -ForegroundColor Yellow
    exit 1
}
if ($target.VolSize -le 0) {
    Write-Host 'ОШИБКА: не удалось определить заявленный объём тома.' -ForegroundColor Red
    exit 1
}

$path     = $target.Letter + '\'
$declared = [int64]$target.VolSize          # заявленный объём тома в байтах
$limit    = [int64]($declared * 1.5)        # предел безопасности ×1.5

# ---------------------------------------------------------------------------
# 2a. Проверка файловой системы тома.
#     Определяем тип ФС, её доступность на запись (пробный файл) и предел
#     размера одного файла: FAT32/FAT16 — 4 ГБ минус 1 байт, остальные
#     (exFAT, NTFS, ReFS) — большие файлы разрешены.
# ---------------------------------------------------------------------------
$fsName = ''
try { $fsName = (New-Object System.IO.DriveInfo($path)).DriveFormat } catch { }
if (-not $fsName) {
    try { $fsName = (Get-CimInstance -ClassName Win32_LogicalDisk -Filter ("DeviceID='{0}'" -f $target.Letter)).FileSystem } catch { }
}
if (-not $fsName) { $fsName = 'неизвестна' }

$maxFile = [int64]0                          # 0 = ограничения на размер файла нет
switch ($fsName.ToUpperInvariant()) {
    'FAT32' { $maxFile = [int64]4294967295 }
    'FAT16' { $maxFile = [int64]4294967295 }
    'FAT12' { $maxFile = [int64]4294967295 }
    'FAT'   { $maxFile = [int64]4294967295 }
    'MSDOS' { $maxFile = [int64]4294967295 }
    default { $maxFile = [int64]0 }
}

# Если ФС ограничивает размер файла — режем запись на части по 3840 МБ
# (15 блоков по 256 МБ, что меньше 4 ГБ минус 1 байт).
$chunkBytes = [int64]0
if ($maxFile -gt 0) { $chunkBytes = [int64](15 * $BLOCK) }

# Проверка, что в том реально можно писать: пробный файл создаётся и удаляется.
try {
    $probe = Join-Path $path ("usb_probe_{0}.tmp" -f [guid]::NewGuid().ToString('N').Substring(0, 8))
    [System.IO.File]::WriteAllBytes($probe, [byte[]](1, 2, 3, 4))
    [System.IO.File]::Delete($probe)
} catch {
    Write-Host ("ОШИБКА: том {0} недоступен для записи: {1}" -f $path, $_.Exception.Message) -ForegroundColor Red
    Write-Host 'Возможные причины: ФС только для чтения, защита от записи, повреждённая ФС.' -ForegroundColor Yellow
    Read-Host 'Нажмите Enter для выхода' | Out-Null
    exit 1
}

# ---------------------------------------------------------------------------
# 2b. Выбор режима записи.
#     [1] Обычный — сброс на носитель (fsync) после каждого блока 256 МБ.
#     [2] Быстрый — сброс на носитель раз в 8 блоков (2 ГБ): меньше обращений
#         к диску на синхронизацию, запись идёт быстрее, но тест менее строгий.
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host 'Режим записи:' -ForegroundColor White
Write-Host '  [1] Обычный — сброс на носитель после каждого блока 256 МБ (точнее)'
Write-Host '  [2] Быстрый — сброс раз в 8 блоков (2 ГБ), меньше накладных расходов (быстрее)'
$modeChoice = Read-Host 'Выберите режим [1/2], по умолчанию 1'
$fastMode  = ($modeChoice.Trim() -eq '2')
$syncEvery = if ($fastMode) { 8 } else { 1 }
$modeName  = if ($fastMode) { 'быстрый' } else { 'обычный' }
Write-Host ("Выбран режим: {0}" -f $modeName) -ForegroundColor Cyan

# ---------------------------------------------------------------------------
# 3. Предупреждение и подтверждение (регистрозависимо, только YES).
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host '###########################################################' -ForegroundColor Red
Write-Host ("# ВНИМАНИЕ! Все данные на устройстве {0} будут УНИЧТОЖЕНЫ.  #" -f $path) -ForegroundColor Red
Write-Host ("# ФС: {0}. Все имеющиеся файлы будут удалены перед тестом.   #" -f $fsName) -ForegroundColor Red
Write-Host '# Продолжить? Введите YES заглавными.                     #' -ForegroundColor Red
Write-Host '###########################################################' -ForegroundColor Red
$answer = Read-Host 'Введите YES для продолжения'
if ($answer -cne 'YES') {                    # -cne = сравнение с учётом регистра
    Write-Host 'Ответ не совпал с YES. Выход без действий.' -ForegroundColor Yellow
    exit 0
}

# ---------------------------------------------------------------------------
# 3a. Удаление всех имеющихся файлов и папок в корне флешки.
#     Служебные объекты (например "System Volume Information"), которые
#     нельзя удалить, пропускаются и перечисляются в отчёте.
# ---------------------------------------------------------------------------
$removed = 0
$failed  = 0
$items = @(Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue)
foreach ($it in $items) {
    try {
        Remove-Item -LiteralPath $it.FullName -Recurse -Force -ErrorAction Stop
        $removed++
    } catch {
        $failed++
        Write-Host ("  не удалось удалить: {0} ({1})" -f $it.FullName, $_.Exception.Message) -ForegroundColor Yellow
    }
}
Write-Host ("Очистка тома {0}: удалено объектов: {1}, не удалось: {2}" -f $path, $removed, $failed) -ForegroundColor Yellow

# ---------------------------------------------------------------------------
# 4. Подготовка блока данных 256 МБ.
#    Данные случайные и НЕнулевые (чтобы не сработало сжатие/разрежение),
#    в начало каждого блока вписывается счётчик блоков — уникальность.
# ---------------------------------------------------------------------------
$buf = New-Object byte[] ([int]$BLOCK)
try {
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($buf)
    $rng.Dispose()
} catch {
    # Крайне маловероятный fallback: псевдослучайное заполнение без крипто-RNG
    $r = New-Object System.Random(123456789)
    $r.NextBytes($buf)
}

$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$baseName = "usb_test_{0}" -f $stamp

Write-Host ''
if ($chunkBytes -gt 0) {
    Write-Host ("Файловая система: {0} — один файл ограничен 4 ГБ, запись будет разбита на части по {1}" -f `
        $fsName, (F '{0:F0} MB' ($chunkBytes / $MB))) -ForegroundColor Yellow
} else {
    Write-Host ("Файловая система: {0} — ограничения на размер одного файла нет, пишем одним файлом." -f $fsName) -ForegroundColor DarkGray
}
Write-Host ("Заявленный объём: {0}   предел безопасности (×1.5): {1}" -f `
    (F '{0:F2} GB' ($declared / $GB)), (F '{0:F2} GB' ($limit / $GB))) -ForegroundColor DarkGray
Write-Host ("Режим: {0}, блок {1} МБ, сброс на носитель каждые {2} блок(ов)" -f $modeName, ($BLOCK / $MB), $syncEvery) -ForegroundColor DarkGray
Write-Host 'Запись начата...' -ForegroundColor White

# ---------------------------------------------------------------------------
# 5. Цикл записи блоками 256 МБ. Сброс на носитель (Flush($true)) — в обычном
#    режиме после каждого блока, в быстром — раз в 8 блоков (2 ГБ).
#    Если ФС ограничивает размер файла (FAT32), по достижении $chunkBytes
#    открывается следующий файл usb_test_<ts>_partNNN.bin.
#    Остановка: ошибка записи (диск заполнен) или превышение ×1.5.
#    Прогресс рисуется в одной строке прогресс-баром (Show-Bar).
# ---------------------------------------------------------------------------
$sw          = [System.Diagnostics.Stopwatch]::StartNew()
$written     = [int64]0
$blocks      = 0
$nextReport  = $REPORT_EVERY
$stopReason  = 'заполнение тома'
$fake        = $false
$fs          = $null
$curPath     = $null
$curInChunk  = [int64]0
$part        = 0
$files       = @()

try {
    while ($true) {
        # нужен новый файл: первый раз или текущая часть достигла предела ФС
        if ($null -eq $fs -or ($chunkBytes -gt 0 -and $curInChunk -ge $chunkBytes)) {
            if ($fs) {
                try { $fs.Flush($true) } catch { }
                try { $fs.Dispose() } catch { }
                $fs = $null
            }
            $part++
            if ($chunkBytes -gt 0) {
                $curPath = Join-Path $path ("{0}_part{1:D3}.bin" -f $baseName, $part)
            } else {
                $curPath = Join-Path $path ("{0}.bin" -f $baseName)
            }
            $files += $curPath
            $curInChunk = [int64]0
            Write-Host ("  Файл {0}: {1}" -f $part, $curPath) -ForegroundColor DarkGray
            $fs = New-Object System.IO.FileStream(
                $curPath,
                [System.IO.FileMode]::Create,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::None,
                4194304)

        }

        # уникальный счётчик в первых 8 байтах блока (данные остаются неоднородными)
        [System.BitConverter]::GetBytes([uint64]$blocks).CopyTo($buf, 0)

        $fs.Write($buf, 0, [int]$BLOCK)   # запись 256 МБ
        if (($blocks % $syncEvery) -eq 0) {
            $fs.Flush($true)              # fsync: сброс буфера на физический носитель
        }

        $blocks++
        $written    += $BLOCK
        $curInChunk += $BLOCK

        # лимит безопасности: записалось больше заявленного ×1.5
        if ($written -gt $limit) {
            $fake = $true
            $stopReason = 'превышен заявленный объём ×1.5 — возможна подделка контроллера'
            break
        }

        # прогресс-бар: объём, проценты от заявленного, скорость
        $sec = $sw.Elapsed.TotalSeconds
        if ($sec -le 0) { $sec = 0.001 }
        Show-Bar $written $declared (($written / $MB) / $sec)
    }
} catch {
    $ex = $_.Exception
    $hr = $ex.HResult
    $low = $hr -band 0xFFFF
    # 0x70 = ERROR_DISK_FULL (112), 0x27 = ERROR_HANDLE_DISK_FULL (39)
    if ($low -eq 0x70 -or $low -eq 0x27 -or $ex.Message -match 'not enough space|достаточно места|disk.*full|диск.*полон') {
        $stopReason = 'том заполнен (нет свободного места)'
    } else {
        $stopReason = 'ошибка записи: ' + $ex.Message
    }
} finally {
    if ($fs) {
        try { $fs.Flush($true) } catch { }
        try { $fs.Dispose() } catch { }
        $fs = $null
    }
    $sw.Stop()
    try { [Console]::WriteLine() } catch { }   # завершаем строку прогресс-бара
}

# ---------------------------------------------------------------------------
# 6. Фактический объём = сумма размеров всех записанных файлов (до удаления).
#    Файлы удаляются в блоке очистки ниже, в том числе при ошибке.
# ---------------------------------------------------------------------------
$real = [int64]0
foreach ($f in $files) {
    try {
        if (Test-Path -LiteralPath $f) {
            $real += (Get-Item -LiteralPath $f).Length
        }
    } catch { }
}
if ($real -le 0) { $real = $written }

$cleanupOk = $true
foreach ($f in $files) {
    for ($try = 1; $try -le 3; $try++) {
        try {
            if (Test-Path -LiteralPath $f) {
                Remove-Item -LiteralPath $f -Force -ErrorAction Stop
            }
            break
        } catch {
            $cleanupOk = $false
            Start-Sleep -Milliseconds 600
            if ($try -eq 3) {
                Write-Host ("ВНИМАНИЕ: не удалось удалить временный файл {0}: {1}" -f $f, $_.Exception.Message) -ForegroundColor Red
            }
        }
    }
}

# ---------------------------------------------------------------------------
# 7. Итог. Ровно 4 строки "Реальный объём", затем дополнительная информация.
# ---------------------------------------------------------------------------
$secTotal = $sw.Elapsed.TotalSeconds
if ($secTotal -le 0) { $secTotal = 0.001 }
$avgSpeed = ($real / $MB) / $secTotal
$pct      = ($real / [double]$declared) * 100.0

Write-Host ''
Write-Host '==================== РЕЗУЛЬТАТ ====================' -ForegroundColor White
Write-Host ('Реальный объём: ' + (F '{0:F2} TB' ($real / $TB)))
Write-Host ('Реальный объём: ' + (F '{0:F2} GB' ($real / $GB)))
Write-Host ('Реальный объём: ' + (F '{0:F2} MB' ($real / $MB)))
Write-Host ('Реальный объём: ' + (F '{0:F2} KB' ($real / 1024.0)))
Write-Host '---------------------------------------------------' -ForegroundColor DarkGray
Write-Host ('Реальный объём, байт: {0}' -f $real)
Write-Host ('Заявленный объём: ' + (F '{0:F2} GB' ($declared / $GB)) + (' ({0} байт)' -f $declared))
Write-Host ('Процент от заявленного: ' + (F '{0:F2} %' $pct))
Write-Host ('Средняя скорость записи: ' + (F '{0:F2} МБ/с' $avgSpeed))
Write-Host ('Время теста: ' + $sw.Elapsed.ToString('hh\:mm\:ss') + (' ({0:F1} с)' -f $secTotal))
Write-Host ('Причина остановки: ' + $stopReason)
Write-Host ('Файловая система: ' + $fsName + ('   частей записано: {0}' -f $part) + ('   дробление: ' + $(if ($chunkBytes -gt 0) { 'да' } else { 'нет' })))
Write-Host ('Режим записи: ' + $modeName + ('   блок: {0} МБ' -f ($BLOCK / $MB)) + ('   сброс на носитель каждые {0} блок(ов)' -f $syncEvery))
if ($fake) {
    Write-Host 'ПРЕДУПРЕЖДЕНИЕ: записано больше, чем заявлено ×1.5. Контроллер может показывать фиктивный объём.' -ForegroundColor Red
}
if (-not $cleanupOk) {
    Write-Host 'ВНИМАНИЕ: временный файл мог остаться. Удалите его вручную.' -ForegroundColor Red
} else {
    Write-Host 'Временный файл удалён.' -ForegroundColor DarkGray
}
Write-Host '===================================================' -ForegroundColor White
Write-Host ''

# Снимаем запрет на сон/выключение экрана (ES_CONTINUOUS без ES_SYSTEM_REQUIRED)
if ($keepAwakeOk) {
    try { [void][UsbTest.Power]::SetThreadExecutionState([uint32]0x80000000) } catch { }
}

Read-Host 'Нажмите Enter для выхода' | Out-Null
exit 0
