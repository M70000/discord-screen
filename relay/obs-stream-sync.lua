local obs = obslua

local DEFAULT_BOT_URL = "https://discord-screen-relay.onrender.com"
local DEFAULT_WEBHOOK_SECRET = "cbbf8a1f06c1b67fa5d87dc1c3a103b5769a5c80b717e3a598419b141f5b2daa"
local DEFAULT_STREAM_KEY = "live"

local bot_url = DEFAULT_BOT_URL
local discord_user_id = ""
local webhook_secret = DEFAULT_WEBHOOK_SECRET
local stream_key = DEFAULT_STREAM_KEY

local script_dir = ""
local log_file = ""
local current_tunnel_log = ""
local session_seq = 0
local sync_log_file = ""
local tunnel_timer_active = false
local attempts = 0
local max_attempts = 15
local is_streaming = false

local function log_sync(msg)
    if sync_log_file ~= "" then
        local f = io.open(sync_log_file, "a")
        if f then
            f:write(os.date("[%Y-%m-%d %H:%M:%S] ") .. msg .. "\n")
            f:close()
        end
    end
    print("[OBS Sync] " .. msg)
end

-- Win32 API via LuaJIT FFI para iniciar processos 100% invisíveis (CREATE_NO_WINDOW)
-- Evita que janelas de CMD/PowerShell/Terminal abram e minimizem jogos em fullscreen
local ffi_ok, ffi = pcall(require, "ffi")
local kernel32 = nil
local win32_ready = false

if ffi_ok and ffi.os == "Windows" then
    local cdef_ok = pcall(ffi.cdef, [[
        typedef uint32_t obs_relay_DWORD;
        typedef uint16_t obs_relay_WORD;
        typedef uint8_t  obs_relay_BYTE;
        typedef int32_t  obs_relay_BOOL;
        typedef void*    obs_relay_HANDLE;
        typedef uint16_t obs_relay_WCHAR;

        typedef struct {
            obs_relay_DWORD  cb;
            obs_relay_WCHAR* lpReserved;
            obs_relay_WCHAR* lpDesktop;
            obs_relay_WCHAR* lpTitle;
            obs_relay_DWORD  dwX;
            obs_relay_DWORD  dwY;
            obs_relay_DWORD  dwXSize;
            obs_relay_DWORD  dwYSize;
            obs_relay_DWORD  dwXCountChars;
            obs_relay_DWORD  dwYCountChars;
            obs_relay_DWORD  dwFillAttribute;
            obs_relay_DWORD  dwFlags;
            obs_relay_WORD   wShowWindow;
            obs_relay_WORD   cbReserved2;
            obs_relay_BYTE*  lpReserved2;
            obs_relay_HANDLE hStdInput;
            obs_relay_HANDLE hStdOutput;
            obs_relay_HANDLE hStdError;
        } obs_relay_STARTUPINFOW;

        typedef struct {
            obs_relay_HANDLE hProcess;
            obs_relay_HANDLE hThread;
            obs_relay_DWORD  dwProcessId;
            obs_relay_DWORD  dwThreadId;
        } obs_relay_PROCESS_INFORMATION;

        int MultiByteToWideChar(
            uint32_t CodePage,
            obs_relay_DWORD dwFlags,
            const char* lpMultiByteStr,
            int cbMultiByte,
            obs_relay_WCHAR* lpWideCharStr,
            int cchWideChar
        );

        obs_relay_BOOL CreateProcessW(
            const obs_relay_WCHAR* lpApplicationName,
            obs_relay_WCHAR* lpCommandLine,
            void* lpProcessAttributes,
            void* lpThreadAttributes,
            obs_relay_BOOL bInheritHandles,
            obs_relay_DWORD dwCreationFlags,
            void* lpEnvironment,
            const obs_relay_WCHAR* lpCurrentDirectory,
            obs_relay_STARTUPINFOW* lpStartupInfo,
            obs_relay_PROCESS_INFORMATION* lpProcessInformation
        );

        obs_relay_BOOL CloseHandle(obs_relay_HANDLE hObject);
    ]])
    if cdef_ok then
        local load_ok, lib = pcall(ffi.load, "kernel32")
        if load_ok and lib then
            kernel32 = lib
            win32_ready = true
        end
    end
end

local CREATE_NO_WINDOW = 0x08000000
local STARTF_USESHOWWINDOW = 0x00000001
local SW_HIDE = 0
local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function base64_encode(data)
    local out = {}
    local len = #data
    local i = 1
    while i <= len do
        local a = data:byte(i) or 0
        local b = data:byte(i + 1) or 0
        local c = data:byte(i + 2) or 0
        local triple = a * 65536 + b * 256 + c

        local c1 = math.floor(triple / 262144) % 64 + 1
        local c2 = math.floor(triple / 4096) % 64 + 1
        local c3 = math.floor(triple / 64) % 64 + 1
        local c4 = triple % 64 + 1

        out[#out + 1] = B64_CHARS:sub(c1, c1)
        out[#out + 1] = B64_CHARS:sub(c2, c2)
        if i + 1 <= len then
            out[#out + 1] = B64_CHARS:sub(c3, c3)
        else
            out[#out + 1] = "="
        end
        if i + 2 <= len then
            out[#out + 1] = B64_CHARS:sub(c4, c4)
        else
            out[#out + 1] = "="
        end

        i = i + 3
    end
    return table.concat(out)
end

local function utf8_to_wide(str)
    if not str or not win32_ready then return nil, 0 end
    local wlen = kernel32.MultiByteToWideChar(65001, 0, str, -1, nil, 0)
    if wlen <= 0 then return nil, 0 end
    local wbuf = ffi.new("obs_relay_WCHAR[?]", wlen)
    kernel32.MultiByteToWideChar(65001, 0, str, -1, wbuf, wlen)
    return wbuf, wlen
end

-- Inicia qualquer executável no Windows sem janela de console e sem bloquear o OBS
local function spawn_hidden(cmdline, working_dir)
    if win32_ready then
        local wcmd = utf8_to_wide(cmdline)
        if not wcmd then return false end

        local wdir = nil
        if working_dir and working_dir ~= "" then
            wdir = utf8_to_wide(working_dir)
        end

        local si = ffi.new("obs_relay_STARTUPINFOW")
        si.cb = ffi.sizeof(si)
        si.dwFlags = STARTF_USESHOWWINDOW
        si.wShowWindow = SW_HIDE

        local pi = ffi.new("obs_relay_PROCESS_INFORMATION")

        local ok = kernel32.CreateProcessW(
            nil,
            wcmd,
            nil,
            nil,
            0,
            CREATE_NO_WINDOW,
            nil,
            wdir,
            si,
            pi
        )

        if ok ~= 0 then
            kernel32.CloseHandle(pi.hProcess)
            kernel32.CloseHandle(pi.hThread)
            return true
        else
            log_sync("Erro em CreateProcessW ao executar comando oculto.")
            return false
        end
    end

    os.execute(cmdline)
    return true
end

-- Executa um script PowerShell silenciosamente no Windows sem exibir janela CMD/Terminal
local function run_hidden(cmd)
    if win32_ready then
        local wbuf, wlen = utf8_to_wide(cmd)
        if wbuf and wlen > 1 then
            local utf16le_bytes = ffi.string(wbuf, (wlen - 1) * 2)
            local encoded = base64_encode(utf16le_bytes)
            local ps_cmdline = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand " .. encoded
            return spawn_hidden(ps_cmdline, nil)
        end
    end

    local escaped_cmd = cmd:gsub('"', '""')
    local ps_cmd = string.format('powershell -NoProfile -WindowStyle Hidden -Command "%s"', escaped_cmd)
    os.execute(ps_cmd)
    return true
end

-- Captura um frame da live e envia ao Bot para preview no Discord
local function capture_and_upload_thumbnail()
    if not is_streaming or discord_user_id == "" or bot_url == "" then
        return
    end

    local clean_bot_url = bot_url:gsub("/+$", "")
    local thumb_url = clean_bot_url .. "/api/stream/thumbnail"
    local thumb_path = script_dir .. "preview.jpg"

    local ps_script = string.format(
        "$u = '%s'; $sec = '%s'; $tPath = '%s'; " ..
        "Remove-Item -Path $tPath -Force -ErrorAction SilentlyContinue; " ..
        "if (Get-Command ffmpeg -ErrorAction SilentlyContinue) { try { & ffmpeg -y -i http://localhost:8888/live/live/index.m3u8 -vframes 1 -q:v 3 -vf scale=1280:720 $tPath -loglevel error } catch {} }; " ..
        "if (-not (Test-Path $tPath) -or (Get-Item $tPath).Length -eq 0) { " ..
        "    try { " ..
        "        Add-Type -AssemblyName System.Windows.Forms,System.Drawing; " ..
        "        $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds; " ..
        "        $sb = New-Object System.Drawing.Bitmap $b.Width, $b.Height; " ..
        "        $g = [System.Drawing.Graphics]::FromImage($sb); " ..
        "        $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size); " ..
        "        $th = New-Object System.Drawing.Bitmap 1280, 720; " ..
        "        $tg = [System.Drawing.Graphics]::FromImage($th); " ..
        "        $tg.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBilinear; " ..
        "        $tg.DrawImage($sb, 0, 0, 1280, 720); " ..
        "        $th.Save($tPath, [System.Drawing.Imaging.ImageFormat]::Jpeg); " ..
        "        $g.Dispose(); $sb.Dispose(); $tg.Dispose(); $th.Dispose() " ..
        "    } catch {} " ..
        "}; " ..
        "if (Test-Path $tPath) { " ..
        "    try { " ..
        "        $bytes = [System.IO.File]::ReadAllBytes($tPath); " ..
        "        $b64 = [Convert]::ToBase64String($bytes); " ..
        "        $body = @{ userId = $u; secret = $sec; imageBase64 = $b64 } | ConvertTo-Json -Compress; " ..
        "        Invoke-RestMethod -Uri '%s' -Method Post -ContentType 'application/json' -Headers @{ 'X-Webhook-Secret' = $sec } -Body $body -TimeoutSec 15 " ..
        "    } catch {} " ..
        "}",
        discord_user_id, webhook_secret, thumb_path, thumb_url
    )

    run_hidden(ps_script)
end

local function initial_thumb_capture()
    obs.timer_remove(initial_thumb_capture)
    if is_streaming then
        log_sync("Capturando primeiro preview da transmissão para o Discord...")
        capture_and_upload_thumbnail()
    end
end

-- Envia requisição HTTP POST para o bot com autodetecção do path da stream
local function send_start_webhook(tunnel_base_url)
    if discord_user_id == "" or bot_url == "" then
        log_sync("ID do Discord ou URL do Bot vazios. Webhook ignorado.")
        return
    end

    local width = 1920
    local height = 1080
    local fps = 60
    if obs.obs_get_video_info then
        local ovi = obs.obs_video_info()
        if obs.obs_get_video_info(ovi) then
            if ovi.output_width and ovi.output_width > 0 then width = ovi.output_width end
            if ovi.output_height and ovi.output_height > 0 then height = ovi.output_height end
            if ovi.fps_den and ovi.fps_den > 0 then
                fps = math.floor((ovi.fps_num / ovi.fps_den) + 0.5)
            end
        end
    end

    tunnel_base_url = tunnel_base_url or ""
    local clean_bot_url = bot_url:gsub("/+$", "")
    local full_url = clean_bot_url .. "/api/stream/start"
    log_sync(string.format("Disparando webhook START para %s (%dx%d @ %d FPS, Tunnel: %s)", full_url, width, height, fps, tunnel_base_url ~= "" and tunnel_base_url or "fallback"))

    local ps_script = string.format(
        "$u = '%s'; $tUrl = '%s'; $sec = '%s'; $logPath = '%s'; $sDir = '%s'; " ..
        "$sub = 'live/live'; " ..
        "for ($i = 0; $i -lt 10; $i++) { " ..
        "    try { $null = Invoke-WebRequest -Uri 'http://localhost:8888/live/live/index.m3u8' -Method Get -UseBasicParsing -TimeoutSec 2; $sub = 'live/live'; break } " ..
        "    catch { try { $null = Invoke-WebRequest -Uri 'http://localhost:8888/live/index.m3u8' -Method Get -UseBasicParsing -TimeoutSec 2; $sub = 'live'; break } catch { Start-Sleep -Milliseconds 600 } } " ..
        "}; " ..
        "$finalUrl = ''; " ..
        "$ready = $false; " ..
        "if ($tUrl -ne '') { " ..
        "    $finalUrl = $tUrl + '/' + $sub + '/index.m3u8'; " ..
        "    for ($j = 0; $j -lt 10; $j++) { " ..
        "        try { $null = Invoke-WebRequest -Uri $finalUrl -Method Get -UseBasicParsing -TimeoutSec 2; $ready = $true; break } " ..
        "        catch { Start-Sleep -Milliseconds 1000 } " ..
        "    } " ..
        "}; " ..
        "if (-not $ready) { " ..
        "    Add-Content -Path $logPath -Value ('[Fallback] Tunel Cloudflare indisponivel (' + $tUrl + '). Iniciando fallback via localhost.run (SSH)...'); " ..
        "    Get-CimInstance Win32_Process -Filter \"Name='cloudflared.exe'\" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like '*localhost:8888*' -or $_.CommandLine -like '*discord-relay*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }; " ..
        "    $finalUrl = ''; " ..
        "    $sshOut = Join-Path $sDir ('ssh-tunnel-' + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + '.log'); " ..
        "    $sshErr = $sshOut + '.err'; " ..
        "    $sshProc = Start-Process -FilePath 'ssh.exe' -ArgumentList '-T -o StrictHostKeyChecking=no -o UserKnownHostsFile=NUL -o ServerAliveInterval=30 -o ConnectTimeout=8 -R 80:localhost:8888 nokey@localhost.run' -RedirectStandardOutput $sshOut -RedirectStandardError $sshErr -WindowStyle Hidden -PassThru; " ..
        "    $lhrUrl = ''; " ..
        "    for ($k = 0; $k -lt 40; $k++) { " ..
        "        if (Test-Path $sshOut) { " ..
        "            $outTxt = Get-Content -Path $sshOut -Raw -ErrorAction SilentlyContinue; " ..
        "            if ($outTxt -match '(https://[a-zA-Z0-9\\.\\-]+\\.lhr\\.life)') { $lhrUrl = $matches[1]; break } " ..
        "        }; " ..
        "        if ($sshProc -and $sshProc.HasExited) { break }; " ..
        "        Start-Sleep -Milliseconds 300 " ..
        "    }; " ..
        "    if ($lhrUrl -ne '') { " ..
        "        $tUrl = $lhrUrl; " ..
        "        $finalUrl = $tUrl + '/' + $sub + '/index.m3u8'; " ..
        "        Add-Content -Path $logPath -Value ('[Fallback OK] Tunel localhost.run ativo: ' + $tUrl); " ..
        "        for ($w = 0; $w -lt 4; $w++) { " ..
        "            try { $null = Invoke-WebRequest -Uri $finalUrl -Method Get -UseBasicParsing -TimeoutSec 3; break } " ..
        "            catch { Start-Sleep -Milliseconds 1000 } " ..
        "        } " ..
        "    } else { " ..
        "        Add-Content -Path $logPath -Value '[Fallback ERRO] Nao foi possivel obter URL do localhost.run' " ..
        "    } " ..
        "}; " ..
        "if ($finalUrl -ne '') { " ..
        "    $body = @{ userId = $u; streamUrl = $finalUrl; secret = $sec; width = %d; height = %d; fps = %d } | ConvertTo-Json -Compress; " ..
        "    try { $res = Invoke-RestMethod -Uri '%s' -Method Post -ContentType 'application/json' -Headers @{ 'X-Webhook-Secret' = $sec } -Body $body -TimeoutSec 10; Add-Content -Path $logPath -Value ('[Webhook Start OK] ' + ($res | ConvertTo-Json -Compress)) } catch { Add-Content -Path $logPath -Value ('[Webhook Start ERRO] ' + $_.Exception.Message) } " ..
        "}",
        discord_user_id:gsub("'", "''"), tunnel_base_url:gsub("'", "''"), webhook_secret:gsub("'", "''"), sync_log_file:gsub("'", "''"), script_dir:gsub("'", "''"), width, height, fps, full_url:gsub("'", "''")
    )

    run_hidden(ps_script)

    -- Agenda a captura da primeira thumbnail após 10 segundos e depois a cada 180 segundos (3 min)
    obs.timer_remove(initial_thumb_capture)
    obs.timer_remove(capture_and_upload_thumbnail)
    obs.timer_add(initial_thumb_capture, 10 * 1000)
    obs.timer_add(capture_and_upload_thumbnail, 180 * 1000)
end

-- Envia requisição HTTP POST simples (para stop)
local function send_stop_webhook()
    if discord_user_id == "" or bot_url == "" then
        return
    end

    local clean_bot_url = bot_url:gsub("/+$", "")
    local full_url = clean_bot_url .. "/api/stream/stop"
    log_sync("Disparando webhook STOP para: " .. full_url)

    local ps_script = string.format(
        "$u = '%s'; $sec = '%s'; " ..
        "$body = @{ userId = $u; secret = $sec } | ConvertTo-Json -Compress; " ..
        "try { $res = Invoke-RestMethod -Uri '%s' -Method Post -ContentType 'application/json' -Headers @{ 'X-Webhook-Secret' = $sec } -Body $body -TimeoutSec 10; Add-Content -Path '%s' -Value ('[Webhook Stop OK] ' + ($res | ConvertTo-Json -Compress)) } catch { Add-Content -Path '%s' -Value ('[Webhook Stop ERRO] ' + $_.Exception.Message) }",
        discord_user_id, webhook_secret, full_url, sync_log_file, sync_log_file
    )

    run_hidden(ps_script)
end

-- Inicia o MediaMTX em background se existir
local function start_mediamtx()
    local mediamtx_exe = script_dir .. "mediamtx.exe"
    local config_file = script_dir .. "mediamtx.yml"
    
    local f = io.open(mediamtx_exe, "r")
    if f then
        f:close()
        print("[OBS Sync] Inicializando MediaMTX em segundo plano...")
        local cmd = string.format(
            "if (-not (Get-Process 'mediamtx' -ErrorAction SilentlyContinue)) { " ..
            "$psi = New-Object System.Diagnostics.ProcessStartInfo; " ..
            "$psi.FileName = '%s'; " ..
            "$psi.Arguments = '\"%s\"'; " ..
            "$psi.WorkingDirectory = '%s'; " ..
            "$psi.CreateNoWindow = $true; " ..
            "$psi.UseShellExecute = $false; " ..
            "[System.Diagnostics.Process]::Start($psi) | Out-Null }",
            mediamtx_exe:gsub("'", "''"),
            config_file:gsub("'", "''"),
            script_dir:gsub("'", "''")
        )
        run_hidden(cmd)
    else
        print("[OBS Sync] mediamtx.exe não encontrado em " .. script_dir .. ". Execute install-relay.bat.")
    end
end

-- Encerra apenas os túneis iniciados por este relay (cloudflared e ssh localhost.run)
local function stop_relay_tunnels()
    local ps_cmd =
        "Get-CimInstance Win32_Process -Filter \"Name='cloudflared.exe'\" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like '*localhost:8888*' -or $_.CommandLine -like '*discord-relay*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }; " ..
        "Get-CimInstance Win32_Process -Filter \"Name='ssh.exe'\" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like '*localhost:8888*' -and $_.CommandLine -like '*localhost.run*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }"
    run_hidden(ps_cmd)
end

-- Encerra MediaMTX e apenas os túneis do relay
local function stop_all_processes()
    stop_relay_tunnels()
    run_hidden("Stop-Process -Name mediamtx -Force -ErrorAction SilentlyContinue")
end

-- Função de polling para capturar a URL do Cloudflare Tunnel
local function check_tunnel_ready()
    attempts = attempts + 1
    local target_log = current_tunnel_log ~= "" and current_tunnel_log or log_file
    local f = io.open(target_log, "r")
    if f then
        local content = f:read("*a")
        f:close()

        -- Procura pela última ocorrência de https://*.trycloudflare.com no log da sessão atual
        local tunnel_url = nil
        for u in content:gmatch("(https://[%w%-]+%.trycloudflare%.com)") do
            tunnel_url = u
        end
        if tunnel_url then
            obs.timer_remove(check_tunnel_ready)
            tunnel_timer_active = false
            log_sync("Túnel Cloudflare ativo: " .. tunnel_url)

            send_start_webhook(tunnel_url)
            return
        end
    end

    if attempts >= max_attempts then
        obs.timer_remove(check_tunnel_ready)
        tunnel_timer_active = false
        log_sync("Tempo limite excedido ao obter URL do túnel Cloudflare. Acionando fallback...")
        send_start_webhook("")
    end
end

-- Inicia o túnel (prioridade: Cloudflare Named Tunnel em ~/.cloudflared/discord-relay.yml; fallback: Quick Tunnel -> localhost.run SSH)
local function start_tunnel()
    local cloudflared_exe = script_dir .. "cloudflared.exe"
    local f = io.open(cloudflared_exe, "r")
    if not f then
        log_sync("cloudflared.exe não encontrado em " .. script_dir .. ". Acionando fallback SSH...")
        send_start_webhook("")
        return
    end
    f:close()

    session_seq = session_seq + 1
    current_tunnel_log = script_dir .. "cloudflared-" .. tostring(os.time()) .. "-" .. tostring(session_seq) .. ".log"
    attempts = 0

    -- Verifica se há um Cloudflare Named Tunnel configurado localmente (~/.cloudflared/discord-relay.yml)
    local user_profile = os.getenv("USERPROFILE") or ""
    if user_profile ~= "" then
        local cfg_path = user_profile .. "\\.cloudflared\\discord-relay.yml"
        local cf_cfg = io.open(cfg_path, "r")
        if cf_cfg then
            local cfg_content = cf_cfg:read("*a") or ""
            cf_cfg:close()
            local named_host = cfg_content:match("hostname:%s*([%w%.%-]+)")
            if named_host and named_host ~= "" then
                log_sync("Iniciando Cloudflare Named Tunnel (https://" .. named_host .. ")...")
                local ps_named = string.format(
                    "Get-CimInstance Win32_Process -Filter \"Name='cloudflared.exe'\" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like '*localhost:8888*' -or $_.CommandLine -like '*discord-relay*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }; " ..
                    "Get-CimInstance Win32_Process -Filter \"Name='ssh.exe'\" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like '*localhost:8888*' -and $_.CommandLine -like '*localhost.run*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }; " ..
                    "for ($i = 0; $i -lt 20; $i++) { " ..
                    "    $alive = @(Get-CimInstance Win32_Process -Filter \"Name='cloudflared.exe' OR Name='ssh.exe'\" -ErrorAction SilentlyContinue | Where-Object { ($_.Name -eq 'cloudflared.exe' -and ($_.CommandLine -like '*localhost:8888*' -or $_.CommandLine -like '*discord-relay*')) -or ($_.Name -eq 'ssh.exe' -and $_.CommandLine -like '*localhost:8888*' -and $_.CommandLine -like '*localhost.run*') }); " ..
                    "    if ($alive.Count -eq 0) { break }; " ..
                    "    Start-Sleep -Milliseconds 100 " ..
                    "}; " ..
                    "Get-ChildItem -Path '%s' -Filter 'cloudflared*.log' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue; " ..
                    "Get-ChildItem -Path '%s' -Filter 'ssh-tunnel*.log*' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue; " ..
                    "$psi = New-Object System.Diagnostics.ProcessStartInfo; " ..
                    "$psi.FileName = '%s'; " ..
                    "$psi.Arguments = 'tunnel --config \"%s\" --logfile \"%s\" run discord-relay'; " ..
                    "$psi.WorkingDirectory = '%s'; " ..
                    "$psi.CreateNoWindow = $true; " ..
                    "$psi.UseShellExecute = $false; " ..
                    "[System.Diagnostics.Process]::Start($psi) | Out-Null",
                    script_dir:gsub("'", "''"),
                    script_dir:gsub("'", "''"),
                    cloudflared_exe:gsub("'", "''"),
                    cfg_path:gsub("'", "''"),
                    current_tunnel_log:gsub("'", "''"),
                    script_dir:gsub("'", "''")
                )
                run_hidden(ps_named)
                send_start_webhook("https://" .. named_host)
                return
            end
        end
    end

    log_sync("Iniciando Cloudflare Quick Tunnel (log: " .. current_tunnel_log .. ")...")
    local ps_cmd = string.format(
        "Get-CimInstance Win32_Process -Filter \"Name='cloudflared.exe'\" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like '*localhost:8888*' -or $_.CommandLine -like '*discord-relay*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }; " ..
        "Get-CimInstance Win32_Process -Filter \"Name='ssh.exe'\" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like '*localhost:8888*' -and $_.CommandLine -like '*localhost.run*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }; " ..
        "for ($i = 0; $i -lt 20; $i++) { " ..
        "    $alive = @(Get-CimInstance Win32_Process -Filter \"Name='cloudflared.exe' OR Name='ssh.exe'\" -ErrorAction SilentlyContinue | Where-Object { ($_.Name -eq 'cloudflared.exe' -and ($_.CommandLine -like '*localhost:8888*' -or $_.CommandLine -like '*discord-relay*')) -or ($_.Name -eq 'ssh.exe' -and $_.CommandLine -like '*localhost:8888*' -and $_.CommandLine -like '*localhost.run*') }); " ..
        "    if ($alive.Count -eq 0) { break }; " ..
        "    Start-Sleep -Milliseconds 100 " ..
        "}; " ..
        "Get-ChildItem -Path '%s' -Filter 'cloudflared*.log' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue; " ..
        "Get-ChildItem -Path '%s' -Filter 'ssh-tunnel*.log*' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue; " ..
        "$psi = New-Object System.Diagnostics.ProcessStartInfo; " ..
        "$psi.FileName = '%s'; " ..
        "$psi.Arguments = 'tunnel --url http://localhost:8888 --logfile \"%s\"'; " ..
        "$psi.WorkingDirectory = '%s'; " ..
        "$psi.CreateNoWindow = $true; " ..
        "$psi.UseShellExecute = $false; " ..
        "[System.Diagnostics.Process]::Start($psi) | Out-Null",
        script_dir:gsub("'", "''"),
        script_dir:gsub("'", "''"),
        cloudflared_exe:gsub("'", "''"),
        current_tunnel_log:gsub("'", "''"),
        script_dir:gsub("'", "''")
    )
    run_hidden(ps_cmd)

    if not tunnel_timer_active then
        tunnel_timer_active = true
        obs.timer_add(check_tunnel_ready, 1000)
    end
end

-- Interceptador de eventos do OBS
local function on_event(event)
    if event == obs.OBS_FRONTEND_EVENT_STREAMING_STARTED then
        log_sync("Evento detectado: STREAMING_STARTED (Iniciar Transmissao)")
        is_streaming = true
        start_mediamtx()
        start_tunnel()
    elseif event == obs.OBS_FRONTEND_EVENT_STREAMING_STOPPED then
        log_sync("Evento detectado: STREAMING_STOPPED (Interromper Transmissao)")
        is_streaming = false
        if tunnel_timer_active then
            obs.timer_remove(check_tunnel_ready)
            tunnel_timer_active = false
        end
        obs.timer_remove(initial_thumb_capture)
        obs.timer_remove(capture_and_upload_thumbnail)
        stop_relay_tunnels()
        send_stop_webhook()
    end
end

-- Metadados e Propriedades no menu do OBS
function script_description()
    return [[
<h2>📡 Discord Stream Sync (OBS Relay)</h2>
<p>Sincroniza automaticamente a transmissão do OBS com o Bot do Discord e cria um túnel HTTPS para o Player Web.</p>
<p><b>Como usar:</b></p>
<ol>
  <li>Preencha apenas o seu <b>ID do Discord</b> abaixo (a URL e a Chave Secreta já vêm pré-configuradas!).</li>
  <li>No OBS, configure a saída de transmissão para:
    <ul>
      <li><b>Servidor:</b> <code>rtmp://localhost:1935/live</code></li>
      <li><b>Chave:</b> <code>live</code></li>
    </ul>
  </li>
  <li>Clique em <b>Iniciar Transmissão</b>. O bot avisará a galera automaticamente no canal <b>#telamento</b>!</li>
</ol>
]]
end

function script_defaults(settings)
    obs.obs_data_set_default_string(settings, "bot_url", DEFAULT_BOT_URL)
    obs.obs_data_set_default_string(settings, "webhook_secret", DEFAULT_WEBHOOK_SECRET)
    obs.obs_data_set_default_string(settings, "stream_key", DEFAULT_STREAM_KEY)
end

function script_properties()
    local props = obs.obs_properties_create()
    obs.obs_properties_add_text(props, "bot_url", "URL do Bot (Render)", obs.OBS_TEXT_DEFAULT)
    obs.obs_properties_add_text(props, "discord_user_id", "Seu ID do Discord", obs.OBS_TEXT_DEFAULT)
    obs.obs_properties_add_text(props, "webhook_secret", "Chave Secreta (OBS_WEBHOOK_SECRET)", obs.OBS_TEXT_PASSWORD)
    obs.obs_properties_add_text(props, "stream_key", "Chave do Stream no MediaMTX (padrão: live)", obs.OBS_TEXT_DEFAULT)
    return props
end

function script_update(settings)
    bot_url = obs.obs_data_get_string(settings, "bot_url")
    if bot_url == "" then bot_url = DEFAULT_BOT_URL end

    discord_user_id = obs.obs_data_get_string(settings, "discord_user_id")

    webhook_secret = obs.obs_data_get_string(settings, "webhook_secret")
    if webhook_secret == "" then webhook_secret = DEFAULT_WEBHOOK_SECRET end

    stream_key = obs.obs_data_get_string(settings, "stream_key")
    if stream_key == "" then stream_key = DEFAULT_STREAM_KEY end
end

function script_load(settings)
    script_dir = obs.obs_data_get_string(settings, "_script_dir")
    if script_dir == "" then
        -- Normaliza o caminho do diretório do script
        script_dir = debug.getinfo(1).source:match("@?(.*[\\/])") or ""
    end
    log_file = script_dir .. "cloudflared.log"
    sync_log_file = script_dir .. "obs-sync.log"
    obs.obs_frontend_add_event_callback(on_event)
    start_mediamtx()
    log_sync("Script carregado com sucesso. Diretorio: " .. script_dir)
end

function script_unload()
    is_streaming = false
    if tunnel_timer_active then
        obs.timer_remove(check_tunnel_ready)
    end
    obs.timer_remove(initial_thumb_capture)
    obs.timer_remove(capture_and_upload_thumbnail)
    stop_all_processes()
    print("[OBS Sync] Script descarregado. Processos encerrados.")
end
